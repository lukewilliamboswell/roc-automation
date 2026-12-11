## The compiler a script is written for, read from text without running one.
Pins := [].{

	## The release tag that the text of `Blueprint.roc` names as `roc-stable`.
	## Recognizes both Nix `Command("roc-stable", "nix#rocpkgs.<tag>")` /
	## `Command("roc-stable", "rocpkgs.<tag>")` and `Fetch` / `Program` with
	## `Recipes.roc_nightly("<tag>")`, `Recipes.roc_release("<version>")`, or
	## official Roc release/nightly download URLs.
	stable_tag : Str -> Try(Str, [NoStableCompiler])
	stable_tag = |blueprint| {
		tokens = tokenize(Str.to_utf8(blueprint), [], [])
		match collect_stable_tags(tokens, []) {
			Ok([only]) => Ok(only)
			_ => Err(NoStableCompiler)
		}
	}

	## Whether `source` is an application, which has an `app` header.
	is_app : Str -> Bool
	is_app = |source| header(Str.split_on(source, "\n")) != ""

	## The release named by the `roc` field of an app header.
	roc_pin : Str -> Try(Str, [NoPin])
	roc_pin = |source| {
		fields = match Str.split_first(header(Str.split_on(source, "\n")), "{") {
			Ok({ after, .. }) => Str.split_on(after, ",")
			Err(_) => []
		}
		match fields.keep_oks(|field| Str.split_first(field, ":")).keep_if(|field| field.before.trim() == "roc") {
			[{ after, .. }] =>
				match Str.split_on(after.trim(), "\"") {
					["", tag, ""] => Ok(tag)
					_ => Err(NoPin)
				}
			_ => Err(NoPin)
		}
	}
}

Token : [Word(Str), Text(Str), Mark(U8)]

tokenize : List(U8), List(U8), List(Token) -> List(Token)
tokenize = |bytes, word, tokens|
	match bytes {
		[] => if (word.is_empty()) tokens else tokens.append(Word(Str.from_utf8_lossy(word)))
		[byte, .. as rest] if (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '_' =>
			tokenize(rest, word.append(byte), tokens)
		_ if !word.is_empty() => tokenize(bytes, [], tokens.append(Word(Str.from_utf8_lossy(word))))
		['#', .. as rest] => skip_comment(rest, tokens)
		['"', .. as rest] => read_string(rest, [], tokens)
		[byte, .. as rest] if ['(', ')', ',', '.'].contains(byte) => tokenize(rest, [], tokens.append(Mark(byte)))
		[_, .. as rest] => tokenize(rest, [], tokens)
	}

skip_comment : List(U8), List(Token) -> List(Token)
skip_comment = |bytes, tokens|
	match bytes {
		[] => tokens
		[10, .. as rest] => tokenize(rest, [], tokens)
		[_, .. as rest] => skip_comment(rest, tokens)
	}

read_string : List(U8), List(U8), List(Token) -> List(Token)
read_string = |bytes, value, tokens|
	match bytes {
		[] => tokens
		['\\', escaped, .. as rest] => read_string(rest, value.append(escaped), tokens)
		['"', .. as rest] => tokenize(rest, [], tokens.append(Text(Str.from_utf8_lossy(value))))
		[byte, .. as rest] => read_string(rest, value.append(byte), tokens)
	}

collect_stable_tags : List(Token), List(Str) -> Try(List(Str), [NoStableCompiler])
collect_stable_tags = |tokens, found|
	match tokens {
		[] => Ok(found)
		[Word("Command"), Mark('('), Text("roc-stable"), Mark(','), Text(target), Mark(')'), .. as rest] =>
			match command_tag(target) {
				Ok(tag) => collect_stable_tags(rest, add_unique(found, tag))
				Err(_) => Err(NoStableCompiler)
			}
		[Word("Command"), Mark('('), Text("roc-stable"), ..] => Err(NoStableCompiler)
		[Word(kind), Mark('('), Text("roc-stable"), Mark(','), .. as rest] if kind == "Fetch" or kind == "Program" =>
			match parse_recipe_tag(rest) {
				Ok((tag, after)) => collect_stable_tags(after, add_unique(found, tag))
				Err(_) => Err(NoStableCompiler)
			}
		[Word(kind), Mark('('), Text("roc-stable"), ..] if kind == "Fetch" or kind == "Program" => Err(NoStableCompiler)
		[_, .. as rest] => collect_stable_tags(rest, found)
	}

add_unique : List(Str), Str -> List(Str)
add_unique = |items, value| if (items.contains(value)) items else items.append(value)

command_tag : Str -> Try(Str, [NoStableCompiler])
command_tag = |target| {
	tag = if target.starts_with("nix#rocpkgs.") {
		Str.from_utf8_lossy(target.to_utf8().drop_first(12))
	} else if target.starts_with("rocpkgs.") {
		Str.from_utf8_lossy(target.to_utf8().drop_first(8))
	} else {
		""
	}
	if (valid_tag(tag)) Ok(tag) else Err(NoStableCompiler)
}

parse_recipe_tag : List(Token) -> Try((Str, List(Token)), [NoStableCompiler])
parse_recipe_tag = |tokens|
	match tokens {
		[Word(_), Mark('.'), Word(recipe), Mark('('), Text(arg), Mark(')'), Mark(')'), .. as rest] if recipe == "roc_nightly" or recipe == "roc_release" =>
			if (valid_tag(arg)) Ok((arg, rest)) else Err(NoStableCompiler)
		[Word(_), Mark('.'), Word(recipe), Mark('('), Text(arg), Mark(')'), Mark(','), Mark(')'), .. as rest] if recipe == "roc_nightly" or recipe == "roc_release" =>
			if (valid_tag(arg)) Ok((arg, rest)) else Err(NoStableCompiler)
		[Word(recipe), Mark('('), Text(arg), Mark(')'), Mark(')'), .. as rest] if recipe == "roc_nightly" or recipe == "roc_release" =>
			if (valid_tag(arg)) Ok((arg, rest)) else Err(NoStableCompiler)
		[Word(recipe), Mark('('), Text(arg), Mark(')'), Mark(','), Mark(')'), .. as rest] if recipe == "roc_nightly" or recipe == "roc_release" =>
			if (valid_tag(arg)) Ok((arg, rest)) else Err(NoStableCompiler)
		[Word(_), Mark('.'), Word(_), Mark('('), Text(url), Mark(')'), Mark(')'), .. as rest] =>
			match tag_from_url(url) {
				Ok(tag) => Ok((tag, rest))
				Err(_) => Err(NoStableCompiler)
			}
		[Word(_), Mark('.'), Word(_), Mark('('), Text(url), Mark(')'), Mark(','), Mark(')'), .. as rest] =>
			match tag_from_url(url) {
				Ok(tag) => Ok((tag, rest))
				Err(_) => Err(NoStableCompiler)
			}
		[Text(url), Mark(')'), .. as rest] =>
			match tag_from_url(url) {
				Ok(tag) => Ok((tag, rest))
				Err(_) => Err(NoStableCompiler)
			}
		_ => Err(NoStableCompiler)
	}

tag_from_url : Str -> Try(Str, [NoStableCompiler])
tag_from_url = |url| {
	nightlies = "https://github.com/roc-lang/nightlies/releases/download/"
	releases = "https://github.com/roc-lang/roc/releases/download/"
	rest = if url.starts_with(nightlies) {
		Str.from_utf8_lossy(url.to_utf8().drop_first(nightlies.to_utf8().len()))
	} else if url.starts_with(releases) {
		Str.from_utf8_lossy(url.to_utf8().drop_first(releases.to_utf8().len()))
	} else {
		""
	}
	tag = rest.split_on("/").first() ?? ""
	if (valid_tag(tag)) Ok(tag) else Err(NoStableCompiler)
}

valid_tag : Str -> Bool
valid_tag = |tag| {
	bytes = tag.to_utf8()
	!bytes.is_empty()
		and bytes.all(
			|b| (b >= 'a' and b <= 'z')
				or (b >= 'A' and b <= 'Z')
				or (b >= '0' and b <= '9')
				or b == '.'
				or b == '-'
				or b == '_'
				or b == '+',
		)
}

# The app header, from `app` up to the brace that closes it. A module has none.
header = |lines|
	match lines {
		[line, ..] if line.starts_with("app ") =>
			match Str.split_first(Str.join_with(lines, "\n"), "}") {
				Ok({ before, .. }) => before
				Err(_) => ""
			}
		[_, .. as rest] => header(rest)
		[] => ""
	}

script = "#!/usr/bin/env roc-stable\napp [main!] {\n\tcli: platform \"https://example.com/cli.tar.zst\",\n\troc: \"nightly-2026-10-09-258ab27\",\n}\n\nmain! = |_| { roc: \"not a header\" }\n"

expect Pins.stable_tag("\t\t\tOverlays([\"roc\"]),\n\t\t\tCommand(\"roc-stable\", \"rocpkgs.nightly-2026-10-09-258ab27\"),\n") == Ok("nightly-2026-10-09-258ab27")
expect Pins.stable_tag("# `roc-stable` is the release named below\n") == Err(NoStableCompiler)
expect Pins.stable_tag("Command(\"roc-stable\", \"rocpkgs.\")") == Err(NoStableCompiler)
expect Pins.is_app(script) and Pins.is_app("app [main!] {}\n")
expect !Pins.is_app("Pins := [].{\n\tapp = 1\n}\n") and !Pins.is_app("package [A] {}\n")
expect Pins.roc_pin(script) == Ok("nightly-2026-10-09-258ab27")
expect Pins.roc_pin("app [main!] { cli: platform \"https://example.com/cli.tar.zst\", roc : \"nightly-1\" }\n") == Ok("nightly-1")
expect Pins.roc_pin("app [main!] {\n\tcli: platform \"https://example.com/cli.tar.zst\",\n}\n\nmain! = |_| { roc: \"nightly-1\" }\n") == Err(NoPin)
expect Pins.roc_pin("app [main!] { heroc: \"nightly-1\" }\n") == Err(NoPin)
expect Pins.roc_pin("app [main!] { roc: \"a\", roc: \"b\" }\n") == Err(NoPin)
expect Pins.roc_pin("Pins := [].{\n\tpin = { roc: \"nightly-1\" }\n}\n") == Err(NoPin)

expect Pins.stable_tag("Command(\"roc-stable\", \"nix#rocpkgs.nightly-2026-10-09-258ab27\")") == Ok("nightly-2026-10-09-258ab27")
expect Pins.stable_tag("Command(\"roc-stable\", \"nix#rocpkgs.\")") == Err(NoStableCompiler)
expect Pins.stable_tag("Command(\"roc-stable\", \"rocpkgs.a\")\nCommand(\"roc-stable\", \"nix#rocpkgs.b\")") == Err(NoStableCompiler)

expect Pins.stable_tag("Environment(\"fixed-tools\", [Programs([Fetch(\"roc-stable\", Recipes.roc_nightly(\"nightly-2026-10-18-1df370f\"))])])") == Ok("nightly-2026-10-18-1df370f")
expect Pins.stable_tag("Environment(\"fixed-tools\", [Programs([Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))])])") == Ok("0.1.0")
expect Pins.stable_tag("Environment(\"fixed-tools\", [Program(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))])") == Ok("0.1.0")
expect Pins.stable_tag("Fetch(\n\t\"roc-stable\",\n\tRecipes.roc_release(\"0.1.0\"),\n)") == Ok("0.1.0")
expect Pins.stable_tag("Fetch(\"roc-stable\", Recipes.file(\"https://github.com/roc-lang/roc/releases/download/0.1.0/roc.tar.gz\"))") == Ok("0.1.0")
expect Pins.stable_tag("Fetch(\"roc-stable\", Recipes.roc_release(\"\"))") == Err(NoStableCompiler)
expect Pins.stable_tag("Fetch(\"roc-stable\", Recipes.file(\"https://example.com/custom\"))") == Err(NoStableCompiler)
expect Pins.stable_tag("# Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))\n") == Err(NoStableCompiler)
expect Pins.stable_tag("Command(\"roc-stable\", \"nix#rocpkgs.0.1.0\")\nFetch(\"roc-stable\", Recipes.roc_release(\"0.2.0\"))") == Err(NoStableCompiler)
expect Pins.stable_tag("Command(\"roc-stable\", \"nix#rocpkgs.0.1.0\")\nFetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))") == Ok("0.1.0")
