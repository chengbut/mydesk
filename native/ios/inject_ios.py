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
  4. creates the BroadcastUploadExtension app-extension target in
     project.pbxproj (PBXNativeTarget producing
     BroadcastUploadExtension.appex, Sources/Frameworks/Resources
     phases, Debug/Release/Profile configurations), embeds the .appex
     into Runner via an "Embed App Extensions" copy phase (PlugIns),
     and adds the Runner -> extension target dependency, so the built
     IPA contains PlugIns/BroadcastUploadExtension.appex and iOS lists
     mydesk in the screen-broadcast picker
  5. adds an ATS exception + local-network usage string to
     Runner/Info.plist (plaintext ws:// signaling to LAN/Tailscale IPs)

The extension target gets literal version/signing build settings
(parsed from pubspec.yaml, manual signing with no team/identity):
it has no base xcconfig, so $(FLUTTER_BUILD_NAME) /
$(FLUTTER_BUILD_NUMBER) would expand to empty strings there, and
Xcode rejects an embedded app extension whose
CFBundleShortVersionString / CFBundleVersion do not match the host
app's. Automatic signing without a development team likewise fails
the unsigned CI build even with CODE_SIGNING_ALLOWED=NO.

Idempotent: re-running changes nothing (an injection made by an
older version of this script is upgraded in place to the literal
version / manual-signing settings). Every patch is computed and
validated in memory before anything is written; if any expected file
or anchor is missing the script exits 1 and writes nothing.
"""

import plistlib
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
# Fixed 24-hex UUIDs for the pbxproj entries we add (collision-checked
# by the "already present" markers below). 0001/0002 belong to the
# Runner handler; the extension entries continue from 0003.
BUILD_FILE_ID = "BDC0FFEE0000000000000001"
FILE_REF_ID = "BDC0FFEE0000000000000002"

EXT_NAME = "BroadcastUploadExtension"
EXT_BUNDLE_ID = "com.mydesk.mydesk.BroadcastUploadExtension"
EXT_IDS = {
    "sample_handler_build_file": "BDC0FFEE0000000000000003",
    "sample_handler_ref": "BDC0FFEE0000000000000004",
    "info_plist_ref": "BDC0FFEE0000000000000005",
    "entitlements_ref": "BDC0FFEE0000000000000006",
    "appex_ref": "BDC0FFEE0000000000000007",
    "replaykit_ref": "BDC0FFEE0000000000000008",
    "replaykit_build_file": "BDC0FFEE0000000000000009",
    "group": "BDC0FFEE000000000000000A",
    "target": "BDC0FFEE000000000000000B",
    "sources_phase": "BDC0FFEE000000000000000C",
    "frameworks_phase": "BDC0FFEE000000000000000D",
    "resources_phase": "BDC0FFEE000000000000000E",
    "embed_phase": "BDC0FFEE000000000000000F",
    "embed_build_file": "BDC0FFEE0000000000000010",
    "target_dependency": "BDC0FFEE0000000000000011",
    "container_item_proxy": "BDC0FFEE0000000000000012",
    "config_debug": "BDC0FFEE0000000000000013",
    "config_release": "BDC0FFEE0000000000000014",
    "config_profile": "BDC0FFEE0000000000000015",
    "config_list": "BDC0FFEE0000000000000016",
}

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


# ---------------------------------------------------------------------------
# Minimal pbxproj (old-style plist) helpers.
#
# We only ever insert whole objects into a section, or single entries
# into a "( ... )" list / TargetAttributes dict inside an existing
# object located by its 24-hex ID. Delimiter matching honours quoted
# strings and /* ... */ comments so braces inside them cannot throw
# the scan off.
# ---------------------------------------------------------------------------

_OBJECT_RE = re.compile(r"(?m)^\t\t([0-9A-F]{24})(?: /\* .*? \*/)? = \{")


def _match_delim(text, start, open_ch, close_ch):
    """Index of the close_ch matching the open_ch at text[start]."""
    depth = 0
    i = start
    in_str = False
    escaped = False
    while i < len(text):
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end == -1:
                fail("unterminated /* comment in project.pbxproj")
            i = end + 2
            continue
        elif ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    fail(f"unbalanced {open_ch}{close_ch} in project.pbxproj")


def _check_balanced(content):
    for open_ch, close_ch in (("{", "}"), ("(", ")")):
        depth = 0
        i = 0
        in_str = False
        escaped = False
        while i < len(content):
            ch = content[i]
            if in_str:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    in_str = False
                i += 1
                continue
            if ch == '"':
                in_str = True
            elif content.startswith("/*", i):
                end = content.find("*/", i + 2)
                if end == -1:
                    fail("unterminated /* comment in project.pbxproj")
                i = end + 2
                continue
            elif ch == open_ch:
                depth += 1
            elif ch == close_ch:
                depth -= 1
                if depth < 0:
                    fail(f"unbalanced {open_ch}{close_ch} in project.pbxproj")
            i += 1
        if depth != 0:
            fail(f"unbalanced {open_ch}{close_ch} in project.pbxproj")


def _objects(content):
    """Yield (id, start, end, block) for each top-level pbxproj object."""
    for match in _OBJECT_RE.finditer(content):
        brace = match.end() - 1
        close = _match_delim(content, brace, "{", "}")
        end = close + 1
        if content[end : end + 1] == ";":
            end += 1
        yield match.group(1), match.start(), end, content[match.start() : end]


def _find_object(content, obj_id, what):
    for oid, start, end, block in _objects(content):
        if oid == obj_id:
            return start, end, block
    fail(f"anchor not found in project.pbxproj: {what} ({obj_id})")


def _find_object_by_isa(content, isa, name=None):
    """(id, block) of the object with this isa (and name = <name>;)."""
    for oid, _start, _end, block in _objects(content):
        if f"isa = {isa};" not in block:
            continue
        if name is not None and not re.search(
            rf"(?m)^\t\t\tname = {re.escape(name)};$", block
        ):
            continue
        return oid, block
    fail(
        "anchor not found in project.pbxproj: "
        f"{isa}" + (f" named {name}" if name else "")
    )


def _insert_into_section(content, section, text):
    anchor = f"/* Begin {section} section */\n"
    if anchor in content:
        return content.replace(anchor, anchor + text, 1)
    # Older templates have no PBXTargetDependency/PBXContainerItemProxy
    # section (no target dependencies); create the section at the top
    # of the objects dict, where section order does not matter.
    match = re.search(r"(?m)^\tobjects = \{\n", content)
    if not match:
        fail(f"anchor not found in project.pbxproj: {section} section")
    new_section = (
        f"\n/* Begin {section} section */\n{text}"
        f"/* End {section} section */\n"
    )
    return content[: match.end()] + new_section + content[match.end() :]


def _insert_into_object_list(content, obj_id, key, entry_id, entry, what):
    """Append `entry,` to the `key = ( ... );` list of one object."""
    start, _end, block = _find_object(content, obj_id, what)
    if entry_id in block:
        return content
    match = re.search(rf"(?m)^([ \t]*){re.escape(key)} = \(\n", block)
    if match:
        open_idx = match.end() - 2  # the "(" before the newline
        close_idx = _match_delim(block, open_idx, "(", ")")
        line_start = block.rfind("\n", 0, close_idx) + 1
        indent = block[line_start:close_idx]
        if indent.strip():
            fail(f"unexpected {key} list layout in {what}")
        pos = start + line_start
        return content[:pos] + f"{indent}\t{entry},\n" + content[pos:]
    match = re.search(rf"(?m)^([ \t]*){re.escape(key)} = \(\);$", block)
    if match:
        indent = match.group(1)
        replacement = f"{indent}{key} = (\n{indent}\t{entry},\n{indent});"
        pos = start + match.start()
        return content[:pos] + replacement + content[start + match.end() :]
    fail(f"anchor not found in project.pbxproj: {key} list of {what}")


def _insert_target_attributes(content, project_id, ext_target_id):
    start, _end, block = _find_object(content, project_id, "PBXProject")
    match = re.search(r"(?m)^([ \t]*)TargetAttributes = \{\n", block)
    if match:
        open_idx = match.end() - 2
        close_idx = _match_delim(block, open_idx, "{", "}")
        # Only the TargetAttributes dict counts here: the target ID
        # also appears in the project's targets list.
        if ext_target_id in block[open_idx:close_idx]:
            return content
        line_start = block.rfind("\n", 0, close_idx) + 1
        indent = block[line_start:close_idx]
        if indent.strip():
            fail("unexpected TargetAttributes layout in PBXProject")
        entry = (
            f"{indent}\t{ext_target_id} = {{\n"
            f"{indent}\t\tCreatedOnToolsVersion = 15.0;\n"
            f"{indent}\t}};\n"
        )
        pos = start + line_start
        return content[:pos] + entry + content[pos:]
    match = re.search(r"(?m)^([ \t]*)attributes = \{\n", block)
    if not match:
        fail("anchor not found in project.pbxproj: PBXProject attributes")
    indent = match.group(1)
    entry = (
        f"{indent}\tTargetAttributes = {{\n"
        f"{indent}\t\t{ext_target_id} = {{\n"
        f"{indent}\t\t\tCreatedOnToolsVersion = 15.0;\n"
        f"{indent}\t\t}};\n"
        f"{indent}\t}};\n"
    )
    pos = start + match.end()
    return content[:pos] + entry + content[pos:]


def _object_ref(block, key, what):
    match = re.search(rf"(?m)^\t\t\t{re.escape(key)} = ([0-9A-F]{{24}})\b", block)
    if not match:
        fail(f"anchor not found in project.pbxproj: {what}")
    return match.group(1)


def _runner_build_setting(content, runner_block, project_block, key):
    """First `key = value;` in Runner's configs, else project's, else any."""
    for owner_block in (runner_block, project_block):
        list_id = _object_ref(
            owner_block, "buildConfigurationList", "buildConfigurationList"
        )
        _s, _e, list_block = _find_object(
            content, list_id, "XCConfigurationList"
        )
        for config_id in re.findall(r"\b([0-9A-F]{24})\b", list_block):
            if config_id == list_id:
                continue
            for oid, _s2, _e2, block in _objects(content):
                if oid != config_id:
                    continue
                match = re.search(
                    rf"(?m)^\t\t\t\t{re.escape(key)} = ([^;]+);$", block
                )
                if match:
                    return match.group(1).strip().strip('"')
    match = re.search(rf"(?m)^\s*{re.escape(key)} = ([^;]+);$", content)
    return match.group(1).strip().strip('"') if match else None


# ---------------------------------------------------------------------------
# Runner handler (BroadcastChannelHandler.swift)
# ---------------------------------------------------------------------------


def patch_pbxproj_handler(content):
    if HANDLER in content:
        return content
    if BUILD_FILE_ID in content or FILE_REF_ID in content:
        fail("pbxproj already contains the reserved entry IDs but not the handler")

    # 1. PBXBuildFile entry.
    build_file = (
        f"\t\t{BUILD_FILE_ID} /* {HANDLER} in Sources */ = "
        f"{{isa = PBXBuildFile; fileRef = {FILE_REF_ID} /* {HANDLER} */; }};\n"
    )
    content = _insert_into_section(content, "PBXBuildFile", build_file)

    # 2. PBXFileReference entry.
    file_ref = (
        f"\t\t{FILE_REF_ID} /* {HANDLER} */ = "
        "{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
        f"path = {HANDLER}; sourceTree = \"<group>\"; }};\n"
    )
    content = _insert_into_section(content, "PBXFileReference", file_ref)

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


# ---------------------------------------------------------------------------
# BroadcastUploadExtension app-extension target
# ---------------------------------------------------------------------------


def parse_pubspec_version(path=None):
    """(version, build_number) literals from pubspec.yaml.

    `version: 0.2.2+8` -> ("0.2.2", "8"). The extension target has
    no base xcconfig, so it cannot see the FLUTTER_BUILD_NAME /
    FLUTTER_BUILD_NUMBER that flutter writes into
    ios/Flutter/Generated.xcconfig for Runner; referencing them
    there expands to "" and Xcode then fails the build because an
    embedded extension's CFBundleShortVersionString /
    CFBundleVersion must match the host app's. Literal values parsed
    here keep the two in lockstep. Anything missing or not a plain
    dotted-numeric version falls back to ("1.0", "1") rather than
    emitting a value Xcode would reject.
    """
    pubspec = Path(path) if path is not None else ROOT / "pubspec.yaml"
    try:
        text = pubspec.read_text(encoding="utf-8")
    except OSError:
        return "1.0", "1"
    match = re.search(
        r"(?m)^version:[ \t]*[\"']?([^\"'\s#]+)[\"']?[ \t]*(?:#.*)?$", text
    )
    if not match:
        return "1.0", "1"
    version, plus, build = match.group(1).partition("+")
    # CFBundleShortVersionString: 1-3 dot-separated integers.
    if not re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", version):
        return "1.0", "1"
    if not plus or not re.fullmatch(r"[0-9]+(\.[0-9]+)*", build):
        build = "1"
    return version, build


def _ext_config(
    config_id, name, deployment_target, swift_version, version, build_number
):
    settings = [
        ("APPLICATION_EXTENSION_API_ONLY", "YES"),
        ("CLANG_ENABLE_MODULES", "YES"),
        # Keep the entitlements file wired up: a signed build (and
        # SideStore's re-signing, which reads the App Group claim)
        # needs it to grant group.com.mydesk.mydesk. With manual
        # signing + no identity/team + CODE_SIGNING_ALLOWED=NO below
        # it does not make the unsigned CI build demand a
        # provisioning profile, unlike Automatic signing, which
        # errors with "requires a development team" even when
        # signing is disabled on the xcodebuild command line.
        (
            "CODE_SIGN_ENTITLEMENTS",
            f"{EXT_NAME}/{EXT_NAME}.entitlements",
        ),
        ("CODE_SIGN_IDENTITY", '""'),
        ("CODE_SIGNING_ALLOWED", "NO"),
        ("CODE_SIGNING_REQUIRED", "NO"),
        ("CODE_SIGN_STYLE", "Manual"),
        ("CURRENT_PROJECT_VERSION", build_number),
        ("DEVELOPMENT_TEAM", '""'),
        # The extension Info.plist references $(FLUTTER_BUILD_NAME) /
        # $(FLUTTER_BUILD_NUMBER); define them as literals here (the
        # target has no base xcconfig to inherit them from) so the
        # processed Info.plist carries the host app's version.
        ("FLUTTER_BUILD_NAME", version),
        ("FLUTTER_BUILD_NUMBER", build_number),
        ("GENERATE_INFOPLIST_FILE", "NO"),
        ("INFOPLIST_FILE", f"{EXT_NAME}/Info.plist"),
        ("IPHONEOS_DEPLOYMENT_TARGET", deployment_target),
        (
            "LD_RUNPATH_SEARCH_PATHS",
            '(\n\t\t\t\t\t"$(inherited)",\n'
            '\t\t\t\t\t"@executable_path/Frameworks",\n'
            '\t\t\t\t\t"@executable_path/../../Frameworks",\n\t\t\t\t)',
        ),
        ("MARKETING_VERSION", version),
        ("PRODUCT_BUNDLE_IDENTIFIER", EXT_BUNDLE_ID),
        # Explicit so the Info.plist principal class
        # $(PRODUCT_MODULE_NAME).SampleHandler cannot drift if
        # PRODUCT_NAME ever changes.
        ("PRODUCT_MODULE_NAME", EXT_NAME),
        ("PRODUCT_NAME", '"$(TARGET_NAME)"'),
        ("SKIP_INSTALL", "YES"),
    ]
    if name == "Debug":
        settings += [
            ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "DEBUG"),
            ("SWIFT_OPTIMIZATION_LEVEL", '"-Onone"'),
        ]
    else:
        settings.append(("SWIFT_COMPILATION_MODE", "wholemodule"))
    settings += [
        ("SWIFT_VERSION", swift_version),
        ("TARGETED_DEVICE_FAMILY", '"1,2"'),
    ]
    body = "".join(f"\t\t\t\t{key} = {value};\n" for key, value in settings)
    return (
        f"\t\t{config_id} /* {name} */ = {{\n"
        "\t\t\tisa = XCBuildConfiguration;\n"
        "\t\t\tbuildSettings = {\n"
        f"{body}"
        "\t\t\t};\n"
        f"\t\t\tname = {name};\n"
        "\t\t};\n"
    )


def _verify_extension(content, version=None, build_number=None):
    ids = EXT_IDS
    markers = [
        f"{ids['target']} /* {EXT_NAME} */",
        'productType = "com.apple.product-type.app-extension";',
        f"productReference = {ids['appex_ref']} /* {EXT_NAME}.appex */;",
        f"{ids['embed_phase']} /* Embed App Extensions */",
        "dstSubfolderSpec = 13;",
        f"target = {ids['target']} /* {EXT_NAME} */;",
        f"PRODUCT_BUNDLE_IDENTIFIER = {EXT_BUNDLE_ID};",
        f"INFOPLIST_FILE = {EXT_NAME}/Info.plist;",
    ]
    if version is not None:
        # Strict form, checked after a fresh injection or an
        # in-place upgrade of an older one: literal version matching
        # pubspec.yaml and unsigned-safe manual signing, in all
        # three configurations, with no $(FLUTTER_*) reference left
        # to expand to "" (the extension has no base xcconfig).
        markers += [
            "CODE_SIGN_STYLE = Manual;",
            'CODE_SIGN_IDENTITY = "";',
            'DEVELOPMENT_TEAM = "";',
            f"MARKETING_VERSION = {version};",
            f"CURRENT_PROJECT_VERSION = {build_number};",
            f"FLUTTER_BUILD_NAME = {version};",
            f"FLUTTER_BUILD_NUMBER = {build_number};",
        ]
        for key in ("config_debug", "config_release", "config_profile"):
            _s, _e, block = _find_object(
                content, EXT_IDS[key], "extension XCBuildConfiguration"
            )
            for marker in markers[8:]:
                if marker not in block:
                    fail(
                        "project.pbxproj extension configurations are "
                        f"missing {marker!r} in some configuration; "
                        "refusing to guess at a partial injection "
                        "(regenerate ios/ with flutter create)"
                    )
            # Scoped to the extension blocks: Runner legitimately
            # references $(FLUTTER_BUILD_*) via its base xcconfig.
            if "$(FLUTTER_BUILD_NAME)" in block or (
                "$(FLUTTER_BUILD_NUMBER)" in block
            ):
                fail(
                    "project.pbxproj still references "
                    "$(FLUTTER_BUILD_*) for the extension, which has "
                    "no base xcconfig and would expand it to an "
                    "empty version"
                )
    for marker in markers[:8]:
        if marker not in content:
            fail(
                "project.pbxproj contains the extension IDs but is "
                f"missing {marker!r}; refusing to guess at a partial "
                "injection (regenerate ios/ with flutter create)"
            )


def _upgrade_ext_configs(content, version, build_number):
    """Bring an older injection's configurations up to date in place.

    Older runs wrote $(FLUTTER_BUILD_*) version references and
    Automatic signing (possibly with a copied DEVELOPMENT_TEAM),
    which fail the unsigned xcodebuild. Rewrite just the three
    extension XCBuildConfiguration objects; everything else,
    including Runner's own settings, is left untouched. A no-op on
    a current injection, so re-running stays idempotent and a
    pubspec version bump propagates.
    """
    wanted = [
        ("CODE_SIGN_IDENTITY", '""'),
        ("CODE_SIGNING_ALLOWED", "NO"),
        ("CODE_SIGNING_REQUIRED", "NO"),
        ("CODE_SIGN_STYLE", "Manual"),
        ("CURRENT_PROJECT_VERSION", build_number),
        ("DEVELOPMENT_TEAM", '""'),
        ("FLUTTER_BUILD_NAME", version),
        ("FLUTTER_BUILD_NUMBER", build_number),
        ("MARKETING_VERSION", version),
        ("PRODUCT_MODULE_NAME", EXT_NAME),
    ]
    for key in ("config_debug", "config_release", "config_profile"):
        config_id = EXT_IDS[key]
        start, end, block = _find_object(
            content, config_id, "extension XCBuildConfiguration"
        )
        for setting, value in wanted:
            pattern = re.compile(
                rf"(?m)^(\t\t\t\t{re.escape(setting)}) = [^;\n]*;$"
            )
            if pattern.search(block):
                block = pattern.sub(rf"\g<1> = {value};", block, count=1)
            else:
                close = "\n\t\t\t};\n"
                if close not in block:
                    fail(
                        "unexpected extension XCBuildConfiguration "
                        "layout in project.pbxproj"
                    )
                block = block.replace(
                    close, f"\n\t\t\t\t{setting} = {value};{close}", 1
                )
        content = content[:start] + block + content[end:]
    return content


def _place_embed_phase(content, runner_id):
    """Put Embed App Extensions right after Runner's Resources phase.

    It must not sit at the end of Runner's buildPhases: Flutter's
    template ends with the "Embed Frameworks" copy phase and the
    "Thin Binary" run-script phase, whose declared inputs/outputs
    cover the whole .app bundle (PlugIns included). An embed copy
    phase after them makes Xcode report "Cycle inside Runner":
    PlugIns/<ext>.appex -> Thin Binary script -> embed copy ->
    PlugIns/<ext>.appex. Xcode's own template likewise places
    Embed App Extensions before Embed Frameworks / script phases.
    Only the standard PBXCopyFilesBuildPhase is used; there is no
    custom script phase.
    """
    embed_id = EXT_IDS["embed_phase"]
    entry = f"{embed_id} /* Embed App Extensions */"
    start, _end, block = _find_object(content, runner_id, "Runner target")
    match = re.search(r"(?m)^([ \t]*)buildPhases = \(\n", block)
    if not match:
        fail("anchor not found in project.pbxproj: Runner buildPhases")
    open_idx = match.end() - 2
    close_idx = _match_delim(block, open_idx, "(", ")")
    lines = block[open_idx:close_idx].splitlines(keepends=True)
    # Drop any existing embed entry; it is re-inserted below.
    lines = [line for line in lines if embed_id not in line]
    indent = match.group(1) + "\t"
    insert_at = None
    for i, line in enumerate(lines):
        if "/* Resources */" in line:
            insert_at = i + 1
            break
    if insert_at is None:
        # Fall back to before the first copy/script phase, else end.
        for i, line in enumerate(lines):
            if "/* Embed Frameworks */" in line or "ShellScript" in line:
                insert_at = i
                break
    if insert_at is None:
        insert_at = len(lines)
    lines.insert(insert_at, f"{indent}{entry},\n")
    new_block = block[:open_idx] + "".join(lines) + block[close_idx:]
    return content[:start] + new_block + content[start + len(block):]


def patch_pbxproj_extension(content):
    ids = EXT_IDS
    version, build_number = parse_pubspec_version()
    present = [key for key, oid in ids.items() if oid in content]
    if len(present) == len(ids):
        _verify_extension(content)
        content = _upgrade_ext_configs(content, version, build_number)
        runner_id, _runner_block = _find_object_by_isa(
            content, "PBXNativeTarget", name="Runner"
        )
        content = _place_embed_phase(content, runner_id)
        _verify_extension(content, version, build_number)
        _check_balanced(content)
        return content
    if present:
        fail(
            "project.pbxproj contains a partial BroadcastUploadExtension "
            f"injection ({', '.join(sorted(present))}); refusing to "
            "duplicate it (regenerate ios/ with flutter create)"
        )
    if EXT_NAME in content:
        fail(
            "project.pbxproj already mentions BroadcastUploadExtension "
            "but not with the inject_ios.py IDs (manually created "
            "target?); refusing to add a second one"
        )

    project_id, project_block = _find_object_by_isa(content, "PBXProject")
    runner_id, runner_block = _find_object_by_isa(
        content, "PBXNativeTarget", name="Runner"
    )
    main_group_id = _object_ref(project_block, "mainGroup", "mainGroup")
    products_group_id = _object_ref(
        project_block, "productRefGroup", "productRefGroup (Products group)"
    )
    # Fail early (before building anything) if these anchors are absent.
    _find_object(content, main_group_id, "main group")
    _find_object(content, products_group_id, "Products group")

    # Copy the host app's deployment target: Xcode rejects an
    # embedded extension whose target is higher than its host's.
    # The fallback is deliberately low (12.0, the first release
    # with broadcast upload extensions; SampleHandler uses no
    # newer API) so an unparseable host value can never leave the
    # extension above the host.
    deployment_target = _runner_build_setting(
        content, runner_block, project_block, "IPHONEOS_DEPLOYMENT_TARGET"
    )
    if not deployment_target or not re.fullmatch(
        r"[0-9]+(\.[0-9]+)?", deployment_target
    ):
        deployment_target = "12.0"
    swift_version = _runner_build_setting(
        content, runner_block, project_block, "SWIFT_VERSION"
    )
    if not swift_version or not re.fullmatch(r"[0-9]+(\.[0-9]+)?", swift_version):
        swift_version = "5.0"
    # DEVELOPMENT_TEAM is deliberately not copied from Runner: the
    # extension configurations pin manual signing with an empty
    # team/identity so the unsigned CI build cannot trip over
    # automatic-signing team checks (see _ext_config).

    # -- PBXBuildFile: SampleHandler in Sources, ReplayKit in
    #    Frameworks, appex in Embed App Extensions.
    content = _insert_into_section(
        content,
        "PBXBuildFile",
        f"\t\t{ids['sample_handler_build_file']} /* SampleHandler.swift in Sources */ = "
        f"{{isa = PBXBuildFile; fileRef = {ids['sample_handler_ref']} "
        "/* SampleHandler.swift */; };\n"
        f"\t\t{ids['replaykit_build_file']} /* ReplayKit.framework in Frameworks */ = "
        f"{{isa = PBXBuildFile; fileRef = {ids['replaykit_ref']} "
        "/* ReplayKit.framework */; };\n"
        f"\t\t{ids['embed_build_file']} /* {EXT_NAME}.appex in Embed App Extensions */ = "
        f"{{isa = PBXBuildFile; fileRef = {ids['appex_ref']} "
        f"/* {EXT_NAME}.appex */; settings = "
        "{ATTRIBUTES = (RemoveHeadersOnCopy, ); }; };\n",
    )

    # -- PBXContainerItemProxy + PBXTargetDependency (Runner -> ext).
    content = _insert_into_section(
        content,
        "PBXContainerItemProxy",
        f"\t\t{ids['container_item_proxy']} /* PBXContainerItemProxy */ = {{\n"
        "\t\t\tisa = PBXContainerItemProxy;\n"
        f"\t\t\tcontainerPortal = {project_id} /* Project object */;\n"
        "\t\t\tproxyType = 1;\n"
        f"\t\t\tremoteGlobalIDString = {ids['target']};\n"
        f"\t\t\tremoteInfo = {EXT_NAME};\n"
        "\t\t};\n",
    )
    content = _insert_into_section(
        content,
        "PBXTargetDependency",
        f"\t\t{ids['target_dependency']} /* PBXTargetDependency */ = {{\n"
        "\t\t\tisa = PBXTargetDependency;\n"
        f"\t\t\ttarget = {ids['target']} /* {EXT_NAME} */;\n"
        f"\t\t\ttargetProxy = {ids['container_item_proxy']} "
        "/* PBXContainerItemProxy */;\n"
        "\t\t};\n",
    )

    # -- PBXCopyFilesBuildPhase: Embed App Extensions into PlugIns
    #    (dstSubfolderSpec 13).
    content = _insert_into_section(
        content,
        "PBXCopyFilesBuildPhase",
        f"\t\t{ids['embed_phase']} /* Embed App Extensions */ = {{\n"
        "\t\t\tisa = PBXCopyFilesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        '\t\t\tdstPath = "";\n'
        "\t\t\tdstSubfolderSpec = 13;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{ids['embed_build_file']} "
        f"/* {EXT_NAME}.appex in Embed App Extensions */,\n"
        "\t\t\t);\n"
        '\t\t\tname = "Embed App Extensions";\n'
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n",
    )

    # -- PBXFileReference: extension sources + product + ReplayKit.
    content = _insert_into_section(
        content,
        "PBXFileReference",
        f"\t\t{ids['sample_handler_ref']} /* SampleHandler.swift */ = "
        "{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
        'path = SampleHandler.swift; sourceTree = "<group>"; };\n'
        f"\t\t{ids['info_plist_ref']} /* Info.plist */ = "
        "{isa = PBXFileReference; lastKnownFileType = text.plist.xml; "
        'path = Info.plist; sourceTree = "<group>"; };\n'
        f"\t\t{ids['entitlements_ref']} /* {EXT_NAME}.entitlements */ = "
        "{isa = PBXFileReference; "
        "lastKnownFileType = text.plist.entitlements; "
        f"path = {EXT_NAME}.entitlements; sourceTree = \"<group>\"; }};\n"
        f"\t\t{ids['appex_ref']} /* {EXT_NAME}.appex */ = "
        '{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; '
        f"includeInIndex = 0; path = {EXT_NAME}.appex; "
        "sourceTree = BUILT_PRODUCTS_DIR; };\n"
        f"\t\t{ids['replaykit_ref']} /* ReplayKit.framework */ = "
        "{isa = PBXFileReference; lastKnownFileType = wrapper.framework; "
        "name = ReplayKit.framework; "
        "path = System/Library/Frameworks/ReplayKit.framework; "
        "sourceTree = SDKROOT; };\n",
    )

    # -- Build phases of the extension target.
    content = _insert_into_section(
        content,
        "PBXSourcesBuildPhase",
        f"\t\t{ids['sources_phase']} /* Sources */ = {{\n"
        "\t\t\tisa = PBXSourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{ids['sample_handler_build_file']} "
        "/* SampleHandler.swift in Sources */,\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n",
    )
    content = _insert_into_section(
        content,
        "PBXFrameworksBuildPhase",
        f"\t\t{ids['frameworks_phase']} /* Frameworks */ = {{\n"
        "\t\t\tisa = PBXFrameworksBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        f"\t\t\t\t{ids['replaykit_build_file']} "
        "/* ReplayKit.framework in Frameworks */,\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n",
    )
    content = _insert_into_section(
        content,
        "PBXResourcesBuildPhase",
        f"\t\t{ids['resources_phase']} /* Resources */ = {{\n"
        "\t\t\tisa = PBXResourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n",
    )

    # -- PBXGroup for the extension folder.
    content = _insert_into_section(
        content,
        "PBXGroup",
        f"\t\t{ids['group']} /* {EXT_NAME} */ = {{\n"
        "\t\t\tisa = PBXGroup;\n"
        "\t\t\tchildren = (\n"
        f"\t\t\t\t{ids['sample_handler_ref']} /* SampleHandler.swift */,\n"
        f"\t\t\t\t{ids['info_plist_ref']} /* Info.plist */,\n"
        f"\t\t\t\t{ids['entitlements_ref']} /* {EXT_NAME}.entitlements */,\n"
        "\t\t\t);\n"
        f"\t\t\tpath = {EXT_NAME};\n"
        '\t\t\tsourceTree = "<group>";\n'
        "\t\t};\n",
    )

    # -- The app-extension target itself.
    content = _insert_into_section(
        content,
        "PBXNativeTarget",
        f"\t\t{ids['target']} /* {EXT_NAME} */ = {{\n"
        "\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {ids['config_list']} "
        f'/* Build configuration list for PBXNativeTarget "{EXT_NAME}" */;\n'
        "\t\t\tbuildPhases = (\n"
        f"\t\t\t\t{ids['sources_phase']} /* Sources */,\n"
        f"\t\t\t\t{ids['frameworks_phase']} /* Frameworks */,\n"
        f"\t\t\t\t{ids['resources_phase']} /* Resources */,\n"
        "\t\t\t);\n"
        "\t\t\tbuildRules = (\n"
        "\t\t\t);\n"
        "\t\t\tdependencies = (\n"
        "\t\t\t);\n"
        f"\t\t\tname = {EXT_NAME};\n"
        f"\t\t\tproductName = {EXT_NAME};\n"
        f"\t\t\tproductReference = {ids['appex_ref']} /* {EXT_NAME}.appex */;\n"
        '\t\t\tproductType = "com.apple.product-type.app-extension";\n'
        "\t\t};\n",
    )

    # -- Debug/Release/Profile configurations + configuration list.
    content = _insert_into_section(
        content,
        "XCBuildConfiguration",
        _ext_config(
            ids["config_debug"],
            "Debug",
            deployment_target,
            swift_version,
            version,
            build_number,
        )
        + _ext_config(
            ids["config_release"],
            "Release",
            deployment_target,
            swift_version,
            version,
            build_number,
        )
        + _ext_config(
            ids["config_profile"],
            "Profile",
            deployment_target,
            swift_version,
            version,
            build_number,
        ),
    )
    content = _insert_into_section(
        content,
        "XCConfigurationList",
        f"\t\t{ids['config_list']} "
        f'/* Build configuration list for PBXNativeTarget "{EXT_NAME}" */ = {{\n'
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{ids['config_debug']} /* Debug */,\n"
        f"\t\t\t\t{ids['config_release']} /* Release */,\n"
        f"\t\t\t\t{ids['config_profile']} /* Profile */,\n"
        "\t\t\t);\n"
        "\t\t\tdefaultConfigurationIsVisible = 0;\n"
        "\t\t\tdefaultConfigurationName = Release;\n"
        "\t\t};\n",
    )

    # -- Wire into the existing objects: main group + Products group
    #    children, Runner build phases + dependencies, project
    #    targets + TargetAttributes.
    content = _insert_into_object_list(
        content,
        main_group_id,
        "children",
        ids["group"],
        f"{ids['group']} /* {EXT_NAME} */",
        "main group",
    )
    content = _insert_into_object_list(
        content,
        products_group_id,
        "children",
        ids["appex_ref"],
        f"{ids['appex_ref']} /* {EXT_NAME}.appex */",
        "Products group",
    )
    content = _place_embed_phase(content, runner_id)
    content = _insert_into_object_list(
        content,
        runner_id,
        "dependencies",
        ids["target_dependency"],
        f"{ids['target_dependency']} /* PBXTargetDependency */",
        "Runner target",
    )
    content = _insert_into_object_list(
        content,
        project_id,
        "targets",
        ids["target"],
        f"{ids['target']} /* {EXT_NAME} */",
        "PBXProject",
    )
    content = _insert_target_attributes(content, project_id, ids["target"])

    _verify_extension(content, version, build_number)
    _check_balanced(content)
    return content


def patch_pbxproj(content):
    content = patch_pbxproj_handler(content)
    content = patch_pbxproj_extension(content)
    _check_balanced(content)
    return content


def patch_info_plist(raw):
    """Allow plaintext ws:// signaling (Tailscale/LAN IPs) on iOS.

    Without an ATS exception iOS blocks cleartext WebSocket to IP
    addresses, so the app sits in "signaling reconnecting" forever
    and never registers. Also declare local-network usage so LAN
    signaling addresses are reachable. Returns the new plist bytes;
    nothing is written here.
    """
    try:
        plist = plistlib.loads(raw)
    except Exception as exc:
        fail(f"cannot parse Runner/Info.plist: {exc}")
    if not isinstance(plist, dict):
        fail("Runner/Info.plist is not a dictionary plist")
    ats = plist.setdefault("NSAppTransportSecurity", {})
    if not isinstance(ats, dict):
        fail("Runner/Info.plist NSAppTransportSecurity is not a dictionary")
    ats["NSAllowsArbitraryLoads"] = True
    plist.setdefault(
        "NSLocalNetworkUsageDescription",
        "mydesk connects to your signaling server on the local network / Tailscale.",
    )
    return plistlib.dumps(plist)


def main():
    if not (SRC_DIR / HANDLER).is_file():
        fail(f"missing source file {SRC_DIR / HANDLER}")
    ext_src = SRC_DIR / EXT_NAME
    for name in ("SampleHandler.swift", "Info.plist",
                 "BroadcastUploadExtension.entitlements"):
        if not (ext_src / name).is_file():
            fail(f"missing source file {ext_src / name}")
    if not RUNNER.is_dir():
        fail(f"missing {RUNNER} (run after flutter create --platforms=ios)")
    info_plist = RUNNER / "Info.plist"
    if not info_plist.is_file():
        fail(f"missing {info_plist} (run after flutter create --platforms=ios)")

    # Validate and compute every patch before writing anything, so a
    # missing anchor leaves the generated ios/ tree untouched.
    delegate_content = patch_app_delegate(
        read(APP_DELEGATE, "run after flutter create --platforms=ios")
    )
    pbx_content = patch_pbxproj(read(PBXPROJ, "missing Xcode project"))
    info_plist_bytes = patch_info_plist(info_plist.read_bytes())

    shutil.copyfile(SRC_DIR / HANDLER, RUNNER / HANDLER)
    EXT_DST.mkdir(parents=True, exist_ok=True)
    for item in sorted(ext_src.iterdir()):
        if item.is_file():
            shutil.copyfile(item, EXT_DST / item.name)
    info_plist.write_bytes(info_plist_bytes)
    APP_DELEGATE.write_text(delegate_content, encoding="utf-8")
    PBXPROJ.write_text(pbx_content, encoding="utf-8")
    print("inject_ios.py: iOS broadcast channel injected into ios/Runner;")
    print("inject_ios.py: extension sources copied to ios/BroadcastUploadExtension;")
    print(
        "inject_ios.py: BroadcastUploadExtension app-extension target "
        "created and embedded into Runner (PlugIns)"
    )


if __name__ == "__main__":
    main()
