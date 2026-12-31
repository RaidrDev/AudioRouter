import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


class RoutingFilter(unittest.TestCase):
    def test_exclusions_match_the_sources_skipped_by_routecheck(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        harness = (ROOT / "Tests/Integration/run.sh").read_text()
        ignored_paths = re.search(
            r"(?m)^ +routing:\n(?: +-[^\n]*\n)*? +- '!Sources/AudioRouter/\{([\w,]+)\}\.swift'$",
            workflow,
        )
        ignored_sources = re.search(r"grep -vE '/\(([\w|]+)\)\\\.swift\$'", harness)
        self.assertIsNotNone(ignored_paths, "Missing routing filter exclusions")
        self.assertIsNotNone(ignored_sources, "Missing RouteCheck source exclusions")
        self.assertCountEqual(
            ignored_paths[1].split(","),
            ignored_sources[1].split("|"),
            "Update the routing filter and RouteCheck source exclusions together",
        )


if __name__ == "__main__":
    unittest.main()
