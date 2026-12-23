#!/bin/bash
# Renders the real panel in English and Spanish, light and dark, into build/snapshots.
set -euo pipefail
cd "$(dirname "$0")/.."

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
swiftc -O -D SCREENSHOT_MODE -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macos14.4" \
  -import-objc-header Sources/AudioRouter/AudioRouter-Bridging-Header.h \
  Tests/Snapshots/Snapshot.swift Tests/AudioRouterTests/Fakes.swift \
  $(ls Sources/AudioRouter/*.swift | grep -vE '/(AudioRouterApp|UpdaterController)\.swift') \
  -o "$APP/Contents/MacOS/Snapshot"
codesign --force --sign - "$APP" 2>/dev/null
for language in en es; do
  "$APP/Contents/MacOS/Snapshot" "$OUT" "$language" -AppleLanguages "($language)" &
done
wait
ls "$OUT"/*.png

# The website shows the light panel and the README the dark one.
if [[ "${1:-}" == "--publish" ]]; then
  python3 - "$OUT" <<'PY'
import sys
from PIL import Image  # pip install pillow
for language in ("en", "es"):
    Image.open(f"{sys.argv[1]}/panel-main-light-{language}.png").save(f"site/assets/panel-{language}.webp", lossless=True)
Image.open(f"{sys.argv[1]}/panel-main-dark-en.png").save("docs/screenshot.png", optimize=True)
PY
fi
