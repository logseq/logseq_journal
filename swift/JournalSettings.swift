import LUIAppleBackend
import SwiftUI
#if os(iOS)
import Combine
import UIKit
#endif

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

#if os(iOS)
private enum RefreshIssue {
  case restricted, lowPower, disabled

  init?(status: UIBackgroundRefreshStatus, lowPower: Bool) {
    if status == .restricted { self = .restricted }
    else if lowPower { self = .lowPower }
    else if status == .denied { self = .disabled }
    else { return nil }
  }

  @MainActor static var current: Self? {
    Self(status: UIApplication.shared.backgroundRefreshStatus,
         lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
  }
}

private struct BackgroundRefreshSection: View {
  let issue: RefreshIssue
  @Environment(\.openURL) private var openURL
  @State private var showGuidance = false

  var body: some View {
    let title = "Background App Refresh"
    Section {
      // Only iOS can turn refresh on. The switch reflects the system setting.
      Toggle(title, isOn: Binding(get: { false }, set: { showGuidance = $0 }))
        .disabled(issue == .restricted)
        .accessibilityIdentifier("journal-background-app-refresh")
        .alert(title, isPresented: $showGuidance) {
          if issue == .disabled, let url = URL(string: UIApplication.openSettingsURLString) {
            Button("Open Settings") { openURL(url) }
            Button("Cancel", role: .cancel) {}
          } else {
            Button("OK", role: .cancel) {}
          }
        } message: {
          if issue == .lowPower {
            Text("Low Power Mode pauses background sync. Turn it off in Settings → Battery.")
          } else {
            Text("""
              To sync in the background, turn on Background App Refresh in both places.

              Settings → General → Background App Refresh

              Settings → Apps → Logseq Journal
              """)
          }
        }
    } footer: {
      if issue == .restricted {
        Text("iOS restricts changes to this setting.")
      }
    }
  }
}
#endif

@MainActor enum JournalSettings {
  struct Properties: Decodable {
    let presented: Bool
  }
  struct View: SwiftUI.View {
    let context: LUIAppleExtensionViewContext
    private let preferences = JournalAssetPreferences(defaults: .standard)
    @State private var days = JournalAssetPreferences(defaults: .standard).recentDays
    @AppStorage(JournalReadingFont.preferenceKey) private var readingFont = JournalReadingFont.system
    #if os(iOS)
    @State private var refreshIssue = RefreshIssue.current
    #endif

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
            #if os(iOS)
            if let refreshIssue {
              BackgroundRefreshSection(issue: refreshIssue).id(refreshIssue)
            }
            #endif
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
          #if os(iOS)
          .onAppear { refreshIssue = .current }
          .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification),
                   NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange))
            .receive(on: DispatchQueue.main)) { _ in
              refreshIssue = .current
            }
          #endif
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
