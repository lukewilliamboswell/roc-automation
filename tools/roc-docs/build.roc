app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.26.0-rc2/Gj3zVDr3qrQa6aTh7Z1zgUfe9NeBE6R76T5ho3xrc8af.tar.zst",
	roc: "nightly-2026-10-28-bad769b",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import cli.Stderr

# Run from the repository root with ROC naming the pinned compiler. This
# separate build keeps documentation renderer independent of the controller toolchain.
# Optional argument selects one release system; no arguments build all systems.
main! = |args| {
	requested = args.map(OsStr.display)
	compiler = Env.var_str!("ROC")?
	Path.create_all!("dist")?
	release_targets = [
		{ roc: "x64musl", system: "x86_64-linux" },
		{ roc: "arm64musl", system: "aarch64-linux" },
		{ roc: "arm64mac", system: "aarch64-darwin" },
		{ roc: "x64win", system: "x86_64-windows" },
	]
	selected = match requested {
		[] => release_targets
		[system] => release_targets.keep_if(|target| target.system == system)
		_ => []
	}
	if selected.is_empty() {
		Stderr.line!("usage: roc tools/roc-docs/build.roc [x86_64-linux|aarch64-linux|aarch64-darwin|x86_64-windows]")?
		return Err(Exit(2))
	}
	# Windows has no python3 command; its executables need the .exe suffix.
	python = if (Env.platform!().os == WINDOWS) "python" else "python3"
	for target in selected {
		suffix = if (target.system == "x86_64-windows") ".exe" else ""
		output = "dist/roc-docs-${target.system}${suffix}"
		Stdout.line!("Building ${output}")?
		Cmd.new(OsStr.from_str(python)).args(
			[
				"tools/roc-docs/tests/run_roc_tests.py",
				"--build",
				compiler,
				"build",
				"tools/roc-docs/main.roc",
				"--opt=speed",
				"--target=${target.roc}",
				"--output=${output}",
			].map(OsStr.from_str),
		).exec!()?
	}
	Ok({})
}
