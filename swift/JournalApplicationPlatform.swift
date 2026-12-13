import Foundation
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor enum JournalClipboard {
  static func write(_ text: String) -> Bool {
    #if os(iOS)
    UIPasteboard.general.string = text
    return true
    #elseif os(macOS)
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(text, forType: .string)
    #else
    return false
    #endif
  }
}

/// Terminal prepare-to-terminate exchange, mirroring `BonsaiApplicationShutdown`:
/// the host pushes the event, then completes once OCaml's termination-ready
/// request has been answered, the timeout elapses, or the exchange is cancelled.
@MainActor final class JournalApplicationShutdown {
  enum Outcome: Equatable, Sendable {
    case completed, timedOut, cancelled
  }
  private var outcome: Outcome?
  private var waiters: [CheckedContinuation<Outcome, Never>] = []
  private var timer: Task<Void, Never>?

  init(deadline: ContinuousClock.Instant) {
    timer = Task { [weak self] in
      do { try await ContinuousClock().sleep(until: deadline) } catch { return }
      self?.stop(.timedOut)
    }
  }

  var result: Outcome {
    get async {
      await withTaskCancellationHandler {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiters.append($0) }
      } onCancel: {
        Task { @MainActor [weak self] in self?.stop(.cancelled) }
      }
    }
  }

  func complete() { stop(.completed) }
  func cancel() { stop(.cancelled) }

  private func stop(_ reason: Outcome) {
    guard outcome == nil else { return }
    outcome = reason
    timer?.cancel()
    timer = nil
    for waiter in waiters { waiter.resume(returning: reason) }
    waiters.removeAll()
  }
}

@Observable @MainActor final class JournalStartupClock {
  enum Phase { case waitingBeforeDeadline, slow, pickerRequested, finished }

  #if os(iOS)
  private(set) var layout = JournalGraphInitialPresentation()

  func invalidateLayout() {
    guard phase != .finished else { return }
    layout = JournalGraphInitialPresentation()
  }

  func ready(page: String, nonce: UUID) {
    guard phase != .pickerRequested, phase != .finished else { return }
    layout.ready(page: page, nonce: nonce)
  }
  #endif

  func requestPicker() {
    guard phase == .slow else { return }
    phase = .pickerRequested
  }

  private var managerPickerSent = false

  func deliverManagerPicker(_ send: () -> Bool) {
    guard phase == .pickerRequested, !managerPickerSent else { return }
    managerPickerSent = true
    if !send() { managerPickerSent = false }
  }

  func deliverPicker(_ open: () -> Void) {
    guard phase == .pickerRequested else { return }
    open()
  }
  private(set) var phase = Phase.waitingBeforeDeadline
  @ObservationIgnored private var task: Task<Void, Never>?

  func begin(after delay: Duration = .seconds(5)) {
    guard phase == .waitingBeforeDeadline, task == nil else { return }
    let deadline = ContinuousClock.now.advanced(by: delay)
    task = Task { [weak self] in
      do { try await ContinuousClock().sleep(until: deadline) } catch { return }
      guard let self, phase == .waitingBeforeDeadline else { return }
      phase = .slow
    }
  }

  func finish() {
    guard phase != .finished else { return }
    task?.cancel()
    task = nil
    phase = .finished
  }
}

/// Connects native services to one OCaml runtime without owning graph state.
@Observable @MainActor final class JournalApplicationPlatform {
  let startupClock = JournalStartupClock()
  private(set) var authenticationRequired = false
  private(set) var localAccountAvailable: Bool?
  private(set) var accountIssue: JournalAccountIssue?
  @ObservationIgnored private var accountAuthenticationPresented = false
  @ObservationIgnored private let services: JournalPlatformServices
  @ObservationIgnored private let revokeBackgroundRefresh: () -> Void
  @ObservationIgnored private weak var runtime: JournalRuntime?
  @ObservationIgnored private var connection = UUID()
  @ObservationIgnored private var refresh: Task<Void, Never>?
  @ObservationIgnored private var onlineWaiter: CheckedContinuation<Void, Error>?
  @ObservationIgnored private var startupScope = JournalPlatformWire.StartupScope.initial
  @ObservationIgnored private var signInScope: JournalPlatformWire.StartupScope?
  @ObservationIgnored private var pending = JournalPlatformEvents()
  @ObservationIgnored private var authListener: NSObjectProtocol?
  @ObservationIgnored private var shutdown: JournalApplicationShutdown?
  @ObservationIgnored private var lastEnvironment: JournalEnvironmentSample?
  @ObservationIgnored private(set) var connected = false
  /// Test observation hooks (apple-tests): every decoded LJP2 request and
  /// each connect/disconnect transition, in delivery order on the main actor.
  @ObservationIgnored var requestObserver: ((JournalPlatformWire.Request) -> Void)?
  @ObservationIgnored var connectionObserver: ((Bool) -> Void)?

  init(services: JournalPlatformServices, revokeBackgroundRefresh: @escaping () -> Void = {}) {
    self.services = services
    self.revokeBackgroundRefresh = revokeBackgroundRefresh
  }

  /// Attaches the platform to a started runtime; mirrors the old bridge's
  /// `connected` closure.
  func connect(to runtime: JournalRuntime) {
    disconnect()
    self.runtime = runtime
    connected = true
    pending.connect()
    connectionObserver?(true)
    observeAuthentication()
    // Re-deliver the latest environment sample after a reconnect.
    let environment = lastEnvironment
    lastEnvironment = nil
    if let environment { pushEnvironment(environment) }
    deliverEvents()
  }

  func disconnect() {
    guard connected || runtime != nil else { return }
    if let authListener { NotificationCenter.default.removeObserver(authListener) }
    authListener = nil
    connection = UUID()
    #if os(iOS)
    if startupClock.phase == .pickerRequested { startupClock.finish() }
    startupClock.invalidateLayout()
    #endif
    refresh?.cancel()
    refresh = nil
    shutdown?.cancel()
    shutdown = nil
    pending.disconnect()
    connectionObserver?(false)
    connected = false
    runtime = nil
    onlineWaiter?.resume(throwing:CancellationError()); onlineWaiter=nil
    startupScope = .initial; signInScope=nil
    services.invalidateConnection()
  }

  /// Pushes prepare-to-terminate and resolves once the termination-ready
  /// request round-trips, the timeout passes, or the exchange is cancelled.
  func beginShutdown() -> JournalApplicationShutdown? {
    guard connected, let runtime else { return nil }
    refresh?.cancel()
    pending.beginShutdown()
    let exchange = JournalApplicationShutdown(deadline: .now + .seconds(4))
    shutdown = exchange
    runtime.sendPlatformEvent(JournalPlatformWire.prepareToTerminate())
    return exchange
  }

  /// Answers a request with LJP2 success or a bounded LJF1 failure. Only retired
  /// or suppressed work returns nil; current cancellation still completes.
  func request(_ bytes: Data) async -> Data? {
    let identity = connection
    guard connected else { return nil }
    var failureScope = startupScope
    func failed(_ reason:JournalPlatformWire.RequestFailure) -> Data? {
      guard connected, connection == identity else { return nil }
      return JournalPlatformWire.requestFailure(bytes,reason:reason,scope:failureScope)
    }
    let request: JournalPlatformWire.Request
    do {
      request = try JournalPlatformWire.decodeRequest(bytes)
    } catch {
      FileHandle.standardError.write(
        Data("logseq_journal: decodeRequest failed bytes=\(bytes.count)\n".utf8))
      return failed(.requestDecode)
    }
    if [.timelinePresented,.onlineRequested,.onlineCancelled].contains(request) {
      guard let scope=try? JournalPlatformWire.startupScope(bytes), scope>=startupScope else {return nil}
      if request != .onlineCancelled, !pending.acceptsOnlinePermission(scope) { return nil }
      if scope != startupScope {
        #if os(iOS)
        if startupScope != .initial, scope.accountGeneration != startupScope.accountGeneration,
          startupClock.phase == .pickerRequested { startupClock.finish() }
        startupClock.invalidateLayout()
        #endif
        services.cancelAuthenticationPreparation(); startupScope=scope
      }
    }
    let requestScope = startupScope
    failureScope = requestScope
    requestObserver?(request)
    if request == .signOut {
      revokeBackgroundRefresh()
      refresh?.cancel()
      pending.clearAuthentication()
    }
    if pending.terminating, request != .terminationReady { return nil }
    // Clipboard access belongs to the main-actor application host.
    switch request {
    case .copyText(let text):
      guard connected, connection == identity else { return nil }
      guard JournalClipboard.write(text) else { return failed(.clipboardUnavailable) }
      do { return try JournalPlatformWire.encodeResponse(.textCopied) }
      catch { return failed(.responseEncode) }
    default:
      break
    }
    do {
      let response = try await services.response(for: request)
      guard connected, connection == identity, startupScope == requestScope else { return nil }
      accountIssue = services.accountIssue
      switch response {
      case .authenticatedUser(let user): authenticationRequired = user == nil
      case .signedOut:
        authenticationRequired = true
        localAccountAvailable = false
      case .localAccount: localAccountAvailable = true
      case .noLocalAccount: localAccountAvailable = false; authenticationRequired=true
      default: break
      }
      let encoded:Data
      do { encoded = try JournalPlatformWire.encodeResponse(response) }
      catch { return failed(.responseEncode) }
      if request == .onlineCancelled {
        refresh?.cancel()
        onlineWaiter?.resume(throwing:CancellationError());onlineWaiter=nil
      }
      if request == .onlineRequested {
        onlineWaiter?.resume(); onlineWaiter=nil
        refreshAuthentication()
      }
      if request == .timelinePresented {
        refreshAuthentication()
      }
      if request == .terminationReady { shutdown?.complete() }
      return encoded
    } catch JournalPlatformServices.Failure.authenticationRequired {
      guard connected, connection == identity, startupScope == requestScope else { return nil }
      authenticationRequired = true
      accountIssue = services.accountIssue
      return failed(.authenticationRequired)
    } catch {
      guard connected, connection == identity, startupScope == requestScope else { return nil }
      if !(error is CancellationError) {
        switch request {
        case .localAccount, .authenticatedUser, .idToken:
          accountIssue = services.accountIssue ?? .classify(error, stage: .identityLookup)
        default: break
        }
      }
      let reason:JournalPlatformWire.RequestFailure
      switch error {
      case is CancellationError: reason = .cancelled
      case JournalPlatformServices.Failure.unavailable: reason = .serviceUnavailable
      case JournalPlatformServices.Failure.invalidBinding: reason = .invalidBinding
      case JournalPlatformWire.Failure.invalidPacket: reason = .invalidPacket
      case is URLError: reason = .network
      default: reason = (error as NSError).domain == NSOSStatusErrorDomain ? .secureStorage : .serviceFailed
      }
      return failed(reason)
    }
  }

  /// Called after the first local timeline frame or successful native sign-in.
  func refreshAuthentication() {
    guard !pending.terminating, !accountAuthenticationPresented, services.onlineAllowed else { return }
    refresh?.cancel()
    let identity = connection, scope=startupScope
    refresh = Task { [weak self] in
      guard let self else { return }
      do {
        let response = try await services.response(for: .authenticatedUser)
        try Task.checkCancellation()
        guard connection == identity, connected else { return }
        accountIssue = services.accountIssue
        if case .authenticatedUser(let user) = response { authenticationRequired = user == nil }
        pending.authenticated(try JournalPlatformWire.authenticatedEvent(response,scope:scope))
        deliverEvents()
      } catch JournalPlatformServices.Failure.authenticationRequired {
        if connection == identity {
          authenticationRequired = true
          accountIssue = services.accountIssue
        }
      } catch {
        // A failed online lookup does not invalidate the restored offline graph.
        if connection == identity, !(error is CancellationError) {
          accountIssue = services.accountIssue ?? .classify(error, stage: .identityLookup)
        }
      }
    }
  }

  func setAccountAuthenticationPresented(_ presented: Bool) {
    accountAuthenticationPresented = presented
    if presented {
      // Keep the entry available after a canceled/failed explicit recovery.
      authenticationRequired = true
      refresh?.cancel()
      // Fence requests from the preceding credential identity before the
      // browser can replace it, without dropping the graph-session protection.
      services.cancelAuthenticationPreparation()
    }
  }

  func beginOnline() async throws {
    try Task.checkCancellation()
    guard connected, !pending.terminating else {throw CancellationError()}
    if services.onlineAllowed {return}
    guard onlineWaiter == nil, pending.acceptsOnlinePermission(startupScope) else {
      throw JournalPlatformServices.Failure.unavailable
    }
    signInScope=startupScope
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        onlineWaiter=continuation
        pending.requestOnline(JournalPlatformWire.onlineRequested(startupScope))
        deliverEvents()
      }
      try Task.checkCancellation()
    } onCancel: { Task {@MainActor [weak self] in self?.cancelAccountPreparation()} }
  }

  func cancelAccountPreparation() {
    onlineWaiter?.resume(throwing:CancellationError()); onlineWaiter=nil
    guard let scope=signInScope,scope==startupScope else {return}
    services.cancelAuthenticationPreparation()
    pending.requestOnline(JournalPlatformWire.onlineCancelled(scope))
    deliverEvents()
  }

  func retryOnline() {
    let identity = connection, scope = startupScope
    Task { [weak self] in
      guard let self, connected, connection == identity, startupScope == scope else { return }
      do {
        try await beginOnline()
        guard connected, connection == identity, startupScope == scope else { return }
        refreshAuthentication()
      } catch {
        if !(error is CancellationError), !Task.isCancelled,
          connected, connection == identity, startupScope == scope {
          accountIssue = .classify(error, stage: .identityLookup)
        }
      }
    }
  }

  /// Browser success is not UI success until the verified binding is ready.
  func prepareAccount() async throws {
    let identity = connection, scope=startupScope
    do {
      let response = try await services.response(for: .authenticatedUser)
      try Task.checkCancellation()
      guard connection == identity, connected else { throw CancellationError() }
      accountIssue = services.accountIssue
      if let issue = accountIssue { throw issue }
      guard case .authenticatedUser(.some) = response else {
        throw JournalPlatformServices.Failure.authenticationRequired
      }
      authenticationRequired = false
      localAccountAvailable = true
      pending.authenticated(try JournalPlatformWire.authenticatedEvent(response,scope:scope))
      deliverEvents()
    } catch {
      if connection == identity, !(error is CancellationError) {
        accountIssue = services.accountIssue ?? .classify(error, stage: .identityLookup)
      }
      throw error
    }
  }

  func setBackgrounded(_ backgrounded: Bool) throws {
    try pending.setBackgrounded(backgrounded)
    deliverEvents()
  }

  /// Retains the latest sample even before startup or between connections;
  /// connected runtimes receive changed samples as LJP2 tag-24 events.
  func pushEnvironment(_ sample: JournalEnvironmentSample) {
    guard sample != lastEnvironment else { return }
    guard let data = try? JournalPlatformWire.environment(sample)
    else { return }
    lastEnvironment = sample
    guard connected else { return }
    runtime?.sendPlatformEvent(data)
  }

  /// The lui channel has no backpressure: pending envelopes drain inline in
  /// order, matching the ordering the old bounded send loop maintained.
  private func deliverEvents() {
    guard let runtime else { return }
    while let payload = pending.next {
      runtime.sendPlatformEvent(payload)
      pending.accepted(payload)
    }
  }

  private func observeAuthentication() {
    if let authListener { NotificationCenter.default.removeObserver(authListener) }
    let identity = connection
    authListener = NotificationCenter.default.addObserver(
      forName: JournalCognitoSession.changed, object: nil, queue: .main) { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, connection == identity, connected else { return }
        refreshAuthentication()
      }
    }
  }
}
