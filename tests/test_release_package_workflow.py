"""Regression tests for shared release-package platform-bundle & native-runner matrix."""
from __future__ import annotations

import ast
import importlib.util
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release-package.yml"
PLAN_MODULE = ROOT / "actions/publish-release/release_package_plan.py"
spec = importlib.util.spec_from_file_location("release_package_plan", PLAN_MODULE)
plan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plan)


class ReleasePackagePlanTests(unittest.TestCase):
    def test_pure_package_defaults_are_accepted(self):
        result = plan.validate_plan(
            builder_runner="ubuntu-24.04",
            test_runners='["ubuntu-24.04"]',
            platform_build_task="",
            platform_bundle_dir="",
        )
        self.assertEqual(
            result,
            {
                "builder-runner": "ubuntu-24.04",
                "test-runners": '["ubuntu-24.04"]',
                "platform-build-task": "",
                "platform-bundle-dir": "",
            },
        )

    def test_all_allowlisted_runners_and_platform_inputs_are_accepted(self):
        all_runners = list(plan.ALLOWED_RUNNERS)
        for builder in all_runners:
            with self.subTest(builder=builder):
                result = plan.validate_plan(
                    builder_runner=builder,
                    test_runners=json.dumps(all_runners),
                    platform_build_task="bundle-platform",
                    platform_bundle_dir="build/platform",
                )
                self.assertEqual(result["builder-runner"], builder)
                self.assertEqual(json.loads(result["test-runners"]), all_runners)
                self.assertEqual(result["platform-build-task"], "bundle-platform")
                self.assertEqual(result["platform-bundle-dir"], "build/platform")

    def test_runner_allowlist_rejects_unknown_empty_duplicate_and_malformed(self):
        for bad_builder in ("", "self-hosted", "ubuntu-latest", "macos-14", "windows-2022", "ubuntu-24.04 "):
            with self.subTest(bad_builder=bad_builder):
                with self.assertRaisesRegex(ValueError, "unsupported builder-runner"):
                    plan.validate_builder_runner(bad_builder)

        for bad_runners in (
            "",
            "[]",
            "{}",
            '"ubuntu-24.04"',
            "not-json",
            '["self-hosted"]',
            '["ubuntu-24.04", "ubuntu-latest"]',
            '["ubuntu-24.04", "ubuntu-24.04"]',
            '["ubuntu-24.04", 123]',
            '["ubuntu-24.04", "ubuntu-24.04-arm", "macos-15", "macos-15-intel", "windows-2025", "ubuntu-24.04"]',
        ):
            with self.subTest(bad_runners=bad_runners):
                with self.assertRaises(ValueError):
                    plan.validate_test_runners(bad_runners)

    def test_mismatched_and_unsafe_platform_inputs_are_rejected(self):
        # One without the other fails closed.
        for task, bundle_dir in (("bundle", ""), ("", "build/platform")):
            with self.subTest(task=task, bundle_dir=bundle_dir):
                with self.assertRaisesRegex(ValueError, "must be set together"):
                    plan.validate_platform_inputs(task, bundle_dir)

        # Unsafe task names.
        for bad_task in ("-bundle", "bundle; id", "bundle/sub", "a b", "bundle\nid", "../bundle"):
            with self.subTest(bad_task=bad_task):
                with self.assertRaisesRegex(ValueError, "unsafe platform-build-task"):
                    plan.validate_platform_inputs(bad_task, "build/platform")

        # Unsafe or reserved bundle directories.
        for bad_dir in (
            "/abs/path",
            "../escape",
            "build/../escape",
            "./build",
            ".",
            "build/",
            "build//platform",
            r"build\platform",
            "C:/platform",
            "build/plat form",
            "build/plat;id",
            "-build",
            "dist",
            "dist/platform",
            ".git",
            ".roc-automation/sub",
            "a/b/c/d/e/f/g/h/i",
        ):
            with self.subTest(bad_dir=bad_dir):
                with self.assertRaisesRegex(ValueError, "unsafe platform-bundle-dir"):
                    plan.validate_platform_inputs("bundle", bad_dir)

    def test_verify_test_matrix_requires_every_declared_runner_to_succeed(self):
        runners = ["ubuntu-24.04", "ubuntu-24.04-arm", "macos-15", "macos-15-intel", "windows-2025"]
        runners_json = json.dumps(runners)
        with tempfile.TemporaryDirectory() as temporary:
            results = Path(temporary) / "test-results"
            for runner in runners:
                plan.record_test_receipt(
                    results / f"result-{runner}.json",
                    runner=runner,
                    repository="owner/platform",
                    sha="a" * 40,
                    run_id="900",
                    run_attempt="2",
                    build_attempt="1",
                    version="0.2.0",
                )
            # Complete matrix succeeds even when test ran on attempt 2 for build attempt 1.
            verified = plan.verify_test_matrix(
                results,
                expected_runners_json=runners_json,
                expected_repository="owner/platform",
                expected_sha="a" * 40,
                expected_run_id="900",
                expected_build_attempt="1",
                expected_version="0.2.0",
            )
            self.assertEqual(len(verified), 5)

            # Missing or skipped runner blocks publish.
            win = results / "result-windows-2025.json"
            saved_win = win.read_bytes()
            win.unlink()
            with self.assertRaisesRegex(ValueError, "complete declared test-runners matrix"):
                plan.verify_test_matrix(
                    results,
                    expected_runners_json=runners_json,
                    expected_repository="owner/platform",
                    expected_sha="a" * 40,
                    expected_run_id="900",
                    expected_build_attempt="1",
                    expected_version="0.2.0",
                )
            win.write_bytes(saved_win)

            # Non-success outcome, wrong SHA, wrong run_id, wrong build_attempt, or wrong runner blocks publish.
            for field, bad_value in (
                ("outcome", "failure"),
                ("outcome", "skipped"),
                ("sha", "b" * 40),
                ("run_id", "901"),
                ("build_attempt", "2"),
                ("run_attempt", "0"),
                ("runner", "ubuntu-24.04"),
                ("version", "0.2.1"),
                ("repository", "other/platform"),
            ):
                with self.subTest(field=field, bad_value=bad_value):
                    doc = json.loads(saved_win)
                    doc[field] = bad_value
                    win.write_text(json.dumps(doc))
                    with self.assertRaises(ValueError):
                        plan.verify_test_matrix(
                            results,
                            expected_runners_json=runners_json,
                            expected_repository="owner/platform",
                            expected_sha="a" * 40,
                            expected_run_id="900",
                            expected_build_attempt="1",
                            expected_version="0.2.0",
                        )
            win.write_bytes(saved_win)

            # Symlink receipt is refused.
            outside = Path(temporary) / "outside.json"
            outside.write_bytes(saved_win)
            win.unlink()
            win.symlink_to(outside)
            with self.assertRaisesRegex(ValueError, "symlink"):
                plan.verify_test_matrix(
                    results,
                    expected_runners_json=runners_json,
                    expected_repository="owner/platform",
                    expected_sha="a" * 40,
                    expected_run_id="900",
                    expected_build_attempt="1",
                    expected_version="0.2.0",
                )


@unittest.skipUnless(WORKFLOW.is_file(), "workflow source is not part of the standalone artifact")
class ReleasePackageWorkflowBoundaryTests(unittest.TestCase):
    def test_pure_package_defaults_and_platform_inputs_wiring(self):
        source = WORKFLOW.read_text()
        inputs_block = source.split("    inputs:\n", 1)[1].split("    outputs:\n", 1)[0]
        self.assertNotIn("required: true", inputs_block)
        self.assertRegex(inputs_block, r"platform-build-task:[\s\S]*?default: ''")
        self.assertRegex(inputs_block, r"platform-bundle-dir:[\s\S]*?default: ''")
        self.assertRegex(inputs_block, r"builder-runner:[\s\S]*?default: ubuntu-24\.04")
        self.assertRegex(inputs_block, r"test-runners:[\s\S]*?default: '\[\"ubuntu-24\.04\"\]'")

        plan_job = source.split("\n  plan:\n", 1)[1].split("\n  build:\n", 1)[0]
        build_job = source.split("\n  build:\n", 1)[1].split("\n  test:\n", 1)[0]
        test_job = source.split("\n  test:\n", 1)[1].split("\n  publish:\n", 1)[0]
        publish_job = source.split("\n  publish:\n", 1)[1]

        # Plan runs read-only on ubuntu-24.04 before scheduling build's runner.
        self.assertIn("runs-on: ubuntu-24.04", plan_job)
        self.assertIn("permissions: {}", plan_job)
        self.assertIn("release_package_plan.py plan", plan_job)

        # Build runs on validated builder-runner, runs platform-build-task once,
        # and passes --platform-bundle only when PLATFORM_BUNDLE_DIR is set.
        self.assertIn("needs: plan", build_job)
        self.assertIn("runs-on: ${{ needs.plan.outputs.builder-runner }}", build_job)
        self.assertIn("if: needs.plan.outputs.platform-build-task != ''", build_job)
        self.assertEqual(build_job.count("--platform-bundle"), 1)
        self.assertIn('if [ -n "$PLATFORM_BUNDLE_DIR" ]; then', build_job)
        self.assertIn('"$TOOL" run release-package -- build "$VERSION" --platform-bundle "$PLATFORM_BUNDLE_DIR"', build_job)
        self.assertIn('"$TOOL" run release-package -- build "$VERSION"', build_job)
        self.assertLess(build_job.index("Build the platform host and bundle"), build_job.index("Test the examples against the working tree"))

        # Test fans out across validated test-runners with fail-fast: false,
        # downloads the exact release-candidate artifact, and never rebuilds host/bundle.
        self.assertIn("fail-fast: false", test_job)
        self.assertIn("runner: ${{ fromJSON(needs.build.outputs.test-runners) }}", test_job)
        self.assertIn("runs-on: ${{ matrix.runner }}", test_job)
        self.assertIn("name: release-candidate", test_job)
        self.assertIn('"$TOOL" run release-package -- test-archive', test_job)
        self.assertNotIn("platform-build-task", test_job)
        self.assertNotIn("--platform-bundle", test_job)
        self.assertNotIn("release-package -- build", test_job)
        self.assertIn("name: release-test-logs-${{ matrix.runner }}", test_job)
        self.assertIn("name: release-test-result-${{ matrix.runner }}", test_job)
        # No Linux-only mapfile in build or test (macOS ships bash 3.2).
        self.assertNotIn("mapfile", build_job)
        self.assertNotIn("mapfile", test_job)

        # Publish requires build and test without always(), verifies complete matrix,
        # never checks out caller repo or runs platform-build-task.
        self.assertIn("needs: [build, test]", publish_job)
        self.assertNotIn("always()", publish_job.split("steps:", 1)[0])
        self.assertIn("environment: release", publish_job)
        self.assertNotIn("platform-build-task", publish_job)
        self.assertNotIn("--platform-bundle", publish_job)
        self.assertNotIn("release-package --", publish_job)
        idx_dl_results = publish_job.index("pattern: release-test-result-*")
        idx_verify_matrix = publish_job.index("release_package_plan.py verify-matrix")
        idx_attest = publish_job.index("uses: actions/attest@")
        idx_publish = publish_job.index("uses: ./.roc-automation/actions/publish-release")
        self.assertTrue(idx_dl_results < idx_verify_matrix < idx_attest < idx_publish)

    def test_pr_dry_run_and_default_branch_dispatch_publish_gates(self):
        source = WORKFLOW.read_text()
        publish_job = source.split("\n  publish:\n", 1)[1]
        guard = re.search(r"^    if: (.+)$", publish_job, re.MULTILINE).group(1)
        expr_text = guard.replace("&&", " and ").replace("||", " or ")

        def evaluate(node):
            if isinstance(node, ast.Constant):
                return node.value
            if isinstance(node, ast.BoolOp):
                values = [evaluate(v) for v in node.values]
                return all(values) if isinstance(node.op, ast.And) else any(values)
            if isinstance(node, ast.Compare) and len(node.ops) == 1:
                left, right = evaluate(node.left), evaluate(node.comparators[0])
                if isinstance(node.ops[0], ast.Eq):
                    return left == right
                if isinstance(node.ops[0], ast.NotEq):
                    return left != right
            raise AssertionError("unsupported guard expression")

        for version, event, ref_type, ref_name in itertools.product(
            ("", "0.1.0"),
            ("pull_request", "push", "workflow_dispatch", "schedule"),
            ("branch", "tag"),
            ("main", "feature"),
        ):
            with self.subTest(version=version, event=event, ref_type=ref_type, ref_name=ref_name):
                ctx = {
                    "inputs.version": version,
                    "github.event_name": event,
                    "github.ref_type": ref_type,
                    "github.ref_name": ref_name,
                    "github.event.repository.default_branch": "main",
                }
                rendered = re.sub(r"\b(?:inputs|github)\.[A-Za-z_.-]+", lambda m: repr(ctx[m.group()]), expr_text)
                actual = evaluate(ast.parse(rendered, mode="eval").body)
                expected = bool(version) and event == "workflow_dispatch" and ref_type == "branch" and ref_name == "main"
                self.assertEqual(actual, expected)

        # Also execute the build job's request guard for PR dry-run vs non-default dispatch.
        bash = shutil.which("bash")
        if bash:
            build_job = source.split("\n  build:\n", 1)[1].split("\n  test:\n", 1)[0]
            request = build_job.split("      - id: request\n", 1)[1].split("      - uses:", 1)[0]
            script = textwrap.dedent(request.split("        run: |\n", 1)[1])
            with tempfile.TemporaryDirectory() as temporary:
                output = Path(temporary) / "out"
                # PR with empty version succeeds as dry-run 0.0.1-dryrun.
                env = dict(os.environ, VERSION="", DEFAULT_BRANCH="main", BUILD_TIMEOUT="30",
                           GITHUB_EVENT_NAME="pull_request", GITHUB_REF_TYPE="branch", GITHUB_REF_NAME="feature",
                           GITHUB_RUN_ATTEMPT="1", GITHUB_OUTPUT=str(output))
                ran = subprocess.run([bash, "-euc", script], env=env, capture_output=True, text=True)
                self.assertEqual(ran.returncode, 0, ran.stderr)
                self.assertIn("version=0.0.1-dryrun\n", output.read_text())
                # PR attempting to pass an explicit version fails closed.
                output.unlink()
                ran = subprocess.run([bash, "-euc", script], env={**env, "VERSION": "0.1.0"}, capture_output=True, text=True)
                self.assertNotEqual(ran.returncode, 0)

    def test_full_sha_pinning_and_least_privilege_permissions(self):
        source = WORKFLOW.read_text()
        for ref in re.findall(r"uses:\s+(\S+)", source):
            if not ref.startswith("./") and not ref.startswith("$/"):
                self.assertRegex(ref, r"^[^@]+@[0-9a-f]{40}$")
        before_publish, publish = source.split("\n  publish:\n", 1)
        self.assertNotIn(": write", before_publish)
        perms_block = publish.split("    permissions:\n", 1)[1].split("    steps:\n", 1)[0]
        perms = dict(re.findall(r"^\s+([a-z-]+):\s+(\S+)$", perms_block, re.MULTILINE))
        self.assertEqual(perms, {"contents": "write", "id-token": "write", "attestations": "write"})


if __name__ == "__main__":
    unittest.main()
