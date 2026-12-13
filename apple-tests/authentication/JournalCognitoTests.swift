import Foundation

@main private struct JournalCognitoTests {
  @MainActor static func main() async throws {
    let configuration = JournalCognitoConfiguration.production
    let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    precondition(JournalCognitoOAuth.challenge(verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")

    var operations: [String] = []
    var ticket: String?
    var expectedNonce: String?
    let owner = JournalCognitoOwner(call: { command in
      operations.append(command.operation)
      switch command.operation {
      case "beginSignIn":
        ticket = command.ticket
        precondition(ticket != nil)
      case "finishSignIn":
        precondition(command.ticket == ticket && command.code == "synthetic-code")
        precondition(command.nonce == expectedNonce && command.verifier?.count == 43)
      case "currentUser": return "synthetic-user"
      case "idToken": return "synthetic-token"
      case "signOut": break
      default: preconditionFailure("Unexpected owner operation")
      }
      return nil
    }, cancel: { id in
      precondition(id == ticket)
    })
    let browser = JournalCognitoBrowser(authenticate: { url, scheme in
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
      let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
      precondition(scheme == "logseqjournal" && url.host == configuration.domain)
      precondition(query["response_type"] == "code" && query["code_challenge_method"] == "S256")
      precondition(query["scope"] == "openid" && query["code_challenge"]?.count == 43)
      expectedNonce = query["nonce"]
      return URL(string: "logseqjournal://auth/callback?state=\(query["state"]!)&code=synthetic-code")!
    }, cancel: {})
    let session = JournalCognitoSession(configuration: configuration, browser: browser, owner: owner)
    try await session.signIn()
    let user = try await session.currentUserID()
    let token = try await session.freshIDToken()
    try await session.signOut()
    precondition(user == "synthetic-user" && token == "synthetic-token")
    precondition(operations == ["beginSignIn", "finishSignIn", "currentUser", "idToken", "signOut"])

    for callback in ["other://auth/callback?state=state&code=x",
      "logseqjournal://other/callback?state=state&code=x",
      "logseqjournal://auth/wrong?state=state&code=x",
      "logseqjournal://auth/callback?state=wrong&code=x",
      "logseqjournal://auth/callback?code=x",
      "logseqjournal://auth/callback?state=state&state=state&code=x",
      "logseqjournal://auth/callback?state=state&code=x&code=y",
      "logseqjournal://auth/callback?state=state&code=x&error=access_denied",
      "logseqjournal://auth/callback?state=state&code=x#fragment",
      "logseqjournal://user@auth/callback?state=state&code=x",
      "logseqjournal://auth:123/callback?state=state&code=x"] {
      do {
        _ = try JournalCognitoOAuth.code(URL(string: callback)!, configuration: configuration, state: "state")
        preconditionFailure("Accepted an invalid OAuth callback")
      } catch {}
    }
    print("PASS interactive PKCE and callback validation, session operations delegated to the owner")
  }
}
