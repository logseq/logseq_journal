# Build and launch on a new isolated iOS Simulator

Run from a prepared Apple Silicon Mac. Read the repository's journal-build skill
first. You need Xcode with an installed iOS 26 or newer runtime, Python 3, bash,
git, opam, pkg-config, GMP, and a provisioned locked switch with matching clean
LUI sources. The builder checks Swift, the SDK, the compiler, pins and native
provenance. It never installs or repairs dependencies.

Inspect available identifiers with `xcrun simctl list runtimes -j` and
`xcrun simctl list devicetypes -j`. Use explicit identifiers, not `booted`.

```sh
python3 .agents/skills/journal-build/scripts/run_isolated_simulator.py \
  --evidence-dir "$HOME/Library/Application Support/Journal isolated evidence" \
  --switch logseq-journal-lui \
  --lui-package "$HOME/.opam/logseq-journal-lui/.opam-switch/sources/lui/platform/apple" \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-26-1 \
  --device-type com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro \
  --jobs 4
```

Paths can contain spaces because the script passes subprocess arguments as
arrays. Set the job count between 1 and 64 and use an evidence directory outside
the repository. The script exits with a nonzero status if a prerequisite, runtime
or device type is missing, or if a build or `simctl` command fails. It never
falls back to a stale manifest or app. Build commands have a 30-minute timeout.
Other commands have a five-minute limit.

An invocation that passes the argument and dependency checks creates an
`isolated-*` session directory under `--evidence-dir` and writes `session.json`.
The script checks the selected runtime and device type after it creates that
directory, so a missing runtime or device type leaves a failed session with no
device.

The script reuses the `<evidence-dir>/build cache` directory under a lock and
validates hashes. Sessions that use the same `--evidence-dir` share that cache.
It reads the producer and target manifests from the current commands' output.
The script runs the native producer before the experimental Simulator import.
After both builds succeed for the recorded HEAD, it compares packaged file
hashes with the target manifest. It compares HEAD and the local diff with values
recorded at session start. It compares both manifests' source maps with the
current worktree, including untracked build inputs, and records the verified
source map. HEAD equality alone is not source provenance.

The script creates a new device and records its UDID only when the runtime and
device type are available, both builds succeed for the recorded HEAD, and all
checks above pass. It boots that device.
Immediately before installation, it rechecks the target manifest's source map
against the current worktree. It installs and launches the app using the new
UDID. It preserves existing devices, graphs, logins and caches.

`session.json` records the status, commands, tooling hashes and
`cross_abi_validated` from the start. It adds the source HEAD, manifest hashes,
App path, bundle identifier, verified source map and new UDID only as each step
succeeds. An early failed session can lack fields for steps it never reached.
Adjacent stdout/stderr files, diff and device inventory preserve raw evidence.
The launch screenshot may capture the initial splash.

`status: launched` requires the install, launch, container and screenshot
commands to exit 0. A `status: failed` session may contain an installed and
launched app on a booted device, or may contain no device. Read
`simulator_udid` before you expect a device to clean up.

`commands[].returncode` is recorded only after the process returns and its
output is saved. A missing return code can mean a timeout, an interruption, a
child process start failure, or an output decoding or recording failure. A
`simctl` command that returns a nonzero code records that return code. Read the
`error` field and any adjacent logs to diagnose the failure.

Use the new UDID to inspect the UI and verify onboarding or sync separately.
Stop at authentication and request user sign-in. Never reuse an existing
device's credentials or select a real remote graph without authorization.
Experimental host restamping records `cross_abi_validated=false`. Full iOS
cross-compilation and device ABI compatibility require separate evidence.

Repeat the same command to check warm builds and isolation. Verify that it
creates a new device and session and revalidates the current inputs. Keep failed
sessions for investigation. Do not resume them by guessing which app to reuse.
The script records each UDID at creation and keeps the device available for
manual review if a later step fails. After review, delete only devices created by
these sessions:

```sh
xcrun simctl shutdown "$OWNED_SESSION_UDID"
xcrun simctl delete "$OWNED_SESSION_UDID"
```

Inspect the session first. Never substitute `all` or an existing user's UDID.
Delete only the external caches and evidence for your task once review is
complete. The script keeps the artifacts and devices until you remove them.

A session's `isolated-*` directory holds its `session.json`, command logs, diff
output and screenshot. You can delete one session directory without affecting
sibling sessions under the same `--evidence-dir`. The `build cache` directory
under `--evidence-dir` holds the build outputs and manifests that sessions under
that root reference. Keep `build cache` until no session under that evidence
root depends on it.

## Regression checks

```sh
PYTHONDONTWRITEBYTECODE=1 python3 .agents/skills/journal-build/scripts/test_journal_build.py
```

The regression needs `JOURNAL_TEST_SWITCH` set to a prepared switch, or
`ocamlopt` and `dune` available on `PATH` from a prepared switch.

The native Dune producer fixture links real objects with `-cclib -Lrelative` and
`-cclib app/libgmp.a`. It generates receipts in a workspace whose path contains
spaces and apostrophes, imports them, and runs the producer again without
relinking. The importer rejects split options, unbound providers, response files
and conflicting hashes. The regression exercises compiler arguments through the
producer and importer because no app reducer handles them.
