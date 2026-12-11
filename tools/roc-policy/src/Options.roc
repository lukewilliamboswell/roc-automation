import CompilerPins
import HostPath
import PathGlob
import PolicyConfig

## Explicit commands keep source checking independent of compiler execution.
Options :: [].{
	Value : {
		command : Str,
		root : Str,
		config : Str,
		definition : Str,
		format : Str,
		compiler : Str,
		path : Str,
		blueprint : Str,
		blueprint_explicit : Bool,
		scripts_dir : Str,
		exclude : List(Str),
	}
	usage = "roc-policy <check|check-pins|manifest|run-tests|explain-config> [--root PATH] [--config PATH] [--definition NAME] [--format text|json] [--compiler ABSOLUTE_PATH|TAG] [--path RELATIVE_PATH] [--blueprint FILE] [--scripts-dir DIR] [--exclude GLOB]...\nroc-policy --help | --licenses | list-profiles\nDefaults: root '.', config 'Blueprint.roc', definition 'repository_policy', blueprint 'Blueprint.roc', scripts-dir 'scripts'.\ncheck/check-pins/manifest never execute source or external tools.\nrun-tests explicitly invokes the supplied Roc compiler and checks static test PASS locations (cached results accepted).\nExit: 0 completed/pass; 1 policy violations; 2 invalid input or incomplete analysis."
	parse : List(Str) -> Try(Value, Str)
	parse = |args| {
		command = args.first() ?? ""
		if !["check", "check-pins", "manifest", "run-tests", "explain-config"].contains(command) {
			return Err("unknown or missing command")
		}
		var $value = {
			command,
			root: ".",
			config: "Blueprint.roc",
			definition: "repository_policy",
			format: "text",
			compiler: "",
			path: "",
			blueprint: "Blueprint.roc",
			blueprint_explicit: False,
			scripts_dir: "scripts",
			exclude: [],
		}
		var $remaining = args.drop_first(1)
		var $seen = []
		while !$remaining.is_empty() {
			(flag, argument, rest) = match $remaining {
				[key, supplied, .. as remaining] if key.starts_with("--") and !supplied.starts_with("--") => (key, supplied, remaining)
				_ => return Err("options require a value")
			}
			if flag != "--exclude" {
				if $seen.contains(flag) {
					return Err("duplicate option ${flag}")
				}
				$seen = $seen.append(flag)
			}
			$value = match flag {
				"--root" => { ..$value, root: argument }
				"--config" => { ..$value, config: argument }
				"--definition" => { ..$value, definition: argument }
				"--format" => { ..$value, format: argument }
				"--compiler" => { ..$value, compiler: argument }
				"--path" => { ..$value, path: argument }
				"--blueprint" => { ..$value, blueprint: argument, blueprint_explicit: True }
				"--scripts-dir" => { ..$value, scripts_dir: argument }
				"--exclude" => { ..$value, exclude: $value.exclude.append(argument) }
				_ => return Err("unknown option ${flag}")
			}
			$remaining = rest
		}
		if !["text", "json"].contains($value.format) {
			return Err("format must be text or json")
		}
		if command == "run-tests" and !HostPath.is_absolute($value.compiler) {
			return Err("run-tests requires --compiler with an absolute executable path")
		}
		if command == "check-pins" and $value.compiler != "" and !CompilerPins.valid_compiler_tag($value.compiler) {
			return Err("--compiler must be a valid compiler version or nightly tag")
		}
		if command != "run-tests" and command != "check-pins" and $value.compiler != "" {
			return Err("--compiler is only valid for run-tests or check-pins")
		}
		if $value.path != "" and command != "explain-config" {
			return Err("--path is only valid for explain-config")
		}
		if command == "check-pins" {
			if $seen.contains("--config") {
				return Err("--config is not valid for check-pins; use --blueprint")
			}
			if $seen.contains("--definition") {
				return Err("--definition is not valid for check-pins")
			}
			if !PolicyConfig.safe_path($value.blueprint) {
				return Err("--blueprint must be a safe relative path")
			}
			if !PolicyConfig.safe_path($value.scripts_dir) {
				return Err("--scripts-dir must be a safe relative path")
			}
			for pattern in $value.exclude {
				PathGlob.validate(pattern).map_err(|msg| "invalid --exclude glob \"${pattern}\": ${msg}")?
			}
		} else {
			if $seen.contains("--blueprint") {
				return Err("--blueprint is only valid for check-pins")
			}
			if $seen.contains("--scripts-dir") {
				return Err("--scripts-dir is only valid for check-pins")
			}
			if !$value.exclude.is_empty() {
				return Err("--exclude is only valid for check-pins")
			}
		}
		Ok($value)
	}
}
