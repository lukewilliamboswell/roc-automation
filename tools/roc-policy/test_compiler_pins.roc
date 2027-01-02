app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/CompilerPins

cli_url = "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst"

http_url = "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst"

other_url = "https://example.com/undeclared.tar.zst"

# Blueprint extraction: Command forms and multi-line RocPackages
expect {
	bp = Str.join_with(
		[
			"app [config] { pf: platform \"https://example.com/blueprint.tar.zst\" }",
			"config = [",
			"\tEnvironment(",
			"\t\t\"dev\",",
			"\t\t[",
			"\t\t\tCommand(\"roc-stable\", \"nix#rocpkgs.0.1.0\"),",
			"\t\t\tRocPackages([",
			"\t\t\t\t\"${cli_url}\",",
			"\t\t\t\t\"${http_url}\",",
			"\t\t\t]),",
			"\t\t],",
			"\t),",
			"]",
		],
		"\n",
	)
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("0.1.0") and info.has_roc_packages and info.roc_packages == [cli_url, http_url]
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Command(\"roc-stable\", \"rocpkgs.nightly-2026-10-09-258ab27\"), RocPackages([\"${cli_url}\"])])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("nightly-2026-10-09-258ab27") and info.roc_packages == [cli_url]
		Err(_) => False
	}
}

# Blueprint extraction: Fetch / Recipes.roc_nightly / Recipes.roc_release / Program / URL recipes
expect {
	bp = Str.join_with(
		[
			"app [config] { pf: platform \"https://example.com/blueprint.tar.zst\" }",
			"import pf.Recipes",
			"config = [",
			"\tEnvironment(\"fixed-tools\", [Programs([Fetch(\"roc-stable\", Recipes.roc_nightly(\"nightly-2026-10-18-1df370f\"))])]),",
			"]",
		],
		"\n",
	)
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("nightly-2026-10-18-1df370f") and !info.has_roc_packages and info.roc_packages.is_empty()
		Err(_) => False
	}
}

expect {
	bp = Str.join_with(
		[
			"app [config] { pf: platform \"https://example.com/blueprint.tar.zst\" }",
			"import pf.Recipes",
			"config = [",
			"\tEnvironment(\"fixed-tools\", [",
			"\t\tPrograms([Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))]),",
			"\t\tRocPackages([\"${cli_url}\"]),",
			"\t]),",
			"]",
		],
		"\n",
	)
	actual = CompilerPins.extract_blueprint(bp)
	actual == Ok({ compiler: Ok("0.1.0"), roc_packages: [cli_url], has_roc_packages: True })
}

expect {
	bp = "config = [Environment(\"dev\", [Program(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("0.1.0")
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Fetch(\"roc-stable\", Recipes.file(\"https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux.tar.gz\"))])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("0.1.0")
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Fetch(\"roc-stable\", Recipes.tar_gz(\"https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-18-1df370f/roc.tar.gz\"))])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("nightly-2026-10-18-1df370f")
		Err(_) => False
	}
}

# Local constant references and field access work in Blueprint declarations
expect {
	bp = Str.join_with(
		[
			"tooling = { compiler: \"0.1.0\", bundles: [\"${cli_url}\"] }",
			"config = [",
			"\tEnvironment(\"dev\", [",
			"\t\tPrograms([Fetch(\"roc-stable\", Recipes.roc_release(tooling.compiler))]),",
			"\t\tRocPackages(tooling.bundles),",
			"\t]),",
			"]",
		],
		"\n",
	)
	CompilerPins.extract_blueprint(bp) == Ok({ compiler: Ok("0.1.0"), roc_packages: [cli_url], has_roc_packages: True })
}

expect {
	bp = "ver = \"0.1.0\"\nconfig = [Environment(\"dev\", [Command(\"roc-stable\", \"nix#rocpkgs.\${ver}\")])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("0.1.0")
		Err(_) => False
	}
}

# Comments mentioning roc-stable are ignored; missing declaration fails
expect {
	bp = "# Command(\"roc-stable\", \"nix#rocpkgs.0.1.0\")\nconfig = [Environment(\"dev\", [Expect([\"roc\"])])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

# Unsupported and empty declarations fail
expect {
	bp = "config = [Environment(\"dev\", [Command(\"roc-stable\", \"nix#pkgs.roc\")])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Command(\"roc-stable\", \"nix#rocpkgs.\")])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Fetch(\"roc-stable\", Recipes.file(\"https://example.com/custom-roc\"))])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

expect {
	bp = "config = [Environment(\"dev\", [Fetch(\"roc-stable\", custom_recipe())])]\n"
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

# Ambiguous conflicting declarations fail; agreeing repeated declarations pass
expect {
	bp = Str.join_with(
		[
			"config = [",
			"\tEnvironment(\"dev\", [Command(\"roc-stable\", \"nix#rocpkgs.0.1.0\")]),",
			"\tEnvironment(\"ci\", [Programs([Fetch(\"roc-stable\", Recipes.roc_release(\"0.2.0\"))])]),",
			"]",
		],
		"\n",
	)
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler.is_err()
		Err(_) => False
	}
}

expect {
	bp = Str.join_with(
		[
			"config = [",
			"\tEnvironment(\"dev\", [Command(\"roc-stable\", \"nix#rocpkgs.0.1.0\")]),",
			"\tEnvironment(\"ci\", [Programs([Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))])]),",
			"]",
		],
		"\n",
	)
	match CompilerPins.extract_blueprint(bp) {
		Ok(info) => info.compiler == Ok("0.1.0")
		Err(_) => False
	}
}

# Invalid Blueprint syntax or invalid RocPackages fails completely
expect CompilerPins.extract_blueprint("config = [\n").is_err()
expect CompilerPins.extract_blueprint("config = [RocPackages(\"not-a-list\")]\n").is_err()

# Script validation: single-line and multi-line headers pass identically
check_script = |path, source| CompilerPins.check_source({
	path,
	source: source.to_utf8(),
	compiler: "0.1.0",
	scripts_dir: "scripts",
	roc_packages: [cli_url, http_url],
	check_roc_packages: True,
})

expect check_script(
	"scripts/check.roc",
	"#!/usr/bin/env roc-stable\napp [main!] { cli: platform \"${cli_url}\", roc: \"0.1.0\" }\nmain! = |_| Ok({})\n",
).is_empty()

expect check_script(
	"scripts/check.roc",
	"#!/usr/bin/env roc-stable\napp [main!] {\n\tcli: platform \"${cli_url}\",\n\thttp: \"${http_url}\",\n\tlocal: \"../package/main.roc\",\n\troc: \"0.1.0\",\n}\nmain! = |_| Ok({})\n",
).is_empty()

# Helper module under scripts/src does not need shebang or app pin
expect check_script(
	"scripts/src/Helper.roc",
	"Helper :: [].{\n\trecord = { roc: \"0.2.0\" }\n}\n",
).is_empty()

# Wrong shebang, wrong pin, and undeclared URL are ALL reported together
expect {
	issues = check_script(
		"scripts/bad.roc",
		"#!/usr/bin/env roc\napp [main!] {\n\tcli: platform \"${other_url}\",\n\troc: \"0.2.0\",\n}\nmain! = |_| Ok({})\n",
	)
	issues.map(|i| i.rule) == ["pins/shebang", "pins/compiler-pin", "pins/roc-packages"]
}

# Missing shebang and missing roc pin are both reported
expect {
	issues = check_script(
		"scripts/missing.roc",
		"app [main!] { cli: platform \"${cli_url}\" }\nmain! = |_| Ok({})\n",
	)
	issues.map(|i| i.rule) == ["pins/shebang", "pins/compiler-pin"]
}

# Product sources outside scripts/: body record { roc: "..." } is NOT a header pin
expect check_script(
	"apps/demo/main.roc",
	"app [main!] {\n\tcli: platform \"${cli_url}\",\n}\nmain! = |_| {\n\tinfo = { roc: \"0.1.0\" }\n\tOk({})\n}\n",
).is_empty()

expect check_script(
	"package/main.roc",
	"package [Thing] {}\n",
).is_empty()

# Product app, package, and platform headers with roc: pin are rejected (single-line and multi-line)
expect check_script(
	"apps/demo/main.roc",
	"app [main!] { cli: platform \"${cli_url}\", roc: \"0.1.0\" }\nmain! = |_| Ok({})\n",
).map(|i| i.rule) == ["pins/no-compiler-pin"]

expect check_script(
	"apps/demo/main.roc",
	"app [main!] {\n\tcli: platform \"${cli_url}\",\n\troc: \"0.1.0\",\n}\nmain! = |_| Ok({})\n",
).map(|i| i.rule) == ["pins/no-compiler-pin"]

expect check_script(
	"package/main.roc",
	"package [Thing] {\n\troc: \"0.1.0\",\n}\n",
).map(|i| i.rule) == ["pins/no-compiler-pin"]

expect check_script(
	"platform/main.roc",
	"platform \"demo\" requires {} exposes [] packages { roc: \"0.1.0\" } provides {}\n",
).map(|i| i.rule) == ["pins/no-compiler-pin"]

# Incomplete syntax and invalid UTF-8 produce syntax/incomplete
expect check_script("apps/broken.roc", "x = [\n").map(|i| i.rule) == ["syntax/incomplete"]
expect CompilerPins.check_source({
	path: "apps/bad_utf8.roc",
	source: [0x23, 0x20, 0xff, 0x0a],
	compiler: "0.1.0",
	scripts_dir: "scripts",
	roc_packages: [],
	check_roc_packages: False,
}).map(|i| i.rule) == ["syntax/incomplete"]

# Legacy pin files emit file-specific findings
expect {
	findings = CompilerPins.check_legacy_files([".roc-version", ".github/roc-nightly.json"])
	findings.map(|f| (f.path, f.issue.rule)) == [(".roc-version", "pins/legacy-file"), (".github/roc-nightly.json", "pins/legacy-file")]
}

main! = |_args| Ok({})
