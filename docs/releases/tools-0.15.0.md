# roc-automation tools 0.15.0

- `roc-policy` adds the `NoCrash` rule, which rejects `crash` expressions in a chosen scope so a package can keep its API recoverable. Findings are reported as `safety/crash` at the keyword, including inside match branches, private helpers, inline tests and string interpolation. Comments, string text and names such as `crash_count` do not match.

  ```roc
  { id: "project/no_crash", kind: NoCrash, include: ["package/**"] },
  ```

- Packages are now built, tested and checked daily on the latest versioned Roc release instead of the latest nightly. This applies to `actions/setup-roc`, `release-package.yml` and `release-compatibility.yml` when `roc-version` is empty, from the commit you pin. Use `latest-nightly`, or an exact tag, to test a nightly. To look for compiler bugs, you can add the [optional nightly check](https://lukewilliamboswell.github.io/roc-automation/release-compatibility.html#check-the-latest-nightly).

  The tracking issue is now titled `The latest release fails on the latest Roc version`. Close any open issue with the earlier title when you update the pin, because later runs no longer find it.
- Names that said "nightly" now say what they hold. Rename these when you update the pin; the old names are gone:

  | Earlier name | New name |
  | --- | --- |
  | `actions/setup-roc-nightly`, input `nightly-tag` | `actions/setup-roc`, input `version` |
  | `actions/nightly-report` | `actions/compatibility-report` |
  | `nightly-compatibility.yml` workflow | `release-compatibility.yml` |
  | Input `nightly-tag` of the shared workflows, `actions/release-compatibility` and the report action | `roc-version` |
  | Output `nightly` of `release-package.yml` and `actions/release-compatibility` | `roc-version` |
  | Release asset `nightly-report-<system>` | `compatibility-report-<system>` |

  The status dashboard asks a repository to adopt the shared check until its caller names `release-compatibility.yml`.
- `actions/setup-blueprint` and `actions/sbom-sidecars` record digests for Blueprint 0.16.0 only. Move `Blueprint.roc` to 0.16.0 in the change that updates the pin.
- The `blueprint-core-version` input of `release-compatibility.yml` and `actions/release-compatibility` is removed. Delete it when you update the pin.
- The published utilities are built with Roc 0.1.0 and Blueprint 0.16.0. The package starter pins the same versions for its tooling.
