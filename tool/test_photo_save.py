#!/usr/bin/env python3
"""Native save-owner and byte-preserving file tests; never invokes Photos."""
import pathlib
import subprocess
import tempfile
import sys

root = pathlib.Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="journal-photo-save-test-") as directory:
    output = pathlib.Path(directory)
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
        "-module-cache-path", str(output / "module-cache"),
        str(root / "swift/JournalAssetDiagnostic.swift"),
        str(root / "swift/JournalAssetStaging.swift"),
        str(root / "swift/JournalPhotoSave.swift"),
        str(root / "swift/JournalPhotoSaveFile.swift"),
        str(root / "apple-tests/photo-save/JournalPhotoSaveTests.swift"),
        "-o", str(output / "tests"),
    ], check=True)
    subprocess.run([str(output / "tests"), *sys.argv[1:]], check=True)
    capture_tests = output / "CaptureStagingTests.swift"
    capture_tests.write_text('''import Foundation

@main struct CaptureStagingTests {
  @MainActor static func main() async {
    precondition(JournalAssetStaging.imageExtension(" JPG ") == "jpg")
    precondition(JournalAssetStaging.imageExtension("png") == "png")
    precondition(JournalAssetStaging.imageExtension("jpeg") == nil)
    precondition(JournalAssetStaging.imageExtension("heic") == nil)
    precondition(JournalAssetStaging.imageExtension("") == nil)
    precondition(JournalAssetStaging.editedTitle("camera.jpg", ext: "png") == "camera.png")
    precondition(JournalAssetStaging.editedTitle("photo.heic", ext: "jpg") == "photo.jpg")
    precondition(JournalAssetStaging.editedTitle("photo", ext: "png") == "photo.png")
    precondition(JournalAssetStaging.editedTitle("   ", ext: "jpg") == "photo.jpg")
    precondition(JournalAssetStaging.maximumEditedBytes == 32 * 1024 * 1024)
    let bytes = Data("flattened synthetic image".utf8)
    guard case .success(let jpg) = await JournalAssetStaging.shared.writeEdited(bytes, ext: "jpg")
    else { preconditionFailure("valid jpg edit was not staged") }
    guard case .success(let png) = await JournalAssetStaging.shared.writeEdited(bytes, ext: "png")
    else { preconditionFailure("valid png edit was not staged") }
    defer {
      JournalAssetStaging.discard(jpg)
      JournalAssetStaging.discard(png)
    }
    precondition(jpg != png)
    precondition(jpg.lastPathComponent.hasPrefix("journal-import-"))
    precondition(jpg.pathExtension == "jpg" && png.pathExtension == "png")
    precondition(try! Data(contentsOf: jpg) == bytes)
    precondition(try! Data(contentsOf: png) == bytes)
    guard case .failure(let invalid) = await JournalAssetStaging.shared.writeEdited(bytes, ext: "jpeg")
    else { preconditionFailure("unsupported extension was staged") }
    precondition(invalid == .init(stage: .stageWrite, category: .unsupported))
    guard case .failure(let empty) = await JournalAssetStaging.shared.writeEdited(Data(), ext: "png")
    else { preconditionFailure("empty edit was staged") }
    precondition(empty == .init(stage: .stageWrite, category: .unsupported))
    let oversized = Data(count: JournalAssetStaging.maximumEditedBytes + 1)
    guard case .failure(let tooLarge) = await JournalAssetStaging.shared.writeEdited(oversized, ext: "png")
    else { preconditionFailure("oversized edit was staged") }
    precondition(tooLarge == .init(stage: .stageWrite, category: .noSpace))
    print("PASS: edited image extension/title/fresh-path staging and rejection bounds")
  }
}
''')
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
        "-module-cache-path", str(output / "module-cache-capture"),
        str(root / "swift/JournalAssetDiagnostic.swift"),
        str(root / "swift/JournalAssetStaging.swift"),
        str(capture_tests),
        "-o", str(output / "capture-tests"),
    ], check=True)
    subprocess.run([str(output / "capture-tests"), *sys.argv[1:]], check=True)
