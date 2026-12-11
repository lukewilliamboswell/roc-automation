"""Unit and workflow-boundary tests for shared tools-release provenance retention."""
from __future__ import annotations

import base64
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "actions/publish-release/verify_tools_provenance.py"
spec = importlib.util.spec_from_file_location("verify_tools_provenance", MODULE)
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)


def make_bundle(
    subjects: list[dict],
    *,
    server: str = "https://github.com",
    repository: str = "lukewilliamboswell/roc-automation",
    workflow_path: str = ".github/workflows/release-tools.yml",
    ref: str = "refs/heads/main",
    source_sha: str = "a" * 40,
    run_id: str = "555",
    attempt: str = "1",
    builder_id: str | None = None,
    runner_environment: str | None = "github-hosted",
    build_type: str = v.WORKFLOW_BUILD_TYPE,
    predicate_type: str = v.SLSA_PROVENANCE_V1,
    statement_type: str = v.INTOTO_STATEMENT_TYPE,
) -> dict:
    repo_url = f"{server}/{repository}"
    effective_builder_id = f"{repo_url}/{workflow_path}@{ref}" if builder_id is None else builder_id
    build_definition = {
        "buildType": build_type,
        "externalParameters": {
            "workflow": {
                "ref": ref,
                "repository": repo_url,
                "path": workflow_path,
            }
        },
        "resolvedDependencies": [
            {
                "uri": f"git+{repo_url}@{ref}",
                "digest": {"gitCommit": source_sha},
            }
        ],
    }
    if runner_environment is not None:
        build_definition["internalParameters"] = {
            "github": {
                "event_name": "workflow_dispatch",
                "runner_environment": runner_environment,
            }
        }
    statement = {
        "_type": statement_type,
        "subject": subjects,
        "predicateType": predicate_type,
        "predicate": {
            "buildDefinition": build_definition,
            "runDetails": {
                "builder": {"id": effective_builder_id},
                "metadata": {
                    "invocationId": f"{repo_url}/actions/runs/{run_id}/attempts/{attempt}"
                },
            },
        },
    }
    payload = base64.b64encode(json.dumps(statement, separators=(",", ":")).encode("utf-8")).decode("ascii")
    return {
        "mediaType": "application/vnd.dev.sigstore.bundle.v0.3+json",
        "verificationMaterial": {
            "certificate": {"rawBytes": base64.b64encode(b"fake-cert").decode("ascii")},
            "tlogEntries": [{"logIndex": "1"}],
        },
        "dsseEnvelope": {
            "payloadType": v.DSSE_INTOTO_PAYLOAD_TYPE,
            "payload": payload,
            "signatures": [{"sig": base64.b64encode(b"fake-sig").decode("ascii")}],
        },
    }


class ToolsProvenanceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.workspace = Path(self.temp.name).resolve()
        self.version = "0.14.0"
        self.source = {
            "server": "https://github.com",
            "repository": "lukewilliamboswell/roc-automation",
            "sha": "a" * 40,
            "ref": "refs/heads/main",
        }
        self.producer = {
            "workflow": "lukewilliamboswell/roc-automation/.github/workflows/release-tools.yml@refs/heads/main",
            "run_id": "555",
            "run_attempt": "1",
        }
        self.dist = self.workspace / "tools/dist"
        self.dist.mkdir(parents=True)
        (self.dist / "roc-docs-x86_64-linux").write_bytes(b"docs-binary-bytes")
        (self.dist / "roc-policy-x86_64-linux").write_bytes(b"policy-binary-bytes")
        (self.dist / "release-package-x86_64-linux").write_bytes(b"release-package-bytes")

        self.evidence, self.sha256sums_sha256, asset_paths = v.record_inventory(
            self.workspace,
            "tools/dist",
            "tools/build-evidence.json",
            asset_prefix="tools/dist",
            version=self.version,
            source=self.source,
            producer=self.producer,
        )
        self.assets = "\n".join(asset_paths)
        self.digests = {
            entry.name: hashlib.sha256(entry.read_bytes()).hexdigest()
            for entry in sorted(self.dist.iterdir())
        }
        self.bundle_file = self.workspace / "runner-bundle.jsonl"
        self.write_bundle(self.subjects_from_digests(self.digests))

    def subjects_from_digests(self, digests: dict[str, str]) -> list[dict]:
        return [{"name": name, "digest": {"sha256": digest}} for name, digest in sorted(digests.items())]

    def write_bundle(self, subjects: list[dict], **kwargs) -> Path:
        bundle = make_bundle(subjects, **kwargs)
        self.bundle_file.write_text(json.dumps(bundle, separators=(",", ":")) + "\n", encoding="utf-8")
        return self.bundle_file

    def verify_bundle(self, **overrides):
        params = dict(
            expected_version=self.version,
            expected_source=copy.deepcopy(self.source),
            expected_producer=copy.deepcopy(self.producer),
            expected_sha256sums_sha256=self.sha256sums_sha256,
            expected_assets=self.assets,
            expected_attesting_attempt=self.producer["run_attempt"],
            verify_sigstore=False,
        )
        params.update(overrides)
        return v.verify_bundle(
            self.workspace,
            "tools/dist",
            "tools/build-evidence.json",
            [self.bundle_file],
            f"tools/provenance/tools-{self.version}.provenance.jsonl",
            **params,
        )

    def test_valid_bundle_and_subjects_export_and_verify_offline(self):
        calls = []

        def fake_run(cmd, *, check):
            self.assertTrue(check)
            calls.append(cmd)

        result = self.verify_bundle(verify_sigstore=True, run_cmd=fake_run)
        self.assertEqual(result["subjects"], self.digests)
        self.assertEqual(result["entries"], 1)
        exported = Path(result["export_path"])
        self.assertTrue(exported.is_file())
        self.assertEqual(exported.name, f"tools-{self.version}.provenance.jsonl")
        self.assertEqual(len(calls), len(self.digests))
        for cmd, name in zip(calls, sorted(self.digests)):
            self.assertEqual(cmd[:3], ["gh", "attestation", "verify"])
            self.assertEqual(cmd[3], str(self.dist / name))
            self.assertIn("--bundle", cmd)
            self.assertIn(str(exported), cmd)
            self.assertIn("--deny-self-hosted-runners", cmd)
            self.assertIn("lukewilliamboswell/roc-automation/.github/workflows/release-tools.yml", cmd)

    def test_multi_entry_jsonl_bundle_covering_split_subjects_is_accepted(self):
        items = list(sorted(self.digests.items()))
        first = make_bundle(self.subjects_from_digests(dict(items[:2])))
        second = make_bundle(self.subjects_from_digests(dict(items[2:])))
        self.bundle_file.write_text(
            json.dumps(first, separators=(",", ":")) + "\n" + json.dumps(second, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
        result = self.verify_bundle()
        self.assertEqual(result["entries"], 2)
        self.assertEqual(result["subjects"], self.digests)

    def test_altered_asset_bytes_refused_before_and_after_attestation(self):
        target = self.dist / "roc-docs-x86_64-linux"
        original = target.read_bytes()
        target.write_bytes(b"tampered-binary!!")
        with self.assertRaisesRegex(ValueError, "bytes differ"):
            v.verify_transfer(
                self.workspace,
                "tools/dist",
                "tools/build-evidence.json",
                expected_version=self.version,
                expected_source=self.source,
                expected_producer=self.producer,
                expected_sha256sums_sha256=self.sha256sums_sha256,
                expected_assets=self.assets,
            )
        with self.assertRaisesRegex(ValueError, "bytes differ"):
            self.verify_bundle()
        target.write_bytes(original)

        # Even if only the bundle carries a different digest for an asset, it is refused.
        tampered = dict(self.digests)
        tampered["roc-docs-x86_64-linux"] = "f" * 64
        self.write_bundle(self.subjects_from_digests(tampered))
        with self.assertRaisesRegex(ValueError, "digest differs"):
            self.verify_bundle()

    def test_undeclared_extra_file_and_symlink_and_hardlink_refused(self):
        extra = self.dist / "rogue.bin"
        extra.write_bytes(b"extra")
        with self.assertRaisesRegex(ValueError, "missing or undeclared"):
            self.verify_bundle()
        extra.unlink()

        target = self.dist / "roc-docs-x86_64-linux"
        saved = target.read_bytes()
        outside = self.workspace / "outside-binary"
        outside.write_bytes(saved)
        target.unlink()
        target.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.verify_bundle()
        target.unlink()
        target.write_bytes(saved)

        alias = self.workspace / "hardlink-alias"
        os.link(target, alias)
        with self.assertRaisesRegex(ValueError, "regular unaliased"):
            self.verify_bundle()
        alias.unlink()

    def test_missing_or_extra_or_conflicting_subject_in_bundle_refused(self):
        subset = dict(self.digests)
        subset.pop("roc-policy-x86_64-linux")
        self.write_bundle(self.subjects_from_digests(subset))
        with self.assertRaisesRegex(ValueError, "subjects differ"):
            self.verify_bundle()

        superset = dict(self.digests)
        superset["unexpected-tool"] = "1" * 64
        self.write_bundle(self.subjects_from_digests(superset))
        with self.assertRaisesRegex(ValueError, "subjects differ"):
            self.verify_bundle()

        dup = self.subjects_from_digests(self.digests) + [
            {"name": "roc-docs-x86_64-linux", "digest": {"sha256": "0" * 64}}
        ]
        self.write_bundle(dup)
        with self.assertRaisesRegex(ValueError, "conflicting digests"):
            self.verify_bundle()

    def test_wrong_repository_workflow_sha_run_attempt_and_runner_policy_refused(self):
        subjects = self.subjects_from_digests(self.digests)
        cases = [
            ({"repository": "other/roc-automation"}, "repository differs"),
            ({"workflow_path": ".github/workflows/other.yml"}, "workflow path differs"),
            ({"ref": "refs/heads/feature"}, "workflow ref differs"),
            ({"source_sha": "b" * 40}, "source SHA differs"),
            ({"run_id": "999"}, "invocationId differs"),
            ({"attempt": "2"}, "invocationId differs"),
            ({"builder_id": "https://github.com/actions/runner/self-hosted"}, "hosted-runner policy"),
            ({"runner_environment": "self-hosted"}, "hosted-runner policy"),
            ({"runner_environment": None}, "hosted-runner policy"),
            ({"builder_id": v.HOSTED_BUILDER_ID, "runner_environment": "self-hosted"}, "hosted-runner policy"),
            ({"build_type": "https://example.invalid/custom"}, "unexpected buildType"),
            ({"predicate_type": "https://slsa.dev/provenance/v0.2"}, "not SLSA provenance v1"),
            ({"statement_type": "https://in-toto.io/Statement/v0.1"}, "not an in-toto v1 statement"),
        ]
        for kwargs, reason in cases:
            with self.subTest(kwargs=kwargs):
                self.write_bundle(subjects, **kwargs)
                with self.assertRaisesRegex(ValueError, reason):
                    self.verify_bundle()

        # Legacy hosted builder ID without internalParameters.github.runner_environment also verifies.
        self.write_bundle(subjects, builder_id=v.HOSTED_BUILDER_ID, runner_environment=None)
        self.verify_bundle()

    def test_publication_retry_consumes_earlier_build_attempt(self):
        # Build ran on attempt 1; publish is retried on attempt 2.
        # build-evidence.json retains producing attempt 1, while actions/attest
        # runs in publish on attempt 2 (invocationId ends with /attempts/2).
        self.write_bundle(self.subjects_from_digests(self.digests), attempt="2")
        env = {
            "GITHUB_SERVER_URL": self.source["server"],
            "GITHUB_REPOSITORY": self.source["repository"],
            "GITHUB_SHA": self.source["sha"],
            "GITHUB_REF": self.source["ref"],
            "GITHUB_WORKFLOW_REF": self.producer["workflow"],
            "GITHUB_RUN_ID": self.producer["run_id"],
            "GITHUB_RUN_ATTEMPT": "2",
            "INPUT_DIST_DIR": "tools/dist",
            "INPUT_EVIDENCE_PATH": "tools/build-evidence.json",
            "INPUT_VERSION": self.version,
            "INPUT_PRODUCING_ATTEMPT": "1",
            "INPUT_SHA256SUMS_SHA256": self.sha256sums_sha256,
            "INPUT_ASSETS": self.assets,
            "INPUT_BUNDLE_PATH": str(self.bundle_file),
            "INPUT_EXPORT_PATH": f"tools/provenance/tools-{self.version}.provenance.jsonl",
            "INPUT_VERIFY_SIGSTORE": "false",
        }
        with patch.object(v.Path, "cwd", return_value=self.workspace):
            v.main(["verify-transfer"], env=env)
            v.main(["verify-bundle"], env=env)
            # Claiming the retry attempt as the producing attempt fails closed.
            with self.assertRaisesRegex(ValueError, "producer workflow, run or attempt"):
                v.main(["verify-transfer"], env={**env, "INPUT_PRODUCING_ATTEMPT": "2"})
            # Bundle from attempt 1 does not match publish attempt 2.
            self.write_bundle(self.subjects_from_digests(self.digests), attempt="1")
            with self.assertRaisesRegex(ValueError, "invocationId differs"):
                v.main(["verify-bundle"], env=env)
            # Attesting attempt older than producing attempt is impossible and refused.
            evidence_path = self.workspace / "tools/build-evidence.json"
            ev = json.loads(evidence_path.read_text())
            ev["producer"]["run_attempt"] = "2"
            evidence_path.write_text(json.dumps(ev))
            with self.assertRaisesRegex(ValueError, "cannot precede"):
                v.main(["verify-bundle"], env={**env, "INPUT_PRODUCING_ATTEMPT": "2", "GITHUB_RUN_ATTEMPT": "1"})

    def test_pull_request_ref_records_dry_run_inventory_but_refuses_bundle_publication(self):
        pr_source = {**self.source, "ref": "refs/pull/183/merge"}
        pr_producer = {
            **self.producer,
            "workflow": "lukewilliamboswell/roc-automation/.github/workflows/release-tools.yml@refs/pull/183/merge",
        }
        pr_dist = self.workspace / "pr/dist"
        pr_dist.mkdir(parents=True)
        (pr_dist / "release-package-x86_64-linux").write_bytes(b"pr-binary")
        digests, sums_sha, asset_paths = v.record_inventory(
            self.workspace,
            "pr/dist",
            "pr/build-evidence.json",
            asset_prefix="pr/dist",
            version="0.0.1-dryrun",
            source=pr_source,
            producer=pr_producer,
        )
        v.verify_transfer(
            self.workspace,
            "pr/dist",
            "pr/build-evidence.json",
            expected_version="0.0.1-dryrun",
            expected_source=pr_source,
            expected_producer=pr_producer,
            expected_sha256sums_sha256=sums_sha,
            expected_assets="\n".join(asset_paths),
        )
        bundle_path = self.workspace / "pr/bundle.json"
        bundle_path.write_text(
            json.dumps(
                make_bundle(
                    self.subjects_from_digests(digests),
                    ref="refs/pull/183/merge",
                )
            )
        )
        with self.assertRaisesRegex(ValueError, "requires a branch ref"):
            v.verify_bundle(
                self.workspace,
                "pr/dist",
                "pr/build-evidence.json",
                [str(bundle_path)],
                "pr/provenance/tools-0.0.1-dryrun.provenance.jsonl",
                expected_version="0.0.1-dryrun",
                expected_source=pr_source,
                expected_producer=pr_producer,
                expected_sha256sums_sha256=sums_sha,
                expected_assets="\n".join(asset_paths),
                verify_sigstore=False,
            )


@unittest.skipUnless((ROOT / ".github/workflows/release-tools.yml").is_file(), "workflow source is not part of the standalone artifact")
class ReleaseToolsWorkflowBoundaryTests(unittest.TestCase):
    def test_publish_job_permissions_pinning_ordering_and_isolation(self):
        workflow = (ROOT / ".github/workflows/release-tools.yml").read_text()
        before_publish, publish = workflow.split("\n  publish:\n", 1)

        # Every external action uses a full 40-hex commit SHA.
        for ref in re.findall(r"uses:\s+(\S+)", workflow):
            if not ref.startswith("./") and not ref.startswith("$/"):
                self.assertRegex(ref, r"^[^@]+@[0-9a-f]{40}$")

        # No unprivileged job may hold write permissions.
        self.assertNotIn(": write", before_publish)

        # Publish holds only contents, id-token, and attestations write.
        perms_block = publish.split("    permissions:\n", 1)[1].split("    steps:\n", 1)[0]
        perms = dict(re.findall(r"^\s+([a-z-]+):\s+(\S+)$", perms_block, re.MULTILINE))
        self.assertEqual(perms, {"contents": "write", "id-token": "write", "attestations": "write"})

        # Publish is restricted to default-branch manual dispatch behind environment: release.
        self.assertIn("environment: release", publish)
        self.assertIn("github.event_name == 'workflow_dispatch'", publish)
        self.assertIn("github.ref_type == 'branch'", publish)
        self.assertIn("github.ref_name == github.event.repository.default_branch", publish)

        # Publish checks out only actions/publish-release at job.workflow_sha, never candidate tools.
        self.assertIn("repository: ${{ job.workflow_repository }}", publish)
        self.assertIn("ref: ${{ job.workflow_sha }}", publish)
        self.assertIn("sparse-checkout: actions/publish-release", publish)
        self.assertIn("persist-credentials: false", publish)
        self.assertNotIn("blueprint run", publish)
        self.assertNotIn("GITHUB_RUN_ATTEMPT", publish)
        self.assertIn("INPUT_PRODUCING_ATTEMPT: ${{ needs.build.outputs.run-attempt }}", publish)

        # Exact step order: checkout helper -> download -> verify-transfer -> attest -> verify-bundle -> publish-release.
        idx_checkout = publish.index("uses: actions/checkout@")
        idx_download = publish.index("uses: actions/download-artifact@")
        idx_transfer = publish.index("verify_tools_provenance.py verify-transfer")
        idx_attest = publish.index("uses: actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6")
        idx_bundle = publish.index("verify_tools_provenance.py verify-bundle")
        idx_release = publish.index("uses: lukewilliamboswell/roc-automation/actions/publish-release@")
        self.assertTrue(idx_checkout < idx_download < idx_transfer < idx_attest < idx_bundle < idx_release)

        # Exported provenance bundle is published beside the tested assets, not attested as a subject of itself.
        idx_export_step = publish.index("- name: Export and verify provenance bundle before publication")
        attest_step = publish[idx_attest:idx_export_step]
        self.assertIn("subject-path: ${{ needs.build.outputs.assets }}", attest_step)
        self.assertNotIn("provenance.jsonl", attest_step)
        release_step = publish[idx_release:]
        self.assertIn("${{ needs.build.outputs.assets }}", release_step)
        self.assertIn("tools/provenance/tools-${{ needs.build.outputs.version }}.provenance.jsonl", release_step)


if __name__ == "__main__":
    unittest.main()
