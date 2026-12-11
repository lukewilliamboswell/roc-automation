#!/usr/bin/env python3
"""Record and verify inert tools-release inventories and provenance bundles.

This reviewed controller uses only Python's standard library. It executes no
candidate tool binaries and reads only bounded regular files.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import sys

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
SHA256 = re.compile(r"[0-9a-f]{64}")
SHA1 = re.compile(r"[0-9a-f]{40}")
POSITIVE = re.compile(r"[1-9][0-9]*")
REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
VERSION = re.compile(
    r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
    r"(?:-(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?"
)
CHECKSUM_LINE = re.compile(r"^([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._-]*)$")

EVIDENCE_FORMAT = "roc-automation-tools-build-evidence-v1"
INTOTO_STATEMENT_TYPE = "https://in-toto.io/Statement/v1"
SLSA_PROVENANCE_V1 = "https://slsa.dev/provenance/v1"
WORKFLOW_BUILD_TYPE = "https://actions.github.io/buildtypes/workflow/v1"
HOSTED_BUILDER_ID = "https://github.com/actions/runner/github-hosted"
SIGSTORE_BUNDLE_MEDIA_PREFIX = "application/vnd.dev.sigstore.bundle"
DSSE_INTOTO_PAYLOAD_TYPE = "application/vnd.in-toto+json"

MAX_JSON_BYTES = 16 * 1024 * 1024
MAX_CHECKSUMS_BYTES = 1024 * 1024
MAX_ASSET_BYTES = 2 * 1024**3
MAX_TOTAL_BYTES = 8 * 1024**3
MAX_FILES = 256
MAX_BUNDLE_ENTRIES = 64
MAX_JSON_DEPTH = 64


def require(condition, message):
    if not condition:
        raise ValueError(message)


def portable_path(value, what="file path"):
    require(isinstance(value, str) and bool(value), f"{what} must be a nonempty string")
    path = PurePosixPath(value)
    require(
        not path.is_absolute()
        and path.as_posix() == value
        and all(NAME.fullmatch(part) and part not in (".", "..") for part in path.parts),
        f"unsafe or aliased {what}: {value!r}",
    )
    return path


def explicit_paths(value, what):
    require(isinstance(value, str), f"{what} must be a newline-separated file list")
    paths = [line for line in value.splitlines() if line]
    require(
        len(paths) == len(value.splitlines()) and 0 < len(paths) <= MAX_FILES,
        f"{what} must list 1 to {MAX_FILES} non-empty paths",
    )
    for item in paths:
        portable_path(item, what)
    require(len(set(paths)) == len(paths), f"{what} repeats a path")
    require(len({PurePosixPath(item).name for item in paths}) == len(paths), f"{what} repeats a filename")
    return paths


def parse_json_object(content: bytes, what: str, limit: int = MAX_JSON_BYTES) -> dict:
    def no_duplicates(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, f"{what} repeats JSON key {key!r}")
            result[key] = value
        return result

    def reject_constant(value):
        raise ValueError(f"{what} contains invalid JSON constant {value}")

    require(len(content) <= limit, f"{what} exceeds {limit} bytes")
    try:
        parsed = json.loads(content.decode("utf-8"), object_pairs_hook=no_duplicates, parse_constant=reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as error:
        raise ValueError(f"{what} is not valid UTF-8 JSON") from error
    require(isinstance(parsed, dict), f"{what} must be a JSON object")
    pending = [(parsed, 0)]
    while pending:
        node, depth = pending.pop()
        require(depth <= MAX_JSON_DEPTH, f"{what} exceeds JSON depth {MAX_JSON_DEPTH}")
        if isinstance(node, dict):
            pending.extend((item, depth + 1) for item in node.values())
        elif isinstance(node, list):
            pending.extend((item, depth + 1) for item in node)
    return parsed


def parse_bundle_entries(content: bytes, what: str) -> list[dict]:
    require(len(content) <= MAX_JSON_BYTES, f"{what} exceeds {MAX_JSON_BYTES} bytes")
    try:
        text = content.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError(f"{what} is not valid UTF-8") from error
    stripped = text.strip()
    require(bool(stripped), f"{what} is empty")
    lines = [line for line in stripped.splitlines() if line.strip()]
    entries: list[dict] = []
    if len(lines) > 1:
        try:
            for index, line in enumerate(lines, start=1):
                entries.append(parse_json_object(line.encode("utf-8"), f"{what} line {index}"))
        except ValueError:
            entries = [parse_json_object(stripped.encode("utf-8"), what)]
    else:
        entries = [parse_json_object(stripped.encode("utf-8"), what)]
    require(0 < len(entries) <= MAX_BUNDLE_ENTRIES, f"{what} has an unsupported bundle entry count")
    return entries


def check_no_symlinks(base: Path, relative: PurePosixPath) -> Path:
    current = base.resolve()
    for part in relative.parts:
        current = current / part
        require(not current.is_symlink(), f"path contains a symlink: {relative.as_posix()}")
    return current


def read_regular_file(
    path: Path,
    what: str,
    *,
    max_bytes: int = MAX_ASSET_BYTES,
    return_bytes: bool = False,
    seen_inodes: set[tuple[int, int]] | None = None,
) -> tuple[int, str, bytes | None]:
    require(not path.is_symlink(), f"{what} must not be a symlink")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    descriptor = os.open(path, flags)
    with os.fdopen(descriptor, "rb") as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, f"{what} must be a regular unaliased file")
        require(before.st_size <= max_bytes, f"{what} exceeds its size bound")
        if seen_inodes is not None:
            identity = (before.st_dev, before.st_ino)
            require(identity not in seen_inodes, f"{what} is aliased to another file")
            seen_inodes.add(identity)
        digest = hashlib.sha256()
        pieces: list[bytes] = []
        size = 0
        while chunk := stream.read(1024 * 1024):
            size += len(chunk)
            require(size <= max_bytes, f"{what} exceeds its size bound")
            digest.update(chunk)
            if return_bytes:
                pieces.append(chunk)
        after = os.fstat(stream.fileno())
        require(
            (before.st_size, before.st_mtime_ns, before.st_ctime_ns)
            == (after.st_size, after.st_mtime_ns, after.st_ctime_ns)
            and size == before.st_size,
            f"{what} changed while reading",
        )
    return size, digest.hexdigest(), (b"".join(pieces) if return_bytes else None)


def validate_source(source: dict) -> dict:
    require(isinstance(source, dict) and set(source) == {"server", "repository", "sha", "ref"}, "invalid source identity")
    server = source["server"]
    require(isinstance(server, str) and server.startswith("https://") and not server.endswith("/"), "invalid server URL")
    require(isinstance(source["repository"], str) and bool(REPO.fullmatch(source["repository"])), "invalid repository")
    require(isinstance(source["sha"], str) and bool(SHA1.fullmatch(source["sha"])), "invalid source SHA")
    ref = source["ref"]
    valid_ref = (
        isinstance(ref, str)
        and ".." not in ref
        and not any(ord(c) <= 32 or ord(c) == 127 for c in ref)
        and (
            (ref.startswith("refs/heads/") and len(ref) > len("refs/heads/"))
            or (ref.startswith("refs/tags/") and len(ref) > len("refs/tags/"))
            or bool(re.fullmatch(r"refs/pull/[1-9][0-9]*/merge", ref))
        )
    )
    require(valid_ref, "invalid source ref")
    return source


def parse_workflow_ref(workflow_ref: str, expected_repository: str) -> tuple[str, str, str]:
    require(isinstance(workflow_ref, str) and workflow_ref.count("@") == 1, "invalid workflow ref")
    left, git_ref = workflow_ref.split("@", 1)
    prefix = f"{expected_repository}/"
    require(left.startswith(prefix), "workflow ref does not belong to the expected repository")
    workflow_path = left[len(prefix):]
    require(
        workflow_path.startswith(".github/workflows/")
        and bool(re.fullmatch(r"\.github/workflows/[A-Za-z0-9._-]+\.ya?ml", workflow_path)),
        "invalid workflow path in workflow ref",
    )
    require(bool(git_ref) and not any(c.isspace() for c in git_ref), "invalid git ref in workflow ref")
    return left, workflow_path, git_ref


def validate_producer(producer: dict, expected_repository: str) -> dict:
    require(isinstance(producer, dict) and set(producer) == {"workflow", "run_id", "run_attempt"}, "invalid producer identity")
    parse_workflow_ref(producer["workflow"], expected_repository)
    require(isinstance(producer["run_id"], str) and bool(POSITIVE.fullmatch(producer["run_id"])), "invalid run ID")
    require(isinstance(producer["run_attempt"], str) and bool(POSITIVE.fullmatch(producer["run_attempt"])), "invalid producing attempt")
    return producer


def parse_sha256sums(content: bytes) -> dict[str, str]:
    try:
        text = content.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("sha256sums.txt is not UTF-8") from error
    lines = text.splitlines()
    require(0 < len(lines) <= MAX_FILES, "sha256sums.txt must list at least one asset")
    digests: dict[str, str] = {}
    for line in lines:
        match = CHECKSUM_LINE.fullmatch(line)
        require(match is not None, f"malformed sha256sums.txt entry: {line!r}")
        digest, name = match.group(1), match.group(2)
        require(name != "sha256sums.txt", "sha256sums.txt must not list itself")
        require(name not in digests, f"sha256sums.txt repeats {name}")
        digests[name] = digest
    return digests


def record_inventory(
    workspace: Path,
    dist_rel: str,
    evidence_rel: str,
    *,
    asset_prefix: str,
    version: str,
    source: dict,
    producer: dict,
) -> tuple[dict, str, list[str]]:
    require(isinstance(version, str) and bool(VERSION.fullmatch(version)), "invalid tools release version")
    validate_source(source)
    validate_producer(producer, source["repository"])
    dist_rel_path = portable_path(dist_rel, "dist directory")
    evidence_rel_path = portable_path(evidence_rel, "evidence path")
    prefix_path = portable_path(asset_prefix, "asset prefix")
    dist_dir = check_no_symlinks(workspace, dist_rel_path)
    require(dist_dir.is_dir(), f"{dist_rel} is not a directory")
    evidence_path = check_no_symlinks(workspace, evidence_rel_path)
    require(dist_dir not in evidence_path.parents, "evidence path must stay outside the dist directory")

    entries = sorted(dist_dir.iterdir(), key=lambda item: item.name)
    require(0 < len(entries) <= MAX_FILES - 1, "dist directory has an invalid file count")
    seen_inodes: set[tuple[int, int]] = set()
    total = 0
    assets: list[dict] = []
    checksum_lines: list[str] = []
    for entry in entries:
        name = entry.name
        require(bool(NAME.fullmatch(name)), f"unsafe filename in dist: {name!r}")
        require(name != "sha256sums.txt", "sha256sums.txt already exists before inventory recording")
        require(not name.endswith(".provenance.jsonl"), f"provenance bundle must not be in dist: {name}")
        size, digest, _ = read_regular_file(entry, f"{dist_rel}/{name}", seen_inodes=seen_inodes)
        total += size
        require(total <= MAX_TOTAL_BYTES, "dist asset set exceeds total size bound")
        assets.append({"name": name, "size": size, "sha256": digest})
        checksum_lines.append(f"{digest}  {name}\n")

    checksums_path = dist_dir / "sha256sums.txt"
    checksums_bytes = "".join(checksum_lines).encode("utf-8")
    checksums_path.write_bytes(checksums_bytes)
    sha256sums_sha256 = hashlib.sha256(checksums_bytes).hexdigest()

    evidence = {
        "format": EVIDENCE_FORMAT,
        "version": version,
        "source": source,
        "producer": producer,
        "sha256sums_sha256": sha256sums_sha256,
        "assets": assets,
    }
    evidence_path.parent.mkdir(parents=True, exist_ok=True)
    evidence_path.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    all_names = sorted([item["name"] for item in assets] + ["sha256sums.txt"])
    asset_paths = [f"{prefix_path.as_posix()}/{name}" for name in all_names]
    return evidence, sha256sums_sha256, asset_paths


def verify_transfer(
    workspace: Path,
    dist_rel: str,
    evidence_rel: str,
    *,
    expected_version: str,
    expected_source: dict,
    expected_producer: dict,
    expected_sha256sums_sha256: str,
    expected_assets: str,
) -> tuple[dict[str, str], dict]:
    require(isinstance(expected_version, str) and bool(VERSION.fullmatch(expected_version)), "invalid tools release version")
    validate_source(expected_source)
    validate_producer(expected_producer, expected_source["repository"])
    require(
        isinstance(expected_sha256sums_sha256, str) and bool(SHA256.fullmatch(expected_sha256sums_sha256)),
        "invalid expected sha256sums.txt digest",
    )
    asset_list = explicit_paths(expected_assets, "expected assets")
    dist_rel_path = portable_path(dist_rel, "dist directory")
    evidence_rel_path = portable_path(evidence_rel, "evidence path")
    require(evidence_rel_path.as_posix() not in asset_list, "build evidence must not be published as a release asset")

    seen_inodes: set[tuple[int, int]] = set()
    evidence_path = check_no_symlinks(workspace, evidence_rel_path)
    _, _, evidence_bytes = read_regular_file(
        evidence_path,
        evidence_rel_path.as_posix(),
        max_bytes=MAX_JSON_BYTES,
        return_bytes=True,
        seen_inodes=seen_inodes,
    )
    evidence = parse_json_object(evidence_bytes, evidence_rel_path.as_posix())
    require(
        set(evidence) == {"format", "version", "source", "producer", "sha256sums_sha256", "assets"},
        "unsupported tools build evidence record",
    )
    require(evidence["format"] == EVIDENCE_FORMAT, "unsupported tools build evidence format")
    require(evidence["version"] == expected_version, "tools build evidence version differs from this publication")
    require(evidence["source"] == expected_source, "tools build evidence source identity differs from this publication")
    require(
        evidence["producer"] == expected_producer,
        "tools build evidence producer workflow, run or attempt differs from the build job",
    )
    require(
        evidence["sha256sums_sha256"] == expected_sha256sums_sha256,
        "tools build evidence checksum inventory digest differs from build outputs",
    )

    dist_dir = check_no_symlinks(workspace, dist_rel_path)
    require(dist_dir.is_dir(), f"{dist_rel} is not a directory")
    checksums_path = check_no_symlinks(workspace, dist_rel_path / "sha256sums.txt")
    _, checksums_digest, checksums_bytes = read_regular_file(
        checksums_path,
        f"{dist_rel}/sha256sums.txt",
        max_bytes=MAX_CHECKSUMS_BYTES,
        return_bytes=True,
        seen_inodes=seen_inodes,
    )
    require(checksums_digest == expected_sha256sums_sha256, "sha256sums.txt bytes differ from build outputs")
    declared_checksums = parse_sha256sums(checksums_bytes)

    raw_assets = evidence["assets"]
    require(isinstance(raw_assets, list) and len(raw_assets) == len(declared_checksums), "build evidence asset inventory differs from sha256sums.txt")
    evidence_assets: dict[str, tuple[int, str]] = {}
    for entry in raw_assets:
        require(isinstance(entry, dict) and set(entry) == {"name", "size", "sha256"}, "invalid build evidence asset entry")
        name = entry["name"]
        require(isinstance(name, str) and bool(NAME.fullmatch(name)) and name != "sha256sums.txt", "invalid asset name in build evidence")
        require(name not in evidence_assets, f"build evidence repeats asset {name}")
        require(type(entry["size"]) is int and 0 <= entry["size"] <= MAX_ASSET_BYTES, f"invalid size for {name}")
        require(isinstance(entry["sha256"], str) and bool(SHA256.fullmatch(entry["sha256"])), f"invalid sha256 for {name}")
        evidence_assets[name] = (entry["size"], entry["sha256"])
    require(set(evidence_assets) == set(declared_checksums), "build evidence asset names differ from sha256sums.txt")

    observed_entries = list(dist_dir.iterdir())
    require(len(observed_entries) <= MAX_FILES, "dist directory exceeds file count bound")
    observed_names: set[str] = set()
    for entry in observed_entries:
        require(not entry.is_symlink(), f"dist contains a symlink: {entry.name}")
        require(bool(NAME.fullmatch(entry.name)), f"dist contains an unsafe entry name: {entry.name!r}")
        observed_names.add(entry.name)
    expected_names = set(declared_checksums) | {"sha256sums.txt"}
    require(observed_names == expected_names, "dist directory contains missing or undeclared files")

    verified_digests: dict[str, str] = {"sha256sums.txt": checksums_digest}
    total = len(checksums_bytes)
    for name in sorted(declared_checksums):
        expected_size, evidence_digest = evidence_assets[name]
        require(evidence_digest == declared_checksums[name], f"sha256sums.txt disagrees with build evidence for {name}")
        actual_size, actual_digest, _ = read_regular_file(
            dist_dir / name,
            f"{dist_rel}/{name}",
            seen_inodes=seen_inodes,
        )
        total += actual_size
        require(total <= MAX_TOTAL_BYTES, "dist asset set exceeds total size bound")
        require(actual_size == expected_size and actual_digest == declared_checksums[name], f"{dist_rel}/{name} bytes differ from sha256sums.txt")
        verified_digests[name] = actual_digest

    expected_asset_paths = {f"{dist_rel_path.as_posix()}/{name}" for name in expected_names}
    require(set(asset_list) == expected_asset_paths, "published asset list differs from verified dist inventory")
    return verified_digests, evidence


def verify_bundle(
    workspace: Path,
    dist_rel: str,
    evidence_rel: str,
    bundle_paths: list[Path],
    export_rel: str,
    *,
    expected_version: str,
    expected_source: dict,
    expected_producer: dict,
    expected_sha256sums_sha256: str,
    expected_assets: str,
    expected_attesting_attempt: str | None = None,
    verify_sigstore: bool = False,
    run_cmd=None,
) -> dict:
    verified_digests, _ = verify_transfer(
        workspace,
        dist_rel,
        evidence_rel,
        expected_version=expected_version,
        expected_source=expected_source,
        expected_producer=expected_producer,
        expected_sha256sums_sha256=expected_sha256sums_sha256,
        expected_assets=expected_assets,
    )
    attesting_attempt = expected_producer["run_attempt"] if expected_attesting_attempt is None else expected_attesting_attempt
    require(
        isinstance(attesting_attempt, str) and bool(POSITIVE.fullmatch(attesting_attempt)),
        "attesting attempt must be a positive integer",
    )
    require(
        int(attesting_attempt) >= int(expected_producer["run_attempt"]),
        "attesting attempt cannot precede the producing build attempt",
    )

    signer_workflow, workflow_path, workflow_git_ref = parse_workflow_ref(
        expected_producer["workflow"],
        expected_source["repository"],
    )
    require(workflow_git_ref == expected_source["ref"], "workflow ref differs from source ref")
    require(expected_source["ref"].startswith("refs/heads/"), "provenance publication requires a branch ref")

    require(isinstance(bundle_paths, list) and 0 < len(bundle_paths) <= MAX_BUNDLE_ENTRIES, "missing provenance bundle path")
    seen_bundle_inodes: set[tuple[int, int]] = set()
    all_entries: list[dict] = []
    for raw_path in bundle_paths:
        path = Path(raw_path)
        require(not path.is_symlink(), f"provenance bundle path must not be a symlink: {path}")
        _, _, content = read_regular_file(
            path,
            str(path),
            max_bytes=MAX_JSON_BYTES,
            return_bytes=True,
            seen_inodes=seen_bundle_inodes,
        )
        all_entries.extend(parse_bundle_entries(content, str(path)))
    require(0 < len(all_entries) <= MAX_BUNDLE_ENTRIES, "provenance bundle has an invalid entry count")

    expected_repo_url = f"{expected_source['server']}/{expected_source['repository']}"
    expected_workflow_builder_id = f"{expected_source['server']}/{expected_producer['workflow']}"
    expected_dep_uri = f"git+{expected_repo_url}@{expected_source['ref']}"
    expected_invocation_id = (
        f"{expected_repo_url}/actions/runs/{expected_producer['run_id']}/attempts/{attesting_attempt}"
    )

    attested_subjects: dict[str, str] = {}
    for index, bundle in enumerate(all_entries, start=1):
        media_type = bundle.get("mediaType")
        require(
            isinstance(media_type, str) and media_type.startswith(SIGSTORE_BUNDLE_MEDIA_PREFIX),
            f"bundle entry {index} has unsupported mediaType",
        )
        material = bundle.get("verificationMaterial")
        require(isinstance(material, dict), f"bundle entry {index} is missing verificationMaterial")
        has_cert = isinstance(material.get("certificate"), dict) and bool(material["certificate"])
        chain = material.get("x509CertificateChain")
        has_chain = isinstance(chain, dict) and isinstance(chain.get("certificates"), list) and bool(chain["certificates"])
        require(has_cert or has_chain, f"bundle entry {index} is missing signing certificate material")

        envelope = bundle.get("dsseEnvelope")
        require(isinstance(envelope, dict), f"bundle entry {index} is missing dsseEnvelope")
        require(envelope.get("payloadType") == DSSE_INTOTO_PAYLOAD_TYPE, f"bundle entry {index} has unexpected DSSE payloadType")
        signatures = envelope.get("signatures")
        require(
            isinstance(signatures, list)
            and bool(signatures)
            and all(isinstance(sig, dict) and isinstance(sig.get("sig"), str) and bool(sig["sig"]) for sig in signatures),
            f"bundle entry {index} is missing DSSE signatures",
        )
        encoded_payload = envelope.get("payload")
        require(isinstance(encoded_payload, str) and bool(encoded_payload), f"bundle entry {index} is missing DSSE payload")
        try:
            decoded_payload = base64.b64decode(encoded_payload.encode("ascii"), validate=True)
        except (UnicodeEncodeError, binascii.Error, ValueError) as error:
            raise ValueError(f"bundle entry {index} DSSE payload is not valid base64") from error

        statement = parse_json_object(decoded_payload, f"bundle entry {index} statement")
        require(statement.get("_type") == INTOTO_STATEMENT_TYPE, f"bundle entry {index} is not an in-toto v1 statement")
        require(statement.get("predicateType") == SLSA_PROVENANCE_V1, f"bundle entry {index} is not SLSA provenance v1")

        predicate = statement.get("predicate")
        require(isinstance(predicate, dict), f"bundle entry {index} is missing predicate")
        build_def = predicate.get("buildDefinition")
        require(isinstance(build_def, dict), f"bundle entry {index} is missing buildDefinition")
        require(build_def.get("buildType") == WORKFLOW_BUILD_TYPE, f"bundle entry {index} has unexpected buildType")

        ext_params = build_def.get("externalParameters")
        workflow = ext_params.get("workflow") if isinstance(ext_params, dict) else None
        require(isinstance(workflow, dict), f"bundle entry {index} is missing externalParameters.workflow")
        require(workflow.get("repository") == expected_repo_url, f"bundle entry {index} repository differs from expected repository")
        require(workflow.get("path") == workflow_path, f"bundle entry {index} workflow path differs from expected workflow")
        require(workflow.get("ref") == workflow_git_ref, f"bundle entry {index} workflow ref differs from expected ref")

        deps = build_def.get("resolvedDependencies")
        require(isinstance(deps, list) and bool(deps), f"bundle entry {index} is missing resolvedDependencies")
        matching_deps = [dep for dep in deps if isinstance(dep, dict) and dep.get("uri") == expected_dep_uri]
        require(bool(matching_deps), f"bundle entry {index} does not bind the expected source repository and ref")
        for dep in matching_deps:
            dep_digest = dep.get("digest")
            require(
                isinstance(dep_digest, dict) and dep_digest.get("gitCommit") == expected_source["sha"],
                f"bundle entry {index} source SHA differs from expected commit",
            )

        internal_params = build_def.get("internalParameters")
        github_params = internal_params.get("github") if isinstance(internal_params, dict) else None
        runner_env = github_params.get("runner_environment") if isinstance(github_params, dict) else None

        run_details = predicate.get("runDetails")
        require(isinstance(run_details, dict), f"bundle entry {index} is missing runDetails")
        builder = run_details.get("builder")
        builder_id = builder.get("id") if isinstance(builder, dict) else None
        hosted_by_runner_id = builder_id == HOSTED_BUILDER_ID and (runner_env is None or runner_env == "github-hosted")
        hosted_by_workflow_id = builder_id == expected_workflow_builder_id and runner_env == "github-hosted"
        require(
            hosted_by_runner_id or hosted_by_workflow_id,
            f"bundle entry {index} builder violates hosted-runner policy",
        )
        metadata = run_details.get("metadata")
        require(
            isinstance(metadata, dict) and metadata.get("invocationId") == expected_invocation_id,
            f"bundle entry {index} invocationId differs from expected run or attempt",
        )

        subjects = statement.get("subject")
        require(isinstance(subjects, list) and bool(subjects), f"bundle entry {index} has no subjects")
        for subject in subjects:
            require(isinstance(subject, dict), f"bundle entry {index} has malformed subject")
            name = subject.get("name")
            require(isinstance(name, str) and bool(NAME.fullmatch(name)), f"bundle entry {index} has unsafe subject name: {name!r}")
            digest = subject.get("digest")
            sha256_value = digest.get("sha256") if isinstance(digest, dict) else None
            require(isinstance(sha256_value, str) and bool(SHA256.fullmatch(sha256_value)), f"bundle entry {index} has invalid subject digest for {name}")
            if name in attested_subjects:
                require(attested_subjects[name] == sha256_value, f"bundle records conflicting digests for {name}")
            attested_subjects[name] = sha256_value

    require(set(attested_subjects) == set(verified_digests), "provenance bundle subjects differ from the complete tested asset set")
    for name, expected_digest in verified_digests.items():
        require(attested_subjects[name] == expected_digest, f"provenance bundle digest differs from tested asset bytes: {name}")

    export_rel_path = portable_path(export_rel, "export path")
    require(export_rel_path.name.endswith(".provenance.jsonl"), "exported provenance bundle must end with .provenance.jsonl")
    dist_rel_path = portable_path(dist_rel, "dist directory")
    evidence_rel_path = portable_path(evidence_rel, "evidence path")
    require(export_rel_path != evidence_rel_path, "export path must not overwrite build evidence")
    dist_dir = (workspace / dist_rel_path).resolve()
    export_path = check_no_symlinks(workspace, export_rel_path)
    require(dist_dir not in export_path.parents and export_path != dist_dir, "export path must stay outside the dist directory")
    export_path.parent.mkdir(parents=True, exist_ok=True)
    jsonl_bytes = "".join(json.dumps(entry, separators=(",", ":")) + "\n" for entry in all_entries).encode("utf-8")
    export_path.write_bytes(jsonl_bytes)

    if verify_sigstore:
        runner = subprocess.run if run_cmd is None else run_cmd
        for name in sorted(verified_digests):
            runner(
                [
                    "gh",
                    "attestation",
                    "verify",
                    str(workspace / dist_rel_path / name),
                    "--bundle",
                    str(export_path),
                    "--repo",
                    expected_source["repository"],
                    "--signer-workflow",
                    signer_workflow,
                    "--source-digest",
                    expected_source["sha"],
                    "--source-ref",
                    expected_source["ref"],
                    "--deny-self-hosted-runners",
                ],
                check=True,
            )

    return {
        "subjects": verified_digests,
        "export_path": str(export_path),
        "entries": len(all_entries),
    }


def write_outputs(output_path: str, values: dict[str, str]) -> None:
    with open(output_path, "a", encoding="utf-8") as stream:
        for key, value in values.items():
            if "\n" in value:
                delimiter = "EOF_TOOLS_PROVENANCE"
                require(delimiter not in value, f"output {key} collides with delimiter")
                stream.write(f"{key}<<{delimiter}\n{value}\n{delimiter}\n")
            else:
                require("\r" not in value, f"output {key} contains CR")
                stream.write(f"{key}={value}\n")


def main(argv=None, env=None):
    args = sys.argv[1:] if argv is None else list(argv)
    env = os.environ if env is None else env
    require(len(args) == 1 and args[0] in ("record", "verify-transfer", "verify-bundle"), "usage: verify_tools_provenance.py record|verify-transfer|verify-bundle")
    command = args[0]
    workspace = Path.cwd()
    source = {
        "server": env["GITHUB_SERVER_URL"],
        "repository": env["GITHUB_REPOSITORY"],
        "sha": env["GITHUB_SHA"],
        "ref": env["GITHUB_REF"],
    }

    if command == "record":
        producer = {
            "workflow": env["GITHUB_WORKFLOW_REF"],
            "run_id": env["GITHUB_RUN_ID"],
            "run_attempt": env["GITHUB_RUN_ATTEMPT"],
        }
        _, sha256sums_sha256, asset_paths = record_inventory(
            workspace,
            env.get("INPUT_DIST_DIR", "dist"),
            env.get("INPUT_EVIDENCE_PATH", "build-evidence.json"),
            asset_prefix=env.get("INPUT_ASSET_PREFIX", "tools/dist"),
            version=env["INPUT_VERSION"],
            source=source,
            producer=producer,
        )
        write_outputs(
            env["GITHUB_OUTPUT"],
            {
                "run-attempt": producer["run_attempt"],
                "sha256sums-sha256": sha256sums_sha256,
                "assets": "\n".join(asset_paths),
            },
        )
        print(f"Recorded {len(asset_paths)} tested tools assets from attempt {producer['run_attempt']}")
        return

    producer = {
        "workflow": env["GITHUB_WORKFLOW_REF"],
        "run_id": env["GITHUB_RUN_ID"],
        "run_attempt": env["INPUT_PRODUCING_ATTEMPT"],
    }
    if command == "verify-transfer":
        digests, _ = verify_transfer(
            workspace,
            env.get("INPUT_DIST_DIR", "tools/dist"),
            env.get("INPUT_EVIDENCE_PATH", "tools/build-evidence.json"),
            expected_version=env["INPUT_VERSION"],
            expected_source=source,
            expected_producer=producer,
            expected_sha256sums_sha256=env["INPUT_SHA256SUMS_SHA256"],
            expected_assets=env["INPUT_ASSETS"],
        )
        print(f"Verified {len(digests)} transferred tools assets from build attempt {producer['run_attempt']}")
        return

    raw_bundles = [Path(line) for line in env.get("INPUT_BUNDLE_PATH", "").splitlines() if line.strip()]
    result = verify_bundle(
        workspace,
        env.get("INPUT_DIST_DIR", "tools/dist"),
        env.get("INPUT_EVIDENCE_PATH", "tools/build-evidence.json"),
        raw_bundles,
        env["INPUT_EXPORT_PATH"],
        expected_version=env["INPUT_VERSION"],
        expected_source=source,
        expected_producer=producer,
        expected_sha256sums_sha256=env["INPUT_SHA256SUMS_SHA256"],
        expected_assets=env["INPUT_ASSETS"],
        expected_attesting_attempt=env.get("INPUT_ATTESTING_ATTEMPT") or env.get("GITHUB_RUN_ATTEMPT"),
        verify_sigstore=env.get("INPUT_VERIFY_SIGSTORE", "false") == "true",
    )
    print(f"Verified and exported provenance bundle for {len(result['subjects'])} tools assets to {result['export_path']}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        print(f"::error::{error}", file=sys.stderr)
        raise SystemExit(1) from error
