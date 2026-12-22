"""Exercise the SBOM sidecar and supplier-chain actions with the released tools.

The workflow copies `examples/sbom-chain/` to the workspace root and
installs the real Blueprint and the Roc release its SBOM tool needs. This runs
the two controllers against that fixture: the supplier's published SBOM is
fetched and bound, sidecars are written and checked, and then the refusals a
maintainer must see are provoked: a stale opt-out, a missing supplier SBOM, a
changed supplier document, and a sidecar left from an earlier build.
"""
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SIDECARS = ROOT / "actions/sbom-sidecars/sbom_sidecars.py"
FETCH = ROOT / "actions/fetch-dependency-sboms/fetch_dependency_sboms.py"
VERIFY = ROOT / "actions/sbom-sidecars/verify_transferred.py"
WORKSPACE = Path(os.environ.get("SBOM_CHAIN_WORKSPACE", str(ROOT))).resolve()
CORE_SBOM = "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.7.0/roc-blueprint-core-9Z7WuswxTGgKd4i3cM5JDf5Kq9JqBpWoMxtWHALnjMcC.tar.zst.spdx.json"


def run(script, env, expect=0):
    outputs = Path(tempfile.mkdtemp(prefix="sbom-chain-", dir=os.environ["RUNNER_TEMP"])) / "outputs"
    result = subprocess.run([sys.executable, str(script)], env={**os.environ, "GITHUB_OUTPUT": str(outputs), "GITHUB_STEP_SUMMARY": "", **env}, cwd=ROOT, capture_output=True, text=True)
    print(result.stdout, end="")
    print(result.stderr, end="", file=sys.stderr)
    assert result.returncode == expect, f"{script.name} exited {result.returncode}, expected {expect}"
    values, lines, index = {}, outputs.read_text().splitlines() if outputs.exists() else [], 0
    while index < len(lines):
        if "<<" in lines[index] and "=" not in lines[index].split("<<", 1)[0]:
            key, delimiter = lines[index].split("<<", 1)
            index, collected = index + 1, []
            while lines[index] != delimiter:
                collected.append(lines[index])
                index += 1
            values[key] = "\n".join(collected)
        else:
            key, _, value = lines[index].partition("=")
            values[key] = value
        index += 1
    return result, values


def bundle(directory):
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir()
    subprocess.run(["roc", "bundle", "package/main.roc", "--output-dir", str(directory)], cwd=WORKSPACE, check=True, capture_output=True, text=True)
    archives = sorted(directory.glob("*.tar.zst"))
    assert len(archives) == 1, "roc bundle writes one archive"
    return archives[0].relative_to(WORKSPACE)


def check_transfer(workspace, values, subjects, common, version):
    # Use the shared workflow's actual handoff: complete assets, the existing
    # envelope under its fixed transfer-only name, and the build job attempt.
    with tempfile.TemporaryDirectory(prefix="sbom-transferred-", dir=os.environ["RUNNER_TEMP"]) as temporary:
        transferred = Path(temporary)
        for name in values["assets"].splitlines():
            target = transferred / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(workspace / name, target)
        evidence = transferred / "dist/sbom-evidence.json"
        evidence.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(values["evidence"], evidence)
        env = {**os.environ, **common, "PATH": "/nonexistent", "PYTHONPATH": "", "GITHUB_WORKSPACE": str(transferred),
               "GITHUB_RUN_ATTEMPT": str(int(values["run-attempt"]) + 1),
               "INPUT_PRODUCING_ATTEMPT": values["run-attempt"], "INPUT_VERSION": version,
               "INPUT_SUBJECTS": "\n".join(subjects), "INPUT_ASSETS": values["assets"]}
        def verify(expect=0):
            result = subprocess.run([sys.executable, str(VERIFY)], cwd=transferred, env=env, capture_output=True, text=True)
            assert result.returncode == expect, result.stdout + result.stderr
            return result
        verify()
        # Every transferred subject and rendering must still be those bytes;
        # attestation would be the next workflow step only after this succeeds.
        for name in values["assets"].splitlines():
            path = transferred / name
            original = path.read_bytes()
            path.write_bytes(original + b" ")
            assert "bytes differ" in verify(1).stderr
            path.write_bytes(original)
        print("Transferred source and sidecar bindings passed without candidate programs")


def main():
    workspace = WORKSPACE
    assert (workspace / "sbom/composition.json").is_file() and (workspace / "package/main.roc").is_file(), "copy examples/sbom-chain to the workspace root first"
    composition = json.loads((workspace / "sbom/composition.json").read_text())
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=workspace, text=True).strip()
    common = {"GITHUB_WORKSPACE": str(workspace), "GITHUB_SHA": commit, "GITHUB_SERVER_URL": "https://github.com", "GITHUB_REPOSITORY": os.environ.get("GITHUB_REPOSITORY", "lukewilliamboswell/roc-automation")}
    fetch_env = {**common, "INPUT_TARGET": "source", "INPUT_OUTPUT": "sbom/chain-imports.json"}

    # The supplier publishes an SBOM beside the locked file: it is fetched and bound.
    _, fetched = run(FETCH, fetch_env)
    assert (fetched["fetched"], fetched["missing"], fetched["unbindable"], fetched["stale"]) == ("1", "0", "0", "0"), fetched
    record = json.loads((workspace / "sbom/chain-imports.json").read_text())
    entry = record["imported_documents"][0]
    assert entry["url"] == CORE_SBOM and entry["subject"]["component"] == "blueprint-core" and entry["subject"]["version"] == "0.7.0"
    assert hashlib.sha256(entry["document"].encode()).hexdigest() == entry["sha256"]
    assert record["unavailable_sboms_stub"] == [] and record["unbindable"] == []

    # Re-fetching reproduces the recorded bytes, so the record is stable to commit.
    _, again = run(FETCH, fetch_env)
    assert again["fetched"] == "1" and json.loads((workspace / "sbom/chain-imports.json").read_text()) == record

    # A recorded document the supplier changed is never adopted silently.
    tampered = dict(record)
    tampered["imported_documents"] = [{**entry, "sha256": "0" * 64}]
    (workspace / "sbom/chain-imports-tampered.json").write_text(json.dumps(tampered))
    result, _ = run(FETCH, {**fetch_env, "INPUT_OUTPUT": "sbom/chain-imports-tampered.json"}, expect=1)
    assert "changed" in result.stderr and json.loads((workspace / "sbom/chain-imports-tampered.json").read_text()) == tampered

    # An opt-out for a dependency whose supplier publishes a sidecar is stale.
    stale = dict(composition)
    stale["unavailable_sboms"] = [{"component": "blueprint-core", "reason": "pretend none is published", "contact": "https://example.org/security"}]
    (workspace / "sbom/composition-stale.json").write_text(json.dumps(stale))
    result, values = run(FETCH, {**fetch_env, "INPUT_COMPOSITION": "sbom/composition-stale.json", "INPUT_OUTPUT": "sbom/chain-imports-stale.json"}, expect=1)
    assert "whose supplier now publishes a sidecar" in result.stderr and values["stale"] == "1"
    result, values = run(FETCH, {**fetch_env, "INPUT_COMPOSITION": "sbom/composition-stale.json", "INPUT_OUTPUT": "sbom/chain-imports-stale.json", "INPUT_STALE_OPT_OUTS": "warn"})
    assert values["stale"] == "1" and "::warning::" in result.stdout

    # Sidecars bound to the bundle's final bytes carry the supplier's graph under the import prefix.
    archive = bundle(workspace / "dist-chain")
    sidecar_env = {**common, "INPUT_FILES": str(archive), "INPUT_VERSION": "0.1.0", "INPUT_TARGET": "source", "INPUT_AUTHOR": "Organization: roc-automation contributors", "INPUT_IMPORTS": "sbom/chain-imports.json", "INPUT_SPDX_2_3": "true"}
    _, values = run(SIDECARS, sidecar_env)
    expected = [str(archive)] + [f"{archive}{suffix}" for suffix in (".cdx.json", ".sbom-manifest.json", ".spdx-2.3.json", ".spdx.json")]
    assert values["assets"].splitlines() == expected, values["assets"]
    platform = re.search(r'platform "https://github\.com/lukewilliamboswell/roc-blueprint/releases/download/([^/]+)/', (workspace / "Blueprint.roc").read_text())
    assert platform, "fixture must name a released Blueprint platform"
    blueprint_version = platform[1]
    expected_compiler, expected_profile = {
        "0.8.0": ("nightly-2026-10-21-5349569", "blueprint-spdx-3.0-v1"),
        "0.11.0": ("nightly-2026-10-28-bad769b", "blueprint-spdx-3.0-v2"),
        "0.12.0": ("nightly-2026-11-07-ad3a5d2", "blueprint-spdx-3.0-v2"),
        "0.13.0": ("nightly-2026-11-10-f7d1f19", "blueprint-spdx-3.0-v2"),
        "0.15.0-rc.1": ("nightly-2026-11-24-ff5e544", "blueprint-spdx-3.0-v2"),
        "0.15.0": ("nightly-2026-12-09-43f9ac8", "blueprint-spdx-3.0-v2"),
        "0.16.0": ("0.1.0", "blueprint-spdx-3.0-v2"),
    }[blueprint_version]
    tool = json.loads((ROOT / "actions/setup-blueprint/sbom-tools.json").read_text())[blueprint_version]
    complete_manifest = "complete-manifest" in tool["features"]
    assert values["compiler"] == expected_compiler and values["commit"] == commit
    digest = hashlib.sha256((workspace / archive).read_bytes()).hexdigest()
    spdx = json.loads((workspace / f"{archive}.spdx.json").read_text())
    subjects = [element for element in spdx["@graph"] if element.get("type") == "software_Package" and element["spdxId"].endswith("#Subject")]
    assert subjects and subjects[0]["verifiedUsing"][0]["hashValue"] == digest and subjects[0]["name"] == archive.name
    imported = [element["spdxId"].split("#", 1)[1] for element in spdx["@graph"] if element.get("type") == "software_Package" and "#blueprint-core-sbom-" in element["spdxId"]]
    assert "blueprint-core-sbom-Subject" in imported and len(imported) > 1, imported
    copied = [element for element in spdx["@graph"] if element.get("relationshipType") == "copiedTo"]
    assert copied and copied[0]["from"].endswith("#blueprint-core-sbom-Subject") and copied[0]["to"][0].endswith("#blueprint-core")
    cyclonedx = json.loads((workspace / f"{archive}.cdx.json").read_text())
    assert cyclonedx["metadata"]["component"]["hashes"][0]["content"] == digest
    listing = Path(values["digests"]).read_text().splitlines()
    assert len(listing) == 4 and all(line.split("  ", 1)[1] in expected[1:] for line in listing)
    manifest = json.loads((workspace / f"{archive}.sbom-manifest.json").read_text())
    assert manifest["profile"] == expected_profile
    assert manifest["subject"]["sha256"] == digest and manifest["subject"]["target"] == "source"
    manifest_files = {f"{archive.name}.spdx.json", f"{archive.name}.cdx.json"}
    if complete_manifest:
        manifest_files.add(f"{archive.name}.spdx-2.3.json")
    assert {entry["filename"] for entry in manifest["sidecars"]} == manifest_files
    # The archive, not the argument list, is the authority: its one member is a component.
    assert any(element.get("name") == "main.roc" and "archive-member" in json.dumps(element) for element in spdx["@graph"]), "bundle member missing from the SBOM"
    for line in listing:
        recorded, name = line.split("  ", 1)
        assert hashlib.sha256((workspace / name).read_bytes()).hexdigest() == recorded

    # Mixed deliverables use reviewed composition without attempting to list a
    # ZIP or PDF as tar. The archive alone adds measured archive members.
    mixed = bundle(workspace / "dist-chain-mixed")
    for name, content in (("examples.zip", b"PK fixture examples"), ("docs.zip", b"PK fixture docs"), ("manual.pdf", b"%PDF fixture manual")):
        (workspace / mixed.parent / name).write_bytes(content)
    files = [str(mixed), *(str(mixed.parent / name) for name in ("examples.zip", "docs.zip", "manual.pdf"))]
    _, mixed_values = run(SIDECARS, {**sidecar_env, "INPUT_FILES": "\n".join(files), "INPUT_VERSION": "0.0.1-dry-run"})
    mixed_evidence = json.loads(Path(mixed_values["evidence"]).read_text())
    assert len(mixed_evidence["subjects"]) == 4 and len(mixed_values["assets"].splitlines()) == 20
    assert len({entry["sha256"] for entry in mixed_evidence["subjects"]}) == 4
    assert mixed_evidence["subjects"][0]["inventory_sha256"] != mixed_evidence["subjects"][1]["inventory_sha256"]
    assert len({entry["inventory_sha256"] for entry in mixed_evidence["subjects"][1:]}) == 1
    check_transfer(workspace, mixed_values, files, common, "0.0.1-dry-run")

    # A sidecar left behind is stale: the second run refuses before the tool starts.
    result, _ = run(SIDECARS, sidecar_env, expect=1)
    assert "would be stale" in result.stderr

    # Without the supplier's SBOM and without a reviewed reason, inspect refuses and the action points at the fetch step.
    archive = bundle(workspace / "dist-chain")
    result, _ = run(SIDECARS, {**sidecar_env, "INPUT_IMPORTS": ""}, expect=1)
    assert "has no supplier SBOM" in result.stderr and "actions/fetch-dependency-sboms" in result.stderr
    assert sorted(path.name for path in (workspace / "dist-chain").iterdir()) == [archive.name]

    # A reviewed opt-out is accepted and becomes a visible incomplete scope.
    exempt = dict(composition)
    exempt["unavailable_sboms"] = [{"component": "blueprint-core", "reason": "Exercise the reviewed opt-out path", "contact": "https://example.org/security"}]
    (workspace / "sbom/composition-exempt.json").write_text(json.dumps(exempt))
    result, values = run(SIDECARS, {**sidecar_env, "INPUT_IMPORTS": "", "INPUT_COMPOSITION": "sbom/composition-exempt.json", "INPUT_SPDX_2_3": "false"})
    assert "unavailable: blueprint-core" in result.stdout and "incomplete: sbom:blueprint-core" in result.stdout
    default_suffixes = [".cdx.json", ".sbom-manifest.json", ".spdx.json"]
    if complete_manifest:
        default_suffixes.insert(2, ".spdx-2.3.json")
    assert values["assets"].splitlines() == [str(archive), *(f"{archive}{suffix}" for suffix in default_suffixes)]
    # The package-to-platform chain on every system: the native executable's
    # composition imports the supplier's source bundle SBOM bound to the locked
    # bytes, with the bundle's own `source` target kept, and the executable's
    # sidecars carry the supplier's graph under the import prefix.
    system = {"Linux": {"X64": "x86_64-linux", "ARM64": "aarch64-linux"}, "macOS": {"ARM64": "aarch64-darwin"}}[os.environ["RUNNER_OS"]][os.environ["RUNNER_ARCH"]]
    native_composition = f"sbom/composition-{system}.json"
    _, values = run(FETCH, {**common, "INPUT_TARGET": system, "INPUT_COMPOSITION": native_composition, "INPUT_OUTPUT": f"sbom/chain-imports-{system}.json"})
    assert values["fetched"] == "1" and values["missing"] == "0"
    recorded = json.loads((workspace / f"sbom/chain-imports-{system}.json").read_text())["imported_documents"][0]
    assert recorded["target"] == "source" and recorded["subject"]["component"] == "blueprint-core", recorded["target"]
    native = workspace / "dist-chain-native"
    if native.exists():
        shutil.rmtree(native)
    native.mkdir()
    subprocess.run(["roc", "build", "app/main.roc", f"--output={native}/hello"], cwd=WORKSPACE, check=True, capture_output=True, text=True)
    _, values = run(SIDECARS, {**common, "INPUT_FILES": f"{native.relative_to(workspace)}/hello", "INPUT_VERSION": "0.1.0", "INPUT_TARGET": system, "INPUT_AUTHOR": "Organization: roc-automation contributors", "INPUT_COMPOSITION": native_composition, "INPUT_IMPORTS": f"sbom/chain-imports-{system}.json"})
    spdx = json.loads((workspace / native / "hello.spdx.json").read_text())
    packages = [element for element in spdx["@graph"] if element.get("type") == "software_Package"]
    assert any(element["spdxId"].endswith("#blueprint-core-sbom-Subject") for element in packages), "supplier graph missing from the native SBOM"
    copied = [element for element in spdx["@graph"] if element.get("relationshipType") == "copiedTo"]
    assert copied and copied[0]["to"][0].endswith("#blueprint-core"), "no copiedTo binding in the native SBOM"
    assert "sbom:roc-stable" in json.dumps(spdx), "the reviewed compiler gap is missing"
    assert len(values["assets"].splitlines()) == 1 + len(default_suffixes), values["assets"]
    print("SBOM chain checks passed")


if __name__ == "__main__":
    main()
