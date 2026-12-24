#!/bin/bash
# Prepares GitHub releases for the versions published before GitHub Releases was used, with
# the exact same files. Checks each file against its published signature first.
#
#   scripts/backfill-releases.sh <folder with the DMGs>                 check and show the plan
#   scripts/backfill-releases.sh <folder with the DMGs> --create-drafts  create DRAFT releases
#
# 0.1.0 was built before the repository existed, so there's no commit to tag. Its disk image
# goes along with 0.1.1 to keep its download address working.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="RaidrDev/AudioRouter"
PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Sources/AudioRouter/Info.plist)"
FOLDER="${1:?usage: $0 <folder with the DMGs> [--create-drafts]}"
MODE="${2:-}"
OUT="build/backfill"
rm -rf "$OUT" && mkdir -p "$OUT"

commit_for() {
  case "$1" in
    0.1.1) echo 504b648 ;;
    0.2.0) echo e69ee8c ;;
    0.2.1) echo a5aa329 ;;
  esac
}

while IFS=$'\t' read -r version _ length signature; do
  dmg="$FOLDER/AudioRouter-$version.dmg"
  [[ "$(stat -f %z "$dmg")" == "$length" ]] || { echo "$dmg isn't the published file" >&2; exit 1; }
  swift scripts/eddsa.swift verify "$PUBLIC_KEY" "$signature" "$dmg" > /dev/null
  cp "$dmg" "$OUT/"
  (cd "$OUT" && shasum -a 256 "AudioRouter-$version.dmg" > "AudioRouter-$version.dmg.sha256")
  echo "genuine: $(cat "$OUT/AudioRouter-$version.dmg.sha256")"
done < <(python3 scripts/release_tools.py list | awk -F'\t' '$1 ~ /^0\.[12]\./')

for version in 0.1.1 0.2.0 0.2.1; do
  commit="$(git rev-parse "$(commit_for "$version")")"
  [[ "$(git show "$commit:project.yml")" == *"MARKETING_VERSION: \"$version\""* ]] || { echo "$commit isn't $version" >&2; exit 1; }
  python3 - "$version" "$OUT" <<'PY'
import sys
sys.path.insert(0, "scripts")
import release_tools as r
version, out = sys.argv[1:]
digest = open(f"{out}/{r.dmg_name(version)}.sha256").read().split()[0]
section = r.changelog_section(open("CHANGELOG.md").read(), version)
open(f"{out}/notes-{version}.md", "w").write(r.release_notes(section, version, digest, "14.4"))
PY
  files=("$OUT/AudioRouter-$version.dmg" "$OUT/AudioRouter-$version.dmg.sha256")
  [[ "$version" == 0.1.1 ]] && files+=("$OUT/AudioRouter-0.1.0.dmg" "$OUT/AudioRouter-0.1.0.dmg.sha256")
  latest=false; [[ "$version" == 0.2.1 ]] && latest=true
  command=(gh release create "v$version" --repo "$REPO" --draft "--latest=$latest" --target "$commit"
    --title "AudioRouter $version" --notes-file "$OUT/notes-$version.md" "${files[@]}")
  if [[ "$MODE" == "--create-drafts" ]]; then "${command[@]}"; else echo "would run: ${command[*]}"; fi
done
