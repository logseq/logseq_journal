import Foundation
import OSLog
import Synchronization

@MainActor protocol JournalBackgroundRefreshScheduling {
  func pendingEarliestBeginDate() async -> Date?
  func submit(earliestBeginDate: Date) throws
  func cancel()
}

final class JournalBackgroundRefreshRun: Sendable {
  enum CancellationReason: Sendable, Equatable {
    case systemExpiration
    case revoked
  }

  private struct Pending: Sendable {
    let acknowledge: @Sendable (Bool) -> Void
    var job: Task<Void, Never>?
  }

  private enum State: Sendable {
    case pending(Pending)
    case finished(CancellationReason?)
  }

  private let state: Mutex<State>

  var cancellationReason: CancellationReason? {
    state.withLock {
      guard case .finished(let reason) = $0 else { return nil }
      return reason
    }
  }

  init(acknowledge: @escaping @Sendable (Bool) -> Void) {
    state = Mutex(.pending(Pending(acknowledge: acknowledge)))
  }

  fileprivate func attach(_ job: Task<Void, Never>) {
    let attached = state.withLock {
      guard case .pending(var pending) = $0 else { return false }
      pending.job = job
      $0 = .pending(pending)
      return true
    }
    if !attached { job.cancel() }
  }

  func complete(success: Bool, beforeAcknowledging: () -> Void = {}) {
    guard let pending = takePending() else { return }
    beforeAcknowledging()
    pending.acknowledge(success)
  }

  func cancel(_ reason: CancellationReason, beforeAcknowledging: () -> Void = {}) {
    guard let pending = takePending(cancellationReason: reason) else { return }
    beforeAcknowledging()
    pending.job?.cancel()
    pending.acknowledge(false)
  }

  private func takePending(cancellationReason: CancellationReason? = nil) -> Pending? {
    state.withLock {
      guard case .pending(let pending) = $0 else { return nil }
      $0 = .finished(cancellationReason)
      return pending
    }
  }
}

@MainActor final class JournalBackgroundRefresh {
  enum Event: Sendable, Equatable {
    case triggered, revoked, busy, overloaded, unavailable
    case expired(elapsedMS: Int32, executorStartMS: Int32?, mainDelayMS: Int32)
    case invalidConfiguration, startupUnavailable, deliveryRejected
    case outcome(reason: Int32, delay: Int32)
    case submitted(earliestInSeconds: Int32), submissionFailed(code: Int32), registrationFailed, noWake
    case pendingOnReturn(earliestInSeconds: Int32?), keptPending(earliestInSeconds: Int32)
    case previousWakeDateMissing
    case refreshDenied, refreshRestricted
  }

  typealias Record = @MainActor @Sendable (UInt64, Event) -> Void

  struct TaskContext: Sendable {
    let taskID: UInt64

    fileprivate let run: JournalBackgroundRefreshRun
    fileprivate let record: Record

    @MainActor fileprivate func complete(_ success: Bool, _ event: Event, beforeAcknowledging: () -> Void = {}) {
      run.complete(success: success) {
        record(taskID, event)
        beforeAcknowledging()
      }
    }

    /// The winning cancellation reason, published before Swift task cancellation.
    /// It remains nil if normal completion wins.
    var cancellationReason: JournalBackgroundRefreshRun.CancellationReason? { run.cancellationReason }
  }

  enum WakeDecision: Sendable {
    case at(Date)
    case cancel
  }

  enum Outcome: Sendable {
    case success(nextWake: WakeDecision, event: Event = .outcome(reason: 1, delay: -1))
    case failure(nextWake: WakeDecision, event: Event = .unavailable)
    case unavailable
    case invalidConfiguration
  }

  /// The headless owner checks persisted eligibility, observes Swift task cancellation
  /// and returns once its work has retired. Cancellation handlers must return promptly.
  typealias Execute = @Sendable (TaskContext) async -> Outcome
  /// Returns the live delivery's wake decision. Nil leaves pending demand in place.
  typealias SystemExpiration = @MainActor (TaskContext) -> WakeDecision?

  private static let logger = Logger(subsystem: "com.logseq.journal", category: "background-refresh")
  private let scheduler: any JournalBackgroundRefreshScheduling
  private let execute: Execute?
  private let onSystemExpiration: SystemExpiration?
  private let record: Record
  private var demand = UUID() {
    didSet { submissionRetry?.cancel() }
  }
  private var submissionRetry: Task<Void, Never>?
  private var outstanding: Date?
  private var knownPending: Date?
  private var lastSubmission = UUID()
  private(set) var submissionFailure: (date: Date, error: any Error)?
  private(set) var cancellationGeneration = UUID()
  static let normalInterval: TimeInterval = 600
  private var executorCount = 0
  private var revoked = false
  private var lastTaskID: UInt64 = 0
  private var active: TaskContext?

  init(
    scheduler: any JournalBackgroundRefreshScheduling, execute: Execute? = nil,
    onSystemExpiration: SystemExpiration? = nil,
    record: @escaping Record = { _, _ in }
  ) {
    self.scheduler = scheduler
    self.execute = execute
    self.onSystemExpiration = onSystemExpiration
    self.record = record
  }

  /// Call after registration and when the owner has current eligibility. The date
  /// sets the earliest eligible start, while iOS decides when to deliver the wake.
  func request(earliestBeginDate: Date) async throws {
    guard !revoked, execute != nil else { return }
    try await reconcile(earliestBeginDate: earliestBeginDate)
  }

  func recordForegroundExit(_ event: Event) {
    record(0, event)
  }

  private func secondsUntil(_ date: Date) -> Int32 {
    Int32(clamping: Int64(date.timeIntervalSinceNow.rounded(.up)))
  }

  /// Observe the last request without changing demand or the scheduler's cached date.
  func observePendingWakeOnReturn() async {
    #if os(iOS)
    switch UIApplication.shared.backgroundRefreshStatus {
    case .denied: record(0, .refreshDenied)
    case .restricted: record(0, .refreshRestricted)
    case .available: break
    @unknown default: break
    }
    #endif
    guard knownPending != nil else { return }
    // A replacement can succeed under the same demand while this lookup is suspended.
    let revision = demand
    let submission = lastSubmission
    let pending = await scheduler.pendingEarliestBeginDate()
    guard demand == revision, lastSubmission == submission, !Task.isCancelled else { return }
    record(0, .pendingOnReturn(earliestInSeconds: pending.map(secondsUntil)))
  }

  private func observePendingDate(_ pending: Date?) {
    if let pending, let outstanding, pending <= outstanding {
      record(0, .keptPending(earliestInSeconds: secondsUntil(pending)))
    } else if pending == nil && knownPending != nil {
      record(0, .previousWakeDateMissing)
    }
    knownPending = pending
  }

  private func reconcile(
    earliestBeginDate: Date, beforeAcknowledging: Bool = false
  ) async throws {
    try Task.checkCancellation()
    let latest = UUID()
    demand = latest
    outstanding = min(outstanding ?? earliestBeginDate, earliestBeginDate)
    let pendingDate = await scheduler.pendingEarliestBeginDate()
    try Task.checkCancellation()
    guard demand == latest else { return }
    observePendingDate(pendingDate)
    do {
      try submitOutstanding(retryDelay: beforeAcknowledging ? nil : 1)
    } catch where beforeAcknowledging && canRetry(error) {
      // iOS may suspend us at acknowledgement. Give one transient failure
      // a bounded retry while expiration or revocation can still win.
      try await Task.sleep(for: .milliseconds(100))
      guard demand == latest else { return }
      try submitOutstanding()
    }
  }

  private func canRetry(_ error: any Error) -> Bool {
    #if os(iOS)
    if let error = error as? BGTaskScheduler.Error,
       error.code == .notPermitted || error.code == .unavailable { return false }
    #endif
    return true
  }

  private func retrySubmission(after seconds: Int) {
    // A rejected request cannot wake us. While the process can still run,
    // retry the same date, yielding to any newer lifecycle decision.
    let revision = demand
    submissionRetry = Task { [weak self, scheduler] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard self?.demand == revision else { return }
      let pending = await scheduler.pendingEarliestBeginDate()
      guard let self, self.demand == revision else { return }
      self.observePendingDate(pending)
      try? self.submitOutstanding(retryDelay: min(seconds * 2, 300))
    }
  }

  private func submitOutstanding(retryDelay: Int? = 1) throws {
    guard let date = outstanding else { return }
    if knownPending.map({ $0 > date }) ?? true {
      do {
        try scheduler.submit(earliestBeginDate: date)
        lastSubmission = UUID()
        knownPending = date
        let delay = max(0, date.timeIntervalSinceNow).rounded(.up)
        record(0, .submitted(earliestInSeconds: Int32(clamping: Int64(delay))))
      } catch {
        submissionFailure = (date, error)
        #if os(iOS)
        let code = (error as? BGTaskScheduler.Error).map { Int32(clamping: $0.code.rawValue) } ?? 0
        #else
        let code: Int32 = 0
        #endif
        record(0, .submissionFailed(code: code))
        Self.logger.error("Could not submit background refresh: \(String(describing: error))")
        if let retryDelay, canRetry(error) { retrySubmission(after: retryDelay) }
        throw error
      }
    }
    outstanding = nil
    submissionFailure = nil
  }

  private func cancelPendingDemand() {
    cancellationGeneration = UUID()
    demand = UUID()
    outstanding = nil
    knownPending = nil
    submissionFailure = nil
    scheduler.cancel()
  }

  private func scheduleBeforeAcknowledging(_ date: Date) {
    demand = UUID()
    outstanding = min(outstanding ?? date, date)
    try? submitOutstanding()
  }

  private func applySystemExpiration(_ context: TaskContext) {
    switch onSystemExpiration?(context) {
    case .at(let date):
      scheduleBeforeAcknowledging(date)
    case .cancel:
      cancelPendingDemand()
    case nil:
      break
    }
  }

  private func release(_ run: JournalBackgroundRefreshRun) {
    if active?.run === run { active = nil }
  }

  func confirmAuthentication(generation: UUID) {
    guard generation == cancellationGeneration else { return }
    revoked = false
  }

  func revoke() {
    revoked = true
    cancelPendingDemand()
    if let active {
      active.run.cancel(.revoked) { record(active.taskID, .revoked) }
    }
  }

  func receive(
    installExpirationHandler: (@escaping @Sendable () -> Void) -> Void,
    acknowledge: @escaping @Sendable (Bool) -> Void
  ) {
    let received = ContinuousClock.now
    lastTaskID += 1
    let run = JournalBackgroundRefreshRun(acknowledge: acknowledge)
    let context = TaskContext(taskID: lastTaskID, run: run, record: record)
    record(context.taskID, .triggered)
    demand = UUID()
    if let date = knownPending, date <= Date() { knownPending = nil }
    guard !revoked, let execute, active == nil else {
      installExpirationHandler {}
      context.complete(false, revoked ? .revoked : (execute == nil ? .unavailable : .busy))
      return
    }
    guard executorCount < 2 else {
      installExpirationHandler {}
      context.complete(false, .overloaded) {
        scheduleBeforeAcknowledging(Date(timeIntervalSinceNow: Self.normalInterval))
      }
      return
    }
    executorCount += 1
    active = context
    var executorStarted: ContinuousClock.Instant?
    let job = Task { [weak self] in
      defer {
        self?.executorCount -= 1
        self?.release(run)
      }
      guard !Task.isCancelled else { return }
      executorStarted = .now
      let (success, nextWake, event): (Bool, WakeDecision, Event)
      switch await execute(context) {
      case .success(let wake, let result): (success, nextWake, event) = (true, wake, result)
      case .failure(let wake, let result): (success, nextWake, event) = (false, wake, result)
      case .unavailable:
        context.complete(false, .unavailable)
        return
      case .invalidConfiguration:
        context.complete(false, .invalidConfiguration)
        return
      }
      switch nextWake {
      case .at(let nextDate):
        try? await self?.reconcile(earliestBeginDate: nextDate, beforeAcknowledging: true)
        context.complete(success, event)
      case .cancel:
        context.complete(success, event) {
          self?.cancelPendingDemand()
        }
      }
    }
    run.attach(job)
    let expire: @MainActor @Sendable (ContinuousClock.Instant) -> Void = { [weak self] callback in
      let handled = ContinuousClock.now
      run.cancel(.systemExpiration) {
        func milliseconds(_ duration: Duration) -> Int32 {
          Int32(clamping: Int64(duration / .milliseconds(1)))
        }
        // The executor may have started while the callback waited for the main actor.
        let start = executorStarted.flatMap { $0 <= callback ? milliseconds($0 - received) : nil }
        context.record(context.taskID, .expired(elapsedMS: milliseconds(callback - received),
          executorStartMS: start, mainDelayMS: milliseconds(handled - callback)))
        self?.applySystemExpiration(context)
        // iOS can resume us with the retry before the old executor retires.
        self?.release(run)
      }
    }
    installExpirationHandler {
      let callback = ContinuousClock.now
      if Thread.isMainThread {
        MainActor.assumeIsolated { expire(callback) }
      } else {
        Task { @MainActor in expire(callback) }
      }
    }
  }
}

#if os(iOS)
import BackgroundTasks
import UIKit

private struct JournalSystemBackgroundRefreshScheduler: JournalBackgroundRefreshScheduling {
  static let identifier = "com.logseq.journal.background-refresh"

  func pendingEarliestBeginDate() async -> Date? {
    let identifier = Self.identifier
    return await withCheckedContinuation { continuation in
      BGTaskScheduler.shared.getPendingTaskRequests { @Sendable requests in
        continuation.resume(returning: requests.first { $0.identifier == identifier }?.earliestBeginDate)
      }
    }
  }

  func submit(earliestBeginDate: Date) throws {
    let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
    request.earliestBeginDate = earliestBeginDate
    try BGTaskScheduler.shared.submit(request)
  }

  func cancel() {
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
  }
}

@MainActor final class JournalIOSApplicationDelegate: NSObject, UIApplicationDelegate {
  static let backgroundRefresh = JournalBackgroundRefresh(
    scheduler: JournalSystemBackgroundRefreshScheduler(), execute: { context in
      let outcome = await JournalBackgroundRuntime.execute(context)
      await JournalTimelineUnread.shared.finishBadgeUpdate()
      return outcome
    },
    onSystemExpiration: JournalBackgroundRuntime.expire, record: JournalBackgroundRuntime.record)

  private static let refreshRegistered = BGTaskScheduler.shared.register(
    forTaskWithIdentifier: JournalSystemBackgroundRefreshScheduler.identifier, using: .main
  ) { task in
    // The SDK does not mark BGTask Sendable. Installation runs on the scheduler's
    // main queue, and the delivery gate arbitrates the worker and expiration callbacks.
    nonisolated(unsafe) let deliveredTask = task
    MainActor.assumeIsolated {
      backgroundRefresh.receive(
        installExpirationHandler: { deliveredTask.expirationHandler = $0 },
        acknowledge: { success in
          JournalBackgroundRuntime.afterLogWrites { deliveredTask.setTaskCompleted(success: success) }
        })
    }
  }

  func application(
    _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if !Self.refreshRegistered {
      JournalBackgroundRuntime.record(0, .registrationFailed)
      Logger(subsystem: "com.logseq.journal", category: "background-refresh")
        .error("Could not register the Journal background refresh handler")
    }
    return true
  }
}
#endif
