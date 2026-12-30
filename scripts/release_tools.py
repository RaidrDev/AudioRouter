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
import subprocess
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
from email.utils import format_datetime
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPCAST = ROOT / "site/appcast.xml"
CHANGELOG = ROOT / "CHANGELOG.md"
REPO_URL = "https://github.com/RaidrDev/AudioRouter"
SITE_URL = "https://audiorouter.raidrdev.com"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VERSION = re.compile(r"\d+\.\d+\.\d+")
# The visit counter Cloudflare adds to the pages it serves (Web Analytics). Only this tag, with
# this site's token and at the end of the body, is expected to differ from site/.
BEACON = re.compile(
    r'<script type="module" src="https://static\.cloudflareinsights\.com/beacon\.min\.js/v[0-9a-f]+" '
    r'integrity="sha512-[A-Za-z0-9+/]+={0,2}" '
    r'''data-cf-beacon='\{"version":"[0-9.]+","token":"ba28439447ee402dbc6d628ced608d70","r":1,"spa":2\}' '''
    r'crossorigin="anonymous"></script>\n(?=</body>)'
)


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


def require_date(text, version):
    """Published notes say when. `Unreleased` is only for work in progress."""
    if not re.search(rf"^## \[{re.escape(version)}\] - \d{{4}}-\d\d-\d\d$", text, re.M):
        raise ReleaseError(f"CHANGELOG.md needs a date for {version}: ## [{version}] - YYYY-MM-DD")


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


def without_version(text, version):
    """The feed as it was before that version was on offer."""
    items = re.split(r"(?=^    <item>\n)|(?<=^    </item>\n)", text, flags=re.M)
    tag = f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>"
    return "".join(item for item in items if tag not in item)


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


# --- What people already have -----------------------------------------------


def git(*arguments):
    result = subprocess.run(["git", "-C", str(ROOT), *arguments], capture_output=True, text=True)
    if result.returncode:
        raise ReleaseError(f"git {arguments[0]} failed: {result.stderr.strip()}")
    return result.stdout


def distributed():
    """Every version that ever reached people, even if it's no longer on offer.

    After going back, the feed says nothing about the version that was withdrawn, but some copies
    already updated to it. They only move on to a higher build. Git remembers: published releases
    have a tag, and the feed has its history. If that can't be read, nothing can be released."""
    git("fetch", "--quiet", "--tags", "origin", "main")
    if git("rev-parse", "--is-shallow-repository").strip() != "false":
        raise ReleaseError("this clone has no history to look for earlier versions in; run: git fetch --unshallow")
    items = []
    for tag in git("tag", "--list", "v*").split():
        settings = dict(re.findall(r'^ +(MARKETING_VERSION|CURRENT_PROJECT_VERSION): "?([\d.]+)"?', git("show", f"{tag}:project.yml"), re.M))
        if "CURRENT_PROJECT_VERSION" not in settings:
            raise ReleaseError(f"can't tell which build {tag} is")
        items.append({"version": tag[1:], "build": int(settings["CURRENT_PROJECT_VERSION"]), "where": f"tag {tag}"})
    feed = "site/appcast.xml"
    commits = git("log", "--full-history", "--format=%H", "origin/main", "HEAD", "--", feed).split()
    if not commits:
        raise ReleaseError(f"{feed} has no history to look for earlier versions in")
    for commit in commits:
        if not git("ls-tree", commit, "--", feed):
            continue  # Deleted there.
        items += [item | {"where": f"the feed in {commit[:7]}"} for item in parse_appcast(git("show", f"{commit}:{feed}"))]
    return items


def require_unused(version, build, *, signature=None, length=None):
    """With a signature, the same file as before is fine: it's being offered again."""
    for item in distributed():
        if item["version"] == version:
            if signature is None:
                raise ReleaseError(f"{version} already reached people ({item['where']}); raise MARKETING_VERSION and CURRENT_PROJECT_VERSION")
            if item["build"] != build or ("signature" in item and (item["signature"], item["length"]) != (signature, length)):
                raise ReleaseError(f"{version} already reached people as a different file ({item['where']})")
        elif item["build"] >= build:
            raise ReleaseError(
                f"build {build} must be higher than {item['build']}, which already reached people as "
                f"{item['version']} ({item['where']}); copies that have it won't see the update")


# --- Homebrew --------------------------------------------------------------


def homebrew_cask(version, digest, minimum_os):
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

  caveats <<~EOS
    AudioRouter needs macOS {minimum_os} or later. It won't open on earlier versions of Sonoma.
  EOS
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
    section = changelog_section(CHANGELOG.read_text(), version)
    info |= {"sha256": digest, "length": dmg.stat().st_size}
    (folder / f"{dmg.name}.sha256").write_text(f"{digest}  {dmg.name}\n")
    (folder / "release-notes.md").write_text(
        release_notes(section, version, digest, info["minimum_os"])
    )
    (folder / "audiorouter.rb").write_text(homebrew_cask(version, digest, info["minimum_os"]))
    (folder / "build-info.json").write_text(json.dumps(info, indent=2) + "\n")
    # Fails now, before anything is uploaded, if the version can't be added later.
    (folder / "appcast.xml").write_text(appcast_for(info, section))
    print(f"{dmg.name}: {info['length']} bytes, sha256 {digest}")


def appcast_for(info, section):
    text = APPCAST.read_text()
    if info.get("dry_run"):
        # The version in project.yml stays there after publishing it. Practising with it again
        # has to keep working.
        text = without_version(text, info["version"])
    return add_to_appcast(
        text,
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
    offered = next((i for i in parse_appcast(APPCAST.read_text()) if i["version"] == info["version"]), None)
    # Running it again, after fixing whatever failed later on, is fine if it's the same file.
    if not offered or (offered["signature"], offered["length"]) != (info["signature"], info["length"]):
        require_unused(info["version"], info["build"], signature=info["signature"], length=info["length"])
        section = changelog_section(CHANGELOG.read_text(), info["version"])
        APPCAST.write_text(appcast_for(info, section))
    (ROOT / "site/download.json").write_text(
        json.dumps({"version": info["version"], "sha256": info["sha256"]}) + "\n"
    )
    print(f"site/appcast.xml now offers {info['version']}")


def command_can_release(args):
    """Finds out before building, signing and notarizing whether the version can be published."""
    if not VERSION.fullmatch(args.version):
        raise ReleaseError(f"not a release version: {args.version}")
    text = CHANGELOG.read_text()
    changelog_section(text, args.version)
    require_date(text, args.version)
    add_to_appcast(APPCAST.read_text(), version=args.version, build=args.build, minimum_os="0",
                   signature="x", length=1, url="https://x", notes="x")
    require_unused(args.version, args.build)
    print(f"{args.version} ({args.build}) can be released")


def live_problems(feed, pages, live_feed, live_pages):
    """What people get now, against what the repository says they should."""
    problems = []
    if live_feed != feed:
        live = [item["version"] for item in parse_appcast(live_feed)]
        problems.append(f"the published feed isn't site/appcast.xml: it offers {live}")
    url = parse_appcast(live_feed)[0]["url"]
    for path, page in live_pages.items():
        if "noindex" in page:
            problems.append(f"{path} is a draft: it has noindex")
        # The first site has no links of its own: it reads them from the feed.
        links = set(re.findall(r'href="([^"]+\.dmg)"', page))
        if links and url not in links:
            problems.append(f"{path} links to {sorted(links)}, the feed offers {url}")
        # Until the version it describes is on offer, the page in the repository is a draft.
        if "noindex" not in pages[path] and BEACON.sub("", page, count=1) != pages[path]:
            problems.append(f"{path} isn't the one in site/; deploy it")
    return problems


def open_url(url, *, timeout):
    request = urllib.request.Request(url, headers={"User-Agent": "AudioRouter-release-check"})
    return urllib.request.urlopen(request, timeout=timeout)


def command_check_live(args):
    """Compares the published feed and home pages with the repository."""

    def fetch(path):
        with open_url(SITE_URL + path, timeout=30) as response:
            return response.read().decode()

    pages = {path: (ROOT / f"site{path}index.html").read_text() for path in ("/", "/es/")}
    problems = live_problems(APPCAST.read_text(), pages, fetch("/appcast.xml"), {path: fetch(path) for path in pages})
    if problems:
        raise ReleaseError("; ".join(problems))
    print(f"ok    {SITE_URL} and its feed match the repository")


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
        with open_url(item["url"], timeout=60) as response:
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
    for item in parse_appcast(APPCAST.read_text()):
        print(item["version"], item["url"], item["length"], item["signature"], sep="\t")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    for name, function in (("prepare", command_prepare), ("publish-appcast", command_publish_appcast)):
        command = commands.add_parser(name, help=function.__doc__)
        command.add_argument("folder")
        command.set_defaults(function=function)
    commands.add_parser("check-site", help=command_check_site.__doc__).set_defaults(function=command_check_site)
    command = commands.add_parser("can-release", help=command_can_release.__doc__)
    command.add_argument("version")
    command.add_argument("build", type=int)
    command.set_defaults(function=command_can_release)
    commands.add_parser("check-live", help=command_check_live.__doc__).set_defaults(function=command_check_live)
    commands.add_parser("list", help=command_list.__doc__).set_defaults(function=command_list)
    args = parser.parse_args()
    try:
        args.function(args)
    except (ReleaseError, FileNotFoundError) as error:
        sys.exit(f"error: {error}")


if __name__ == "__main__":
    main()
