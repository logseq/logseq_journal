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
@_silgen_name("fixture_set_expiration_delay")
private func setExpirationDelay(_ delay: Int32)
@_silgen_name("journal_ocaml_background_pump")
private func pumpNativeOutcomes()

@_silgen_name("fixture_fail_start")
private func failStart()

enum JournalNativeServices {
  @MainActor static var invalid = false
  @MainActor static func startupPayload() throws -> Data { invalid ? Data() : Data("LDB1".utf8) }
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
    case "expiration": try await terminalRace(.expire(delay: 317))
    case "expiration-cancels": try await terminalRace(.expire(delay: -1))
    case "stale": try await terminalRace(.stale)
    case "consumed-stale": try await terminalRace(.consumedStale)
    case "revocation": try await terminalRace(.revoke)
    case "completed": try await terminalRace(.complete)
    case "undelivered":
      await expireDuringFailedStartupReturn()
      expireBeforeDelivery()
    default: preconditionFailure("Expected a background runtime test scenario")
    }
  }

  private static func outcomesAndSceneExit() async throws {
    let scheduler = Scheduler()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: JournalBackgroundRuntime.execute)
    precondition(starts() == 0)
    failStart()
    try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
    precondition(starts() == 1 && scheduler.pending == nil)
    let coldScheduler = Scheduler()
    let coldRefresh = JournalBackgroundRefresh(scheduler: coldScheduler, execute: JournalBackgroundRuntime.execute)
    failStart()
    let cold = AsyncStream<Bool>.makeStream()
    let beforeCold = Date()
    coldRefresh.receive(installExpirationHandler: { _ in }, acknowledge: { cold.continuation.yield($0) })
    var coldResults = cold.stream.makeAsyncIterator()
    let coldResult = await coldResults.next()
    precondition(coldResult == false && coldScheduler.pending != nil, "Consumed cold wake lost")
    assertDate(coldScheduler.pending!, delay: 600, since: beforeCold)
    let existing = Date(timeIntervalSinceNow: 500)
    try await refresh.request(earliestBeginDate: existing)
    failStart()
    let failed = AsyncStream<Bool>.makeStream()
    refresh.receive(installExpirationHandler: { _ in }, acknowledge: { failed.continuation.yield($0) })
    var failures = failed.stream.makeAsyncIterator()
    let startupResult = await failures.next()
    precondition(startupResult == false && starts() == 3 && delivered() == 0)
    precondition(scheduler.pending == existing, "Unavailable startup cancelled existing demand")
    let initialDelay: Int32 = 431
    setWakeDelay(initialDelay)
    let before = Date()
    try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
    precondition(starts() == 4 && scheduler.pending != nil, "Startup failure was cached")
    let initial = scheduler.submissions.last!
    assertDate(initial, delay: initialDelay, since: before)
    setWakeDelay(-1)
    try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
    precondition(scheduler.submissions == [existing, initial] && scheduler.pending == initial)

    let results = AsyncStream<Bool>.makeStream()
    var completions = results.stream.makeAsyncIterator()
    func receive() {
      refresh.receive(installExpirationHandler: { _ in }, acknowledge: { results.continuation.yield($0) })
    }
    for (taskID, success, delay) in [(Int64(2), Int32(1), Int32(317)), (3, 0, 129), (4, 1, -1)] {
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

    try await refresh.request(earliestBeginDate: initial)
    rejectDelivery()
    receive()
    let rejected = await completions.next()
    precondition(delivered() == 5 && rejected == false && scheduler.pending == nil)
    precondition(starts() == 4)
  }

  private enum TerminalSignal {
    case expire(delay: Int32)
    case stale
    case consumedStale
    case revoke
    case complete
  }

  private static func terminalRace(_ signal: TerminalSignal) async throws {
    let scheduler = Scheduler()
    let completions = Mutex<[(success: Bool, pending: Date?)]>([])
    let contexts = AsyncStream<JournalBackgroundRefresh.TaskContext>.makeStream()
    let retirements = AsyncStream<Void>.makeStream()
    let holdOutcomeReturn = Mutex(false)
    let outcomeConsumed = Mutex(false)
    var events: [JournalBackgroundRefresh.Event] = []
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
      contexts.continuation.yield(context)
      let result = await JournalBackgroundRuntime.execute(context)
      retirements.continuation.yield(())
      if case .consumedStale = signal {
        outcomeConsumed.withLock { $0 = true }
        while !holdOutcomeReturn.withLock({ $0 }) { await Task.yield() }
      }
      return result
    }, onSystemExpiration: JournalBackgroundRuntime.expire, record: { id, event in
      if id == 1 { events.append(event) }
    })
    let initial = Date(timeIntervalSinceNow: 900)
    try await refresh.request(earliestBeginDate: initial)
    var expire: (@Sendable () -> Void)?
    refresh.receive(installExpirationHandler: { expire = $0 },
      acknowledge: { success in
        let pending = MainActor.assumeIsolated { scheduler.pending }
        completions.withLock { $0.append((success, pending)) }
      })
    await waitUntil { delivered() == 1 }
    var deliveries = contexts.stream.makeAsyncIterator()
    let context = await deliveries.next()!
    var retire = retirements.stream.makeAsyncIterator()
    switch signal {
    case .expire(let delay):
      setExpirationDelay(delay)
      let before = Date()
      expire?()
      let result = completions.withLock { $0.first! }
      precondition(!result.success && expires() == 1 && expired() == 1)
      if delay >= 0 {
        assertDate(result.pending!, delay: delay, since: before)
        precondition(scheduler.submissions == [initial, result.pending!])
      } else {
        precondition(result.pending == nil && scheduler.submissions == [initial])
      }
      queueOutcome(1, 0, delay)
    case .stale:
      queueOutcome(1, 1, 317)
      let before = Date()
      pumpNativeOutcomes()
      queueOutcome(1, 0, -1)
      pumpNativeOutcomes()
      expire?()
      let result = completions.withLock { $0.first! }
      precondition(expires() == 1 && expired() == 1)
      assertDate(result.pending!, delay: 317, since: before)
      precondition(scheduler.submissions == [initial, result.pending!])
    case .consumedStale:
      queueOutcome(1, 1, 317)
      pumpNativeOutcomes()
      await waitUntil { outcomeConsumed.withLock { $0 } }
      let before = Date()
      expire?()
      precondition(expires() == 1 && expired() == 1)
      precondition(scheduler.submissions.count == 2)
      assertDate(scheduler.submissions[1], delay: 317, since: before)
      holdOutcomeReturn.withLock { $0 = true }
    case .revoke:
      refresh.revoke()
      expire?()
      precondition(expires() == 0 && scheduler.submissions == [initial])
      precondition(completions.withLock { $0.first?.pending } == nil)
      setWakeDelay(600)
      try await JournalBackgroundRuntime.requestOnForegroundExit(using: refresh)
      precondition(scheduler.pending == nil, "Exit rearmed revoked scope while manager unavailable")
      queueOutcome(1, 1, 317)
    case .complete:
      queueOutcome(1, 1, 317)
      await waitUntil { completions.withLock { !$0.isEmpty } }
      expire?()
      precondition(expires() == 0 && context.cancellationReason == nil)
    }
    _ = await retire.next()

    let expirationCount = expires()
    let submissions = scheduler.submissions
    expire?()
    let beforeLateOutcome = pumps()
    queueOutcome(1, 1, 317)
    await waitUntil { pumps() > beforeLateOutcome }
    precondition(expires() == expirationCount && scheduler.submissions == submissions)
    let success = if case .complete = signal { true } else { false }
    precondition(completions.withLock { $0.map(\.success) } == [success])
    let expected: JournalBackgroundRefresh.Event
    switch signal {
    case .complete: expected = .outcome(reason: 1, delay: 317)
    case .revoke: expected = .revoked
    default:
      guard case .expired(let elapsed, let executorStart?, let mainDelay) = events.last else {
        preconditionFailure("The delivered task must report expiration timing")
      }
      precondition(executorStart >= 0 && executorStart <= elapsed && mainDelay >= 0)
      expected = .expired(elapsedMS: elapsed, executorStartMS: executorStart, mainDelayMS: mainDelay)
    }
    precondition(events == [.triggered, expected], "A late outcome must not replace the winning result")
  }

  private static func expireDuringFailedStartupReturn() async {
    let scheduler = Scheduler()
    let gate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: { context in
      let result = await JournalBackgroundRuntime.execute(context)
      await withCheckedContinuation { gate.continuation.yield($0) }
      return result
    }, onSystemExpiration: JournalBackgroundRuntime.expire)
    failStart()
    var expire: (@Sendable () -> Void)?
    refresh.receive(installExpirationHandler: { expire = $0 }, acknowledge: { precondition(!$0) })
    var returns = gate.stream.makeAsyncIterator()
    let resume = await returns.next()!
    expire?()
    precondition(starts() == 1 && scheduler.pending != nil, "Expiration retried startup instead of preserving demand")
    resume.resume()
  }

  private static func expireBeforeDelivery() {
    let previousStarts = starts()
    let scheduler = Scheduler()
    let refresh = JournalBackgroundRefresh(scheduler: scheduler, execute: JournalBackgroundRuntime.execute,
      onSystemExpiration: JournalBackgroundRuntime.expire)
    JournalNativeServices.invalid = true
    let invalid = JournalBackgroundRefresh(scheduler: scheduler, execute: JournalBackgroundRuntime.execute,
      onSystemExpiration: JournalBackgroundRuntime.expire)
    invalid.receive(installExpirationHandler: { $0() }, acknowledge: { precondition(!$0) })
    precondition(starts() == previousStarts && scheduler.pending == nil)
    JournalNativeServices.invalid = false
    failStart()
    let early = Mutex<[Bool]>([])
    refresh.receive(installExpirationHandler: { $0() }, acknowledge: { result in early.withLock { $0.append(result) } })
    precondition(early.withLock { $0 } == [false] && scheduler.pending != nil, "Early cold expiration lost demand")
    setWakeDelay(431)
    let before = Date()
    let completions = Mutex<[Bool]>([])
    refresh.receive(installExpirationHandler: { handler in
      handler()
      handler()
    }, acknowledge: { success in completions.withLock { $0.append(success) } })
    precondition(starts() == previousStarts + 2 && delivered() == 0 && expires() == 0)
    precondition(scheduler.submissions.count == 2 && completions.withLock { $0 } == [false])
    assertDate(scheduler.submissions[1], delay: 431, since: before)
  }

  private static func assertDate(_ date: Date, delay: Int32, since before: Date) {
    precondition(date >= before.addingTimeInterval(TimeInterval(delay)))
    precondition(date <= Date().addingTimeInterval(TimeInterval(delay)))
  }

  private static func waitUntil(_ predicate: () -> Bool) async {
    while !predicate() { await Task.yield() }
  }
}
