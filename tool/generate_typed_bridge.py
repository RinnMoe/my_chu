#!/usr/bin/env python3
"""Regenerate the typed Flutter <-> Kotlin bridge and normalize its output.

Pigeon 30.0.4 emits a few lines with trailing spaces in both the Dart and the
Kotlin output, and it exposes no option to suppress them. This repository rejects
trailing whitespace, so the generator is wrapped here instead of hand-editing a
generated file:

  1. run `dart run pigeon --input pigeon/typed_bridge.dart` from the repo root;
  2. rewrite exactly the two generated outputs with LF endings and no trailing
     spaces or tabs.

Nothing else is touched. The schema stays the single source of truth, running
this twice produces byte-identical files, and `pigeon/typed_bridge.dart` plus the
hand-written adapters next to the outputs are never modified.
"""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SCHEMA = "pigeon/typed_bridge.dart"

# Only the files Pigeon itself writes. Hand-written adapters live in the same
# directories and must never be rewritten by this script.
GENERATED_OUTPUTS = (
    "lib/capabilities/typed/typed_bridge.g.dart",
    "android/app/src/main/kotlin/moe/rinn/mychu/typed/TypedBridge.g.kt",
)


def _resolve_dart() -> list[str]:
    """Return the command prefix that runs the Dart CLI.

    Windows installs the launcher as `dart.bat`, which needs a shell to start, so
    it is invoked through `cmd /c` there.
    """
    candidate = shutil.which("dart.bat") or shutil.which("dart")
    if candidate is None:
        raise SystemExit(
            "dart CLI not found on PATH; add the Flutter SDK bin directory to PATH"
        )
    if os.name == "nt" and candidate.lower().endswith((".bat", ".cmd")):
        return ["cmd", "/c", candidate]
    return [candidate]


def _normalize(path: pathlib.Path) -> int:
    """Write `path` with LF endings and without trailing spaces or tabs."""
    original = path.read_bytes()
    text = original.decode("utf-8").replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    normalized_lines = [line.rstrip(" \t") for line in lines]
    data = "\n".join(normalized_lines).encode("utf-8")
    changed = sum(
        1 for before, after in zip(lines, normalized_lines) if before != after
    )
    if data != original:
        path.write_bytes(data)
    return changed


def main() -> int:
    subprocess.run(
        [*_resolve_dart(), "run", "pigeon", "--input", SCHEMA],
        cwd=REPO_ROOT,
        check=True,
    )
    for relative in GENERATED_OUTPUTS:
        path = REPO_ROOT / relative
        if not path.is_file():
            raise SystemExit(f"expected generated file is missing: {relative}")
        changed = _normalize(path)
        print(f"normalized {relative} ({changed} line(s) had trailing whitespace)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
