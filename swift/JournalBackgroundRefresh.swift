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
  struct TaskContext: Sendable {
    let taskID: UInt64

    fileprivate let run: JournalBackgroundRefreshRun

    /// The winning cancellation reason, published before Swift task cancellation.
    /// It remains nil if normal completion wins.
    var cancellationReason: JournalBackgroundRefreshRun.CancellationReason? { run.cancellationReason }
  }

  enum WakeDecision: Sendable {
    case at(Date)
    case cancel
  }

  enum Outcome: Sendable {
    case success(nextWake: WakeDecision)
    case failure(nextWake: WakeDecision)
    case unavailable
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
  private var demand = UUID()
  private var outstanding: Date?
  private var knownPending: Date?
  private(set) var submissionFailure: (date: Date, error: any Error)?
  private(set) var cancellationGeneration = UUID()
  static let normalInterval: TimeInterval = 600
  private var executorCount = 0
  private var revoked = false
  private var lastTaskID: UInt64 = 0
  private var activeRun: JournalBackgroundRefreshRun?

  init(
    scheduler: any JournalBackgroundRefreshScheduling, execute: Execute? = nil,
    onSystemExpiration: SystemExpiration? = nil
  ) {
    self.scheduler = scheduler
    self.execute = execute
    self.onSystemExpiration = onSystemExpiration
  }

  /// Call after registration and when the owner has current eligibility. The date
  /// sets the earliest eligible start, while iOS decides when to deliver the wake.
  func request(earliestBeginDate: Date) async throws {
    guard !revoked, execute != nil else { return }
    try await reconcile(earliestBeginDate: earliestBeginDate)
  }

  private func reconcile(
    earliestBeginDate: Date, completing completion: (run: JournalBackgroundRefreshRun, success: Bool)? = nil
  ) async throws {
    try Task.checkCancellation()
    let latest = UUID()
    demand = latest
    outstanding = min(outstanding ?? earliestBeginDate, earliestBeginDate)
    let pendingDate = await scheduler.pendingEarliestBeginDate()
    try Task.checkCancellation()
    guard demand == latest else { return }
    knownPending = pendingDate
    if let (run, success) = completion {
      run.complete(success: success) { try? submitOutstanding() }
    } else {
      try submitOutstanding()
    }
  }

  private func submitOutstanding() throws {
    guard let date = outstanding else { return }
    if knownPending.map({ $0 > date }) ?? true {
      do {
        try scheduler.submit(earliestBeginDate: date)
        knownPending = date
      } catch {
        submissionFailure = (date, error)
        Self.logger.error("Could not submit background refresh: \(String(describing: error))")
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
    if activeRun === run { activeRun = nil }
  }

  func confirmAuthentication(generation: UUID) {
    guard generation == cancellationGeneration else { return }
    revoked = false
  }

  func revoke() {
    revoked = true
    cancelPendingDemand()
    activeRun?.cancel(.revoked)
  }

  func receive(
    installExpirationHandler: (@escaping @Sendable () -> Void) -> Void,
    acknowledge: @escaping @Sendable (Bool) -> Void
  ) {
    lastTaskID += 1
    let run = JournalBackgroundRefreshRun(acknowledge: acknowledge)
    let context = TaskContext(taskID: lastTaskID, run: run)
    demand = UUID()
    if let date = knownPending, date <= Date() { knownPending = nil }
    guard !revoked, let execute, activeRun == nil else {
      installExpirationHandler {}
      run.complete(success: false)
      return
    }
    guard executorCount < 2 else {
      installExpirationHandler {}
      run.complete(success: false) {
        scheduleBeforeAcknowledging(Date(timeIntervalSinceNow: Self.normalInterval))
      }
      return
    }
    executorCount += 1
    activeRun = run
    let job = Task { [weak self] in
      defer {
        self?.executorCount -= 1
        self?.release(run)
      }
      guard !Task.isCancelled else { return }
      let (success, nextWake): (Bool, WakeDecision)
      switch await execute(context) {
      case .success(let wake): (success, nextWake) = (true, wake)
      case .failure(let wake): (success, nextWake) = (false, wake)
      case .unavailable:
        run.complete(success: false)
        return
      }
      switch nextWake {
      case .at(let nextDate):
        try? await self?.reconcile(earliestBeginDate: nextDate, completing: (run, success))
        run.complete(success: success)
      case .cancel:
        run.complete(success: success) {
          self?.cancelPendingDemand()
        }
      }
    }
    run.attach(job)
    let expire: @MainActor @Sendable () -> Void = { [weak self] in
      run.cancel(.systemExpiration) {
        self?.applySystemExpiration(context)
        // iOS can resume us with the retry before the old executor retires.
        self?.release(run)
      }
    }
    installExpirationHandler {
      if Thread.isMainThread {
        MainActor.assumeIsolated { expire() }
      } else {
        Task { @MainActor in expire() }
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
    onSystemExpiration: JournalBackgroundRuntime.expire)

  private static let refreshRegistered = BGTaskScheduler.shared.register(
    forTaskWithIdentifier: JournalSystemBackgroundRefreshScheduler.identifier, using: .main
  ) { task in
    // The SDK does not mark BGTask Sendable. Installation runs on the scheduler's
    // main queue, and the delivery gate arbitrates the worker and expiration callbacks.
    nonisolated(unsafe) let deliveredTask = task
    MainActor.assumeIsolated {
      backgroundRefresh.receive(
        installExpirationHandler: { deliveredTask.expirationHandler = $0 },
        acknowledge: { deliveredTask.setTaskCompleted(success: $0) })
    }
  }

  func application(
    _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if !Self.refreshRegistered {
      Logger(subsystem: "com.logseq.journal", category: "background-refresh")
        .error("Could not register the Journal background refresh handler")
    }
    return true
  }
}
#endif
