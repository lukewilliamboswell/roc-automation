import Ast
import ImportGlob
import ImportScope
import PublicDocs
import TestAccounting
import parser.RocSyntax

## Single-file syntax rules operating on a pre-parsed complete syntax tree.
SyntaxRules :: [].{
	Issue : { rule : Str, message : Str, start : U64, end : U64 }

	## #194: Module import boundary rule supporting prefix `name` or ImportGlob `pattern`.
	forbidden_import : RocSyntax.Parsed, Str, Str, Str -> List(Issue)
	forbidden_import = |p, scope_label, name, pattern| {
		var $issues = []
		for imported in p.nodes.keep_if(|n| n.kind == ImportPath) {
			spelling = Ast.sig_text(p, imported)
			matched = if !pattern.is_empty() {
				ImportGlob.matches(pattern, spelling)
			} else {
				spelling == name or spelling.starts_with("${name}.") or spelling.starts_with("${name}/")
			}
			if matched {
				$issues = $issues.append({ rule: "architecture/import-boundary", message: "import ${spelling} is forbidden in ${scope_label}", start: imported.start, end: imported.end })
			}
		}
		$issues
	}

	## #194: Compile-time file import boundary rule using ImportGlob.
	forbidden_file_import : ImportScope.Scope, Str, Str -> List(Issue)
	forbidden_file_import = |scope, scope_label, pattern| {
		var $issues = []
		for file_import in scope.files {
			if ImportGlob.matches(pattern, file_import.raw_path) {
				$issues = $issues.append({ rule: "architecture/import-boundary", message: "file import ${Str.inspect(file_import.raw_path)} is forbidden in ${scope_label}", start: file_import.path_node.start, end: file_import.path_node.end })
			}
		}
		$issues
	}

	## #204: Forbid `dbg` expressions and statements.
	no_debug : RocSyntax.Parsed, Str -> List(Issue)
	no_debug = |p, scope_label| {
		p.nodes.keep_if(|n| n.kind == Debug).map(|n| { rule: "debug/dbg", message: "dbg expression is forbidden in ${scope_label}", start: n.start, end: n.start + 3 })
	}

	## #199: Forbid `...` placeholder expressions.
	no_placeholders : RocSyntax.Parsed, Str -> List(Issue)
	no_placeholders = |p, scope_label| {
		p.nodes.keep_if(|n| n.kind == Ellipsis).map(|n| { rule: "safety/placeholder", message: "placeholder expression (...) is forbidden in ${scope_label}", start: n.start, end: n.end })
	}

	## #193: Require nonempty contiguous `##` documentation before each static `expect`.
	expect_docs : RocSyntax.Parsed -> List(Issue)
	expect_docs = |p| {
		var $issues = []
		for expect_node in TestAccounting.discover_nodes(p) {
			if !PublicDocs.documented(p, expect_node.start) {
				$issues = $issues.append({ rule: "documentation/missing-expect-doc", message: "static expect requires nonempty ## documentation", start: expect_node.start, end: expect_node.start + 6 })
			}
		}
		$issues
	}

	## #206: Reject static `expect` declarations that trivially evaluate to True or x == x.
	tautological_expect : RocSyntax.Parsed -> List(Issue)
	tautological_expect = |p| {
		var $issues = []
		for expect_node in TestAccounting.discover_nodes(p) {
			match Ast.children(p, expect_node).first() {
				Ok(body) => {
					(final_expr, earlier_can_fail) = unwrap_block_tail(p, body)
					if final_expr.kind == Identifier and Ast.text(p, final_expr) == "True" and !earlier_can_fail {
						$issues = $issues.append({ rule: "tests/tautological-expect", message: "expect True cannot fail without an earlier failing statement", start: expect_node.start, end: expect_node.start + 6 })
					} else if is_self_equality(p, final_expr) {
						$issues = $issues.append({ rule: "tests/tautological-expect", message: "expect compares identical expressions with ==", start: expect_node.start, end: expect_node.start + 6 })
					}
				}
				Err(_) => {}
			}
		}
		$issues
	}

	## #198: Require crash messages to start with `name: reason` (optionally `Module.fn: reason`).
	crash_message_format : RocSyntax.Parsed, Bool -> List(Issue)
	crash_message_format = |p, require_module| {
		expected_form = if (require_module) "Module.fn: reason" else "name: reason"
		var $issues = []
		for crash_node in p.nodes.keep_if(|n| n.kind == Crash) {
			valid = match Ast.children(p, crash_node).first() {
				Ok(raw_msg) => valid_crash_message(p, Ast.unwrap_parens(p, raw_msg), require_module)
				Err(_) => False
			}
			if !valid {
				$issues = $issues.append({ rule: "safety/crash-message", message: "crash message must use \"${expected_form}\" form", start: crash_node.start, end: crash_node.end })
			}
		}
		$issues
	}

	## #197: Reject bare `Str` as the second type argument of `Try(ok, err)`.
	no_str_error : RocSyntax.Parsed -> List(Issue)
	no_str_error = |p| {
		var $issues = []
		for apply_node in p.nodes.keep_if(|n| n.kind == TypeApply) {
			match Ast.children(p, apply_node) {
				[base, _ok_arg, raw_err] if base.kind == TypeName and Ast.sig_text(p, base) == "Try" => {
					err_arg = Ast.unwrap_type_parens(p, raw_err)
					if err_arg.kind == TypeName {
						spelling = Ast.sig_text(p, err_arg)
						if spelling == "Str" or spelling == "Builtin.Str" {
							$issues = $issues.append({ rule: "errors/str-error", message: "avoid bare Str as Try error type; use descriptive tags", start: err_arg.start, end: err_arg.end })
						}
					}
				}
				_ => {}
			}
		}
		$issues
	}

	## #203: Reject tag unions containing both `Some(...)` and bare `None`.
	no_generic_optional : RocSyntax.Parsed -> List(Issue)
	no_generic_optional = |p| {
		var $issues = []
		for union in p.nodes.keep_if(|n| n.kind == TypeTagUnion) {
			var $has_some = False
			var $has_none = False
			for raw_item in Ast.children(p, union) {
				item = Ast.unwrap_type_parens(p, raw_item)
				if item.kind == TypeName and Ast.sig_text(p, item) == "None" {
					$has_none = True
				} else if item.kind == TypeApply {
					kids = Ast.children(p, item)
					match kids.first() {
						Ok(base) if base.kind == TypeName and Ast.sig_text(p, base) == "Some" and kids.len() >= 2 => {
							$has_some = True
						}
						_ => {}
					}
				}
			}
			if $has_some and $has_none {
				$issues = $issues.append({ rule: "types/generic-optional", message: "replace generic [Some(a), None] with tags naming the value and absence reason", start: union.start, end: union.end })
			}
		}
		$issues
	}

	## #195: Require a matching `name : ...` annotation for top-level (and optionally associated) lambdas.
	require_top_level_annotation : RocSyntax.Parsed, Bool -> List(Issue)
	require_top_level_annotation = |p, include_associated| {
		var $issues = check_scope_annotations(p, Ast.children(p, Ast.node(p, p.root)))
		if include_associated {
			for block in p.nodes.keep_if(|n| n.kind == AssociatedBlock) {
				$issues = $issues.concat(check_scope_annotations(p, Ast.children(p, block)))
			}
		}
		$issues
	}

	## #196: Require annotated functions returning `Bool` to match configured prefixes or allowlist.
	bool_function_prefix : RocSyntax.Parsed, List(Str), List(Str) -> List(Issue)
	bool_function_prefix = |p, prefixes, allow| {
		var $issues = check_scope_bool_prefixes(p, Ast.children(p, Ast.node(p, p.root)), prefixes, allow)
		for block in p.nodes.keep_if(|n| n.kind == AssociatedBlock) {
			$issues = $issues.concat(check_scope_bool_prefixes(p, Ast.children(p, block), prefixes, allow))
		}
		$issues
	}

	## #201: Reject `_ = effect!()` and `_x = effect!()` unless handled or allowlisted.
	no_discarded_effects : RocSyntax.Parsed, ImportScope.Scope, List(Str) -> List(Issue)
	no_discarded_effects = |p, scope, allow| {
		var $issues = []
		for decl in p.nodes.keep_if(|n| n.kind == Declaration) {
			match Ast.children(p, decl) {
				[pattern, raw_rhs] => {
					discarded = pattern.kind == WildcardPattern or (pattern.kind == IdentifierPattern and Ast.text(p, pattern).starts_with("_"))
					if discarded {
						match direct_effect_callee(p, Ast.unwrap_parens(p, raw_rhs)) {
							Ok(written) => {
								if !effect_allowed(scope, written, allow) {
									$issues = $issues.append({ rule: "errors/discarded-effect", message: "discarded effect call ${written}; handle its result or allowlist it", start: pattern.start, end: pattern.end })
								}
							}
							Err(None) => {}
						}
					}
				}
				_ => {}
			}
		}
		$issues
	}

	## #202: Reject unused private file-level value and type declarations.
	unused_declaration : RocSyntax.Parsed, Str, ImportScope.Scope -> List(Issue)
	unused_declaration = |p, path, scope| {
		top_items = Ast.children(p, Ast.node(p, p.root))
		module_name = Ast.filename_module_name(path)
		ident_tokens = p.tokens.keep_if(|t| (t.kind == LowerIdent or t.kind == UpperIdent) and !ImportScope.is_in_import(scope, t.start, t.end))
		var $issues = []
		for item in top_items {
			if item.kind == Declaration or item.kind == TypeDeclaration {
				binding_node = if item.kind == TypeDeclaration {
					header = Ast.children(p, item).first() ?? item
					if (header.kind == TypeHeader) Ast.children(p, header).first() ?? header else header
				} else {
					Ast.children(p, item).first() ?? item
				}
				valid_binding = if (item.kind == Declaration) binding_node.kind == IdentifierPattern else binding_node.kind == TypeName or binding_node.kind == Identifier
				if valid_binding {
					name = Ast.text(p, binding_node)
					excluded = name.is_empty() or name.starts_with("_") or scope.header.exposed_names.contains(name) or scope.header.mapped_names.contains(name) or (scope.header.kind == None and item.kind == TypeDeclaration and name == module_name)
					if !excluded {
						ann_spans = top_items.keep_if(|cand| cand.kind == TypeAnnotation and Ast.declaration_name(p, cand) == name).map(
							|cand| {
								name_tok = Ast.children(p, cand).first() ?? cand
								{ start: name_tok.start, end: name_tok.end }
							},
						)
						used = ident_tokens.any(
							|tok| {
								if tok.start >= item.start and tok.end <= item.end {
									return False
								}
								if ann_spans.any(|span| tok.start >= span.start and tok.end <= span.end) {
									return False
								}
								Ast.token_text(p, tok) == name
							},
						)
						if !used {
							$issues = $issues.append({ rule: "code/unused-declaration", message: "private declaration ${name} is never referenced in this file", start: binding_node.start, end: binding_node.end })
						}
					}
				}
			}
		}
		$issues
	}

	## #205: Reject unused module imports, exposed items and compile-time file imports.
	unused_import : RocSyntax.Parsed, ImportScope.Scope -> List(Issue)
	unused_import = |p, scope| {
		ref_names = p.tokens.keep_if(|t| (t.kind == LowerIdent or t.kind == UpperIdent) and !ImportScope.is_in_import(scope, t.start, t.end)).map(|t| Ast.token_text(p, t))
		var $issues = []
		for mod in scope.modules {
			if !mod.has_wildcard {
				if mod.exposed.is_empty() {
					if !ref_names.contains(mod.bound_name) {
						span_node = match mod.alias_node {
							Ok(alias) => alias
							Err(_) => mod.path_node
						}
						$issues = $issues.append({ rule: "code/unused-import", message: "import ${mod.bound_name} is never referenced in this file", start: span_node.start, end: span_node.end })
					}
				} else {
					for item in mod.exposed {
						if !ref_names.contains(item.bound) {
							$issues = $issues.append({ rule: "code/unused-import", message: "exposed import ${item.bound} from ${mod.path_text} is never referenced in this file", start: item.node.start, end: item.node.end })
						}
					}
				}
			}
		}
		for file_import in scope.files {
			if !ref_names.contains(file_import.bound_name) {
				$issues = $issues.append({ rule: "code/unused-import", message: "file import ${file_import.bound_name} is never referenced in this file", start: file_import.name_node.start, end: file_import.name_node.end })
			}
		}
		$issues
	}

	## #207: Forbid qualified references to a named function, resolving import aliases and exposing lists.
	forbidden_reference : RocSyntax.Parsed, ImportScope.Scope, Str, Str -> List(Issue)
	forbidden_reference = |p, scope, target_name, replacement| {
		target_segments = target_name.split_on(".")
		suffix_note = if (replacement.is_empty()) "" else "; use ${replacement} instead"
		# Track spans of child FieldAccess nodes so `A.B.c` is checked once at its root.
		var $nested_access = []
		for n in p.nodes {
			if n.kind == FieldAccess {
				kids = Ast.children(p, n)
				match kids.first() {
					Ok(left) if left.kind == FieldAccess => {
						$nested_access = $nested_access.append({ start: left.start, end: left.end })
					}
					_ => {}
				}
			}
		}
		var $rhs_idents = []
		for n in p.nodes {
			if n.kind == FieldAccess {
				kids = Ast.children(p, n)
				match kids.get(1) {
					Ok(right) if right.kind == Identifier => {
						$rhs_idents = $rhs_idents.append({ start: right.start, end: right.end })
					}
					_ => {}
				}
			}
		}
		var $issues = []
		for n in p.nodes {
			if n.kind == FieldAccess and !$nested_access.any(|s| s.start == n.start and s.end == n.end) and !ImportScope.is_in_import(scope, n.start, n.end) {
				match Ast.field_chain(p, n) {
					Ok((_root, segments)) => {
						first = segments.first() ?? ""
						if Ast.is_upper_start(first) and matches_forbidden_chain(scope, segments, target_name, target_segments) {
							written = Str.join_with(segments, ".")
							$issues = $issues.append({ rule: "architecture/forbidden-reference", message: "reference to ${written} is forbidden${suffix_note}", start: n.start, end: n.end })
						}
					}
					Err(NotChain) => {}
				}
			} else if n.kind == Identifier and !ImportScope.is_in_import(scope, n.start, n.end) and !$rhs_idents.any(|s| s.start == n.start and s.end == n.end) {
				ident = Ast.text(p, n)
				resolved = ImportScope.resolve_exposed_refs(scope, ident)
				matched = resolved.any(
					|ref| {
						if target_segments.len() == 2 {
							target_name == "${ref.module_name}.${ref.item_name}"
						} else {
							target_name == "${ref.full_path}.${ref.item_name}"
						}
					},
				)
				if matched {
					$issues = $issues.append({ rule: "architecture/forbidden-reference", message: "reference to ${ident} (${target_name}) is forbidden${suffix_note}", start: n.start, end: n.end })
				}
			}
		}
		$issues
	}
}

unwrap_block_tail : RocSyntax.Parsed, RocSyntax.Node -> (RocSyntax.Node, Bool)
unwrap_block_tail = |p, initial| {
	var $current = Ast.unwrap_parens(p, initial)
	var $earlier_can_fail = False
	while $current.kind == Block {
		kids = Ast.children(p, $current)
		if kids.is_empty() {
			return ($current, $earlier_can_fail)
		}
		for stmt in kids.drop_last(1) {
			if Ast.has_subtree(p, stmt, |n| n.kind == Suffix or n.kind == Expect or n.kind == Crash or n.kind == Ellipsis) {
				$earlier_can_fail = True
			}
		}
		last = kids.last() ?? $current
		tail = if (last.kind == ExpressionStatement) Ast.children(p, last).first() ?? last else last
		$current = Ast.unwrap_parens(p, tail)
	}
	($current, $earlier_can_fail)
}

is_self_equality : RocSyntax.Parsed, RocSyntax.Node -> Bool
is_self_equality = |p, expr| {
	if expr.kind != Binary {
		return False
	}
	match Ast.children(p, expr) {
		[left, right] => {
			between = Ast.sig_tokens(p, left.end, right.start)
			match between {
				[op] if op.kind == Operator and Ast.token_text(p, op) == "==" => {
					ltoks = Ast.sig_tokens(p, left.start, left.end).map(|t| (t.kind, Ast.token_text(p, t)))
					rtoks = Ast.sig_tokens(p, right.start, right.end).map(|t| (t.kind, Ast.token_text(p, t)))
					!ltoks.is_empty() and ltoks == rtoks
				}
				_ => False
			}
		}
		_ => False
	}
}

valid_crash_message : RocSyntax.Parsed, RocSyntax.Node, Bool -> Bool
valid_crash_message = |p, node, require_module| {
	if node.kind != StringLiteral and node.kind != MultilineStringLiteral {
		return False
	}
	kids = Ast.children(p, node)
	first = match kids.first() {
		Ok(seg) if seg.kind == StringSegment => Ast.text(p, seg)
		_ => return False
	}
	bytes = first.to_utf8()
	var $i = 0.U64
	var $dots = 0.U64
	var $seg_len = 0.U64
	var $done = False
	while !$done {
		b = bytes.get($i) ?? 0
		if $seg_len == 0 {
			if ident_start_byte(b) {
				$seg_len = 1
				$i = $i + 1
			} else {
				return False
			}
		} else if ident_cont_byte(b) {
			$seg_len = $seg_len + 1
			$i = $i + 1
		} else if b == '.' {
			$dots = $dots + 1
			$seg_len = 0
			$i = $i + 1
		} else {
			$done = True
		}
	}
	if $seg_len == 0 {
		return False
	}
	if require_module and $dots == 0 {
		return False
	}
	if (bytes.get($i) ?? 0) == '!' {
		$i = $i + 1
	}
	if (bytes.get($i) ?? 0) != ':' or (bytes.get($i + 1) ?? 0) != ' ' {
		return False
	}
	rest_first = Str.from_utf8_lossy(bytes.drop_first($i + 2)).trim()
	if !rest_first.is_empty() {
		return True
	}
	kids.drop_first(1).any(
		|child| {
			if child.kind == Interpolation {
				True
			} else if child.kind == StringSegment {
				!Ast.text(p, child).trim().is_empty()
			} else {
				False
			}
		},
	)
}

ident_start_byte : U8 -> Bool
ident_start_byte = |b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_'

ident_cont_byte : U8 -> Bool
ident_cont_byte = |b| ident_start_byte(b) or (b >= '0' and b <= '9')

check_scope_annotations : RocSyntax.Parsed, List(RocSyntax.Node) -> List(SyntaxRules.Issue)
check_scope_annotations = |p, items| {
	annotated = items.keep_if(|n| n.kind == TypeAnnotation).map(|n| Ast.declaration_name(p, n))
	var $issues = []
	for item in items.keep_if(|n| n.kind == Declaration) {
		match Ast.children(p, item) {
			[pattern, raw_rhs] if pattern.kind == IdentifierPattern and Ast.unwrap_parens(p, raw_rhs).kind == Lambda => {
				name = Ast.text(p, pattern)
				if !name.is_empty() and !annotated.contains(name) {
					$issues = $issues.append({ rule: "types/missing-annotation", message: "top-level function ${name} requires a type annotation", start: pattern.start, end: pattern.end })
				}
			}
			_ => {}
		}
	}
	$issues
}

check_scope_bool_prefixes : RocSyntax.Parsed, List(RocSyntax.Node), List(Str), List(Str) -> List(SyntaxRules.Issue)
check_scope_bool_prefixes = |p, items, prefixes, allow| {
	var $issues = []
	for item in items.keep_if(|n| n.kind == TypeAnnotation) {
		kids = Ast.children(p, item)
		match (kids.first(), kids.get(1)) {
			(Ok(name_node), Ok(raw_ty)) if name_node.kind == Identifier => {
				var $ty = Ast.unwrap_type_parens(p, raw_ty)
				if $ty.kind == TypeFunction {
					while $ty.kind == TypeFunction {
						$ty = Ast.unwrap_type_parens(p, Ast.children(p, $ty).last() ?? $ty)
					}
					if $ty.kind == TypeName and Ast.sig_text(p, $ty) == "Bool" {
						name = Ast.text(p, name_node)
						if !name.is_empty() and !allow.contains(name) and !prefixes.any(|pfx| name.starts_with(pfx)) {
							$issues = $issues.append({ rule: "naming/bool-prefix", message: "function ${name} returning Bool should start with one of: ${Str.join_with(prefixes, ", ")}", start: name_node.start, end: name_node.end })
						}
					}
				}
			}
			_ => {}
		}
	}
	$issues
}

direct_effect_callee : RocSyntax.Parsed, RocSyntax.Node -> Try(Str, [None])
direct_effect_callee = |p, rhs| {
	callee = match rhs.kind {
		Call => Ast.children(p, rhs).first()
		ArrowCall | MethodArrowCall => {
			match Ast.children(p, rhs).get(1) {
				Ok(target) => {
					unwrapped = Ast.unwrap_parens(p, target)
					if (unwrapped.kind == Call) Ast.children(p, unwrapped).first() else Ok(unwrapped)
				}
				Err(_) => Err(NotFound)
			}
		}
		_ => Err(NotFound)
	}
	match callee {
		Ok(target) => {
			written = Ast.sig_text(p, Ast.unwrap_parens(p, target))
			if (!written.is_empty() and written.ends_with("!")) Ok(written) else Err(None)
		}
		Err(_) => Err(None)
	}
}

effect_allowed : ImportScope.Scope, Str, List(Str) -> Bool
effect_allowed = |scope, written, allow| {
	if allow.contains(written) {
		return True
	}
	parts = written.split_on(".")
	if parts.len() >= 2 {
		first = parts.first() ?? ""
		rest = Str.join_with(parts.drop_first(1), ".")
		for full_path in ImportScope.resolve_module_paths(scope, first) {
			mod_name = ImportScope.last_module_segment(full_path)
			if allow.contains("${mod_name}.${rest}") or allow.contains("${full_path}.${rest}") {
				return True
			}
		}
	}
	False
}

matches_forbidden_chain : ImportScope.Scope, List(Str), Str, List(Str) -> Bool
matches_forbidden_chain = |scope, segments, target_name, target_segments| {
	if segments == target_segments {
		return True
	}
	first = segments.first() ?? ""
	rest = segments.drop_first(1)
	if rest.is_empty() {
		return False
	}
	rest_joined = Str.join_with(rest, ".")
	for full_path in ImportScope.resolve_module_paths(scope, first) {
		if target_segments.len() == 2 {
			mod_name = ImportScope.last_module_segment(full_path)
			if "${mod_name}.${rest_joined}" == target_name {
				return True
			}
		} else if "${full_path}.${rest_joined}" == target_name {
			return True
		}
	}
	False
}
