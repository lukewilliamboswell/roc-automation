import GitHub

## Render authored AsciiDoc release notes to deterministic GitHub Markdown.
## This module has no effects: both `release-package build` and
## `release-package render-notes` share the exact same parser, binding checks
## and Markdown conversion, covered by the `expect` tests below.
ReleaseNotes := [].{

	Binding : { name : Str, value : Str }

	Options : {
		title : Str,
		bindings : List(Binding),
		xref_base : Try(Str, [Missing]),
	}

	CliArgs : {
		source : Str,
		output : Str,
		title : Str,
		bindings : List(Binding),
		xref_base : Try(Str, [Missing]),
	}

	Error : [
		InvalidTitle(Str),
		WrongTitle(Str),
		InvalidBinding(Str),
		DuplicateBinding(Str),
		InvalidXrefBase(Str),
		UnusedPlaceholder(Str),
		UnresolvedPlaceholder(Str),
		UnclosedBlock(Str),
		MissingXrefBase(Str),
		InvalidXref(Str),
		InvalidTable(Str),
		UnsupportedConstruct(Str),
	]

	## Parse arguments for `release-package render-notes`:
	##   SOURCE --output FILE --title TITLE [--bind NAME=VALUE]... [--xref-base URL]
	parse_args : List(Str) -> Try(CliArgs, Str)
	parse_args = |args| {
		parsed = parse_arg_loop(args, { source: Err(Missing), output: Err(Missing), title: Err(Missing), bindings: [], xref_base: Err(Missing) })?
		source = parsed.source.map_err(|_| "render-notes requires a SOURCE path")?
		output = parsed.output.map_err(|_| "render-notes requires --output FILE")?
		title = parsed.title.map_err(|_| "render-notes requires --title TITLE")?
		_ = expected_heading(title).map_err(|err| describe_error(source, title, err))?
		_ = validate_bindings(parsed.bindings).map_err(|err| describe_error(source, title, err))?
		match parsed.xref_base {
			Ok(base) if !valid_xref_base(base) => return Err("invalid --xref-base URL ${Str.inspect(base)}; expected an http(s) URL without whitespace, query or fragment")
			_ => {}
		}
		Ok({ source, output, title, bindings: parsed.bindings, xref_base: parsed.xref_base })
	}

	## Whether `name` is a valid placeholder/binding name (without `{` and `}`).
	valid_binding_name : Str -> Bool
	valid_binding_name = |name| {
		bytes = Str.to_utf8(name)
		match bytes {
			[first, .. as rest] => is_ascii_letter(first) and bytes.len() <= 100 and rest.all(|b| is_ascii_alnum(b) or b == '-' or b == '_')
			[] => Bool.False
		}
	}

	## Whether `url` is a valid base URL for resolving `xref:` links.
	valid_xref_base : Str -> Bool
	valid_xref_base = |url| {
		scheme = if (url.starts_with("https://")) "https://" else if (url.starts_with("http://")) "http://" else ""
		if scheme == "" {
			return Bool.False
		}
		after = url.drop_prefix(scheme)
		host = Str.split_on(after, "/").first() ?? ""
		host != "" and !url.contains("?") and !url.contains("#") and Str.to_utf8(url).all(|b| b > 32 and b != 127)
	}

	## The AsciiDoc level-0 heading line expected for `title`. Accepts either
	## `= Name 1.0.0` or `Name 1.0.0` and rejects empty or multi-level titles.
	expected_heading : Str -> Try(Str, Error)
	expected_heading = |title| {
		if title.contains("\n") or title.contains("\r") or Str.to_utf8(title).contains(0) {
			return Err(InvalidTitle(title))
		}
		if title.starts_with("= ") {
			rest = title.drop_prefix("= ")
			if rest.trim() == "" or rest.starts_with("=") {
				Err(InvalidTitle(title))
			} else {
				Ok(title)
			}
		} else if title.trim() == "" or title.starts_with("=") {
			Err(InvalidTitle(title))
		} else {
			Ok("= ${title}")
		}
	}

	## Render authored AsciiDoc release notes to deterministic GitHub Markdown.
	render : Str, Options -> Try(Str, Error)
	render = |source, options| {
		heading_line = expected_heading(options.title)?
		_ = validate_bindings(options.bindings)?
		xref_base = match options.xref_base {
			Ok(base) =>
				if valid_xref_base(base) {
					Ok(base.drop_suffix("/"))
				} else {
					return Err(InvalidXrefBase(base))
				}
			Err(Missing) => Err(Missing)
		}
		normalized = source.replace_each("\r\n", "\n")
		if normalized.contains("\r") {
			return Err(UnsupportedConstruct("bare carriage return"))
		}
		body = match Str.split_on(normalized, "\n") {
			[first, .. as rest] if first == heading_line => rest
			[first, ..] => return Err(WrongTitle(first))
			[] => return Err(WrongTitle(""))
		}
		converted = convert_blocks(body, options.bindings, xref_base, Set.empty(), [])?
		for binding in options.bindings {
			if !converted.used.contains(binding.name) {
				return Err(UnusedPlaceholder("{${binding.name}}"))
			}
		}
		Ok("${Str.join_with(converted.lines, "\n").trim()}\n")
	}

	## Human-readable error message for CLI and release-build reporting.
	describe_error : Str, Str, Error -> Str
	describe_error = |path, title, error| {
		wanted = expected_heading(title).ok_or(title)
		match error {
			InvalidTitle(value) => "invalid release-notes title ${Str.inspect(value)}"
			WrongTitle(found) => "${path} must open with \"${wanted}\", not \"${found}\""
			InvalidBinding(detail) => "invalid binding ${detail}"
			DuplicateBinding(name) => "duplicate binding ${name}"
			InvalidXrefBase(url) => "invalid --xref-base URL ${Str.inspect(url)}"
			UnusedPlaceholder(name) => "${path} never uses ${name}"
			UnresolvedPlaceholder(name) => "${path} uses ${name}, which has no binding"
			UnclosedBlock(delimiter) => "${path} opens a ${delimiter} block that it never closes"
			MissingXrefBase(macro) => "${path} uses ${macro}, which requires --xref-base URL"
			InvalidXref(detail) => "${path} has invalid cross-reference: ${detail}"
			InvalidTable(detail) => "${path} has invalid table: ${detail}"
			UnsupportedConstruct(detail) => "${path} uses unsupported AsciiDoc construct: ${detail}"
		}
	}
}

ArgAcc : {
	source : Try(Str, [Missing]),
	output : Try(Str, [Missing]),
	title : Try(Str, [Missing]),
	bindings : List(ReleaseNotes.Binding),
	xref_base : Try(Str, [Missing]),
}

parse_arg_loop : List(Str), ArgAcc -> Try(ArgAcc, Str)
parse_arg_loop = |args, acc|
	match args {
		[] => Ok(acc)
		["--output", value, .. as rest] =>
			if acc.output.is_ok() {
				Err("duplicate --output flag")
			} else if !single_line_non_empty(value) {
				Err("--output requires a non-empty single-line path")
			} else {
				parse_arg_loop(rest, { ..acc, output: Ok(value) })
			}
		["--output"] => Err("--output requires a file path")
		["--title", value, .. as rest] =>
			if acc.title.is_ok() {
				Err("duplicate --title flag")
			} else {
				parse_arg_loop(rest, { ..acc, title: Ok(value) })
			}
		["--title"] => Err("--title requires a value")
		["--bind", spec, .. as rest] => {
			binding = parse_binding(spec)?
			parse_arg_loop(rest, { ..acc, bindings: acc.bindings.append(binding) })
		}
		["--bind"] => Err("--bind requires NAME=VALUE")
		["--xref-base", value, .. as rest] =>
			if acc.xref_base.is_ok() {
				Err("duplicate --xref-base flag")
			} else {
				parse_arg_loop(rest, { ..acc, xref_base: Ok(value) })
			}
		["--xref-base"] => Err("--xref-base requires a URL")
		[flag, ..] if flag.starts_with("-") => Err("unknown render-notes option ${flag}")
		[value, .. as rest] =>
			if acc.source.is_ok() {
				Err("unexpected extra argument ${value}")
			} else if !single_line_non_empty(value) {
				Err("SOURCE must be a non-empty single-line path")
			} else {
				parse_arg_loop(rest, { ..acc, source: Ok(value) })
			}
	}

parse_binding : Str -> Try(ReleaseNotes.Binding, Str)
parse_binding = |spec|
	match Str.split_first(spec, "=") {
		Ok({ before, after }) =>
			if !ReleaseNotes.valid_binding_name(before) {
				Err("invalid --bind name ${Str.inspect(before)}; expected an ASCII identifier with letters, digits, - or _")
			} else if !valid_binding_value(after) {
				Err("invalid --bind value for ${before}; value must be non-empty and single-line")
			} else {
				Ok({ name: before, value: after })
			}
		Err(_) => Err("invalid --bind argument ${Str.inspect(spec)}; expected NAME=VALUE")
	}

single_line_non_empty : Str -> Bool
single_line_non_empty = |value| value != "" and !value.contains("\n") and !value.contains("\r") and !Str.to_utf8(value).contains(0)

valid_binding_value : Str -> Bool
valid_binding_value = |value| single_line_non_empty(value)

validate_bindings : List(ReleaseNotes.Binding) -> Try({}, ReleaseNotes.Error)
validate_bindings = |bindings| {
	var $seen = Set.empty()
	for binding in bindings {
		if !ReleaseNotes.valid_binding_name(binding.name) {
			return Err(InvalidBinding("name ${Str.inspect(binding.name)}"))
		}
		if !valid_binding_value(binding.value) {
			return Err(InvalidBinding("value for ${binding.name}"))
		}
		if $seen.contains(binding.name) {
			return Err(DuplicateBinding(binding.name))
		}
		$seen = $seen.insert(binding.name)
	}
	Ok({})
}

# --- Block-level AsciiDoc conversion ---

BlockResult : { lines : List(Str), used : Set(Str) }

convert_blocks : List(Str), List(ReleaseNotes.Binding), Try(Str, [Missing]), Set(Str), List(Str) -> Try(BlockResult, ReleaseNotes.Error)
convert_blocks = |lines, bindings, xref_base, used, out|
	match lines {
		[] => Ok({ lines: out, used })
		[line, .. as rest] => {
			if line == "//" or line.starts_with("// ") {
				return convert_blocks(rest, bindings, xref_base, used, out)
			}
			if is_repeated(line, '/', 4) or is_repeated(line, '+', 4) or is_repeated(line, '*', 4) or is_repeated(line, '_', 4) or line == "--" {
				return Err(UnsupportedConstruct(line))
			}
			match unsupported_directive(line) {
				Ok(what) => return Err(UnsupportedConstruct(what))
				Err(_) => {}
			}
			if line.starts_with("= ") {
				return Err(UnsupportedConstruct("document title in body"))
			}
			if is_anchor_line(line) {
				return convert_blocks(rest, bindings, xref_base, used, out)
			}
			if is_source_header(line) {
				lang = parse_source_language(line)?
				return match rest {
					[fence, .. as after_fence] if is_repeated(fence, '-', 4) => {
						collected = take_until_delimiter(after_fence, fence, [])?
						substituted = substitute_lines(collected.body, bindings, used, [])?
						next_out = out.append("```${lang}").concat(substituted.lines).append("```")
						convert_blocks(collected.rest, bindings, xref_base, substituted.used, next_out)
					}
					_ => Err(UnsupportedConstruct("${line} must be followed by a ---- block"))
				}
			}
			if is_repeated(line, '-', 4) {
				collected = take_until_delimiter(rest, line, [])?
				substituted = substitute_lines(collected.body, bindings, used, [])?
				next_out = out.append("```").concat(substituted.lines).append("```")
				return convert_blocks(collected.rest, bindings, xref_base, substituted.used, next_out)
			}
			if is_repeated(line, '.', 4) {
				collected = take_until_delimiter(rest, line, [])?
				substituted = substitute_lines(collected.body, bindings, used, [])?
				next_out = out.append("```").concat(substituted.lines).append("```")
				return convert_blocks(collected.rest, bindings, xref_base, substituted.used, next_out)
			}
			if is_admonition_header(line) {
				label = line.drop_prefix("[").drop_suffix("]")
				return match rest {
					[fence, .. as after_fence] if is_repeated(fence, '=', 4) => {
						collected = take_until_delimiter(after_fence, fence, [])?
						inner = convert_blocks(collected.body, bindings, xref_base, used, [])?
						quoted = inner.lines.map(|entry| if (entry == "") ">" else "> ${entry}")
						next_out = out.append("> [!${label}]").concat(quoted)
						convert_blocks(collected.rest, bindings, xref_base, inner.used, next_out)
					}
					_ => Err(UnsupportedConstruct("${line} must be followed by a ==== block"))
				}
			}
			if is_repeated(line, '=', 4) {
				collected = take_until_delimiter(rest, line, [])?
				inner = convert_blocks(collected.body, bindings, xref_base, used, [])?
				quoted = inner.lines.map(|entry| if (entry == "") ">" else "> ${entry}")
				return convert_blocks(collected.rest, bindings, xref_base, inner.used, out.concat(quoted))
			}
			if is_table_header(line) {
				declared_cols = parse_table_attrs(line)?
				return match rest {
					["|===", .. as after_open] => {
						collected = take_until_delimiter(after_open, "|===", [])?
						table = render_table(collected.body, declared_cols, bindings, xref_base, used)?
						convert_blocks(collected.rest, bindings, xref_base, table.used, out.concat(table.lines))
					}
					_ => Err(InvalidTable("table attributes ${line} must be followed by |==="))
				}
			}
			if line == "|===" {
				collected = take_until_delimiter(rest, "|===", [])?
				table = render_table(collected.body, Err(Missing), bindings, xref_base, used)?
				return convert_blocks(collected.rest, bindings, xref_base, table.used, out.concat(table.lines))
			}
			if is_block_attr_line(line) {
				return Err(UnsupportedConstruct(line))
			}
			rendered = render_prose_line(line, bindings, xref_base, used)?
			convert_blocks(rest, bindings, xref_base, rendered.used, out.concat(rendered.lines))
		}
	}

take_until_delimiter : List(Str), Str, List(Str) -> Try({ body : List(Str), rest : List(Str) }, ReleaseNotes.Error)
take_until_delimiter = |lines, delimiter, acc|
	match lines {
		[] => Err(UnclosedBlock(delimiter))
		[line, .. as rest] if line == delimiter => Ok({ body: acc, rest })
		[line, .. as rest] => take_until_delimiter(rest, delimiter, acc.append(line))
	}

substitute_lines : List(Str), List(ReleaseNotes.Binding), Set(Str), List(Str) -> Try(BlockResult, ReleaseNotes.Error)
substitute_lines = |lines, bindings, used, out|
	match lines {
		[] => Ok({ lines: out, used })
		[line, .. as rest] => {
			sub = substitute_placeholders(line, bindings, used)?
			substitute_lines(rest, bindings, sub.used, out.append(sub.text))
		}
	}

render_prose_line : Str, List(ReleaseNotes.Binding), Try(Str, [Missing]), Set(Str) -> Try(BlockResult, ReleaseNotes.Error)
render_prose_line = |line, bindings, xref_base, used| {
	if line == "" {
		return Ok({ lines: [""], used })
	}
	# Check heading markers first before inline conversion.
	for pair in [("===== ", "##### "), ("==== ", "#### "), ("=== ", "### "), ("== ", "## ")] {
		(adoc_prefix, md_prefix) = pair
		if line.starts_with(adoc_prefix) {
			sub = substitute_placeholders(line.drop_prefix(adoc_prefix), bindings, used)?
			inline = convert_inline(sub.text, xref_base)?
			return Ok({ lines: ["${md_prefix}${inline}"], used: sub.used })
		}
	}
	# Single-line AsciiDoc admonitions (`NOTE: ...`, etc.).
	for label in ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"] {
		prefix = "${label}: "
		if line.starts_with(prefix) {
			sub = substitute_placeholders(line.drop_prefix(prefix), bindings, used)?
			inline = convert_inline(sub.text, xref_base)?
			return Ok({ lines: ["> [!${label}]", "> ${inline}"], used: sub.used })
		}
	}
	# Bulleted lists (`* `, `** `, `*** `, `**** `, `***** `, `- `).
	match strip_list_marker(line, '*') {
		Ok({ level, text }) => {
			sub = substitute_placeholders(text, bindings, used)?
			inline = convert_inline(sub.text, xref_base)?
			indent = Str.repeat("  ", level - 1)
			return Ok({ lines: ["${indent}* ${inline}"], used: sub.used })
		}
		Err(_) => {}
	}
	if line.starts_with("- ") {
		sub = substitute_placeholders(line.drop_prefix("- "), bindings, used)?
		inline = convert_inline(sub.text, xref_base)?
		return Ok({ lines: ["- ${inline}"], used: sub.used })
	}
	# Ordered lists (`. `, `.. `, `... `, `.... `, `..... `).
	match strip_list_marker(line, '.') {
		Ok({ level, text }) => {
			sub = substitute_placeholders(text, bindings, used)?
			inline = convert_inline(sub.text, xref_base)?
			indent = Str.repeat("  ", level - 1)
			return Ok({ lines: ["${indent}1. ${inline}"], used: sub.used })
		}
		Err(_) => {}
	}
	# Plain paragraph / continuation / explicit numbered line.
	sub = substitute_placeholders(line, bindings, used)?
	inline = convert_inline(sub.text, xref_base)?
	Ok({ lines: [inline], used: sub.used })
}

strip_list_marker : Str, U8 -> Try({ level : U64, text : Str }, [NotList])
strip_list_marker = |line, marker| {
	bytes = Str.to_utf8(line)
	count = count_leading_byte(bytes, marker, 0)
	if count >= 1 and count <= 5 and bytes.get(count) == Ok(' ') {
		Ok({ level: count, text: Str.from_utf8_lossy(bytes.drop_first(count + 1)) })
	} else {
		Err(NotList)
	}
}

count_leading_byte : List(U8), U8, U64 -> U64
count_leading_byte = |bytes, target, acc|
	match bytes.get(acc) {
		Ok(b) if b == target => count_leading_byte(bytes, target, acc + 1)
		_ => acc
	}

# --- Table parsing and GFM rendering ---

is_table_header : Str -> Bool
is_table_header = |line|
	line.starts_with("[") and line.ends_with("]") and (line.contains("cols=") or line.contains("options=") or line.starts_with("[%header") or line.contains(",%header"))

parse_table_attrs : Str -> Try(Try(U64, [Missing]), ReleaseNotes.Error)
parse_table_attrs = |line| {
	inner = line.drop_prefix("[").drop_suffix("]").trim()
	tokens = split_attr_tokens(Str.to_utf8(inner), Bool.False, [], [])?
	var $cols = Err(Missing)
	for raw_token in tokens {
		token = raw_token.trim()
		if token == "" {
			return Err(InvalidTable("empty attribute in ${line}"))
		} else if token == "%header" or token == "options=\"header\"" or token == "opts=\"header\"" {
			{}
		} else if token.starts_with("cols=") {
			val = token.drop_prefix("cols=").trim()
			unquoted = if val.starts_with("\"") and val.ends_with("\"") and Str.to_utf8(val).len() >= 2 {
				val.drop_prefix("\"").drop_suffix("\"")
			} else {
				return Err(InvalidTable("cols attribute must be quoted in ${line}"))
			}
			count = parse_cols_count(unquoted)?
			$cols = Ok(count)
		} else {
			return Err(InvalidTable("unsupported table attribute ${Str.inspect(token)} in ${line}"))
		}
	}
	Ok($cols)
}

split_attr_tokens : List(U8), Bool, List(U8), List(Str) -> Try(List(Str), ReleaseNotes.Error)
split_attr_tokens = |bytes, in_quotes, current, out|
	match bytes {
		[] =>
			if in_quotes {
				Err(InvalidTable("unclosed quote in table attributes"))
			} else {
				Ok(out.append(Str.from_utf8_lossy(current)))
			}
		['"', .. as rest] => split_attr_tokens(rest, !in_quotes, current.append('"'), out)
		[',', .. as rest] if !in_quotes => split_attr_tokens(rest, Bool.False, [], out.append(Str.from_utf8_lossy(current)))
		[b, .. as rest] => split_attr_tokens(rest, in_quotes, current.append(b), out)
	}

parse_cols_count : Str -> Try(U64, ReleaseNotes.Error)
parse_cols_count = |spec| {
	if spec == "" {
		return Err(InvalidTable("empty cols specification"))
	}
	parts = Str.split_on(spec, ",")
	var $total = 0
	for part in parts {
		trimmed = part.trim()
		match Str.split_first(trimmed, "*") {
			Ok({ before, .. }) if GitHub.is_digits(before) => {
				n = U64.from_str(before).map_err(|_| InvalidTable("invalid column count in cols=\"${spec}\""))?
				if n == 0 or n > 100 {
					return Err(InvalidTable("column count out of range in cols=\"${spec}\""))
				}
				$total = $total + n
			}
			Ok(_) => return Err(InvalidTable("invalid multiplier in cols=\"${spec}\""))
			Err(_) => {
				$total = $total + 1
			}
		}
	}
	if $total == 0 {
		Err(InvalidTable("table must declare at least one column"))
	} else {
		Ok($total)
	}
}

render_table : List(Str), Try(U64, [Missing]), List(ReleaseNotes.Binding), Try(Str, [Missing]), Set(Str) -> Try(BlockResult, ReleaseNotes.Error)
render_table = |body_lines, declared_cols, bindings, xref_base, used| {
	parsed = collect_table_cells(body_lines, [], Err(Missing), Bool.False)?
	if parsed.cells.is_empty() {
		return Err(InvalidTable("table has no cells"))
	}
	col_count = match declared_cols {
		Ok(n) => n
		Err(Missing) =>
			match parsed.first_line_cells {
				Ok(n) if n > 0 => n
				_ => return Err(InvalidTable("cannot determine table column count"))
			}
	}
	if col_count == 0 or parsed.cells.len() % col_count != 0 {
		return Err(InvalidTable("table has ${parsed.cells.len().to_str()} cells, which is not a multiple of ${col_count.to_str()} columns"))
	}
	var $used = used
	var $rendered_cells = []
	for cell in parsed.cells {
		sub = substitute_placeholders(cell, bindings, $used)?
		$used = sub.used
		formatted = convert_inline(sub.text, xref_base)?
		$rendered_cells = $rendered_cells.append(escape_table_cell(formatted))
	}
	rows = chunk_list($rendered_cells, col_count, [])
	match rows {
		[header, .. as body_rows] => {
			header_line = "| ${Str.join_with(header, " | ")} |"
			separator = "| ${Str.join_with(List.repeat("---", col_count), " | ")} |"
			body_md = body_rows.map(|row| "| ${Str.join_with(row, " | ")} |")
			Ok({ lines: [header_line, separator].concat(body_md), used: $used })
		}
		[] => Err(InvalidTable("table has no rows"))
	}
}

collect_table_cells : List(Str), List(Str), Try(U64, [Missing]), Bool -> Try({ cells : List(Str), first_line_cells : Try(U64, [Missing]) }, ReleaseNotes.Error)
collect_table_cells = |lines, cells, first_line_cells, open_cell|
	match lines {
		[] => Ok({ cells, first_line_cells })
		[line, .. as rest] => {
			if line.trim() == "" {
				return collect_table_cells(rest, cells, first_line_cells, Bool.False)
			}
			if line == "//" or line.starts_with("// ") {
				return collect_table_cells(rest, cells, first_line_cells, open_cell)
			}
			if line.starts_with("|") {
				line_cells = split_psv_cells(Str.to_utf8(line.drop_prefix("|")), [], [])?
				next_first = match first_line_cells {
					Ok(n) => Ok(n)
					Err(Missing) => Ok(line_cells.len())
				}
				collect_table_cells(rest, cells.concat(line_cells), next_first, Bool.True)
			} else if looks_like_cell_specifier(line) {
				Err(InvalidTable("unsupported table cell span or style: ${line}"))
			} else if open_cell {
				match cells {
					[.. as prefix, last] => {
						joined = if (last == "") line.trim() else "${last} ${line.trim()}"
						collect_table_cells(rest, prefix.append(joined), first_line_cells, Bool.True)
					}
					[] => Err(InvalidTable("unexpected table line before first cell: ${line}"))
				}
			} else {
				Err(InvalidTable("table row line must start with '|': ${line}"))
			}
		}
	}

looks_like_cell_specifier : Str -> Bool
looks_like_cell_specifier = |line|
	match Str.split_first(line, "|") {
		Ok({ before, .. }) => {
			trimmed = before.trim()
			trimmed != "" and !trimmed.contains(" ") and (trimmed.contains("+") or trimmed.contains("*") or ["a", "d", "e", "h", "l", "m", "s"].contains(trimmed) or trimmed.starts_with("."))
		}
		Err(_) => Bool.False
	}

split_psv_cells : List(U8), List(U8), List(Str) -> Try(List(Str), ReleaseNotes.Error)
split_psv_cells = |bytes, current, out|
	match bytes {
		[] => Ok(out.append(Str.from_utf8_lossy(current).trim()))
		['\\', '|', .. as rest] => split_psv_cells(rest, current.append('\\').append('|'), out)
		['|', .. as rest] => {
			cell_text = Str.from_utf8_lossy(current).trim()
			if ends_with_cell_specifier(cell_text) {
				Err(InvalidTable("unsupported table cell span or style before '|'"))
			} else {
				split_psv_cells(rest, [], out.append(cell_text))
			}
		}
		[b, .. as rest] => split_psv_cells(rest, current.append(b), out)
	}

ends_with_cell_specifier : Str -> Bool
ends_with_cell_specifier = |text|
	match Str.split_last(text, " ") {
		Ok({ after, .. }) => after.ends_with("+") and after.count_utf8_bytes() >= 2 and GitHub.is_digits(after.drop_suffix("+").drop_prefix("."))
		Err(_) => Bool.False
	}

escape_table_cell : Str -> Str
escape_table_cell = |text| Str.from_utf8_lossy(escape_unescaped_pipes(Str.to_utf8(text.replace_each("\n", " ")), []))

escape_unescaped_pipes : List(U8), List(U8) -> List(U8)
escape_unescaped_pipes = |bytes, out|
	match bytes {
		[] => out
		['\\', '|', .. as rest] => escape_unescaped_pipes(rest, out.append('\\').append('|'))
		['|', .. as rest] => escape_unescaped_pipes(rest, out.append('\\').append('|'))
		[b, .. as rest] => escape_unescaped_pipes(rest, out.append(b))
	}

chunk_list : List(a), U64, List(List(a)) -> List(List(a))
chunk_list = |items, size, acc|
	if items.is_empty() {
		acc
	} else {
		chunk_list(items.drop_first(size), size, acc.append(items.take_first(size)))
	}

# --- Placeholder substitution ---

substitute_placeholders : Str, List(ReleaseNotes.Binding), Set(Str) -> Try({ text : Str, used : Set(Str) }, ReleaseNotes.Error)
substitute_placeholders = |line, bindings, used|
	subst_loop(Str.to_utf8(line), 0, bindings, used, [])

subst_loop : List(U8), U8, List(ReleaseNotes.Binding), Set(Str), List(U8) -> Try({ text : Str, used : Set(Str) }, ReleaseNotes.Error)
subst_loop = |bytes, prev, bindings, used, out|
	match bytes {
		[] => Ok({ text: Str.from_utf8_lossy(out), used })
		['\\', '{', .. as rest] =>
			match scan_placeholder_name(rest, []) {
				Ok({ name, after }) => subst_loop(after, '}', bindings, used, out.append('{').concat(Str.to_utf8(name)).append('}'))
				Err(_) => subst_loop(bytes.drop_first(1), '\\', bindings, used, out.append('\\'))
			}
		['{', .. as rest] if prev != '$' =>
			match scan_placeholder_name(rest, []) {
				Ok({ name, after }) =>
					match bindings.find_first(|b| b.name == name) {
						Ok(found) => subst_loop(after, '}', bindings, used.insert(name), out.concat(Str.to_utf8(found.value)))
						Err(_) => Err(UnresolvedPlaceholder("{${name}}"))
					}
				Err(_) => subst_loop(rest, '{', bindings, used, out.append('{'))
			}
		[b, .. as rest] => subst_loop(rest, b, bindings, used, out.append(b))
	}

scan_placeholder_name : List(U8), List(U8) -> Try({ name : Str, after : List(U8) }, [NotPlaceholder])
scan_placeholder_name = |bytes, acc|
	match bytes {
		['}', .. as rest] => {
			name = Str.from_utf8_lossy(acc)
			if ReleaseNotes.valid_binding_name(name) {
				Ok({ name, after: rest })
			} else {
				Err(NotPlaceholder)
			}
		}
		[b, .. as rest] if is_ascii_alnum(b) or b == '-' or b == '_' => scan_placeholder_name(rest, acc.append(b))
		_ => Err(NotPlaceholder)
	}

# --- Inline AsciiDoc conversion ---

convert_inline : Str, Try(Str, [Missing]) -> Try(Str, ReleaseNotes.Error)
convert_inline = |text, xref_base| inline_loop(Str.to_utf8(text), 0, xref_base, [])

inline_loop : List(U8), U8, Try(Str, [Missing]), List(U8) -> Try(Str, ReleaseNotes.Error)
inline_loop = |bytes, prev, xref_base, out|
	match bytes {
		[] => Ok(Str.from_utf8_lossy(out))
		# Passthrough monospace: `+code+` -> `code`
		['`', '+', .. as rest] =>
			match find_two_bytes(rest, '+', '`', []) {
				Ok({ inner, after }) if !inner.is_empty() => inline_loop(after, '`', xref_base, out.append('`').concat(inner).append('`'))
				_ =>
					match find_single_byte(bytes.drop_first(1), '`', []) {
						Ok({ inner, after }) if !inner.is_empty() => inline_loop(after, '`', xref_base, out.append('`').concat(inner).append('`'))
						_ => inline_loop(bytes.drop_first(1), '`', xref_base, out.append('`'))
					}
			}
		# Ordinary inline monospace: `code` (verbatim, no inner formatting)
		['`', .. as rest] =>
			match find_single_byte(rest, '`', []) {
				Ok({ inner, after }) if !inner.is_empty() => inline_loop(after, '`', xref_base, out.append('`').concat(inner).append('`'))
				_ => inline_loop(rest, '`', xref_base, out.append('`'))
			}
		# Unsupported inline passthrough `+++`
		['+', '+', '+', ..] => Err(UnsupportedConstruct("+++"))
		# Unsupported internal cross-reference `<<...>>`
		['<', '<', .. as rest] =>
			match find_two_bytes(rest, '>', '>', []) {
				Ok({ inner, .. }) if !inner.is_empty() => Err(UnsupportedConstruct("<<${Str.from_utf8_lossy(inner)}>>"))
				_ => inline_loop(bytes.drop_first(1), '<', xref_base, out.append('<'))
			}
		# Unconstrained bold `**text**` -> `**text**`
		['*', '*', .. as rest] =>
			match find_unconstrained_pair(rest, '*', '*') {
				Ok({ inner, after }) => {
					rendered = convert_inline(Str.from_utf8_lossy(inner), xref_base)?
					inline_loop(after, '*', xref_base, out.concat(Str.to_utf8("**${rendered}**")))
				}
				Err(_) => inline_loop(bytes.drop_first(2), '*', xref_base, out.append('*').append('*'))
			}
		# Constrained bold `*text*` -> `**text**`
		['*', .. as rest] if is_constrained_open(prev, rest) =>
			match find_constrained_close(rest, '*', []) {
				Ok({ inner, after }) => {
					rendered = convert_inline(Str.from_utf8_lossy(inner), xref_base)?
					inline_loop(after, '*', xref_base, out.concat(Str.to_utf8("**${rendered}**")))
				}
				Err(_) => inline_loop(rest, '*', xref_base, out.append('*'))
			}
		# Unconstrained italic `__text__` -> `*text*`
		['_', '_', .. as rest] =>
			match find_unconstrained_pair(rest, '_', '_') {
				Ok({ inner, after }) => {
					rendered = convert_inline(Str.from_utf8_lossy(inner), xref_base)?
					inline_loop(after, '_', xref_base, out.concat(Str.to_utf8("*${rendered}*")))
				}
				Err(_) => inline_loop(bytes.drop_first(2), '_', xref_base, out.append('_').append('_'))
			}
		# Constrained italic `_text_` -> `*text*`
		['_', .. as rest] if is_constrained_open(prev, rest) =>
			match find_constrained_close(rest, '_', []) {
				Ok({ inner, after }) => {
					rendered = convert_inline(Str.from_utf8_lossy(inner), xref_base)?
					inline_loop(after, '_', xref_base, out.concat(Str.to_utf8("*${rendered}*")))
				}
				Err(_) => inline_loop(rest, '_', xref_base, out.append('_'))
			}
		_ => {
			remaining = Str.from_utf8_lossy(bytes)
			# Cross-reference `xref:target[text]`
			if !is_word_byte(prev) and remaining.starts_with("xref:") {
				return match parse_xref(bytes.drop_first(5), xref_base) {
					Ok({ markdown, after }) => inline_loop(after, ']', xref_base, out.concat(Str.to_utf8(markdown)))
					Err(err) => Err(err)
				}
			}
			# External link `https://...[text]` or `http://...[text]` (or bare URL)
			if !is_word_byte(prev) and (remaining.starts_with("https://") or remaining.starts_with("http://")) {
				scheme_len = if (remaining.starts_with("https://")) 8 else 7
				parsed = parse_external_link(bytes, scheme_len, xref_base)?
				return inline_loop(parsed.after, parsed.last_byte, xref_base, out.concat(Str.to_utf8(parsed.rendered)))
			}
			# Unsupported inline macros (image:, pass:, footnote:, kbd:, btn:, menu:, icon:, link:, etc.)
			if !is_word_byte(prev) {
				match unsupported_inline_macro(remaining) {
					Ok(macro_name) => return Err(UnsupportedConstruct(macro_name))
					Err(_) => {}
				}
			}
			match bytes {
				[b, .. as rest] => inline_loop(rest, b, xref_base, out.append(b))
				[] => Ok(Str.from_utf8_lossy(out))
			}
		}
	}

parse_xref : List(U8), Try(Str, [Missing]) -> Try({ markdown : Str, after : List(U8) }, ReleaseNotes.Error)
parse_xref = |bytes, xref_base| {
	target_part = find_single_byte(bytes, '[', [])
	match target_part {
		Err(_) => Err(InvalidXref("missing [label] after xref:"))
		Ok({ inner: target_bytes, after: after_open }) => {
			target = Str.from_utf8_lossy(target_bytes)
			if target.contains(" ") or target.contains("\t") {
				return Err(InvalidXref("whitespace in xref target ${Str.inspect(target)}"))
			}
			match find_bracket_close(after_open, []) {
				Err(_) => Err(InvalidXref("unclosed [label] in xref:${target}"))
				Ok({ inner: label_bytes, after }) => {
					label = Str.from_utf8_lossy(label_bytes)
					if label.trim() == "" {
						return Err(InvalidXref("empty label in xref:${target}[]"))
					}
					url = resolve_xref_url(target, xref_base, "xref:${target}[${label}]")?
					rendered_label = convert_inline(label, xref_base)?
					Ok({ markdown: "[${rendered_label}](${url})", after })
				}
			}
		}
	}
}

resolve_xref_url : Str, Try(Str, [Missing]), Str -> Try(Str, ReleaseNotes.Error)
resolve_xref_url = |target, xref_base, raw_macro| {
	base = match xref_base {
		Ok(url) => url
		Err(Missing) => return Err(MissingXrefBase(raw_macro))
	}
	(file_part, anchor) = match Str.split_first(target, "#") {
		Ok({ before, after }) => (before, Ok(after))
		Err(_) => (target, Err(Missing))
	}
	if !valid_xref_file(file_part) {
		return Err(InvalidXref("target ${Str.inspect(target)} must name a relative .adoc file"))
	}
	html_path = "${file_part.drop_suffix(".adoc")}.html"
	match anchor {
		Err(Missing) => Ok("${base}/${html_path}")
		Ok(fragment) =>
			if fragment == "" or fragment.contains("#") or !Str.to_utf8(fragment).all(|b| b > 32 and b != 127 and b != '[' and b != ']') {
				Err(InvalidXref("invalid anchor in ${Str.inspect(target)}"))
			} else {
				Ok("${base}/${html_path}#${fragment}")
			}
	}
}

valid_xref_file : Str -> Bool
valid_xref_file = |file|
	file.ends_with(".adoc") and !file.starts_with("/") and !file.contains("://") and !file.contains("\\") and Str.split_on(file, "/").all(|part| part != "" and part != "." and part != ".." and GitHub.is_plain(part, "-._"))

parse_external_link : List(U8), U64, Try(Str, [Missing]) -> Try({ rendered : Str, after : List(U8), last_byte : U8 }, ReleaseNotes.Error)
parse_external_link = |bytes, scheme_len, xref_base| {
	url_scan = scan_url_prefix(bytes.drop_first(scheme_len), bytes.take_first(scheme_len))
	match url_scan.after {
		['[', .. as after_open] =>
			match find_bracket_close(after_open, []) {
				Ok({ inner: label_bytes, after }) => {
					url = Str.from_utf8_lossy(url_scan.url)
					label = Str.from_utf8_lossy(label_bytes)
					if label == "" {
						Ok({ rendered: url, after, last_byte: ']' })
					} else {
						rendered_label = convert_inline(label, xref_base)?
						Ok({ rendered: "[${rendered_label}](${url})", after, last_byte: ']' })
					}
				}
				Err(_) => Ok({ rendered: Str.from_utf8_lossy(url_scan.url), after: url_scan.after, last_byte: last_byte_or(url_scan.url, '/') })
			}
		_ => Ok({ rendered: Str.from_utf8_lossy(url_scan.url), after: url_scan.after, last_byte: last_byte_or(url_scan.url, '/') })
	}
}

scan_url_prefix : List(U8), List(U8) -> { url : List(U8), after : List(U8) }
scan_url_prefix = |bytes, acc|
	match bytes {
		[b, .. as rest] if b > 32 and b != 127 and b != '[' and b != ']' and b != '(' and b != ')' and b != '<' and b != '>' and b != '"' =>
			scan_url_prefix(rest, acc.append(b))
		_ => { url: acc, after: bytes }
	}

last_byte_or : List(U8), U8 -> U8
last_byte_or = |bytes, fallback|
	match bytes.last() {
		Ok(b) => b
		Err(_) => fallback
	}

# --- Inline delimiter & macro helpers ---

is_constrained_open : U8, List(U8) -> Bool
is_constrained_open = |prev, rest|
	!is_word_byte(prev) and match rest {
		[next, ..] => !is_whitespace_byte(next)
		[] => Bool.False
	}

find_constrained_close : List(U8), U8, List(U8) -> Try({ inner : List(U8), after : List(U8) }, [NotFound])
find_constrained_close = |bytes, delimiter, acc|
	match bytes {
		[] => Err(NotFound)
		['`', .. as rest] =>
			match find_single_byte(rest, '`', []) {
				Ok({ inner, after }) if !inner.is_empty() => find_constrained_close(after, delimiter, acc.append('`').concat(inner).append('`'))
				_ => Err(NotFound)
			}
		[b, .. as rest] if b == delimiter =>
			if !acc.is_empty() and !is_whitespace_byte(last_byte_or(acc, ' ')) and match rest {
				[] => Bool.True
				[next, ..] => !is_word_byte(next)
			} {
				Ok({ inner: acc, after: rest })
			} else {
				find_constrained_close(rest, delimiter, acc.append(b))
			}
		[b, .. as rest] => find_constrained_close(rest, delimiter, acc.append(b))
	}

find_unconstrained_pair : List(U8), U8, U8 -> Try({ inner : List(U8), after : List(U8) }, [NotFound])
find_unconstrained_pair = |bytes, first, second|
	match bytes {
		[next, ..] if next != first and !is_whitespace_byte(next) =>
			match find_two_bytes(bytes, first, second, []) {
				Ok({ inner, after }) if !inner.is_empty() and !is_whitespace_byte(last_byte_or(inner, ' ')) => Ok({ inner, after })
				_ => Err(NotFound)
			}
		_ => Err(NotFound)
	}

find_single_byte : List(U8), U8, List(U8) -> Try({ inner : List(U8), after : List(U8) }, [NotFound])
find_single_byte = |bytes, target, acc|
	match bytes {
		[] => Err(NotFound)
		[b, .. as rest] if b == target => Ok({ inner: acc, after: rest })
		[b, .. as rest] => find_single_byte(rest, target, acc.append(b))
	}

find_two_bytes : List(U8), U8, U8, List(U8) -> Try({ inner : List(U8), after : List(U8) }, [NotFound])
find_two_bytes = |bytes, first, second, acc|
	match bytes {
		[a, b, .. as rest] if a == first and b == second => Ok({ inner: acc, after: rest })
		[a, .. as rest] => find_two_bytes(rest, first, second, acc.append(a))
		[] => Err(NotFound)
	}

# Scan until unescaped `]` (allowing `\]` inside link labels).
find_bracket_close : List(U8), List(U8) -> Try({ inner : List(U8), after : List(U8) }, [NotFound])
find_bracket_close = |bytes, acc|
	match bytes {
		[] => Err(NotFound)
		['\\', ']', .. as rest] => find_bracket_close(rest, acc.append(']'))
		[']', .. as rest] => Ok({ inner: acc, after: rest })
		[b, .. as rest] => find_bracket_close(rest, acc.append(b))
	}

unsupported_directive : Str -> Try(Str, [None])
unsupported_directive = |line| {
	for prefix in ["include::", "ifdef::", "ifndef::", "ifeval::", "endif::"] {
		if line.starts_with(prefix) {
			return Ok(prefix)
		}
	}
	if is_attribute_entry(line) {
		return Ok("attribute entry ${line}")
	}
	match Str.split_first(line, "::") {
		Ok({ before, after }) if ReleaseNotes.valid_binding_name(before) and after.contains("[") and after.ends_with("]") => Ok("${before}::")
		_ => Err(None)
	}
}

is_attribute_entry : Str -> Bool
is_attribute_entry = |line|
	if !line.starts_with(":") {
		Bool.False
	} else {
		match Str.split_first(line.drop_prefix(":"), ":") {
			Ok({ before, after }) => {
				name = before.drop_prefix("!").drop_suffix("!")
				ReleaseNotes.valid_binding_name(name) and (after == "" or after.starts_with(" "))
			}
			Err(_) => Bool.False
		}
	}

unsupported_inline_macro : Str -> Try(Str, [None])
unsupported_inline_macro = |text| {
	for name in ["image", "video", "audio", "pass", "footnote", "footnoteref", "kbd", "btn", "menu", "icon", "link", "stem", "latexmath", "asciimath", "indexterm", "indexterm2", "anchor", "mailto"] {
		prefix = "${name}:"
		if text.starts_with(prefix) {
			rest = text.drop_prefix(prefix)
			match Str.split_first(rest, "[") {
				Ok({ before, after }) if !before.contains(" ") and after.contains("]") => return Ok(prefix)
				_ => {}
			}
		}
	}
	Err(None)
}

is_source_header : Str -> Bool
is_source_header = |line| line == "[source]" or (line.starts_with("[source,") and line.ends_with("]"))

parse_source_language : Str -> Try(Str, ReleaseNotes.Error)
parse_source_language = |line|
	if line == "[source]" {
		Ok("")
	} else {
		inner = line.drop_prefix("[source,").drop_suffix("]")
		if inner.contains(",") or inner.contains("=") {
			Err(UnsupportedConstruct(line))
		} else {
			lang = inner.trim()
			if lang == "" or GitHub.is_plain(lang, "-_+#.") {
				Ok(lang)
			} else {
				Err(UnsupportedConstruct(line))
			}
		}
	}

is_admonition_header : Str -> Bool
is_admonition_header = |line| ["[NOTE]", "[TIP]", "[IMPORTANT]", "[WARNING]", "[CAUTION]"].contains(line)

is_anchor_line : Str -> Bool
is_anchor_line = |line|
	line.starts_with("[#") and line.ends_with("]") and GitHub.is_plain(line.drop_prefix("[#").drop_suffix("]"), "-_.")

is_block_attr_line : Str -> Bool
is_block_attr_line = |line|
	line.starts_with("[") and line.ends_with("]") and !line.drop_prefix("[").drop_suffix("]").contains("]") and line != "[]"

is_repeated : Str, U8, U64 -> Bool
is_repeated = |line, byte, min_len| {
	bytes = Str.to_utf8(line)
	bytes.len() >= min_len and bytes.all(|b| b == byte)
}

is_ascii_letter : U8 -> Bool
is_ascii_letter = |b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z')

is_ascii_alnum : U8 -> Bool
is_ascii_alnum = |b| is_ascii_letter(b) or (b >= '0' and b <= '9')

is_word_byte : U8 -> Bool
is_word_byte = |b| is_ascii_alnum(b) or b == '_'

is_whitespace_byte : U8 -> Bool
is_whitespace_byte = |b| b == ' ' or b == '\t' or b == '\n' or b == '\r'

# --- Tests ---

sample_options : ReleaseNotes.Options
sample_options = {
	title: "roc-ray 0.5.0",
	bindings: [
		{ name: "platform-url", value: "https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst" },
		{ name: "core-url", value: "https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst" },
		{ name: "manual-url", value: "https://o.github.io/roc-ray" },
	],
	xref_base: Ok("https://o.github.io/roc-ray/"),
}

# Full roc-ray style release notes: title, headings, inline formatting, lists,
# fenced code blocks, tables with header/escaped pipes, external links and xrefs.
expect {
	source = Str.join_with(
		[
			"= roc-ray 0.5.0",
			"",
			"// Comment line is omitted.",
			"Adds *3D meshes* and _audio_ with `Ray.draw` and `+raw+` and keeps foo_bar_baz and 2 * 3 * 4.",
			"",
			"[#highlights]",
			"== Highlights",
			"",
			"* See xref:getting-started.adoc#install[the *install* guide] and xref:api.adoc[API overview].",
			"** Nested bullet with {manual-url}[the manual].",
			". First numbered step.",
			".. Nested numbered step.",
			"",
			"=== Artifact matrix",
			"",
			"[cols=\"1,2\",options=\"header\"]",
			"|===",
			"| Bundle | URL",
			"",
			"| `platform \\| default` | {platform-url}",
			"| `core`",
			"| {core-url}",
			"|===",
			"",
			"[source,roc]",
			"----",
			"app [main!] {",
			"\tpf: platform \"{platform-url}\",",
			"\tcore: \"{core-url}\",",
			"}",
			"// Comment inside code block stays; \${name} is not a placeholder.",
			"----",
			"",
		],
		"\n",
	)
	expected = Str.join_with(
		[
			"Adds **3D meshes** and *audio* with `Ray.draw` and `raw` and keeps foo_bar_baz and 2 * 3 * 4.",
			"",
			"## Highlights",
			"",
			"* See [the **install** guide](https://o.github.io/roc-ray/getting-started.html#install) and [API overview](https://o.github.io/roc-ray/api.html).",
			"  * Nested bullet with [the manual](https://o.github.io/roc-ray).",
			"1. First numbered step.",
			"  1. Nested numbered step.",
			"",
			"### Artifact matrix",
			"",
			"| Bundle | URL |",
			"| --- | --- |",
			"| `platform \\| default` | https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst |",
			"| `core` | https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst |",
			"",
			"```roc",
			"app [main!] {",
			"\tpf: platform \"https://github.com/o/roc-ray/releases/download/0.5.0/Platform.tar.zst\",",
			"\tcore: \"https://github.com/o/roc-ray/releases/download/0.5.0/Core.tar.zst\",",
			"}",
			"// Comment inside code block stays; \${name} is not a placeholder.",
			"```",
			"",
		],
		"\n",
	)
	ReleaseNotes.render(source, sample_options) == Ok(expected)
}

# Title verification accepts both `= Name 1.0.0` and `Name 1.0.0`, rejects mismatches.
expect ReleaseNotes.render("= pkg 1.0.0\n\nBody.\n", { title: "= pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("Body.\n")
expect ReleaseNotes.render("= pkg 1.0.0\r\n\r\nBody.\r\n", { title: "pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("Body.\n")
expect ReleaseNotes.render("= pkg 1.0.1\n\nBody.\n", { title: "pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(WrongTitle("= pkg 1.0.1"))
expect ReleaseNotes.render("== pkg 1.0.0\n\nBody.\n", { title: "pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(WrongTitle("== pkg 1.0.0"))
expect ReleaseNotes.render("= pkg 1.0.0\n\nBody.\n", { title: "== pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(InvalidTitle("== pkg 1.0.0"))
expect ReleaseNotes.render("", { title: "pkg 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(WrongTitle(""))

# Bindings: reject duplicate, unresolved, unused, invalid; prevent recursive expansion; allow \{escaped}.
expect ReleaseNotes.render("= p 1.0.0\n\n{a}\n", { title: "p 1.0.0", bindings: [{ name: "a", value: "1" }, { name: "a", value: "2" }], xref_base: Err(Missing) }) == Err(DuplicateBinding("a"))
expect ReleaseNotes.render("= p 1.0.0\n\n{a} and {b}\n", { title: "p 1.0.0", bindings: [{ name: "a", value: "1" }], xref_base: Err(Missing) }) == Err(UnresolvedPlaceholder("{b}"))
expect ReleaseNotes.render("= p 1.0.0\n\n{a}\n", { title: "p 1.0.0", bindings: [{ name: "a", value: "1" }, { name: "b", value: "2" }], xref_base: Err(Missing) }) == Err(UnusedPlaceholder("{b}"))
expect ReleaseNotes.render("= p 1.0.0\n\n{a}\n", { title: "p 1.0.0", bindings: [{ name: "a", value: "https://example.com/{b}" }], xref_base: Err(Missing) }) == Ok("https://example.com/{b}\n")
expect ReleaseNotes.render("= p 1.0.0\n\nLiteral \\{not-bound}.\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("Literal {not-bound}.\n")

# Cross-references require --xref-base and safe relative .adoc targets.
expect ReleaseNotes.render("= p 1.0.0\n\nSee xref:guide.adoc#top[Guide].\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(MissingXrefBase("xref:guide.adoc#top[Guide]"))
expect ReleaseNotes.render("= p 1.0.0\n\nSee xref:../escape.adoc#top[Bad].\n", { title: "p 1.0.0", bindings: [], xref_base: Ok("https://example.com") }) == Err(InvalidXref("target \"../escape.adoc#top\" must name a relative .adoc file"))
expect ReleaseNotes.render("= p 1.0.0\n\nSee xref:guide.md#top[Bad].\n", { title: "p 1.0.0", bindings: [], xref_base: Ok("https://example.com") }) == Err(InvalidXref("target \"guide.md#top\" must name a relative .adoc file"))
expect ReleaseNotes.render("= p 1.0.0\n\nSee xref:guide.adoc#top[].\n", { title: "p 1.0.0", bindings: [], xref_base: Ok("https://example.com") }) == Err(InvalidXref("empty label in xref:guide.adoc#top[]"))

# Unclosed blocks fail clearly.
expect ReleaseNotes.render("= p 1.0.0\n\n----\nopen\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnclosedBlock("----"))
expect ReleaseNotes.render("= p 1.0.0\n\n|===\n| A | B\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnclosedBlock("|==="))
expect ReleaseNotes.render("= p 1.0.0\n\n====\nopen\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnclosedBlock("===="))
expect ReleaseNotes.render("= p 1.0.0\n\n....\nopen\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnclosedBlock("...."))

# Closed literal and admonition/example blocks render cleanly.
expect ReleaseNotes.render("= p 1.0.0\n\n....\nplain literal\n....\n\n[NOTE]\n====\nWatch *out*.\n====\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("```\nplain literal\n```\n\n> [!NOTE]\n> Watch **out**.\n")

# Inline bold/italic containing code spans, nested fences, and empty-width cols tables.
expect ReleaseNotes.render("= p 1.0.0\n\nUse *`roc check`* and _see `main.roc`_.\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("Use **`roc check`** and *see `main.roc`*.\n")
expect ReleaseNotes.render("= p 1.0.0\n\n[source,asciidoc]\n------\n----\ninner\n----\n------\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("```asciidoc\n----\ninner\n----\n```\n")
expect ReleaseNotes.render("= p 1.0.0\n\n[cols=\",,\",options=\"header\"]\n|===\n| A | B | C\n| 1 | 2 | 3\n|===\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Ok("| A | B | C |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n")

# Unsupported constructs fail clearly instead of leaking raw AsciiDoc.
expect ReleaseNotes.render("= p 1.0.0\n\ninclude::other.adoc[]\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("include::"))
expect ReleaseNotes.render("= p 1.0.0\n\n++++\n<b>raw</b>\n++++\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("++++"))
expect ReleaseNotes.render("= p 1.0.0\n\nInline +++<b>raw</b>+++.\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("+++"))
expect ReleaseNotes.render("= p 1.0.0\n\nInline pass:[<b>raw</b>].\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("pass:"))
expect ReleaseNotes.render("= p 1.0.0\n\nimage::diagram.png[Diagram]\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("image::"))
expect ReleaseNotes.render("= p 1.0.0\n\nSee image:icon.png[Icon].\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("image:"))
expect ReleaseNotes.render("= p 1.0.0\n\nSee <<section-id>>.\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("<<section-id>>"))
expect ReleaseNotes.render("= p 1.0.0\n\n:toc: left\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("attribute entry :toc: left"))
expect ReleaseNotes.render("= p 1.0.0\n\n[mermaid]\n....\ngraph LR\n....\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(UnsupportedConstruct("[mermaid]"))

# Invalid tables fail clearly.
expect ReleaseNotes.render("= p 1.0.0\n\n[cols=\"1,2\",options=\"header\"]\n|===\n| A | B\n| only-one\n|===\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(InvalidTable("table has 3 cells, which is not a multiple of 2 columns"))
expect ReleaseNotes.render("= p 1.0.0\n\n|===\n2+| span\n|===\n", { title: "p 1.0.0", bindings: [], xref_base: Err(Missing) }) == Err(InvalidTable("unsupported table cell span or style: 2+| span"))

# CLI argument parsing tests.
expect ReleaseNotes.parse_args(["docs/releases/0.5.0.adoc", "--output", "dist/release-notes.md", "--title", "roc-ray 0.5.0", "--bind", "platform-url=https://example.com/p.tar.zst", "--xref-base", "https://example.com/docs"]) == Ok({ source: "docs/releases/0.5.0.adoc", output: "dist/release-notes.md", title: "roc-ray 0.5.0", bindings: [{ name: "platform-url", value: "https://example.com/p.tar.zst" }], xref_base: Ok("https://example.com/docs") })
expect ReleaseNotes.parse_args(["notes.adoc", "--output", "out.md"]).is_err()
expect ReleaseNotes.parse_args(["notes.adoc", "--title", "p 1.0.0"]).is_err()
expect ReleaseNotes.parse_args(["notes.adoc", "--output", "out.md", "--title", "p 1.0.0", "--bind", "a=1", "--bind", "a=2"]).is_err()
expect ReleaseNotes.parse_args(["notes.adoc", "--output", "out.md", "--title", "p 1.0.0", "--bind", "bad"]).is_err()
expect ReleaseNotes.parse_args(["notes.adoc", "--output", "out.md", "--title", "p 1.0.0", "--xref-base", "ftp://example.com"]).is_err()
expect ReleaseNotes.parse_args(["notes.adoc", "--output", "out.md", "--title", "p 1.0.0", "--unknown"]).is_err()
