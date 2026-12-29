"""Run the native wire port against the generated public OCaml platform codec.

Invoke from the repository: dune exec -- python3 tool/test_swiftui_platform.py
The script builds the production app archives with Dune, compiles only the wire
test against their public interfaces and links it with the Dune-selected native
archives. The temporary service adapter uses installed SwiftUI types; no
production OCaml or Dune file is modified and no application, credentials or
graph is opened.
"""
from graphlib import CycleError, TopologicalSorter
from pathlib import Path
import json
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def run(directory, command, echo=True):
    result = subprocess.run(command, cwd=directory, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(f'{command[0]} exited {result.returncode}:\n{result.stdout}{result.stderr}')
    if echo and result.stdout:
        print(result.stdout.strip())
    return result.stdout


def archive_order(libraries):
    """Order Dune-selected archives so native module imports resolve first."""
    paths = [str(path) for path in libraries]
    info = run(ROOT, ['ocamlobjinfo', '-no-code', '-no-approx', *paths], echo=False)
    definitions = {}
    imports = {}
    current, section = None, None
    for line in info.splitlines():
        if line.startswith('File '):
            current, section = line[len('File '):], None
            imports.setdefault(current, set())
        elif line.startswith('Name: '):
            definitions.setdefault(line[len('Name: '):], []).append(current)
        elif line.startswith(('Interfaces imported:', 'Implementations imported:')):
            section = 'imports'
        elif line.startswith(('Clambda', 'Globals defined:', 'CRC of')):
            section = None
        elif section == 'imports' and line.startswith('\t') and line.strip():
            imports[current].add(line.strip().split()[-1])
    owners = {name: defined_in[0] for name, defined_in in definitions.items()}
    dependencies = {
        path: {owners[module] for module in imports.get(path, ()) if module in owners} - {path}
        for path in paths
    }
    try:
        ordered = list(TopologicalSorter(dependencies).static_order())
    except CycleError as error:
        raise RuntimeError(f'Dune native archives have an unresolved link order: {error}') from error
    by_path = dict(zip(paths, libraries))
    return [by_path[path] for path in ordered]


with tempfile.TemporaryDirectory(prefix='journal-platform-wire-') as directory:
    destination = Path(directory)
    # dune ocaml top app only builds byte artifacts; the wire executable links
    # against the production native archives in the active build directory.
    run(ROOT, ['dune', 'build', 'app'])
    includes, libraries = [], []
    lines = run(ROOT, ['dune', 'ocaml', 'top', 'app'], echo=False)
    for line in dict.fromkeys(lines.splitlines()):
        if line.startswith('#directory '):
            path = Path(json.loads(line[len('#directory '):-2]))
            if not path.is_absolute():
                path = ROOT / path
            includes.extend(['-I', str(path)])
            if path.name == 'byte':
                includes.extend(['-I', str(path.with_name('native'))])
        elif line.startswith('#load '):
            path = Path(json.loads(line[len('#load '):-2]))
            if not path.is_absolute():
                path = ROOT / path
            if path.suffix in ('.cma', '.cmxa'):
                libraries.append(path.with_suffix('.cmxa'))
    libraries = archive_order(libraries)
    include_paths = set(includes[1::2])
    for path in libraries:
        parent = str(path.parent)
        if parent not in include_paths:
            includes.extend(['-I', parent])
            include_paths.add(parent)
    source = ROOT / 'apple-tests/platform-wire/journal_platform_wire_test.ml'
    (destination / source.name).write_bytes(source.read_bytes())
    compiler = ['ocamlopt', '-thread', '-w', '-58', *includes]
    # ocamlopt forwards each -I include directory as a quoted C-linker -L
    # search path, keeping archive stub paths with spaces intact.
    run(destination, [*compiler, '-c', source.name])
    run(destination, [*compiler, *map(str, libraries), '-o', 'wire_ocaml',
                      source.stem + '.cmx'])
    run(destination, [str(destination / 'wire_ocaml'), 'emit', 'requests.json'])
    run(destination, ['swiftc', '-swift-version', '6', '-module-cache-path', str(destination / 'module-cache'), '-o', 'wire_swift',
                      str(ROOT / 'swift/JournalPlatformWire.swift'), str(ROOT / 'swift/JournalSafeDiagnostic.swift'),
                      str(ROOT / 'swift/JournalPlatformServices.swift'),
                      str(ROOT / 'swift/JournalStartupConfiguration.swift'),
                      str(ROOT / 'swift/JournalLocalAccountBindingStore.swift'),
                      str(ROOT / 'apple-tests/platform-wire/JournalPlatformWireTests.swift')])
    run(destination, [str(destination / 'wire_swift'), directory])
    run(destination, [str(destination / 'wire_ocaml'), 'verify', 'responses.json'])
