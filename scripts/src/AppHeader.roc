import header.Header

## Admit the canonical application header subset used by published examples,
## backed by `roc-app-header`. Comments and string contents never become fields.
## Unsupported or ambiguous header syntax fails closed; the compiler still
## checks the application itself. An application names at most one platform:
## the compiler supplies a default platform to an application that names none.
AppHeader := [].{
	valid : Str, List(Str) -> Bool
	valid = |source, dependencies|
		match Header.parse(source) {
			Ok(parsed) if parsed.kind() == App => {
				entries = parsed.entries()
				names = entries.map(|entry| entry.name)
				unique_names = Set.from_list(names).len() == names.len()
				platforms = entries.count_if(|entry| entry.is_platform)
				no_roc_pin = !names.contains("roc")
				all_plain = entries.all(|entry| plain_value(entry.value))
				has_dependency = entries.any(|entry| dependencies.contains(entry.value))
				unique_names and platforms <= 1 and no_roc_pin and all_plain and has_dependency
			}
			_ => Bool.False
		}

	## Every `name: "source"` field of an app or package header, in order, with
	## whether it is the platform. Fails closed on anything the header parser
	## rejects.
	fields : Str -> Try(List({ name : Str, source : Str, is_platform : Bool }), [Invalid])
	fields = |source|
		match Header.parse(source) {
			Ok(parsed) =>
				match parsed.kind() {
					App | Package =>
						if parsed.entries().all(|entry| plain_value(entry.value)) {
							Ok(parsed.entries().map(|entry| { name: entry.name, source: entry.value, is_platform: entry.is_platform }))
						} else {
							Err(Invalid)
						}
					Platform(_) => Err(Invalid)
				}
			Err(_) => Err(Invalid)
		}

	## Whether a header declares a `roc` compiler pin.
	has_roc_pin : Str -> Bool
	has_roc_pin = |source| (fields(source) ?? []).any(|field| field.name == "roc")

	## Whether `source` is an application: a `.roc` file under examples/
	## without an `app` header is a module the examples share.
	is_app : Str -> Bool
	is_app = |source|
		match Header.parse(source) {
			Ok(parsed) => parsed.kind() == App
			Err(_) => Bool.False
		}

	## The field whose declared source is `declared`, such as the shorthand an
	## example gives the package at `../package/main.roc`.
	shorthand_of : Str, Str -> Try(Str, [MissingDependency(Str), DuplicateDependency(Str), Invalid])
	shorthand_of = |source, declared| {
		declared_fields = fields(source)?
		match List.keep_if(declared_fields, |field| field.source == declared) {
			[field] => Ok(field.name)
			[] => Err(MissingDependency(declared))
			_ => Err(DuplicateDependency(declared))
		}
	}

	## The same source with the field `shorthand`, currently `declared`,
	## pointing at `replacement`; a platform field keeps its `platform`
	## keyword. Nothing else changes: only the value span inside the header is
	## spliced, so preceding comments and body text remain untouched.
	with_dependency : Str, Str, Str, Str -> Try(Str, [UnformattedDependency(Str)])
	with_dependency = |source, shorthand, declared, replacement|
		match Header.parse(source) {
			Ok(parsed) =>
				match parsed.entries().keep_if(|entry| entry.name == shorthand and entry.value == declared) {
					[_] => Header.set_value(source, shorthand, replacement).map_err(|_| UnformattedDependency(shorthand))
					_ => Err(UnformattedDependency(shorthand))
				}
			Err(_) => Err(UnformattedDependency(shorthand))
		}
}

plain_value : Str -> Bool
plain_value = |value| Str.to_utf8(value).all(|byte| byte >= 32 and byte != '\\')

url = "https://github.com/o/pkg/releases/download/1.0.0/hash.tar.zst"
expect AppHeader.valid("app [main!] { pf: platform \"${url}\" }", [url])
expect AppHeader.valid("# header comment\napp [main!, other] {\n# ignored } \"bogus\"\n cli: platform \"third-party\", pkg: \"${url}\",\n}", [url])
expect !AppHeader.valid("app [main!] { # \"${url}\"\n pf: platform \"other\" }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"other\" }\nvalue = \"${url}\"", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"${url}\", roc\n:\n\"nightly-x\" }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"${url}\", pf: \"other\" }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"other\", ignored: [\"${url}\"] }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"${url}\"", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"other\", pkg: \"${url}\" extra }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"other\", pkg: \"${url}\" roc: \"nightly\" }", [url])
expect AppHeader.valid("app [main!] { time: \"${url}\" }", [url])
expect !AppHeader.valid("app [main!] { pf: platform \"${url}\", other: platform \"second\" }", [url])

example = "app [main!] {\n\tansi: \"../package/main.roc\",\n\tpf: platform \"https://example.com/cli.tar.zst\",\n}\n\nmain! = |_| { ansi: \"../package/main.roc\" }\n"

expect AppHeader.fields(example) == Ok([{ name: "ansi", source: "../package/main.roc", is_platform: Bool.False }, { name: "pf", source: "https://example.com/cli.tar.zst", is_platform: Bool.True }])
expect AppHeader.fields("package [A, B] { roc: \"nightly-1\" }\n") == Ok([{ name: "roc", source: "nightly-1", is_platform: Bool.False }])
expect AppHeader.fields("Files := [].{\n\tpin = { roc: \"nightly\" }\n}\n").is_err()
expect AppHeader.is_app(example) and AppHeader.is_app("# comment\napp [main!] { pf: platform \"x\" }\n")
expect !AppHeader.is_app("## Shared by the examples.\nRender := [].{\n\tto_json = |x| x\n}\n") and !AppHeader.is_app("package [A] {}\n")
expect AppHeader.has_roc_pin("app [main!] { ansi: \"../package/main.roc\", roc: \"nightly-2026-10-09-258ab27\" }\n")
expect !AppHeader.has_roc_pin(example) and !AppHeader.has_roc_pin("app [main!] { heroc: \"https://example.com/roc: x.tar.zst\" }\n")
expect AppHeader.shorthand_of(example, "../package/main.roc") == Ok("ansi")
expect AppHeader.shorthand_of(example, "../other/main.roc") == Err(MissingDependency("../other/main.roc"))
expect AppHeader.shorthand_of("app [main!] { a: \"x\", b: \"x\", pf: platform \"p\" }", "x") == Err(DuplicateDependency("x"))
expect AppHeader.with_dependency(example, "ansi", "../package/main.roc", "https://example.com/abc.tar.zst") == Ok("app [main!] {\n\tansi: \"https://example.com/abc.tar.zst\",\n\tpf: platform \"https://example.com/cli.tar.zst\",\n}\n\nmain! = |_| { ansi: \"../package/main.roc\" }\n")
expect AppHeader.with_dependency("app [main!] { ansi : \"../package/main.roc\" }\n", "ansi", "../package/main.roc", "x") == Ok("app [main!] { ansi : \"x\" }\n")
expect AppHeader.with_dependency("# ansi: \"x\"\napp [main!] { ansi: \"x\" }\n", "ansi", "x", "y") == Ok("# ansi: \"x\"\napp [main!] { ansi: \"y\" }\n")
expect AppHeader.with_dependency("app [main!] {\n\tpf: platform \"../../platform/main.roc\",\n}\n", "pf", "../../platform/main.roc", "https://example.com/abc.tar.zst") == Ok("app [main!] {\n\tpf: platform \"https://example.com/abc.tar.zst\",\n}\n")
expect AppHeader.with_dependency("app [main!] { pf : platform \"../platform/main.roc\" }\n", "pf", "../platform/main.roc", "x") == Ok("app [main!] { pf : platform \"x\" }\n")
expect AppHeader.with_dependency("app [main!] { ansi: \"other\" }\n", "ansi", "../package/main.roc", "x") == Err(UnformattedDependency("ansi"))
expect AppHeader.with_dependency("app [main!] { ansi: \"x\", ansi: \"x\" }\n", "ansi", "x", "y") == Err(UnformattedDependency("ansi"))
