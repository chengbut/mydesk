#!/usr/bin/env python3
"""Inject the mydesk macOS input plugin into the generated macos/ tree.

CI generates macos/ with `flutter create --platforms=macos`, so the
runner sources are not in the repo. This script, run from the repo root
after generation:

  1. copies InputChannelHandler.swift into macos/Runner/ and adds it
     to the Runner target in project.pbxproj (file reference + Sources)
  2. patches macos/Runner/MainFlutterWindow.swift to register the
     "mydesk/input" channel right after RegisterGeneratedPlugins(...)

Idempotent: re-running changes nothing. Fails (exit 1, nothing written)
if any expected file or anchor is missing, so a Flutter template change
breaks CI loudly instead of silently shipping without input injection.

Template assumption (current stable `flutter create` for macOS):
MainFlutterWindow.awakeFromNib creates a FlutterViewController and calls
RegisterGeneratedPlugins(registry: flutterViewController). If a future
Flutter template moves to an implicit-engine AppDelegate (as iOS did),
the MainFlutterWindow anchor disappears and this script fails loudly;
register from AppDelegate instead in that case (see native/macos/README.md).

NOT verified on a real Mac yet: the pbxproj patch mirrors the iOS one
(native/ios/inject_ios.py) but the macOS template's exact pbxproj
layout must be confirmed on the first macOS CI run / local Mac build.
"""

import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = Path(__file__).resolve().parent
MACOS_DIR = ROOT / "macos"
RUNNER = MACOS_DIR / "Runner"
MAIN_WINDOW = RUNNER / "MainFlutterWindow.swift"
PBXPROJ = MACOS_DIR / "Runner.xcodeproj" / "project.pbxproj"

HANDLER = "InputChannelHandler.swift"
# Fixed 24-hex UUIDs for the two pbxproj entries (distinct from the iOS
# script's IDs; collision-checked by the "already present" marker below).
BUILD_FILE_ID = "BDC0FFEE0000000000000011"
FILE_REF_ID = "BDC0FFEE0000000000000012"

REGISTER_ANCHOR = "RegisterGeneratedPlugins(registry: flutterViewController)"
REGISTER_LINE = (
    "InputChannelHandler.register("
    "messenger: flutterViewController.engine.binaryMessenger)"
)


def fail(message):
    print(f"inject_macos.py: error: {message}", file=sys.stderr)
    sys.exit(1)


def read(path, hint):
    if not path.is_file():
        fail(f"missing {path} ({hint})")
    return path.read_text(encoding="utf-8")


def patch_main_window(content):
    if "InputChannelHandler.register" in content:
        return content
    lines = content.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if REGISTER_ANCHOR in line:
            indent = line[: len(line) - len(line.lstrip())]
            lines.insert(i + 1, f"{indent}{REGISTER_LINE}\n")
            return "".join(lines)
    fail(f"anchor not found in MainFlutterWindow.swift: {REGISTER_ANCHOR!r}")


def patch_pbxproj(content):
    if HANDLER in content:
        return content
    if BUILD_FILE_ID in content or FILE_REF_ID in content:
        fail("pbxproj already contains the reserved entry IDs but not the handler")

    # 1. PBXBuildFile entry.
    build_file = (
        f"\t\t{BUILD_FILE_ID} /* {HANDLER} in Sources */ = "
        f"{{isa = PBXBuildFile; fileRef = {FILE_REF_ID} /* {HANDLER} */; }};\n"
    )
    anchor = "/* Begin PBXBuildFile section */\n"
    if anchor not in content:
        fail("anchor not found in project.pbxproj: PBXBuildFile section")
    content = content.replace(anchor, anchor + build_file, 1)

    # 2. PBXFileReference entry.
    file_ref = (
        f"\t\t{FILE_REF_ID} /* {HANDLER} */ = "
        "{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
        f"path = {HANDLER}; sourceTree = \"<group>\"; }};\n"
    )
    anchor = "/* Begin PBXFileReference section */\n"
    if anchor not in content:
        fail("anchor not found in project.pbxproj: PBXFileReference section")
    content = content.replace(anchor, anchor + file_ref, 1)

    # 3. Runner group children: insert after the MainFlutterWindow.swift
    #    child line (group child lines end with "*/,"; the file-reference
    #    line ends with "*/ = {" so this pattern only matches the child).
    match = re.search(
        r"^([ \t]*)\S+ /\* MainFlutterWindow\.swift \*/,\n", content, re.MULTILINE
    )
    if not match:
        fail("anchor not found in project.pbxproj: MainFlutterWindow.swift group child")
    content = (
        content[: match.end()]
        + f"{match.group(1)}{FILE_REF_ID} /* {HANDLER} */,\n"
        + content[match.end() :]
    )

    # 4. Runner Sources phase: insert after MainFlutterWindow.swift
    #    (that ", "-suffixed form only appears in the phase file list).
    match = re.search(
        r"^([ \t]*)\S+ /\* MainFlutterWindow\.swift in Sources \*/,\n",
        content,
        re.MULTILINE,
    )
    if not match:
        fail("anchor not found in project.pbxproj: Sources phase file list")
    content = (
        content[: match.end()]
        + f"{match.group(1)}{BUILD_FILE_ID} /* {HANDLER} in Sources */,\n"
        + content[match.end() :]
    )
    return content


def main():
    if not (SRC_DIR / HANDLER).is_file():
        fail(f"missing source file {SRC_DIR / HANDLER}")
    if not RUNNER.is_dir():
        fail(f"missing {RUNNER} (run after flutter create --platforms=macos)")

    # Validate and compute every patch before writing anything.
    window_content = patch_main_window(
        read(MAIN_WINDOW, "run after flutter create --platforms=macos")
    )
    pbx_content = patch_pbxproj(read(PBXPROJ, "missing Xcode project"))

    shutil.copyfile(SRC_DIR / HANDLER, RUNNER / HANDLER)
    MAIN_WINDOW.write_text(window_content, encoding="utf-8")
    PBXPROJ.write_text(pbx_content, encoding="utf-8")
    print("inject_macos.py: macOS input plugin injected into macos/Runner")
    print(
        "inject_macos.py: NOTE: input injection needs the macOS "
        "Accessibility permission at runtime (native/macos/README.md)"
    )


if __name__ == "__main__":
    main()
