import Foundation
import OSLog
import SwiftUI
import LUIAppleBackend

/// Reproduces `Lui_extension.fingerprint` in OCaml (src/lui_extension.ml):
/// the backend rejects `create-extension` ops whose fingerprint does not
/// match the registered schema byte-for-byte.
enum JournalExtensionFingerprint {
  struct Property {
    let name: String
    let kind: String
    let required: Bool
    let defaultValue: String?
  }
  struct Event {
    let name: String
    let fields: [(name: String, kind: String, required: Bool)]
  }

  static func make(
    identifier: String,
    profiles: [String],
    standardChildren: Bool,
    children: [String],
    properties: [Property],
    events: [Event]
  ) -> String {
    func token(_ value: String) -> String {
      "\(value.utf8.count):\(value)"
    }
    func propertyToken(_ property: Property) -> String {
      let fallback = property.defaultValue.map { "some:s\(token($0))" } ?? "none"
      return token(property.name) + ":" + property.kind + ":"
        + (property.required ? "required" : "optional") + ":" + fallback
    }
    func eventToken(_ event: Event) -> String {
      let fields = event.fields
        .map { token($0.name) + ":" + $0.kind + ":"
               + ($0.required ? "required" : "optional") }
        .sorted()
        .joined(separator: ",")
      return token(event.name) + "[" + fields + "]"
    }
    return "lui-extension-v1|" + token(identifier)
      + "|profiles:" + profiles.sorted().joined(separator: ",")
      + "|standard-children:" + (standardChildren ? "1" : "0")
      + "|children:" + children.sorted().map(token).joined(separator: ",")
      + "|properties:" + properties.map(propertyToken).sorted().joined(separator: ",")
      + "|events:" + events.map(eventToken).sorted().joined(separator: ",")
  }
}

@MainActor enum JournalExtensions {
  private static let appleProfiles = ["macos/swiftui", "ios/swiftui"]
  private static let payloadProperty =
    JournalExtensionFingerprint.Property(
      name: "payload", kind: "string", required: true, defaultValue: nil)
  private static let scrollRequestProperty =
    JournalExtensionFingerprint.Property(
      name: "scroll_request", kind: "string", required: false, defaultValue: nil)
  private static let event =
    JournalExtensionFingerprint.Event(
      name: "event",
      fields: [(name: "id", kind: "int", required: true),
               (name: "payload", kind: "string", required: true)])

  private static func fingerprint(
    identifier: String, profiles: [String], standardChildren: Bool, events: Bool
  ) -> String {
    JournalExtensionFingerprint.make(
      identifier: identifier, profiles: profiles,
      standardChildren: standardChildren, children: standardChildren ? journalChildIdentifiers : [],
      properties: identifier == "journal-list" ? [payloadProperty, scrollRequestProperty] : [payloadProperty],
      events: events ? [event] : [])
  }

  /// Journal native views nest (chrome slots hold page content including
  /// other chrome sections and lists; list rows hold native LUI media and
  /// chrome section headers), so every component accepts all journal
  /// extensions as children. Must stay in sync with `journal_lui_native.ml`.
  private static let journalChildIdentifiers = [
    "journal-chrome",
    "journal-asset-import",
    "journal-asset-settings",
    "journal-list",
    "journal-image-preview",
  ]

  private static let eventSchema = LUIExtensionEvent(
    name: "event",
    fields: [
      .init(name: "id", kind: .int, isRequired: true),
      .init(name: "payload", kind: .string, isRequired: true),
    ])

  /// Decodes the required `payload` string property into the same Codable
  /// `Properties` structs the bonsai native views decoded.
  static func decode<Properties: Decodable>(
    _ type: Properties.Type, context: LUIAppleExtensionViewContext
  ) -> Properties? {
    let property = context.property("payload")
    guard case let .string(json) = property else {
      report(context:context,code:"diagnostic.nativePropsDecode." + (property == nil ? "missingPayload" : "typeMismatch"))
      return nil
    }
    do { return try JournalSafeDiagnostic.decode(type,from:Data(json.utf8)) }
    catch {
      report(context:context,code:"diagnostic.nativePropsDecode." + JournalSafeDiagnostic.classify(error).rawValue)
      return nil
    }
  }

  /// Reuse the registered event envelope for fixed diagnostic codes. The OCaml
  /// adapter checks the mounted node and coalesces repeat reports in its scope.
  static func report(context: LUIAppleExtensionViewContext, code: String) {
    let revision = context.revision
    guard revision >= 0 else { return } // Unmounted/retired context.
    // Decoding may run in SwiftUI.body. Deliver after that render and discard
    // the report if its node has changed or disappeared in the meantime.
    Task { @MainActor in
      guard context.revision == revision else { return }
      do {
        try context.emit(name: "event", values: ["id": .int(-1), "payload": .string(code)])
      } catch {
        if context.revision == revision {
          Logger(subsystem: "com.logseq.journal", category: "native")
            .error("Native diagnostic delivery failed (native.report.failed)")
        }
      }
    }
  }

  /// Forwards one journal event on the `"event"` schema, matching the old
  /// `BonsaiNativeEvent(id, payload)` contract. Returns delivery success.
  @discardableResult
  static func emit(
    context: LUIAppleExtensionViewContext, id: Int = 1, payload: Data,
    requiresInteraction: Bool = true
  ) -> Bool {
    guard !requiresInteraction || context.isUserInteractionEnabled else { return false }
    do {
      try context.emit(name: "event", values: [
        "id": .int(id), "payload": .string(String(decoding: payload, as: UTF8.self)),
      ])
      return true
    } catch {
      let reason:JournalSafeDiagnostic
      if case let LUIBackendError.invalidBatch(source) = error { reason = .backendBatch(source) }
      else { reason = .classify(error) }
      report(context: context, code: "diagnostic.nativeEventDelivery." + reason.rawValue)
      return false
    }
  }

  private static func journalExtension(
    identifier: String, profiles: [String], standardChildren: Bool, events: Bool,
    viewFactory: @escaping LUIAppleExtension.ViewFactory
  ) -> LUIAppleExtension {
    LUIAppleExtension(
      identifier: identifier,
      fingerprint: fingerprint(
        identifier: identifier, profiles: profiles,
        standardChildren: standardChildren, events: events),
      acceptsStandardChildren: standardChildren,
      childIdentifiers: standardChildren ? journalChildIdentifiers : [],
      properties: identifier == "journal-list"
        ? [.init(name: "payload", kind: .string, isRequired: true),
           .init(name: "scroll_request", kind: .string)]
        : [.init(name: "payload", kind: .string, isRequired: true)],
      events: events ? [eventSchema] : [],
      viewFactory: viewFactory)
  }

  static func chromeExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-chrome", profiles: appleProfiles,
      standardChildren: true, events: true) { context in
      AnyView(JournalChrome.View(context: context))
    }
  }

  static func assetImportExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-asset-import", profiles: appleProfiles,
      standardChildren: true, events: true) { context in
      AnyView(JournalAssetImport.View(context: context))
    }
  }

  static func settingsExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-asset-settings", profiles: appleProfiles,
      standardChildren: true, events: true) { context in
      AnyView(JournalSettings.View(context: context))
    }
  }

  static func listExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-list", profiles: appleProfiles,
      standardChildren: true, events: true) { context in
      AnyView(JournalList.View(context: context))
    }
  }

  static func imagePreviewExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-image-preview", profiles: appleProfiles,
      standardChildren: true, events: true) { context in
      AnyView(JournalImagePreview.View(context: context))
    }
  }

  static func videoThumbnailExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-video-thumbnail", profiles: appleProfiles,
      standardChildren: false, events: true) { context in
      AnyView(JournalVideoAsset.Thumbnail(context: context))
    }
  }

  private struct ImageDimensionsReader: View {
    private struct Source: Decodable, Equatable {
      let path: String
      let checksum: String?
    }

    let context: LUIAppleExtensionViewContext

    var body: some View {
      let _ = context.revision
      let source = JournalExtensions.decode(Source.self, context: context)
      Color.clear
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: source) {
          guard let source else { return }
          let dimensions = await Task.detached(priority: .utility) {
            JournalImageDimensions.read(path: source.path)
          }.value
          guard !Task.isCancelled, JournalExtensions.decode(Source.self, context: context) == source,
            let dimensions,
            let payload = try? JSONEncoder().encode(dimensions) else { return }
          JournalExtensions.emit(context: context, payload: payload, requiresInteraction: false)
        }
    }
  }

  static func imageDimensionsExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-image-dimensions", profiles: appleProfiles,
      standardChildren: false, events: true) { context in
      AnyView(ImageDimensionsReader(context: context))
    }
  }

  private struct TransferProgress: Decodable {
    let label: String
    let value: Double?
  }

  private struct IndeterminateLinearProgress: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      Capsule().fill(.tint).opacity(0.2)
        .overlay {
          if reduceMotion {
            segment(at: .center)
          } else {
            Capsule().fill(.tint)
              .phaseAnimator([false, true]) { capsule, atEnd in
                capsule.scaleEffect(x: 0.28, y: 1, anchor: atEnd ? .trailing : .leading)
              } animation: { _ in
                .easeInOut(duration: 0.9)
              }
          }
        }
        .frame(height: 4)
        .accessibilityElement(children: .ignore)
    }

    private func segment(at anchor: UnitPoint) -> some View {
      Capsule().fill(.tint).scaleEffect(x: 0.28, y: 1, anchor: anchor)
    }
  }

  private static func transferProgressExtension() -> LUIAppleExtension {
    journalExtension(identifier: "journal-transfer-progress", profiles: appleProfiles,
      standardChildren: false, events: false) { context in
      guard let progress = decode(TransferProgress.self, context: context) else {
        return AnyView(EmptyView())
      }
      return AnyView(
        Group {
          if let value = progress.value {
            ProgressView(value: value)
              .progressViewStyle(.linear)
          } else {
            IndeterminateLinearProgress()
          }
        }
        .accessibilityLabel(progress.label)
        .allowsHitTesting(false)
      )
    }
  }

  static func registry() throws -> LUIAppleExtensionRegistry {
    let registry = LUIAppleExtensionRegistry()
    try LUINavigation.register(in: registry)
    for journalExtension in [
      chromeExtension(),
      assetImportExtension(),
      settingsExtension(),
      listExtension(),
      imagePreviewExtension(),
      imageDimensionsExtension(),
      videoThumbnailExtension(),
      transferProgressExtension(),
    ] {
      try registry.register(journalExtension)
    }
    return registry
  }
}
