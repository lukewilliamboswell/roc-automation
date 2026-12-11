#!/usr/bin/env python3
"""Validate release-package workflow plans and native test-matrix receipts.

This reviewed controller uses only Python's standard library. It executes no
repository code and admits only bounded allowlisted runner identities and
inert JSON test receipts.
"""
from __future__ import annotations

import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys

ALLOWED_RUNNERS = (
    "ubuntu-24.04",
    "ubuntu-24.04-arm",
    "macos-15",
    "macos-15-intel",
    "windows-2025",
)
ALLOWED_RUNNER_SET = frozenset(ALLOWED_RUNNERS)
RESERVED_BUNDLE_ROOTS = frozenset({"dist", ".git", ".roc-automation"})
TASK_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
PATH_SEGMENT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
SHA1 = re.compile(r"[0-9a-f]{40}")
POSITIVE = re.compile(r"[1-9][0-9]*")
VERSION = re.compile(
    r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
    r"(?:-(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?"
)
RECEIPT_FORMAT = "roc-automation-release-test-result-v1"
MAX_JSON_BYTES = 64 * 1024
MAX_JSON_DEPTH = 16


def require(condition, message):
    if not condition:
        raise ValueError(message)


def parse_json(raw: bytes, what: str):
    def no_duplicates(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, f"{what} repeats JSON key {key!r}")
            result[key] = value
        return result

    def reject_constant(value):
        raise ValueError(f"{what} contains invalid JSON constant {value}")

    require(len(raw) <= MAX_JSON_BYTES, f"{what} exceeds its size bound")
    try:
        parsed = json.loads(raw.decode("utf-8"), object_pairs_hook=no_duplicates, parse_constant=reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as error:
        raise ValueError(f"{what} is not valid UTF-8 JSON") from error
    pending = [(parsed, 0)]
    while pending:
        node, depth = pending.pop()
        require(depth <= MAX_JSON_DEPTH, f"{what} exceeds JSON depth {MAX_JSON_DEPTH}")
        if isinstance(node, dict):
            pending.extend((item, depth + 1) for item in node.values())
        elif isinstance(node, list):
            pending.extend((item, depth + 1) for item in node)
    return parsed


def validate_builder_runner(value: str) -> str:
    require(isinstance(value, str) and value in ALLOWED_RUNNER_SET, f"unsupported builder-runner: {value!r}")
    return value


def validate_test_runners(value: str) -> list[str]:
    require(isinstance(value, str) and bool(value.strip()), "test-runners must be a non-empty JSON array")
    parsed = parse_json(value.encode("utf-8"), "test-runners")
    require(isinstance(parsed, list) and 1 <= len(parsed) <= len(ALLOWED_RUNNERS), "test-runners must list 1 to 5 hosted runners")
    seen: set[str] = set()
    for runner in parsed:
        require(isinstance(runner, str) and runner in ALLOWED_RUNNER_SET, f"unsupported test runner: {runner!r}")
        require(runner not in seen, f"duplicate test runner: {runner!r}")
        seen.add(runner)
    return parsed


def validate_platform_inputs(task: str, bundle_dir: str) -> tuple[str, str]:
    require(isinstance(task, str) and isinstance(bundle_dir, str), "platform inputs must be strings")
    if not task and not bundle_dir:
        return "", ""
    require(bool(task) and bool(bundle_dir), "platform-build-task and platform-bundle-dir must be set together")
    require(len(task) <= 128 and bool(TASK_NAME.fullmatch(task)), f"unsafe platform-build-task: {task!r}")
    require(
        len(bundle_dir) <= 256
        and "\\" not in bundle_dir
        and ":" not in bundle_dir
        and not bundle_dir.startswith("/")
        and not bundle_dir.endswith("/"),
        f"unsafe platform-bundle-dir: {bundle_dir!r}",
    )
    path = PurePosixPath(bundle_dir)
    require(
        not path.is_absolute()
        and path.as_posix() == bundle_dir
        and 1 <= len(path.parts) <= 8
        and all(PATH_SEGMENT.fullmatch(part) and part not in (".", "..") for part in path.parts)
        and path.parts[0] not in RESERVED_BUNDLE_ROOTS,
        f"unsafe platform-bundle-dir: {bundle_dir!r}",
    )
    return task, bundle_dir


def validate_plan(
    *,
    builder_runner: str,
    test_runners: str,
    platform_build_task: str,
    platform_bundle_dir: str,
) -> dict[str, str]:
    builder = validate_builder_runner(builder_runner)
    runners = validate_test_runners(test_runners)
    task, bundle_dir = validate_platform_inputs(platform_build_task, platform_bundle_dir)
    return {
        "builder-runner": builder,
        "test-runners": json.dumps(runners, separators=(",", ":")),
        "platform-build-task": task,
        "platform-bundle-dir": bundle_dir,
    }


def record_test_receipt(
    output_path: Path,
    *,
    runner: str,
    repository: str,
    sha: str,
    run_id: str,
    run_attempt: str,
    build_attempt: str,
    version: str,
) -> dict:
    validate_builder_runner(runner)
    require(isinstance(repository, str) and bool(REPO.fullmatch(repository)), "invalid repository")
    require(isinstance(sha, str) and bool(SHA1.fullmatch(sha)), "invalid source SHA")
    require(isinstance(run_id, str) and bool(POSITIVE.fullmatch(run_id)), "invalid run ID")
    require(isinstance(run_attempt, str) and bool(POSITIVE.fullmatch(run_attempt)), "invalid test run attempt")
    require(isinstance(build_attempt, str) and bool(POSITIVE.fullmatch(build_attempt)), "invalid build attempt")
    require(int(run_attempt) >= int(build_attempt), "test run attempt cannot precede build attempt")
    require(isinstance(version, str) and bool(VERSION.fullmatch(version)), "invalid release version")

    receipt = {
        "format": RECEIPT_FORMAT,
        "runner": runner,
        "repository": repository,
        "sha": sha,
        "run_id": run_id,
        "run_attempt": run_attempt,
        "build_attempt": build_attempt,
        "version": version,
        "outcome": "success",
    }
    output_path.parent.mkdir(parents=True, exist_ok=True)
    require(not output_path.is_symlink(), "receipt output path must not be a symlink")
    output_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return receipt


def read_regular_bytes(path: Path, what: str, seen_inodes: set[tuple[int, int]]) -> bytes:
    require(not path.is_symlink(), f"{what} must not be a symlink")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    descriptor = os.open(path, flags)
    with os.fdopen(descriptor, "rb") as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, f"{what} must be a regular unaliased file")
        require(before.st_size <= MAX_JSON_BYTES, f"{what} exceeds its size bound")
        identity = (before.st_dev, before.st_ino)
        require(identity not in seen_inodes, f"{what} is aliased to another receipt")
        seen_inodes.add(identity)
        content = stream.read(MAX_JSON_BYTES + 1)
        require(len(content) <= MAX_JSON_BYTES, f"{what} exceeds its size bound")
        after = os.fstat(stream.fileno())
        require(
            (before.st_size, before.st_mtime_ns, before.st_ctime_ns)
            == (after.st_size, after.st_mtime_ns, after.st_ctime_ns)
            and len(content) == before.st_size,
            f"{what} changed while reading",
        )
    return content


def verify_test_matrix(
    results_dir: Path,
    *,
    expected_runners_json: str,
    expected_repository: str,
    expected_sha: str,
    expected_run_id: str,
    expected_build_attempt: str,
    expected_version: str,
) -> list[dict]:
    runners = validate_test_runners(expected_runners_json)
    require(isinstance(expected_repository, str) and bool(REPO.fullmatch(expected_repository)), "invalid repository")
    require(isinstance(expected_sha, str) and bool(SHA1.fullmatch(expected_sha)), "invalid source SHA")
    require(isinstance(expected_run_id, str) and bool(POSITIVE.fullmatch(expected_run_id)), "invalid run ID")
    require(isinstance(expected_build_attempt, str) and bool(POSITIVE.fullmatch(expected_build_attempt)), "invalid build attempt")
    require(isinstance(expected_version, str) and bool(VERSION.fullmatch(expected_version)), "invalid release version")

    require(not results_dir.is_symlink() and results_dir.is_dir(), "missing test-results directory")
    expected_files = {f"result-{runner}.json": runner for runner in runners}
    observed_entries = list(results_dir.iterdir())
    observed_names = set()
    for entry in observed_entries:
        require(not entry.is_symlink(), f"test-results contains a symlink: {entry.name}")
        observed_names.add(entry.name)
    require(
        observed_names == set(expected_files),
        "test-results do not match the complete declared test-runners matrix",
    )

    seen_inodes: set[tuple[int, int]] = set()
    receipts: list[dict] = []
    for filename, expected_runner in sorted(expected_files.items()):
        raw = read_regular_bytes(results_dir / filename, filename, seen_inodes)
        receipt = parse_json(raw, filename)
        require(
            isinstance(receipt, dict)
            and set(receipt) == {"format", "runner", "repository", "sha", "run_id", "run_attempt", "build_attempt", "version", "outcome"},
            f"unsupported test receipt schema in {filename}",
        )
        require(receipt["format"] == RECEIPT_FORMAT, f"unsupported test receipt format in {filename}")
        require(receipt["runner"] == expected_runner, f"test receipt runner mismatch in {filename}")
        require(receipt["repository"] == expected_repository, f"test receipt repository mismatch in {filename}")
        require(receipt["sha"] == expected_sha, f"test receipt SHA mismatch in {filename}")
        require(receipt["run_id"] == expected_run_id, f"test receipt run_id mismatch in {filename}")
        require(receipt["build_attempt"] == expected_build_attempt, f"test receipt build_attempt mismatch in {filename}")
        require(
            isinstance(receipt["run_attempt"], str)
            and bool(POSITIVE.fullmatch(receipt["run_attempt"]))
            and int(receipt["run_attempt"]) >= int(expected_build_attempt),
            f"test receipt run_attempt invalid in {filename}",
        )
        require(receipt["version"] == expected_version, f"test receipt version mismatch in {filename}")
        require(receipt["outcome"] == "success", f"test runner did not succeed: {expected_runner}")
        receipts.append(receipt)
    return receipts


def write_outputs(output_path: str, values: dict[str, str]) -> None:
    with open(output_path, "a", encoding="utf-8") as stream:
        for key, value in values.items():
            require("\n" not in value and "\r" not in value, f"multiline output not allowed for {key}")
            stream.write(f"{key}={value}\n")


def main(argv=None, env=None):
    args = sys.argv[1:] if argv is None else list(argv)
    env = os.environ if env is None else env
    require(len(args) == 1 and args[0] in ("plan", "record-test", "verify-matrix"), "usage: release_package_plan.py plan|record-test|verify-matrix")
    command = args[0]
    if command == "plan":
        planned = validate_plan(
            builder_runner=env.get("INPUT_BUILDER_RUNNER", "ubuntu-24.04"),
            test_runners=env.get("INPUT_TEST_RUNNERS", '["ubuntu-24.04"]'),
            platform_build_task=env.get("INPUT_PLATFORM_BUILD_TASK", ""),
            platform_bundle_dir=env.get("INPUT_PLATFORM_BUNDLE_DIR", ""),
        )
        write_outputs(env["GITHUB_OUTPUT"], planned)
        print(f"Planned builder={planned['builder-runner']} test-runners={planned['test-runners']}")
        return

    if command == "record-test":
        receipt = record_test_receipt(
            Path(env["INPUT_RECEIPT_PATH"]),
            runner=env["INPUT_RUNNER"],
            repository=env["GITHUB_REPOSITORY"],
            sha=env["GITHUB_SHA"],
            run_id=env["GITHUB_RUN_ID"],
            run_attempt=env["GITHUB_RUN_ATTEMPT"],
            build_attempt=env["INPUT_BUILD_ATTEMPT"],
            version=env["INPUT_VERSION"],
        )
        print(f"Recorded test receipt for {receipt['runner']}")
        return

    receipts = verify_test_matrix(
        Path(env.get("INPUT_RESULTS_DIR", "test-results")),
        expected_runners_json=env["INPUT_TEST_RUNNERS"],
        expected_repository=env["GITHUB_REPOSITORY"],
        expected_sha=env["GITHUB_SHA"],
        expected_run_id=env["GITHUB_RUN_ID"],
        expected_build_attempt=env["INPUT_BUILD_ATTEMPT"],
        expected_version=env["INPUT_VERSION"],
    )
    print(f"Verified complete native test matrix ({len(receipts)} runners)")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError) as error:
        print(f"::error::{error}", file=sys.stderr)
        raise SystemExit(1) from error
