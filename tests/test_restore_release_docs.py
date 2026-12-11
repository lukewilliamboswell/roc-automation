"""Regression tests for actions/restore-release-docs (issue #117)."""

from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.request
import warnings
import zipfile

ROOT = Path(__file__).resolve().parents[1]
ACTION_DIR = ROOT / "actions/restore-release-docs"
MODULE_PATH = ACTION_DIR / "restore_release_docs.py"

SPEC = importlib.util.spec_from_file_location("restore_release_docs", MODULE_PATH)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


def make_zip(path: Path, entries: list[tuple[str, bytes, int]], *, dos: bool = False) -> tuple[int, str]:
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, data, mode in entries:
            info = zipfile.ZipInfo("placeholder")
            info.filename = name
            if dos:
                info.create_system = 0
                info.external_attr = 0x10 if name.endswith("/") else 0x20
            else:
                info.create_system = 3
                info.external_attr = mode << 16
            archive.writestr(info, data)
    raw = path.read_bytes()
    return len(raw), hashlib.sha256(raw).hexdigest()


def release_metadata(
    repository: str,
    tag: str,
    assets: list[dict],
    *,
    draft: bool = False,
    release_id: int = 1001,
) -> bytes:
    return json.dumps({
        "id": release_id,
        "tag_name": tag,
        "draft": draft,
        "assets": assets,
    }).encode("utf-8")


def asset_record(
    repository: str,
    tag: str,
    name: str,
    size: int,
    sha256: str | None,
    *,
    asset_id: int = 5001,
    url: str | None = None,
) -> dict:
    record = {
        "id": asset_id,
        "name": name,
        "size": size,
        "browser_download_url": url or f"https://github.com/{repository}/releases/download/{tag}/{name}",
    }
    if sha256 is not None:
        record["digest"] = f"sha256:{sha256}"
    return record


class RestoreReleaseDocsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="restore-release-docs-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.dest = self.root / "site"
        self.inventory_path = self.root / "restore-inventory.json"

    def test_layout_one_versioned_releases_root_latest_and_unreleased_working_tree(self):
        # Fixture 1: root latest (".") + versioned releases ("0.9.0", "0.8.0") + "unreleased" working tree.
        z08 = self.root / "pkg-docs-0.8.0.zip"
        s08, h08 = make_zip(z08, [
            ("0.8.0/index.html", b"<h1>0.8.0</h1>\n", stat.S_IFREG | 0o644),
            ("0.8.0/assets/app.css", b"body{color:#888}\n", stat.S_IFREG | 0o644),
        ])
        z09 = self.root / "pkg-docs-0.9.0.zip"
        s09, h09 = make_zip(z09, [
            ("0.9.0/index.html", b"<h1>0.9.0 latest</h1>\n", stat.S_IFREG | 0o755),
            ("0.9.0/assets/app.css", b"body{color:#999}\n", stat.S_IFREG | 0o644),
        ])
        wt = self.root / "wt-unreleased"
        (wt / "assets").mkdir(parents=True)
        (wt / "index.html").write_bytes(b"<h1>unreleased</h1>\n")
        (wt / "assets/app.css").write_bytes(b"body{color:#000}\n")

        meta_calls: list[str] = []
        download_calls: list[str] = []
        releases = {
            "https://api.github.com/repos/owner/pkg/releases/tags/0.8.0": release_metadata(
                "owner/pkg", "0.8.0", [asset_record("owner/pkg", "0.8.0", "pkg-docs-0.8.0.zip", s08, h08, asset_id=10)]
            ),
            "https://api.github.com/repos/owner/pkg/releases/tags/0.9.0": release_metadata(
                "owner/pkg", "0.9.0", [asset_record("owner/pkg", "0.9.0", "pkg-docs-0.9.0.zip", s09, h09, asset_id=20)]
            ),
        }
        archives = {
            "https://github.com/owner/pkg/releases/download/0.8.0/pkg-docs-0.8.0.zip": z08,
            "https://github.com/owner/pkg/releases/download/0.9.0/pkg-docs-0.9.0.zip": z09,
        }

        def fake_request(url: str, token: str) -> bytes:
            meta_calls.append(url)
            return releases[url]

        def fake_download(url: str, dest: Path, max_bytes: int) -> None:
            download_calls.append(url)
            shutil.copyfile(archives[url], dest)

        manifest = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [
                {
                    "mount": ".",
                    "source": {"type": "release", "repository": "owner/pkg", "tag": "0.9.0", "asset_name": "pkg-docs-0.9.0.zip"},
                    "archive_root": "0.9.0",
                },
                {
                    "mount": "0.9.0",
                    "source": {"type": "release", "repository": "owner/pkg", "tag": "0.9.0", "asset_name": "pkg-docs-0.9.0.zip"},
                    "archive_root": "0.9.0",
                },
                {
                    "mount": "0.8.0",
                    "source": {"type": "release", "repository": "owner/pkg", "tag": "0.8.0", "asset_name": "pkg-docs-0.8.0.zip"},
                    "archive_root": "0.8.0",
                },
            ],
            "working_tree_mounts": [
                {"mount": "unreleased", "source_dir": str(wt)},
            ],
        })

        inventory = mod.restore(
            manifest,
            destination=self.dest,
            inventory_out=self.inventory_path,
            request=fake_request,
            download=fake_download,
        )

        # Release 0.9.0 was mounted twice (at "." and "0.9.0"), yet metadata and archive were fetched once each.
        self.assertEqual(len(meta_calls), 2)
        self.assertEqual(len(download_calls), 2)

        # Exact bytes preserved for every mount without overwriting one another.
        self.assertEqual((self.dest / "index.html").read_bytes(), b"<h1>0.9.0 latest</h1>\n")
        self.assertEqual((self.dest / "assets/app.css").read_bytes(), b"body{color:#999}\n")
        self.assertEqual((self.dest / "0.9.0/index.html").read_bytes(), b"<h1>0.9.0 latest</h1>\n")
        self.assertEqual((self.dest / "0.8.0/index.html").read_bytes(), b"<h1>0.8.0</h1>\n")
        self.assertEqual((self.dest / "0.8.0/assets/app.css").read_bytes(), b"body{color:#888}\n")
        self.assertEqual((self.dest / "unreleased/index.html").read_bytes(), b"<h1>unreleased</h1>\n")
        self.assertEqual((self.dest / "unreleased/assets/app.css").read_bytes(), b"body{color:#000}\n")

        # Restored static docs never retain executable or group/other bits.
        self.assertEqual(stat.S_IMODE((self.dest / "index.html").stat().st_mode), 0o600)

        # Deterministic JSON inventory written and matches returned object.
        written = json.loads(self.inventory_path.read_text(encoding="utf-8"))
        self.assertEqual(written, inventory)
        self.assertEqual([m["mount"] for m in written["mounts"]], [".", "0.8.0", "0.9.0", "unreleased"])
        self.assertEqual(written["mounts"][0]["sha256"], h09)
        self.assertEqual(written["mounts"][1]["sha256"], h08)
        self.assertEqual(written["mounts"][3]["source_type"], "working_tree")

    def test_layout_two_working_tree_manual_at_root_with_versioned_api_submounts(self):
        # Fixture 2: working-tree manual at root (including api/index.html) alongside versioned API docs at api/0.9.0 and api/1.0.0.
        manual = self.root / "manual"
        (manual / "api").mkdir(parents=True)
        (manual / "index.html").write_bytes(b"<h1>Manual</h1>")
        (manual / "api/index.html").write_bytes(b"<h1>API versions</h1>")

        api09 = self.root / "api-0.9.0.zip"
        s09, h09 = make_zip(api09, [
            ("api/index.html", b"<h1>API 0.9.0</h1>", stat.S_IFREG | 0o644),
            ("api/Module.html", b"<p>v0.9</p>", stat.S_IFREG | 0o644),
        ], dos=True)
        api10 = self.root / "api-1.0.0.zip"
        s10, h10 = make_zip(api10, [
            ("api/index.html", b"<h1>API 1.0.0</h1>", stat.S_IFREG | 0o644),
            ("api/Module.html", b"<p>v1.0</p>", stat.S_IFREG | 0o644),
        ])

        manifest = mod.parse_manifest({
            "schema_version": 1,
            "destination": str(self.dest),
            "mounts": [
                {
                    "mount": "api/0.9.0",
                    "source": {"type": "archive", "path": str(api09), "sha256": h09, "size": s09},
                    "archive_root": "api",
                },
                {
                    "mount": "api/1.0.0",
                    "source": {"type": "archive", "path": str(api10), "sha256": f"sha256:{h10}", "size": s10},
                    "archive_root": "api",
                },
            ],
            "working_tree_mounts": [
                {"mount": ".", "source_dir": str(manual)},
            ],
        })

        inventory = mod.restore(manifest)
        self.assertEqual((self.dest / "index.html").read_bytes(), b"<h1>Manual</h1>")
        self.assertEqual((self.dest / "api/index.html").read_bytes(), b"<h1>API versions</h1>")
        self.assertEqual((self.dest / "api/0.9.0/index.html").read_bytes(), b"<h1>API 0.9.0</h1>")
        self.assertEqual((self.dest / "api/0.9.0/Module.html").read_bytes(), b"<p>v0.9</p>")
        self.assertEqual((self.dest / "api/1.0.0/index.html").read_bytes(), b"<h1>API 1.0.0</h1>")
        self.assertEqual(len(inventory["mounts"]), 3)

    def test_legacy_asset_without_api_digest_requires_reviewed_sha256(self):
        z = self.root / "legacy-docs.zip"
        size, sha = make_zip(z, [("index.html", b"legacy", stat.S_IFREG | 0o644)])
        meta = release_metadata(
            "owner/legacy", "0.1.0", [asset_record("owner/legacy", "0.1.0", "legacy-docs.zip", size, None)]
        )

        # Without reviewed sha256 -> explicit unsupported error before download.
        downloaded = False
        def dl(url, dest, max_bytes):
            nonlocal downloaded
            downloaded = True
            shutil.copyfile(z, dest)

        manifest_no_hash = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{
                "mount": "0.1.0",
                "source": {"type": "release", "repository": "owner/legacy", "tag": "0.1.0", "asset_name": "legacy-docs.zip"},
            }],
        })
        with self.assertRaisesRegex(ValueError, "legacy release asset without API SHA-256"):
            mod.restore(manifest_no_hash, destination=self.dest, request=lambda u, t: meta, download=dl)
        self.assertFalse(downloaded)
        self.assertFalse(self.dest.exists())

        # With explicit reviewed sha256 -> admitted and verified.
        manifest_with_hash = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{
                "mount": "0.1.0",
                "source": {
                    "type": "release",
                    "repository": "owner/legacy",
                    "tag": "0.1.0",
                    "asset_name": "legacy-docs.zip",
                    "sha256": sha,
                    "size": size,
                },
            }],
        })
        inv = mod.restore(manifest_with_hash, destination=self.dest, request=lambda u, t: meta, download=dl)
        self.assertTrue(downloaded)
        self.assertEqual(inv["mounts"][0]["digest_source"], "reviewed")
        self.assertEqual((self.dest / "0.1.0/index.html").read_bytes(), b"legacy")

    def test_release_metadata_errors_and_digest_or_size_mismatches_fail_closed(self):
        z = self.root / "docs.zip"
        size, sha = make_zip(z, [("index.html", b"ok", stat.S_IFREG | 0o644)])
        good_asset = asset_record("owner/pkg", "1.0.0", "docs.zip", size, sha)

        bad_cases = [
            ("missing asset", release_metadata("owner/pkg", "1.0.0", [])),
            ("duplicate asset", release_metadata("owner/pkg", "1.0.0", [good_asset, {**good_asset, "id": 5002}])),
            ("draft release", release_metadata("owner/pkg", "1.0.0", [good_asset], draft=True)),
            ("wrong tag_name", release_metadata("owner/pkg", "2.0.0", [good_asset])),
            ("wrong download url", release_metadata(
                "owner/pkg", "1.0.0", [asset_record("owner/pkg", "1.0.0", "docs.zip", size, sha, url="https://evil.example/docs.zip")]
            )),
            ("malformed digest", release_metadata(
                "owner/pkg", "1.0.0", [{**good_asset, "digest": "md5:1234"}]
            )),
        ]
        manifest = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{
                "mount": "1.0.0",
                "source": {"type": "release", "repository": "owner/pkg", "tag": "1.0.0", "asset_name": "docs.zip"},
            }],
        })
        for label, meta in bad_cases:
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    mod.restore(manifest, destination=self.dest, request=lambda u, t, m=meta: m, download=lambda u, d, s: shutil.copyfile(z, d))
                self.assertFalse(self.dest.exists())

        # API digest disagrees with reviewed sha256 or downloaded bytes tampered/truncated.
        good_meta = release_metadata("owner/pkg", "1.0.0", [good_asset])
        manifest_wrong_reviewed = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{
                "mount": "1.0.0",
                "source": {
                    "type": "release",
                    "repository": "owner/pkg",
                    "tag": "1.0.0",
                    "asset_name": "docs.zip",
                    "sha256": "0" * 64,
                },
            }],
        })
        with self.assertRaisesRegex(ValueError, "reviewed SHA-256"):
            mod.restore(manifest_wrong_reviewed, destination=self.dest, request=lambda u, t: good_meta, download=lambda u, d, s: shutil.copyfile(z, d))
        self.assertFalse(self.dest.exists())

        # Tampered bytes on download (same length, different hash) and truncated bytes.
        for label, payload in (("tampered", b"X" * size), ("truncated", z.read_bytes()[:-1])):
            with self.subTest(label=label):
                with self.assertRaisesRegex(ValueError, "integrity verification"):
                    mod.restore(
                        manifest,
                        destination=self.dest,
                        request=lambda u, t: good_meta,
                        download=lambda u, d, s, p=payload: d.write_bytes(p),
                    )
                self.assertFalse(self.dest.exists())

    def test_warm_cache_rehashes_every_time_and_rejects_corrupt_or_symlink_cache(self):
        z = self.root / "docs.zip"
        size, sha = make_zip(z, [("index.html", b"cached", stat.S_IFREG | 0o644)])
        meta = release_metadata("owner/pkg", "1.0.0", [asset_record("owner/pkg", "1.0.0", "docs.zip", size, sha)])
        cache_dir = self.root / "cache"
        downloads = 0

        def dl(url, dest, max_bytes):
            nonlocal downloads
            downloads += 1
            shutil.copyfile(z, dest)

        manifest = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{
                "mount": "1.0.0",
                "source": {"type": "release", "repository": "owner/pkg", "tag": "1.0.0", "asset_name": "docs.zip"},
            }],
        })

        # Cold run populates cache.
        inv1 = mod.restore(manifest, destination=self.root / "d1", cache_dir=cache_dir, request=lambda u, t: meta, download=dl)
        self.assertEqual(downloads, 1)
        self.assertFalse(inv1["mounts"][0]["cache_hit"])

        # Warm run reuses verified cache without downloading.
        inv2 = mod.restore(manifest, destination=self.root / "d2", cache_dir=cache_dir, request=lambda u, t: meta, download=dl)
        self.assertEqual(downloads, 1)
        self.assertTrue(inv2["mounts"][0]["cache_hit"])

        # Corrupt cached bytes -> fails closed without publishing destination.
        cached_file = mod.cache_entry_path(cache_dir, sha, "docs.zip")
        cached_file.write_bytes(b"corrupt" + b"0" * max(0, size - 7))
        with self.assertRaisesRegex(ValueError, "cached archive"):
            mod.restore(manifest, destination=self.root / "d3", cache_dir=cache_dir, request=lambda u, t: meta, download=dl)
        self.assertFalse((self.root / "d3").exists())

        # Symlink in cache -> refused.
        cached_file.unlink()
        cached_file.symlink_to(z)
        with self.assertRaisesRegex(ValueError, "symlink"):
            mod.restore(manifest, destination=self.root / "d4", cache_dir=cache_dir, request=lambda u, t: meta, download=dl)
        self.assertFalse((self.root / "d4").exists())

    def test_missing_landing_page_and_conflicting_mounts_fail_before_publication(self):
        z_no_index = self.root / "no-index.zip"
        make_zip(z_no_index, [("other.html", b"hi", stat.S_IFREG | 0o644)])
        m_missing = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{"mount": "1.0.0", "source": {"type": "archive", "path": str(z_no_index)}}],
        })
        with self.assertRaisesRegex(ValueError, "landing page"):
            mod.restore(m_missing, destination=self.dest)
        self.assertFalse(self.dest.exists())

        # Duplicate / case-colliding / nested non-root mounts rejected in parse_manifest.
        for mounts in (
            [{"mount": "0.9.0", "source": {"type": "archive", "path": str(z_no_index)}},
             {"mount": "0.9.0", "source": {"type": "archive", "path": str(z_no_index)}}],
            [{"mount": "V1", "source": {"type": "archive", "path": str(z_no_index)}},
             {"mount": "v1", "source": {"type": "archive", "path": str(z_no_index)}}],
            [{"mount": "api", "source": {"type": "archive", "path": str(z_no_index)}},
             {"mount": "api/0.9.0", "source": {"type": "archive", "path": str(z_no_index)}}],
        ):
            with self.subTest(mounts=[x["mount"] for x in mounts]), self.assertRaisesRegex(ValueError, "conflicting"):
                mod.parse_manifest({"schema_version": 1, "mounts": mounts})

        # Root mount writing into a submount's path fails before publication.
        z_root = self.root / "root.zip"
        make_zip(z_root, [
            ("index.html", b"root", stat.S_IFREG | 0o644),
            ("0.9.0/index.html", b"overlap", stat.S_IFREG | 0o644),
        ])
        z_sub = self.root / "sub.zip"
        make_zip(z_sub, [("index.html", b"sub", stat.S_IFREG | 0o644)])
        m_overlap = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [
                {"mount": ".", "source": {"type": "archive", "path": str(z_root)}},
                {"mount": "0.9.0", "source": {"type": "archive", "path": str(z_sub)}},
            ],
        })
        with self.assertRaisesRegex(ValueError, "conflicts with mount"):
            mod.restore(m_overlap, destination=self.dest)
        self.assertFalse(self.dest.exists())

        # Cross-mount case-colliding directory spelling ("API/index.html" vs mount "api/0.9.0").
        z_case = self.root / "case.zip"
        make_zip(z_case, [
            ("index.html", b"root", stat.S_IFREG | 0o644),
            ("API/index.html", b"upper", stat.S_IFREG | 0o644),
        ])
        m_case = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [
                {"mount": ".", "source": {"type": "archive", "path": str(z_case)}},
                {"mount": "api/0.9.0", "source": {"type": "archive", "path": str(z_sub)}},
            ],
        })
        with self.assertRaisesRegex(ValueError, "case-colliding"):
            mod.restore(m_case, destination=self.dest)
        self.assertFalse(self.dest.exists())

    def test_archive_path_escapes_aliases_duplicates_links_and_limits_fail_before_publication(self):
        bad_names = [
            "../escape.html",
            "/abs.html",
            "C:drive.html",
            "dir\\file.html",
            "CON",
            "nul.html",
            "COM1.txt",
            "lpt9",
            "trailing.",
            "trailing ",
            "bad\nname.html",
            "hidden\x00.html",
            "a//b.html",
        ]
        for name in bad_names:
            with self.subTest(name=name):
                z = self.root / "bad.zip"
                make_zip(z, [("index.html", b"ok", stat.S_IFREG | 0o644), (name, b"bad", stat.S_IFREG | 0o644)])
                m = mod.parse_manifest({"schema_version": 1, "mounts": [{"mount": ".", "source": {"type": "archive", "path": str(z)}}]})
                with self.assertRaises(ValueError):
                    mod.restore(m, destination=self.dest)
                self.assertFalse(self.dest.exists())

        # Duplicate and case-insensitive aliases (including implicit parents and file/dir collision).
        collision_sets = [
            [("index.html", b"1", stat.S_IFREG | 0o644), ("index.html", b"2", stat.S_IFREG | 0o644)],
            [("index.html", b"1", stat.S_IFREG | 0o644), ("INDEX.HTML", b"2", stat.S_IFREG | 0o644)],
            [("index.html", b"1", stat.S_IFREG | 0o644), ("Dir/a.html", b"1", stat.S_IFREG | 0o644), ("dir/b.html", b"2", stat.S_IFREG | 0o644)],
            [("index.html", b"1", stat.S_IFREG | 0o644), ("sub", b"1", stat.S_IFREG | 0o644), ("sub/child.html", b"2", stat.S_IFREG | 0o644)],
        ]
        for entries in collision_sets:
            with self.subTest(entries=[e[0] for e in entries]):
                z = self.root / "coll.zip"
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    make_zip(z, entries)
                m = mod.parse_manifest({"schema_version": 1, "mounts": [{"mount": ".", "source": {"type": "archive", "path": str(z)}}]})
                with self.assertRaises(ValueError):
                    mod.restore(m, destination=self.dest)
                self.assertFalse(self.dest.exists())

        # Symlinks and special files.
        for kind in (stat.S_IFLNK, stat.S_IFIFO, stat.S_IFCHR, stat.S_IFSOCK):
            with self.subTest(kind=oct(kind)):
                z = self.root / "special.zip"
                make_zip(z, [("index.html", b"ok", stat.S_IFREG | 0o644), ("bad", b"target", kind | 0o777)])
                m = mod.parse_manifest({"schema_version": 1, "mounts": [{"mount": ".", "source": {"type": "archive", "path": str(z)}}]})
                with self.assertRaisesRegex(ValueError, "symlink or special"):
                    mod.restore(m, destination=self.dest)
                self.assertFalse(self.dest.exists())

        # Encrypted ZIP and unknown create_system.
        z = self.root / "enc.zip"
        make_zip(z, [("index.html", b"ok", stat.S_IFREG | 0o644)])
        raw = bytearray(z.read_bytes())
        for sig, off in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
            pos = raw.index(sig) + off
            struct.pack_into("<H", raw, pos, struct.unpack_from("<H", raw, pos)[0] | 1)
        z.write_bytes(raw)
        m = mod.parse_manifest({"schema_version": 1, "mounts": [{"mount": ".", "source": {"type": "archive", "path": str(z)}}]})
        with self.assertRaisesRegex(ValueError, "encrypted"):
            mod.restore(m, destination=self.dest)
        self.assertFalse(self.dest.exists())

        # Extraction limits: max_entries and max_extracted_bytes.
        z_lim = self.root / "lim.zip"
        make_zip(z_lim, [
            ("index.html", b"x" * 50, stat.S_IFREG | 0o644),
            ("extra.html", b"y" * 50, stat.S_IFREG | 0o644),
        ])
        for limits in ({"max_entries": 1}, {"max_extracted_bytes": 60}):
            with self.subTest(limits=limits):
                m = mod.parse_manifest({
                    "schema_version": 1,
                    "limits": limits,
                    "mounts": [{"mount": ".", "source": {"type": "archive", "path": str(z_lim)}}],
                })
                with self.assertRaisesRegex(ValueError, "limit"):
                    mod.restore(m, destination=self.dest)
                self.assertFalse(self.dest.exists())

        # Member outside archive_root rejected.
        z_out = self.root / "out.zip"
        make_zip(z_out, [
            ("0.9.0/index.html", b"ok", stat.S_IFREG | 0o644),
            ("other/leak.html", b"nope", stat.S_IFREG | 0o644),
        ])
        m_out = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{"mount": "0.9.0", "archive_root": "0.9.0", "source": {"type": "archive", "path": str(z_out)}}],
        })
        with self.assertRaisesRegex(ValueError, "archive_root"):
            mod.restore(m_out, destination=self.dest)
        self.assertFalse(self.dest.exists())

    def test_working_tree_symlink_escape_rejected_before_publication(self):
        outside = self.root / "secret.txt"
        outside.write_text("secret")
        wt = self.root / "wt"
        wt.mkdir()
        (wt / "index.html").write_text("ok")
        (wt / "escape.html").symlink_to(outside)

        m = mod.parse_manifest({
            "schema_version": 1,
            "working_tree_mounts": [{"mount": "unreleased", "source_dir": str(wt)}],
        })
        with self.assertRaisesRegex(ValueError, "symlink"):
            mod.restore(m, destination=self.dest)
        self.assertFalse(self.dest.exists())

    def test_interrupted_restore_leaves_no_partial_destination_or_staging(self):
        z1 = self.root / "v1.zip"
        make_zip(z1, [("index.html", b"v1", stat.S_IFREG | 0o644)])
        z2 = self.root / "v2.zip"
        make_zip(z2, [("no-landing.html", b"v2", stat.S_IFREG | 0o644)])

        m = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [
                {"mount": "1.0.0", "source": {"type": "archive", "path": str(z1)}},
                {"mount": "2.0.0", "source": {"type": "archive", "path": str(z2)}},
            ],
        })
        with self.assertRaises(ValueError):
            mod.restore(m, destination=self.dest, inventory_out=self.inventory_path)
        self.assertFalse(self.dest.exists())
        self.assertFalse(self.inventory_path.exists())
        self.assertEqual(list(self.root.glob(".restore-release-docs-stage-*")), [])

        # Simulate interruption during atomic rename publication.
        m_ok = mod.parse_manifest({
            "schema_version": 1,
            "mounts": [{"mount": "1.0.0", "source": {"type": "archive", "path": str(z1)}}],
        })
        with patch.object(mod.os, "rename", side_effect=OSError("interrupted")):
            with self.assertRaises(OSError):
                mod.restore(m_ok, destination=self.dest, inventory_out=self.inventory_path)
        self.assertFalse(self.dest.exists())
        self.assertFalse(self.inventory_path.exists())
        self.assertEqual(list(self.root.glob(".restore-release-docs-stage-*")), [])

        # Pre-existing non-empty destination or symlink destination is refused untouched.
        self.dest.mkdir()
        (self.dest / "keep.html").write_text("keep")
        with self.assertRaisesRegex(ValueError, "not empty"):
            mod.restore(m_ok, destination=self.dest)
        self.assertEqual((self.dest / "keep.html").read_text(), "keep")

        # Pre-existing empty destination succeeds cleanly.
        (self.dest / "keep.html").unlink()
        mod.restore(m_ok, destination=self.dest)
        self.assertEqual((self.dest / "1.0.0/index.html").read_bytes(), b"v1")

    def test_transport_sends_no_credentials_rejects_https_downgrade_and_caps_bytes(self):
        captured_headers: dict[str, str] = {}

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
            captured_headers.update(req.header_items())
            return FakeResponse([b"1234", b"5678"])

        out = self.root / "dl.zip"
        with patch.object(mod.OPENER, "open", side_effect=fake_open):
            mod.download_archive("https://github.com/owner/pkg/releases/download/1.0.0/docs.zip", out, 8)
        self.assertEqual(out.read_bytes(), b"12345678")
        self.assertNotIn("Authorization", captured_headers)

        # Oversized stream stops immediately.
        with patch.object(mod.OPENER, "open", side_effect=fake_open):
            with self.assertRaisesRegex(ValueError, "exceeded expected byte limit"):
                mod.download_archive("https://github.com/owner/pkg/releases/download/1.0.0/docs.zip", out, 4)

        # Non-HTTPS URL and HTTPS-to-HTTP redirect both refused.
        with self.assertRaisesRegex(ValueError, "non-HTTPS"):
            mod.download_archive("http://github.com/owner/pkg/releases/download/1.0.0/docs.zip", out, 8)
        handler = mod.HttpsOnly()
        req = urllib.request.Request("https://github.com/a")
        with self.assertRaisesRegex(ValueError, "away from HTTPS"):
            handler.redirect_request(req, io.BytesIO(), 302, "Found", {}, "http://insecure.example/docs.zip")

    def test_cli_and_action_mode_and_action_yaml_contract(self):
        z = self.root / "docs.zip"
        size, sha = make_zip(z, [("1.0.0/index.html", b"cli-ok", stat.S_IFREG | 0o644)])
        ran = subprocess.run(
            [
                sys.executable,
                str(MODULE_PATH),
                "--destination",
                str(self.dest),
                "--inventory-out",
                str(self.inventory_path),
                "--archive-mount",
                f"mount=1.0.0,path={z},sha256={sha},size={size},archive_root=1.0.0",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(ran.stdout)
        self.assertEqual(parsed["mounts"][0]["sha256"], sha)
        self.assertEqual((self.dest / "1.0.0/index.html").read_bytes(), b"cli-ok")

        # Action mode writes GITHUB_OUTPUT cleanly.
        gh_out = self.root / "gh_output"
        act_dest = self.root / "act-site"
        act_inv = self.root / "act-inv.json"
        env = {
            "INPUT_MANIFEST_JSON": json.dumps({
                "schema_version": 1,
                "mounts": [{"mount": "1.0.0", "archive_root": "1.0.0", "source": {"type": "archive", "path": str(z)}}],
            }),
            "INPUT_DESTINATION": str(act_dest),
            "INPUT_INVENTORY_OUT": str(act_inv),
            "GITHUB_OUTPUT": str(gh_out),
        }
        mod.run_action(env)
        outputs = dict(line.split("=", 1) for line in gh_out.read_text().splitlines())
        self.assertEqual(outputs["destination"], str(act_dest))
        self.assertEqual(outputs["inventory"], str(act_inv))
        self.assertEqual(outputs["mount-count"], "1")

        # Action YAML contract: composite, cross-platform python selector, read-only, no unpinned uses.
        action_yaml = (ACTION_DIR / "action.yml").read_text(encoding="utf-8")
        self.assertIn("using: composite", action_yaml)
        self.assertIn("restore_release_docs.py", action_yaml)
        self.assertIn("PYTHON_COMMAND: ${{ runner.os == 'Windows' && 'python' || 'python3' }}", action_yaml)
        self.assertNotIn("uses:", action_yaml)


if __name__ == "__main__":
    unittest.main()
