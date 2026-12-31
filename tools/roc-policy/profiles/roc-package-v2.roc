# Immutable version 2 of the embedded roc-package profile.
# Error rules catch high-signal bugs and missing public docs/spelling.
# Warning rules encourage Roc package conventions without blocking adoption.
# Every rule sets require_match: False so missing directories are tolerated.
profile = {
	schema_version: 2,
	rules: [
		{
			id: "public_docs",
			kind: PublicDocs,
			include: ["package/**/*.roc"],
			require_match: False,
			level: Error,
		},
		{
			id: "spelling",
			kind: Spelling,
			include: ["**/*.roc", "**/*.md", "**/*.markdown", "**/*.adoc", "**/*.txt", "**/*.rst"],
			channels: [Comments, Identifiers, Prose],
			require_match: False,
			level: Error,
		},
		{
			id: "no_debug",
			kind: NoDebug,
			include: ["package/**/*.roc", "platform/**/*.roc"],
			require_match: False,
			level: Error,
		},
		{
			id: "no_placeholders",
			kind: NoPlaceholders,
			include: ["package/**/*.roc", "platform/**/*.roc"],
			require_match: False,
			level: Error,
		},
		{
			id: "tautological_expect",
			kind: TautologicalExpect,
			include: ["package/**/*.roc", "tests/**/*.roc"],
			require_match: False,
			level: Error,
		},
		{
			id: "no_discarded_effects",
			kind: NoDiscardedEffects,
			include: ["package/**/*.roc", "scripts/**/*.roc"],
			allow: ["Stderr.line!"],
			require_match: False,
			level: Error,
		},
		{
			id: "unused_import",
			kind: UnusedImport,
			include: ["package/**/*.roc"],
			require_match: False,
			level: Warning,
		},
		{
			id: "unused_declaration",
			kind: UnusedDeclaration,
			include: ["package/**/*.roc"],
			require_match: False,
			level: Warning,
		},
		{
			id: "require_top_level_annotation",
			kind: RequireTopLevelAnnotation,
			include: ["package/**/*.roc"],
			include_associated: True,
			require_match: False,
			level: Warning,
		},
		{
			id: "no_str_error",
			kind: NoStrError,
			include: ["package/**/*.roc"],
			require_match: False,
			level: Warning,
		},
		{
			id: "no_generic_optional",
			kind: NoGenericOptional,
			include: ["package/**/*.roc"],
			require_match: False,
			level: Warning,
		},
		{
			id: "crash_message_format",
			kind: CrashMessageFormat,
			include: ["package/**/*.roc"],
			require_module: False,
			require_match: False,
			level: Warning,
		},
	],
}
