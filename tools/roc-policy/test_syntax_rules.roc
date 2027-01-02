app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/ImportScope
import src/Lint
import src/SyntaxRules

main! = |_| Ok({})

parse_ok = |source| match Lint.parse_roc(source.to_utf8()) {
	Ok(p) => p
	Err(e) => crash "unexpected parse error: ${e.message}"
}

slice = |source, issue| Str.from_utf8_lossy(source.to_utf8().sublist({ start: issue.start, len: issue.end - issue.start }))

# --- #204 NoDebug ---
expect {
	src = "## dbg x\n# dbg y\ndbg_count = \"dbg z\"\nx = dbg 1\ny = \"a \${dbg 2}\"\n"
	found = SyntaxRules.no_debug(parse_ok(src), "pkg")
	found.map(|i| (i.rule, slice(src, i))) == [("debug/dbg", "dbg"), ("debug/dbg", "dbg")]
}
expect SyntaxRules.no_debug(parse_ok("x = 1\n"), "pkg").is_empty()

# --- #199 NoPlaceholders ---
expect {
	src = "# ...\nt = \"...\"\nf = |xs| xs.first() ?? ...\ng = |r| match r { { a, .. } => a }\nh = |r| { ..r, a: 1 }\n"
	found = SyntaxRules.no_placeholders(parse_ok(src), "pkg")
	found.map(|i| (i.rule, slice(src, i))) == [("safety/placeholder", "...")]
}

# --- #194 ForbiddenImport (pattern) and ForbiddenFileImport ---
expect {
	src = "import ../Secret\nimport Safe\n"
	found = SyntaxRules.forbidden_import(parse_ok(src), "pkg", "", "../**")
	found.map(|i| (i.rule, slice(src, i))) == [("architecture/import-boundary", "../Secret")]
}
expect {
	src = "import \"sub/../secret.bin\" as bytes : List(U8)\nimport \"data/ok.bin\" as ok : List(U8)\n"
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	found = SyntaxRules.forbidden_file_import(scope, "pkg", "**/../**")
	found.map(|i| (i.rule, slice(src, i))) == [("architecture/import-boundary", "\"sub/../secret.bin\"")]
}

# --- #193 ExpectDocs ---
expect {
	src = "## Documented.\nexpect 1 == 1\nexpect 2 == 2\n\n##\nexpect 3 == 3\n"
	found = SyntaxRules.expect_docs(parse_ok(src))
	found.map(|i| (i.rule, slice(src, i))) == [("documentation/missing-expect-doc", "expect"), ("documentation/missing-expect-doc", "expect")]
}
expect {
	# Enclosing type doc does not satisfy an expect inside AssociatedBlock; same-line expects still checked.
	src = "## A type.\nThing := [].{\n\texpect 1 == 1\n\t## Good.\n\texpect 2 == 2\n}\n"
	found = SyntaxRules.expect_docs(parse_ok(src))
	found.len() == 1
}

# --- #206 TautologicalExpect ---
expect {
	src = "expect True\nexpect (True)\nexpect {\n\tx = 1\n\tTrue\n}\nexpect {\n\texpect 1 == 1\n\tTrue\n}\nexpect {\n\t_ = f()?\n\tTrue\n}\n"
	found = SyntaxRules.tautological_expect(parse_ok(src))
	found.map(|i| (i.rule, slice(src, i))) == [
		("tests/tautological-expect", "expect"),
		("tests/tautological-expect", "expect"),
		("tests/tautological-expect", "expect"),
	]
}
expect {
	src = "expect f(x) == f(x)\nexpect (a + b) == (a  +  b)\nexpect \"a b\" == \"a  b\"\nexpect a == b\n"
	found = SyntaxRules.tautological_expect(parse_ok(src))
	found.len() == 2
}
expect {
	# Multi-statement block with earlier `expect` or `crash` is NOT flagged for ending in True.
	src = "expect {\n\texpect a == 1\n\tTrue\n}\nexpect {\n\tif cond {\n\t\tcrash \"bad\"\n\t}\n\tTrue\n}\n"
	SyntaxRules.tautological_expect(parse_ok(src)).is_empty()
}

# --- #198 CrashMessageFormat ---
expect {
	src = Str.join_with(
		[
			"a = crash \"Template.fill: bad slot\"",
			"b = crash \"Template.fill: \${slot}\"",
			"c = crash \"fill: bad\"",
			"d = crash \"missing colon\"",
			"e = crash \"\"",
			"f = crash \"Foo.bar:   \"",
			"g = crash \"Foo.: bad\"",
			"h = crash \".bar: bad\"",
			"i = crash msg",
		],
		"\n",
	)
	p = parse_ok(src)
	default_found = SyntaxRules.crash_message_format(p, False)
	strict_found = SyntaxRules.crash_message_format(p, True)
	default_found.len() == 6 and strict_found.len() == 7
}
expect {
	src = "x = crash\n\t\\\\Mod.fn: multiline reason\n"
	SyntaxRules.crash_message_format(parse_ok(src), True).is_empty()
}

# --- #197 NoStrError ---
expect {
	src = "f : Str -> Try(U64, Str)\ng : Str -> Try(U64, [Bad(Str)])\nh : Str -> Try(Try(U64, (Str)), Err)\n"
	found = SyntaxRules.no_str_error(parse_ok(src))
	found.map(|i| (i.rule, slice(src, i))) == [("errors/str-error", "Str"), ("errors/str-error", "Str")]
}

# --- #203 NoGenericOptional ---
expect {
	src = "A : [Some(a), None]\nB : [None, Some(a), Extra]\nC : [None, Some(a), ..]\nD : [Present(a), Missing]\nE : { label ?: Str }\n"
	found = SyntaxRules.no_generic_optional(parse_ok(src))
	found.len() == 3
}

# --- #195 RequireTopLevelAnnotation ---
expect {
	src = "ok : U64 -> U64\nok = |x| x + 1\nbad = |x| x\npar = (|x| x)\nconst = 42\nThing := [].{\n\tm = |x| x\n}\n"
	p = parse_ok(src)
	with_assoc = SyntaxRules.require_top_level_annotation(p, True)
	without_assoc = SyntaxRules.require_top_level_annotation(p, False)
	with_assoc.map(|i| slice(src, i)) == ["bad", "par", "m"] and without_assoc.map(|i| slice(src, i)) == ["bad", "par"]
}

# --- #196 BoolFunctionPrefix ---
expect {
	src = "is_ok : U64 -> Bool\nvalid : U64 -> Bool\nnot : Bool -> Bool\nflag : Bool\ntry_ok : U64 -> Try(Bool, Err)\ncurried : U64 -> (U64 -> Bool)\n"
	found = SyntaxRules.bool_function_prefix(parse_ok(src), ["is_", "has_"], ["not"])
	found.map(|i| slice(src, i)) == ["valid", "curried"]
}

# --- #201 NoDiscardedEffects ---
expect {
	src = "import cli.Stderr as SE\nrun! = || {\n\t_ = Files.write!(\"a\")\n\t_ignored = SE.line!(\"ok\")\n\t_ = Files.write!(\"a\")?\n\t_ = Files.write!(\"a\") ?? {}\n\t_ = x |> Files.write!(\"b\")\n\t{}\n}\n"
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	found = SyntaxRules.no_discarded_effects(p, scope, ["Stderr.line!"])
	found.map(|i| (i.rule, slice(src, i))) == [("errors/discarded-effect", "_"), ("errors/discarded-effect", "_")]
}

# --- #202 UnusedDeclaration ---
expect {
	src = Str.join_with(
		[
			"annotated_dead : U64 -> U64",
			"annotated_dead = |x| x + 1",
			"rec_dead = |n| rec_dead(n)",
			"_ignored = 1",
			"punned = 2",
			"used_in_expect = 3",
			"live = { punned }",
			"expect used_in_expect == 3",
			"PrivateType : U64",
			"Thing := [A].{}",
		],
		"\n",
	)
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	found = SyntaxRules.unused_declaration(p, "package/Thing.roc", scope)
	found.map(|i| slice(src, i)) == ["annotated_dead", "rec_dead", "live", "PrivateType"]
}
expect {
	# Exposed name in package header (even aliased) counts as used; alias name is not required.
	src = "package [foo as public_foo] {}\nfoo = 1\n"
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	SyntaxRules.unused_declaration(p, "package/main.roc", scope).is_empty()
}

# --- #205 UnusedImport ---
expect {
	src = Str.join_with(
		[
			"import cli.Path",
			"import cli.Env as E",
			"import pkg.Mod exposing [used, unused, Orig as AliasUsed, Orig2 as AliasUnused]",
			"import pkg.Wild exposing [Foo.*]",
			"import \"data.bin\" as bytes : List(U8)",
			"import \"unused.bin\" as dead_bytes : List(U8)",
			"x = E.var!(\"HOME\")",
			"y = used + AliasUsed",
			"z = bytes",
		],
		"\n",
	)
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	found = SyntaxRules.unused_import(p, scope)
	found.map(|i| slice(src, i)) == ["cli.Path", "unused", "Orig2 as AliasUnused", "dead_bytes"]
}

# --- #207 ForbiddenReference ---
expect {
	src = Str.join_with(
		[
			"import cli.Path as P",
			"import cli.Path exposing [remove! as rm]",
			"a = Str.from_utf8(bytes)",
			"b = Str.from_utf8_lossy(bytes)",
			"c = P.delete!(p)",
			"d = rec.delete!(p)",
			"e = rm(p)",
		],
		"\n",
	)
	p = parse_ok(src)
	scope = ImportScope.extract(p)
	lossy = SyntaxRules.forbidden_reference(p, scope, "Str.from_utf8_lossy", "Str.from_utf8")
	del_short = SyntaxRules.forbidden_reference(p, scope, "Path.delete!", "")
	del_full = SyntaxRules.forbidden_reference(p, scope, "cli.Path.delete!", "")
	exposed_rm = SyntaxRules.forbidden_reference(p, scope, "cli.Path.remove!", "")
	lossy.map(|i| slice(src, i)) == ["Str.from_utf8_lossy"]
		and del_short.map(|i| slice(src, i)) == ["P.delete!"]
		and del_full.map(|i| slice(src, i)) == ["P.delete!"]
		and exposed_rm.map(|i| slice(src, i)) == ["rm"]
}
