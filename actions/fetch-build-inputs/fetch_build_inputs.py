#!/usr/bin/env python3
"""Verify publisher-locked native build-input archives and stage them cleanly.

Runtime dependencies:
- Python 3.10+ standard library only (portable across Linux, macOS, and Windows).

Scope and security boundaries:
- Consumes publisher-generated build-input locks (schema_version 1 and 2, plus
  forward-compatible schema_version 3 carrying inert sbom_sidecars metadata)
  while refusing unsupported or historical lock formats.
- Never compiles native code, composes components, chooses final product
  installation layout, executes candidate code, or calls remote attestation
  services.
- Downloads locked .tar archives over HTTPS only (rejecting HTTP redirects)
  with no credentials, bounded size, and bounded time.
- Verifies exact byte length and SHA-256 on both cold downloads and warm cache
  reuses (rehashing cached bytes on every use and failing closed on corrupt,
  truncated, oversized, or non-regular cache entries).
- Supports candidate-file mode (--candidate-archive TARGET=PATH) so unpublished
  local .tar archives go through the exact same archive validation and atomic
  staging pipeline without downloading or rebuilding.
- Rejects path escapes, Windows reserved/trailing-dot names, duplicate entries,
  case-insensitive aliases, symlinks/hardlinks/devices/special files,
  file/directory collisions, extraction-limit violations, and non-empty or
  symlink destinations before publishing the staged directory atomically.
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
import tarfile
import tempfile
import time
from typing import Any, Callable
import urllib.error
import urllib.request

USER_AGENT = "roc-automation-fetch-build-inputs"
DEFAULT_DOWNLOAD_BASE = "https://github.com"

MAX_LOCK_BYTES = 16 * 1024 * 1024
DEFAULT_MAX_ARCHIVE_BYTES = 2 * 1024**3
DEFAULT_MAX_EXTRACTED_BYTES = 4 * 1024**3
DEFAULT_MAX_ENTRIES = 20_000
MAX_CONFIGURABLE_BYTES = 8 * 1024**3
MAX_CONFIGURABLE_ENTRIES = 500_000
ATTEMPTS = 3

IDENTIFIER_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
REPOSITORY_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
WORKFLOW_NAME_RE = re.compile(r"[A-Za-z0-9_-]+\.ya?ml")
HEX256_RE = re.compile(r"[0-9a-f]{64}")
HEX160_RE = re.compile(r"[0-9a-f]{40}")
SAFE_COMPONENT_RE = re.compile(r"[A-Za-z0-9._+@~()-]{1,255}")
RESERVED_WINDOWS = {
    "CON",
    "PRN",
    "AUX",
    "NUL",
    *(f"COM{i}" for i in range(1, 10)),
    *(f"LPT{i}" for i in range(1, 10)),
}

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


def validate_identifier(value: Any, label: str) -> str:
    if not isinstance(value, str) or not IDENTIFIER_RE.fullmatch(value) or ".." in value:
        raise ValueError(f"invalid {label}: {value!r}")
    return value


def validate_target_name(value: Any) -> str:
    name = validate_identifier(value, "target")
    if name.endswith(".") or name.split(".", 1)[0].upper() in RESERVED_WINDOWS:
        raise ValueError(f"invalid or Windows-reserved target name: {value!r}")
    return name


def validate_repository(value: Any) -> str:
    if not isinstance(value, str) or not REPOSITORY_RE.fullmatch(value):
        raise ValueError(f"invalid repository: {value!r}")
    owner, repo = value.split("/", 1)
    if owner in (".", "..") or repo in (".", ".."):
        raise ValueError(f"invalid repository: {value!r}")
    return value


def validate_https_base(value: str, label: str) -> str:
    cleaned = value.rstrip("/")
    if not cleaned.startswith("https://") or any(ord(c) < 32 or ord(c) == 127 or c.isspace() for c in cleaned):
        raise ValueError(f"{label} must be an HTTPS base URL")
    return cleaned


def validate_component_builds(builds: Any, *, max_archive_bytes: int) -> None:
    """Validate inert schema-2/3 component_builds structure without executing anything."""
    if not isinstance(builds, dict) or not 0 < len(builds) <= 1024:
        raise ValueError("invalid component_builds in lock")
    for name, record in builds.items():
        validate_identifier(name, "component")
        if (
            not isinstance(record, dict)
            or set(record) != {"schema_version", "provider", "build_identity", "snapshot_digest", "snapshot", "artifact"}
            or type(record.get("schema_version")) is not int
            or record["schema_version"] != 1
            or not isinstance(record.get("provider"), str)
            or not IDENTIFIER_RE.fullmatch(record["provider"])
            or not isinstance(record.get("build_identity"), str)
            or not 0 < len(record["build_identity"]) <= 4096
            or any(ord(c) < 32 or ord(c) == 127 for c in record["build_identity"])
            or not isinstance(record.get("snapshot_digest"), str)
            or not re.fullmatch(r"sha256:[0-9a-f]{64}", record["snapshot_digest"])
            or not isinstance(record.get("snapshot"), dict)
            or not record["snapshot"]
        ):
            raise ValueError("invalid component_builds entry in lock")
        artifact = record["artifact"]
        if (
            not isinstance(artifact, dict)
            or set(artifact) != {"name", "sha256", "size"}
            or not isinstance(artifact.get("name"), str)
            or not IDENTIFIER_RE.fullmatch(artifact["name"])
            or not artifact["name"].endswith(".tar")
            or not isinstance(artifact.get("sha256"), str)
            or not HEX256_RE.fullmatch(artifact["sha256"])
            or not positive_int(artifact.get("size"), maximum=max_archive_bytes)
        ):
            raise ValueError("invalid component_builds artifact in lock")


def validate_sbom_sidecars(sidecars: Any) -> None:
    """Validate inert schema-3 sbom_sidecars metadata without interpreting or executing it."""
    if not isinstance(sidecars, (dict, list)) or not sidecars:
        raise ValueError("invalid sbom_sidecars metadata in lock")


def validate_lock(
    raw: Any,
    *,
    expected_fingerprint: str = "",
    expected_repository: str = "",
    expected_kind: str = "",
    max_archive_bytes: int = DEFAULT_MAX_ARCHIVE_BYTES,
) -> dict[str, Any]:
    """Validate a publisher-generated build-input lock (schemas 1, 2, or 3)."""
    if not isinstance(raw, dict):
        raise ValueError("build-input lock must be a JSON object")

    version = raw.get("schema_version")
    if type(version) is not int or version not in (1, 2, 3):
        raise ValueError(f"unsupported build-input lock schema_version: {version!r}")

    base_fields = {"schema_version", "kind", "repository", "release", "manifest", "source", "targets"}
    keys = set(raw)
    if version == 1:
        if keys != base_fields:
            raise ValueError(f"invalid schema 1 build-input lock fields: {sorted(keys ^ base_fields)}")
    elif version == 2:
        expected_fields = base_fields | {"component_builds"}
        if keys != expected_fields:
            raise ValueError(f"invalid schema 2 build-input lock fields: {sorted(keys ^ expected_fields)}")
        validate_component_builds(raw["component_builds"], max_archive_bytes=max_archive_bytes)
    else:
        allowed_v3 = base_fields | {"component_builds", "sbom_sidecars"}
        if not base_fields.issubset(keys) or not keys.issubset(allowed_v3):
            raise ValueError(f"invalid schema 3 build-input lock fields: {sorted(keys)}")
        if "component_builds" in raw:
            validate_component_builds(raw["component_builds"], max_archive_bytes=max_archive_bytes)
        if "sbom_sidecars" in raw:
            validate_sbom_sidecars(raw["sbom_sidecars"])

    kind = validate_identifier(raw.get("kind"), "lock kind")
    repo = validate_repository(raw.get("repository"))
    release = validate_identifier(raw.get("release"), "lock release")

    manifest = raw.get("manifest")
    if (
        not isinstance(manifest, dict)
        or set(manifest) != {"asset", "sha256"}
        or manifest.get("asset") != "build-input-release.json"
        or not isinstance(manifest.get("sha256"), str)
        or not HEX256_RE.fullmatch(manifest["sha256"])
    ):
        raise ValueError("invalid manifest identity in lock")

    source = raw.get("source")
    if not isinstance(source, dict) or set(source) != {"repository", "sha", "ref", "workflow", "input_fingerprint"}:
        raise ValueError("invalid source identity in lock")
    source_repo = validate_repository(source.get("repository"))
    if source_repo != repo:
        raise ValueError(f"lock source repository {source_repo!r} differs from lock repository {repo!r}")
    if not isinstance(source.get("sha"), str) or not HEX160_RE.fullmatch(source["sha"]):
        raise ValueError("invalid source commit SHA in lock")
    ref = source.get("ref")
    if (
        not isinstance(ref, str)
        or not ref.startswith("refs/")
        or len(ref) <= 5
        or ".." in ref
        or any(ord(c) < 32 or ord(c) == 127 or c.isspace() for c in ref)
    ):
        raise ValueError(f"invalid source ref in lock: {ref!r}")
    workflow = source.get("workflow")
    wf_prefix = f"{repo}/.github/workflows/"
    if (
        not isinstance(workflow, str)
        or not workflow.startswith(wf_prefix)
        or not WORKFLOW_NAME_RE.fullmatch(workflow[len(wf_prefix) :])
    ):
        raise ValueError(f"invalid source workflow in lock: {workflow!r}")
    fingerprint = source.get("input_fingerprint")
    if not isinstance(fingerprint, str) or not HEX256_RE.fullmatch(fingerprint):
        raise ValueError("invalid source input_fingerprint in lock")

    if expected_repository:
        exp_repo = validate_repository(expected_repository)
        if repo != exp_repo:
            raise ValueError(f"lock repository {repo!r} differs from expected repository {exp_repo!r}")
    if expected_kind:
        exp_kind = validate_identifier(expected_kind, "expected kind")
        if kind != exp_kind:
            raise ValueError(f"lock kind {kind!r} differs from expected kind {exp_kind!r}")
    if expected_fingerprint:
        if not HEX256_RE.fullmatch(expected_fingerprint):
            raise ValueError(f"invalid expected_fingerprint: {expected_fingerprint!r}")
        if not hmac.compare_digest(fingerprint, expected_fingerprint):
            raise ValueError(
                f"stale build-input lock: input_fingerprint {fingerprint} differs from expected {expected_fingerprint}"
            )

    raw_targets = raw.get("targets")
    if not isinstance(raw_targets, dict) or not raw_targets:
        raise ValueError("lock declares no targets")

    targets: dict[str, dict[str, Any]] = {}
    seen_target_keys: set[str] = set()
    for target_name, record in raw_targets.items():
        validate_target_name(target_name)
        lower_target = target_name.lower()
        if lower_target in seen_target_keys:
            raise ValueError(f"case-colliding target name in lock: {target_name!r}")
        seen_target_keys.add(lower_target)
        if (
            not isinstance(record, dict)
            or set(record) != {"asset", "sha256", "size"}
            or not isinstance(record.get("asset"), str)
            or not IDENTIFIER_RE.fullmatch(record["asset"])
            or ".." in record["asset"]
            or not record["asset"].endswith(".tar")
            or not isinstance(record.get("sha256"), str)
            or not HEX256_RE.fullmatch(record["sha256"])
            or not positive_int(record.get("size"), maximum=max_archive_bytes)
        ):
            raise ValueError(f"invalid target asset record in lock for {target_name!r}")
        targets[target_name] = {
            "asset": record["asset"],
            "sha256": record["sha256"],
            "size": record["size"],
        }

    return {
        "schema_version": version,
        "kind": kind,
        "repository": repo,
        "release": release,
        "manifest": {"asset": manifest["asset"], "sha256": manifest["sha256"]},
        "source": {
            "repository": source_repo,
            "sha": source["sha"],
            "ref": ref,
            "workflow": workflow,
            "input_fingerprint": fingerprint,
        },
        "targets": targets,
    }


def read_lock_file(path: Path) -> Any:
    """Read a regular non-symlink lock JSON file within MAX_LOCK_BYTES."""
    if path.is_symlink():
        raise ValueError(f"refusing symlink lock file: {path}")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    try:
        fd = os.open(path, flags)
    except OSError as error:
        raise ValueError(f"cannot open lock file {path}: {error}") from error
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(stream.fileno())
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"lock path is not a regular file: {path}")
        if st.st_size > MAX_LOCK_BYTES:
            raise ValueError(f"lock file exceeds {MAX_LOCK_BYTES} bytes: {path}")
        content = stream.read(MAX_LOCK_BYTES + 1)
        if len(content) > MAX_LOCK_BYTES:
            raise ValueError(f"lock file exceeded {MAX_LOCK_BYTES} bytes while reading: {path}")
    return json.loads(content.decode("utf-8"))


def parse_target_selection(targets: list[str]) -> list[str]:
    if not targets:
        raise ValueError("at least one --target must be selected")
    selected: list[str] = []
    seen: set[str] = set()
    for raw in targets:
        name = validate_target_name(raw)
        key = name.lower()
        if key in seen:
            raise ValueError(f"duplicate selected target: {name!r}")
        seen.add(key)
        selected.append(name)
    return selected


def parse_candidate_specs(specs: list[str]) -> dict[str, Path]:
    candidates: dict[str, Path] = {}
    seen_lower: set[str] = set()
    for spec in specs:
        if "=" not in spec:
            raise ValueError(f"invalid --candidate-archive {spec!r}; expected TARGET=PATH")
        target_raw, path_raw = spec.split("=", 1)
        target = validate_target_name(target_raw.strip())
        if target.lower() in seen_lower:
            raise ValueError(f"duplicate candidate archive for target {target!r}")
        seen_lower.add(target.lower())
        path_str = path_raw.strip()
        if not path_str or any(ord(c) < 32 or ord(c) == 127 for c in path_str):
            raise ValueError(f"invalid candidate archive path for {target!r}: {path_raw!r}")
        candidates[target] = Path(path_str)
    return candidates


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
                    raise ValueError(f"{url} exceeded locked size limit ({max_bytes} bytes)")
                stream.write(chunk)

    retrying(fetch, f"could not download {url}")


def copy_regular_file_bounded(source: Path, destination: Path, max_bytes: int) -> tuple[int, str]:
    """Copy a regular non-symlink file with O_NOFOLLOW, returning (size, sha256)."""
    if source.is_symlink():
        raise ValueError(f"refusing symlink file: {source}")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    try:
        fd = os.open(source, flags)
    except OSError as error:
        raise ValueError(f"cannot open regular file {source}: {error}") from error
    digest = hashlib.sha256()
    total = 0
    with os.fdopen(fd, "rb") as incoming:
        meta = os.fstat(incoming.fileno())
        if not stat.S_ISREG(meta.st_mode):
            raise ValueError(f"path is not a regular file: {source}")
        if meta.st_size <= 0:
            raise ValueError(f"archive file is empty: {source}")
        if meta.st_size > max_bytes:
            raise ValueError(f"file exceeds byte limit ({max_bytes} bytes): {source}")
        with destination.open("wb") as outgoing:
            while chunk := incoming.read(1024 * 1024):
                total += len(chunk)
                if total > max_bytes:
                    raise ValueError(f"file grew beyond byte limit ({max_bytes} bytes): {source}")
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


def cache_entry_path(cache_dir: Path, sha256: str, asset_name: str) -> Path:
    return cache_dir / "v1" / "sha256" / sha256 / asset_name


def acquire_locked_archive(
    url: str,
    asset_name: str,
    expected_size: int,
    expected_sha256: str,
    scratch_dir: Path,
    *,
    cache_dir: Path | None,
    download: DownloadFn,
) -> tuple[Path, bool]:
    """Acquire and verify a locked archive (warm cache or cold download)."""
    local = scratch_dir / f"{expected_sha256}-{asset_name}"

    if cache_dir is not None:
        cached = cache_entry_path(cache_dir, expected_sha256, asset_name)
        if cached.is_symlink() or cached.exists():
            actual_size, actual_sha256 = copy_regular_file_bounded(cached, local, expected_size)
            if actual_size != expected_size or not hmac.compare_digest(actual_sha256, expected_sha256):
                local.unlink(missing_ok=True)
                raise ValueError(
                    f"cached archive {cached} failed integrity verification "
                    f"(expected {expected_size} bytes / {expected_sha256}, "
                    f"got {actual_size} bytes / {actual_sha256})"
                )
            return local, True

    download(url, local, expected_size)
    actual_size, actual_sha256 = sha256_and_size(local)
    if actual_size != expected_size or not hmac.compare_digest(actual_sha256, expected_sha256):
        local.unlink(missing_ok=True)
        raise ValueError(
            f"downloaded archive {url} failed integrity verification "
            f"(expected {expected_size} bytes / {expected_sha256}, "
            f"got {actual_size} bytes / {actual_sha256})"
        )

    if cache_dir is not None:
        cached = cache_entry_path(cache_dir, expected_sha256, asset_name)
        if cached.parent.is_symlink():
            raise ValueError(f"cache directory must not be a symlink: {cached.parent}")
        cached.parent.mkdir(parents=True, exist_ok=True)
        fd, temp_name = tempfile.mkstemp(prefix=".verified-", dir=cached.parent)
        temp_path = Path(temp_name)
        try:
            with os.fdopen(fd, "wb") as outgoing, local.open("rb") as incoming:
                shutil.copyfileobj(incoming, outgoing, 1024 * 1024)
            os.replace(temp_path, cached)
        finally:
            temp_path.unlink(missing_ok=True)

    return local, False


def normalize_tar_member_name(name: str, *, is_dir: bool) -> str | None:
    """Validate and canonicalize a tar member path.

    Returns None for a root '.' or './' directory entry; otherwise returns the
    canonical POSIX relative path without leading './' or trailing '/'.
    """
    if not isinstance(name, str) or not name or len(name) > 4096:
        raise ValueError(f"unsafe tar member path: {name!r}")
    if "\\" in name or "\x00" in name or name.startswith("/") or re.match(r"[A-Za-z]:", name):
        raise ValueError(f"unsafe tar member path: {name!r}")
    if name in (".", "./"):
        if not is_dir:
            raise ValueError(f"tar root entry {name!r} is not a directory")
        return None
    cleaned = name[2:] if name.startswith("./") else name
    if is_dir and cleaned.endswith("/"):
        cleaned = cleaned[:-1]
    elif not is_dir and cleaned.endswith("/"):
        raise ValueError(f"regular tar member ends with slash: {name!r}")
    if not cleaned:
        raise ValueError(f"unsafe tar member path: {name!r}")
    for part in cleaned.split("/"):
        if (
            not part
            or part in (".", "..")
            or not SAFE_COMPONENT_RE.fullmatch(part)
            or part.endswith(".")
            or part.endswith(" ")
            or part.split(".", 1)[0].upper() in RESERVED_WINDOWS
        ):
            raise ValueError(f"unsafe tar member path or reserved Windows filename: {name!r}")
    return cleaned


def validate_tar_members(
    archive: tarfile.TarFile,
    *,
    max_entries: int,
    max_extracted_bytes: int,
) -> list[tuple[tarfile.TarInfo, str, bool]]:
    """Validate every member of an uncompressed .tar archive before extraction."""
    members = archive.getmembers()
    if not members:
        raise ValueError("tar archive is empty")
    if len(members) > max_entries:
        raise ValueError(f"tar archive entry count {len(members)} exceeds limit {max_entries}")

    seen_root = False
    seen: set[str] = set()
    spellings: dict[str, str] = {}
    files: set[str] = set()
    directories: set[str] = set()
    expanded = 0
    planned: list[tuple[tarfile.TarInfo, str, bool]] = []

    for member in members:
        if member.issym() or member.islnk() or member.linkname:
            raise ValueError(f"tar symlink or hardlink is forbidden: {member.name!r}")
        if member.type not in (tarfile.REGTYPE, tarfile.AREGTYPE, tarfile.DIRTYPE):
            raise ValueError(f"tar special file is forbidden: {member.name!r}")
        is_dir = member.isdir()
        if is_dir and member.size != 0:
            raise ValueError(f"tar directory has non-zero size: {member.name!r}")
        if member.size < 0:
            raise ValueError(f"tar member has negative size: {member.name!r}")

        canonical = normalize_tar_member_name(member.name, is_dir=is_dir)
        if canonical is None:
            if seen_root:
                raise ValueError("duplicate root directory entry in tar archive")
            seen_root = True
            continue

        key = canonical.lower()
        if key in seen:
            raise ValueError(f"duplicate or case-colliding tar member: {member.name!r}")
        seen.add(key)

        parts = canonical.split("/")
        for length in range(1, len(parts) + 1):
            sub = "/".join(parts[:length])
            prev = spellings.setdefault(sub.lower(), sub)
            if prev != sub:
                raise ValueError(f"case-colliding tar path: {prev!r} vs {sub!r}")

        (directories if is_dir else files).add(key)
        for length in range(1, len(parts)):
            directories.add("/".join(parts[:length]).lower())

        expanded += member.size
        if expanded > max_extracted_bytes:
            raise ValueError(f"tar extraction size {expanded} exceeds limit {max_extracted_bytes}")
        planned.append((member, canonical, is_dir))

    if not files:
        raise ValueError("tar archive contains no regular files")
    if files & directories:
        raise ValueError("tar archive has file/directory path collisions")
    return planned


def extract_tar_into_directory(
    archive_path: Path,
    destination: Path,
    *,
    max_entries: int,
    max_extracted_bytes: int,
) -> tuple[int, int, int]:
    """Validate and extract a regular-file uncompressed .tar archive into destination.

    Returns (file_count, entry_count, extracted_bytes).
    """
    with tarfile.open(archive_path, "r:") as archive:
        planned = validate_tar_members(
            archive,
            max_entries=max_entries,
            max_extracted_bytes=max_extracted_bytes,
        )
        destination.mkdir(parents=True, exist_ok=True)
        file_count = 0
        extracted_bytes = 0
        for member, canonical, is_dir in planned:
            target = destination.joinpath(*canonical.split("/"))
            if is_dir:
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            incoming = archive.extractfile(member)
            if incoming is None:
                raise ValueError(f"could not read regular tar member: {member.name!r}")
            with incoming, target.open("xb") as outgoing:
                remaining = member.size
                while remaining > 0:
                    chunk = incoming.read(min(65536, remaining))
                    if not chunk:
                        raise ValueError(f"truncated tar member: {member.name!r}")
                    outgoing.write(chunk)
                    remaining -= len(chunk)
                if incoming.read(1):
                    raise ValueError(f"tar member exceeded declared size: {member.name!r}")
            os.chmod(target, 0o755 if (member.mode & 0o111) else 0o644)
            file_count += 1
            extracted_bytes += member.size
    return file_count, len(planned), extracted_bytes


def validate_destination_before_staging(destination: Path) -> bool:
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
    os.chmod(staging, 0o755)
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


def stage_build_inputs(
    *,
    targets: list[str],
    destination: Path,
    lock: dict[str, Any] | None = None,
    candidate_archives: dict[str, Path] | None = None,
    cache_dir: Path | None = None,
    receipt_out: Path | None = None,
    flat: bool = False,
    download_base: str = DEFAULT_DOWNLOAD_BASE,
    max_archive_bytes: int = DEFAULT_MAX_ARCHIVE_BYTES,
    max_extracted_bytes: int = DEFAULT_MAX_EXTRACTED_BYTES,
    max_entries: int = DEFAULT_MAX_ENTRIES,
    download: DownloadFn | None = None,
) -> dict[str, Any]:
    """Verify and atomically stage selected locked or candidate build-input archives."""
    download_fn = download or download_archive
    download_base = validate_https_base(download_base, "download_base")
    selected = parse_target_selection(targets)
    candidates = dict(candidate_archives or {})

    if flat and len(selected) != 1:
        raise ValueError("--flat can only be used when selecting a single target")

    for cand_target in candidates:
        if cand_target not in selected:
            raise ValueError(f"candidate archive supplied for unselected target: {cand_target!r}")

    if lock is None:
        missing_cands = [t for t in selected if t not in candidates]
        if missing_cands:
            raise ValueError(
                f"no lock provided and missing --candidate-archive for target(s): {', '.join(missing_cands)}"
            )
    else:
        for t in selected:
            if t not in candidates and t not in lock["targets"]:
                raise ValueError(f"target {t!r} is not declared in build-input lock")

    existed_empty = validate_destination_before_staging(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)

    staging = Path(tempfile.mkdtemp(prefix=".fetch-build-inputs-stage-", dir=destination.parent))
    os.chmod(staging, 0o700)

    target_receipts: dict[str, dict[str, Any]] = {}
    remaining_entries = max_entries
    remaining_bytes = max_extracted_bytes

    try:
        with tempfile.TemporaryDirectory(prefix="fetch-build-inputs-work-") as work_str:
            work_dir = Path(work_str)
            for target in selected:
                stage_subdir = staging if flat else staging / target
                final_subdir = destination if flat else destination / target

                if target in candidates:
                    src_path = candidates[target]
                    local = work_dir / f"candidate-{target}.tar"
                    actual_size, actual_sha256 = copy_regular_file_bounded(src_path, local, max_archive_bytes)
                    file_count, entry_count, extracted_bytes = extract_tar_into_directory(
                        local,
                        stage_subdir,
                        max_entries=remaining_entries,
                        max_extracted_bytes=remaining_bytes,
                    )
                    remaining_entries -= entry_count
                    remaining_bytes -= extracted_bytes
                    target_receipts[target] = {
                        "mode": "candidate",
                        "asset": src_path.name,
                        "source_path": str(src_path),
                        "sha256": actual_sha256,
                        "size": actual_size,
                        "cache_hit": False,
                        "staged_dir": str(final_subdir),
                        "file_count": file_count,
                        "extracted_bytes": extracted_bytes,
                    }
                else:
                    assert lock is not None
                    record = lock["targets"][target]
                    url = f"{download_base}/{lock['repository']}/releases/download/{lock['release']}/{record['asset']}"
                    local, cache_hit = acquire_locked_archive(
                        url,
                        record["asset"],
                        record["size"],
                        record["sha256"],
                        work_dir,
                        cache_dir=cache_dir,
                        download=download_fn,
                    )
                    file_count, entry_count, extracted_bytes = extract_tar_into_directory(
                        local,
                        stage_subdir,
                        max_entries=remaining_entries,
                        max_extracted_bytes=remaining_bytes,
                    )
                    remaining_entries -= entry_count
                    remaining_bytes -= extracted_bytes
                    target_receipts[target] = {
                        "mode": "locked",
                        "asset": record["asset"],
                        "url": url,
                        "sha256": record["sha256"],
                        "size": record["size"],
                        "cache_hit": cache_hit,
                        "staged_dir": str(final_subdir),
                        "file_count": file_count,
                        "extracted_bytes": extracted_bytes,
                    }

        publish_staging(staging, destination, existed_empty)
    except BaseException:
        shutil.rmtree(staging, ignore_errors=True)
        raise

    modes = {item["mode"] for item in target_receipts.values()}
    overall_mode = next(iter(modes)) if len(modes) == 1 else "mixed"
    receipt: dict[str, Any] = {
        "schema_version": 1,
        "destination": str(destination),
        "mode": overall_mode,
        "targets": target_receipts,
    }
    if lock is not None:
        receipt["lock"] = {
            "schema_version": lock["schema_version"],
            "kind": lock["kind"],
            "repository": lock["repository"],
            "release": lock["release"],
            "manifest": lock["manifest"],
            "source": lock["source"],
        }

    if receipt_out is not None:
        atomic_write_json(receipt_out, receipt)
    return receipt


def default_cache_dir(env: dict[str, str]) -> Path:
    windows = env.get("RUNNER_OS") == "Windows"
    home = env.get("XDG_CACHE_HOME") or (windows and env.get("LOCALAPPDATA")) or str(Path(env.get("HOME", "")) / ".cache")
    if not home or not Path(home).is_absolute() or any(ord(c) < 32 or ord(c) == 127 for c in home):
        raise ValueError("cannot determine an absolute cache directory")
    return Path(home) / "roc-automation" / "build-inputs"


def parse_delimited_list(value: str) -> list[str]:
    items: list[str] = []
    for line in value.replace(",", "\n").splitlines():
        token = line.strip()
        if token:
            items.append(token)
    return items


def parse_boolean(value: str, label: str) -> bool:
    if value not in ("true", "false"):
        raise ValueError(f"{label} must be 'true' or 'false'")
    return value == "true"


def write_github_outputs(path: str, values: dict[str, str]) -> None:
    for key, val in values.items():
        if "\n" in val or "\r" in val:
            raise ValueError(f"multiline GitHub output for {key}")
    with open(path, "a", encoding="utf-8") as stream:
        for key, val in values.items():
            stream.write(f"{key}={val}\n")


def compute_actions_cache_key(lock: dict[str, Any], selected: list[str]) -> str:
    digest = hashlib.sha256()
    for target in sorted(selected):
        rec = lock["targets"][target]
        digest.update(f"{target}:{rec['asset']}:{rec['size']}:{rec['sha256']}\n".encode("utf-8"))
    return f"roc-build-inputs-v1-{lock['kind']}-{digest.hexdigest()}"


def run_action(env: dict[str, str], *, prepare: bool = False) -> dict[str, Any]:
    lock_input = env.get("INPUT_LOCK", "").strip()
    targets_raw = env.get("INPUT_TARGETS", "").strip()
    dest_raw = env.get("INPUT_DESTINATION", "").strip()
    expected_fp = env.get("INPUT_EXPECTED_FINGERPRINT", "").strip()
    expected_repo = env.get("INPUT_EXPECTED_REPOSITORY", "").strip()
    expected_kind = env.get("INPUT_EXPECTED_KIND", "").strip()
    cache_dir_raw = env.get("INPUT_CACHE_DIR", "").strip()
    candidates_raw = env.get("INPUT_CANDIDATE_ARCHIVES", "").strip()
    receipt_raw = env.get("INPUT_RECEIPT_OUT", "").strip()
    flat = parse_boolean(env.get("INPUT_FLAT", "false").strip() or "false", "flat")
    use_cache = parse_boolean(env.get("INPUT_CACHE", "false").strip() or "false", "cache")

    if not dest_raw:
        raise ValueError("destination input is required")
    selected = parse_target_selection(parse_delimited_list(targets_raw))
    candidates = parse_candidate_specs(
        [line.strip() for line in candidates_raw.splitlines() if line.strip()]
    )

    lock = None
    if lock_input:
        lock = validate_lock(
            read_lock_file(Path(lock_input)),
            expected_fingerprint=expected_fp,
            expected_repository=expected_repo,
            expected_kind=expected_kind,
        )
    elif expected_fp or expected_repo or expected_kind:
        raise ValueError("expected-fingerprint/repository/kind require a lock file")

    effective_cache_dir: Path | None = None
    if cache_dir_raw:
        effective_cache_dir = Path(cache_dir_raw)
    elif use_cache:
        effective_cache_dir = default_cache_dir(env)

    use_actions_cache = bool(use_cache and lock is not None and not candidates)

    if prepare:
        if use_actions_cache:
            assert lock is not None
            for t in selected:
                if t not in lock["targets"]:
                    raise ValueError(f"target {t!r} is not declared in build-input lock")
            cache_key = compute_actions_cache_key(lock, selected)
            scoped = effective_cache_dir if cache_dir_raw else default_cache_dir(env) / "v1" / "keys" / cache_key
            cache_path = str(scoped)
        else:
            cache_key = ""
            cache_path = str(effective_cache_dir or "")
        outputs = {
            "use-actions-cache": str(use_actions_cache).lower(),
            "cache-key": cache_key,
            "cache-dir": cache_path,
        }
        if env.get("GITHUB_OUTPUT"):
            write_github_outputs(env["GITHUB_OUTPUT"], outputs)
        return outputs

    receipt_out = Path(receipt_raw) if receipt_raw else (
        Path(env["RUNNER_TEMP"]) / "fetch-build-inputs-receipt.json" if env.get("RUNNER_TEMP") else None
    )
    receipt = stage_build_inputs(
        targets=selected,
        destination=Path(dest_raw),
        lock=lock,
        candidate_archives=candidates,
        cache_dir=effective_cache_dir,
        receipt_out=receipt_out,
        flat=flat,
    )
    all_cached = bool(receipt["targets"]) and all(item["cache_hit"] for item in receipt["targets"].values())
    if env.get("GITHUB_OUTPUT"):
        write_github_outputs(
            env["GITHUB_OUTPUT"],
            {
                "destination": receipt["destination"],
                "receipt": str(receipt_out or ""),
                "cache-hit": str(all_cached).lower(),
                "release": lock["release"] if lock is not None else "",
                "input-fingerprint": lock["source"]["input_fingerprint"] if lock is not None else "",
            },
        )
    return receipt


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify publisher-locked build-input .tar archives and stage them into a fresh destination."
    )
    parser.add_argument("--action", action="store_true", help="Read inputs from GitHub Action INPUT_* variables.")
    parser.add_argument("--action-prepare", action="store_true", help="Prepare cache metadata for GitHub Action mode.")
    parser.add_argument("--lock", help="Path to publisher-generated build-input lock JSON (schema 1, 2, or 3).")
    parser.add_argument("--target", action="append", default=[], help="Target name to select (repeatable).")
    parser.add_argument("--destination", help="Fresh destination directory to stage verified archives under.")
    parser.add_argument("--cache-dir", help="Optional content-addressed verified archive cache directory.")
    parser.add_argument("--expected-fingerprint", default="", help="Expected source.input_fingerprint SHA-256.")
    parser.add_argument("--expected-repository", default="", help="Expected owner/repo repository identity.")
    parser.add_argument("--expected-kind", default="", help="Expected lock kind identifier.")
    parser.add_argument(
        "--candidate-archive",
        action="append",
        default=[],
        help="Repeatable TARGET=PATH override for exercising unpublished local .tar archives without downloading.",
    )
    parser.add_argument("--receipt-out", help="Write inert JSON receipt to this path.")
    parser.add_argument("--flat", action="store_true", help="Stage a single selected target directly into destination.")
    parser.add_argument("--download-base", default=DEFAULT_DOWNLOAD_BASE, help="HTTPS download base URL.")
    parser.add_argument("--max-archive-bytes", type=int, default=DEFAULT_MAX_ARCHIVE_BYTES, help="Maximum bytes per archive.")
    parser.add_argument("--max-extracted-bytes", type=int, default=DEFAULT_MAX_EXTRACTED_BYTES, help="Maximum total extracted bytes.")
    parser.add_argument("--max-entries", type=int, default=DEFAULT_MAX_ENTRIES, help="Maximum total tar entries.")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.action_prepare:
        result = run_action(dict(os.environ), prepare=True)
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    if args.action:
        result = run_action(dict(os.environ), prepare=False)
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0

    if not args.destination:
        raise ValueError("--destination is required")
    if not positive_int(args.max_archive_bytes, maximum=MAX_CONFIGURABLE_BYTES):
        raise ValueError("invalid --max-archive-bytes")
    if not positive_int(args.max_extracted_bytes, maximum=MAX_CONFIGURABLE_BYTES):
        raise ValueError("invalid --max-extracted-bytes")
    if not positive_int(args.max_entries, maximum=MAX_CONFIGURABLE_ENTRIES):
        raise ValueError("invalid --max-entries")

    lock = None
    if args.lock:
        lock = validate_lock(
            read_lock_file(Path(args.lock)),
            expected_fingerprint=args.expected_fingerprint,
            expected_repository=args.expected_repository,
            expected_kind=args.expected_kind,
            max_archive_bytes=args.max_archive_bytes,
        )
    elif args.expected_fingerprint or args.expected_repository or args.expected_kind:
        raise ValueError("--expected-fingerprint/--expected-repository/--expected-kind require --lock")

    candidates = parse_candidate_specs(args.candidate_archive)
    receipt = stage_build_inputs(
        targets=args.target,
        destination=Path(args.destination),
        lock=lock,
        candidate_archives=candidates,
        cache_dir=Path(args.cache_dir) if args.cache_dir else None,
        receipt_out=Path(args.receipt_out) if args.receipt_out else None,
        flat=args.flat,
        download_base=args.download_base,
        max_archive_bytes=args.max_archive_bytes,
        max_extracted_bytes=args.max_extracted_bytes,
        max_entries=args.max_entries,
    )
    print(json.dumps(receipt, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, OSError, tarfile.TarError, json.JSONDecodeError) as error:
        print(f"fetch-build-inputs failed: {error}", file=sys.stderr)
        raise SystemExit(1)
