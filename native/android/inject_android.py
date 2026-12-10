#!/usr/bin/env python3
"""Inject the mydesk Android accessibility input service into android/.

CI generates android/ with `flutter create --platforms=android`, so the
app sources are not in the repo. This script, run from the repo root
after generation:

  1. copies MydeskAccessibilityService.kt and InputChannelHandler.kt
     into android/app/src/main/kotlin/com/mydesk/mydesk/
  2. copies mydesk_accessibility_config.xml into res/xml/ and the
     service description string into res/values/
  3. patches MainActivity.kt to register the "mydesk/input" channel
  4. patches AndroidManifest.xml to declare the accessibility service

Idempotent: re-running changes nothing. Fails (exit 1, nothing written)
if any expected file or anchor is missing, so a Flutter template change
breaks CI loudly instead of silently shipping without input injection.
"""

import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = Path(__file__).resolve().parent
APP_MAIN = ROOT / "android" / "app" / "src" / "main"
KOTLIN_DST = APP_MAIN / "kotlin" / "com" / "mydesk" / "mydesk"
MAIN_ACTIVITY = KOTLIN_DST / "MainActivity.kt"
MANIFEST = APP_MAIN / "AndroidManifest.xml"

KOTLIN_FILES = ["MydeskAccessibilityService.kt", "InputChannelHandler.kt"]

MAIN_ACTIVITY_ANCHOR = "class MainActivity : FlutterActivity()"
MAIN_ACTIVITY_REPLACEMENT = """class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        InputChannelHandler.register(this, flutterEngine.dartExecutor.binaryMessenger)
    }
}"""
ENGINE_IMPORT = "import io.flutter.embedding.engine.FlutterEngine"
ACTIVITY_IMPORT_ANCHOR = "import io.flutter.embedding.android.FlutterActivity"

SERVICE_BLOCK = """        <service
            android:name=".MydeskAccessibilityService"
            android:exported="true"
            android:label="mydesk input injection"
            android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">
            <intent-filter>
                <action android:name="android.accessibilityservice.AccessibilityService" />
            </intent-filter>
            <meta-data
                android:name="android.accessibilityservice"
                android:resource="@xml/mydesk_accessibility_config" />
        </service>
"""


def fail(message):
    print(f"inject_android.py: error: {message}", file=sys.stderr)
    sys.exit(1)


def read(path, hint):
    if not path.is_file():
        fail(f"missing {path} ({hint})")
    return path.read_text(encoding="utf-8")


def patch_main_activity(content):
    if "InputChannelHandler.register" in content:
        return content
    if MAIN_ACTIVITY_ANCHOR not in content:
        fail(f"anchor not found in MainActivity.kt: {MAIN_ACTIVITY_ANCHOR!r}")
    if ACTIVITY_IMPORT_ANCHOR not in content:
        fail(f"anchor not found in MainActivity.kt: {ACTIVITY_IMPORT_ANCHOR!r}")
    content = content.replace(
        ACTIVITY_IMPORT_ANCHOR,
        ACTIVITY_IMPORT_ANCHOR + "\n" + ENGINE_IMPORT,
        1,
    )
    return content.replace(MAIN_ACTIVITY_ANCHOR, MAIN_ACTIVITY_REPLACEMENT, 1)


def patch_manifest(content):
    if "MydeskAccessibilityService" in content:
        return content
    anchor = "</application>"
    if anchor not in content:
        fail("anchor not found in AndroidManifest.xml: </application>")
    return content.replace(anchor, SERVICE_BLOCK + "    " + anchor, 1)


def main():
    for name in KOTLIN_FILES + [
        "mydesk_accessibility_config.xml",
        "mydesk_accessibility_strings.xml",
    ]:
        if not (SRC_DIR / name).is_file():
            fail(f"missing source file {SRC_DIR / name}")
    if not APP_MAIN.is_dir():
        fail(f"missing {APP_MAIN} (run after flutter create --platforms=android)")

    # Validate and compute every patch before writing anything.
    activity_content = patch_main_activity(
        read(MAIN_ACTIVITY, "run after flutter create --platforms=android")
    )
    manifest_content = patch_manifest(read(MANIFEST, "missing manifest"))

    KOTLIN_DST.mkdir(parents=True, exist_ok=True)
    for name in KOTLIN_FILES:
        shutil.copyfile(SRC_DIR / name, KOTLIN_DST / name)
    xml_dir = APP_MAIN / "res" / "xml"
    xml_dir.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(
        SRC_DIR / "mydesk_accessibility_config.xml",
        xml_dir / "mydesk_accessibility_config.xml",
    )
    shutil.copyfile(
        SRC_DIR / "mydesk_accessibility_strings.xml",
        APP_MAIN / "res" / "values" / "mydesk_accessibility_strings.xml",
    )
    MAIN_ACTIVITY.write_text(activity_content, encoding="utf-8")
    MANIFEST.write_text(manifest_content, encoding="utf-8")
    print("inject_android.py: Android accessibility input service injected")


if __name__ == "__main__":
    main()
