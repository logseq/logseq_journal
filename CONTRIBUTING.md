# Contributing

## Build and test from the repository root

Run the full build and forced regression with a prepared locked opam switch. The tests in [`logseq_db_worker/test/test_effect_runner.ml`](logseq_db_worker/test/test_effect_runner.ml) start `python3` processes that import `cryptography` for the encrypted TLS pull cases. Without `cryptography`, those cases fail with `ModuleNotFoundError`. The [CI workflow](.github/workflows/ci.yml) is the source of truth for this setup.

### Prerequisites

- A prepared opam switch with the locked dependencies installed. List switches with `opam switch list --short`.
- `python3` with `venv` on `PATH`, and `openssl` on `PATH`.
- Access to PyPI for the `cryptography` wheel, unless pip can use its cache.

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
