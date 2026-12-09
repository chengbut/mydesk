#!/usr/bin/env python3
"""Inject Android TV (Leanback) support into the generated android/ tree.

CI generates android/ with `flutter create --platforms=android`, so the
manifest is not in the repo. This script, run from the repo root after
generation (android-tv job only; the plain android job is untouched):

  1. adds <uses-feature> leanback (required=false) and touchscreen
     (required=false) so the APK installs on TVs and phones alike
  2. adds android:banner="@drawable/banner" to <application>
  3. adds the LEANBACK_LAUNCHER category next to LAUNCHER so the app
     shows up on the Android TV home screen
  4. installs banner.png (320x180, next to this script) into
     android/app/src/main/res/drawable-xhdpi/banner.png; if the preset
     file is missing it is generated with the stdlib only

Idempotent: re-running changes nothing. Fails (exit 1, nothing written)
if any expected file or anchor is missing, so a Flutter template change
breaks CI loudly instead of silently shipping a non-TV APK.
"""

import re
import shutil
import struct
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = Path(__file__).resolve().parent
MANIFEST = ROOT / "android" / "app" / "src" / "main" / "AndroidManifest.xml"
BANNER_SRC = SRC_DIR / "banner.png"
BANNER_DST = (
    ROOT / "android" / "app" / "src" / "main" / "res"
    / "drawable-xhdpi" / "banner.png"
)

LEANBACK_FEATURE = (
    '<uses-feature android:name="android.software.leanback" '
    'android:required="false" />'
)
TOUCHSCREEN_FEATURE = (
    '<uses-feature android:name="android.hardware.touchscreen" '
    'android:required="false" />'
)
LEANBACK_CATEGORY = (
    '<category android:name="android.intent.category.LEANBACK_LAUNCHER" />'
)
BANNER_ATTR = 'android:banner="@drawable/banner"'


def fail(message):
    print(f"inject_tv.py: error: {message}", file=sys.stderr)
    sys.exit(1)


def _png_chunk(tag, data):
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def generate_banner_png(path):
    """Write a 320x180 banner PNG using only the stdlib.

    Deep-blue to teal diagonal gradient (matching the app theme) with a
    simple monitor glyph in the centre. Used as a fallback when the
    preset banner.png next to this script is missing, and to produce
    that preset in the first place.
    """
    width, height = 320, 180
    rows = []
    for y in range(height):
        row = bytearray(b"\x00")  # filter type: none
        for x in range(width):
            t = (x / width + y / height) / 2
            r = int(0x06 + (0x0E - 0x06) * t)
            g = int(0x12 + (0x75 - 0x12) * t)
            b = int(0x1F + (0x8A - 0x1F) * t)
            # Monitor: outer frame, inner screen, stand.
            in_frame = 100 <= x < 220 and 45 <= y < 125
            in_screen = 108 <= x < 212 and 53 <= y < 117
            in_stand = (154 <= x < 166 and 125 <= y < 140) or (
                130 <= x < 190 and 140 <= y < 146
            )
            if in_screen:
                s = (x - 108) / 104
                r, g, b = int(0x25 + 0x19 * s), int(0x63 + 0x71 * s), int(
                    0xEB - 0x50 * s
                )
            elif in_frame or in_stand:
                r, g, b = 0x2D, 0xD4, 0xBF
            row += bytes((r, g, b))
        rows.append(bytes(row))
    png = (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + _png_chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
        + _png_chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def patch_manifest(content):
    """Return the patched manifest text; fail on any missing anchor."""
    # 1. uses-feature lines, right before <application.
    for feature, name in (
        (LEANBACK_FEATURE, "android.software.leanback"),
        (TOUCHSCREEN_FEATURE, "android.hardware.touchscreen"),
    ):
        if name in content:
            continue
        match = re.search(r"^([ \t]*)<application\b", content, re.MULTILINE)
        if not match:
            fail("anchor not found in AndroidManifest.xml: <application")
        indent = match.group(1)
        content = (
            content[: match.start()]
            + f"{indent}{feature}\n"
            + content[match.start() :]
        )

    # 2. android:banner on the <application ...> opening tag.
    if "android:banner" not in content:
        match = re.search(r"<application\b[^>]*>", content, re.DOTALL)
        if not match:
            fail("anchor not found in AndroidManifest.xml: <application ...>")
        tag = match.group(0)
        if tag.endswith("/>"):
            fail("<application> is self-closing; cannot add banner")
        new_tag = tag[:-1].rstrip() + f"\n        {BANNER_ATTR}>"
        content = content[: match.start()] + new_tag + content[match.end() :]

    # 3. LEANBACK_LAUNCHER category right after the LAUNCHER category.
    if "LEANBACK_LAUNCHER" not in content:
        match = re.search(
            r"^([ \t]*)<category\s+android:name="
            r'"android\.intent\.category\.LAUNCHER"\s*/>[ \t]*$',
            content,
            re.MULTILINE,
        )
        if not match:
            fail(
                "anchor not found in AndroidManifest.xml: "
                "LAUNCHER category"
            )
        indent = match.group(1)
        content = (
            content[: match.end()]
            + f"\n{indent}{LEANBACK_CATEGORY}"
            + content[match.end() :]
        )

    return content


def main():
    if not MANIFEST.is_file():
        fail(
            f"missing {MANIFEST} "
            "(run after flutter create --platforms=android)"
        )

    # Validate and compute the patch before writing anything.
    patched = patch_manifest(MANIFEST.read_text(encoding="utf-8"))

    BANNER_DST.parent.mkdir(parents=True, exist_ok=True)
    if BANNER_SRC.is_file():
        shutil.copyfile(BANNER_SRC, BANNER_DST)
    else:
        generate_banner_png(BANNER_DST)
    MANIFEST.write_text(patched, encoding="utf-8")
    print("inject_tv.py: Android TV (Leanback) support injected")


if __name__ == "__main__":
    main()
