import Ast
import parser.RocSyntax

## Extracted import and header-exposure facts shared by import, reference and
## unused-symbol rules.
ImportScope :: [].{
	ExposedBinding : { node : RocSyntax.Node, name : Str, bound : Str, is_type : Bool }
	ModuleImport : {
		node : RocSyntax.Node,
		path_node : RocSyntax.Node,
		path_text : Str,
		module_name : Str,
		bound_name : Str,
		alias_node : Try(RocSyntax.Node, [None]),
		exposed : List(ExposedBinding),
		has_wildcard : Bool,
	}
	FileImportInfo : {
		node : RocSyntax.Node,
		path_node : RocSyntax.Node,
		raw_path : Str,
		name_node : RocSyntax.Node,
		bound_name : Str,
	}
	ExposedModule : { name : Str, node : RocSyntax.Node, unsupported : Bool }
	HeaderInfo : {
		kind : [App, Package, Platform, Module, Interface, None],
		exposed_names : List(Str),
		exposed_modules : List(ExposedModule),
		mapped_names : List(Str),
	}
	Scope : {
		modules : List(ModuleImport),
		files : List(FileImportInfo),
		header : HeaderInfo,
		excluded_spans : List({ start : U64, end : U64 }),
	}

	## Extract all top-level imports, file imports and header exposures from a parsed file.
	extract : RocSyntax.Parsed -> Scope
	extract = |p| {
		var $modules = []
		var $files = []
		var $excluded_spans = []
		var $header = { kind: None, exposed_names: [], exposed_modules: [], mapped_names: [] }
		top_items = Ast.children(p, Ast.node(p, p.root))
		for item in top_items {
			if item.kind == Import {
				$excluded_spans = $excluded_spans.append({ start: item.start, end: item.end })
				kids = Ast.children(p, item)
				path_node = kids.first() ?? item
				path_text = Ast.sig_text(p, path_node)
				module_name = last_module_segment(path_text)
				var $bound_name = module_name
				var $alias_node = Err(None)
				var $exposed = []
				var $has_wildcard = False
				for child in kids.drop_first(1) {
					if child.kind == ImportAlias {
						alias_id = Ast.children(p, child).first() ?? child
						$bound_name = Ast.text(p, alias_id)
						$alias_node = Ok(alias_id)
					} else if child.kind == ExposedWildcard {
						$has_wildcard = True
					} else if child.kind == ExposedItem {
						ekids = Ast.children(p, child)
						name_node = ekids.first() ?? child
						name = Ast.sig_text(p, name_node)
						bound = match ekids.get(1) {
							Ok(alias) => Ast.text(p, alias)
							Err(_) => last_module_segment(name)
						}
						$exposed = $exposed.append({ node: child, name, bound, is_type: Ast.is_upper_start(bound) })
					}
				}
				$modules = $modules.append({ node: item, path_node, path_text, module_name, bound_name: $bound_name, alias_node: $alias_node, exposed: $exposed, has_wildcard: $has_wildcard })
			} else if item.kind == FileImport {
				$excluded_spans = $excluded_spans.append({ start: item.start, end: item.end })
				kids = Ast.children(p, item)
				match kids {
					[path_node, name_node, _] => {
						raw_path = Ast.file_import_raw_path(p, path_node) ?? Ast.text(p, path_node)
						$files = $files.append({ node: item, path_node, raw_path, name_node, bound_name: Ast.text(p, name_node) })
					}
					_ => {}
				}
			} else if item.kind == Header {
				$header = extract_header(p, item)
			}
		}
		{ modules: $modules, files: $files, header: $header, excluded_spans: $excluded_spans }
	}

	## Last component of a module import path (e.g. `cli.Path` -> `Path`, `a/b/Foo` -> `Foo`).
	last_module_segment : Str -> Str
	last_module_segment = |path| {
		by_dot = path.split_on(".").last() ?? path
		by_dot.split_on("/").last() ?? by_dot
	}

	## True when a span lies strictly within any top-level import or file-import node.
	is_in_import : Scope, U64, U64 -> Bool
	is_in_import = |scope, start, end| scope.excluded_spans.any(|span| start >= span.start and end <= span.end)

	## Canonical module paths bound to `written_module` (handles aliases and direct imports).
	## Returns empty when `written_module` is not imported (for example builtins like `Str`).
	resolve_module_paths : Scope, Str -> List(Str)
	resolve_module_paths = |scope, written_module| {
		var $out = []
		for m in scope.modules {
			if m.bound_name == written_module {
				$out = $out.append(m.path_text)
			}
		}
		$out
	}

	## Canonical qualified references (`<full_path>.<orig_name>`) brought into scope
	## by an `exposing [...]` item matching `bound_name`.
	resolve_exposed_refs : Scope, Str -> List({ full_path : Str, module_name : Str, item_name : Str })
	resolve_exposed_refs = |scope, bound_name| {
		var $out = []
		for m in scope.modules {
			for e in m.exposed {
				if e.bound == bound_name {
					$out = $out.append({ full_path: m.path_text, module_name: m.module_name, item_name: e.name })
				}
			}
		}
		$out
	}
}

extract_header : RocSyntax.Parsed, RocSyntax.Node -> ImportScope.HeaderInfo
extract_header = |p, header| {
	kind = match Ast.header_keyword(p, header) {
		"app" => App
		"package" => Package
		"platform" => Platform
		"module" => Module
		"interface" => Interface
		_ => None
	}
	var $exposed_names = []
	var $exposed_modules = []
	var $mapped_names = []
	for child in Ast.children(p, header) {
		if child.kind == ExposedItem or child.kind == ExposedWildcard {
			name_node = Ast.children(p, child).first() ?? child
			name = Ast.sig_text(p, name_node)
			if child.kind == ExposedWildcard or name_node.kind == FieldAccess {
				if kind == Package {
					$exposed_modules = $exposed_modules.append({ name, node: child, unsupported: True })
				}
				if !name.is_empty() {
					$exposed_names = $exposed_names.append(name.split_on(".").first() ?? name)
				}
			} else {
				if kind == Package and Ast.is_upper_start(name) {
					$exposed_modules = $exposed_modules.append({ name, node: child, unsupported: False })
				}
				$exposed_names = $exposed_names.append(name)
			}
		} else if child.kind == PlatformRequires or child.kind == PlatformProvides or child.kind == PlatformHosted {
			$mapped_names = $mapped_names.concat(collect_header_mappings(p, child))
		}
	}
	{ kind, exposed_names: $exposed_names, exposed_modules: $exposed_modules, mapped_names: $mapped_names }
}

collect_header_mappings : RocSyntax.Parsed, RocSyntax.Node -> List(Str)
collect_header_mappings = |p, section| {
	var $names = []
	var $stack = [section]
	while !$stack.is_empty() {
		current = $stack.last() ?? section
		$stack = $stack.drop_last(1)
		if current.kind == SymbolMapping or current.kind == RequiredValue or current.kind == RequiredType {
			for child in Ast.children(p, current) {
				if child.kind == Identifier or child.kind == TypeName {
					$names = $names.append(Ast.text(p, child))
				}
			}
		}
		for child in Ast.children(p, current) {
			$stack = $stack.append(child)
		}
	}
	$names
}
