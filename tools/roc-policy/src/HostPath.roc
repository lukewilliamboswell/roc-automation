## Pure host-path normalization for POSIX and Windows paths.
## Windows Path.canonicalize! returns verbatim paths (\\?\C:\... or \\?\UNC\...),
## and Path.list! returns backslash-separated children under forward-slash roots.
HostPath :: [].{

	## Convert Windows verbatim, UNC, or drive paths to "/" separators; leave POSIX paths unchanged.
	portable : Str -> Str
	portable = |text| {
		if text.starts_with("\\\\?\\UNC\\") {
			"//${text.drop_prefix("\\\\?\\UNC\\").replace_each("\\", "/")}"
		} else if text.starts_with("\\\\?\\") {
			text.drop_prefix("\\\\?\\").replace_each("\\", "/")
		} else if is_windows_drive(text) or text.starts_with("\\\\") {
			text.replace_each("\\", "/")
		} else {
			text
		}
	}

	## Strip the Windows verbatim prefix while retaining native separators for process execution.
	unverbatim : Str -> Str
	unverbatim = |text| {
		if text.starts_with("\\\\?\\UNC\\") {
			"\\\\${text.drop_prefix("\\\\?\\UNC\\")}"
		} else if text.starts_with("\\\\?\\") {
			text.drop_prefix("\\\\?\\")
		} else {
			text
		}
	}

	## Convert a portable Windows path to native "\" separators; leave POSIX paths unchanged.
	to_native : Str -> Str
	to_native = |text| {
		norm = portable(text)
		if is_windows(norm) {
			norm.replace_each("/", "\\")
		} else {
			norm
		}
	}

	## Accept POSIX absolute paths ("/..."), Windows drive paths ("C:/..." or "C:\..."), and UNC paths.
	is_absolute : Str -> Bool
	is_absolute = |text| {
		text.starts_with("/") or is_windows_drive(text) or (text.starts_with("\\\\") and text.to_utf8().len() > 2)
	}

	## True when a portable path represents a Windows drive or UNC location.
	is_windows : Str -> Bool
	is_windows = |text| is_windows_drive(text) or text.starts_with("//")

	## Extract one direct child entry name from a parent directory listing.
	child_name : Str, Str -> Try(Str, Str)
	child_name = |parent, child| {
		p = trim_root_slash(portable(parent))
		c = portable(child)
		name =
			if p == "/" and c.starts_with("/") {
				c.drop_prefix("/")
			} else if c.starts_with("${p}/") {
				c.drop_prefix("${p}/")
			} else if c.starts_with("${p}\\") {
				c.drop_prefix("${p}\\")
			} else {
				return Err("filesystem returned a path outside directory")
			}
		if name.is_empty() or name.contains("/") or name.contains("\\") {
			return Err("filesystem returned an unsafe child entry")
		}
		Ok(name)
	}

	## Check that a canonicalized child path matches root + "/" + relative without symlink escape.
	matches_child : Str, Str, Str -> Bool
	matches_child = |root, relative, canonical| {
		r = trim_root_slash(portable(root))
		c = portable(canonical)
		expected = if (r == "/") "/${relative}" else "${r}/${relative}"
		c == expected
	}

	## Match a compiler-reported PASS path against expected absolute or relative source paths.
	same_source : Str, Str, Str -> Bool
	same_source = |reported, expected_absolute, expected_relative| {
		norm_abs = portable(expected_absolute)
		norm_rep = portable(reported)
		if norm_rep == norm_abs or reported == expected_relative {
			return True
		}
		if is_windows(norm_abs) {
			if fold_drive_letter(norm_rep) == fold_drive_letter(norm_abs) {
				return True
			}
			if reported.replace_each("\\", "/") == expected_relative {
				return True
			}
		}
		False
	}
}

is_windows_drive : Str -> Bool
is_windows_drive = |text| {
	bytes = text.to_utf8()
	if bytes.len() < 3 {
		return False
	}
	first = bytes.get(0) ?? 0
	second = bytes.get(1) ?? 0
	third = bytes.get(2) ?? 0
	is_ascii_letter(first) and second == ':' and (third == '/' or third == '\\')
}

is_ascii_letter : U8 -> Bool
is_ascii_letter = |byte| (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z')

trim_root_slash : Str -> Str
trim_root_slash = |path| if (path.ends_with("/") and path != "/") path.drop_suffix("/") else path

fold_drive_letter : Str -> Str
fold_drive_letter = |text| {
	if !is_windows_drive(text) {
		return text
	}
	bytes = text.to_utf8()
	first = bytes.get(0) ?? 0
	lower = if (first >= 'A' and first <= 'Z') first + 32 else first
	Str.from_utf8_lossy([lower].concat(bytes.drop_first(1)))
}
