# roc-automation tools 0.14.0

- All published utilities (`release-package`, `release-compatibility`, `roc-policy`, and `roc-docs`) build on Roc 0.1.0 and Blueprint 0.15.0, and ship tested Windows x64 (`x86_64-windows`) binaries alongside Linux and macOS targets.
- `release-package` adds `render-notes` to render reviewed release-note templates without assembling archives, and `check-compiler-contracts` to check declared compiler pins and compatibility expectations.
- `roc-policy` adds `check-pins` to audit pinned workflow action SHAs and compiler declarations, and handles Windows paths natively.
- `roc-docs` upgrades to `roc-pdf 0.4.0` with embedded `Inter-BoldItalic` support for combined bold and italic spans, adds `--repository-url` (exposed as `repository-url` in `actions/build-docs`) for a header link back to the source repository, and refreshes the HTML theme, PDF layout, and Mermaid diagrams with a warm eucalyptus-and-paper palette.
- Shared workflows and actions add `actions/fetch-build-inputs` for verified native host inputs, `actions/restore-release-docs` for verified archived release documentation mounts, artifact-bound schema v3 SBOM sidecars in `actions/publish-build-inputs`, platform build/test matrix planning in `release-package.yml`, and verified SLSA provenance bundles (`tools-<version>.provenance.jsonl`) on tool releases.
- Setup and compatibility helpers add Blueprint 0.15.0 support, bounded transient download retries, incremental hardened tar inspection for `setup-roc-nightly`, and candidate RC or source-build sweeps in `tools/downstream-regressions`.
