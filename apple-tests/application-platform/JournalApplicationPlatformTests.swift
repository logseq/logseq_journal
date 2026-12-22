import Foundation

@MainActor final class JournalRuntime {
  var events: [Data] = []
  func sendPlatformEvent(_ data: Data) { events.append(data) }
}
enum JournalCognitoSession { static let changed = Notification.Name("journal.tests.auth.changed") }
struct JournalEnvironmentSample: Equatable, Codable {}
@MainActor final class PlatformTestAuth: JournalAuthCapability {
  var userID: String? = "fixture-user"
  func currentUserID() async throws -> String? { userID }
  func freshIDToken() async throws -> String { "fixture-token" }
  var signOutFailure: Error?
  func signOut() async throws { if let signOutFailure { throw signOutFailure } }
}
@main struct JournalApplicationPlatformTests {
  @MainActor static func main() async throws {
    let clock = JournalStartupClock()
    clock.begin(after: .zero)
    while clock.phase == .waitingBeforeDeadline { await Task.yield() }
    clock.requestPicker()
    clock.deliverPicker {}
    precondition(clock.phase == .pickerRequested, "dispatch is not presentation")
    var retried = false
    clock.deliverPicker { retried = true }
    precondition(retried)
    func packet(_ tag: UInt8) -> Data {
      var bytes = Data("LJP2".utf8); bytes.append(contentsOf: [2,0,tag,0]); bytes.append(Data(repeating:0,count:24)); return bytes
    }
    func waitForEvent(in runtime: JournalRuntime, after start: Int = 0,
      where matches: (Data) -> Bool) async -> Data? {
      for _ in 0..<1000 {
        if let event = runtime.events.dropFirst(start).first(where: matches) { return event }
        await Task.yield()
      }
      return nil
    }
    func identityMatches(_ event: Data, _ expected: String?) -> Bool {
      guard event.count >= 8, event[6] == 7, event[7] == 0,
        let object = try? JSONSerialization.jsonObject(with: event.dropFirst(32)),
        let fields = object as? [String: Any],
        let scope = fields["startupScope"] as? [String: Any],
        scope["accountGeneration"] as? Int == 0,
        scope["presentationGeneration"] as? Int == 0 else { return false }
      if let expected { return fields["userId"] as? String == expected }
      return fields["userId"] is NSNull
    }
    let faultAuth = PlatformTestAuth()
    faultAuth.signOutFailure = NSError(domain:"SECRET token path",code:1)
    let faultServices = JournalPlatformServices(auth:faultAuth, account:JournalAccountStore(
      load:{nil},save:{_ in JournalAccountSave(commit:{},rollback:{})},clear:{}),managedSyncOrigin:"https://api.logseq.io")
    let fault = JournalApplicationPlatform(services:faultServices)
    let faultRuntime = JournalRuntime(); fault.connect(to:faultRuntime)
    let failure = await fault.request(packet(10))
    precondition(failure == (Data([76,74,70,49,10,0,6,0])+Data(repeating:0,count:16)), "current failure needs safe LJF1 reason and original request tag")
    faultAuth.signOutFailure = CancellationError()
    let cancellation = await fault.request(packet(10))
    precondition(cancellation == (Data([76,74,70,49,10,0,1,0])+Data(repeating:0,count:16)), "current cancellation must finish its pending continuation")
    let malformed = await fault.request(Data([1,2]))
    precondition(malformed == (Data([76,74,70,49,0,0,2,0])+Data(repeating:0,count:16)), "malformed request needs bounded decode reason without copying bytes")
    fault.disconnect()
    let retired = await fault.request(packet(10))
    precondition(retired == nil, "retired requests must remain silent")
    let services = JournalPlatformServices(auth: PlatformTestAuth(), account: JournalAccountStore(
      load: { nil }, save: { _ in JournalAccountSave(commit: {}, rollback: {}) }, clear: {}),
      managedSyncOrigin: "https://api.logseq.io")
    let runtime = JournalRuntime()
    let platform = JournalApplicationPlatform(services: services)
    platform.connect(to: runtime)
    let first = Task { @MainActor in try? await platform.beginOnline() }
    for _ in 0..<50 { await Task.yield() }
    precondition(runtime.events.count == 1)
    platform.cancelAccountPreparation()
    await first.value
    let count = runtime.events.count
    var retryFinished = false
    let retry = Task { @MainActor in
      defer { retryFinished = true }
      do { try await platform.beginOnline() } catch {}
    }
    for _ in 0..<100 { await Task.yield() }
    let rejectedPromptly = retryFinished
    precondition(runtime.events.count == count, "Revoked retry replaced the cancellation barrier")
    retry.cancel()
    await retry.value
    let next = JournalPlatformWire.StartupScope(accountGeneration: 0, presentationGeneration: 1)
    var acknowledgement = JournalPlatformWire.onlineCancelled(next)
    acknowledgement[6] = 32
    let acknowledged = await platform.request(acknowledgement)
    precondition(acknowledged != nil)
    var nextFinished = false
    let nextAttempt = Task { @MainActor in
      defer { nextFinished = true }
      try? await platform.beginOnline()
    }
    for _ in 0..<1000 {
      if runtime.events.last.flatMap({ try? JournalPlatformWire.startupScope($0) }) == next { break }
      await Task.yield()
    }
    precondition(runtime.events.last?[6] == 34
      && runtime.events.last.flatMap({ try? JournalPlatformWire.startupScope($0) }) == next,
      "A fresh presentation must request its own online permission")
    var permission = JournalPlatformWire.onlineRequested(next)
    permission[6] = 30
    let granted = await platform.request(permission)
    precondition(granted != nil)
    await nextAttempt.value
    precondition(nextFinished && services.onlineAllowed)
    platform.disconnect()
    precondition(rejectedPromptly, "Same-scope retry hung on an event that was rejected")
    func makePlatform(auth: PlatformTestAuth = PlatformTestAuth()) -> (JournalApplicationPlatform, JournalRuntime) {
      let services = JournalPlatformServices(auth: auth, account: JournalAccountStore(
        load: { nil }, save: { _ in JournalAccountSave(commit: {}, rollback: {}) }, clear: {}),
        managedSyncOrigin: "https://api.logseq.io")
      let runtime = JournalRuntime()
      let platform = JournalApplicationPlatform(services: services)
      platform.connect(to: runtime)
      return (platform, runtime)
    }
    let (retryFailure, retryRuntime) = makePlatform()
    let held = Task { @MainActor in try? await retryFailure.beginOnline() }
    while retryRuntime.events.isEmpty { await Task.yield() }
    retryFailure.cancelAccountPreparation()
    await held.value
    retryFailure.retryOnline()
    for _ in 0..<100 { await Task.yield() }
    precondition(retryFailure.accountIssue?.kind == .unavailable,
      "Current non-cancellation retry failure must remain visible")
    retryFailure.disconnect()

    let (cancelledRetry, cancelledRuntime) = makePlatform()
    cancelledRetry.retryOnline()
    while cancelledRuntime.events.isEmpty { await Task.yield() }
    cancelledRetry.disconnect()
    for _ in 0..<100 { await Task.yield() }
    precondition(cancelledRetry.accountIssue == nil,
      "Cancelled retry must not become an account failure")

    let (reconnectedRetry, reconnectedRuntime) = makePlatform()
    reconnectedRetry.retryOnline()
    reconnectedRetry.disconnect()
    reconnectedRetry.connect(to: reconnectedRuntime)
    for _ in 0..<100 { await Task.yield() }
    precondition(reconnectedRuntime.events.isEmpty && reconnectedRetry.accountIssue == nil,
      "Retry scheduled by a retired connection cannot admit work into its replacement")
    reconnectedRetry.disconnect()

    let (replacedRetry, replacedRuntime) = makePlatform()
    replacedRetry.retryOnline()
    var newerScope = JournalPlatformWire.onlineCancelled(next)
    newerScope[6] = 32
    let scopeAccepted = await replacedRetry.request(newerScope)
    precondition(scopeAccepted != nil)
    for _ in 0..<100 { await Task.yield() }
    precondition(replacedRuntime.events.isEmpty && replacedRetry.accountIssue == nil,
      "Retry scheduled by an older startup scope cannot admit work into its replacement")
    replacedRetry.disconnect()

    let signedOutAuth = PlatformTestAuth()
    signedOutAuth.userID = nil
    let (signedOutRetry, signedOutRuntime) = makePlatform(auth: signedOutAuth)
    let localAccount = await signedOutRetry.request(packet(20))
    precondition(localAccount?[6] == 21 && localAccount?[7] == 0
      && signedOutRetry.authenticationRequired && signedOutRetry.localAccountAvailable == false
      && signedOutRetry.accountIssue == nil,
      "Absent local binding must settle as signed out without an issue")
    precondition(signedOutRuntime.events.isEmpty,
      "Signed-out binding lookup must not publish an identity event")
    signedOutRetry.retryOnline()
    let permissionRequest = await waitForEvent(in: signedOutRuntime) {
      $0.count >= 8 && $0[6] == 34 && $0[7] == 0
    }
    guard let permissionRequest = permissionRequest else {
      preconditionFailure("Signed-out Retry must request online permission for its startup scope")
    }
    precondition((try? JournalPlatformWire.startupScope(permissionRequest)) == .initial,
      "Signed-out Retry must request online permission for its startup scope")
    precondition(!signedOutRuntime.events.contains(where: { $0.count >= 8 && $0[6] == 7 && $0[7] == 0 }),
      "Retry must not publish an identity event before permission is granted")
    var signedOutPermission = permissionRequest
    signedOutPermission[6] = 30
    let grant = await signedOutRetry.request(signedOutPermission)
    precondition(grant != nil, "Matching online permission must be accepted")
    let signedOutEvent = await waitForEvent(in: signedOutRuntime) { identityMatches($0, nil) }
    precondition(signedOutEvent != nil
      && signedOutRetry.authenticationRequired && signedOutRetry.localAccountAvailable == false
      && signedOutRetry.accountIssue == nil,
      "Nil-user identity refresh must keep signed-out recovery available without an issue")

    signedOutAuth.userID = "fixture-user"
    let beforeRetry = signedOutRuntime.events.count
    signedOutRetry.retryOnline()
    let refreshedEvent = await waitForEvent(in: signedOutRuntime, after: beforeRetry) {
      identityMatches($0, "fixture-user")
    }
    precondition(refreshedEvent != nil
      && !signedOutRetry.authenticationRequired && signedOutRetry.accountIssue == nil,
      "Retry with permission already granted must refresh identity and clear the recovery gate")
    signedOutRetry.disconnect()
    print("PASS: signed-out retry refreshes identity after grant")
    print("PASS: revoked retry terminates promptly; new presentation retry succeeds")
  }
}
