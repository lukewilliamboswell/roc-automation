import Ast
import ConstantData
import ImportScope
import PolicyConfig
import PolicyPlan
import PublicDocs
import SyntaxRules
import TextPolicy
import parser.RocSyntax

## Read-only source checks; the caller controls discovery and presentation.
Lint :: [].{
	Issue : { rule : Str, message : Str, start : U64, end : U64 }

	## Parse one Roc source file once for all rules. Invalid UTF-8 and incomplete
	## parses return a `syntax/incomplete` issue.
	parse_roc : List(U8) -> Try(RocSyntax.Parsed, Issue)
	parse_roc = |source| {
		if Str.from_utf8(source).is_err() {
			return Err({ rule: "syntax/incomplete", message: "invalid UTF-8 text", start: 0, end: source.len() })
		}
		p = RocSyntax.parse_bytes(source, {})
		if !Ast.complete(p) {
			at = match p.diagnostics.first() {
				Ok(d) => d.problem.span.start
				Err(_) => 0
			}
			return Err({ rule: "syntax/incomplete", message: "analysis incomplete: ${Str.inspect(p.status)}", start: at, end: at })
		}
		Ok(p)
	}

	## True when a schema-2 rule applies to a non-Roc (prose) file.
	eligible_non_roc : PolicyPlan.Rule -> Bool
	eligible_non_roc = |rule| (rule.kind == Spelling or rule.kind == Phrase) and rule.legacy.channels.contains(Prose)

	## True when a schema-2 rule applies to a parsed Roc file.
	eligible_parsed : RocSyntax.Parsed, PolicyPlan.Rule, Bool -> Bool
	eligible_parsed = |p, rule, require_header| {
		if rule.kind == Spelling or rule.kind == Phrase {
			return rule.legacy.channels.any(|channel| channel != Prose)
		}
		if rule.kind != Dependency and rule.kind != CompilerPin {
			return True
		}
		if require_header {
			return True
		}
		p.nodes.any(|n| dependency_header(p, n))
	}

	## Run one prose rule against a non-Roc file.
	check_text_rule : List(U8), PolicyPlan.Rule -> List(Issue)
	check_text_rule = |source, rule| {
		if rule.kind == Spelling or rule.kind == Phrase {
			TextPolicy.check_text(source, text_rule(rule.legacy))
		} else {
			[]
		}
	}

	## Run one schema-2 rule against an already-parsed complete Roc file.
	check_parsed_rule : Str, RocSyntax.Parsed, ImportScope.Scope, PolicyPlan.Rule, Bool -> List(Issue)
	check_parsed_rule = |path, p, scope, rule, require_header| {
		scope_label = if (rule.legacy.scope.is_empty()) path else rule.legacy.scope
		match rule.kind {
			PublicDocs => PublicDocs.check(path, p)
			Spelling | Phrase => TextPolicy.check_roc(p, text_rule(rule.legacy))
			NoCrash => p.nodes.keep_if(|n| n.kind == Crash).map(|crash_node| { rule: "safety/crash", message: "crash expression is forbidden in ${scope_label}", start: crash_node.start, end: crash_node.start + 5 })
			NoDebug => SyntaxRules.no_debug(p, scope_label)
			NoPlaceholders => SyntaxRules.no_placeholders(p, scope_label)
			ExpectDocs => SyntaxRules.expect_docs(p)
			TautologicalExpect => SyntaxRules.tautological_expect(p)
			CrashMessageFormat => SyntaxRules.crash_message_format(p, rule.require_module)
			NoStrError => SyntaxRules.no_str_error(p)
			NoGenericOptional => SyntaxRules.no_generic_optional(p)
			RequireTopLevelAnnotation => SyntaxRules.require_top_level_annotation(p, rule.include_associated)
			BoolFunctionPrefix => SyntaxRules.bool_function_prefix(p, rule.prefixes, rule.allow)
			NoDiscardedEffects => SyntaxRules.no_discarded_effects(p, scope, rule.allow)
			UnusedDeclaration => SyntaxRules.unused_declaration(p, path, scope)
			UnusedImport => SyntaxRules.unused_import(p, scope)
			ForbiddenReference => SyntaxRules.forbidden_reference(p, scope, rule.legacy.name, rule.replacement)
			ForbiddenImport => SyntaxRules.forbidden_import(p, scope_label, rule.legacy.name, rule.pattern)
			ForbiddenFileImport => SyntaxRules.forbidden_file_import(scope, scope_label, rule.pattern)
			Dependency | CompilerPin | NoCompilerPin => check_header_rule(p, rule.legacy, scope_label, require_header)
		}
	}

	## An exact entrypoint scope requires a header. Directory scopes apply
	## required-header rules only to app/package/platform headers.
	eligible = |path, source, rule| {
		if path != rule.scope and !path.starts_with("${rule.scope}/") {
			return False
		}
		eligible_selected(path, source, rule, path == rule.scope)
	}

	## Applicability after the policy resolver has selected a file. Exact required
	## entrypoints require headers; broad directory/glob selections permit helpers.
	eligible_selected = |path, source, rule, require_header| {
		if !path.ends_with(".roc") {
			return (rule.kind == Spelling or rule.kind == Phrase) and rule.channels.contains(Prose)
		}
		if rule.kind == Spelling or rule.kind == Phrase {
			return rule.channels.any(|channel| channel != Prose)
		}
		if rule.kind != Dependency and rule.kind != CompilerPin {
			return True
		}
		if require_header {
			return True
		}
		if Str.from_utf8(source).is_err() {
			return True
		}
		p = RocSyntax.parse_bytes(source, {})
		if !Ast.complete(p) {
			return True
		}
		p.nodes.any(|n| dependency_header(p, n))
	}

	## Run one resolved legacy rule while preserving existing syntax-aware checks.
	check_selected = |path, source, rule, require_header| {
		if eligible_selected(path, source, rule, require_header) {
			check(path, source, [{ ..rule, scope: path }])
		} else {
			[]
		}
	}

	check : Str, List(U8), List(PolicyConfig.Rule) -> List(Issue)
	check = |path, source, rules| {
		applicable = rules.keep_if(|rule| path == rule.scope or path.starts_with("${rule.scope}/"))
		if applicable.is_empty() {
			return []
		}
		if !path.ends_with(".roc") {
			if Str.from_utf8(source).is_err() {
				return [{ rule: "syntax/incomplete", message: "invalid UTF-8 text", start: 0, end: source.len() }]
			}
			var $text_issues = []
			for rule in applicable {
				if rule.kind == Spelling or rule.kind == Phrase {
					$text_issues = $text_issues.concat(TextPolicy.check_text(source, text_rule(rule)))
				}
			}
			return $text_issues
		}
		p = match Lint.parse_roc(source) {
			Ok(parsed) => parsed
			Err(problem) => return [problem]
		}
		var $issues = []
		for rule in applicable {
			if rule.kind == PublicDocs {
				$issues = $issues.concat(PublicDocs.check(path, p))
			} else if rule.kind == Spelling or rule.kind == Phrase {
				$issues = $issues.concat(TextPolicy.check_roc(p, text_rule(rule)))
			} else if rule.kind == NoCrash {
				for crash_node in p.nodes.keep_if(|n| n.kind == Crash) {
					$issues = $issues.append({ rule: "safety/crash", message: "crash expression is forbidden in ${rule.scope}", start: crash_node.start, end: crash_node.start + 5 })
				}
			} else if rule.kind == ForbiddenImport {
				$issues = $issues.concat(SyntaxRules.forbidden_import(p, rule.scope, rule.name, ""))
			} else {
				$issues = $issues.concat(check_header_rule(p, rule, rule.scope, path == rule.scope))
			}
		}
		$issues
	}
}

check_header_rule = |p, rule, scope_label, require_header| {
	var $issues = []
	headers = p.nodes.keep_if(|n| dependency_header(p, n))
	if headers.is_empty() and require_header and rule.kind != NoCompilerPin {
		$issues = $issues.append(issue(0, "project/header", "required app, package or platform header is missing"))
	}
	if !headers.is_empty() {
		fields = p.nodes.keep_if(|n| n.kind == DependencyField).keep_if(|n| Ast.text(p, Ast.children(p, n).first() ?? n) == rule.name)
		if rule.kind == NoCompilerPin {
			for field in fields {
				$issues = $issues.append(issue(field.start, "project/compiler-pin", "compiler pin forbidden in ${scope_label}"))
			}
		} else {
			actual = fields.map(
				|field| {
					value = Ast.children(p, field).last() ?? field
					literal = if (value.kind == PlatformReference) Ast.children(p, value).first() ?? value else value
					string(p, literal)
				},
			)
			if actual != [Ok(rule.value)] {
				at = (fields.first() ?? (headers.first() ?? Ast.node(p, p.root))).start
				id = if (rule.kind == Dependency) "project/dependency" else "project/compiler-pin"
				$issues = $issues.append(issue(at, id, "expected exactly one ${rule.name}: ${Str.inspect(rule.value)}, found ${Str.inspect(actual)}"))
			}
		}
	}
	$issues
}

text_rule = |rule| { kind: if (rule.kind == Spelling) Spelling else Phrase, channels: rule.channels, forbidden: if (rule.kind == Phrase) rule.name else "", replacement: rule.value, allow: rule.allow, accepted_identifiers: rule.accepted_identifiers, words: rule.words }

dependency_header = |p, n| n.kind == Header and ["app", "package", "platform"].contains(Ast.header_keyword(p, n))

string = |p, n| {
	value = ConstantData.evaluate("literal = ${Ast.text(p, n)}", "literal").map_err(|e| e.message)?
	match ConstantData.unwrap(value).kind {
		String(found) => Ok(found)
		_ => Err("dependency must be a string literal")
	}
}

issue = |at, rule, message| { rule, message, start: at, end: at }
