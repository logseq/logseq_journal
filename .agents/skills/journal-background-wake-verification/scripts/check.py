#!/usr/bin/env python3
"""Check Journal background wake reconciliation with TLC and implementation harnesses."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import urllib.request

SKILL_DIR = Path(__file__).resolve().parents[1]
ROOT = SKILL_DIR.parents[2]
TLA_DIR = SKILL_DIR / "tla"
TLA_URL = "https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar"
TLA_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"


def run(command: list[str], cwd: Path) -> None:
    print("+ " + " ".join(command), flush=True)
    subprocess.run(command, cwd=cwd, check=True)


def tla_jar() -> Path:
    configured = os.environ.get("TLA2TOOLS")
    if configured:
        jar = Path(configured).expanduser()
        if not jar.is_file():
            raise RuntimeError(f"TLA2TOOLS does not name a file: {jar}")
        return jar

    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "logseq-journal" / "tla2tools" / "v1.7.4"
    jar = cache / "tla2tools.jar"
    if not jar.exists():
        cache.mkdir(parents=True, exist_ok=True)
        temporary = cache / "tla2tools.jar.download"
        print(f"+ download {TLA_URL}", flush=True)
        with urllib.request.urlopen(TLA_URL, timeout=30) as response, temporary.open("wb") as output:
            shutil.copyfileobj(response, output)
        digest = hashlib.sha256(temporary.read_bytes()).hexdigest()
        if digest != TLA_SHA256:
            temporary.unlink(missing_ok=True)
            raise RuntimeError(f"tla2tools.jar checksum mismatch: got {digest}")
        temporary.replace(jar)
    digest = hashlib.sha256(jar.read_bytes()).hexdigest()
    if digest != TLA_SHA256:
        raise RuntimeError(f"cached tla2tools.jar checksum mismatch: got {digest}")
    return jar


def git_common_dir() -> Path | None:
    try:
        value = subprocess.check_output(
            ["git", "rev-parse", "--git-common-dir"], cwd=ROOT, text=True, stderr=subprocess.DEVNULL
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    path = Path(value)
    if not path.is_absolute():
        path = ROOT / path
    return path.resolve()


def opam_switch() -> str | None:
    override = os.environ.get("JOURNAL_OPAM_SWITCH")
    if override:
        return override
    if (ROOT / "_opam").exists():
        return str(ROOT)
    common = git_common_dir()
    if common is not None:
        main_checkout = common.parent
        if (main_checkout / "_opam").exists():
            return str(main_checkout)
    return None


def check_tla() -> None:
    java = os.environ.get("JAVA", "java")
    run([
        java,
        "-XX:+UseParallelGC",
        "-jar",
        str(tla_jar()),
        "-config",
        "JournalBackgroundWake.cfg",
        "JournalBackgroundWake.tla",
    ], TLA_DIR)
    print("PASS TLA+ wake reconciliation model", flush=True)


def check_lifecycle() -> None:
    cases = {
        "early": "DemandCovered", "cache": "StartupRecoverable",
        "replace": "DemandCovered", "forget": "DemandCovered",
        "auth": "DemandCovered", "leak": "ResourceBound",
        "backlog": "ResourceBound", "stuck": "EventuallyReconciled",
        "fixed": None,
    }
    config = (TLA_DIR / "JournalLifecycle.cfg").read_text()
    jar = tla_jar().resolve()
    for fault, rule in cases.items():
        with tempfile.TemporaryDirectory(prefix="journal-tlc-") as directory:
            path = Path(directory)
            shutil.copy(TLA_DIR / "JournalLifecycle.tla", path)
            case = config.replace('"fixed"', f'"{fault}"')
            if fault == "stuck":
                case = "\n".join(f"PROPERTY {rule}" if line.startswith("PROPERTY ") else line
                                 for line in case.splitlines()) + "\n"
            (path / "JournalLifecycle.cfg").write_text(case)
            result = subprocess.run([
                os.environ.get("JAVA", "java"), "-XX:+UseParallelGC", "-jar", str(jar),
                "-workers", "1", "-config", "JournalLifecycle.cfg", "JournalLifecycle.tla",
            ], cwd=path, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        output = result.stdout
        if rule is None:
            ok = result.returncode == 0 and "Model checking completed. No error has been found" in output
        elif fault == "stuck":
            ok = result.returncode == 13 and "Temporal properties were violated" in output
        else:
            ok = result.returncode == 12 and f"Invariant {rule} is violated" in output
        if not ok:
            print(output)
            raise RuntimeError(f"unexpected TLC verdict for {fault}: {result.returncode}")
        print(f"RED {fault}: {rule}" if rule else "GREEN lifecycle", flush=True)
        for line in output.splitlines():
            if line.startswith("State ") or "distinct states found" in line:
                print(line, flush=True)


def check_ocaml_controller() -> None:
    command = ["opam", "exec"]
    switch = opam_switch()
    if switch:
        command.append(f"--switch={switch}")
    command.extend(["--", "dune", "exec", "test/journal_background_test.exe"])
    run(command, ROOT)
    print("PASS OCaml queued-outcome controller harness", flush=True)


def check_swift_runtime() -> None:
    if sys.platform != "darwin":
        raise RuntimeError("the Swift runtime harness requires macOS and Xcode command line tools")
    run(["python3", "tool/test_swiftui_services.py"], ROOT)
    print("PASS Swift foreground-exit/background runtime harness", flush=True)


def main() -> int:
    try:
        if sys.argv[1:] not in ([], ["--tla-only"]):
            raise RuntimeError("usage: check.py [--tla-only]")
        check_lifecycle()
        check_tla()
        if sys.argv[1:]:
            return 0
        check_ocaml_controller()
        check_swift_runtime()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"FAIL journal background wake verification: {error}", file=sys.stderr, flush=True)
        return 1
    print("PASS journal background wake verification", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
