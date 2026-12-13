import Foundation
import OSLog
import Synchronization

private typealias WakeupCallback = @convention(c) () -> Void
private typealias OutcomeCallback = @convention(c) (Int64, Int32, Int32, Int32) -> Void

/* Expiration can win after the outcome callback but before the executor consumes
   the outcome. Retain only outcomes newer than the latest delivery; each task has one. */
private let nativeOutcomeWakeSeconds = Mutex<[Int64: Int32]>([:])

@_silgen_name("journal_ocaml_background_start")
private func journalOCamlBackgroundStart(
  _ payload: UnsafePointer<CChar>?, _ length: Int32,
  _ wakeup: WakeupCallback, _ outcome: OutcomeCallback
) -> Int32
@_silgen_name("journal_ocaml_background_deliver")
private func journalOCamlBackgroundDeliver(_ taskID: Int64) -> Int32
@_silgen_name("journal_ocaml_background_expire")
private func journalOCamlBackgroundExpire(_ taskID: Int64) -> Int32
@_silgen_name("journal_ocaml_background_pump")
private func journalOCamlBackgroundPump()
@_silgen_name("journal_ocaml_background_wake_delay")
private func journalOCamlBackgroundWakeDelay() -> Int32

private let backgroundWakeup: WakeupCallback = {
  Task { @MainActor in journalOCamlBackgroundPump() }
}

private let backgroundOutcome: OutcomeCallback = { taskID, success, _, nextWakeSeconds in
  let wake = backgroundWakeDecision(seconds: nextWakeSeconds)
  nativeOutcomeWakeSeconds.withLock { $0[taskID] = nextWakeSeconds }
  let outcome: JournalBackgroundRefresh.Outcome = success != 0
    ? .success(nextWake: wake) : .failure(nextWake: wake)
  Task { @MainActor in JournalBackgroundRuntime.receive(taskID, outcome: outcome) }
}

private func backgroundWakeDecision(seconds: Int32) -> JournalBackgroundRefresh.WakeDecision {
  seconds < 0 ? .cancel : .at(Date(timeIntervalSinceNow: TimeInterval(seconds)))
}

/// Shares the foreground runtime's serialized host thread and worker configuration.
@MainActor enum JournalBackgroundRuntime {
  private static let logger = Logger(subsystem: "com.logseq.journal", category: "background-refresh")
  private static var started: Bool?
  private static var waiters: [Int64: CheckedContinuation<JournalBackgroundRefresh.Outcome, Never>] = [:]
  private static var acceptedTasks: Set<Int64> = []

  private static func startIfNeeded() -> Bool {
    if let started { return started }
    started = false
    guard let startup = try? JournalNativeServices.startupPayload() else { return false }
    #if os(iOS)
    let payload = JournalTimelineFilterPreferences(defaults: .standard).wrapStartup(startup)
    #else
    let payload = startup
    #endif
    guard let length = Int32(exactly: payload.count), length > 0 else { return false }
    let result = payload.withUnsafeBytes { bytes in
      journalOCamlBackgroundStart(
        bytes.baseAddress?.assumingMemoryBound(to: CChar.self), length, backgroundWakeup, backgroundOutcome)
    }
    guard result == 1 else {
      logger.error("Headless Journal startup unavailable with result \(result)")
      return false
    }
    started = true
    return true
  }

  static func execute(_ context: JournalBackgroundRefresh.TaskContext) async -> JournalBackgroundRefresh.Outcome {
    let unavailable = JournalBackgroundRefresh.Outcome.failure(nextWake: .cancel)
    guard let taskID = Int64(exactly: context.taskID), taskID > 0,
      !Task.isCancelled, startIfNeeded(), !Task.isCancelled
    else { return unavailable }

    return await withTaskCancellationHandler {
      await withCheckedContinuation { waiter in
        waiters[taskID] = waiter
        if journalOCamlBackgroundDeliver(taskID) != 1 {
          receive(taskID, outcome: unavailable)
        } else {
          acceptedTasks.insert(taskID)
          nativeOutcomeWakeSeconds.withLock { outcomes in
            let stale = outcomes.keys.filter { $0 < taskID }
            for staleID in stale { outcomes.removeValue(forKey: staleID) }
          }
        }
      }
    } onCancel: {
      // The adapter forwards expiration before cancelling this task. The
      // queued native outcome still retires that delivery.
      if context.cancellationReason != .systemExpiration {
        Task { @MainActor in receive(taskID, outcome: unavailable) }
      }
    }
  }

  static func expire(_ context: JournalBackgroundRefresh.TaskContext) -> JournalBackgroundRefresh.WakeDecision? {
    // The adapter's completion gate calls this once. The outcome can already
    // have consumed its waiter without reaching the adapter's completion path.
    guard context.cancellationReason == .systemExpiration,
      let taskID = Int64(exactly: context.taskID), acceptedTasks.contains(taskID)
    else { return nil }
    let seconds = journalOCamlBackgroundExpire(taskID)
    // JOURNAL_BACKGROUND_EXPIRATION_IGNORED in journal_background_bridge.h
    if seconds != -2 { return backgroundWakeDecision(seconds: seconds) }
    guard let outcomeSeconds = nativeOutcomeWakeSeconds.withLock({ $0[taskID] }) else { return nil }
    return backgroundWakeDecision(seconds: outcomeSeconds)
  }

  fileprivate static func receive(_ taskID: Int64, outcome: JournalBackgroundRefresh.Outcome) {
    waiters.removeValue(forKey: taskID)?.resume(returning: outcome)
  }

  static func requestOnForegroundExit(using refresh: JournalBackgroundRefresh) async throws {
    guard startIfNeeded() else { return }
    let delay = journalOCamlBackgroundWakeDelay()
    logger.debug("Foreground exit wake delay: \(delay)")
    guard delay > 0 else { return }
    try await refresh.request(earliestBeginDate: Date(timeIntervalSinceNow: TimeInterval(delay)))
  }
}
