import Foundation
import Synchronization

@_silgen_name("fixture_queue_outcome")
private func queueOutcome(_ taskID: Int64, _ success: Int32, _ delay: Int32)
@_silgen_name("fixture_starts")
private func starts() -> Int32
@_silgen_name("fixture_pumps")
private func pumps() -> Int32
@_silgen_name("fixture_expires")
private func expires() -> Int32
@_silgen_name("fixture_delivered")
private func delivered() -> Int64
@_silgen_name("fixture_expired")
private func expired() -> Int64
@_silgen_name("fixture_reject_delivery")
private func rejectDelivery()
@_silgen_name("fixture_set_wake_delay")
private func setWakeDelay(_ delay: Int32)

enum JournalNativeServices {
  static func startupPayload() throws -> Data { Data("LDB1".utf8) }
}

@MainActor private final class Scheduler: JournalBackgroundRefreshScheduling {
  private(set) var submissions: [Date] = []
  private(set) var pending: Date?

  func pendingEarliestBeginDate() async -> Date? { pending }
  func submit(earliestBeginDate: Date) throws {
    submissions.append(earliestBeginDate)
    pending = earliestBeginDate
  }
  func cancel() { pending = nil }
}

@main @MainActor struct JournalBackgroundRuntimeTests {
  static func main() async throws {
    switch CommandLine.arguments.last {
    case "outcomes": try await outcomesAndSceneExit()
    case "expiration": await terminalRace(systemExpiration: true)
    case "revocation": await terminalRace(systemExpiration: false)
    default: preconditionFailure("Expected a background runtime test scenario")
    }
  }

  private static func outcomesAndSceneExit() async throws {
    let scheduler = Scheduler()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: JournalBackgroundRuntime.execute)
    precondition(starts() == 0)
    let initialDelay: Int32 = 431
    setWakeDelay(initialDelay)
    let before = Date()
    try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
    let initial = scheduler.submissions.last!
    assertDate(initial, delay: initialDelay, since: before)
    setWakeDelay(-1)
    try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
    precondition(scheduler.submissions == [initial] && scheduler.pending == initial)

    let results = AsyncStream<Bool>.makeStream()
    var completions = results.stream.makeAsyncIterator()
    func receive() {
      refresh.receive(installExpirationHandler: { _ in }, acknowledge: { results.continuation.yield($0) })
    }
    for (taskID, success, delay) in [(Int64(1), Int32(1), Int32(317)), (2, 0, 129), (3, 1, -1)] {
      receive()
      await waitUntil { delivered() == taskID }
      let before = Date()
      queueOutcome(taskID, success, delay)
      let completed = await completions.next()
      precondition(completed == (success == 1))
      if delay > 0 {
        assertDate(scheduler.pending!, delay: delay, since: before)
      } else {
        precondition(scheduler.pending == nil)
      }
    }

    // Seed pending demand so a rejected delivery must actively cancel it.
    try await refresh.request(earliestBeginDate: initial)
    rejectDelivery()
    receive()
    let rejected = await completions.next()
    precondition(delivered() == 4 && rejected == false && scheduler.pending == nil)
    precondition(starts() == 1)
  }

  private static func terminalRace(systemExpiration: Bool) async {
    let scheduler = Scheduler()
    let completions = Mutex<[Bool]>([])
    let returned = Mutex(false)
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
      let result = await JournalBackgroundRuntime.execute(context)
      returned.withLock { $0 = true }
      return result
    })
    var expire: (@Sendable () -> Void)?
    refresh.receive(installExpirationHandler: { expire = $0 },
      acknowledge: { success in completions.withLock { $0.append(success) } })
    await waitUntil { delivered() == 1 }
    let pumpCount = pumps()
    queueOutcome(1, 1, 317)
    if systemExpiration {
      expire?()
      expire?()
    } else {
      refresh.revoke()
      expire?()
    }
    precondition(expires() == 0, "Cancellation must schedule the bridge call")
    await waitUntil { returned.withLock { $0 } && pumps() > pumpCount }
    if systemExpiration { await waitUntil { expires() == 1 } }

    let beforeLateOutcome = pumps()
    queueOutcome(1, 1, 317)
    await waitUntil { pumps() > beforeLateOutcome }
    precondition(expires() == (systemExpiration ? 1 : 0))
    precondition(expired() == (systemExpiration ? 1 : 0))
    precondition(completions.withLock { $0 } == [false] && scheduler.submissions.isEmpty)
  }

  private static func assertDate(_ date: Date, delay: Int32, since before: Date) {
    precondition(date >= before.addingTimeInterval(TimeInterval(delay)))
    precondition(date <= Date().addingTimeInterval(TimeInterval(delay)))
  }

  private static func waitUntil(_ predicate: () -> Bool) async {
    while !predicate() { await Task.yield() }
  }
}
