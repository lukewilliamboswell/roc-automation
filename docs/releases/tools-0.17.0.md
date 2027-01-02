# roc-automation tools 0.17.0

This release upgrades Blueprint support to 0.17.0, shares Blueprint artifact caches across workflows, and adds declarative GitHub Actions workflow pin checks to `roc-policy`.

## What changed

- Upgraded Blueprint support, lockfiles, SBOM tool records (`blueprint-sbom-0.17.0`), examples, and tests to `roc-blueprint` 0.17.0, dropping 0.16.0 records.
- `actions/setup-blueprint` now reads reviewed `blueprint` digests from `Blueprint.lock` (format 2.2) and omits `GITHUB_WORKFLOW` from `blueprint-artifacts-v1` cache keys (#192) so `CI`, `Release`, and `Documentation` reuse one verified cache per `(system, version, cache-workload, installer, lock)`.
- `roc-policy` adds three opt-in schema 2 workflow pin rules (#210) for `.yml` and `.yaml` files:
  - `WorkflowActionPin` (`workflow/action-pin`): checks step and reusable-workflow `uses:` refs against a declared commit SHA or tag from `Blueprint.roc`.
  - `WorkflowInputPin` (`workflow/input-pin`): checks `with.<input>` values for a named action or workflow, resolving literal `${{ env.KEY }}` references in scope and flagging missing inputs unless `require_present: False`.
  - `WorkflowEnvPin` (`workflow/env-pin`): checks workflow, job, and step `env:` keys against `Blueprint.roc` constants.
  - Parsed with `roc-parser` 10.0.0's `Yaml` module; invalid or unsupported YAML (tabs, unterminated quotes, duplicate keys, anchors, aliases, tags, directives, and multi-document streams) fails closed with `workflow/incomplete` (exit 2).
- Replaced duplicate private implementations across `tools/` and `scripts/` with Roc built-ins and mature pure Roc packages:
  - Replaced both hand-rolled `Sha256.roc` modules in `roc-docs` and `roc-policy` with Roc 0.1.0's built-in `Crypto.SHA256`.
  - Replaced bit-by-bit CRC-32 in `tools/roc-docs/Png.roc` with `niclas-ahden/roc-crc32` 2.0.1.
  - Replaced hand-rolled semver parsing in `ReleasePackage.roc` and `PublishRelease.roc` with `Karakatiza666/roc-semver` 0.2.1.
  - Replaced hand-rolled app/package header parsing and splicing in `AppHeader.roc` and `Pins.roc` with `Karakatiza666/roc-app-header` 0.2.0.
  - Replaced hand-rolled YAML parsing in `Settings.roc` and `DownstreamStatus.roc` with `roc-parser` 10.0.0's `Yaml` module, and replaced OS-specific `date` subprocess calls in `scripts/downstream_status.roc` with `basic-cli`'s `Utc`.
  - Replaced hand-rolled CLI option parsers in `roc-policy` (`Options.roc`), `roc-docs` (`BuildOptions.roc`, `main.roc`), and `scripts/` (`Settings.roc`, `ReleaseNotes.roc`, `CompilerContracts.roc`, `release_package.roc`) with `lukewilliamboswell/weaver` 0.11.0.
- Added the `Prefer mature pure Roc packages` principle to `docs/overview.adoc`, `docs/contributing.adoc`, and `AGENTS.md`, and updated manual chapters (`docs/policy.adoc`, `docs/testing.adoc`, `docs/optional-workflows.adoc`, `docs/documentation.adoc`, `docs/actions.adoc`, `docs/pure-package.adoc`, `docs/environment.adoc`, `docs/maintenance.adoc`, `docs/maintain-roc-docs.adoc`), `README.md`, and starter examples to remove stale references and align Roc snippets with the style and writing guidelines.

## Upgrade

Install Blueprint 0.17.0, update the platform URL in `Blueprint.roc`, and record its executable hashes in `Blueprint.lock`:

```sh
blueprint update blueprint
blueprint check
```

List every runner system your CI uses in `Systems` before updating the lock (the default list omits `x86_64-windows`).

To check workflow pins locally with `roc-policy`, add `.github/workflows` to `roots` and declare `WorkflowActionPin`, `WorkflowInputPin`, or `WorkflowEnvPin` rules referencing constants in `Blueprint.roc`:

```roc
tooling = {
	compiler: "0.1.0",
	zig: "0.16.0",
	automation_sha: "REVIEWED_FULL_SHA",
}

repository_policy = {
	schema_version: 2,
	roots: ["package", ".github/workflows"],
	rules: [
		{ id: "workflow/automation", kind: WorkflowActionPin, include: [".github/workflows/*.yml"], action: "lukewilliamboswell/roc-automation", value: tooling.automation_sha },
		{ id: "workflow/zig", kind: WorkflowInputPin, include: [".github/workflows/*.yml"], action: "mlugg/setup-zig", input: "version", value: tooling.zig },
		{ id: "workflow/compiler-env", kind: WorkflowEnvPin, include: [".github/workflows/*.yml"], name: "ROC_RELEASE_VERSION", value: tooling.compiler },
	],
}
```

The published utilities are built with Roc 0.1.0 and Blueprint 0.17.0.
