#!/usr/bin/env python3
"""Inject the mydesk Windows input plugin into the generated windows/ tree.

CI generates windows/ with `flutter create --platforms=windows`, so the
runner sources are not in the repo. This script, run from the repo root
after generation:

  1. copies input_injector_plugin.h/.cpp into windows/runner/
  2. patches windows/runner/flutter_window.cpp to include the header and
     register the plugin right after RegisterPlugins(...)
  3. patches windows/runner/CMakeLists.txt to compile the .cpp

Idempotent: re-running changes nothing. Fails (exit 1, nothing written)
if any expected file or anchor is missing, so a Flutter template change
breaks CI loudly instead of silently shipping without input injection.
"""

import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = Path(__file__).resolve().parent
RUNNER = ROOT / "windows" / "runner"

PLUGIN_FILES = ["input_injector_plugin.h", "input_injector_plugin.cpp"]

INCLUDE_ANCHOR = '#include "flutter/generated_plugin_registrant.h"'
INCLUDE_LINE = '#include "input_injector_plugin.h"'
REGISTER_ANCHOR = "RegisterPlugins(flutter_controller_->engine());"
REGISTER_LINE = (
    "RegisterInputInjectorPlugin(flutter_controller_->engine()->messenger());"
)
CMAKE_ANCHOR = '"flutter_window.cpp"'
CMAKE_LINE = '"input_injector_plugin.cpp"'


def fail(message):
    print(f"inject.py: error: {message}", file=sys.stderr)
    sys.exit(1)


def read(path):
    if not path.is_file():
        fail(f"missing {path} (run after flutter create --platforms=windows)")
    return path.read_text(encoding="utf-8")


def patched(content, anchor, new_line, already_marker, where):
    """Return content with new_line inserted after the anchor's line.

    Unchanged if already_marker is present; fails if the anchor is gone.
    """
    if already_marker in content:
        return content
    lines = content.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if anchor in line:
            indent = line[: len(line) - len(line.lstrip())]
            lines.insert(i + 1, f"{indent}{new_line}\n")
            return "".join(lines)
    fail(f"anchor not found in {where}: {anchor!r}")


def main():
    for name in PLUGIN_FILES:
        if not (SRC_DIR / name).is_file():
            fail(f"missing source file {SRC_DIR / name}")
    if not RUNNER.is_dir():
        fail(f"missing {RUNNER} (run after flutter create --platforms=windows)")

    flutter_window = RUNNER / "flutter_window.cpp"
    cmake_lists = RUNNER / "CMakeLists.txt"

    # Validate and compute every patch before writing anything.
    window_content = read(flutter_window)
    window_content = patched(
        window_content, INCLUDE_ANCHOR, INCLUDE_LINE, INCLUDE_LINE,
        "flutter_window.cpp",
    )
    window_content = patched(
        window_content, REGISTER_ANCHOR, REGISTER_LINE,
        "RegisterInputInjectorPlugin", "flutter_window.cpp",
    )
    cmake_content = patched(
        read(cmake_lists), CMAKE_ANCHOR, CMAKE_LINE, CMAKE_LINE,
        "CMakeLists.txt",
    )

    for name in PLUGIN_FILES:
        shutil.copyfile(SRC_DIR / name, RUNNER / name)
    flutter_window.write_text(window_content, encoding="utf-8")
    cmake_lists.write_text(cmake_content, encoding="utf-8")
    print("inject.py: Windows input plugin injected into windows/runner")


if __name__ == "__main__":
    main()
