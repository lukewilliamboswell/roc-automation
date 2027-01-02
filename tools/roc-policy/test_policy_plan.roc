app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/PolicyPlan
main! = |_| Ok({})
expect PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], rules: []}", "config").is_ok()

plan = |body| {
	p = PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], ${body}}", "config")?
	PolicyPlan.finalize(p, [])
}

spelling = "rules: [{id: \"spell\", kind: Spelling}]"

selected = |body, path| {
	p = plan(body)?
	PolicyPlan.for_file(p, path)
}

expect plan("rules: [{id: \"a\", kind: Phrase, phrase: \"very important\"}, {id: \"b\", kind: Phrase, phrase: \"obviously\"}]").map_ok(|p| p.rules.len()) == Ok(2)
expect plan("rules: [{id: \"a\", kind: PublicDocs}, {id: \"a\", kind: PublicDocs}]").is_err()
expect plan("rules: [{id: \"../a\", kind: PublicDocs}]").is_err()
expect plan("rules: [{id: \"a\", kind: Dependency}]").is_err()
expect plan("rules: [{id: \"a\", kind: Phrase}]").is_err()
expect plan("rules: [{id: \"a\", kind: PublicDocs, value: \"bad\"}]").is_err()
expect plan("rules: [{id: \"a\", kind: NoCrash, include: [\"src/**\"]}]").is_ok()
expect plan("rules: [{id: \"a\", kind: NoCrash, phrase: \"crash\"}]").is_err()
expect plan("rules: [{id: \"a\", kind: PublicDocs, include: [\"../secret\"]}]").is_err()
expect plan("rules: [{id: \"a\", kind: PublicDocs, include: []}]").is_err()
expect plan("roots: [\"elsewhere\"]").is_err()
expect plan("max_warnings: -1").is_err()
expect plan("max_warnings: 18446744073709551616").is_err()
expect plan("max_warnings: 0").map_ok(|p| p.max_warnings) == Ok(0)
expect plan("rules: []").map_ok(|p| p.max_warnings) == Ok(18446744073709551615)
expect plan("rules: [], overrides: [{rule: \"missing\", reason: \"test\", changes: {level: Off}}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"\", changes: {level: Off}}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", include: [\"src/**\"], reason: \"fixtures\", changes: {include: {replace: [\"other/**\"]}}}]").is_err()
expect selected("${spelling}, overrides: [{rule: \"spell\", reason: \"adopt slowly\", changes: {level: Warning}}, {rule: \"spell\", include: [\"src/fixtures/**\"], reason: \"fixtures\", changes: {level: Off}}]", "src/fixtures/x.roc").map_ok(|rs| rs.map(|r| (r.level, r.trace))) == Ok([(Off, ["local:config", "override spell [level]: adopt slowly", "override spell [level]: fixtures"])])
expect selected("${spelling}, overrides: [{rule: \"spell\", include: [\"src/fixtures/**\"], reason: \"fixtures\", changes: {level: Off}}, {rule: \"spell\", reason: \"later wins\", changes: {level: Warning}}]", "src/fixtures/x.roc").map_ok(|rs| rs.map(|r| r.level)) == Ok([Warning])
expect selected("rules: [{id: \"a\", kind: Phrase, phrase: \"very important\"}, {id: \"b\", kind: Phrase, phrase: \"obviously\"}], overrides: [{rule: \"a\", reason: \"allow one phrase\", changes: {level: Off}}]", "src/a.roc").map_ok(|rs| rs.map(|r| (r.id, r.level))) == Ok([("a", Off), ("b", Error)])
expect selected("rules: [{id: \"spell\", kind: Spelling, accepted_words: [\"Alpha\", \"Beta\"]}], overrides: [{rule: \"spell\", reason: \"vocabulary\", changes: {accepted_words: {add: [\"Gamma\",\"ALPHA\"], remove: [\"beta\"]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.accepted_words)) == Ok([["Alpha", "Gamma"]])
expect selected("rules: [{id: \"spell\", kind: Spelling, accepted_words: [\"Alpha\"]}], overrides: [{rule: \"spell\", reason: \"replace\", changes: {accepted_words: {replace: [\"Beta\"]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.accepted_words)) == Ok([["Beta"]])
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"bad\", changes: {accepted_words: {replace: [], add: []}}}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"bad\", changes: {accepted_words: {add: [\"Alpha\"], remove: [\"alpha\"]}}}]").is_err()
expect plan("rules: [{id: \"spell\", kind: Spelling, accepted_words: [\"a\",\"A\"]}]").is_err()
expect selected("rules: [{id: \"spell\", kind: Spelling, accepted_identifiers: [\"tehThing\"], accepted_words: [\"widget\"]}]", "src/a.roc").map_ok(|rs| rs.map(|r| (r.accepted_words, r.accepted_identifiers))) == Ok([(["widget"], ["tehThing"])])
expect selected("rules: [{id: \"spell\", kind: Spelling, corrections: [{word: \"teh\", replacement: \"the\"}]}], overrides: [{rule: \"spell\", reason: \"domain correction\", changes: {corrections: {add: [{word: \"TEH\", replacement: \"Teh\"}]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.corrections)) == Ok([[("TEH", "Teh")]])
expect plan("rules: [{id: \"spell\", kind: Spelling, corrections: [{word: \"teh\", replacement: \"the\"},{word: \"TEH\", replacement: \"Teh\"}]}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"invalid\", changes: {channels: {remove: [Comments, Identifiers, Prose]}}}]").is_err()
expect selected("${spelling}, overrides: [{rule: \"spell\", reason: \"limit\", changes: {include: {replace: [\"src/**/*.roc\"]}, exclude: {add: [\"src/generated/**\"]}}}]", "src/generated/x.roc").map_ok(List.len) == Ok(0)
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"temporary\", require_match: False, changes: {level: Off}}]").map_ok(|p| p.overrides.map(|o| o.require_match)) == Ok([False])
expect PolicyPlan.decode("config = f(1)", "config").is_err()
expect PolicyPlan.decode("import Foo\nconfig = Foo.config", "config").is_err()
expect PolicyPlan.decode("config = {schema_version: 1, roots: [\"src\"], rules: [{kind: Spelling, scope: \"src\", allow: [\"tehThing\"]}]}", "config").is_err()

profile_plan = PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", builtin: \"roc\", version: 1}], rules: [{id: \"local\", kind: PublicDocs}], overrides: [{rule: \"shared/spell\", reason: \"domain vocabulary\", changes: {accepted_words: {add: [\"widget\"]}}}]}", "config")
expect {
	p = profile_plan?
	descriptor = p.profiles.first()?
	result = PolicyPlan.finalize(p, [{ profile: descriptor, source: "profile = {schema_version: 2, rules: [{id: \"spell\", kind: Spelling}]}" }])?
	result.rules.map(|r| r.id) == ["shared/spell", "local"]
}
expect {
	p = profile_plan?
	descriptor = p.profiles.first()?
	PolicyPlan.finalize(p, [{ profile: descriptor, source: "profile = {schema_version: 2, roots: [\"bad\"], rules: []}" }]).is_err()
}
expect {
	p = PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", builtin: \"roc\", version: 1}], rules: [{id: \"shared/spell\", kind: PublicDocs}]}", "config")?
	descriptor = p.profiles.first()?
	PolicyPlan.finalize(p, [{ profile: descriptor, source: "profile = {schema_version: 2, rules: [{id: \"spell\", kind: Spelling}]}" }]).is_err()
}
expect PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", builtin: \"roc\", version: 0}]}", "config").is_err()
expect PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", path: \"policy.roc\", definition: \"profile\", sha256: \"bad\"}]}", "config").is_err()
expect {
	p = plan("${spelling}, overrides: [{rule: \"spell\", reason: \"global\", changes: {level: Warning}}, {rule: \"spell\", include: [\"fixtures/**\"], reason: \"fixture\", changes: {level: Off}}]")?
	PolicyPlan.global_rules(p).map_ok(|rs| rs.map(|r| r.level)) == Ok([Warning])
}
expect selected("${spelling}, overrides: [{rule: \"spell\", reason: \"add strings\", changes: {channels: {add: [Strings]}}}, {rule: \"spell\", reason: \"only strings\", changes: {channels: {remove: [Comments, Identifiers, Prose]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.channels)) == Ok([[Strings]])
expect selected("${spelling}, overrides: [{rule: \"spell\", reason: \"clear\", changes: {channels: {replace: []}}}, {rule: \"spell\", reason: \"new selection\", changes: {channels: {add: [Strings]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.channels)) == Ok([[Strings]])
expect {
	p = profile_plan?
	d = p.profiles.first()?
	loaded = { ..d, sha256: "abcdef" }
	result = PolicyPlan.finalize(p, [{ profile: loaded, source: "profile = {schema_version: 2, rules: [{id: \"spell\", kind: Spelling}]}" }])?
	result.profiles == [loaded] and result.rules.map(|r| r.origin) == ["builtin:roc@1#abcdef", "local:config"]
}
expect PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", builtin: \"future-profile\", version: 42}]}", "config").is_ok()
expect {
	p = PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [{name: \"shared\", path: \"policy.roc\", definition: \"profile\", sha256: \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}]}", "config")?
	d = p.profiles.first()?
	PolicyPlan.finalize(p, [{ profile: { ..d, sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }, source: "profile = {schema_version: 2, rules: []}" }]).is_err()
}
expect plan("rules: [{id: \"phrase\", kind: Phrase, phrase: \"obviously\", accepted_words: [\"obviously\"]}]").is_err()
expect plan("rules: [{id: \"phrase\", kind: Phrase, phrase: \"obviously\"}], overrides: [{rule: \"phrase\", reason: \"wrong vocabulary mechanism\", changes: {accepted_identifiers: {add: [\"obviously\"]}}}]").is_err()
expect plan("rules: [{id: \"spell\", kind: Spelling, accepted_words: [\"two words\"]}]").is_err()
expect plan("rules: [{id: \"spell\", kind: Spelling, accepted_words: [\"thing_name\"]}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"bad words\", changes: {accepted_words: {add: [\"thing-name\"]}}}]").is_err()
expect plan("${spelling}, overrides: [{rule: \"spell\", reason: \"bad words\", changes: {accepted_words: {replace: [\"123\"]}}}]").is_err()
expect plan("rules: [{id: \"spell\", kind: Spelling, accepted_identifiers: [\"thing_name2\"]}]").is_ok()
expect {
	p = plan(spelling)?
	r = p.rules.first()?
	var $many = []
	while $many.len() < 10001 {
		$many = $many.append(r)
	}
	PolicyPlan.finalize({ ..p, rules: $many }, []).is_err()
}
expect {
	p = plan("${spelling}, overrides: [{rule: \"spell\", reason: \"test\", changes: {level: Off}}]")?
	o = p.overrides.first()?
	var $many = []
	while $many.len() < 10001 {
		$many = $many.append(o)
	}
	PolicyPlan.finalize({ ..p, overrides: $many }, []).is_err()
}
expect {
	var $entries = []
	while $entries.len() < 33 {
		$entries = $entries.append("{name: \"p${$entries.len().to_str()}\", builtin: \"roc\", version: 1}")
	}
	PolicyPlan.decode("config = {schema_version: 2, roots: [\"src\"], profiles: [${Str.join_with($entries, ",")}]}", "config").is_err()
}

expect plan("${spelling}, overrides: [{rule: \"spell\", include: [\"src/**\"], reason: \"invalid aggregate setting\", changes: {require_match: False}}]").is_err()

# Schema 2 rules added for issues #193-#207.
expect plan("rules: [{id: \"a\", kind: ForbiddenImport, pattern: \"../**\"}]").is_ok()
expect plan("rules: [{id: \"a\", kind: ForbiddenImport, name: \"Foo\", pattern: \"../**\"}]").is_err()
expect plan("rules: [{id: \"a\", kind: ForbiddenImport}]").is_err()
expect plan("rules: [{id: \"a\", kind: ForbiddenFileImport, pattern: \"**/../**\"}]").is_ok()
expect plan("rules: [{id: \"a\", kind: ForbiddenFileImport}]").is_err()
expect plan("rules: [{id: \"a\", kind: ForbiddenFileImport, pattern: \"a\\\\b\"}]").is_err()
expect plan("rules: [{id: \"a\", kind: ExpectDocs}]").is_ok()
expect plan("rules: [{id: \"a\", kind: TautologicalExpect}]").is_ok()
expect plan("rules: [{id: \"a\", kind: NoDebug}]").is_ok()
expect plan("rules: [{id: \"a\", kind: NoPlaceholders}]").is_ok()
expect plan("rules: [{id: \"a\", kind: NoStrError}]").is_ok()
expect plan("rules: [{id: \"a\", kind: NoGenericOptional}]").is_ok()
expect plan("rules: [{id: \"a\", kind: UnusedDeclaration}]").is_ok()
expect plan("rules: [{id: \"a\", kind: UnusedImport}]").is_ok()
expect plan("rules: [{id: \"a\", kind: RequireTopLevelAnnotation, include_associated: False}]").map_ok(|p| p.rules.map(|r| r.include_associated)) == Ok([False])
expect plan("rules: [{id: \"a\", kind: CrashMessageFormat, require_module: True}]").map_ok(|p| p.rules.map(|r| r.require_module)) == Ok([True])
expect plan("rules: [{id: \"a\", kind: BoolFunctionPrefix}]").map_ok(|p| p.rules.map(|r| (r.prefixes, r.allow))) == Ok([(["is_", "has_"], ["not"])])
expect plan("rules: [{id: \"a\", kind: BoolFunctionPrefix, prefixes: []}]").is_err()
expect selected("rules: [{id: \"a\", kind: BoolFunctionPrefix}], overrides: [{rule: \"a\", reason: \"add predicate\", changes: {prefixes: {add: [\"can_\"]}, allow: {add: [\"valid\"]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| (r.prefixes, r.allow))) == Ok([(["is_", "has_", "can_"], ["not", "valid"])])
expect selected("rules: [{id: \"a\", kind: NoDiscardedEffects, allow: [\"Stderr.line!\"]}], overrides: [{rule: \"a\", reason: \"cleanup\", changes: {allow: {add: [\"Tmp.rm!\"]}}}]", "src/a.roc").map_ok(|rs| rs.map(|r| r.allow)) == Ok([["Stderr.line!", "Tmp.rm!"]])
expect plan("rules: [{id: \"a\", kind: ForbiddenReference, name: \"Str.from_utf8_lossy\", replacement: \"Str.from_utf8\"}]").map_ok(|p| p.rules.map(|r| (r.name, r.replacement))) == Ok([("Str.from_utf8_lossy", "Str.from_utf8")])
expect plan("rules: [{id: \"a\", kind: ForbiddenReference}]").is_err()
expect plan("rules: [{id: \"docs\", kind: PublicDocs, entrypoints: [\"src/main.roc\"]}]").map_ok(|p| p.rules.map(|r| r.entrypoints)) == Ok([["src/main.roc"]])
expect plan("rules: [{id: \"docs\", kind: PublicDocs, include: [\"src/**\"], entrypoints: [\"src/main.roc\"]}]").is_err()
expect plan("rules: [{id: \"docs\", kind: PublicDocs, entrypoints: [\"../escape.roc\"]}]").is_err()
expect plan("rules: [{id: \"docs\", kind: PublicDocs, entrypoints: [\"src/main.roc\"]}], overrides: [{rule: \"docs\", include: [\"src/Gen.roc\"], reason: \"bad\", changes: {entrypoints: {replace: [\"src/other.roc\"]}}}]").is_err()
expect selected("rules: [{id: \"docs\", kind: PublicDocs, entrypoints: [\"src/main.roc\"]}]", "src/main.roc").map_ok(List.len) == Ok(0)

# Schema 2 workflow pin rules (#210).
expect plan("rules: [{id: \"wf/action\", kind: WorkflowActionPin, include: [\".github/workflows/*.yml\"], action: \"lukewilliamboswell/roc-automation\", value: \"abc123\"}]").map_ok(|p| p.rules.map(|r| (r.action, r.value))) == Ok([("lukewilliamboswell/roc-automation", "abc123")])
expect plan("rules: [{id: \"wf/action\", kind: WorkflowActionPin, action: \"owner/repo@v1\", value: \"abc\"}]").is_err()
expect plan("rules: [{id: \"wf/action\", kind: WorkflowActionPin, action: \"owner/repo\"}]").is_err()
expect plan("rules: [{id: \"wf/input\", kind: WorkflowInputPin, action: \"mlugg/setup-zig\", input: \"version\", value: \"0.16.0\"}]").map_ok(|p| p.rules.map(|r| (r.action, r.input, r.value, r.require_present))) == Ok([("mlugg/setup-zig", "version", "0.16.0", True)])
expect plan("rules: [{id: \"wf/input\", kind: WorkflowInputPin, action: \"mlugg/setup-zig\", input: \"version\", value: \"0.16.0\", require_present: False}]").map_ok(|p| p.rules.map(|r| r.require_present)) == Ok([False])
expect plan("rules: [{id: \"wf/input\", kind: WorkflowInputPin, action: \"mlugg/setup-zig\", value: \"0.16.0\"}]").is_err()
expect plan("rules: [{id: \"wf/env\", kind: WorkflowEnvPin, name: \"ROC_RELEASE_VERSION\", value: \"0.1.0\"}]").map_ok(|p| p.rules.map(|r| (r.name, r.value))) == Ok([("ROC_RELEASE_VERSION", "0.1.0")])
expect plan("rules: [{id: \"wf/env\", kind: WorkflowEnvPin, name: \"ROC_RELEASE_VERSION\"}]").is_err()
expect selected("rules: [{id: \"wf/env\", kind: WorkflowEnvPin, include: [\".github/workflows/*.yml\"], name: \"ROC_RELEASE_VERSION\", value: \"0.1.0\"}], overrides: [{rule: \"wf/env\", include: [\".github/workflows/nightly.yml\"], reason: \"nightly tracks floating compiler\", changes: {level: Off}}]", ".github/workflows/nightly.yml").map_ok(|rs| rs.map(|r| r.level)) == Ok([Off])
