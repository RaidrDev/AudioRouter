#!/usr/bin/env python3
"""Builds the website in site/ from site-src/, in English and Spanish.

    python3 site-src/build.py           write the pages
    python3 site-src/build.py --check   fail if site/ doesn't match site-src/

The version on offer, its size and its download address come from site/appcast.xml, and its
SHA-256 from site/download.json, so the site can't disagree with the updater. The README's
notice about the version on offer, and its links to pages that aren't online yet, too.
"""
import json
import re
import struct
import sys
from pathlib import Path

SOURCE = Path(__file__).resolve().parent
SITE = SOURCE.parent / "site"
README = SOURCE.parent / "README.md"
sys.path.insert(0, str(SOURCE.parent / "scripts"))
import release_tools  # noqa: E402

BASE = release_tools.SITE_URL
LEGACY_SITE = "https://audiorouter-app.vercel.app"
LEGACY_RELEASE_TAGS = {"0.1.0": "v0.1.1"}
# The oldest version that does what the pages say. Raise it when the copy mentions something
# new. While the updater still offers an older one, every page says it's a draft and
# site/vercel.json refuses to deploy it to production.
DESCRIBES = "0.5.0"
PAGES = {
    "index": {"en": "/", "es": "/es/"},
    "help": {"en": "/help/", "es": "/es/ayuda/"},
    "privacy": {"en": "/privacy/", "es": "/es/privacidad/"},
}

_STROKE = 'viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"'
ICONS = {
    "download": '<path d="M12 3v13"/><path d="m6 11 6 6 6-6"/><path d="M5 21h14"/>',
    "star": '<path d="m12 3 2.8 5.7 6.2.9-4.5 4.4 1.1 6.2-5.6-3-5.6 3 1.1-6.2L3 9.6l6.2-.9z"/>',
    "globe": '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3 3 15 0 18M12 3c-3 3-3 15 0 18"/>',
}
PICTURES = {
    "index": ("panel", "volume", "ahead", "missing"),
    "help": ("settings", "software", "equalizer", "profiles"),
}


def fill(template, values):
    """Replaces {{name}}. Values can use other values. Unknown names are an error."""
    for _ in range(3):
        template = re.sub(r"\{\{(\w+)\}\}", lambda m: str(values[m.group(1)]), template)
    return template


def webp_size(path):
    data = path.read_bytes()[:30]
    if data[12:16] == b"VP8X":
        return 1 + int.from_bytes(data[24:27], "little"), 1 + int.from_bytes(data[27:30], "little")
    if data[12:16] == b"VP8L":
        bits = int.from_bytes(data[21:25], "little")
        return (bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1
    width, height = struct.unpack("<HH", data[26:30])
    return width & 0x3FFF, height & 0x3FFF


def release():
    newest = release_tools.parse_appcast((SITE / "appcast.xml").read_text())[0]
    download = json.loads((SITE / "download.json").read_text())
    if download["version"] != newest["version"]:
        raise SystemExit("site/download.json and site/appcast.xml offer different versions")
    return newest | download


def is_ready(offer):
    def parts(version):
        return tuple(int(part) for part in version.split("."))
    return parts(offer["version"]) >= parts(DESCRIBES)


def draft_notice(strings, offer):
    if is_ready(offer):
        return ""
    text = strings["draft"].replace("DESCRIBED", DESCRIBES).replace("OFFERED", offer["version"])
    return f'<p class="draft" role="note">{text}</p>\n'


def contents(content, strings):
    """Links to a long page's sections."""
    sections = re.findall(r'<h2 id="([^"]+)">(.*?)</h2>', content)
    if len(sections) < 4:
        return ""
    links = "".join(f'<li><a href="#{anchor}">{title}</a></li>' for anchor, title in sections)
    return f'<nav class="toc" aria-labelledby="toc"><p id="toc">{strings["toc"]}</p><ul>{links}</ul></nav>'


def readme(text, offer):
    """The README, telling apart what it describes from what can be downloaded today. Links to
    pages that will be online with that version are kept in comments until then."""
    notice = "" if is_ready(offer) else (
        f"> **This describes version {DESCRIBES}, which isn't out yet.** The download is still "
        f"{offer['version']}: the [changelog](CHANGELOG.md) says what each one has. The help and "
        "privacy pages will be online with the new version.\n")
    text = re.sub(r"(<!-- version on offer, written by site-src/build.py -->\n).*?(<!-- end -->)",
                  lambda m: m.group(1) + notice + m.group(2), text, flags=re.S)
    text = re.sub(r"<!--\[-->(.*?)<!--(\]\([^)]*\))-->", r"[\1\2", text, flags=re.S)
    if is_ready(offer):
        return text
    pages = "|".join(path for name, paths in PAGES.items() if name != "index" for path in paths.values())
    return re.sub(rf"\[([^\[\]]*)(\]\({re.escape(BASE)}(?:{pages})[^)]*\))", r"<!--[-->\1<!--\2-->", text)


def structured_data(strings, offer, lang):
    data = {
        "@context": "https://schema.org",
        "@type": "SoftwareApplication",
        "name": "AudioRouter",
        "description": strings["index_description"],
        "url": BASE + PAGES["index"][lang],
        "inLanguage": lang,
        "image": f"{BASE}/assets/icon-1024.png",
        "applicationCategory": "UtilitiesApplication",
        "operatingSystem": f"macOS {offer['minimum_os']} or later",
        "softwareVersion": offer["version"],
        "downloadUrl": offer["url"],
        "license": "https://opensource.org/license/mit",
        "isAccessibleForFree": True,
        "softwareHelp": BASE + PAGES["help"][lang],
        "screenshot": f"{BASE}/assets/panel-{lang}.webp",
        "releaseNotes": f"{release_tools.REPO_URL}/blob/main/CHANGELOG.md",
        "sameAs": release_tools.REPO_URL,
        "author": {"@type": "Organization", "name": "RaidrDev", "url": "https://github.com/RaidrDev"},
        "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
    }
    return f'<script type="application/ld+json">{json.dumps(data, ensure_ascii=False)}</script>\n'


def waves():
    """Fine curves sweep behind the panel, in the app icon's colors."""
    lines = []
    for i in range(40):
        lines.append(f'<path d="M0 {520 - 5*i} C170 {590 + 5*i} 165 {15 - i} 400 {90 + 8*i} '
                     f'S740 {1040 - 8*i} 1100 {110 + 9*i}"/>')
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1100 800">'
            '<linearGradient id="t" x2="95%" y2="35%">'
            '<stop stop-color="#8571ff"/><stop offset=".45" stop-color="#5a35d6"/>'
            '<stop offset="1" stop-color="#008ac8"/></linearGradient>'
            '<g fill="none" stroke="url(#t)" stroke-width="2">\n'
            + "\n".join(lines) + '\n</g></svg>\n')


def build():
    offer = release()
    layout = (SOURCE / "layout.html").read_text()
    all_strings = {lang: json.loads((SOURCE / f"{lang}.json").read_text()) for lang in ("en", "es")}
    if all_strings["en"].keys() != all_strings["es"].keys():
        raise SystemExit(f"missing translations: {all_strings['en'].keys() ^ all_strings['es'].keys()}")

    files = {"assets/waves.svg": waves()}
    for page, paths in PAGES.items():
        for lang, path in paths.items():
            strings, other = all_strings[lang], "es" if lang == "en" else "en"
            values = strings | {f"icon_{name}": f"<svg {_STROKE}>{shape}</svg>" for name, shape in ICONS.items()}
            megabytes = f"{offer['length'] / 1e6:.1f}"
            values |= {
                "lang": lang, "lang_other": other, "base": BASE, "repo": release_tools.REPO_URL,
                "path": path, "path_en": paths["en"], "path_es": paths["es"], "path_other": paths[other],
                "home": PAGES["index"][lang], "help": PAGES["help"][lang], "privacy": PAGES["privacy"][lang],
                "version": offer["version"], "download_url": offer["url"], "sha256": offer["sha256"],
                "dmg": release_tools.dmg_name(offer["version"]), "minimum_os": offer["minimum_os"],
                "size": f"{megabytes.replace('.', ',') if lang == 'es' else megabytes} MB",
                "head_extra": "", "draft_notice": draft_notice(strings, offer),
                "robots": "" if is_ready(offer) else '<meta name="robots" content="noindex">\n',
            }
            for picture in PICTURES.get(page, ()):
                width, height = webp_size(SITE / f"assets/{picture}-{lang}.webp")
                # Rendered at three times its size.
                values[f"{picture}_image"] = f'src="/assets/{picture}-{lang}.webp" width="{width // 3}" height="{height // 3}"'
            if page == "index":
                content = (SOURCE / "pages/index.html").read_text()
                values |= {
                    "title": strings["index_title"], "description": strings["index_description"],
                    "head_extra": structured_data(strings, offer, lang),
                }
            else:
                content = (SOURCE / f"pages/{page}.{lang}.html").read_text()
                for name in ("title", "description"):
                    match = re.search(rf"<!-- {name}: (.*?) -->\n", content)
                    values[name] = match.group(1)
                    content = content.replace(match.group(0), "")
                values["contents"] = contents(content, strings)
            values["content"] = content.strip()
            files[f"{path.strip('/')}/index.html".lstrip("/")] = fill(layout, values)

    urls = "".join(
        f"  <url>\n    <loc>{BASE}{path}</loc>\n"
        + "".join(f'    <xhtml:link rel="alternate" hreflang="{l}" href="{BASE}{p}"/>\n' for l, p in paths.items())
        + "  </url>\n"
        for paths in PAGES.values() for path in paths.values()
    )
    files["sitemap.xml"] = (
        '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
        f'xmlns:xhtml="http://www.w3.org/1999/xhtml">\n{urls}</urlset>\n'
    )
    state = {"describes": DESCRIBES, "offers": offer["version"], "ready": is_ready(offer)}
    files["release.json"] = json.dumps(state) + "\n"
    files["robots.txt"] = f"User-agent: *\nAllow: /\n\nSitemap: {BASE}/sitemap.xml\n"
    files["_redirects"] = legacy_download_redirects()
    return files


def legacy_download_redirects():
    """Keeps the old download addresses working after the domain move to Cloudflare Pages."""
    lines = []
    for item in release_tools.parse_appcast((SITE / "appcast.xml").read_text()):
        version = item["version"]
        target = item["url"]
        path = f"/{release_tools.dmg_name(version)}"
        if target.startswith(LEGACY_SITE + "/"):
            path = target[len(LEGACY_SITE):]
            tag = LEGACY_RELEASE_TAGS.get(version, f"v{version}")
            target = f"{release_tools.REPO_URL}/releases/download/{tag}/{path.rsplit('/', 1)[-1]}"
        lines.append(f"{path} {target} 301")
    return "\n".join(lines) + ("\n" if lines else "")


def main():
    files = build()
    current = README.read_text()
    updated = readme(current, release())
    if "--check" in sys.argv:
        if updated != current:
            sys.exit("out of date, run python3 site-src/build.py: README.md")
        stale = [name for name, text in files.items()
                 if not (SITE / name).exists() or (SITE / name).read_text() != text]
        if stale:
            sys.exit(f"out of date, run python3 site-src/build.py: {', '.join(stale)}")
        return
    README.write_text(updated)
    for name, text in files.items():
        (SITE / name).parent.mkdir(parents=True, exist_ok=True)
        (SITE / name).write_text(text)
        print(f"site/{name}")


if __name__ == "__main__":
    main()
