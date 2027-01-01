#!/bin/bash
# Adds new user-facing strings from the code to Localizable.xcstrings and removes unused ones.
# With --check it changes nothing and fails if the catalog is out of date or untranslated.
set -euo pipefail
cd "$(dirname "$0")/.."

CATALOG="Sources/AudioRouter/Localizable.xcstrings"
DERIVED="build/strings"
rm -rf "$DERIVED"
mkdir -p build
xcodegen generate --quiet
xcodebuild build -project AudioRouter.xcodeproj -scheme AudioRouter -configuration Debug -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES > build/strings.log 2>&1 || {
  status=$?
  {
    echo "The build failed (exit $status)."
    # When the compiler itself crashes there's no "error:" line. What it was doing is somewhere in
    # the middle of the log, next to commands that are thousands of characters long.
    grep error: build/strings.log || {
      echo "--- Compiler crashes in build/strings.log"
      grep -nE -B 3 -A 25 'Stack dump|[Pp]lease submit a bug report|^[0-9]+\.[[:space:]]+While|[Ff]ailed frontend command' build/strings.log \
        | cut -c 1-600 | sed -n '1,300p' || true
    }
    echo "--- End of build/strings.log"
    tail -n 60 build/strings.log
  } >&2
  exit 1
}

SYNCED="$(mktemp -d)/Localizable.xcstrings"
cp "$CATALOG" "$SYNCED"
args=()
while IFS= read -r file; do args+=(--stringsdata "$file"); done \
  < <(find "$DERIVED/Build/Intermediates.noindex/AudioRouter.build" -path '*AudioRouter.build*' -name '*.stringsdata')
xcrun xcstringstool sync "$SYNCED" "${args[@]}"

python3 - "$SYNCED" "$CATALOG" "${1:-}" <<'PY'
import json, sys
synced_path, catalog_path, mode = sys.argv[1:4]
synced = json.load(open(synced_path))
strings = {k: v for k, v in synced["strings"].items() if v.get("extractionState") != "stale"}
for entry in strings.values():
    entry.pop("extractionState", None)
synced["strings"] = dict(sorted(strings.items()))
# Product name and pure formats read the same in every language.
same = {"AudioRouter", "%lld%%", "%@%%", ""}
missing = [k for k, v in strings.items() if k not in same and "es" not in v.get("localizations", {})]
current = json.load(open(catalog_path))["strings"]
if mode == "--check":
    new, unused = sorted(set(strings) - set(current)), sorted(set(current) - set(strings))
    for label, keys in (("not in catalog", new), ("unused", unused), ("no Spanish translation", missing)):
        for key in keys: print(f"{label}: {key!r}")
    sys.exit(1 if new or unused or missing else 0)
json.dump(synced, open(catalog_path, "w"), ensure_ascii=False, indent=2, separators=(",", " : "))
open(catalog_path, "a").write("\n")
for key in missing: print(f"needs a Spanish translation: {key!r}")
PY
