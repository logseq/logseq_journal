# Native outline action ownership probe

The probe embeds `apple-tests/native-outline/outline_probe.ml` in the current Journal SwiftUI host through `tool/test_swiftui_outline.py`. The host overlays
only the probe `App.swift`. The probe mounts four fixed native rows through `Journal_view.View.Native_list` and the `journal-list` extension from `Journal_lui_native.registry`.

## Prerequisites

Prepare the locked macOS arm64 opam switch and LUI dependencies described in `CONTRIBUTING.md`. Set `JOURNAL_LUI_PACKAGE_PATH` to the locked LUI `platform/apple` package when it is not
at the helper default. The helper rejects ambient `PKG_CONFIG_PATH`.

`--native-object` requires a complete macOS arm64 OCaml object with `outline_probe.ml` linked last. A lone `.cmx`, a link-only stub or an object built for another target is not complete.
The helper target-checks the supplied object.

Run this checked example from the repository root. It uses the default `_build` layout and stops on the first error.

```sh
(
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
dune build app/native_embed.exe.o
ocamlfind ocamlopt -package lui \
  -I _build/default/app/.app.objs/byte -I _build/default/app \
  -c apple-tests/native-outline/outline_probe.ml \
  -o "$out/outline_probe.cmx"
dune rules --format=json app/native_embed.exe.o > "$out/rule.json"
python3 - "$out/rule.json" "$out" "$out/outline_probe_complete.o" <<'PY'
import json, os, subprocess, sys
rule_path, probe_dir, output = sys.argv[1:]
rules = json.load(open(rule_path))
if len(rules) != 1: raise SystemExit("expected one Dune rule")
action = rules[0]["action"]
if not (isinstance(action, list) and len(action) == 3 and action[0] == "chdir"): raise SystemExit("unexpected rule action")
if not (isinstance(action[2], list) and action[2] and action[2][0] == "run"): raise SystemExit("unexpected rule action")
argv = action[2][1:]
if os.path.basename(argv[0]) != "ocamlopt.opt": raise SystemExit("unexpected compiler")
out = argv.index("-o")
if argv[out + 1] != "app/native_embed.exe.o": raise SystemExit("unexpected output")
entry = argv.index("app/.native_embed.eobjs/native/dune__exe__Native_embed.cmx")
argv[out + 1] = output
argv[entry:entry + 1] = ["-I", probe_dir, os.path.join(probe_dir, "outline_probe.cmx")]
subprocess.run(argv, cwd=os.path.join(os.getcwd(), action[1]), check=True)
PY
env -u PKG_CONFIG_PATH python3 tool/test_swiftui_outline.py \
  --native-object "$out/outline_probe_complete.o"
)
```

Open the printed app path. Without `--native-object` the helper defaults to `--link-only`. It links a generated stub instead of compiling or embedding the OCaml probe, checks only Swift package linkability,
does not mount the fixture and is not runnable probe or runtime acceptance.

## Observed fixture

The window shows `Observed: No action` with an expanded `parent` disclosure containing `child` and unloaded `branch`, plus a root `sibling`.
Only `child`, `branch` and `sibling` have native `Delete` context menus. Delete updates `Observed` to `delete:child`, `delete:branch` or `delete:sibling`.
The disclosure-only `parent` has no Delete action. Toggling it reports `expanded:parent:false` and `expanded:parent:true`.
No database is opened and no row is deleted. The hierarchy and row contents remain after every observation. Repeated events arrive through the host extension hook and update through reactive LUI patches.

This tests the native production action owner. Application and detail reducers receive an already selected block ID and cannot reproduce native inherited parent actions. macOS observations do not establish UIKit row targeting or spoken VoiceOver behavior.
