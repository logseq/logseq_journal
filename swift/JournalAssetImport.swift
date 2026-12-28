import CryptoKit
import LUIAppleBackend
import Observation
import OSLog
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

@MainActor enum JournalAssetImport {
  struct Request: Codable, Equatable {
    let id: Int
    let source: String?
    let staged: Bool?
    let maxSelections: Int?
  }

  struct Pick: Codable {
    let operation: String; let asset: String; let localMutation: String; let metadataMutation: String
    let path: String; let title: String; let type: String; let sourceIdentity: String?
  }
  struct Event: Codable {
    let action: String
    var selection: Pick? = nil
    var items: [Pick]? = nil
    var request: Request? = nil
    var error: String? = nil
    var reason: String? = nil
    var token: String? = nil
  }

  struct PendingItem: Decodable, Identifiable {
    let token: String
    let path: String
    let title: String
    let type: String?
    let sourceIdentity: String?
    var id: String { token }
    var fileType: String { type ?? "bin" }
    var isImage: Bool { JournalImportThumbnail.imageTypes.contains(fileType) }
  }

  struct Properties: Decodable {
    let enabled: Bool
    let completion: String?
    let error: String?
    let request: Request?
    let pending: [PendingItem]?
    let edit: JournalCaptureAttachment.EditRequest?
  }

  @Observable final class Selection {
    var operation: String?
    private var source: URL?
    private var scoped = false

    func retain(_ url: URL, operation: String) {
      release()
      source = url
      scoped = url.startAccessingSecurityScopedResource()
      self.operation = operation
    }

    func release() {
      if scoped { source?.stopAccessingSecurityScopedResource() }
      source = nil
      scoped = false
      operation = nil
    }
  }

  #if os(iOS)
  private struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(onImage: onImage, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
      let picker = UIImagePickerController()
      picker.sourceType = .camera
      picker.delegate = context.coordinator
      return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
      UINavigationControllerDelegate
    {
      let onImage: (UIImage) -> Void
      let onCancel: () -> Void

      init(onImage: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
        self.onImage = onImage
        self.onCancel = onCancel
      }

      func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
      ) {
        if let image = info[.originalImage] as? UIImage { onImage(image) }
        picker.dismiss(animated: true)
      }

      func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        onCancel()
        picker.dismiss(animated: true)
      }
    }
  }
  #endif

  struct View: SwiftUI.View {
    let context: LUIAppleExtensionViewContext
    @State private var selection = Selection()
    @State private var filePresented = false
    @State private var photosPresented = false
    @State private var cameraPresented = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importTask: Task<Void, Never>?
    @State private var armedRequest: Request?
    @State private var epoch = 0
    @State private var handled = false
    @State private var lastRequest = 0
    @State private var error: String?

    private var properties: Properties? {
      JournalExtensions.decode(Properties.self, context: context)
    }

    private var request: Request? { properties?.request }
    private var edit: JournalCaptureAttachment.EditRequest? { properties?.edit }

    private func emit(_ event: Event) -> Bool {
      guard let data = try? JSONEncoder().encode(event) else { return false }
      return JournalExtensions.emit(context: context, payload: data)
    }

    private func isCurrent(_ request: Request, epoch: Int) -> Bool {
      self.epoch == epoch && self.request?.id == request.id
        && context.isUserInteractionEnabled && properties?.enabled == true
    }

    private func emitDismissed() {
      guard !handled else { return }
      handled = true
      _ = emit(Event(action: "dismissed", request: armedRequest))
    }

    private func emitUnavailable(_ reason: String, request: Request) {
      handled = true
      _ = emit(Event(action: "unavailable", request: request, reason: reason))
    }

    private func pick(path: String, title: String, type: String, identity: String) -> Pick {
      Pick(operation: UUID().uuidString.lowercased(), asset: UUID().uuidString.lowercased(),
        localMutation: UUID().uuidString.lowercased(), metadataMutation: UUID().uuidString.lowercased(),
        path: path, title: title, type: type.isEmpty ? "bin" : type, sourceIdentity: identity)
    }

    private func discard(_ items: [Pick]) {
      for item in items { JournalAssetStaging.discard(URL(fileURLWithPath: item.path)) }
    }

    private func emitBatch(_ items: [Pick], failures: [JournalAssetDiagnostic], request: Request, epoch: Int) {
      guard !Task.isCancelled, isCurrent(request, epoch: epoch) else { discard(items); return }
      handled = true
      let payload = Event(action: "picked-batch", items: items, request: request,
        error: JournalAssetDiagnostic.summary(failures))
      if !emit(payload) {
        discard(items)
        error = "The destination is no longer available. Select the files again."
      }
    }

    private func handleFiles(_ sources: [URL], request: Request, epoch: Int) async {
      guard !Task.isCancelled, isCurrent(request, epoch: epoch) else { return }
      handled = true
      guard request.staged == true else {
        guard let source = sources.first else { return }
        let item = pick(path: source.path(percentEncoded: false), title: source.lastPathComponent,
                        type: source.pathExtension.lowercased(), identity: "files:" + source.standardizedFileURL.absoluteString)
        let operation = item.operation
        selection.retain(source, operation: operation)
        if !emit(Event(action: "picked", selection: item, request: request)) { selection.release(); error = "The destination is no longer available. Select the file again." }
        return
      }
      var items: [Pick] = []
      var seen = Set((properties?.pending ?? []).compactMap(\.sourceIdentity))
      var failures: [JournalAssetDiagnostic] = []
      let remaining = max(0, request.maxSelections ?? sources.count)
      for source in sources {
        let identity = "files:" + source.standardizedFileURL.absoluteString
        guard seen.insert(identity).inserted else { continue }
        guard items.count < remaining else { failures.append(.init(stage: .selection, category: .selectionLimit)); continue }
        guard !Task.isCancelled, isCurrent(request, epoch: epoch) else { discard(items); return }
        let copy: URL
        switch await JournalAssetStaging.shared.copy(source) {
        case .success(let staged): copy = staged
        case .failure(let reason): failures.append(reason); continue
        }
        guard !Task.isCancelled, isCurrent(request, epoch: epoch) else {
          JournalAssetStaging.discard(copy); discard(items); return
        }
        items.append(pick(path: copy.path(percentEncoded: false), title: source.lastPathComponent,
                          type: source.pathExtension.lowercased(), identity: identity))
      }
      emitBatch(items, failures: failures, request: request, epoch: epoch)
    }

    private func stageData(_ data: Data, ext: String, title: String, identity: String) async -> Result<Pick, JournalAssetDiagnostic> {
      switch await JournalAssetStaging.shared.write(data, ext: ext) {
      case .success(let dest):
        return .success(pick(path: dest.path(percentEncoded: false), title: title, type: ext, identity: identity))
      case .failure(let reason): return .failure(reason)
      }
    }

    private func importPhotos(_ selected: [PhotosPickerItem], request: Request, epoch: Int) async {
      var items: [Pick] = []
      var seen = Set((properties?.pending ?? []).compactMap(\.sourceIdentity))
      var failures: [JournalAssetDiagnostic] = []
      let remaining = max(0, request.maxSelections ?? selected.count)
      for item in selected {
        guard !Task.isCancelled, isCurrent(request, epoch: epoch) else { discard(items); return }
        if let identifier = item.itemIdentifier, seen.contains("photos:" + identifier) { continue }
        guard items.count < remaining else { failures.append(.init(stage: .selection, category: .selectionLimit)); continue }
        let data: Data
        do {
          guard let loaded = try await item.loadTransferable(type: Data.self) else {
            failures.append(.init(stage: .photoLoad, category: .dataUnavailable)); continue
          }
          data = loaded
        } catch {
          failures.append(.classify(error, stage: .photoLoad)); continue
        }
        guard !Task.isCancelled, isCurrent(request, epoch: epoch) else { discard(items); return }
        let identity = "photos:" + (item.itemIdentifier ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        guard seen.insert(identity).inserted else { continue }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
        switch await stageData(data, ext: ext, title: "photo." + ext, identity: identity) {
        case .success(let staged): items.append(staged)
        case .failure(let reason): failures.append(reason)
        }
      }
      emitBatch(items, failures: failures, request: request, epoch: epoch)
    }

    var body: some SwiftUI.View {
      let _ = context.revision
      VStack(spacing: 0) {
        context.content
        Color.clear.frame(width: 1, height: 1).allowsHitTesting(false)
      }
      .fileImporter(isPresented: $filePresented, allowedContentTypes: [.item], allowsMultipleSelection: armedRequest?.staged == true) { result in
        guard let request = armedRequest else { return }
        let epoch = self.epoch
        guard isCurrent(request, epoch: epoch) else { return }
        switch result {
        case .success(let sources):
          if sources.isEmpty { emitDismissed() }
          else {
            handled = true
            importTask?.cancel()
            importTask = Task { await handleFiles(sources, request: request, epoch: epoch) }
          }
        case .failure(let failure):
          selection.release()
          if (failure as NSError).code == NSUserCancelledError { emitDismissed() }
          else if isCurrent(request, epoch: epoch) { emitUnavailable("Unable to access the selected files. Please try again. (\(JournalAssetDiagnostic.classify(failure, stage: .fileSelection)))", request: request) }
        }
      }
      .photosPicker(isPresented: $photosPresented, selection: $photoItems,
                    maxSelectionCount: max(1, armedRequest?.maxSelections ?? 1), selectionBehavior: .ordered, matching: .images)
      .sheet(isPresented: $cameraPresented) {
        #if os(iOS)
        CameraPicker(onImage: { image in
          guard let request = armedRequest, isCurrent(request, epoch: epoch) else { return }
          handled = true
          let epoch = self.epoch
          importTask?.cancel()
          importTask = Task {
            let result: Result<Pick, JournalAssetDiagnostic>
            if let data = image.jpegData(compressionQuality: 0.9) {
              result = await stageData(data, ext: "jpg", title: "camera.jpg", identity: "camera:" + UUID().uuidString.lowercased())
            } else { result = .failure(.init(stage: .cameraEncode, category: .dataUnavailable)) }
            switch result {
            case .success(let item): emitBatch([item], failures: [], request: request, epoch: epoch)
            case .failure(let reason): emitBatch([], failures: [reason], request: request, epoch: epoch)
            }
          }
        }, onCancel: emitDismissed)
        #else
        EmptyView()
        #endif
      }
      .onChange(of: filePresented) { _, presented in if !presented { emitDismissed() } }
      .onChange(of: photosPresented) { _, presented in if !presented && photoItems.isEmpty { emitDismissed() } }
      .onChange(of: photoItems) { _, items in
        guard !items.isEmpty, let request = armedRequest else { return }
        guard isCurrent(request, epoch: epoch) else { return }
        handled = true
        photoItems = []
        importTask?.cancel()
        let epoch = self.epoch
        importTask = Task { await importPhotos(items, request: request, epoch: epoch) }
      }
      .onChange(of: request?.id, initial: true) { _, id in
        guard let id, id != lastRequest else { return }
        epoch += 1
        importTask?.cancel()
        let wasPresenting = filePresented || photosPresented || cameraPresented
        if id <= 0 || wasPresenting {
          handled = true
          filePresented = false; photosPresented = false; cameraPresented = false
          armedRequest = nil
          lastRequest = id
          return
        }
        guard context.isUserInteractionEnabled, properties?.enabled == true, selection.operation == nil, let request else { return }
        lastRequest = id
        armedRequest = request
        handled = false
        photoItems = []
        switch request.source ?? "files" {
        case "files": filePresented = true
        case "photos": photosPresented = true
        case "camera":
          #if os(iOS)
          if UIImagePickerController.isSourceTypeAvailable(.camera) { cameraPresented = true }
          else { emitUnavailable("The camera is not available on this device.", request: request) }
          #else
          emitUnavailable("Camera capture is not available on this platform.", request: request)
          #endif
        default: emitUnavailable("Unknown attachment source.", request: request)
        }
      }
      .onChange(of: properties?.completion) { _, operation in
        guard let operation, operation == selection.operation else { return }
        selection.release()
        error = properties?.error
      }
      .onDisappear {
        epoch += 1
        importTask?.cancel()
        selection.release()
      }
      .modifier(CaptureImageEditorHost(context: context, request: edit))
      .alert("Unable to import file", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK", role: .cancel) { error = nil }
      } message: { Text(error ?? "") }
    }
  }
}

/// Private host for the full-screen Capture image editor. It rides on the
/// existing attachment import component and uses a separate edit prop so the
/// picker request, armed state and enabled flag keep their original behavior,
/// including editing while the pending strip is at its attachment limit.
@MainActor
private struct CaptureImageEditorHost: ViewModifier {
  let context: LUIAppleExtensionViewContext
  let request: JournalCaptureAttachment.EditRequest?
  @State private var presented: JournalCaptureAttachment.EditRequest?
  @State private var lastRequest = 0

  private func emit(_ event: JournalAssetImport.Event) -> Bool {
    guard let data = try? JSONEncoder().encode(event) else { return false }
    return JournalExtensions.emit(context: context, payload: data)
  }

  private var currentEdit: JournalCaptureAttachment.EditRequest? {
    JournalExtensions.decode(JournalAssetImport.Properties.self, context: context)?.edit
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: request, initial: true) { _, request in
        guard let request else {
          lastRequest = 0
          if presented != nil { presented = nil }
          return
        }
        guard request.id != lastRequest else { return }
        lastRequest = request.id
        #if os(iOS)
        if context.isUserInteractionEnabled {
          presented = request
        }
        #endif
      }
      #if os(iOS)
      .fullScreenCover(item: $presented) { request in
        JournalCaptureImageEditor(
          url: URL(fileURLWithPath: request.path),
          onCancel: {
            _ = emit(JournalCaptureAttachment.dismissedEvent(for: request))
            presented = nil
          },
          onSave: { data, ext in
            await save(data: data, ext: ext, request: request)
          }
        )
        .interactiveDismissDisabled(true)
      }
      #endif
  }

  #if os(iOS)
  private func save(
    data: Data, ext rawExt: String, request: JournalCaptureAttachment.EditRequest
  ) async -> String? {
    // The editor may have outlived its pending item, capture lock or owner.
    guard currentEdit == request, context.isUserInteractionEnabled else {
      return "This image is no longer available to edit."
    }
    let destination: URL
    switch await JournalAssetStaging.shared.writeEdited(data, ext: rawExt) {
    case .success(let url):
      destination = url
    case .failure(let reason):
      switch reason.category {
      case .unsupported:
        return data.isEmpty
          ? "The edited image could not be saved."
          : "This image could not be saved in a supported format."
      case .noSpace where data.count > JournalAssetStaging.maximumEditedBytes:
        return "The edited image is too large to keep in this draft."
      default:
        return "The edited image could not be saved. Try again."
      }
    }
    let ext = JournalAssetStaging.imageExtension(rawExt) ?? ""
    guard currentEdit == request, context.isUserInteractionEnabled else {
      JournalAssetStaging.discard(destination)
      return "This image is no longer available to edit."
    }
    let pick = JournalCaptureAttachment.editedPick(
      for: request, path: destination.path(percentEncoded: false), ext: ext)
    guard emit(JournalCaptureAttachment.editedEvent(for: request, pick: pick)) else {
      JournalAssetStaging.discard(destination)
      return "The edited image could not be saved. Try again."
    }
    presented = nil
    return nil
  }
  #endif
}
