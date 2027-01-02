#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	header: "https://github.com/Karakatiza666/roc-app-header/releases/download/0.2.0/FzQMiNUEVVqPzCqcXZjQvnYUEFJUshLZK63tCPytRyNU.tar.zst",
	roc: "0.1.0",
	semver: "https://github.com/Karakatiza666/roc-semver/releases/download/0.2.1/6BPnjRNpioc4pS8vxuiYDV3kNi13wMC6emA4qiPHK75L.tar.zst",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.11.0/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.Env
import cli.System
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import weaver.Cli
import weaver.Opt
import weaver.Param
import weaver.SubCmd
import src/AppHeader
import src/Compatibility
import src/CompilerContracts
import src/Examples
import src/GitHub
import src/PlatformProfiles
import src/ReleaseNotes
import src/ReleasePackage

## Build and test what a Roc package or platform release publishes. The shared
## release workflow runs this utility; a maintainer runs the same commands locally.
##
##     release-package build VERSION          the bundles, examples archive, API docs archive and notes, into dist/
##     release-package build VERSION --platform-bundle DIR
##                                            the same, with the platform bundle the repository built into DIR
##     release-package build VERSION --platform-profiles MANIFEST
##                                            assemble separate prebuilt profiles in an empty release directory
##     release-package build VERSION --platform-profiles MANIFEST --bundles-and-examples-only
##                                            assemble the profiles and examples while the project builds its own docs and notes
##     release-package check-version VERSION  roc bump against the latest release's bundles
##     release-package check-version VERSION --platform-prefix PREFIX [--previous-url URL]
##                                            compare the canonical platform with its published profile or explicit URL
##     release-package test-examples          the working tree's examples against tests/spec.json
##     release-package test-examples --update record what the examples print; writes tests/spec.json if it is missing
##     release-package test-archive           the examples archive in dist/, unchanged, against the bundles in dist/
##     release-package render-notes SOURCE --output FILE --title TITLE [--bind NAME=VALUE]... [--xref-base URL]
##                                            render authored AsciiDoc release notes to deterministic GitHub Markdown
##     release-package check-compiler-contracts SPEC --output DIR
##                                            verify positive controls and negative compiler rejection cases with preserved diagnostics
##
## `roc bundle`, `roc docs`, `roc bump`, `roc check` and `roc build` do the work;
## this utility fixes the order, the names and the checks between them. A
## platform's bundle holds host outputs that only its repository knows how to
## build, so the repository's own bundle command writes it and this utility
## checks it, names it and releases it like any other bundle. It is
## built by `roc-stable` and published as a static executable in each tools
## release; a repository's Blueprint fetches it by digest and runs it as the
## `release-package` task, locally and in the shared workflow alike. The package
## compiler is a different one: the `roc` on PATH or `RP_COMPILER`, the latest
## nightly. `RP_REPOSITORY` names the GitHub repository as `owner/name`; it
## defaults to `GITHUB_REPOSITORY` or the `origin` remote. `RP_NAME` is the
## name in asset file names and defaults to the repository name. `RP_DIRECTORY`
## keeps the command logs; `RP_AUTOMATION` is recorded in the notes as the
## shared workflow revision. `RP_CASE_TIMEOUT_MS` bounds each example case
## to 1–300000 milliseconds and defaults to 10000.
main! = |args| {
	command = match Cli.parse_or_display_message(release_package_cli_parser, args, OsStr.to_raw) {
		Ok(parsed) => parsed
		Err(Help(message)) | Err(Version(message)) => return Stdout.line!(message)
		Err(InvalidUsage(message)) => {
			Stderr.line!(message)?
			return Err(Exit(1))
		}
	}
	result = match command {
		BuildCmd({ version, platform_bundle, platform_profiles, bundles_and_examples_only }) =>
			match (platform_bundle, platform_profiles, bundles_and_examples_only) {
				(Ok(_), Ok(_), _) => Err("--platform-bundle and --platform-profiles cannot be combined")
				(Ok(_), Err(NoValue), True) | (Err(NoValue), Err(NoValue), True) => Err("--bundles-and-examples-only requires --platform-profiles")
				(Ok(directory), Err(NoValue), False) => build!(version, SinglePlatform(directory))
				(Err(NoValue), Ok(manifest), True) => build!(version, PrebuiltProfiles(manifest, BundlesAndExamples))
				(Err(NoValue), Ok(manifest), False) => build!(version, PrebuiltProfiles(manifest, CompleteRelease))
				(Err(NoValue), Err(NoValue), False) => build!(version, NoPlatform)
			}
		CheckVersionCmd({ version, platform_prefix, previous_url }) =>
			match (platform_prefix, previous_url) {
				(Err(NoValue), Ok(_)) => Err("--previous-url requires --platform-prefix")
				(Err(NoValue), Err(NoValue)) => check_version!(version)
				(Ok(prefix), Err(NoValue)) => check_platform_version!(version, prefix, "")
				(Ok(prefix), Ok(url)) => check_platform_version!(version, prefix, url)
			}
		TestExamplesCmd(update) => test_examples!(if (update) Update else Compare)
		TestArchiveCmd => test_archive!()
		RenderNotesCmd(raw) => render_notes_cli!(raw)
		CheckContractsCmd(raw) => check_compiler_contracts!(raw)
	}
	match result {
		Ok({}) => Ok({})
		Err(reason) => {
			Stderr.line!("release-package: ${Compatibility.console(reason)}")?
			Err(Exit(1))
		}
	}
}

ReleasePackageCommand : [
	BuildCmd({ version : Str, platform_bundle : Try(Str, [NoValue]), platform_profiles : Try(Str, [NoValue]), bundles_and_examples_only : Bool }),
	CheckVersionCmd({ version : Str, platform_prefix : Try(Str, [NoValue]), previous_url : Try(Str, [NoValue]) }),
	TestExamplesCmd(Bool),
	TestArchiveCmd,
	RenderNotesCmd({ source : Str, output : Str, title : Str, binds : List(Str), xref_base : Try(Str, [NoValue]) }),
	CheckContractsCmd({ spec : Str, output : Str }),
]

release_package_cli_parser : Cli.CliParser(ReleasePackageCommand)
release_package_cli_parser =
	Cli.assert_valid(
		Cli.finish(
			SubCmd.required([
				SubCmd.finish(
					{
						platform_bundle: Opt.maybe_str({ short: "", long: "platform-bundle", help: "Directory holding a prebuilt platform bundle." }),
						platform_profiles: Opt.maybe_str({ short: "", long: "platform-profiles", help: "Platform profile manifest JSON path." }),
						bundles_and_examples_only: Opt.flag({ short: "", long: "bundles-and-examples-only", help: "Assemble profiles and examples while the project builds its own docs and notes." }),
						version: Param.str({ name: "version", help: "Semantic version to build.", default: NoDefault }),
					}.Cli,
					{ name: "build", description: "Build bundles, examples archive, API docs archive, and notes into dist/.", mapper: |parsed| BuildCmd(parsed) },
				),
				SubCmd.finish(
					{
						platform_prefix: Opt.maybe_str({ short: "", long: "platform-prefix", help: "Platform profile asset prefix to compare against." }),
						previous_url: Opt.maybe_str({ short: "", long: "previous-url", help: "Explicit HTTPS URL of the previous platform bundle." }),
						version: Param.str({ name: "version", help: "Semantic version to check.", default: NoDefault }),
					}.Cli,
					{ name: "check-version", description: "Run roc bump against the latest release's bundles.", mapper: |parsed| CheckVersionCmd(parsed) },
				),
				SubCmd.finish(
					Opt.flag({ short: "", long: "update", help: "Record what the examples print into tests/spec.json." }),
					{ name: "test-examples", description: "Test the working tree's examples against tests/spec.json.", mapper: |update| TestExamplesCmd(update) },
				),
				SubCmd.empty({ name: "test-archive", description: "Test the examples archive in dist/ against the bundles in dist/.", value: TestArchiveCmd }),
				SubCmd.finish(
					{
						output: Opt.str({ short: "", long: "output", help: "Output Markdown file path.", default: NoDefault }),
						title: Opt.str({ short: "", long: "title", help: "Expected AsciiDoc document title.", default: NoDefault }),
						binds: Opt.str_list({ short: "", long: "bind", help: "Placeholder binding as NAME=VALUE (repeatable)." }),
						xref_base: Opt.maybe_str({ short: "", long: "xref-base", help: "Base HTTP(S) URL for resolving xref: links." }),
						source: Param.str({ name: "source", help: "Authored AsciiDoc release notes file.", default: NoDefault }),
					}.Cli,
					{ name: "render-notes", description: "Render authored AsciiDoc release notes to deterministic GitHub Markdown.", mapper: |parsed| RenderNotesCmd(parsed) },
				),
				SubCmd.finish(
					{
						output: Opt.str({ short: "", long: "output", help: "Relative output directory for preserved contract diagnostics.", default: NoDefault }),
						spec: Param.str({ name: "spec", help: "Path to the compiler-contracts JSON specification.", default: NoDefault }),
					}.Cli,
					{ name: "check-compiler-contracts", description: "Verify positive controls and negative compiler rejection cases with preserved diagnostics.", mapper: |parsed| CheckContractsCmd(parsed) },
				),
			]),
			{
				name: "release-package",
				version: "",
				authors: [],
				description: "Build and test what a Roc package or platform release publishes.",
				text_style: Plain,
			},
		),
	)

# The paths every command agrees on. The repository's package lives at
# package/main.roc, or its platform at platform/main.roc; another bundle it
# releases lives at <dir>/package/main.roc.
# Examples live under examples/, as `<name>.roc` files or `<name>/main.roc`
# directories with their sibling modules and data files, with their
# expectations in tests/spec.json. Authored notes live under docs/releases/.
examples_root = Path.utf8("examples")

spec_path = Path.utf8("tests/spec.json")

Settings : { pkg : ReleasePackage.Package, compiler : Str, output : Path, directory : Path, automation : Str, case_timeout_ms : U64 }

settings! : () => Try(Settings, Str)
settings! = || {
	repository = match optional!("RP_REPOSITORY", optional!("GITHUB_REPOSITORY", "")?)? {
		"" => origin_repository!()?
		value => value
	}
	if !GitHub.valid_repository(repository) {
		return Err("RP_REPOSITORY must be owner/name, got ${repository}")
	}
	name = optional!("RP_NAME", Str.split_on(repository, "/").last() ?? "")?
	if !ReleasePackage.valid_name(name) {
		return Err("RP_NAME must be a package name usable in file names, got ${name}")
	}
	case_timeout_ms = match U64.from_str(optional!("RP_CASE_TIMEOUT_MS", "10000")?) {
		Ok(value) if value > 0 and value <= 300_000 => value
		_ => return Err("RP_CASE_TIMEOUT_MS must be 1–300000 milliseconds")
	}
	directory = match optional!("RP_DIRECTORY", "")? {
		"" => Env.create_temp_dir_in!(Path.utf8(optional!("RUNNER_TEMP", optional!("TMPDIR", "/tmp")?)?), "release-package-").map_err(|_| "cannot create a directory for command logs")?
		given => {
			given_path = Path.utf8(given)
			mkdir!(given_path)?
			given_path
		}
	}
	Ok({ pkg: { name, repository }, case_timeout_ms, compiler: optional!("RP_COMPILER", "roc")?, output: Path.utf8(optional!("RP_OUTPUT", "dist")?), directory, automation: optional!("RP_AUTOMATION", "")? })
}

optional! = |name, fallback| {
	match Env.var_str!(OsStr.from_str(name)) {
		Ok("") => Ok(fallback)
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok(fallback)
		Err(_) => Err("${name} is not UTF-8")
	}
}

# `owner/name` from the origin remote, for a maintainer's own checkout.
origin_repository! = || {
	remote = capture!(["git", "config", "--get", "remote.origin.url"], Path.utf8("."), "cannot read the origin remote; set RP_REPOSITORY")?.trim().drop_suffix(".git")
	match Str.split_on(remote.replace_each(":", "/"), "/") {
		[.., owner, name] if GitHub.valid_repository("${owner}/${name}") => Ok("${owner}/${name}")
		_ => Err("the origin remote does not name a GitHub repository; set RP_REPOSITORY")
	}
}

## The next thing GitHub Actions reads from this utility, when it is running there.
output! = |pairs| {
	match optional!("GITHUB_OUTPUT", "")? {
		"" => Ok({})
		file => {
			path = Path.utf8(file)
			before = Path.read_utf8!(path) ?? ""
			lines = pairs.map(
				|(key, value)|
					if (value.contains("\n")) "${key}<<RELEASE_PACKAGE_EOF\n${value}\nRELEASE_PACKAGE_EOF" else "${key}=${value}",
			)
			write!(path, "${before}${Str.join_with(lines, "\n")}\n")
		}
	}
}

read! = |path| Path.read_utf8!(path).map_err(|_| "cannot read ${Path.display(path)}")

write! = |path, text| Path.write_utf8!(path, text).map_err(|_| "cannot write ${Path.display(path)}")

mkdir! = |path| Path.create_all!(path).map_err(|_| "cannot create ${Path.display(path)}")

say! = |text| Stdout.line!(text).map_err(|_| "cannot write to stdout")

file_name = |path| Path.filename(path).map_ok(Path.display).map_err(|_| "${Path.display(path)} has no file name")

parent = |path|
	match Str.split_last(path, "/") {
		Ok({ before, .. }) => before
		Err(_) => "."
	}

## Keep the native parent path and its last separator, including at a drive root.
## A sibling stage allows the release to be installed with a single rename.
profile_output_parent : Path -> Try(Path, Str)
profile_output_parent = |path| {
	problem = "cannot find the parent of ${Path.display(path)}"
	match Path.to_raw(path) {
		UnixBytes(bytes) => parent_units(bytes, |byte| byte == '/').map_ok(Path.unix_bytes).map_err(|_| problem)
		WindowsU16s(units) => parent_units(units, |unit| unit == '/' or unit == '\\').map_ok(Path.windows_u16s).map_err(|_| problem)
		Utf8(text) => parent_units(Str.to_utf8(text), |byte| byte == '/').map_ok(Path.unix_bytes).map_err(|_| problem)
	}
}

parent_units = |units, is_separator| {
	last_name_unit = List.find_last_index(units, |unit| !is_separator(unit))?
	last_separator = List.find_last_index(units.take_first(last_name_unit), is_separator)?
	Ok(units.take_first(last_separator + 1))
}

expect profile_output_parent(Path.windows("D:\\release files\\dist")) == Ok(Path.windows("D:\\release files\\"))
expect profile_output_parent(Path.windows("D:\\dist\\")) == Ok(Path.windows("D:\\"))
expect profile_output_parent(Path.windows("\\\\?\\UNC\\share host\\share\\dist")) == Ok(Path.windows("\\\\?\\UNC\\share host\\share\\"))
expect profile_output_parent(Path.windows("D:/dist")) == Ok(Path.windows("D:/"))
expect profile_output_parent(Path.unix_bytes([47, 255, 47, 100])) == Ok(Path.unix_bytes([47, 255, 47]))

## Run a program with captured output, returning its standard output as text.
## Its standard error is shown only when it fails.
capture! = |argv, cwd, problem| {
	match argv {
		[program, .. as arguments] => {
			ran = Cmd.new(OsStr.from_str(program)).args(arguments.map(OsStr.from_str)).cwd(cwd).stdout(Capture).stderr(Capture).timeout(Duration.millis(600_000)).output_limit(MaxBytes(50_000_000)).manage_tree(Bool.True).run!().map_err(|_| "${problem}: ${program} did not complete")?
			if ran.status != Exited(0) {
				Stderr.write_bytes!(ran.stderr_bytes).map_err(|_| "cannot write to stderr")?
				return Err("${problem}: ${Str.join_with(argv, " ")} failed")
			}
			Str.from_utf8(ran.stdout_bytes).map_err(|_| "${problem}: ${program} printed invalid UTF-8")
		}
		[] => Err("empty command")
	}
}

## Run a program with inherited output, printing it first.
run! = |argv, cwd, problem| {
	say!("+ ${Str.join_with(argv, " ")}")?
	match argv {
		[program, .. as arguments] => Cmd.new(OsStr.from_str(program)).args(arguments.map(OsStr.from_str)).cwd(cwd).call!().map_err(|_| "${problem}: ${Str.join_with(argv, " ")} failed")
		[] => Err("empty command")
	}
}

## Every regular file beneath `directory`, relative to it, in byte order. A
## symbolic link or special file is an error, so nothing outside the tree is
## ever read or archived.
all_files! = |directory| {
	found = walk!(Path.list!(directory).map_err(|_| "cannot list ${Path.display(directory)}")?, [])?
	windows = match System.target!().os() {
		Windows(_) => Bool.True
		_ => Bool.False
	}
	relative = found.map_try(|path| ReleasePackage.relative_file(Path.display(directory), Path.display(path), windows).map_err(|_| "${Path.display(path)} is outside ${Path.display(directory)}"))?
	Ok(GitHub.sort(relative))
}

walk! = |entries, found|
	match entries {
		[path, .. as rest] =>
			match Path.type!(path).map_err(|_| "cannot inspect ${Path.display(path)}")? {
				IsDir => walk!(rest, walk!(Path.list!(path).map_err(|_| "cannot list ${Path.display(path)}")?, found)?)
				IsFile => walk!(rest, found.append(path))
				_ => Err("${Path.display(path)} is not a regular file or directory")
			}
		[] => Ok(found)
	}

## The regular files Git tracks under `directory`, by path. Build outputs are
## not tracked, so they are never bundled or archived; a symbolic link is refused.
tracked! = |directory| {
	listing = capture!(["git", "ls-files", "--", directory], Path.utf8("."), "cannot list the tracked files under ${directory}")?
	paths = GitHub.sort(Str.split_on(listing, "\n").keep_if(|line| line != ""))
	for path in paths {
		match Path.type!(Path.utf8(path)).map_err(|_| "cannot inspect ${path}")? {
			IsFile => {}
			_ => return Err("${path} is tracked but is not a regular file")
		}
	}
	Ok(paths)
}

## A fresh directory under the command log directory, where staged files can
## be inspected after a failure.
temp! = |settings, label| Env.create_temp_dir_in!(settings.directory, "${label}-").map_err(|_| "cannot create a temporary directory under ${Path.display(settings.directory)}")

## The names of the entries directly inside `directory`.
direct_names! = |directory| {
	entries = if (Path.is_dir!(directory) ?? Bool.False) Path.list!(directory).map_err(|_| "cannot list ${Path.display(directory)}")? else []
	entries.map_try(file_name)
}

## Add `entries`, relative to `stage`, to the ZIP `archive`, with fixed times
## and modes so that packing the same files twice gives the same bytes.
zip! = |stage, entries, archive| {
	if Path.exists!(archive) ?? Bool.False {
		return Err("${Path.display(archive)} exists already; start from an empty output directory")
	}
	staged = entries.map(|entry| Path.display(Path.join(stage, entry)))
	_ = capture!(["chmod", "0644"].concat(staged), Path.utf8("."), "cannot fix archive modes")?
	_ = capture!(["env", "TZ=UTC", "touch", "-t", "198001010000"].concat(staged), Path.utf8("."), "cannot fix archive times")?
	# -X leaves out owner and timestamp extras, -D directory entries; -@ reads
	# the entries to add from standard input, which Cmd supplies as bytes.
	ran = Cmd.new("env").args(["TZ=UTC", "zip", "-q", "-X", "-D", Path.display(archive), "-@"].map(OsStr.from_str)).cwd(stage).stdin(Bytes(Str.to_utf8(Str.join_with(entries, "\n")))).stdout(Capture).stderr(Capture).timeout(Duration.millis(600_000)).output_limit(MaxBytes(10_000_000)).run!().map_err(|_| "zip did not complete")?
	if ran.status != Exited(0) {
		Stderr.write_bytes!(ran.stderr_bytes).map_err(|_| "cannot write to stderr")?
		return Err("zip failed for ${Path.display(archive)}")
	}
	Ok({})
}

## What reads a ZIP here. Windows has no unzip, and the tar of Git Bash
## cannot read a ZIP, so there the system's own tar.exe does, by its full path.
zip_reader! = || {
	match System.target!().os() {
		Windows(_) => Ok(SystemTar("${optional!("SystemRoot", "C:\\Windows")?}\\System32\\tar.exe"))
		_ => Ok(Unzip)
	}
}

## The entry names of a ZIP, without unpacking anything.
zip_entries! = |archive| {
	# -Z1 lists entry names, one per line.
	argv = match zip_reader!()? {
		SystemTar(tar) => [tar, "-tf", Path.display(archive)]
		Unzip => ["unzip", "-Z1", Path.display(archive)]
	}
	listing = capture!(argv, Path.utf8("."), "cannot list ${Path.display(archive)}")?
	Ok(Str.split_on(listing, "\n").map(|line| line.drop_suffix("\r")).keep_if(|line| line != ""))
}

## Unpack a ZIP into the existing directory `destination`.
unzip! = |archive, destination| {
	argv = match zip_reader!()? {
		SystemTar(tar) => [tar, "-xf", Path.display(archive), "-C", Path.display(destination)]
		Unzip => ["unzip", "-q", Path.display(archive), "-d", Path.display(destination)]
	}
	_ = capture!(argv, Path.utf8("."), "cannot unpack ${Path.display(archive)}")?
	Ok({})
}

## The one bundle in `directory`, by file name. A bundle command that writes
## none, or several, is not one this utility can name.
single_bundle! = |directory, what| {
	match direct_names!(directory)?.keep_if(|name| name.ends_with(".tar.zst")) {
		[one] => Ok(one)
		[] => Err("${what} holds no .tar.zst bundle")
		several => Err("${what} holds ${several.len().to_str()} bundles, ${Str.inspect(several)}; it must hold exactly one")
	}
}

## The member names of a bundle, in byte order.
bundle_members! = |bundle| Ok(GitHub.sort(Str.split_on(capture!(["tar", "-tf", Path.display(bundle)], Path.utf8("."), "cannot list ${Path.display(bundle)}")?, "\n").map(|line| line.drop_suffix("\r")).keep_if(|line| line != "")))

## Build a package from the current tracked files into a fresh directory and
## require exactly that inventory. Both release construction and the unchanged
## package proof use this path; neither reads a previous dist or package cache.
package_bundle! = |settings, bundle| {
	directory = parent(bundle.root)
	tracked_files = tracked!(directory)?
	if !tracked_files.contains(bundle.root) {
		return Err("${bundle.root} is not tracked by Git")
	}
	files = tracked_files.keep_if(|path| parent(path) == directory).map(|path| path.drop_prefix("${directory}/"))
	fresh = Path.absolute!(temp!(settings, "bundle")?).map_err(|_| "cannot resolve a temporary directory")?
	_ = capture!([settings.compiler, "bundle", "main.roc"].concat(files.keep_if(|name| name != "main.roc")).concat(["--output-dir", Path.display(fresh)]), Path.utf8(directory), "roc bundle failed for ${bundle.root}")?
	created = single_bundle!(fresh, "the output directory of roc bundle")?
	members = bundle_members!(Path.join(fresh, created))?
	if members != files {
		return Err("the bundle of ${bundle.root} holds ${Str.inspect(members)}, not the tracked files ${Str.inspect(files)}")
	}
	Ok({ from: fresh, created, count: files.len() })
}

## A matching content-addressed name is only a hint. Download the exact selected
## old release asset and compare its raw bytes, bounded by the fresh candidate.
## No downloaded stdout is decoded, logged, extracted or executed.
unchanged_package! = |settings, bundle, single, tag, file| {
	made = package_bundle!(settings, bundle)?
	if ReleasePackage.bundle_file(settings.pkg, bundle, made.created, single) != file {
		return Ok(Bool.False)
	}
	candidate = Path.read_bytes!(Path.join(made.from, made.created)).map_err(|_| "cannot read the fresh bundle ${made.created}")?
	download = Cmd.new("gh").args(["release", "download", tag, "--repo", settings.pkg.repository, "--pattern", file, "--output", "-", "--allow-escape-sequences"].map(OsStr.from_str)).stdout(Capture).stderr(Capture).timeout(Duration.millis(120_000)).output_limit(MaxBytes(candidate.len() + 1)).manage_tree(Bool.True).run!().map_err(|_| "cannot download ${settings.pkg.repository} release ${tag} bundle ${file} for byte comparison")?
	if download.status != Exited(0) {
		return Err("cannot download ${settings.pkg.repository} release ${tag} bundle ${file} for byte comparison")
	}
	if download.stdout_bytes != candidate {
		return Err("release ${tag} bundle ${file} has the fresh candidate's name but different bytes")
	}
	Ok(Bool.True)
}

## The applications under examples/, by path: each `.roc` file directly inside
## it that has an `app` header, and the `main.roc` of each directory inside it.
## A `.roc` file without an `app` header is a module the examples share.
example_apps! = || {
	entries = Path.list!(examples_root).map_err(|_| "cannot list ${Path.display(examples_root)}")?
	var $apps = []
	for entry in entries {
		name = file_name(entry)?
		match Path.type!(entry).map_err(|_| "cannot inspect ${Path.display(entry)}")? {
			IsFile if name.ends_with(".roc") and AppHeader.is_app(read!(entry)?) => {
				$apps = $apps.append("examples/${name}")
			}
			IsDir if Path.is_file!(Path.join(entry, "main.roc")) ?? Bool.False => {
				$apps = $apps.append("examples/${name}/main.roc")
			}
			IsFile | IsDir => {}
			_ => return Err("${Path.display(entry)} is not a regular file or directory")
		}
	}
	Ok(GitHub.sort($apps))
}

## The working tree's suite, which must describe exactly the applications present.
working_suite! = || {
	suite = Compatibility.working_tree_suite(read!(spec_path)?)?
	present = example_apps!()?
	listed = suite.apps.map(|example| example.path)
	match (present.keep_if(|path| !listed.contains(path)), listed.keep_if(|path| !present.contains(path))) {
		([], []) => Ok(suite)
		(missing, extra) => Err("${Path.display(spec_path)} does not describe the applications present: unlisted ${Str.inspect(missing)}, absent ${Str.inspect(extra)}")
	}
}

## A suite for a repository that has none yet: every application with one
## case that runs it without arguments, for `--update` to record.
initial_suite! = || {
	apps = example_apps!()?
	if apps.is_empty() {
		return Err("${Path.display(examples_root)} holds no application")
	}
	suite : Compatibility.Suite
	suite = {
		schema_version: 1,
		release: Compatibility.working_tree,
		dependencies: [],
		apps: apps.map(|path| { path, target: Err(Missing), run: Err(Missing), build_args: Err(Missing), cases: [{ name: "default", args: [], stdin: "", stdout: "", stderr: "", stderr_match: Err(Missing), exit_code: 0, skip: Err(Missing) }] }),
	}
	Ok(suite)
}

## The header fields of the application at `path` that name a package or
## the platform of this repository by relative path, each with the bundle it
## resolves to. A platform this repository releases is the one at
## platform/main.roc, and only a `platform` field may name it.
local_dependencies! = |path| {
	source = read!(Path.utf8(path))?
	fields = AppHeader.fields(source).map_err(|_| "${path} has a header this utility cannot read")?
	if fields.any(|field| field.name == "roc") {
		return Err("${path} must not pin a compiler; the release notes record the compiler")
	}
	var $found = []
	for field in fields {
		match ReleasePackage.resolve_local(path, field.source) {
			Ok(resolved) if field.is_platform and resolved != ReleasePackage.platform_root => return Err("${path} names the platform ${field.source}, which resolves to ${resolved}; a platform this repository releases lives at ${ReleasePackage.platform_root}")
			Ok(resolved) if !field.is_platform and resolved == ReleasePackage.platform_root => return Err("${path} depends on ${field.source} as a package; name the repository's platform with `${field.name}: platform \"${field.source}\"`")
			Ok(resolved) =>
				match ReleasePackage.bundle_for_root(resolved) {
					Ok(bundle) => {
						$found = $found.append({ name: field.name, declared: field.source, bundle })
					}
					Err(_) => return Err("${path} depends on ${field.source}, which is not a package root such as package/main.roc")
				}
			Err(NotLocal) => {}
		}
	}
	if $found.is_empty() {
		return Err("${path} must depend on the repository's package or platform by relative path, such as ../package/main.roc or ../../platform/main.roc")
	}
	Ok({ source, dependencies: $found })
}

## The bundles the examples depend on, the repository's own platform or
## package first and every other one in root order. What no example exercises
## is not released.
bundles! = |suite| {
	var $bundles = []
	for example in suite.apps {
		found = local_dependencies!(example.path)?
		for dependency in found.dependencies {
			if !$bundles.contains(dependency.bundle) {
				$bundles = $bundles.append(dependency.bundle)
			}
		}
	}
	match ReleasePackage.release_bundles($bundles) {
		Ok(ordered) => Ok(ordered)
		Err(NoPrimary(root)) => Err("no example depends on ${root}, so it would be released untested")
	}
}

## The compiler's release, as `roc version` prints it.
compiler_version! = |compiler| Ok(capture!([compiler, "version"], Path.utf8("."), "cannot run the package compiler")?.trim().drop_prefix("Roc compiler version "))

## Fail unless the suite ran completely and every case passed. Skips are
## declared in the suite and never pass silently, exactly as in the daily check.
verdict! : Examples.Outcome, Str => Try({}, Str)
verdict! = |ran, what| {
	for failure in ran.failures {
		say!("FAIL ${Compatibility.console(failure)}")?
	}
	say!("\n${what}: ${ran.tested.to_str()} tested, ${ran.failed.to_str()} failed, ${ran.skipped.to_str()} skipped")?
	match ran.interrupted {
		Timeout(number) => Err("command ${number.to_str()} timed out; inspect its logs")
		OutputLimit(number) => Err("command ${number.to_str()} exceeded the output limit; inspect its logs")
		None =>
			match Compatibility.classify(ran.tested, ran.failed, ran.skipped) {
				"compatible" => Ok({})
				"incompatible" => Err("${ran.failed.to_str()} steps failed")
				_ => Err("no case ran, or a case was skipped; a skip is declared so it is never a silent pass")
			}
	}
}

BuildScope : [CompleteRelease, BundlesAndExamples]

PlatformInput : [NoPlatform, SinglePlatform(Str), PrebuiltProfiles(Str, BuildScope)]

PreparedProfile : { profile : PlatformProfiles.Profile, file : Str, count : U64, digest : Str }

BuiltBundle : { bundle : ReleasePackage.Bundle, file : Str, url : Str, placeholder : Str }

build! : Str, PlatformInput => Try({}, Str)
build! = |version, platform_input| {
	settings = settings!()?
	if !ReleasePackage.publishable_version(version) {
		return Err("${version} is not a version that can be released")
	}
	match platform_input {
		PrebuiltProfiles(manifest, scope) => {
			plan = PlatformProfiles.parse(read!(Path.utf8(manifest))?)?
			destination = Path.absolute!(settings.output).map_err(|_| "cannot resolve ${Path.display(settings.output)}")?
			if Path.display(destination).contains("\n") or Path.display(destination).contains("\r") {
				return Err("profile release output must be a single-line path")
			}
			require_empty_output!(destination)?
			container = profile_output_parent(destination)?
			mkdir!(container)?
			stage = Env.create_temp_dir_in!(container, ".release-platforms-").map_err(|_| "cannot create a temporary release directory beside ${Path.display(destination)}")?
			result = build_profiles!({ settings, version, plan, stage, destination, scope })
			match result {
				Ok({}) => Ok({})
				Err(reason) =>
					match Path.delete_all!(stage) {
						Ok({}) | Err(PathErr(NotFound, _)) => Err(reason)
						Err(_) => Err("${reason}; cannot remove ${Path.display(stage)}")
					}
			}
		}
		_ => {
			mkdir!(settings.output)?
			existing = direct_names!(settings.output)?
			if existing.any(|name| name.ends_with(".tar.zst") or name.ends_with(".zip") or name == "release-notes.md") {
				return Err("${Path.display(settings.output)} already holds release files; start from an empty directory")
			}
			assembly_input = match platform_input {
				SinglePlatform(path) => LegacyPlatform(path)
				_ => PackageOnly
			}
			assembly = assemble!({ settings, version, prebuilt: assembly_input, directory: settings.output, scope: CompleteRelease })?
			write_build_outputs!(settings, version, assembly, CompleteRelease, Bool.False)
		}
	}
}

require_empty_output! : Path => Try({}, Str)
require_empty_output! = |path|
	match Path.type!(path) {
		Err(PathErr(NotFound, _)) => Ok({})
		Ok(IsDir) => {
			names = direct_names!(path)?
			if names.is_empty() {
				Ok({})
			} else {
				Err("${Path.display(path)} must be empty for a profile build")
			}
		}
		_ => Err("${Path.display(path)} must be a directory for a profile build")
	}

build_profiles! : { settings : Settings, version : Str, plan : PlatformProfiles.Plan, stage : Path, destination : Path, scope : BuildScope } => Try({}, Str)
build_profiles! = |{ settings, version, plan, stage, destination, scope }| {
	profiles = prepare_profiles!(plan, stage)?
	assembly = assemble!({ settings, version, prebuilt: Profiles(profiles), directory: stage, scope })?
	confirm_profile_outputs!({ settings, version, stage, profiles, assembly, scope })?
	require_empty_output!(destination)?
	Path.rename!(stage, destination).map_err(|_| "cannot install the staged release at ${Path.display(destination)}")?
	say!("RELEASE ${Path.display(destination)}")?
	write_build_outputs!(settings, version, assembly, scope, Bool.True)
}

prepare_profiles! : PlatformProfiles.Plan, Path => Try(List(PreparedProfile), Str)
prepare_profiles! = |plan, stage| {
	tracked = tracked!("platform")?
	expected = PlatformProfiles.expected_members(plan, tracked)
	var $profiles = []
	var $files = Set.empty()
	for profile in PlatformProfiles.profiles(plan) {
		if !tracked.contains(profile.source) {
			return Err("${profile.source} is not tracked by Git")
		}
		source = Path.utf8(profile.archive)
		file = file_name(source)?
		if !PlatformProfiles.has_asset_name(profile.prefix, file) {
			return Err("${file} must be a .tar.zst asset beginning with ${profile.prefix}-")
		}
		if $files.contains(file) {
			return Err("platform profiles would publish ${file} twice")
		}
		match Path.type!(source) {
			Ok(IsFile) => {}
			_ => return Err("${profile.archive} is not a regular platform archive")
		}
		# Inspect the private copy that will be shipped. Never extract the
		# candidate filesystem; only read the selected root to stdout.
		digest = profile_digest!(source)?
		snapshot = Path.join(stage, file)
		Path.copy!(source, snapshot).map_err(|_| "cannot copy platform profile ${file}")?
		if profile_digest!(snapshot)? != digest {
			return Err("platform profile ${file} changed while staging it")
		}
		members = bundle_members!(snapshot)?
		root = PlatformProfiles.root_member({ expected, members }).map_err(|problem| "platform profile ${profile.prefix}: ${problem}")?
		content = capture!(["tar", "-xOf", Path.display(snapshot), root], Path.utf8("."), "cannot read the root of ${file}")?
		if content != read!(Path.utf8(profile.source))? {
			return Err("platform profile ${profile.prefix}: archive main.roc differs from ${profile.source}")
		}
		$files = $files.insert(file)
		$profiles = $profiles.append({ profile, file, count: members.len(), digest })
	}
	Ok($profiles)
}

profile_digest! : Path => Try(Str, Str)
profile_digest! = |path| {
	result = capture!(["sha256sum", "--", Path.display(path)], Path.utf8("."), "cannot hash ${Path.display(path)}")?
	digest = result.split_on(" ").first() ?? ""
	if digest.count_utf8_bytes() == 64 and digest.to_utf8().all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f')) {
		Ok(digest)
	} else {
		Err("sha256sum printed no digest for ${Path.display(path)}")
	}
}

confirm_profile_outputs! : { settings : Settings, version : Str, stage : Path, profiles : List(PreparedProfile), assembly : Assembly, scope : BuildScope } => Try({}, Str)
confirm_profile_outputs! = |{ settings, version, stage, profiles, assembly, scope }| {
	expected = assembly.bundled.map(|entry| entry.file)
		.append(ReleasePackage.examples_archive(settings.pkg, version))
		.concat(document_assets(settings.pkg, version, scope).map(|(_, file)| file))
	actual = direct_names!(stage)?
	if GitHub.sort(actual) != GitHub.sort(expected) {
		return Err("staged release files differ: expected ${Str.inspect(expected)}, found ${Str.inspect(actual)}")
	}
	for file in actual {
		path = Path.join(stage, file)
		match Path.type!(path) {
			Ok(IsFile) => {}
			_ => return Err("staged release asset ${file} is not a regular file")
		}
	}
	for profile in profiles {
		if profile_digest!(Path.join(stage, profile.file))? != profile.digest {
			return Err("staged platform profile ${profile.file} changed after validation")
		}
	}
	Ok({})
}

Assembly : { bundled : List(BuiltBundle), example_bundles : List(BuiltBundle) }

AssemblyInput : [PackageOnly, LegacyPlatform(Str), Profiles(List(PreparedProfile))]

assemble! : { settings : Settings, version : Str, prebuilt : AssemblyInput, directory : Path, scope : BuildScope } => Try(Assembly, Str)
assemble! = |{ settings, version, prebuilt: assembly_input, directory: output, scope }| {
	pkg = settings.pkg
	dry_run = version == ReleasePackage.dry_run_version
	compiler = settings.compiler
	absolute_output = Path.absolute!(output).map_err(|_| "cannot resolve ${Path.display(output)}")?
	suite = working_suite!()?
	bundles = bundles!(suite)?
	profiles = match assembly_input {
		Profiles(sealed) => sealed
		_ => []
	}
	single = bundles.len() == 1 and profiles.len() <= 1
	match (bundles.any(|bundle| bundle.kind == Platform), assembly_input) {
		(Bool.True, PackageOnly) => return Err("the examples depend on ${ReleasePackage.platform_root}, whose bundle this repository builds: run its bundle command with --output-dir DIR, then build ${version} --platform-bundle DIR")
		(Bool.False, LegacyPlatform(_)) => return Err("--platform-bundle is given, but no example depends on ${ReleasePackage.platform_root}")
		(Bool.False, Profiles(_)) => return Err("--platform-profiles is given, but no example depends on ${ReleasePackage.platform_root}")
		_ => {}
	}

	say!("\n== ${if (single) "Bundle" else "Bundles"}")?
	example_bundles = bundles.map_try!(
		|bundle| {
			match (bundle.kind, profiles.first()) {
				(Platform, Ok(primary)) => profile_bundle!(pkg, version, output, primary, "{platform-url}")
				_ => {
					made = match (bundle.kind, assembly_input) {
						(Platform, LegacyPlatform(given)) => {
							tracked_files = tracked!(parent(bundle.root))?
							if !tracked_files.contains(bundle.root) {
								return Err("${bundle.root} is not tracked by Git")
							}
							from = Path.utf8(given)
							created = single_bundle!(from, "--platform-bundle ${given}")?
							members = bundle_members!(Path.join(from, created))?
							match ReleasePackage.missing_platform_members(tracked_files, members) {
								[] => {}
								missing => return Err("the platform bundle ${created} does not hold the tracked modules ${Str.inspect(missing)}")
							}
							{ from, created, count: members.len() }
						}
						_ => package_bundle!(settings, bundle)?
					}
					name = ReleasePackage.bundle_file(pkg, bundle, made.created, single)
					destination = Path.join(output, name)
					if !profiles.is_empty() and destination.exists!().map_err(|_| "cannot inspect ${Path.display(destination)}")? {
						return Err("release assets would publish ${name} twice")
					}
					Path.copy!(Path.join(made.from, made.created), destination).map_err(|_| "cannot copy ${made.created} to ${Path.display(destination)}")?
					describe_bundle!(pkg, { bundle, version, output, file: name, count: made.count, placeholder: ReleasePackage.placeholder(bundle) })
				}
			}
		},
	)?
	extra_profiles = profiles.drop_first(1).map_try!(|profile| profile_bundle!(pkg, version, output, profile, "{${profile.profile.prefix}-url}"))?
	built = example_bundles.concat(extra_profiles)
	placeholders = built.map(|entry| entry.placeholder)
	if !profiles.is_empty() and Set.from_list(placeholders).len() != placeholders.len() {
		return Err("release bundles use the same notes placeholder")
	}
	url_of = |bundle| (example_bundles.keep_if(|b| b.bundle.root == bundle.root).first().map_ok(|b| b.url)) ?? ""
	urls = example_bundles.map(|b| b.url)
	primary_root = (bundles.first().map_ok(|bundle| bundle.root)) ?? ReleasePackage.package_root

	# The examples archive: every tracked file under examples/, with each
	# application's dependencies on this repository's packages replaced by
	# their release URLs, and a dependency on its platform by the platform's.
	# Sibling modules and data files are copied as they are.
	say!("\n== Examples archive")?
	root = ReleasePackage.examples_root(pkg, version)
	examples_archive = Path.join(absolute_output, ReleasePackage.examples_archive(pkg, version))
	staging = temp!(settings, "examples")?
	stage = Path.join(staging, root)
	apps = suite.apps.map(|example| example.path)
	tracked_examples = tracked!("examples")?
	for application in apps {
		if !tracked_examples.contains(application) {
			return Err("${application} is not tracked by Git, so it cannot be released")
		}
	}
	var $entries = ["${root}/README.md", "${root}/spec.json"]
	for path in tracked_examples {
		destination = Path.join(stage, path)
		mkdir!(Path.join(stage, parent(path)))?
		if apps.contains(path) {
			found = local_dependencies!(path)?
			archived = found.dependencies.fold(
				Ok(found.source),
				|state, dependency|
					match state {
						Ok(text) => AppHeader.with_dependency(text, dependency.name, dependency.declared, url_of(dependency.bundle)).map_err(|_| "${path} must be formatted by roc fmt so that its dependency ${dependency.name} can be replaced")
						Err(reason) => Err(reason)
					},
			)?
			if !Compatibility.app_source(archived, urls) {
				return Err("${path} does not depend on a release bundle after replacement")
			}
			write!(destination, archived)?
		} else {
			Path.copy!(Path.utf8(path), destination).map_err(|_| "cannot copy ${path}")?
		}
		$entries = $entries.append("${root}/${path}")
	}
	write!(Path.join(stage, "README.md"), ReleasePackage.examples_readme(pkg, version, urls))?
	write!(Path.join(stage, "spec.json"), Compatibility.published(suite, version, urls))?
	zip!(staging, $entries, examples_archive)?
	say!("ARCHIVE ${Path.display(examples_archive)} with ${apps.len().to_str()} applications in ${tracked_examples.len().to_str()} files")?

	if scope == BundlesAndExamples {
		return Ok({ bundled: built, example_bundles })
	}

	# The API documentation archive, under a directory named after the version.
	say!("\n== API documentation archive")?
	docs_archive = Path.join(absolute_output, ReleasePackage.docs_archive(pkg, version))
	docs_staging = temp!(settings, "docs")?
	generated = Path.join(docs_staging, version)
	run!([compiler, "docs", primary_root, "--output=${Path.display(generated)}"], Path.utf8("."), "roc docs failed")?
	if !(Path.is_file!(Path.join(generated, "index.html")) ?? Bool.False) {
		return Err("roc docs wrote no index.html")
	}
	files = all_files!(generated)?
	zip!(docs_staging, files.map(|file| "${version}/${file}"), docs_archive)?
	say!("ARCHIVE ${Path.display(docs_archive)}")?

	# The notes: authored for this version, or the newest ones on a dry run.
	say!("\n== Release notes")?
	noted = if (dry_run) newest_notes!()? else version
	notes_path = Path.utf8(ReleasePackage.notes_file(noted))
	if !(Path.is_file!(notes_path) ?? Bool.False) {
		return Err("${Path.display(notes_path)} does not exist: write the notes for ${version} and merge them before releasing it")
	}
	notes_urls = built.map(|b| { placeholder: b.placeholder, url: b.url })
	expected_title = ReleasePackage.notes_title(pkg, noted)
	body = ReleasePackage.render_notes(read!(notes_path)?, { title: expected_title, urls: notes_urls })
		.map_err(|err| ReleaseNotes.describe_error(Path.display(notes_path), expected_title, err))?
	notes = Path.join(output, "release-notes.md")
	write!(notes, "${body}\n${ReleasePackage.built_with({ compiler: compiler_version!(compiler)?, automation: settings.automation })}")?
	say!("NOTES ${Path.display(notes)} from ${Path.display(notes_path)}")?
	Ok({ bundled: built, example_bundles })
}

profile_bundle! : ReleasePackage.Package, Str, Path, PreparedProfile, Str => Try(BuiltBundle, Str)
profile_bundle! = |pkg, version, output, prepared, placeholder| {
	bundle : ReleasePackage.Bundle
	bundle = { root: prepared.profile.source, kind: Platform, infix: prepared.profile.prefix }
	describe_bundle!(pkg, { bundle, version, output, file: prepared.file, count: prepared.count, placeholder })
}

describe_bundle! : ReleasePackage.Package, { bundle : ReleasePackage.Bundle, version : Str, output : Path, file : Str, count : U64, placeholder : Str } => Try(BuiltBundle, Str)
describe_bundle! = |pkg, { bundle, version, output, file, count, placeholder }| {
	url = ReleasePackage.bundle_url(pkg, version, file).map_err(|_| "cannot form the bundle URL for ${file}")?
	say!("BUNDLE ${Path.display(Path.join(output, file))} from ${bundle.root} with ${count.to_str()} files\nURL    ${url}")?
	Ok({ bundle, file, url, placeholder })
}

document_assets : ReleasePackage.Package, Str, BuildScope -> List((Str, Str))
document_assets = |pkg, version, scope|
	match scope {
		CompleteRelease => [("docs", ReleasePackage.docs_archive(pkg, version)), ("notes", "release-notes.md")]
		BundlesAndExamples => []
	}

write_build_outputs! : Settings, Str, Assembly, BuildScope, Bool => Try({}, Str)
write_build_outputs! = |settings, version, assembly, scope, include_examples| {
	pkg = settings.pkg
	output = settings.output
	path_of = |file| Path.display(Path.join(output, file))
	primary = assembly.bundled.first().map_ok(|b| { file: path_of(b.file), url: b.url }) ?? { file: "", url: "" }
	pairs = [
		("bundle", primary.file),
		("url", primary.url),
		("bundles", Str.join_with(assembly.bundled.map(|b| path_of(b.file)), "\n")),
		("urls", Str.join_with(assembly.bundled.map(|b| b.url), "\n")),
		("examples", path_of(ReleasePackage.examples_archive(pkg, version))),
	].concat(document_assets(pkg, version, scope).map(|(key, file)| (key, path_of(file))))
	dependencies = if include_examples {
		[
			("example-bundles", Str.join_with(assembly.example_bundles.map(|b| path_of(b.file)), "\n")),
			("example-urls", Str.join_with(assembly.example_bundles.map(|b| b.url), "\n")),
		]
	} else {
		[]
	}
	output!(pairs.concat(dependencies))
}

# The newest version that has authored notes, for a dry run to render.
newest_notes! = || {
	names = direct_names!(Path.utf8("docs/releases"))?
	versions = names.keep_if(|name| name.ends_with(".adoc")).map(|name| name.drop_suffix(".adoc")).keep_if(ReleasePackage.valid_version)
	match ReleasePackage.newest_first(versions) {
		[newest, ..] => Ok(newest)
		[] => Err("docs/releases holds no release notes")
	}
}

validate_version_check! : Str => Try(Bool, Str)
validate_version_check! = |version| {
	if !ReleasePackage.publishable_version(version) {
		return Err("${version} is not a version that can be released")
	}
	dry_run = version == ReleasePackage.dry_run_version
	if !dry_run and !(Path.is_file!(Path.utf8(ReleasePackage.notes_file(version))) ?? Bool.False) {
		return Err("${ReleasePackage.notes_file(version)} does not exist: write the notes for ${version} and merge them before releasing it")
	}
	Ok(dry_run)
}

## Choose the published platform profile independently of the package name.
## A supplied URL has no trusted version, so only the compiler can prove
## sufficiency against it.
check_platform_version! : Str, Str, Str => Try({}, Str)
check_platform_version! = |version, prefix, supplied_url| {
	settings = settings!()?
	dry_run = validate_version_check!(version)?
	if !dry_run {
		# Validate the requested semver even when the baseline is an explicit URL.
		_ = ReleasePackage.breaking_suffices(version, "0.0.0")?
	}
	if !ReleasePackage.valid_name(prefix) {
		return Err("invalid platform profile asset prefix ${prefix}")
	}
	if !(Path.is_file!(Path.utf8(ReleasePackage.platform_root)) ?? Bool.False) {
		return Err("${ReleasePackage.platform_root} does not exist")
	}
	if supplied_url.trim() != "" {
		url = PlatformProfiles.require_url(supplied_url)?
		say!("PREVIOUS ${url}")?
		return compare_platform_version!(settings, version, url, "the explicit previous bundle")
	}
	releases = platform_releases!(settings.pkg.repository)?
	match PlatformProfiles.latest_release(releases) {
		Err(NoRelease) => say!("NOTE ${settings.pkg.repository} has no published platform release yet, so ${version} is its first; roc bump has nothing to compare with")
		Ok(release) => {
			url = PlatformProfiles.previous_url(prefix, release)?
			say!("PREVIOUS ${url}")?
			if !dry_run and ReleasePackage.breaking_suffices(version, ReleasePackage.base_version(release.tag_name))? {
				say!("VERSION ${version} crosses a breaking-version boundary from ${release.tag_name}; every API change is permitted, so no API comparison is required for ${ReleasePackage.platform_root}")
			} else {
				compare_platform_version!(settings, version, url, release.tag_name)
			}
		}
	}
}

platform_releases! : Str => Try(List(PlatformProfiles.PublishedRelease), Str)
platform_releases! = |repository| {
	var $releases = []
	pages : List(U64)
	pages = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
	for page in pages {
		endpoint = "repos/${repository}/releases?per_page=100&page=${U64.to_str(page)}"
		filter = "[.[] | {tag_name, draft, published_at: (.published_at // \"\"), assets: [.assets[] | {name, url: .browser_download_url}]}]"
		raw = capture!(["gh", "api", endpoint, "--jq", filter], Path.utf8("."), "cannot read releases of ${repository}")?
		found : List(PlatformProfiles.PublishedRelease)
		found = Json.parse(raw).map_err(|_| "unreadable release listing")?
		$releases = $releases.concat(found)
		if found.len() < 100 {
			return Ok($releases)
		}
	}
	Err("release listing exceeds 2000 entries; platform selection is incomplete")
}

compare_platform_version! : Settings, Str, Str, Str => Try({}, Str)
compare_platform_version! = |settings, version, url, baseline| {
	root = ReleasePackage.platform_root
	compare = [settings.compiler, "bump", "--old", url]
	if version == ReleasePackage.dry_run_version {
		match run!(compare.append(root), Path.utf8("."), "roc bump") {
			Ok({}) => Ok({})
			Err(_) => say!("NOTE roc bump could not compare ${root} with ${baseline}; a release would stop here")
		}
	} else {
		run!(compare.concat(["--expect", ReleasePackage.base_version(version), root]), Path.utf8("."), "the version understates the change to ${root} since ${baseline}, or roc bump could not compare")
	}
}

## A breaking-version boundary proves sufficiency before API extraction. Other
## requests require `roc bump` or exact fresh-package byte equality against each
## latest-release bundle, so a breaking change cannot go out as a patch. A dry
## run reports the required bump; an unavailable comparison does not fail it.
check_version! = |version| {
	settings = settings!()?
	pkg = settings.pkg
	dry_run = validate_version_check!(version)?
	# Without a tag, gh selects the latest published release that is not a
	# draft or a prerelease. A repository without one is making its first release.
	listing = Cmd.new("gh").args(["release", "view", "--repo", pkg.repository, "--json", "tagName,assets", "--jq", "{tag: .tagName, assets: [.assets[].name]}"].map(OsStr.from_str)).stdout(Capture).stderr(Capture).timeout(Duration.millis(60_000)).output_limit(MaxBytes(2_000_000)).run!().map_err(|_| "gh did not complete")?
	if listing.status != Exited(0) {
		if Str.from_utf8_lossy(listing.stderr_bytes).contains("release not found") {
			return say!("NOTE ${pkg.repository} has no published release yet, so ${version} is its first; roc bump has nothing to compare with")
		}
		Stderr.write_bytes!(listing.stderr_bytes).map_err(|_| "cannot write to stderr")?
		return Err("cannot read the latest release of ${pkg.repository}")
	}
	latest : Try({ tag : Str, assets : List(Str) }, _)
	latest = Json.parse(Str.from_utf8_lossy(listing.stdout_bytes))
	found = latest.map_err(|_| "unreadable release listing")?
	breaking_suffices = if (dry_run) Bool.False else ReleasePackage.breaking_suffices(version, found.tag)?
	bundles = bundles!(working_suite!()?)?
	for bundle in bundles {
		match ReleasePackage.published_bundle_file(pkg, bundle, found.assets) {
			None => say!("NOTE release ${found.tag} has no bundle of ${bundle.root}, so ${version} is its first")?
			Several => return Err("release ${found.tag} has several bundles that could be ${bundle.root}")
			One(file) => {
				previous = ReleasePackage.bundle_url(pkg, found.tag, file).map_err(|_| "release ${found.tag} is not a version roc bump can compare with")?
				compare = [settings.compiler, "bump", "--old", previous]
				if dry_run {
					match run!(compare.append(bundle.root), Path.utf8("."), "roc bump") {
						Ok({}) => {}
						Err(_) => say!("NOTE roc bump could not compare ${bundle.root} with ${found.tag}; a release would stop here")?
					}
				} else if breaking_suffices {
					say!("VERSION ${version} crosses a breaking-version boundary from ${found.tag}; every API change is permitted, so no API comparison is required for ${bundle.root}")?
				} else if bundle.kind == Package and ReleasePackage.unchanged_suffices(version, found.tag)? and unchanged_package!(settings, bundle, bundles.len() == 1, found.tag, file)? {
					say!("VERSION ${version}: fresh ${bundle.root} bundle is byte-identical to ${previous}; no API difference")?
				} else {
					run!(compare.concat(["--expect", ReleasePackage.base_version(version), bundle.root]), Path.utf8("."), "the version understates the change to ${bundle.root} since ${found.tag}, or roc bump could not compare")?
				}
			}
		}
	}
	Ok({})
}

## The working tree's examples, against the packages by path, compared with
## or recorded into tests/spec.json. Recording with no specification yet
## starts from one default case per application.
test_examples! = |mode| {
	settings = settings!()?
	suite = match (mode, Path.is_file!(spec_path) ?? Bool.False) {
		(Update, Bool.False) => {
			say!("NOTE ${Path.display(spec_path)} does not exist; recording one default case per application")?
			initial_suite!()?
		}
		_ => working_suite!()?
	}
	# The maintainer's own package cache is fine here: the dependencies are paths.
	cache = Path.utf8(optional!("XDG_CACHE_HOME", "${optional!("HOME", "/tmp")?}/.cache")?)
	# The examples and the packages they depend on run in a scratch copy with
	# the repository's layout, so the relative dependencies resolve as written
	# and an example that writes files beside itself leaves the tree as it was.
	stage = temp!(settings, "working-tree")?
	found = suite.apps.map_try!(|example| Ok(local_dependencies!(example.path)?.dependencies))?
	declared = Compatibility.unique(found.join_map(|list| list.map(|dependency| dependency.declared)))
	package_directories = Compatibility.unique(found.join_map(|list| list.map(|dependency| parent(dependency.bundle.root))))
	for directory in package_directories.append(Path.display(examples_root)) {
		for file in all_files!(Path.utf8(directory))? {
			mkdir!(Path.join(stage, parent("${directory}/${file}")))?
			Path.copy!(Path.utf8("${directory}/${file}"), Path.join(stage, "${directory}/${file}")).map_err(|_| "cannot copy ${directory}/${file}")?
		}
	}
	ran = Examples.execute!({ compiler: settings.compiler, root: stage, suite, dependencies: declared, setup: { directory: settings.directory, cache, environment: [], environment_text: "[]" }, case_timeout_ms: settings.case_timeout_ms, source: Direct, retry_dependency_fetch: Bool.False, mode, first_number: 1 })?
	match mode {
		Update => {
			rendered = Compatibility.render(ran.updated)
			if (Path.read_utf8!(spec_path) ?? "") == rendered {
				say!("UNCHANGED ${Path.display(spec_path)}")?
			} else {
				mkdir!(Path.utf8(parent(Path.display(spec_path))))?
				write!(spec_path, rendered)?
				say!("UPDATED ${Path.display(spec_path)}")?
			}
		}
		Compare => {}
	}
	verdict!(ran, "Examples against the working tree")
}

## The archive in dist/, exactly as it would be published, against the bundles
## in dist/, served from a loopback address in place of their release URLs.
test_archive! = || {
	settings = settings!()?
	pkg = settings.pkg
	names = direct_names!(settings.output)?
	bundle_files = names.keep_if(|name| name.ends_with(".tar.zst"))
	if bundle_files.is_empty() {
		return Err("no bundle in ${Path.display(settings.output)}")
	}
	archive_name = match names.keep_if(|name| name.starts_with("${pkg.name}-examples-") and name.ends_with(".zip")) {
		[one] => one
		[] => return Err("no examples archive in ${Path.display(settings.output)}")
		_ => return Err("several examples archives in ${Path.display(settings.output)}; start from an empty directory")
	}
	archive = Path.join(settings.output, archive_name)
	root = archive_name.drop_suffix(".zip")
	version = root.drop_prefix("${pkg.name}-examples-")
	if !ReleasePackage.publishable_version(version) or ReleasePackage.examples_archive(pkg, version) != archive_name {
		return Err("${archive_name} is not an examples archive of ${pkg.name}")
	}
	entries = zip_entries!(archive)?
	match entries.keep_if(|entry| !ReleasePackage.valid_examples_entry(root, entry)) {
		[] => {}
		[entry, ..] => return Err("unexpected entry in the examples archive: ${entry}")
	}
	for required in ["${root}/spec.json", "${root}/README.md"] {
		if !entries.contains(required) {
			return Err("${archive_name} holds no ${required.drop_prefix("${root}/")}")
		}
	}
	served = bundle_files.map_try(
		|file| {
			url = ReleasePackage.bundle_url(pkg, version, file).map_err(|_| "${file} is not a release bundle")?
			Ok({ url, bundle: Path.join(settings.output, file) })
		},
	)?
	temporary = temp!(settings, "archive")?
	unpacked = Path.join(temporary, "unpacked")
	mkdir!(unpacked)?
	unzip!(archive, unpacked)?
	suite_root = Path.join(unpacked, root)
	suite = Compatibility.published_suite(read!(Path.join(suite_root, "spec.json"))?, pkg.repository, version)?
	urls = served.map(|s| s.url)
	if GitHub.sort(suite.dependencies) != GitHub.sort(urls) {
		return Err("the archived examples depend on ${Str.inspect(suite.dependencies)}, not on the bundles in ${Path.display(settings.output)}: ${Str.inspect(urls)}")
	}
	for example in suite.apps {
		if !entries.contains("${root}/${example.path}") {
			return Err("${archive_name} holds no ${example.path}, which its specification names")
		}
	}
	# An empty package cache makes Roc fetch the bundles from the loopback
	# server, as it would fetch the published bundles for a first user.
	cache = Path.join(temporary, "cache")
	mkdir!(cache)?
	for s in served {
		say!("SERVE ${Path.display(s.bundle)} in place of ${s.url}")?
	}
	ran = Examples.execute!({ compiler: settings.compiler, root: suite_root, suite, dependencies: urls, setup: { directory: settings.directory, cache, environment: [], environment_text: "[]" }, case_timeout_ms: settings.case_timeout_ms, source: Served(served), retry_dependency_fetch: Bool.False, mode: Compare, first_number: 1 })?
	verdict!(ran, "Archived examples against the bundles")
}

## Render authored AsciiDoc release notes directly to deterministic GitHub
## Markdown without building bundles, invoking the package compiler, or
## contacting GitHub. Shares the exact same `ReleaseNotes` engine as `build`.
render_notes_cli! : { source : Str, output : Str, title : Str, binds : List(Str), xref_base : Try(Str, [NoValue]) } => Try({}, Str)
render_notes_cli! = |raw| {
	parsed = ReleaseNotes.validate_cli_args(raw)?
	source_path = Path.utf8(parsed.source)
	match Path.type!(source_path) {
		Ok(IsFile) => {}
		Err(PathErr(NotFound, _)) => return Err("${parsed.source} does not exist")
		_ => return Err("${parsed.source} is not a regular file")
	}
	output_path = Path.utf8(parsed.output)
	match Path.type!(output_path) {
		Err(PathErr(NotFound, _)) | Ok(IsFile) => {}
		_ => return Err("${parsed.output} exists and is not a regular file")
	}
	source = read!(source_path)?
	rendered = ReleaseNotes.render(source, { title: parsed.title, bindings: parsed.bindings, xref_base: parsed.xref_base })
		.map_err(|err| ReleaseNotes.describe_error(parsed.source, parsed.title, err))?
	output_parent = parent(parsed.output)
	if output_parent != "." and output_parent != "" {
		mkdir!(Path.utf8(output_parent))?
	}
	write!(output_path, rendered)?
	say!("NOTES ${parsed.output} from ${parsed.source}")
}

## Verify compiler rejection contracts with paired or shared positive controls.
## Evaluates the full inventory without stopping on the first failure and
## preserves sources, raw streams, classifications and `report.json` in DIR.
check_compiler_contracts! : { spec : Str, output : Str } => Try({}, Str)
check_compiler_contracts! = |raw| {
	parsed = CompilerContracts.validate_cli_args(raw)?
	compiler = optional!("RP_COMPILER", "roc")?
	case_timeout_ms = match U64.from_str(optional!("RP_CASE_TIMEOUT_MS", "10000")?) {
		Ok(value) if value > 0 and value <= 300_000 => value
		_ => return Err("RP_CASE_TIMEOUT_MS must be 1–300000 milliseconds")
	}
	spec_file = Path.utf8(parsed.spec)
	match Path.type!(spec_file) {
		Ok(IsFile) => {}
		Err(PathErr(NotFound, _)) => return Err("${parsed.spec} does not exist")
		_ => return Err("${parsed.spec} is not a regular file")
	}
	spec = CompilerContracts.parse_spec(read!(spec_file)?)?
	for control in spec.controls {
		require_safe_regular_file!(control.path)?
	}
	for entry in spec.cases {
		require_safe_regular_file!(entry.path)?
	}
	require_safe_output_dir!(parsed.output)?

	output_dir = Path.utf8(parsed.output)
	cache = Path.utf8(optional!("XDG_CACHE_HOME", "${optional!("HOME", "/tmp")?}/.cache")?)
	setup : Examples.Setup
	setup = { directory: output_dir, cache, environment: [], environment_text: "[]" }

	version_ran = Examples.run_command!(setup, [compiler, "version"], Path.utf8("."), [], 30_000)?
	if version_ran.status != "exited" or version_ran.code != 0 {
		return Err("cannot run compiler ${compiler} version (status: ${version_ran.status}, code: ${version_ran.code.to_str()})")
	}
	compiler_version = Str.from_utf8_lossy(version_ran.stdout).trim().drop_prefix("Roc compiler version ")

	mkdir!(output_dir)?

	var $control_reports = []
	for control in spec.controls {
		argv = [compiler, "check", "--no-cache", control.path]
		ran = Examples.run_command!(setup, argv, Path.utf8("."), [], case_timeout_ms)?
		source_bytes = Path.read_bytes!(Path.utf8(control.path)).map_err(|_| "cannot read ${control.path}")?
		entry_rel = "controls/${control.name}"
		entry_dir = Path.join(output_dir, entry_rel)
		mkdir!(entry_dir)?
		Path.write_bytes!(Path.join(entry_dir, "source.roc"), source_bytes).map_err(|_| "cannot preserve source for control ${control.name}")?
		Path.write_bytes!(Path.join(entry_dir, "stdout.log"), ran.stdout).map_err(|_| "cannot preserve stdout for control ${control.name}")?
		Path.write_bytes!(Path.join(entry_dir, "stderr.log"), ran.stderr).map_err(|_| "cannot preserve stderr for control ${control.name}")?
		files = { source: "${entry_rel}/source.roc", stdout: "${entry_rel}/stdout.log", stderr: "${entry_rel}/stderr.log" }
		report = CompilerContracts.evaluate_control({
			control,
			argv,
			compiler,
			compiler_version,
			timeout_ms: case_timeout_ms,
			execution: to_contract_execution(ran),
			files,
		})
		write!(Path.join(entry_dir, "result.json"), CompilerContracts.pretty_json(Json.to_str(report)))?
		$control_reports = $control_reports.append(report)
		status_tag = if (report.passed) "PASS" else "FAIL"
		detail = if (report.reason == "") "" else ": ${Compatibility.console(report.reason)}"
		say!("${status_tag} control ${Compatibility.console(control.name)} (${Compatibility.console(control.path)})${detail}")?
	}

	var $case_reports = []
	for entry in spec.cases {
		control_report = $control_reports.find_first(|c| c.name == entry.control).map_err(|_| "missing evaluated control ${entry.control}")?
		argv = [compiler, "check", "--no-cache", entry.path]
		ran = Examples.run_command!(setup, argv, Path.utf8("."), [], case_timeout_ms)?
		source_bytes = Path.read_bytes!(Path.utf8(entry.path)).map_err(|_| "cannot read ${entry.path}")?
		entry_rel = "cases/${entry.name}"
		entry_dir = Path.join(output_dir, entry_rel)
		mkdir!(entry_dir)?
		Path.write_bytes!(Path.join(entry_dir, "source.roc"), source_bytes).map_err(|_| "cannot preserve source for case ${entry.name}")?
		Path.write_bytes!(Path.join(entry_dir, "stdout.log"), ran.stdout).map_err(|_| "cannot preserve stdout for case ${entry.name}")?
		Path.write_bytes!(Path.join(entry_dir, "stderr.log"), ran.stderr).map_err(|_| "cannot preserve stderr for case ${entry.name}")?
		files = { source: "${entry_rel}/source.roc", stdout: "${entry_rel}/stdout.log", stderr: "${entry_rel}/stderr.log" }
		report = CompilerContracts.evaluate_case({
			case_spec: entry,
			control_report,
			argv,
			compiler,
			compiler_version,
			timeout_ms: case_timeout_ms,
			execution: to_contract_execution(ran),
			files,
		})
		write!(Path.join(entry_dir, "result.json"), CompilerContracts.pretty_json(Json.to_str(report)))?
		$case_reports = $case_reports.append(report)
		status_tag = if (report.passed) "PASS" else "FAIL"
		detail = if (report.reason == "") "" else ": ${Compatibility.console(report.reason)}"
		say!("${status_tag} case ${Compatibility.console(entry.name)} (${Compatibility.console(entry.path)})${detail}")?
	}

	full_report = CompilerContracts.build_report({
		spec: parsed.spec,
		compiler,
		compiler_version,
		timeout_ms: case_timeout_ms,
		controls: $control_reports,
		cases: $case_reports,
	})
	write!(Path.join(output_dir, "report.json"), CompilerContracts.pretty_json(Json.to_str(full_report)))?
	say!("\nCompiler contracts: ${full_report.controls_passed.to_str()}/${full_report.controls_total.to_str()} controls passed, ${full_report.cases_passed.to_str()}/${full_report.cases_total.to_str()} cases passed")?
	if full_report.outcome == "passed" {
		Ok({})
	} else {
		Err("compiler contracts failed (${full_report.controls_failed.to_str()} controls failed, ${full_report.cases_failed.to_str()} cases failed); inspect ${parsed.output}/report.json")
	}
}

to_contract_execution : Examples.Ran -> CompilerContracts.Execution
to_contract_execution = |ran| {
	status: ran.status,
	signal: ran.signal,
	error: ran.error,
	code: ran.code,
	stdout: Str.from_utf8_lossy(ran.stdout),
	stderr: Str.from_utf8_lossy(ran.stderr),
	timed_out: ran.timed_out,
	limited: ran.limited,
}

require_safe_regular_file! : Str => Try({}, Str)
require_safe_regular_file! = |path| {
	for prefix in CompilerContracts.parent_prefixes(path) {
		match Path.type!(Path.utf8(prefix)) {
			Ok(IsDir) => {}
			Err(PathErr(NotFound, _)) => return Err("${path} does not exist")
			_ => return Err("${prefix} is not a real directory")
		}
	}
	match Path.type!(Path.utf8(path)) {
		Ok(IsFile) => Ok({})
		Err(PathErr(NotFound, _)) => Err("${path} does not exist")
		_ => Err("${path} is not a regular file")
	}
}

require_safe_output_dir! : Str => Try({}, Str)
require_safe_output_dir! = |path| {
	for prefix in CompilerContracts.parent_prefixes(path).append(path) {
		match Path.type!(Path.utf8(prefix)) {
			Ok(IsDir) | Err(PathErr(NotFound, _)) => {}
			_ => return Err("--output path component ${prefix} exists and is not a real directory")
		}
	}
	Ok({})
}
