import GitHub
import parser.Yaml

## Read-only downstream inventory. A SHA is a shared-code version; tool release
## tags are a separate version scheme. Unknown evidence never becomes current.
DownstreamStatus := [].{
	Reference : { file : Str, target : Str, revision : Str }
	Snapshot : { repository : Str, head : Str, references : List(Reference), problem : Str }
	CompatibilityResult : { message : Str, color : Str, url : Str, date : Str, detail : Str }
	Run : { id : U64, run_attempt : U64, path : Str, referenced_workflows : List({ path : Str, sha : Str }), head_sha : Str, head_branch : Str, event : Str, status : Str, conclusion : Str, updated_at : Str }
	Jobs : { total_count : U64, jobs : List({ id : U64, run_id : U64, run_attempt : U64, head_sha : Str, name : Str, status : Str, conclusion : Str, steps : List({ name : Str, conclusion : Str }) }) }
	Entry : { automation : Snapshot, compatibility : CompatibilityResult }
	compatibility_workflow = "${upstream}/.github/workflows/release-compatibility.yml"

	## Where a repository may also call the shared workflow with latest-nightly,
	## to find compiler bugs. Its runs never decide the compatibility badge.
	upstream_check = ".github/workflows/roc-nightly.yml"

	caller : Snapshot -> Try(Reference, Str)
	caller = |snapshot| {
		if snapshot.problem != "" {
			return Err("incomplete source inventory")
		}
		match snapshot.references.keep_if(|ref| lower(ref.target) == compatibility_workflow and ref.file != upstream_check) {
			[ref] if sha(ref.revision) => Ok(ref)
			[] => Err("adopt shared check")
			_ => Err("review check configuration")
		}
	}

	unknown = |repository, detail| { message: "not verified · investigate", color: "lightgrey", url: "https://github.com/${repository}/actions", date: "", detail }

	## A deliberately restricted caller has exactly one reusable-workflow job,
	## parsed with `roc-parser`'s `Yaml` module. Without origin metadata on
	## individual REST jobs, allowing arbitrary local jobs would let their
	## display names impersonate the shared verdict. Other valid YAML shapes
	## are unknown, never evidence of a compatibility pass.
	caller_job : Str, Reference -> Try(Str, Str)
	caller_job = |source, ref| {
		if source.contains("\t") {
			return Err("unsupported caller indentation")
		}
		tokenized = Yaml.tokenize_str(source)
		if tokenized.status != Complete or !tokenized.diagnostics.is_empty() {
			return Err("caller scalar must finish on one line")
		}
		_ = validate_caller_tokens(tokenized.source, tokenized.tokens)?
		tree = Yaml.parse_str(source, {}).map_err(|_| "unsupported caller YAML")?
		root = match tree {
			Mapping(entries) => entries
			_ => return Err("unsupported caller root")
		}
		if has_duplicate_keys(root) {
			return Err("duplicate caller root")
		}
		for entry in root {
			if !["name", "on", "permissions", "concurrency", "run-name", "jobs"].contains(entry.key) {
				return Err("unsupported caller root")
			}
		}
		jobs_node = match find_yaml_field(root, "jobs") {
			Ok(value) => value
			Err(_) => return Err("missing reusable-workflow caller")
		}
		(job_id, job_value) = match jobs_node {
			Mapping([only]) if identifier(only.key) => (only.key, only.value)
			_ => return Err("caller requires one literal reusable-workflow job")
		}
		job_fields = match job_value {
			Mapping(fields) => fields
			_ => return Err("unsupported caller job field")
		}
		if has_duplicate_keys(job_fields) {
			return Err("duplicate caller job field")
		}
		var $seen_uses = Bool.False
		for field in job_fields {
			if field.key == "uses" {
				match field.value {
					Text(actual) if actual == "${ref.target}@${ref.revision}" => {
						$seen_uses = Bool.True
					}
					_ => return Err("caller workflow revision changed")
				}
			} else if field.key == "with" or field.key == "permissions" {
				match field.value {
					Mapping(entries) => {
						if has_duplicate_keys(entries) {
							return Err("duplicate caller value")
						}
						for sub in entries {
							if !identifier(sub.key) or !is_nonempty_scalar(sub.value) {
								return Err("caller values must be literal single lines")
							}
						}
					}
					Null if field.key == "permissions" => return Err("unsupported caller mapping")
					_ => return Err("unsupported caller mapping")
				}
			} else {
				return Err("unsupported caller job field")
			}
		}
		if $seen_uses {
			Ok(job_id)
		} else {
			Err("missing reusable-workflow caller")
		}
	}

	identifier = |value| value != "" and Str.to_utf8(value).all(|byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '_' or byte == '-')

	## Both immutable caller structure and GitHub's resolved reusable-workflow
	## identity bind display-name verdicts to the only executable job origin.
	coherent_jobs = |ran, jobs| jobs.total_count == jobs.jobs.len() and jobs.jobs.all(|job| job.run_id == ran.id and job.run_attempt == ran.run_attempt and job.head_sha == ran.head_sha) and unique(jobs.jobs.map(|job| job.id.to_str())).len() == jobs.jobs.len()

	## The pinned report job runs only with both selectors empty. Its success
	## distinguishes a latest-pair dispatch from an arbitrary historical probe.
	default_dispatch : Snapshot, Run, Jobs, Str -> Bool
	default_dispatch = |snapshot, ran, jobs, caller_source| {
		if ran.event != "workflow_dispatch" or !coherent_jobs(ran, jobs) {
			return Bool.False
		}
		ref = match caller(snapshot) {
			Ok(value) => value
			Err(_) => return Bool.False
		}
		job_id = match caller_job(caller_source, ref) {
			Ok(value) => value
			Err(_) => return Bool.False
		}
		if ran.path != ref.file or ran.referenced_workflows != [{ path: "${ref.target}@${ref.revision}", sha: ref.revision }] or ran.run_attempt == 0 or !sha(ran.head_sha) {
			return Bool.False
		}
		match jobs.jobs.keep_if(|job| job.name == "${job_id} / Track release compatibility") {
			[job] => job.status == "completed" and job.conclusion == "success"
			_ => Bool.False
		}
	}

	## A scheduled run whose published-example targets and verdict all succeeded
	## still establishes compatibility when only the separate issue-reporting job
	## failed. Manual dispatches keep requiring a successful report job to prove
	## default selectors. The workflow's mutually exclusive test/test-kai jobs
	## leave at most one unselected sibling skipped with its literal matrix name.
	report_only_failure : Run, Jobs, Str -> Bool
	report_only_failure = |ran, jobs, job_id| {
		if ran.event != "schedule" or ran.conclusion != "failure" {
			return Bool.False
		}
		report_name = "${job_id} / Track release compatibility"
		unselected_siblings = [
			Str.concat("${job_id} / Published examples with Kai ($", "{{ matrix.runner }})"),
			Str.concat("${job_id} / Published examples ($", "{{ matrix.runner }})"),
		]
		reports = jobs.jobs.keep_if(|job| job.name == report_name)
		others = jobs.jobs.keep_if(|job| job.name != report_name)
		skipped = others.keep_if(|job| job.status == "completed" and job.conclusion == "skipped")
		active = others.keep_if(|job| !(job.status == "completed" and job.conclusion == "skipped"))
		allowed_skipped = match skipped {
			[] => Bool.True
			[sibling] => unselected_siblings.contains(sibling.name)
			_ => Bool.False
		}
		match reports {
			[report_job] if report_job.status == "completed" and report_job.conclusion == "failure" => {
				allowed_skipped and !active.is_empty() and active.all(|job| job.status == "completed" and job.conclusion == "success")
			}
			_ => Bool.False
		}
	}

	compatibility : Snapshot, Run, Jobs, Str, Str -> CompatibilityResult
	compatibility = |snapshot, ran, jobs, caller_source, cutoff| {
		url = "https://github.com/${snapshot.repository}/actions/runs/${ran.id.to_str()}"
		base = { message: "not verified · inspect run", color: "orange", url, date: short_date(ran.updated_at), detail: "The shared verdict could not establish compatibility." }
		ref = match caller(snapshot) {
			Ok(value) => value
			Err(reason) => return { ..base, detail: reason }
		}
		job_id = match caller_job(caller_source, ref) {
			Ok(value) => value
			Err(reason) => return { ..base, detail: reason }
		}
		resolved = [{ path: "${ref.target}@${ref.revision}", sha: ref.revision }]
		if ran.path != ref.file or ran.referenced_workflows != resolved or ran.run_attempt == 0 or (ran.event != "schedule" and !default_dispatch(snapshot, ran, jobs, caller_source)) or !sha(ran.head_sha) {
			return { ..base, message: "new configuration · rerun check" }
		}
		if ran.status != "completed" {
			return { ..base, message: "running · wait for result", color: "blue" }
		}
		if !coherent_jobs(ran, jobs) {
			return { ..base, detail: "Incomplete job inventory; cannot establish a pass." }
		}
		verdict = match jobs.jobs.keep_if(|job| job.name == "${job_id} / Compatibility verdict") {
			[value] => value
			_ => return base
		}
		did = |name, conclusion| verdict.steps.any(|step| step.name == name and step.conclusion == conclusion)
		if did("Published examples failed", "failure") {
			return { ..base, message: "failed · investigate / patch release", color: "red", detail: "Published examples failed. Inspect target diagnostics; repair incompatibility in a new release." }
		}
		if did("Compatibility evidence incomplete", "failure") {
			return { ..base, message: "not tested · fix setup / rerun", detail: "Inspect missing targets, skipped cases, timeout or prerequisite setup; rerun all jobs." }
		}
		reporting_failed = report_only_failure(ran, jobs, job_id)
		if (ran.conclusion != "success" and !reporting_failed) or verdict.status != "completed" or verdict.conclusion != "success" or !did("Classify target evidence", "success") or !did("All published examples passed", "success") {
			return base
		}
		if cutoff == "" or ran.updated_at == "" or GitHub.sort([ran.updated_at, cutoff]) == [ran.updated_at, cutoff] {
			return { ..base, message: "stale pass · rerun check", detail: "The last pass is at least 48 hours old. Refresh validation before relying on it." }
		}
		detail = if reporting_failed {
			"Every release target passed the shared compatibility gate: each check and build command exited successfully, while the separate Track release compatibility issue-reporting job failed; inspect the run. A warning-only compiler exit fails the gate; diagnostic artifacts preserve compiler output without claiming absence of advisory text."
		} else {
			"Every release target passed the shared compatibility gate: each check and build command exited successfully. A warning-only compiler exit fails the gate; diagnostic artifacts preserve compiler output without claiming absence of advisory text."
		}
		{ ..base, message: "passed · no action", color: "brightgreen", detail }
	}

	short_date = |value| Str.from_utf8_lossy(Str.to_utf8(value).take_first(10))
	compatibility_badge : CompatibilityResult, Str -> Str
	compatibility_badge = |result, checked| Json.to_str({ schemaVersion: 1, label: if (result.date == "") "checked ${short_date(checked)}" else "run ${result.date}", message: result.message, color: result.color, cacheSeconds: 3600 })

	repositories = ["basic-ssg", "plume", "roc-ansi", "roc-blueprint", "roc-docx", "roc-font", "roc-fuzz", "roc-graph-layout", "roc-gui", "roc-pandoc", "roc-parser", "roc-pdf", "roc-platform-template-go", "roc-platform-template-rust", "roc-platform-template-zig", "roc-ray", "roc-signals", "roc-time", "weaver"]
	owner = "lukewilliamboswell"
	upstream = "${owner}/roc-automation"

	sha : Str -> Bool
	sha = |value| Str.to_utf8(value).len() == 40 and Str.to_utf8(value).all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))

	## Only inert workflow and composite-action source is read, never executed.
	source_file : Str -> Bool
	source_file = |path|
		(path.starts_with(".github/workflows/") and (path.ends_with(".yml") or path.ends_with(".yaml"))) or path.ends_with("/action.yml") or path.ends_with("/action.yaml")

	safe_path : Str -> Bool
	safe_path = |path| path != "" and !path.starts_with("/") and Str.split_on(path, "/").all(|part| part != "." and part != ".." and part != "" and Str.to_utf8(part).all(|byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or ['-', '_', '.'].contains(byte)))

	lower = |value| Str.from_utf8_lossy(Str.to_utf8(value).map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte))

	## Incomplete trees and symbolic links cannot establish a complete inventory.
	source_paths : Str -> Try(List(Str), Str)
	source_paths = |source| {
		parsed : Try({ truncated : Bool, tree : List({ path : Str, type : Str, mode : Str }) }, _)
		parsed = Json.parse(source)
		entries = match parsed {
			Ok({ truncated: Bool.False, tree }) => tree.keep_if(|entry| source_file(entry.path))
			_ => return Err("incomplete or unreadable repository tree")
		}
		if entries.all(|entry| entry.type == "blob" and ["100644", "100755"].contains(entry.mode) and safe_path(entry.path)) {
			Ok(entries.map(|entry| entry.path))
		} else {
			Err("unsupported workflow/action path or file type")
		}
	}

	get_args : Str, Str, Str -> List(Str)
	get_args = |path, accept, jq| ["api", "--method", "GET", "-H", "Accept: ${accept}", path].concat(if (jq == "") [] else ["--jq", jq])

	## A deliberately narrow reader of literal block-style uses lines, backed by
	## `roc-parser`'s lossless YAML tokenizer. Unhandled syntax mentioning this
	## repository makes the snapshot unknown, not current.
	references : Str, Str -> Try(List(Reference), Str)
	references = |file, source| {
		tokenized = Yaml.tokenize_str(source)
		tokens = tokenized.tokens
		var $found = []
		var $flow_depth = 0.U64
		var $i = 0.U64
		while $i < tokens.len() {
			match tokens.get($i) {
				Ok(tok) => {
					if tok.kind == FlowMappingStart or tok.kind == FlowSequenceStart {
						$flow_depth = $flow_depth + 1
					} else if (tok.kind == FlowMappingEnd or tok.kind == FlowSequenceEnd) and $flow_depth > 0 {
						$flow_depth = $flow_depth - 1
					} else if tok.kind != Comment and tok.kind != Whitespace and tok.kind != BlockScalarHeader and tok.kind != BlockScalarContent {
						slice = token_slice(tokenized.source, tok)
						if lower(slice).contains("${upstream}/") {
							if $flow_depth > 0 or !is_scalar_value(tok) or !preceded_by_uses_key(tokenized.source, tokens, $i) {
								return Err("unsupported reference syntax in ${file}")
							}
							decoded = decode_scalar(slice, tok.kind).map_err(|_| "unreadable reference in ${file}")?
							match Str.split_last(decoded, "@") {
								Ok({ before, after }) if lower(before).starts_with("${upstream}/") and safe_path(before) and after != "" and !after.contains(" ") and !after.contains("\t") => {
									$found = $found.append({ file, target: before, revision: after })
								}
								_ => return Err("unreadable reference in ${file}")
							}
						}
					}
				}
				Err(_) => {}
			}
			$i = $i + 1
		}
		Ok($found)
	}

	## All direct references must name the exact observed upstream main commit.
	status : Snapshot, Str -> { message : Str, color : Str }
	status = |snapshot, latest| {
		if snapshot.problem != "" or !sha(latest) {
			return { message: "unknown · investigate", color: "lightgrey" }
		}
		refs = snapshot.references.map(|ref| ref.revision)
		if refs.is_empty() {
			return { message: "not adopted · review setup", color: "lightgrey" }
		}
		if !refs.all(sha) {
			return { message: "unpinned · pin full SHA", color: "orange" }
		}
		versions = Str.join_with(unique(refs).map(short), ", ")
		if refs.all(|ref| ref == latest) {
			{ message: "${versions} · matches main", color: "brightgreen" }
		} else {
			{ message: "${versions} · review upgrade", color: "orange" }
		}
	}

	badge : Snapshot, Str, Str -> Str
	badge = |snapshot, latest, checked| {
		result = status(snapshot, latest)
		date = Str.from_utf8_lossy(Str.to_utf8(checked).take_first(10))
		Json.to_str({ schemaVersion: 1, label: "checked ${date}", message: result.message, color: result.color, cacheSeconds: 3600 })
	}

	short : Str -> Str
	short = |value| Str.from_utf8_lossy(Str.to_utf8(value).take_first(7))

	unique : List(Str) -> List(Str)
	unique = |values| values.fold([], |seen, value| if (seen.contains(value)) seen else seen.append(value))

	## Escape every piece of API/source text before putting it in the report.
	html : Str -> Str
	html = |value| value.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;").replace_each("\"", "&quot;").replace_each("'", "&#39;")

	report : List(Entry), Str, Str -> Str
	report = |snapshots, latest, checked| {
		rows = Str.join_with(
			snapshots.map(
				|entry| {
					snapshot = entry.automation
					links = Str.join_with(
						snapshot.references.map(
							|ref| {
								"<li><a href=\"https://github.com/${html(snapshot.repository)}/blob/${html(snapshot.head)}/${html(ref.file)}\">${html(ref.file)}</a>: <code>${html(ref.target)}@${html(ref.revision)}</code></li>"
							},
						),
						"",
					)
					"<tr><td>${html(snapshot.repository)}</td><td><a href=\"${html(entry.compatibility.url)}\">${html(entry.compatibility.message)}</a> ${html(entry.compatibility.date)}<p>${html(entry.compatibility.detail)}</p></td><td>${html(status(snapshot, latest).message)}<p>${html(snapshot.problem)}</p><ul>${links}</ul></td></tr>"
				},
			),
			"\n",
		)
		"<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>Supported downstream status</title><h1>Supported downstream status</h1><p>Checked ${html(checked)} UTC against roc-automation main: <a href=\"https://github.com/${upstream}/commit/${html(latest)}\"><code>${html(latest)}</code></a>.</p><p>Compatibility means the latest eligible scheduled or default-selector manual run passed the central published-release gate on every target. Historical manual probes are excluded. This snapshot marks passes over 48 hours old stale. If the check date is over 48 hours old, investigate Documentation publication before relying on green: static badges retain their last color when publication stops. Legacy updater results are excluded. Open the run for the exact release/compiler pair, per-target raw diagnostics and summary.json. A warning-only compiler exit fails the published-examples gate; a passing result means every check and build command exited successfully, and diagnostic artifacts preserve compiler output and warnings without claiming absence of advisory text. Missing evidence requires investigation, not an assumption of compatibility.</p><p>Automation revisions are direct references in default-branch workflows and composite actions. All SHAs must match the observed main commit, including documentation-only changes. Review upgrades manually; matching main is not a security-compliance claim. Nested dependencies inside pinned shared code are outside this inventory. A newer check timestamp requires a successful Documentation deployment.</p><table><thead><tr><th>Repository</th><th>Published-release compatibility / action</th><th>Automation revision / action</th></tr></thead><tbody>${rows}</tbody></table></html>"
	}
}

token_slice : List(U8), Yaml.Token -> Str
token_slice = |source, tok| Str.from_utf8_lossy(source.sublist({ start: tok.start, len: tok.end - tok.start }))

validate_caller_tokens : List(U8), List(Yaml.Token) -> Try({}, Str)
validate_caller_tokens = |source, tokens| {
	var $i = 0.U64
	while $i < tokens.len() {
		match tokens.get($i) {
			Ok(tok) =>
				match tok.kind {
					Anchor | Alias | Tag | BlockScalarHeader | BlockScalarContent | Directive | DocumentStart | DocumentEnd | ExplicitKey | Invalid =>
						return Err("caller scalar must finish on one line")
					FlowMappingStart => {
						if !next_non_trivia_is(tokens, $i + 1, FlowMappingEnd) {
							return Err("caller scalar must finish on one line")
						}
					}
					FlowSequenceStart => {
						if !next_non_trivia_is(tokens, $i + 1, FlowSequenceEnd) {
							return Err("caller scalar must finish on one line")
						}
					}
					PlainScalar | SingleQuotedScalar | DoubleQuotedScalar => {
						if token_slice(source, tok).contains("\n") {
							return Err("caller scalar must finish on one line")
						}
					}
					_ => {}
				}
			Err(_) => {}
		}
		$i = $i + 1
	}
	Ok({})
}

next_non_trivia_is : List(Yaml.Token), U64, Yaml.TokenKind -> Bool
next_non_trivia_is = |tokens, start, expected| {
	var $i = start
	while $i < tokens.len() {
		match tokens.get($i) {
			Ok(tok) if tok.kind == Whitespace or tok.kind == Comment => {
				$i = $i + 1
			}
			Ok(tok) => return tok.kind == expected
			Err(_) => return Bool.False
		}
	}
	Bool.False
}

find_yaml_field : List({ key : Str, value : Yaml }), Str -> Try(Yaml, [Missing])
find_yaml_field = |entries, wanted|
	entries.find_first(|entry| entry.key == wanted).map_ok(|entry| entry.value).map_err(|_| Missing)

has_duplicate_keys : List({ key : Str, value : Yaml }) -> Bool
has_duplicate_keys = |entries| Set.from_list(entries.map(|entry| entry.key)).len() != entries.len()

is_nonempty_scalar : Yaml -> Bool
is_nonempty_scalar = |value|
	match value {
		Text(s) => s != ""
		Bool(_) | Int(_) | Float(_) => Bool.True
		_ => Bool.False
	}

is_scalar_value : Yaml.Token -> Bool
is_scalar_value = |tok|
	tok.role == Value and (tok.kind == PlainScalar or tok.kind == SingleQuotedScalar or tok.kind == DoubleQuotedScalar)

preceded_by_uses_key : List(U8), List(Yaml.Token), U64 -> Bool
preceded_by_uses_key = |source, tokens, value_index| {
	colon_index = match prev_non_trivia(tokens, value_index) {
		Ok(idx) => idx
		Err(_) => return Bool.False
	}
	is_colon = match tokens.get(colon_index) {
		Ok(tok) => tok.kind == MappingValue
		Err(_) => Bool.False
	}
	if !is_colon {
		return Bool.False
	}
	key_index = match prev_non_trivia(tokens, colon_index) {
		Ok(idx) => idx
		Err(_) => return Bool.False
	}
	match tokens.get(key_index) {
		Ok(tok) if tok.role == Key => decode_scalar(token_slice(source, tok), tok.kind) == Ok("uses")
		_ => Bool.False
	}
}

prev_non_trivia : List(Yaml.Token), U64 -> Try(U64, [None])
prev_non_trivia = |tokens, before| {
	var $i = before
	while $i > 0 {
		$i = $i - 1
		match tokens.get($i) {
			Ok(tok) if tok.kind == Whitespace or tok.kind == Comment => {}
			Ok(_) => return Ok($i)
			Err(_) => return Err(None)
		}
	}
	Err(None)
}

decode_scalar : Str, Yaml.TokenKind -> Try(Str, [Invalid])
decode_scalar = |raw, kind|
	if kind == SingleQuotedScalar or kind == DoubleQuotedScalar {
		match Yaml.parse_str(raw, {}) {
			Ok(Text(decoded)) => Ok(decoded)
			_ => Err(Invalid)
		}
	} else {
		Ok(raw)
	}

current = Str.repeat("a", 40)

older = Str.repeat("b", 40)

sample = { repository: "o/r", head: older, references: [{ file: ".github/workflows/ci.yml", target: "lukewilliamboswell/roc-automation/actions/setup-blueprint", revision: current }], problem: "" }

expect DownstreamStatus.status(sample, current).color == "brightgreen"
expect DownstreamStatus.status({ ..sample, references: sample.references.append({ file: "f", target: "t", revision: older }) }, current).message == "aaaaaaa, bbbbbbb · review upgrade"
expect DownstreamStatus.status({ ..sample, problem: "HTTP 403" }, current).message == "unknown · investigate"
expect DownstreamStatus.status(sample, "").message == "unknown · investigate"
expect DownstreamStatus.status({ ..sample, references: [] }, current).message == "not adopted · review setup"
expect DownstreamStatus.status({ ..sample, references: [{ file: "f", target: "t", revision: "main" }] }, current).message == "unpinned · pin full SHA"
expect !DownstreamStatus.sha("abc1234") and !DownstreamStatus.sha(Str.repeat("g", 40))
expect DownstreamStatus.references("ci.yml", "# uses: lukewilliamboswell/roc-automation/a@main\n- uses: 'lukewilliamboswell/roc-automation/actions/setup-blueprint@${current}' # reviewed\r\n") == Ok([{ file: "ci.yml", target: "lukewilliamboswell/roc-automation/actions/setup-blueprint", revision: current }])
expect DownstreamStatus.references("f", "uses: actions/checkout@abc # lukewilliamboswell/roc-automation/a@main") == Ok([])
expect DownstreamStatus.references("f", "- {uses: lukewilliamboswell/roc-automation/a@main}").is_err()
expect DownstreamStatus.references("f", "uses: lukewilliamboswell/roc-automation/a").is_err()
expect DownstreamStatus.references("f", Str.concat("uses: lukewilliamboswell/roc-automation/a@$", "{{ inputs.ref }}")).is_err()
expect !DownstreamStatus.safe_path("../secret") and !DownstreamStatus.safe_path("a?ref=main") and !DownstreamStatus.safe_path("a//b")
expect DownstreamStatus.source_file(".github/workflows/ci.yaml") and DownstreamStatus.source_file("actions/test/action.yml") and !DownstreamStatus.source_file("src/main.roc")
expect DownstreamStatus.html("<script>&\"'") == "&lt;script&gt;&amp;&quot;&#39;"
expect DownstreamStatus.badge(sample, current, "2026-10-21").contains("2026-10-21")
expect DownstreamStatus.source_paths("{\"truncated\":true,\"tree\":[]}").is_err()
expect DownstreamStatus.source_paths("{\"tree\":[]}").is_err()
expect DownstreamStatus.source_paths("not JSON").is_err()
expect DownstreamStatus.source_paths("{\"truncated\":false,\"tree\":[]}") == Ok([])
expect DownstreamStatus.source_paths("{\"truncated\":false,\"tree\":[{\"path\":\".github/workflows/ci.yml\",\"type\":\"blob\",\"mode\":\"120000\"}]}").is_err()
expect DownstreamStatus.references("f", "uses: LukeWilliamBoswell/roc-automation/actions/setup-blueprint@${current}").is_ok()
expect DownstreamStatus.get_args("repos/o/r", "application/json", "") == ["api", "--method", "GET", "-H", "Accept: application/json", "repos/o/r"]
expect DownstreamStatus.get_args("repos/o/r", "application/json", ".sha") == ["api", "--method", "GET", "-H", "Accept: application/json", "repos/o/r", "--jq", ".sha"]

release_ref = { file: ".github/workflows/compatibility.yml", target: DownstreamStatus.compatibility_workflow, revision: current }

monitored = { ..sample, references: [release_ref] }

ran = { id: 1, run_attempt: 1, path: release_ref.file, referenced_workflows: [{ path: "${release_ref.target}@${current}", sha: current }], head_sha: older, head_branch: "main", event: "schedule", status: "completed", conclusion: "success", updated_at: "2026-10-21T09:00:00Z" }

verdict = { id: 10, run_id: 1, run_attempt: 1, head_sha: older, name: "compatibility / Compatibility verdict", status: "completed", conclusion: "success", steps: [{ name: "Classify target evidence", conclusion: "success" }, { name: "All published examples passed", conclusion: "success" }] }

jobs = { total_count: 1, jobs: [verdict] }

upstream_ref = { ..release_ref, file: DownstreamStatus.upstream_check }

expect DownstreamStatus.caller({ ..monitored, references: [release_ref, upstream_ref] }) == Ok(release_ref)
expect DownstreamStatus.caller({ ..monitored, references: [upstream_ref] }) == Err("adopt shared check")
expect DownstreamStatus.caller({ ..monitored, references: [release_ref, { ..release_ref, file: ".github/workflows/other.yml" }] }) == Err("review check configuration")

caller_source = "name: Release compatibility\non:\n  schedule:\n    - cron: '0 0 * * *'\npermissions: {}\njobs:\n  compatibility:\n    permissions:\n      contents: read\n      issues: write\n    uses: ${DownstreamStatus.compatibility_workflow}@${current}\n    with:\n      runners: '[\"ubuntu-24.04\"]'"

cutoff = "2026-10-19T09:00:00Z"

expect DownstreamStatus.compatibility(monitored, ran, jobs, caller_source, cutoff).color == "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, updated_at: "2026-10-18T09:00:00Z" }, jobs, caller_source, cutoff).message == "stale pass · rerun check"
expect DownstreamStatus.compatibility(monitored, ran, jobs, caller_source, "").color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, jobs, caller_source.replace_each(current, older), cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, total_count: 2 }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { total_count: 0, jobs: [] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, conclusion: "failure" }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, status: "in_progress" }, jobs, caller_source, cutoff).color == "blue"
expect DownstreamStatus.compatibility(monitored, { ..ran, event: "workflow_dispatch" }, jobs, caller_source, cutoff).color != "brightgreen"

manual = { ..ran, event: "workflow_dispatch" }

tracking = { ..verdict, id: 11, name: "compatibility / Track release compatibility", steps: [] }

manual_jobs = { total_count: 2, jobs: [verdict, tracking] }

expect DownstreamStatus.compatibility(monitored, manual, manual_jobs, caller_source, cutoff).color == "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..manual, updated_at: "2026-10-18T09:00:00Z" }, manual_jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, total_count: 3 }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { total_count: 3, jobs: [verdict, tracking, { ..tracking, id: 12 }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, conclusion: "skipped" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, conclusion: "failure" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, status: "in_progress" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, run_attempt: 2 }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, run_id: 2 }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, head_sha: current }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, { ..manual_jobs, jobs: [verdict, { ..tracking, name: "local / Track release compatibility" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..manual, referenced_workflows: [] }, manual_jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, manual, manual_jobs, heredoc, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..manual, event: "push" }, manual_jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..manual, conclusion: "failure" }, { ..manual_jobs, jobs: [{ ..verdict, conclusion: "failure", steps: [{ name: "Published examples failed", conclusion: "failure" }] }, tracking] }, caller_source, cutoff).color == "red"

expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, steps: [] }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, steps: [{ name: "Published examples failed", conclusion: "failure" }] }] }, caller_source, cutoff).color == "red"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, steps: [{ name: "Compatibility evidence incomplete", conclusion: "failure" }] }] }, caller_source, cutoff).message == "not tested · fix setup / rerun"
expect DownstreamStatus.caller(sample).is_err()

## Origin regressions: local display names and source text are not execution.
expect DownstreamStatus.caller_job(caller_source, release_ref) == Ok("compatibility")
expect DownstreamStatus.caller_job(caller_source.replace_each("@${current}\n", "@${current} # reviewed pin\n"), release_ref) == Ok("compatibility")
expect DownstreamStatus.caller_job(caller_source.replace_each("@${current}\n", "@${current}   # reviewed pin\n"), release_ref) == Ok("compatibility")
expect DownstreamStatus.caller_job(caller_source.replace_each("${release_ref.target}@${current}", "'${release_ref.target}@${current}' # reviewed pin"), release_ref) == Ok("compatibility")
expect DownstreamStatus.caller_job(caller_source.replace_each("${release_ref.target}@${current}", "\"${release_ref.target}@${current}\" # reviewed pin"), release_ref) == Ok("compatibility")
expect DownstreamStatus.caller_job(caller_source.replace_each("@${current}\n", "@${current}#suffix\n"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("${release_ref.target}@${current}", "\"${release_ref.target}@${current} # inside literal\""), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("    uses:", "    if: false\n    uses:"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("    uses:", "    name: forged\n    uses:"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("    uses:", "    runs-on: ubuntu-24.04\n    uses:"), release_ref).is_err()
expect DownstreamStatus.caller_job("uses: ${release_ref.target}@${current}", release_ref).is_err()
expect DownstreamStatus.caller_job("# uses: ${release_ref.target}@${current}", release_ref).is_err()
expect DownstreamStatus.caller_job("examples:\n  uses: ${release_ref.target}@${current}", release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("jobs:", "jobs: &jobs"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("  compatibility:", "  compatibility: &compatibility"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("  compatibility:", "  compatibility:\n    <<: *spoof"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.concat("\n  local:\n    name: compatibility / Compatibility verdict\n    runs-on: ubuntu-24.04"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.concat("\njobs:\n  local:\n    uses: ${release_ref.target}@${current}"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("    uses:", "    uses: ${release_ref.target}@${current}\n    uses:"), release_ref).is_err()

heredoc = "name: Local workflow\non:\n  schedule:\n    - cron: '0 0 * * *'\njobs:\n  local:\n    name: Compatibility verdict\n    runs-on: ubuntu-24.04\n    steps:\n      - name: Classify target evidence\n        run: |\n          cat <<'NOTE'\n          uses: ${release_ref.target}@${current}\n          NOTE\n      - name: All published examples passed\n        run: echo ok"

expect DownstreamStatus.references(release_ref.file, heredoc) == Ok([])
expect DownstreamStatus.caller_job(heredoc, release_ref).is_err()
expect DownstreamStatus.compatibility(monitored, ran, jobs, heredoc, cutoff).color != "brightgreen"
expect DownstreamStatus.references("action.yml", "runs:\n  steps:\n    - run: >-\n        uses: ${release_ref.target}@${current}\n    - uses: ${release_ref.target}@${current}") == Ok([{ ..release_ref, file: "action.yml" }])
expect DownstreamStatus.compatibility(monitored, { ..ran, referenced_workflows: [] }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, referenced_workflows: [{ path: "${release_ref.target}@${current}", sha: older }] }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, referenced_workflows: [{ path: "${release_ref.target}@main", sha: current }] }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, referenced_workflows: ran.referenced_workflows.concat(ran.referenced_workflows) }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, path: ".github/workflows/other.yml" }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..ran, run_attempt: 2 }, jobs, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, run_id: 2 }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, head_sha: current }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, name: "Compatibility verdict" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, name: "other / Compatibility verdict" }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { total_count: 2, jobs: [verdict, verdict] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { total_count: 2, jobs: [verdict, { ..verdict, id: 11 }] }, caller_source, cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, ran, { ..jobs, jobs: [{ ..verdict, status: "completed", conclusion: "skipped", steps: [] }] }, caller_source, cutoff).color != "brightgreen"

expect DownstreamStatus.caller_job("run-name: |\n  jobs:\n    forged:\n      uses: ${release_ref.target}@${current}\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("run-name: >-\n  jobs:\n    forged:\n      uses: ${release_ref.target}@${current}\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("run-name: \"multiline\njobs:\n  forged:\n    uses: ${release_ref.target}@${current}\npermissions: \"\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("permissions: {}", "permissions: *aliased"), release_ref).is_err()
expect DownstreamStatus.references("f", "run-name: |\n  uses: ${release_ref.target}@${current}") == Ok([])
expect DownstreamStatus.references("f", "run: &command |-\n  uses: ${release_ref.target}@${current}") == Ok([])
expect DownstreamStatus.references("f", "run: |2- # literal example\n  uses: ${release_ref.target}@${current}") == Ok([])

expect DownstreamStatus.compatibility({ ..monitored, problem: "incomplete tree" }, ran, jobs, caller_source, cutoff).color != "brightgreen"

## Every scalar must terminate before indentation can be trusted, including
## scalar fields in on/permissions/concurrency and escaped quote endings.
expect DownstreamStatus.caller_job(caller_source.replace_each("      runners:", "      setup-command: \"[]\nrun-name: hidden\n      end: value\"\n    if: false\n      runners:"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("      runners:", "      setup-command: \"[]\\\"\nrun-name: hidden\n      end: value\"\n    if: false\n      runners:"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("      runners:", "      setup-command: '[]''\nrun-name: hidden\n      end: value'\n    if: false\n      runners:"), release_ref).is_err()
expect DownstreamStatus.caller_job(caller_source.replace_each("      runners:", "      setup-command: [\nrun-name: hidden\n      end: value]\n    if: false\n      runners:"), release_ref).is_err()
expect DownstreamStatus.caller_job("on:\n  workflow_dispatch:\n    inputs:\n      ref:\n        default: \"continued\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("concurrency:\n  group: \"continued\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("permissions:\n  contents: \"continued\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("on:\n  workflow_dispatch:\n    inputs:\n      ref:\n        options:\n          - 'https://continued\n${caller_source}", release_ref).is_err()
expect DownstreamStatus.caller_job("on:\n  workflow_dispatch:\n    inputs:\n      ref:\n        \"quoted:key\": \"continued\n${caller_source}", release_ref).is_err()

## Scheduled reporting-only failures preserve verified compatibility verdicts (#164).
select_job = { ..verdict, id: 8, name: "compatibility / Select one release and compiler", steps: [] }

target_job = { ..verdict, id: 9, name: "compatibility / Published examples (ubuntu-24.04)", steps: [] }

failed_tracking = { ..tracking, conclusion: "failure" }

scheduled_report_failure_run = { ..ran, conclusion: "failure" }

scheduled_report_failure_jobs = { total_count: 4, jobs: [select_job, target_job, verdict, failed_tracking] }

scheduled_report_failure_result = DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, scheduled_report_failure_jobs, caller_source, cutoff)

expect scheduled_report_failure_result.color == "brightgreen"
expect scheduled_report_failure_result.message == "passed · no action"
expect scheduled_report_failure_result.detail.contains("Track release compatibility")
expect scheduled_report_failure_result.detail.contains("inspect the run")
expect !scheduled_report_failure_result.detail.contains("nonfatal")

expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, conclusion: "failure" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, conclusion: "skipped" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [{ ..select_job, conclusion: "skipped" }, target_job, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"

skipped_kai_sibling = { ..target_job, id: 13, name: Str.concat("compatibility / Published examples with Kai ($", "{{ matrix.runner }})"), conclusion: "skipped" }

skipped_non_kai_sibling = { ..target_job, id: 14, name: Str.concat("compatibility / Published examples ($", "{{ matrix.runner }})"), conclusion: "skipped" }

kai_target_job = { ..target_job, id: 15, name: "compatibility / Published examples with Kai (ubuntu-24.04)" }

expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: [select_job, target_job, skipped_kai_sibling, verdict, failed_tracking] }, caller_source, cutoff).color == "brightgreen"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: [select_job, kai_target_job, skipped_non_kai_sibling, verdict, failed_tracking] }, caller_source, cutoff).color == "brightgreen"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: [select_job, skipped_non_kai_sibling, skipped_kai_sibling, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: [select_job, target_job, { ..skipped_kai_sibling, name: Str.concat("other / Published examples with Kai ($", "{{ matrix.runner }})") }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: [select_job, target_job, { ..skipped_kai_sibling, status: "in_progress" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, conclusion: "cancelled" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, conclusion: "timed_out" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, conclusion: "neutral" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, { ..target_job, status: "in_progress" }, verdict, failed_tracking] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: scheduled_report_failure_jobs.jobs }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 5, jobs: scheduled_report_failure_jobs.jobs.append({ ..failed_tracking, id: 12 }) }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, target_job, verdict, { ..failed_tracking, name: "other / Track release compatibility" }] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, target_job, verdict, { ..failed_tracking, conclusion: "cancelled" }] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, target_job, verdict, { ..failed_tracking, status: "in_progress" }] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, { ..ran, conclusion: "cancelled" }, scheduled_report_failure_jobs, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 3, jobs: [select_job, target_job, verdict] }, caller_source, cutoff).message == "not verified · inspect run"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, scheduled_report_failure_jobs, caller_source.replace_each(current, older), cutoff).color != "brightgreen"
expect DownstreamStatus.compatibility(monitored, { ..scheduled_report_failure_run, referenced_workflows: [] }, scheduled_report_failure_jobs, caller_source, cutoff).message == "new configuration · rerun check"
expect DownstreamStatus.compatibility(monitored, { ..scheduled_report_failure_run, updated_at: "2026-10-18T09:00:00Z" }, scheduled_report_failure_jobs, caller_source, cutoff).message == "stale pass · rerun check"
expect DownstreamStatus.compatibility(monitored, scheduled_report_failure_run, { total_count: 4, jobs: [select_job, target_job, { ..verdict, conclusion: "failure", steps: [{ name: "Published examples failed", conclusion: "failure" }] }, failed_tracking] }, caller_source, cutoff).color == "red"
expect DownstreamStatus.compatibility(monitored, { ..manual, conclusion: "failure" }, scheduled_report_failure_jobs, caller_source, cutoff).color != "brightgreen"

## Passing details and HTML report accurately describe warning-only exits (#166).
fresh_pass_result = DownstreamStatus.compatibility(monitored, ran, jobs, caller_source, cutoff)

expect !fresh_pass_result.detail.contains("nonfatal")
expect fresh_pass_result.detail.contains("warning-only compiler exit fails the gate")
expect fresh_pass_result.detail.contains("diagnostic artifacts preserve compiler output")

rendered_report = DownstreamStatus.report([{ automation: monitored, compatibility: fresh_pass_result }], current, "2026-10-21T09:00Z")

expect !rendered_report.contains("nonfatal")
expect rendered_report.contains("warning-only compiler exit fails the published-examples gate")
expect rendered_report.contains("diagnostic artifacts preserve compiler output and warnings")
