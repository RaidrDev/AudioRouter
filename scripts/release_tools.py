#!/usr/bin/env python3
"""Text and metadata side of a release: changelog, appcast, Homebrew cask, checks.

Only uses the standard library. Building, signing and uploading live in release.sh.
"""
import argparse
import hashlib
import html
import json
import re
import shutil
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
from email.utils import format_datetime
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPO_URL = "https://github.com/RaidrDev/AudioRouter"
SITE_URL = "https://audiorouter-app.vercel.app"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VERSION = re.compile(r"\d+\.\d+\.\d+")


class ReleaseError(Exception):
    pass


def dmg_name(version):
    return f"AudioRouter-{version}.dmg"


def asset_url(version):
    return f"{REPO_URL}/releases/download/v{version}/{dmg_name(version)}"


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while chunk := file.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


# --- Changelog -------------------------------------------------------------


def changelog_section(text, version):
    """The body under `## [version]`, without its heading."""
    match = re.search(
        rf"^## \[{re.escape(version)}\][^\n]*\n(.*?)(?=^## \[|\Z)", text, re.M | re.S
    )
    if not match or not match.group(1).strip():
        raise ReleaseError(f"CHANGELOG.md has no notes for {version}")
    return match.group(1).strip()


def release_notes(section, version, digest, minimum_os):
    return f"""{section}

## Install

Download `{dmg_name(version)}` below, open it and drag AudioRouter to Applications.
Already installed? It updates itself, or choose "Check for Updates…" in the panel.

Requires macOS {minimum_os} or later. Works on Apple Silicon and Intel.

**SHA-256** `{digest}`

To check the download: `shasum -a 256 {dmg_name(version)}`
"""


def notes_html(section):
    """The small subset of Markdown the changelog uses, for Sparkle's update window."""
    blocks, items = [], []

    def inline(text):
        text = html.escape(text, quote=False)
        text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
        text = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", text)
        return re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', text)

    def close_list():
        if items:
            blocks.append("<ul>" + "".join(f"<li>{inline(i)}</li>" for i in items) + "</ul>")
            items.clear()

    paragraph = False
    for line in section.splitlines():
        if line.startswith("### "):
            close_list()
            blocks.append(f"<h3>{inline(line[4:])}</h3>")
            paragraph = False
        elif line.startswith("- "):
            items.append(line[2:].strip())
            paragraph = False
        elif not line.strip():
            paragraph = False
        elif line.startswith("  ") and items:
            items[-1] += " " + line.strip()
        elif paragraph:
            blocks[-1] = blocks[-1][: -len("</p>")] + " " + inline(line.strip()) + "</p>"
        else:
            close_list()
            blocks.append(f"<p>{inline(line.strip())}</p>")
            paragraph = True
    close_list()
    return "\n".join(blocks)


# --- Appcast ---------------------------------------------------------------


def parse_appcast(text):
    items = []
    for item in ET.fromstring(text).iter("item"):
        enclosure = item.find("enclosure")
        items.append(
            {
                "version": item.findtext(f"{{{SPARKLE}}}shortVersionString"),
                "build": int(item.findtext(f"{{{SPARKLE}}}version")),
                "minimum_os": item.findtext(f"{{{SPARKLE}}}minimumSystemVersion"),
                "url": enclosure.get("url"),
                "length": int(enclosure.get("length")),
                "signature": enclosure.get(f"{{{SPARKLE}}}edSignature"),
            }
        )
    return items


def add_to_appcast(text, *, version, build, minimum_os, signature, length, url, notes, date=None):
    """Adds the version at the top. Published entries are left exactly as they are, because
    installed copies depend on them."""
    existing = parse_appcast(text)
    if any(item["version"] == version for item in existing):
        raise ReleaseError(f"{version} is already in the appcast; bump MARKETING_VERSION")
    newest = max((item["build"] for item in existing), default=0)
    if int(build) <= newest:
        raise ReleaseError(
            f"build {build} must be higher than {newest}, or installed copies won't see the update"
        )
    if "]]>" in notes:
        raise ReleaseError("release notes can't contain ']]>'")
    date = date or datetime.now(timezone.utc)
    item = f"""    <item>
      <title>Version {version}</title>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{minimum_os}</sparkle:minimumSystemVersion>
      <pubDate>{format_datetime(date)}</pubDate>
      <sparkle:fullReleaseNotesLink>{REPO_URL}/releases</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{notes}]]></description>
      <enclosure
          url="{url}"
          sparkle:edSignature="{signature}"
          length="{length}"
          type="application/octet-stream" />
    </item>
"""
    head, language, rest = text.partition("</language>\n")
    if not language:
        raise ReleaseError("appcast has no <language> element")
    result = head + language + item + rest
    parsed = parse_appcast(result)
    if parsed[0]["version"] != version or parsed[1:] != existing:
        raise ReleaseError("the updated appcast doesn't match what was expected")
    return result


# --- Homebrew --------------------------------------------------------------


def homebrew_cask(version, digest):
    return f"""cask "audiorouter" do
  version "{version}"
  sha256 "{digest}"

  url "{REPO_URL}/releases/download/v#{{version}}/AudioRouter-#{{version}}.dmg",
      verified: "github.com/RaidrDev/AudioRouter/"
  name "AudioRouter"
  desc "Send each app's audio to a different output device"
  homepage "{SITE_URL}/"

  livecheck do
    url "{SITE_URL}/appcast.xml"
    strategy :sparkle, &:short_version
  end

  auto_updates true
  depends_on macos: :sonoma

  app "AudioRouter.app"

  uninstall quit: "dev.raidr.audiorouter"

  zap trash: [
    "~/Library/Caches/dev.raidr.audiorouter",
    "~/Library/HTTPStorages/dev.raidr.audiorouter",
    "~/Library/Preferences/dev.raidr.audiorouter.plist",
  ]
end
"""


# --- Commands --------------------------------------------------------------


def command_prepare(args):
    """Writes everything that goes with a DMG into its folder."""
    folder = Path(args.folder)
    info = json.loads((folder / "build-info.json").read_text())
    version = info["version"]
    if not VERSION.fullmatch(version):
        raise ReleaseError(f"not a release version: {version}")
    dmg = folder / dmg_name(version)
    digest = sha256(dmg)
    section = changelog_section((ROOT / "CHANGELOG.md").read_text(), version)
    info |= {"sha256": digest, "length": dmg.stat().st_size}
    (folder / f"{dmg.name}.sha256").write_text(f"{digest}  {dmg.name}\n")
    (folder / "release-notes.md").write_text(
        release_notes(section, version, digest, info["minimum_os"])
    )
    (folder / "audiorouter.rb").write_text(homebrew_cask(version, digest))
    (folder / "build-info.json").write_text(json.dumps(info, indent=2) + "\n")
    # Fails now, before anything is uploaded, if the version can't be added later.
    (folder / "appcast.xml").write_text(appcast_for(info, section))
    print(f"{dmg.name}: {info['length']} bytes, sha256 {digest}")


def appcast_for(info, section):
    return add_to_appcast(
        (ROOT / "site/appcast.xml").read_text(),
        version=info["version"],
        build=info["build"],
        minimum_os=info["minimum_os"],
        signature=info["signature"],
        length=info["length"],
        url=asset_url(info["version"]),
        notes=notes_html(section),
    )


def command_publish_appcast(args):
    """Offers a published release to installed copies, by updating the site's appcast."""
    folder = Path(args.folder)
    info = json.loads((folder / "build-info.json").read_text())
    if info.get("dry_run"):
        raise ReleaseError("this is a dry-run build; it can't be published")
    section = changelog_section((ROOT / "CHANGELOG.md").read_text(), info["version"])
    (ROOT / "site/appcast.xml").write_text(appcast_for(info, section))
    (ROOT / "site/download.json").write_text(
        json.dumps({"version": info["version"], "sha256": info["sha256"]}) + "\n"
    )
    print(f"site/appcast.xml now offers {info['version']}")


def site_problems(pages, item, download, dmg_path):
    """Everything on the site that disagrees with the disk image people would get."""
    actual = {"size": Path(dmg_path).stat().st_size, "sha256": sha256(dmg_path)}
    problems = []
    if download["version"] != item["version"]:
        problems.append(f"download.json is for {download['version']}, the feed offers {item['version']}")
    if item["length"] != actual["size"]:
        problems.append(f"the feed says {item['length']} bytes, the file has {actual['size']}")
    if download["sha256"] != actual["sha256"]:
        problems.append("download.json has another file's SHA-256")
    megabytes = f"{actual['size'] / 1e6:.1f}"
    for name, text in pages.items():
        expected = {
            "download link": f'href="{item["url"]}"', "version": f"{item['version']}",
            "SHA-256": actual["sha256"], "file name": f"~/Downloads/{dmg_name(item['version'])}\n",
            "size": f"{megabytes} MB" if name == "index.html" else f"{megabytes.replace('.', ',')} MB",
        }
        problems += [f"{name}: wrong or missing {what}" for what, value in expected.items() if value not in text]
        links = set(re.findall(r'href="([^"]+\.dmg)"', text))
        if links != {item["url"]}:
            problems.append(f"{name}: links to {sorted(links)}")
    return problems


def command_check_site(args):
    """Downloads the version on offer and checks the site says the truth about it."""
    site = ROOT / "site"
    item = parse_appcast((site / "appcast.xml").read_text())[0]
    with tempfile.NamedTemporaryFile(suffix=".dmg") as file:
        with urllib.request.urlopen(item["url"], timeout=60) as response:
            shutil.copyfileobj(response, file)
        file.flush()
        problems = site_problems(
            {name: (site / name).read_text() for name in ("index.html", "es/index.html")},
            item, json.loads((site / "download.json").read_text()), file.name)
    if problems:
        raise ReleaseError("; ".join(problems))
    print(f"the site, the feed and the file agree on {item['version']}: {item['url']}")


def command_list(args):
    """Published versions as tab-separated version, url, length and signature."""
    for item in parse_appcast((ROOT / "site/appcast.xml").read_text()):
        print(item["version"], item["url"], item["length"], item["signature"], sep="\t")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    for name, function in (("prepare", command_prepare), ("publish-appcast", command_publish_appcast)):
        command = commands.add_parser(name, help=function.__doc__)
        command.add_argument("folder")
        command.set_defaults(function=function)
    commands.add_parser("check-site", help=command_check_site.__doc__).set_defaults(function=command_check_site)
    commands.add_parser("list", help=command_list.__doc__).set_defaults(function=command_list)
    args = parser.parse_args()
    try:
        args.function(args)
    except (ReleaseError, FileNotFoundError) as error:
        sys.exit(f"error: {error}")


if __name__ == "__main__":
    main()
