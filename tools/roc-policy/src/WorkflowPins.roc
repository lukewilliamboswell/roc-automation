import PolicyPlan
import parser.Yaml

## GitHub Actions workflow pin checker backed by `roc-parser`'s `Yaml` module.
WorkflowPins :: [].{
	Issue : { rule : Str, message : Str, start : U64, end : U64 }
	Entry : { key : Str, value : Str, start : U64, end : U64 }
	UsesRef : { raw : Str, action : Str, ref : Str, start : U64, end : U64 }
	Step : { uses : [Uses(UsesRef), NoUses], with_entries : List(Entry), env_entries : List(Entry) }
	Job : { name : Str, uses : [Uses(UsesRef), NoUses], with_entries : List(Entry), env_entries : List(Entry), steps : List(Step) }
	Workflow : { env_entries : List(Entry), jobs : List(Job) }
	CheckResult : { matched : Bool, issues : List(Issue) }

	## Parse one GitHub Actions workflow YAML file using `roc-parser`'s `Yaml`
	## parser and lossless tokenizer. Invalid or unsupported YAML fails closed
	## with `workflow/incomplete`.
	parse : List(U8) -> Try(Workflow, Issue)
	parse = |source| {
		text = match Str.from_utf8(source) {
			Ok(decoded) => decoded
			Err(_) => return Err({ rule: "workflow/incomplete", message: "workflow file is not valid UTF-8", start: 0, end: source.len() })
		}
		tree = match Yaml.parse_str(text, {}) {
			Ok(value) => value
			Err(InvalidYaml(error)) => {
				at = error_offset(source, error.location)
				return Err({ rule: "workflow/incomplete", message: "invalid or unsupported workflow YAML: ${Str.inspect(error.problem)}", start: at, end: at })
			}
		}
		spans = extract_value_spans(source, Yaml.tokenize_bytes(source))
		var $used_spans = []

		root_entries = match tree {
			Null => []
			Mapping(entries) => entries
			_ => return Err({ rule: "workflow/incomplete", message: "workflow root must be a YAML mapping", start: 0, end: 0 })
		}

		(env_entries, used_after_env) = match find_field(root_entries, "env") {
			Missing => ([], $used_spans)
			Found(node) => parse_scalar_map(source, node, "env", spans, $used_spans)?
		}
		$used_spans = used_after_env

		var $jobs = []
		match find_field(root_entries, "jobs") {
			Missing => {}
			Found(Null) => {}
			Found(Mapping(job_entries)) => {
				for job_entry in job_entries {
					job_fields = match job_entry.value {
						Null => []
						Mapping(fields) => fields
						_ => return Err({ rule: "workflow/incomplete", message: "job ${job_entry.key} must be a YAML mapping", start: 0, end: 0 })
					}
					(job_uses, used1) = parse_uses_field(source, job_fields, spans, $used_spans)?
					$used_spans = used1

					(job_with, used2) = match find_field(job_fields, "with") {
						Missing => ([], $used_spans)
						Found(node) => parse_scalar_map(source, node, "with", spans, $used_spans)?
					}
					$used_spans = used2

					(job_env, used3) = match find_field(job_fields, "env") {
						Missing => ([], $used_spans)
						Found(node) => parse_scalar_map(source, node, "env", spans, $used_spans)?
					}
					$used_spans = used3

					var $steps = []
					match find_field(job_fields, "steps") {
						Missing => {}
						Found(Null) => {}
						Found(Sequence(step_nodes)) => {
							for step_node in step_nodes {
								step_fields = match step_node {
									Null => []
									Mapping(fields) => fields
									_ => return Err({ rule: "workflow/incomplete", message: "workflow step must be a YAML mapping", start: 0, end: 0 })
								}
								(step_uses, s_used1) = parse_uses_field(source, step_fields, spans, $used_spans)?
								$used_spans = s_used1

								(step_with, s_used2) = match find_field(step_fields, "with") {
									Missing => ([], $used_spans)
									Found(node) => parse_scalar_map(source, node, "with", spans, $used_spans)?
								}
								$used_spans = s_used2

								(step_env, s_used3) = match find_field(step_fields, "env") {
									Missing => ([], $used_spans)
									Found(node) => parse_scalar_map(source, node, "env", spans, $used_spans)?
								}
								$used_spans = s_used3

								$steps = $steps.append({ uses: step_uses, with_entries: step_with, env_entries: step_env })
							}
						}
						Found(_) => return Err({ rule: "workflow/incomplete", message: "job ${job_entry.key} steps must be a YAML sequence", start: 0, end: 0 })
					}

					$jobs = $jobs.append({
						name: job_entry.key,
						uses: job_uses,
						with_entries: job_with,
						env_entries: job_env,
						steps: $steps,
					})
				}
			}
			Found(_) => return Err({ rule: "workflow/incomplete", message: "workflow jobs must be a YAML mapping", start: 0, end: 0 })
		}

		Ok({ env_entries, jobs: $jobs })
	}

	## Check one workflow pin rule against a parsed workflow file.
	## `matched` is True only when the workflow contained at least one relevant
	## `uses:` reference or `env:` key, preventing vacuous passes.
	check_rule : Workflow, PolicyPlan.Rule -> CheckResult
	check_rule = |workflow, rule| {
		match rule.kind {
			WorkflowActionPin => check_action_pin(workflow, rule.action, rule.value)
			WorkflowInputPin => check_input_pin(workflow, rule.action, rule.input, rule.value, rule.require_present)
			WorkflowEnvPin => check_env_pin(workflow, rule.name, rule.value)
			_ => { matched: False, issues: [] }
		}
	}

	## True when a rule kind operates on GitHub Actions workflow YAML files.
	is_workflow_rule : PolicyPlan.RuleKind -> Bool
	is_workflow_rule = |kind| match kind {
		WorkflowActionPin | WorkflowInputPin | WorkflowEnvPin => True
		_ => False
	}
}

ValueSpan : { key : Str, value : Str, raw : Str, start : U64, end : U64 }

find_field : List({ key : Str, value : Yaml }), Str -> [Found(Yaml), Missing]
find_field = |entries, key| {
	for entry in entries {
		if entry.key == key {
			return Found(entry.value)
		}
	}
	Missing
}

parse_uses_field : List(U8), List({ key : Str, value : Yaml }), List(ValueSpan), List(U64) -> Try(([Uses(WorkflowPins.UsesRef), NoUses], List(U64)), WorkflowPins.Issue)
parse_uses_field = |source, fields, spans, used| match find_field(fields, "uses") {
	Missing => Ok((NoUses, used))
	Found(Text(raw)) => {
		(span, next_used) = claim_span("uses", raw, spans, used)
		Ok((Uses(parse_uses_ref(raw, span.start, span.end)), next_used))
	}
	Found(other) => {
		_ = source
		Err({ rule: "workflow/incomplete", message: "workflow uses must be a string, found ${Yaml.to_inspect(other)}", start: 0, end: 0 })
	}
}

parse_scalar_map : List(U8), Yaml, Str, List(ValueSpan), List(U64) -> Try((List(WorkflowPins.Entry), List(U64)), WorkflowPins.Issue)
parse_scalar_map = |source, node, label, spans, used| match node {
	Null => Ok(([], used))
	Mapping(entries) => {
		var $out = []
		var $next_used = used
		for entry in entries {
			match entry.value {
				Text(text) => {
					(span, claimed) = claim_span(entry.key, text, spans, $next_used)
					$next_used = claimed
					$out = $out.append({ key: entry.key, value: text, start: span.start, end: span.end })
				}
				Null => {
					(span, claimed) = claim_span(entry.key, "", spans, $next_used)
					$next_used = claimed
					$out = $out.append({ key: entry.key, value: "", start: span.start, end: span.end })
				}
				Bool(_) | Int(_) | Float(_) => {
					# Retain the authored source text for numeric and boolean scalars
					# (e.g. `1.10` stays `"1.10"`, `false` stays `"false"`).
					(span, raw_text, claimed) = claim_raw_span(source, entry.key, spans, $next_used)
					$next_used = claimed
					$out = $out.append({ key: entry.key, value: raw_text, start: span.start, end: span.end })
				}
				other => {
					return Err({ rule: "workflow/incomplete", message: "workflow ${label}.${entry.key} must be a scalar, found ${Yaml.to_inspect(other)}", start: 0, end: 0 })
				}
			}
		}
		Ok(($out, $next_used))
	}
	_ => Err({ rule: "workflow/incomplete", message: "workflow ${label} must be a YAML mapping", start: 0, end: 0 })
}

check_action_pin : WorkflowPins.Workflow, Str, Str -> WorkflowPins.CheckResult
check_action_pin = |workflow, expected_action, expected_ref| {
	var $matched = False
	var $issues = []
	for job in workflow.jobs {
		match job.uses {
			Uses(ref) => {
				if action_matches(expected_action, ref.action) {
					$matched = True
					if ref.ref != expected_ref {
						$issues = $issues.append({
							rule: "workflow/action-pin",
							message: "expected ${ref.action}@${expected_ref}, found ${ref.raw}",
							start: ref.start,
							end: ref.end,
						})
					}
				}
			}
			NoUses => {}
		}
		for step in job.steps {
			match step.uses {
				Uses(ref) => {
					if action_matches(expected_action, ref.action) {
						$matched = True
						if ref.ref != expected_ref {
							$issues = $issues.append({
								rule: "workflow/action-pin",
								message: "expected ${ref.action}@${expected_ref}, found ${ref.raw}",
								start: ref.start,
								end: ref.end,
							})
						}
					}
				}
				NoUses => {}
			}
		}
	}
	{ matched: $matched, issues: $issues }
}

check_input_pin : WorkflowPins.Workflow, Str, Str, Str, Bool -> WorkflowPins.CheckResult
check_input_pin = |workflow, expected_action, input_key, expected_value, require_present| {
	var $matched = False
	var $issues = []
	for job in workflow.jobs {
		match job.uses {
			Uses(ref) => {
				if action_matches(expected_action, ref.action) {
					result = check_with_entries(ref, job.with_entries, workflow.env_entries, job.env_entries, [], input_key, expected_value, require_present)
					if result.matched {
						$matched = True
					}
					$issues = $issues.concat(result.issues)
				}
			}
			NoUses => {}
		}
		for step in job.steps {
			match step.uses {
				Uses(ref) => {
					if action_matches(expected_action, ref.action) {
						result = check_with_entries(ref, step.with_entries, workflow.env_entries, job.env_entries, step.env_entries, input_key, expected_value, require_present)
						if result.matched {
							$matched = True
						}
						$issues = $issues.concat(result.issues)
					}
				}
				NoUses => {}
			}
		}
	}
	{ matched: $matched, issues: $issues }
}

check_with_entries : WorkflowPins.UsesRef, List(WorkflowPins.Entry), List(WorkflowPins.Entry), List(WorkflowPins.Entry), List(WorkflowPins.Entry), Str, Str, Bool -> WorkflowPins.CheckResult
check_with_entries = |ref, with_entries, workflow_env, job_env, step_env, input_key, expected_value, require_present| {
	matching = with_entries.keep_if(|entry| entry.key == input_key)
	if matching.is_empty() {
		if require_present {
			{
				matched: True,
				issues: [
					{
						rule: "workflow/input-pin",
						message: "${ref.action} is missing required input with.${input_key}: ${Str.inspect(expected_value)}",
						start: ref.start,
						end: ref.end,
					},
				],
			}
		} else {
			{ matched: False, issues: [] }
		}
	} else {
		var $issues = []
		for entry in matching {
			resolved = resolve_env_expression(entry.value, workflow_env, job_env, step_env)
			if resolved != expected_value {
				detail = if (resolved == entry.value) Str.inspect(entry.value) else "${Str.inspect(entry.value)} (resolved to ${Str.inspect(resolved)})"
				$issues = $issues.append({
					rule: "workflow/input-pin",
					message: "expected ${ref.action} with.${input_key} to be ${Str.inspect(expected_value)}, found ${detail}",
					start: entry.start,
					end: entry.end,
				})
			}
		}
		{ matched: True, issues: $issues }
	}
}

check_env_pin : WorkflowPins.Workflow, Str, Str -> WorkflowPins.CheckResult
check_env_pin = |workflow, env_key, expected_value| {
	var $matched = False
	var $issues = []
	for entry in workflow.env_entries {
		if entry.key == env_key {
			$matched = True
			if entry.value != expected_value {
				$issues = $issues.append({
					rule: "workflow/env-pin",
					message: "expected env.${env_key} to be ${Str.inspect(expected_value)}, found ${Str.inspect(entry.value)}",
					start: entry.start,
					end: entry.end,
				})
			}
		}
	}
	for job in workflow.jobs {
		for entry in job.env_entries {
			if entry.key == env_key {
				$matched = True
				if entry.value != expected_value {
					$issues = $issues.append({
						rule: "workflow/env-pin",
						message: "expected env.${env_key} to be ${Str.inspect(expected_value)}, found ${Str.inspect(entry.value)}",
						start: entry.start,
						end: entry.end,
					})
				}
			}
		}
		for step in job.steps {
			for entry in step.env_entries {
				if entry.key == env_key {
					$matched = True
					if entry.value != expected_value {
						$issues = $issues.append({
							rule: "workflow/env-pin",
							message: "expected env.${env_key} to be ${Str.inspect(expected_value)}, found ${Str.inspect(entry.value)}",
							start: entry.start,
							end: entry.end,
						})
					}
				}
			}
		}
	}
	{ matched: $matched, issues: $issues }
}

action_matches : Str, Str -> Bool
action_matches = |expected, actual| actual == expected or actual.starts_with("${expected}/")

resolve_env_expression : Str, List(WorkflowPins.Entry), List(WorkflowPins.Entry), List(WorkflowPins.Entry) -> Str
resolve_env_expression = |value, workflow_env, job_env, step_env| {
	trimmed = value.trim()
	if trimmed.starts_with("\${{") and trimmed.ends_with("}}") {
		inner = Str.from_utf8_lossy(trimmed.to_utf8().drop_first(3).drop_last(2)).trim()
		if inner.starts_with("env.") {
			key = Str.from_utf8_lossy(inner.to_utf8().drop_first(4))
			if !key.is_empty() and key.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_' or b == '-') {
				match lookup_env(step_env, key) {
					Found(found) => return found
					NotFound => {}
				}
				match lookup_env(job_env, key) {
					Found(found) => return found
					NotFound => {}
				}
				match lookup_env(workflow_env, key) {
					Found(found) => return found
					NotFound => {}
				}
			}
		}
	}
	value
}

lookup_env : List(WorkflowPins.Entry), Str -> [Found(Str), NotFound]
lookup_env = |entries, key| {
	var $result = NotFound
	for entry in entries {
		if entry.key == key {
			$result = Found(entry.value)
		}
	}
	$result
}

extract_value_spans : List(U8), Yaml.Tokenized -> List(ValueSpan)
extract_value_spans = |source, tokenized| {
	tokens = tokenized.tokens
	var $out = []
	var $i = 0.U64
	while $i < tokens.len() {
		match tokens.get($i) {
			Ok(tok) if tok.role == Key => {
				key_text = decode_token_scalar(source, tok)
				var $j = $i + 1
				while $j < tokens.len() and is_trivia(tokens.get($j)) {
					$j = $j + 1
				}
				if is_mapping_value(tokens.get($j)) {
					$j = $j + 1
					while $j < tokens.len() and is_trivia(tokens.get($j)) {
						$j = $j + 1
					}
					match tokens.get($j) {
						Ok(val_tok) if val_tok.role == Value => {
							raw_text = slice_utf8(source, val_tok.start, val_tok.end)
							val_text = decode_token_scalar(source, val_tok)
							$out = $out.append({ key: key_text, value: val_text, raw: raw_text, start: val_tok.start, end: val_tok.end })
						}
						_ => {
							$out = $out.append({ key: key_text, value: "", raw: "", start: tok.start, end: tok.end })
						}
					}
				}
			}
			_ => {}
		}
		$i = $i + 1
	}
	$out
}

is_trivia : Try(Yaml.Token, _) -> Bool
is_trivia = |maybe_tok| match maybe_tok {
	Ok(tok) => tok.kind == Whitespace or tok.kind == Comment
	Err(_) => False
}

is_mapping_value : Try(Yaml.Token, _) -> Bool
is_mapping_value = |maybe_tok| match maybe_tok {
	Ok(tok) => tok.kind == MappingValue
	Err(_) => False
}

slice_utf8 : List(U8), U64, U64 -> Str
slice_utf8 = |source, start, end| Str.from_utf8_lossy(source.sublist({ start, len: end - start }))

decode_token_scalar : List(U8), Yaml.Token -> Str
decode_token_scalar = |source, tok| {
	raw = slice_utf8(source, tok.start, tok.end)
	if tok.kind == SingleQuotedScalar or tok.kind == DoubleQuotedScalar {
		match Yaml.parse_str(raw, {}) {
			Ok(Text(decoded)) => decoded
			_ => raw
		}
	} else {
		raw
	}
}

claim_span : Str, Str, List(ValueSpan), List(U64) -> ({ start : U64, end : U64 }, List(U64))
claim_span = |key, value, spans, used| {
	var $i = 0.U64
	while $i < spans.len() {
		if !used.contains($i) {
			match spans.get($i) {
				Ok(item) if item.key == key and item.value == value => {
					return ({ start: item.start, end: item.end }, used.append($i))
				}
				_ => {}
			}
		}
		$i = $i + 1
	}
	var $j = 0.U64
	while $j < spans.len() {
		if !used.contains($j) {
			match spans.get($j) {
				Ok(item) if item.key == key => {
					return ({ start: item.start, end: item.end }, used.append($j))
				}
				_ => {}
			}
		}
		$j = $j + 1
	}
	({ start: 0, end: 0 }, used)
}

claim_raw_span : List(U8), Str, List(ValueSpan), List(U64) -> ({ start : U64, end : U64 }, Str, List(U64))
claim_raw_span = |_source, key, spans, used| {
	var $i = 0.U64
	while $i < spans.len() {
		if !used.contains($i) {
			match spans.get($i) {
				Ok(item) if item.key == key => {
					return ({ start: item.start, end: item.end }, item.raw, used.append($i))
				}
				_ => {}
			}
		}
		$i = $i + 1
	}
	({ start: 0, end: 0 }, "", used)
}

parse_uses_ref : Str, U64, U64 -> WorkflowPins.UsesRef
parse_uses_ref = |raw, start, end| {
	bytes = raw.to_utf8()
	var $i = 0.U64
	while $i < bytes.len() {
		if (bytes.get($i) ?? 0) == '@' {
			action = Str.from_utf8_lossy(bytes.sublist({ start: 0, len: $i }))
			ref = Str.from_utf8_lossy(bytes.drop_first($i + 1))
			return { raw, action, ref, start, end }
		}
		$i = $i + 1
	}
	{ raw, action: raw, ref: "", start, end }
}

error_offset : List(U8), _ -> U64
error_offset = |source, location| match location {
	Text(position) => position.offset
	ByteOffset(offset) => offset
	InputOffset(offset) => offset
	LineColumn(position) => line_col_to_offset(source, position.line, position.column)
	_ => 0
}

line_col_to_offset : List(U8), U64, U64 -> U64
line_col_to_offset = |source, target_line, target_col| {
	var $line = 1.U64
	var $i = 0.U64
	while $i < source.len() and $line < target_line {
		if (source.get($i) ?? 0) == '\n' {
			$line = $line + 1
		}
		$i = $i + 1
	}
	col_offset = if (target_col > 0) target_col - 1 else 0
	offset = $i + col_offset
	if (offset <= source.len()) offset else source.len()
}
