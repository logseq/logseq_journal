#if os(iOS)
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftUI
import UIKit
import Vision

/// Full-screen native editor for one Capture image.
///
/// The host presents this view full screen and owns staging and dismissal.
/// The original file at `url` is only read. Rotations, text and brush strokes
/// stay as vectors over an orientation-normalized copy of the decoded pixels
/// until the user taps Done, which calls `onSave` once with a flattened image:
///
/// - `Data` is a complete JPEG or PNG at the rotated display resolution.
/// - `String` is the lowercase extension without a dot (`"jpg"` or `"png"`).
/// - Returning `nil` from `onSave` means the host accepted the image and will
///   dismiss the editor. A non-`nil` string is shown as a failure and the
///   editor stays open with all edits intact.
///
/// Close, and Cancel with no document changes, call `onCancel` without writing
/// files or calling `onSave`. Dirty Cancel asks to discard first.
/// Done with no net document changes (including after undoing every edit or
/// four quarter turns with no annotations) also dismisses through `onCancel`
/// without re-encoding or replacing the original. Multi-frame files are
/// preview-only, and oversized files that had to be reduced are disclosed in
/// the editing UI and require confirmation before saving.
@MainActor
struct JournalCaptureImageEditor: View {
  private let url: URL
  private let onCancel: @MainActor () -> Void
  private let onSave: @MainActor (Data, String) async -> String?

  init(
    url: URL,
    onCancel: @escaping @MainActor () -> Void,
    onSave: @escaping @MainActor (Data, String) async -> String?
  ) {
    self.url = url
    self.onCancel = onCancel
    self.onSave = onSave
  }

  // MARK: - State

  @ScaledMetric(relativeTo: .body) private var primaryActionTextWidth: CGFloat = 44
  @State private var loadState: LoadState = .loading
  @State private var document = EditorState()
  @State private var undoStack: [EditorState] = []
  @State private var isEditing = false
  @State private var activeTool: EditTool = .draw
  @State private var selectedColor: InkColor = .red
  @State private var zoomScale: CGFloat = 1
  @State private var panOffset: CGSize = .zero
  @State private var pinchStartZoom: CGFloat?
  @State private var dragSession: DragSession?
  @State private var showingTextEntry = false
  @State private var textDraft = ""
  @State private var textEditTargetID: UUID?
  @State private var textEntryGuidance = ""
  @State private var ocrPhase: OCRPhase = .idle
  @State private var showingOCR = false
  @State private var ocrCopied = false
  @State private var ocrTask: Task<Void, Never>?
  @State private var ocrWorker: Task<Result<String, EditorFailure>, Never>?
  @State private var ocrRunID = UUID()
  @State private var isSaving = false
  @State private var accepted = false
  @State private var saveError: String?
  @State private var saveTask: Task<Void, Never>?
  @State private var saveWorker: Task<Result<(Data, String), EditorFailure>, Never>?
  @State private var loadTask: Task<Result<LoadedImage, EditorFailure>, Never>?
  @State private var confirmReducedResolution = false
  @State private var confirmDiscardChanges = false

  private var loadedImage: LoadedImage? {
    if case .loaded(let loaded) = loadState { return loaded }
    return nil
  }

  private var interactionEnabled: Bool { !isSaving && !accepted }

  /// Pinch zoom and double tap zoom are available while viewing and while the
  /// Move tool is active. Draw mode reserves one-finger drags for the brush.
  private var canZoom: Bool { interactionEnabled && (!isEditing || activeTool == .move) }

  /// True only when edits changed the image in a way that needs a new file.
  /// Four clockwise quarter turns normalize back to zero; undo restoring the
  /// original state also leaves this false.
  private var hasDocumentChanges: Bool {
    EditorGeometry.normalizedTurns(document.quarterTurns) != 0
      || !document.strokes.isEmpty
      || !document.texts.isEmpty
  }

  private var isEditingTextLabel: Bool { textEditTargetID != nil }

  private var trimmedTextDraft: String {
    textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// True when the current edit draft would still extend past the displayed
  /// image at the minimum readable label size. Save stays disabled so a long
  /// replacement is never silently clipped.
  private var isTextEditDraftUnfit: Bool {
    guard let targetID = textEditTargetID,
          let loaded = loadedImage,
          let label = document.texts.first(where: { $0.id == targetID }),
          !trimmedTextDraft.isEmpty else { return false }
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    return fittedText(
      trimmedTextDraft,
      preferredSize: label.fontSize,
      rotation: label.rotation,
      center: label.center,
      display: display
    ) == nil
  }

  /// True when a new label draft would extend past the displayed image at the
  /// minimum readable label size. Add stays disabled so a first label is never
  /// silently clipped, and `addText` repeats the same fit check before mutating.
  private var isTextAddDraftUnfit: Bool {
    guard textEditTargetID == nil,
          let loaded = loadedImage,
          !trimmedTextDraft.isEmpty else { return false }
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    return fittedNewText(trimmedTextDraft, display: display) == nil
  }

  private static let addTextGuidance =
    "Enter text. In Move, drag to reposition or tap to edit. "
    + "Add is unavailable while the text is blank or too long to fit on the image."
  private static let editTextGuidance =
    "Change this label's text, or delete it. Other marks are kept. "
    + "Save is unavailable while the text is blank or too long to fit on the image."

  private var saveErrorBinding: Binding<Bool> {
    Binding(
      get: { saveError != nil },
      set: { presented in if !presented { saveError = nil } }
    )
  }

  // MARK: - Body

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      VStack(spacing: 0) {
        topBar
        if let loaded = loadedImage, isEditing, loaded.wasDownsampled {
          noticeBanner(
            icon: "info.circle",
            text: reducedResolutionNotice(loaded),
            identifier: "journal-capture-editor-reduced-notice"
          )
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
        }
        contentArea
        if isEditing, case .loaded = loadState {
          bottomControls
        }
      }
      .alert("Discard changes?", isPresented: $confirmDiscardChanges) {
        Button("Discard Changes", role: .destructive) { cancelEditing() }
        Button("Keep Editing", role: .cancel) {}
      }
    }
    .preferredColorScheme(.dark)
    .task(id: url) {
      await loadImage()
    }
    .onChange(of: url) { _, _ in
      resetForNewURL()
    }
    .onDisappear {
      stopActiveWork()
    }
    .alert("Unable to Save", isPresented: saveErrorBinding) {
      Button("OK", role: .cancel) { saveError = nil }
    } message: {
      Text(saveError ?? "")
    }
    .sheet(isPresented: $showingOCR, onDismiss: { finishOCRPresentation() }) {
      OCRSheet(
        phase: ocrPhase,
        copied: ocrCopied,
        onCopy: { transcript in copyTranscript(transcript) },
        onRetry: { startRecognition() },
        onClose: { dismissOCR() }
      )
      .presentationDetents([.medium, .large])
      .presentationDragIndicator(.visible)
    }
  }

  // MARK: - Top bar

  private var topBar: some View {
    topBarControls
      .padding(.horizontal, 12)
      .frame(minHeight: 52)
      .background(.ultraThinMaterial)
      .alert("Save Reduced Resolution?", isPresented: $confirmReducedResolution) {
        Button("Cancel", role: .cancel) {}
        Button("Save Anyway") { saveEdits() }
      } message: {
        Text(loadedImage.map(reducedResolutionAlertMessage) ?? "")
      }
  }

  @ViewBuilder private var topBarControls: some View {
    if isEditing, case .loaded = loadState {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          leadingTopControl
            .frame(maxWidth: .infinity, alignment: .leading)
          Text("Edit Image")
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
          trailingTopControl
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        HStack(spacing: 8) {
          leadingTopControl
          Spacer(minLength: 8)
          trailingTopControl
        }
      }
    } else {
      HStack(spacing: 8) {
        leadingTopControl
        Spacer(minLength: 8)
        trailingTopControl
      }
    }
  }

  @ViewBuilder private var leadingTopControl: some View {
    if isEditing, case .loaded = loadState {
      Button { requestCancelEditing() } label: {
        Text("Cancel")
          .font(.body.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.5)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(!interactionEnabled)
      .opacity(interactionEnabled ? 1 : 0.4)
      .accessibilityLabel("Cancel")
      .accessibilityIdentifier("journal-capture-editor-cancel")
    } else {
      Button { cancelEditing() } label: {
        Image(systemName: "xmark")
          .font(.system(size: 16, weight: .semibold))
          .frame(width: 44, height: 44)
          .background(Color.white.opacity(0.14), in: Circle())
      }
      .buttonStyle(.plain)
      .disabled(!interactionEnabled)
      .accessibilityLabel("Close")
      .accessibilityIdentifier("journal-capture-editor-close")
    }
  }

  @ViewBuilder private var trailingTopControl: some View {
    if isEditing, case .loaded = loadState {
      if accepted {
        Label("Saved", systemImage: "checkmark.circle.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.green)
          .frame(minHeight: 44)
          .accessibilityElement(children: .combine)
          .accessibilityLabel("Saved")
      } else if isSaving {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small).tint(.white)
          Text("Saving…")
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(Color.accentColor.opacity(0.55), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Saving edited image")
      } else {
        primaryTopButton(editing: true) { finishEditing() }
      }
    } else {
      let editUnavailable =
        loadedImage == nil || loadedImage?.isMultiFrame == true || !interactionEnabled
      primaryTopButton(editing: false) { beginEditing() }
        .disabled(editUnavailable)
        .opacity(editUnavailable ? 0.4 : 1)
        .accessibilityHint(
          loadedImage?.isMultiFrame == true
            ? "Editing is unavailable for animated or multi-page images."
            : "Opens editing controls."
        )
    }
  }

  /// One blue capsule for Edit and Done; both reserve the same text width.
  private func primaryTopButton(editing: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(editing ? "Done" : "Edit")
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(width: primaryActionTextWidth)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minWidth: 76, minHeight: 44)
        .background(Color.accentColor, in: Capsule())
        .contentShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
    .buttonStyle(.plain)
    .layoutPriority(1)
    .accessibilityLabel(editing ? Text("Done") : Text("Edit"))
    .accessibilityIdentifier(editing ? "journal-capture-editor-done" : "journal-capture-editor-edit")
  }

  // MARK: - Content

  @ViewBuilder private var contentArea: some View {
    switch loadState {
    case .loading:
      VStack(spacing: 12) {
        ProgressView().controlSize(.large).tint(.white)
        Text("Opening Image…")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Opening image")
    case .failed(let message):
      VStack(spacing: 16) {
        Image(systemName: "exclamationmark.triangle")
          .font(.system(size: 34))
          .foregroundStyle(.orange)
        Text("Unable to Open Image")
          .font(.headline)
        Text(message)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Button("Close") { cancelEditing() }
          .buttonStyle(.borderedProminent)
          .frame(minHeight: 44)
          .accessibilityLabel("Close")
          .accessibilityIdentifier("journal-capture-editor-load-close")
      }
      .padding(28)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    case .loaded(let loaded):
      ZStack(alignment: .bottom) {
        GeometryReader { proxy in
          canvasView(loaded: loaded, size: proxy.size)
        }
        .background(Color.black)
        if loaded.isMultiFrame {
          noticeBanner(
            icon: "exclamationmark.triangle",
            text: multiFrameNotice(loaded),
            identifier: "journal-capture-editor-multiframe-notice"
          )
          .padding(.horizontal, 16)
          .padding(.bottom, 16)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// Shared presentation for preview-only and reduced-resolution disclosures.
  private func noticeBanner(icon: String, text: String, identifier: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: icon)
        .font(.subheadline)
      Text(text)
        .font(.footnote)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .foregroundStyle(.primary)
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.12)))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(text)
    .accessibilityIdentifier(identifier)
  }

  private func multiFrameNotice(_ loaded: LoadedImage) -> String {
    "Animated or multi-page file with \(loaded.frameCount) frames or pages. Preview shows only the first one. "
      + "Editing is disabled so the remaining frames are not flattened or lost."
  }

  private func reducedResolutionNotice(_ loaded: LoadedImage) -> String {
    let original = "\(Int(loaded.originalPixelSize.width)) x \(Int(loaded.originalPixelSize.height))"
    let reduced = "\(Int(loaded.pixelSize.width)) x \(Int(loaded.pixelSize.height))"
    return "Image reduced from \(original) to \(reduced) pixels to stay within memory limits. "
      + "Done saves the edit at the reduced resolution."
  }

  private func reducedResolutionAlertMessage(_ loaded: LoadedImage) -> String {
    reducedResolutionNotice(loaded)
      + " Tap Save Anyway to create the edited copy at the reduced size, or Cancel to keep editing. "
      + "The original file is not changed."
  }

  private func canvasView(loaded: LoadedImage, size: CGSize) -> some View {
    Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, canvasSize in
      EditorCanvasPainter.draw(
        context: &context,
        size: canvasSize,
        base: loaded.previewImage,
        baseSize: loaded.pixelSize,
        state: document,
        zoomScale: zoomScale,
        panOffset: panOffset
      )
    }
    .contentShape(Rectangle())
    .gesture(dragGesture(loaded: loaded, size: size))
    .simultaneousGesture(magnifyGesture(loaded: loaded, size: size), including: canZoom ? .all : .none)
    .simultaneousGesture(canvasTapGesture(loaded: loaded, size: size), including: canZoom ? .all : .none)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Image canvas")
    .accessibilityValue(canvasAccessibilityValue)
    .accessibilityHint(
      isEditing
        ? "Use the editing controls below. Select Move to drag text, tap text to edit it, or zoom the image."
        : "Pinch or double tap to zoom. Drag to pan while zoomed."
    )
    .accessibilityIdentifier("journal-capture-editor-canvas")
    .alert(isEditingTextLabel ? "Edit Text" : "Add Text", isPresented: $showingTextEntry) {
      TextField("Text", text: $textDraft)
        .accessibilityLabel(isEditingTextLabel ? "Text to edit" : "Text to add")
      Button("Cancel", role: .cancel) { clearTextEntry() }
      if let targetID = textEditTargetID {
        Button("Delete Text", role: .destructive) { deleteText(targetID) }
        Button("Save") { saveTextEdit(targetID, draft: textDraft) }
          .disabled(trimmedTextDraft.isEmpty || isTextEditDraftUnfit)
      } else {
        Button("Add") { addText(textDraft, size: size) }
          .disabled(trimmedTextDraft.isEmpty || isTextAddDraftUnfit)
      }
    } message: {
      Text(textEntryGuidance)
    }
  }

  private var canvasAccessibilityValue: String {
    guard let loaded = loadedImage else { return "" }
    let zoom = Int((zoomScale * 100).rounded())
    if loaded.isMultiFrame {
      return "Multi-frame image, preview only, zoom \(zoom) percent"
    }
    let turns = document.quarterTurns
    let rotation = turns == 0 ? "not rotated" : "rotated \(turns * 90) degrees clockwise"
    guard isEditing else { return "\(rotation), zoom \(zoom) percent" }
    let strokes = document.strokes.count
    let texts = document.texts.count
    return "\(rotation), \(strokes) brush \(strokes == 1 ? "stroke" : "strokes"), "
      + "\(texts) text \(texts == 1 ? "item" : "items"), zoom \(zoom) percent"
  }

  // MARK: - Bottom controls

  private var bottomControls: some View {
    // Wide layouts keep tools and palette side by side so the canvas gets the
    // height back. Narrow layouts stack them as before, with named tools when
    // the labels fit and the compact symbol row when they cannot.
    ViewThatFits(in: .horizontal) {
      sideBySideTools(labeled: true)
      sideBySideTools(labeled: false)
      VStack(spacing: 8) {
        ViewThatFits(in: .horizontal) {
          editingTools(labeled: true)
          editingTools(labeled: false)
        }
        colorPalette
      }
    }
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity)
    .background(.ultraThinMaterial)
    .disabled(!interactionEnabled)
    .opacity(interactionEnabled ? 1 : 0.55)
  }

  private func sideBySideTools(labeled: Bool) -> some View {
    HStack(alignment: .center, spacing: 12) {
      editingTools(labeled: labeled)
        .frame(maxWidth: .infinity)
      colorPalette
        .frame(maxWidth: .infinity)
    }
  }

  private var colorPalette: some View {
    HStack(spacing: 0) {
      ForEach(InkColor.allCases, id: \.self) { color in
        colorSwatch(color)
      }
    }
    .padding(.horizontal, 8)
  }

  /// All editing actions stay visible; no horizontal scrolling hides a tool.
  /// Labels sit beneath their symbols and drop to the compact row when the
  /// current Dynamic Type size cannot fit them.
  @ViewBuilder private func editingTools(labeled: Bool) -> some View {
    HStack(spacing: 4) {
      toolButton(
        .move,
        systemImage: "arrow.up.and.down.and.arrow.left.and.right",
        title: labeled ? "Move" : nil,
        accessibilityLabel: "Move and zoom image",
        identifier: "journal-capture-editor-move"
      )
      toolButton(
        .draw,
        systemImage: "pencil.tip",
        title: labeled ? "Draw" : nil,
        accessibilityLabel: "Draw with finger",
        identifier: "journal-capture-editor-draw"
      )
      symbolButton(
        systemImage: "textformat",
        title: labeled ? "Text" : nil,
        accessibilityLabel: "Add text",
        identifier: "journal-capture-editor-text"
      ) {
        dragSession = nil
        textDraft = ""
        textEditTargetID = nil
        textEntryGuidance = Self.addTextGuidance
        showingTextEntry = true
      }
      symbolButton(
        systemImage: "rotate.right",
        title: labeled ? "Rotate" : nil,
        accessibilityLabel: "Rotate 90 degrees clockwise",
        identifier: "journal-capture-editor-rotate"
      ) {
        rotateClockwise()
      }
      symbolButton(
        systemImage: "text.viewfinder",
        title: labeled ? "Scan" : nil,
        accessibilityLabel: "Recognize text",
        identifier: "journal-capture-editor-recognize"
      ) {
        startRecognition()
      }
      symbolButton(
        systemImage: "arrow.uturn.backward",
        title: labeled ? "Undo" : nil,
        accessibilityLabel: "Undo",
        identifier: "journal-capture-editor-undo",
        disabled: undoStack.isEmpty
      ) {
        performUndo()
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 2)
  }

  private func toolButton(
    _ tool: EditTool,
    systemImage: String,
    title: String?,
    accessibilityLabel: String,
    identifier: String
  ) -> some View {
    symbolButton(
      systemImage: systemImage,
      title: title,
      accessibilityLabel: accessibilityLabel,
      identifier: identifier,
      selected: activeTool == tool
    ) {
      selectTool(tool)
    }
  }

  private func symbolButton(
    systemImage: String,
    title: String? = nil,
    accessibilityLabel: String,
    identifier: String,
    selected: Bool? = nil,
    disabled: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    let active: Bool = selected == true
    let blocked: Bool = disabled || !interactionEnabled
    let tint: Color = blocked
      ? Color.white.opacity(0.34)
      : (active ? Color.white : Color.primary)
    let fill: Color
    let stroke: Color
    let strokeWidth: CGFloat
    if active {
      // A deeper blue keeps the white caption and symbol above 6:1 contrast.
      fill = Color(.sRGB, red: 0, green: 0.35, blue: 0.76, opacity: 1)
      stroke = Color.white.opacity(0.42)
      strokeWidth = 1.5
    } else if blocked {
      fill = Color.white.opacity(0.04)
      stroke = Color.white.opacity(0.08)
      strokeWidth = 1
    } else {
      fill = Color.white.opacity(0.08)
      stroke = Color.white.opacity(0.12)
      strokeWidth = 1
    }
    let selectionValue: String
    if let selected {
      selectionValue = selected ? "Selected" : "Not selected"
    } else {
      selectionValue = ""
    }
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    let maxWidth: CGFloat? = title == nil ? nil : .infinity
    let content = VStack(spacing: 1) {
      Image(systemName: systemImage)
        .font(.system(size: 18, weight: .semibold))
        .frame(height: 22)
      if let title {
        Text(title)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      }
    }
    .padding(.horizontal, title == nil ? 0 : 4)
    .frame(minWidth: 44, maxWidth: maxWidth, minHeight: 44)
    .contentShape(shape)
    let control = Button(action: action) { content }
      .buttonStyle(.plain)
      .foregroundStyle(tint)
      .background(shape.fill(fill))
      .overlay(shape.strokeBorder(stroke, lineWidth: strokeWidth))
      .disabled(blocked)
    return control
      .accessibilityLabel(Text(verbatim: accessibilityLabel))
      .accessibilityValue(Text(verbatim: selectionValue))
      .accessibilityAddTraits(active ? .isSelected : [])
      .accessibilityIdentifier(identifier)
      .frame(maxWidth: .infinity)
  }

  private func colorSwatch(_ color: InkColor) -> some View {
    let selected = selectedColor == color
    let usesWhiteCheck = color == .black || color == .red || color == .blue || color == .purple
    return Button {
      guard interactionEnabled else { return }
      selectedColor = color
    } label: {
      ZStack {
        Circle()
          .fill(color.rgba.color)
          .frame(width: 28, height: 28)
          .overlay(
            Circle().strokeBorder(
              Color.white.opacity(color == .white ? 0.9 : 0.35),
              lineWidth: color == .white ? 1.5 : 1
            )
          )
        if selected {
          Circle()
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .frame(width: 36, height: 36)
          Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(usesWhiteCheck ? Color.white : Color.black)
        }
      }
      .frame(width: 44, height: 44)
      .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(color.title) color")
    .accessibilityValue(selected ? "Selected" : "Not selected")
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("journal-capture-editor-color-\(color.rawValue)")
  }

  // MARK: - Loading

  private func loadImage() async {
    let target = url
    loadTask?.cancel()
    loadState = .loading
    let worker: Task<Result<LoadedImage, EditorFailure>, Never> = Task.detached(
      priority: .userInitiated
    ) {
      guard !Task.isCancelled else {
        return .failure(EditorFailure(message: "Image loading was cancelled."))
      }
      return ImageLoader.load(url: target, isCancelled: { Task.isCancelled })
    }
    loadTask = worker
    let result = await worker.value
    guard !Task.isCancelled else { return }
    switch result {
    case .success(let loaded):
      loadState = .loaded(loaded)
    case .failure(let failure):
      if case .failed = loadState { return }
      loadState = .failed(failure.message)
    }
  }

  private func resetForNewURL() {
    stopActiveWork()
    document = EditorState()
    undoStack = []
    isEditing = false
    activeTool = .draw
    zoomScale = 1
    panOffset = .zero
    pinchStartZoom = nil
    dragSession = nil
    clearTextEntry()
    showingOCR = false
    ocrPhase = .idle
    ocrCopied = false
    isSaving = false
    accepted = false
    saveError = nil
    confirmReducedResolution = false
    confirmDiscardChanges = false
  }

  private func cancelOCRWork() {
    ocrRunID = UUID()
    ocrTask?.cancel()
    ocrTask = nil
    ocrWorker?.cancel()
    ocrWorker = nil
  }

  private func stopActiveWork() {
    loadTask?.cancel()
    loadTask = nil
    cancelOCRWork()
    saveTask?.cancel()
    saveTask = nil
    saveWorker?.cancel()
    saveWorker = nil
  }

  // MARK: - Mode and tool actions

  private func beginEditing() {
    guard let loaded = loadedImage, !loaded.isMultiFrame, interactionEnabled else { return }
    dragSession = nil
    pinchStartZoom = nil
    activeTool = .draw
    isEditing = true
  }

  private func requestCancelEditing() {
    guard interactionEnabled else { return }
    if hasDocumentChanges {
      confirmDiscardChanges = true
    } else {
      cancelEditing()
    }
  }

  /// Discards in-memory edits and asks the host to dismiss. The source image
  /// file is never written by this view.
  private func cancelEditing() {
    guard interactionEnabled else { return }
    confirmDiscardChanges = false
    dragSession = nil
    pinchStartZoom = nil
    clearTextEntry()
    cancelOCRWork()
    showingOCR = false
    ocrPhase = .idle
    ocrCopied = false
    document = EditorState()
    undoStack = []
    isEditing = false
    confirmReducedResolution = false
    onCancel()
  }

  private func selectTool(_ tool: EditTool) {
    guard interactionEnabled, activeTool != tool else { return }
    dragSession = nil
    pinchStartZoom = nil
    activeTool = tool
  }

  private func pushUndo(_ snapshot: EditorState? = nil) {
    undoStack.append(snapshot ?? document)
    if undoStack.count > EditorLimits.maxUndoSteps {
      undoStack.removeFirst(undoStack.count - EditorLimits.maxUndoSteps)
    }
  }

  private func performUndo() {
    guard interactionEnabled, let previous = undoStack.popLast() else { return }
    dragSession = nil
    document = previous
  }

  /// Rotates the base, existing strokes and existing text together by one
  /// clockwise quarter turn. Annotations remain vectors in the rotated
  /// display pixel space so later edits and export stay aligned.
  private func rotateClockwise() {
    guard let loaded = loadedImage, interactionEnabled else { return }
    let oldSize = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    let oldHeight = oldSize.height
    pushUndo()
    dragSession = nil
    document.strokes = document.strokes.map { stroke in
      var rotated = stroke
      rotated.points = stroke.points.map { point in
        CGPoint(x: oldHeight - point.y, y: point.x)
      }
      return rotated
    }
    document.texts = document.texts.map { annotation in
      var rotated = annotation
      rotated.center = CGPoint(
        x: oldHeight - annotation.center.y,
        y: annotation.center.x
      )
      rotated.rotation = normalizedAngle(annotation.rotation + .pi / 2)
      return rotated
    }
    document.quarterTurns = (document.quarterTurns + 1) % 4
    panOffset = .zero
  }

  private func normalizedAngle(_ angle: CGFloat) -> CGFloat {
    let fullTurn = CGFloat.pi * 2
    var value = angle.truncatingRemainder(dividingBy: fullTurn)
    if value > .pi {
      value -= fullTurn
    } else if value <= -.pi {
      value += fullTurn
    }
    return value
  }

  private func clearTextEntry() {
    showingTextEntry = false
    textDraft = ""
    textEditTargetID = nil
    textEntryGuidance = ""
  }

  private func addText(_ raw: String, size: CGSize) {
    clearTextEntry()
    guard let loaded = loadedImage, interactionEnabled else { return }
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    guard let fit = fittedNewText(text, display: display) else { return }
    let step = max(fit.metrics.height * 1.2, fit.fontSize * 1.15)
    let visible = visibleDocumentRect(loaded: loaded, size: size, display: display)
    let center = placementCenter(for: fit.metrics, display: display, visibleRect: visible, step: step)
    revealNewText(center, metrics: fit.metrics, visibleRect: visible, loaded: loaded, size: size)
    pushUndo()
    dragSession = nil
    document.texts.append(
      TextAnnotation(
        id: UUID(),
        string: text,
        center: center,
        color: selectedColor,
        fontSize: fit.fontSize,
        rotation: 0
      )
    )
    activeTool = .move
    pinchStartZoom = nil
  }

  /// Fits new text at the default size for the displayed image. Both the Add
  /// button and `addText` use this single validation path.
  private func fittedNewText(
    _ text: String,
    display: CGSize
  ) -> (fontSize: CGFloat, metrics: TextMetrics, extentX: CGFloat, extentY: CGFloat)? {
    fittedTextSize(
      text,
      preferredSize: defaultFontSize(for: display),
      rotation: 0,
      display: display
    )
  }

  /// Measures text along its rotation axis inside the displayed image. A line
  /// over the 90 percent budget shrinks no lower than 12 points; nil means
  /// even that size would extend past the image. Add and Edit share this rule.
  private func fittedTextSize(
    _ text: String,
    preferredSize: CGFloat,
    rotation: CGFloat,
    display: CGSize
  ) -> (fontSize: CGFloat, metrics: TextMetrics, extentX: CGFloat, extentY: CGFloat)? {
    let cosAngle = abs(cos(rotation))
    let sinAngle = abs(sin(rotation))
    let runsVertically = sinAngle > cosAngle
    let axisLength = runsVertically ? display.height : display.width
    let maxLineLength = axisLength * 0.9
    let preferredWidth = AnnotationFont.metrics(for: text, fontSize: preferredSize).width
    var fontSize = preferredSize
    if preferredWidth > maxLineLength, maxLineLength > 0, preferredWidth > 0 {
      fontSize = max(12, preferredSize * maxLineLength / preferredWidth)
    }
    let metrics = AnnotationFont.metrics(for: text, fontSize: fontSize)
    let extentX = cosAngle * metrics.width + sinAngle * metrics.height
    let extentY = sinAngle * metrics.width + cosAngle * metrics.height
    guard extentX <= display.width, extentY <= display.height else { return nil }
    return (fontSize, metrics, extentX, extentY)
  }

  /// Fits replacement text inside the displayed image along the label's
  /// actual rotation axis. Text that already fits keeps its preferred size,
  /// and an offset center shifts only as far as needed to keep the rotated
  /// bounds on the image.
  private func fittedText(
    _ text: String,
    preferredSize: CGFloat,
    rotation: CGFloat,
    center: CGPoint,
    display: CGSize
  ) -> (fontSize: CGFloat, center: CGPoint)? {
    guard let fit = fittedTextSize(
      text,
      preferredSize: preferredSize,
      rotation: rotation,
      display: display
    ) else { return nil }
    let minX = fit.extentX / 2
    let maxX = display.width - fit.extentX / 2
    let minY = fit.extentY / 2
    let maxY = display.height - fit.extentY / 2
    return (
      fit.fontSize,
      CGPoint(
        x: min(max(center.x, minX), maxX),
        y: min(max(center.y, minY), maxY)
      )
    )
  }

  /// Saves one trimmed nonblank label change in place. Identity, color,
  /// rotation, stacking order and, when it still fits, position stay; longer
  /// text shrinks along the label's rotation axis, and an off-center label
  /// shifts only enough to stay on the image. Unchanged text is a no-op.
  private func saveTextEdit(_ id: UUID, draft: String) {
    clearTextEntry()
    guard let loaded = loadedImage, isEditing, interactionEnabled else { return }
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty,
          let index = document.texts.firstIndex(where: { $0.id == id }),
          document.texts[index].string != text else { return }
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    guard let fit = fittedText(
      text,
      preferredSize: document.texts[index].fontSize,
      rotation: document.texts[index].rotation,
      center: document.texts[index].center,
      display: display
    ) else { return }
    pushUndo()
    dragSession = nil
    document.texts[index].string = text
    document.texts[index].fontSize = fit.fontSize
    document.texts[index].center = fit.center
  }

  /// Removes only the targeted label with a single undo step that restores it
  /// in its original stacking order.
  private func deleteText(_ id: UUID) {
    clearTextEntry()
    guard isEditing, interactionEnabled,
          let index = document.texts.firstIndex(where: { $0.id == id }) else { return }
    pushUndo()
    dragSession = nil
    document.texts.remove(at: index)
  }

  /// Chooses a legible default text size relative to the current displayed
  /// image, then steps away from existing text so new labels do not stack.
  private func defaultFontSize(for display: CGSize) -> CGFloat {
    let shortSide = min(display.width, display.height)
    return min(512, max(24, (shortSide * 0.09).rounded()))
  }

  /// The part of the displayed image currently visible in the canvas view,
  /// in display pixel coordinates. At 100 percent it is the whole image.
  private func visibleDocumentRect(loaded: LoadedImage, size: CGSize, display: CGSize) -> CGRect {
    let document = CGRect(origin: .zero, size: display)
    guard let geometry = makeGeometry(loaded: loaded, size: size) else { return document }
    let topLeft = geometry.pixelPoint(from: .zero)
    let bottomRight = geometry.pixelPoint(from: CGPoint(x: size.width, y: size.height))
    let viewport = CGRect(
      x: min(topLeft.x, bottomRight.x),
      y: min(topLeft.y, bottomRight.y),
      width: abs(bottomRight.x - topLeft.x),
      height: abs(bottomRight.y - topLeft.y)
    )
    let visible = viewport.intersection(document)
    return visible.isNull || visible.isEmpty ? document : visible
  }

  /// Starts a new label at the center of the visible image, then steps in
  /// document space with the original spacing around existing labels. Only
  /// the document bounds clamp the candidate so tight viewports do not stack
  /// labels on their edges; `revealNewText` pans minimally afterward.
  private func placementCenter(
    for metrics: TextMetrics,
    display: CGSize,
    visibleRect: CGRect,
    step: CGFloat
  ) -> CGPoint {
    let halfWidth = metrics.width / 2
    let x = min(max(visibleRect.midX, halfWidth), display.width - halfWidth)
    let halfHeight = metrics.height / 2
    let margin = halfHeight + 6
    let lowY = min(margin, display.height / 2)
    let highY = max(display.height - margin, display.height / 2)
    let baseY = min(max(visibleRect.midY, lowY), highY)
    let zoomed = zoomScale > 1.0001
    // Actual label height is smaller than step, so a rounded adjacent step
    // is never misread as occupied by the strict clearance comparison.
    let clearance = zoomed ? metrics.height : step * 0.5
    let slots: [Int]
    if zoomed {
      let reach = max(3, Int((display.height / max(step, 1)).rounded(.up)) + 1)
      slots = Array(0...reach).flatMap { $0 == 0 ? [0] : [$0, -$0] }
    } else {
      slots = [0, 1, -1, 2, -2, 3, -3]
    }
    for slot in slots {
      let candidate = CGPoint(
        x: x,
        y: min(max(baseY + CGFloat(slot) * step, lowY), highY)
      )
      let occupied = document.texts.contains { annotation in
        hypot(annotation.center.x - candidate.x, annotation.center.y - candidate.y) < clearance
      }
      if !occupied { return candidate }
    }
    return CGPoint(x: x, y: baseY)
  }

  /// Keeps the existing zoom and pan when a new label is already visible.
  /// When a stepped label would extend past the visible vertical span, move
  /// the pan only by that overflow. Labels wider than the viewport never pan
  /// sideways, and labels taller than the viewport keep the current pan.
  private func revealNewText(
    _ center: CGPoint,
    metrics: TextMetrics,
    visibleRect: CGRect,
    loaded: LoadedImage,
    size: CGSize
  ) {
    guard metrics.height <= visibleRect.height,
          let geometry = makeGeometry(loaded: loaded, size: size) else { return }
    let halfHeight = metrics.height / 2
    let overflow: CGFloat
    if center.y - halfHeight < visibleRect.minY {
      overflow = visibleRect.minY - (center.y - halfHeight)
    } else if center.y + halfHeight > visibleRect.maxY {
      overflow = -(center.y + halfHeight - visibleRect.maxY)
    } else {
      return
    }
    let delta = overflow * geometry.fitScale * geometry.zoomScale
    panOffset = clampedPan(
      CGSize(width: panOffset.width, height: panOffset.height + delta),
      loaded: loaded,
      size: size
    )
  }

  // MARK: - Canvas geometry and gestures

  private func makeGeometry(loaded: LoadedImage, size: CGSize) -> CanvasGeometry? {
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    return CanvasGeometry(
      viewSize: size,
      displaySize: display,
      zoomScale: zoomScale,
      panOffset: panOffset
    )
  }

  private func clampedPan(_ proposed: CGSize, loaded: LoadedImage, size: CGSize) -> CGSize {
    guard zoomScale > 1 else { return .zero }
    let display = EditorGeometry.displayedSize(
      baseSize: loaded.pixelSize,
      quarterTurns: document.quarterTurns
    )
    let fit = EditorGeometry.fitScale(viewSize: size, displaySize: display)
    guard fit > 0 else { return .zero }
    let limitX = max(0, (display.width * fit * zoomScale - size.width) / 2)
    let limitY = max(0, (display.height * fit * zoomScale - size.height) / 2)
    return CGSize(
      width: min(max(proposed.width, -limitX), limitX),
      height: min(max(proposed.height, -limitY), limitY)
    )
  }

  private func applyZoom(_ proposed: CGFloat, loaded: LoadedImage, size: CGSize) {
    let newZoom = min(max(proposed, 1), EditorLimits.maxZoomScale)
    zoomScale = newZoom
    panOffset = newZoom <= 1.0001 ? .zero : clampedPan(panOffset, loaded: loaded, size: size)
  }

  private func dragGesture(loaded: LoadedImage, size: CGSize) -> some Gesture {
    DragGesture(
      minimumDistance: (isEditing && activeTool == .draw) ? 0 : 6,
      coordinateSpace: .local
    )
    .onChanged { value in
      handleDragChanged(value, loaded: loaded, size: size)
    }
    .onEnded { _ in
      dragSession = nil
    }
  }

  private func magnifyGesture(loaded: LoadedImage, size: CGSize) -> some Gesture {
    MagnifyGesture(minimumScaleDelta: 0.01)
      .onChanged { value in
        guard canZoom else { return }
        let start = pinchStartZoom ?? zoomScale
        if pinchStartZoom == nil { pinchStartZoom = start }
        applyZoom(start * value.magnification, loaded: loaded, size: size)
      }
      .onEnded { _ in
        pinchStartZoom = nil
      }
  }

  /// Double tap wins over single tap without a manual timer. Single tap only
  /// opens Edit Text in Move; drag still repositions text and pans when zoomed.
  private func canvasTapGesture(loaded: LoadedImage, size: CGSize) -> some Gesture {
    TapGesture(count: 2)
      .exclusively(before: SpatialTapGesture(count: 1, coordinateSpace: .local))
      .onEnded { value in
        switch value {
        case .first:
          guard canZoom else { return }
          if zoomScale > 1.01 {
            zoomScale = 1
            panOffset = .zero
          } else {
            zoomScale = EditorLimits.doubleTapZoomScale
            panOffset = clampedPan(.zero, loaded: loaded, size: size)
          }
        case .second(let tap):
          handleSingleTap(at: tap.location, loaded: loaded, size: size)
        }
      }
  }

  private func handleSingleTap(at location: CGPoint, loaded: LoadedImage, size: CGSize) {
    guard interactionEnabled, isEditing, activeTool == .move else { return }
    guard let geometry = makeGeometry(loaded: loaded, size: size),
          let hit = hitText(at: location, geometry: geometry) else { return }
    dragSession = nil
    pinchStartZoom = nil
    textDraft = hit.string
    textEditTargetID = hit.id
    textEntryGuidance = Self.editTextGuidance
    showingTextEntry = true
  }

  private func handleDragChanged(_ value: DragGesture.Value, loaded: LoadedImage, size: CGSize) {
    guard interactionEnabled else { return }
    // A cancelled SwiftUI gesture can omit onEnded. If a new gesture reports a
    // different start point, discard the stale session and begin again.
    if let existing = dragSession,
       hypot(
         value.startLocation.x - existing.startLocation.x,
         value.startLocation.y - existing.startLocation.y
       ) > 2 {
      dragSession = nil
    }
    if dragSession == nil {
      beginDrag(at: value.startLocation, loaded: loaded, size: size)
    }
    guard let session = dragSession, let geometry = makeGeometry(loaded: loaded, size: size) else {
      return
    }
    switch session {
    case .pan(let startLocation, let startOffset):
      let proposed = CGSize(
        width: startOffset.width + value.translation.width,
        height: startOffset.height + value.translation.height
      )
      panOffset = clampedPan(proposed, loaded: loaded, size: size)
      _ = startLocation
    case .stroke(let id, let startLocation, let lastPixel):
      guard let index = document.strokes.firstIndex(where: { $0.id == id }) else {
        dragSession = nil
        return
      }
      guard document.strokes[index].points.count < EditorLimits.maxPointsPerStroke else { return }
      var pixel = geometry.pixelPoint(from: value.location)
      pixel.x = min(max(pixel.x, 0), geometry.displaySize.width)
      pixel.y = min(max(pixel.y, 0), geometry.displaySize.height)
      if hypot(pixel.x - lastPixel.x, pixel.y - lastPixel.y) >= 0.35 {
        document.strokes[index].points.append(pixel)
        dragSession = .stroke(id: id, startLocation: startLocation, lastPixel: pixel)
      }
    case .text(let id, let startLocation, let startCenter, let committed):
      guard let index = document.texts.firstIndex(where: { $0.id == id }) else {
        dragSession = nil
        return
      }
      if !committed {
        guard hypot(value.translation.width, value.translation.height) >= 1 else { return }
        pushUndo()
      }
      let factor = max(geometry.fitScale * geometry.zoomScale, 0.0001)
      let delta = CGSize(
        width: value.translation.width / factor,
        height: value.translation.height / factor
      )
      var center = CGPoint(
        x: startCenter.x + delta.width,
        y: startCenter.y + delta.height
      )
      center.x = min(max(center.x, 0), geometry.displaySize.width)
      center.y = min(max(center.y, 0), geometry.displaySize.height)
      document.texts[index].center = center
      dragSession = .text(
        id: id,
        startLocation: startLocation,
        startCenter: startCenter,
        committed: true
      )
    }
  }

  private func beginDrag(at location: CGPoint, loaded: LoadedImage, size: CGSize) {
    guard let geometry = makeGeometry(loaded: loaded, size: size) else { return }
    let pixel = geometry.pixelPoint(from: location)
    if isEditing, activeTool == .draw {
      guard pixel.x >= 0, pixel.y >= 0,
            pixel.x <= geometry.displaySize.width,
            pixel.y <= geometry.displaySize.height
      else { return }
      guard document.strokes.count < EditorLimits.maxStrokes else { return }
      pushUndo()
      let shortSide = min(geometry.displaySize.width, geometry.displaySize.height)
      let lineWidth = max(4, min(64, shortSide * 0.012))
      let stroke = BrushStroke(
        id: UUID(),
        points: [pixel],
        color: selectedColor,
        lineWidth: lineWidth
      )
      document.strokes.append(stroke)
      dragSession = .stroke(id: stroke.id, startLocation: location, lastPixel: pixel)
      return
    }
    if isEditing, activeTool == .move, let hit = hitText(at: location, geometry: geometry) {
      dragSession = .text(
        id: hit.id,
        startLocation: location,
        startCenter: hit.center,
        committed: false
      )
      return
    }
    dragSession = .pan(startLocation: location, startOffset: panOffset)
  }

  /// Finds the topmost text annotation whose rotated bounds contain the touch.
  /// The padding grows as the user zooms out so the target stays finger-sized.
  private func hitText(at viewPoint: CGPoint, geometry: CanvasGeometry) -> TextAnnotation? {
    let pixel = geometry.pixelPoint(from: viewPoint)
    let padding = max(8, 10 / max(geometry.fitScale * geometry.zoomScale, 0.0001))
    for annotation in document.texts.reversed() {
      let metrics = AnnotationFont.metrics(for: annotation.string, fontSize: annotation.fontSize)
      let dx = pixel.x - annotation.center.x
      let dy = pixel.y - annotation.center.y
      let inverseCos = cos(-annotation.rotation)
      let inverseSin = sin(-annotation.rotation)
      let localX = dx * inverseCos - dy * inverseSin
      let localY = dx * inverseSin + dy * inverseCos
      let halfWidth = metrics.width / 2 + padding
      let halfHeight = metrics.height / 2 + padding
      if abs(localX) <= halfWidth, abs(localY) <= halfHeight {
        return annotation
      }
    }
    return nil
  }

  // MARK: - OCR

  private func startRecognition() {
    guard let loaded = loadedImage, interactionEnabled else { return }
    dragSession = nil
    pinchStartZoom = nil
    let runID = UUID()
    ocrRunID = runID
    ocrTask?.cancel()
    ocrWorker?.cancel()
    ocrCopied = false
    ocrPhase = .recognizing
    showingOCR = true
    let base = loaded.image
    let snapshot = document
    let worker: Task<Result<String, EditorFailure>, Never> = Task.detached(
      priority: .userInitiated
    ) {
      await CaptureTextRecognition.recognize(base: base, state: snapshot)
    }
    ocrWorker = worker
    ocrTask = Task {
      let outcome = await worker.value
      guard !Task.isCancelled, ocrRunID == runID else { return }
      switch outcome {
      case .success(let transcript):
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        ocrPhase = trimmed.isEmpty ? .empty : .result(transcript)
      case .failure(let failure):
        ocrPhase = .failed(failure.message)
      }
    }
  }

  private func dismissOCR() {
    cancelOCRWork()
    showingOCR = false
    ocrPhase = .idle
    ocrCopied = false
  }

  private func finishOCRPresentation() {
    cancelOCRWork()
    ocrPhase = .idle
    ocrCopied = false
  }

  /// Only called from the explicit Copy All button. OCR never writes to the
  /// pasteboard or to the document on its own.
  private func copyTranscript(_ transcript: String) {
    UIPasteboard.general.string = transcript
    ocrCopied = true
  }

  // MARK: - Save

  /// Done first checks whether any net document change exists. An unchanged
  /// document (including after undoing every edit or four quarter turns with
  /// no annotations) dismisses through the host's cancel path, so nothing is
  /// re-encoded and the original file is never replaced. Reduced-resolution
  /// files disclose and confirm before their single flattened export runs.
  private func finishEditing() {
    guard let loaded = loadedImage, isEditing, !loaded.isMultiFrame, interactionEnabled else { return }
    guard hasDocumentChanges else {
      cancelEditing()
      return
    }
    if loaded.wasDownsampled {
      confirmReducedResolution = true
    } else {
      saveEdits()
    }
  }

  private func saveEdits() {
    guard let loaded = loadedImage, isEditing, !loaded.isMultiFrame, interactionEnabled else { return }
    guard hasDocumentChanges else {
      cancelEditing()
      return
    }
    confirmReducedResolution = false
    dragSession = nil
    pinchStartZoom = nil
    let snapshot = document
    let base = loaded.image
    let format = loaded.format
    isSaving = true
    saveTask?.cancel()
    saveWorker?.cancel()
    let worker: Task<Result<(Data, String), EditorFailure>, Never> = Task.detached(priority: .userInitiated) {
      guard !Task.isCancelled else {
        return .failure(EditorFailure(message: "Saving was cancelled."))
      }
      let opaque = format == .jpeg
      guard let rendered = ImageCompositor.render(
        base: base,
        state: snapshot,
        scale: 1,
        opaque: opaque,
        isCancelled: { Task.isCancelled }
      ) else {
        return .failure(EditorFailure(
          message: Task.isCancelled
            ? "Saving was cancelled."
            : "The edited image could not be rendered."
        ))
      }
      guard !Task.isCancelled else {
        return .failure(EditorFailure(message: "Saving was cancelled."))
      }
      guard let data = ImageEncoder.encode(rendered, format: format), !data.isEmpty else {
        return .failure(EditorFailure(message: "The edited image could not be encoded."))
      }
      guard !Task.isCancelled else {
        return .failure(EditorFailure(message: "Saving was cancelled."))
      }
      return .success((data, format.fileExtension))
    }
    saveWorker = worker
    saveTask = Task {
      let outcome = await worker.value
      guard !Task.isCancelled else { return }
      switch outcome {
      case .failure(let failure):
        isSaving = false
        saveError = failure.message
      case .success(let payload):
        let rejection = await onSave(payload.0, payload.1)
        guard !Task.isCancelled else { return }
        isSaving = false
        if let rejection {
          let trimmed = rejection.trimmingCharacters(in: .whitespacesAndNewlines)
          saveError = trimmed.isEmpty ? "The edited image could not be saved." : rejection
        } else {
          accepted = true
        }
      }
    }
  }
}

// MARK: - Private model

private enum EditorLimits {
  /// Full-resolution decodes stay at original size up to this budget. Larger
  /// inputs are subsampled once with ImageIO before compositing.
  static let maxDecodedPixels = 16_000_000
  static let maxDecodedDimension = 8192
  static let maxSourceDimension = 100_000
  static let maxPreviewDimension = 2048
  static let ocrMaxDimension = 3072
  static let ocrMaxPixels = 8_000_000
  static let maxUndoSteps = 50
  static let maxStrokes = 400
  static let maxPointsPerStroke = 5000
  static let jpegQuality = 0.95
  static let maxZoomScale: CGFloat = 8
  static let doubleTapZoomScale: CGFloat = 2.5
}

private struct InkRGBA: Equatable, Sendable {
  let red: CGFloat
  let green: CGFloat
  let blue: CGFloat
  let alpha: CGFloat

  var color: Color {
    Color(.sRGB, red: Double(red), green: Double(green), blue: Double(blue), opacity: Double(alpha))
  }

  var cgColor: CGColor {
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CGColor(colorSpace: space, components: [red, green, blue, alpha])
      ?? CGColor(gray: 0, alpha: 1)
  }
}

private enum InkColor: String, CaseIterable, Equatable, Sendable {
  case black
  case white
  case red
  case orange
  case yellow
  case green
  case blue
  case purple

  var rgba: InkRGBA {
    switch self {
    case .black: InkRGBA(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
    case .white: InkRGBA(red: 1, green: 1, blue: 1, alpha: 1)
    case .red: InkRGBA(red: 0.93, green: 0.19, blue: 0.22, alpha: 1)
    case .orange: InkRGBA(red: 1, green: 0.58, blue: 0, alpha: 1)
    case .yellow: InkRGBA(red: 1, green: 0.84, blue: 0, alpha: 1)
    case .green: InkRGBA(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)
    case .blue: InkRGBA(red: 0, green: 0.48, blue: 1, alpha: 1)
    case .purple: InkRGBA(red: 0.69, green: 0.32, blue: 0.87, alpha: 1)
    }
  }

  var title: String { rawValue.capitalized }
}

private struct BrushStroke: Equatable, Sendable {
  let id: UUID
  var points: [CGPoint]
  let color: InkColor
  let lineWidth: CGFloat
}

private struct TextAnnotation: Equatable, Sendable {
  let id: UUID
  var string: String
  var center: CGPoint
  let color: InkColor
  var fontSize: CGFloat
  var rotation: CGFloat
}

/// The editable document. Annotations live in the pixel coordinate space of
/// the currently displayed (already rotated) image, with the origin at top-left.
private struct EditorState: Equatable, Sendable {
  var quarterTurns = 0
  var strokes: [BrushStroke] = []
  var texts: [TextAnnotation] = []
}

private enum EditTool: Equatable {
  case move
  case draw
}

private enum DragSession {
  case pan(startLocation: CGPoint, startOffset: CGSize)
  case stroke(id: UUID, startLocation: CGPoint, lastPixel: CGPoint)
  case text(id: UUID, startLocation: CGPoint, startCenter: CGPoint, committed: Bool)

  var startLocation: CGPoint {
    switch self {
    case .pan(let startLocation, _): return startLocation
    case .stroke(_, let startLocation, _): return startLocation
    case .text(_, let startLocation, _, _): return startLocation
    }
  }
}

private enum LoadState {
  case loading
  case failed(String)
  case loaded(LoadedImage)
}

private enum OCRPhase: Equatable {
  case idle
  case recognizing
  case result(String)
  case empty
  case failed(String)
}

private struct EditorFailure: Error, Equatable, Sendable {
  let message: String
}

private enum ExportFormat: Sendable {
  case jpeg
  case png

  var fileExtension: String {
    switch self {
    case .jpeg: return "jpg"
    case .png: return "png"
    }
  }

  var typeIdentifier: CFString {
    switch self {
    case .jpeg: return "public.jpeg" as CFString
    case .png: return "public.png" as CFString
    }
  }
}

/// Full-resolution oriented pixels plus a smaller copy used only for the
/// interactive preview canvas. Export and OCR always read `image`.
private struct LoadedImage: @unchecked Sendable {
  let image: CGImage
  let previewImage: CGImage
  let originalPixelSize: CGSize
  let pixelSize: CGSize
  let frameCount: Int
  let format: ExportFormat

  var isMultiFrame: Bool { frameCount > 1 }

  var wasDownsampled: Bool {
    pixelSize.width < originalPixelSize.width || pixelSize.height < originalPixelSize.height
  }
}

// MARK: - Geometry

private enum EditorGeometry {
  static func normalizedTurns(_ turns: Int) -> Int {
    ((turns % 4) + 4) % 4
  }

  static func displayedSize(baseSize: CGSize, quarterTurns: Int) -> CGSize {
    normalizedTurns(quarterTurns).isMultiple(of: 2)
      ? baseSize
      : CGSize(width: baseSize.height, height: baseSize.width)
  }

  static func fitScale(viewSize: CGSize, displaySize: CGSize) -> CGFloat {
    guard viewSize.width > 0, viewSize.height > 0,
          displaySize.width > 0, displaySize.height > 0 else { return 0 }
    let scale = min(viewSize.width / displaySize.width, viewSize.height / displaySize.height)
    return scale.isFinite ? scale : 0
  }
}

private struct CanvasGeometry {
  let viewSize: CGSize
  let displaySize: CGSize
  let fitScale: CGFloat
  let origin: CGPoint
  let zoomScale: CGFloat
  let panOffset: CGSize

  init?(viewSize: CGSize, displaySize: CGSize, zoomScale: CGFloat, panOffset: CGSize) {
    let scale = EditorGeometry.fitScale(viewSize: viewSize, displaySize: displaySize)
    guard scale > 0, zoomScale > 0 else { return nil }
    self.viewSize = viewSize
    self.displaySize = displaySize
    self.fitScale = scale
    self.origin = CGPoint(
      x: (viewSize.width - displaySize.width * scale) / 2,
      y: (viewSize.height - displaySize.height * scale) / 2
    )
    self.zoomScale = zoomScale
    self.panOffset = panOffset
  }

  /// Converts a point in the canvas view space to display pixel coordinates,
  /// undoing the pan and zoom transforms applied by the preview painter.
  func pixelPoint(from viewPoint: CGPoint) -> CGPoint {
    let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
    let unzoomed = CGPoint(
      x: (viewPoint.x - center.x - panOffset.width) / zoomScale + center.x,
      y: (viewPoint.y - center.y - panOffset.height) / zoomScale + center.y
    )
    return CGPoint(
      x: (unzoomed.x - origin.x) / fitScale,
      y: (unzoomed.y - origin.y) / fitScale
    )
  }
}

// MARK: - Font and text metrics

private struct TextMetrics: Equatable, Sendable {
  let width: CGFloat
  let ascent: CGFloat
  let descent: CGFloat
  var height: CGFloat { ascent + descent }
}

private enum AnnotationFont {
  static func make(size: CGFloat) -> CTFont {
    let clamped = max(1, size)
    if let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, clamped, nil) {
      return font
    }
    return CTFontCreateWithName("HelveticaNeue-Bold" as CFString, clamped, nil)
  }

  static func line(_ text: String, size: CGFloat, color: InkColor? = nil) -> CTLine {
    var attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): make(size: size)
    ]
    if let color {
      attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.rgba.cgColor
    }
    return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
  }

  static func metrics(for text: String, fontSize: CGFloat) -> TextMetrics {
    let line = line(text, size: fontSize)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    return TextMetrics(width: max(0, width), ascent: max(0, ascent), descent: max(0, descent))
  }

  /// Draws one label centered at `center` in a context whose user space has a
  /// top-left origin and y increasing downward, as SwiftUI Canvas does. The
  /// line keeps its document font size and is scaled only through the context
  /// matrix, so preview and export share identical glyph shapes, baselines,
  /// color, rotation and scale without optical-size drift.
  static func draw(_ annotation: TextAnnotation, in context: CGContext, center: CGPoint, scale: CGFloat) {
    let line = line(annotation.string, size: annotation.fontSize, color: annotation.color)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    context.saveGState()
    context.translateBy(x: center.x, y: center.y)
    context.rotate(by: annotation.rotation)
    context.scaleBy(x: scale, y: -scale)
    context.textMatrix = .identity
    context.textPosition = CGPoint(x: -width / 2, y: -(ascent - descent) / 2)
    CTLineDraw(line, context)
    context.restoreGState()
  }
}

// MARK: - Image loading

private enum ImageLoader {
  static func load(
    url: URL, isCancelled: () -> Bool = { false }
  ) -> Result<LoadedImage, EditorFailure> {
    guard !isCancelled() else {
      return .failure(EditorFailure(message: "Image loading was cancelled."))
    }
    guard url.isFileURL else {
      return .failure(EditorFailure(message: "This image is not a local file."))
    }
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
      return .failure(EditorFailure(
        message: "The image could not be opened. It may be missing or in a format that is not supported."
      ))
    }
    let frameCount = CGImageSourceGetCount(source)
    guard frameCount > 0 else {
      return .failure(EditorFailure(
        message: "The image could not be opened. It may be missing or in a format that is not supported."
      ))
    }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    guard rawWidth > 0, rawHeight > 0,
          rawWidth <= EditorLimits.maxSourceDimension,
          rawHeight <= EditorLimits.maxSourceDimension else {
      return .failure(EditorFailure(message: "The image dimensions are not supported."))
    }
    let orientationValue = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
    let swapsAxes = (5...8).contains(orientationValue)
    let uprightWidth = swapsAxes ? rawHeight : rawWidth
    let uprightHeight = swapsAxes ? rawWidth : rawHeight
    let pixelCount = Double(uprightWidth) * Double(uprightHeight)
    let sideScale = Double(EditorLimits.maxDecodedDimension) / Double(max(uprightWidth, uprightHeight))
    let pixelScale = (Double(EditorLimits.maxDecodedPixels) / max(1, pixelCount)).squareRoot()
    let scale = min(1.0, sideScale, pixelScale)
    let maxPixel = max(1, Int((Double(max(uprightWidth, uprightHeight)) * scale).rounded(.down)))

    // One ImageIO oriented-thumbnail path handles normal and oversized inputs:
    // at the full upright max-pixel size it decodes original resolution, while
    // oversized inputs are subsampled in the same pass. EXIF orientation and
    // pixel aspect ratio are applied by ImageIO, so no custom orientation
    // transforms are needed here.
    let decodeOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard !isCancelled() else {
      return .failure(EditorFailure(message: "Image loading was cancelled."))
    }
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeOptions as CFDictionary),
          image.width > 0, image.height > 0 else {
      return .failure(EditorFailure(message: "The image could not be decoded."))
    }
    guard !isCancelled() else {
      return .failure(EditorFailure(message: "Image loading was cancelled."))
    }
    let budget = Double(EditorLimits.maxDecodedPixels) * 1.02
    guard image.width <= EditorLimits.maxDecodedDimension,
          image.height <= EditorLimits.maxDecodedDimension,
          Double(image.width) * Double(image.height) <= budget else {
      return .failure(EditorFailure(message: "The image could not be decoded within the memory limit."))
    }

    let sourceType = CGImageSourceGetType(source) as String?
    let losslessTypes: Set<String> = [
      "public.png", "public.tiff", "com.compuserve.gif", "com.microsoft.bmp"
    ]
    let isLosslessSource = sourceType == nil || losslessTypes.contains(sourceType ?? "")
    let sourceReportsAlpha = (properties[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false
    let decodedHasAlpha = imageHasAlpha(image)
    // Guard lossless and alpha behavior: stop rather than silently flattening
    // a source whose metadata promises an alpha channel that the decoded
    // bitmap lacks, and always export alpha or lossless sources as PNG.
    guard !sourceReportsAlpha || decodedHasAlpha else {
      return .failure(EditorFailure(
        message: "This image's transparency could not be preserved, so it cannot be edited safely."
      ))
    }
    let hasAlpha = sourceReportsAlpha || decodedHasAlpha
    let format: ExportFormat = (hasAlpha || isLosslessSource) ? .png : .jpeg
    let preview = makePreview(from: image) ?? image
    return .success(LoadedImage(
      image: image,
      previewImage: preview,
      originalPixelSize: CGSize(width: uprightWidth, height: uprightHeight),
      pixelSize: CGSize(width: image.width, height: image.height),
      frameCount: frameCount,
      format: format
    ))
  }

  private static func imageHasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
      return false
    case .premultipliedFirst, .premultipliedLast, .first, .last, .alphaOnly:
      return true
    @unknown default:
      return true
    }
  }

  /// Bounds the bitmap used by the interactive preview. Export and OCR do not
  /// read this copy.
  private static func makePreview(from image: CGImage) -> CGImage? {
    let width = image.width
    let height = image.height
    let maxSide = max(width, height)
    guard maxSide > EditorLimits.maxPreviewDimension else { return image }
    let scale = CGFloat(EditorLimits.maxPreviewDimension) / CGFloat(maxSide)
    let previewWidth = max(1, Int((CGFloat(width) * scale).rounded()))
    let previewHeight = max(1, Int((CGFloat(height) * scale).rounded()))
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
      data: nil,
      width: previewWidth,
      height: previewHeight,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: previewWidth, height: previewHeight))
    return context.makeImage()
  }
}

// MARK: - Preview painter

/// Draws the interactive composition into a SwiftUI Canvas. Coordinates are
/// display pixels (top-left origin), mapped to the aspect-fit rect and then
/// transformed by zoom and pan. Export uses the same geometry in CoreGraphics.
private enum EditorCanvasPainter {
  static func draw(
    context: inout GraphicsContext,
    size: CGSize,
    base: CGImage,
    baseSize: CGSize,
    state: EditorState,
    zoomScale: CGFloat,
    panOffset: CGSize
  ) {
    let displaySize = EditorGeometry.displayedSize(
      baseSize: baseSize,
      quarterTurns: state.quarterTurns
    )
    let fitScale = EditorGeometry.fitScale(viewSize: size, displaySize: displaySize)
    guard fitScale > 0 else { return }
    let fitSize = CGSize(width: displaySize.width * fitScale, height: displaySize.height * fitScale)
    let origin = CGPoint(
      x: (size.width - fitSize.width) / 2,
      y: (size.height - fitSize.height) / 2
    )
    let center = CGPoint(x: size.width / 2, y: size.height / 2)

    context.translateBy(x: center.x + panOffset.width, y: center.y + panOffset.height)
    context.scaleBy(x: zoomScale, y: zoomScale)
    context.translateBy(x: -center.x, y: -center.y)

    let baseImage = Image(decorative: base, scale: 1, orientation: .up)
    context.drawLayer { layer in
      layer.translateBy(x: center.x, y: center.y)
      layer.rotate(by: .radians(Double(state.quarterTurns) * .pi / 2))
      let baseRect = CGRect(
        x: -baseSize.width * fitScale / 2,
        y: -baseSize.height * fitScale / 2,
        width: baseSize.width * fitScale,
        height: baseSize.height * fitScale
      )
      layer.draw(baseImage, in: baseRect)
    }

    context.clip(to: Path(CGRect(origin: origin, size: fitSize)))

    for stroke in state.strokes {
      guard let firstPixel = stroke.points.first else { continue }
      let color = stroke.color.rgba.color
      let lineWidth = max(0.75, stroke.lineWidth * fitScale)
      if stroke.points.count == 1 {
        let point = CGPoint(
          x: origin.x + firstPixel.x * fitScale,
          y: origin.y + firstPixel.y * fitScale
        )
        let radius = lineWidth / 2
        let dot = Path(ellipseIn: CGRect(
          x: point.x - radius,
          y: point.y - radius,
          width: lineWidth,
          height: lineWidth
        ))
        context.fill(dot, with: .color(color))
        continue
      }
      var path = Path()
      path.move(to: CGPoint(
        x: origin.x + firstPixel.x * fitScale,
        y: origin.y + firstPixel.y * fitScale
      ))
      for point in stroke.points.dropFirst() {
        path.addLine(to: CGPoint(
          x: origin.x + point.x * fitScale,
          y: origin.y + point.y * fitScale
        ))
      }
      context.stroke(
        path,
        with: .color(color),
        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
      )
    }

    for annotation in state.texts {
      let position = CGPoint(
        x: origin.x + annotation.center.x * fitScale,
        y: origin.y + annotation.center.y * fitScale
      )
      context.withCGContext { cgContext in
        AnnotationFont.draw(annotation, in: cgContext, center: position, scale: fitScale)
      }
    }
  }
}

// MARK: - Compositor and encoder

/// Flattens the rotated base image and all annotations in one CoreGraphics
/// pass. Safe to call off the main actor: it uses no UIKit views or layers.
private enum ImageCompositor {
  static func render(
    base: CGImage,
    state: EditorState,
    scale: CGFloat,
    opaque: Bool,
    isCancelled: () -> Bool = { false }
  ) -> CGImage? {
    guard !isCancelled() else { return nil }
    let baseSize = CGSize(width: base.width, height: base.height)
    let displaySize = EditorGeometry.displayedSize(
      baseSize: baseSize,
      quarterTurns: state.quarterTurns
    )
    let outWidth = max(1, Int((displaySize.width * scale).rounded()))
    let outHeight = max(1, Int((displaySize.height * scale).rounded()))
    let scaleX = CGFloat(outWidth) / displaySize.width
    let scaleY = CGFloat(outHeight) / displaySize.height
    let uniformScale = (scaleX + scaleY) / 2
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = opaque
      ? CGImageAlphaInfo.noneSkipLast.rawValue
      : CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(
      data: nil,
      width: outWidth,
      height: outHeight,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: space,
      bitmapInfo: bitmapInfo
    ) else { return nil }
    context.interpolationQuality = .high

    if opaque {
      context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: CGFloat(outWidth), height: CGFloat(outHeight)))
    }

    // Base image in default Quartz coordinates (origin bottom-left, y up).
    // A negative rotation is clockwise on screen.
    guard !isCancelled() else { return nil }
    context.saveGState()
    context.translateBy(x: CGFloat(outWidth) / 2, y: CGFloat(outHeight) / 2)
    context.rotate(by: -CGFloat(EditorGeometry.normalizedTurns(state.quarterTurns)) * .pi / 2)
    let baseDrawWidth = CGFloat(base.width) * scaleX
    let baseDrawHeight = CGFloat(base.height) * scaleY
    context.draw(
      base,
      in: CGRect(
        x: -baseDrawWidth / 2,
        y: -baseDrawHeight / 2,
        width: baseDrawWidth,
        height: baseDrawHeight
      )
    )
    context.restoreGState()

    // Brush strokes. Display pixels are converted to Quartz's y-up space.
    for stroke in state.strokes {
      guard !isCancelled() else { return nil }
      guard let first = stroke.points.first else { continue }
      context.setStrokeColor(stroke.color.rgba.cgColor)
      context.setFillColor(stroke.color.rgba.cgColor)
      context.setLineWidth(max(1, stroke.lineWidth * uniformScale))
      context.setLineCap(.round)
      context.setLineJoin(.round)
      let firstPoint = quartzPoint(first, displayHeight: displaySize.height, scaleX: scaleX, scaleY: scaleY)
      if stroke.points.count == 1 {
        let radius = max(0.5, stroke.lineWidth * uniformScale / 2)
        context.fillEllipse(in: CGRect(
          x: firstPoint.x - radius,
          y: firstPoint.y - radius,
          width: radius * 2,
          height: radius * 2
        ))
        continue
      }
      let path = CGMutablePath()
      path.move(to: firstPoint)
      for point in stroke.points.dropFirst() {
        path.addLine(to: quartzPoint(point, displayHeight: displaySize.height, scaleX: scaleX, scaleY: scaleY))
      }
      context.addPath(path)
      context.strokePath()
    }

    // Text annotations share the preview's CoreText helper. Map Quartz's
    // bottom-left space to top-left display pixels, then draw each label at
    // its document font size through the context scale.
    context.saveGState()
    context.translateBy(x: 0, y: CGFloat(outHeight))
    context.scaleBy(x: 1, y: -1)
    for annotation in state.texts {
      guard !isCancelled() else { return nil }
      AnnotationFont.draw(
        annotation,
        in: context,
        center: CGPoint(
          x: annotation.center.x * scaleX,
          y: annotation.center.y * scaleY
        ),
        scale: uniformScale
      )
    }
    context.restoreGState()

    guard !isCancelled() else { return nil }
    return context.makeImage()
  }

  private static func quartzPoint(
    _ point: CGPoint,
    displayHeight: CGFloat,
    scaleX: CGFloat,
    scaleY: CGFloat
  ) -> CGPoint {
    CGPoint(
      x: point.x * scaleX,
      y: (displayHeight - point.y) * scaleY
    )
  }
}

private enum ImageEncoder {
  static func encode(_ image: CGImage, format: ExportFormat) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      data as CFMutableData,
      format.typeIdentifier,
      1,
      nil
    ) else { return nil }
    var properties: [CFString: Any] = [:]
    if format == .jpeg {
      properties[kCGImageDestinationLossyCompressionQuality] = EditorLimits.jpegQuality
    }
    CGImageDestinationAddImage(
      destination,
      image,
      properties.isEmpty ? nil : properties as CFDictionary
    )
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
  }
}

// MARK: - On-device OCR

/// Renders the current edited image (rotated base plus annotations) at a
/// bounded resolution and runs Vision text recognition with the upright image
/// orientation. No network access and no clipboard or document mutation.
private enum CaptureTextRecognition {
  static func recognize(base: CGImage, state: EditorState) async -> Result<String, EditorFailure> {
    let baseSize = CGSize(width: base.width, height: base.height)
    let displaySize = EditorGeometry.displayedSize(
      baseSize: baseSize,
      quarterTurns: state.quarterTurns
    )
    let maxSide = max(displaySize.width, displaySize.height)
    let sideScale = CGFloat(EditorLimits.ocrMaxDimension) / max(1, maxSide)
    let pixelCount = max(1, displaySize.width * displaySize.height)
    let pixelScale = (CGFloat(EditorLimits.ocrMaxPixels) / pixelCount).squareRoot()
    let scale = min(1, max(0.01, min(sideScale, pixelScale)))
    guard !Task.isCancelled else {
      return .failure(EditorFailure(message: "Text recognition was cancelled."))
    }
    guard let image = ImageCompositor.render(
      base: base, state: state, scale: scale, opaque: true,
      isCancelled: { Task.isCancelled }
    ) else {
      return .failure(EditorFailure(
        message: Task.isCancelled
          ? "Text recognition was cancelled."
          : "The current image could not be prepared for text recognition."
      ))
    }
    guard !Task.isCancelled else {
      return .failure(EditorFailure(message: "Text recognition was cancelled."))
    }
    var request = RecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = true
    do {
      let observations = try await request.perform(on: image, orientation: .up)
      guard !Task.isCancelled else {
        return .failure(EditorFailure(message: "Text recognition was cancelled."))
      }
      let candidates: [(text: String, box: CGRect)] = observations.compactMap { observation in
        guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
        return (text, observation.boundingBox.cgRect)
      }
      let sorted = candidates.sorted { first, second in
        let verticalDelta = first.box.maxY - second.box.maxY
        if abs(verticalDelta) > 0.015 { return verticalDelta > 0 }
        return first.box.minX < second.box.minX
      }
      return .success(sorted.map(\.text).joined(separator: "\n"))
    } catch {
      let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failure(EditorFailure(
        message: detail.isEmpty
          ? "The on-device text recognizer reported an unknown error."
          : detail
      ))
    }
  }
}

// MARK: - OCR sheet

private struct OCRSheet: View {
  let phase: OCRPhase
  let copied: Bool
  let onCopy: (String) -> Void
  let onRetry: () -> Void
  let onClose: () -> Void

  var body: some View {
    NavigationStack {
      content
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Recognized Text")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") { onClose() }
              .accessibilityLabel("Close recognized text")
              .accessibilityIdentifier("journal-capture-editor-ocr-close")
          }
        }
    }
  }

  @ViewBuilder private var content: some View {
    switch phase {
    case .idle, .recognizing:
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 12) {
          ProgressView().controlSize(.regular)
          Text("Recognizing Text…").font(.headline)
        }
        Text("Analyzing the current image on this device.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Recognizing text on this device")
    case .result(let transcript):
      VStack(alignment: .leading, spacing: 12) {
        Text("Select text below to copy it, or use Copy All.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        ScrollView {
          Text(transcript)
            .font(.body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .accessibilityIdentifier("journal-capture-editor-ocr-text")
        }
        .background(
          Color(uiColor: .secondarySystemBackground),
          in: RoundedRectangle(cornerRadius: 12)
        )
        Button { onCopy(transcript) } label: {
          Label(copied ? "Copied" : "Copy All", systemImage: copied ? "checkmark" : "doc.on.doc")
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel(copied ? "Recognized text copied" : "Copy all recognized text")
        .accessibilityIdentifier("journal-capture-editor-ocr-copy")
      }
    case .empty:
      VStack(alignment: .leading, spacing: 12) {
        Label("No Text Found", systemImage: "doc.text.magnifyingglass")
          .font(.headline)
        Text("No readable text was found in the current image. Try a clearer image or add text, then recognize again.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
    case .failed(let message):
      VStack(alignment: .leading, spacing: 12) {
        Label("Text Recognition Failed", systemImage: "exclamationmark.triangle")
          .font(.headline)
          .foregroundStyle(.orange)
        Text(message)
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Button { onRetry() } label: {
          Label("Try Again", systemImage: "arrow.clockwise")
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel("Try recognizing text again")
        .accessibilityIdentifier("journal-capture-editor-ocr-retry")
      }
    }
  }
}
#endif
