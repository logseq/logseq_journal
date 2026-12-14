import SwiftUI
import UniformTypeIdentifiers

struct JournalDiagnostics: View {
  struct Overview: Decodable {
    let sync: String
    let startup: String
    let graph: String
    let pending: Int?
    let hasProblems: Bool
    let hasTransfers: Bool
    let uploadCount: Int
  }

  struct Logs: Decodable {
    let day: String?
    let days: [String]
    let text: String
    let notices: [String]
    let older: Bool
    let loading: Bool
  }

  let overview: Overview?
  let logs: Logs?
  let child: (Int) -> AnyView
  let send: (String) -> Void

  var body: some View {
    VStack(spacing: 0) {
      Picker("Diagnostics", selection: Binding(
        get: { logs != nil },
        set: { send($0 ? "logs" : "overview") }
      )) {
        Text("Overview").tag(false)
        Text("App logs").tag(true).accessibilityIdentifier("journal-diagnostics-logs")
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, 20)
      .padding(.vertical, 12)

      if let overview {
        overviewForm(overview)
      } else if let logs {
        logText(logs)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private func overviewForm(_ state: Overview) -> some View {
    Form {
      Section {
        HStack(spacing: 12) {
          if state.sync == "Failed" {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
          } else {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
          }
          VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Sync", value: state.sync)
            if let count = state.pending {
              Text(count == 1 ? "1 change waiting to sync" : "\(count) changes waiting to sync")
                .font(.subheadline).foregroundStyle(.secondary)
            }
          }
        }
        if state.hasProblems { child(0) }
      }
      Section("System") {
        LabeledContent {
          Text(state.startup)
        } label: {
          Label("Startup", systemImage: "power")
        }
        LabeledContent {
          Text(state.graph)
        } label: {
          Label("Graph", systemImage: "square.stack.3d.up")
        }
        if state.hasTransfers {
          DisclosureGroup {
            child(1)
          } label: {
            LabeledContent {
              if state.uploadCount == 1 { Text("1 upload") }
              else if state.uploadCount > 1 { Text("\(state.uploadCount) uploads") }
            } label: {
              Label("Attachments", systemImage: "paperclip")
            }
          }
        }
      }
      Section {
        DisclosureGroup {
          child(2)
        } label: {
          Label("Technical details", systemImage: "gearshape")
        }
      }
    }
    .formStyle(.grouped)
    .tint(.secondary)
  }

  @ViewBuilder private func logText(_ logs: Logs) -> some View {
    if logs.loading {
      ProgressView("Loading logs…").frame(maxHeight: .infinity)
    } else {
      if let day = logs.day {
        HStack {
          Menu {
            ForEach(logs.days, id: \.self) { date in
              Button { send(date) } label: {
                if date == day { Label(date, systemImage: "checkmark") }
                else { Text(date) }
              }
            }
          } label: {
            HStack(spacing: 6) {
              Text(day).monospacedDigit()
              Image(systemName: "chevron.down").font(.caption)
            }
            .frame(minHeight: 44)
          }
          .accessibilityIdentifier("journal-log-date")
          Spacer()
          ShareLink(item: DailyLog(day: day), preview: SharePreview(day + ".jsonl")) {
            Label("Export", systemImage: "square.and.arrow.up").frame(minHeight: 44)
          }
          .accessibilityHint("Share the full JSONL file for this day")
          .accessibilityIdentifier("journal-log-export")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 18)
        Divider()
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          ForEach(logs.notices, id: \.self) { Text($0).foregroundStyle(.secondary) }
          if !logs.text.isEmpty {
            Text(verbatim: logs.text)
              .font(.system(.footnote, design: .monospaced))
              .lineSpacing(4)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
          if logs.older {
            Button("Older entries") { send("older") }
              .frame(minHeight: 44)
              .accessibilityIdentifier("journal-log-older")
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
      }
    }
  }
}

private struct DailyLog: Transferable {
  let day: String

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(exportedContentType: .data) { item in
      guard item.day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
        throw CocoaError(.fileReadInvalidFileName)
      }
      let directory = URL.applicationSupportDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory)
      let file = directory.appending(component: item.day + ".jsonl")
      let manager = FileManager.default
      let parent = try manager.attributesOfItem(atPath: directory.path)
      let attributes = try manager.attributesOfItem(atPath: file.path)
      guard parent[.type] as? FileAttributeType == .typeDirectory,
            attributes[.type] as? FileAttributeType == .typeRegular,
            attributes[.referenceCount] as? Int == 1,
            attributes[.ownerAccountID] as? UInt32 == getuid() else {
        throw CocoaError(.fileReadNoPermission)
      }
      return SentTransferredFile(file)
    }
    .suggestedFileName { $0.day + ".jsonl" }
  }
}
