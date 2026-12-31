import Ast
import parser.RocSyntax

## Checks source-declared public definitions without resolving imported symbols.
PublicDocs :: [].{

	## A missing-documentation finding or incomplete-analysis byte span.
	Issue : { rule : Str, message : Str, start : U64, end : U64 }

	## True when contiguous preceding `##` comment lines on their own line attach
	## to `start` with at least one nonempty trimmed body.
	documented : RocSyntax.Parsed, U64 -> Bool
	documented = |parsed, start| {
		before = parsed.tokens.keep_if(|token| token.end <= start and token.kind != EndOfFile)
		var $index = before.len()
		var $nonempty = False
		while $index > 0 {
			$index = $index - 1
			token = before.get($index) ?? { kind: EndOfFile, start: 0, end: 0 }
			spelling = Ast.token_text(parsed, token)
			if token.kind == Whitespace {
				if spelling.to_utf8().keep_if(|byte| byte == 10).len() > 1 {
					return $nonempty
				}
			} else if token.kind == Comment and spelling.starts_with("##") and own_line(parsed, token.start) {
				body = Str.from_utf8_lossy(spelling.to_utf8().drop_first(2)).trim()
				$nonempty = $nonempty or !body.is_empty()
			} else {
				return $nonempty
			}
		}
		$nonempty
	}

	## A path is necessary: headerless type modules expose the filename's type.
	check : Str, RocSyntax.Parsed -> List(Issue)
	check = |path, parsed| {
		if !Ast.complete(parsed) {
			return [problem(0, 0, "documentation/incomplete", "documentation analysis requires a complete parse")]
		}
		items = Ast.children(parsed, Ast.node(parsed, parsed.root))
		headers = items.keep_if(|item| item.kind == Header)
		if headers.is_empty() {
			name = Ast.filename_module_name(path)
			public_items = items.keep_if(|item| item.kind == TypeDeclaration and Ast.declaration_name(parsed, item) == name)
			if public_items.is_empty() {
				if Ast.is_upper_start(name) {
					return [problem(0, 0, "documentation/incomplete", "type module ${name} has no matching top-level type declaration")]
				}
				return []
			}
			return inspect_items(parsed, public_items)
		}
		header = headers.first() ?? Ast.node(parsed, parsed.root)
		package_header = Ast.header_keyword(parsed, header) == "package"
		var $issues = []
		for exposed in Ast.children(parsed, header).keep_if(|item| item.kind == ExposedItem or item.kind == ExposedWildcard) {
			name_node = Ast.children(parsed, exposed).first() ?? exposed
			name = Ast.text(parsed, name_node)
			if exposed.kind == ExposedWildcard or name_node.kind == FieldAccess {
				$issues = $issues.append(problem(exposed.start, exposed.end, "documentation/incomplete", "cannot establish documentation of reexport ${name} from this file"))
			} else {
				# Package uppercase exposures name modules in other files, not local definitions.
				if !(package_header and Ast.is_upper_start(name)) {
					definitions = items.keep_if(|item| is_definition(item) and Ast.declaration_name(parsed, item) == name)
					if definitions.is_empty() {
						$issues = $issues.append(problem(exposed.start, exposed.end, "documentation/incomplete", "exposed name ${name} has no local declaration; imported documentation cannot be checked"))
					} else {
						$issues = $issues.concat(inspect_items(parsed, definitions))
					}
				}
			}
		}
		$issues
	}
}

problem = |start, end, rule, message| { start, end, rule, message }

is_definition = |item| item.kind == Declaration or item.kind == TypeAnnotation or item.kind == TypeDeclaration

inspect_items : RocSyntax.Parsed, List(RocSyntax.Node) -> List(PublicDocs.Issue)
inspect_items = |parsed, items| {
	var $issues = []
	var $seen = []
	for item in items.keep_if(is_definition) {
		name = Ast.declaration_name(parsed, item)
		if name.is_empty() {
			$issues = $issues.append(problem(item.start, item.end, "documentation/incomplete", "public binding pattern is unsupported"))
		} else if !$seen.contains(name) {
			$seen = $seen.append(name)
			group = items.keep_if(|candidate| is_definition(candidate) and Ast.declaration_name(parsed, candidate) == name)
			if !group.any(|candidate| PublicDocs.documented(parsed, candidate.start)) {
				$issues = $issues.append(problem(item.start, item.start + name.to_utf8().len(), "documentation/public", "public definition ${name} requires nonempty ## documentation"))
			}
			for declaration in group.keep_if(|candidate| candidate.kind == TypeDeclaration) {
				for block in Ast.children(parsed, declaration).keep_if(|child| child.kind == AssociatedBlock) {
					$issues = $issues.concat(inspect_items(parsed, Ast.children(parsed, block)))
				}
			}
		}
	}
	$issues
}

# A trailing comment belongs to preceding code, not the next declaration.
own_line = |parsed, start| {
	var $index = start
	while $index > 0 {
		$index = $index - 1
		byte = parsed.source.get($index) ?? 0
		if byte == 10 {
			return True
		}
		if byte != 32 and byte != 9 and byte != 13 {
			return False
		}
	}
	True
}
