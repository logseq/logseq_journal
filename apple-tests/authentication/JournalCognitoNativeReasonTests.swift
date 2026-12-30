import Synchronization

private enum FixtureSecurity {
  struct State: Sendable {
    var status: OSStatus = errSecSuccess
    var updateStatus: OSStatus = errSecSuccess
    var data: Data? = nil
    var calls: [String] = []
    var bindingMode = false
    var bindingData: Data? = nil
    var bindingStatus: OSStatus = errSecSuccess
    var bindingWrongType = false
    var recoveryData: Data? = nil
    var recoveryStatus: OSStatus = errSecSuccess
    var recoveryWrongType = false
    var recoverDuringBindingRead = false
    var reads: [String] = []
  }
  static let state = Mutex(State())
  static func kind(_ query: CFDictionary) -> String {
    let service = (query as NSDictionary)[kSecAttrService as String] as? String
    if service == "com.logseq.journal.local-account-binding" { return "binding" }
    if service == "com.logseq.journal.local-account-binding.recovery" { return "recovery" }
    return "other"
  }
  static func copy(_ query: CFDictionary, _ item: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    state.withLock { value in
      value.calls.append("load")
      if value.bindingMode {
        let kind = kind(query)
        if kind != "other" {
          value.reads.append(kind)
          if kind == "binding" {
            if value.recoverDuringBindingRead, value.recoveryData == nil {
              value.recoveryData = Data("synthetic-pending".utf8)
            }
            if value.bindingStatus != errSecSuccess { return value.bindingStatus }
            guard let data = value.bindingData else { return errSecItemNotFound }
            if value.bindingWrongType { item?.pointee = "private-token-sentinel" as CFString }
            else { item?.pointee = data as CFData }
            return errSecSuccess
          }
          if value.recoveryStatus != errSecSuccess { return value.recoveryStatus }
          guard let data = value.recoveryData else { return errSecItemNotFound }
          if value.recoveryWrongType { item?.pointee = "private-token-sentinel" as CFString }
          else { item?.pointee = data as CFData }
          return errSecSuccess
        }
      }
      if let data = value.data { item?.pointee = data as CFData }
      else { item?.pointee = "private-token-sentinel" as CFString }
      return value.status
    }
  }
  static func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
    state.withLock {
      $0.calls.append("update")
      if $0.updateStatus == errSecSuccess {
        $0.data = (attributes as NSDictionary)[kSecValueData] as? Data
      }
      return $0.updateStatus
    }
  }
  static func add(_ query: CFDictionary, _ item: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    state.withLock { $0.calls.append("add"); return $0.status }
  }
  static func delete(_ query: CFDictionary) -> OSStatus {
    state.withLock { $0.calls.append("delete"); return $0.status }
  }
}
@MainActor final class FixtureAnchor {}
@MainActor protocol FixturePresentationContext: AnyObject {
  func presentationAnchor(for session: FixtureWebAuthenticationSession) -> FixtureAnchor
}
@MainActor final class FixtureWebAuthenticationSession {
  var presentationContextProvider: (any FixturePresentationContext)?
  var prefersEphemeralWebBrowserSession = false
  let callback: (URL?, Error?) -> Void
  init(url: URL, callbackURLScheme: String?, completionHandler: @escaping (URL?, Error?) -> Void) {
    callback = completionHandler
  }
  func start() -> Bool {
    if FixtureBrowserState.started, let error = FixtureBrowserState.error { callback(nil, error) }
    return FixtureBrowserState.started
  }
  func cancel() {}
}
@MainActor private enum FixtureBrowserState {
  static var anchor: FixtureAnchor? = FixtureAnchor()
  static var started = false
  static var error: Error?
}
@main private struct JournalCognitoNativeReasonTests {
  @MainActor static func rejected(_ expected: [String], _ operation: () async throws -> Void) async throws {
    do { try await operation(); preconditionFailure("expected native rejection") }
    catch {
      let issue = JournalAccountIssue.classify(error, stage: .identityLookup)
      precondition(issue.kind == .unavailable && issue.offersSignIn)
      for part in expected { precondition(issue.diagnostic.contains(part), "missing native cause \(part): \(issue.diagnostic)") }
      precondition(!issue.diagnostic.contains("private-") && !issue.diagnostic.contains("https://"))
    }
  }
  @MainActor static func main() async throws {
    FixtureSecurity.state.withLock { $0.status = -25308; $0.updateStatus = -25308 }
    let bindingOperations: [(String, JournalAccountIssue.Kind, () throws -> Void)] = [
      ("bindingLoad.status", .secureStorageUnavailable, { _ = try JournalLocalAccountBindingStore.loadData() }),
      ("bindingWrite.status", .secureStorageUnavailable, { try JournalLocalAccountBindingStore.writeData(Data()) }),
      ("recoveryClear.status", .secureStorageUnavailable, { try JournalLocalAccountBindingStore.clearRecoveryData() }),
      ("bindingRestore.status", .secureStorageUnavailable, { try JournalLocalAccountBindingStore.restoreData(nil) }),
      ("bindingClear.status", .unavailable, { try JournalLocalAccountBindingStore.clear() })]
    for (expected, kind, operation) in bindingOperations {
      do { try operation(); preconditionFailure("Expected binding storage rejection") }
      catch {
        let issue = JournalAccountIssue.classify(error, stage: .bindingWrite)
        precondition(issue.kind == kind && !issue.rejectsBinding)
        precondition(issue.diagnostic.contains(expected) && issue.diagnostic.contains("osstatus -25308"),
          "binding storage lost safe cause: \(issue.diagnostic)")
      }
    }
    FixtureSecurity.state.withLock { $0.status = errSecSuccess; $0.updateStatus = errSecSuccess; $0.data = nil }
    do { _ = try JournalLocalAccountBindingStore.loadData(); preconditionFailure("wrong native type accepted") }
    catch {
      let issue = JournalAccountIssue.classify(error, stage: .bindingRead)
      precondition(issue.diagnostic.contains("bindingLoad.wrongType") && !issue.rejectsBinding)
    }
    FixtureSecurity.state.withLock { $0.status = errSecSuccess }
    let storage = JournalCognitoKeychain()
    // Original Swift Codable Keychain record including the 2001 reference date.
    let record = Data(#"{"idToken":"id","accessToken":"access","refreshToken":"refresh","userID":"subject","issuer":"issuer","clientID":"client","expiresAt":123}"#.utf8)
    FixtureSecurity.state.withLock { $0.status = -25308 }
    try await rejected(["keychainLoad.status", "osstatus -25308"]) { _ = try storage.load() }
    FixtureSecurity.state.withLock { $0.status = errSecSuccess }
    try await rejected(["keychainLoad.wrongType"]) { _ = try storage.load() }
    FixtureSecurity.state.withLock { $0.data = Data(repeating: 65, count: 131073) }
    try await rejected(["keychainLoad.responseTooLarge"]) { _ = try storage.load() }
    for (payload, expected) in [("{}", "decodeMissingKey"), ("{", "decodeCorrupted"),
      (#"{"version":"private-token-sentinel"}"#, "decodeTypeMismatch"),
      (#"{"version":2}"#, "decodeMissingKey")] {
      do { _ = try JournalLocalAccountBindingStore.decode(Data(payload.utf8)); preconditionFailure("accepted corrupt binding") }
      catch {
        let issue = JournalAccountIssue.classify(error, stage: .bindingRead)
        precondition(issue.rejectsBinding && issue.diagnostic.contains(expected), "binding lost decode cause")
        precondition(!issue.diagnostic.contains("private-"))
      }
    }
    FixtureSecurity.state.withLock { $0.updateStatus = -25308 }
    try await rejected(["keychainSave.status", "osstatus -25308"]) { try storage.save(record) }
    FixtureSecurity.state.withLock { $0.updateStatus = errSecItemNotFound; $0.status = -25299 }
    try await rejected(["keychainAdd.status", "osstatus -25299"]) { try storage.save(record) }
    FixtureSecurity.state.withLock { $0.status = -25308 }
    try await rejected(["keychainClear.status", "osstatus -25308"]) { try storage.clear() }
    try await rejected(["legacyClear.status", "osstatus -25308"]) { try storage.retireLegacy() }
    let oversized = Data(repeating: 65, count: 131073)
    try await rejected(["keychainSave.responseTooLarge"]) { try storage.save(oversized) }
    FixtureSecurity.state.withLock { $0.status = errSecItemNotFound }
    let missing = try storage.load(); precondition(missing == nil)
    try storage.clear(); try storage.retireLegacy()
    FixtureSecurity.state.withLock { $0.status = errSecSuccess; $0.updateStatus = errSecSuccess; $0.data = record }
    let restored = try storage.load(); precondition(restored == record)
    func object(_ data: Data) throws -> [String: Any] {
      try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    let loaded = try object(JournalCognitoPrimitives.invoke(Data(#"{"operation":"load"}"#.utf8)))
    let wireRecord = loaded["value"] as! String
    precondition(Data(base64Encoded: wireRecord) == record)
    let save = try JSONSerialization.data(withJSONObject: ["operation": "save", "record": wireRecord])
    _ = try JournalCognitoPrimitives.invoke(save)
    precondition(FixtureSecurity.state.withLock { $0.data } == record)
    print("PASS native Keychain load/save/add/clear/legacy, status/type/size/record, missing/success without Security I/O")

    let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    func fixtureData(_ filename: String) throws -> Data {
      try Data(contentsOf: fixture.appendingPathComponent(filename))
    }
    let modulus = try fixtureData("modulus.bin").base64EncodedString()
    let signature = try fixtureData("signature.bin").base64EncodedString()
    func verify(_ message: Data) throws -> [String: Any] {
      let request = try JSONSerialization.data(withJSONObject: [
        "operation": "verifyRS256", "modulus": modulus,
        "exponent": Data([1, 0, 1]).base64EncodedString(),
        "message": message.base64EncodedString(), "signature": signature
      ])
      return try object(JournalCognitoPrimitives.invoke(request))
    }
    let verified = try verify(fixtureData("message.bin"))
    precondition(verified["value"] is NSNull)
    let tampered = try verify(Data("tampered".utf8))
    precondition((tampered["failure"] as? [String: Any])?["reason"] as? String == "signatureInvalid")
    print("PASS native Security RSA verification through the credential bridge")

    let browser = JournalCognitoWebSession(), url = URL(string: "https://example.invalid")!
    FixtureBrowserState.anchor = nil
    try await rejected(["browser.missingAnchor"]) { _ = try await browser.authenticate(url, scheme: "synthetic") }
    FixtureBrowserState.anchor = FixtureAnchor()
    try await rejected(["browser.startRejected"]) { _ = try await browser.authenticate(url, scheme: "synthetic") }
    FixtureBrowserState.started = true
    FixtureBrowserState.error = NSError(domain: "private-token-sentinel", code: 77,
      userInfo: [NSLocalizedDescriptionKey: "private-token-sentinel"])
    try await rejected(["browser.browserFailed"]) { _ = try await browser.authenticate(url, scheme: "synthetic") }
    FixtureBrowserState.error = ASWebAuthenticationSessionError(.presentationContextInvalid)
    try await rejected(["browser.browserFailed", "webAuthentication", "code 3"]) {
      _ = try await browser.authenticate(url, scheme: "synthetic")
    }
    let wrapped = NSError(domain: NSCocoaErrorDomain, code: 256,
      userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 13),
        NSLocalizedDescriptionKey: "private-token-sentinel", NSFilePathErrorKey: "/private-token-sentinel"])
    FixtureBrowserState.error = wrapped
    try await rejected(["browser.browserFailed", "cocoa", "code 256", "posix", "code 13"]) {
      _ = try await browser.authenticate(url, scheme: "synthetic")
    }
    FixtureBrowserState.error = ASWebAuthenticationSessionError(.canceledLogin)
    do { _ = try await browser.authenticate(url, scheme: "synthetic"); preconditionFailure("cancel returned success") }
    catch is CancellationError {}
    FixtureBrowserState.error = nil
    let first = Task { try await browser.authenticate(url, scheme: "synthetic") }
    for _ in 0..<30 { await Task.yield() }
    try await rejected(["browser.operationInProgress"]) { _ = try await browser.authenticate(url, scheme: "synthetic") }
    browser.cancel()
    do { _ = try await first.value; preconditionFailure("cancel returned success") }
    catch is CancellationError {}
    print("PASS native browser missing-anchor/start-rejected/failed/overlap and cancellation without GUI")

    func backgroundJSON() -> String {
      let request = #"{"operation":"loadBackgroundBinding"}"#
      guard let pointer = request.withCString({ journalCognitoNativeJSON($0) }) else {
        preconditionFailure("backgroundBinding.dispatch returned nil")
      }
      defer { free(pointer) }
      return String(cString: pointer)
    }
    func resetBinding(_ configure: (inout FixtureSecurity.State) -> Void) {
      FixtureSecurity.state.withLock { state in
        state = FixtureSecurity.State()
        state.bindingMode = true
        configure(&state)
      }
    }
    func bindingReads() -> [String] { FixtureSecurity.state.withLock { $0.reads } }
    func nonReadCalls() -> [String] { FixtureSecurity.state.withLock { $0.calls.filter { $0 != "load" } } }
    func expectSanitized(_ text: String, _ label: String) {
      precondition(!text.contains("synthetic") && !text.contains(".invalid")
        && !text.contains("private-") && !text.contains("osstatus") && !text.contains("-25308")
        && !text.contains("managedSyncOrigin"), "\(label): failure leaked raw data: \(text)")
    }
    func expectFailure(_ text: String, _ label: String, category: String, reason: String) throws {
      let response = try object(Data(text.utf8))
      precondition(Set(response.keys) == ["failure"], "\(label): unexpected response keys: \(text)")
      guard let failure = response["failure"] as? [String: Any] else {
        preconditionFailure("\(label): missing failure object: \(text)")
      }
      precondition(Set(failure.keys) == ["category", "source", "reason"],
        "\(label): failure keys were not fixed: \(text)")
      precondition(failure["category"] as? String == category, "\(label): expected category \(category): \(text)")
      precondition(failure["source"] as? String == "bindingLoad", "\(label): expected source bindingLoad: \(text)")
      precondition(failure["reason"] as? String == reason, "\(label): expected reason \(reason): \(text)")
      expectSanitized(text, label)
      precondition(nonReadCalls().isEmpty, "\(label): background read mutated storage: \(nonReadCalls())")
    }
    let validBinding = Data(#"{"version":2,"userId":"synthetic-user","managedSyncOrigin":"https://sync.example.invalid"}"#.utf8)
    resetBinding { $0.bindingData = validBinding }
    let presentText = backgroundJSON()
    let present = try object(Data(presentText.utf8))
    precondition(Set(present.keys) == ["value"], "backgroundBinding.present: expected only value: \(presentText)")
    let presentValue = present["value"] as? [String: Any]
    precondition(presentValue.map { Set($0.keys) == ["version", "userId", "managedSyncOrigin"] } == true,
      "backgroundBinding.present: unexpected value keys: \(presentText)")
    precondition(presentValue?["version"] as? Int == 1, "backgroundBinding.present: decode shape version: \(presentText)")
    precondition(presentValue?["userId"] as? String == "synthetic-user", "backgroundBinding.present: userId round-trip failed: \(presentText)")
    precondition(presentValue?["managedSyncOrigin"] as? String == "https://sync.example.invalid",
      "backgroundBinding.present: origin round-trip failed: \(presentText)")
    precondition(bindingReads().contains("binding"), "backgroundBinding.present: canonical binding not read")
    precondition(nonReadCalls().isEmpty, "backgroundBinding.present: background read mutated storage")

    resetBinding { _ in }
    let absentText = backgroundJSON()
    let absent = try object(Data(absentText.utf8))
    precondition(Set(absent.keys) == ["value"], "backgroundBinding.absent: explicit value key required: \(absentText)")
    precondition(absent["value"] is NSNull, "backgroundBinding.absent: value must be JSON null: \(absentText)")
    precondition(nonReadCalls().isEmpty, "backgroundBinding.absent: background read mutated storage")

    resetBinding { $0.recoveryData = Data("synthetic-pending".utf8); $0.bindingData = Data("not-json".utf8) }
    try expectFailure(backgroundJSON(), "backgroundBinding.pendingBefore", category: "storage", reason: "recoveryPending")
    precondition(!bindingReads().contains("binding"), "backgroundBinding.pendingBefore: canonical binding was read")

    resetBinding { $0.bindingData = validBinding; $0.recoverDuringBindingRead = true }
    try expectFailure(backgroundJSON(), "backgroundBinding.pendingDuringRead", category: "storage", reason: "recoveryPending")
    precondition(bindingReads().contains("binding"), "backgroundBinding.pendingDuringRead: canonical read did not occur")

    let malformed: [(String, Data)] = [
      ("corrupt", Data("not-json".utf8)),
      ("legacy", Data(#"{"version":1,"userId":"synthetic-user","managedSyncOrigin":"https://sync.example.invalid"}"#.utf8)),
      ("missingVersion", Data("{}".utf8)),
      ("invalidOrigin", Data(#"{"version":2,"userId":"synthetic-user","managedSyncOrigin":"http://sync.example.invalid"}"#.utf8)),
      ("oversized", Data(repeating: 65, count: 4097)),
    ]
    for (name, payload) in malformed {
      resetBinding { $0.bindingData = payload }
      try expectFailure(backgroundJSON(), "backgroundBinding.malformed.\(name)", category: "invalidToken", reason: "unavailable")
    }

    resetBinding { $0.bindingStatus = -25308 }
    try expectFailure(backgroundJSON(), "backgroundBinding.bindingStatus", category: "storage", reason: "unavailable")
    resetBinding { $0.bindingData = validBinding; $0.bindingWrongType = true }
    try expectFailure(backgroundJSON(), "backgroundBinding.bindingWrongType", category: "storage", reason: "unavailable")
    resetBinding { $0.bindingData = validBinding; $0.recoveryStatus = -25308 }
    try expectFailure(backgroundJSON(), "backgroundBinding.recoveryStatus", category: "storage", reason: "unavailable")
    precondition(!bindingReads().contains("binding"), "backgroundBinding.recoveryStatus: canonical binding was read")
    resetBinding { $0.bindingData = validBinding; $0.recoverDuringBindingRead = true; $0.recoveryWrongType = true }
    try expectFailure(backgroundJSON(), "backgroundBinding.recoveryWrongType", category: "storage", reason: "unavailable")
    precondition(bindingReads().contains("binding"), "backgroundBinding.recoveryWrongType: canonical read did not occur")
    print("PASS native background binding present/null/pending-before/pending-during/malformed/storage/no-writes via exported JSON dispatch")
  }
}
