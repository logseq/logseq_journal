import Foundation

@MainActor struct JournalCognitoBrowser {
  var authenticate: (URL, String) async throws -> URL
  var cancel: () -> Void
}

struct JournalCognitoCommand: Encodable, Sendable {
  let operation: String
  var ticket: String?
  var code: String?
  var verifier: String?
  var nonce: String?
}

struct JournalCognitoOwner {
  var call: @MainActor (JournalCognitoCommand) async throws -> String?
  var cancel: @MainActor (String) -> Void
}

/// Interactive browser flow. All credentials and token acquisition belong to
/// the same OCaml owner that serves the database worker.
@MainActor final class JournalCognitoSession: JournalAuthCapability, JournalAuthenticationAPI {
  static let changed = Notification.Name("JournalCognitoSessionChanged")
  private let configuration: JournalCognitoConfiguration
  private let browser: JournalCognitoBrowser
  private let owner: JournalCognitoOwner
  private var signInID: String?
  private var signingOut = false

  init(configuration: JournalCognitoConfiguration, browser: JournalCognitoBrowser, owner: JournalCognitoOwner) {
    self.configuration = configuration
    self.browser = browser
    self.owner = owner
  }

  func currentUserID() async throws -> String? {
    try Task.checkCancellation()
    let user = try await owner.call(.init(operation: "currentUser"))
    try Task.checkCancellation()
    return user
  }

  func freshIDToken() async throws -> String {
    try Task.checkCancellation()
    let token = try await owner.call(.init(operation: "idToken"))
    try Task.checkCancellation()
    guard let token else { throw JournalPlatformServices.Failure.authenticationRequired }
    return token
  }

  func signIn() async throws {
    guard signInID == nil, !signingOut else { throw JournalCognitoError.unavailable }
    let id = UUID().uuidString
    signInID = id
    defer {
      owner.cancel(id)
      if signInID == id { signInID = nil }
    }
    func admitted() throws {
      try Task.checkCancellation()
      guard signInID == id else { throw CancellationError() }
    }
    try await withTaskCancellationHandler {
      try admitted()
      _ = try await owner.call(.init(operation: "beginSignIn", ticket: id))
      try admitted()
      let state = try JournalCognitoOAuth.random()
      let verifier = try JournalCognitoOAuth.random()
      let nonce = try JournalCognitoOAuth.random()
      let url = try JournalCognitoOAuth.authorization(configuration, state: state, verifier: verifier, nonce: nonce)
      let callback = try await browser.authenticate(url, "logseqjournal")
      try admitted()
      let code = try JournalCognitoOAuth.code(callback, configuration: configuration, state: state)
      _ = try await owner.call(.init(operation: "finishSignIn", ticket: id, code: code,
        verifier: verifier, nonce: nonce))
      try admitted()
    } onCancel: {
      Task { @MainActor [weak self] in
        guard self?.signInID == id else { return }
        self?.cancelSignIn()
      }
    }
  }

  func cancelNetworkOperations() {
    // UI cancellation only retires interactive work. A background lease can
    // still use the shared noninteractive refresh.
    cancelSignIn()
  }

  func cancelSignIn() {
    guard let id = signInID else { return }
    signInID = nil
    owner.cancel(id)
    browser.cancel()
  }

  func signOut() async throws {
    guard !signingOut else { throw JournalCognitoError.unavailable }
    signingOut = true
    defer { signingOut = false }
    cancelSignIn()
    _ = try await owner.call(.init(operation: "signOut"))
  }
}
