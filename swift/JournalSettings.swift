import LUIAppleBackend
import SwiftUI

enum JournalReadingFont: String, CaseIterable {
  case system, serif, monospaced

  static let preferenceKey = "journalReadingFont"

  var title: LocalizedStringKey {
    switch self {
    case .system: "System Default"
    case .serif: "Serif"
    case .monospaced: "Monospaced"
    }
  }

  var design: Font.Design {
    switch self {
    case .system: .default
    case .serif: .serif
    case .monospaced: .monospaced
    }
  }
}

extension EnvironmentValues {
  @Entry var journalReadingFont: JournalReadingFont = .system
}

@MainActor enum JournalSettings {
  struct Properties: Decodable {
    let presented: Bool
  }
  struct View: SwiftUI.View {
    let context: LUIAppleExtensionViewContext
    private let preferences = JournalAssetPreferences(defaults: .standard)
    @State private var days = JournalAssetPreferences(defaults: .standard).recentDays
    @AppStorage(JournalReadingFont.preferenceKey) private var readingFont = JournalReadingFont.system

    private var properties: Properties? {
      JournalExtensions.decode(Properties.self, context: context)
    }

    private func emit(_ value: String) {
      JournalExtensions.emit(context: context, payload: Data(value.utf8))
    }
    var body: some SwiftUI.View {
      ZStack {
        context.content
        // Settings is mounted without children. EmptyView cannot own a sheet.
        Color.clear.frame(width: 0, height: 0)
      }
      .onChange(of: days) { _, value in
        if preferences.save(recentDays: value) { emit("days:\(value)") }
      }
      .sheet(isPresented: Binding(
        get: { properties?.presented == true },
        set: { if !$0 { emit("dismissed") } })) {
        NavigationStack {
          Form {
            Section {
              Picker("Reading font", selection: $readingFont) {
                ForEach(JournalReadingFont.allCases, id: \.self) { font in
                  Text(font.title).tag(font)
                }
              }
              .pickerStyle(.menu)
              .accessibilityIdentifier("journal-reading-font")

              Text("Today I made time to write.\n今天留了一点时间写日记。")
                .font(.system(.body, design: readingFont.design))
                .accessibilityIdentifier("journal-reading-font-preview")
            } header: {
              Text("Appearance")
            } footer: {
              Text("Applies to block text in lists and details.")
            }
            Section {
              Stepper("Recent journal days: \(days)", value: $days, in: JournalAssetPreferences.allowedDays)
                .accessibilityIdentifier("journal-recent-attachment-days")
            } header: {
              Text("Offline attachments")
            } footer: {
              Text("Set to 0 to disable recent-journal downloads. Favorites always include their complete subtrees.")
            }
          }
          .formStyle(.grouped)
          .navigationTitle("Settings")
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              JournalSheetDismissButton(label: "Done") { emit("dismissed") }
                .accessibilityIdentifier("journal-settings-close")
            }
          }
        }
        .presentationSizing(.form)
        .presentationDetents([.medium, .large])
        .frame(minWidth: 360, idealWidth: 440, minHeight: 280)
      }
    }
  }
}
