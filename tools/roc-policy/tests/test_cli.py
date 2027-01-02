"""Exercise exact compiled artifacts; stdlib harness, no source/toolchain required."""
import json
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

BINARY = Path(os.environ.get("ROC_POLICY_BINARY", "/tmp/roc-policy")).resolve()
COMPILER = os.environ.get("ROC_POLICY_TEST_COMPILER")
PIN = "nightly-2026-10-09-258ab27"
SOURCE = 'app [main!] { cli: platform "https://example.com/cli.tar.zst", ansi: "../package/main.roc" }\nmain! = |_| Ok({})\n'
RULE = '{id: "dep", kind: Dependency, include: ["examples", "examples/**"], name: "ansi", value: "../package/main.roc"}'


def clean_env(extra=None):
    base = {**os.environ, "PATH": "/nonexistent"} if os.name == "nt" else {"PATH": "/nonexistent"}
    if extra:
        base.update(extra)
    return base


def write_lf(path, content):
    path.write_text(content, encoding="utf-8", newline="")


def read_utf8(path):
    return path.read_text(encoding="utf-8")


def make_symlink(case, link, target, *, target_is_directory=False):
    try:
        link.symlink_to(target, target_is_directory=target_is_directory)
    except OSError as error:
        if os.name == "nt":
            case.skipTest(f"Windows symlink creation unavailable: {error}")
        raise


class CliTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        (self.root / "examples").mkdir()
        write_lf(self.root / "examples/main.roc", SOURCE)
        self.configure(RULE)

    def configure(self, rules, extra="", prefix=""):
        write_lf(
            self.root / "Blueprint.roc",
            prefix + 'repository_policy = {schema_version: 2, roots: ["examples"], rules: [' + rules + ']' + extra + '}\n',
        )

    def invoke(self, command="check", expected=0, extra=(), env=None):
        result = subprocess.run(
            [str(BINARY), command, "--root", str(self.root), *extra],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            env=clean_env(env), timeout=90,
        )
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_embedded_dictionary_and_license_without_source_files(self):
        write_lf(self.root / "examples/main.roc", SOURCE + '# abandonned abbout\n')
        self.configure('{id: "spell", kind: Spelling, include: ["examples", "examples/**"], channels: [Comments]}')
        output = self.invoke(expected=1).stdout
        self.assertIn("abandonned", output)
        self.assertIn("abbout", output)
        result = subprocess.run([str(BINARY), "--licenses"], cwd=self.root,
                                env=clean_env(), capture_output=True,
                                text=True, encoding="utf-8", errors="replace", timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Permission is hereby granted", result.stdout)
        self.assertIn("THE SOFTWARE IS PROVIDED", result.stdout)

    def test_matching_dependency_without_helpers(self):
        self.assertIn("1 files, 0 findings", self.invoke().stdout)

    def test_wrong_dependency_is_read_only_finding(self):
        path = self.root / "examples/main.roc"
        write_lf(path, SOURCE.replace("../package/main.roc", "https://example.com/old.tar.zst"))
        before = {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()}
        self.assertIn("project/dependency", self.invoke(expected=1).stdout)
        self.assertEqual(before, {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()})

    def test_missing_dependency_and_platform_dependency(self):
        self.configure('{id: "dep", kind: Dependency, include: ["examples", "examples/**"], name: "cli", value: "https://example.com/cli.tar.zst"}')
        self.invoke()
        self.configure('{id: "dep", kind: Dependency, include: ["examples", "examples/**"], name: "missing", value: "../package/main.roc"}')
        self.assertIn("found []", self.invoke(expected=1).stdout)

    def test_compiler_pin_policies(self):
        self.configure('{id: "no_pin", kind: NoCompilerPin, include: ["examples", "examples/**"]}')
        self.invoke()
        write_lf(self.root / "examples/main.roc", SOURCE.replace('ansi:', f'roc: "{PIN}", ansi:'))
        self.invoke(expected=1)
        self.configure('{id: "pin", kind: CompilerPin, include: ["examples", "examples/**"], value: "' + PIN + '"}')
        self.invoke()

    def test_imports_ignore_comments_strings_and_handle_alias_trivia(self):
        self.configure('{id: "imp", kind: ForbiddenImport, include: ["examples", "examples/**"], name: "Internal"}')
        path = self.root / "examples/main.roc"
        write_lf(path, SOURCE + '# import Internal.Secret\ntext = "import Internal.Secret"\n')
        self.invoke()
        write_lf(path, read_utf8(path) + "import Internal .Secret as Secret\n")
        self.assertIn("architecture/import-boundary", self.invoke(expected=1).stdout)

    def test_local_import_prefix(self):
        self.configure('{id: "imp", kind: ForbiddenImport, include: ["examples", "examples/**"], name: "support/Internal"}')
        write_lf(self.root / "examples/main.roc", "import support/Internal/Secret\n")
        self.invoke(expected=1)

    def test_crash_rule_is_scoped_located_and_syntax_aware(self):
        (self.root / "examples/package/nested").mkdir(parents=True)
        write_lf(self.root / "examples/main.roc", SOURCE + 'fail = |_| crash "application policy"\n')
        write_lf(self.root / "examples/package/Clean.roc", '# crash "note"\ncrash_count = "crash now"\n')
        nested = self.root / "examples/package/nested/Weight.roc"
        write_lf(nested, 'check = |w| match w {\n\tOk(v) => v\n\tErr(_) => crash "bad weight"\n}\nlabel = "é ${crash "bad"}"\n')
        self.configure_v2('{id: "package/no_crash", kind: NoCrash, include: ["examples/package/**"]}')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertTrue(report["complete"])
        self.assertEqual(
            [(i["path"], i["rule_id"], i["rule"], i["line"], i["column"]) for i in report["issues"]],
            [("examples/package/nested/Weight.roc", "package/no_crash", "safety/crash", 3, 12),
             ("examples/package/nested/Weight.roc", "package/no_crash", "safety/crash", 5, 14)],
        )
        for found in report["issues"]:
            self.assertEqual(nested.read_bytes()[found["start"]:found["end"]], b"crash")
        write_lf(nested, 'check = |w| w\n')
        self.invoke()
        self.configure_v2('{id: "package/no_crash", kind: NoCrash, value: "ignored"}')
        self.invoke(expected=2)

    def test_no_vacuous_pass_when_scopes_match_nothing(self):
        self.configure('{id: "imp", kind: ForbiddenImport, include: ["example", "example/**"], name: "Internal"}')
        self.invoke(expected=2)

    def test_unicode_locations_and_json_spans(self):
        self.configure('{id: "imp", kind: ForbiddenImport, include: ["examples", "examples/**"], name: "Internal"}')
        write_lf(self.root / "examples/main.roc", '# é🙂\nimport Internal.Secret\n')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertTrue(report["complete"])
        issue = report["issues"][0]
        self.assertEqual((issue["line"], issue["column"]), (2, 8))
        self.assertGreater(issue["start"], 8)

    def test_incomplete_and_invalid_utf8_are_analysis_errors(self):
        path = self.root / "examples/main.roc"
        for data in [b"x = [1,\n", b"# \xff\nx = 1\n", b"x = " + b"[" * 150 + b"1" + b"]" * 150]:
            with self.subTest(data=data[:30]):
                path.write_bytes(data)
                report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
                self.assertFalse(report["complete"])

    def test_config_references_field_access_puns_and_unrelated_code(self):
        prefix = 'shared = {scope: "examples", entry: "../package/main.roc"}\nrule_scope = shared.scope\nunused = |x| x + 1\n'
        write_lf(self.root / "Blueprint.roc", prefix + 'repository_policy = {schema_version: 2, roots: [rule_scope], rules: [{id: "dep", kind: Dependency, include: [rule_scope, "examples/**"], name: "ansi", value: shared.entry}]}\n')
        self.invoke()

    def test_policy_inside_complete_blueprint_uses_shared_compiler_fact(self):
        write_lf(self.root / "examples/main.roc", SOURCE.replace('ansi:', f'roc: "{PIN}", ansi:'))
        self.configure('{id: "pin", kind: CompilerPin, include: ["examples/main.roc"], value: shared.compiler}', prefix='app [config] { pf: platform "https://example.com/blueprint.tar.zst" }\nimport pf.Recipes\nshared = {compiler: "' + PIN + '"}\nconfig = [Environment("dev", [Programs([Fetch("roc-stable", Recipes.roc_nightly(shared.compiler))])])]\n')
        self.invoke()

    def test_config_unknown_duplicate_cycle_and_execution_rejected(self):
        for suffix in [", other: 1", ", schema_version: 2"]:
            self.configure(RULE, suffix)
            self.invoke(expected=2)
        for expression in ['make_config()', '{schema_version: 2 + 0, roots: [], rules: []}', 'later']:
            with self.subTest(expression=expression):
                write_lf(self.root / "Blueprint.roc", 'later = repository_policy\nrepository_policy = ' + expression)
                self.invoke(expected=2)

    def test_config_rejects_unknown_rule_and_irrelevant_options(self):
        for rule in ['{id: "u", kind: Unknown}', '{id: "n", kind: NoCompilerPin, value: "ignored"}']:
            self.configure(rule)
            self.invoke(expected=2)

    def test_cli_rejects_unknown_duplicate_or_irrelevant_flags(self):
        for extra in [("--wat", "x"), ("--root", "."), ("--report", "x"), ("--compiler", "/x"), ("--format", "yaml")]:
            self.invoke(expected=2, extra=extra)

    def test_explicit_config_and_definition(self):
        (self.root / "Blueprint.roc").rename(self.root / "policy.roc")
        p = self.root / "policy.roc"
        write_lf(p, read_utf8(p).replace("repository_policy =", "settings ="))
        self.invoke(extra=("--config", "policy.roc", "--definition", "settings"))

    def test_empty_selection_missing_file_and_symlinks_fail(self):
        (self.root / "examples/main.roc").unlink()
        self.invoke(expected=2)
        make_symlink(self, self.root / "examples/cycle", self.root / "examples", target_is_directory=True)
        self.assertIn("symlink", self.invoke(expected=2).stderr)

    def test_escaping_symlink_and_special_file_fail(self):
        with tempfile.TemporaryDirectory() as outside:
            make_symlink(self, self.root / "examples/escape", outside, target_is_directory=True)
            self.invoke(expected=2)
        (self.root / "examples/escape").unlink()
        if hasattr(os, "mkfifo"):
            os.mkfifo(self.root / "examples/input.roc")
            self.assertIn("regular file", self.invoke(expected=2).stderr)

    def test_spelling_channels_glossary_and_custom_words(self):
        path = self.root / "examples/main.roc"
        write_lf(path, SOURCE + '# teh frobnciate\ntext = "teh"\n')
        self.configure('{id: "spell", kind: Spelling, include: ["examples", "examples/**"], channels: [Comments], corrections: [{word: "frobnciate", replacement: "frobnicate"}]}')
        output = self.invoke(expected=1).stdout
        self.assertIn("teh", output)
        self.assertIn("frobnciate", output)
        self.configure('{id: "spell", kind: Spelling, include: ["examples", "examples/**"], channels: [Comments], accepted_words: ["teh", "frobnciate"]}')
        self.invoke()

    def test_phrases_across_doc_lines_and_prose(self):
        write_lf(self.root / "examples/main.roc", '## It is worth\n## noting this.\nx = 1\n')
        self.configure('{id: "phrase", kind: Phrase, include: ["examples", "examples/**"], phrase: "worth noting", replacement: "state the fact", channels: [Comments, Prose]}')
        self.invoke(expected=1)
        (self.root / "examples/main.roc").unlink()
        write_lf(self.root / "examples/usage.adoc", "It is worth\nnoting this.")
        self.invoke(expected=1)

    def test_public_docs_modern_module(self):
        (self.root / "examples/main.roc").unlink()
        path = self.root / "examples/Thing.roc"
        write_lf(path, '## A thing.\nThing := [].{\n  value = 1\n}\n')
        self.configure('{id: "docs", kind: PublicDocs, include: ["examples", "examples/**"]}')
        self.assertIn("documentation/public", self.invoke(expected=1).stdout)
        write_lf(path, '## A thing.\nThing := [].{\n  ## Its value.\n  value = 1\n}\n')
        self.invoke()

    def test_required_exact_entrypoint_header_cannot_disappear(self):
        self.configure('{id: "pin", kind: CompilerPin, include: ["examples/main.roc"], value: "' + PIN + '"}')
        write_lf(self.root / "examples/main.roc", "x = 1\n")
        self.assertIn("project/header", self.invoke(expected=1).stdout)

    def test_structural_rules_cannot_silently_check_only_prose(self):
        (self.root / "examples/main.roc").unlink()
        write_lf(self.root / "examples/usage.md", "Hello")
        self.configure('{id: "docs", kind: PublicDocs, include: ["examples", "examples/**"]}')
        self.invoke(expected=2)

    def test_prose_channel_cannot_silently_check_only_roc(self):
        self.configure('{id: "spell", kind: Spelling, include: ["examples", "examples/**"], channels: [Prose]}')
        self.invoke(expected=2)

    def test_unmatchable_text_patterns_are_config_errors(self):
        self.configure('{id: "phrase", kind: Phrase, include: ["examples", "examples/**"], phrase: "!!!"}')
        self.invoke(expected=2)
        self.configure('{id: "spell", kind: Spelling, include: ["examples", "examples/**"], corrections: [{word: "two words", replacement: "word"}]}')
        self.invoke(expected=2)

    def test_unresolved_public_surface_is_incomplete_not_clean(self):
        self.configure('{id: "docs", kind: PublicDocs, include: ["examples", "examples/**"]}')
        write_lf(self.root / "examples/main.roc", "module [Thing.*]\nimport Thing\n")
        report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
        self.assertFalse(report["complete"])
        self.assertEqual(report["issues"][0]["rule"], "documentation/incomplete")

    def configure_v2(self, rules="", profiles="", overrides="", extra="", prefix=""):
        write_lf(
            self.root / "Blueprint.roc",
            prefix + 'repository_policy = {schema_version: 2, roots: ["examples"], rules: [' + rules +
            '], profiles: [' + profiles + '], overrides: [' + overrides + ']' + extra + '}\n',
        )

    def test_schema2_named_rules_and_warning_threshold(self):
        write_lf(self.root / "examples/main.roc", SOURCE + '# teh\n')
        rule = '{id: "project/spelling", kind: Spelling, channels: [Comments], level: Warning}'
        self.configure_v2(rule)
        report = json.loads(self.invoke(extra=("--format", "json")).stdout)
        self.assertEqual(report["schema_version"], 2)
        self.assertEqual(report["issues"][0]["rule_id"], "project/spelling")
        self.assertEqual(report["issues"][0]["level"], "warning")
        self.configure_v2(rule, extra=', max_warnings: 0')
        self.invoke(expected=1)

    def test_schema2_warning_never_masks_incomplete_source(self):
        write_lf(self.root / "examples/main.roc", 'value = [\n')
        self.configure_v2('{id: "spelling", kind: Spelling, level: Warning}')
        report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
        self.assertFalse(report["complete"])
        self.assertEqual(report["issues"][0]["level"], "error")

    def test_schema2_scoped_vocabulary_override_does_not_suppress_elsewhere(self):
        write_lf(self.root / "examples/main.roc", SOURCE + '# teh\n')
        (self.root / "examples/fixtures").mkdir()
        write_lf(self.root / "examples/fixtures/Sample.roc", '# teh\nx = 1\n')
        self.configure_v2('{id: "spelling", kind: Spelling, channels: [Comments]}', overrides='''{rule: "spelling", include: ["examples/fixtures/**"], reason: "Preserve upstream vocabulary", changes: {accepted_words: {add: ["teh"]}}}''')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual([i["path"] for i in report["issues"]], ["examples/main.roc"])

    def test_schema2_phrase_instances_override_independently_and_order_wins(self):
        write_lf(self.root / "examples/main.roc", '# worth noting; obviously\nx = 1\n')
        rules = '{id: "phrases/one", kind: Phrase, phrase: "worth noting"}, {id: "phrases/two", kind: Phrase, phrase: "obviously"}'
        overrides = '{rule: "phrases/one", include: ["examples/**"], reason: "Quotation", changes: {level: Off}}, {rule: "phrases/one", reason: "Later global decision", changes: {level: Warning}}'
        self.configure_v2(rules, overrides=overrides)
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual([(i["rule_id"], i["level"]) for i in report["issues"]], [("phrases/one", "warning"), ("phrases/two", "error")])

    def test_schema2_word_components_and_full_identifiers_are_separate(self):
        write_lf(self.root / "examples/main.roc", 'tehThing = 1\notherTehThing = 2\n')
        base = '{id: "spelling", kind: Spelling, channels: [Identifiers], %s}'
        self.configure_v2(base % 'accepted_identifiers: ["tehThing"]')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual([i["line"] for i in report["issues"]], [2])
        self.configure_v2(base % 'accepted_words: ["teh"]')
        self.invoke()
        self.configure_v2(base % 'accepted_words: ["tehThing"]')
        self.assertEqual(len(json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)["issues"]), 2)

    def test_schema2_exclusions_prune_unreadable_or_invalid_generated_sources(self):
        (self.root / "examples/generated").mkdir()
        (self.root / "examples/generated/broken.roc").write_bytes(b'\xff [')
        make_symlink(self, self.root / "examples/generated/loop", self.root / "examples", target_is_directory=True)
        self.configure_v2('{id: "imports", kind: ForbiddenImport, name: "Internal"}', extra=', exclude: ["**/generated/**"]')
        self.invoke()
        explained = json.loads(self.invoke("explain-config", extra=("--path", "examples/generated/broken.roc")).stdout)
        self.assertTrue(explained["excluded"])

    def test_schema2_rule_exclusion_preserves_other_checks(self):
        (self.root / "examples/main.roc").unlink()
        write_lf(self.root / "examples/Thing.roc", '## A thing.\nThing := [].{\n## Its value.\nvalue = 1\n}\n')
        (self.root / "examples/fixtures").mkdir()
        write_lf(self.root / "examples/fixtures/Sample.roc", '# teh\nSample := [].{ value = 1 }\n')
        self.configure_v2('{id: "docs", kind: PublicDocs, exclude: ["**/fixtures/**"]}, {id: "spelling", kind: Spelling, channels: [Comments]}')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual([(i["path"], i["rule_id"]) for i in report["issues"]], [("examples/fixtures/Sample.roc", "spelling")])

    def test_schema2_embedded_profile_needs_no_sidecars_and_explains_digest(self):
        self.configure_v2(profiles='{name: "base", builtin: "roc-package", version: 2}')
        self.invoke()
        data = json.loads(self.invoke("explain-config", extra=("--path", "examples/main.roc")).stdout)
        selected = [rule["id"] for rule in data["rules"] if rule["selected"]]
        self.assertIn("base/spelling", selected)
        self.assertEqual(len(data["profiles"][0]["sha256"]), 64)
        self.assertIn(data["profiles"][0]["sha256"], data["rules"][0]["origin"])
        self.assertEqual(data["rules"][0]["selection"], "outside rule selectors")
        result = subprocess.run([str(BINARY), "list-profiles"], cwd=self.root, env=clean_env(), capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        listed = json.loads(result.stdout)
        self.assertEqual([(p["name"], p["version"]) for p in listed], [("roc-package", 2)])

    def test_legacy_schema_and_v1_profile_are_rejected(self):
        write_lf(self.root / "Blueprint.roc", 'repository_policy = {schema_version: 1, roots: ["examples"], rules: []}\n')
        self.assertIn("schema_version must be 2", self.invoke(expected=2).stderr)
        self.configure_v2(profiles='{name: "base", builtin: "roc-package", version: 1}')
        self.assertIn("Unknown embedded profile", self.invoke(expected=2).stderr)

    def vendored_profile(self, source):
        (self.root / ".policy").mkdir(exist_ok=True)
        path = self.root / ".policy/common.roc"
        write_lf(path, source)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        return '{name: "org", path: ".policy/common.roc", definition: "profile", sha256: "' + digest + '"}', digest

    def test_schema2_pinned_vendored_profile_and_local_override(self):
        profile, digest = self.vendored_profile('profile = {schema_version: 2, rules: [{id: "spelling", kind: Spelling, channels: [Comments]}]}\n')
        write_lf(self.root / "examples/main.roc", SOURCE + '# teh\n')
        self.configure_v2(profiles=profile, overrides='{rule: "org/spelling", reason: "Domain term", changes: {accepted_words: {add: ["teh"]}}}')
        self.invoke()
        data = json.loads(self.invoke("explain-config", extra=("--path", "examples/main.roc")).stdout)
        self.assertEqual(data["rules"][0]["options"]["accepted_words"], ["teh"])
        self.assertIn(digest, data["rules"][0]["origin"])
        self.assertIn("accepted_words", data["rules"][0]["trace"][-1])
        write_lf(self.root / ".policy/common.roc", '# changed\n' + read_utf8(self.root / ".policy/common.roc"))
        self.assertIn("SHA-256 mismatch", self.invoke(expected=2).stderr)

    def test_schema2_profile_loader_rejects_symlinks_without_external_tools(self):
        profile, _ = self.vendored_profile('profile = {schema_version: 2, rules: []}\n')
        path = self.root / ".policy/common.roc"
        saved = self.root / ".policy/real.roc"
        path.rename(saved)
        make_symlink(self, path, saved)
        self.configure_v2(profiles=profile)
        self.assertIn("symlink", self.invoke(expected=2).stderr)

    def test_schema2_profile_upgrade_catches_stale_rule_ids(self):
        profile, _ = self.vendored_profile('profile = {schema_version: 2, rules: [{id: "renamed", kind: Spelling}]}\n')
        self.configure_v2(profiles=profile, overrides='{rule: "org/old-name", reason: "Old exception", changes: {level: Off}}')
        self.assertIn("unknown rule", self.invoke(expected=2).stderr)

    def test_schema2_required_and_optional_selectors_and_stale_overrides(self):
        rule = '{id: "imports", kind: ForbiddenImport, name: "Internal", include: ["missing/**"], require_match: %s}'
        self.configure_v2(rule % 'True')
        self.invoke(expected=2)
        self.configure_v2(rule % 'False')
        self.invoke()
        self.configure_v2('{id: "imports", kind: ForbiddenImport, name: "Internal"}', overrides='{rule: "imports", include: ["missing/**"], reason: "Stale exception", changes: {level: Off}}')
        self.assertIn("matches no selected", self.invoke(expected=2).stderr)

    def test_schema2_glob_and_unknown_option_errors_are_strict(self):
        for rule in ['{id: "docs", kind: PublicDocs, include: ["../outside/**"]}', '{id: "docs", kind: PublicDocs, include: ["[bad]"]}', '{id: "docs", kind: PublicDocs, severity: Warning}', '{id: "docs", kind: PublicDocs, accepted_words: ["term"]}']:
            with self.subTest(rule=rule):
                self.configure_v2(rule)
                self.invoke(expected=2)

    def test_schema2_local_constants_and_field_access_survive_composition(self):
        prefix = 'facts = {compiler: "' + PIN + '", accepted: ["teh"]}\n'
        write_lf(self.root / "examples/main.roc", SOURCE + '# teh\n')
        self.configure_v2('{id: "spelling", kind: Spelling, channels: [Comments], accepted_words: facts.accepted}', prefix=prefix)
        self.invoke()

    def test_schema2_exact_header_requirement_and_broad_helper_selection(self):
        write_lf(self.root / "examples/main.roc", 'value = 1\n')
        self.configure_v2('{id: "pin", kind: CompilerPin, include: ["examples/main.roc"], value: "' + PIN + '"}')
        self.assertIn("project/header", self.invoke(expected=1).stdout)
        self.configure_v2('{id: "pin", kind: CompilerPin, include: ["examples/**/*.roc"], value: "' + PIN + '", require_match: False}')
        self.invoke()

    def test_schema2_explanation_respects_roots_and_excluded_ancestors(self):
        self.configure_v2('{id: "imports", kind: ForbiddenImport, name: "Internal"}', extra=', exclude: ["examples/generated"]')
        excluded = json.loads(self.invoke("explain-config", extra=("--path", "examples/generated/Thing.roc")).stdout)
        self.assertTrue(excluded["excluded"])
        self.assertEqual(excluded["discovery_exclusions"], ["examples/generated"])
        self.assertFalse(excluded["rules"][0]["selected"])
        outside = json.loads(self.invoke("explain-config", extra=("--path", "elsewhere/Thing.roc")).stdout)
        self.assertFalse(outside["within_roots"])
        self.assertEqual(outside["rules"][0]["selection"], "outside discovery roots")

    def test_schema2_scoped_override_cannot_change_aggregate_require_match(self):
        self.configure_v2('{id: "docs", kind: PublicDocs}', overrides='{rule: "docs", include: ["examples/**"], reason: "Not a per-file option", changes: {require_match: False}}')
        self.assertIn("aggregate require_match", self.invoke(expected=2).stderr)

    def prepare_tests(self):
        write_lf(self.root / "examples/main.roc", 'add = |a, b| a + b\nexpect add(1, 2) == 3\nexpect add(2, 2) == 4\n')
        self.configure('')
        return json.loads(self.invoke("manifest").stdout)

    def test_manifest_is_static_discovery_only(self):
        report = self.prepare_tests()
        self.assertEqual(report["schema_version"], 1)
        self.assertEqual(len(report["files"][0]["tests"]), 2)
        self.assertNotIn("completed", report["files"][0])
        self.assertNotIn("status", report["files"][0]["tests"][0])

    def test_unused_receipt_protocol_is_not_exposed(self):
        self.invoke("verify-tests", expected=2)

    def test_no_test_inventory_is_error(self):
        self.configure('')
        self.invoke("manifest", expected=2)

    def fake_compiler(self, body):
        script = "import sys\n" + body + "\n"
        if os.name == "nt":
            # Windows starts a batch file, not a shebang script.
            write_lf(self.root / "runner.py", script)
            compiler = self.root / "runner.cmd"
            write_lf(compiler, f'@"{sys.executable}" "%~dp0runner.py" %*\r\n')
        else:
            compiler = self.root / "runner.sh"
            write_lf(compiler, f"#!{sys.executable}\n{script}")
            compiler.chmod(0o755)
        return ("--compiler", str(compiler))

    def results_body(self, *locations, count=None, cached=False):
        count = len(locations) if count is None else count
        output = [f"PASS: {path}:{line}" for path, line in locations]
        output.append(f"All ({count}) tests passed in 0.1 ms." + (" (cached)" if cached else ""))
        return "\n".join(f"print({line!r})" for line in output)

    def test_runner_uses_verbose_locations_and_normal_caching(self):
        self.prepare_tests()
        path = (self.root / "examples/main.roc").resolve()
        body = "if '--no-cache' in sys.argv[1:]: sys.exit(91)\n"
        body += "if '--verbose' not in sys.argv[1:]: sys.exit(92)\n"
        body += self.results_body((path, 2), (path, 3), cached=True)
        output = self.invoke("run-tests", extra=self.fake_compiler(body)).stdout
        self.assertIn("cached results are accepted", output)

    def test_matching_total_cannot_hide_missing_or_duplicate_locations(self):
        self.prepare_tests()
        path = (self.root / "examples/main.roc").resolve()
        for locations in [((path, 2), (path, 2)), ((path, 2), (path.parent / "Imported.roc", 1))]:
            with self.subTest(locations=locations):
                runner = self.fake_compiler(self.results_body(*locations))
                self.assertIn("expected exactly one compiler PASS", self.invoke("run-tests", expected=1, extra=runner).stdout)

    def test_summary_and_result_records_must_agree(self):
        self.prepare_tests()
        path = (self.root / "examples/main.roc").resolve()
        runner = self.fake_compiler(self.results_body((path, 2), (path, 3), count=3))
        self.invoke("run-tests", expected=2, extra=runner)

    def test_successful_output_cannot_override_failed_compiler_exit(self):
        self.prepare_tests()
        path = (self.root / "examples/main.roc").resolve()
        runner = self.fake_compiler(self.results_body((path, 2), (path, 3)) + "\nsys.exit(1)")
        self.invoke("run-tests", expected=1, extra=runner)

    def test_inline_and_imported_results_do_not_inflate_static_file_count(self):
        path = (self.root / "examples/main.roc").resolve()
        write_lf(path, "helper = |_| {\nexpect True\nTrue\n}\nexpect helper({})\n")
        self.configure('')
        report = json.loads(self.invoke("manifest").stdout)
        self.assertEqual(len(report["files"][0]["tests"]), 1)
        runner = self.fake_compiler(self.results_body((path, 2), (path, 5), (path.parent / "Imported.roc", 1)))
        self.invoke("run-tests", extra=runner)

    def test_ambiguous_static_and_inline_sites_on_one_line_fail_explicitly(self):
        write_lf(self.root / "examples/main.roc", "expect { expect True\nTrue }\n")
        self.configure('')
        self.assertIn("ambiguous", self.invoke("manifest", expected=2).stderr)

    def test_runner_source_mutation_is_not_a_pass(self):
        self.prepare_tests()
        path = (self.root / "examples/main.roc").resolve()
        runner = self.fake_compiler("with open('examples/main.roc', 'ab') as f: f.write(b'# changed\\n')\n" + self.results_body((path, 2), (path, 3)))
        self.assertIn("source changed", self.invoke("run-tests", expected=2, extra=runner).stderr)

    def test_later_invocation_cannot_mutate_an_earlier_inventoried_file(self):
        (self.root / "examples/main.roc").unlink()
        for name in ["A.roc", "B.roc"]:
            write_lf(self.root / "examples" / name, "expect True\n")
        self.configure('')
        body = (
            "target = sys.argv[2]\n"
            "if target.replace('\\\\', '/').endswith('/B.roc'):\n"
            "    with open('examples/A.roc', 'ab') as f: f.write(b'# changed\\n')\n"
            "print(f'PASS: {target}:1')\n"
            "print('All (1) tests passed in 0.1 ms.')\n"
        )
        self.assertIn("source changed", self.invoke("run-tests", expected=2, extra=self.fake_compiler(body)).stderr)

    def compiler_environment(self):
        return {key: value for key, value in os.environ.items() if key != "PATH"} | {"ROC_CACHE_DIR": str(self.root / "cache")}

    @unittest.skipUnless(COMPILER, "set ROC_POLICY_TEST_COMPILER for actual Roc execution")
    def test_real_roc_imports_inline_expectations_and_cached_results(self):
        write_lf(self.root / "examples/B.roc", "B :: [].{ value = 1 }\nexpect B.value == 1\n")
        write_lf(self.root / "examples/main.roc", "import B\nhelper = |x| {\nexpect x > 0\nx\n}\nexpect helper(B.value) == 1\n")
        self.configure('')
        runner = ("--compiler", str(Path(COMPILER).resolve()))
        self.invoke("run-tests", extra=runner, env=self.compiler_environment())
        result = self.invoke("run-tests", extra=runner, env=self.compiler_environment())
        self.assertIn("cached results are accepted", result.stdout)

    @unittest.skipUnless(COMPILER, "set ROC_POLICY_TEST_COMPILER for actual Roc execution")
    def test_real_roc_main_argument_resolves_package_aliases(self):
        write_lf(self.root / "examples/main.roc", 'app [main!] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }\nmain! = |_| Ok({})\n')
        write_lf(self.root / "examples/Helper.roc", "import cli.Stdout\nexpect True\n")
        self.configure('', ', test_roots: ["examples/Helper.roc"], test_main: "examples/main.roc"')
        self.invoke("run-tests", extra=("--compiler", str(Path(COMPILER).resolve())), env=self.compiler_environment())


CLI_URL = "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst"
HTTP_URL = "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst"
UNDECLARED_URL = "https://example.com/undeclared-bundle.tar.zst"


class CheckPinsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()

    def write(self, relative, content):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        write_lf(path, content)
        return path

    def invoke(self, expected=0, extra=()):
        result = subprocess.run(
            [str(BINARY), "check-pins", "--root", str(self.root), *extra],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            env=clean_env(), timeout=90,
        )
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_help_documents_check_pins(self):
        result = subprocess.run(
            [str(BINARY), "--help"],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            env=clean_env(), timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("check-pins", result.stdout)
        self.assertIn("--blueprint", result.stdout)
        self.assertIn("--scripts-dir", result.stdout)
        self.assertIn("--exclude", result.stdout)

    def test_passing_command_and_fetch_blueprint_forms_without_execution(self):
        self.write("scripts/check.roc", (
            "#!/usr/bin/env roc-stable\n"
            f'app [main!] {{ cli: platform "{CLI_URL}", http: "{HTTP_URL}", roc: "0.1.0" }}\n'
            'main! = |_| Ok({})\n'
        ))
        self.write("scripts/src/Helper.roc", 'Helper :: [].{\n\tmeta = { roc: "0.2.0" }\n}\n')
        self.write("package/main.roc", 'package [Thing] {}\n')
        self.write("apps/demo/main.roc", (
            f'app [main!] {{\n\tcli: platform "{CLI_URL}",\n}}\n'
            'main! = |_| {\n\trecord = { roc: "0.1.0" }\n\tOk({})\n}\n'
        ))
        blueprints = [
            (
                'app [config] { pf: platform "https://example.com/blueprint.tar.zst" }\n'
                'config = [\n'
                '\tEnvironment("dev", [\n'
                '\t\tCommand("roc-stable", "nix#rocpkgs.0.1.0"),\n'
                '\t\tRocPackages([\n'
                f'\t\t\t"{CLI_URL}",\n'
                f'\t\t\t"{HTTP_URL}",\n'
                '\t\t]),\n'
                '\t]),\n'
                ']\n'
            ),
            (
                'app [config] { pf: platform "https://example.com/blueprint.tar.zst" }\n'
                'import pf.Recipes\n'
                'config = [\n'
                '\tEnvironment("fixed-tools", [\n'
                '\t\tPrograms([Fetch("roc-stable", Recipes.roc_release("0.1.0"))]),\n'
                f'\t\tRocPackages(["{CLI_URL}", "{HTTP_URL}"]),\n'
                '\t]),\n'
                ']\n'
            ),
            (
                'app [config] { pf: platform "https://example.com/blueprint.tar.zst" }\n'
                'import pf.Recipes\n'
                'tooling = { compiler: "0.1.0" }\n'
                'config = [\n'
                '\tEnvironment("fixed-tools", [\n'
                '\t\tProgram("roc-stable", Recipes.roc_release(tooling.compiler)),\n'
                f'\t\tRocPackages(["{CLI_URL}", "{HTTP_URL}"]),\n'
                '\t]),\n'
                ']\n'
            ),
        ]
        for bp in blueprints:
            with self.subTest(bp=bp.splitlines()[1]):
                self.write("Blueprint.roc", bp)
                report = json.loads(self.invoke(extra=("--format", "json")).stdout)
                self.assertTrue(report["complete"])
                self.assertEqual(report["evidence"], "compiler-pins")
                self.assertEqual(report["issues"], [])

        # Fetch / Recipes.roc_nightly form with nightly tag
        self.write("Blueprint.roc", (
            'app [config] { pf: platform "https://example.com/blueprint.tar.zst" }\n'
            'import pf.Recipes\n'
            'config = [\n'
            '\tEnvironment("fixed-tools", [\n'
            '\t\tPrograms([Fetch("roc-stable", Recipes.roc_nightly("nightly-2026-10-18-1df370f"))]),\n'
            f'\t\tRocPackages(["{CLI_URL}", "{HTTP_URL}"]),\n'
            '\t]),\n'
            ']\n'
        ))
        self.write("scripts/check.roc", (
            "#!/usr/bin/env roc-stable\n"
            f'app [main!] {{ cli: platform "{CLI_URL}", roc: "nightly-2026-10-18-1df370f" }}\n'
            'main! = |_| Ok({})\n'
        ))
        self.invoke()

    def test_unsupported_missing_or_ambiguous_compiler_declarations_exit_2(self):
        self.write("package/main.roc", "package [A] {}\n")
        cases = [
            'config = [Environment("dev", [Expect(["roc"])])]\n',
            'config = [Environment("dev", [Command("roc-stable", "nix#pkgs.roc")])]\n',
            'config = [Environment("dev", [Command("roc-stable", "nix#rocpkgs.")])]\n',
            'config = [Environment("dev", [Fetch("roc-stable", Recipes.file("https://example.com/custom"))])]\n',
            'config = [Environment("dev", [Fetch("roc-stable", custom_fn())])]\n',
            (
                'config = [\n'
                '\tEnvironment("dev", [Command("roc-stable", "nix#rocpkgs.0.1.0")]),\n'
                '\tEnvironment("ci", [Programs([Fetch("roc-stable", Recipes.roc_release("0.2.0"))])]),\n'
                ']\n'
            ),
        ]
        for bp in cases:
            with self.subTest(bp=bp):
                self.write("Blueprint.roc", bp)
                self.invoke(expected=2)

    def test_single_line_and_multi_line_headers_and_body_record_handling(self):
        self.write("Blueprint.roc", (
            'config = [Environment("dev", [\n'
            '\tCommand("roc-stable", "nix#rocpkgs.0.1.0"),\n'
            f'\tRocPackages(["{CLI_URL}"]),\n'
            '])]\n'
        ))
        single_script = (
            "#!/usr/bin/env roc-stable\n"
            f'app [main!] {{ cli: platform "{CLI_URL}", roc: "0.1.0" }}\n'
            'main! = |_| { roc: "0.2.0" }\n'
        )
        multi_script = (
            "#!/usr/bin/env roc-stable\n"
            "app [main!] {\n"
            f'\tcli: platform "{CLI_URL}",\n'
            '\troc: "0.1.0",\n'
            "}\n"
            'main! = |_| { roc: "0.2.0" }\n'
        )
        single_product = (
            f'app [main!] {{ cli: platform "{CLI_URL}" }}\n'
            'main! = |_| { roc: "0.1.0" }\n'
        )
        multi_product = (
            "app [main!] {\n"
            f'\tcli: platform "{CLI_URL}",\n'
            "}\n"
            'main! = |_| { roc: "0.1.0" }\n'
        )
        for s_src, p_src in [(single_script, single_product), (multi_script, multi_product)]:
            self.write("scripts/run.roc", s_src)
            self.write("custom/app.roc", p_src)
            self.invoke()

        # Both single-line and multi-line forbidden product pins fail identically
        for bad_product in [
            f'app [main!] {{ cli: platform "{CLI_URL}", roc: "0.1.0" }}\nmain! = |_| Ok({{}})\n',
            f'app [main!] {{\n\tcli: platform "{CLI_URL}",\n\troc: "0.1.0",\n}}\nmain! = |_| Ok({{}})\n',
        ]:
            self.write("custom/app.roc", bad_product)
            report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
            self.assertEqual([(i["path"], i["rule"]) for i in report["issues"]], [("custom/app.roc", "pins/no-compiler-pin")])

    def test_discovers_new_top_level_dirs_and_honors_exclusions(self):
        self.write("Blueprint.roc", (
            'import pf.Recipes\n'
            'config = [Environment("dev", [Programs([Fetch("roc-stable", Recipes.roc_release("0.1.0"))])])]\n'
        ))
        self.write("brand_new_dir/sub/tool.roc", f'app [main!] {{ cli: platform "{CLI_URL}", roc: "0.1.0" }}\nmain! = |_| Ok({{}})\n')
        self.write("tests/fixtures/pinned.roc", 'package [Bad] { roc: "0.1.0" }\n')
        self.write("vendor/third_party.roc", 'platform "v" requires {} exposes [] packages { roc: "0.1.0" } provides {}\n')
        # Ignored default directories should never trigger findings
        self.write(".git/pinned.roc", 'package [Ignored] { roc: "0.1.0" }\n')
        self.write("dist/pinned.roc", 'package [Ignored] { roc: "0.1.0" }\n')
        self.write("target/pinned.roc", 'package [Ignored] { roc: "0.1.0" }\n')
        self.write("node_modules/pinned.roc", 'package [Ignored] { roc: "0.1.0" }\n')

        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        paths = [i["path"] for i in report["issues"]]
        self.assertEqual(paths, ["brand_new_dir/sub/tool.roc", "tests/fixtures/pinned.roc", "vendor/third_party.roc"])

        # Repeatable --exclude globs exclude fixtures and vendor while still catching brand_new_dir
        report2 = json.loads(self.invoke(
            expected=1,
            extra=("--format", "json", "--exclude", "tests/fixtures/**", "--exclude", "vendor/**"),
        ).stdout)
        self.assertEqual([i["path"] for i in report2["issues"]], ["brand_new_dir/sub/tool.roc"])

        # Excluding brand_new_dir too makes the repo pass
        self.invoke(extra=("--exclude", "tests/fixtures/**", "--exclude", "vendor/**", "--exclude", "brand_new_dir/**"))

    def test_reports_all_script_product_and_legacy_file_violations_together(self):
        self.write("Blueprint.roc", (
            'config = [Environment("dev", [\n'
            '\tCommand("roc-stable", "nix#rocpkgs.0.1.0"),\n'
            f'\tRocPackages(["{CLI_URL}"]),\n'
            '])]\n'
        ))
        self.write("scripts/bad_all.roc", (
            "#!/usr/bin/env roc\n"
            f'app [main!] {{\n\tcli: platform "{UNDECLARED_URL}",\n\troc: "0.2.0",\n}}\n'
            'main! = |_| Ok({})\n'
        ))
        self.write("scripts/no_shebang.roc", (
            f'app [main!] {{ cli: platform "{CLI_URL}" }}\n'
            'main! = |_| Ok({})\n'
        ))
        self.write("apps/pinned.roc", f'app [main!] {{ cli: platform "{CLI_URL}", roc: "0.1.0" }}\nmain! = |_| Ok({{}})\n')
        self.write(".roc-version", "0.1.0\n")
        self.write(".github/roc-nightly.json", '{"tag":"0.1.0"}\n')

        result = self.invoke(expected=1, extra=("--format", "json"))
        report = json.loads(result.stdout)
        self.assertTrue(report["complete"])
        observed = [(i["path"], i["rule"]) for i in report["issues"]]
        self.assertEqual(observed, [
            (".roc-version", "pins/legacy-file"),
            (".github/roc-nightly.json", "pins/legacy-file"),
            ("apps/pinned.roc", "pins/no-compiler-pin"),
            ("scripts/bad_all.roc", "pins/shebang"),
            ("scripts/bad_all.roc", "pins/compiler-pin"),
            ("scripts/bad_all.roc", "pins/roc-packages"),
            ("scripts/no_shebang.roc", "pins/shebang"),
            ("scripts/no_shebang.roc", "pins/compiler-pin"),
        ])

        # Text output includes file-specific diagnostics for each violation
        text = self.invoke(expected=1).stdout
        for needle in [
            ".roc-version:",
            ".github/roc-nightly.json:",
            "apps/pinned.roc:",
            "scripts/bad_all.roc:",
            "scripts/no_shebang.roc:",
            UNDECLARED_URL,
        ]:
            self.assertIn(needle, text)

    def test_explicit_compiler_blueprint_and_scripts_dir_options(self):
        # Explicit --compiler without Blueprint.roc passes cleanly
        self.write("tools/scripts/run.roc", (
            "#!/usr/bin/env roc-stable\n"
            f'app [main!] {{ cli: platform "{CLI_URL}", roc: "0.1.0" }}\n'
            'main! = |_| Ok({})\n'
        ))
        self.invoke(extra=("--compiler", "0.1.0", "--scripts-dir", "tools/scripts"))

        # Explicit --blueprint file is read and enforced
        self.write("alt/Blueprint.roc", (
            'config = [Environment("dev", [\n'
            '\tCommand("roc-stable", "nix#rocpkgs.0.1.0"),\n'
            f'\tRocPackages(["{HTTP_URL}"]),\n'
            '])]\n'
        ))
        report = json.loads(self.invoke(
            expected=1,
            extra=("--blueprint", "alt/Blueprint.roc", "--scripts-dir", "tools/scripts", "--format", "json"),
        ).stdout)
        self.assertEqual([(i["path"], i["rule"]) for i in report["issues"]], [("tools/scripts/run.roc", "pins/roc-packages")])

    def test_incomplete_syntax_symlinks_and_bad_cli_flags_exit_2(self):
        self.write("Blueprint.roc", 'config = [Environment("dev", [Command("roc-stable", "nix#rocpkgs.0.1.0")])]\n')
        self.write("apps/broken.roc", "x = [\n")
        report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
        self.assertFalse(report["complete"])
        (self.root / "apps/broken.roc").unlink()

        # Symlink inside workspace fails closed unless excluded
        make_symlink(self, self.root / "apps/link", self.root / "apps", target_is_directory=True)
        self.assertIn("symlink", self.invoke(expected=2).stderr)
        self.invoke(extra=("--exclude", "apps/link/**"))
        (self.root / "apps/link").unlink()

        # Invalid option combinations exit 2
        for bad in [
            ("--config", "Blueprint.roc"),
            ("--definition", "repository_policy"),
            ("--path", "apps/main.roc"),
            ("--exclude", "[invalid]"),
            ("--scripts-dir", "../outside"),
            ("--blueprint", "/abs/Blueprint.roc"),
            ("--blueprint", "C:\\abs\\Blueprint.roc"),
            ("--compiler", "bad tag with spaces"),
        ]:
            with self.subTest(bad=bad):
                self.invoke(expected=2, extra=bad)


class Schema2NewRuleCliTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        (self.root / "package").mkdir()

    def write(self, rel, content):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        write_lf(path, content)
        return path

    def configure(self, rules, overrides="", roots='["package"]'):
        extra = f", overrides: [{overrides}]" if overrides else ""
        self.write(
            "Blueprint.roc",
            f"repository_policy = {{schema_version: 2, roots: {roots}, rules: [{rules}]{extra}}}\n",
        )

    def invoke(self, command="check", expected=0, extra=()):
        result = subprocess.run(
            [str(BINARY), command, "--root", str(self.root), *extra],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            env=clean_env(), timeout=90,
        )
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_public_docs_entrypoints_derives_modules_overrides_and_explain(self):
        self.write("package/main.roc", "package [Foo, Gen] {}\n")
        self.write("package/Foo.roc", "Foo :: [A].{}\n")
        self.write("package/Gen.roc", "Gen :: [B].{}\n")
        self.configure('{id: "docs/public", kind: PublicDocs, entrypoints: ["package/main.roc"]}')
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual(
            [(i["path"], i["rule"]) for i in report["issues"]],
            [("package/Foo.roc", "documentation/public"), ("package/Gen.roc", "documentation/public")],
        )

        # File-scoped override applies to derived module Gen.roc
        self.configure(
            '{id: "docs/public", kind: PublicDocs, entrypoints: ["package/main.roc"]}',
            overrides='{rule: "docs/public", include: ["package/Gen.roc"], reason: "generated", changes: {level: Off}}',
        )
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertEqual([(i["path"], i["rule"]) for i in report["issues"]], [("package/Foo.roc", "documentation/public")])

        # explain-config --path reports derived selection
        explained = json.loads(self.invoke("explain-config", extra=("--path", "package/Foo.roc")).stdout)
        rule = explained["rules"][0]
        self.assertTrue(rule["selected"])
        self.assertEqual(rule["selection"], "derived from package entrypoint")
        unexposed = json.loads(self.invoke("explain-config", extra=("--path", "package/Internal.roc")).stdout)
        self.assertFalse(unexposed["rules"][0]["selected"])

        # Missing exposed module reports documentation/incomplete (exit 2)
        (self.root / "package/Foo.roc").unlink()
        report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
        self.assertFalse(report["complete"])
        self.assertTrue(any(i["rule"] == "documentation/incomplete" for i in report["issues"]))

    def test_new_syntax_rules_end_to_end(self):
        self.write(
            "package/Thing.roc",
            "\n".join([
                "import ../Secret",
                "import cli.Path as P",
                "import cli.Stderr as SE",
                'import "sub/../leak.bin" as leak : List(U8)',
                "import UnusedMod",
                "dead_helper = |x| x",
                "ok_fn : U64 -> Try(U64, Str)",
                "ok_fn = |x| {",
                "\t_ = Files.write!(\"a\")",
                "\t_ = SE.line!(\"ignored\")",
                "\t_ = dbg x",
                "\t_ = P.delete!(x)",
                "\t_ = Str.from_utf8_lossy(x)",
                "\tcrash \"bad message\"",
                "}",
                "Maybe : [Some(a), None]",
                "valid : U64 -> Bool",
                "valid = |_| True",
                "expect True",
                "Thing := [A].{}",
                "fallback = |xs| xs.first() ?? ...",
            ]) + "\n",
        )
        rules = ", ".join([
            '{id: "imp_pat", kind: ForbiddenImport, pattern: "../**"}',
            '{id: "file_imp", kind: ForbiddenFileImport, pattern: "**/../**"}',
            '{id: "no_dbg", kind: NoDebug}',
            '{id: "no_ph", kind: NoPlaceholders}',
            '{id: "exp_doc", kind: ExpectDocs}',
            '{id: "taut", kind: TautologicalExpect}',
            '{id: "crash_msg", kind: CrashMessageFormat}',
            '{id: "str_err", kind: NoStrError}',
            '{id: "gen_opt", kind: NoGenericOptional}',
            '{id: "ann", kind: RequireTopLevelAnnotation}',
            '{id: "bool_pfx", kind: BoolFunctionPrefix}',
            '{id: "discard", kind: NoDiscardedEffects, allow: ["Stderr.line!"]}',
            '{id: "unused_decl", kind: UnusedDeclaration}',
            '{id: "unused_imp", kind: UnusedImport}',
            '{id: "ref_lossy", kind: ForbiddenReference, name: "Str.from_utf8_lossy", replacement: "Str.from_utf8"}',
            '{id: "ref_del", kind: ForbiddenReference, name: "Path.delete!"}',
        ])
        self.configure(rules)
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertTrue(report["complete"])
        seen = {(i["rule_id"], i["rule"]) for i in report["issues"]}
        expected_pairs = {
            ("imp_pat", "architecture/import-boundary"),
            ("file_imp", "architecture/import-boundary"),
            ("no_dbg", "debug/dbg"),
            ("no_ph", "safety/placeholder"),
            ("exp_doc", "documentation/missing-expect-doc"),
            ("taut", "tests/tautological-expect"),
            ("crash_msg", "safety/crash-message"),
            ("str_err", "errors/str-error"),
            ("gen_opt", "types/generic-optional"),
            ("ann", "types/missing-annotation"),
            ("bool_pfx", "naming/bool-prefix"),
            ("discard", "errors/discarded-effect"),
            ("unused_decl", "code/unused-declaration"),
            ("unused_imp", "code/unused-import"),
            ("ref_lossy", "architecture/forbidden-reference"),
            ("ref_del", "architecture/forbidden-reference"),
        }
        self.assertEqual(seen, expected_pairs)

    def test_embedded_roc_package_v2_defaults(self):
        self.write(
            "package/Sample.roc",
            "## Sample module.\nSample := [A].{}\n\n## Run check.\nrun = |x| dbg x\n\nexpect True\n",
        )
        self.write(
            "Blueprint.roc",
            'repository_policy = {schema_version: 2, roots: ["package"], profiles: [{name: "base", builtin: "roc-package", version: 2}]}\n',
        )
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertTrue(report["complete"])
        by_id = {(i["rule_id"], i["level"]) for i in report["issues"]}
        self.assertIn(("base/no_debug", "error"), by_id)
        self.assertIn(("base/tautological_expect", "error"), by_id)
        self.assertIn(("base/unused_declaration", "warning"), by_id)
        self.assertIn(("base/require_top_level_annotation", "warning"), by_id)

    def test_workflow_pin_rules_validate_against_blueprint_constants(self):
        sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        zig_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        self.write(
            ".github/workflows/ci.yml",
            "\n".join([
                "name: CI",
                "on: [pull_request]",
                "env:",
                "  ROC_RELEASE_VERSION: 0.1.0",
                "jobs:",
                "  build:",
                "    runs-on: ubuntu-24.04",
                "    steps:",
                f"      - uses: lukewilliamboswell/roc-automation/actions/setup-blueprint@{sha}",
                f"      - uses: lukewilliamboswell/roc-automation/actions/setup-roc@{sha}",
                "        with:",
                "          version: ${{ env.ROC_RELEASE_VERSION }}",
                f"      - uses: mlugg/setup-zig@{zig_sha}",
                "        with:",
                "          version: 0.16.0",
                "      - run: |",
                "          uses: lukewilliamboswell/roc-automation/actions/setup-blueprint@deadbeef",
                "          ROC_RELEASE_VERSION: 9.9.9",
                "  release:",
                f"    uses: lukewilliamboswell/roc-automation/.github/workflows/release-package.yml@{sha}",
                "    with:",
                "      roc-version: 0.1.0",
            ]) + "\n",
        )
        self.write(
            ".github/workflows/nightly.yml",
            "\n".join([
                "name: Nightly",
                "on: [workflow_dispatch]",
                "env:",
                "  ROC_RELEASE_VERSION: latest-nightly",
                "jobs:",
                "  probe:",
                "    runs-on: ubuntu-24.04",
                "    steps:",
                f"      - uses: lukewilliamboswell/roc-automation/actions/setup-roc@{sha}",
                "        with:",
                "          version: ${{ env.ROC_RELEASE_VERSION }}",
            ]) + "\n",
        )
        self.write(
            "Blueprint.roc",
            "\n".join([
                'tooling = { compiler: "0.1.0", zig: "0.16.0", automation_sha: "' + sha + '" }',
                "repository_policy = {",
                "  schema_version: 2,",
                '  roots: [".github/workflows"],',
                "  rules: [",
                '    { id: "wf/automation", kind: WorkflowActionPin, include: [".github/workflows/*.yml"], action: "lukewilliamboswell/roc-automation", value: tooling.automation_sha },',
                '    { id: "wf/zig", kind: WorkflowInputPin, include: [".github/workflows/*.yml"], action: "mlugg/setup-zig", input: "version", value: tooling.zig },',
                '    { id: "wf/roc", kind: WorkflowInputPin, include: [".github/workflows/*.yml"], action: "lukewilliamboswell/roc-automation/actions/setup-roc", input: "version", value: tooling.compiler },',
                '    { id: "wf/env", kind: WorkflowEnvPin, include: [".github/workflows/*.yml"], name: "ROC_RELEASE_VERSION", value: tooling.compiler },',
                "  ],",
                "  overrides: [",
                '    { rule: "wf/roc", include: [".github/workflows/nightly.yml"], reason: "nightly tracks floating compiler", changes: { level: Off } },',
                '    { rule: "wf/env", include: [".github/workflows/nightly.yml"], reason: "nightly tracks floating compiler", changes: { level: Off } },',
                "  ],",
                "}",
            ]) + "\n",
        )
        # All pins align when constants match workflows.
        self.invoke()

        # explain-config reports effective workflow rule options and override traces.
        explained = json.loads(self.invoke("explain-config", extra=("--path", ".github/workflows/nightly.yml")).stdout)
        by_id = {r["id"]: r for r in explained["rules"]}
        self.assertEqual(by_id["wf/automation"]["options"]["action"], "lukewilliamboswell/roc-automation")
        self.assertEqual(by_id["wf/zig"]["options"]["input"], "version")
        self.assertEqual(by_id["wf/env"]["level"], "off")
        self.assertFalse(by_id["wf/env"]["selected"])

        # Drifting Blueprint.roc constants fails locally with exact locations.
        bp = read_utf8(self.root / "Blueprint.roc")
        write_lf(
            self.root / "Blueprint.roc",
            bp.replace('compiler: "0.1.0"', 'compiler: "0.2.0"').replace('zig: "0.16.0"', 'zig: "0.17.0"').replace(sha, "c" * 40),
        )
        report = json.loads(self.invoke(expected=1, extra=("--format", "json")).stdout)
        self.assertTrue(report["complete"])
        pairs = {(i["path"], i["rule_id"], i["rule"]) for i in report["issues"]}
        self.assertEqual(
            pairs,
            {
                (".github/workflows/ci.yml", "wf/automation", "workflow/action-pin"),
                (".github/workflows/nightly.yml", "wf/automation", "workflow/action-pin"),
                (".github/workflows/ci.yml", "wf/zig", "workflow/input-pin"),
                (".github/workflows/ci.yml", "wf/roc", "workflow/input-pin"),
                (".github/workflows/ci.yml", "wf/env", "workflow/env-pin"),
            },
        )

    def test_workflow_pin_vacuous_match_and_incomplete_yaml_fail_closed(self):
        self.write(
            ".github/workflows/ci.yml",
            "name: CI\non: [push]\njobs:\n  build:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ok\n",
        )
        self.write(
            "Blueprint.roc",
            'repository_policy = {schema_version: 2, roots: [".github/workflows"], rules: [{id: "wf/missing", kind: WorkflowActionPin, include: [".github/workflows/*.yml"], action: "mlugg/setup-zig", value: "abc"}]}\n',
        )
        # No workflow references mlugg/setup-zig: require_match fails closed (exit 2).
        self.invoke(expected=2)

        # Malformed YAML reports workflow/incomplete and exits 2.
        self.write(".github/workflows/ci.yml", "env:\n\tROC_RELEASE_VERSION: 0.1.0\n")
        report = json.loads(self.invoke(expected=2, extra=("--format", "json")).stdout)
        self.assertFalse(report["complete"])
        self.assertEqual([i["rule"] for i in report["issues"]], ["workflow/incomplete"])

        # Prose spelling rules ignore .yml files when .github/workflows is in roots.
        self.write("package/Doc.md", "Clean prose.\n")
        self.write(".github/workflows/ci.yml", "name: CI\non: [push]\nenv:\n  ROC_RELEASE_VERSION: 0.1.0\njobs:\n  build:\n    runs-on: ubuntu-24.04\n    steps:\n      - name: abandonned typo in yaml\n        run: echo ok\n")
        self.write(
            "Blueprint.roc",
            'repository_policy = {schema_version: 2, roots: ["package", ".github/workflows"], rules: [{id: "spell", kind: Spelling, include: ["**"], channels: [Prose]}, {id: "wf/env", kind: WorkflowEnvPin, include: [".github/workflows/*.yml"], name: "ROC_RELEASE_VERSION", value: "0.1.0"}]}\n',
        )
        self.invoke()


if __name__ == "__main__":
    unittest.main()
