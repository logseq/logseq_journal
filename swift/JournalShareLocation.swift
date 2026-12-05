import Foundation

enum JournalShareLocation {
  static let group = "group.com.logseq.journal"
  static let captureURL = URL(string: "logseqjournal-share://capture")!

  static func inbox() -> URL? {
    #if os(iOS)
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
      .resolvingSymlinksInPath().appending(path: "ShareInbox-v1", directoryHint: .isDirectory)
    #else
    return nil
    #endif
  }

  static func wrapStartup(_ payload: Data) -> Data {
    guard let inbox = inbox() else { return payload }
    let path = Data(inbox.path(percentEncoded: false).utf8)
    guard path.count <= 4096 else { return payload }
    var wrapped = Data("JSH1".utf8)
    wrapped.append(UInt8(path.count & 255))
    wrapped.append(UInt8(path.count >> 8))
    wrapped.append(path)
    wrapped.append(payload)
    return wrapped
  }
}
