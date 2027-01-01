#!/bin/bash
# Renders the real panel in English and Spanish, light and dark, into build/snapshots.
# --check type-checks the renderer. --publish updates local website and README assets.
set -euo pipefail
cd "$(dirname "$0")/.."

compile() {
  swiftc -D SCREENSHOT_MODE -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macos14.4" \
    -import-objc-header Sources/AudioRouter/AudioRouter-Bridging-Header.h \
    Tests/Snapshots/Snapshot.swift Tests/AudioRouterTests/Fakes.swift \
    $(ls Sources/AudioRouter/*.swift | grep -vE '/(AudioRouterApp|UpdaterController)\.swift') "$@"
}
if [[ "${1:-}" == "--check" ]]; then
  compile -typecheck
  exit
fi

OUT="$PWD/build/snapshots"
APP="$OUT/Snapshot.app"
rm -rf "$OUT" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.raidr.audiorouter.snapshot</string>
<key>CFBundleExecutable</key><string>Snapshot</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>es</string></array>
<key>CFBundleAllowMixedLocalizations</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun xcstringstool compile Sources/AudioRouter/Localizable.xcstrings --output-directory "$APP/Contents/Resources"
compile -O -o "$APP/Contents/MacOS/Snapshot"
codesign --force --sign - "$APP" 2>/dev/null
pids=()
for language in en es; do
  "$APP/Contents/MacOS/Snapshot" "$OUT" "$language" -AppleLanguages "($language)" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
ls "$OUT"/*.png

# The website shows the light panel, whole and in parts, and the README the dark one.
if [[ "${1:-}" == "--publish" ]]; then
  python3 - "$OUT" <<'PY'
import sys
from PIL import Image  # pip install pillow
def publish(scenario, language, name, apps_only=True):
    image = Image.open(f"{sys.argv[1]}/panel-{scenario}-light-{language}.png")
    if apps_only:
        with open(f"{sys.argv[1]}/apps-{scenario}-{language}.txt") as file:
            height = int(file.read())
        image = image.crop((0, image.height - height, image.width, image.height))
    image.save(f"site/assets/{name}-{language}.webp", lossless=True, method=6)
for language in ("en", "es"):
    publish("main", language, "panel", apps_only=False)
    publish("volume", language, "volume")
    publish("prepared", language, "ahead")
    publish("missing", language, "missing")
    publish("settings", language, "settings", apps_only=False)
    publish("software", language, "software", apps_only=False)
    publish("popover-equalizer", language, "equalizer", apps_only=False)
    publish("profiles", language, "profiles", apps_only=False)
dark = Image.open(f"{sys.argv[1]}/panel-main-dark-en.png")
dark.resize((920, dark.height * 920 // dark.width), Image.LANCZOS).save("docs/screenshot.png", optimize=True)
PY
fi
