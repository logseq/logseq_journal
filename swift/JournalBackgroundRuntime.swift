import Foundation
import OSLog

private typealias WakeupCallback = @convention(c) () -> Void
private typealias OutcomeCallback = @convention(c) (Int64, Int32, Int32, Int32) -> Void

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
#if os(iOS)
@_silgen_name("journal_ocaml_background_log")
private func journalOCamlBackgroundLog(
  _ directory: UnsafePointer<CChar>, _ taskID: Int64, _ code: Int32, _ detail: Int32,
  _ executorStartMS: Int32, _ mainDelayMS: Int32, _ lowPower: Int32, _ thermal: Int32,
  _ finished: WakeupCallback)

private let logWrites = DispatchGroup()
private let logWriteFinished: WakeupCallback = { logWrites.leave() }
#endif

private let backgroundWakeup: WakeupCallback = {
  Task { @MainActor in journalOCamlBackgroundPump() }
}

private let backgroundOutcome: OutcomeCallback = { taskID, success, reason, nextWakeSeconds in
  let wake = backgroundWakeDecision(seconds: nextWakeSeconds)
  let event = JournalBackgroundRefresh.Event.outcome(reason: reason, delay: nextWakeSeconds)
  let outcome: JournalBackgroundRefresh.Outcome = success != 0
    ? .success(nextWake: wake, event: event) : .failure(nextWake: wake, event: event)
  MainActor.assumeIsolated { JournalBackgroundRuntime.receive(taskID, outcome: outcome, seconds: nextWakeSeconds) }
}

private func backgroundWakeDecision(seconds: Int32) -> JournalBackgroundRefresh.WakeDecision {
  seconds < 0 ? .cancel : .at(Date(timeIntervalSinceNow: TimeInterval(seconds)))
}

@MainActor enum JournalBackgroundRuntime {
  #if os(iOS)
  private static let logDirectory = URL.applicationSupportDirectory.resolvingSymlinksInPath().path

  nonisolated static func afterLogWrites(_ acknowledge: @escaping @Sendable () -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      // iOS can suspend us at acknowledgement, but expiration also bounds cleanup.
      _ = logWrites.wait(timeout: .now() + .milliseconds(100))
      acknowledge()
    }
  }

  static func record(_ id: UInt64, _ event: JournalBackgroundRefresh.Event) {
    let code: Int32
    var detail: Int32 = -1
    var executorStartMS: Int32 = -1
    var mainDelayMS: Int32 = -1
    var device: ProcessInfo?
    switch event {
    case .triggered:
      code = -1
      device = .processInfo
    case .revoked: code = -2
    case .expired(let elapsed, let start, let delay):
      code = -3
      detail = elapsed
      executorStartMS = start ?? -1
      mainDelayMS = delay
      device = .processInfo
    case .busy: code = -4
    case .overloaded: code = -5
    case .unavailable: code = -6
    case .invalidConfiguration: code = -7
    case .startupUnavailable: code = -8
    case .deliveryRejected: code = -9
    case .submitted(let seconds):
      code = -10
      detail = seconds
    case .submissionFailed(let error):
      code = -11
      detail = error
    case .registrationFailed: code = -12
    case .noWake: code = -13
    case .pendingOnReturn(let seconds):
      code = seconds == nil ? -15 : -14
      detail = seconds ?? 0
      device = .processInfo
    case .keptPending(let seconds):
      code = -16
      detail = seconds
    case .previousWakeDateMissing: code = -17
    case .refreshDenied: code = -18
    case .refreshRestricted: code = -19
    case .outcome(let reason, let seconds):
      code = reason
      detail = seconds
    }
    let lowPower: Int32 = device.map { $0.isLowPowerModeEnabled ? 1 : 0 } ?? -1
    let thermal = device.map { Int32(clamping: $0.thermalState.rawValue) } ?? -1
    logWrites.enter()
    logDirectory.withCString {
      journalOCamlBackgroundLog($0, Int64(bitPattern: id), code, detail,
        executorStartMS, mainDelayMS, lowPower, thermal, logWriteFinished)
    }
  }
  #endif

  private static let logger = Logger(subsystem: "com.logseq.journal", category: "background-refresh")
  private static var started = false
  private enum Delivery {
    case notStarted(Int64, JournalBackgroundRefresh.WakeDecision?)
    case waiting(Int64, CheckedContinuation<JournalBackgroundRefresh.Outcome, Never>)
    case returned(Int64, Int32)
  }
  private static var delivery: Delivery?

  private enum Startup { case ready, unavailable, invalidConfiguration }

  private static func startIfNeeded() -> Startup {
    if started { return .ready }
    let startup: Data
    do { startup = try JournalNativeServices.startupPayload() }
    catch {
      logger.error("Headless Journal startup payload unavailable: \(String(describing: error))")
      return error is CocoaError ? .unavailable : .invalidConfiguration
    }
    #if os(iOS)
    let payload = JournalTimelineFilterPreferences(defaults: .standard).wrapStartup(startup)
    #else
    let payload = startup
    #endif
    guard let length = Int32(exactly: payload.count), length > 0 else { return .invalidConfiguration }
    let result = payload.withUnsafeBytes { bytes in
      journalOCamlBackgroundStart(
        bytes.baseAddress?.assumingMemoryBound(to: CChar.self), length, backgroundWakeup, backgroundOutcome)
    }
    guard result == 1 else {
      logger.error("Headless Journal startup unavailable with result \(result)")
      return result == -3 ? .unavailable : .invalidConfiguration
    }
    started = true
    return .ready
  }

  static func execute(_ context: JournalBackgroundRefresh.TaskContext) async -> JournalBackgroundRefresh.Outcome {
    guard let taskID = Int64(exactly: context.taskID), taskID > 0,
      !Task.isCancelled else { return .unavailable }
    switch startIfNeeded() {
    case .invalidConfiguration:
      delivery = .notStarted(taskID, nil)
      return .invalidConfiguration
    case .unavailable:
      let wake = JournalBackgroundRefresh.WakeDecision.at(Date(timeIntervalSinceNow: JournalBackgroundRefresh.normalInterval))
      delivery = .notStarted(taskID, wake)
      return .failure(nextWake: wake, event: .startupUnavailable)
    case .ready: break
    }

    return await withTaskCancellationHandler {
      await withCheckedContinuation { waiter in
        if case .waiting = delivery {
          waiter.resume(returning: .unavailable)
          return
        }
        delivery = .waiting(taskID, waiter)
        if journalOCamlBackgroundDeliver(taskID) != 1 {
          logger.error("Headless delivery rejected: \(taskID)")
          delivery = nil
          waiter.resume(returning: .failure(nextWake: .cancel, event: .deliveryRejected))
        }
      }
    } onCancel: {
      Task { @MainActor in retire(taskID) }
    }
  }

  private static func retire(_ taskID: Int64) {
    switch delivery {
    case .waiting(taskID, let waiter):
      delivery = nil
      waiter.resume(returning: .failure(nextWake: .cancel))
    case .returned(taskID, _):
      delivery = nil
    default: break
    }
  }

  static func expire(_ context: JournalBackgroundRefresh.TaskContext) -> JournalBackgroundRefresh.WakeDecision? {
    guard context.cancellationReason == .systemExpiration,
      let taskID = Int64(exactly: context.taskID) else { return nil }
    let buffered: Int32?
    switch delivery {
    case .notStarted(taskID, let wake):
      delivery = nil
      return wake
    case .waiting(taskID, _): buffered = nil
    case .returned(taskID, let wake): buffered = wake
    default:
      switch startIfNeeded() {
      case .invalidConfiguration: return nil
      case .unavailable: return .at(Date(timeIntervalSinceNow: JournalBackgroundRefresh.normalInterval))
      case .ready: break
      }
      let delay = journalOCamlBackgroundWakeDelay()
      return delay > 0 ? backgroundWakeDecision(seconds: delay) : nil
    }
    let seconds = journalOCamlBackgroundExpire(taskID)
    retire(taskID)
    return seconds == -2 ? buffered.map(backgroundWakeDecision) : backgroundWakeDecision(seconds: seconds)
  }

  fileprivate static func receive(_ taskID: Int64, outcome: JournalBackgroundRefresh.Outcome,
    seconds: Int32) {
    guard case .waiting(taskID, let waiter) = delivery else { return }
    delivery = .returned(taskID, seconds)
    waiter.resume(returning: outcome)
  }

  static func requestOnForegroundExit(using refresh: JournalBackgroundRefresh) async throws {
    switch startIfNeeded() {
    case .invalidConfiguration:
      refresh.recordForegroundExit(.invalidConfiguration)
      return
    case .unavailable:
      refresh.recordForegroundExit(.startupUnavailable)
      return
    case .ready: break
    }
    let delay = journalOCamlBackgroundWakeDelay()
    logger.debug("Foreground exit wake delay: \(delay)")
    guard delay > 0 else {
      refresh.recordForegroundExit(.noWake)
      return
    }
    try await refresh.request(earliestBeginDate: Date(timeIntervalSinceNow: TimeInterval(delay)))
  }
}
