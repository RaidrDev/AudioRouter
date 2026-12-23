import json
import os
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

PUBLISHED = (ROOT / "site/appcast.xml").read_text()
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
        items = r.parse_appcast(PUBLISHED)
        self.assertGreaterEqual({item["version"] for item in items}, {"0.1.0", "0.1.1", "0.2.0", "0.2.1"})
        for item in items:
            self.assertTrue(item["signature"] and item["length"] and item["url"].startswith("https://"))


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
        line = next(l for l in (ROOT / "project.yml").read_text().splitlines() if "MARKETING_VERSION" in l)
        self.assertTrue(r.changelog_section((ROOT / "CHANGELOG.md").read_text(), line.split('"')[1]))


class Prepare(unittest.TestCase):
    def test_writes_matching_files_and_never_publishes_a_dry_run(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            version = next(l for l in (ROOT / "project.yml").read_text().splitlines() if "MARKETING_VERSION" in l).split('"')[1]
            (folder / r.dmg_name(version)).write_bytes(b"disk image")
            (folder / "build-info.json").write_text(json.dumps(
                {"version": version, "build": 999, "minimum_os": "14.4", "signature": "c2ln", "dry_run": True}))
            args = type("Args", (), {"folder": name})
            r.command_prepare(args)
            digest = r.sha256(folder / r.dmg_name(version))
            for file in (f"{r.dmg_name(version)}.sha256", "release-notes.md", "audiorouter.rb", "build-info.json"):
                self.assertIn(digest, (folder / file).read_text(), file)
            self.assertEqual(r.parse_appcast((folder / "appcast.xml").read_text())[0]["length"], len(b"disk image"))
            with self.assertRaisesRegex(r.ReleaseError, "dry-run"):
                r.command_publish_appcast(args)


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
            self.assertNotIn('class="draft"', text, name)
            self.assertNotIn("noindex", text, name)
            self.assertNotIn(self.item["version"], text, name)
        self.assertIn(r.asset_url(version), files["index.html"])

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
    def test_old_download_addresses_fall_back_to_github(self):
        rewrites = json.loads((ROOT / "site/vercel.json").read_text())["rewrites"]
        self.assertEqual(rewrites[0]["source"], "/AudioRouter-0.1.0.dmg")
        self.assertIn("v:version/AudioRouter-:version.dmg", rewrites[1]["destination"])


if __name__ == "__main__":
    unittest.main()
