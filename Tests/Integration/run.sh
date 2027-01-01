#!/bin/bash
# Tests real routing with real process taps on a DISPOSABLE Mac (the CI virtual machine).
# It installs loopback audio drivers, edits the privacy database and changes the default
# output. Never run it on a machine someone uses.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [[ "${GITHUB_ACTIONS:-}" != "true" || "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ]]; then
  echo "Refusing to run outside a GitHub-hosted runner: this changes audio devices and permissions." >&2
  exit 1
fi

OUT="$PWD/build/integration"
rm -rf "$OUT" && mkdir -p "$OUT"

echo "==> Installing loopback devices"
brew install --cask blackhole-2ch blackhole-16ch >/dev/null
sudo killall coreaudiod || true
sleep 5

make_app() { # name, bundle id, sources...
  local name=$1 id=$2; shift 2
  local app="$OUT/$name.app"
  mkdir -p "$app/Contents/MacOS"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>Integration test</string>
<key>NSMicrophoneUsageDescription</key><string>Integration test</string>
</dict></plist>
PLIST
  swiftc -O -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macos14.4" \
    -import-objc-header Sources/AudioRouter/AudioRouter-Bridging-Header.h "$@" -o "$app/Contents/MacOS/$name"
  codesign --force --sign - "$app"
}

echo "==> Building"
make_app TonePlayer dev.raidr.audiorouter.toneplayer Tests/Integration/TonePlayer.swift
make_app TonePlayer2 dev.raidr.audiorouter.toneplayer2 Tests/Integration/TonePlayer.swift
# Keep the excluded sources in sync with the routing filter in .github/workflows/ci.yml.
make_app RouteCheck dev.raidr.audiorouter.routecheck Tests/Integration/RouteCheck.swift \
  $(ls Sources/AudioRouter/*.swift | grep -vE '/(AudioRouterApp|UpdaterController|MenuContentView|LevelMeter|PanelSupport|PanelPreferences|SettingsWindow|ProfilesSection|FlatSlider|VisualEffectView|EqualizerView|VolumeHUD)\.swift$')

echo "==> Granting audio permissions to the test apps in this VM"
# The loopback devices have inputs, so macOS asks for the microphone even for an app that only
# plays on them. Nobody can answer here, and coreaudiod makes every app wait until someone does.
DB="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
grant() { # service, bundle id
  sqlite3 "$DB" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags) VALUES ('$1', '$2', 0, 2, 3, 1, 'UNUSED', 0);"
}
grant kTCCServiceAudioCapture dev.raidr.audiorouter.routecheck
grant kTCCServiceMicrophone dev.raidr.audiorouter.routecheck
grant kTCCServiceMicrophone dev.raidr.audiorouter.toneplayer
grant kTCCServiceMicrophone dev.raidr.audiorouter.toneplayer2

echo "==> Running"
REPORT="$OUT/report.md"
open -n -W --env AR_DISPOSABLE_MACHINE=1 --env AR_REPORT="$REPORT" "$OUT/RouteCheck.app" &
for _ in $(seq 1 780); do
  grep -q '^RESULT' "$REPORT" 2>/dev/null && break
  sleep 1
  kill -0 $! 2>/dev/null || break # It quit, or crashed.
done
if ! grep -q '^RESULT' "$REPORT" 2>/dev/null; then
  echo "==> It got stuck or crashed. Where:"
  sleep 5
  for crash in "$HOME"/Library/Logs/DiagnosticReports/{RouteCheck,TonePlayer}*.ips; do
    [[ -f "$crash" ]] || continue
    python3 - "$crash" <<'PY'
import json, sys
body = json.loads(open(sys.argv[1]).read().split("\n", 1)[1])
print(body["procName"], body.get("exception", {}).get("type"), body.get("asi", ""))
for frame in body["threads"][body["faultingThread"]]["frames"][:25]:
    print("   ", body["usedImages"][frame["imageIndex"]].get("name"), frame.get("symbol"), frame.get("sourceFile", ""), frame.get("sourceLine", ""))
PY
  done
  for name in RouteCheck TonePlayer; do
    sample "$name" 1 -mayDie 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -80 || true
  done
  screencapture -x "$OUT/stuck.png" || true
  log show --last 13m --style compact --predicate 'process == "tccd" AND eventMessage CONTAINS "audiorouter"' 2>/dev/null | tail -30 | cut -c1-300 || true
fi
cat "$REPORT"
[[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
sed -n "s/^- NOTICE /::notice title=Real audio on macOS $(sw_vers -productVersion)::/p" "$REPORT"
grep -q '^RESULT: PASS' "$REPORT"
