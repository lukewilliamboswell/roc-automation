import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[1] / "actions/publish-build-inputs/publish_build_inputs.py"
spec = importlib.util.spec_from_file_location("publish_build_inputs", MODULE)
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class BuildInputPublisherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = patch.dict(os.environ, GITHUB_REPOSITORY="owner/project", DEFAULT_BRANCH="main",
                              GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REF="refs/heads/main",
                              GITHUB_SHA="a" * 40, GITHUB_OUTPUT=str(self.root / "output"))
        self.env.start()
        self.addCleanup(self.env.stop)

    def candidate(self):
        archive = self.root / "link-inputs-x64glibc.tar"
        archive.write_bytes(b"archive")
        manifest = {
            "schema_version": 1, "kind": "link-inputs",
            "source": {"repository": "owner/project", "sha": "b" * 40,
                       "ref": "refs/heads/feature",
                       "workflow": "owner/project/.github/workflows/link-inputs.yml",
                       "input_fingerprint": "c" * 64},
            "assets": {"x64glibc": {"asset": archive.name, "size": archive.stat().st_size,
                                      "sha256": hashlib.sha256(archive.read_bytes()).hexdigest()}},
        }
        (self.root / "build-input-release.json").write_text(json.dumps(manifest, sort_keys=True) + "\n")
        return manifest

    def test_candidate_is_bound_to_exact_branch_workflow_and_bytes(self):
        manifest = self.candidate()
        observed, encoded, kind = p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        self.assertEqual(observed, manifest)
        self.assertEqual(kind, "link-inputs")
        self.assertEqual(hashlib.sha256(encoded).hexdigest(),
                         hashlib.sha256((self.root / "build-input-release.json").read_bytes()).hexdigest())
        (self.root / "link-inputs-x64glibc.tar").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "differs"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def component_builds(self):
        return {"native-library": {
            "schema_version": 1, "provider": "independent", "build_identity": "native:opaque:recipe",
            "snapshot_digest": "sha256:" + "e" * 64,
            "snapshot": {"name": "native-library", "nodes": [{"declarations": "inert data"}]},
            "artifact": {"name": "native-library-linux.tar", "sha256": "f" * 64, "size": 42},
        }}

    def test_component_build_evidence_is_preserved_in_manifest_bound_lock(self):
        manifest = dict(self.candidate(), schema_version=2, component_builds=self.component_builds())
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with patch.object(p.subprocess, "run", side_effect=AssertionError("must not execute evidence")):
            observed, _, _ = p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
            lock = json.loads(p.make_lock(observed, "inputs-sha256-x", "c" * 64, "inputs.lock.json"))
        self.assertEqual(lock["schema_version"], 2)
        self.assertEqual(lock["component_builds"], manifest["component_builds"])
        self.assertEqual(lock["source"], manifest["source"])
        self.assertEqual(lock["targets"], manifest["assets"])

    def test_bad_component_evidence_never_becomes_a_publishable_candidate(self):
        for change in ({"provider": ""}, {"build_identity": ""}, {"build_identity": "recipe\ncommand"},
                       {"snapshot_digest": "e" * 64}, {"snapshot": []}, {"schema_version": True},
                       {"artifact": {"name": "../escape.tar", "sha256": "f" * 64, "size": 42}},
                       {"artifact": {"name": "native.tar", "sha256": "f" * 64, "size": True}}):
            with self.subTest(change=change):
                builds = self.component_builds()
                builds["native-library"].update(change)
                manifest = dict(self.candidate(), schema_version=2, component_builds=builds)
                (self.root / "build-input-release.json").write_text(json.dumps(manifest))
                with self.assertRaisesRegex(ValueError, "component"):
                    p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_component_schema_cannot_relax_source_or_final_byte_binding(self):
        manifest = dict(self.candidate(), schema_version=2, component_builds=self.component_builds())
        manifest["source"]["sha"] = "a" * 40
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "source identity"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        manifest["source"]["sha"] = "b" * 40
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        (self.root / "link-inputs-x64glibc.tar").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "differs"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_default_branch_dispatch_is_the_only_privileged_entry(self):
        with patch.object(p, "api", return_value={"object": {"sha": "a" * 40}}):
            p.require_default_dispatch()
        for event, ref in (("pull_request", "refs/heads/main"),
                           ("workflow_dispatch", "refs/heads/feature"),
                           ("workflow_dispatch", "refs/tags/main")):
            with self.subTest(event=event, ref=ref), patch.dict(
                    os.environ, GITHUB_EVENT_NAME=event, GITHUB_REF=ref):
                with self.assertRaises(ValueError):
                    p.require_default_dispatch()

    def test_signed_commit_is_lease_guarded_and_lock_only(self):
        responses = [
            {"data": {"createCommitOnBranch": {"commit": {"oid": "d" * 40}}}},
            {"commit": {"verification": {"verified": True}},
             "files": [{"filename": "link-inputs.lock.json"}]},
            {"head": {"sha": "d" * 40}},
        ]
        with patch.object(p, "api", side_effect=responses) as api:
            result = p.signed_lock_commit("7", "feature", "b" * 40,
                                          "link-inputs.lock.json", b"{}\n", "deps-link-inputs-sha256-x")
        self.assertEqual(result, "d" * 40)
        request = api.call_args_list[0].args[1]["variables"]["input"]
        self.assertEqual(request["expectedHeadOid"], "b" * 40)
        self.assertEqual([item["path"] for item in request["fileChanges"]["additions"]],
                         ["link-inputs.lock.json"])

    def test_signed_commit_tolerates_stale_pr_projection_of_leased_head(self):
        responses = [
            {"data": {"createCommitOnBranch": {"commit": {"oid": "d" * 40}}}},
            {"commit": {"verification": {"verified": True}},
             "files": [{"filename": "link-inputs.lock.json"}]},
            {"head": {"sha": "b" * 40}},
            {"head": {"sha": "d" * 40}},
        ]
        with (patch.object(p, "api", side_effect=responses),
              patch.object(p.time, "sleep") as sleep):
            result = p.signed_lock_commit("7", "feature", "b" * 40,
                                          "link-inputs.lock.json", b"{}\n",
                                          "deps-link-inputs-sha256-x")
        self.assertEqual(result, "d" * 40)
        sleep.assert_called_once_with(2)

    def test_signed_commit_rejects_an_unexpected_pr_head(self):
        responses = [
            {"data": {"createCommitOnBranch": {"commit": {"oid": "d" * 40}}}},
            {"commit": {"verification": {"verified": True}},
             "files": [{"filename": "link-inputs.lock.json"}]},
            {"head": {"sha": "e" * 40}},
        ]
        with (patch.object(p, "api", side_effect=responses),
              patch.object(p.time, "sleep") as sleep):
            with self.assertRaisesRegex(ValueError, "did not advance"):
                p.signed_lock_commit("7", "feature", "b" * 40,
                                     "link-inputs.lock.json", b"{}\n",
                                     "deps-link-inputs-sha256-x")
        sleep.assert_not_called()

    def test_lock_paths_cannot_escape_or_select_arbitrary_files(self):
        for value in ("../lock.json", "/lock.json", "README.md", "deep/path/to/too/many.lock.json"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                p.checked_lock_path(value)
        self.assertEqual(p.checked_lock_path("link-inputs.lock.json"), "link-inputs.lock.json")

    def test_publication_requires_repository_immutability(self):
        manifest = self.candidate()
        release = {"id": 42, "tag_name": "link-inputs-sha256-" + "d" * 64, "target_commitish": "b" * 40, "assets": [
            {"name": "build-input-release.json", "size": (self.root / "build-input-release.json").stat().st_size},
            {"name": "link-inputs.lock.json", "size": 3},
            {"name": "link-inputs-x64glibc.tar", "size": 7},
        ], "draft": False, "immutable": False}
        with (patch.object(p, "release_by_tag", return_value=release),
              patch.object(p, "api", return_value=release),
              patch.object(p, "verify_release_download")):
            with self.assertRaisesRegex(ValueError, "not immutable"):
                p.publish(self.root, manifest, "d" * 64, "link-inputs-sha256-" + "d" * 64,
                          "link-inputs.lock.json", b"{}\n", "https://example.invalid/run")

    def test_release_recovery_redownloads_and_hashes_every_asset(self):
        files = []
        records = []
        for i, (name, data) in enumerate((("one", b"same-size-a"), ("two", b"second"))):
            path = self.root / name
            path.write_bytes(data)
            files.append(path)
            records.append({"name": name, "id": i + 1})

        def fake_run(command, *, stdout):
            identifier = int(command[2].rsplit("/", 1)[-1])
            stdout.write(b"same-size-b" if identifier == 1 else b"second")

        with patch.object(p, "run", side_effect=fake_run):
            with self.assertRaisesRegex(ValueError, "one"):
                p.verify_release_download({"assets": records}, files)

    def test_existing_run_must_match_current_pr_and_successful_dispatch(self):
        run = {"event": "workflow_dispatch", "head_sha": "b" * 40,
               "head_branch": "feature", "path": ".github/workflows/link-inputs.yml",
               "head_repository": {"full_name": "owner/project"},
               "status": "completed", "conclusion": "success", "html_url": "run-url"}
        with patch.object(p, "api", return_value=run):
            self.assertEqual(p.completed_run("123", "link-inputs.yml", "feature", "b" * 40),
                             ("123", "run-url"))
        for change in ({"event": "pull_request"}, {"head_sha": "c" * 40},
                       {"head_branch": "other"}, {"path": ".github/workflows/other.yml"},
                       {"head_repository": {"full_name": "fork/project"}},
                       {"status": "in_progress"}, {"conclusion": "failure"},
                       {"conclusion": "cancelled"}):
            with self.subTest(change=change), patch.object(p, "api", return_value={**run, **change}):
                with self.assertRaises(ValueError):
                    p.completed_run("123", "link-inputs.yml", "feature", "b" * 40)
        with patch.object(p, "api") as api:
            with self.assertRaises(ValueError):
                p.completed_run("../other", "link-inputs.yml", "feature", "b" * 40)
            api.assert_not_called()

    def test_release_recovery_finds_a_draft_beyond_the_first_page(self):
        wanted = {"id": 42, "tag_name": "wanted", "draft": True}
        with patch.object(p, "api", side_effect=[[{"tag_name": str(i)} for i in range(100)], [wanted]]) as api:
            self.assertEqual(p.release_by_tag("wanted"), wanted)
            self.assertTrue(api.call_args.args[0].endswith("page=2"))

    def test_new_draft_uses_returned_id_without_rediscovering_through_listing(self):
        manifest = self.candidate()
        tag = "link-inputs-sha256-" + "d" * 64
        draft = {"id": 42, "tag_name": tag, "target_commitish": "b" * 40, "draft": True}
        uploads = []
        def upload(command):
            self.assertIn("/releases/42/assets?name=", command[4])
            path = Path(command[-1])
            record = {"id": len(uploads) + 1, "name": path.name, "size": path.stat().st_size}
            uploads.append(record)
            return json.dumps(record)
        def api(endpoint, data=None, method=None):
            if endpoint.endswith("/releases"):
                self.assertTrue(data["draft"])
                return dict(draft)
            self.assertTrue(endpoint.endswith("/releases/42"))
            if method == "PATCH":
                draft["draft"] = False
            return {**draft, "assets": list(uploads), "immutable": not draft["draft"]}
        with (patch.object(p, "release_by_tag", return_value=None) as lookup,
              patch.object(p, "api", side_effect=api), patch.object(p, "run", side_effect=upload),
              patch.object(p, "verify_release_download") as verify):
            p.publish(self.root, manifest, "d" * 64, tag, "link-inputs.lock.json", b"{}\n", "run-url")
            lookup.assert_called_once_with(tag)
            self.assertEqual(verify.call_args.args[0]["id"], 42)
            self.assertEqual(len(uploads), 3)

    def test_recovery_never_publishes_a_draft_with_mismatched_bytes(self):
        manifest = self.candidate()
        tag = "link-inputs-sha256-" + "d" * 64
        release = {"id": 42, "tag_name": tag, "target_commitish": "b" * 40, "draft": True,
                   "assets": [{"id": i, "name": name, "size": size} for i, (name, size) in enumerate([
                       ("build-input-release.json", (self.root / "build-input-release.json").stat().st_size),
                       ("link-inputs.lock.json", 3), ("link-inputs-x64glibc.tar", 7)])]}
        with (patch.object(p, "release_by_tag", return_value=release),
              patch.object(p, "verify_release_download", side_effect=ValueError("digest mismatch")),
              patch.object(p, "api") as api):
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                p.publish(self.root, manifest, "d" * 64, tag, "link-inputs.lock.json", b"{}\n", "run-url")
            api.assert_not_called()

    def test_resume_reverifies_candidate_and_attestations_without_dispatch(self):
        env = {"INPUT_PULL_REQUEST": "31", "INPUT_PRODUCER_WORKFLOW": "link-inputs.yml",
               "INPUT_CANDIDATE_ARTIFACT": "candidate", "INPUT_LOCK_PATH": "link-inputs.lock.json",
               "INPUT_RELEASE_PREFIX": "link-inputs", "INPUT_PRODUCER_RUN": "123"}
        manifest = self.candidate()
        encoded = (self.root / "build-input-release.json").read_bytes()
        with (patch.dict(os.environ, env), patch.object(p, "require_default_dispatch"),
              patch.object(p, "pr_source", return_value=("feature", "b" * 40)),
              patch.object(p, "completed_run", return_value=("123", "run-url")) as selected,
              patch.object(p, "dispatch_and_wait") as dispatch,
              patch.object(p, "download_candidate", return_value=self.root),
              patch.object(p, "validate_candidate", wraps=p.validate_candidate) as validate,
              patch.object(p, "verify_attestations") as attest,
              patch.object(p, "publish") as publish, patch.object(p, "signed_lock_commit", return_value="c" * 40)):
            p.main()
            selected.assert_called_once_with("123", "link-inputs.yml", "feature", "b" * 40)
            dispatch.assert_not_called()
            validate.assert_called_once()
            attest.assert_called_once_with(self.root, manifest)
            self.assertEqual(publish.call_args.args[2], hashlib.sha256(encoded).hexdigest())

    def make_sbom_documents(self, target, archive_name, archive_bytes, *, version="0.1.0",
                            include_spdx23=True, include_manifest=True, subject_sha_override=None,
                            subject_target_override=None):
        digest = subject_sha_override or hashlib.sha256(archive_bytes).hexdigest()
        stated_target = subject_target_override or target
        namespace = f"https://github.com/owner/project/sbom/{'b' * 40}/{archive_name}/revision-1"
        comment = json.dumps({"target": stated_target})
        spdx3 = {
            "@graph": [
                {"type": "CreationInfo", "specVersion": "3.0.1"},
                {"type": "SpdxDocument", "spdxId": namespace + "#spdx/document", "rootElement": [namespace + "#Subject"]},
                {"type": "software_Package", "spdxId": namespace + "#Subject", "name": archive_name,
                 "software_packageVersion": version, "comment": comment,
                 "verifiedUsing": [{"algorithm": "sha256", "hashValue": digest}]},
            ]
        }
        cdx = {
            "bomFormat": "CycloneDX", "specVersion": "1.7",
            "serialNumber": "urn:uuid:5998af92-9ec5-8bf2-8f95-44417875cd13",
            "metadata": {
                "component": {
                    "bom-ref": "Subject", "name": archive_name, "version": version,
                    "hashes": [{"alg": "SHA-256", "content": digest}],
                    "properties": [{"name": "blueprint:target", "value": stated_target}],
                }
            },
        }
        spdx23 = {
            "spdxVersion": "SPDX-2.3", "SPDXID": "SPDXRef-DOCUMENT",
            "documentNamespace": namespace, "documentDescribes": ["SPDXRef-Subject"],
            "packages": [{
                "SPDXID": "SPDXRef-Subject", "name": archive_name, "versionInfo": version,
                "comment": comment,
                "checksums": [{"algorithm": "SHA256", "checksumValue": digest}],
            }],
        }
        docs = [(".spdx.json", "spdx-3.0.1", spdx3), (".cdx.json", "cyclonedx-1.7", cdx)]
        if include_spdx23:
            docs.append((".spdx-2.3.json", "spdx-2.3", spdx23))
        records = []
        manifest_sidecars = []
        for suffix, fmt, payload in docs:
            name = archive_name + suffix
            raw = (json.dumps(payload, sort_keys=True) + "\n").encode("utf-8")
            (self.root / name).write_bytes(raw)
            sha = hashlib.sha256(raw).hexdigest()
            records.append({
                "asset": name, "size": len(raw), "sha256": sha, "format": fmt,
                "subject": {"target": target, "asset": archive_name,
                            "sha256": hashlib.sha256(archive_bytes).hexdigest()},
            })
            manifest_sidecars.append({"filename": name, "format": fmt, "sha256": sha, "size": len(raw)})
        if include_manifest:
            manifest_name = archive_name + ".sbom-manifest.json"
            manifest_doc = {
                "profile": "blueprint-spdx-3.0-v2",
                "subject": {
                    "filename": archive_name, "version": version, "target": stated_target,
                    "sha256": digest, "size": len(archive_bytes),
                },
                "sidecars": manifest_sidecars,
            }
            raw = (json.dumps(manifest_doc, sort_keys=True) + "\n").encode("utf-8")
            (self.root / manifest_name).write_bytes(raw)
            records.append({
                "asset": manifest_name, "size": len(raw), "sha256": hashlib.sha256(raw).hexdigest(),
                "format": "sbom-manifest",
                "subject": {"target": target, "asset": archive_name,
                            "sha256": hashlib.sha256(archive_bytes).hexdigest()},
            })
        return records

    def candidate_v3(self, *, with_component_builds=False, include_spdx23=True, include_manifest=True):
        base = self.candidate()
        archive_bytes = (self.root / "link-inputs-x64glibc.tar").read_bytes()
        sidecars = self.make_sbom_documents(
            "x64glibc", "link-inputs-x64glibc.tar", archive_bytes,
            include_spdx23=include_spdx23, include_manifest=include_manifest,
        )
        manifest = {**base, "schema_version": 3, "sbom_sidecars": {"x64glibc": sidecars}}
        if with_component_builds:
            manifest["component_builds"] = self.component_builds()
        (self.root / "build-input-release.json").write_text(json.dumps(manifest, sort_keys=True) + "\n")
        return manifest

    def test_schema_1_and_2_reject_sbom_sidecars_and_undeclared_sidecar_files(self):
        base = self.candidate()
        (self.root / "link-inputs-x64glibc.tar.spdx.json").write_text("{}\n")
        with self.assertRaisesRegex(ValueError, "undeclared"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        (self.root / "link-inputs-x64glibc.tar.spdx.json").unlink()
        for version, extra in ((1, {}), (2, {"component_builds": self.component_builds()})):
            with self.subTest(version=version):
                manifest = {**base, "schema_version": version, **extra, "sbom_sidecars": {}}
                (self.root / "build-input-release.json").write_text(json.dumps(manifest))
                with self.assertRaisesRegex(ValueError, "unsupported"):
                    p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_schema_3_validates_bound_sidecars_and_preserves_them_in_lock(self):
        for with_components in (False, True):
            with self.subTest(with_components=with_components):
                manifest = self.candidate_v3(with_component_builds=with_components)
                with patch.object(p.subprocess, "run", side_effect=AssertionError("must not execute candidate")):
                    observed, _, kind = p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
                    lock = json.loads(p.make_lock(observed, "inputs-sha256-x", "c" * 64, "inputs.lock.json"))
                self.assertEqual(kind, "link-inputs")
                self.assertEqual(observed, manifest)
                self.assertEqual(lock["schema_version"], 3)
                self.assertEqual(lock["sbom_sidecars"], manifest["sbom_sidecars"])
                self.assertEqual(lock["targets"], manifest["assets"])
                if with_components:
                    self.assertEqual(lock["component_builds"], manifest["component_builds"])
                else:
                    self.assertNotIn("component_builds", lock)

    def test_schema_3_refuses_wrong_subject_hash_target_or_archive_name(self):
        # Manifest subject sha256 pointing at an earlier aggregate archive rather than the final tar.
        manifest = self.candidate_v3()
        manifest["sbom_sidecars"]["x64glibc"][0]["subject"]["sha256"] = "0" * 64
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "subject binding differs"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Manifest subject target or archive name wrong.
        for field, bad_value in (("target", "arm64glibc"), ("asset", "other.tar")):
            with self.subTest(manifest_subject_field=field):
                manifest = self.candidate_v3()
                manifest["sbom_sidecars"]["x64glibc"][0]["subject"][field] = bad_value
                (self.root / "build-input-release.json").write_text(json.dumps(manifest))
                with self.assertRaisesRegex(ValueError, "subject binding differs"):
                    p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Sidecar JSON document claiming a different subject hash (even if manifest hash is updated!).
        base = self.candidate()
        archive_bytes = (self.root / "link-inputs-x64glibc.tar").read_bytes()
        bad_docs = self.make_sbom_documents(
            "x64glibc", "link-inputs-x64glibc.tar", archive_bytes,
            subject_sha_override="e" * 64,
        )
        manifest = {**base, "schema_version": 3, "sbom_sidecars": {"x64glibc": bad_docs}}
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "subject differs from final target archive"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Sidecar JSON document claiming a different target.
        bad_target_docs = self.make_sbom_documents(
            "x64glibc", "link-inputs-x64glibc.tar", archive_bytes,
            subject_target_override="arm64glibc",
        )
        manifest = {**base, "schema_version": 3, "sbom_sidecars": {"x64glibc": bad_target_docs}}
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "subject differs from final target archive"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_schema_3_refuses_mismatched_sbom_manifest(self):
        manifest = self.candidate_v3()
        sbom_manifest_path = self.root / "link-inputs-x64glibc.tar.sbom-manifest.json"
        doc = json.loads(sbom_manifest_path.read_text())
        doc["sidecars"][0]["sha256"] = "1" * 64
        raw = (json.dumps(doc) + "\n").encode("utf-8")
        sbom_manifest_path.write_bytes(raw)
        manifest["sbom_sidecars"]["x64glibc"][-1]["size"] = len(raw)
        manifest["sbom_sidecars"]["x64glibc"][-1]["sha256"] = hashlib.sha256(raw).hexdigest()
        (self.root / "build-input-release.json").write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "SBOM manifest sidecar differs"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_schema_3_refuses_altered_missing_duplicate_escaping_symlink_and_extra_files(self):
        manifest = self.candidate_v3()
        spdx_path = self.root / "link-inputs-x64glibc.tar.spdx.json"
        saved = spdx_path.read_bytes()

        # Altered bytes.
        spdx_path.write_bytes(saved + b" ")
        with self.assertRaisesRegex(ValueError, "differs from its manifest"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Missing file.
        spdx_path.unlink()
        with self.assertRaisesRegex(ValueError, "missing or unreadable"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Symlink.
        outside = self.root.with_name(self.root.name + "-outside-sbom.json")
        outside.write_bytes(saved)
        self.addCleanup(lambda: outside.unlink(missing_ok=True))
        spdx_path.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "symlink"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        spdx_path.unlink()
        spdx_path.write_bytes(saved)

        # Hard-link alias.
        alias = self.root.with_name(self.root.name + "-hardlink-sbom.json")
        os.link(spdx_path, alias)
        self.addCleanup(lambda: alias.unlink(missing_ok=True))
        with self.assertRaisesRegex(ValueError, "regular unaliased"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        alias.unlink()

        # Undeclared extra file.
        extra = self.root / "extra.json"
        extra.write_text("{}\n")
        with self.assertRaisesRegex(ValueError, "undeclared"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)
        extra.unlink()

        # Escaping filename & duplicate format.
        bad = self.candidate_v3()
        bad["sbom_sidecars"]["x64glibc"][0]["asset"] = "../escape.spdx.json"
        (self.root / "build-input-release.json").write_text(json.dumps(bad))
        with self.assertRaisesRegex(ValueError, "invalid SBOM sidecar filename"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        dup = self.candidate_v3()
        dup["sbom_sidecars"]["x64glibc"].append(dict(dup["sbom_sidecars"]["x64glibc"][0]))
        (self.root / "build-input-release.json").write_text(json.dumps(dup))
        with self.assertRaisesRegex(ValueError, "invalid sbom_sidecars list|duplicate SBOM sidecar format"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

        # Bare sbom-manifest without any SBOM document.
        bare = self.candidate_v3()
        bare["sbom_sidecars"]["x64glibc"] = [bare["sbom_sidecars"]["x64glibc"][-1]]
        (self.root / "build-input-release.json").write_text(json.dumps(bare))
        with self.assertRaisesRegex(ValueError, "at least one SBOM document"):
            p.validate_candidate(self.root, "link-inputs.yml", "feature", "b" * 40)

    def test_schema_3_verifies_attestations_for_manifest_archives_and_every_sidecar(self):
        manifest = self.candidate_v3()
        with patch.object(p.subprocess, "run") as run:
            p.verify_attestations(self.root, manifest)
        verified_paths = [Path(call.args[0][3]).name for call in run.call_args_list]
        self.assertEqual(
            verified_paths,
            [
                "build-input-release.json",
                "link-inputs-x64glibc.tar",
                "link-inputs-x64glibc.tar.spdx.json",
                "link-inputs-x64glibc.tar.cdx.json",
                "link-inputs-x64glibc.tar.spdx-2.3.json",
                "link-inputs-x64glibc.tar.sbom-manifest.json",
            ],
        )

    def test_schema_3_uploads_readbacks_and_recovers_complete_set_including_sidecars(self):
        manifest = self.candidate_v3()
        tag = "link-inputs-sha256-" + "d" * 64
        lock_bytes = p.make_lock(manifest, tag, "d" * 64, "link-inputs.lock.json")
        draft = {"id": 99, "tag_name": tag, "target_commitish": "b" * 40, "draft": True}
        uploads = {}

        def fake_upload(command):
            path = Path(command[-1])
            record = {"id": len(uploads) + 1, "name": path.name, "size": path.stat().st_size}
            uploads[record["id"]] = (record, path.read_bytes())
            return json.dumps(record)

        def fake_api(endpoint, data=None, method=None):
            if endpoint.endswith("/releases"):
                return dict(draft)
            if method == "PATCH":
                draft["draft"] = False
            return {**draft, "assets": [rec for rec, _ in uploads.values()], "immutable": not draft["draft"]}

        def fake_download(command, *, stdout=None, data=None):
            if stdout is not None:
                asset_id = int(command[2].rsplit("/", 1)[-1])
                stdout.write(uploads[asset_id][1])
                return None
            return fake_upload(command)

        with (patch.object(p, "release_by_tag", return_value=None),
              patch.object(p, "api", side_effect=fake_api),
              patch.object(p, "run", side_effect=fake_download)):
            p.publish(self.root, manifest, "d" * 64, tag, "link-inputs.lock.json", lock_bytes, "run-url")

        uploaded_names = {rec["name"] for rec, _ in uploads.values()}
        self.assertEqual(
            uploaded_names,
            {
                "build-input-release.json",
                "link-inputs.lock.json",
                "link-inputs-x64glibc.tar",
                "link-inputs-x64glibc.tar.spdx.json",
                "link-inputs-x64glibc.tar.cdx.json",
                "link-inputs-x64glibc.tar.spdx-2.3.json",
                "link-inputs-x64glibc.tar.sbom-manifest.json",
            },
        )

        # Draft recovery succeeds only when every asset including every sidecar matches.
        draft_assets = [rec for rec, _ in uploads.values()]
        partial_draft = {"id": 99, "tag_name": tag, "target_commitish": "b" * 40, "draft": True,
                         "assets": [rec for rec in draft_assets if not rec["name"].endswith(".cdx.json")]}
        with (patch.object(p, "release_by_tag", return_value=partial_draft),
              patch.object(p, "api") as api):
            with self.assertRaisesRegex(ValueError, "existing release differs"):
                p.publish(self.root, manifest, "d" * 64, tag, "link-inputs.lock.json", lock_bytes, "run-url")
            api.assert_not_called()

        # Draft recovery with altered sidecar bytes fails on readback hash comparison.
        tampered_uploads = {
            aid: (rec, (b" " + data[1:]) if rec["name"].endswith(".spdx.json") else data)
            for aid, (rec, data) in uploads.items()
        }

        def bad_download(command, *, stdout=None, data=None):
            asset_id = int(command[2].rsplit("/", 1)[-1])
            stdout.write(tampered_uploads[asset_id][1])

        full_draft = {"id": 99, "tag_name": tag, "target_commitish": "b" * 40, "draft": True, "assets": draft_assets}
        with (patch.object(p, "release_by_tag", return_value=full_draft),
              patch.object(p, "run", side_effect=bad_download),
              patch.object(p, "api") as api):
            with self.assertRaisesRegex(ValueError, "link-inputs-x64glibc.tar.spdx.json"):
                p.publish(self.root, manifest, "d" * 64, tag, "link-inputs.lock.json", lock_bytes, "run-url")
            api.assert_not_called()


if __name__ == "__main__":
    unittest.main()
