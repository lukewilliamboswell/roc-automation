"""Regression tests for actions/fetch-build-inputs (issue #115)."""

from __future__ import annotations

import gzip
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
ACTION_DIR = ROOT / "actions/fetch-build-inputs"
MODULE_PATH = ACTION_DIR / "fetch_build_inputs.py"
PUBLISHER_PATH = ROOT / "actions/publish-build-inputs/publish_build_inputs.py"

SPEC = importlib.util.spec_from_file_location("fetch_build_inputs", MODULE_PATH)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)

PUB_SPEC = importlib.util.spec_from_file_location("publish_build_inputs_ref", PUBLISHER_PATH)
publisher = importlib.util.module_from_spec(PUB_SPEC)
PUB_SPEC.loader.exec_module(publisher)


def make_tar(path: Path, entries: list[tuple[str, bytes | None, bytes, str, int]]) -> tuple[int, str]:
    """Create an uncompressed .tar archive from (name, data_or_None, typeflag, linkname, mode) tuples."""
    with tarfile.open(path, "w:") as archive:
        for name, data, typeflag, linkname, mode in entries:
            info = tarfile.TarInfo(name=name)
            info.type = typeflag
            info.mode = mode
            info.linkname = linkname
            if data is not None:
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
            else:
                info.size = 0
                archive.addfile(info)
    raw = path.read_bytes()
    return len(raw), hashlib.sha256(raw).hexdigest()


def make_regular_tar(path: Path, files: list[tuple[str, bytes, int]]) -> tuple[int, str]:
    entries = [(name, data, tarfile.REGTYPE, "", mode) for name, data, mode in files]
    return make_tar(path, entries)


def make_publisher_lock(
    *,
    schema_version: int,
    repository: str,
    kind: str,
    release: str,
    fingerprint: str,
    targets: dict[str, dict],
    component_builds: dict | None = None,
    sbom_sidecars: dict | None = None,
) -> dict:
    source = {
        "repository": repository,
        "sha": "b" * 40,
        "ref": "refs/heads/update-inputs",
        "workflow": f"{repository}/.github/workflows/link-inputs.yml",
        "input_fingerprint": fingerprint,
    }
    if schema_version in (1, 2):
        manifest = {
            "schema_version": schema_version,
            "kind": kind,
            "source": source,
            "assets": targets,
        }
        if schema_version == 2:
            manifest["component_builds"] = component_builds
        with patch.dict(os.environ, GITHUB_REPOSITORY=repository):
            return json.loads(publisher.make_lock(manifest, release, "d" * 64, "link-inputs.lock.json"))
    lock = {
        "schema_version": schema_version,
        "kind": kind,
        "repository": repository,
        "release": release,
        "manifest": {"asset": "build-input-release.json", "sha256": "d" * 64},
        "source": source,
        "targets": targets,
    }
    if component_builds is not None:
        lock["component_builds"] = component_builds
    if sbom_sidecars is not None:
        lock["sbom_sidecars"] = sbom_sidecars
    return lock


class FetchBuildInputsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fetch-build-inputs-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.dest = self.root / "staged"
        self.cache_dir = self.root / "cache"
        self.receipt_path = self.root / "receipt.json"

    def sample_component_builds(self) -> dict:
        return {
            "native-runtime": {
                "schema_version": 1,
                "provider": "independent",
                "build_identity": "native:zig:0.14.0",
                "snapshot_digest": "sha256:" + "e" * 64,
                "snapshot": {"name": "native-runtime", "inputs": ["src/runtime.zig"]},
                "artifact": {"name": "native-runtime-x64.tar", "sha256": "f" * 64, "size": 1024},
            }
        }

    def test_consumer_fixture_schema_one_multi_target_cold_and_warm_cache(self):
        # Consumer fixture 1: schema 1 publisher lock (e.g. roc-platform-a linker inputs).
        tar_x64 = self.root / "link-inputs-x64glibc.tar"
        s_x64, h_x64 = make_tar(tar_x64, [
            (".", None, tarfile.DIRTYPE, "", 0o755),
            ("./lib/crt1.o", b"ELF-CRT1", tarfile.REGTYPE, "", 0o644),
            ("./LICENSE", b"Apache-2.0\n", tarfile.REGTYPE, "", 0o644),
        ])
        tar_mac = self.root / "link-inputs-arm64mac.tar"
        s_mac, h_mac = make_regular_tar(tar_mac, [
            ("libSystem.tbd", b"--- !tapi-tbd\n", 0o644),
            ("tool/helper", b"#!/bin/sh\n", 0o4755),  # setuid bit must be stripped on staging
        ])

        fp = "1" * 64
        lock_raw = make_publisher_lock(
            schema_version=1,
            repository="owner/platform-a",
            kind="link-inputs",
            release="linker-inputs-sha256-" + "d" * 64,
            fingerprint=fp,
            targets={
                "x64glibc": {"asset": tar_x64.name, "sha256": h_x64, "size": s_x64},
                "arm64mac": {"asset": tar_mac.name, "sha256": h_mac, "size": s_mac},
            },
        )
        lock = mod.validate_lock(lock_raw, expected_fingerprint=fp, expected_repository="owner/platform-a")

        urls = {
            f"https://github.com/owner/platform-a/releases/download/{lock['release']}/{tar_x64.name}": tar_x64,
            f"https://github.com/owner/platform-a/releases/download/{lock['release']}/{tar_mac.name}": tar_mac,
        }
        downloads: list[str] = []

        def fake_dl(url: str, dest: Path, max_bytes: int) -> None:
            downloads.append(url)
            shutil.copyfile(urls[url], dest)

        # Ensure no subprocess (compiler, native build, attestation CLI, candidate code) is ever called.
        with patch.object(subprocess, "run", side_effect=AssertionError("must not invoke subprocesses")):
            receipt1 = mod.stage_build_inputs(
                targets=["x64glibc", "arm64mac"],
                destination=self.dest,
                lock=lock,
                cache_dir=self.cache_dir,
                receipt_out=self.receipt_path,
                download=fake_dl,
            )

        self.assertEqual(len(downloads), 2)
        self.assertEqual(receipt1["mode"], "locked")
        self.assertFalse(receipt1["targets"]["x64glibc"]["cache_hit"])
        self.assertFalse(receipt1["targets"]["arm64mac"]["cache_hit"])
        self.assertEqual((self.dest / "x64glibc/lib/crt1.o").read_bytes(), b"ELF-CRT1")
        self.assertEqual((self.dest / "x64glibc/LICENSE").read_bytes(), b"Apache-2.0\n")
        self.assertEqual((self.dest / "arm64mac/libSystem.tbd").read_bytes(), b"--- !tapi-tbd\n")
        # Executable bit kept (0o700), setuid/group/other bits stripped!
        self.assertEqual(stat.S_IMODE((self.dest / "arm64mac/tool/helper").stat().st_mode), 0o700)
        self.assertEqual(json.loads(self.receipt_path.read_text()), receipt1)

        # Warm cache run: rehashes cached bytes and downloads nothing.
        dest2 = self.root / "staged-warm"
        receipt2 = mod.stage_build_inputs(
            targets=["x64glibc", "arm64mac"],
            destination=dest2,
            lock=lock,
            cache_dir=self.cache_dir,
            download=fake_dl,
        )
        self.assertEqual(len(downloads), 2)
        self.assertTrue(receipt2["targets"]["x64glibc"]["cache_hit"])
        self.assertTrue(receipt2["targets"]["arm64mac"]["cache_hit"])
        self.assertEqual((dest2 / "x64glibc/lib/crt1.o").read_bytes(), b"ELF-CRT1")

    def test_consumer_fixture_schema_two_and_schema_three_with_sbom_sidecars(self):
        # Consumer fixture 2: schema 2 publisher lock carrying component_builds evidence.
        tar_win = self.root / "link-inputs-x64win.tar"
        s_win, h_win = make_regular_tar(tar_win, [("kernel32.lib", b"COFF-LIB", 0o644)])
        fp = "2" * 64
        lock_v2_raw = make_publisher_lock(
            schema_version=2,
            repository="owner/platform-b",
            kind="native-inputs",
            release="native-inputs-sha256-" + "d" * 64,
            fingerprint=fp,
            targets={"x64win": {"asset": tar_win.name, "sha256": h_win, "size": s_win}},
            component_builds=self.sample_component_builds(),
        )
        lock_v2 = mod.validate_lock(lock_v2_raw, expected_fingerprint=fp, expected_repository="owner/platform-b")
        receipt = mod.stage_build_inputs(
            targets=["x64win"],
            destination=self.dest,
            lock=lock_v2,
            flat=True,
            download=lambda u, d, s: shutil.copyfile(tar_win, d),
        )
        self.assertEqual(receipt["lock"]["schema_version"], 2)
        self.assertEqual((self.dest / "kernel32.lib").read_bytes(), b"COFF-LIB")

        # Schema 3 forward compatibility with inert sbom_sidecars metadata.
        lock_v3_raw = make_publisher_lock(
            schema_version=3,
            repository="owner/platform-b",
            kind="native-inputs",
            release="native-inputs-sha256-" + "d" * 64,
            fingerprint=fp,
            targets={"x64win": {"asset": tar_win.name, "sha256": h_win, "size": s_win}},
            component_builds=self.sample_component_builds(),
            sbom_sidecars={"x64win": [{"asset": "link-inputs-x64win.tar.spdx.json", "sha256": "a" * 64}]},
        )
        lock_v3 = mod.validate_lock(lock_v3_raw, expected_fingerprint=fp)
        self.assertEqual(lock_v3["schema_version"], 3)

    def test_unsupported_historical_malformed_and_stale_locks_fail(self):
        tar = self.root / "x.tar"
        size, sha = make_regular_tar(tar, [("a.o", b"obj", 0o644)])
        good = make_publisher_lock(
            schema_version=1,
            repository="owner/plat",
            kind="link-inputs",
            release="linker-inputs-sha256-" + "d" * 64,
            fingerprint="3" * 64,
            targets={"x64glibc": {"asset": "x.tar", "sha256": sha, "size": size}},
        )

        bad_locks = [
            ("historical non-publisher lock", {"version": "1.0.0", "url": "https://example.com/a.tar", "sha256": sha}),
            ("schema 0", {**good, "schema_version": 0}),
            ("schema 4", {**good, "schema_version": 4}),
            ("boolean schema", {**good, "schema_version": True}),
            ("extra key in schema 1", {**good, "sbom_sidecars": {"x": 1}}),
            ("source repo mismatch", {**good, "source": {**good["source"], "repository": "evil/plat"}}),
            ("wrong workflow repo", {**good, "source": {**good["source"], "workflow": "evil/plat/.github/workflows/a.yml"}}),
            ("bad sha", {**good, "source": {**good["source"], "sha": "not-a-sha"}}),
            ("bad ref", {**good, "source": {**good["source"], "ref": "main"}}),
            ("non-tar asset", {**good, "targets": {"x64glibc": {"asset": "x.zip", "sha256": sha, "size": size}}}),
            ("zero size", {**good, "targets": {"x64glibc": {"asset": "x.tar", "sha256": sha, "size": 0}}}),
            ("empty targets", {**good, "targets": {}}),
            ("case-colliding targets", {
                **good,
                "targets": {
                    "X64": {"asset": "x.tar", "sha256": sha, "size": size},
                    "x64": {"asset": "y.tar", "sha256": sha, "size": size},
                },
            }),
            ("schema 2 missing component_builds", {**good, "schema_version": 2}),
        ]
        for label, candidate in bad_locks:
            with self.subTest(label=label), self.assertRaises(ValueError):
                mod.validate_lock(candidate)

        # Stale caller-supplied fingerprint and wrong repository fail clearly.
        with self.assertRaisesRegex(ValueError, "stale build-input lock"):
            mod.validate_lock(good, expected_fingerprint="9" * 64)
        with self.assertRaisesRegex(ValueError, "expected repository"):
            mod.validate_lock(good, expected_repository="owner/other")

        # Unknown, missing, and duplicate targets rejected.
        validated = mod.validate_lock(good)
        for bad_targets in ([], ["unknown"], ["x64glibc", "x64glibc"], ["x64glibc", "X64GLIBC"]):
            with self.subTest(targets=bad_targets), self.assertRaises(ValueError):
                mod.stage_build_inputs(targets=bad_targets, destination=self.dest, lock=validated)
            self.assertFalse(self.dest.exists())

    def test_corrupted_truncated_and_symlink_cache_or_download_fail_closed(self):
        tar = self.root / "link-inputs-x64glibc.tar"
        size, sha = make_regular_tar(tar, [("libfoo.a", b"ARCHIVE-DATA", 0o644)])
        lock = mod.validate_lock(make_publisher_lock(
            schema_version=1,
            repository="owner/plat",
            kind="link-inputs",
            release="linker-inputs-sha256-" + "d" * 64,
            fingerprint="4" * 64,
            targets={"x64glibc": {"asset": tar.name, "sha256": sha, "size": size}},
        ))

        # Cold download: corrupted (same length) and truncated bytes both fail without writing cache or destination.
        for label, payload in (("corrupt", b"Z" * size), ("truncated", tar.read_bytes()[:-10])):
            with self.subTest(stage="cold", label=label):
                with self.assertRaisesRegex(ValueError, "integrity verification"):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        lock=lock,
                        cache_dir=self.cache_dir,
                        download=lambda u, d, s, p=payload: d.write_bytes(p),
                    )
                self.assertFalse(self.dest.exists())
                self.assertFalse(mod.cache_entry_path(self.cache_dir, sha, tar.name).exists())

        # Populate valid cache, then corrupt, truncate, oversize, and symlink-replace it.
        cached = mod.cache_entry_path(self.cache_dir, sha, tar.name)
        cached.parent.mkdir(parents=True)

        for label, payload in (
            ("corrupt", b"Z" * size),
            ("truncated", tar.read_bytes()[:-10]),
            ("oversized", tar.read_bytes() + b"extra"),
        ):
            with self.subTest(stage="warm", label=label):
                cached.write_bytes(payload)
                with self.assertRaises(ValueError):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        lock=lock,
                        cache_dir=self.cache_dir,
                        download=lambda u, d, s: self.fail("corrupt cache must fail closed"),
                    )
                self.assertFalse(self.dest.exists())

        cached.unlink()
        cached.symlink_to(tar)
        with self.assertRaisesRegex(ValueError, "symlink"):
            mod.stage_build_inputs(
                targets=["x64glibc"],
                destination=self.dest,
                lock=lock,
                cache_dir=self.cache_dir,
                download=lambda u, d, s: self.fail("symlink cache must fail closed"),
            )
        self.assertFalse(self.dest.exists())

    def test_tar_path_escapes_aliases_links_devices_and_limits_refused_before_publication(self):
        bad_names = [
            "../escape.o",
            "/abs.o",
            "C:drive.o",
            "dir\\file.o",
            "a/./b.o",
            "././a.o",
            "a//b.o",
            "CON",
            "nul.lib",
            "COM1.o",
            "lpt9",
            "trailing.",
            "trailing ",
            "bad\nname.o",
            "file.o/",
        ]
        for name in bad_names:
            with self.subTest(name=name):
                tar = self.root / "bad.tar"
                make_regular_tar(tar, [(name, b"x", 0o644)])
                with self.assertRaises(ValueError):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        candidate_archives={"x64glibc": tar},
                    )
                self.assertFalse(self.dest.exists())

        # Duplicate, ./ alias, case-insensitive alias, implicit parent case alias, file/dir collision.
        collision_sets = [
            [("lib.a", b"1", 0o644), ("lib.a", b"2", 0o644)],
            [("./lib.a", b"1", 0o644), ("lib.a", b"2", 0o644)],
            [("lib.a", b"1", 0o644), ("LIB.A", b"2", 0o644)],
            [("Lib/a.o", b"1", 0o644), ("lib/b.o", b"2", 0o644)],
            [("sub", b"1", 0o644), ("sub/child.o", b"2", 0o644)],
        ]
        for files in collision_sets:
            with self.subTest(files=[f[0] for f in files]):
                tar = self.root / "coll.tar"
                make_regular_tar(tar, files)
                with self.assertRaises(ValueError):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        candidate_archives={"x64glibc": tar},
                    )
                self.assertFalse(self.dest.exists())

        # Symlinks, hardlinks, FIFOs, char devices, block devices.
        specials = [
            ("symlink", ("link", None, tarfile.SYMTYPE, "../outside", 0o777)),
            ("hardlink", ("hard", None, tarfile.LNKTYPE, "ok.o", 0o644)),
            ("fifo", ("pipe", None, tarfile.FIFOTYPE, "", 0o644)),
            ("chr", ("devc", None, tarfile.CHRTYPE, "", 0o644)),
            ("blk", ("devb", None, tarfile.BLKTYPE, "", 0o644)),
        ]
        for label, bad_entry in specials:
            with self.subTest(special=label):
                tar = self.root / f"{label}.tar"
                make_tar(tar, [("ok.o", b"ok", tarfile.REGTYPE, "", 0o644), bad_entry])
                with self.assertRaises(ValueError):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        candidate_archives={"x64glibc": tar},
                    )
                self.assertFalse(self.dest.exists())

        # Compressed .tar.gz masquerading as .tar is refused (plain .tar only).
        gz_tar = self.root / "fake.tar"
        plain_tar = self.root / "plain.tar"
        make_regular_tar(plain_tar, [("ok.o", b"ok", 0o644)])
        gz_tar.write_bytes(gzip.compress(plain_tar.read_bytes()))
        with self.assertRaises(tarfile.TarError):
            mod.stage_build_inputs(
                targets=["x64glibc"],
                destination=self.dest,
                candidate_archives={"x64glibc": gz_tar},
            )
        self.assertFalse(self.dest.exists())

        # Extraction limits: max_entries and max_extracted_bytes.
        lim_tar = self.root / "lim.tar"
        make_regular_tar(lim_tar, [("a.o", b"a" * 50, 0o644), ("b.o", b"b" * 50, 0o644)])
        for kwargs in ({"max_entries": 1}, {"max_extracted_bytes": 60}):
            with self.subTest(kwargs=kwargs):
                with self.assertRaisesRegex(ValueError, "limit"):
                    mod.stage_build_inputs(
                        targets=["x64glibc"],
                        destination=self.dest,
                        candidate_archives={"x64glibc": lim_tar},
                        **kwargs,
                    )
                self.assertFalse(self.dest.exists())

    def test_interrupted_and_partial_destinations_refused(self):
        tar = self.root / "ok.tar"
        make_regular_tar(tar, [("lib.a", b"ok", 0o644)])

        # Pre-existing non-empty destination refused untouched.
        self.dest.mkdir()
        (self.dest / "existing").write_text("keep")
        with self.assertRaisesRegex(ValueError, "not empty"):
            mod.stage_build_inputs(targets=["x64glibc"], destination=self.dest, candidate_archives={"x64glibc": tar})
        self.assertEqual((self.dest / "existing").read_text(), "keep")

        # Symlink destination refused.
        sym_dest = self.root / "sym-dest"
        sym_dest.symlink_to(self.dest)
        with self.assertRaisesRegex(ValueError, "symlink"):
            mod.stage_build_inputs(targets=["x64glibc"], destination=sym_dest, candidate_archives={"x64glibc": tar})

        # Interrupted atomic rename leaves no destination and no temp staging directory.
        fresh = self.root / "interrupted"
        with patch.object(mod.os, "rename", side_effect=OSError("disk interrupted")):
            with self.assertRaises(OSError):
                mod.stage_build_inputs(
                    targets=["x64glibc"],
                    destination=fresh,
                    candidate_archives={"x64glibc": tar},
                    receipt_out=self.receipt_path,
                )
        self.assertFalse(fresh.exists())
        self.assertFalse(self.receipt_path.exists())
        self.assertEqual(list(self.root.glob(".fetch-build-inputs-stage-*")), [])

    def test_candidate_file_mode_standalone_and_overriding_lock_without_downloading(self):
        cand_tar = self.root / "unpublished-x64glibc.tar"
        s_cand, h_cand = make_regular_tar(cand_tar, [("libnew.a", b"UNPUBLISHED-CANDIDATE", 0o644)])

        # 1. Standalone candidate mode via CLI (no --lock, no network).
        ran = subprocess.run(
            [
                sys.executable,
                str(MODULE_PATH),
                "--target",
                "x64glibc",
                "--candidate-archive",
                f"x64glibc={cand_tar}",
                "--destination",
                str(self.dest),
                "--receipt-out",
                str(self.receipt_path),
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        receipt = json.loads(ran.stdout)
        self.assertEqual(receipt["mode"], "candidate")
        self.assertEqual(receipt["targets"]["x64glibc"]["sha256"], h_cand)
        self.assertEqual(receipt["targets"]["x64glibc"]["size"], s_cand)
        self.assertEqual((self.dest / "x64glibc/libnew.a").read_bytes(), b"UNPUBLISHED-CANDIDATE")

        # 2. Candidate override alongside an existing lock (downloads nothing for overridden target!).
        lock = mod.validate_lock(make_publisher_lock(
            schema_version=1,
            repository="owner/plat",
            kind="link-inputs",
            release="linker-inputs-sha256-" + "d" * 64,
            fingerprint="5" * 64,
            targets={"x64glibc": {"asset": "old.tar", "sha256": "0" * 64, "size": 999}},
        ))
        dest2 = self.root / "staged-override"
        receipt2 = mod.stage_build_inputs(
            targets=["x64glibc"],
            destination=dest2,
            lock=lock,
            candidate_archives={"x64glibc": cand_tar},
            download=lambda u, d, s: self.fail("candidate mode must never download"),
        )
        self.assertEqual(receipt2["mode"], "candidate")
        self.assertEqual(receipt2["targets"]["x64glibc"]["sha256"], h_cand)
        self.assertEqual((dest2 / "x64glibc/libnew.a").read_bytes(), b"UNPUBLISHED-CANDIDATE")

    def test_transport_sends_no_credentials_rejects_https_downgrade_and_caps_bytes(self):
        captured: dict[str, str] = {}

        class FakeResponse:
            def __init__(self, chunks: list[bytes]):
                self._chunks = list(chunks)

            def read(self, n: int = -1) -> bytes:
                return self._chunks.pop(0) if self._chunks else b""

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def fake_open(req: urllib.request.Request, timeout: int = 0):
            captured.update(req.header_items())
            return FakeResponse([b"1234", b"5678"])

        out = self.root / "dl.tar"
        with patch.object(mod.OPENER, "open", side_effect=fake_open):
            mod.download_archive("https://github.com/owner/plat/releases/download/tag/a.tar", out, 8)
        self.assertEqual(out.read_bytes(), b"12345678")
        self.assertNotIn("Authorization", captured)

        with patch.object(mod.OPENER, "open", side_effect=fake_open):
            with self.assertRaisesRegex(ValueError, "exceeded locked size limit"):
                mod.download_archive("https://github.com/owner/plat/releases/download/tag/a.tar", out, 4)

        with self.assertRaisesRegex(ValueError, "non-HTTPS"):
            mod.download_archive("http://github.com/owner/plat/releases/download/tag/a.tar", out, 8)
        handler = mod.HttpsOnly()
        req = urllib.request.Request("https://github.com/a")
        with self.assertRaisesRegex(ValueError, "away from HTTPS"):
            handler.redirect_request(req, io.BytesIO(), 302, "Found", {}, "http://insecure.example/a.tar")

    def test_action_prepare_and_fetch_and_action_yaml_wiring(self):
        tar = self.root / "link-inputs-x64glibc.tar"
        size, sha = make_regular_tar(tar, [("libfoo.a", b"DATA", 0o644)])
        fp = "6" * 64
        lock_file = self.root / "link-inputs.lock.json"
        lock_file.write_text(json.dumps(make_publisher_lock(
            schema_version=1,
            repository="owner/plat",
            kind="link-inputs",
            release="linker-inputs-sha256-" + "d" * 64,
            fingerprint=fp,
            targets={"x64glibc": {"asset": tar.name, "sha256": sha, "size": size}},
        )))

        prep_out = self.root / "prep_out"
        fetch_out = self.root / "fetch_out"
        base_env = {
            "INPUT_LOCK": str(lock_file),
            "INPUT_TARGETS": "x64glibc",
            "INPUT_DESTINATION": str(self.dest),
            "INPUT_EXPECTED_FINGERPRINT": fp,
            "INPUT_EXPECTED_REPOSITORY": "owner/plat",
            "INPUT_CACHE": "true",
            "INPUT_RECEIPT_OUT": str(self.receipt_path),
            "XDG_CACHE_HOME": str(self.root / "xdg"),
            "RUNNER_TEMP": str(self.root / "temp"),
        }
        prep = mod.run_action({**base_env, "GITHUB_OUTPUT": str(prep_out)}, prepare=True)
        self.assertEqual(prep["use-actions-cache"], "true")
        self.assertTrue(prep["cache-key"].startswith("roc-build-inputs-v1-link-inputs-"))

        with patch.object(mod, "download_archive", side_effect=lambda u, d, s: shutil.copyfile(tar, d)):
            mod.run_action(
                {**base_env, "INPUT_CACHE_DIR": prep["cache-dir"], "GITHUB_OUTPUT": str(fetch_out)},
                prepare=False,
            )
        outputs = dict(line.split("=", 1) for line in fetch_out.read_text().splitlines())
        self.assertEqual(outputs["destination"], str(self.dest))
        self.assertEqual(outputs["input-fingerprint"], fp)
        self.assertEqual(outputs["cache-hit"], "false")
        self.assertEqual((self.dest / "x64glibc/libfoo.a").read_bytes(), b"DATA")

        # Verify action.yml wiring: full-SHA actions/cache pins, restore before fetch, save right after fetch, no token.
        action_yaml = (ACTION_DIR / "action.yml").read_text(encoding="utf-8")
        restore_idx = action_yaml.index("uses: actions/cache/restore@")
        fetch_idx = action_yaml.index("    - id: fetch\n")
        save_idx = action_yaml.index("uses: actions/cache/save@")
        self.assertLess(restore_idx, fetch_idx)
        self.assertLess(fetch_idx, save_idx)
        pins = set(re.findall(r"uses: actions/cache/(?:restore|save)@([0-9a-f]{40})", action_yaml))
        self.assertEqual(len(pins), 1)
        self.assertNotIn("github.token", action_yaml)
        self.assertIn("PYTHON_COMMAND: ${{ runner.os == 'Windows' && 'python' || 'python3' }}", action_yaml)


if __name__ == "__main__":
    unittest.main()
