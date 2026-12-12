import AuthenticationServices
import Foundation
import Darwin
import Security
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One queue preserves save/clear order and keeps blocking Security calls off the UI actor.
private final class JournalCognitoKeychain: Sendable {
  private let queue = DispatchQueue(label: "com.logseq.journal.oauth-storage")
  private func perform<T>(_ operation: () throws -> T) rethrows -> T {
    try queue.sync(execute: operation)
  }
  private static var query: [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.logseq.journal.cognito.tokens",
      kSecAttrAccount: "current-session", kSecUseDataProtectionKeychain: true,
      kSecAttrSynchronizable: false]
  }
  private static func clearLegacySession() throws {
    // Exact key from the removed SDK's AWSCognitoAuthCredentialStore. No token decoding/fallback.
    let legacy: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: "com.amplify.awsCognitoAuthPlugin",
      kSecAttrAccount: "amplify.us-east-1_dtagLnju8.session", kSecUseDataProtectionKeychain: true]
    let status = SecItemDelete(legacy as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw JournalCognitoFailure(category: .storage, detail: .init(source: .legacyClear, reason: .status, osStatus: Int(status)))
    }
  }
  func load() throws -> Data? {
    try perform {
      var query = Self.query
      query[kSecReturnData] = true; query[kSecMatchLimit] = kSecMatchLimitOne
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess else {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainLoad, reason: .status, osStatus: Int(status)))
      }
      guard let data = item as? Data else {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainLoad, reason: .wrongType))
      }
      guard data.count <= 131072 else {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainLoad, reason: .responseTooLarge))
      }
      return data
    }
  }
  func save(_ data: Data) throws {
    try perform {
      guard data.count <= 131072 else {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainSave, reason: .responseTooLarge))
      }
      let status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData: data] as CFDictionary)
      if status == errSecItemNotFound {
        var query = Self.query
        query[kSecValueData] = data; query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(query as CFDictionary, nil)
        guard added == errSecSuccess else {
          throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainAdd, reason: .status, osStatus: Int(added)))
        }
      } else if status != errSecSuccess {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainSave, reason: .status, osStatus: Int(status)))
      }
    }
  }
  func clear() throws {
    try perform {
      let status = SecItemDelete(Self.query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw JournalCognitoFailure(category: .storage, detail: .init(source: .keychainClear, reason: .status, osStatus: Int(status)))
      }
    }
  }
  func retireLegacy() throws { try perform { try Self.clearLegacySession() } }
}

/// Cancels and resumes exactly once, including late callbacks, start failure and task cancellation.
@MainActor final class JournalCognitoWebSession: NSObject, ASWebAuthenticationPresentationContextProviding {
  private var operation: UUID?
  private var session: ASWebAuthenticationSession?
  private var continuation: CheckedContinuation<URL, Error>?
  private var timer: Task<Void, Never>?
  private var anchor: ASPresentationAnchor?
  func authenticate(_ url: URL, scheme: String) async throws -> URL {
    guard operation == nil else {
      throw JournalCognitoFailure(category: .unavailable, detail: .init(source: .browser, reason: .operationInProgress))
    }
    #if os(iOS)
    anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).first(where: \.isKeyWindow)
    #else
    anchor = NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow
    #endif
    guard anchor != nil else {
      throw JournalCognitoFailure(category: .unavailable, detail: .init(source: .browser, reason: .missingAnchor))
    }
    let id = UUID(); operation = id
    defer { if operation == id { finish(id, .failure(CancellationError()), cancel: true) } }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        self.continuation = continuation
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
          Task { @MainActor [weak self] in
            if let callback { self?.finish(id, .success(callback)) }
            else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
              self?.finish(id, .failure(CancellationError()))
            } else {
              self?.finish(id, .failure(JournalCognitoFailure(category: .unavailable,
                detail: .init(source: .browser, reason: .browserFailed,
                  causes: error.map { JournalAccountDiagnostic.Cause.chain($0) } ?? []))))
            }
          }
        }
        self.session = session
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = true
        timer = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(300)) } catch { return }
          self?.finish(id, .failure(JournalCognitoError.expired), cancel: true)
        }
        if !session.start() {
          finish(id, .failure(JournalCognitoFailure(category: .unavailable,
            detail: .init(source: .browser, reason: .startRejected))), cancel: true)
        }
      }
    } onCancel: { Task { @MainActor [weak self] in self?.finish(id, .failure(CancellationError()), cancel: true) } }
  }
  func cancel() {
    if let operation { finish(operation, .failure(CancellationError()), cancel: true) }
  }
  private func finish(_ id: UUID, _ result: Result<URL, Error>, cancel: Bool = false) {
    guard operation == id else { return }
    let waiter = continuation, active = session
    operation = nil; continuation = nil; session = nil; anchor = nil
    timer?.cancel(); timer = nil
    if cancel { active?.cancel() }
    waiter?.resume(with: result)
  }
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor ?? ASPresentationAnchor() }
}

/// Only finite reason codes and numeric metadata cross the credential bridge.
private struct JournalCognitoDiagnosticWire: Codable {
  let category: JournalCognitoError
  let source: JournalAccountDiagnostic.Source
  let reason: JournalAccountDiagnostic.Reason
  var httpStatus: Int?
  var urlCode: Int?
  var osStatus: Int?
  var oauth: JournalAccountDiagnostic.OAuth?
  var causes: [JournalAccountDiagnostic.Cause]?
  var accountKind: JournalAccountIssue.Kind?

  init(_ error: JournalCognitoFailure) {
    category = error.category
    source = error.detail.source
    reason = error.detail.reason
    httpStatus = error.detail.httpStatus
    urlCode = error.detail.urlCode
    osStatus = error.detail.osStatus
    oauth = error.detail.oauth
    causes = error.detail.causes
    accountKind = error.accountKind
  }

  var error: JournalCognitoFailure {
    JournalCognitoFailure(category: category, detail: .init(source: source, reason: reason,
      httpStatus: httpStatus, urlCode: urlCode, osStatus: osStatus, oauth: oauth, causes: causes ?? []),
      accountKind: accountKind ?? (reason == .transport ? .network : .unavailable))
  }
}

private enum JournalCognitoPrimitives {
  static let storage = JournalCognitoKeychain()

  struct Request: Decodable {
    let operation: String
    var record: Data?
    var modulus: Data?
    var exponent: Data?
    var message: Data?
    var signature: Data?
  }

  struct Value<T: Encodable>: Encodable { let value: T }
  struct Failure: Encodable { let failure: JournalCognitoDiagnosticWire }

  static func invoke(_ data: Data) throws -> Data {
    let decoder = JSONDecoder(), encoder = JSONEncoder()
    let request = try decoder.decode(Request.self, from: data)
    do {
      switch request.operation {
      case "load":
        return try encoder.encode(Value(value: storage.load()))
      case "loadBackgroundBinding":
        return try JournalLocalAccountBindingStore.backgroundResponse()
      case "save":
        guard let record = request.record else { throw JournalCognitoError.unavailable }
        try storage.save(record)
      case "clear":
        try storage.clear()
      case "retireLegacy":
        try storage.retireLegacy()
      case "verifyRS256":
        guard let modulus = request.modulus, let exponent = request.exponent,
          let message = request.message, let signature = request.signature else {
          throw JournalCognitoError.unavailable
        }
        try JournalCognitoRSA.verify(modulus: modulus, exponent: exponent, message: message, signature: signature)
      case "changed":
        DispatchQueue.main.async {
          NotificationCenter.default.post(name: JournalCognitoSession.changed, object: nil)
        }
      default:
        throw JournalCognitoError.unavailable
      }
    } catch let error as JournalCognitoFailure {
      var issue = error
      if let status = issue.detail.osStatus,
        [errSecInteractionNotAllowed, errSecNotAvailable, errSecAuthFailed, errSecMissingEntitlement]
          .contains(OSStatus(status)) {
        issue.accountKind = .secureStorageUnavailable
      }
      return try encoder.encode(Failure(failure: .init(issue)))
    } catch let error as JournalAccountIssue where request.operation == "loadBackgroundBinding" {
      let category = error.kind == .secureStorageUnavailable ? "storage" : "invalidToken"
      return try JSONSerialization.data(withJSONObject: [
        "failure": ["category": category, "source": "bindingLoad", "reason": "unavailable"]
      ])
    }
    return try encoder.encode(Value(value: Optional<String>.none))
  }
}

@_cdecl("journal_cognito_native_json")
public func journalCognitoNativeJSON(_ request: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
  autoreleasepool {
    guard let request, let response = try? JournalCognitoPrimitives.invoke(Data(bytes: request, count: strlen(request))),
      let text = String(data: response, encoding: .utf8) else { return nil }
    return strdup(text)
  }
}

private enum JournalCognitoOCaml {
  typealias Call = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
  typealias Cancel = @convention(c) (UnsafePointer<CChar>?) -> Void
  private static let signInStarts = DispatchQueue(label: "com.logseq.journal.cognito-sign-in")

  private struct Response: Decodable {
    var value: String?
    var authenticationRequired: Bool?
    var cancelled: Bool?
    var failure: JournalCognitoDiagnosticWire?
  }

  @MainActor static func call(_ command: JournalCognitoCommand) async throws -> String? {
    try await withCheckedThrowingContinuation { continuation in
      // Enqueue browser starts on the main actor in the order they were
      // requested. A cancelled start can never overtake its replacement.
      let queue = command.operation == "beginSignIn" ? signInStarts : .global(qos: .userInitiated)
      queue.async {
        continuation.resume(with: Result {
          // Resolve the native runtime entry without requiring any app/platform
          // request handler or a dependency on the UI test harness's stub.
          guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "journal_ocaml_cognito_json") else {
            throw JournalCognitoError.unavailable
          }
          let call = unsafeBitCast(symbol, to: Call.self)
          let bytes = try JSONEncoder().encode(command)
          guard let text = String(data: bytes, encoding: .utf8), let output = text.withCString(call) else {
            throw JournalCognitoError.unavailable
          }
          defer { free(output) }
          let response = try JSONDecoder().decode(Response.self, from: Data(bytes: output, count: strlen(output)))
          if response.cancelled == true { throw CancellationError() }
          if response.authenticationRequired == true { throw JournalPlatformServices.Failure.authenticationRequired }
          if let failure = response.failure { throw failure.error }
          return response.value
        })
      }
    }
  }

  @MainActor static func cancel(_ ticket: String) {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "journal_ocaml_cognito_cancel") else { return }
    ticket.withCString(unsafeBitCast(symbol, to: Cancel.self))
  }
}

@MainActor enum JournalCognitoNative {
  static let shared: JournalCognitoSession = {
    let browser = JournalCognitoWebSession()
    return JournalCognitoSession(configuration: .production,
      browser: JournalCognitoBrowser(authenticate: { try await browser.authenticate($0, scheme: $1) },
        cancel: { browser.cancel() }),
      owner: JournalCognitoOwner(call: JournalCognitoOCaml.call, cancel: JournalCognitoOCaml.cancel))
  }()
}
