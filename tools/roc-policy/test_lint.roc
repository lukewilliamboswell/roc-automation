app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/ImportScope
import src/Lint

main! = |_| Ok({})

no_crash = {
	id: "no_crash",
	kind: NoCrash,
	name: "roc",
	value: "",
	action: "",
	input: "",
	require_present: True,
	pattern: "",
	replacement: "",
	entrypoints: [],
	prefixes: [],
	allow: [],
	include_associated: True,
	require_module: False,
	channels: [Comments, Identifiers, Prose],
	accepted_words: [],
	accepted_identifiers: [],
	corrections: [],
	include: ["package/**"],
	exclude: [],
	level: Error,
	require_match: True,
	origin: "test",
	trace: ["test"],
}

issues = |path, source| match Lint.parse_roc(source.to_utf8()) {
	Err(problem) => [problem]
	Ok(parsed) => Lint.check_parsed_rule(path, parsed, ImportScope.extract(parsed), no_crash, False)
}

## The source text each finding covers, in reported order.
spans = |source| issues("package/Thing.roc", source).map(|found| (found.rule, found.start, Str.from_utf8_lossy(source.to_utf8().sublist({ start: found.start, len: found.end - found.start }))))

expect spans("x = crash \"bad\"") == [("safety/crash", 4, "crash")]
expect spans("x = match y {\n\tOk(v) => v\n\tErr(_) => crash \"bad weight\"\n}").map(|(_, start, word)| (start, word)) == [(37, "crash")]
expect spans("x = y ?? crash \"bad\"").len() == 1
expect spans("x = if (y) 1 else crash \"bad\"").len() == 1
expect spans("x = |y| {\n\tz = (y, { a: [crash \"one\"] })\n\tcrash \"two\"\n}").len() == 2

# The keyword and its message may sit on different lines.
expect spans("x =\n\tcrash\n\t\t\"bad\"").map(|(_, start, word)| (start, word)) == [(5, "crash")]
expect spans("x = {\n\tcrash # why\n\t\t\"bad\"\n}").len() == 1

# Interpolated expressions are code, in both string forms and when nested.
expect spans("x = \"value \${crash \"bad\"} end\"").map(|(_, start, word)| (start, word)) == [(13, "crash")]
expect spans("x = \"a \${f(\"b \${crash \"bad\"}\")}\"").len() == 1
expect spans("x =\n\t\\\\a \${crash \"bad\"} b").len() == 1

# Associated methods and top-level expectations are checked too.
expect spans("Thing := [].{\n\trun = |_| crash \"bad\"\n}\n\nexpect {\n\tcrash \"bad\"\n}").len() == 2

# Comments, literal text and longer names are not crash expressions.
expect spans("## crash \"doc\"\n# crash \"note\"\nx = \"crash now\" # crash").is_empty()
expect spans("x =\n\t\\\\crash \"text\"").is_empty()
expect spans("crash_count = 1\non_crash = crash_count\nCrash := [Crashed]").is_empty()

# Prose files are not eligible for NoCrash.
expect !Lint.eligible_non_roc(no_crash)

# An incomplete parse is reported as incomplete, never as clean.
expect issues("package/Thing.roc", "x = crash").map(|found| found.rule) == ["syntax/incomplete"]
