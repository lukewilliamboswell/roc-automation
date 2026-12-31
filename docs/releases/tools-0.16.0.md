# roc-automation tools 0.16.0

`roc-policy` adds 14 new syntax-aware rule kinds, extends `ForbiddenImport` and `PublicDocs`, removes legacy schema 1 and `roc-package` version 1, and ships `roc-package` version 2 with default checks enabled out of the box.

## What changed

- **New `roc-policy` rules (#193–#207):**
  - `NoDebug` (`debug/dbg`), `NoPlaceholders` (`safety/placeholder`, separate from `NoCrash`), `CrashMessageFormat` (`safety/crash-message`, optional `require_module`)
  - `ExpectDocs` (`documentation/missing-expect-doc`), `TautologicalExpect` (`tests/tautological-expect`)
  - `ForbiddenImport` (`pattern` option via `ImportGlob`), `ForbiddenFileImport` (`architecture/import-boundary`), `ForbiddenReference` (`architecture/forbidden-reference`, alias and `exposing`-aware)
  - `NoDiscardedEffects` (`errors/discarded-effect`, alias-aware `allow`), `NoStrError` (`errors/str-error`), `NoGenericOptional` (`types/generic-optional`)
  - `RequireTopLevelAnnotation` (`types/missing-annotation`, optional `include_associated`), `BoolFunctionPrefix` (`naming/bool-prefix`, `prefixes` and `allow`)
  - `UnusedDeclaration` (`code/unused-declaration`), `UnusedImport` (`code/unused-import`, including `exposing` and `FileImport`)
  - `PublicDocs` (`entrypoints` option) derives `<dir>/Module.roc` files from `package` headers, applies file-scoped overrides to derived modules, reports `documentation/incomplete` for unresolved exposures, and updates `explain-config --path` accordingly.
- **New default profile (`roc-package` version 2):**
  - `Error`: `public_docs`, `spelling`, `no_debug`, `no_placeholders`, `tautological_expect`, `no_discarded_effects` (`allow: ["Stderr.line!"]`)
  - `Warning`: `unused_import`, `unused_declaration`, `require_top_level_annotation` (`include_associated: True`), `no_str_error`, `no_generic_optional`, `crash_message_format` (`require_module: False`)
  - All profile rules set `require_match: False`. `NoCrash`, `ExpectDocs`, `BoolFunctionPrefix`, and repository-specific rules remain opt-in.
- **Breaking cleanup:** schema 1 (`schema_version: 1`) and embedded profile `roc-package` version 1 are removed and fail closed.

## Upgrade

Update `repository_policy` in `Blueprint.roc` to `schema_version: 2` and `version: 2` for `roc-package`:

```roc
repository_policy = {
	schema_version: 2,
	roots: ["package", "docs"],
	profiles: [{ name: "base", builtin: "roc-package", version: 2 }],
}
```

Confirm the available profile and effective configuration after installing `tools-0.16.0`:

```sh
roc-policy list-profiles
roc-policy check --root .
```

The published utilities are built with Roc 0.1.0 and Blueprint 0.16.0.
