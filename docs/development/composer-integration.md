# Paired local composer development

Journal follows LUI `main` through the project's existing
`pin-depends` entry in `logseq_journal.opam`.
[LUI PR #93](https://github.com/logseq/lui/pull/93) merged into `main`.
Journal no longer needs a temporary pin to that PR. Resolve the current
`main` revision before testing.
For paired local development, use a dedicated development opam switch:

```sh
opam pin add --no-action lui.0.1.0 ../lui
opam install lui.0.1.0
```

Fetch LUI `origin/main` and use a checkout of that revision.
Verify `git -C ../lui rev-parse HEAD` matches
`git -C ../lui rev-parse origin/main` before building.
Apple builds must use the same checkout's backend package:

```sh
JOURNAL_LUI_PACKAGE_PATH="$PWD/../lui/platform/apple" \
  bash .agents/skills/journal-build/scripts/build_journal_apple.sh ios-simulator \
  /tmp/JournalComposer.app --link-only --cache-dir /tmp/journal-composer-cache
```

This assembles a link-only stub for Swift/package checks. For runtime UI checks,
use the verified native-manifest workflow in [journal-build](../../.agents/skills/journal-build/SKILL.md).
The entry point rejects a raw `JOURNAL_OCAML_OBJECT` override. Use the stub
only for link checks.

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
The existing full Journal suite also has a source-boundary assertion requiring
`V.progress` in `app/journal_timeline.ml`; it fails on the unchanged base commit
as well and is unrelated to composer behavior.
