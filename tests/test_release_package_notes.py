"""End-to-end CLI tests for standalone `release-package render-notes` (#119)."""
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

import test_release_compatibility as fixtures
import test_release_package_examples as release_examples


BINARY = os.environ.get("ROC_RELEASE_PACKAGE_BINARY")


@unittest.skipUnless(BINARY, "set ROC_RELEASE_PACKAGE_BINARY to test release-notes rendering")
class ReleaseNotesCliTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        # Deliberately omit git, roc, gh, and repository variables to prove
        # render-notes runs purely locally without compiler or GitHub access.
        self.env = {
            "PATH": "",
            "HOME": str(self.root),
            "TMPDIR": str(self.root),
        }

    def run_notes(self, *args):
        return subprocess.run(
            [BINARY, "render-notes", *args],
            cwd=self.root,
            env=self.env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
        )

    def test_renders_roc_ray_style_notes_deterministically_without_compiler_or_git(self):
        source = self.root / "docs/releases/0.5.0.adoc"
        source.parent.mkdir(parents=True)
        content = "\n".join([
            "= roc-ray 0.5.0",
            "",
            "// Internal author note removed from output.",
            "Introduces *3D rendering* and _spatial audio_ using `Ray.draw` and `+raw+` with snake_case_id and 2 * 3 * 4.",
            "",
            "[#highlights]",
            "== Highlights",
            "",
            "* Read xref:getting-started.adoc#install[the *install* guide] and xref:api.adoc[API overview].",
            "** Nested bullet pointing to {manual-url}[the manual] and plain https://example.com/raw.",
            ". First numbered step.",
            ".. Nested numbered step.",
            "",
            "=== Artifacts",
            "",
            '[cols="1,2",options="header"]',
            "|===",
            "| Target | Bundle URL",
            "",
            "| `default \\| linux` | {platform-url}",
            "| `core`",
            "| {core-url}",
            "|===",
            "",
            "[NOTE]",
            "====",
            "Verify *`roc check`* before upgrading.",
            "====",
            "",
            "[source,roc]",
            "----",
            "app [main!] {",
            '\tpf: platform "{platform-url}",',
            '\tcore: "{core-url}",',
            "}",
            "// Keep code comments and ${shell_var} intact.",
            "----",
            "",
        ])
        source.write_text(content, encoding="utf-8")
        out1 = self.root / "out/release-notes-1.md"
        out2 = self.root / "out/release-notes-2.md"
        common_args = [
            "--title", "roc-ray 0.5.0",
            "--bind", "platform-url=https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst",
            "--bind", "core-url=https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst",
            "--bind", "manual-url=https://o.github.io/roc-ray",
            "--xref-base", "https://o.github.io/roc-ray/",
        ]
        ran1 = self.run_notes(str(source), "--output", str(out1), *common_args)
        self.assertEqual(ran1.returncode, 0, ran1.stdout + ran1.stderr)
        self.assertIn("NOTES", ran1.stdout)

        # Also verify CRLF input produces identical bytes.
        source_crlf = self.root / "docs/releases/0.5.0-crlf.adoc"
        source_crlf.write_bytes(content.replace("\n", "\r\n").encode("utf-8"))
        ran2 = self.run_notes(str(source_crlf), "--output", str(out2), *common_args)
        self.assertEqual(ran2.returncode, 0, ran2.stdout + ran2.stderr)
        rendered = out1.read_text(encoding="utf-8")
        self.assertEqual(rendered, out2.read_text(encoding="utf-8"))

        expected = "\n".join([
            "Introduces **3D rendering** and *spatial audio* using `Ray.draw` and `raw` with snake_case_id and 2 * 3 * 4.",
            "",
            "## Highlights",
            "",
            "* Read [the **install** guide](https://o.github.io/roc-ray/getting-started.html#install) and [API overview](https://o.github.io/roc-ray/api.html).",
            "  * Nested bullet pointing to [the manual](https://o.github.io/roc-ray) and plain https://example.com/raw.",
            "1. First numbered step.",
            "  1. Nested numbered step.",
            "",
            "### Artifacts",
            "",
            "| Target | Bundle URL |",
            "| --- | --- |",
            "| `default \\| linux` | https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst |",
            "| `core` | https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst |",
            "",
            "> [!NOTE]",
            "> Verify **`roc check`** before upgrading.",
            "",
            "```roc",
            "app [main!] {",
            '\tpf: platform "https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst",',
            '\tcore: "https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst",',
            "}",
            "// Keep code comments and ${shell_var} intact.",
            "```",
            "",
        ])
        self.assertEqual(rendered, expected)

    def test_accepts_title_with_or_without_leading_equals_and_rejects_mismatch(self):
        source = self.root / "notes.adoc"
        source.write_text("= pkg 1.2.3\n\nBody.\n", encoding="utf-8")
        out = self.root / "notes.md"

        ok_with_eq = self.run_notes(str(source), "--output", str(out), "--title", "= pkg 1.2.3")
        self.assertEqual(ok_with_eq.returncode, 0, ok_with_eq.stderr)
        self.assertEqual(out.read_text(encoding="utf-8"), "Body.\n")

        out_bad = self.root / "bad.md"
        mismatch = self.run_notes(str(source), "--output", str(out_bad), "--title", "pkg 1.2.4")
        self.assertNotEqual(mismatch.returncode, 0)
        self.assertIn('must open with "= pkg 1.2.4"', mismatch.stderr)
        self.assertFalse(out_bad.exists())

    def test_binding_validation_rejects_duplicate_unresolved_unused_and_malformed(self):
        source = self.root / "notes.adoc"
        source.write_text("= pkg 1.0.0\n\nUses {platform-url}.\n", encoding="utf-8")
        out = self.root / "out.md"

        cases = [
            (["--bind", "platform-url=https://a", "--bind", "platform-url=https://b"], "duplicate binding"),
            ([], "uses {platform-url}, which has no binding"),
            (["--bind", "platform-url=https://a", "--bind", "unused-url=https://b"], "never uses {unused-url}"),
            (["--bind", "missing-equals"], "expected NAME=VALUE"),
            (["--bind", "platform-url="], "value must be non-empty"),
            (["--bind", "=https://a"], "invalid --bind name"),
        ]
        for extra, expected_error in cases:
            with self.subTest(expected_error=expected_error):
                ran = self.run_notes(str(source), "--output", str(out), "--title", "pkg 1.0.0", *extra)
                self.assertNotEqual(ran.returncode, 0, ran.stdout)
                self.assertIn(expected_error, ran.stderr)
                self.assertFalse(out.exists())

    def test_xref_requires_xref_base_and_rejects_unsafe_targets(self):
        out = self.root / "out.md"
        source = self.root / "notes.adoc"
        source.write_text("= pkg 1.0.0\n\nSee xref:guide.adoc#top[Guide].\n", encoding="utf-8")

        missing_base = self.run_notes(str(source), "--output", str(out), "--title", "pkg 1.0.0")
        self.assertNotEqual(missing_base.returncode, 0)
        self.assertIn("--xref-base", missing_base.stderr)
        self.assertFalse(out.exists())

        bad_base = self.run_notes(str(source), "--output", str(out), "--title", "pkg 1.0.0", "--xref-base", "ftp://example.com")
        self.assertNotEqual(bad_base.returncode, 0)
        self.assertIn("invalid --xref-base", bad_base.stderr)

        source.write_text("= pkg 1.0.0\n\nSee xref:../secret.adoc#top[Bad].\n", encoding="utf-8")
        bad_target = self.run_notes(str(source), "--output", str(out), "--title", "pkg 1.0.0", "--xref-base", "https://example.com")
        self.assertNotEqual(bad_target.returncode, 0)
        self.assertIn("invalid cross-reference", bad_target.stderr)
        self.assertFalse(out.exists())

    def test_rejects_unclosed_blocks_and_unsupported_asciidoc_constructs(self):
        out = self.root / "out.md"
        source = self.root / "notes.adoc"
        bad_docs = [
            ("= p 1.0.0\n\n----\nunclosed\n", "never closes"),
            ("= p 1.0.0\n\n|===\n| A | B\n", "never closes"),
            ("= p 1.0.0\n\n====\nunclosed\n", "never closes"),
            ("= p 1.0.0\n\n....\nunclosed\n", "never closes"),
            ("= p 1.0.0\n\ninclude::other.adoc[]\n", "unsupported AsciiDoc construct: include"),
            ("= p 1.0.0\n\n++++\n<b>raw</b>\n++++\n", "++++"),
            ("= p 1.0.0\n\nInline +++<b>raw</b>+++.\n", "+++"),
            ("= p 1.0.0\n\nInline pass:[<b>raw</b>].\n", "pass:"),
            ("= p 1.0.0\n\nimage::diagram.png[Diagram]\n", "unsupported AsciiDoc construct: image"),
            ("= p 1.0.0\n\nSee <<section-id>>.\n", "<<section-id>>"),
            ("= p 1.0.0\n\n:toc: left\n", "attribute entry"),
            ("= p 1.0.0\n\n|===\n2+| span\n|===\n", "invalid table"),
        ]
        for body, expected in bad_docs:
            with self.subTest(expected=expected):
                source.write_text(body, encoding="utf-8")
                ran = self.run_notes(str(source), "--output", str(out), "--title", "p 1.0.0")
                self.assertNotEqual(ran.returncode, 0, ran.stdout)
                self.assertIn(expected, ran.stderr)
                self.assertFalse(out.exists())

    def test_cli_flag_and_path_errors(self):
        source = self.root / "notes.adoc"
        source.write_text("= p 1.0.0\n\nOk.\n", encoding="utf-8")
        out_dir = self.root / "already-dir"
        out_dir.mkdir()

        for args, expected in [
            ([str(self.root / "missing.adoc"), "--output", "out.md", "--title", "p 1.0.0"], "does not exist"),
            ([str(source), "--output", str(out_dir), "--title", "p 1.0.0"], "not a regular file"),
            ([str(source), "--title", "p 1.0.0"], "--output"),
            ([str(source), "--output", "out.md"], "--title"),
            ([str(source), "--output", "out.md", "--title", "p 1.0.0", "--bogus"], "unknown"),
        ]:
            with self.subTest(expected=expected):
                ran = self.run_notes(*args)
                self.assertNotEqual(ran.returncode, 0, ran.stdout)
                self.assertIn(expected, ran.stderr)

    @unittest.skipUnless(shutil.which("zip"), "building the release needs zip")
    def test_standalone_render_matches_whole_build_notes_body_exactly(self):
        fixtures.CompatibilityRunnerTests.setUpClass()
        self.addCleanup(fixtures.CompatibilityRunnerTests.doClassCleanups)
        fixture = fixtures.CompatibilityRunnerTests(methodName="test_success_preserves_nonfatal_warnings_and_both_streams")
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        shutil.copytree(release_examples.PLATFORM_FIXTURE, fixture.root, dirs_exist_ok=True)
        notes_src = fixture.root / "docs/releases/0.0.1.adoc"
        notes_src.write_text("\n".join([
            "= pf 0.0.1",
            "",
            "Adds *tables* and _formatting_.",
            "",
            '[cols="1,2",options="header"]',
            "|===",
            "| Artifact | URL",
            "| `platform` | {platform-url}",
            "|===",
            "",
            "[source,roc]",
            "----",
            'app [main!] { pf: platform "{platform-url}" }',
            "----",
            "",
        ]), encoding="utf-8")
        subprocess.run(["git", "init", "-q"], cwd=fixture.root, check=True)
        subprocess.run(["git", "add", "platform", "examples", "tests", "docs"], cwd=fixture.root, check=True)
        bundle_path = fixture.root / "build/platform/Fixture1.tar.zst"
        bundle_path.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(bundle_path, "w") as bundle:
            for name in ("main.roc", "Host.roc", "Stdout.roc"):
                bundle.add(fixture.root / "platform" / name, arcname=name)
            host = tarfile.TarInfo("targets/x64musl/libhost.a")
            host.size = 4
            bundle.addfile(host, io.BytesIO(b"host"))
        build_env = {
            **fixture.env,
            "RP_REPOSITORY": "o/pf",
            "RP_NAME": "pf",
            "RP_COMPILER": fixture.env["RA_COMPILER"],
            "RP_DIRECTORY": str(fixture.root / "evidence"),
            "XDG_CACHE_HOME": str(fixture.root / "cache"),
            "GH_TOKEN": "",
            "GITHUB_TOKEN": "",
        }
        built = subprocess.run(
            [BINARY, "build", "0.0.1", "--platform-bundle", "build/platform"],
            cwd=fixture.root,
            env=build_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=60,
        )
        self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        built_notes = (fixture.root / "dist/release-notes.md").read_text(encoding="utf-8")
        built_body = built_notes.split("\n\n## Built with\n", 1)[0] + "\n"

        standalone_out = self.root / "standalone.md"
        rendered = self.run_notes(
            str(notes_src),
            "--output", str(standalone_out),
            "--title", "pf 0.0.1",
            "--bind", f"platform-url={release_examples.PLATFORM_URL}",
        )
        self.assertEqual(rendered.returncode, 0, rendered.stdout + rendered.stderr)
        self.assertEqual(standalone_out.read_text(encoding="utf-8"), built_body)


if __name__ == "__main__":
    unittest.main()
