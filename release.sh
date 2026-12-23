#!/bin/bash
# Builds, checks and publishes AudioRouter. The full process is in docs/RELEASING.md.
#
#   ./release.sh dry-run    build and check everything, unsigned, without sending anything out
#   ./release.sh build      build, sign and notarize into build/release/<version>
#   ./release.sh draft      upload that build to a DRAFT GitHub release (nobody else sees it)
#   ./release.sh appcast    once the release is public, update site/appcast.xml
#   ./release.sh verify     check that every published version still downloads and is genuine
set -euo pipefail
cd "$(dirname "$0")"

REPO="RaidrDev/AudioRouter"
TEAM_ID="WV8SAHT65Z"
SIGNING_IDENTITY="Developer ID Application: Jose Sanchez Gonzalez ($TEAM_ID)"
NOTARY_PROFILE="AudioRouter-notary"
SPARKLE_KEY_FILE="$HOME/.config/audiorouter/sparkle_ed25519_private_key"

# Installed copies depend on these. Changing any of them cuts them off from updates.
BUNDLE_ID="dev.raidr.audiorouter"
FEED_URL="https://audiorouter-app.vercel.app/appcast.xml"
PUBLIC_KEY="b5+Z8aFCAPGpBz7muONPSWiNnLH1Uz6uPc9QXHWvhSk="

die() { echo "error: $*" >&2; exit 1; }
step() { echo "==> $*"; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2/Contents/Info.plist"; }
project_setting() { sed -nE "s/^ *$1: \"?([^\"]+)\"?$/\1/p" project.yml | head -1; }

VERSION="$(project_setting MARKETING_VERSION)"
OUT="build/release/$VERSION"
DMG="$OUT/AudioRouter-$VERSION.dmg"

require_clean_checkout() {
  [[ -z "$(git status --porcelain)" ]] || die "commit or discard your changes first: a release must match a commit"
}

# Fails if the app isn't one that existing installations can update to.
check_app() { # app
  local app=$1
  [[ "$(plist CFBundleIdentifier "$app")" == "$BUNDLE_ID" ]] || die "the bundle ID changed"
  [[ "$(plist SUFeedURL "$app")" == "$FEED_URL" ]] || die "the update feed changed"
  [[ "$(plist SUPublicEDKey "$app")" == "$PUBLIC_KEY" ]] || die "the update key changed"
  [[ "$(plist CFBundleShortVersionString "$app")" == "$VERSION" ]] || die "the app isn't version $VERSION"
  local archs; archs="$(lipo -archs "$app/Contents/MacOS/AudioRouter")"
  [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || die "not a universal app: $archs"
  codesign --verify --deep --strict "$app" || die "the signature is broken"
  codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q 'com.apple.security.device.audio-input' || die "entitlements are missing"
}

check_dmg() { # dmg
  local mount; mount="$(mktemp -d)"
  hdiutil attach "$1" -readonly -nobrowse -noautoopen -quiet -mountpoint "$mount"
  # A failed check exits the script, so always leave the disk image unmounted.
  trap 'hdiutil detach "'"$mount"'" -quiet -force || true' EXIT
  [[ -L "$mount/Applications" ]] || die "the disk image has no Applications shortcut"
  check_app "$mount/AudioRouter.app"
  hdiutil detach "$mount" -quiet
  trap - EXIT
}

make_dmg() { # app
  local source="$OUT/dmg"
  mkdir -p "$source"
  ditto "$1" "$source/AudioRouter.app"
  ln -s /Applications "$source/Applications"
  hdiutil create -quiet -volname "AudioRouter Installer" -srcfolder "$source" -ov -format UDZO "$DMG"
  rm -rf "$source"
}

write_build_info() { # dry run (true/false), signature, app
  local sparkle
  sparkle="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$3/Contents/Frameworks/Sparkle.framework/Resources/Info.plist")"
  python3 - "$OUT/build-info.json" "$1" "$VERSION" "$(plist CFBundleVersion "$3")" "$(plist LSMinimumSystemVersion "$3")" \
    "$2" "$(git rev-parse HEAD)" "$(xcodebuild -version | tr '\n' ' ')" "$(sw_vers -productVersion)" "$sparkle" <<'PY'
import json, sys
path, dry, version, build, minimum_os, signature, commit, xcode, macos, sparkle = sys.argv[1:]
json.dump({"version": version, "build": int(build), "minimum_os": minimum_os, "signature": signature,
           "commit": commit, "xcode": xcode.strip(), "built_on_macos": macos, "sparkle": sparkle,
           "dry_run": dry == "true"}, open(path, "w"), indent=2)
PY
}

archive() { # extra xcodebuild settings...
  xcodegen generate --quiet
  xcodebuild archive -project AudioRouter.xcodeproj -scheme AudioRouter -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$OUT/AudioRouter.xcarchive" \
    -derivedDataPath build/dd-release "$@" > "$OUT/build.log" 2>&1 \
    || { grep -E "error:" "$OUT/build.log" >&2; die "the build failed; see $OUT/build.log"; }
}

dry_run() {
  OUT="build/release-dry-run/$VERSION"
  DMG="$OUT/AudioRouter-$VERSION.dmg"
  rm -rf "$OUT" && mkdir -p "$OUT"
  step "Building $VERSION (ad-hoc signature, not for distribution)"
  archive CODE_SIGNING_ALLOWED=NO
  local app="$OUT/AudioRouter.xcarchive/Products/Applications/AudioRouter.app"
  codesign --force --deep --sign - "$app" 2>/dev/null
  codesign --force --options runtime --entitlements Sources/AudioRouter/AudioRouter.entitlements --sign - "$app" 2>/dev/null
  step "Packaging and checking the disk image"
  make_dmg "$app"
  check_dmg "$DMG"
  step "Signing the update with a throwaway key"
  local key signature
  read -r key signature < <(swift scripts/eddsa.swift sign-with-throwaway-key "$DMG")
  swift scripts/eddsa.swift verify "$key" "$signature" "$DMG"
  if swift scripts/eddsa.swift verify "$PUBLIC_KEY" "$signature" "$DMG" 2>/dev/null; then die "a throwaway signature passed as genuine"; fi
  write_build_info true "$signature" "$app"
  step "Writing checksum, notes, appcast and cask"
  python3 scripts/release_tools.py prepare "$OUT"
  (cd "$OUT" && shasum -a 256 -c "AudioRouter-$VERSION.dmg.sha256")
  if python3 scripts/release_tools.py publish-appcast "$OUT" 2>/dev/null; then die "a dry run must never reach the appcast"; fi
  rm -rf "$OUT/AudioRouter.xcarchive"
  echo; echo "Dry run complete. Nothing was signed for real, uploaded or published."; ls -1 "$OUT"
}

build() {
  require_clean_checkout
  rm -rf "$OUT" && mkdir -p "$OUT"
  # Checked first: finding out after ten minutes of notarization is no fun.
  python3 -c "import sys; sys.path.insert(0, 'scripts'); import release_tools as r; r.changelog_section(open('CHANGELOG.md').read(), '$VERSION')"
  step "Building and signing $VERSION"
  archive
  xcodebuild -exportArchive -archivePath "$OUT/AudioRouter.xcarchive" -exportPath "$OUT/export" \
    -exportOptionsPlist ExportOptions.plist >> "$OUT/build.log" 2>&1 || die "export failed; see $OUT/build.log"
  local app="$OUT/export/AudioRouter.app"
  check_app "$app"
  codesign -dv "$app" 2>&1 | grep -q "TeamIdentifier=$TEAM_ID" || die "not signed by team $TEAM_ID"

  step "Notarizing the app"
  ditto -c -k --keepParent "$app" "$OUT/app.zip"
  notarize "$OUT/app.zip"
  xcrun stapler staple -q "$app"
  rm "$OUT/app.zip"

  step "Packaging, signing and notarizing the disk image"
  make_dmg "$app"
  codesign --sign "$SIGNING_IDENTITY" "$DMG"
  notarize "$DMG"
  xcrun stapler staple -q "$DMG"
  spctl -a -t open --context context:primary-signature "$DMG" || die "Gatekeeper rejects the disk image"
  check_dmg "$DMG"

  step "Signing the update"
  local tool signature
  tool="$(find build/dd-release/SourcePackages/artifacts -path '*bin/sign_update' | head -1)"
  [[ -x "$tool" ]] || die "sign_update not found in the Sparkle package"
  signature="$("$tool" --ed-key-file "$SPARKLE_KEY_FILE" -p "$DMG")"
  swift scripts/eddsa.swift verify "$PUBLIC_KEY" "$signature" "$DMG" || die "installed copies would reject this update"
  write_build_info false "$signature" "$app"
  python3 scripts/release_tools.py prepare "$OUT"
  rm -rf "$OUT/AudioRouter.xcarchive" "$OUT/export"
  echo; echo "Ready in $OUT. Test the disk image, then run: ./release.sh draft"
}

notarize() { # file
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$OUT/notary.log"
  grep -q "status: Accepted" "$OUT/notary.log" || die "Apple rejected $1; run: xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE"
}

draft() {
  [[ -f "$OUT/build-info.json" ]] || die "run ./release.sh build first"
  local commit; commit="$(python3 -c "import json; print(json.load(open('$OUT/build-info.json'))['commit'])")"
  git fetch -q origin main
  git merge-base --is-ancestor "$commit" origin/main || die "$commit isn't in origin/main yet; merge it and build again"
  gh release create "v$VERSION" --repo "$REPO" --draft --target "$commit" --title "AudioRouter $VERSION" \
    --notes-file "$OUT/release-notes.md" "$DMG" "$DMG.sha256"
  echo; echo "Review the draft on GitHub and publish it. Then run: ./release.sh appcast"
}

appcast() {
  local url="https://github.com/$REPO/releases/download/v$VERSION/AudioRouter-$VERSION.dmg" copy
  copy="$(mktemp -d)/download.dmg"
  step "Checking that the public download is the build in $OUT"
  curl -fsSL "$url" -o "$copy" || die "$url isn't public yet"
  cmp -s "$copy" "$DMG" || die "the public file is different from $DMG"
  python3 scripts/release_tools.py publish-appcast "$OUT"
  python3 site-src/build.py
  echo; echo "Commit site/ and deploy it. Installed copies see the update from that moment."
}

verify() {
  local folder version url length signature failed=0
  folder="$(mktemp -d)"
  while IFS=$'\t' read -r version url length signature; do
    # Every version has to keep working at its first address, besides the one the feed gives.
    local old="https://audiorouter-app.vercel.app/AudioRouter-$version.dmg"
    for address in "$old" $([[ "$url" == "$old" ]] || echo "$url"); do
      if curl -fsSL "$address" -o "$folder/file.dmg" \
        && [[ "$(stat -f %z "$folder/file.dmg")" == "$length" ]] \
        && swift scripts/eddsa.swift verify "$PUBLIC_KEY" "$signature" "$folder/file.dmg" >/dev/null; then
        echo "ok    $version  $(shasum -a 256 "$folder/file.dmg" | cut -c1-64)  $address"
      else
        echo "FAIL  $version  $address"; failed=1
      fi
    done
  done < <(python3 scripts/release_tools.py list)
  python3 scripts/release_tools.py check-site || failed=1
  return $failed
}

case "${1:-}" in
  dry-run) dry_run ;;
  build) build ;;
  draft) draft ;;
  appcast) appcast ;;
  verify) verify ;;
  *) sed -n '2,9p' "$0"; exit 1 ;;
esac
