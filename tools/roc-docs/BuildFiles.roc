import cli.Path
import BuildOptions

## Bounded regular-file access. Paths are checked component by component before
## reads, copies, or directory creation; documentation never selects host paths.
BuildFiles :: [].{
	Entry : { path : Str, absolute : Path }
	inside! : Path, Str => Try(Path, Str)
	inside! = |root, relative| {
		if !BuildOptions.safe_path(relative) {
			return Err("unsafe relative path: ${relative}")
		}
		var $cursor = root
		for part in relative.split_on("/") {
			$cursor = Path.join($cursor, part)
			if Path.exists!($cursor).map_err(|e| Str.inspect(e))? {
				match Path.type!($cursor).map_err(|e| Str.inspect(e))? {
					IsSymLink => return Err("symlink not accepted: ${relative}")
					IsOther => return Err("special file not accepted: ${relative}")
					_ => {}
				}
			}
		}
		Ok($cursor)
	}
	read! : Path, U64 => Try(List(U8), Str)
	read! = |path, limit| {
		if !Path.is_file!(path).map_err(|e| Str.inspect(e))? {
			return Err("input must be a regular file: ${Path.display(path)}")
		}
		if Path.size_in_bytes!(path).map_err(|e| Str.inspect(e))? > limit {
			return Err("input exceeds byte limit: ${Path.display(path)}")
		}
		bytes = Path.read_bytes!(path).map_err(|e| Str.inspect(e))?
		if bytes.len() > limit {
			return Err("input changed beyond byte limit")
		}
		Ok(bytes)
	}
	list! : Path => Try(List(Entry), Str)
	list! = |root| walk!(root, "", 0, [])

	## Windows canonical paths are verbatim (\\?\C:\...), where "/" is not a
	## separator. A drive or UNC path with "/" separators joins on every system.
	portable : Path -> Try(Path, Str)
	portable = |path| {
		text = Path.to_str(path).map_err(|_| "paths must be valid UTF-8")?
		if text.starts_with("\\\\?\\UNC\\") {
			Ok(Path.utf8("//${Str.join_with(text.drop_prefix("\\\\?\\UNC\\").split_on("\\"), "/")}"))
		} else if text.starts_with("\\\\?\\") {
			Ok(Path.utf8(Str.join_with(text.drop_prefix("\\\\?\\").split_on("\\"), "/")))
		} else {
			Ok(path)
		}
	}
	copy! : Path, Path => Try({}, Str)
	copy! = |source, target| {
		if !Path.is_file!(source).map_err(|e| Str.inspect(e))? {
			return Err("copy input must remain a regular file")
		}
		parent = parent_of(target)
		Path.create_all!(parent).map_err(|e| Str.inspect(e))?
		Path.copy!(source, target).map_err(|e| Str.inspect(e))
	}
	parent_path = |path| parent_of(path)
	write_text! = |root, relative, source| {
		path = inside!(root, relative)?
		Path.create_all!(parent_of(path)).map_err(|e| Str.inspect(e))?
		Path.write_utf8!(path, source).map_err(|e| Str.inspect(e))
	}
	write_bytes! = |root, relative, bytes| {
		path = inside!(root, relative)?
		Path.create_all!(parent_of(path)).map_err(|e| Str.inspect(e))?
		Path.write_bytes!(path, bytes).map_err(|e| Str.inspect(e))
	}
}

parent_of = |path| Path.utf8(Str.join_with(Path.display(path).split_on("/").drop_last(1), "/"))

walk! : Path, Str, U64, List(BuildFiles.Entry) => Try(List(BuildFiles.Entry), Str)
walk! = |current, prefix, depth, found| {
	if depth > 32 {
		return Err("documentation directory nesting exceeds limit")
	}
	var $files = found
	children = Path.list!(current).map_err(|e| Str.inspect(e))?
	if children.len() + $files.len() > 8192 {
		return Err("documentation file count exceeds limit")
	}
	parent = Path.to_str(current).map_err(|_| "documentation paths must be valid UTF-8")?
	for child in children {
		text = Path.to_str(child).map_err(|_| "documentation paths must be valid UTF-8")?
		# Windows lists children of a "/"-separated directory with a backslash.
		name =
			if text.starts_with("${parent}/") {
				text.drop_prefix("${parent}/")
			} else if text.starts_with("${parent}\\") {
				text.drop_prefix("${parent}\\")
			} else {
				return Err("filesystem returned a path outside documentation root")
			}
		relative = if (prefix == "") name else "${prefix}/${name}"
		if name.contains("/") or !BuildOptions.safe_path(relative) {
			return Err("unsafe documentation filename: ${relative}")
		}
		match Path.type!(child).map_err(|e| Str.inspect(e))? {
			IsFile => {
				$files = $files.append({ path: relative, absolute: child })
			}
			IsDir => {
				$files = walk!(child, relative, depth + 1, $files)?
			}
			_ => return Err("documentation tree contains a symlink or special file: ${relative}")
		}
		if $files.len() > 4096 {
			return Err("documentation file count exceeds limit")
		}
	}
	Ok($files.sort_with(|a, b| compare_text(a.path, b.path)))
}

compare_text = |a, b| {
	left = a.to_utf8()
	right = b.to_utf8()
	for i in 0..<(if (left.len() < right.len()) left.len() else right.len()) {
		l = left.get(i) ?? 0
		r = right.get(i) ?? 0
		if l < r {
			return Before
		}
		if l > r {
			return After
		}
	}
	if (left.len() < right.len()) Before else if (left.len() > right.len()) After else Same
}
