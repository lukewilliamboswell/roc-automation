app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import cli.Stderr

# Run from the repository root with ROC naming the pinned compiler. This
# separate build keeps policy utilities independent of the controller toolchain.
# Optional argument selects one release system; no arguments build all systems.
main! = |args| {
	raw_requested = args.map(OsStr.display)
	requested = match raw_requested {
		["--", .. as rest] => rest
		_ => raw_requested
	}
	compiler = Env.var_str!("ROC")?
	Path.create_all!("dist")?
	release_targets = [
		{ roc: "x64musl", system: "x86_64-linux", suffix: "" },
		{ roc: "arm64musl", system: "aarch64-linux", suffix: "" },
		{ roc: "arm64mac", system: "aarch64-darwin", suffix: "" },
		{ roc: "x64win", system: "x86_64-windows", suffix: ".exe" },
	]
	selected = match requested {
		[] => release_targets
		[system] => release_targets.keep_if(|target| target.system == system)
		_ => []
	}
	if selected.is_empty() {
		Stderr.line!("usage: roc tools/roc-policy/build.roc [x86_64-linux|aarch64-linux|aarch64-darwin|x86_64-windows]")?
		return Err(Exit(2))
	}
	for target in selected {
		output = "dist/roc-policy-${target.system}${target.suffix}"
		Stdout.line!("Building ${output}")?
		Cmd.new(OsStr.from_str(compiler)).args(
			[
				"build",
				"--no-cache",
				"tools/roc-policy/main.roc",
				"--opt=size",
				"--target=${target.roc}",
				"--output=${output}",
			].map(OsStr.from_str),
		).call!()?
	}
	Ok({})
}
