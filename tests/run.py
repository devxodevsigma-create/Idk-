#!/usr/bin/env python3
"""Runs the NovaKit specs with the standalone Luau CLI.

The Roblox engine is emulated by tests/harness (virtual time, Instances, Players, remotes,
DataStores). This script turns the Rojo project into a list of instances with their sources,
bundles it with the harness and one spec, and runs each spec in its own `luau` process.

    python3 tests/run.py                 # every spec
    python3 tests/run.py Currency Net    # specs whose file name contains a filter
    python3 tests/run.py -v              # also show captured warn/print output
    python3 tests/run.py --deferred      # engine events use Deferred signal behavior
                                         # (the default for new Roblox places)

The `luau` binary is taken from --luau, the LUAU environment variable, or PATH.
Requires Python 3.8+.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
HARNESS = [TESTS / "harness" / "Roblox.luau", TESTS / "harness" / "Test.luau"]
PROJECT = ROOT / "default.project.json"
BUILD = ROOT / "build" / "tests"

SCRIPT_SUFFIXES = {
    ".server.luau": "Script",
    ".server.lua": "Script",
    ".client.luau": "LocalScript",
    ".client.lua": "LocalScript",
    ".luau": "ModuleScript",
    ".lua": "ModuleScript",
}


def luau_string(text: str) -> str:
    """A Luau string literal holding exactly the UTF-8 bytes of text."""
    out = ['"']
    for byte in text.encode("utf-8"):
        if byte == 0x5C:
            out.append("\\\\")
        elif byte == 0x22:
            out.append('\\"')
        elif byte == 0x0A:
            out.append("\\n")
        elif byte == 0x09:
            out.append("\\t")
        elif 0x20 <= byte < 0x7F:
            out.append(chr(byte))
        else:
            out.append("\\%03d" % byte)
    out.append('"')
    return "".join(out)


def script_kind(file_name: str):
    for suffix, class_name in SCRIPT_SUFFIXES.items():
        if file_name.endswith(suffix):
            return file_name[: -len(suffix)], class_name
    return None, None


def map_directory(directory: pathlib.Path, instance_path: list, entries: list):
    """Rojo's rules for the parts NovaKit uses: init.* makes the directory a script,
    *.luau files are ModuleScripts, *.server/*.client are Scripts/LocalScripts.
    Other files (licenses, .keep) are not instances the tests need."""
    init = None
    for child in sorted(directory.iterdir()):
        name, class_name = script_kind(child.name)
        if child.is_file() and name == "init":
            init = (child, class_name)
    if init:
        entries.append(("/".join(instance_path), init[1], init[0]))
    else:
        entries.append(("/".join(instance_path), "Folder", None))
    for child in sorted(directory.iterdir()):
        if child.is_dir():
            map_directory(child, instance_path + [child.name], entries)
            continue
        name, class_name = script_kind(child.name)
        if class_name and name != "init":
            entries.append(("/".join(instance_path + [name]), class_name, child))


def collect_instances() -> list:
    project = json.loads(PROJECT.read_text(encoding="utf-8"))
    entries = []

    def walk(node: dict, instance_path: list):
        if "$path" in node:
            target = ROOT / node["$path"]
            if target.is_dir():
                map_directory(target, instance_path, entries)
            else:
                name, class_name = script_kind(target.name)
                entries.append(("/".join(instance_path), class_name, target))
        for key, child in node.items():
            if not key.startswith("$") and isinstance(child, dict):
                walk(child, instance_path + [key])

    walk(project["tree"], [])
    # Parents before children.
    entries.sort(key=lambda entry: entry[0].count("/"))
    return entries


def relative(path: pathlib.Path) -> str:
    return path.relative_to(ROOT).as_posix()


def bundle(spec: pathlib.Path, instances: list, verbose: bool, deferred: bool) -> str:
    lines = ["local FILES = {"]
    for instance_path, class_name, path in instances:
        if path is None:
            lines.append("\t{%s, %s}," % (luau_string(instance_path), luau_string(class_name)))
        else:
            lines.append(
                "\t{%s, %s, %s, %s},"
                % (
                    luau_string(instance_path),
                    luau_string(class_name),
                    luau_string(relative(path)),
                    luau_string(path.read_text(encoding="utf-8")),
                )
            )
    lines.append("}")
    lines.append("local HARNESS = {")
    for path in HARNESS:
        lines.append(
            "\t{%s, %s}," % (luau_string(relative(path)), luau_string(path.read_text(encoding="utf-8")))
        )
    lines.append("}")
    lines.append(
        "local SPEC = {%s, %s}" % (luau_string(relative(spec)), luau_string(spec.read_text(encoding="utf-8")))
    )
    lines.append(
        "local H = { verbose = %s, defaultSignalBehavior = %s }"
        % ("true" if verbose else "false", '"Deferred"' if deferred else '"Immediate"')
    )
    lines.append(
        "for _, file in HARNESS do\n"
        "\tlocal chunk = assert(loadstring(file[2], \"=\" .. file[1]))\n"
        "\tchunk(H)\n"
        "end\n"
        "H.boot(FILES)\n"
        "H.runSpec(SPEC[1], SPEC[2])\n"
    )
    return "\n".join(lines)


def find_luau(explicit: str | None) -> str:
    candidate = explicit or os.environ.get("LUAU") or shutil.which("luau")
    if not candidate:
        sys.exit("luau not found: pass --luau PATH or set LUAU (https://github.com/luau-lang/luau/releases)")
    return candidate


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("filters", nargs="*", help="only run specs whose file name contains one of these")
    parser.add_argument("--luau", help="path to the luau binary")
    parser.add_argument("-v", "--verbose", action="store_true", help="show captured output")
    parser.add_argument(
        "--deferred", action="store_true", help="run engine events with Deferred signal behavior"
    )
    args = parser.parse_args()

    luau = find_luau(args.luau)
    instances = collect_instances()
    specs = sorted((TESTS / "specs").glob("*.spec.luau"))
    if args.filters:
        specs = [spec for spec in specs if any(f.lower() in spec.name.lower() for f in args.filters)]
    if not specs:
        print("no specs matched")
        return 1

    BUILD.mkdir(parents=True, exist_ok=True)
    total_passed = total_failed = 0
    for spec in specs:
        name = spec.name[: -len(".spec.luau")]
        bundle_path = BUILD / f"{name}.bundle.luau"
        bundle_path.write_text(bundle(spec, instances, args.verbose, args.deferred), encoding="utf-8")
        print(f"{name}")
        try:
            completed = subprocess.run(
                [luau, str(bundle_path)], capture_output=True, text=True, timeout=300, cwd=str(ROOT)
            )
            output = completed.stdout + completed.stderr
        except subprocess.TimeoutExpired as timeout:
            output = (timeout.stdout or "") + "\n(timed out after 300 real seconds)"
            if isinstance(output, bytes):
                output = output.decode("utf-8", "replace")
        match = re.search(r"^RESULT (\d+) passed, (\d+) failed$", output, re.MULTILINE)
        print(output.rstrip())
        if match:
            total_passed += int(match.group(1))
            total_failed += int(match.group(2))
        else:
            print("  (spec crashed before reporting a result)")
            total_failed += 1

    print(f"\n{total_passed} passed, {total_failed} failed")
    return 0 if total_failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
