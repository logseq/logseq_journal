import LUIAppleBackend

/// Keep the system symbol names in sync with their OCaml icon call sites.
/// The registry below uses `app:<slug>` names with dots replaced by dashes.
let journalIconNames: [String] = [
    "arrow.clockwise",
    "arrow.triangle.2.circlepath",
    "arrow.up",
    "book",
    "calendar",
    "camera",
    "checkmark.circle",
    "checkmark.square",
    "chevron.down",
    "chevron.left",
    "chevron.right",
    "circle",
    "circle.fill",
    "clock",
    "doc",
    "doc.on.doc",
    "doc.text",
    "ellipsis",
    "exclamationmark.circle",
    "exclamationmark.triangle",
    "folder",
    "gearshape",
    "icloud.and.arrow.down",
    "link",
    "lock.doc",
    "lock.shield",
    "minus.circle",
    "paperclip",
    "person.crop.circle",
    "photo",
    "play.rectangle",
    "plus",
    "plus.circle",
    "questionmark.folder",
    "rectangle.portrait.and.arrow.right",
    "slider.horizontal.3",
    "square.and.pencil",
    "star",
    "stethoscope",
    "trash",
    "xmark",
]

let journalAppIcons: [String: LUIAppleIconSource] = Dictionary(
    uniqueKeysWithValues: journalIconNames.map { name in
        (name.replacingOccurrences(of: ".", with: "-"), .systemName(name))
    } + [("robot", .assetName("ComposerBot"))]
)
