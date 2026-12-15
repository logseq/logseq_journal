import Foundation
import Synchronization

@MainActor private final class Scheduler: JournalBackgroundRefreshScheduling {
  private nonisolated let state = Mutex((pending: Date?.none, submissions: [Date]()))
  nonisolated var pending: Date? { state.withLock { $0.pending } }
  nonisolated var submissions: [Date] { state.withLock { $0.submissions } }
  enum SubmissionError: Error { case denied }
  var deny = false
  var rejectFirst = false
  var attempts = 0
  var lookup: (@MainActor () async -> Void)?

  func pendingEarliestBeginDate() async -> Date? {
    let date = pending
    await lookup?()
    return date
  }

  func submit(earliestBeginDate: Date) throws {
    attempts += 1
    if deny || (rejectFirst && attempts == 1) { throw SubmissionError.denied }
    state.withLock {
      $0.pending = earliestBeginDate
      $0.submissions.append(earliestBeginDate)
    }
  }

  func cancel() { state.withLock { $0.pending = nil } }
}

@main struct JournalBackgroundRefreshTests {
  @MainActor static func main() async throws {
    try await boundedExecutors()
    try await reconcilesPendingRequest()
    try await describesUndeliveredWake()
    try await retainsFailedSubmission()
    try await retriesWithoutAnotherDelivery()
    acknowledgesFirstTerminalSignal()
    await reportsTheWinningCancellationReason()
    await identifiesDeliveriesAndReconcilesTheirNextWake()
    await reconcilesFailedDeliveries()
    try await cancelsPendingDemandBeforeCompletion()
    try await deliveryFencesForegroundExitLookup()
    try await expirationFencesPendingLookup()
    print("Journal background refresh scheduling and delivery checks passed")
  }

  @MainActor static func boundedExecutors() async throws {
    let scheduler = Scheduler()
    let workers = AsyncStream<CheckedContinuation<JournalBackgroundRefresh.Outcome, Never>>.makeStream()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
      await withCheckedContinuation { workers.continuation.yield($0) }
    }, onSystemExpiration: { _ in .at(Date()) })
    var starts = workers.stream.makeAsyncIterator()
    let results = Mutex<[Bool]>([])
    var expire: (@Sendable () -> Void)?
    func deliver() {
      scheduler.cancel()
      refresh.receive(installExpirationHandler: { expire = $0 }, acknowledge: { success in
        results.withLock { $0.append(success) }
      })
    }
    deliver()
    let first = await starts.next()!
    expire?()
    deliver()
    let second = await starts.next()!
    expire?()
    scheduler.deny = true
    deliver()
    precondition(results.withLock { $0 } == [false, false, false], "Third delivery must be acked at capacity")
    guard let owed = refresh.submissionFailure?.date else { preconditionFailure("Lost overflow demand") }
    scheduler.deny = false
    try await refresh.request(earliestBeginDate: owed.addingTimeInterval(60))
    precondition(scheduler.pending == owed && results.withLock { $0.count } == 3)
    first.resume(returning: .failure(nextWake: .cancel))
    second.resume(returning: .failure(nextWake: .cancel))
  }

  @MainActor static func reconcilesPendingRequest() async throws {
    let scheduler = Scheduler()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in .failure(nextWake: .cancel) })
    let earliest = Date(timeIntervalSince1970: 2_000_000_000)
    try await refresh.request(earliestBeginDate: earliest)
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.submissions == [earliest], "Duplicate demand replaced an unchanged wake")

    let later = earliest.addingTimeInterval(60)
    try await refresh.request(earliestBeginDate: later)
    precondition(scheduler.submissions == [earliest], "Later demand postponed an earlier wake")

    let stale = refresh.cancellationGeneration
    scheduler.lookup = { refresh.revoke() }
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.pending == nil, "A lookup revoked in flight restored a pending wake")

    scheduler.lookup = nil
    refresh.confirmAuthentication(generation: stale)
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.pending == nil)
    refresh.confirmAuthentication(generation: refresh.cancellationGeneration)
    try await refresh.request(earliestBeginDate: earliest)
    precondition(scheduler.pending == earliest, "New eligible demand failed to schedule")
  }

  @MainActor static func describesUndeliveredWake() async throws {
    let scheduler = Scheduler()
    var events: [JournalBackgroundRefresh.Event] = []
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
      preconditionFailure("No system delivery")
    }, record: { id, event in
      precondition(id == 0)
      events.append(event)
    })
    let earlier = Date(timeIntervalSinceNow: -600)
    try await refresh.request(earliestBeginDate: earlier)
    events.removeAll()
    await refresh.observePendingWakeOnReturn()
    let later = Date(timeIntervalSinceNow: 600)
    try await refresh.request(earliestBeginDate: later)
    guard events.count == 2, case .pendingOnReturn(.some(let remaining)) = events[0],
          case .keptPending(let kept) = events[1], remaining < 0, kept < 0,
          scheduler.submissions == [earlier] else {
      preconditionFailure("Reusing an eligible request must be visible without delaying it")
    }

    scheduler.cancel()
    events.removeAll()
    await refresh.observePendingWakeOnReturn()
    precondition(events == [.pendingOnReturn(earliestInSeconds: nil)] && scheduler.pending == nil)
    try await refresh.request(earliestBeginDate: later)
    precondition(events.count == 3 && events[1] == .previousWakeDateMissing && scheduler.pending == later)
  }

  @MainActor static func retainsFailedSubmission() async throws {
    let date = Date(timeIntervalSince1970: 2_000_000_000)
    for mode in ["completion", "expiration", "revocation", "cancel"] {
      let scheduler = Scheduler()
      scheduler.deny = true
      let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
        .success(nextWake: context.taskID == 1 ? .at(date) : .cancel)
      }, onSystemExpiration: { _ in .at(date) })
      let results = AsyncStream<Bool>.makeStream()
      var completions = results.stream.makeAsyncIterator()
      refresh.receive(installExpirationHandler: { if mode == "expiration" { $0() } },
        acknowledge: { results.continuation.yield($0) })
      let result = await completions.next()
      precondition(result == (mode != "expiration"))
      precondition(refresh.submissionFailure?.date == date)
      precondition(refresh.submissionFailure?.error as? Scheduler.SubmissionError == .denied)
      if mode == "revocation" {
        refresh.revoke()
        refresh.confirmAuthentication(generation: refresh.cancellationGeneration)
      }
      if mode == "cancel" {
        refresh.receive(installExpirationHandler: { _ in }, acknowledge: { results.continuation.yield($0) })
        let completed = await completions.next()
        precondition(completed == true)
      }
      scheduler.deny = false
      let later = date.addingTimeInterval(60)
      try await refresh.request(earliestBeginDate: later)
      let cleared = mode == "revocation" || mode == "cancel"
      precondition(scheduler.submissions == [cleared ? later : date], "Wrong demand after submission failure")
    }
  }

  @MainActor static func retriesWithoutAnotherDelivery() async throws {
    let date = Date(timeIntervalSinceNow: 300)
    let scheduler = Scheduler()
    let revoked = Scheduler()
    let active = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in .unavailable })
    let cancelled = JournalBackgroundRefresh(scheduler: revoked, execute: { _ in .unavailable })
    for (owner, target) in [(active, scheduler), (cancelled, revoked)] {
      target.deny = true
      do {
        try await owner.request(earliestBeginDate: date)
        preconditionFailure("Expected a failed submission")
      } catch Scheduler.SubmissionError.denied {
        target.deny = false
      }
    }
    cancelled.revoke()
    let deadline = ContinuousClock.now + .seconds(4)
    while scheduler.pending == nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(scheduler.submissions == [date], "No retry after the scheduler recovered")
    precondition(revoked.submissions.isEmpty, "A revoked retry resubmitted the wake")
  }

  static func acknowledgesFirstTerminalSignal() {
    for expireFirst in [true, false] {
      let results = Mutex<[Bool]>([])
      let appliedWake = Mutex(false)
      let run = JournalBackgroundRefreshRun { success in results.withLock { $0.append(success) } }
      if expireFirst { run.cancel(.systemExpiration) }
      run.complete(success: true) { appliedWake.withLock { $0 = true } }
      run.complete(success: false)
      run.cancel(.systemExpiration)
      precondition(results.withLock { $0 } == [!expireFirst], "Only the first terminal signal may acknowledge")
      precondition(appliedWake.withLock { $0 } == !expireFirst, "An expired delivery may not apply its wake decision")
    }
  }

  @MainActor static func reportsTheWinningCancellationReason() async {
    typealias Context = JournalBackgroundRefresh.TaskContext
    typealias Outcome = JournalBackgroundRefresh.Outcome
    typealias Reason = JournalBackgroundRefreshRun.CancellationReason
    for reason: Reason? in [.systemExpiration, .revoked, nil] {
      let scheduler = Scheduler()
      let started = AsyncStream<(Context, CheckedContinuation<Outcome, Never>)>.makeStream()
      let observedReasons = Mutex<[Reason?]>([])
      let forwardedExpirations = Mutex<[UInt64]>([])
      let results = Mutex<[Bool]>([])
      let acknowledged = AsyncStream<Bool>.makeStream()
      let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
        await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            started.continuation.yield((context, continuation))
          }
        } onCancel: {
          let reason = context.cancellationReason
          observedReasons.withLock { $0.append(reason) }
          if reason == .systemExpiration {
            forwardedExpirations.withLock { $0.append(context.taskID) }
          }
        }
      })

      var expire: (@Sendable () -> Void)?
      refresh.receive(installExpirationHandler: { expire = $0 }, acknowledge: { success in
        results.withLock { $0.append(success) }
        acknowledged.continuation.yield(success)
      })
      var starts = started.stream.makeAsyncIterator()
      let (context, finish) = await starts.next()!
      switch reason {
      case .systemExpiration:
        expire?()
        refresh.revoke()
      case .revoked:
        refresh.revoke()
        expire?()
      case nil:
        finish.resume(returning: .success(nextWake: .cancel))
        var completions = acknowledged.stream.makeAsyncIterator()
        _ = await completions.next()
        expire?()
        refresh.revoke()
      }

      precondition(observedReasons.withLock { $0 } == (reason == nil ? [] : [reason]),
        "The cancellation handler must synchronously see the winning reason")
      let expectedExpirations = reason == .systemExpiration ? [context.taskID] : []
      precondition(forwardedExpirations.withLock { $0 } == expectedExpirations,
        "Only system expiration should be forwarded, once for this delivery")
      precondition(context.cancellationReason == reason, "A late terminal signal must not change the reason")
      precondition(results.withLock { $0 } == [reason == nil], "The winner must acknowledge exactly once")
      if reason != nil {
        finish.resume(returning: .success(nextWake: .at(Date())))
      }
    }
  }

  @MainActor static func identifiesDeliveriesAndReconcilesTheirNextWake() async {
    let scheduler = Scheduler()
    let taskIDs = Mutex<[UInt64]>([])
    let earliest = Date(timeIntervalSince1970: 2_000_000_000)
    let nextDate = Mutex(earliest)
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
      taskIDs.withLock { $0.append(context.taskID) }
      return .success(nextWake: .at(nextDate.withLock { $0 }))
    })
    let results = AsyncStream<Bool>.makeStream()
    var completions = results.stream.makeAsyncIterator()
    var expire: (@Sendable () -> Void)?
    func deliver() {
      refresh.receive(installExpirationHandler: { expire = $0 },
        acknowledge: { results.continuation.yield($0) })
    }

    deliver()
    let first = await completions.next()
    precondition(first == true && scheduler.submissions == [earliest], "Success must schedule the returned lower bound")

    deliver()
    let second = await completions.next()
    precondition(second == true && scheduler.submissions == [earliest], "An unchanged next wake must coalesce")

    nextDate.withLock { $0 = earliest.addingTimeInterval(60) }
    scheduler.lookup = { expire?() }
    deliver()
    let third = await completions.next()
    scheduler.lookup = nil
    precondition(third == false && scheduler.submissions == [earliest], "Expiration during lookup must prevent rearming")
    let identities = taskIDs.withLock { $0 }
    precondition(identities.count == 3 && identities[0] < identities[1] && identities[1] < identities[2],
      "Each delivered task needs an increasing identity")
  }

  @MainActor static func reconcilesFailedDeliveries() async {
    let scheduler = Scheduler()
    let retry = Date(timeIntervalSince1970: 2_000_000_000)
    let later = retry.addingTimeInterval(60)
    let nextDate = Mutex(retry)
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
      .failure(nextWake: .at(nextDate.withLock { $0 }))
    })
    let results = AsyncStream<(success: Bool, submissions: [Date])>.makeStream()
    var completions = results.stream.makeAsyncIterator()
    var expire: (@Sendable () -> Void)?
    func deliver(retryAt date: Date) async -> (success: Bool, submissions: [Date]) {
      nextDate.withLock { $0 = date }
      refresh.receive(installExpirationHandler: { expire = $0 },
        acknowledge: { results.continuation.yield(($0, scheduler.submissions)) })
      return await completions.next(isolation: #isolation)!
    }

    scheduler.rejectFirst = true
    let first = await deliver(retryAt: retry)
    precondition(!first.success && first.submissions == [retry], "Retry must submit before acknowledging failure")

    let repeated = await deliver(retryAt: retry)
    precondition(!repeated.success && repeated.submissions == [retry], "An unchanged retry date must coalesce")

    var expiredDuringLookup = false
    scheduler.lookup = {
      expiredDuringLookup = true
      expire?()
    }
    let expired = await deliver(retryAt: later)
    precondition(expiredDuringLookup && !expired.success && scheduler.submissions == [retry],
      "Expiration during lookup must prevent retry")

    scheduler.lookup = { refresh.revoke() }
    let revoked = await deliver(retryAt: later)
    scheduler.lookup = nil
    precondition(!revoked.success && scheduler.submissions == [retry] && scheduler.pending == nil,
      "Revocation during lookup must cancel the pending wake and prevent retry")
  }

  @MainActor static func cancelsPendingDemandBeforeCompletion() async throws {
    for success in [true, false] {
      let scheduler = Scheduler()
      let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
        success ? .success(nextWake: .cancel) : .failure(nextWake: .cancel)
      })
      let earliest = Date(timeIntervalSince1970: 2_000_000_000)
      try await refresh.request(earliestBeginDate: earliest)

      let lookupStarted = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
      scheduler.lookup = {
        await withCheckedContinuation { lookupStarted.continuation.yield($0) }
      }
      let inFlight = Task { try await refresh.request(earliestBeginDate: earliest.addingTimeInterval(60)) }
      var lookups = lookupStarted.stream.makeAsyncIterator()
      let finishLookup = await lookups.next()!
      scheduler.lookup = { preconditionFailure("Cancellation should not require a pending request lookup") }

      let results = AsyncStream<(success: Bool, pending: Date?)>.makeStream()
      refresh.receive(installExpirationHandler: { _ in },
        acknowledge: { results.continuation.yield(($0, scheduler.pending)) })
      var completions = results.stream.makeAsyncIterator()
      let completion = await completions.next()!
      precondition(completion.success == success && completion.pending == nil,
        "Either result must cancel demand before acknowledging")

      finishLookup.resume()
      try await inFlight.value
      precondition(scheduler.pending == nil && scheduler.submissions == [earliest],
        "A lookup already in flight must not rearm cancelled demand")
    }
  }

  @MainActor static func deliveryFencesForegroundExitLookup() async throws {
    let scheduler = Scheduler()
    let consumed = Date.distantPast
    let requested = Date(timeIntervalSince1970: 2_000_000_000)
    let worker = AsyncStream<CheckedContinuation<JournalBackgroundRefresh.Outcome, Never>>.makeStream()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
      await withCheckedContinuation { worker.continuation.yield($0) }
    }, onSystemExpiration: { _ in .at(requested.addingTimeInterval(60)) })
    try await refresh.request(earliestBeginDate: consumed)

    var expire: (@Sendable () -> Void)?
    let results = AsyncStream<(Bool, Date?)>.makeStream()
    scheduler.lookup = {
      scheduler.cancel()
      refresh.receive(installExpirationHandler: { expire = $0 }, acknowledge: {
        results.continuation.yield(($0, scheduler.pending))
      })
    }
    try await refresh.request(earliestBeginDate: requested)
    scheduler.lookup = nil
    var starts = worker.stream.makeAsyncIterator()
    let finish = await starts.next()!
    precondition(scheduler.pending == nil, "A consumed lookup must not submit during delivery")
    expire?()
    var completions = results.stream.makeAsyncIterator()
    let (success, pending) = await completions.next()!
    precondition(!success && pending == requested, "Expiration must rearm outstanding demand before acknowledging")
    finish.resume(returning: .unavailable)
  }

  @MainActor static func expirationFencesPendingLookup() async throws {
    let scheduler = Scheduler()
    let retry = Date(timeIntervalSince1970: 2_000_000_000)
    typealias Outcome = JournalBackgroundRefresh.Outcome
    let worker = AsyncStream<CheckedContinuation<Outcome, Never>>.makeStream()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { _ in
      await withCheckedContinuation { worker.continuation.yield($0) }
    }, onSystemExpiration: { context in
      precondition(context.cancellationReason == .systemExpiration)
      return .at(retry)
    })

    let lookupStarted = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    scheduler.lookup = {
      await withCheckedContinuation { lookupStarted.continuation.yield($0) }
    }
    let inFlight = Task { try await refresh.request(earliestBeginDate: retry.addingTimeInterval(60)) }
    var lookups = lookupStarted.stream.makeAsyncIterator()
    let finishLookup = await lookups.next()!

    let results = AsyncStream<(Bool, Date?)>.makeStream()
    var completions = results.stream.makeAsyncIterator()
    var expire: (@Sendable () -> Void)?
    func receive() {
      refresh.receive(installExpirationHandler: { expire = $0 }, acknowledge: {
        results.continuation.yield(($0, scheduler.pending))
      })
    }
    receive()
    var deliveries = worker.stream.makeAsyncIterator()
    let finishExpired = await deliveries.next()!
    expire?()
    let completion = await completions.next()!
    precondition(!completion.0 && completion.1 == retry, "Schedule the expiration retry before acknowledging")
    finishLookup.resume()
    try await inFlight.value
    precondition(scheduler.submissions == [retry], "A stale lookup cannot override the expiration retry")

    scheduler.lookup = nil
    receive()
    let finishRetry = await deliveries.next()!
    finishExpired.resume(returning: .failure(nextWake: .cancel))
    finishRetry.resume(returning: .success(nextWake: .at(retry)))
    let retried = await completions.next()!
    precondition(retried.0 && retried.1 == retry, "A retry can run before the expired executor retires")
  }
}
