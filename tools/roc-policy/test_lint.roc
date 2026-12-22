app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/7.0.0/AQYo9jyEyvvZDqbburZzjF2v1H2Ei1PSsipXYeQypWyh.tar.zst",
}
import src/Lint
main! = |_| Ok({})

no_crash = { kind: NoCrash, scope: "package", name: "roc", value: "", channels: [Comments, Identifiers, Prose], allow: [], accepted_identifiers: [], words: [] }

issues = |path, source| Lint.check(path, source.to_utf8(), [no_crash])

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

# Files outside the scope and prose files are untouched.
expect issues("app/Main.roc", "x = crash \"bad\"").is_empty()
expect issues("package2/Main.roc", "x = crash \"bad\"").is_empty()
expect issues("package/README.md", "x = crash \"bad\"").is_empty()
expect issues("package/nested/deep/Thing.roc", "x = crash \"bad\"").len() == 1

# An incomplete parse is reported as incomplete, never as clean.
expect issues("package/Thing.roc", "x = crash").map(|found| found.rule) == ["syntax/incomplete"]
