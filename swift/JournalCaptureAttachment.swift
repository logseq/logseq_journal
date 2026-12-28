import Foundation

/// Helpers shared by the existing attachment import host for the iOS Capture
/// image editor: request identity and fenced edited/dismissed events. The
/// editor presentation lives in a private modifier of `JournalAssetImport.View`
/// so the extension registry and picker lifecycle stay unchanged.
@MainActor enum JournalCaptureAttachment {
  struct EditRequest: Decodable, Equatable, Identifiable {
    let id: Int
    let token: String
    let path: String
    let title: String
    let sourceIdentity: String?
  }

  static func editedPick(
    for request: EditRequest, path: String, ext: String
  ) -> JournalAssetImport.Pick {
    JournalAssetImport.Pick(
      operation: UUID().uuidString.lowercased(),
      asset: UUID().uuidString.lowercased(),
      localMutation: UUID().uuidString.lowercased(),
      metadataMutation: UUID().uuidString.lowercased(),
      path: path,
      title: JournalAssetStaging.editedTitle(request.title, ext: ext),
      type: ext,
      sourceIdentity: request.sourceIdentity)
  }

  static func editedEvent(
    for request: EditRequest, pick: JournalAssetImport.Pick
  ) -> JournalAssetImport.Event {
    var event = JournalAssetImport.Event(action: "edited")
    event.selection = pick
    event.token = request.token
    event.request = JournalAssetImport.Request(
      id: request.id, source: nil, staged: nil, maxSelections: nil)
    return event
  }

  static func dismissedEvent(for request: EditRequest) -> JournalAssetImport.Event {
    var event = JournalAssetImport.Event(action: "edit-dismissed")
    event.token = request.token
    event.request = JournalAssetImport.Request(
      id: request.id, source: nil, staged: nil, maxSelections: nil)
    return event
  }
}
