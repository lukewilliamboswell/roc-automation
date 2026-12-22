"""Repository-source trust boundaries, separate from standalone utility tests."""
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless((ROOT / ".github/workflows/release-compatibility.yml").is_file(), "workflow source is not part of the standalone artifact")
class CompatibilityWorkflowSecurityTests(unittest.TestCase):
    def test_internal_components_inherit_the_consumer_pinned_revision(self):
        import re

        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        references = re.findall(r"uses:\s+(\S+)", workflow)
        self.assertEqual(references.count("$/actions/release-compatibility"), 3)
        self.assertEqual(references.count("$/actions/compatibility-report"), 1)
        action = (ROOT / "actions/release-compatibility/action.yml").read_text()
        self.assertIn("uses: $/actions/setup-blueprint", action)
        for source in (workflow, action):
            self.assertNotIn("uses: lukewilliamboswell/roc-automation/", source,
                             "an internal SHA can drift from the consumer's selected revision")
            self.assertNotIn("uses: ./", source,
                             "workspace actions can be shadowed by consumer source")
            for relative in re.findall(r"uses:\s+\$/([^\s]+)", source):
                self.assertNotIn("@", relative)
                self.assertNotIn("..", Path(relative).parts)
                self.assertTrue((ROOT / relative / "action.yml").is_file())

    def test_aggregate_finds_single_and_multiple_target_artifacts(self):
        import fnmatch

        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        aggregate = workflow.split("\n  aggregate:\n", 1)[1].split("\n  report:\n", 1)[0]
        download = aggregate.split("pattern:", 1)[1].split("      - id: aggregate", 1)[0]
        pattern = download.splitlines()[0].strip().strip("'\"")
        # The pinned action uses Minimatch brace alternatives. These fixtures
        # use its simple name globs and cardinality-dependent extraction layout.
        alternatives = pattern.strip("{}").split(",")
        for runners in (("ubuntu-24.04",), ("ubuntu-24.04", "macos-15")):
            for missing in (False, True):
                with self.subTest(runners=runners, missing=missing), tempfile.TemporaryDirectory() as temporary:
                    names = ["compatibility-selection", "unrelated-artifact"]
                    names += [f"compatibility-{runner}" for runner in runners if not missing or runner != runners[-1]]
                    selected = [name for name in names if any(fnmatch.fnmatchcase(name, glob) for glob in alternatives)]
                    self.assertNotIn("unrelated-artifact", selected)
                    for name in selected:
                        # download-artifact v8 flattens exactly one match.
                        destination = Path(temporary) if len(selected) == 1 else Path(temporary) / name
                        destination.mkdir(exist_ok=True)
                        filename = "selection.json" if name == "compatibility-selection" else "result.json"
                        (destination / filename).write_text("{}")
                    discovered = [(Path(temporary) / f"compatibility-{runner}" / "result.json").is_file()
                                  for runner in runners]
                    self.assertEqual(all(discovered), not missing)

    def test_consumer_checkout_requires_default_branch_schedule_or_dispatch(self):
        import ast

        def evaluate(node):
            if isinstance(node, ast.Constant):
                return node.value
            if isinstance(node, ast.BoolOp):
                values = [evaluate(value) for value in node.values]
                return all(values) if isinstance(node.op, ast.And) else any(values)
            if isinstance(node, ast.Compare) and len(node.ops) == 1 and isinstance(node.ops[0], ast.Eq):
                return evaluate(node.left) == evaluate(node.comparators[0])
            raise AssertionError("unsupported job-guard expression")

        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        job, kai_job = workflow.split("\n  test:\n", 1)[1].split("\n  test-kai:\n", 1)
        kai_job = kai_job.split("\n  aggregate:\n", 1)[0]
        self.assertIn("strategy: *test-strategy", kai_job)
        self.assertIn("permissions:\n      contents: read", kai_job)
        self.assertIn("- *checkout\n      - *verify-checkout\n", kai_job)
        for use_kai, matrix_job in ((False, job), (True, kai_job)):
            self.assert_test_job_guard(matrix_job, use_kai, evaluate)
        checkout = job.split("uses: actions/checkout@", 1)[1].split("      - &verify-checkout", 1)[0]
        self.assertNotRegex(checkout, r"(?m)^\s+(ref|repository):")
        self.assertIn("persist-credentials: false", checkout)
        self.assertIn('run: test "$(git rev-parse HEAD)" = "$GITHUB_SHA"', job)

    def assert_test_job_guard(self, job, use_kai, evaluate):
        import ast
        import itertools
        import re

        condition = job.split("    if: >-\n", 1)[1].split("    strategy:", 1)[0]
        condition = " ".join(condition.split()).replace("&&", " and ").replace("||", " or ")
        for event, ref_type, ref_name, ready, kai in itertools.product(
                ("schedule", "workflow_dispatch", "pull_request", "pull_request_target", "push", "workflow_run"),
                ("branch", "tag"), ("trunk", "feature"), ("true", "false", ""), (False, True)):
            with self.subTest(event=event, ref_type=ref_type, ref_name=ref_name, ready=ready, kai=kai, use_kai=use_kai):
                context = {"github.event_name": event, "github.ref_type": ref_type,
                           "github.ref_name": ref_name, "github.event.repository.default_branch": "trunk",
                           "needs.select.outputs.ready": ready, "inputs.install-kai": kai, "false": False}
                expression = re.sub(r"\b(?:github|needs|inputs)\.[A-Za-z_.-]+|\bfalse\b",
                                    lambda match: repr(context[match.group()]), condition)
                actual = evaluate(ast.parse(expression, mode="eval").body)
                expected = (event in ("schedule", "workflow_dispatch") and ref_type == "branch"
                            and ref_name == "trunk" and ready == "true" and kai == use_kai)
                self.assertEqual(actual, expected)

    def test_tooling_installation_cannot_shadow_package_compiler(self):
        import importlib.util
        from unittest.mock import patch
        source = ROOT / "actions/release-compatibility/bootstrap.py"
        spec = importlib.util.spec_from_file_location("compatibility_bootstrap", source)
        bootstrap = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(bootstrap)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            compiler = root / "setup-roc-install" / "roc_nightly-windows_x86_64-tooling"
            compiler.mkdir(parents=True)
            executable = compiler / ("roc.exe" if os.name == "nt" else "roc")
            executable.write_bytes(b"fixture")
            outputs = root / "outputs"
            with patch.dict(os.environ, {"GITHUB_WORKSPACE": str(root), "RUNNER_TEMP": str(root),
                                          "GITHUB_OUTPUT": str(outputs)}), \
                    patch.object(bootstrap.shutil, "which", return_value=str(executable)), \
                    patch.object(bootstrap.subprocess, "run") as build:
                bootstrap.main()
            values = dict(line.split("=", 1) for line in outputs.read_text().splitlines())
            directory = Path(values["directory"])
            self.assertTrue((directory / "tooling" / executable.name).is_file())
            self.assertEqual(list(root.glob("setup-roc-install/roc_nightly-*")), [])
            self.assertTrue(Path(values["archive-helper"]).is_file())
            build.assert_called_once()

    def test_bootstrap_refuses_a_compiler_setup_roc_did_not_install(self):
        import importlib.util
        from unittest.mock import patch
        source = ROOT / "actions/release-compatibility/bootstrap.py"
        spec = importlib.util.spec_from_file_location("compatibility_bootstrap", source)
        bootstrap = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(bootstrap)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            # An extracted compiler in the workspace, as roc-lang/setup-roc leaves it.
            compiler = root / "workspace" / "roc_nightly-linux_x86_64-tooling"
            compiler.mkdir(parents=True)
            executable = compiler / "roc"
            executable.write_bytes(b"fixture")
            with patch.dict(os.environ, {"GITHUB_WORKSPACE": str(root / "workspace"), "RUNNER_TEMP": str(root),
                                          "GITHUB_OUTPUT": str(root / "outputs")}), \
                    patch.object(bootstrap.shutil, "which", return_value=str(executable)), \
                    patch.object(bootstrap.subprocess, "run"):
                with self.assertRaisesRegex(RuntimeError, "unexpected tooling compiler directory"):
                    bootstrap.main()
            self.assertTrue(executable.is_file())

    def test_admitted_package_compiler_retains_the_selected_pair_and_execution_boundary(self):
        import re

        action = (ROOT / "actions/release-compatibility/action.yml").read_text()
        steps = re.split(r"(?m)^    - ", action)[1:]
        installers = [step for step in steps if "uses: $/actions/setup-roc\n" in step]
        self.assertEqual(len(installers), 2)
        tooling, package = installers
        # Controller tooling is still fixed; the new transport must not turn
        # that build into execution by a consumer-selected compiler.
        self.assertIn("version: 0.1.0", tooling)
        self.assertNotIn("inputs.roc-version", tooling)
        self.assertTrue(package.startswith("if: inputs.phase == 'test'\n"))
        self.assertIn("version: ${{ inputs.roc-version }}", package)
        self.assertNotIn("version: ''", package)
        self.assertLess(action.index(package), action.index("    - id: run\n"))

        workflow = (ROOT / ".github/workflows/release-package.yml").read_text()
        for name, selected in (
                ("Install the package compiler", "${{ steps.roc-version.outputs.tag }}"),
                ("Install the package compiler this run resolved", "${{ needs.build.outputs.roc-version }}")):
            block = workflow.split(f"      - name: {name}\n", 1)[1].split("\n      - ", 1)[0]
            self.assertIn("uses: ./.roc-automation/actions/setup-roc\n", block)
            self.assertIn("        version: " + selected, block)

    @unittest.skipIf(os.name == "nt", "the selection step runs on Linux")
    def test_release_compiler_defaults_to_the_versioned_release(self):
        workflow = (ROOT / ".github/workflows/release-package.yml").read_text()
        block = workflow.split("        name: Resolve the package compiler\n", 1)[1].split("\n      - ", 1)[0]
        script = textwrap.dedent(block.split("        run: |\n", 1)[1])
        nightly = "nightly-2026-11-18-a520eed"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            gh = root / "gh"
            gh.write_text("#!/bin/sh\ncase \"$2\" in\n"
                          "  repos/roc-lang/roc/releases/latest) echo \"$FAKE_RELEASE\" ;;\n"
                          f"  repos/roc-lang/nightlies/releases/latest) echo {nightly} ;;\n  *) exit 1 ;;\nesac\n")
            gh.chmod(0o755)

            def resolve(requested, published="0.1.0"):
                outputs = root / "outputs"
                outputs.write_text("")
                ran = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=20,
                                     env={"PATH": f"{root}{os.pathsep}{os.environ['PATH']}", "REQUESTED": requested,
                                          "FAKE_RELEASE": published, "GITHUB_OUTPUT": str(outputs)})
                return ran.returncode, outputs.read_text()

            for requested, expected in (("", "0.1.0"), ("latest-nightly", nightly), (nightly, nightly), ("0.1.0", "0.1.0")):
                with self.subTest(requested=requested):
                    self.assertEqual(resolve(requested), (0, f"tag={expected}\n"))
            for requested in ("latest", "v0.1.0", "0.1", "0.1.0-rc1", "nightly-latest", "0.1.0\nx=1"):
                with self.subTest(requested=requested):
                    self.assertEqual(resolve(requested), (1, ""))
            self.assertEqual(resolve("", published="null"), (1, ""))

    def test_report_job_has_no_consumer_execution_or_artifact_download(self):
        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        report = workflow.split("\n  report:\n", 1)[1]
        self.assertIn("issues: write", report)
        self.assertNotIn("checkout@", report)
        self.assertNotIn("download-artifact@", report)
        self.assertNotIn("run:", report)
        self.assertNotIn("setup-command:", report)
        self.assertIn("inputs.roc-version == '' && inputs.release-tag == ''", report)

    def test_report_job_proves_default_selectors_for_manual_badges(self):
        import ast
        import itertools
        import re

        def evaluate(node):
            if isinstance(node, ast.Constant):
                return node.value
            if isinstance(node, ast.BoolOp):
                values = [evaluate(value) for value in node.values]
                return all(values) if isinstance(node.op, ast.And) else any(values)
            if isinstance(node, ast.Compare) and len(node.ops) == 1 and isinstance(node.ops[0], ast.Eq):
                return evaluate(node.left) == evaluate(node.comparators[0])
            raise AssertionError("unsupported report guard")

        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        report = workflow.split("\n  report:\n", 1)[1]
        self.assertIn("name: Track release compatibility", report)
        guard = re.search(r"^    if: (.+)$", report, re.MULTILINE).group(1)
        guard = guard.replace("always()", "True").replace("&&", " and ").replace("||", " or ")
        for enabled, requested, release, outcome in itertools.product(
                (False, True), ("", "nightly-old", "latest-nightly", "0.1.0"), ("", "old-release"), ("success", "failure", "none")):
            with self.subTest(enabled=enabled, requested=requested, release=release, outcome=outcome):
                context = {"inputs.report-issue": enabled, "inputs.roc-version": requested,
                           "inputs.release-tag": release, "needs.aggregate.outputs.report": outcome}
                expression = re.sub(r"\b(?:inputs|needs)\.[A-Za-z_.-]+",
                                    lambda match: repr(context[match.group()]), guard)
                self.assertEqual(evaluate(ast.parse(expression, mode="eval").body),
                                 enabled and not requested and not release and outcome in ("success", "failure"))

    def test_every_remote_reference_is_immutable_and_only_report_can_write(self):
        import re
        workflow = (ROOT / ".github/workflows/release-compatibility.yml").read_text()
        action = (ROOT / "actions/release-compatibility/action.yml").read_text()
        for source in (workflow, action):
            for reference in re.findall(r"uses:\s+(\S+)", source):
                if not reference.startswith("$/"):
                    self.assertRegex(reference, r"^[^@]+@[0-9a-f]{40}$")
        unprivileged = workflow.split("\n  report:\n", 1)[0]
        self.assertNotIn(": write", unprivileged)
        self.assertNotIn("pull-requests:", workflow)
        self.assertNotIn("statuses:", workflow)
        self.assertIn("persist-credentials: false", workflow)
        self.assertIn("fail-fast: false", workflow)


if __name__ == "__main__":
    unittest.main()
