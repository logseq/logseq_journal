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
  @Environment(\.locale) private var locale
  @State private var showGuidance = false

  private func localized(_ english: String, _ simplified: String, _ traditional: String) -> String {
    guard locale.language.languageCode == "zh" else { return english }
    return locale.language.script == "Hant" ? traditional : simplified
  }

  var body: some View {
    let title = localized("Background App Refresh", "后台 App 刷新", "背景 App 重新整理")
    Section {
      // Only iOS can turn refresh on. The switch reflects the system setting.
      Toggle(title, isOn: Binding(get: { false }, set: { showGuidance = $0 }))
        .disabled(issue == .restricted)
        .accessibilityIdentifier("journal-background-app-refresh")
        .alert(title, isPresented: $showGuidance) {
          if issue == .disabled, let url = URL(string: UIApplication.openSettingsURLString) {
            Button(localized("Open App Settings", "打开 App 设置", "開啟 App 設定")) { openURL(url) }
            Button(localized("Cancel", "取消", "取消"), role: .cancel) {}
          } else {
            Button(localized("OK", "好", "好"), role: .cancel) {}
          }
        } message: {
          if issue == .lowPower {
            Text(localized(
              "Low Power Mode pauses background sync. Turn it off in Settings → Battery.",
              "低电量模式会暂停后台同步。你可以在「设置 → 电池」中关闭低电量模式。",
              "低耗電模式會暫停背景同步。你可以在「設定 → 電池」中關閉低耗電模式。"))
          } else {
            Text(localized(
              "For background sync, go to Settings → General → Background App Refresh. Turn on both Background App Refresh and Logseq Journal.",
              "要启用后台同步，请前往「设置 → 通用 → 后台 App 刷新」，打开总开关和 Logseq Journal 的开关。",
              "若要啟用背景同步，請前往「設定 → 一般 → 背景 App 重新整理」，開啟總開關和 Logseq Journal 的開關。"))
          }
        }
    } footer: {
      if issue == .restricted {
        Text(localized("iOS restricts changes to this setting.", "iOS 已限制更改此设置。", "iOS 已限制更改此設定。"))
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
