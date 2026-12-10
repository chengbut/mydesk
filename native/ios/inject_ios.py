#!/usr/bin/env python3
"""Inject the mydesk iOS broadcast wiring into the generated ios/ tree.

CI generates ios/ with `flutter create --platforms=ios`, so the Runner
sources are not in the repo. This script, run from the repo root after
generation:

  1. copies BroadcastChannelHandler.swift into ios/Runner/ and adds it
     to the Runner target in project.pbxproj (file reference + Sources)
  2. patches AppDelegate.swift to register the "mydesk/broadcast"
     channel when the implicit Flutter engine initializes
  3. copies BroadcastUploadExtension/ (SampleHandler.swift, Info.plist,
     entitlements) into ios/BroadcastUploadExtension/

It deliberately does NOT create the BroadcastUploadExtension app-extension
target in project.pbxproj: hand-editing a full target (product, embed
phase, build configurations) is too fragile to do blind. Create it once
in Xcode following native/ios/README.md; the files copied in step 3 are
exactly what that target needs.

Idempotent: re-running changes nothing. Fails (exit 1, nothing written)
if any expected file or anchor is missing.
"""

import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = Path(__file__).resolve().parent
IOS_DIR = ROOT / "ios"
RUNNER = IOS_DIR / "Runner"
APP_DELEGATE = RUNNER / "AppDelegate.swift"
PBXPROJ = IOS_DIR / "Runner.xcodeproj" / "project.pbxproj"
EXT_DST = IOS_DIR / "BroadcastUploadExtension"

HANDLER = "BroadcastChannelHandler.swift"
# Fixed 24-hex UUIDs for the two pbxproj entries (collision-checked by
# the "already present" marker below).
BUILD_FILE_ID = "BDC0FFEE0000000000000001"
FILE_REF_ID = "BDC0FFEE0000000000000002"

REGISTER_ANCHOR = "GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)"
REGISTER_LINE = (
    "BroadcastChannelHandler.register("
    "messenger: engineBridge.applicationRegistrar.messenger())"
)


def fail(message):
    print(f"inject_ios.py: error: {message}", file=sys.stderr)
    sys.exit(1)


def read(path, hint):
    if not path.is_file():
        fail(f"missing {path} ({hint})")
    return path.read_text(encoding="utf-8")


def patch_app_delegate(content):
    if "BroadcastChannelHandler.register" in content:
        return content
    lines = content.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if REGISTER_ANCHOR in line:
            indent = line[: len(line) - len(line.lstrip())]
            lines.insert(i + 1, f"{indent}{REGISTER_LINE}\n")
            return "".join(lines)
    fail(f"anchor not found in AppDelegate.swift: {REGISTER_ANCHOR!r}")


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

    # 3. Runner group children: insert after the AppDelegate.swift child
    #    line (group child lines end with "*/,"; the file-reference line
    #    ends with "*/ = {" so this pattern only matches the child).
    match = re.search(r"^([ \t]*)\S+ /\* AppDelegate\.swift \*/,\n", content, re.MULTILINE)
    if not match:
        fail("anchor not found in project.pbxproj: AppDelegate.swift group child")
    content = (
        content[: match.end()]
        + f"{match.group(1)}{FILE_REF_ID} /* {HANDLER} */,\n"
        + content[match.end() :]
    )

    # 4. Runner Sources phase: insert after GeneratedPluginRegistrant.m
    #    (that ", "-suffixed form only appears in the phase file list).
    match = re.search(
        r"^([ \t]*)\S+ /\* GeneratedPluginRegistrant\.m in Sources \*/,\n",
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
    ext_src = SRC_DIR / "BroadcastUploadExtension"
    for name in ("SampleHandler.swift", "Info.plist",
                 "BroadcastUploadExtension.entitlements"):
        if not (ext_src / name).is_file():
            fail(f"missing source file {ext_src / name}")
    if not RUNNER.is_dir():
        fail(f"missing {RUNNER} (run after flutter create --platforms=ios)")

    # Validate and compute every patch before writing anything.
    delegate_content = patch_app_delegate(
        read(APP_DELEGATE, "run after flutter create --platforms=ios")
    )
    pbx_content = patch_pbxproj(read(PBXPROJ, "missing Xcode project"))

    shutil.copyfile(SRC_DIR / HANDLER, RUNNER / HANDLER)
    EXT_DST.mkdir(parents=True, exist_ok=True)
    for item in sorted(ext_src.iterdir()):
        if item.is_file():
            shutil.copyfile(item, EXT_DST / item.name)
    APP_DELEGATE.write_text(delegate_content, encoding="utf-8")
    PBXPROJ.write_text(pbx_content, encoding="utf-8")
    print("inject_ios.py: iOS broadcast channel injected into ios/Runner;")
    print("inject_ios.py: extension sources copied to ios/BroadcastUploadExtension")
    print(
        "inject_ios.py: NOTE: create the BroadcastUploadExtension target "
        "in Xcode once (native/ios/README.md)"
    )


if __name__ == "__main__":
    main()
