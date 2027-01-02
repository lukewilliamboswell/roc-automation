import weaver.Cli
import weaver.Opt
import weaver.SubCmd
import CompilerPins
import HostPath
import PathGlob
import PolicyPlan

## Explicit commands keep source checking independent of compiler execution.
## Parsed with `lukewilliamboswell/weaver`.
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

	Action : [Run(Value), ListProfiles, Licenses]

	## Parse full `roc-policy` CLI arguments, including `--help`, `--licenses`,
	## and `list-profiles`.
	parse_cli : List(Str) -> Try(Action, [Help(Str), Invalid(Str)])
	parse_cli = |args|
		match Cli.parse_or_display_message(cli_parser, args, |arg| Utf8(arg)) {
			Err(Help(text)) => Err(Help(text))
			Err(Version(text)) => Err(Help(text))
			Err(InvalidUsage(text)) => Err(Invalid(text))
			Ok(raw) =>
				match (raw.licenses, raw.subcommand) {
					(True, Err(NoSubcommand)) => Ok(Licenses)
					(True, Ok(_)) => Err(Invalid("--licenses cannot be combined with a subcommand"))
					(False, Err(NoSubcommand)) => Err(Invalid("missing command; see --help"))
					(False, Ok(ListProfilesCmd)) => Ok(ListProfiles)
					(False, Ok(RunCmd(value))) => validate_value(value).map_ok(|v| Run(v)).map_err(|msg| Invalid(msg))
				}
		}

	## Parse one runnable `roc-policy` command into a validated `Value`.
	parse : List(Str) -> Try(Value, Str)
	parse = |args|
		match parse_cli(args) {
			Ok(Run(value)) => Ok(value)
			Ok(_) => Err("expected a policy command")
			Err(Help(text)) => Err(text)
			Err(Invalid(text)) => Err(text)
		}
}

ParsedSubcommand : [RunCmd(Options.Value), ListProfilesCmd]

RootArgs : {
	licenses : Bool,
	subcommand : Try(ParsedSubcommand, [NoSubcommand]),
}

cli_parser : Cli.CliParser(RootArgs)
cli_parser =
	Cli.assert_valid(
		Cli.finish(
			{
				licenses: Opt.flag({
					short: "",
					long: "licenses",
					help: "Print third-party license notices.",
				}),
				subcommand: SubCmd.optional([
					policy_subcommand("check", "Check source files against repository_policy without executing code."),
					check_pins_subcommand,
					policy_subcommand("manifest", "Print the static test inventory without executing code."),
					run_tests_subcommand,
					explain_config_subcommand,
					SubCmd.empty({
						name: "list-profiles",
						description: "List embedded policy profiles as JSON.",
						value: ListProfilesCmd,
					}),
				]),
			}.Cli,
			{
				name: "roc-policy",
				version: "",
				authors: [],
				description: "Read-only Roc repository policy checker. Subcommands: check, check-pins (--blueprint, --scripts-dir, --exclude, --compiler), manifest, run-tests, explain-config, list-profiles. Exit: 0 pass; 1 policy violations; 2 invalid input or incomplete analysis.",
				text_style: Plain,
			},
		),
	)

root_opt = Opt.str({
	short: "",
	long: "root",
	help: "Repository root directory.",
	default: Value("."),
})

config_opt = Opt.str({
	short: "",
	long: "config",
	help: "Policy configuration file relative to --root.",
	default: Value("Blueprint.roc"),
})

definition_opt = Opt.str({
	short: "",
	long: "definition",
	help: "Top-level policy definition name.",
	default: Value("repository_policy"),
})

format_opt = Opt.str({
	short: "",
	long: "format",
	help: "Output format: text or json.",
	default: Value("text"),
})

policy_subcommand : Str, Str -> SubCmd.SubcommandParserConfig(ParsedSubcommand)
policy_subcommand = |name, description|
	SubCmd.finish(
		{
			root: root_opt,
			config: config_opt,
			definition: definition_opt,
			format: format_opt,
		}.Cli,
		{
			name,
			description,
			mapper: |parsed|
				RunCmd({
					command: name,
					root: parsed.root,
					config: parsed.config,
					definition: parsed.definition,
					format: parsed.format,
					compiler: "",
					path: "",
					blueprint: "Blueprint.roc",
					blueprint_explicit: False,
					scripts_dir: "scripts",
					exclude: [],
				}),
		},
	)

run_tests_subcommand : SubCmd.SubcommandParserConfig(ParsedSubcommand)
run_tests_subcommand =
	SubCmd.finish(
		{
			root: root_opt,
			config: config_opt,
			definition: definition_opt,
			format: format_opt,
			compiler: Opt.str({
				short: "",
				long: "compiler",
				help: "Absolute path to the Roc compiler executable.",
				default: NoDefault,
			}),
		}.Cli,
		{
			name: "run-tests",
			description: "Run static test inventory against the supplied Roc compiler.",
			mapper: |parsed|
				RunCmd({
					command: "run-tests",
					root: parsed.root,
					config: parsed.config,
					definition: parsed.definition,
					format: parsed.format,
					compiler: parsed.compiler,
					path: "",
					blueprint: "Blueprint.roc",
					blueprint_explicit: False,
					scripts_dir: "scripts",
					exclude: [],
				}),
		},
	)

explain_config_subcommand : SubCmd.SubcommandParserConfig(ParsedSubcommand)
explain_config_subcommand =
	SubCmd.finish(
		{
			root: root_opt,
			config: config_opt,
			definition: definition_opt,
			format: format_opt,
			path: Opt.str({
				short: "",
				long: "path",
				help: "Relative path to explain effective rules for.",
				default: Value(""),
			}),
		}.Cli,
		{
			name: "explain-config",
			description: "Show resolved policy configuration and per-path effective rules.",
			mapper: |parsed|
				RunCmd({
					command: "explain-config",
					root: parsed.root,
					config: parsed.config,
					definition: parsed.definition,
					format: parsed.format,
					compiler: "",
					path: parsed.path,
					blueprint: "Blueprint.roc",
					blueprint_explicit: False,
					scripts_dir: "scripts",
					exclude: [],
				}),
		},
	)

check_pins_subcommand : SubCmd.SubcommandParserConfig(ParsedSubcommand)
check_pins_subcommand =
	SubCmd.finish(
		{
			root: root_opt,
			format: format_opt,
			compiler: Opt.str({
				short: "",
				long: "compiler",
				help: "Expected compiler version or nightly tag.",
				default: Value(""),
			}),
			blueprint: Opt.maybe_str({
				short: "",
				long: "blueprint",
				help: "Relative path to Blueprint.roc.",
			}),
			scripts_dir: Opt.str({
				short: "",
				long: "scripts-dir",
				help: "Relative directory containing tooling scripts.",
				default: Value("scripts"),
			}),
			exclude: Opt.str_list({
				short: "",
				long: "exclude",
				help: "Repeatable root-relative glob to exclude.",
			}),
		}.Cli,
		{
			name: "check-pins",
			description: "Check compiler pins, shebangs, and Blueprint RocPackages (--blueprint, --scripts-dir, --exclude).",
			mapper: |parsed|
				RunCmd({
					command: "check-pins",
					root: parsed.root,
					config: "Blueprint.roc",
					definition: "repository_policy",
					format: parsed.format,
					compiler: parsed.compiler,
					path: "",
					blueprint: parsed.blueprint ?? "Blueprint.roc",
					blueprint_explicit: parsed.blueprint.is_ok(),
					scripts_dir: parsed.scripts_dir,
					exclude: parsed.exclude,
				}),
		},
	)

validate_value : Options.Value -> Try(Options.Value, Str)
validate_value = |value| {
	if !["text", "json"].contains(value.format) {
		return Err("format must be text or json")
	}
	if value.command == "run-tests" and !HostPath.is_absolute(value.compiler) {
		return Err("run-tests requires --compiler with an absolute executable path")
	}
	if value.command == "check-pins" {
		if value.compiler != "" and !CompilerPins.valid_compiler_tag(value.compiler) {
			return Err("--compiler must be a valid compiler version or nightly tag")
		}
		if !PolicyPlan.safe_path(value.blueprint) {
			return Err("--blueprint must be a safe relative path")
		}
		if !PolicyPlan.safe_path(value.scripts_dir) {
			return Err("--scripts-dir must be a safe relative path")
		}
		for pattern in value.exclude {
			PathGlob.validate(pattern).map_err(|msg| "invalid --exclude glob \"${pattern}\": ${msg}")?
		}
	}
	Ok(value)
}
