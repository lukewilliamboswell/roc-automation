# roc-automation tools 0.15.0

- `roc-policy` adds the `NoCrash` rule, which rejects `crash` expressions in a chosen scope so a package can keep its API recoverable. Findings are reported as `safety/crash` at the keyword, including inside match branches, private helpers, inline tests and string interpolation. Comments, string text and names such as `crash_count` do not match.

  ```roc
  { id: "project/no_crash", kind: NoCrash, include: ["package/**"] },
  ```

- Packages are now built, tested and checked daily on the latest versioned Roc release instead of the latest nightly. This applies to `actions/setup-roc-nightly`, `release-package.yml` and `nightly-compatibility.yml` when `nightly-tag` is empty, from the commit you pin. Use `latest-nightly`, or an exact tag, to test a nightly. To look for compiler bugs, you can add the [optional nightly check](https://lukewilliamboswell.github.io/roc-automation/nightly-compatibility.html#check-the-latest-nightly).

  The tracking issue is now titled `The latest release fails on the latest Roc version`. Close any open issue with the earlier title when you update the pin, because later runs no longer find it.
- `actions/setup-blueprint` and `actions/sbom-sidecars` accept Blueprint 0.16.0, so a repository that moves to it no longer supplies its own digests. Update the action's full commit SHA along with the platform URL in `Blueprint.roc`.
- Blueprint 0.12.0 is no longer supported, and the `blueprint-core-version` input of `nightly-compatibility.yml` and `actions/release-compatibility` is removed. Move to Blueprint 0.16.0 and delete that input before you update the pin.
- The published utilities are built with Roc 0.1.0 and Blueprint 0.16.0. The package starter pins the same versions for its tooling.
