# roc-automation tools 0.15.0

- `roc-policy` adds the `NoCrash` rule, which rejects `crash` expressions in a chosen scope so a package can keep its API recoverable. Findings are reported as `safety/crash` at the keyword, including inside match branches, private helpers, inline tests and string interpolation. Comments, string text and names such as `crash_count` do not match.

  ```roc
  { id: "project/no_crash", kind: NoCrash, include: ["package/**"] },
  ```

- `actions/setup-blueprint` and `actions/sbom-sidecars` accept Blueprint 0.16.0, so a repository that moves to it no longer supplies its own digests. Update the action's full commit SHA along with the platform URL in `Blueprint.roc`.
- The published utilities are built with Roc 0.1.0 and Blueprint 0.16.0. The package starter pins the same versions for its tooling.
