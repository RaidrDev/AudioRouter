import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release_tools as r  # noqa: E402

# A copy that never changes. The real feed grows with every release, and a test that depends on
# what's in it turns red the day a version is published.
PUBLISHED = (Path(__file__).parent / "appcast-0.2.1.xml").read_text()
VERSION = next(line for line in (ROOT / "project.yml").read_text().splitlines() if "MARKETING_VERSION" in line).split('"')[1]
NEW = dict(version="9.0.0", build=900, minimum_os="14.4", signature="c2ln", length=5,
           url=r.asset_url("9.0.0"), notes="<p>Hi</p>", date=datetime(2027, 1, 2, tzinfo=timezone.utc))


class Appcast(unittest.TestCase):
    def test_published_entries_stay_untouched(self):
        updated = r.add_to_appcast(PUBLISHED, **NEW)
        head, tail = PUBLISHED.split("</language>\n")
        self.assertTrue(updated.startswith(head))
        self.assertTrue(updated.endswith(tail))
        self.assertEqual(r.parse_appcast(updated)[1:], r.parse_appcast(PUBLISHED))

    def test_new_version_comes_first(self):
        first = r.parse_appcast(r.add_to_appcast(PUBLISHED, **NEW))[0]
        self.assertEqual((first["version"], first["build"], first["length"]), ("9.0.0", 900, 5))
        self.assertEqual(first["url"], "https://github.com/RaidrDev/AudioRouter/releases/download/v9.0.0/AudioRouter-9.0.0.dmg")

    def test_repeated_version_is_rejected(self):
        with self.assertRaisesRegex(r.ReleaseError, "already"):
            r.add_to_appcast(PUBLISHED, **{**NEW, "version": "0.2.1"})

    def test_build_number_must_grow(self):
        newest = max(item["build"] for item in r.parse_appcast(PUBLISHED))
        with self.assertRaisesRegex(r.ReleaseError, "higher"):
            r.add_to_appcast(PUBLISHED, **{**NEW, "build": newest})

    def test_every_published_version_has_what_sparkle_needs(self):
        items = r.parse_appcast(r.APPCAST.read_text())
        self.assertGreaterEqual({item["version"] for item in items}, {"0.1.0", "0.1.1", "0.2.0", "0.2.1"})
        for item in items:
            self.assertTrue(item["signature"] and item["length"] and item["url"].startswith("https://"))

    def test_taking_a_version_out_leaves_the_rest_as_it_was(self):
        self.assertEqual(r.without_version(r.add_to_appcast(PUBLISHED, **NEW), "9.0.0"), PUBLISHED)
        self.assertEqual(r.without_version(PUBLISHED, "9.0.0"), PUBLISHED)
        middle = [i["version"] for i in r.parse_appcast(r.without_version(PUBLISHED, "0.2.0"))]
        self.assertEqual(middle, ["0.2.1", "0.1.1", "0.1.0"])


class Changelog(unittest.TestCase):
    TEXT = "# Changelog\n\n## [1.1.0] - 2027-01-01\n\n### Fixed\n\n- One\n  more\n- Two\n\n## [1.0.0] - 2026-01-01\n\nFirst.\n"

    def test_takes_only_that_version(self):
        self.assertEqual(r.changelog_section(self.TEXT, "1.0.0"), "First.")
        self.assertNotIn("First", r.changelog_section(self.TEXT, "1.1.0"))

    def test_missing_version_is_an_error(self):
        for version in ("1.0", "2.0.0"):
            with self.assertRaises(r.ReleaseError):
                r.changelog_section(self.TEXT, version)

    def test_html(self):
        self.assertEqual(r.notes_html(r.changelog_section(self.TEXT, "1.1.0")), "<h3>Fixed</h3>\n<ul><li>One more</li><li>Two</li></ul>")
        self.assertEqual(r.notes_html("a <b> & `c`\nd [e](https://f.g)"), '<p>a &lt;b&gt; &amp; <code>c</code> d <a href="https://f.g">e</a></p>')

    def test_the_version_being_built_has_notes(self):
        self.assertTrue(r.changelog_section(r.CHANGELOG.read_text(), VERSION))

    def test_only_dated_versions_can_be_released(self):
        r.require_date(self.TEXT, "1.1.0")
        for text in ("## [1.1.0] - Unreleased\n", "## [1.1.0]\n", "## [1.1.0] - soon 2027-01-01\n"):
            with self.assertRaisesRegex(r.ReleaseError, "date"):
                r.require_date(text, "1.1.0")


class Publishing(unittest.TestCase):
    """Goes through releases against a copy of the feed, before and after each one is on offer."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "site").mkdir()
        (self.root / "site/appcast.xml").write_text(PUBLISHED)
        (self.root / "CHANGELOG.md").write_text("".join(
            f"## [{version}] - {date}\n\n- Notes\n\n"
            for version, date in (("0.4.0", "Unreleased"), ("0.3.1", "2027-02-01"), ("0.3.0", "2027-01-01"))))
        for name, value in (("ROOT", self.root), ("APPCAST", self.root / "site/appcast.xml"), ("CHANGELOG", self.root / "CHANGELOG.md")):
            patch = mock.patch.object(r, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        # A repository of its own, with an origin, and none of this computer's Git settings.
        environment = {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
        environment |= {f"GIT_{who}_{what}": "test@example.com" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")}
        patch = mock.patch.dict(os.environ, environment)
        patch.start()
        self.addCleanup(patch.stop)
        self.origin = Path(folder.name, "origin.git")
        self.git("init", "--quiet", "--initial-branch=main")
        self.git("init", "--quiet", "--bare", "--initial-branch=main", str(self.origin))
        self.git("remote", "add", "origin", str(self.origin))
        self.push("0.2.1", 4)

    def git(self, *arguments, root=None):
        subprocess.run(["git", "-C", str(root or self.root), *arguments], check=True, capture_output=True)

    def push(self, version, build, tag=False):
        """Merges the site as it is now, with the project at that version."""
        (self.root / "project.yml").write_text(f'      base:\n        MARKETING_VERSION: "{version}"\n        CURRENT_PROJECT_VERSION: "{build}"\n')
        self.git("add", "project.yml", "site")
        self.git("commit", "--quiet", "--allow-empty", "-m", version)
        if tag:
            self.git("tag", f"v{version}")
            self.git("push", "--quiet", "origin", f"v{version}")
        self.git("push", "--quiet", "origin", "main")

    def check(self, version, build):
        r.command_can_release(type("Args", (), {"version": version, "build": build}))

    def built(self, version, build, dry_run, content=b"disk image"):
        folder = self.root / f"{version}-{dry_run}-{len(content)}"
        folder.mkdir(exist_ok=True)
        (folder / r.dmg_name(version)).write_bytes(content)
        (folder / "build-info.json").write_text(json.dumps(
            {"version": version, "build": build, "minimum_os": "14.4", "signature": "c2ln", "dry_run": dry_run}))
        args = type("Args", (), {"folder": folder})
        r.command_prepare(args)
        return args

    def offered(self):
        return [item["version"] for item in r.parse_appcast(r.APPCAST.read_text())]

    def test_writes_matching_files_and_never_publishes_a_dry_run(self):
        args = self.built("0.3.0", 5, dry_run=True)
        digest = r.sha256(args.folder / r.dmg_name("0.3.0"))
        for file in (f"{r.dmg_name('0.3.0')}.sha256", "release-notes.md", "audiorouter.rb", "build-info.json"):
            self.assertIn(digest, (args.folder / file).read_text(), file)
        self.assertIn("macOS 14.4", (args.folder / "audiorouter.rb").read_text())
        self.assertEqual(r.parse_appcast((args.folder / "appcast.xml").read_text())[0]["length"], len(b"disk image"))
        with self.assertRaisesRegex(r.ReleaseError, "dry-run"):
            r.command_publish_appcast(args)
        self.assertEqual(r.APPCAST.read_text(), PUBLISHED)

    def test_dry_run_keeps_working_after_publishing(self):
        self.built("0.3.0", 5, dry_run=True)
        r.command_publish_appcast(self.built("0.3.0", 5, dry_run=False))
        self.built("0.3.0", 5, dry_run=True)
        self.built("0.3.1", 6, dry_run=True)  # A hotfix.
        r.command_publish_appcast(self.built("0.3.1", 6, dry_run=False))
        self.built("0.3.1", 6, dry_run=True)
        self.assertEqual(self.offered(), ["0.3.1", "0.3.0", "0.2.1", "0.2.0", "0.1.1", "0.1.0"])

    def test_offering_it_can_be_repeated_but_only_with_the_same_file(self):
        args = self.built("0.3.0", 5, dry_run=False)
        r.command_publish_appcast(args)
        once = r.APPCAST.read_text()
        r.command_publish_appcast(args)
        self.assertEqual(r.APPCAST.read_text(), once)
        (args.folder / "build-info.json").write_text(json.dumps(
            json.loads((args.folder / "build-info.json").read_text()) | {"signature": "b3RoZXI="}))
        with self.assertRaisesRegex(r.ReleaseError, "already"):
            r.command_publish_appcast(args)
        self.assertEqual(r.APPCAST.read_text(), once)

    def test_problems_are_found_before_building(self):
        self.check("0.3.0", 5)
        for version, build, problem in (("0.3.0", 4, "higher"), ("0.4.0", 7, "date"), ("0.5.0", 8, "no notes"), ("0.3", 5, "not a release")):
            with self.assertRaisesRegex(r.ReleaseError, problem):
                self.check(version, build)

    def withdraw(self, version, build, tag):
        """Offers a version and goes back, as docs/RELEASING.md says."""
        args = self.built(version, build, dry_run=False)
        self.push(version, build, tag=tag)
        r.command_publish_appcast(args)
        self.push(version, build)
        self.git("revert", "--no-edit", "HEAD")
        self.git("push", "--quiet", "origin", "main")
        self.assertEqual(r.APPCAST.read_text(), PUBLISHED)
        return args

    def test_a_withdrawn_build_is_never_used_again(self):
        for tag in (True, False):
            with self.subTest(tag=tag):
                self.setUp()
                self.withdraw("0.3.0", 5, tag=tag)
                with self.assertRaisesRegex(r.ReleaseError, "build 5 must be higher than 5.*as 0.3.0"):
                    self.check("0.3.1", 5)
                with self.assertRaisesRegex(r.ReleaseError, "0.3.0 already reached people"):
                    self.check("0.3.0", 6)
                self.check("0.3.1", 6)
                # Not even if it was built by hand, skipping the check above.
                fix = self.built("0.3.1", 5, dry_run=False, content=b"the fix")
                with self.assertRaisesRegex(r.ReleaseError, "as 0.3.0"):
                    r.command_publish_appcast(fix)
                self.assertEqual(r.APPCAST.read_text(), PUBLISHED)
                r.command_publish_appcast(self.built("0.3.1", 6, dry_run=False, content=b"the fix"))
                self.assertEqual(self.offered()[:2], ["0.3.1", "0.2.1"])

    def test_a_release_that_was_never_offered_counts_too(self):
        self.push("0.3.0", 5, tag=True)
        # Published from another computer: this one hasn't heard of it.
        self.git("tag", "--delete", "v0.3.0")
        with self.assertRaisesRegex(r.ReleaseError, "tag v0.3.0"):
            self.check("0.3.1", 5)
        self.check("0.3.1", 6)

    def test_a_withdrawn_version_can_be_offered_again_if_nothing_changed(self):
        args = self.withdraw("0.3.0", 5, tag=True)
        r.command_publish_appcast(args)
        self.assertEqual(self.offered()[0], "0.3.0")
        r.APPCAST.write_text(PUBLISHED)
        with self.assertRaisesRegex(r.ReleaseError, "different file"):
            r.command_publish_appcast(self.built("0.3.0", 5, dry_run=False, content=b"built again"))

    def test_nothing_is_released_without_knowing_what_was_before(self):
        copy = self.root / "shallow"
        self.push("0.2.1", 4)
        self.git("clone", "--quiet", "--depth=1", self.origin.as_uri(), str(copy))
        with mock.patch.object(r, "ROOT", copy), self.assertRaisesRegex(r.ReleaseError, "no history"):
            self.check("0.3.0", 5)
        self.git("remote", "set-url", "origin", str(self.root / "nowhere"))
        with self.assertRaisesRegex(r.ReleaseError, "git fetch failed"):
            self.check("0.3.0", 5)
        self.git("remote", "set-url", "origin", str(self.origin))
        with mock.patch.object(r, "ROOT", self.root / "0.3.0-False"), self.assertRaisesRegex(r.ReleaseError, "no history"):
            (self.root / "0.3.0-False").mkdir()
            self.check("0.3.0", 5)
        self.built("0.3.0", 5, dry_run=True)  # Practising doesn't need the network.

    def test_the_published_site_is_compared_with_the_repository(self):
        page = '<a href="https://audiorouter-app.vercel.app/AudioRouter-0.2.1.dmg">'
        draft = page + '<meta name="robots" content="noindex">'
        updated = r.add_to_appcast(PUBLISHED, **NEW)

        def problems(repo_page, live_page, feed=PUBLISHED, live=PUBLISHED):
            return r.live_problems(feed, {"/": repo_page}, live, {"/": live_page})
        self.assertEqual(problems(page, page), [])
        self.assertEqual(problems(page, "the first site"), ["/ isn't the one in site/; deploy it"])
        self.assertEqual(problems(draft, page), [], "the site before offering what the repository describes")
        self.assertIn("noindex", problems(draft, draft)[0])
        self.assertIn("feed", problems(page, page, feed=updated)[0], "committed but not deployed")
        self.assertIn("9.0.0", problems(page, page, feed=updated, live=updated)[0], "the page offers an older one")

    def test_only_the_cloudflare_beacon_may_differ(self):
        beacon = (
            '<script type="module" src="https://static.cloudflareinsights.com/beacon.min.js/vce701823e78c43" '
            'integrity="sha512-UKNk8Gbx+kAB/w==" data-cf-beacon=\'{"version":"2024.11.0",'
            '"token":"ba28439447ee402dbc6d628ced608d70","r":1,"spa":2}\' crossorigin="anonymous"></script>\n'
        )
        page = f'<body>\n<a href="{r.parse_appcast(PUBLISHED)[0]["url"]}">Download</a>\n</body>\n'

        def problems(live_page):
            return r.live_problems(PUBLISHED, {"/": page}, PUBLISHED, {"/": live_page})

        def served(tag, text=page):
            return text.replace("</body>", tag + "</body>")

        self.assertEqual(problems(served(beacon)), [])
        differences = {
            "another host": served(beacon.replace("static.cloudflareinsights.com", "example.com")),
            "another file": served(beacon.replace("beacon.min.js", "other.js")),
            "another token": served(beacon.replace("ba2843", "000000")),
            "an extra attribute": served(beacon.replace("<script ", "<script async ")),
            "code inside": served(beacon.replace("></script>", ">alert(1)</script>")),
            "twice": served(beacon + beacon),
            "another script too": served("<script></script>\n" + beacon),
            "elsewhere": page.replace("<body>\n", "<body>\n" + beacon),
            "other text too": served(beacon, page.replace("Download", "Get it")),
        }
        for name, live_page in differences.items():
            with self.subTest(name):
                self.assertEqual(problems(live_page), ["/ isn't the one in site/; deploy it"])


class Script(unittest.TestCase):
    """release.sh, with a codesign that says a lot, like the real one with a real app."""

    def run_function(self, call, output, status=0):
        with tempfile.TemporaryDirectory() as folder:
            tool = Path(folder, "codesign")
            # More than a pipe holds, so it dies if nobody reads until the end.
            tool.write_text(f"#!/usr/bin/perl\nprint '{output}', qq(\\n), qq(Sealed Resources\\n) x 20000;\nexit {status};\n")
            tool.chmod(0o755)
            return subprocess.run(["/bin/bash", "-c", f'source ./release.sh; PATH="{folder}:$PATH"; {call} some.app'],
                                  cwd=ROOT, capture_output=True, text=True).returncode

    def test_a_good_signature_is_always_accepted(self):
        for _ in range(5):
            self.assertEqual(self.run_function("is_signed_by_us", "TeamIdentifier=WV8SAHT65Z"), 0)
            self.assertEqual(self.run_function("has_entitlements", "com.apple.security.device.audio-input"), 0)

    def test_others_are_not(self):
        self.assertNotEqual(self.run_function("is_signed_by_us", "TeamIdentifier=not set"), 0)
        self.assertNotEqual(self.run_function("is_signed_by_us", "TeamIdentifier=WV8SAHT65Z", status=1), 0)
        self.assertNotEqual(self.run_function("has_entitlements", "nothing"), 0)

    def test_settings_are_read_from_the_project(self):
        shown = subprocess.run(["/bin/bash", "-c", "source ./release.sh; echo $VERSION $(project_setting exactVersion) $(project_setting MACOSX_DEPLOYMENT_TARGET)"],
                               cwd=ROOT, capture_output=True, text=True).stdout.split()
        self.assertEqual(shown[0], VERSION)
        self.assertEqual(len(shown), 3)


class Site(unittest.TestCase):
    """The pages must never offer one version while describing another."""

    def setUp(self):
        sys.path.insert(0, str(ROOT / "site-src"))
        import build
        self.build = build
        self.item = r.parse_appcast(PUBLISHED)[0]
        self.guard = json.loads((ROOT / "site/vercel.json").read_text())["buildCommand"]

    def deploys(self, state, environment):
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "release.json").write_text(state)
            return subprocess.run(["sh", "-c", self.guard], cwd=folder, capture_output=True,
                                  env={"PATH": os.environ["PATH"], "VERCEL_ENV": environment}).returncode == 0

    def test_draft_until_the_described_version_is_on_offer(self):
        older = self.item | {"version": "0.2.9", "sha256": "0" * 64}
        with mock.patch.object(self.build, "release", return_value=older):
            files = self.build.build()
        self.assertIn('class="draft"', files["index.html"])
        self.assertIn("noindex", files["es/ayuda/index.html"])
        self.assertTrue(self.deploys(files["release.json"], "preview"))
        self.assertFalse(self.deploys(files["release.json"], "production"))

    def test_publishing_it_updates_every_mention(self):
        version = self.build.DESCRIBES
        newer = self.item | {"version": version, "sha256": "ab" * 32, "url": r.asset_url(version)}
        with mock.patch.object(self.build, "release", return_value=newer):
            files = self.build.build()
        self.assertTrue(self.deploys(files["release.json"], "production"))
        for name, text in files.items():
            if name == "_redirects":
                continue  # Keeps the old download addresses of every published version.
            self.assertNotIn('class="draft"', text, name)
            self.assertNotIn("noindex", text, name)
            self.assertNotIn(self.item["version"], text, name)
        self.assertIn(r.asset_url(version), files["index.html"])

    def test_readme_only_links_to_pages_that_are_online(self):
        readme = (ROOT / "README.md").read_text()
        older = self.item | {"version": "0.2.9"}
        newer = self.item | {"version": self.build.DESCRIBES}
        page = re.compile(r"\]\(https://audiorouter\.raidrdev\.com/(help|privacy|es/ayuda|es/privacidad)/[^)]*\)(?!-->)")
        draft, ready = self.build.readme(readme, older), self.build.readme(readme, newer)
        self.assertNotRegex(draft, page)
        self.assertIn("0.2.9", draft)
        self.assertRegex(ready, page)
        self.assertNotIn("<!--[-->", ready)
        self.assertNotIn("isn't out yet", ready)
        self.assertEqual(self.build.readme(ready, older), draft)
        self.assertEqual(self.build.readme(draft, older), draft)

    def test_download_redirects_include_new_and_historical_versions(self):
        with tempfile.TemporaryDirectory() as folder:
            site = Path(folder)
            (site / "appcast.xml").write_text(r.add_to_appcast(PUBLISHED, **NEW))
            with mock.patch.object(self.build, "SITE", site):
                redirects = self.build.legacy_download_redirects().splitlines()
        self.assertEqual(redirects[0], f"/AudioRouter-9.0.0.dmg {NEW['url']} 301")
        self.assertEqual(len(redirects), 5)
        self.assertIn(f"/AudioRouter-0.2.1.dmg {r.asset_url('0.2.1')} 301", redirects)
        self.assertEqual(redirects[-1], (
            f"/AudioRouter-0.1.0.dmg {r.REPO_URL}/releases/download/v0.1.1/AudioRouter-0.1.0.dmg 301"
        ))

    def test_mismatches_with_the_real_file_are_found(self):
        with tempfile.NamedTemporaryFile() as file:
            file.write(b"x" * 2_000_000)
            file.flush()
            digest = r.sha256(file.name)
            item = self.item | {"length": 2_000_000}
            with mock.patch.object(self.build, "release", return_value=item | {"sha256": digest}):
                files = self.build.build()
            pages = {name: files[name] for name in ("index.html", "es/index.html")}
            download = {"version": item["version"], "sha256": digest}
            self.assertEqual(r.site_problems(pages, item, download, file.name), [])
            self.assertTrue(r.site_problems(pages, item | {"length": 1}, download, file.name))
            self.assertTrue(r.site_problems(pages, item, download | {"sha256": "0" * 64}, file.name))
            self.assertTrue(r.site_problems(pages, item, download | {"version": "0.1.0"}, file.name))
            newer = item | {"version": "9.0.0", "url": r.asset_url("9.0.0")}
            self.assertTrue(r.site_problems(pages, newer, download | {"version": "9.0.0"}, file.name))


class Links(unittest.TestCase):
    def test_release_checks_send_a_user_agent(self):
        url = r.SITE_URL + "/appcast.xml"
        with mock.patch.object(r.urllib.request, "urlopen") as urlopen:
            self.assertIs(r.open_url(url, timeout=30), urlopen.return_value)
        request = urlopen.call_args.args[0]
        self.assertEqual(request.full_url, url)
        self.assertEqual(request.get_header("User-agent"), "AudioRouter-release-check")

    def test_the_old_domain_redirects_permanently_to_cloudflare(self):
        config = json.loads((ROOT / "site/vercel.json").read_text())
        self.assertEqual(config["redirects"], [
            {
                "source": "/(.*)",
                "destination": "https://audiorouter.raidrdev.com/$1",
                "statusCode": 301,
            }
        ])
        self.assertNotIn("rewrites", config)
        self.assertNotIn("trailingSlash", config)


if __name__ == "__main__":
    unittest.main()
