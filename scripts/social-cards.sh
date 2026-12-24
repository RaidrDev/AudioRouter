#!/bin/bash
# Renders the image shown when someone shares the site (site/assets/social-*.png).
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
for language in en es; do
  python3 - "$language" "$WORK/$language.html" <<'PY'
import json, sys
from pathlib import Path
sys.path.insert(0, "site-src")
import build
language, output = sys.argv[1:]
values = json.load(open(f"site-src/{language}.json")) | build.illustrations() | {"lang": language, "minimum_os": build.release()["minimum_os"]}
site = Path("site").resolve()
css = (site / "styles.css").read_text().replace("url('/assets", f"url('file://{site}/assets").replace("font-display: optional", "font-display: block")
Path(output).with_name(f"styles-{language}.css").write_text(css)
page = build.fill(Path("site-src/social.html").read_text(), values)
page = page.replace('src="/assets/', 'src="SITE/assets/').replace("SITE/styles.css", f"styles-{language}.css").replace("SITE/", f"file://{site}/")
Path(output).write_text(page)
PY
  node scripts/browser.mjs shot "file://$WORK/$language.html" "site/assets/social-$language.png" 1200 630
  python3 -c "from PIL import Image; import sys; p=sys.argv[1]; i=Image.open(p).convert('RGB').crop((0,0,1200,630)); i.save(p, optimize=True)" "site/assets/social-$language.png"
done
