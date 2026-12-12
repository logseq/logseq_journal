import Foundation
import OSLog
import Synchronization

@MainActor protocol JournalBackgroundRefreshScheduling {
  func pendingEarliestBeginDate() async -> Date?
  func submit(earliestBeginDate: Date) throws
  func cancel()
}

/// Shares a single completion between the worker and the OS expiration callback.
final class JournalBackgroundRefreshRun: Sendable {
  private struct Pending: Sendable {
    let acknowledge: @Sendable (Bool) -> Void
    var job: Task<Void, Never>?
  }

  private let pending: Mutex<Pending?>

  init(acknowledge: @escaping @Sendable (Bool) -> Void) {
    pending = Mutex(Pending(acknowledge: acknowledge))
  }

  fileprivate func attach(_ job: Task<Void, Never>) {
    let attached = pending.withLock { state in
      guard state != nil else { return false }
      state?.job = job
      return true
    }
    if !attached { job.cancel() }
  }

  func complete(success: Bool, beforeAcknowledging: () -> Void = {}) {
    guard let state = takePending() else { return }
    beforeAcknowledging()
    state.acknowledge(success)
  }

  func expire() {
    guard let state = takePending() else { return }
    state.job?.cancel()
    state.acknowledge(false)
  }

  private func takePending() -> Pending? {
    pending.withLock { state in
      let previous = state
      state = nil
      return previous
    }
  }
}

@MainActor final class JournalBackgroundRefresh {
  struct TaskContext: Sendable {
    /// This delivery's identity within the current app process.
    let taskID: UInt64
  }

  enum WakeDecision: Sendable {
    case at(Date)
    case cancel
  }

  enum Outcome: Sendable {
    case success(nextWake: WakeDecision)
    case failure(nextWake: WakeDecision)
  }

  /// The headless owner checks persisted eligibility, observes Swift task cancellation
  /// and returns once its work has retired. Cancellation handlers must return promptly.
  typealias Execute = @Sendable (TaskContext) async -> Outcome

  private static let logger = Logger(subsystem: "com.logseq.journal", category: "background-refresh")
  private let scheduler: any JournalBackgroundRefreshScheduling
  private let execute: Execute?
  private var demand = UUID()
  private var revoked = false
  private var lastTaskID: UInt64 = 0
  private var activeRun: JournalBackgroundRefreshRun?

  init(scheduler: any JournalBackgroundRefreshScheduling, execute: Execute? = nil) {
    self.scheduler = scheduler
    self.execute = execute
  }

  /// Call after registration and when the owner has current eligibility. The date
  /// sets the earliest eligible start, while iOS decides when to deliver the wake.
  func request(earliestBeginDate: Date) async throws {
    guard execute != nil else { return }
    try await reconcile(earliestBeginDate: earliestBeginDate)
  }

  private func reconcile(
    earliestBeginDate: Date, completing completion: (run: JournalBackgroundRefreshRun, success: Bool)? = nil
  ) async throws {
    try Task.checkCancellation()
    let latest = UUID()
    demand = latest
    let pendingDate = await scheduler.pendingEarliestBeginDate()
    try Task.checkCancellation()
    guard demand == latest else { return }
    func submitIfNeeded() throws {
      if pendingDate != earliestBeginDate {
        try scheduler.submit(earliestBeginDate: earliestBeginDate)
      }
    }
    if let (run, success) = completion {
      // Win the completion race before submitting, then submit before iOS can suspend us.
      run.complete(success: success) {
        do { try submitIfNeeded() }
        catch { Self.logger.error("Could not submit the next background refresh: \(error.localizedDescription)") }
      }
    } else {
      try submitIfNeeded()
      revoked = false
    }
  }

  private func cancelPendingDemand() {
    demand = UUID()
    scheduler.cancel()
  }

  func revoke() {
    revoked = true
    cancelPendingDemand()
    activeRun?.expire()
  }

  func receive(
    installExpirationHandler: (@escaping @Sendable () -> Void) -> Void,
    acknowledge: @escaping @Sendable (Bool) -> Void
  ) {
    lastTaskID += 1
    let context = TaskContext(taskID: lastTaskID)
    let run = JournalBackgroundRefreshRun(acknowledge: acknowledge)
    installExpirationHandler { run.expire() }
    guard !revoked, let execute, activeRun == nil else {
      run.complete(success: false)
      return
    }
    activeRun = run
    let job = Task { [weak self] in
      defer { self?.activeRun = nil }
      guard !Task.isCancelled else { return }
      let (success, nextWake) = switch await execute(context) {
      case .success(let wake): (true, wake)
      case .failure(let wake): (false, wake)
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
  // Supply the headless owner here once available. Until then, scheduling is dormant.
  static let backgroundRefresh = JournalBackgroundRefresh(scheduler: JournalSystemBackgroundRefreshScheduler())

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
