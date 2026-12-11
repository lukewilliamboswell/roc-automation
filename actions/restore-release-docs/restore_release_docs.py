#!/usr/bin/env python3
"""Verify and restore release-document ZIP archives beneath a fresh destination.

Runtime dependencies:
- Python 3.10+ standard library only (portable across Linux, macOS, and Windows;
  no external unzip, tar, or curl binaries are invoked).

Supported archive layouts:
- Unencrypted ZIP (.zip) archives using ZIP_STORED or ZIP_DEFLATED compression,
  containing portable regular files and directories only (Unix create_system 3
  or DOS/Windows create_system 0).
- Optional single leading archive_root prefix stripped before mounting (for
  example, stripping '0.9.0' from a release-package docs ZIP whose entries live
  under '0.9.0/index.html').

Security boundaries:
- Never executes archived content or repository scripts.
- Resolves each GitHub release's metadata at most once per (repository, tag).
- Legacy release assets lacking an API SHA-256 digest are refused unless the
  caller supplies an explicit reviewed sha256.
- Archive downloads use HTTPS only (rejecting HTTP redirects) with no
  credentials and bounded size/time.
- Exact byte length and SHA-256 are verified before opening any archive.
- Path escapes, Windows reserved/trailing-dot names, case-insensitive aliases,
  duplicates, symlinks/special files, file/directory collisions, mount
  collisions, missing landing pages, and extraction-limit violations fail
  before the destination is published.
- Restores into a private sibling staging directory and publishes atomically so
  an interrupted restore never leaves an apparently complete destination.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import time
from typing import Any, Callable
import urllib.error
import urllib.request
import zipfile

USER_AGENT = "roc-automation-restore-release-docs"
DEFAULT_API_BASE = "https://api.github.com"
DEFAULT_DOWNLOAD_BASE = "https://github.com"

DEFAULT_MAX_METADATA_BYTES = 1024 * 1024
DEFAULT_MAX_ARCHIVE_BYTES = 200 * 1024 * 1024
DEFAULT_MAX_EXTRACTED_BYTES = 512 * 1024 * 1024
DEFAULT_MAX_ENTRIES = 50_000
MAX_CONFIGURABLE_BYTES = 4 * 1024 * 1024 * 1024
MAX_CONFIGURABLE_ENTRIES = 500_000
ATTEMPTS = 3

REPOSITORY_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
TAG_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}")
ASSET_ZIP_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,199}\.zip")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
SAFE_COMPONENT_RE = re.compile(r"[A-Za-z0-9._+@~()-]{1,255}")
RESERVED_WINDOWS = {
    "CON",
    "PRN",
    "AUX",
    "NUL",
    *(f"COM{i}" for i in range(1, 10)),
    *(f"LPT{i}" for i in range(1, 10)),
}

RequestFn = Callable[[str, str], bytes]
DownloadFn = Callable[[str, Path, int], None]


class HttpsOnly(urllib.request.HTTPRedirectHandler):
    max_redirections = 5

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not newurl.startswith("https://"):
            raise ValueError(f"refusing redirect away from HTTPS to {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


OPENER = urllib.request.build_opener(HttpsOnly)


def positive_int(value: Any, *, maximum: int = 2**53) -> bool:
    return type(value) is int and 0 < value <= maximum


def normalize_sha256(value: Any, label: str = "sha256") -> str:
    if not isinstance(value, str):
        raise ValueError(f"{label} must be a lowercase SHA-256 hex string")
    raw = value[7:] if value.startswith("sha256:") else value
    if not SHA256_RE.fullmatch(raw):
        raise ValueError(f"invalid {label}: {value!r}")
    return raw


def validate_repository(value: Any) -> str:
    if not isinstance(value, str) or not REPOSITORY_RE.fullmatch(value):
        raise ValueError(f"invalid repository: {value!r}")
    owner, repo = value.split("/", 1)
    if owner in (".", "..") or repo in (".", ".."):
        raise ValueError(f"invalid repository: {value!r}")
    return value


def validate_tag(value: Any) -> str:
    if not isinstance(value, str) or not TAG_RE.fullmatch(value) or ".." in value:
        raise ValueError(f"invalid release tag: {value!r}")
    return value


def validate_asset_name(value: Any) -> str:
    if not isinstance(value, str) or not ASSET_ZIP_RE.fullmatch(value) or ".." in value:
        raise ValueError(f"invalid ZIP asset name: {value!r}")
    return value


def validate_https_base(value: str, label: str) -> str:
    cleaned = value.rstrip("/")
    if not cleaned.startswith("https://") or any(ord(c) < 32 or ord(c) == 127 or c.isspace() for c in cleaned):
        raise ValueError(f"{label} must be an HTTPS base URL")
    return cleaned


def validate_relative_path(name: str, *, allow_dot: bool = False, label: str = "path") -> str:
    if not isinstance(name, str) or not name or len(name) > 4096:
        raise ValueError(f"unsafe {label}: {name!r}")
    if allow_dot and name == ".":
        return "."
    if "\\" in name or "\x00" in name or name.startswith("/") or name.endswith("/") or re.match(r"[A-Za-z]:", name):
        raise ValueError(f"unsafe {label}: {name!r}")
    parts = name.split("/")
    for part in parts:
        if (
            not part
            or part in (".", "..")
            or not SAFE_COMPONENT_RE.fullmatch(part)
            or part.endswith(".")
            or part.endswith(" ")
            or part.split(".", 1)[0].upper() in RESERVED_WINDOWS
        ):
            raise ValueError(f"unsafe {label} or reserved Windows filename: {name!r}")
    return name


def normalize_archive_root(value: Any) -> str:
    if value is None or value == "":
        return ""
    if not isinstance(value, str):
        raise ValueError("archive_root must be a string")
    stripped = value.rstrip("/")
    if not stripped or stripped == ".":
        raise ValueError(f"invalid archive_root: {value!r}")
    return validate_relative_path(stripped, label="archive_root")


def retrying(action: Callable[[], Any], what: str) -> Any:
    for attempt in range(1, ATTEMPTS + 1):
        try:
            return action()
        except urllib.error.HTTPError as error:
            transient = error.code >= 500 or error.code == 429
            if not transient or attempt == ATTEMPTS:
                raise ValueError(f"{what}: HTTP {error.code} ({attempt} attempt{'s' if attempt > 1 else ''})") from error
        except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
            if attempt == ATTEMPTS:
                raise ValueError(f"{what}: {error} ({attempt} attempts)") from error
        time.sleep(2 ** (attempt - 1))
    raise AssertionError("unreachable")


def request_metadata(url: str, token: str) -> bytes:
    if not url.startswith("https://"):
        raise ValueError(f"refusing non-HTTPS metadata URL: {url}")
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": USER_AGENT,
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    def ask() -> bytes:
        with OPENER.open(urllib.request.Request(url, headers=headers), timeout=60) as response:
            content = response.read(DEFAULT_MAX_METADATA_BYTES + 1)
        if len(content) > DEFAULT_MAX_METADATA_BYTES:
            raise ValueError(f"release metadata exceeds {DEFAULT_MAX_METADATA_BYTES} bytes")
        return content

    return retrying(ask, f"could not read release metadata from {url}")


def download_archive(url: str, destination: Path, max_bytes: int) -> None:
    """Download public release archive bytes with no credentials and strict byte cap."""
    if not url.startswith("https://"):
        raise ValueError(f"refusing non-HTTPS download URL: {url}")

    def fetch() -> None:
        request = urllib.request.Request(
            url,
            headers={"User-Agent": USER_AGENT, "Accept": "application/octet-stream"},
        )
        with OPENER.open(request, timeout=300) as response, destination.open("wb") as stream:
            remaining = max_bytes
            while chunk := response.read(1024 * 1024):
                remaining -= len(chunk)
                if remaining < 0:
                    raise ValueError(f"{url} exceeded expected byte limit ({max_bytes} bytes)")
                stream.write(chunk)

    retrying(fetch, f"could not download {url}")


def copy_regular_file_bounded(source: Path, destination: Path, max_bytes: int) -> tuple[int, str]:
    """Copy a regular non-symlink file with O_NOFOLLOW, returning (size, sha256)."""
    if source.is_symlink():
        raise ValueError(f"refusing symlink source file: {source}")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    try:
        fd = os.open(source, flags)
    except OSError as error:
        raise ValueError(f"cannot open source file {source}: {error}") from error
    digest = hashlib.sha256()
    total = 0
    with os.fdopen(fd, "rb") as incoming:
        meta = os.fstat(incoming.fileno())
        if not stat.S_ISREG(meta.st_mode):
            raise ValueError(f"source path is not a regular file: {source}")
        if meta.st_size > max_bytes:
            raise ValueError(f"source file exceeds byte limit ({max_bytes} bytes): {source}")
        with destination.open("wb") as outgoing:
            while chunk := incoming.read(1024 * 1024):
                total += len(chunk)
                if total > max_bytes:
                    raise ValueError(f"source file grew beyond byte limit ({max_bytes} bytes): {source}")
                digest.update(chunk)
                outgoing.write(chunk)
    return total, digest.hexdigest()


def sha256_and_size(path: Path) -> tuple[int, str]:
    digest = hashlib.sha256()
    total = 0
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            total += len(chunk)
            digest.update(chunk)
    return total, digest.hexdigest()


def resolve_release_asset(
    metadata: Any,
    repository: str,
    tag: str,
    asset_name: str,
    *,
    download_base: str,
    max_archive_bytes: int,
    reviewed_sha256: str | None = None,
    reviewed_size: int | None = None,
) -> dict[str, Any]:
    """Select and validate one release asset from resolved GitHub release metadata."""
    if not isinstance(metadata, dict):
        raise ValueError(f"release metadata for {repository}@{tag} is not a JSON object")
    if metadata.get("draft") is not False or not positive_int(metadata.get("id")):
        raise ValueError(f"release {repository}@{tag} is not a published release")
    if metadata.get("tag_name") != tag:
        raise ValueError(f"requested release tag {tag!r} but metadata reported {metadata.get('tag_name')!r}")
    assets = metadata.get("assets")
    if not isinstance(assets, list):
        raise ValueError(f"release {repository}@{tag} metadata lists no assets")
    matches = [
        item
        for item in assets
        if isinstance(item, dict) and item.get("name") == asset_name
    ]
    if len(matches) == 0:
        raise ValueError(f"release {repository}@{tag} has no asset named {asset_name!r}")
    if len(matches) > 1:
        raise ValueError(f"release {repository}@{tag} has duplicate assets named {asset_name!r}")
    asset = matches[0]
    asset_id = asset.get("id")
    size = asset.get("size")
    if not positive_int(asset_id) or not positive_int(size, maximum=max_archive_bytes):
        raise ValueError(f"invalid asset metadata or size for {repository}@{tag}/{asset_name}")
    expected_url = f"{download_base}/{repository}/releases/download/{tag}/{asset_name}"
    if asset.get("browser_download_url") != expected_url:
        raise ValueError(
            f"asset {asset_name!r} download URL {asset.get('browser_download_url')!r} "
            f"does not match expected {expected_url!r}"
        )
    if reviewed_size is not None and size != reviewed_size:
        raise ValueError(
            f"asset {asset_name!r} API size {size} differs from reviewed size {reviewed_size}"
        )

    api_digest = asset.get("digest")
    if api_digest is not None and api_digest != "":
        if not isinstance(api_digest, str) or not api_digest.startswith("sha256:") or not SHA256_RE.fullmatch(api_digest[7:]):
            raise ValueError(f"malformed API digest for {repository}@{tag}/{asset_name}: {api_digest!r}")
        api_sha256 = api_digest[7:]
        if reviewed_sha256 is not None and not hmac.compare_digest(api_sha256, reviewed_sha256):
            raise ValueError(
                f"asset {asset_name!r} API SHA-256 {api_sha256} differs from reviewed SHA-256 {reviewed_sha256}"
            )
        expected_sha256 = api_sha256
        digest_source = "api+reviewed" if reviewed_sha256 is not None else "api"
    else:
        if reviewed_sha256 is None:
            raise ValueError(
                f"unsupported legacy release asset without API SHA-256 digest: "
                f"{repository}@{tag}/{asset_name}; supply an explicit reviewed sha256"
            )
        expected_sha256 = reviewed_sha256
        digest_source = "reviewed"

    return {
        "repository": repository,
        "tag": tag,
        "asset_name": asset_name,
        "asset_id": asset_id,
        "size": size,
        "sha256": expected_sha256,
        "digest_source": digest_source,
        "url": expected_url,
    }


def validate_zip_entries(
    archive: zipfile.ZipFile,
    *,
    archive_root: str,
    max_entries: int,
    max_extracted_bytes: int,
    landing_page: str,
) -> list[tuple[zipfile.ZipInfo, str, bool]]:
    """Validate every ZIP entry before extraction.

    Returns a list of (ZipInfo, relative_mount_path, is_dir) tuples.
    """
    entries = archive.infolist()
    if not entries:
        raise ValueError("ZIP archive is empty")
    if len(entries) > max_entries:
        raise ValueError(f"ZIP archive entry count {len(entries)} exceeds limit {max_entries}")

    seen: set[str] = set()
    spellings: dict[str, str] = {}
    files: set[str] = set()
    directories: set[str] = set()
    expanded = 0
    planned: list[tuple[zipfile.ZipInfo, str, bool]] = []
    prefix = f"{archive_root}/" if archive_root else ""

    for entry in entries:
        if entry.orig_filename != entry.filename:
            raise ValueError("ZIP member filename contains a NUL byte")
        is_dir = entry.is_dir()
        raw = entry.filename[:-1] if is_dir else entry.filename
        if not raw:
            raise ValueError("ZIP member has an empty path")
        canonical = validate_relative_path(raw, label="ZIP member")

        if entry.flag_bits & 1 or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise ValueError(f"encrypted or unsupported ZIP compression for {entry.filename!r}")

        mode = entry.external_attr >> 16
        kind = stat.S_IFMT(mode)
        if entry.create_system == 3:
            allowed_kind = stat.S_IFDIR if is_dir else stat.S_IFREG
            if kind not in (0, allowed_kind):
                raise ValueError(f"ZIP symlink or special file is forbidden: {entry.filename!r}")
        elif entry.create_system == 0:
            dos_attrs = entry.external_attr & 0xFFFF
            # Reject volume label (0x08), device (0x40), reparse point / symlink (0x400),
            # or directory flag mismatch.
            if dos_attrs & (0x08 | 0x40 | 0x400) or bool(dos_attrs & 0x10) != is_dir:
                raise ValueError(f"unsupported DOS ZIP attributes for {entry.filename!r}")
        else:
            raise ValueError(f"unsupported ZIP metadata origin ({entry.create_system}) for {entry.filename!r}")

        if is_dir and entry.file_size != 0:
            raise ValueError(f"ZIP directory has non-zero content: {entry.filename!r}")
        if entry.file_size < 0:
            raise ValueError(f"ZIP member has negative size: {entry.filename!r}")

        key = canonical.lower()
        if key in seen:
            raise ValueError(f"duplicate or case-colliding ZIP member: {entry.filename!r}")
        seen.add(key)

        parts = canonical.split("/")
        for length in range(1, len(parts) + 1):
            sub = "/".join(parts[:length])
            prev = spellings.setdefault(sub.lower(), sub)
            if prev != sub:
                raise ValueError(f"case-colliding ZIP path: {prev!r} vs {sub!r}")

        (directories if is_dir else files).add(key)
        for length in range(1, len(parts)):
            directories.add("/".join(parts[:length]).lower())

        if archive_root:
            if canonical == archive_root:
                if not is_dir:
                    raise ValueError(f"ZIP archive_root {archive_root!r} is a file, not a directory")
                continue
            if not canonical.startswith(prefix):
                raise ValueError(
                    f"ZIP member {entry.filename!r} lies outside declared archive_root {archive_root!r}"
                )
            rel = canonical[len(prefix) :]
        else:
            rel = canonical

        expanded += entry.file_size
        if expanded > max_extracted_bytes:
            raise ValueError(f"ZIP extraction size {expanded} exceeds limit {max_extracted_bytes}")
        planned.append((entry, rel, is_dir))

    if files & directories:
        raise ValueError("ZIP archive has file/directory path collisions")

    landing_key = f"{archive_root}/{landing_page}".lower() if archive_root else landing_page.lower()
    exact_landing = f"{archive_root}/{landing_page}" if archive_root else landing_page
    if landing_key not in files or spellings.get(landing_key) != exact_landing:
        raise ValueError(f"ZIP archive is missing required landing page {landing_page!r}")

    return planned


def scan_working_tree(
    source_dir: Path,
    *,
    max_entries: int,
    max_extracted_bytes: int,
    landing_page: str,
) -> list[tuple[Path, str, int]]:
    """Validate and inventory regular files in a working-tree directory without following symlinks."""
    if source_dir.is_symlink() or not source_dir.is_dir():
        raise ValueError(f"working-tree source is not a real directory: {source_dir}")

    files: list[tuple[Path, str, int]] = []
    seen: set[str] = set()
    spellings: dict[str, str] = {}
    file_keys: set[str] = set()
    dir_keys: set[str] = set()
    total_bytes = 0
    total_entries = 0

    def walk(current: Path, rel_prefix: str) -> None:
        nonlocal total_bytes, total_entries
        entries = sorted(os.scandir(current), key=lambda item: item.name)
        for item in entries:
            total_entries += 1
            if total_entries > max_entries:
                raise ValueError(f"working-tree entry count exceeds limit {max_entries}")
            st = os.lstat(item.path)
            if stat.S_ISLNK(st.st_mode):
                raise ValueError(f"working-tree contains a forbidden symlink: {item.path}")
            rel = f"{rel_prefix}/{item.name}" if rel_prefix else item.name
            canonical = validate_relative_path(rel, label="working-tree path")
            key = canonical.lower()
            if key in seen:
                raise ValueError(f"working-tree has case-colliding path: {canonical!r}")
            seen.add(key)
            parts = canonical.split("/")
            for length in range(1, len(parts) + 1):
                sub = "/".join(parts[:length])
                prev = spellings.setdefault(sub.lower(), sub)
                if prev != sub:
                    raise ValueError(f"working-tree has case-colliding directory: {prev!r} vs {sub!r}")
            if stat.S_ISDIR(st.st_mode):
                dir_keys.add(key)
                walk(Path(item.path), canonical)
            elif stat.S_ISREG(st.st_mode):
                file_keys.add(key)
                for length in range(1, len(parts)):
                    dir_keys.add("/".join(parts[:length]).lower())
                total_bytes += st.st_size
                if total_bytes > max_extracted_bytes:
                    raise ValueError(f"working-tree size {total_bytes} exceeds limit {max_extracted_bytes}")
                files.append((Path(item.path), canonical, st.st_size))
            else:
                raise ValueError(f"working-tree contains a non-regular file: {item.path}")

    walk(source_dir, "")
    if not files:
        raise ValueError(f"working-tree source directory has no regular files: {source_dir}")
    if file_keys & dir_keys:
        raise ValueError("working-tree has file/directory path collisions")
    if landing_page.lower() not in file_keys or spellings.get(landing_page.lower()) != landing_page:
        raise ValueError(f"working-tree {source_dir} is missing required landing page {landing_page!r}")
    return files


class StagingLedger:
    """Tracks global destination paths across all mounts to forbid any collision."""

    def __init__(self, owned_submounts: dict[str, str], max_entries: int, max_extracted_bytes: int):
        self.owned_submounts = owned_submounts
        self.max_entries = max_entries
        self.max_extracted_bytes = max_extracted_bytes
        self.files: set[str] = set()
        self.dirs: set[str] = set()
        self.spellings: dict[str, str] = {}
        self.entry_count = 0
        self.byte_count = 0

    def reserve_mount_root(self, mount: str) -> None:
        if mount == ".":
            return
        parts = mount.split("/")
        for length in range(1, len(parts) + 1):
            prefix = "/".join(parts[:length])
            key = prefix.lower()
            prev = self.spellings.setdefault(key, prefix)
            if prev != prefix:
                raise ValueError(f"conflicting case-colliding mount path: {prev!r} vs {prefix!r}")
            if key in self.files:
                raise ValueError(f"mount {mount!r} collides with an existing file at {prefix!r}")
            self.dirs.add(key)

    def reserve_path(self, mount: str, rel: str, *, is_dir: bool, size: int = 0) -> str:
        full_rel = rel if mount == "." else f"{mount}/{rel}"
        full_key = full_rel.lower()
        mount_key = mount.lower()

        # No mount may write into another mount's owned subtree.
        for other_key, other_name in self.owned_submounts.items():
            if other_key == mount_key:
                continue
            if full_key == other_key or full_key.startswith(other_key + "/"):
                raise ValueError(
                    f"mount {mount!r} writes {full_rel!r}, which conflicts with mount {other_name!r}"
                )

        self.entry_count += 1
        if self.entry_count > self.max_entries:
            raise ValueError(f"combined restored entry count exceeds limit {self.max_entries}")
        self.byte_count += size
        if self.byte_count > self.max_extracted_bytes:
            raise ValueError(f"combined restored bytes exceed limit {self.max_extracted_bytes}")

        parts = full_rel.split("/")
        for length in range(1, len(parts) + 1):
            prefix = "/".join(parts[:length])
            pkey = prefix.lower()
            prev = self.spellings.setdefault(pkey, prefix)
            if prev != prefix:
                raise ValueError(f"case-colliding path across mounts: {prev!r} vs {prefix!r}")
            if length < len(parts):
                if pkey in self.files:
                    raise ValueError(f"file/directory collision across mounts at {prefix!r}")
                self.dirs.add(pkey)

        if is_dir:
            if full_key in self.files:
                raise ValueError(f"directory collides with file across mounts at {full_rel!r}")
            self.dirs.add(full_key)
        else:
            if full_key in self.files or full_key in self.dirs:
                raise ValueError(f"file collides with existing entry across mounts at {full_rel!r}")
            self.files.add(full_key)
        return full_rel


def validate_destination_before_staging(destination: Path) -> bool:
    """Ensure destination is either absent or an empty non-symlink directory.

    Returns True if destination already exists (as an empty directory).
    """
    if destination.name in ("", ".", ".."):
        raise ValueError(f"destination must name a concrete directory path: {destination}")
    if destination.is_symlink():
        raise ValueError(f"destination must not be a symlink: {destination}")
    if destination.exists():
        if not destination.is_dir():
            raise ValueError(f"destination exists and is not a directory: {destination}")
        if any(destination.iterdir()):
            raise ValueError(f"destination directory already exists and is not empty: {destination}")
        return True
    return False


def publish_staging(staging: Path, destination: Path, existed_empty: bool) -> None:
    """Atomically publish the completed staging directory into destination."""
    os.chmod(staging, 0o700)
    if not existed_empty:
        if destination.is_symlink() or destination.exists():
            raise ValueError(f"destination appeared concurrently before publication: {destination}")
        os.rename(staging, destination)
        return
    if destination.is_symlink() or not destination.is_dir() or any(destination.iterdir()):
        raise ValueError(f"destination changed concurrently before publication: {destination}")
    try:
        os.rename(staging, destination)
    except OSError:
        # Windows cannot os.rename over an existing empty directory.
        destination.rmdir()
        os.rename(staging, destination)


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    encoded = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temp_path = Path(temp_name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(encoded)
        os.replace(temp_path, path)
    finally:
        temp_path.unlink(missing_ok=True)


def parse_limits(raw: Any) -> dict[str, int]:
    limits = {
        "max_archive_bytes": DEFAULT_MAX_ARCHIVE_BYTES,
        "max_extracted_bytes": DEFAULT_MAX_EXTRACTED_BYTES,
        "max_entries": DEFAULT_MAX_ENTRIES,
    }
    if raw is None:
        return limits
    if not isinstance(raw, dict):
        raise ValueError("limits must be a JSON object")
    unknown = set(raw) - set(limits)
    if unknown:
        raise ValueError(f"unknown limits fields: {sorted(unknown)}")
    for key in ("max_archive_bytes", "max_extracted_bytes"):
        if key in raw:
            if not positive_int(raw[key], maximum=MAX_CONFIGURABLE_BYTES):
                raise ValueError(f"invalid {key}: {raw[key]!r}")
            limits[key] = raw[key]
    if "max_entries" in raw:
        if not positive_int(raw["max_entries"], maximum=MAX_CONFIGURABLE_ENTRIES):
            raise ValueError(f"invalid max_entries: {raw['max_entries']!r}")
        limits["max_entries"] = raw["max_entries"]
    return limits


def parse_manifest(raw: Any, *, base_dir: Path | None = None) -> dict[str, Any]:
    """Validate and normalize a restore-release-docs manifest dict."""
    if not isinstance(raw, dict):
        raise ValueError("manifest must be a JSON object")
    allowed_top = {
        "schema_version",
        "destination",
        "inventory_out",
        "limits",
        "mounts",
        "working_tree_mounts",
    }
    unknown = set(raw) - allowed_top
    if unknown:
        raise ValueError(f"unknown manifest fields: {sorted(unknown)}")
    if type(raw.get("schema_version")) is not int or raw["schema_version"] != 1:
        raise ValueError(f"unsupported manifest schema_version: {raw.get('schema_version')!r}")

    limits = parse_limits(raw.get("limits"))
    raw_mounts = raw.get("mounts", [])
    raw_wt_mounts = raw.get("working_tree_mounts", [])
    if not isinstance(raw_mounts, list) or not isinstance(raw_wt_mounts, list):
        raise ValueError("mounts and working_tree_mounts must be lists")

    mounts: list[dict[str, Any]] = []
    for item in raw_mounts:
        if not isinstance(item, dict):
            raise ValueError("each mount entry must be a JSON object")
        unknown_m = set(item) - {"mount", "source", "archive_root", "landing_page"}
        if unknown_m:
            raise ValueError(f"unknown mount fields: {sorted(unknown_m)}")
        mount_path = validate_relative_path(item.get("mount", ""), allow_dot=True, label="mount")
        archive_root = normalize_archive_root(item.get("archive_root", ""))
        landing_page = validate_relative_path(item.get("landing_page", "index.html"), label="landing_page")
        source = item.get("source")
        if not isinstance(source, dict):
            raise ValueError(f"mount {mount_path!r} source must be an object")

        src_type = source.get("type")
        if src_type is None:
            if "path" in source and not any(k in source for k in ("repository", "tag", "asset_name")):
                src_type = "archive"
            elif all(k in source for k in ("repository", "tag", "asset_name")) and "path" not in source:
                src_type = "release"
            else:
                raise ValueError(f"mount {mount_path!r} source has ambiguous or missing type")

        if src_type == "release":
            unknown_s = set(source) - {"type", "repository", "tag", "asset_name", "sha256", "size"}
            if unknown_s:
                raise ValueError(f"unknown release source fields: {sorted(unknown_s)}")
            reviewed_sha = normalize_sha256(source["sha256"]) if source.get("sha256") not in (None, "") else None
            reviewed_size = source.get("size")
            if reviewed_size is not None and not positive_int(reviewed_size, maximum=limits["max_archive_bytes"]):
                raise ValueError(f"invalid reviewed size: {reviewed_size!r}")
            norm_source = {
                "type": "release",
                "repository": validate_repository(source.get("repository")),
                "tag": validate_tag(source.get("tag")),
                "asset_name": validate_asset_name(source.get("asset_name")),
                "sha256": reviewed_sha,
                "size": reviewed_size,
            }
        elif src_type == "archive":
            unknown_s = set(source) - {"type", "path", "sha256", "size"}
            if unknown_s:
                raise ValueError(f"unknown archive source fields: {sorted(unknown_s)}")
            raw_path = source.get("path")
            if not isinstance(raw_path, str) or not raw_path or any(ord(c) < 32 or ord(c) == 127 for c in raw_path):
                raise ValueError(f"invalid archive path: {raw_path!r}")
            resolved_path = Path(raw_path)
            if not resolved_path.is_absolute() and base_dir is not None:
                resolved_path = base_dir / resolved_path
            reviewed_sha = normalize_sha256(source["sha256"]) if source.get("sha256") not in (None, "") else None
            reviewed_size = source.get("size")
            if reviewed_size is not None and not positive_int(reviewed_size, maximum=limits["max_archive_bytes"]):
                raise ValueError(f"invalid archive size: {reviewed_size!r}")
            norm_source = {
                "type": "archive",
                "path": str(resolved_path),
                "sha256": reviewed_sha,
                "size": reviewed_size,
            }
        else:
            raise ValueError(f"unsupported source type: {src_type!r}")

        mounts.append({
            "mount": mount_path,
            "source": norm_source,
            "archive_root": archive_root,
            "landing_page": landing_page,
        })

    wt_mounts: list[dict[str, Any]] = []
    for item in raw_wt_mounts:
        if not isinstance(item, dict):
            raise ValueError("each working_tree_mount entry must be a JSON object")
        unknown_w = set(item) - {"mount", "source_dir", "landing_page"}
        if unknown_w:
            raise ValueError(f"unknown working_tree_mount fields: {sorted(unknown_w)}")
        mount_path = validate_relative_path(item.get("mount", ""), allow_dot=True, label="mount")
        landing_page = validate_relative_path(item.get("landing_page", "index.html"), label="landing_page")
        raw_dir = item.get("source_dir")
        if not isinstance(raw_dir, str) or not raw_dir or any(ord(c) < 32 or ord(c) == 127 for c in raw_dir):
            raise ValueError(f"invalid working-tree source_dir: {raw_dir!r}")
        resolved_dir = Path(raw_dir)
        if not resolved_dir.is_absolute() and base_dir is not None:
            resolved_dir = base_dir / resolved_dir
        wt_mounts.append({
            "mount": mount_path,
            "source_dir": str(resolved_dir),
            "landing_page": landing_page,
        })

    if not mounts and not wt_mounts:
        raise ValueError("manifest must declare at least one mount or working_tree_mount")

    # Validate mount uniqueness and non-overlapping non-root submounts.
    seen_mounts: dict[str, str] = {}
    for entry in [*mounts, *wt_mounts]:
        m = entry["mount"]
        key = m.lower()
        if key in seen_mounts:
            raise ValueError(f"conflicting duplicate mount: {seen_mounts[key]!r} and {m!r}")
        seen_mounts[key] = m

    non_root = sorted(k for k in seen_mounts if k != ".")
    for i, first in enumerate(non_root):
        for second in non_root[i + 1 :]:
            if second.startswith(first + "/"):
                raise ValueError(
                    f"conflicting nested mounts: {seen_mounts[first]!r} and {seen_mounts[second]!r}"
                )

    destination = raw.get("destination")
    if destination is not None:
        if not isinstance(destination, str) or not destination or any(ord(c) < 32 or ord(c) == 127 for c in destination):
            raise ValueError(f"invalid destination path: {destination!r}")
        dest_path = Path(destination)
        if not dest_path.is_absolute() and base_dir is not None:
            dest_path = base_dir / dest_path
        destination = str(dest_path)

    inventory_out = raw.get("inventory_out")
    if inventory_out is not None:
        if not isinstance(inventory_out, str) or not inventory_out or any(ord(c) < 32 or ord(c) == 127 for c in inventory_out):
            raise ValueError(f"invalid inventory_out path: {inventory_out!r}")
        inv_path = Path(inventory_out)
        if not inv_path.is_absolute() and base_dir is not None:
            inv_path = base_dir / inv_path
        inventory_out = str(inv_path)

    return {
        "schema_version": 1,
        "destination": destination,
        "inventory_out": inventory_out,
        "limits": limits,
        "mounts": mounts,
        "working_tree_mounts": wt_mounts,
    }


def cache_entry_path(cache_dir: Path, sha256: str, asset_name: str) -> Path:
    return cache_dir / "v1" / "sha256" / sha256 / asset_name


def acquire_release_archive(
    selection: dict[str, Any],
    scratch_dir: Path,
    *,
    cache_dir: Path | None,
    download: DownloadFn,
) -> tuple[Path, bool]:
    """Acquire and verify a selected release archive, returning (local_path, cache_hit)."""
    expected_size = selection["size"]
    expected_sha256 = selection["sha256"]
    target = scratch_dir / f"{expected_sha256}-{selection['asset_name']}"

    if cache_dir is not None:
        cached = cache_entry_path(cache_dir, expected_sha256, selection["asset_name"])
        if cached.is_symlink() or cached.exists():
            actual_size, actual_sha256 = copy_regular_file_bounded(cached, target, expected_size)
            if actual_size != expected_size or not hmac.compare_digest(actual_sha256, expected_sha256):
                target.unlink(missing_ok=True)
                raise ValueError(
                    f"cached archive {cached} failed integrity verification "
                    f"(expected {expected_size} bytes / {expected_sha256}, "
                    f"got {actual_size} bytes / {actual_sha256})"
                )
            return target, True

    download(selection["url"], target, expected_size)
    actual_size, actual_sha256 = sha256_and_size(target)
    if actual_size != expected_size or not hmac.compare_digest(actual_sha256, expected_sha256):
        target.unlink(missing_ok=True)
        raise ValueError(
            f"downloaded archive {selection['url']} failed integrity verification "
            f"(expected {expected_size} bytes / {expected_sha256}, "
            f"got {actual_size} bytes / {actual_sha256})"
        )

    if cache_dir is not None:
        cached = cache_entry_path(cache_dir, expected_sha256, selection["asset_name"])
        if cached.parent.is_symlink():
            raise ValueError(f"cache directory must not be a symlink: {cached.parent}")
        cached.parent.mkdir(parents=True, exist_ok=True)
        fd, temp_name = tempfile.mkstemp(prefix=".verified-", dir=cached.parent)
        temp_path = Path(temp_name)
        try:
            with os.fdopen(fd, "wb") as outgoing, target.open("rb") as incoming:
                shutil.copyfileobj(incoming, outgoing, 1024 * 1024)
            os.replace(temp_path, cached)
        finally:
            temp_path.unlink(missing_ok=True)

    return target, False


def extract_zip_into_staging(
    archive_path: Path,
    *,
    mount: str,
    archive_root: str,
    landing_page: str,
    staging_root: Path,
    ledger: StagingLedger,
    max_entries: int,
    max_extracted_bytes: int,
) -> tuple[int, int]:
    """Validate and extract a verified ZIP archive into staging_root."""
    with zipfile.ZipFile(archive_path, "r") as archive:
        planned = validate_zip_entries(
            archive,
            archive_root=archive_root,
            max_entries=max_entries,
            max_extracted_bytes=max_extracted_bytes,
            landing_page=landing_page,
        )
        ledger.reserve_mount_root(mount)
        reserved: list[tuple[zipfile.ZipInfo, str, bool]] = []
        for entry, rel, is_dir in planned:
            full_rel = ledger.reserve_path(mount, rel, is_dir=is_dir, size=entry.file_size)
            reserved.append((entry, full_rel, is_dir))

        mount_dir = staging_root if mount == "." else staging_root.joinpath(*mount.split("/"))
        mount_dir.mkdir(parents=True, exist_ok=True)

        file_count = 0
        extracted_bytes = 0
        for entry, full_rel, is_dir in reserved:
            target = staging_root.joinpath(*full_rel.split("/"))
            if is_dir:
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry, "r") as incoming, target.open("xb") as outgoing:
                remaining = entry.file_size
                while remaining > 0:
                    chunk = incoming.read(min(65536, remaining))
                    if not chunk:
                        raise ValueError(f"truncated ZIP member: {entry.filename!r}")
                    outgoing.write(chunk)
                    remaining -= len(chunk)
                if incoming.read(1):
                    raise ValueError(f"ZIP member exceeded declared size: {entry.filename!r}")
            os.chmod(target, 0o600)
            file_count += 1
            extracted_bytes += entry.file_size

    landing_target = mount_dir.joinpath(*landing_page.split("/"))
    if landing_target.is_symlink() or not landing_target.is_file():
        raise ValueError(f"mount {mount!r} is missing staged landing page {landing_page!r}")
    return file_count, extracted_bytes


def copy_working_tree_into_staging(
    source_dir: Path,
    *,
    mount: str,
    landing_page: str,
    staging_root: Path,
    ledger: StagingLedger,
    max_entries: int,
    max_extracted_bytes: int,
) -> tuple[int, int, str]:
    """Validate and copy regular files from source_dir into staging_root."""
    scanned = scan_working_tree(
        source_dir,
        max_entries=max_entries,
        max_extracted_bytes=max_extracted_bytes,
        landing_page=landing_page,
    )
    ledger.reserve_mount_root(mount)
    reserved: list[tuple[Path, str, str, int]] = []
    for src_path, rel, size in scanned:
        full_rel = ledger.reserve_path(mount, rel, is_dir=False, size=size)
        reserved.append((src_path, rel, full_rel, size))

    mount_dir = staging_root if mount == "." else staging_root.joinpath(*mount.split("/"))
    mount_dir.mkdir(parents=True, exist_ok=True)

    tree_digest = hashlib.sha256()
    file_count = 0
    total_bytes = 0
    for src_path, rel, full_rel, declared_size in reserved:
        target = staging_root.joinpath(*full_rel.split("/"))
        target.parent.mkdir(parents=True, exist_ok=True)
        # Copy via O_NOFOLLOW into an exclusive new file.
        if src_path.is_symlink():
            raise ValueError(f"working-tree file became a symlink: {src_path}")
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
        fd = os.open(src_path, flags)
        file_digest = hashlib.sha256()
        copied = 0
        with os.fdopen(fd, "rb") as incoming, target.open("xb") as outgoing:
            st = os.fstat(incoming.fileno())
            if not stat.S_ISREG(st.st_mode):
                raise ValueError(f"working-tree entry is not a regular file: {src_path}")
            while chunk := incoming.read(65536):
                copied += len(chunk)
                if copied > declared_size:
                    raise ValueError(f"working-tree file grew during copy: {src_path}")
                file_digest.update(chunk)
                outgoing.write(chunk)
        if copied != declared_size:
            raise ValueError(f"working-tree file size changed during copy: {src_path}")
        os.chmod(target, 0o600)
        tree_digest.update(f"{rel}\0{copied}\0{file_digest.hexdigest()}\n".encode("utf-8"))
        file_count += 1
        total_bytes += copied

    landing_target = mount_dir.joinpath(*landing_page.split("/"))
    if landing_target.is_symlink() or not landing_target.is_file():
        raise ValueError(f"working-tree mount {mount!r} is missing staged landing page {landing_page!r}")
    return file_count, total_bytes, tree_digest.hexdigest()


def restore(
    manifest: dict[str, Any],
    *,
    destination: Path | None = None,
    inventory_out: Path | None = None,
    cache_dir: Path | None = None,
    token: str = "",
    api_base: str = DEFAULT_API_BASE,
    download_base: str = DEFAULT_DOWNLOAD_BASE,
    request: RequestFn | None = None,
    download: DownloadFn | None = None,
) -> dict[str, Any]:
    """Execute a validated restore manifest atomically and return its inventory."""
    request_fn = request or request_metadata
    download_fn = download or download_archive
    api_base = validate_https_base(api_base, "api_base")
    download_base = validate_https_base(download_base, "download_base")

    dest = destination if destination is not None else (Path(manifest["destination"]) if manifest.get("destination") else None)
    if dest is None:
        raise ValueError("destination directory must be provided in manifest or CLI")
    inv_path = inventory_out if inventory_out is not None else (Path(manifest["inventory_out"]) if manifest.get("inventory_out") else None)

    existed_empty = validate_destination_before_staging(dest)
    parent = dest.parent
    parent.mkdir(parents=True, exist_ok=True)

    limits = manifest["limits"]
    owned_submounts = {
        entry["mount"].lower(): entry["mount"]
        for entry in [*manifest["mounts"], *manifest["working_tree_mounts"]]
        if entry["mount"] != "."
    }
    ledger = StagingLedger(owned_submounts, limits["max_entries"], limits["max_extracted_bytes"])

    # Resolve each (repository, tag) metadata at most once.
    release_cache: dict[tuple[str, str], dict[str, Any]] = {}
    downloaded_cache: dict[tuple[str, str, str], tuple[Path, bool, dict[str, Any]]] = {}
    inventory_mounts: list[dict[str, Any]] = []

    staging = Path(tempfile.mkdtemp(prefix=".restore-release-docs-stage-", dir=parent))
    os.chmod(staging, 0o700)
    try:
        with tempfile.TemporaryDirectory(prefix="restore-release-docs-work-") as work_str:
            work_dir = Path(work_str)

            for index, item in enumerate(manifest["mounts"]):
                mount = item["mount"]
                archive_root = item["archive_root"]
                landing_page = item["landing_page"]
                source = item["source"]

                if source["type"] == "release":
                    rel_key = (source["repository"], source["tag"])
                    if rel_key not in release_cache:
                        url = f"{api_base}/repos/{source['repository']}/releases/tags/{source['tag']}"
                        try:
                            metadata = json.loads(request_fn(url, token))
                        except json.JSONDecodeError as error:
                            raise ValueError(f"release metadata from {url} is not valid JSON") from error
                        release_cache[rel_key] = metadata
                    selection = resolve_release_asset(
                        release_cache[rel_key],
                        source["repository"],
                        source["tag"],
                        source["asset_name"],
                        download_base=download_base,
                        max_archive_bytes=limits["max_archive_bytes"],
                        reviewed_sha256=source["sha256"],
                        reviewed_size=source["size"],
                    )
                    asset_key = (source["repository"], source["tag"], source["asset_name"])
                    if asset_key in downloaded_cache:
                        local_archive, cache_hit, prev_sel = downloaded_cache[asset_key]
                        # Re-verify even on intra-run reuse.
                        actual_size, actual_sha = sha256_and_size(local_archive)
                        if actual_size != selection["size"] or not hmac.compare_digest(actual_sha, selection["sha256"]):
                            raise ValueError(f"verified archive changed on disk: {local_archive}")
                        selection = prev_sel
                    else:
                        local_archive, cache_hit = acquire_release_archive(
                            selection,
                            work_dir,
                            cache_dir=cache_dir,
                            download=download_fn,
                        )
                        downloaded_cache[asset_key] = (local_archive, cache_hit, selection)

                    file_count, extracted_bytes = extract_zip_into_staging(
                        local_archive,
                        mount=mount,
                        archive_root=archive_root,
                        landing_page=landing_page,
                        staging_root=staging,
                        ledger=ledger,
                        max_entries=limits["max_entries"],
                        max_extracted_bytes=limits["max_extracted_bytes"],
                    )
                    inventory_mounts.append({
                        "mount": mount,
                        "source_type": "release",
                        "repository": selection["repository"],
                        "tag": selection["tag"],
                        "asset_name": selection["asset_name"],
                        "asset_id": selection["asset_id"],
                        "url": selection["url"],
                        "size": selection["size"],
                        "sha256": selection["sha256"],
                        "digest_source": selection["digest_source"],
                        "cache_hit": cache_hit,
                        "archive_root": archive_root,
                        "landing_page": landing_page,
                        "file_count": file_count,
                        "extracted_bytes": extracted_bytes,
                    })
                else:
                    src_path = Path(source["path"])
                    local_copy = work_dir / f"local-{index}.zip"
                    actual_size, actual_sha256 = copy_regular_file_bounded(
                        src_path, local_copy, limits["max_archive_bytes"]
                    )
                    if source["size"] is not None and actual_size != source["size"]:
                        raise ValueError(
                            f"local archive {src_path} size {actual_size} differs from expected {source['size']}"
                        )
                    if source["sha256"] is not None and not hmac.compare_digest(actual_sha256, source["sha256"]):
                        raise ValueError(
                            f"local archive {src_path} SHA-256 {actual_sha256} differs from expected {source['sha256']}"
                        )
                    file_count, extracted_bytes = extract_zip_into_staging(
                        local_copy,
                        mount=mount,
                        archive_root=archive_root,
                        landing_page=landing_page,
                        staging_root=staging,
                        ledger=ledger,
                        max_entries=limits["max_entries"],
                        max_extracted_bytes=limits["max_extracted_bytes"],
                    )
                    inventory_mounts.append({
                        "mount": mount,
                        "source_type": "archive",
                        "path": str(src_path),
                        "size": actual_size,
                        "sha256": actual_sha256,
                        "digest_source": "reviewed" if source["sha256"] is not None else "computed",
                        "archive_root": archive_root,
                        "landing_page": landing_page,
                        "file_count": file_count,
                        "extracted_bytes": extracted_bytes,
                    })

            for item in manifest["working_tree_mounts"]:
                mount = item["mount"]
                source_dir = Path(item["source_dir"])
                landing_page = item["landing_page"]
                file_count, total_bytes, tree_sha256 = copy_working_tree_into_staging(
                    source_dir,
                    mount=mount,
                    landing_page=landing_page,
                    staging_root=staging,
                    ledger=ledger,
                    max_entries=limits["max_entries"],
                    max_extracted_bytes=limits["max_extracted_bytes"],
                )
                inventory_mounts.append({
                    "mount": mount,
                    "source_type": "working_tree",
                    "source_dir": str(source_dir),
                    "landing_page": landing_page,
                    "file_count": file_count,
                    "extracted_bytes": total_bytes,
                    "tree_sha256": tree_sha256,
                })

        publish_staging(staging, dest, existed_empty)
    except BaseException:
        shutil.rmtree(staging, ignore_errors=True)
        raise

    inventory = {
        "schema_version": 1,
        "destination": str(dest),
        "mounts": sorted(inventory_mounts, key=lambda record: record["mount"]),
    }
    if inv_path is not None:
        atomic_write_json(inv_path, inventory)
    return inventory


def parse_kv_mount(spec: str, kind: str) -> dict[str, Any]:
    """Parse key=value comma-separated CLI mount spec."""
    fields: dict[str, str] = {}
    for token in spec.split(","):
        if "=" not in token:
            raise ValueError(f"invalid --{kind}-mount entry {token!r}; expected key=value")
        key, value = token.split("=", 1)
        key = key.strip()
        if not key or key in fields:
            raise ValueError(f"duplicate or empty key {key!r} in --{kind}-mount")
        fields[key] = value.strip()

    if kind == "release":
        source: dict[str, Any] = {
            "type": "release",
            "repository": fields.pop("repository", ""),
            "tag": fields.pop("tag", ""),
            "asset_name": fields.pop("asset_name", ""),
        }
        if "sha256" in fields:
            source["sha256"] = fields.pop("sha256")
        if "size" in fields:
            raw_size = fields.pop("size")
            if not raw_size.isdigit():
                raise ValueError(f"invalid size {raw_size!r} in --release-mount")
            source["size"] = int(raw_size)
        entry: dict[str, Any] = {"mount": fields.pop("mount", ""), "source": source}
        if "archive_root" in fields:
            entry["archive_root"] = fields.pop("archive_root")
        if "landing_page" in fields:
            entry["landing_page"] = fields.pop("landing_page")
        if fields:
            raise ValueError(f"unknown keys in --release-mount: {sorted(fields)}")
        return entry

    if kind == "archive":
        source = {"type": "archive", "path": fields.pop("path", "")}
        if "sha256" in fields:
            source["sha256"] = fields.pop("sha256")
        if "size" in fields:
            raw_size = fields.pop("size")
            if not raw_size.isdigit():
                raise ValueError(f"invalid size {raw_size!r} in --archive-mount")
            source["size"] = int(raw_size)
        entry = {"mount": fields.pop("mount", ""), "source": source}
        if "archive_root" in fields:
            entry["archive_root"] = fields.pop("archive_root")
        if "landing_page" in fields:
            entry["landing_page"] = fields.pop("landing_page")
        if fields:
            raise ValueError(f"unknown keys in --archive-mount: {sorted(fields)}")
        return entry

    if kind == "working-tree":
        entry = {
            "mount": fields.pop("mount", ""),
            "source_dir": fields.pop("source_dir", ""),
        }
        if "landing_page" in fields:
            entry["landing_page"] = fields.pop("landing_page")
        if fields:
            raise ValueError(f"unknown keys in --working-tree-mount: {sorted(fields)}")
        return entry

    raise ValueError(f"unknown mount kind: {kind}")


def write_github_outputs(path: str, values: dict[str, str]) -> None:
    for key, val in values.items():
        if "\n" in val or "\r" in val:
            raise ValueError(f"multiline GitHub output for {key}")
    with open(path, "a", encoding="utf-8") as stream:
        for key, val in values.items():
            stream.write(f"{key}={val}\n")


def run_action(env: dict[str, str]) -> dict[str, Any]:
    manifest_file = env.get("INPUT_MANIFEST", "").strip()
    manifest_json = env.get("INPUT_MANIFEST_JSON", "").strip()
    if bool(manifest_file) == bool(manifest_json):
        raise ValueError("provide exactly one of manifest or manifest-json")
    if manifest_file:
        path = Path(manifest_file)
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"manifest is not a regular file: {path}")
        raw = json.loads(path.read_text(encoding="utf-8"))
        manifest = parse_manifest(raw, base_dir=path.parent)
    else:
        raw = json.loads(manifest_json)
        manifest = parse_manifest(raw, base_dir=Path.cwd())

    dest_override = env.get("INPUT_DESTINATION", "").strip()
    inv_override = env.get("INPUT_INVENTORY_OUT", "").strip()
    cache_override = env.get("INPUT_CACHE_DIR", "").strip()
    token = env.get("INPUT_TOKEN", "").strip()

    destination = Path(dest_override) if dest_override else None
    inventory_out = Path(inv_override) if inv_override else None
    if inventory_out is None and manifest.get("inventory_out") is None and env.get("RUNNER_TEMP"):
        inventory_out = Path(env["RUNNER_TEMP"]) / "restore-release-docs-inventory.json"
    cache_dir = Path(cache_override) if cache_override else None

    inventory = restore(
        manifest,
        destination=destination,
        inventory_out=inventory_out,
        cache_dir=cache_dir,
        token=token,
    )
    if env.get("GITHUB_OUTPUT"):
        write_github_outputs(
            env["GITHUB_OUTPUT"],
            {
                "destination": inventory["destination"],
                "inventory": str(inventory_out or manifest.get("inventory_out") or ""),
                "mount-count": str(len(inventory["mounts"])),
            },
        )
    return inventory


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify selected release-document ZIP archives and restore them beneath a fresh destination."
    )
    parser.add_argument("--action", action="store_true", help="Read inputs from GitHub Action INPUT_* variables.")
    parser.add_argument("--manifest", help="Path to a JSON restore plan manifest (or '-' for stdin).")
    parser.add_argument("--destination", help="Fresh destination directory to publish restored documentation into.")
    parser.add_argument("--inventory-out", help="Write deterministic JSON restore inventory to this path.")
    parser.add_argument("--cache-dir", help="Optional content-addressed verified archive cache directory.")
    parser.add_argument("--token", default="", help="Optional GitHub token for release metadata API requests only.")
    parser.add_argument("--api-base", default=DEFAULT_API_BASE, help="GitHub API HTTPS base URL.")
    parser.add_argument("--download-base", default=DEFAULT_DOWNLOAD_BASE, help="GitHub download HTTPS base URL.")
    parser.add_argument(
        "--release-mount",
        action="append",
        default=[],
        help="Repeatable key=value spec: mount=...,repository=...,tag=...,asset_name=...[,sha256=...][,size=...][,archive_root=...][,landing_page=...]",
    )
    parser.add_argument(
        "--archive-mount",
        action="append",
        default=[],
        help="Repeatable key=value spec: mount=...,path=...[,sha256=...][,size=...][,archive_root=...][,landing_page=...]",
    )
    parser.add_argument(
        "--working-tree-mount",
        action="append",
        default=[],
        help="Repeatable key=value spec: mount=...,source_dir=...[,landing_page=...]",
    )
    parser.add_argument("--max-archive-bytes", type=int, help="Maximum bytes per archive.")
    parser.add_argument("--max-extracted-bytes", type=int, help="Maximum total extracted bytes.")
    parser.add_argument("--max-entries", type=int, help="Maximum total archive/working-tree entries.")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.action:
        inventory = run_action(dict(os.environ))
        print(json.dumps(inventory, indent=2, sort_keys=True))
        return 0

    if args.manifest and (args.release_mount or args.archive_mount or args.working_tree_mount):
        raise ValueError("cannot combine --manifest with CLI --*-mount flags")

    if args.manifest:
        if args.manifest == "-":
            raw = json.loads(sys.stdin.read())
            base_dir = Path.cwd()
        else:
            manifest_path = Path(args.manifest)
            if manifest_path.is_symlink() or not manifest_path.is_file():
                raise ValueError(f"manifest is not a regular file: {manifest_path}")
            raw = json.loads(manifest_path.read_text(encoding="utf-8"))
            base_dir = manifest_path.parent
    else:
        raw = {
            "schema_version": 1,
            "mounts": [
                *(parse_kv_mount(spec, "release") for spec in args.release_mount),
                *(parse_kv_mount(spec, "archive") for spec in args.archive_mount),
            ],
            "working_tree_mounts": [parse_kv_mount(spec, "working-tree") for spec in args.working_tree_mount],
        }
        base_dir = Path.cwd()

    limits_override = dict(raw.get("limits") or {})
    if args.max_archive_bytes is not None:
        limits_override["max_archive_bytes"] = args.max_archive_bytes
    if args.max_extracted_bytes is not None:
        limits_override["max_extracted_bytes"] = args.max_extracted_bytes
    if args.max_entries is not None:
        limits_override["max_entries"] = args.max_entries
    if limits_override:
        raw["limits"] = limits_override

    manifest = parse_manifest(raw, base_dir=base_dir)
    token = args.token or os.environ.get("GITHUB_TOKEN", "")
    inventory = restore(
        manifest,
        destination=Path(args.destination) if args.destination else None,
        inventory_out=Path(args.inventory_out) if args.inventory_out else None,
        cache_dir=Path(args.cache_dir) if args.cache_dir else None,
        token=token,
        api_base=args.api_base,
        download_base=args.download_base,
    )
    print(json.dumps(inventory, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, OSError, zipfile.BadZipFile, json.JSONDecodeError) as error:
        print(f"restore-release-docs failed: {error}", file=sys.stderr)
        raise SystemExit(1)
