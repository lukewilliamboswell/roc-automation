# roc-automation tools 0.13.0

- `release-package` can assemble a release from prebuilt platform profiles. It verifies each archive against its declared source and preserves the verified archives. The examples ZIP depends on the canonical profile so consumers test each profile on its supported targets.
- Projects that build documentation and release notes in their own workflow can assemble only the bundles and examples ZIP with `--bundles-and-examples-only`.
