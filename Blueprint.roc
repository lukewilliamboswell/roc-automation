# Development environment and tasks for roc-automation, realized by roc-blueprint with Nix.
#
#     blueprint run check                           # what CI checks of the Roc scripts
#     blueprint run check-settings -- owner/name    # compare a repository's settings with the manual
#     blueprint run compatibility-report            # what actions/compatibility-report runs
#     blueprint run publish-release                 # what actions/publish-release runs
#     blueprint shell                               # the environment, to run scripts/*.roc directly
#     blueprint update                              # refresh Blueprint.lock
#
# `roc-stable` is the release named below; it runs the scripts under scripts/.
# Nothing here provides a bare `roc`.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/65W3jUctLRNGLqDkPbreLaCeKnngToAmsStFzRngzbYv.tar.zst" }

import pf.Recipes

config = [
	Name("roc-automation"),
	Packages("nix", From(NixPackages("github:NixOS/nixpkgs/nixos-unstable"))),
	Environment(
		"dev",
		[
			Programs([Fetch("roc-stable", Recipes.roc_release("0.1.0"))]),
			# Every bundle the scripts depend on, including dependencies of
			# dependencies: `roc-stable deps scripts/check_all.roc` lists them.
			RocPackages([
				"https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
				"https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
				"https://github.com/Karakatiza666/roc-app-header/releases/download/0.2.0/FzQMiNUEVVqPzCqcXZjQvnYUEFJUshLZK63tCPytRyNU.tar.zst",
				"https://github.com/Karakatiza666/roc-semver/releases/download/0.2.1/6BPnjRNpioc4pS8vxuiYDV3kNi13wMC6emA4qiPHK75L.tar.zst",
				"https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
				"https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
				"https://github.com/lukewilliamboswell/weaver/releases/download/0.11.0/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
				"https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
				"https://github.com/roc-lang/unicode/releases/download/4.4.1/7aDTnWAtMcnE4fwtFAbRDehuW4NTSBXZmQD73WdEMG4C.tar.zst",
			]),
			# Programs the scripts start.
			Tools(["nix#coreutils", "nix#gh"]),
		],
	),
	Shell("default", [Use("dev")]),
	# Everything CI checks of the Roc scripts.
	Task("check", [Use("dev"), Run(["scripts/check_all.roc"])]),
	# Compare a repository's GitHub settings with the "Repository settings"
	# chapter. Read-only; needs a `gh` login with administration access.
	Task("check-settings", [Use("dev"), Run(["scripts/check_settings.roc"])]),
	# Read-only version inventory, published alongside the manual.
	Task("downstream-status", [Use("dev"), Run(["scripts/downstream_status.roc"])]),
	# Canonical published-release compatibility utility, also built by its action.
	Task("release-compatibility", [Use("dev"), Run(["scripts/release_compatibility.roc"])]),
	# The two shared actions that are Roc scripts. Each action runs its task
	# from its own checkout of this repository, with its inputs in the
	# environment, and Blueprint.lock fixes everything the task starts.
	Task("compatibility-report", [Use("dev"), Run(["scripts/compatibility_report.roc"])]),
	Task("publish-release", [Use("dev"), Run(["scripts/publish_release.roc"])]),
	# The scripts as static Linux executables, one for each runner architecture,
	# in dist/. A release of these is what the shared actions download, so that a
	# calling job needs neither Nix nor a compiler.
	Task("build-tools", [Use("dev"), Run(["scripts/build_tools.roc"])]),
	# The tooling compiler, as release notes record it.
	Task("compiler-version", [Use("dev"), Run(["roc-stable", "version"])]),
]
