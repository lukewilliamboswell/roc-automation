#!/usr/bin/env python3
"""Publish an attested PR build and commit its content lock without executing it."""

from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import sys
import tempfile
import time
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "fetch-dependency-sboms"))
from fetch_dependency_sboms import document_identity  # noqa: E402

IDENTIFIER = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
HEX256 = re.compile(r"[0-9a-f]{64}")
HEX160 = re.compile(r"[0-9a-f]{40}")
MAX_CANDIDATE_BYTES = 2 * 1024 ** 3
MAX_FILES = 128
MAX_MANIFEST_JSON_BYTES = 16 * 1024 ** 2
MAX_SBOM_MANIFEST_BYTES = 1024 ** 2
MAX_SIDECAR_JSON_BYTES = 16 * 1024 ** 2
MAX_JSON_DEPTH = 64
SIDECAR_FORMATS = {
    "spdx-3.0.1": (".spdx.json", "SPDX-3.0.1", MAX_SIDECAR_JSON_BYTES),
    "spdx-2.3": (".spdx-2.3.json", "SPDX-2.3", MAX_SIDECAR_JSON_BYTES),
    "cyclonedx-1.7": (".cdx.json", "CycloneDX-1.7", MAX_SIDECAR_JSON_BYTES),
    "sbom-manifest": (".sbom-manifest.json", "manifest", MAX_SBOM_MANIFEST_BYTES),
}


def run(args, *, data=None, stdout=None):
    return subprocess.run(args, input=data, text=stdout is None, stdout=stdout,
                          capture_output=stdout is None, check=True).stdout


def api(endpoint, data=None, method=None):
    args = ["gh", "api", endpoint, "-H", "X-GitHub-Api-Version: 2026-03-10"]
    if method:
        args += ["--method", method]
    if data is not None:
        args += ["--input", "-"]
    try:
        output = run(args, data=json.dumps(data) if data is not None else None)
    except subprocess.CalledProcessError as error:
        try:
            message = json.loads(error.stdout)["message"]
        except (ValueError, TypeError, KeyError):
            raise error
        raise ValueError(f"GitHub API rejected {endpoint}: {message}") from None
    return json.loads(output) if output else None


def output(name, value):
    value = str(value)
    if any(char in name + value for char in "\r\n"):
        raise ValueError("multiline workflow output")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as stream:
        stream.write(f"{name}={value}\n")


def repository():
    value = os.environ["GITHUB_REPOSITORY"]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", value):
        raise ValueError("invalid repository")
    return value


def require_default_dispatch():
    default = os.environ["DEFAULT_BRANCH"]
    if (os.environ.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
            or os.environ.get("GITHUB_REF") != f"refs/heads/{default}"):
        raise ValueError("build-input publication requires an explicit default-branch dispatch")
    current = api(f"repos/{repository()}/git/ref/heads/{default}")["object"]["sha"]
    if current != os.environ["GITHUB_SHA"]:
        raise ValueError("default branch moved; retry publication from its current commit")


def checked_name(value, description, pattern=IDENTIFIER):
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise ValueError(f"invalid {description}")
    return value


def checked_workflow(value):
    if not re.fullmatch(r"[A-Za-z0-9_-]+\.ya?ml", value):
        raise ValueError("invalid producer workflow")
    return value


def checked_lock_path(value):
    path = PurePosixPath(value)
    if (path.is_absolute() or ".." in path.parts or len(path.parts) > 4
            or not value.endswith(".lock.json") or str(path) != value):
        raise ValueError("invalid lock path")
    return value


def pr_source(number):
    if not re.fullmatch(r"[1-9][0-9]*", number):
        raise ValueError("invalid pull request number")
    item = api(f"repos/{repository()}/pulls/{number}")
    if (item["state"] != "open" or item["head"]["repo"]["full_name"] != repository()
            or item["base"]["ref"] != os.environ["DEFAULT_BRANCH"]
            or not HEX160.fullmatch(item["head"]["sha"])):
        raise ValueError("publisher requires an open same-repository pull request to the default branch")
    return item["head"]["ref"], item["head"]["sha"]


def checked_run(run_id, workflow, branch, sha):
    checked_name(str(run_id), "producer run ID", re.compile(r"[1-9][0-9]*"))
    item = api(f"repos/{repository()}/actions/runs/{run_id}")
    if (item["event"] != "workflow_dispatch" or item["head_sha"] != sha
            or item["head_branch"] != branch or item["path"] != f".github/workflows/{workflow}"
            or item["head_repository"]["full_name"] != repository()):
        raise ValueError("candidate run does not belong to the selected producer and PR head")
    return item


def completed_run(run_id, workflow, branch, sha):
    item = checked_run(run_id, workflow, branch, sha)
    if item["status"] != "completed" or item["conclusion"] != "success":
        raise ValueError("selected producer run must be completed successfully")
    return run_id, item["html_url"]


def dispatch_and_wait(workflow, branch, sha):
    dispatched = api(f"repos/{repository()}/actions/workflows/{workflow}/dispatches", {
        "ref": branch, "inputs": {"release_candidate": True, "expected_sha": sha},
    })
    run_id = dispatched["workflow_run_id"]
    deadline = time.monotonic() + 175 * 60
    while True:
        item = checked_run(run_id, workflow, branch, sha)
        if item["status"] == "completed":
            if item["conclusion"] != "success":
                raise ValueError("candidate producer did not succeed")
            return run_id, item["html_url"]
        if time.monotonic() >= deadline:
            raise TimeoutError("timed out waiting for the build-input producer")
        time.sleep(30)


def download_candidate(run_id, artifact_name, destination):
    listing = api(f"repos/{repository()}/actions/runs/{run_id}/artifacts?per_page=100")
    matches = [item for item in listing["artifacts"] if item["name"] == artifact_name and not item["expired"]]
    if len(matches) != 1:
        raise ValueError("candidate run must expose exactly one unexpired publication artifact")
    archive = destination / "candidate.zip"
    with archive.open("wb") as stream:
        run(["gh", "api", f"repos/{repository()}/actions/artifacts/{matches[0]['id']}/zip"], stdout=stream)
    if archive.stat().st_size > MAX_CANDIDATE_BYTES:
        raise ValueError("candidate artifact is oversized")
    extracted = destination / "candidate"
    extracted.mkdir()
    with zipfile.ZipFile(archive) as packed:
        records = packed.infolist()
        if not records or len(records) > MAX_FILES:
            raise ValueError("candidate artifact has an invalid file count")
        total = 0
        for record in records:
            path = PurePosixPath(record.filename)
            mode = record.external_attr >> 16
            if (record.is_dir() or path.is_absolute() or len(path.parts) != 1 or ".." in path.parts
                    or str(path) != record.filename or (mode and mode & 0o170000 not in (0, 0o100000))):
                raise ValueError("candidate artifact contains an unsafe entry")
            total += record.file_size
            if total > MAX_CANDIDATE_BYTES:
                raise ValueError("candidate artifact expands beyond its limit")
            target = extracted / record.filename
            with packed.open(record) as source, target.open("xb") as output_stream:
                while chunk := source.read(1024 ** 2):
                    output_stream.write(chunk)
    return extracted


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def parse_json_object(content, what, limit):
    def no_duplicates(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"{what} repeats JSON key {key!r}")
            result[key] = value
        return result

    def reject_constant(value):
        raise ValueError(f"{what} contains invalid JSON constant {value}")

    if len(content) > limit:
        raise ValueError(f"{what} exceeds its size bound")
    try:
        parsed = json.loads(content.decode("utf-8"), object_pairs_hook=no_duplicates, parse_constant=reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as error:
        raise ValueError(f"{what} is not valid UTF-8 JSON") from error
    if not isinstance(parsed, dict):
        raise ValueError(f"{what} must be a JSON object")
    pending = [(parsed, 0)]
    while pending:
        node, depth = pending.pop()
        if depth > MAX_JSON_DEPTH:
            raise ValueError(f"{what} exceeds JSON depth {MAX_JSON_DEPTH}")
        if isinstance(node, dict):
            pending.extend((item, depth + 1) for item in node.values())
        elif isinstance(node, list):
            pending.extend((item, depth + 1) for item in node)
    return parsed


def read_regular_file(path, what, *, max_bytes, return_bytes=False, seen_inodes=None):
    if path.is_symlink():
        raise ValueError(f"{what} must not be a symlink")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(path, flags)
    except OSError as error:
        raise ValueError(f"{what} is missing or unreadable") from error
    with os.fdopen(descriptor, "rb") as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1:
            raise ValueError(f"{what} must be a regular unaliased file")
        if before.st_size > max_bytes:
            raise ValueError(f"{what} exceeds its size bound")
        if seen_inodes is not None:
            identity = (before.st_dev, before.st_ino)
            if identity in seen_inodes:
                raise ValueError(f"{what} is aliased to another file")
            seen_inodes.add(identity)
        digest = hashlib.sha256()
        pieces = []
        size = 0
        while chunk := stream.read(1024 * 1024):
            size += len(chunk)
            if size > max_bytes:
                raise ValueError(f"{what} exceeds its size bound")
            digest.update(chunk)
            if return_bytes:
                pieces.append(chunk)
        after = os.fstat(stream.fileno())
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns) or size != before.st_size:
            raise ValueError(f"{what} changed while verifying")
    return size, digest.hexdigest(), (b"".join(pieces) if return_bytes else None)


def declared_sidecar_names(manifest):
    if manifest.get("schema_version") != 3:
        return []
    return [entry["asset"] for entries in manifest["sbom_sidecars"].values() for entry in entries]


def validate_sbom_document(document, *, fmt, canonical_fmt, target, target_asset, target_sha256):
    if fmt == "spdx-3.0.1":
        graph = document.get("@graph")
        if not isinstance(graph, list):
            raise ValueError("SPDX-3.0.1 sidecar must contain @graph")
        own = [
            entry for entry in graph
            if isinstance(entry, dict)
            and entry.get("type") == "software_Package"
            and isinstance(entry.get("spdxId"), str)
            and entry["spdxId"].endswith("#Subject")
        ]
        if len(own) != 1 or not isinstance(own[0].get("comment"), str):
            raise ValueError("SPDX-3.0.1 sidecar needs exactly one subject package with JSON target metadata")
        parse_json_object(own[0]["comment"].encode("utf-8"), "SPDX subject metadata", MAX_SBOM_MANIFEST_BYTES)
        identifiers = [entry["spdxId"] for entry in graph if isinstance(entry, dict) and "spdxId" in entry]
        if not all(isinstance(identifier, str) for identifier in identifiers) or len(identifiers) != len(set(identifiers)):
            raise ValueError("SPDX-3.0.1 sidecar repeats element identifiers")
    elif fmt == "spdx-2.3":
        packages = document.get("packages")
        if not isinstance(packages, list):
            raise ValueError("SPDX-2.3 sidecar must contain packages")
        own = [entry for entry in packages if isinstance(entry, dict) and entry.get("SPDXID") == "SPDXRef-Subject"]
        if len(own) != 1 or not isinstance(own[0].get("comment"), str):
            raise ValueError("SPDX-2.3 sidecar needs exactly one subject package with JSON target metadata")
        parse_json_object(own[0]["comment"].encode("utf-8"), "SPDX subject metadata", MAX_SBOM_MANIFEST_BYTES)
    else:
        metadata = document.get("metadata")
        if not isinstance(metadata, dict) or not isinstance(metadata.get("component"), dict):
            raise ValueError("CycloneDX sidecar needs a subject component")
        properties = metadata["component"].get("properties", [])
        target_props = [entry for entry in properties if isinstance(entry, dict) and entry.get("name") == "blueprint:target"]
        if not isinstance(properties, list) or len(target_props) != 1:
            raise ValueError("CycloneDX sidecar needs exactly one subject target property")
    identity = document_identity(document)
    if identity["format"] != canonical_fmt:
        raise ValueError(f"SBOM sidecar format differs from declared {fmt}")
    if (identity["name"] != target_asset
            or identity["target"] != target
            or identity["sha256"] != target_sha256):
        raise ValueError("SBOM sidecar subject differs from final target archive")


def validate_sbom_manifest(document, *, target, target_record, doc_entries):
    subject = document.get("subject")
    if (not isinstance(subject, dict)
            or set(subject) not in ({"filename", "target", "sha256", "size"},
                                    {"filename", "version", "target", "sha256", "size"})
            or subject["filename"] != target_record["asset"]
            or subject["target"] != target
            or subject["sha256"] != target_record["sha256"]
            or type(subject["size"]) is not int
            or subject["size"] != target_record["size"]):
        raise ValueError("SBOM manifest subject differs from final target archive")
    listed = document.get("sidecars")
    if not isinstance(listed, list) or not listed:
        raise ValueError("SBOM manifest must list declared sidecars")
    seen = set()
    for entry in listed:
        if not isinstance(entry, dict) or set(entry) != {"filename", "format", "sha256", "size"}:
            raise ValueError("invalid SBOM manifest sidecar entry")
        name = entry["filename"]
        if not isinstance(name, str) or name not in doc_entries or name in seen:
            raise ValueError("SBOM manifest lists an unexpected or repeated sidecar")
        seen.add(name)
        declared = doc_entries[name]
        if (type(entry["size"]) is not int
                or entry["format"] != declared["format"]
                or entry["sha256"] != declared["sha256"]
                or entry["size"] != declared["size"]):
            raise ValueError(f"SBOM manifest sidecar differs from candidate: {name}")
    default_pair = {target_record["asset"] + ".spdx.json", target_record["asset"] + ".cdx.json"}
    required = default_pair if default_pair <= set(doc_entries) else set(doc_entries)
    if not required <= seen:
        raise ValueError("SBOM manifest omits a required target sidecar")


def validate_sbom_sidecars(directory, assets, sbom_sidecars, expected_files, seen_inodes):
    if not isinstance(sbom_sidecars, dict) or set(sbom_sidecars) != set(assets):
        raise ValueError("sbom_sidecars must declare bound sidecars for the exact target set")
    for target, entries in sbom_sidecars.items():
        target_record = assets[target]
        target_asset = target_record["asset"]
        target_sha256 = target_record["sha256"]
        if not isinstance(entries, list) or not 1 <= len(entries) <= len(SIDECAR_FORMATS):
            raise ValueError(f"invalid sbom_sidecars list for target {target}")
        seen_formats = set()
        doc_entries = {}
        manifest_document = None
        for entry in entries:
            if not isinstance(entry, dict) or set(entry) != {"asset", "size", "sha256", "format", "subject"}:
                raise ValueError("invalid SBOM sidecar record")
            fmt = entry["format"]
            if not isinstance(fmt, str) or fmt not in SIDECAR_FORMATS or fmt in seen_formats:
                raise ValueError("invalid or duplicate SBOM sidecar format")
            seen_formats.add(fmt)
            suffix, canonical_fmt, size_limit = SIDECAR_FORMATS[fmt]
            name = entry["asset"]
            if (not isinstance(name, str) or not IDENTIFIER.fullmatch(name)
                    or name != target_asset + suffix):
                raise ValueError("invalid SBOM sidecar filename")
            if name in expected_files:
                raise ValueError(f"duplicate candidate asset name: {name}")
            if (type(entry["size"]) is not int or not 0 < entry["size"] <= size_limit
                    or not isinstance(entry["sha256"], str) or not HEX256.fullmatch(entry["sha256"])):
                raise ValueError("invalid SBOM sidecar size or sha256")
            subject = entry["subject"]
            if (not isinstance(subject, dict) or set(subject) != {"target", "asset", "sha256"}
                    or subject["target"] != target
                    or subject["asset"] != target_asset
                    or subject["sha256"] != target_sha256):
                raise ValueError("SBOM sidecar subject binding differs from final target archive")
            actual_size, actual_digest, content = read_regular_file(
                directory / name,
                f"SBOM sidecar {name}",
                max_bytes=size_limit,
                return_bytes=True,
                seen_inodes=seen_inodes,
            )
            if actual_size != entry["size"] or actual_digest != entry["sha256"]:
                raise ValueError(f"SBOM sidecar differs from its manifest: {name}")
            document = parse_json_object(content, f"SBOM sidecar {name}", size_limit)
            if fmt == "sbom-manifest":
                manifest_document = document
            else:
                validate_sbom_document(
                    document,
                    fmt=fmt,
                    canonical_fmt=canonical_fmt,
                    target=target,
                    target_asset=target_asset,
                    target_sha256=target_sha256,
                )
                doc_entries[name] = entry
            expected_files.add(name)
        if not doc_entries:
            raise ValueError(f"target {target} must declare at least one SBOM document sidecar")
        if manifest_document is not None:
            validate_sbom_manifest(
                manifest_document,
                target=target,
                target_record=target_record,
                doc_entries=doc_entries,
            )


def validate_candidate(directory, workflow, branch, source_sha):
    manifest_path = directory / "build-input-release.json"
    seen_inodes = set()
    try:
        _, _, manifest_bytes = read_regular_file(
            manifest_path,
            "build-input release manifest",
            max_bytes=MAX_MANIFEST_JSON_BYTES,
            return_bytes=True,
            seen_inodes=seen_inodes,
        )
    except ValueError as error:
        raise ValueError(f"missing or oversized build-input release manifest: {error}") from None
    manifest = parse_json_object(manifest_bytes, "build-input release manifest", MAX_MANIFEST_JSON_BYTES)
    version = manifest.get("schema_version")
    if type(version) is not int or version not in (1, 2, 3):
        raise ValueError("unsupported build-input release manifest")
    if version == 1:
        if set(manifest) != {"schema_version", "kind", "source", "assets"}:
            raise ValueError("unsupported build-input release manifest")
    elif version == 2:
        if set(manifest) != {"schema_version", "kind", "source", "assets", "component_builds"}:
            raise ValueError("unsupported build-input release manifest")
    else:
        required = {"schema_version", "kind", "source", "assets", "sbom_sidecars"}
        if not (required <= set(manifest) <= required | {"component_builds"}):
            raise ValueError("unsupported build-input release manifest")
    if "component_builds" in manifest:
        validate_component_builds(manifest["component_builds"])
    kind = checked_name(manifest["kind"], "release kind")
    source = manifest["source"]
    expected_source = {
        "repository": repository(), "sha": source_sha, "ref": f"refs/heads/{branch}",
        "workflow": repository() + "/.github/workflows/" + workflow,
    }
    if (not isinstance(source, dict) or set(source) != set(expected_source) | {"input_fingerprint"}
            or any(source.get(key) != value for key, value in expected_source.items())
            or not HEX256.fullmatch(source.get("input_fingerprint", ""))):
        raise ValueError("candidate source identity differs from the dispatched producer")
    assets = manifest["assets"]
    if not isinstance(assets, dict) or not assets:
        raise ValueError("candidate manifest has no target assets")
    expected_files = {manifest_path.name}
    for target, record in assets.items():
        checked_name(target, "target")
        if (not isinstance(record, dict) or set(record) != {"asset", "sha256", "size"}
                or not IDENTIFIER.fullmatch(record.get("asset", ""))
                or not record["asset"].endswith(".tar")
                or not HEX256.fullmatch(record.get("sha256", ""))
                or type(record.get("size")) is not int or not 0 < record["size"] <= MAX_CANDIDATE_BYTES):
            raise ValueError("invalid target asset record")
        if record["asset"] in expected_files:
            raise ValueError("duplicate target asset filename")
        path = directory / record["asset"]
        actual_size, actual_digest, _ = read_regular_file(
            path,
            f"target asset {record['asset']}",
            max_bytes=MAX_CANDIDATE_BYTES,
            seen_inodes=seen_inodes,
        )
        if actual_size != record["size"] or actual_digest != record["sha256"]:
            raise ValueError("target asset differs from its manifest")
        expected_files.add(record["asset"])
    if version == 3:
        validate_sbom_sidecars(directory, assets, manifest["sbom_sidecars"], expected_files, seen_inodes)
    if {path.name for path in directory.iterdir()} != expected_files:
        raise ValueError("candidate artifact contains undeclared files")
    return manifest, manifest_bytes, kind


def validate_component_builds(builds):
    """Validate inert producer evidence; never evaluate a recipe or snapshot."""
    if not isinstance(builds, dict) or not 0 < len(builds) <= 1024:
        raise ValueError("invalid component build evidence")
    for name, record in builds.items():
        checked_name(name, "component")
        if (not isinstance(record, dict)
                or set(record) != {"schema_version", "provider", "build_identity", "snapshot_digest", "snapshot", "artifact"}
                or type(record.get("schema_version")) is not int or record["schema_version"] != 1
                or not isinstance(record.get("provider"), str) or not IDENTIFIER.fullmatch(record["provider"])
                or not isinstance(record.get("build_identity"), str) or not 0 < len(record["build_identity"]) <= 4096
                or any(ord(char) < 32 or ord(char) == 127 for char in record["build_identity"])
                or not isinstance(record.get("snapshot_digest"), str)
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", record["snapshot_digest"])
                or not isinstance(record.get("snapshot"), dict) or not record["snapshot"]):
            raise ValueError("invalid component build evidence")
        artifact = record["artifact"]
        if (not isinstance(artifact, dict) or set(artifact) != {"name", "sha256", "size"}
                or not isinstance(artifact.get("name"), str) or not IDENTIFIER.fullmatch(artifact["name"])
                or not artifact["name"].endswith(".tar")
                or not isinstance(artifact.get("sha256"), str) or not HEX256.fullmatch(artifact["sha256"])
                or type(artifact.get("size")) is not int or not 0 < artifact["size"] <= MAX_CANDIDATE_BYTES):
            raise ValueError("invalid component artifact evidence")


def verify_attestations(directory, manifest):
    source = manifest["source"]
    names = [
        "build-input-release.json",
        *(item["asset"] for item in manifest["assets"].values()),
        *declared_sidecar_names(manifest),
    ]
    for name in names:
        subprocess.run([
            "gh", "attestation", "verify", str(directory / name), "--repo", repository(),
            "--signer-workflow", source["workflow"], "--source-digest", source["sha"],
            "--source-ref", source["ref"],
        ], check=True)


def release_by_tag(tag):
    matches = []
    page = 1
    while True:
        releases = api(f"repos/{repository()}/releases?per_page=100&page={page}")
        matches.extend(item for item in releases if item["tag_name"] == tag)
        if len(releases) < 100:
            break
        page += 1
    if len(matches) > 1:
        raise ValueError("release identity is ambiguous")
    return matches[0] if matches else None


def make_lock(manifest, tag, manifest_digest, lock_path):
    lock = {
        "schema_version": manifest["schema_version"],
        "kind": manifest["kind"],
        "repository": repository(),
        "release": tag,
        "manifest": {"asset": "build-input-release.json", "sha256": manifest_digest},
        "source": manifest["source"],
        "targets": manifest["assets"],
    }
    if "component_builds" in manifest:
        validate_component_builds(manifest["component_builds"])
        lock["component_builds"] = manifest["component_builds"]
    if manifest["schema_version"] == 3:
        lock["sbom_sidecars"] = manifest["sbom_sidecars"]
    return json.dumps(lock, indent=2).encode() + b"\n"


def verify_release_download(release, assets):
    # Draft tags need not exist yet. Read immutable asset IDs rather than
    # rediscovering the draft through tag/list projections.
    with tempfile.TemporaryDirectory(prefix="roc-build-input-release-verify-") as temporary:
        destination = Path(temporary)
        for record in release["assets"]:
            source = next(path for path in assets if path.name == record["name"])
            downloaded = destination / source.name
            with downloaded.open("xb") as stream:
                run(["gh", "api", f"repos/{repository()}/releases/assets/{record['id']}",
                     "-H", "Accept: application/octet-stream"], stdout=stream)
            if downloaded.stat().st_size != source.stat().st_size or sha256(downloaded) != sha256(source):
                raise ValueError(f"downloaded release asset differs from the candidate: {source.name}")


def publish(directory, manifest, manifest_digest, tag, lock_path, lock_bytes, run_url):
    lock_name = Path(lock_path).name
    existing_names = {
        "build-input-release.json",
        *(record["asset"] for record in manifest["assets"].values()),
        *declared_sidecar_names(manifest),
    }
    if lock_name in existing_names:
        raise ValueError("lock filename collides with candidate asset")
    lock_asset = directory / lock_name
    lock_asset.write_bytes(lock_bytes)
    assets = [directory / "build-input-release.json", lock_asset]
    assets += [directory / record["asset"] for record in manifest["assets"].values()]
    assets += [directory / name for name in declared_sidecar_names(manifest)]
    expected = {path.name for path in assets}
    release = release_by_tag(tag)
    if release is None:
        release = api(f"repos/{repository()}/releases", {
            "tag_name": tag, "target_commitish": manifest["source"]["sha"],
            "draft": True, "make_latest": "false",
            "name": f"{manifest['kind']} {manifest_digest}",
            "body": f"Content-addressed `{manifest['kind']}` inputs built and tested by [{manifest['source']['workflow']}]({run_url}) "
                    f"from `{manifest['source']['sha']}`. Consumers must verify the committed SHA-256 values on every use.\n",
        })
        release_id = release["id"]
        for asset in assets:
            run(["gh", "api", "--method", "POST",
                            f"https://uploads.github.com/repos/{repository()}/releases/{release_id}/assets?name={asset.name}",
                            "-H", "Content-Type: application/octet-stream", "--input", str(asset)])
        release = api(f"repos/{repository()}/releases/{release_id}")
    # Reuse the exact release ID returned by creation (or by draft recovery).
    # Never depend on immediate visibility in the release-list projection.
    if release["tag_name"] != tag:
        raise ValueError("release tag differs from the exact candidate")
    observed = {asset["name"] for asset in release["assets"]}
    if release["target_commitish"] != manifest["source"]["sha"] or observed != expected or len(release["assets"]) != len(expected):
        raise ValueError("existing release differs from the exact candidate")
    for asset in release["assets"]:
        local = next(path for path in assets if path.name == asset["name"])
        if asset["size"] != local.stat().st_size:
            raise ValueError("published release asset size differs from the candidate")
    verify_release_download(release, assets)
    if release["draft"]:
        api(f"repos/{repository()}/releases/{release['id']}", {"draft": False, "make_latest": "false"}, method="PATCH")
    published = api(f"repos/{repository()}/releases/{release['id']}")
    if published is None or published.get("draft") or published.get("immutable") is not True:
        raise ValueError("published build-input release is not immutable")


def signed_lock_commit(number, branch, expected_head, lock_path, lock_bytes, tag):
    request = {"query": """mutation($input: CreateCommitOnBranchInput!) {
      createCommitOnBranch(input: $input) { commit { oid } }
    }""", "variables": {"input": {
        "branch": {"repositoryNameWithOwner": repository(), "branchName": branch},
        "expectedHeadOid": expected_head,
        "message": {"headline": f"Adopt linker inputs {tag}"},
        "fileChanges": {"additions": [{"path": lock_path,
            "contents": base64.b64encode(lock_bytes).decode()}]},
    }}}
    sha = api("graphql", request)["data"]["createCommitOnBranch"]["commit"]["oid"]
    commit = api(f"repos/{repository()}/commits/{sha}")
    if (not commit["commit"]["verification"]["verified"] or len(commit["files"]) != 1
            or commit["files"][0]["filename"] != lock_path):
        raise ValueError("lock adoption was not a verified lock-only commit")
    # The GraphQL branch mutation and the REST pull-request projection are not
    # atomically visible. Tolerate that projection lag only while REST still
    # reports the exact head protected by the mutation's lease. A different
    # third SHA is a real concurrent update and must fail immediately.
    deadline = time.monotonic() + 30
    while True:
        current_sha = api(f"repos/{repository()}/pulls/{number}")["head"]["sha"]
        if current_sha == sha:
            break
        if current_sha != expected_head or time.monotonic() >= deadline:
            raise ValueError("pull request did not advance to the signed lock commit")
        time.sleep(2)
    return sha


def main():
    require_default_dispatch()
    number = os.environ["INPUT_PULL_REQUEST"]
    workflow = checked_workflow(os.environ["INPUT_PRODUCER_WORKFLOW"])
    artifact = checked_name(os.environ["INPUT_CANDIDATE_ARTIFACT"], "candidate artifact")
    lock_path = checked_lock_path(os.environ["INPUT_LOCK_PATH"])
    prefix = checked_name(os.environ["INPUT_RELEASE_PREFIX"], "release prefix")
    branch, source_sha = pr_source(number)
    existing_run = os.environ.get("INPUT_PRODUCER_RUN", "")
    run_id, run_url = (completed_run(existing_run, workflow, branch, source_sha) if existing_run
                       else dispatch_and_wait(workflow, branch, source_sha))
    with tempfile.TemporaryDirectory(prefix="roc-build-input-publication-") as temporary:
        directory = download_candidate(run_id, artifact, Path(temporary))
        manifest, manifest_bytes, kind = validate_candidate(directory, workflow, branch, source_sha)
        verify_attestations(directory, manifest)
        manifest_digest = hashlib.sha256(manifest_bytes).hexdigest()
        tag = f"{prefix}-sha256-{manifest_digest}"
        lock_bytes = make_lock(manifest, tag, manifest_digest, lock_path)
        publish(directory, manifest, manifest_digest, tag, lock_path, lock_bytes, run_url)
        commit = signed_lock_commit(number, branch, source_sha, lock_path, lock_bytes, tag)
    output("release", tag)
    output("manifest_sha256", manifest_digest)
    output("lock_commit", commit)
    print(f"Published {kind} {tag} and committed {lock_path} at {commit}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError, TimeoutError,
            zipfile.BadZipFile, json.JSONDecodeError) as error:
        print(f"Build-input publisher failed: {error}", file=os.sys.stderr)
        raise SystemExit(1)
