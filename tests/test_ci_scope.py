"""Keep path-filtered CI honest: a filter must cover everything its jobs use."""
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
FILTERED = ("blueprint-adoption", "compatibility-consumer-smoke", "compatibility-tests", "installers", "release-tools", "sbom", "utilities")
REFERENCE = re.compile(r"(?<![\w./-])(?:\./|\$/)?((?:actions|examples|scripts|tests|tools)/[\w./-]*[\w-])")
DISCOVERED = re.compile(r"discover -s ([\w/-]+) -p ([\w.]+)")


def patterns(workflow):
    block = re.search(r"  pull_request:\n    paths:\n((?:      - '[^']+'\n)+)", workflow)
    return re.findall(r"'([^']+)'", block[1]) if block else []


def matches(pattern, path):
    expression = re.escape(pattern).replace(r"\*\*", ".*").replace(r"\*", "[^/]*")
    return re.fullmatch(expression, path) is not None


def used(text, tracked, seen=()):
    """Tracked files named by the text, following local actions into theirs."""
    names = set(REFERENCE.findall(text)) | {f"{directory}/{name}" for directory, name in DISCOVERED.findall(text)}
    found = set()
    for name in names:
        found |= {path for path in tracked if path == name or path.startswith(name + "/")}
        action = ROOT / name / "action.yml"
        if action.is_file() and name not in seen:
            found |= used(action.read_text(), tracked, (*seen, name))
    return found


class ContinuousIntegrationScopeTests(unittest.TestCase):
    def test_required_checks_run_on_every_pull_request(self):
        # GitHub leaves a required check pending when its workflow is filtered out.
        source = (WORKFLOWS / "ci.yml").read_text()
        self.assertIn("\n  pull_request:\n  push:\n", source)
        for job in ("controller-tests", "workflow-lint"):
            self.assertIn(f"\n  {job}:\n", source)
        self.assertNotIn("paths", (WORKFLOWS / "codeql.yml").read_text())

    def test_filters_cover_every_file_their_jobs_use(self):
        tracked = subprocess.run(["git", "ls-files"], cwd=ROOT, check=True, capture_output=True, text=True).stdout.splitlines()
        for name in FILTERED:
            source = (WORKFLOWS / f"{name}.yml").read_text()
            filters = patterns(source)
            self.assertTrue(filters, name)
            needed = used(source.split("\njobs:\n", 1)[1], tracked) | {f".github/workflows/{name}.yml"}
            missed = sorted(path for path in needed if not any(matches(item, path) for item in filters))
            self.assertEqual(missed, [], f"{name}.yml runs these files but does not run when they change")

    def test_filtered_workflows_also_run_weekly_and_cancel_superseded_runs(self):
        for name in FILTERED:
            source = (WORKFLOWS / f"{name}.yml").read_text()
            triggers = source.split("\njobs:\n", 1)[0]
            self.assertRegex(triggers, r"\n  schedule:\n    - cron: '\d+ \d+ \* \* 1'\n", name)
            self.assertIn("\n  workflow_dispatch:", triggers, name)
            self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", triggers, name)

    def test_every_filter_names_something_that_exists(self):
        tracked = subprocess.run(["git", "ls-files"], cwd=ROOT, check=True, capture_output=True, text=True).stdout.splitlines()
        for name in FILTERED:
            for item in patterns((WORKFLOWS / f"{name}.yml").read_text()):
                self.assertTrue(any(matches(item, path) for path in tracked), f"{name}.yml: {item}")


if __name__ == "__main__":
    unittest.main()
