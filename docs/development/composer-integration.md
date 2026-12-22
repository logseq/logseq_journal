# Paired local composer development

Journal records the LUI dependency as an exact commit. Read the commit after
`#` in the `lui.0.1.0` `pin-depends` entry in `logseq_journal.opam`. From the
Journal root, check out that commit in sibling `../lui`, and verify `HEAD`
matches that URL fragment. `logseq_journal.opam.locked` records the same
commit.

For paired local development, use a dedicated development opam switch,
distinct from the prepared switch and other inputs for native builds.

```sh
opam pin add --no-action lui.0.1.0 ../lui
opam install lui.0.1.0
```

Pass `--switch` only to a native macOS build or the native producer. That
prepared switch must match the locks and pins. Keep the `../lui` checkout
clean, including untracked files, and use the `platform/apple` package from
that same checkout for Apple builds. Follow
[journal-build targets and prerequisites](../../.agents/skills/journal-build/references/targets.md)
to prepare that switch and choose the target. For CI local pins, that reference
requires a matching resolution record and a clean resolved commit.

The following explicit `--link-only` example uses the `platform/apple` package
from that checkout.

```sh
JOURNAL_LUI_PACKAGE_PATH="$PWD/../lui/platform/apple" \
  bash .agents/skills/journal-build/scripts/build_journal_apple.sh ios-simulator \
  /tmp/JournalComposer.app --link-only --cache-dir /tmp/journal-composer-cache
```

Link-only mode skips locked LUI checkout validation, so a stub from another LUI
revision covers only Swift and package checks. Link-only and preflight results
do not confirm an App. The entry point rejects a raw `JOURNAL_OCAML_OBJECT`
override. For runtime UI checks, use the verified native-manifest workflow in
[journal-build](../../.agents/skills/journal-build/SKILL.md).

LUI owns composer measurement, attachment preview/remove targets and the
feedback slot above controls. Journal supplies descriptors and public events.
The native picker and resource adapter stays mounted when the composer
collapses. Collapse hides the draft. Discard clears a draft in Editing. An
admitted save keeps its owner.

Journal can restore drafts from the account's last completed checkpoint, even
when the app starts offline with a saved account binding. Opening the draft
store requires local storage and an open graph that matches the selected graph.

If a checkpoint records an in-flight or unconfirmed save, Journal restores
that draft locked. The earlier save may have completed. Check the graph before
choosing **Use as new draft**. This keeps the text and attachments and lets
you edit the draft again. You must submit the new draft explicitly. Journal
never replays the interrupted save automatically.

Discard also invalidates the picker request generation. The app releases a
completion for the discarded draft so it cannot attach to a new draft.
Collapse preserves the generation, so a pending staging completion can still
update the hidden draft. Tests exercise both cases through public reducer
events.

Validation commands: `dune runtest` in LUI, `swift test` in
`lui/platform/apple`, and `dune exec test/journal_routes_test.exe` in Journal.
