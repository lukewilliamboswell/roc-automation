import GitHub
import ReleasePackage
import weaver.Cli
import weaver.Opt
import weaver.Param

## Pure specification validation, classification and report generation for
## compiler rejection contract checks. Every positive control and negative
## rejection case is evaluated against the same compiler; a failed control,
## warning-only exit, crash, timeout or output-limit interruption never counts
## as passing contract evidence.
CompilerContracts := [].{

	ControlSpec : {
		name : Str,
		path : Str,
	}

	CaseSpec : {
		name : Str,
		path : Str,
		control : Str,
		expected_exit : I32,
		required_diagnostics : List(Str),
	}

	Spec : {
		schema_version : U64,
		controls : List(ControlSpec),
		cases : List(CaseSpec),
	}

	CliArgs : {
		spec : Str,
		output : Str,
	}

	Execution : {
		status : Str,
		signal : I32,
		error : Str,
		code : I32,
		stdout : Str,
		stderr : Str,
		timed_out : Bool,
		limited : Bool,
	}

	ArtifactFiles : {
		source : Str,
		stdout : Str,
		stderr : Str,
	}

	ControlReport : {
		name : Str,
		path : Str,
		argv : List(Str),
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		status : Str,
		classification : Str,
		exit_code : I32,
		signal : I32,
		error : Str,
		timed_out : Bool,
		limited : Bool,
		passed : Bool,
		reason : Str,
		files : ArtifactFiles,
	}

	CaseReport : {
		name : Str,
		path : Str,
		control : Str,
		argv : List(Str),
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		expected_exit : I32,
		required_diagnostics : List(Str),
		missing_diagnostics : List(Str),
		status : Str,
		classification : Str,
		exit_code : I32,
		signal : I32,
		error : Str,
		timed_out : Bool,
		limited : Bool,
		control_passed : Bool,
		passed : Bool,
		reason : Str,
		files : ArtifactFiles,
	}

	Report : {
		schema_version : U64,
		spec : Str,
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		outcome : Str,
		controls_total : U64,
		controls_passed : U64,
		controls_failed : U64,
		cases_total : U64,
		cases_passed : U64,
		cases_failed : U64,
		controls : List(ControlReport),
		cases : List(CaseReport),
	}

	## Parse arguments for `release-package check-compiler-contracts`:
	##   SPEC --output DIR
	parse_args : List(Str) -> Try(CliArgs, Str)
	parse_args = |args|
		match Cli.parse_or_display_message(contracts_cli_parser, args, |arg| Utf8(arg)) {
			Ok(raw) => validate_cli_args(raw)
			Err(Help(text)) => Err(text)
			Err(Version(text)) => Err(text)
			Err(InvalidUsage(text)) => Err(text)
		}

	## Validate parsed CLI fields from Weaver.
	validate_cli_args : { spec : Str, output : Str } -> Try(CliArgs, Str)
	validate_cli_args = |raw| {
		if raw.spec == "" or raw.spec.contains("\n") or raw.spec.contains("\r") or Str.to_utf8(raw.spec).contains(0) {
			return Err("SPEC must be a non-empty single-line path")
		}
		output = normalize_output_dir(raw.output)?
		Ok({ spec: raw.spec, output })
	}

	## Whether `name` is a safe single-component identifier usable in artifact
	## directory names on every supported host.
	valid_entry_name : Str -> Bool
	valid_entry_name = |name|
		name != "" and !name.starts_with("-") and !name.contains("/") and Str.to_utf8(name).len() <= 100 and ReleasePackage.valid_examples_entry("root", "root/${name}")

	## Whether `path` is a safe relative `.roc` fixture path inside the workspace.
	valid_fixture_path : Str -> Bool
	valid_fixture_path = |path|
		path != "" and !path.starts_with("/") and path.ends_with(".roc") and ReleasePackage.valid_examples_entry("root", "root/${path}")

	## Validate and normalize a relative output directory path. Rejects absolute
	## paths, drive prefixes, backslashes, `..` / `.` components and device names.
	normalize_output_dir : Str -> Try(Str, Str)
	normalize_output_dir = |raw| {
		if raw == "" or raw.contains("\n") or raw.contains("\r") or Str.to_utf8(raw).contains(0) {
			return Err("invalid --output directory ${Str.inspect(raw)}: must be a non-empty single-line relative path")
		}
		trimmed = if (raw.ends_with("/") and raw != "/") raw.drop_suffix("/") else raw
		if trimmed.starts_with("/") or !ReleasePackage.valid_examples_entry("root", "root/${trimmed}") {
			return Err("invalid --output directory ${Str.inspect(raw)}: must be a safe relative path without .. or absolute prefixes")
		}
		Ok(trimmed)
	}

	## Every directory prefix of a safe relative path, shallowest first,
	## excluding the final component (e.g. `"a/b/c.roc"` -> `["a", "a/b"]`).
	parent_prefixes : Str -> List(Str)
	parent_prefixes = |path| {
		parts = Str.split_on(path, "/").drop_last(1)
		parts.fold(
			{ current: "", acc: [] },
			|state, part| {
				next = if (state.current == "") part else "${state.current}/${part}"
				{ current: next, acc: state.acc.append(next) }
			},
		).acc
	}

	## Parse and validate a versioned compiler-contracts JSON specification.
	parse_spec : Str -> Try(Spec, Str)
	parse_spec = |source| {
		parsed : Try(RawSpec, _)
		parsed = Json.parse(source)
		raw = match parsed {
			Ok(value) => value
			Err(_) => return Err("invalid compiler-contracts spec JSON")
		}
		if raw.schema_version != 1 {
			return Err("compiler-contracts spec must use schema_version 1")
		}
		if raw.controls.is_empty() {
			return Err("compiler-contracts spec must declare at least one positive control")
		}
		if raw.cases.is_empty() {
			return Err("compiler-contracts spec must declare at least one rejection case")
		}
		var $control_names = Set.empty()
		for control in raw.controls {
			if !valid_entry_name(control.name) {
				return Err("invalid control name ${Str.inspect(control.name)}")
			}
			if $control_names.contains(control.name) {
				return Err("duplicate control name ${Str.inspect(control.name)}")
			}
			if !valid_fixture_path(control.path) {
				return Err("invalid control path ${Str.inspect(control.path)} for ${control.name}: must be a safe relative .roc path")
			}
			$control_names = $control_names.insert(control.name)
		}
		var $case_names = Set.empty()
		var $cases = []
		for entry in raw.cases {
			if !valid_entry_name(entry.name) {
				return Err("invalid case name ${Str.inspect(entry.name)}")
			}
			if $case_names.contains(entry.name) {
				return Err("duplicate case name ${Str.inspect(entry.name)}")
			}
			if !valid_fixture_path(entry.path) {
				return Err("invalid case path ${Str.inspect(entry.path)} for ${entry.name}: must be a safe relative .roc path")
			}
			if !$control_names.contains(entry.control) {
				return Err("case ${entry.name} references undeclared control ${Str.inspect(entry.control)}")
			}
			expected_exit = match entry.expected_exit {
				Err(Missing) => 1
				Ok(0) => return Err("case ${entry.name}: expected_exit must not accept success (0)")
				Ok(2) => return Err("case ${entry.name}: expected_exit must not accept warning-only exit (2)")
				Ok(code) if code < 1 or code > 255 => return Err("case ${entry.name}: expected_exit must be a normal rejection exit code (1 or 3–255), got ${code.to_str()}")
				Ok(code) => code
			}
			if entry.required_diagnostics.is_empty() {
				return Err("case ${entry.name} must declare at least one required diagnostic fragment")
			}
			for fragment in entry.required_diagnostics {
				if fragment.trim() == "" or Str.to_utf8(fragment).contains(0) {
					return Err("case ${entry.name} has an empty or invalid required_diagnostics entry")
				}
			}
			$case_names = $case_names.insert(entry.name)
			$cases = $cases.append({
				name: entry.name,
				path: entry.path,
				control: entry.control,
				expected_exit,
				required_diagnostics: entry.required_diagnostics,
			})
		}
		Ok({ schema_version: raw.schema_version, controls: raw.controls, cases: $cases })
	}

	## Evaluate one positive control execution. A control passes only when the
	## compiler exits cleanly with status 0 without warnings-only exit, crash,
	## timeout or output-limit interruption.
	evaluate_control : {
		control : ControlSpec,
		argv : List(Str),
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		execution : Execution,
		files : ArtifactFiles,
	} -> ControlReport
	evaluate_control = |{ control, argv, compiler, compiler_version, timeout_ms, execution, files }| {
		verdict = if execution.timed_out or execution.status == "timeout" {
			{ passed: Bool.False, classification: "timeout", reason: "positive control timed out after ${timeout_ms.to_str()} ms" }
		} else if execution.limited or execution.status == "output-limit" {
			{ passed: Bool.False, classification: "output-limit", reason: "positive control exceeded the output limit" }
		} else if execution.status == "io-error" {
			{ passed: Bool.False, classification: "launch-failed", reason: "positive control failed to launch: ${execution.error}" }
		} else if execution.status == "signaled" {
			{ passed: Bool.False, classification: "signaled", reason: "positive control terminated by signal ${execution.signal.to_str()}" }
		} else if execution.status != "exited" {
			{ passed: Bool.False, classification: "error", reason: "positive control ended with unexpected status ${execution.status}" }
		} else if execution.code == 0 {
			{ passed: Bool.True, classification: "passed", reason: "" }
		} else if execution.code == 2 {
			{ passed: Bool.False, classification: "warning-only", reason: "positive control exited with warnings only (exit 2); expected clean exit 0" }
		} else {
			{ passed: Bool.False, classification: "failed-exit", reason: "positive control exited with ${execution.code.to_str()}; expected 0" }
		}
		{
			name: control.name,
			path: control.path,
			argv,
			compiler,
			compiler_version,
			timeout_ms,
			status: execution.status,
			classification: verdict.classification,
			exit_code: execution.code,
			signal: execution.signal,
			error: execution.error,
			timed_out: execution.timed_out,
			limited: execution.limited,
			passed: verdict.passed,
			reason: verdict.reason,
			files,
		}
	}

	## Evaluate one negative rejection case against its referenced positive
	## control and compiler execution.
	evaluate_case : {
		case_spec : CaseSpec,
		control_report : ControlReport,
		argv : List(Str),
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		execution : Execution,
		files : ArtifactFiles,
	} -> CaseReport
	evaluate_case = |{ case_spec, control_report, argv, compiler, compiler_version, timeout_ms, execution, files }| {
		combined = "${execution.stdout}\n${execution.stderr}"
		missing_diagnostics = case_spec.required_diagnostics.keep_if(|fragment| !combined.contains(fragment))
		control_note = if (control_report.passed) "" else "; referenced positive control '${case_spec.control}' also failed (${control_report.classification})"
		verdict = if execution.timed_out or execution.status == "timeout" {
			{ passed: Bool.False, classification: "timeout", reason: "case timed out after ${timeout_ms.to_str()} ms${control_note}" }
		} else if execution.limited or execution.status == "output-limit" {
			{ passed: Bool.False, classification: "output-limit", reason: "case exceeded the output limit${control_note}" }
		} else if execution.status == "io-error" {
			{ passed: Bool.False, classification: "launch-failed", reason: "case failed to launch: ${execution.error}${control_note}" }
		} else if execution.status == "signaled" {
			{ passed: Bool.False, classification: "signaled", reason: "case terminated by signal ${execution.signal.to_str()}${control_note}" }
		} else if execution.status != "exited" {
			{ passed: Bool.False, classification: "error", reason: "case ended with unexpected status ${execution.status}${control_note}" }
		} else if !control_report.passed {
			{ passed: Bool.False, classification: "control-failed", reason: "referenced positive control '${case_spec.control}' failed (${control_report.classification})" }
		} else if execution.code == 0 {
			{ passed: Bool.False, classification: "unexpected-pass", reason: "case exited with 0 (accepted); expected rejection exit ${case_spec.expected_exit.to_str()}" }
		} else if execution.code == 2 {
			{ passed: Bool.False, classification: "warning-only", reason: "case exited with 2 (warnings only); expected rejection exit ${case_spec.expected_exit.to_str()}" }
		} else if execution.code != case_spec.expected_exit {
			{ passed: Bool.False, classification: "wrong-exit", reason: "case exited with ${execution.code.to_str()}; expected ${case_spec.expected_exit.to_str()}" }
		} else if !missing_diagnostics.is_empty() {
			{ passed: Bool.False, classification: "missing-diagnostics", reason: "missing required diagnostics: ${Str.inspect(missing_diagnostics)}" }
		} else {
			{ passed: Bool.True, classification: "passed", reason: "" }
		}
		{
			name: case_spec.name,
			path: case_spec.path,
			control: case_spec.control,
			argv,
			compiler,
			compiler_version,
			timeout_ms,
			expected_exit: case_spec.expected_exit,
			required_diagnostics: case_spec.required_diagnostics,
			missing_diagnostics,
			status: execution.status,
			classification: verdict.classification,
			exit_code: execution.code,
			signal: execution.signal,
			error: execution.error,
			timed_out: execution.timed_out,
			limited: execution.limited,
			control_passed: control_report.passed,
			passed: verdict.passed,
			reason: verdict.reason,
			files,
		}
	}

	## Aggregate all control and case evaluations into a deterministic report.
	build_report : {
		spec : Str,
		compiler : Str,
		compiler_version : Str,
		timeout_ms : U64,
		controls : List(ControlReport),
		cases : List(CaseReport),
	} -> Report
	build_report = |{ spec, compiler, compiler_version, timeout_ms, controls, cases }| {
		controls_total = controls.len()
		controls_passed = controls.count_if(|entry| entry.passed)
		controls_failed = controls_total - controls_passed
		cases_total = cases.len()
		cases_passed = cases.count_if(|entry| entry.passed)
		cases_failed = cases_total - cases_passed
		outcome = if (controls_total > 0 and cases_total > 0 and controls_failed == 0 and cases_failed == 0) "passed" else "failed"
		{
			schema_version: 1,
			spec,
			compiler,
			compiler_version,
			timeout_ms,
			outcome,
			controls_total,
			controls_passed,
			controls_failed,
			cases_total,
			cases_passed,
			cases_failed,
			controls,
			cases,
		}
	}

	## Pretty-print compact JSON produced by `Json.to_str` deterministically.
	pretty_json : Str -> Str
	pretty_json = |compact| "${Str.from_utf8_lossy(indent_json(Str.to_utf8(compact), 0, Outside, []))}\n"
}

RawCaseSpec : {
	name : Str,
	path : Str,
	control : Str,
	expected_exit : Try(I32, [Missing]),
	required_diagnostics : List(Str),
}

RawSpec : {
	schema_version : U64,
	controls : List(CompilerContracts.ControlSpec),
	cases : List(RawCaseSpec),
}

contracts_cli_parser : Cli.CliParser({ spec : Str, output : Str })
contracts_cli_parser =
	Cli.assert_valid(
		Cli.finish(
			{
				output: Opt.str({
					short: "",
					long: "output",
					help: "Relative output directory for preserved contract diagnostics.",
					default: NoDefault,
				}),
				spec: Param.str({
					name: "spec",
					help: "Path to the compiler-contracts JSON specification.",
					default: NoDefault,
				}),
			}.Cli,
			{
				name: "check-compiler-contracts",
				version: "",
				authors: [],
				description: "Verify positive controls and negative compiler rejection cases with preserved diagnostics.",
				text_style: Plain,
			},
		),
	)

indent_json : List(U8), U64, [Inside, Outside], List(U8) -> List(U8)
indent_json = |bytes, depth, state, out|
	match (state, bytes) {
		(_, []) => out
		(Inside, ['\\', escaped, .. as rest]) => indent_json(rest, depth, Inside, out.append('\\').append(escaped))
		(Inside, ['"', .. as rest]) => indent_json(rest, depth, Outside, out.append('"'))
		(Inside, [byte, .. as rest]) => indent_json(rest, depth, Inside, out.append(byte))
		(Outside, ['"', .. as rest]) => indent_json(rest, depth, Inside, out.append('"'))
		(Outside, ['{', '}', .. as rest]) => indent_json(rest, depth, Outside, out.concat(['{', '}']))
		(Outside, ['[', ']', .. as rest]) => indent_json(rest, depth, Outside, out.concat(['[', ']']))
		(Outside, ['{', .. as rest]) => indent_json(rest, depth + 1, Outside, new_line(out.append('{'), depth + 1))
		(Outside, ['[', .. as rest]) => indent_json(rest, depth + 1, Outside, new_line(out.append('['), depth + 1))
		(Outside, ['}', .. as rest]) => indent_json(rest, depth - 1, Outside, new_line(out, depth - 1).append('}'))
		(Outside, [']', .. as rest]) => indent_json(rest, depth - 1, Outside, new_line(out, depth - 1).append(']'))
		(Outside, [',', .. as rest]) => indent_json(rest, depth, Outside, new_line(out.append(','), depth))
		(Outside, [':', .. as rest]) => indent_json(rest, depth, Outside, out.concat([':', ' ']))
		(Outside, [byte, .. as rest]) => indent_json(rest, depth, Outside, out.append(byte))
	}

new_line : List(U8), U64 -> List(U8)
new_line = |out, depth| out.append('\n').concat(List.repeat(' ', depth * 2))

# --- Tests ---

valid_spec_json =
	"{\"schema_version\":1,\"controls\":[{\"name\":\"load-ok\",\"path\":\"tests/contracts/load_ok.roc\"}],\"cases\":[{\"name\":\"reject-type\",\"path\":\"tests/contracts/bad_type.roc\",\"control\":\"load-ok\",\"required_diagnostics\":[\"1 error and 0 warnings\",\"TYPE MISMATCH\"]},{\"name\":\"reject-custom\",\"path\":\"tests/contracts/bad_arity.roc\",\"control\":\"load-ok\",\"expected_exit\":3,\"required_diagnostics\":[\"TOO MANY ARGS\"]}]}"

expect {
	spec = CompilerContracts.parse_spec(valid_spec_json)
	spec == Ok({
		schema_version: 1,
		controls: [{ name: "load-ok", path: "tests/contracts/load_ok.roc" }],
		cases: [
			{ name: "reject-type", path: "tests/contracts/bad_type.roc", control: "load-ok", expected_exit: 1, required_diagnostics: ["1 error and 0 warnings", "TYPE MISMATCH"] },
			{ name: "reject-custom", path: "tests/contracts/bad_arity.roc", control: "load-ok", expected_exit: 3, required_diagnostics: ["TOO MANY ARGS"] },
		],
	})
}

# Spec validation failures.
expect CompilerContracts.parse_spec("{bad json").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":2,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"},{\"name\":\"c\",\"path\":\"d.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]},{\"name\":\"k\",\"path\":\"d.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"missing\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"../escape.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"/abs/a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"tests/not_roc.txt\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"expected_exit\":0,\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"expected_exit\":2,\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"expected_exit\":-1,\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"   \"]}]}").is_err()

# CLI arg validation and path checks.
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "out/contracts/"]) == Ok({ spec: "tests/contracts.json", output: "out/contracts" })
expect CompilerContracts.parse_args(["--output", ".out/contracts", "tests/contracts.json"]) == Ok({ spec: "tests/contracts.json", output: ".out/contracts" })
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "/tmp/abs"]).is_err()
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "../escape"]).is_err()
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "out/../escape"]).is_err()
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "C:drive"]).is_err()
expect CompilerContracts.parse_args(["tests/contracts.json", "--output", "CON"]).is_err()
expect CompilerContracts.parse_args(["tests/contracts.json"]).is_err()
expect CompilerContracts.parent_prefixes("tests/contracts/bad.roc") == ["tests", "tests/contracts"]
expect CompilerContracts.parent_prefixes("bad.roc") == []

# Evaluation rules: controls and cases.
sample_files : CompilerContracts.ArtifactFiles
sample_files = { source: "source.roc", stdout: "stdout.log", stderr: "stderr.log" }

sample_control : CompilerContracts.ControlSpec
sample_control = { name: "load-ok", path: "tests/contracts/load_ok.roc" }

sample_case : CompilerContracts.CaseSpec
sample_case = { name: "reject-type", path: "tests/contracts/bad_type.roc", control: "load-ok", expected_exit: 1, required_diagnostics: ["1 error and 0 warnings", "TYPE MISMATCH"] }

ok_control = CompilerContracts.evaluate_control({
	control: sample_control,
	argv: ["roc", "check", "--no-cache", sample_control.path],
	compiler: "roc",
	compiler_version: "nightly-test",
	timeout_ms: 10_000,
	execution: { status: "exited", signal: 0, error: "", code: 0, stdout: "0 errors and 0 warnings", stderr: "", timed_out: Bool.False, limited: Bool.False },
	files: sample_files,
})

warn_control = CompilerContracts.evaluate_control({
	control: sample_control,
	argv: ["roc", "check", "--no-cache", sample_control.path],
	compiler: "roc",
	compiler_version: "nightly-test",
	timeout_ms: 10_000,
	execution: { status: "exited", signal: 0, error: "", code: 2, stdout: "0 errors and 1 warning", stderr: "", timed_out: Bool.False, limited: Bool.False },
	files: sample_files,
})

expect ok_control.passed and ok_control.classification == "passed"
expect !warn_control.passed and warn_control.classification == "warning-only"

# Passing rejection case.
expect {
	evaluated = CompilerContracts.evaluate_case({
		case_spec: sample_case,
		control_report: ok_control,
		argv: ["roc", "check", "--no-cache", sample_case.path],
		compiler: "roc",
		compiler_version: "nightly-test",
		timeout_ms: 10_000,
		execution: { status: "exited", signal: 0, error: "", code: 1, stdout: "", stderr: "TYPE MISMATCH\n1 error and 0 warnings", timed_out: Bool.False, limited: Bool.False },
		files: sample_files,
	})
	evaluated.passed and evaluated.classification == "passed" and evaluated.missing_diagnostics == []
}

# Failed positive control fails every case referencing it even if the case rejected cleanly.
expect {
	evaluated = CompilerContracts.evaluate_case({
		case_spec: sample_case,
		control_report: warn_control,
		argv: ["roc", "check", "--no-cache", sample_case.path],
		compiler: "roc",
		compiler_version: "nightly-test",
		timeout_ms: 10_000,
		execution: { status: "exited", signal: 0, error: "", code: 1, stdout: "", stderr: "TYPE MISMATCH\n1 error and 0 warnings", timed_out: Bool.False, limited: Bool.False },
		files: sample_files,
	})
	!evaluated.passed and !evaluated.control_passed and evaluated.classification == "control-failed"
}

# Exit 0, exit 2 (warning-only), signal, timeout, output-limit, io-error and missing diagnostics all fail.
expect {
	eval_with = |execution|
		CompilerContracts.evaluate_case({
			case_spec: sample_case,
			control_report: ok_control,
			argv: ["roc", "check", "--no-cache", sample_case.path],
			compiler: "roc",
			compiler_version: "nightly-test",
			timeout_ms: 10_000,
			execution,
			files: sample_files,
		})
	matching_stderr = "TYPE MISMATCH\n1 error and 0 warnings"
	cases = [
		(eval_with({ status: "exited", signal: 0, error: "", code: 0, stdout: "", stderr: matching_stderr, timed_out: Bool.False, limited: Bool.False }), "unexpected-pass"),
		(eval_with({ status: "exited", signal: 0, error: "", code: 2, stdout: "", stderr: matching_stderr, timed_out: Bool.False, limited: Bool.False }), "warning-only"),
		(eval_with({ status: "signaled", signal: 11, error: "", code: 255, stdout: "", stderr: matching_stderr, timed_out: Bool.False, limited: Bool.False }), "signaled"),
		(eval_with({ status: "timeout", signal: 0, error: "", code: 124, stdout: "", stderr: matching_stderr, timed_out: Bool.True, limited: Bool.False }), "timeout"),
		(eval_with({ status: "output-limit", signal: 0, error: "", code: 125, stdout: "", stderr: matching_stderr, timed_out: Bool.False, limited: Bool.True }), "output-limit"),
		(eval_with({ status: "io-error", signal: 0, error: "NotFound", code: 126, stdout: "", stderr: "", timed_out: Bool.False, limited: Bool.False }), "launch-failed"),
		(eval_with({ status: "exited", signal: 0, error: "", code: 1, stdout: "", stderr: "1 error and 0 warnings", timed_out: Bool.False, limited: Bool.False }), "missing-diagnostics"),
	]
	cases.all(|(res, kind)| !res.passed and res.classification == kind)
}

# Control failure modes: failed exit, signaled, timeout, output-limit, io-error.
expect {
	eval_ctrl = |execution|
		CompilerContracts.evaluate_control({
			control: sample_control,
			argv: ["roc", "check", "--no-cache", sample_control.path],
			compiler: "roc",
			compiler_version: "nightly-test",
			timeout_ms: 10_000,
			execution,
			files: sample_files,
		})
	checks = [
		(eval_ctrl({ status: "exited", signal: 0, error: "", code: 1, stdout: "", stderr: "err", timed_out: Bool.False, limited: Bool.False }), "failed-exit"),
		(eval_ctrl({ status: "signaled", signal: 9, error: "", code: 255, stdout: "", stderr: "", timed_out: Bool.False, limited: Bool.False }), "signaled"),
		(eval_ctrl({ status: "timeout", signal: 0, error: "", code: 124, stdout: "", stderr: "", timed_out: Bool.True, limited: Bool.False }), "timeout"),
		(eval_ctrl({ status: "output-limit", signal: 0, error: "", code: 125, stdout: "", stderr: "", timed_out: Bool.False, limited: Bool.True }), "output-limit"),
		(eval_ctrl({ status: "io-error", signal: 0, error: "NotFound", code: 126, stdout: "", stderr: "", timed_out: Bool.False, limited: Bool.False }), "launch-failed"),
	]
	checks.all(|(res, kind)| !res.passed and res.classification == kind)
}

# Invalid control/case names and out-of-range expected_exit.
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"../bad\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"../bad\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"-dash\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"-dash\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"CON\",\"path\":\"b.roc\",\"control\":\"c\",\"required_diagnostics\":[\"err\"]}]}").is_err()
expect CompilerContracts.parse_spec("{\"schema_version\":1,\"controls\":[{\"name\":\"c\",\"path\":\"a.roc\"}],\"cases\":[{\"name\":\"k\",\"path\":\"b.roc\",\"control\":\"c\",\"expected_exit\":256,\"required_diagnostics\":[\"err\"]}]}").is_err()

# Report aggregation counts and outcomes.
expect {
	passed_case = CompilerContracts.evaluate_case({
		case_spec: sample_case,
		control_report: ok_control,
		argv: ["roc", "check", "--no-cache", sample_case.path],
		compiler: "roc",
		compiler_version: "nightly-test",
		timeout_ms: 10_000,
		execution: { status: "exited", signal: 0, error: "", code: 1, stdout: "", stderr: "TYPE MISMATCH\n1 error and 0 warnings", timed_out: Bool.False, limited: Bool.False },
		files: sample_files,
	})
	failed_case = CompilerContracts.evaluate_case({
		case_spec: { ..sample_case, name: "reject-other" },
		control_report: ok_control,
		argv: ["roc", "check", "--no-cache", sample_case.path],
		compiler: "roc",
		compiler_version: "nightly-test",
		timeout_ms: 10_000,
		execution: { status: "exited", signal: 0, error: "", code: 0, stdout: "", stderr: "", timed_out: Bool.False, limited: Bool.False },
		files: sample_files,
	})
	ok_report = CompilerContracts.build_report({ spec: "spec.json", compiler: "roc", compiler_version: "nightly-test", timeout_ms: 10_000, controls: [ok_control], cases: [passed_case] })
	bad_report = CompilerContracts.build_report({ spec: "spec.json", compiler: "roc", compiler_version: "nightly-test", timeout_ms: 10_000, controls: [ok_control], cases: [passed_case, failed_case] })
	ok_report.outcome == "passed" and ok_report.controls_passed == 1 and ok_report.cases_passed == 1 and bad_report.outcome == "failed" and bad_report.cases_passed == 1 and bad_report.cases_failed == 1
}
