import parser.RocSyntax
import ConstantData

## Pure, read-only validation of repository compiler pins and script dependency headers.
CompilerPins :: [].{
	BlueprintInfo : {
		compiler : Try(Str, Str),
		roc_packages : List(Str),
		has_roc_packages : Bool,
	}

	Issue : { rule : Str, message : Str, start : U64, end : U64 }

	shebang = "#!/usr/bin/env roc-stable"

	legacy_pin_files = [".roc-version", ".github/roc-nightly.json"]

	default_excludes = [
		".git/**",
		".blueprint/**",
		".docs-out/**",
		".docs-test/**",
		"dist/**",
		"target/**",
		"node_modules/**",
		"**/.git/**",
		"**/.blueprint/**",
		"**/node_modules/**",
	]

	valid_compiler_tag : Str -> Bool
	valid_compiler_tag = |tag| {
		bytes = tag.to_utf8()
		!bytes.is_empty()
			and bytes.len() <= 128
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

	## Extract tooling compiler (`roc-stable`) and declared `RocPackages` from
	## `Blueprint.roc` as inert syntax data without executing candidate code.
	extract_blueprint : Str -> Try(BlueprintInfo, Str)
	extract_blueprint = |source| {
		if source.to_utf8().len() > 1048576 {
			return Err("Blueprint source exceeds 1 MiB")
		}
		p = RocSyntax.parse_str(source, {})
		if !complete(p) {
			return Err("Blueprint must parse completely without diagnostics")
		}
		declarations = children(p, node(p, p.root)).keep_if(|n| n.kind == Declaration)
		if declarations.len() > 10000 {
			return Err("Blueprint has too many top-level definitions")
		}
		var $bindings = []
		for decl in declarations {
			match children(p, decl) {
				[binding, expression] if binding.kind == IdentifierPattern => {
					key = text(p, binding)
					if $bindings.any(|(old, _)| old == key) {
						return Err("Blueprint has duplicate top-level definition ${key}")
					}
					$bindings = $bindings.append((key, expression))
				}
				_ => {}
			}
		}

		var $compiler_results = []
		var $roc_packages = []
		var $has_roc_packages = False

		for call_node in p.nodes.keep_if(|n| n.kind == Call) {
			parts = children(p, call_node)
			callee = parts.first() ?? call_node
			args = parts.drop_first(1)
			name = call_name(p, callee)
			if name == "Command" {
				if is_roc_stable_arg(p, $bindings, args) {
					if args.len() != 2 {
						$compiler_results = $compiler_results.append(Err("Command(\"roc-stable\", ...) requires 2 arguments"))
					} else {
						target_node = args.get(1) ?? call_node
						$compiler_results = $compiler_results.append(resolve_command_compiler(p, $bindings, target_node))
					}
				}
			} else if name == "Fetch" or name == "Program" {
				if is_roc_stable_arg(p, $bindings, args) {
					if args.len() != 2 {
						$compiler_results = $compiler_results.append(Err("${name}(\"roc-stable\", ...) requires 2 arguments"))
					} else {
						recipe_node = args.get(1) ?? call_node
						if !(name == "Program" and is_nested_roc_stable_fetch(p, $bindings, recipe_node)) {
							$compiler_results = $compiler_results.append(resolve_recipe_compiler(p, $bindings, recipe_node, [], 0))
						}
					}
				}
			} else if name == "RocPackages" {
				if args.len() != 1 {
					return Err("RocPackages requires a single list argument")
				}
				list_node = args.get(0) ?? call_node
				urls = resolve_string_list(p, $bindings, list_node, [], 0)?
				$roc_packages = $roc_packages.concat(urls)
				$has_roc_packages = True
			}
		}

		compiler = combine_compiler_results($compiler_results)
		Ok({ compiler, roc_packages: $roc_packages, has_roc_packages: $has_roc_packages })
	}

	## Check one `.roc` source file for script pin/shebang/dependency rules or
	## product no-compiler-pin rules.
	check_source : {
		path : Str,
		source : List(U8),
		compiler : Str,
		scripts_dir : Str,
		roc_packages : List(Str),
		check_roc_packages : Bool,
	} -> List(Issue)
	check_source = |input| {
		text_content = match Str.from_utf8(input.source) {
			Ok(value) => value
			Err(_) => return [{ rule: "syntax/incomplete", message: "invalid UTF-8 text", start: 0, end: input.source.len() }]
		}
		p = RocSyntax.parse_bytes(input.source, {})
		if !complete(p) {
			at = match p.diagnostics.first() {
				Ok(d) => d.problem.span.start
				Err(_) => 0
			}
			return [{ rule: "syntax/incomplete", message: "analysis incomplete: ${Str.inspect(p.status)}", start: at, end: at }]
		}
		is_script = input.path == input.scripts_dir or input.path.starts_with("${input.scripts_dir}/")
		headers = p.nodes.keep_if(|n| n.kind == Header)
		var $issues = []
		for header in headers {
			kind = header_kind(p, header)
			if is_script {
				if kind == "app" {
					first_line = strip_cr(text_content.split_on("\n").first() ?? "")
					if first_line != shebang {
						$issues = $issues.append({
							rule: "pins/shebang",
							message: "script app must start with ${shebang} on line 1",
							start: 0,
							end: 0,
						})
					}
					dep_fields = header_dependency_fields(p, header)
					roc_fields = dep_fields.keep_if(|f| f.name == "roc")
					if roc_fields.is_empty() {
						$issues = $issues.append({
							rule: "pins/compiler-pin",
							message: "script app header must declare roc: \"${input.compiler}\"",
							start: header.start,
							end: header.start,
						})
					} else {
						for field in roc_fields {
							match field.value {
								Ok(actual) if actual == input.compiler => {}
								Ok(actual) => {
									$issues = $issues.append({
										rule: "pins/compiler-pin",
										message: "script app header declares roc: \"${actual}\", expected \"${input.compiler}\"",
										start: field.start,
										end: field.end,
									})
								}
								Err(problem) => {
									$issues = $issues.append({
										rule: "pins/compiler-pin",
										message: "script app header has invalid roc pin (${problem}), expected \"${input.compiler}\"",
										start: field.start,
										end: field.end,
									})
								}
							}
						}
					}
					if input.check_roc_packages {
						for field in dep_fields {
							if field.name != "roc" {
								match field.value {
									Ok(url) if url.starts_with("https://") or url.starts_with("http://") => {
										if !input.roc_packages.contains(url) {
											$issues = $issues.append({
												rule: "pins/roc-packages",
												message: "header dependency URL \"${url}\" is not declared in Blueprint RocPackages",
												start: field.start,
												end: field.end,
											})
										}
									}
									_ => {}
								}
							}
						}
					}
				}
			} else if ["app", "package", "platform"].contains(kind) {
				dep_fields = header_dependency_fields(p, header)
				for field in dep_fields.keep_if(|f| f.name == "roc") {
					$issues = $issues.append({
						rule: "pins/no-compiler-pin",
						message: "product ${kind} header must not declare a roc compiler pin",
						start: field.start,
						end: field.end,
					})
				}
			}
		}
		$issues
	}

	## Emit file-specific findings for stale legacy pin files present at repository root.
	check_legacy_files : List(Str) -> List({ path : Str, issue : Issue })
	check_legacy_files = |present| present.map(
		|path| {
			path,
			issue: {
				rule: "pins/legacy-file",
				message: "stale legacy compiler pin file must be removed",
				start: 0,
				end: 0,
			},
		},
	)
}

complete = |p| p.status == Complete and p.consumed and p.diagnostics.is_empty()

node = |p, index| p.nodes.get(index) ?? { kind: ErrorNode, start: 0, end: 0, children_start: 0, children_len: 0 }

children = |p, n| p.children.sublist({ start: n.children_start, len: n.children_len }).map(|index| node(p, index))

text = |p, n| Str.from_utf8_lossy(p.source.sublist({ start: n.start, len: n.end - n.start }))

strip_cr = |line| if (line.ends_with("\r")) Str.from_utf8_lossy(line.to_utf8().drop_last(1)) else line

call_name : RocSyntax.Parsed, RocSyntax.Node -> Str
call_name = |p, callee| match callee.kind {
	Identifier => text(p, callee)
	FieldAccess => match children(p, callee) {
		[_, field] => text(p, field)
		_ => ""
	}
	_ => ""
}

is_roc_stable_arg = |p, bindings, args| match args.first() {
	Ok(first_arg) => resolve_string(p, bindings, first_arg, [], 0) == Ok("roc-stable")
	Err(_) => False
}

is_nested_roc_stable_fetch = |p, bindings, raw_node| {
	unwrapped = unwrap_parens(p, raw_node)
	if unwrapped.kind != Call {
		return False
	}
	parts = children(p, unwrapped)
	callee = parts.first() ?? unwrapped
	args = parts.drop_first(1)
	call_name(p, callee) == "Fetch" and is_roc_stable_arg(p, bindings, args)
}

unwrap_parens : RocSyntax.Parsed, RocSyntax.Node -> RocSyntax.Node
unwrap_parens = |p, n| {
	var $cur = n
	var $steps = 0.U64
	while $cur.kind == Parenthesized and $steps < 32 {
		match children(p, $cur) {
			[inner] => {
				$cur = inner
			}
			_ => return $cur
		}
		$steps = $steps + 1
	}
	$cur
}

resolve_command_compiler : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node -> Try(Str, Str)
resolve_command_compiler = |p, bindings, target_node| {
	target = resolve_string(p, bindings, target_node, [], 0)
		.map_err(|reason| "unsupported roc-stable Command target: ${reason}")?
	tag = if target.starts_with("nix#rocpkgs.") {
		Str.from_utf8_lossy(target.to_utf8().drop_first(12))
	} else if target.starts_with("rocpkgs.") {
		Str.from_utf8_lossy(target.to_utf8().drop_first(8))
	} else {
		return Err("unsupported roc-stable Command target \"${target}\"")
	}
	if !CompilerPins.valid_compiler_tag(tag) {
		return Err("invalid roc-stable compiler tag \"${tag}\"")
	}
	Ok(tag)
}

resolve_recipe_compiler : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node, List(Str), U64 -> Try(Str, Str)
resolve_recipe_compiler = |p, bindings, raw_node, active, depth| {
	if depth >= 32 {
		return Err("roc-stable declaration nesting limit exceeded")
	}
	n = unwrap_parens(p, raw_node)
	match n.kind {
		Identifier => {
			ident = text(p, n)
			if active.contains(ident) {
				return Err("cyclic roc-stable reference ${ident}")
			}
			match bindings.find_first(|(key, _)| key == ident) {
				Ok((_, bound)) => resolve_recipe_compiler(p, bindings, bound, active.append(ident), depth + 1)
				Err(_) => Err("unsupported roc-stable declaration ${ident}")
			}
		}
		FieldAccess => {
			resolved = resolve_node_field(p, bindings, n, active, depth)?
			resolve_recipe_compiler(p, bindings, resolved, active, depth + 1)
		}
		StringLiteral => {
			url = resolve_string(p, bindings, n, active, depth)
				.map_err(|reason| "unsupported roc-stable URL: ${reason}")?
			compiler_from_url(url)
		}
		Record => {
			match find_record_field(p, n, "url") {
				Ok(url_node) => {
					url = resolve_string(p, bindings, url_node, active, depth)
						.map_err(|reason| "unsupported roc-stable URL: ${reason}")?
					compiler_from_url(url)
				}
				Err(_) => Err("unsupported roc-stable record declaration")
			}
		}
		Call => {
			parts = children(p, n)
			callee = parts.first() ?? n
			args = parts.drop_first(1)
			recipe = call_name(p, callee)
			if recipe == "roc_nightly" or recipe == "roc_release" {
				if args.len() != 1 {
					return Err("${recipe} requires 1 argument")
				}
				arg = args.get(0) ?? n
				tag = resolve_string(p, bindings, arg, active, depth)
					.map_err(|reason| "unsupported ${recipe} argument: ${reason}")?
				if !CompilerPins.valid_compiler_tag(tag) {
					return Err("invalid roc-stable compiler tag \"${tag}\"")
				}
				Ok(tag)
			} else if args.len() == 1 {
				arg = args.get(0) ?? n
				match resolve_string(p, bindings, arg, active, depth) {
					Ok(url) => compiler_from_url(url)
					Err(_) => Err("unsupported roc-stable recipe ${recipe}")
				}
			} else {
				Err("unsupported roc-stable recipe ${recipe}")
			}
		}
		_ => Err("unsupported roc-stable declaration")
	}
}

compiler_from_url : Str -> Try(Str, Str)
compiler_from_url = |url| {
	nightlies_prefix = "https://github.com/roc-lang/nightlies/releases/download/"
	releases_prefix = "https://github.com/roc-lang/roc/releases/download/"
	rest = if url.starts_with(nightlies_prefix) {
		Str.from_utf8_lossy(url.to_utf8().drop_first(nightlies_prefix.to_utf8().len()))
	} else if url.starts_with(releases_prefix) {
		Str.from_utf8_lossy(url.to_utf8().drop_first(releases_prefix.to_utf8().len()))
	} else {
		return Err("unsupported roc-stable download URL \"${url}\"")
	}
	tag = rest.split_on("/").first() ?? ""
	if !CompilerPins.valid_compiler_tag(tag) {
		return Err("invalid roc-stable tag in URL \"${url}\"")
	}
	Ok(tag)
}

resolve_string_list : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node, List(Str), U64 -> Try(List(Str), Str)
resolve_string_list = |p, bindings, raw_node, active, depth| {
	if depth >= 32 {
		return Err("RocPackages nesting limit exceeded")
	}
	n = unwrap_parens(p, raw_node)
	match n.kind {
		ListLiteral => {
			var $urls = []
			for item in children(p, n) {
				url = resolve_string(p, bindings, item, active, depth + 1)
					.map_err(|reason| "unsupported RocPackages entry: ${reason}")?
				$urls = $urls.append(url)
			}
			Ok($urls)
		}
		Identifier => {
			ident = text(p, n)
			if active.contains(ident) {
				return Err("cyclic RocPackages reference ${ident}")
			}
			match bindings.find_first(|(key, _)| key == ident) {
				Ok((_, bound)) => resolve_string_list(p, bindings, bound, active.append(ident), depth + 1)
				Err(_) => Err("unknown RocPackages reference ${ident}")
			}
		}
		FieldAccess => {
			resolved = resolve_node_field(p, bindings, n, active, depth)?
			resolve_string_list(p, bindings, resolved, active, depth + 1)
		}
		_ => Err("RocPackages argument must be a list of strings")
	}
}

resolve_string : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node, List(Str), U64 -> Try(Str, Str)
resolve_string = |p, bindings, raw_node, active, depth| {
	if depth >= 32 {
		return Err("constant reference nesting limit exceeded")
	}
	n = unwrap_parens(p, raw_node)
	match n.kind {
		StringLiteral => {
			parts = children(p, n)
			if parts.all(|child| child.kind == StringSegment) {
				decode_literal(p, n)
			} else {
				var $out = ""
				for part in parts {
					piece = match part.kind {
						StringSegment => decode_segment(p, part)?
						Interpolation => {
							match children(p, part) {
								[inner] => resolve_string(p, bindings, inner, active, depth + 1)?
								_ => return Err("unsupported string interpolation")
							}
						}
						_ => return Err("unsupported string part")
					}
					$out = $out.concat(piece)
				}
				Ok($out)
			}
		}
		Identifier => {
			ident = text(p, n)
			if active.contains(ident) {
				return Err("cyclic constant reference ${ident}")
			}
			match bindings.find_first(|(key, _)| key == ident) {
				Ok((_, bound)) => resolve_string(p, bindings, bound, active.append(ident), depth + 1)
				Err(_) => Err("unknown constant ${ident}")
			}
		}
		FieldAccess => {
			resolved = resolve_node_field(p, bindings, n, active, depth)?
			resolve_string(p, bindings, resolved, active, depth + 1)
		}
		_ => Err("expected a string constant")
	}
}

resolve_node_field : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node, List(Str), U64 -> Try(RocSyntax.Node, Str)
resolve_node_field = |p, bindings, n, active, depth| {
	if depth >= 32 {
		return Err("field access nesting limit exceeded")
	}
	(base, field) = match children(p, n) {
		[a, b] => (a, b)
		_ => return Err("invalid field access")
	}
	field_name = text(p, field)
	record_node = resolve_record_node(p, bindings, base, active, depth + 1)?
	find_record_field(p, record_node, field_name)
}

resolve_record_node : RocSyntax.Parsed, List((Str, RocSyntax.Node)), RocSyntax.Node, List(Str), U64 -> Try(RocSyntax.Node, Str)
resolve_record_node = |p, bindings, raw_node, active, depth| {
	if depth >= 32 {
		return Err("record reference nesting limit exceeded")
	}
	n = unwrap_parens(p, raw_node)
	match n.kind {
		Record => Ok(n)
		Identifier => {
			ident = text(p, n)
			if active.contains(ident) {
				return Err("cyclic record reference ${ident}")
			}
			match bindings.find_first(|(key, _)| key == ident) {
				Ok((_, bound)) => resolve_record_node(p, bindings, bound, active.append(ident), depth + 1)
				Err(_) => Err("unknown record ${ident}")
			}
		}
		FieldAccess => {
			resolved = resolve_node_field(p, bindings, n, active, depth + 1)?
			resolve_record_node(p, bindings, resolved, active, depth + 1)
		}
		_ => Err("field access requires a record")
	}
}

find_record_field : RocSyntax.Parsed, RocSyntax.Node, Str -> Try(RocSyntax.Node, Str)
find_record_field = |p, record_node, field_name| {
	for field in children(p, record_node) {
		if field.kind == RecordField {
			match children(p, field) {
				[k, v] if text(p, k) == field_name => return Ok(v)
				[k] if text(p, k) == field_name => return Ok(k)
				_ => {}
			}
		}
	}
	Err("unknown record field ${field_name}")
}

decode_literal : RocSyntax.Parsed, RocSyntax.Node -> Try(Str, Str)
decode_literal = |p, n| {
	value = ConstantData.evaluate("literal = ${text(p, n)}", "literal").map_err(|e| e.message)?
	match ConstantData.unwrap(value).kind {
		String(found) => Ok(found)
		_ => Err("expected a string literal")
	}
}

decode_segment : RocSyntax.Parsed, RocSyntax.Node -> Try(Str, Str)
decode_segment = |p, n| {
	value = ConstantData.evaluate("literal = \"${text(p, n)}\"", "literal").map_err(|e| e.message)?
	match ConstantData.unwrap(value).kind {
		String(found) => Ok(found)
		_ => Err("expected a string segment")
	}
}

combine_compiler_results : List(Try(Str, Str)) -> Try(Str, Str)
combine_compiler_results = |results| {
	var $tags = []
	for item in results {
		match item {
			Err(reason) => return Err(reason)
			Ok(tag) => {
				if !$tags.contains(tag) {
					$tags = $tags.append(tag)
				}
			}
		}
	}
	match $tags {
		[] => Err("Blueprint.roc does not declare a roc-stable tooling compiler")
		[only] => Ok(only)
		many => Err("ambiguous roc-stable declarations in Blueprint.roc: ${Str.join_with(many, ", ")}")
	}
}

header_kind : RocSyntax.Parsed, RocSyntax.Node -> Str
header_kind = |p, header| {
	match p.tokens.find_first(|t| t.start == header.start) {
		Ok(t) => Str.from_utf8_lossy(p.source.sublist({ start: t.start, len: t.end - t.start }))
		Err(_) => ""
	}
}

header_dependency_fields : RocSyntax.Parsed, RocSyntax.Node -> List({ name : Str, value : Try(Str, Str), start : U64, end : U64 })
header_dependency_fields = |p, header| {
	var $fields = []
	for child in children(p, header) {
		if child.kind == Dependencies {
			for field in children(p, child) {
				if field.kind == DependencyField {
					parts = children(p, field)
					name_node = parts.first() ?? field
					val_node = parts.last() ?? field
					literal_node = if val_node.kind == PlatformReference {
						children(p, val_node).first() ?? val_node
					} else {
						val_node
					}
					$fields = $fields.append({
						name: text(p, name_node),
						value: decode_literal(p, literal_node),
						start: field.start,
						end: field.end,
					})
				}
			}
		}
	}
	$fields
}
