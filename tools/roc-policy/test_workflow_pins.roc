app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	parser: "https://github.com/lukewilliamboswell/roc-parser/releases/download/10.0.0/9aBn5scsUBbtojAT2c8n6wmHDuJCBMscWSL1JnbKfy4P.tar.zst",
}

import src/PolicyPlan
import src/WorkflowPins

main! : _ => Try({}, _)
main! = |_args| Ok({})

base_rule : PolicyPlan.RuleKind -> PolicyPlan.Rule
base_rule = |kind| {
	id: "wf",
	kind,
	name: "",
	value: "",
	action: "",
	input: "",
	require_present: True,
	pattern: "",
	replacement: "",
	entrypoints: [],
	prefixes: [],
	allow: [],
	include_associated: True,
	require_module: False,
	channels: [Comments, Identifiers, Prose],
	accepted_words: [],
	accepted_identifiers: [],
	corrections: [],
	include: [".github/workflows/*.yml"],
	exclude: [],
	level: Error,
	require_match: True,
	origin: "test",
	trace: ["test"],
}

check_wf : Str, PolicyPlan.Rule -> Try(WorkflowPins.CheckResult, WorkflowPins.Issue)
check_wf = |yaml, rule| {
	parsed = WorkflowPins.parse(yaml.to_utf8())?
	Ok(WorkflowPins.check_rule(parsed, rule))
}

sample_workflow =
	\\name: CI
	\\on: [pull_request]
	\\env:
	\\  ROC_RELEASE_VERSION: 0.1.0
	\\  QUOTED_VER: '0.16.0' # pinned zig
	\\jobs:
	\\  build:
	\\    runs-on: ubuntu-24.04
	\\    env:
	\\      JOB_TOOL: "0.1.0"
	\\    steps:
	\\      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
	\\        with:
	\\          persist-credentials: false
	\\      - uses: lukewilliamboswell/roc-automation/actions/setup-blueprint@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
	\\      - uses: lukewilliamboswell/roc-automation/actions/setup-roc@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
	\\        with:
	\\          version: \${{ env.ROC_RELEASE_VERSION }}
	\\      - id: zig
	\\        uses: mlugg/setup-zig@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
	\\        with:
	\\          version: 0.16.0
	\\      - name: Script with fake yaml in block scalar
	\\        run: |
	\\          uses: lukewilliamboswell/roc-automation/actions/setup-blueprint@deadbeef
	\\          env:
	\\            ROC_RELEASE_VERSION: 9.9.9
	\\  release:
	\\    uses: lukewilliamboswell/roc-automation/.github/workflows/release-package.yml@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
	\\    with:
	\\      roc-version: 0.1.0
	\\

## Exact and prefix WorkflowActionPin checks pass on matching SHAs and ignore block scalars.
expect {
	rule = { ..base_rule(WorkflowActionPin), action: "lukewilliamboswell/roc-automation", value: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
	result = check_wf(sample_workflow, rule)?
	result.matched and result.issues.is_empty()
}

## WorkflowActionPin rejects drifted refs on both steps and reusable workflow calls.
expect {
	rule = { ..base_rule(WorkflowActionPin), action: "lukewilliamboswell/roc-automation", value: "cccccccccccccccccccccccccccccccccccccccc" }
	result = check_wf(sample_workflow, rule)?
	result.matched and result.issues.len() == 3 and result.issues.all(|i| i.rule == "workflow/action-pin")
}

## WorkflowActionPin does not match sibling action names sharing a non-slash prefix.
expect {
	yaml =
		\\jobs:
		\\  build:
		\\    steps:
		\\      - uses: mlugg/setup-zig-extra@1111
		\\
	rule = { ..base_rule(WorkflowActionPin), action: "mlugg/setup-zig", value: "bbbb" }
	result = check_wf(yaml, rule)?
	!result.matched and result.issues.is_empty()
}

## WorkflowActionPin reports a missing @ref as a mismatch.
expect {
	yaml =
		\\jobs:
		\\  build:
		\\    steps:
		\\      - uses: mlugg/setup-zig
		\\
	rule = { ..base_rule(WorkflowActionPin), action: "mlugg/setup-zig", value: "bbbb" }
	result = check_wf(yaml, rule)?
	result.matched and result.issues.len() == 1
}

## WorkflowInputPin validates literal inputs and resolves ${{ env.KEY }} in scope.
expect {
	zig_rule = { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.16.0" }
	roc_rule = { ..base_rule(WorkflowInputPin), action: "lukewilliamboswell/roc-automation/actions/setup-roc", input: "version", value: "0.1.0" }
	job_rule = { ..base_rule(WorkflowInputPin), action: "lukewilliamboswell/roc-automation/.github/workflows/release-package.yml", input: "roc-version", value: "0.1.0" }
	r1 = check_wf(sample_workflow, zig_rule)?
	r2 = check_wf(sample_workflow, roc_rule)?
	r3 = check_wf(sample_workflow, job_rule)?
	r1.matched and r1.issues.is_empty() and r2.matched and r2.issues.is_empty() and r3.matched and r3.issues.is_empty()
}

## WorkflowInputPin flags missing required inputs and skips them when require_present is False.
expect {
	yaml =
		\\jobs:
		\\  build:
		\\    steps:
		\\      - uses: mlugg/setup-zig@bbbb
		\\
	strict = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.16.0", require_present: True })?
	optional = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.16.0", require_present: False })?
	strict.matched and strict.issues.len() == 1 and !optional.matched and optional.issues.is_empty()
}

## WorkflowInputPin prefers step env over job env over workflow env when resolving ${{ env.KEY }}.
expect {
	yaml =
		\\env:
		\\  VER: 0.1.0
		\\jobs:
		\\  build:
		\\    env:
		\\      VER: 0.2.0
		\\    steps:
		\\      - uses: mlugg/setup-zig@bbbb
		\\        env:
		\\          VER: 0.16.0
		\\        with:
		\\          version: \${{ env.VER }}
		\\
	ok_res = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.16.0" })?
	bad_res = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.1.0" })?
	ok_res.matched and ok_res.issues.is_empty() and bad_res.matched and bad_res.issues.len() == 1
}

## WorkflowEnvPin checks workflow, job and step env blocks and reports drifted values.
expect {
	ok_res = check_wf(sample_workflow, { ..base_rule(WorkflowEnvPin), name: "ROC_RELEASE_VERSION", value: "0.1.0" })?
	bad_res = check_wf(sample_workflow, { ..base_rule(WorkflowEnvPin), name: "JOB_TOOL", value: "0.2.0" })?
	missing = check_wf(sample_workflow, { ..base_rule(WorkflowEnvPin), name: "UNSET_VAR", value: "0.1.0" })?
	ok_res.matched and ok_res.issues.is_empty() and bad_res.matched and bad_res.issues.len() == 1 and !missing.matched
}

## Sequence items indented at the same column as steps: are parsed accurately.
expect {
	yaml =
		\\jobs:
		\\  test:
		\\    steps:
		\\    - uses: mlugg/setup-zig@bbbb
		\\      with:
		\\        version: "0.16.0"
		\\
	res = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "0.16.0" })?
	res.matched and res.issues.is_empty()
}

## Byte spans point directly at the drifted value even after multibyte UTF-8 characters.
expect {
	yaml = "# é🙂\nenv:\n  ROC_RELEASE_VERSION: 0.0.9\n"
	res = check_wf(yaml, { ..base_rule(WorkflowEnvPin), name: "ROC_RELEASE_VERSION", value: "0.1.0" })?
	issue = res.issues.first()?
	slice = Str.from_utf8_lossy(yaml.to_utf8().sublist({ start: issue.start, len: issue.end - issue.start }))
	slice == "0.0.9"
}

## Single-line flow mappings and numeric-looking versions like 1.10 are decoded cleanly by roc-parser Yaml.
expect {
	yaml =
		\\env: { ROC_RELEASE_VERSION: 1.10 }
		\\jobs:
		\\  build:
		\\    steps:
		\\      - uses: mlugg/setup-zig@bbbb
		\\        with: { version: 1.10 }
		\\
	env_res = check_wf(yaml, { ..base_rule(WorkflowEnvPin), name: "ROC_RELEASE_VERSION", value: "1.10" })?
	inp_res = check_wf(yaml, { ..base_rule(WorkflowInputPin), action: "mlugg/setup-zig", input: "version", value: "1.10" })?
	env_res.matched and env_res.issues.is_empty() and inp_res.matched and inp_res.issues.is_empty()
}

## Malformed and unsupported YAML structures fail closed with workflow/incomplete.
expect {
	cases = [
		"env:\n\tROC: 0.1.0\n",
		"env:\n  ROC: \"unterminated\n",
		"env:\n  ROC: 'unterminated\n",
		"env:\n  ROC: 0.1.0\n  ROC: 0.2.0\n",
		"env:\n  <<: *base\n",
		"jobs:\n  a: &job\n    steps: []\n",
		"---\nname: a\n---\nname: b\n",
	]
	cases.all(
		|yaml| match WorkflowPins.parse(yaml.to_utf8()) {
			Err(issue) => issue.rule == "workflow/incomplete"
			Ok(_) => False
		},
	)
}

## Invalid UTF-8 bytes fail closed with workflow/incomplete.
expect match WorkflowPins.parse([0xff, 0xfe]) {
	Err(issue) => issue.rule == "workflow/incomplete"
	Ok(_) => False
}
