import SwiftUI

extension EnvironmentValues {
  @Entry var openJournalCodeBlockDetail: (() -> Void)? = nil
}

enum JournalCodeBlock {
  struct Source: Decodable, Hashable {
    private enum CodingKeys: String, CodingKey { case text, language }

    let text: String
    let language: String?
    let lines: [String]

    init(from decoder: any Decoder) throws {
      let props = try decoder.container(keyedBy: CodingKeys.self)
      text = try props.decode(String.self, forKey: .text)
      language = try props.decodeIfPresent(String.self, forKey: .language)
      var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
      if lines.last == "" { lines.removeLast() }
      self.lines = lines
    }
  }

  // Shared copy behavior for the preview button and the reader options menu:
  // clipboard write, transient checkmark feedback, accessibility announcement
  // and failure alert state.
  @MainActor @Observable
  final class Copier {
    private(set) var copiedAt: ContinuousClock.Instant?
    var copyFailed = false

    func copy(_ text: String) {
      guard JournalClipboard.write(text) else {
        copiedAt = nil
        copyFailed = true
        return
      }
      let at = ContinuousClock.Instant.now
      copiedAt = at
      AccessibilityNotification.Announcement("Code copied").post()
      Task { [weak self] in
        do { try await ContinuousClock().sleep(until: at + .seconds(2)) }
        catch { return }
        self?.clearCopied(at)
      }
    }

    private func clearCopied(_ at: ContinuousClock.Instant) {
      if copiedAt == at { copiedAt = nil }
    }
  }

  struct Preview: View {
    private static let lineLimit = 8
    let source: Source
    var open: (() -> Void)? = nil
    @Environment(\.openJournalCodeBlockDetail) private var openBlockDetail
    @State private var copier = Copier()

    @ViewBuilder private var codeLabel: some View {
      let label = Text("Code")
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
      let expandable = source.lines.count > Self.lineLimit && open != nil
      let preview = source.lines.prefix(Self.lineLimit)
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 0) {
          codeLabel
          Spacer(minLength: 4)
          if expandable {
            Button {
              open?()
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
            copier.copy(source.text)
          } label: {
            Image(systemName: copier.copiedAt == nil ? "document.on.document" : "checkmark")
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Copy code")
          .accessibilityIdentifier("journal-code-copy")
        }
        if !preview.isEmpty {
          let numbered = NumberedLines(lines: preview, language: source.language)
          if expandable {
            numbered.onTapGesture { open?() }
          } else {
            numbered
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
      .alert("Couldn’t copy code", isPresented: $copier.copyFailed) {
        Button("OK", role: .cancel) { }
      }
    }
  }

  struct Reader: View {
    let source: Source
    @State private var copier = Copier()

    var body: some View {
      ScrollView {
        NumberedLines(lines: source.lines[...], language: source.language, selectable: true)
      }
      .background(.background)
      .navigationTitle("Code")
      #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(.visible, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            Button {
              copier.copy(source.text)
            } label: {
              Label("Copy", systemImage: "doc.on.doc")
            }
          } label: {
            Image(systemName: copier.copiedAt == nil ? "ellipsis" : "checkmark")
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .accessibilityLabel("Block options")
          .accessibilityIdentifier("journal-code-reader-options")
        }
      }
      #endif
      .accessibilityIdentifier("journal-code-reader")
      .alert("Couldn’t copy code", isPresented: $copier.copyFailed) {
        Button("OK", role: .cancel) { }
      }
    }
  }

  #if os(iOS)
  // SwiftUI `textSelection` only exposes whole-text menu operations on iOS 26
  // and earlier; range selection with handles requires iOS 27. A read-only
  // UITextView provides real range selection today.
  private struct SelectableCodeText: UIViewRepresentable {
    let code: String
    let highlighted: AttributedString?
    var selectable = true
    var alignment: NSTextAlignment = .left
    var textColor: UIColor = .label

    private static func makeFont() -> UIFont {
      let preferred = UIFont.preferredFont(forTextStyle: .footnote)
      let descriptor = preferred.fontDescriptor.withDesign(.monospaced) ?? preferred.fontDescriptor
      return UIFont(descriptor: descriptor, size: preferred.pointSize)
    }

    private func attributedText() -> NSAttributedString {
      let font = Self.makeFont()
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = alignment
      // Blank lines collapse to less than the font's natural height unless the
      // fragment height is pinned; the gutter assumes a uniform pitch.
      paragraph.lineSpacing = 4
      paragraph.minimumLineHeight = font.lineHeight
      paragraph.maximumLineHeight = font.lineHeight
      let result = NSMutableAttributedString(string: code, attributes: [
        .font: font,
        .paragraphStyle: paragraph,
        .foregroundColor: textColor,
      ])
      // The NSAttributedString conversion drops SwiftUI-scoped colors, so walk
      // the highlight runs directly and translate offsets to UTF-16.
      if let highlighted {
        let characters = highlighted.characters
        var position = characters.startIndex
        var utf16Offset = 0
        for run in highlighted.runs {
          utf16Offset += String(characters[position..<run.range.lowerBound]).utf16.count
          let length = String(characters[run.range]).utf16.count
          if let color = run.foregroundColor {
            result.addAttribute(
              .foregroundColor, value: UIColor(color),
              range: NSRange(location: utf16Offset, length: length))
          }
          utf16Offset += length
          position = run.range.upperBound
        }
      }
      return result
    }

    func makeUIView(context: Context) -> UITextView {
      let view = UITextView()
      view.isEditable = false
      view.isSelectable = selectable
      view.isScrollEnabled = false
      view.backgroundColor = .clear
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.textContainer.widthTracksTextView = false
      view.textDragInteraction?.isEnabled = false
      if selectable {
        view.accessibilityIdentifier = "journal-code-lines"
      } else {
        view.isAccessibilityElement = false
      }
      view.attributedText = attributedText()
      return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
      let text = attributedText()
      if view.attributedText != text {
        view.attributedText = text
        view.invalidateIntrinsicContentSize()
      }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
      uiView.sizeThatFits(CGSize(width: CGFloat(1_000_000), height: CGFloat(1_000_000)))
    }
  }
  #endif

  private struct NumberedLines: View {
    let lines: ArraySlice<String>
    let language: String?
    var selectable = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var highlighted: (request: JournalCodeHighlight.Request, text: AttributedString)?

    var body: some View {
      let gutter = (1...lines.count).map { String($0) }.joined(separator: "\n")
      // SwiftUI Text collapses empty lines; UITextView renders them natively,
      // so only the non-selectable preview substitutes placeholder spaces.
      let code = lines.map { !selectable && $0.isEmpty ? " " : $0 }.joined(separator: "\n")
      let request = language.map {
        JournalCodeHighlight.Request(code: code, language: $0, dark: colorScheme == .dark)
      }
      let text = highlighted.flatMap { $0.request == request ? $0.text : nil }
        .map(Text.init) ?? Text(verbatim: code)
      HStack(alignment: .top, spacing: 0) {
        // The reader renders the gutter through the same UITextView metrics as
        // the code; SwiftUI and UIKit line pitch differ enough to drift.
        #if os(iOS)
        if selectable {
          SelectableCodeText(code: gutter, highlighted: nil, selectable: false,
                             alignment: .right, textColor: .secondaryLabel)
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .background(.quaternary.opacity(0.5))
            .accessibilityHidden(true)
        } else {
          Text(verbatim: gutter)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(.secondary)
            .fixedSize()
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .background(.quaternary.opacity(0.5))
            .accessibilityHidden(true)
        }
        #else
        Text(verbatim: gutter)
          .multilineTextAlignment(.trailing)
          .foregroundStyle(.secondary)
          .fixedSize()
          .padding(.vertical, 10)
          .padding(.horizontal, 10)
          .background(.quaternary.opacity(0.5))
          .accessibilityHidden(true)
        #endif

        ScrollView(.horizontal) {
          #if os(iOS)
          if selectable {
            SelectableCodeText(code: code, highlighted: highlighted.flatMap {
              $0.request == request ? $0.text : nil
            })
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
          } else {
            text
              .fixedSize()
              .padding(.vertical, 10)
              .padding(.horizontal, 10)
              .accessibilityIdentifier("journal-code-lines")
          }
          #else
          text
            .fixedSize()
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .accessibilityIdentifier("journal-code-lines")
          #endif
        }
        .defaultScrollAnchor(.leading)
        .layoutDirectionBehavior(.fixed)
        .environment(\.layoutDirection, .leftToRight)
      }
      .font(.system(.footnote, design: .monospaced))
      .lineSpacing(4)
      .environment(\.layoutDirection, .leftToRight)
      .task(id: request) {
        guard let request else {
          highlighted = nil
          return
        }
        let text = await JournalCodeHighlight.shared.highlight(request)
        guard !Task.isCancelled else { return }
        highlighted = text.map { (request, $0) }
      }
    }
  }
}
