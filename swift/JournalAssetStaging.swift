import Foundation
import OSLog

actor JournalAssetStaging {
  static let shared = JournalAssetStaging()

  /// Draft storage keeps at most 32 MiB per staged attachment. Flattened output
  /// over this per-file limit is rejected before staging and the editor keeps
  /// the edits and original open with a visible error. Draft-wide media and
  /// metadata budgets remain enforced by Draft_store: a rejected save keeps
  /// the previous complete snapshot, including the original attachment bytes,
  /// and submit reports the failure without dispatching a mutation.
  nonisolated static let maximumEditedBytes = 32 * 1024 * 1024

  nonisolated static func imageExtension(_ raw: String) -> String? {
    let ext = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return ext == "jpg" || ext == "png" ? ext : nil
  }

  /// Flattened editor output changes the file extension; keep the original
  /// display base and replace its extension with the actual encoded format.
  nonisolated static func editedTitle(_ title: String, ext: String) -> String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let base = (trimmed as NSString).deletingPathExtension
    let stem = base.isEmpty || base == "." ? "photo" : base
    return stem + "." + ext
  }

  nonisolated static func discard(_ file: URL) {
    do { try FileManager.default.removeItem(at: file) }
    catch let error as CocoaError where error.code == .fileNoSuchFile { }
    catch {
      let reason = JournalAssetDiagnostic.classify(error, stage: .cleanup)
      Logger(subsystem: "com.logseq.journal", category: "cleanup")
        .error("Temporary attachment cleanup could not finish (assetImport.cleanup.failed; \(reason.description, privacy: .public))")
    }
  }

  func copy(_ source: URL) -> Result<URL, JournalAssetDiagnostic> {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let ext = source.pathExtension.lowercased()
    let name = "journal-import-" + UUID().uuidString.lowercased() + (ext.isEmpty ? "" : "." + ext)
    let dest = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    do { try FileManager.default.copyItem(at: source, to: dest); return .success(dest) }
    catch { Self.discard(dest); return .failure(.classify(error, stage: .fileCopy)) }
  }

  func write(_ data: Data, ext: String) -> Result<URL, JournalAssetDiagnostic> {
    let dest = FileManager.default.temporaryDirectory.appendingPathComponent("journal-import-" + UUID().uuidString.lowercased() + "." + ext)
    do { try data.write(to: dest); return .success(dest) }
    catch { Self.discard(dest); return .failure(.classify(error, stage: .stageWrite)) }
  }

  /// Write flattened editor bytes into a fresh private staging path. The
  /// contract accepts only jpg or png extensions without a dot.
  func writeEdited(_ data: Data, ext rawExt: String) -> Result<URL, JournalAssetDiagnostic> {
    guard let ext = Self.imageExtension(rawExt), !data.isEmpty else {
      return .failure(.init(stage: .stageWrite, category: .unsupported))
    }
    guard data.count <= Self.maximumEditedBytes else {
      return .failure(.init(stage: .stageWrite, category: .noSpace))
    }
    let dest = FileManager.default.temporaryDirectory.appendingPathComponent(
      "journal-import-" + UUID().uuidString.lowercased() + "." + ext)
    do { try data.write(to: dest, options: .atomic); return .success(dest) }
    catch { Self.discard(dest); return .failure(.classify(error, stage: .stageWrite)) }
  }
}
