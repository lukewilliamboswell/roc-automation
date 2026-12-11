"""Regression tests for actions/release-compatibility/bootstrap.py."""

import importlib.util
import io
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "actions/release-compatibility/bootstrap.py"
spec = importlib.util.spec_from_file_location("release_compatibility_bootstrap", SOURCE)
bootstrap = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bootstrap)


class BootstrapRetryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.outputs = self.root / "outputs"

    def make_compiler(self, dirname="roc-linux_x86_64-0.1.0", parent="roc-nightly-install"):
        compiler_dir = self.root / parent / dirname
        compiler_dir.mkdir(parents=True, exist_ok=True)
        executable = compiler_dir / ("roc.exe" if os.name == "nt" else "roc")
        executable.write_bytes(b"fixture")
        return compiler_dir, executable

    def run_bootstrap(self, executable, runner, delays):
        out = io.StringIO()
        err = io.StringIO()
        env = {
            "GITHUB_WORKSPACE": str(self.root),
            "RUNNER_TEMP": str(self.root),
            "GITHUB_OUTPUT": str(self.outputs),
        }
        with patch.dict(os.environ, env), \
                patch.object(bootstrap.shutil, "which", return_value=str(executable)):
            bootstrap.main(runner=runner, sleep=delays.append, stdout=out, stderr=err)
        return out.getvalue(), err.getvalue()

    def test_recovers_after_transient_download_failed_and_preserves_attempt_output(self):
        for diagnostic in (
            "package download failed for https://example.org/pkg.tar.zst\nError: DownloadFailed.\n",
            "Error: DownloadFailed\n",
            "Failed to download https://example.org/pkg.tar.zst: HTTP 502\n",
            "Error: Failed to download package from https://example.org/pkg.tar.zst\n",
        ):
            with self.subTest(diagnostic=diagnostic.splitlines()[0]):
                compiler_dir, executable = self.make_compiler(dirname="roc-linux_x86_64-0.1.0",
                                                              parent="roc-nightly-recover")
                calls = []
                delays = []

                def flaky(command, *, check, capture_output, text):
                    calls.append(list(command))
                    attempt = len(calls)
                    if attempt < 3:
                        raise subprocess.CalledProcessError(
                            1, command,
                            output=f"stdout attempt {attempt}\n",
                            stderr=f"detail for attempt {attempt}\n{diagnostic}",
                        )
                    return subprocess.CompletedProcess(
                        command, 0,
                        stdout="built ok\n",
                        stderr="warning: final attempt\n",
                    )

                stdout, stderr = self.run_bootstrap(executable, flaky, delays)
                self.assertEqual(len(calls), 3)
                self.assertEqual(delays, [1, 3])
                self.assertEqual(calls[0], calls[1])
                self.assertEqual(calls[1], calls[2])
                expected_cmd = bootstrap.format_command(calls[0])
                for attempt in (1, 2, 3):
                    self.assertIn(f"attempt {attempt}/3): {expected_cmd}", stderr)
                self.assertIn("stdout attempt 1\n", stdout)
                self.assertIn("stdout attempt 2\n", stdout)
                self.assertIn("built ok\n", stdout)
                self.assertIn(f"detail for attempt 1\n{diagnostic}", stderr)
                self.assertIn(f"detail for attempt 2\n{diagnostic}", stderr)
                self.assertIn("warning: final attempt\n", stderr)
                self.assertFalse(compiler_dir.exists())

    def test_exhausted_download_retries_fail_cleanly_and_keep_all_attempt_diagnostics(self):
        compiler_dir, executable = self.make_compiler()
        calls = []
        delays = []
        out = io.StringIO()
        err = io.StringIO()

        def always_download_fail(command, *, check, capture_output, text):
            calls.append(list(command))
            attempt = len(calls)
            raise subprocess.CalledProcessError(
                1, command,
                output=f"downloading attempt {attempt}\n",
                stderr=f"package download failed (attempt {attempt})\nError: DownloadFailed.\n",
            )

        env = {"GITHUB_WORKSPACE": str(self.root), "RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(self.outputs)}
        with patch.dict(os.environ, env), \
                patch.object(bootstrap.shutil, "which", return_value=str(executable)), \
                self.assertRaises(subprocess.CalledProcessError) as raised:
            bootstrap.main(runner=always_download_fail, sleep=delays.append, stdout=out, stderr=err)

        self.assertEqual(raised.exception.returncode, 1)
        self.assertEqual(len(calls), 3)
        self.assertEqual(delays, [1, 3])
        stderr = err.getvalue()
        stdout = out.getvalue()
        expected_cmd = bootstrap.format_command(calls[0])
        for attempt in (1, 2, 3):
            self.assertIn(f"attempt {attempt}/3): {expected_cmd}", stderr)
            self.assertIn(f"downloading attempt {attempt}\n", stdout)
            self.assertIn(f"package download failed (attempt {attempt})\n", stderr)
        self.assertIn(f"failed on attempt 3/3 (exit 1): {expected_cmd}", stderr)
        # Tooling directory is not moved when build fails.
        self.assertTrue(compiler_dir.exists())

    def test_non_download_compiler_errors_fail_immediately_without_retrying(self):
        diagnostics = (
            "TYPE MISMATCH in scripts/release_compatibility.roc\n",
            "Error: FileNotFound\n",
            # A Roc compiler diagnostic quoting source code that contains the literal string
            # must NOT trigger a download retry.
            '197|    diagnostic.split_on("\\n").any(|line| line.trim() == "Error: DownloadFailed.")\n'
            '        ^^^^^^^^^^^^^^^^^^^^^^^^^^^\n'
            'TYPE MISMATCH\n',
        )
        for stderr_text in diagnostics:
            with self.subTest(stderr=stderr_text.splitlines()[0]):
                compiler_dir, executable = self.make_compiler(parent="roc-nightly-failfast")
                calls = []
                delays = []
                out = io.StringIO()
                err = io.StringIO()

                def compile_error(command, *, check, capture_output, text):
                    calls.append(list(command))
                    raise subprocess.CalledProcessError(2, command, output="partial stdout\n", stderr=stderr_text)

                env = {"GITHUB_WORKSPACE": str(self.root), "RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(self.outputs)}
                with patch.dict(os.environ, env), \
                        patch.object(bootstrap.shutil, "which", return_value=str(executable)), \
                        self.assertRaises(subprocess.CalledProcessError) as raised:
                    bootstrap.main(runner=compile_error, sleep=delays.append, stdout=out, stderr=err)

                self.assertEqual(raised.exception.returncode, 2)
                self.assertEqual(len(calls), 1)
                self.assertEqual(delays, [])
                self.assertEqual(out.getvalue(), "partial stdout\n")
                self.assertIn(stderr_text, err.getvalue())
                self.assertIn(bootstrap.format_command(calls[0]), err.getvalue())
                self.assertTrue(compiler_dir.exists())

    def test_accepts_both_nightly_and_numbered_release_tooling_directories(self):
        for dirname in (
            "roc_nightly-linux_x86_64-2026-10-09-258ab27",
            "roc_nightly-windows_x86_64-tooling",
            "roc-linux_x86_64-0.1.0",
            "roc-linux_arm64-0.1.0",
            "roc-macos_apple_silicon-0.1.0",
            "roc-macos_x86_64-0.1.0",
            "roc-windows_x86_64-0.1.0",
            "roc-linux_x86_64-0.2.0-rc.1",
        ):
            with self.subTest(dirname=dirname):
                _, executable = self.make_compiler(dirname=dirname, parent="roc-nightly-dircheck")
                self.assertTrue(bootstrap.is_expected_tooling_dir(executable.parent, self.root))

        for parent, dirname in (
            ("workspace", "roc-linux_x86_64-0.1.0"),
            ("roc-nightly-dircheck", "roc-unknown_os-0.1.0"),
            ("roc-nightly-dircheck", "roc-linux_x86_64-latest"),
            ("roc-nightly-dircheck", "not-roc"),
        ):
            with self.subTest(parent=parent, dirname=dirname):
                _, executable = self.make_compiler(dirname=dirname, parent=parent)
                self.assertFalse(bootstrap.is_expected_tooling_dir(executable.parent, self.root))


if __name__ == "__main__":
    unittest.main()
