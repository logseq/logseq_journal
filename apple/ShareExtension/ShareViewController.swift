import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@objc(ShareViewController)
final class ShareViewController: UIViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    guard let extensionContext else { return }
    let items = extensionContext.inputItems.compactMap { $0 as? NSExtensionItem }
    let providers = items.flatMap { $0.attachments ?? [] }
    let child = UIHostingController(rootView: ShareDraftView(
      providers: providers,
      itemText: items.compactMap { $0.attributedContentText?.string },
      title: items.count == 1 ? items.first?.attributedTitle?.string : nil,
      openJournal: { [weak self] completion in
        guard let self else { completion(false); return }
        self.openJournal(completion: completion)
      },
      complete: { extensionContext.completeRequest(returningItems: []) },
      cancel: { extensionContext.cancelRequest(withError: CocoaError(.userCancelled)) }))
    addChild(child)
    child.view.frame = view.bounds
    child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(child.view)
    child.didMove(toParent: self)
  }

  private func openJournal(completion: @escaping @MainActor (Bool) -> Void) {
    // Share extensions do not have a supported launcher. Try the public UIKit
    // responder chain and keep the durable draft if iOS refuses the request.
    var responder: UIResponder? = view.window
    while let current = responder {
      if let application = current as? UIApplication {
        application.open(JournalShareLocation.captureURL, options: [:], completionHandler: completion)
        return
      }
      responder = current.next
    }
    completion(false)
  }
}

private struct ShareDraftView: View {
  let providers: [NSItemProvider]
  let itemText: [String]
  let title: String?
  let openJournal: @MainActor (@escaping @MainActor (Bool) -> Void) -> Void
  let complete: @MainActor () -> Void
  let cancel: @MainActor () -> Void
  @State private var started = false
  @State private var saved = false
  @State private var message: String?

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 16) {
        if let message {
          Text(message).font(.footnote).foregroundStyle(.secondary)
        } else {
          ProgressView(saved ? "Opening Journal…" : "Preparing share…")
        }
        Spacer()
      }
      .padding()
      .navigationTitle("Journal")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if !saved {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
        } else if message != nil {
          ToolbarItem(placement: .confirmationAction) { Button("Done", action: complete) }
        }
      }
    }
    .task {
      guard !started else { return }
      started = true
      do {
        let draft = try await ShareDraft.prepare(providers, itemText: itemText, title: title)
        try Task.checkCancellation()
        try draft.commit()
        saved = true
        openJournal { opened in
          if opened { complete() }
          else { message = "Draft saved. Open Journal to continue editing in Capture." }
        }
      } catch is CancellationError {
        return
      } catch {
        message = ShareDraft.message(error)
      }
    }
  }
}

private final class ShareDraft {
  private struct Destination: Codable, Equatable {
    let account: String
    let graph: String
  }

  struct Image: Codable {
    let name: String
    let title: String
    let kind: String
  }

  private struct Manifest: Encodable {
    let destination: Destination
    let time: Int64
    let day: Int
    let minute: Int
    let text: String
    let images: [Image]
  }

  private enum Failure: Error { case setup, unsupported, limit, changed, storage }
  private static let maximumImageBytes = 32 * 1024 * 1024
  private static let maximumShareBytes = 128 * 1024 * 1024
  private static let maximumTextBytes = 256 * 1024
  private let root: URL
  private let temporary: URL
  private let final: URL
  private let manifest: Manifest
  private var committed = false

  private init(root: URL, temporary: URL, id: String, manifest: Manifest) {
    self.root = root
    self.temporary = temporary
    self.final = root.appending(path: id, directoryHint: .isDirectory)
    self.manifest = manifest
  }

  deinit {
    if !committed { try? FileManager.default.removeItem(at: temporary) }
  }

  static func message(_ error: Error) -> String {
    switch error as? Failure {
    case .setup: "Open Journal and select a writable graph, then share again."
    case .unsupported: "Share a web link, text, or photos."
    case .limit: "This share exceeds Journal’s draft limit, or there are too many pending shares."
    case .changed: "The Journal destination changed. Cancel and share again."
    case .storage, nil: "Journal couldn’t save this draft. Try again."
    }
  }

  private static func destination(_ root: URL) throws -> Destination {
    let file = root.appending(path: "destination.json")
    guard let data = try? Data(contentsOf: file), data.count <= 4096,
      let destination = try? JSONDecoder().decode(Destination.self, from: data)
    else { throw Failure.setup }
    return destination
  }

  @MainActor static func prepare(
    _ providers: [NSItemProvider], itemText: [String], title: String?
  ) async throws -> ShareDraft {
    guard let root = JournalShareLocation.inbox() else { throw Failure.setup }
    let destination = try destination(root)
    let id = UUID().uuidString.lowercased()
    let temporary = root.appending(path: ".partial-\(id)", directoryHint: .isDirectory)
    let manager = FileManager.default
    try manager.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [
      .posixPermissions: 0o700,
      .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
    ])
    var keep = false
    defer { if !keep { try? manager.removeItem(at: temporary) } }
    var strings: [String] = []
    for body in itemText {
      let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty && !strings.contains(text) { strings.append(text) }
    }
    var images: [Image] = []
    var total = 0
    guard providers.count <= 20 else { throw Failure.limit }
    for provider in providers {
      try Task.checkCancellation()
      if let identifier = provider.registeredTypeIdentifiers.first(where: {
        UTType($0)?.conforms(to: .image) == true
      }) {
        guard images.count < 9 else { throw Failure.limit }
        let ext = UTType(identifier)?.preferredFilenameExtension?.lowercased() ?? "img"
        let name = UUID().uuidString.lowercased()
        let location = temporary.appending(path: name)
        let bytes = try await copyImage(provider, identifier: identifier, to: location)
        total += bytes
        guard total <= maximumShareBytes else { throw Failure.limit }
        let title = provider.suggestedName.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
          .flatMap { $0.isEmpty ? nil : $0 } ?? "Photo \(images.count + 1)"
        images.append(Image(name: name, title: "\(title.prefix(150)).\(ext)", kind: ext))
      } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
        let url = try await loadText(provider, asURL: true),
        let scheme = URLComponents(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) {
        if !strings.contains(url) {
          if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty, title != url, !strings.contains(title) { strings.append(title) }
          strings.append(url)
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
        let text = try await loadText(provider, asURL: false)?.trimmingCharacters(in: .whitespacesAndNewlines),
        !text.isEmpty && !strings.contains(text) {
        strings.append(text)
      }
    }
    let text = strings.joined(separator: "\n")
    guard text.utf8.count <= maximumTextBytes else { throw Failure.limit }
    guard !text.isEmpty || !images.isEmpty else { throw Failure.unsupported }
    let now = Date()
    let calendar = Calendar(identifier: .gregorian)
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
    guard let year = parts.year, let month = parts.month, let day = parts.day,
      let hour = parts.hour, let minute = parts.minute else { throw Failure.storage }
    let manifest = Manifest(destination: destination, time: Int64(now.timeIntervalSince1970 * 1000),
      day: year * 10_000 + month * 100 + day, minute: hour * 60 + minute, text: text, images: images)
    keep = true
    return ShareDraft(root: root, temporary: temporary, id: id, manifest: manifest)
  }

  func commit() throws {
    let lock = open(root.appending(path: ".lock").path(percentEncoded: false), O_CREAT | O_WRONLY, 0o600)
    guard lock >= 0 else { throw Failure.storage }
    defer { close(lock) }
    guard flock(lock, LOCK_EX) == 0 else { throw Failure.storage }
    defer { flock(lock, LOCK_UN) }
    guard try Self.destination(root) == manifest.destination else { throw Failure.changed }
    let manager = FileManager.default
    let entries = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    let ready = entries.filter { UUID(uuidString: $0.lastPathComponent) != nil }
    guard ready.count < 16 else { throw Failure.limit }
    for stale in entries where stale.lastPathComponent.hasPrefix(".partial-") && stale != temporary {
      let modified = try? stale.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      if let modified, modified.timeIntervalSinceNow < -86_400 { try? manager.removeItem(at: stale) }
    }
    let files = (ready + [temporary]).flatMap {
      (try? manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    }
    let queuedBytes = files.reduce(0) { total, file in
      total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    guard queuedBytes <= 256 * 1024 * 1024 else { throw Failure.limit }
    let data = try JSONEncoder().encode(manifest)
    try data.write(to: temporary.appending(path: "item.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    try manager.moveItem(at: temporary, to: final)
    committed = true
  }

  @MainActor private static func loadText(_ provider: NSItemProvider, asURL: Bool) async throws -> String? {
    try await withCheckedThrowingContinuation { continuation in
      let kind = asURL ? UTType.url : UTType.plainText
      provider.loadItem(forTypeIdentifier: kind.identifier, options: nil) { value, error in
        if let error { continuation.resume(throwing: error) }
        else if asURL { continuation.resume(returning: (value as? URL)?.absoluteString ?? (value as? String)) }
        else { continuation.resume(returning: value as? String) }
      }
    }
  }

  @MainActor private static func copyImage(_ provider: NSItemProvider, identifier: String, to destination: URL) async throws -> Int {
    try await withCheckedThrowingContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
        continuation.resume(with: Result {
          if let error { throw error }
          guard let url else { throw Failure.unsupported }
          let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
          guard values.isRegularFile == true, let size = values.fileSize,
            size > 0, size <= maximumImageBytes else { throw Failure.limit }
          try FileManager.default.copyItem(at: url, to: destination)
          try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destination.path(percentEncoded: false))
          return size
        })
      }
    }
  }
}
