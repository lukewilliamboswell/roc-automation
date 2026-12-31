import parser.RocSyntax

## Shared syntax-tree helpers for read-only Roc source rules.
Ast :: [].{

	## True when parsing consumed the whole file with no diagnostics.
	complete : RocSyntax.Parsed -> Bool
	complete = |p| p.status == Complete and p.consumed and p.diagnostics.is_empty()

	## Fetch a node by index, returning an empty ErrorNode when out of bounds.
	node : RocSyntax.Parsed, U64 -> RocSyntax.Node
	node = |p, index| p.nodes.get(index) ?? { kind: ErrorNode, start: 0, end: 0, children_start: 0, children_len: 0 }

	## Direct child indices of a node.
	child_indices : RocSyntax.Parsed, RocSyntax.Node -> List(U64)
	child_indices = |p, parent| p.children.sublist({ start: parent.children_start, len: parent.children_len })

	## Direct child nodes of a node.
	children : RocSyntax.Parsed, RocSyntax.Node -> List(RocSyntax.Node)
	children = |p, parent| child_indices(p, parent).map(|index| node(p, index))

	## Exact source slice covered by a node's byte span.
	text : RocSyntax.Parsed, RocSyntax.Node -> Str
	text = |p, span| Str.from_utf8_lossy(p.source.sublist({ start: span.start, len: span.end - span.start }))

	## Exact source slice covered by a token's byte span.
	token_text : RocSyntax.Parsed, RocSyntax.Token -> Str
	token_text = |p, token| Str.from_utf8_lossy(p.source.sublist({ start: token.start, len: token.end - token.start }))

	## Significant (non-trivia, non-EOF) tokens whose spans lie within [start, end].
	sig_tokens : RocSyntax.Parsed, U64, U64 -> List(RocSyntax.Token)
	sig_tokens = |p, start, end| p.tokens.keep_if(|t| t.start >= start and t.end <= end and t.kind != Whitespace and t.kind != Comment and t.kind != EndOfFile)

	## Concatenated spelling of significant tokens within a node's span.
	sig_text : RocSyntax.Parsed, RocSyntax.Node -> Str
	sig_text = |p, n| Str.join_with(sig_tokens(p, n.start, n.end).map(|t| token_text(p, t)), "")

	## Unwrap outer Parenthesized expression wrappers.
	unwrap_parens : RocSyntax.Parsed, RocSyntax.Node -> RocSyntax.Node
	unwrap_parens = |p, initial| {
		var $current = initial
		while $current.kind == Parenthesized {
			kids = children(p, $current)
			match kids {
				[inner] => {
					$current = inner
				}
				_ => return $current
			}
		}
		$current
	}

	## Unwrap outer TypeParenthesized wrappers.
	unwrap_type_parens : RocSyntax.Parsed, RocSyntax.Node -> RocSyntax.Node
	unwrap_type_parens = |p, initial| {
		var $current = initial
		while $current.kind == TypeParenthesized {
			kids = children(p, $current)
			match kids {
				[inner] => {
					$current = inner
				}
				_ => return $current
			}
		}
		$current
	}

	## Name bound by a Declaration, TypeAnnotation, or TypeDeclaration node.
	declaration_name : RocSyntax.Parsed, RocSyntax.Node -> Str
	declaration_name = |p, item| {
		binding = children(p, item).first() ?? item
		if binding.kind == TypeHeader {
			text(p, children(p, binding).first() ?? binding)
		} else if binding.kind == IdentifierPattern or binding.kind == Identifier {
			text(p, binding)
		} else {
			""
		}
	}

	## True when a name begins with an ASCII uppercase letter.
	is_upper_start : Str -> Bool
	is_upper_start = |name| {
		first = name.to_utf8().first() ?? 0
		first >= 'A' and first <= 'Z'
	}

	## True when any node in the subtree rooted at `root` matches `predicate`.
	has_subtree : RocSyntax.Parsed, RocSyntax.Node, (RocSyntax.Node -> Bool) -> Bool
	has_subtree = |p, root, predicate| {
		var $stack = [root]
		while !$stack.is_empty() {
			current = $stack.last() ?? root
			$stack = $stack.drop_last(1)
			if predicate(current) {
				return True
			}
			for child in children(p, current) {
				$stack = $stack.append(child)
			}
		}
		False
	}

	## Extract the written raw string path inside a FileImport's StringLiteral node.
	file_import_raw_path : RocSyntax.Parsed, RocSyntax.Node -> Try(Str, [Unsupported])
	file_import_raw_path = |p, path_node| {
		if path_node.kind != StringLiteral {
			return Err(Unsupported)
		}
		kids = children(p, path_node)
		match kids {
			[segment] if segment.kind == StringSegment => Ok(text(p, segment))
			[] => Ok("")
			_ => Err(Unsupported)
		}
	}

	## Unwrap a FieldAccess chain rooted at an Identifier into (root_node, segments).
	field_chain : RocSyntax.Parsed, RocSyntax.Node -> Try((RocSyntax.Node, List(Str)), [NotChain])
	field_chain = |p, target| {
		var $segments = []
		var $current = target
		while $current.kind == FieldAccess {
			kids = children(p, $current)
			match kids {
				[left, right] if right.kind == Identifier => {
					$segments = $segments.append(text(p, right))
					$current = left
				}
				_ => return Err(NotChain)
			}
		}
		if $current.kind != Identifier {
			return Err(NotChain)
		}
		all = $segments.append(text(p, $current))
		var $ordered = []
		var $i = all.len()
		while $i > 0 {
			$i = $i - 1
			match all.get($i) {
				Ok(seg) => {
					$ordered = $ordered.append(seg)
				}
				Err(_) => {}
			}
		}
		Ok(($current, $ordered))
	}

	## Header keyword text for a Header node, or "" if unrecognized.
	header_keyword : RocSyntax.Parsed, RocSyntax.Node -> Str
	header_keyword = |p, header| {
		first = sig_tokens(p, header.start, header.end).first()
		match first {
			Ok(tok) => token_text(p, tok)
			Err(_) => ""
		}
	}

	## Type-module name derived from a `.roc` filename path.
	filename_module_name : Str -> Str
	filename_module_name = |path| (path.split_on("/").last() ?? "").drop_suffix(".roc")
}
