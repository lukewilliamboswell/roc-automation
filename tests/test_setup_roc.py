"""Admission, caching and wiring of actions/setup-roc."""

import hashlib
import importlib.util
import io
import json
import os
import re
import tarfile
import tempfile
import unittest
import urllib.error
import warnings
import zipfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / "actions/setup-roc"
spec = importlib.util.spec_from_file_location("setup_roc", ACTION / "setup_roc.py")
setup_roc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup_roc)

TAG = "nightly-2026-11-18-a520eed"
TOP = "roc_nightly-linux_x86_64-2026-11-18-a520eed"
ASSET = TOP + ".tar.gz"
URL = f"https://github.com/roc-lang/nightlies/releases/download/{TAG}/{ASSET}"


def tar_gz(members):
    """members: name -> bytes for a file, None for a directory, ("link", target) for a symlink."""
    return tar_gz_entries(list(members.items()))


def tar_gz_entries(entries):
    """entries: list of (name, content) where content is bytes, None (dir), or ("link", target)."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as bundle:
        for name, content in entries:
            info = tarfile.TarInfo(name)
            if content is None:
                info.type, info.mode = tarfile.DIRTYPE, 0o755
                bundle.addfile(info)
            elif isinstance(content, tuple):
                info.type, info.linkname = tarfile.SYMTYPE, content[1]
                bundle.addfile(info)
            else:
                info.size, info.mode = len(content), 0o755
                bundle.addfile(info, io.BytesIO(content))
    return buffer.getvalue()


def zip_entries(entries):
    """entries: list of (name, content) where content is bytes or None (directory)."""
    buffer = io.BytesIO()
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", UserWarning)
        with zipfile.ZipFile(buffer, "w") as bundle:
            for name, content in entries:
                if content is None:
                    info = zipfile.ZipInfo(name if name.endswith("/") else name + "/")
                    bundle.writestr(info, b"")
                else:
                    bundle.writestr(name, content)
    return buffer.getvalue()


def numbered_release(version="0.1.0", platform="linux_x86_64", extension="tar.gz", content=None, **changes):
    top = f"roc-{platform}-{version}"
    asset_name = f"{top}.{extension}"
    if content is None:
        content = zip_entries([(f"{top}/roc.exe", b"MZ")]) if extension == "zip" else tar_gz({top: None, f"{top}/roc": b"#!/bin/sh\necho roc\n"})
    url = f"https://github.com/roc-lang/roc/releases/download/{version}/{asset_name}"
    asset = {
        "id": 797760322,
        "name": asset_name,
        "size": len(content),
        "digest": "sha256:" + hashlib.sha256(content).hexdigest(),
        "url": "https://api.github.com/repos/roc-lang/roc/releases/assets/797760322",
        "browser_download_url": url,
    }
    source = dict(asset, id=1, name=f"roc-source-{version}.tar.gz",
                  browser_download_url=f"https://github.com/roc-lang/roc/releases/download/{version}/roc-source-{version}.tar.gz")
    metadata = {"id": 459918077, "tag_name": version, "draft": False, "immutable": True, "assets": [source, asset]}
    for key, value in changes.items():
        if key.startswith("asset_"):
            asset[key[6:]] = value
        else:
            metadata[key] = value
    return metadata, content, top, asset_name, url


GOOD = tar_gz({TOP: None, f"{TOP}/roc": b"#!/bin/sh\necho roc\n", f"{TOP}/LICENSE": b"UPL"})


def release(content=GOOD, **changes):
    asset = {"id": 762558296, "name": ASSET, "size": len(content),
             "digest": "sha256:" + hashlib.sha256(content).hexdigest(),
             "url": "https://api.github.com/repos/roc-lang/nightlies/releases/assets/762558296",
             "browser_download_url": URL}
    other = dict(asset, id=1, name="roc_nightly-source-2026-11-18-a520eed.tar.gz",
                 browser_download_url=URL.replace(ASSET, "roc_nightly-source-2026-11-18-a520eed.tar.gz"))
    metadata = {"id": 1, "tag_name": TAG, "draft": False, "immutable": True, "assets": [other, asset]}
    for key, value in changes.items():
        if key.startswith("asset_"):
            asset[key[6:]] = value
        else:
            metadata[key] = value
    return metadata


def selection_for(content=GOOD):
    return setup_roc.select(release(content), "linux_x86_64", "tar.gz", TAG)


def serving(content, calls=None):
    def download(url, destination, size):
        if calls is not None:
            calls.append(url)
        destination.write_bytes(content)
    return download


class Selection(unittest.TestCase):
    def test_selects_the_one_platform_archive_with_its_published_identity(self):
        selected = selection_for()
        self.assertEqual(selected["asset"], ASSET)
        self.assertEqual(selected["url"], URL)
        self.assertEqual(selected["directory"], TOP)
        self.assertEqual(selected["sha256"], hashlib.sha256(GOOD).hexdigest())

    def test_refuses_releases_that_are_not_published_and_immutable(self):
        for changes in ({"draft": True}, {"immutable": False}, {"immutable": None}, {"id": "1"}):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "published immutable"):
                setup_roc.select(release(**changes), "linux_x86_64", "tar.gz", TAG)

    def test_refuses_another_tag_than_the_one_asked_for(self):
        with self.assertRaisesRegex(ValueError, "asked for"):
            setup_roc.select(release(), "linux_x86_64", "tar.gz", "nightly-2026-11-17-0000000")

    def test_refuses_missing_or_ambiguous_assets(self):
        metadata = release()
        metadata["assets"].append(dict(metadata["assets"][1], id=5, name=TOP + "-copy.tar.gz"))
        with self.assertRaisesRegex(ValueError, "2 compiler assets"):
            setup_roc.select(metadata, "linux_x86_64", "tar.gz", TAG)
        with self.assertRaisesRegex(ValueError, "0 compiler assets"):
            setup_roc.select(release(), "linux_arm64", "tar.gz", TAG)

    def test_refuses_an_asset_without_a_sha256_digest(self):
        for digest in (None, "", "sha1:" + "0" * 40, "sha256:" + "A" * 64, "sha256:" + "0" * 63):
            with self.subTest(digest=digest), self.assertRaisesRegex(ValueError, "no SHA-256"):
                setup_roc.select(release(asset_digest=digest), "linux_x86_64", "tar.gz", TAG)

    def test_refuses_an_asset_served_from_another_address(self):
        with self.assertRaisesRegex(ValueError, "is not served from"):
            setup_roc.select(release(asset_browser_download_url="https://example.com/" + ASSET), "linux_x86_64", "tar.gz", TAG)

    def test_refuses_unbounded_or_malformed_sizes(self):
        for size in (0, -1, "95010092", 1.5, setup_roc.MAX_ARCHIVE_BYTES + 1, True):
            with self.subTest(size=size), self.assertRaisesRegex(ValueError, "invalid compiler asset"):
                setup_roc.select(release(asset_size=size), "linux_x86_64", "tar.gz", TAG)

    def test_refuses_malformed_tags_before_asking(self):
        for tag in ("latest", "nightly-../x", "nightly-a/b", "v0.1.0", "0.1", "01.0.0", "0.1.0/x", "0.1.0-..", "nightly-" + "a" * 130):
            with self.subTest(tag=tag), self.assertRaisesRegex(ValueError, "not a Roc nightly tag"):
                setup_roc.resolve({"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_VERSION": tag},
                                request=lambda url, token: self.fail("asked GitHub"))

    def test_asks_for_the_requested_tag_or_channel_with_the_token(self):
        asked = []
        numbered = numbered_release("0.1.0", "linux_x86_64", "tar.gz")[0]

        def answer(url, token):
            asked.append((url, token))
            return json.dumps(numbered if url.startswith(setup_roc.RELEASE_API) else release()).encode()

        setup_roc.resolve({"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_VERSION": TAG, "INPUT_TOKEN": "t"}, answer)
        default = setup_roc.resolve({"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_VERSION": ""}, answer)
        newest = setup_roc.resolve({"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_VERSION": "latest-nightly"}, answer)
        self.assertEqual(asked, [(f"{setup_roc.API}/tags/{TAG}", "t"), (f"{setup_roc.RELEASE_API}/latest", ""),
                                 (f"{setup_roc.API}/latest", "")])
        self.assertEqual((default["tag"], newest["tag"]), ("0.1.0", TAG))

    def test_refuses_a_latest_answer_from_the_other_channel(self):
        numbered = numbered_release("0.1.0", "linux_x86_64", "tar.gz")[0]
        for requested, metadata in (("", release()), ("latest-nightly", numbered)):
            with self.subTest(requested=requested), self.assertRaisesRegex(ValueError, "other release channel"):
                setup_roc.resolve({"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "INPUT_VERSION": requested},
                                lambda url, token: json.dumps(metadata).encode())

    def test_selects_numbered_release_from_roc_lang_roc(self):
        for runner_os, runner_arch, platform, extension in (
            ("Linux", "X64", "linux_x86_64", "tar.gz"),
            ("macOS", "ARM64", "macos_apple_silicon", "tar.gz"),
            ("Windows", "X64", "windows_x86_64", "zip"),
        ):
            with self.subTest(platform=platform):
                metadata, content, top, asset_name, url = numbered_release("0.1.0", platform, extension)
                asked = []

                def answer(request_url, token):
                    asked.append((request_url, token))
                    return json.dumps(metadata).encode()

                selected = setup_roc.resolve(
                    {"RUNNER_OS": runner_os, "RUNNER_ARCH": runner_arch, "INPUT_VERSION": "0.1.0", "INPUT_TOKEN": "tok"},
                    answer,
                )
                self.assertEqual(asked, [(f"{setup_roc.RELEASE_API}/tags/0.1.0", "tok")])
                self.assertEqual(selected["tag"], "0.1.0")
                self.assertEqual(selected["asset"], asset_name)
                self.assertEqual(selected["directory"], top)
                self.assertEqual(selected["url"], url)
                self.assertEqual(selected["sha256"], hashlib.sha256(content).hexdigest())
                # Reject a release asset pointing at the wrong repository.
                bad_meta, *_ = numbered_release("0.1.0", platform, extension, asset_browser_download_url=f"{setup_roc.DOWNLOADS}/0.1.0/{asset_name}")
                with self.assertRaisesRegex(ValueError, "is not served from"):
                    setup_roc.select(bad_meta, platform, extension, "0.1.0")

    def test_unsupported_runner_is_refused(self):
        with self.assertRaisesRegex(ValueError, "no Roc compiler is published"):
            setup_roc.platform_for("Windows", "ARM64")


class Installation(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.store = self.root / "store"
        self.installs = self.root / "temp"

    def test_downloads_verifies_extracts_and_keeps_only_the_archive(self):
        calls = []
        compiler, hit = setup_roc.install(selection_for(), self.installs, self.store, serving(GOOD, calls))
        self.assertFalse(hit)
        self.assertEqual(calls, [URL])
        self.assertEqual((compiler / "roc").read_bytes(), b"#!/bin/sh\necho roc\n")
        self.assertTrue(os.access(compiler / "roc", os.X_OK))
        self.assertEqual(compiler.name, TOP)
        self.assertEqual(sorted(path.name for path in self.store.iterdir()), [ASSET])
        self.assertEqual((self.store / ASSET).read_bytes(), GOOD)
        self.assertEqual(list(compiler.parent.glob("*.tar.gz")), [])

    def test_verified_cached_archive_avoids_the_download(self):
        setup_roc.install(selection_for(), self.installs, self.store, serving(GOOD))
        compiler, hit = setup_roc.install(selection_for(), self.installs, self.store,
                                        lambda *_: self.fail("downloaded despite a verified archive"))
        self.assertTrue(hit)
        self.assertTrue((compiler / "roc").is_file())

    def test_altered_cached_archive_is_replaced_by_a_verified_download(self):
        self.store.mkdir()
        (self.store / ASSET).write_bytes(GOOD[:-1] + bytes([GOOD[-1] ^ 1]))
        calls = []
        compiler, hit = setup_roc.install(selection_for(), self.installs, self.store, serving(GOOD, calls))
        self.assertFalse(hit)
        self.assertEqual(calls, [URL])
        self.assertEqual((self.store / ASSET).read_bytes(), GOOD)
        self.assertTrue((compiler / "roc").is_file())

    def test_cached_symlink_is_never_followed(self):
        self.store.mkdir()
        (self.root / "elsewhere").write_bytes(GOOD)
        (self.store / ASSET).symlink_to(self.root / "elsewhere")
        calls = []
        _, hit = setup_roc.install(selection_for(), self.installs, self.store, serving(GOOD, calls))
        self.assertFalse(hit)
        self.assertEqual(calls, [URL])

    def test_downloaded_bytes_that_differ_from_the_published_digest_install_nothing(self):
        other = tar_gz({TOP: None, f"{TOP}/roc": b"something else entirely"})
        selected = selection_for()
        with self.assertRaisesRegex(ValueError, "does not match"):
            setup_roc.install(selected, self.installs, self.store, serving(other[: selected["size"]].ljust(selected["size"], b"\0")))
        self.assertEqual(list(self.installs.rglob("roc")), [])
        self.assertEqual(list(self.store.iterdir()), [])

    def test_without_a_store_nothing_is_kept(self):
        compiler, hit = setup_roc.install(selection_for(), self.installs, None, serving(GOOD))
        self.assertFalse(hit)
        self.assertTrue((compiler / "roc").is_file())
        self.assertFalse(self.store.exists())

    def test_refuses_members_outside_the_compiler_directory(self):
        for members in ({TOP: None, f"{TOP}/roc": b"x", "elsewhere": b"x"},
                        {TOP: None, f"{TOP}/roc": b"x", f"{TOP}/../escape": b"x"},
                        {TOP: None, f"{TOP}/roc": b"x", "/etc/escape": b"x"},
                        {TOP: None, f"{TOP}/roc": ("link", "/bin/sh")}):
            content = tar_gz(members)
            with self.subTest(members=list(members)), self.assertRaisesRegex(ValueError, "outside|not a relative path|neither a file"):
                setup_roc.install(selection_for(content), self.installs, None, serving(content))
        self.assertFalse((self.root / "escape").exists())

    def test_refuses_an_archive_without_its_compiler(self):
        content = tar_gz({TOP: None, f"{TOP}/LICENSE": b"UPL"})
        with self.assertRaisesRegex(ValueError, "does not contain"):
            setup_roc.install(selection_for(content), self.installs, None, serving(content))

    def test_windows_zip_is_checked_the_same_way(self):
        top = "roc_nightly-windows_x86_64-2026-11-18-a520eed"
        for names, error in (([f"{top}/roc.exe"], None), ([f"{top}/roc.exe", "../escape"], "outside"),
                             ([f"{top}/LICENSE"], "does not contain")):
            buffer = io.BytesIO()
            with zipfile.ZipFile(buffer, "w") as bundle:
                for name in names:
                    bundle.writestr(name, b"MZ")
            content = buffer.getvalue()
            selected = {"tag": TAG, "asset": top + ".zip", "size": len(content), "directory": top, "extension": "zip",
                        "sha256": hashlib.sha256(content).hexdigest(), "url": URL}
            with self.subTest(names=names):
                if error:
                    with self.assertRaisesRegex(ValueError, error):
                        setup_roc.install(selected, self.installs, None, serving(content))
                else:
                    compiler, _ = setup_roc.install(selected, self.installs, None, serving(content))
                    self.assertEqual((compiler / "roc.exe").read_bytes(), b"MZ")

    def test_glue_paths_and_only_the_named_variables_are_exported(self):
        content = tar_gz({TOP: None, f"{TOP}/roc": b"x", f"{TOP}/glue": None, f"{TOP}/glue/ZigGlue.roc": b"",
                          f"{TOP}/glue/env": b"ROC_GLUE_PLATFORM_URL=https://example.com/p.tar.zst\nPATH=/evil\n"})
        compiler, _ = setup_roc.install(selection_for(content), self.installs, None, serving(content))
        self.assertEqual(setup_roc.glue_environment(compiler), {
            "ROC_GLUE_DIR": str(compiler / "glue"), "ROC_ZIG_GLUE": str(compiler / "glue/ZigGlue.roc"),
            "ROC_GLUE_PLATFORM_URL": "https://example.com/p.tar.zst"})

    def test_installs_numbered_release_tarball_and_windows_zip(self):
        for platform, extension, binary in (
            ("linux_x86_64", "tar.gz", "roc"),
            ("macos_apple_silicon", "tar.gz", "roc"),
            ("windows_x86_64", "zip", "roc.exe"),
        ):
            with self.subTest(platform=platform):
                metadata, content, top, _, url = numbered_release("0.1.0", platform, extension)
                selected = setup_roc.select(metadata, platform, extension, "0.1.0")
                calls = []
                compiler, hit = setup_roc.install(selected, self.installs, self.store, serving(content, calls))
                self.assertFalse(hit)
                self.assertEqual(calls, [url])
                self.assertEqual(compiler.name, top)
                self.assertTrue((compiler / binary).is_file())

    def test_legitimate_linux_macos_tarballs_and_windows_zips_pass(self):
        tar_content = tar_gz_entries([
            (TOP, None),
            (f"{TOP}/roc", b"#!/bin/sh\necho roc\n"),
            (f"{TOP}/LICENSE", b"UPL"),
            (f"{TOP}/glue", None),
            (f"{TOP}/glue/ZigGlue.roc", b"module []\n"),
            (f"{TOP}/lib", None),
            (f"{TOP}/lib/null.zig", b""),
            (f"{TOP}/lib/console.roc", b""),
            (f"{TOP}/lib/com10.txt", b""),
        ])
        compiler, _ = setup_roc.install(selection_for(tar_content), self.installs, None, serving(tar_content))
        self.assertTrue((compiler / "roc").is_file())
        self.assertTrue((compiler / "lib/com10.txt").is_file())

        win_top = "roc-windows_x86_64-0.1.0"
        win_zip = zip_entries([
            (f"{win_top}/", None),
            (f"{win_top}/roc.exe", b"MZ"),
            (f"{win_top}/LICENSE", b"UPL"),
            (f"{win_top}/glue/", None),
            (f"{win_top}/glue/RustGlue.roc", b"module []\n"),
        ])
        win_meta, *_ = numbered_release("0.1.0", "windows_x86_64", "zip", content=win_zip)
        win_selected = setup_roc.select(win_meta, "windows_x86_64", "zip", "0.1.0")
        win_compiler, _ = setup_roc.install(win_selected, self.installs, None, serving(win_zip))
        self.assertEqual((win_compiler / "roc.exe").read_bytes(), b"MZ")

    def test_tar_inspection_stops_incrementally_at_member_limit_plus_one(self):
        entries = [(TOP, None), (f"{TOP}/roc", b"x")] + [(f"{TOP}/file-{i}", b"a") for i in range(10)]
        content = tar_gz_entries(entries)
        selected = selection_for(content)
        real_open = setup_roc.tarfile.open
        next_calls = 0

        class CountingTar:
            def __init__(self, inner):
                self._inner = inner

            def __enter__(self):
                self._inner.__enter__()
                return self

            def __exit__(self, *args):
                return self._inner.__exit__(*args)

            def getmembers(self):
                raise AssertionError("incremental inspection must not call getmembers()")

            def next(self):
                nonlocal next_calls
                next_calls += 1
                return self._inner.next()

            def extractall(self, *args, **kwargs):
                raise AssertionError("extractall() must not run when member limit is exceeded")

        def instrumented_open(*args, **kwargs):
            return CountingTar(real_open(*args, **kwargs))

        limit = 4
        with patch.object(setup_roc, "MAX_MEMBERS", limit), patch.object(setup_roc.tarfile, "open", side_effect=instrumented_open):
            with self.assertRaisesRegex(ValueError, "too many members"):
                setup_roc.install(selected, self.installs, None, serving(content))
        self.assertEqual(next_calls, limit + 1)
        self.assertEqual(list(self.installs.iterdir()), [])

    def test_tar_and_zip_refuse_tiny_expansion_limit_before_extraction(self):
        tar_entries = [(TOP, None), (f"{TOP}/roc", b"123456"), (f"{TOP}/overflow", b"123456"), (f"{TOP}/unread", b"1")]
        tar_content = tar_gz_entries(tar_entries)
        real_open = setup_roc.tarfile.open
        next_calls = 0

        class CountingTar:
            def __init__(self, inner):
                self._inner = inner

            def __enter__(self):
                self._inner.__enter__()
                return self

            def __exit__(self, *args):
                return self._inner.__exit__(*args)

            def next(self):
                nonlocal next_calls
                next_calls += 1
                return self._inner.next()

            def extractall(self, *args, **kwargs):
                raise AssertionError("extractall() must not run past expansion limit")

        with patch.object(setup_roc, "MAX_EXTRACTED_BYTES", 10), \
                patch.object(setup_roc.tarfile, "open", side_effect=lambda *a, **k: CountingTar(real_open(*a, **k))):
            with self.assertRaisesRegex(ValueError, "extraction limit"):
                setup_roc.install(selection_for(tar_content), self.installs, None, serving(tar_content))
        # Stops on member 3 (TOP/overflow), never reading member 4 (TOP/unread).
        self.assertEqual(next_calls, 3)
        self.assertEqual(list(self.installs.iterdir()), [])

        win_top = "roc_nightly-windows_x86_64-2026-11-18-a520eed"
        win_zip = zip_entries([(f"{win_top}/roc.exe", b"123456"), (f"{win_top}/overflow", b"123456")])
        win_selected = {"tag": TAG, "asset": win_top + ".zip", "size": len(win_zip), "directory": win_top,
                        "extension": "zip", "sha256": hashlib.sha256(win_zip).hexdigest(), "url": URL}
        with patch.object(setup_roc, "MAX_EXTRACTED_BYTES", 10):
            with self.assertRaisesRegex(ValueError, "extraction limit"):
                setup_roc.install(win_selected, self.installs, None, serving(win_zip))
        self.assertEqual(list(self.installs.iterdir()), [])

    def _assert_rejected_in_tar_and_zip(self, cases, pattern):
        win_top = "roc_nightly-windows_x86_64-2026-11-18-a520eed"
        for label, builder in cases:
            tar_content = tar_gz_entries(builder(TOP, "roc"))
            with self.subTest(kind="tar", case=label):
                with self.assertRaisesRegex(ValueError, pattern):
                    setup_roc.install(selection_for(tar_content), self.installs, None, serving(tar_content))
                self.assertEqual(list(self.installs.iterdir()), [])

            zip_content = zip_entries(builder(win_top, "roc.exe"))
            win_selected = {"tag": TAG, "asset": win_top + ".zip", "size": len(zip_content), "directory": win_top,
                            "extension": "zip", "sha256": hashlib.sha256(zip_content).hexdigest(), "url": URL}
            with self.subTest(kind="zip", case=label):
                with self.assertRaisesRegex(ValueError, pattern):
                    setup_roc.install(win_selected, self.installs, None, serving(zip_content))
                self.assertEqual(list(self.installs.iterdir()), [])

    def test_tar_and_zip_refuse_duplicate_members_and_file_directory_collisions(self):
        cases = [
            ("duplicate-file", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/{b}", b"2")]),
            ("duplicate-dir", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/sub", None), (f"{t}/sub", None)]),
            ("dir-then-file", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/sub", None), (f"{t}/sub", b"x")]),
            ("file-then-dir", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/sub", b"x"), (f"{t}/sub", None)]),
            ("implicit-dir-then-file", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/sub/a", b"x"), (f"{t}/sub", b"y")]),
            ("file-then-nested-file", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/sub", b"x"), (f"{t}/sub/a", b"y")]),
        ]
        self._assert_rejected_in_tar_and_zip(cases, "duplicates|collides")

    def test_tar_and_zip_refuse_case_insensitive_path_aliases(self):
        cases = [
            ("file-case-alias", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/{b.upper()}", b"2")]),
            ("dir-case-alias", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/Glue/a.roc", b"1"), (f"{t}/glue/b.roc", b"2")]),
            ("file-dir-case-alias", lambda t, b: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/Glue", b"1"), (f"{t}/glue/a.roc", b"2")]),
        ]
        self._assert_rejected_in_tar_and_zip(cases, "duplicates|collides|case-colliding")

    def test_tar_and_zip_refuse_windows_reserved_and_trailing_dot_or_space_components(self):
        bad_paths = (
            "CON", "con.txt", "sub/PRN", "AUX.roc", "nul",
            "COM1", "com9.log", "LPT1", "lpt9.bin", "CON .txt",
            "trailing.", "trailing ", "dir./file", "dir /file", "stream:ads",
        )
        cases = [
            (bad, lambda t, b, p=bad: [(t, None), (f"{t}/{b}", b"1"), (f"{t}/{p}", b"x")])
            for bad in bad_paths
        ]
        self._assert_rejected_in_tar_and_zip(cases, "unsafe or reserved Windows path component")


class Transport(unittest.TestCase):
    def test_archive_download_sends_no_credential_and_stops_past_the_published_size(self):
        seen = []

        class Response(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

        def open_(request, timeout):
            seen.append(dict(request.header_items()))
            return Response(b"x" * 11)

        with tempfile.TemporaryDirectory() as temporary, patch.object(setup_roc.OPENER, "open", open_), \
                patch.dict(os.environ, {"GITHUB_TOKEN": "secret", "GH_TOKEN": "secret"}):
            destination = Path(temporary) / "archive"
            setup_roc.fetch(URL, destination, 11)
            with self.assertRaisesRegex(ValueError, "more than the 10 bytes"):
                setup_roc.fetch(URL, destination, 10)
        self.assertTrue(seen)
        for headers in seen:
            self.assertNotIn("Authorization", headers)

    def test_redirect_away_from_https_is_refused(self):
        handler = setup_roc.HttpsOnly()
        with self.assertRaisesRegex(urllib.error.URLError, "away from HTTPS"):
            handler.redirect_request(None, None, 302, "Found", {}, "http://example.com/archive")

    def test_refusals_are_reported_at_once_and_transient_failures_retried(self):
        attempts = []

        def refused():
            attempts.append(1)
            raise urllib.error.HTTPError(URL, 403, "Forbidden", {}, None)

        with patch.object(setup_roc.time, "sleep"), self.assertRaisesRegex(ValueError, "HTTP 403 \\(1 attempt\\)"):
            setup_roc.retrying(refused, "download")
        self.assertEqual(len(attempts), 1)

        def flaky():
            attempts.append(1)
            if len(attempts) < 3:
                raise urllib.error.HTTPError(URL, 502, "Bad Gateway", {}, None)
            return b"ok"

        attempts.clear()
        with patch.object(setup_roc.time, "sleep"):
            self.assertEqual(setup_roc.retrying(flaky, "download"), b"ok")
        self.assertEqual(len(attempts), 3)


class Steps(unittest.TestCase):
    """The prepare and install steps, as action.yml runs them."""

    def test_prepare_then_install_publishes_path_outputs_and_cache_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            files = {name: root / name for name in ("output", "path", "env", "install-output")}
            for path in files.values():
                path.touch()
            env = {"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "RUNNER_TEMP": str(root / "temp"),
                   "XDG_CACHE_HOME": str(root / "cache"), "INPUT_VERSION": TAG, "INPUT_CACHE": "true",
                   "GITHUB_OUTPUT": str(files["output"]), "GITHUB_PATH": str(files["path"]), "GITHUB_ENV": str(files["env"])}
            selected = dict(selection_for(), platform="linux_x86_64")
            with patch.dict(os.environ, env, clear=True), patch.object(setup_roc, "resolve", lambda env: selected):
                setup_roc.main(prepare=True)
            prepared = dict(line.split("=", 1) for line in files["output"].read_text().splitlines())
            sha = hashlib.sha256(GOOD).hexdigest()
            self.assertEqual(prepared["cache-key"], f"roc-v1-linux_x86_64-{sha}")
            self.assertEqual(prepared["store"], str(root / "cache/roc-automation/roc/v1/sha256" / sha))
            install_env = env | {"GITHUB_OUTPUT": str(files["install-output"])} | {
                "SELECTED_" + key.upper(): value for key, value in prepared.items() if key != "cache-key"}
            with patch.dict(os.environ, install_env, clear=True), patch.object(setup_roc, "fetch", serving(GOOD)):
                setup_roc.main(prepare=False)
            installed = dict(line.split("=", 1) for line in files["install-output"].read_text().splitlines())
            self.assertEqual(installed["cache-hit"], "false")
            self.assertEqual(files["path"].read_text(), installed["directory"] + "\n")
            self.assertTrue(Path(installed["roc"]).is_file())
            self.assertTrue(Path(installed["directory"]).is_relative_to(root / "temp"))

    def test_install_rechecks_what_prepare_selected(self):
        sha = hashlib.sha256(GOOD).hexdigest()
        good = {"SELECTED_TAG": TAG, "SELECTED_PLATFORM": "linux_x86_64", "SELECTED_ASSET": ASSET,
                "SELECTED_SIZE": str(len(GOOD)), "SELECTED_SHA256": sha, "SELECTED_URL": URL,
                "SELECTED_DIRECTORY": TOP, "SELECTED_EXTENSION": "tar.gz", "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"}
        self.assertEqual(setup_roc.selection_from(good)["size"], len(GOOD))
        for key, value in (("SELECTED_URL", "https://example.com/" + ASSET), ("SELECTED_SIZE", "-1"),
                           ("SELECTED_DIRECTORY", "../" + TOP), ("SELECTED_SHA256", "0" * 63),
                           ("SELECTED_PLATFORM", "linux_arm64"), ("SELECTED_TAG", "latest"),
                           ("SELECTED_URL", f"{setup_roc.RELEASE_DOWNLOADS}/{TAG}/{ASSET}")):
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                setup_roc.selection_from(good | {key: value})

        rel_top = "roc-linux_x86_64-0.1.0"
        rel_asset = rel_top + ".tar.gz"
        rel_url = f"{setup_roc.RELEASE_DOWNLOADS}/0.1.0/{rel_asset}"
        rel_good = {"SELECTED_TAG": "0.1.0", "SELECTED_PLATFORM": "linux_x86_64", "SELECTED_ASSET": rel_asset,
                    "SELECTED_SIZE": str(len(GOOD)), "SELECTED_SHA256": sha, "SELECTED_URL": rel_url,
                    "SELECTED_DIRECTORY": rel_top, "SELECTED_EXTENSION": "tar.gz", "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"}
        self.assertEqual(setup_roc.selection_from(rel_good)["tag"], "0.1.0")
        for key, value in (("SELECTED_URL", f"{setup_roc.DOWNLOADS}/0.1.0/{rel_asset}"),
                           ("SELECTED_ASSET", ASSET),
                           ("SELECTED_DIRECTORY", TOP)):
            with self.subTest(release_key=key), self.assertRaises(ValueError):
                setup_roc.selection_from(rel_good | {key: value})

    def test_refused_archive_publishes_no_compiler_path_or_extracted_tree(self):
        bad = tar_gz_entries([(TOP, None), (f"{TOP}/roc", b"x"), (f"{TOP}/CON.txt", b"y")])
        sha = hashlib.sha256(bad).hexdigest()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            files = {name: root / name for name in ("output", "path", "env")}
            for path in files.values():
                path.touch()
            env = {
                "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "RUNNER_TEMP": str(root / "temp"),
                "INPUT_CACHE": "false", "GITHUB_OUTPUT": str(files["output"]),
                "GITHUB_PATH": str(files["path"]), "GITHUB_ENV": str(files["env"]),
                "SELECTED_TAG": TAG, "SELECTED_PLATFORM": "linux_x86_64", "SELECTED_ASSET": ASSET,
                "SELECTED_SIZE": str(len(bad)), "SELECTED_SHA256": sha, "SELECTED_URL": URL,
                "SELECTED_DIRECTORY": TOP, "SELECTED_EXTENSION": "tar.gz",
            }
            with patch.dict(os.environ, env, clear=True), patch.object(setup_roc, "fetch", serving(bad)), \
                    self.assertRaisesRegex(ValueError, "reserved Windows path component"):
                setup_roc.main(prepare=False)
            self.assertEqual(files["path"].read_text(), "")
            self.assertEqual(files["output"].read_text(), "")
            self.assertEqual(list((root / "temp").iterdir()), [])


class Wiring(unittest.TestCase):
    def test_every_compiler_install_in_this_repository_uses_the_verified_installer(self):
        sources = [*ROOT.glob(".github/workflows/*.yml"), *ROOT.glob("actions/*/action.yml")]
        for source in sources:
            with self.subTest(source=source.name):
                self.assertNotIn("roc-lang/setup-roc@", source.read_text())

    def test_cache_is_restored_before_admission_and_saved_straight_after_it(self):
        action = (ACTION / "action.yml").read_text()
        restore = action.index("uses: actions/cache/restore@")
        install = action.index("    - id: install\n")
        save = action.index("uses: actions/cache/save@")
        self.assertLess(restore, install)
        self.assertLess(install, save)
        pins = set(re.findall(r"uses: actions/cache/(?:restore|save)@([0-9a-f]{40})", action))
        self.assertEqual(len(pins), 1)
        self.assertNotIn("uses: actions/cache@", action)
        # The token reaches only the metadata step.
        self.assertEqual(action.count("inputs.token"), 1)
        self.assertLess(action.index("inputs.token"), restore)


if __name__ == "__main__":
    unittest.main()
