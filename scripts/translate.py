#!/usr/bin/env python3
"""Sets Spanish translations in Localizable.xcstrings from a JSON object {key: spanish} on stdin."""
import json, sys

path = "Sources/AudioRouter/Localizable.xcstrings"
catalog = json.load(open(path))
for key, value in json.load(sys.stdin).items():
    if key not in catalog["strings"]:
        sys.exit(f"unknown key: {key!r}")
    catalog["strings"][key].setdefault("localizations", {})["es"] = {
        "stringUnit": {"state": "translated", "value": value}
    }
with open(path, "w") as file:
    json.dump(catalog, file, ensure_ascii=False, indent=2, separators=(",", " : "))
    file.write("\n")
