# Contributing

## Build and test from the repository root

Run the full build and forced regression with a prepared locked opam switch. The tests in [`logseq_db_worker/test/test_effect_runner.ml`](logseq_db_worker/test/test_effect_runner.ml) start `python3` processes that import `cryptography` for the encrypted TLS pull cases. Without `cryptography`, those cases fail with `ModuleNotFoundError`. The [CI workflow](.github/workflows/ci.yml) is the source of truth for this setup.

### Prerequisites

- A prepared opam switch with the locked dependencies installed. If you are setting up this project for the first time, follow [Prepare a locked switch on macOS](#prepare-a-locked-switch-on-macos).
- `python3` with `venv` on `PATH`, and `openssl` on `PATH`.
- Access to PyPI for the `cryptography` wheel, unless pip can use its cache.

### Prepare a locked switch on macOS

If you already have a prepared switch, skip to [Run](#run). For a fresh setup, work from the repository root with network access to Homebrew, GitHub and the opam package sources.

1. Install the Xcode command line tools, Homebrew and the native libraries from the CI workflow. Follow its native library step to set `PATH` and `PKG_CONFIG_PATH`.
2. Use the workflow's `CI_OPAM_VERSION`. Set `OPAMROOT` to a new directory for this project. Initialize it with opam's `init` subcommand and the `--bare` and `--no-setup` flags. Pass `default` and the full `CI_OPAM_REPOSITORY` URL, including the commit, as two separate arguments.
3. Use opam's `switch create` subcommand with a name such as `journal` and the compiler package from `CI_COMPILER`. Set `OPAMSWITCH` to that name and keep both environment variables set through the build.
4. Use Python 3 to run the [dependency preparer](.agents/skills/journal-build/scripts/prepare_ci_dependencies.py) without flags, then again with `--pin`. The first pass records the resolved commits in `.ci-reports/dependencies.json`. The second checks those commits and pins the local checkouts in `.ci-deps` to your switch. Keep those checkouts in place.
5. Follow the workflow steps **Verify native system dependencies on the fresh runner** and **Install locked dependencies** in order. The first uses `--depext-only` for system dependencies. The second installs the locked packages, including test dependencies, using the pins you just set.

### Run

Set `switch` to the prepared switch from `opam switch list --short`, then run this subshell from the repository root. It stops at the first failure, leaves the opam selection unchanged, and removes its temporary virtual environment on exit.

```sh
(
set -eu
: "${switch:?set switch to the prepared opam switch}"
test_venv="$(mktemp -d "${TMPDIR:-/tmp}/journal-test-python.XXXXXX")"
trap 'rm -rf "$test_venv"' EXIT
python3 -m venv "$test_venv"
"$test_venv/bin/python" -m pip install --disable-pip-version-check --only-binary=:all: 'cryptography==46.0.5'
export OPAMSWITCH="$switch"
export PYTHONDONTWRITEBYTECODE=1
opam exec -- dune build @all app/native_embed.exe.o
PATH="$test_venv/bin:$PATH" opam exec -- dune runtest --force
)
```
