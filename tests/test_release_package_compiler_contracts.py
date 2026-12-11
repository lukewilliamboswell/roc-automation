"""End-to-end CLI tests for `release-package check-compiler-contracts` (#118)."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


BINARY = os.environ.get("ROC_RELEASE_PACKAGE_BINARY")
REAL_ROC = os.environ.get("ROC_REAL_COMPILER") or shutil.which("roc")


@unittest.skipUnless(BINARY, "set ROC_RELEASE_PACKAGE_BINARY to test compiler contracts")
class CompilerContractsCliTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.invocations_log = self.root / "invocations.log"
        self.compiler = self.write_fake_compiler()
        self.env = {
            **os.environ,
            "RP_COMPILER": str(self.compiler),
            "RP_CASE_TIMEOUT_MS": "10000",
            "GH_TOKEN": "should-be-cleared",
            "GITHUB_TOKEN": "should-be-cleared",
            "XDG_CACHE_HOME": str(self.root / "cache"),
            "FAKE_INVOCATIONS_LOG": str(self.invocations_log),
        }

    def write_fake_compiler(self):
        script = self.bin / "fake-roc"
        source = f"""#!{sys.executable}
import json, os, signal, sys, time
from pathlib import Path

assert not os.environ.get("GH_TOKEN"), "GH_TOKEN must be cleared"
assert not os.environ.get("GITHUB_TOKEN"), "GITHUB_TOKEN must be cleared"
assert os.environ.get("NO_COLOR") == "1", "NO_COLOR must be 1"

log = Path(os.environ["FAKE_INVOCATIONS_LOG"])
with log.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(sys.argv[1:]) + "\\n")

if sys.argv[1] == "version":
    print("Roc compiler version nightly-2026-10-09-fake")
    sys.exit(0)

assert sys.argv[1] == "check", sys.argv
assert sys.argv[2] == "--no-cache", sys.argv
target = sys.argv[3]
behaviors = json.loads(os.environ.get("FAKE_BEHAVIORS", "{{}}"))
entry = behaviors.get(target, {{}})
action = entry.get("action", "exit")
stdout_text = entry.get("stdout", "")
stderr_text = entry.get("stderr", "")
if stdout_text:
    sys.stdout.write(stdout_text)
    sys.stdout.flush()
if stderr_text:
    sys.stderr.write(stderr_text)
    sys.stderr.flush()
if action == "sleep":
    time.sleep(float(entry.get("seconds", 2.0)))
    sys.exit(int(entry.get("code", 1)))
if action == "flood":
    # Exceed the 10 MB output limit even while emitting requested text first.
    chunk = "X" * (1024 * 1024)
    for _ in range(12):
        sys.stdout.write(chunk)
        sys.stdout.flush()
    sys.exit(1)
if action == "signal":
    os.kill(os.getpid(), signal.SIGKILL)
sys.exit(int(entry.get("code", 0)))
"""
        script.write_text(source, encoding="utf-8")
        script.chmod(0o755)
        return script

    def write_fixture(self, rel_path, content):
        full = self.root / rel_path
        full.parent.mkdir(parents=True, exist_ok=True)
        full.write_text(content, encoding="utf-8")
        return full

    def write_spec(self, spec, name="tests/contracts.json"):
        full = self.root / name
        full.parent.mkdir(parents=True, exist_ok=True)
        full.write_text(json.dumps(spec), encoding="utf-8")
        return full

    def run_contracts(self, *args, behaviors=None, extra_env=None):
        env = dict(self.env)
        if behaviors is not None:
            env["FAKE_BEHAVIORS"] = json.dumps(behaviors)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [BINARY, "check-compiler-contracts", *args],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
        )

    def invocations(self):
        if not self.invocations_log.exists():
            return []
        return [json.loads(line) for line in self.invocations_log.read_text(encoding="utf-8").splitlines() if line]

    def test_shared_and_paired_controls_pass_with_preserved_diagnostics(self):
        self.write_fixture("contracts/shared_ok.roc", "# shared control\n")
        self.write_fixture("contracts/paired_ok.roc", "# paired control\n")
        self.write_fixture("contracts/bad_type.roc", "# bad type\n")
        self.write_fixture("contracts/bad_arity.roc", "# bad arity\n")
        self.write_fixture("contracts/bad_private.roc", "# bad private\n")
        spec = self.write_spec({
            "schema_version": 1,
            "controls": [
                {"name": "shared-ok", "path": "contracts/shared_ok.roc"},
                {"name": "paired-ok", "path": "contracts/paired_ok.roc"},
            ],
            "cases": [
                {
                    "name": "reject-type",
                    "path": "contracts/bad_type.roc",
                    "control": "shared-ok",
                    "required_diagnostics": ["1 error and 0 warnings", "TYPE MISMATCH"],
                },
                {
                    "name": "reject-arity",
                    "path": "contracts/bad_arity.roc",
                    "control": "shared-ok",
                    "required_diagnostics": ["1 error and 0 warnings", "TOO MANY ARGS"],
                },
                {
                    "name": "reject-private",
                    "path": "contracts/bad_private.roc",
                    "control": "paired-ok",
                    "expected_exit": 3,
                    "required_diagnostics": ["PRIVATE VALUE"],
                },
            ],
        })
        behaviors = {
            "contracts/shared_ok.roc": {"code": 0, "stdout": "0 errors and 0 warnings\n"},
            "contracts/paired_ok.roc": {"code": 0, "stdout": "0 errors and 0 warnings\n"},
            "contracts/bad_type.roc": {
                "code": 1,
                "stdout": "1 error and 0 warnings\n",
                "stderr": "TYPE MISMATCH ::error::raw-marker\n",
            },
            "contracts/bad_arity.roc": {"code": 1, "stderr": "TOO MANY ARGS\n1 error and 0 warnings\n"},
            "contracts/bad_private.roc": {"code": 3, "stderr": "PRIVATE VALUE\n"},
        }
        ran = self.run_contracts(str(spec), "--output", "out/contracts", behaviors=behaviors)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertNotIn("::error::", ran.stdout)

        # Shared control ran ONCE even though two cases referenced it.
        check_targets = [argv[2] for argv in self.invocations() if argv[0] == "check"]
        self.assertEqual(
            check_targets,
            [
                "contracts/shared_ok.roc",
                "contracts/paired_ok.roc",
                "contracts/bad_type.roc",
                "contracts/bad_arity.roc",
                "contracts/bad_private.roc",
            ],
        )

        out = self.root / "out/contracts"
        report = json.loads((out / "report.json").read_text(encoding="utf-8"))
        self.assertEqual(report["schema_version"], 1)
        self.assertEqual(report["outcome"], "passed")
        self.assertEqual(report["compiler_version"], "nightly-2026-10-09-fake")
        self.assertEqual((report["controls_total"], report["controls_passed"], report["controls_failed"]), (2, 2, 0))
        self.assertEqual((report["cases_total"], report["cases_passed"], report["cases_failed"]), (3, 3, 0))

        # Verify preserved source, raw stdout, raw stderr and per-entry result.json.
        self.assertEqual((out / "controls/shared-ok/source.roc").read_text(encoding="utf-8"), "# shared control\n")
        self.assertEqual((out / "controls/shared-ok/stdout.log").read_text(encoding="utf-8"), "0 errors and 0 warnings\n")
        self.assertEqual((out / "cases/reject-type/source.roc").read_text(encoding="utf-8"), "# bad type\n")
        self.assertIn("::error::raw-marker", (out / "cases/reject-type/stderr.log").read_text(encoding="utf-8"))
        case_result = json.loads((out / "cases/reject-type/result.json").read_text(encoding="utf-8"))
        self.assertTrue(case_result["passed"])
        self.assertEqual(case_result["classification"], "passed")

    def test_failed_or_warning_control_fails_all_referencing_cases_and_runs_full_inventory(self):
        self.write_fixture("contracts/ctrl_fail.roc", "# failing control\n")
        self.write_fixture("contracts/ctrl_warn.roc", "# warning control\n")
        self.write_fixture("contracts/ctrl_ok.roc", "# ok control\n")
        self.write_fixture("contracts/case_a.roc", "# a\n")
        self.write_fixture("contracts/case_b.roc", "# b\n")
        self.write_fixture("contracts/case_c.roc", "# c\n")
        spec = self.write_spec({
            "schema_version": 1,
            "controls": [
                {"name": "ctrl-fail", "path": "contracts/ctrl_fail.roc"},
                {"name": "ctrl-warn", "path": "contracts/ctrl_warn.roc"},
                {"name": "ctrl-ok", "path": "contracts/ctrl_ok.roc"},
            ],
            "cases": [
                {"name": "case-a", "path": "contracts/case_a.roc", "control": "ctrl-fail", "required_diagnostics": ["ERR"]},
                {"name": "case-b", "path": "contracts/case_b.roc", "control": "ctrl-warn", "required_diagnostics": ["ERR"]},
                {"name": "case-c", "path": "contracts/case_c.roc", "control": "ctrl-ok", "required_diagnostics": ["ERR"]},
            ],
        })
        behaviors = {
            "contracts/ctrl_fail.roc": {"code": 1, "stderr": "missing import\n"},
            "contracts/ctrl_warn.roc": {"code": 2, "stderr": "0 errors and 1 warning\n"},
            "contracts/ctrl_ok.roc": {"code": 0},
            "contracts/case_a.roc": {"code": 1, "stderr": "ERR\n"},
            "contracts/case_b.roc": {"code": 1, "stderr": "ERR\n"},
            "contracts/case_c.roc": {"code": 1, "stderr": "ERR\n"},
        }
        ran = self.run_contracts(str(spec), "--output", "out/full", behaviors=behaviors)
        self.assertNotEqual(ran.returncode, 0)
        report = json.loads((self.root / "out/full/report.json").read_text(encoding="utf-8"))
        self.assertEqual(report["outcome"], "failed")
        self.assertEqual((report["controls_passed"], report["controls_failed"]), (1, 2))
        self.assertEqual((report["cases_passed"], report["cases_failed"]), (1, 2))
        by_ctrl = {c["name"]: c for c in report["controls"]}
        self.assertEqual(by_ctrl["ctrl-fail"]["classification"], "failed-exit")
        self.assertEqual(by_ctrl["ctrl-warn"]["classification"], "warning-only")
        self.assertEqual(by_ctrl["ctrl-ok"]["classification"], "passed")
        by_case = {c["name"]: c for c in report["cases"]}
        self.assertEqual(by_case["case-a"]["classification"], "control-failed")
        self.assertFalse(by_case["case-a"]["control_passed"])
        self.assertEqual(by_case["case-b"]["classification"], "control-failed")
        self.assertTrue(by_case["case-c"]["passed"])

    def test_rejects_exit0_exit2_wrong_exit_missing_diag_signal_timeout_and_output_limit(self):
        self.write_fixture("contracts/ok.roc", "# ok\n")
        case_names = [
            "exit0",
            "exit2",
            "wrong-exit",
            "missing-diag",
            "signaled",
            "timed-out",
            "output-limited",
            "still-runs-last",
        ]
        cases = []
        for name in case_names:
            rel = f"contracts/{name}.roc"
            self.write_fixture(rel, f"# {name}\n")
            cases.append({
                "name": name,
                "path": rel,
                "control": "ok",
                "required_diagnostics": ["EXPECTED ERROR", "1 error and 0 warnings"],
            })
        spec = self.write_spec({
            "schema_version": 1,
            "controls": [{"name": "ok", "path": "contracts/ok.roc"}],
            "cases": cases,
        })
        matching = "EXPECTED ERROR\n1 error and 0 warnings\n"
        behaviors = {
            "contracts/ok.roc": {"code": 0},
            "contracts/exit0.roc": {"code": 0, "stderr": matching},
            "contracts/exit2.roc": {"code": 2, "stderr": matching},
            "contracts/wrong-exit.roc": {"code": 4, "stderr": matching},
            "contracts/missing-diag.roc": {"code": 1, "stderr": "1 error and 0 warnings\n"},
            "contracts/signaled.roc": {"action": "signal", "stderr": matching},
            "contracts/timed-out.roc": {"action": "sleep", "seconds": 2.0, "stderr": matching},
            "contracts/output-limited.roc": {"action": "flood", "stderr": matching},
            "contracts/still-runs-last.roc": {"code": 1, "stderr": matching},
        }
        ran = self.run_contracts(
            str(spec),
            "--output", "out/modes",
            behaviors=behaviors,
            extra_env={"RP_CASE_TIMEOUT_MS": "400"},
        )
        self.assertNotEqual(ran.returncode, 0)
        out = self.root / "out/modes"
        report = json.loads((out / "report.json").read_text(encoding="utf-8"))
        self.assertEqual(report["outcome"], "failed")
        self.assertEqual((report["cases_total"], report["cases_passed"], report["cases_failed"]), (8, 1, 7))
        by_name = {c["name"]: c for c in report["cases"]}
        expected_classes = {
            "exit0": "unexpected-pass",
            "exit2": "warning-only",
            "wrong-exit": "wrong-exit",
            "missing-diag": "missing-diagnostics",
            "signaled": "signaled",
            "timed-out": "timeout",
            "output-limited": "output-limit",
            "still-runs-last": "passed",
        }
        for name, expected_class in expected_classes.items():
            with self.subTest(case=name):
                self.assertEqual(by_name[name]["classification"], expected_class)
                self.assertEqual(by_name[name]["passed"], expected_class == "passed")
        self.assertEqual(by_name["missing-diag"]["missing_diagnostics"], ["EXPECTED ERROR"])
        self.assertTrue(by_name["timed-out"]["timed_out"])
        self.assertTrue(by_name["output-limited"]["limited"])
        # Partial diagnostic output was still preserved for interrupted commands.
        self.assertIn("EXPECTED ERROR", (out / "cases/timed-out/stderr.log").read_text(encoding="utf-8"))
        self.assertIn("EXPECTED ERROR", (out / "cases/output-limited/stderr.log").read_text(encoding="utf-8"))

    def test_preflight_validation_rejects_bad_specs_and_paths_before_running_compiler(self):
        self.write_fixture("contracts/ok.roc", "# ok\n")
        self.write_fixture("contracts/bad.roc", "# bad\n")
        symlink_fixture = self.root / "contracts/link.roc"
        symlink_fixture.symlink_to(self.root / "contracts/ok.roc")
        existing_file = self.root / "not-a-dir"
        existing_file.write_text("file\n", encoding="utf-8")

        base_spec = {
            "schema_version": 1,
            "controls": [{"name": "ok", "path": "contracts/ok.roc"}],
            "cases": [{"name": "bad", "path": "contracts/bad.roc", "control": "ok", "required_diagnostics": ["ERR"]}],
        }
        bad_specs = [
            ({**base_spec, "schema_version": 2}, "schema_version 1"),
            ({**base_spec, "controls": []}, "at least one positive control"),
            ({**base_spec, "cases": []}, "at least one rejection case"),
            ({**base_spec, "controls": [{"name": "ok", "path": "contracts/ok.roc"}, {"name": "ok", "path": "contracts/bad.roc"}]}, "duplicate control"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/bad.roc", "control": "nope", "required_diagnostics": ["ERR"]}]}, "undeclared control"),
            ({**base_spec, "cases": [{"name": "bad", "path": "../escape.roc", "control": "ok", "required_diagnostics": ["ERR"]}]}, "safe relative"),
            ({**base_spec, "cases": [{"name": "bad", "path": "/abs/bad.roc", "control": "ok", "required_diagnostics": ["ERR"]}]}, "safe relative"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/missing.roc", "control": "ok", "required_diagnostics": ["ERR"]}]}, "does not exist"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/link.roc", "control": "ok", "required_diagnostics": ["ERR"]}]}, "not a regular file"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/bad.roc", "control": "ok", "expected_exit": 0, "required_diagnostics": ["ERR"]}]}, "must not accept success (0)"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/bad.roc", "control": "ok", "expected_exit": 2, "required_diagnostics": ["ERR"]}]}, "must not accept warning-only exit (2)"),
            ({**base_spec, "cases": [{"name": "bad", "path": "contracts/bad.roc", "control": "ok", "required_diagnostics": []}]}, "at least one required diagnostic"),
        ]
        for idx, (spec_obj, expected_msg) in enumerate(bad_specs):
            with self.subTest(case=idx, expected_msg=expected_msg):
                spec_path = self.write_spec(spec_obj, name=f"tests/bad-{idx}.json")
                ran = self.run_contracts(str(spec_path), "--output", f"out/bad-{idx}")
                self.assertNotEqual(ran.returncode, 0, ran.stdout)
                self.assertIn(expected_msg, ran.stderr)
        # Unsafe output paths and bad timeouts also fail before running compiler.
        good_spec = self.write_spec(base_spec, name="tests/good.json")
        for output_arg, expected_msg in [
            ("/tmp/abs-out", "safe relative path"),
            ("../escape-out", "safe relative path"),
            ("out/../escape", "safe relative path"),
            ("not-a-dir", "not a real directory"),
        ]:
            with self.subTest(output_arg=output_arg):
                ran = self.run_contracts(str(good_spec), "--output", output_arg)
                self.assertNotEqual(ran.returncode, 0, ran.stdout)
                self.assertIn(expected_msg, ran.stderr)
        bad_timeout = self.run_contracts(str(good_spec), "--output", "out/timeout-bad", extra_env={"RP_CASE_TIMEOUT_MS": "0"})
        self.assertNotEqual(bad_timeout.returncode, 0)
        self.assertIn("RP_CASE_TIMEOUT_MS", bad_timeout.stderr)
        self.assertEqual(self.invocations(), [])

    @unittest.skipUnless(REAL_ROC, "real roc compiler not available")
    def test_real_roc_compiler_positive_control_and_type_rejection(self):
        self.write_fixture(
            "contracts/OkMod.roc",
            "OkMod := [].{\n\tadd : U64, U64 -> U64\n\tadd = |a, b| a + b\n}\n",
        )
        self.write_fixture(
            "contracts/BadMod.roc",
            "BadMod := [].{\n\tbad : U64\n\tbad = \"not a number\"\n}\n",
        )
        spec = self.write_spec({
            "schema_version": 1,
            "controls": [{"name": "ok-module", "path": "contracts/OkMod.roc"}],
            "cases": [{
                "name": "bad-module",
                "path": "contracts/BadMod.roc",
                "control": "ok-module",
                "required_diagnostics": ["1 error and 0 warnings", "type mismatch"],
            }],
        })
        ran = self.run_contracts(
            str(spec),
            "--output", "out/real-roc",
            extra_env={"RP_COMPILER": REAL_ROC},
        )
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        report = json.loads((self.root / "out/real-roc/report.json").read_text(encoding="utf-8"))
        self.assertEqual(report["outcome"], "passed")
        self.assertTrue(report["controls"][0]["passed"])
        self.assertTrue(report["cases"][0]["passed"])
        expected_version = subprocess.check_output([REAL_ROC, "version"], text=True).strip().removeprefix("Roc compiler version ")
        self.assertEqual(report["compiler_version"], expected_version)


if __name__ == "__main__":
    unittest.main()
