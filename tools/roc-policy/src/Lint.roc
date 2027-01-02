import Ast
import ConstantData
import ImportScope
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

	## True when a rule applies to a non-Roc (prose) file.
	eligible_non_roc : PolicyPlan.Rule -> Bool
	eligible_non_roc = |rule| (rule.kind == Spelling or rule.kind == Phrase) and rule.channels.contains(Prose)

	## True when a rule applies to a parsed Roc file.
	eligible_parsed : RocSyntax.Parsed, PolicyPlan.Rule, Bool -> Bool
	eligible_parsed = |p, rule, require_header| {
		if rule.kind == WorkflowActionPin or rule.kind == WorkflowInputPin or rule.kind == WorkflowEnvPin {
			return False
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
		p.nodes.any(|n| dependency_header(p, n))
	}

	## Run one prose rule against a non-Roc file.
	check_text_rule : List(U8), PolicyPlan.Rule -> List(Issue)
	check_text_rule = |source, rule| {
		if rule.kind == Spelling or rule.kind == Phrase {
			TextPolicy.check_text(source, text_rule(rule))
		} else {
			[]
		}
	}

	## Run one rule against an already-parsed complete Roc file.
	check_parsed_rule : Str, RocSyntax.Parsed, ImportScope.Scope, PolicyPlan.Rule, Bool -> List(Issue)
	check_parsed_rule = |path, p, scope, rule, require_header| {
		match rule.kind {
			PublicDocs => PublicDocs.check(path, p)
			Spelling | Phrase => TextPolicy.check_roc(p, text_rule(rule))
			NoCrash => p.nodes.keep_if(|n| n.kind == Crash).map(|crash_node| { rule: "safety/crash", message: "crash expression is forbidden in ${path}", start: crash_node.start, end: crash_node.start + 5 })
			NoDebug => SyntaxRules.no_debug(p, path)
			NoPlaceholders => SyntaxRules.no_placeholders(p, path)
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
			ForbiddenReference => SyntaxRules.forbidden_reference(p, scope, rule.name, rule.replacement)
			ForbiddenImport => SyntaxRules.forbidden_import(p, path, rule.name, rule.pattern)
			ForbiddenFileImport => SyntaxRules.forbidden_file_import(scope, path, rule.pattern)
			Dependency | CompilerPin | NoCompilerPin => check_header_rule(p, rule, path, require_header)
			WorkflowActionPin | WorkflowInputPin | WorkflowEnvPin => []
		}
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

text_rule = |rule| {
	kind: if (rule.kind == Spelling) Spelling else Phrase,
	channels: rule.channels,
	forbidden: if (rule.kind == Phrase) rule.name else "",
	replacement: rule.value,
	allow: rule.accepted_words,
	accepted_identifiers: rule.accepted_identifiers,
	words: rule.corrections,
}

dependency_header = |p, n| n.kind == Header and ["app", "package", "platform"].contains(Ast.header_keyword(p, n))

string = |p, n| {
	value = ConstantData.evaluate("literal = ${Ast.text(p, n)}", "literal").map_err(|e| e.message)?
	match ConstantData.unwrap(value).kind {
		String(found) => Ok(found)
		_ => Err("dependency must be a string literal")
	}
}

issue = |at, rule, message| { rule, message, start: at, end: at }
