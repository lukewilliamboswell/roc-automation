import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sbom_sidecars", ROOT / "actions/sbom-sidecars/sbom_sidecars.py")
sidecars = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sidecars)

TOOL = "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/roc-blueprint-sbom-2pLqc6Kr6KE3fw5JE4z17TMnhKYP3npqDMBTVm9K2oKP.tar.zst"
COMPILER = "nightly-2026-10-21-5349569"
PLATFORM = "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/2zwBq8cAkEPfRNMaWgtwCsVwxSJ3z9FncazjNofBXspG.tar.zst"

# A pretend tool: every subcommand records its arguments, and `bind` and
# `check` behave as the real tool's filesystem contract says they do.
FAKE_ROC = r'''#!/usr/bin/env python3
import json, os, sys, hashlib
log = open(os.environ["TOOL_LOG"], "a")
args = sys.argv[1:]
log.write(json.dumps({"cwd": os.getcwd(), "args": args}) + "\n")
if args == ["version"]:
    print(os.environ.get("FAKE_ROC_VERSION", "Roc compiler version nightly-2026-10-21-5349569")); sys.exit(0)
assert args[:2] == ["run", os.environ["EXPECTED_TOOL"]] and args[2] == "--", args
command, rest = args[3], args[4:]
features = os.environ.get("FAKE_FEATURES", "").split(",")
if command == "members":
    archive, output = rest
    data = open(archive, "rb").read()
    with open(output, "x") as out:
        json.dump({"archive": os.path.basename(archive), "sha256": hashlib.sha256(data).hexdigest(), "members": [{"name": "main.roc", "size": len(data), "sha256": hashlib.sha256(b"member:" + data).hexdigest()}, {"name": "assets/LICENSE", "size": 7, "sha256": hashlib.sha256(b"license").hexdigest()}]}, out)
    print(output); sys.exit(0)
if command == "inspect":
    spec_path, lock, composition, target, output = rest[:5]
    comp = json.load(open(composition))
    if len(rest) > 5:
        assert rest[5] == "--members" and "members" in features, rest
        listing = json.load(open(rest[6]))
        stated = {c.get("sha256") for c in comp["components"]}
        disposed = {i.get("input") for i in comp.get("inputs", [])}
        for member in listing["members"]:
            if member["sha256"] not in stated and "archive-member:%s:%s" % (member["name"], member["sha256"]) not in disposed:
                sys.stderr.write("SBOM: Invalid(\"the archive holds %s (sha256 %s), which no component states by SHA-256 and no input disposition accounts for\")\n" % (member["name"], member["sha256"])); sys.exit(1)
    if os.environ.get("INSPECT_REFUSES"):
        sys.stderr.write("SBOM: Invalid(\"" + os.environ["INSPECT_REFUSES"] + "\")\n"); sys.exit(1)
    with open(output, "x") as out:
        json.dump({"profile": os.environ.get("FAKE_PROFILE", "blueprint-spdx-3.0-v1"), "target": target, "components": [c["id"] for c in comp["components"]], "padding": comp.get("padding", ""), "coverage": comp.get("coverage", []) + [{"scope": "sbom:" + e["component"], "status": "incomplete", "reason": "No supplier SBOM: " + e["reason"], "contact": e["contact"]} for e in comp.get("unavailable_sboms", [])], "imports": [e["id"] for e in comp.get("imported_documents", [])]}, out)
    print(output); sys.exit(0)
if command == "bind":
    inventory, subject, context, artifact = rest[:4]
    subject = json.load(open(subject)); context = json.load(open(context))
    assert os.path.basename(artifact) == subject["filename"], "subject filename differs from final artifact"
    digest = hashlib.sha256(open(artifact, "rb").read()).hexdigest()
    outputs = [(artifact + ".spdx.json", "SPDX-3.0.1"), (artifact + ".cdx.json", "CycloneDX-1.7")] if len(rest) == 4 else [(rest[4], {"--spdx-2.3": "SPDX-2.3", "--cyclonedx": "CycloneDX-1.7"}.get(rest[5] if len(rest) > 5 else "", "SPDX-3.0.1"))]
    if len(rest) == 4 and "complete-manifest" in features:
        outputs.append((artifact + ".spdx-2.3.json", "SPDX-2.3"))
    for path, fmt in outputs:
        with open(path, "x") as out:
            json.dump({"format": fmt, "subject": {**subject, "sha256": digest}, "context": context, "inventory": os.path.basename(inventory)}, out)
        print(path)
    if "manifest" in features and len(rest) == 4:
        listed = [{"filename": os.path.basename(p), "format": f.lower(), "sha256": hashlib.sha256(open(p, "rb").read()).hexdigest(), "size": os.path.getsize(p)} for p, f in outputs]
        with open(artifact + ".sbom-manifest.json", "x") as out:
            json.dump({"profile": os.environ.get("FAKE_PROFILE", "blueprint-spdx-3.0-v1"), "subject": {**subject, "sha256": digest, "size": os.path.getsize(artifact)}, "inventory_sha256": hashlib.sha256(open(inventory, "rb").read()).hexdigest(), "sidecars": listed}, out)
        print(artifact + ".sbom-manifest.json")
    sys.exit(0)
if command == "check":
    options = {"--artifacts": "", "--inventory": "", "--manifest": ""}
    while rest and rest[0] in options:
        options[rest[0]] = rest[1]; rest = rest[2:]
    if options["--manifest"]:
        manifest = json.load(open(options["--manifest"]))
        assert manifest["inventory_sha256"] == hashlib.sha256(open(options["--inventory"], "rb").read()).hexdigest(), "manifest inventory digest differs"
        for entry in manifest["sidecars"]:
            path = os.path.join(os.path.dirname(options["--manifest"]), entry["filename"])
            assert hashlib.sha256(open(path, "rb").read()).hexdigest() == entry["sha256"], path + ": listed digest differs"
            rest.append(path)
        print(options["--manifest"] + ": manifest of " + manifest["subject"]["filename"] + " checks")
    for document in rest:
        doc = json.load(open(document))
        actual = hashlib.sha256(open(os.path.join(options["--artifacts"], doc["subject"]["filename"]), "rb").read()).hexdigest()
        assert actual == doc["subject"]["sha256"], document + ": subject bytes differ"
        print(document + ": " + doc["format"] + " sidecar of " + doc["subject"]["filename"] + " checks")
    sys.exit(0)
sys.exit(2)
'''

FAKE_BLUEPRINT = "#!/bin/sh\n[ \"$1\" = spec ] && { printf '(spec (name example))\\n'; exit 0; }\nexit 3\n"


def composition(**overrides):
    base = {
        "profile": "blueprint-spdx-3.0-v1",
        "components": [
            {"id": "dep", "name": "dep-abc.tar.zst", "version": "1.2.0", "producer": "Organization: Example", "license": "MIT", "license_url": "", "identity": "", "download": "", "sha256": "", "modified": "", "target": "", "origin": "source:dep"},
            {"id": "compiler", "name": "roc", "version": "nightly", "producer": "Organization: Roc", "license": "UPL-1.0", "license_url": "", "identity": "https://example.org/roc", "download": "https://example.org/roc.tar.gz", "sha256": "", "modified": "", "target": "", "origin": "reviewed"},
        ],
        "relationships": [],
        "coverage": [{"scope": "native-closure", "status": "incomplete", "reason": "unlisted", "contact": "https://example.org/security"}],
        "inputs": [],
        "imported_documents": [],
        "unavailable_sboms": [{"component": "dep", "reason": "The supplier publishes no SBOM", "contact": "https://example.org/security"}],
    }
    base.update(overrides)
    return base


class PureTests(unittest.TestCase):
    def test_shipped_workflows_choose_the_supported_nonpublishing_version(self):
        for path in (".github/workflows/release-tools.yml", "examples/sbom-chain/.github/workflows/release.yml"):
            with self.subTest(path=path):
                source = (ROOT / path).read_text()
                self.assertIn("0.0.1-dryrun", source)
                self.assertNotIn("0.0.1-dry-run", source)
                self.assertIsNotNone(sidecars.VERSION.fullmatch("0.0.1-dryrun"))

    def test_recorded_tools_are_well_formed_and_cover_the_releases_that_ship_a_tool(self):
        tools = json.loads(sidecars.SBOM_TOOLS.read_text())
        self.assertIn("0.7.0", tools)
        for version in (version for version in tools if version != "kai"):
            with self.subTest(version=version):
                entry = sidecars.sbom_tool(version)
                self.assertTrue(entry["url"].startswith("https://github.com/lukewilliamboswell/roc-blueprint/releases/download/" + version + "/roc-blueprint-sbom-"))
                self.assertEqual(entry["generator"], f"Tool: blueprint-sbom-{version}")

    def test_source_invocation_defaults_to_legacy_and_selects_explicit_protocols(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "tools.json"
            record = {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0"}
            path.write_text(json.dumps({"0.7.0": record}))
            self.assertEqual(sidecars.source_tool_command("roc", sidecars.sbom_tool("0.7.0", path)), ["roc", "run", TOOL, "--"])
            for protocol, prefix in (("roc-run-separator-v1", ["roc", "run", TOOL, "--"]),
                                     ("roc-run-direct-v1", ["roc", "run", TOOL])):
                with self.subTest(protocol=protocol):
                    path.write_text(json.dumps({"0.7.0": {**record, "source_invocation": protocol}}))
                    self.assertEqual(sidecars.source_tool_command("roc", sidecars.sbom_tool("0.7.0", path)), prefix)

    def test_invalid_source_invocation_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "tools.json"
            for value in (None, True, False, 1, [], {}, "", "direct", "roc-run-direct-v2", "roc-run-direct-v1\n"):
                path.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "source_invocation": value}}))
                with self.subTest(value=value), self.assertRaisesRegex(ValueError, "recorded SBOM source invocation"):
                    sidecars.sbom_tool("0.7.0", path)

    def test_release_versions_match_semver_without_build_metadata(self):
        for value in ("0.0.1-dry-run", "1.2.3-rc-1", "1.2.3-0", "1.2.3-0a.1-x", "1.2.3--", "1.2.3"):
            with self.subTest(value=value):
                self.assertIsNotNone(sidecars.VERSION.fullmatch(value))
        for value in ("1.2.3-", "1.2.3-.x", "1.2.3-x.", "1.2.3-x..1", "1.2.3-01", "1.2.3-x.01", "01.2.3", "1.2.3+build", "1.2.3-rc+build", "1.2.3-rc_1", "1.2.3\n"):
            with self.subTest(value=value):
                self.assertIsNone(sidecars.VERSION.fullmatch(value))

    def test_current_released_tool_has_every_native_system_and_corrected_profile(self):
        for version, compiler in (("0.11.0", "nightly-2026-10-28-bad769b"),
                                  ("0.12.0", "nightly-2026-11-07-ad3a5d2"),
                                  ("0.13.0", "nightly-2026-11-10-f7d1f19"),
                                  ("0.15.0-rc.1", "nightly-2026-11-24-ff5e544"),
                                  ("0.15.0", "nightly-2026-12-09-43f9ac8"),
                                  ("0.16.0", "0.1.0")):
            with self.subTest(version=version):
                current = sidecars.sbom_tool(version)
                self.assertEqual(set(current["binaries"]), set(sidecars.setup_blueprint.SYSTEMS.values()))
                self.assertEqual(current["compiler"], compiler)
                self.assertEqual(current["profile"], "blueprint-spdx-3.0-v2")
                self.assertEqual(current["source_invocation"], "roc-run-separator-v1" if version == "0.11.0" else "roc-run-direct-v1")
        for version in ("0.13.0", "0.15.0-rc.1", "0.15.0", "0.16.0"):
            with self.subTest(version=version):
                current = sidecars.sbom_tool(version)
                self.assertEqual(current["payload_bytes"], 16 * sidecars.MAX_JSON_BYTES)
                self.assertEqual(set(current["features"]), {"members", "manifest", "complete-manifest"})
        for version in ("0.7.0", "0.8.0"):
            self.assertEqual(sidecars.sbom_tool(version)["profile"], "blueprint-spdx-3.0-v1")
            self.assertEqual(sidecars.sbom_tool(version)["source_invocation"], "roc-run-separator-v1")

    def test_recorded_binaries_map_released_systems_to_digests(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "tools.json"
            good = {"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "binaries": {"x86_64-linux": "a" * 64}}}
            path.write_text(json.dumps(good))
            self.assertEqual(sidecars.sbom_tool("0.7.0", path)["binaries"], {"x86_64-linux": "a" * 64})
            path.write_text(json.dumps({"0.7.0": {**good["0.7.0"], "binaries": {}}}))
            self.assertEqual(sidecars.sbom_tool("0.7.0", path)["binaries"], {})
            for binaries in ({"x86_64-freebsd": "a" * 64}, {"x86_64-linux": "A" * 64}, {"x86_64-linux": "a" * 63}, ["a" * 64]):
                path.write_text(json.dumps({"0.7.0": {**good["0.7.0"], "binaries": binaries}}))
                with self.subTest(binaries=binaries), self.assertRaisesRegex(ValueError, "released systems to 64 lowercase"):
                    sidecars.sbom_tool("0.7.0", path)
        self.assertEqual(sidecars.binary_url("0.8.0", "aarch64-linux"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.8.0/blueprint-sbom-aarch64-linux")
        self.assertTrue(sidecars.binary_url("0.9.0", "x86_64-windows").endswith("/0.9.0/blueprint-sbom-x86_64-windows.exe"))
        self.assertEqual(sidecars.binary_url("0.15.0-rc.1", "x86_64-linux"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.0-rc.1/blueprint-sbom-x86_64-linux")
        self.assertEqual(sidecars.binary_url("0.15.0-rc.1", "x86_64-windows"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.0-rc.1/blueprint-sbom-x86_64-windows.exe")
        self.assertEqual(sidecars.binary_url("0.15.0", "x86_64-linux"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.0/blueprint-sbom-x86_64-linux-0.15.0")
        self.assertEqual(sidecars.binary_url("0.15.0", "x86_64-windows"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.0/blueprint-sbom-x86_64-windows-0.15.0.exe")
        self.assertEqual(sidecars.binary_url("0.15.1-rc.1", "aarch64-darwin"), "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.1-rc.1/blueprint-sbom-aarch64-darwin-0.15.1-rc.1")

    def test_a_binary_is_admitted_only_by_its_reviewed_digest(self):
        content = b"#!/bin/sh\necho tool\n"
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary) / "tool"
            seen = []

            def serving(url, destination):
                seen.append(url)
                destination.write_bytes(content)

            installed = sidecars.install_binary("0.7.0", "x86_64-linux", hashlib.sha256(content).hexdigest(), directory, serving)
            self.assertEqual(installed, directory / "blueprint-sbom-x86_64-linux")
            self.assertTrue(os.access(installed, os.X_OK))
            self.assertEqual(seen, ["https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/blueprint-sbom-x86_64-linux"])
            seen.clear()
            installed_versioned = sidecars.install_binary("0.15.0", "x86_64-windows", hashlib.sha256(content).hexdigest(), Path(temporary) / "win", serving)
            self.assertEqual(installed_versioned, Path(temporary) / "win" / "blueprint-sbom-x86_64-windows.exe")
            self.assertEqual(seen, ["https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.15.0/blueprint-sbom-x86_64-windows-0.15.0.exe"])
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                sidecars.install_binary("0.7.0", "x86_64-linux", "0" * 64, Path(temporary) / "other", serving)
            self.assertEqual(list((Path(temporary) / "other").iterdir()), [])

    def test_an_unrecorded_release_is_refused_with_the_remedy(self):
        with self.assertRaisesRegex(ValueError, "records no SBOM tool for roc-blueprint 0.6.0"):
            sidecars.sbom_tool("0.6.0")

    def test_a_tool_record_that_could_redirect_the_download_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            for url in ("https://example.org/tool.tar.zst", "http://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/roc-blueprint-sbom-abc.tar.zst", TOOL + "?x=1", TOOL.replace("0.7.0/", "0.7.0/../")):
                path = Path(temporary) / "tools.json"
                path.write_text(json.dumps({"0.7.0": {"url": url, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0"}}))
                with self.subTest(url=url), self.assertRaisesRegex(ValueError, "not an immutable roc-blueprint release bundle"):
                    sidecars.sbom_tool("0.7.0", path)
            path.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": "latest", "generator": "Tool: blueprint-sbom-0.7.0"}}))
            with self.assertRaisesRegex(ValueError, "not a Roc release tag"):
                sidecars.sbom_tool("0.7.0", path)

    def test_the_compiler_must_be_the_release_the_tool_was_built_for(self):
        self.assertTrue(sidecars.compiler_matches(f"Roc compiler version {COMPILER}\n", COMPILER))
        self.assertTrue(sidecars.compiler_matches(f"{COMPILER}\n", COMPILER))
        for output in ("", "Roc compiler version nightly-2026-10-20-7a8a800\n", f"roc {COMPILER}-dirty\n", f"other\nRoc compiler version {COMPILER}\n"):
            with self.subTest(output=output):
                self.assertFalse(sidecars.compiler_matches(output, COMPILER))

    def test_release_files_are_an_explicit_bounded_list_of_regular_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            workspace = Path(temporary)
            (workspace / "dist").mkdir()
            (workspace / "dist/app").write_bytes(b"app")
            (workspace / "dist/bundle.tar.zst").write_bytes(b"bundle")
            (workspace / "outside").write_bytes(b"outside")
            (workspace / "dist/link").symlink_to(workspace / "dist/app")
            (workspace / "dist/app.spdx.json").write_text("{}")
            self.assertEqual([p.name for p in sidecars.release_files("dist/app\n\ndist/bundle.tar.zst\n", workspace)], ["app", "bundle.tar.zst"])
            for listing, reason in (
                ("", "at least one"),
                ("dist/*", "glob"),
                ("dist/app?", "glob"),
                ("-dist/app", "glob"),
                (str(workspace / "dist/app"), "relative"),
                ("dist/../outside", "relative"),
                ("dist/missing", "missing or not a regular"),
                ("dist/link", "missing or not a regular"),
                ("dist", "missing or not a regular"),
                ("dist/app.spdx.json", "not a release subject"),
                ("dist/app\ndist/app", "share the name"),
                ("dist/app\x00", "glob"),
            ):
                with self.subTest(listing=listing), self.assertRaisesRegex(ValueError, reason):
                    sidecars.release_files(listing, workspace)
            with self.assertRaisesRegex(ValueError, "more than"):
                sidecars.release_files("\n".join(["dist/app"] * (sidecars.MAX_FILES + 1)), workspace)

    def test_reviewed_payload_bounds_and_complete_binding_are_explicit(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "tools.json"
            record = {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0"}
            for payload_mib in (True, 0, 17, "16"):
                path.write_text(json.dumps({"0.7.0": {**record, "payload_mib": payload_mib}}))
                with self.subTest(payload_mib=payload_mib), self.assertRaisesRegex(ValueError, "1 or 16 MiB"):
                    sidecars.sbom_tool("0.7.0", path)
            path.write_text(json.dumps({"0.7.0": {**record, "features": ["complete-manifest"]}}))
            with self.assertRaisesRegex(ValueError, "requires manifest"):
                sidecars.sbom_tool("0.7.0", path)

    def test_a_sidecar_left_from_an_earlier_build_is_stale_and_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            file = Path(temporary) / "app"
            file.write_bytes(b"app")
            sidecars.refuse_stale_sidecars([file])
            (Path(temporary) / "app.spdx-2.3.json").write_text("{}")
            with self.assertRaisesRegex(ValueError, "already exists and would be stale"):
                sidecars.refuse_stale_sidecars([file])
            (Path(temporary) / "app.spdx-2.3.json").unlink()
            (Path(temporary) / "app.cdx.json").symlink_to(Path(temporary) / "elsewhere")
            with self.assertRaisesRegex(ValueError, "already exists and would be stale"):
                sidecars.refuse_stale_sidecars([file])

    def test_creation_time_is_the_commit_time_in_utc(self):
        self.assertEqual(sidecars.created_from_commit("1761100800\n"), "2025-10-22T02:40:00Z")
        for value in ("", "now", "-5", "1761100800.5", "1" * 13):
            with self.subTest(value=value), self.assertRaises(ValueError):
                sidecars.created_from_commit(value)

    def test_namespace_and_subject_follow_blueprints_own_release(self):
        context = sidecars.context_for("https://github.com/o/r/sbom", "a" * 40, "app", "2", "2026-10-21T00:00:00Z", "Organization: O", "Tool: blueprint-sbom-0.7.0")
        self.assertEqual(context["namespace"], "https://github.com/o/r/sbom/" + "a" * 40 + "/app/revision-2")
        self.assertEqual(context["revision"], "2")
        subject = sidecars.subject_for("app", "1.0.0", "x86_64-linux", "https://github.com/o/r/releases/download/1.0.0")
        self.assertEqual(subject, {"filename": "app", "version": "1.0.0", "target": "x86_64-linux", "sha256": "", "url": "https://github.com/o/r/releases/download/1.0.0/app"})
        for base in ("http://example.org", "https://example.org/x?y", "https://user@example.org", "https://example.org/a b", ""):
            with self.subTest(base=base), self.assertRaises(ValueError):
                sidecars.https_base(base, "url-base")
        self.assertEqual(sidecars.https_base("https://example.org/x/", "url-base"), "https://example.org/x")

    def test_imports_file_adds_documents_but_never_opt_outs(self):
        own = composition(imported_documents=[{"id": "first", "subject": {"component": "x"}}])
        self.assertEqual(sidecars.merge_imports(own, None, ""), own)
        generated = {"profile": "roc-automation-sbom-imports-v1", "imported_documents": [{"id": "dep-sbom", "subject": {"component": "dep"}}], "unavailable_sboms_stub": [{"component": "other", "reason": "REPLACE", "contact": "REPLACE"}]}
        merged = sidecars.merge_imports(own, generated, "sbom/imports.json")
        self.assertEqual([entry["id"] for entry in merged["imported_documents"]], ["first", "dep-sbom"])
        self.assertEqual(merged["unavailable_sboms"], own["unavailable_sboms"])
        with self.assertRaisesRegex(ValueError, "repeats an import identifier"):
            sidecars.merge_imports(own, {"profile": "roc-automation-sbom-imports-v1", "imported_documents": [{"id": "first"}]}, "sbom/imports.json")
        with self.assertRaisesRegex(ValueError, "not a roc-automation-sbom-imports-v1"):
            sidecars.merge_imports(own, {"imported_documents": []}, "sbom/imports.json")
        with self.assertRaisesRegex(ValueError, "identifier"):
            sidecars.merge_imports(own, {"profile": "roc-automation-sbom-imports-v1", "imported_documents": [{"id": "../x"}]}, "sbom/imports.json")

    def test_bounded_json_refuses_duplicate_keys_symlinks_and_oversize(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "c.json"
            path.write_text('{"a": 1, "a": 2}')
            with self.assertRaisesRegex(ValueError, "repeats the key 'a'"):
                sidecars.read_bounded_json(path, "composition")
            path.write_text("[]")
            with self.assertRaisesRegex(ValueError, "JSON object"):
                sidecars.read_bounded_json(path, "composition")
            path.write_text("{" + " " * sidecars.MAX_JSON_BYTES + "}")
            with self.assertRaisesRegex(ValueError, "1 MiB"):
                sidecars.read_bounded_json(path, "composition")
            link = Path(temporary) / "l.json"
            link.symlink_to(path)
            with self.assertRaisesRegex(ValueError, "regular file"):
                sidecars.read_bounded_json(link, "composition")

    def test_dependency_report_names_bound_unavailable_missing_and_incomplete(self):
        comp = composition(components=composition()["components"] + [{"id": "tool", "origin": "program:tool:x86_64-linux"}, {"id": "lib", "origin": "source:lib"}], imported_documents=[{"id": "lib-sbom", "url": "https://e/l.spdx.json", "sha256": "f" * 64, "subject": {"component": "lib"}}])
        rows = sidecars.dependency_report(comp, {"coverage": [{"scope": "sbom:dep", "status": "incomplete", "reason": "No supplier SBOM: none", "contact": "https://e"}, {"scope": "x", "status": "complete"}]})
        self.assertEqual([(row["component"], row["state"]) for row in rows], [("dep", "unavailable"), ("tool", "missing"), ("lib", "bound"), ("sbom:dep", "incomplete")])


class EndToEndTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.workspace = self.root / "repo"
        self.workspace.mkdir()
        (self.workspace / "Blueprint.roc").write_text(f'app [config] {{ pf: platform "{PLATFORM}" }}\n\nconfig = []\n')
        (self.workspace / "Blueprint.lock").write_text("(lock)\n")
        (self.workspace / "sbom").mkdir()
        (self.workspace / "sbom/composition.json").write_text(json.dumps(composition()))
        (self.workspace / "dist").mkdir()
        (self.workspace / "dist/app").write_bytes(b"final app bytes")
        (self.workspace / "dist/bundle.tar.zst").write_bytes(b"bundle bytes")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.org", "-c", "commit.gpgsign=false"]
        subprocess.run(git + ["init", "-q"], cwd=self.workspace, check=True)
        subprocess.run(git + ["add", "."], cwd=self.workspace, check=True)
        subprocess.run(git + ["commit", "-q", "-m", "fixture"], cwd=self.workspace, check=True, env={**os.environ, "GIT_COMMITTER_DATE": "2026-10-21T01:02:03Z", "GIT_AUTHOR_DATE": "2026-10-21T01:02:03Z"})
        self.commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.workspace, text=True).strip()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.bin / "roc").write_text(FAKE_ROC)
        (self.bin / "blueprint").write_text(FAKE_BLUEPRINT)
        for name in ("roc", "blueprint"):
            (self.bin / name).chmod(0o755)
        self.log = self.root / "tool.log"
        self.runner_temp = self.root / "runner-temp"
        self.runner_temp.mkdir()
        self.env = {
            "GITHUB_WORKSPACE": str(self.workspace), "RUNNER_TEMP": str(self.runner_temp), "GITHUB_OUTPUT": str(self.root / "outputs"),
            "GITHUB_STEP_SUMMARY": str(self.root / "summary.md"), "GITHUB_SHA": self.commit, "GITHUB_SERVER_URL": "https://github.com", "GITHUB_REPOSITORY": "owner/repo",
            "GITHUB_WORKFLOW_REF": "owner/repo/.github/workflows/release.yml@refs/heads/main", "GITHUB_RUN_ID": "77", "GITHUB_RUN_ATTEMPT": "2",
            "INPUT_FILES": "dist/app\ndist/bundle.tar.zst\n", "INPUT_VERSION": "1.2.0", "INPUT_TARGET": "x86_64-linux", "INPUT_AUTHOR": "Organization: Example Ltd",
            "INPUT_ROC_BINARY": str(self.bin / "roc"), "INPUT_BLUEPRINT_BINARY": str(self.bin / "blueprint"),
            "TOOL_LOG": str(self.log), "EXPECTED_TOOL": TOOL,
        }

    def run_action(self, **extra):
        with patch.dict(os.environ, {**self.env, **extra}, clear=False):
            sidecars.main()
        return self.outputs()

    def outputs(self):
        values, lines = {}, (self.root / "outputs").read_text().splitlines()
        index = 0
        while index < len(lines):
            if "<<" in lines[index] and "=" not in lines[index].split("<<", 1)[0]:
                key, delimiter = lines[index].split("<<", 1)
                index, collected = index + 1, []
                while lines[index] != delimiter:
                    collected.append(lines[index])
                    index += 1
                values[key] = "\n".join(collected)
            else:
                key, _, value = lines[index].partition("=")
                values[key] = value
            index += 1
        return values

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_sidecars_are_bound_to_final_bytes_checked_and_listed_with_the_files(self):
        values = self.run_action()
        self.assertEqual(values["assets"].splitlines(), ["dist/app", "dist/app.cdx.json", "dist/app.spdx.json", "dist/bundle.tar.zst", "dist/bundle.tar.zst.cdx.json", "dist/bundle.tar.zst.spdx.json"])
        self.assertEqual(values["sidecars"].splitlines(), ["dist/app.cdx.json", "dist/app.spdx.json", "dist/bundle.tar.zst.cdx.json", "dist/bundle.tar.zst.spdx.json"])
        self.assertEqual(values["tool-url"], TOOL)
        self.assertEqual(values["compiler"], COMPILER)
        self.assertEqual(values["run-attempt"], "2")
        self.assertEqual(values["commit"], self.commit)
        self.assertEqual(values["created"], "2026-10-21T01:02:03Z")
        document = json.loads((self.workspace / "dist/app.spdx.json").read_text())
        self.assertEqual(document["subject"], {"filename": "app", "version": "1.2.0", "target": "x86_64-linux", "sha256": hashlib.sha256(b"final app bytes").hexdigest(), "url": "https://github.com/owner/repo/releases/download/1.2.0/app"})
        self.assertEqual(document["context"], {"namespace": f"https://github.com/owner/repo/sbom/{self.commit}/app/revision-1", "revision": "1", "created": "2026-10-21T01:02:03Z", "author": "Organization: Example Ltd", "generator": "Tool: blueprint-sbom-0.7.0"})
        bundle = json.loads((self.workspace / "dist/bundle.tar.zst.cdx.json").read_text())
        self.assertEqual(bundle["context"]["namespace"], f"https://github.com/owner/repo/sbom/{self.commit}/bundle.tar.zst/revision-1")
        commands = [call["args"][3] if call["args"][0] == "run" else call["args"][0] for call in self.calls()]
        self.assertEqual(commands, ["version", "inspect", "bind", "bind", "check", "check"])
        inspect = self.calls()[1]["args"]
        self.assertEqual(inspect[7], "x86_64-linux")
        self.assertEqual(len(inspect), 9)
        staging = Path(inspect[4]).parent
        self.assertEqual(staging.parent, self.runner_temp)
        self.assertEqual((staging / "Spec").read_text(), "(spec (name example))\n")
        self.assertEqual((staging / "Lock").read_text(), "(lock)\n")
        self.assertEqual(json.loads((staging / "composition.json").read_text()), composition())
        checks = [call["args"] for call in self.calls() if call["args"][:1] == ["run"] and call["args"][3] == "check"]
        for check, names in zip(checks, (["app.cdx.json", "app.spdx.json"], ["bundle.tar.zst.cdx.json", "bundle.tar.zst.spdx.json"])):
            self.assertEqual(check[4:8], ["--inventory", str(staging / "inventory.json"), "--artifacts", str(self.workspace / "dist")])
            self.assertEqual(sorted(Path(p).name for p in check[8:]), names)
        self.assertEqual(json.loads(Path(values["evidence"]).read_text())["subjects"][0]["inventory_sha256"], hashlib.sha256((staging / "inventory.json").read_bytes()).hexdigest())
        digests = Path(values["digests"]).read_text().splitlines()
        self.assertEqual(len(digests), 4)
        self.assertTrue(all(line.endswith(("app.spdx.json", "app.cdx.json", "bundle.tar.zst.spdx.json", "bundle.tar.zst.cdx.json")) for line in digests))
        evidence = json.loads(Path(values["evidence"]).read_text())
        self.assertEqual(evidence["format"], "roc-automation-sbom-evidence-v1")
        self.assertEqual(evidence["source"], {"server": "https://github.com", "repository": "owner/repo", "commit": self.commit})
        self.assertEqual(evidence["producer"], {"workflow": "owner/repo/.github/workflows/release.yml@refs/heads/main", "run_id": "77", "run_attempt": "2"})
        self.assertEqual(evidence["generator"]["tool"], TOOL)
        self.assertEqual(evidence["generator"]["blueprint"], "0.7.0")
        self.assertEqual([subject["name"] for subject in evidence["subjects"]], ["app", "bundle.tar.zst"])
        app = evidence["subjects"][0]
        self.assertEqual((app["path"], app["size"], app["sha256"], app["target"], app["version"], app["url"]), ("dist/app", len(b"final app bytes"), hashlib.sha256(b"final app bytes").hexdigest(), "x86_64-linux", "1.2.0", "https://github.com/owner/repo/releases/download/1.2.0/app"))
        self.assertEqual([(sidecar["name"], sidecar["format"]) for sidecar in app["sidecars"]], [("app.spdx.json", "SPDX-3.0.1"), ("app.cdx.json", "CycloneDX-1.7")])
        for sidecar in app["sidecars"]:
            self.assertEqual(sidecar["sha256"], hashlib.sha256((self.workspace / sidecar["path"]).read_bytes()).hexdigest())
            self.assertEqual(sidecar["size"], (self.workspace / sidecar["path"]).stat().st_size)
        self.assertEqual([(row["component"], row["state"]) for row in evidence["dependencies"]], [("dep", "unavailable")])
        self.assertEqual([gap["scope"] for gap in evidence["coverage"]], ["native-closure", "sbom:dep"])
        summary = (self.root / "summary.md").read_text()
        self.assertIn("| `dep` | `source:dep` | unavailable | The supplier publishes no SBOM (contact https://example.org/security) |", summary)
        self.assertIn("| `sbom:dep` | `coverage` | incomplete |", summary)
        self.assertIn("| `app` | `app.spdx.json` |", summary)

    def test_spdx_2_3_is_an_extra_rendering_from_the_same_inputs(self):
        values = self.run_action(INPUT_SPDX_2_3="true", INPUT_FILES="dist/app")
        self.assertEqual(values["assets"].splitlines(), ["dist/app", "dist/app.cdx.json", "dist/app.spdx-2.3.json", "dist/app.spdx.json"])
        document = json.loads((self.workspace / "dist/app.spdx-2.3.json").read_text())
        self.assertEqual(document["format"], "SPDX-2.3")
        evidence = json.loads(Path(values["evidence"]).read_text())
        self.assertEqual([sidecar["format"] for sidecar in evidence["subjects"][0]["sidecars"]], ["SPDX-3.0.1", "CycloneDX-1.7", "SPDX-2.3"])
        binds = [call["args"] for call in self.calls() if call["args"][:1] == ["run"] and call["args"][3] == "bind"]
        self.assertEqual(len(binds), 2)
        self.assertEqual(binds[0][4:7], binds[1][4:7])
        self.assertEqual(binds[1][-2:], [str(self.workspace / "dist/app.spdx-2.3.json"), "--spdx-2.3"])

    def test_large_reviewed_tool_binds_once_and_checks_the_complete_manifest(self):
        composition_path = self.workspace / "sbom/composition.json"
        composition_path.write_text(json.dumps(composition(padding="x" * sidecars.MAX_JSON_BYTES)))
        with self.assertRaisesRegex(ValueError, "composition exceeds the 1 MiB"):
            self.run_action(INPUT_FILES="dist/app")
        record = {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0",
                  "features": ["manifest", "complete-manifest"], "payload_mib": 16}
        registry = self.root / "tools.json"
        registry.write_text(json.dumps({"0.7.0": record}))
        with patch.object(sidecars, "SBOM_TOOLS", registry):
            values = self.run_action(INPUT_FILES="dist/app", INPUT_SPDX_2_3="true",
                                     FAKE_FEATURES="manifest,complete-manifest")
        self.assertIn("dist/app.spdx-2.3.json", values["assets"].splitlines())
        commands = [call["args"][3:] for call in self.calls() if call["args"][:1] == ["run"]]
        self.assertEqual([command[0] for command in commands], ["inspect", "bind", "check"])
        self.assertEqual(commands[-1][1::2], ["--manifest", "--inventory", "--artifacts"])
        self.assertEqual(len(commands[-1]), 7)

    def test_imports_file_joins_the_composition_before_inspect(self):
        (self.workspace / "sbom/imports.json").write_text(json.dumps({"profile": "roc-automation-sbom-imports-v1", "imported_documents": [{"id": "lib-sbom", "subject": {"component": "lib"}}], "unavailable_sboms_stub": []}))
        self.run_action(INPUT_IMPORTS="sbom/imports.json", INPUT_FILES="dist/app")
        staged = json.loads((Path(self.calls()[1]["args"][6])).read_text())
        self.assertEqual([entry["id"] for entry in staged["imported_documents"]], ["lib-sbom"])
        self.assertEqual(staged["unavailable_sboms"], composition()["unavailable_sboms"])

    def test_a_refused_composition_stops_before_any_sidecar_and_points_at_the_fetch_action(self):
        with self.assertRaisesRegex(ValueError, "dependency dep .*has no supplier SBOM.*actions/fetch-dependency-sboms"):
            self.run_action(INSPECT_REFUSES="dependency dep (source:dep) has no supplier SBOM. Import one in imported_documents")
        self.assertEqual(sorted(p.name for p in (self.workspace / "dist").iterdir()), ["app", "bundle.tar.zst"])
        self.assertFalse((self.root / "outputs").exists())

    def test_wrong_compiler_is_refused_before_anything_runs(self):
        with self.assertRaisesRegex(ValueError, f"needs compiler {COMPILER}"):
            self.run_action(FAKE_ROC_VERSION="Roc compiler version nightly-2026-10-09-258ab27")
        self.assertEqual([call["args"] for call in self.calls()], [["version"]])
        self.assertEqual(list(self.runner_temp.iterdir()), [])

    def test_the_blueprint_release_must_record_a_tool(self):
        (self.workspace / "Blueprint.roc").write_text(f'app [config] {{ pf: platform "{PLATFORM.replace("0.7.0", "0.6.0")}" }}\n')
        with self.assertRaisesRegex(ValueError, "records no SBOM tool for roc-blueprint 0.6.0"):
            self.run_action()
        self.assertFalse(self.log.exists())

    def test_checkout_must_be_the_event_commit(self):
        with self.assertRaisesRegex(ValueError, "differs from the event commit"):
            self.run_action(GITHUB_SHA="b" * 40)
        self.assertFalse((self.root / "outputs").exists())

    def test_a_stale_sidecar_fails_before_the_tool_runs(self):
        (self.workspace / "dist/app.cdx.json").write_text("{}")
        with self.assertRaisesRegex(ValueError, "would be stale"):
            self.run_action()
        self.assertFalse(self.log.exists())

    def test_malformed_inputs_are_refused(self):
        for name, value, reason in (
            ("INPUT_VERSION", "v1.2.0", "version must be"),
            ("INPUT_TARGET", "linux", "target must be"),
            ("INPUT_AUTHOR", "Example Ltd", "author must be"),
            ("INPUT_REVISION", "0", "revision must be"),
            ("INPUT_SPDX_2_3", "yes", "spdx-2-3 must be"),
            ("INPUT_URL_BASE", "http://example.org", "url-base must be"),
            ("INPUT_NAMESPACE_BASE", "https://example.org/?x", "namespace-base must be"),
            ("INPUT_ROC_BINARY", str(self.root / "missing"), "roc-binary is not an executable"),
        ):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, reason):
                self.run_action(**{name: value})
        self.assertFalse(self.log.exists())
        self.assertFalse((self.root / "outputs").exists())

    def with_source_invocation(self, protocol):
        tools = self.root / "source-tools.json"
        tools.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "source_invocation": protocol}}))
        return patch.object(sidecars, "SBOM_TOOLS", tools)

    def test_explicit_legacy_source_invocation_forwards_trailing_app_flags(self):
        with self.with_source_invocation("roc-run-separator-v1"):
            self.run_action(INPUT_FILES="dist/app", INPUT_SPDX_2_3="true")
        calls = [c["args"] for c in self.calls()]
        self.assertEqual(calls[0], ["version"])
        self.assertTrue(all(c[:3] == ["run", TOOL, "--"] for c in calls[1:]))
        self.assertTrue(any(c[-1] == "--spdx-2.3" for c in calls[1:]))
        self.assertTrue((self.workspace / "dist/app.spdx-2.3.json").is_file())

    def test_direct_source_invocation_forwards_flags_without_a_separator(self):
        legacy = 'assert args[:2] == ["run", os.environ["EXPECTED_TOOL"]] and args[2] == "--", args\ncommand, rest = args[3], args[4:]'
        direct = 'assert args[:2] == ["run", os.environ["EXPECTED_TOOL"]], args\ncommand, rest = args[2], args[3:]'
        self.assertIn(legacy, FAKE_ROC)
        (self.bin / "roc").write_text(FAKE_ROC.replace(legacy, direct))
        with self.with_source_invocation("roc-run-direct-v1"):
            self.run_action(INPUT_FILES="dist/app", INPUT_SPDX_2_3="true")
        calls = [c["args"] for c in self.calls()]
        self.assertEqual(calls[0], ["version"])
        self.assertTrue(all(c[:2] == ["run", TOOL] and c[2] in ("inspect", "bind", "check") for c in calls[1:]))
        self.assertTrue(any(c[-1] == "--spdx-2.3" for c in calls[1:]))
        self.assertTrue((self.workspace / "dist/app.spdx-2.3.json").is_file())

    def test_invalid_source_invocation_stops_before_any_program_runs(self):
        for value in (None, True, [], {}, "unknown"):
            with self.subTest(value=value), self.with_source_invocation(value), self.assertRaisesRegex(ValueError, "recorded SBOM source invocation"):
                self.run_action()
            self.assertFalse(self.log.exists())
            self.assertFalse((self.root / "outputs").exists())

    def test_direct_source_invocation_keeps_the_exact_compiler_guard(self):
        with self.with_source_invocation("roc-run-direct-v1"), self.assertRaisesRegex(ValueError, "needs compiler"):
            self.run_action(FAKE_ROC_VERSION="Roc compiler version nightly-2026-11-07-ad3a5d2")
        self.assertEqual([c["args"] for c in self.calls()], [["version"]])
        self.assertFalse((self.root / "outputs").exists())

    def test_a_recorded_native_binary_runs_without_any_compiler(self):
        # The pretend binary is the pretend roc with the `run URL --` prefix stripped.
        binary = FAKE_ROC.replace('assert args[:2] == ["run", os.environ["EXPECTED_TOOL"]] and args[2] == "--", args\ncommand, rest = args[3], args[4:]', 'command, rest = args[0], args[1:]').encode()
        digest = hashlib.sha256(binary).hexdigest()
        tools = self.root / "tools.json"
        tools.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "binaries": {"x86_64-linux": digest}}}))
        served = []

        def serving(url, destination):
            served.append(url)
            destination.write_bytes(binary)

        with patch.object(sidecars, "SBOM_TOOLS", tools), patch.object(sidecars, "source_tool_command", side_effect=AssertionError("native preference must not enter the source path")), patch.dict(os.environ, {**self.env, "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_ROC_BINARY": str(self.root / "no-such-roc"), "INPUT_FILES": "dist/app"}, clear=False):
            sidecars.main(download=serving)
        values = self.outputs()
        self.assertEqual(served, ["https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/blueprint-sbom-x86_64-linux"])
        self.assertEqual(values["tool-url"], served[0])
        self.assertEqual(values["tool-sha256"], digest)
        self.assertEqual(values["assets"].splitlines(), ["dist/app", "dist/app.cdx.json", "dist/app.spdx.json"])
        self.assertEqual([call["args"][0] for call in self.calls()], ["inspect", "bind", "check"])
        self.assertEqual(json.loads(Path(values["evidence"]).read_text())["generator"]["tool_sha256"], digest)

    def test_a_binary_with_the_wrong_digest_never_runs(self):
        tools = self.root / "tools.json"
        tools.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "binaries": {"aarch64-darwin": "1" * 64}}}))
        with patch.object(sidecars, "SBOM_TOOLS", tools), patch.dict(os.environ, {**self.env, "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64"}, clear=False), self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            sidecars.main(download=lambda url, destination: destination.write_bytes(b"other"))
        self.assertFalse(self.log.exists())
        self.assertFalse((self.root / "outputs").exists())

    def test_a_runner_without_a_recorded_binary_needs_the_compiler(self):
        with patch.dict(os.environ, {**self.env, "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_ROC_BINARY": str(self.root / "no-such-roc")}, clear=False), self.assertRaisesRegex(ValueError, "records no native SBOM tool binary for x86_64-linux"):
            sidecars.main()

    def with_features(self, *features):
        tools = self.root / "tools.json"
        tools.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "features": list(features)}}))
        return patch.object(sidecars, "SBOM_TOOLS", tools)

    def test_a_tool_that_lists_members_makes_the_archive_the_authority(self):
        with self.with_features("members"):
            values = self.run_action(INPUT_TARGET="source", INPUT_FILES="dist/bundle.tar.zst", FAKE_FEATURES="members")
        commands = [call["args"][3] if call["args"][0] == "run" else call["args"][0] for call in self.calls()]
        self.assertEqual(commands, ["version", "members", "inspect", "bind", "check"])
        inspect = [call["args"] for call in self.calls() if call["args"][:1] == ["run"] and call["args"][3] == "inspect"][0]
        self.assertEqual(inspect[-2], "--members")
        listing = json.loads(Path(inspect[-1]).read_text())
        accounted = json.loads(Path(inspect[6]).read_text())
        generated = [component for component in accounted["components"] if component["id"].startswith("member-")]
        self.assertEqual([(component["id"], component["name"], component["sha256"]) for component in generated], [("member-main.roc", "main.roc", listing["members"][0]["sha256"]), ("member-assets-LICENSE", "assets/LICENSE", listing["members"][1]["sha256"])])
        self.assertEqual([component["version"] for component in generated], ["sha256-" + member["sha256"] for member in listing["members"]])
        self.assertEqual([edge["to"] for edge in accounted["relationships"] if edge["from"] == "Subject" and edge["relation"] == "contains"], ["member-main.roc", "member-assets-LICENSE"])
        self.assertEqual(accounted["unavailable_sboms"], composition()["unavailable_sboms"])
        self.assertEqual(values["assets"].splitlines(), ["dist/bundle.tar.zst", "dist/bundle.tar.zst.cdx.json", "dist/bundle.tar.zst.spdx.json"])
        self.assertEqual(Path(values["inventory"]).name, "inventory.json")
        self.assertEqual(Path(values["inventory"]).parent.name, "subject-0")

    def test_reviewed_members_are_left_to_the_composition(self):
        with self.with_features("members"), self.assertRaisesRegex(ValueError, "the archive holds main.roc .*no component states"):
            self.run_action(INPUT_TARGET="source", INPUT_FILES="dist/bundle.tar.zst", INPUT_ARCHIVE_MEMBERS="reviewed", FAKE_FEATURES="members")
        self.assertEqual(sorted(p.name for p in (self.workspace / "dist").iterdir()), ["app", "bundle.tar.zst"])
        with self.assertRaisesRegex(ValueError, "archive-members must be"):
            self.run_action(INPUT_ARCHIVE_MEMBERS="maybe")

    def test_mixed_source_deliverables_enumerate_only_tar_zst_bundles(self):
        for name in ("examples.zip", "docs.zip", "manual.pdf"):
            (self.workspace / "dist" / name).write_bytes(("final " + name).encode())
        with self.with_features("members", "manifest"):
            values = self.run_action(INPUT_TARGET="source", INPUT_FILES="dist/bundle.tar.zst\ndist/examples.zip\ndist/docs.zip\ndist/manual.pdf", FAKE_FEATURES="members,manifest")
        calls = [call["args"] for call in self.calls() if call["args"][0] == "run"]
        self.assertEqual([Path(call[4]).name for call in calls if call[3] == "members"], ["bundle.tar.zst"])
        inspections = [call for call in calls if call[3] == "inspect"]
        self.assertEqual(len(inspections), 2)
        self.assertEqual(["--members" in call for call in inspections], [False, True])
        subjects = json.loads(Path(values["evidence"]).read_text())["subjects"]
        self.assertEqual(len({entry["sha256"] for entry in subjects}), 4)
        self.assertNotEqual(subjects[0]["inventory_sha256"], subjects[1]["inventory_sha256"])
        self.assertEqual(len({entry["inventory_sha256"] for entry in subjects[1:]}), 1)
        self.assertEqual(len(values["assets"].splitlines()), 16)

    def test_unexpected_output_profile_is_refused(self):
        with self.with_features("manifest"), self.assertRaisesRegex(ValueError, "unexpected document profile"):
            self.run_action(FAKE_FEATURES="manifest", FAKE_PROFILE="blueprint-unsupported")
        self.assertFalse((self.root / "outputs").exists())

    def test_members_are_listed_only_for_source_targets(self):
        with self.with_features("members"):
            self.run_action(INPUT_FILES="dist/app", FAKE_FEATURES="members")
        commands = [call["args"][3] if call["args"][0] == "run" else call["args"][0] for call in self.calls()]
        self.assertEqual(commands, ["version", "inspect", "bind", "check"])

    def test_a_tool_that_writes_manifests_has_them_checked_and_listed(self):
        with self.with_features("manifest"):
            values = self.run_action(INPUT_FILES="dist/app", INPUT_SPDX_2_3="true", FAKE_FEATURES="manifest")
        manifest = self.workspace / "dist/app.sbom-manifest.json"
        self.assertTrue(manifest.is_file())
        self.assertEqual(values["assets"].splitlines(), ["dist/app", "dist/app.cdx.json", "dist/app.sbom-manifest.json", "dist/app.spdx-2.3.json", "dist/app.spdx.json"])
        check = [call["args"] for call in self.calls() if call["args"][:1] == ["run"] and call["args"][3] == "check"][0]
        self.assertEqual(check[4:6], ["--manifest", str(manifest)])
        self.assertEqual([Path(p).name for p in check[10:]], ["app.spdx-2.3.json"])
        digests = {path: digest for digest, path in (line.split("  ", 1) for line in Path(values["digests"]).read_text().splitlines())}
        self.assertEqual(digests["dist/app.sbom-manifest.json"], hashlib.sha256(manifest.read_bytes()).hexdigest())
        subject = json.loads(Path(values["evidence"]).read_text())["subjects"][0]
        self.assertEqual([(entry["name"], entry["format"]) for entry in subject["sidecars"]], [("app.spdx.json", "SPDX-3.0.1"), ("app.cdx.json", "CycloneDX-1.7"), ("app.spdx-2.3.json", "SPDX-2.3"), ("app.sbom-manifest.json", "manifest")])
        self.assertEqual(subject["inventory_sha256"], json.loads(manifest.read_text())["inventory_sha256"])

    def test_a_manifest_left_from_an_earlier_build_is_stale(self):
        (self.workspace / "dist/app.sbom-manifest.json").write_text("{}")
        with self.assertRaisesRegex(ValueError, "would be stale"):
            self.run_action()
        self.assertFalse(self.log.exists())

    def test_member_components_skip_what_the_review_states(self):
        listing = {"members": [{"name": "main.roc", "sha256": "a" * 64}, {"name": "LICENSE", "sha256": "b" * 64}, {"name": "fonts/x.ttf", "sha256": "c" * 64}, {"name": "fonts x.ttf", "sha256": "d" * 64}]}
        comp = {"components": [{"id": "src", "sha256": "a" * 64}, {"id": "member-fonts-x.ttf", "sha256": ""}], "relationships": [], "inputs": [{"input": "archive-member:LICENSE:" + "b" * 64, "component": "", "reason": "notice"}]}
        merged = sidecars.member_components(comp, listing)
        self.assertEqual([component["id"] for component in merged["components"]], ["src", "member-fonts-x.ttf", "member-fonts-x.ttf-2", "member-fonts-x.ttf-3"])
        self.assertEqual(merged["components"][2]["identity"], "urn:blueprint:archive-member:fonts/x.ttf:" + "c" * 64)
        self.assertEqual(comp["components"][0], {"id": "src", "sha256": "a" * 64})
        with self.assertRaisesRegex(ValueError, "members listing must name"):
            sidecars.member_components(comp, {"members": [{"name": "x"}]})

    def test_recorded_features_are_a_known_subset(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "tools.json"
            for features in (["members", "manifest"], [], ["manifest"]):
                path.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "features": features}}))
                self.assertEqual(sidecars.sbom_tool("0.7.0", path)["features"], features)
            for features in (["manifests"], "members", ["members", "members"]):
                path.write_text(json.dumps({"0.7.0": {"url": TOOL, "compiler": COMPILER, "generator": "Tool: blueprint-sbom-0.7.0", "features": features}}))
                with self.subTest(features=features), self.assertRaisesRegex(ValueError, "subset of members, manifest"):
                    sidecars.sbom_tool("0.7.0", path)

    def test_source_target_and_explicit_bases_are_passed_through(self):
        values = self.run_action(INPUT_TARGET="source", INPUT_FILES="dist/bundle.tar.zst", INPUT_URL_BASE="https://example.org/releases/1.2.0/", INPUT_NAMESPACE_BASE="https://example.org/sbom", INPUT_REVISION="3")
        document = json.loads((self.workspace / "dist/bundle.tar.zst.spdx.json").read_text())
        self.assertEqual(document["subject"]["target"], "source")
        self.assertEqual(document["subject"]["url"], "https://example.org/releases/1.2.0/bundle.tar.zst")
        self.assertEqual(document["context"]["namespace"], f"https://example.org/sbom/{self.commit}/bundle.tar.zst/revision-3")
        self.assertEqual(self.calls()[1]["args"][7], "source")
        self.assertEqual(values["assets"].splitlines(), ["dist/bundle.tar.zst", "dist/bundle.tar.zst.cdx.json", "dist/bundle.tar.zst.spdx.json"])


if __name__ == "__main__":
    unittest.main()
