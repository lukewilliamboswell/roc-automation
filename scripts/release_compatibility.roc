#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	header: "https://github.com/Karakatiza666/roc-app-header/releases/download/0.2.0/FzQMiNUEVVqPzCqcXZjQvnYUEFJUshLZK63tCPytRyNU.tar.zst",
	roc: "0.1.0",
}

import cli.Cmd
import cli.Duration
import cli.Env
import cli.System
import cli.OsStr
import cli.Path
import cli.Stdout
import cli.Stderr
import src/Compatibility
import src/Examples

## Native/source utility shared by the action. Each invocation uses an empty,
## private RA_DIRECTORY; metadata and diagnostics remain inert artifacts.
main! = |args| {
	phase = match args.map(OsStr.display) {
		[value] => value
		_ => return Err(Exit(2))
	}
	result = match phase {
		"select" => select!()
		"test" => test!()
		"aggregate" => aggregate!()
		_ => Err("expected select, test or aggregate")
	}
	match result {
		Ok({}) => Ok({})
		Err(reason) => {
			Stderr.line!("compatibility: ${Compatibility.console(reason)}")?
			Err(Exit(1))
		}
	}
}

env! = |name| Env.var_str!(OsStr.from_str(name)).map_err(|_| "missing environment ${name}")

## Path.join constructs UTF-8 paths using '/'. Convert external arguments and
## environment values to native Windows spelling, matching the child cwd and
## compiler's cache-root identity rather than mixing both separator forms.
native! = |path| Compatibility.native_path(
	Path.display(path),
	match System.target!().os() {
		Windows(_) => Bool.True
		_ => Bool.False
	},
)

read! = |path| Path.read_utf8!(path).map_err(|_| "cannot read ${Path.display(path)}")

write! = |path, text| Path.write_utf8!(path, text).map_err(|_| "cannot write ${Path.display(path)}")

mkdir! = |path| Path.create_all!(path).map_err(|_| "cannot create ${Path.display(path)}")

output! = |text| {
	file = Path.utf8(env!("GITHUB_OUTPUT")?)
	before = read!(file)?
	write!(file, "${before}${text}")
}

## Requests are always GET. Only selection and asset download inherit GH_TOKEN.
get! = |path, jq| {
	ran = Cmd.new("gh").args(["api", "--method", "GET", path, "--jq", jq].map(OsStr.from_str)).stdout(Capture).stderr(Capture).timeout(Duration.millis(60_000)).output_limit(MaxBytes(20_000_000)).manage_tree(Bool.True).run!().map_err(|_| "GitHub request timed out or could not run")?
	if (ran.status == Exited(0)) Ok(Str.from_utf8_lossy(ran.stdout_bytes)) else Err("GitHub could not supply release metadata")
}

select! = || {
	directory = Path.utf8(env!("RA_DIRECTORY")?)
	mkdir!(directory)?
	repository = env!("GITHUB_REPOSITORY")?
	requested = env!("RA_ROC_VERSION")?
	requested_release = env!("RA_RELEASE")?
	package_name = env!("RA_PACKAGE")?
	runner_names : Try(List(Str), _)
	runner_names = Json.parse(env!("RA_RUNNERS")?)
	chosen_runners = runner_names.map_err(|_| "invalid runner JSON")?
	if !Compatibility.valid_repository(repository) or !Compatibility.path(package_name) or package_name.contains("/") or !Compatibility.valid_runners(chosen_runners) or !["", "latest-nightly"].contains(requested) and !Compatibility.compiler(requested) or (requested_release != "" and !Compatibility.version(requested_release)) {
		return Err("invalid selection inputs")
	}
	# Published packages support the latest versioned Roc release. A nightly is
	# tested only on request, to find compiler bugs to report upstream.
	compiler = match requested {
		"" => get!("repos/roc-lang/roc/releases/latest", ".tag_name")?.trim()
		"latest-nightly" => get!("repos/roc-lang/nightlies/releases/latest", ".tag_name")?.trim()
		exact => exact
	}
	var $releases = []
	var $complete = Bool.False
	pages : List(U64)
	pages = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
	for page in pages {
		if !$complete {
			source = get!("repos/${repository}/releases?per_page=100&page=${page.to_str()}", "[.[] | {id, tag_name, draft, prerelease, published_at: (.published_at // \"\"), assets: [.assets[] | {id, name, size, digest: (.digest // \"\")}]}]")?
			parsed : Try(List(Compatibility.Release), _)
			parsed = Json.parse(source)
			found = match parsed {
				Ok(value) => value
				Err(_) => return Err("invalid release metadata")
			}
			$releases = $releases.concat(found)
			$complete = found.len() < 100
		}
	}
	if !$complete {
		return Err("release listing exceeds 2000 entries; selection is incomplete")
	}
	selected = Compatibility.select(repository, compiler, requested_release, package_name, chosen_runners, $releases)?
	write!(Path.join(directory, "selection.json"), Json.to_str(selected))?
	output!("ready=true\nroc-version=${selected.compiler}\nrelease=${selected.release}\nmatrix=${Json.to_str({ runner: selected.runners })}\n")
}

selection! = || {
	parsed : Try(Compatibility.Selection, _)
	parsed = Json.parse(read!(Path.utf8(env!("RA_SELECTION")?))?)
	match parsed {
		Ok(value) if value.schema_version == 1 and Compatibility.valid_repository(value.repository) and Compatibility.valid_runners(value.runners) and Compatibility.compiler(value.compiler) and Compatibility.version(value.release) and Compatibility.digest(value.asset.digest) and Compatibility.path(value.asset.name) and !value.asset.name.contains("/") and value.asset.name.ends_with(".zip") and value.asset.size > 0 and value.asset.size <= 50_000_000 => Ok(value)
		_ => Err("invalid selection artifact")
	}
}

test! = || {
	selected = selection!()?
	directory = Path.utf8(env!("RA_DIRECTORY")?)
	mkdir!(directory)?
	initial : Compatibility.Result
	initial = { schema_version: 1, repository: selected.repository, compiler: selected.compiler, release: selected.release, asset_digest: selected.asset.digest, runner: env!("RA_RUNNER")?, run_id: env!("GITHUB_RUN_ID")?, run_attempt: env!("GITHUB_RUN_ATTEMPT")?, outcome: "setup-failed", tested: 0, failed: 0, skipped: 0, diagnostic_commands: 0, detail: "setup did not complete" }
	write!(Path.join(directory, "result.json"), Json.to_str(initial))?
	finished = match execute!(selected, initial, directory) {
		Ok(value) => value
		Err(reason) => { ..initial, detail: reason }
	}
	write!(Path.join(directory, "result.json"), Json.to_str(finished))?
	Stdout.line!(Compatibility.console(Json.to_str(finished))).map_err(|_| "cannot display result")?
	if (finished.outcome == "compatible") Ok({}) else Err("${finished.outcome}: ${finished.detail}")
}

execute! = |selected, initial, directory| {
	cache = Path.join(directory, "empty-cache")
	mkdir!(cache)?
	environment_text = env!("RA_ENVIRONMENT")?
	environment : Try(List(Compatibility.Environment), _)
	environment = Json.parse(environment_text)
	entries = environment.map_err(|_| "test environment must be a JSON array of name/value records")?
	commands : Examples.Setup
	commands = { directory, cache, environment: entries, environment_text }
	setup : Try(List(Str), _)
	setup = Json.parse(env!("RA_SETUP")?)
	setup_args = setup.map_err(|_| "setup command must be a JSON argv array")?
	if !setup_args.is_empty() {
		ran = Examples.command!(commands, 0, setup_args, Path.utf8(env!("GITHUB_WORKSPACE")?), [], 600_000)?
		if ran.status != "exited" or ran.code != 0 {
			return Err("native prerequisite setup failed; see command 0 logs")
		}
	}
	# Download by the selected asset ID, never a second moving release lookup.
	asset = Path.join(directory, selected.asset.name)
	download = Cmd.new("gh").args(["api", "--method", "GET", "-H", "Accept: application/octet-stream", "repos/${selected.repository}/releases/assets/${selected.asset.id.to_str()}"].map(OsStr.from_str)).stdout(Capture).stderr(Capture).timeout(Duration.millis(120_000)).output_limit(MaxBytes(50_000_001)).manage_tree(Bool.True).run!().map_err(|_| "examples archive download failed")?
	if download.status != Exited(0) or download.stdout_bytes.len() != selected.asset.size {
		return Err("examples asset download failed or length changed")
	}
	Path.write_bytes!(asset, download.stdout_bytes).map_err(|_| "cannot save examples archive")?
	root_name = selected.asset.name.drop_suffix(".zip")
	unpacked = Path.join(directory, "unpacked")
	prepared = Examples.run_command!(commands, [env!("RA_PYTHON")?, env!("RA_ARCHIVE_HELPER")?, native!(asset), selected.asset.digest, root_name, native!(unpacked)], directory, [], 30_000)?
	Path.write_bytes!(Path.join(directory, "archive-listing.log"), prepared.stdout.concat(prepared.stderr).concat(Str.to_utf8(prepared.error))).map_err(|_| "cannot preserve ZIP inventory")?
	if prepared.status != "exited" or prepared.code != 0 {
		return Err("examples ZIP verification or extraction failed; see archive-listing.log")
	}
	root = Path.join(unpacked, root_name)
	suite = Compatibility.suite(read!(Path.join(root, "spec.json"))?, selected)?
	compiler = env!("RA_COMPILER")?
	case_timeout = match U64.from_str(env!("RA_CASE_TIMEOUT_MS")?) {
		Ok(value) if value > 0 and value <= 300_000 => value
		_ => return Err("case timeout must be 1–300000 milliseconds")
	}
	version = Examples.command!(commands, 1, [compiler, "version"], root, [], 30_000)?
	if version.status != "exited" or version.code != 0 or !Compatibility.reports_compiler(Str.from_utf8_lossy(version.stdout), selected.compiler) {
		return Err("installed compiler identity does not match the selected compiler")
	}
	ran = Examples.execute!({ compiler, root, suite, dependencies: suite.dependencies, setup: commands, case_timeout_ms: case_timeout, source: Direct, retry_dependency_fetch: Bool.True, mode: Compare, first_number: 2 })?
	counted = { ..initial, detail: Str.join_with(ran.dependency_fetch_failures, "\n"), tested: ran.tested, failed: ran.failed, skipped: ran.skipped, diagnostic_commands: ran.diagnostic_commands }
	Ok(
		match ran.interrupted {
			Timeout(number) => { ..counted, outcome: "test-timeout", detail: "command ${number.to_str()} was interrupted; inspect its logs" }
			OutputLimit(number) => { ..counted, outcome: "output-limit", detail: "command ${number.to_str()} was interrupted; inspect its logs" }
			None if ran.failed == 0 and !ran.dependency_fetch_failures.is_empty() => { ..counted, outcome: "dependency-fetch-failed" }
			None => { ..counted, outcome: Compatibility.classify(ran.tested, ran.failed, ran.skipped) }
		},
	)
}

aggregate! = || {
	selected = selection!()?
	directory = Path.utf8(env!("RA_DIRECTORY")?)
	mkdir!(directory)?
	artifacts = Path.utf8(env!("RA_ARTIFACTS")?)
	var $results = []
	for runner in selected.runners {
		parsed : Try(Compatibility.Result, _)
		parsed = match read!(Path.join(artifacts, "compatibility-${runner}/result.json")) {
			Ok(source) => Json.parse(source)
			Err(_) => Err(Missing)
		}
		match parsed {
			Ok(result) => {
				$results = $results.append(result)
			}
			Err(_) => {}
		}
	}
	classified = Compatibility.aggregate(selected, env!("GITHUB_RUN_ID")?, env!("GITHUB_RUN_ATTEMPT")?, $results)
	decision = if (classified.report == "success" and env!("RA_TEST_RESULT")? != "success") { outcome: "setup-failed", report: "none" } else classified
	write!(Path.join(directory, "summary.json"), Json.to_str({ selection: selected, results: $results, outcome: decision.outcome, report: decision.report }))?
	output!("outcome=${decision.outcome}\nreport=${decision.report}\n")?
	# No example output is copied into the job summary or privileged issue job.
	summary = Path.utf8(env!("GITHUB_STEP_SUMMARY")?)
	write!(summary, "## Published-release compatibility\n\nRelease `${selected.release}` with `${selected.compiler}`: **${decision.outcome}**.\n\nSee the per-target diagnostic artifacts for commands, exit codes, stdout, stderr and expected output.\n")
}
