import Foundation
import Synchronization

@MainActor private final class Scheduler: JournalBackgroundRefreshScheduling {
  var pending: Date?
  var submissions: [Date] = []
  var lookup: (() -> Void)?

  func pendingEarliestBeginDate() async -> Date? {
    let date = pending
    lookup?()
    return date
  }

  func submit(earliestBeginDate: Date) throws {
    pending = earliestBeginDate
    submissions.append(earliestBeginDate)
  }

  func cancel() { pending = nil }
}

@main struct JournalBackgroundRefreshTests {
  @MainActor static func main() async throws {
    try await reconcilesPendingRequest()
    acknowledgesFirstTerminalSignal()
    await forwardsExpirationBeforeWorkRetires()
    print("Journal background refresh scheduling and delivery checks passed")
  }

  @MainActor static func reconcilesPendingRequest() async throws {
    let scheduler = Scheduler()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { false })
    let earliest = Date(timeIntervalSince1970: 2_000_000_000)
    try await refresh.request(earliestBeginDate: earliest)
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.submissions == [earliest], "Duplicate demand replaced an unchanged wake")

    let later = earliest.addingTimeInterval(60)
    try await refresh.request(earliestBeginDate: later)
    precondition(scheduler.pending == later, "The latest lower bound must reach the scheduler unchanged")

    scheduler.lookup = { refresh.revoke() }
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.pending == nil, "A lookup revoked in flight restored a pending wake")

    scheduler.lookup = nil
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.pending == earliest, "New eligible demand failed to schedule")
  }

  static func acknowledgesFirstTerminalSignal() {
    for expireFirst in [true, false] {
      let results = Mutex<[Bool]>([])
      let run = JournalBackgroundRefreshRun { success in results.withLock { $0.append(success) } }
      if expireFirst { run.expire() }
      run.complete(success: true)
      run.complete(success: false)
      run.expire()
      precondition(results.withLock { $0 } == [!expireFirst], "Only the first terminal signal may acknowledge")
    }
  }

  @MainActor static func forwardsExpirationBeforeWorkRetires() async {
    let scheduler = Scheduler()
    let started = AsyncStream<CheckedContinuation<Bool, Never>>.makeStream()
    let cancelled = Mutex(false)
    let results = Mutex<[Bool]>([])
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: {
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          started.continuation.yield(continuation)
        }
      } onCancel: {
        cancelled.withLock { $0 = true }
      }
    })

    var expire: (@Sendable () -> Void)?
    refresh.receive(installExpirationHandler: { expire = $0 },
      acknowledge: { success in results.withLock { $0.append(success) } })
    var starts = started.stream.makeAsyncIterator()
    let finish = await starts.next()!
    expire?()
    precondition(cancelled.withLock { $0 }, "Expiration must synchronously signal cancellation")
    precondition(results.withLock { $0 } == [false], "The system cannot wait for the owner to retire")
    finish.resume(returning: true)
  }
}
