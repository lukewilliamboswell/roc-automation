## Import-path glob matcher for written module and compile-time file imports.
## Separate from PathGlob so filesystem and selector safety rules stay strict:
## ImportGlob permits `.`, `..` and leading `/` segments while rejecting
## unsupported syntax, backslashes, control characters and excessive length.
ImportGlob :: [].{

	## Reject unsupported syntax rather than interpreting it as literal text.
	validate : Str -> Try({}, Str)
	validate = |pattern| {
		validate_parts(pattern)?
		if pattern.to_utf8().any(|b| b == '[' or b == ']' or b == '{' or b == '}' or b == '!' or b == '\\') {
			return Err("unsupported import glob syntax")
		}
		if split_import_parts(pattern).any(|part| part.contains("**") and part != "**") {
			return Err("double star must be an entire path component")
		}
		Ok({})
	}

	## Match an import path against an ImportGlob pattern.
	## A leading `/` is preserved as a distinct root marker component so
	## absolute patterns match only absolute paths.
	matches : Str, Str -> Bool
	matches = |pattern, path| {
		if validate(pattern).is_err() or validate_parts(path).is_err() {
			return False
		}
		parts = split_import_parts(path)
		var $row = [True].concat(parts.map(|_| False))
		for component in split_import_parts(pattern) {
			recursive = component == "**"
			var $next = [recursive and ($row.first() ?? False)]
			for item in parts.map_with_index(|text, index| (text, index)) {
				(text, index) = item
				matched = if recursive {
					($row.get(index + 1) ?? False) or ($next.get(index) ?? False)
				} else {
					($row.get(index) ?? False) and component_matches(component, text)
				}
				$next = $next.append(matched)
			}
			$row = $next
		}
		$row.last() ?? False
	}
}

split_import_parts : Str -> List(Str)
split_import_parts = |path| {
	if path.starts_with("/") {
		rest = path.drop_prefix("/")
		if (rest.is_empty()) ["/"] else ["/"].concat(rest.split_on("/"))
	} else {
		path.split_on("/")
	}
}

validate_parts : Str -> Try({}, Str)
validate_parts = |path| {
	bytes = path.to_utf8()
	if bytes.is_empty() or bytes.len() > 4096 {
		return Err("import path or pattern must contain 1 to 4096 UTF-8 bytes")
	}
	if bytes.any(|b| b < 32 or b == 127 or b == '\\') or bytes.map_with_index(|b, index| b == 194 and (bytes.get(index + 1) ?? 0) >= 128 and (bytes.get(index + 1) ?? 0) <= 159).any(|control| control) {
		return Err("import path or pattern contains a control character or backslash")
	}
	parts = split_import_parts(path)
	if parts.len() > 128 {
		return Err("import path or pattern must use at most 128 components")
	}
	# Allow a single leading `/` marker; reject empty interior/trailing segments.
	tail = if (path.starts_with("/") and parts.len() > 1) parts.drop_first(1) else parts
	if tail.any(Str.is_empty) {
		return Err("import path or pattern contains an empty component")
	}
	Ok({})
}

scalars : Str -> List(List(U8))
scalars = |text| {
	var $out = []
	var $current = []
	for b in text.to_utf8() {
		if b < 128 or b >= 192 {
			if !$current.is_empty() {
				$out = $out.append($current)
			}
			$current = [b]
		} else {
			$current = $current.append(b)
		}
	}
	if !$current.is_empty() {
		$out = $out.append($current)
	}
	$out
}

component_matches : Str, Str -> Bool
component_matches = |pattern, text| {
	if pattern == "/" or text == "/" {
		return pattern == text
	}
	characters = scalars(text)
	var $row = [True].concat(characters.map(|_| False))
	for token in scalars(pattern) {
		star = token == ['*']
		var $next = [star and ($row.first() ?? False)]
		for item in characters.map_with_index(|character, index| (character, index)) {
			(character, index) = item
			matched = if star {
				($row.get(index + 1) ?? False) or ($next.get(index) ?? False)
			} else {
				($row.get(index) ?? False) and (token == ['?'] or token == character)
			}
			$next = $next.append(matched)
		}
		$row = $next
	}
	$row.last() ?? False
}
