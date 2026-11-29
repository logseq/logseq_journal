import SwiftUI

extension EnvironmentValues {
  @Entry fileprivate var openJournalCode: ((JournalCodeBlock.Source) -> Void)? = nil
  @Entry var openJournalCodeBlockDetail: (() -> Void)? = nil
}

enum JournalCodeBlock {
  struct Source: Decodable, Hashable {
    private enum CodingKeys: String, CodingKey { case language, text }

    let language: String?
    let text: String
    let lines: [String]

    init(from decoder: any Decoder) throws {
      let props = try decoder.container(keyedBy: CodingKeys.self)
      language = try props.decodeIfPresent(String.self, forKey: .language)
      text = try props.decode(String.self, forKey: .text)
      // The fenced body ends with a source line terminator, even when its last line is blank.
      lines = Array(text.replacingOccurrences(of: "\r\n", with: "\n")
        .components(separatedBy: "\n").dropLast())
    }
  }

  /// Owns the native destination outside the outline's virtualized rows.
  struct Navigation<Content: View>: View {
    @State private var selected: Source?
    @ViewBuilder let content: () -> Content

    var body: some View {
      content()
        .environment(\.openJournalCode, { selected = $0 })
        .navigationDestination(item: $selected) { Reader(source: $0) }
    }
  }

  struct Preview: View {
    private static let lineLimit = 8
    let source: Source
    @Environment(\.openJournalCode) private var openCode
    @Environment(\.openJournalCodeBlockDetail) private var openBlockDetail
    @State private var copiedAt: ContinuousClock.Instant?
    @State private var copyFailed = false

    @ViewBuilder private var languageLabel: some View {
      let label = Text(source.language ?? "Code")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.leading, 12)
      if let openBlockDetail {
        Button(action: openBlockDetail) {
          label
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open block")
      } else {
        label
      }
    }

    var body: some View {
      let expandable = source.lines.count > Self.lineLimit && openCode != nil
      let preview = source.lines.prefix(Self.lineLimit)
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 0) {
          languageLabel
          Spacer(minLength: 4)
          if expandable {
            Button {
              openCode?(source)
            } label: {
              Image(systemName: "arrow.up.left.and.arrow.down.right")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Show all \(source.lines.count) lines")
            .accessibilityIdentifier("journal-code-expand")
          }
          Button {
            guard JournalClipboard.write(source.text) else {
              copiedAt = nil
              copyFailed = true
              return
            }
            copiedAt = .now
            AccessibilityNotification.Announcement("Code copied").post()
          } label: {
            Image(systemName: copiedAt == nil ? "document.on.document" : "checkmark")
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Copy code")
          .accessibilityIdentifier("journal-code-copy")
          .task(id: copiedAt) {
            guard let copiedAt else { return }
            do { try await ContinuousClock().sleep(until: copiedAt + .seconds(2)) }
            catch { return }
            if self.copiedAt == copiedAt { self.copiedAt = nil }
          }
        }
        if !preview.isEmpty {
          if expandable {
            NumberedLines(lines: preview)
              .onTapGesture { openCode?(source) }
          } else {
            NumberedLines(lines: preview)
          }
        }
      }
      .background(.background, in: .rect(cornerRadius: 10))
      .clipShape(.rect(cornerRadius: 10))
      .overlay {
        RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary)
          .allowsHitTesting(false)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("journal-code-preview")
      .alert("Couldn’t copy code", isPresented: $copyFailed) {
        Button("OK", role: .cancel) { }
      }
    }
  }

  private struct Reader: View {
    let source: Source

    var body: some View {
      ScrollView {
        NumberedLines(lines: source.lines[...])
      }
      .background(.background)
      .navigationTitle(source.language ?? "Code")
      #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(.visible, for: .navigationBar)
      #endif
      .accessibilityIdentifier("journal-code-reader")
    }
  }

  private struct NumberedLines: View {
    let lines: ArraySlice<String>

    var body: some View {
      let gutter = (1...lines.count).map { String($0) }.joined(separator: "\n")
      let code = lines.map { $0.isEmpty ? " " : $0 }.joined(separator: "\n")
      HStack(alignment: .top, spacing: 0) {
        Text(verbatim: gutter)
          .multilineTextAlignment(.trailing)
          .foregroundStyle(.secondary)
          .fixedSize()
          .padding(.vertical, 10)
          .padding(.horizontal, 10)
          .background(.quaternary.opacity(0.5))
          .accessibilityHidden(true)

        ScrollView(.horizontal) {
          Text(verbatim: code)
            .fixedSize()
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .accessibilityIdentifier("journal-code-lines")
        }
        .defaultScrollAnchor(.leading)
        .layoutDirectionBehavior(.fixed)
        .environment(\.layoutDirection, .leftToRight)
      }
      .font(.system(.footnote, design: .monospaced))
      .lineSpacing(4)
      .environment(\.layoutDirection, .leftToRight)
    }
  }
}
