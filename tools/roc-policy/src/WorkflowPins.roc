import PolicyPlan

## Structured GitHub Actions workflow parser and pin checker.
WorkflowPins :: [].{
	Issue : { rule : Str, message : Str, start : U64, end : U64 }
	Entry : { key : Str, value : Str, start : U64, end : U64 }
	UsesRef : { raw : Str, action : Str, ref : Str, start : U64, end : U64 }
	Step : { uses : [Uses(UsesRef), NoUses], with_entries : List(Entry), env_entries : List(Entry) }
	Job : { name : Str, uses : [Uses(UsesRef), NoUses], with_entries : List(Entry), env_entries : List(Entry), steps : List(Step) }
	Workflow : { env_entries : List(Entry), jobs : List(Job) }
	CheckResult : { matched : Bool, issues : List(Issue) }

	## Parse one GitHub Actions workflow YAML file into structured jobs, steps,
	## `uses:` references, `with:` inputs and `env:` entries. Malformed or
	## unsupported YAML returns a `workflow/incomplete` error.
	parse : List(U8) -> Try(Workflow, Issue)
	parse = |source| {
		text = match Str.from_utf8(source) {
			Ok(decoded) => decoded
			Err(_) => return Err({ rule: "workflow/incomplete", message: "workflow file is not valid UTF-8", start: 0, end: source.len() })
		}
		lines = split_lines(source, text)
		var $env_entries = []
		var $jobs = []
		var $top = TopRoot
		var $job_indent = 0.U64
		var $has_job_indent = False
		var $job_section = JobTop
		var $step_dash_indent = 0.U64
		var $step_section = StepTop
		var $block_scalar = NoBlock
		var $saw_content = False
		var $saw_doc_end = False

		for line in lines {
			bytes = line.text.to_utf8()
			if bytes.all(|b| b == ' ' or b == '\t') {
				# Blank lines never terminate a block scalar or mapping.
				{}
			} else {
				(indent, has_tab) = count_indent(bytes)
				still_in_block = match $block_scalar {
					InBlock(parent_indent) => indent > parent_indent
					NoBlock => False
				}
				if still_in_block {
					{}
				} else {
					$block_scalar = NoBlock
					if has_tab {
						return Err(incomplete(line.start, line.end, "tabs are not allowed for YAML indentation"))
					}
					trimmed_bytes = bytes.drop_first(indent)
					first_byte = trimmed_bytes.first() ?? 0
					if first_byte == '#' {
						{}
					} else {
						trimmed = Str.from_utf8_lossy(trimmed_bytes)
						trimmed_end = trim_right(trimmed)
						if indent == 0 and (trimmed_end == "---" or trimmed_end.starts_with("--- ")) {
							if $saw_content or $saw_doc_end {
								return Err(incomplete(line.start, line.end, "multi-document YAML workflows are not supported"))
							}
						} else if indent == 0 and trimmed_end == "..." {
							$saw_doc_end = True
						} else {
							if $saw_doc_end {
								return Err(incomplete(line.start, line.end, "content after YAML document end marker is not supported"))
							}
							$saw_content = True
							content_start = line.start + indent

							# Exit top-level sections when indentation returns to 0.
							if indent == 0 {
								$top = TopRoot
								$job_section = JobTop
								$step_section = StepTop
							} else {
								match $top {
									TopEnv(env_indent) => {
										if indent <= env_indent {
											$top = TopRoot
										}
									}
									TopIgnore(ignore_indent) => {
										if indent <= ignore_indent {
											$top = TopRoot
										}
									}
									TopJobs => {
										if $has_job_indent and indent <= $job_indent {
											$job_section = JobTop
											$step_section = StepTop
										} else {
											match $job_section {
												JobWith(w_indent) => {
													if indent <= w_indent {
														$job_section = JobTop
													}
												}
												JobEnv(e_indent) => {
													if indent <= e_indent {
														$job_section = JobTop
													}
												}
												JobIgnore(i_indent) => {
													if indent <= i_indent {
														$job_section = JobTop
													}
												}
												JobSteps(s_indent) => {
													is_dash = first_byte == '-' and (trimmed_bytes.len() == 1 or (trimmed_bytes.get(1) ?? 0) == ' ')
													if indent < s_indent or (indent == s_indent and !is_dash) {
														$job_section = JobTop
														$step_section = StepTop
													} else {
														match $step_section {
															StepWith(sw_indent) => {
																if indent <= sw_indent or (is_dash and indent == $step_dash_indent) {
																	$step_section = StepTop
																}
															}
															StepEnv(se_indent) => {
																if indent <= se_indent or (is_dash and indent == $step_dash_indent) {
																	$step_section = StepTop
																}
															}
															StepIgnore(si_indent) => {
																if indent <= si_indent or (is_dash and indent == $step_dash_indent) {
																	$step_section = StepTop
																}
															}
															StepTop => {}
														}
													}
												}
												JobTop => {}
											}
										}
									}
									TopRoot => {}
								}
							}

							# Dispatch based on current section.
							match $top {
								TopIgnore(_) => {}
								TopEnv(_) => {
									entry = parse_mapping_entry(trimmed, content_start, line.end)?
									if entry.is_block {
										$block_scalar = InBlock(indent)
									}
									$env_entries = $env_entries.append({ key: entry.key, value: entry.value, start: entry.start, end: entry.end })
								}
								TopRoot => {
									if indent != 0 {
										return Err(incomplete(line.start, line.end, "unexpected indentation at workflow root"))
									}
									parsed_line = parse_key_value_line(trimmed, content_start, line.end)?
									match parsed_line.key {
										"env" => {
											if parsed_line.has_value {
												if parsed_line.raw_value == "{}" {
													$top = TopRoot
												} else {
													return Err(incomplete(parsed_line.val_start, parsed_line.val_end, "inline or flow env mapping is not supported"))
												}
											} else {
												$top = TopEnv(indent)
											}
										}
										"jobs" => {
											if parsed_line.has_value {
												if parsed_line.raw_value == "{}" {
													$top = TopRoot
												} else {
													return Err(incomplete(parsed_line.val_start, parsed_line.val_end, "inline or flow jobs mapping is not supported"))
												}
											} else {
												$top = TopJobs
											}
										}
										_ => {
											if parsed_line.is_block {
												$block_scalar = InBlock(indent)
											} else if !parsed_line.has_value {
												$top = TopIgnore(indent)
											}
										}
									}
								}
								TopJobs => {
									if !$has_job_indent {
										$job_indent = indent
										$has_job_indent = True
									}
									if indent == $job_indent {
										job_line = parse_key_value_line(trimmed, content_start, line.end)?
										if job_line.key == "<<" {
											return Err(incomplete(line.start, line.end, "YAML merge keys are not supported in jobs"))
										}
										if job_line.has_value and job_line.raw_value != "{}" {
											return Err(incomplete(job_line.val_start, job_line.val_end, "inline job definitions are not supported"))
										}
										$jobs = $jobs.append({ name: job_line.key, uses: NoUses, with_entries: [], env_entries: [], steps: [] })
										$job_section = JobTop
										$step_section = StepTop
									} else if indent < $job_indent {
										return Err(incomplete(line.start, line.end, "inconsistent indentation under jobs"))
									} else {
										match $job_section {
											JobIgnore(_) => {}
											JobWith(_) => {
												entry = parse_mapping_entry(trimmed, content_start, line.end)?
												if entry.is_block {
													$block_scalar = InBlock(indent)
												}
												$jobs = update_last_job($jobs, |job| { ..job, with_entries: job.with_entries.append({ key: entry.key, value: entry.value, start: entry.start, end: entry.end }) })
											}
											JobEnv(_) => {
												entry = parse_mapping_entry(trimmed, content_start, line.end)?
												if entry.is_block {
													$block_scalar = InBlock(indent)
												}
												$jobs = update_last_job($jobs, |job| { ..job, env_entries: job.env_entries.append({ key: entry.key, value: entry.value, start: entry.start, end: entry.end }) })
											}
											JobTop => {
												field = parse_key_value_line(trimmed, content_start, line.end)?
												if field.key == "<<" {
													return Err(incomplete(line.start, line.end, "YAML merge keys are not supported in jobs"))
												}
												match field.key {
													"uses" => {
														if !field.has_value or field.is_block {
															return Err(incomplete(line.start, line.end, "job uses must be a single-line scalar"))
														}
														val = parse_scalar(field.raw_value, field.val_start, field.val_end)?
														uses_ref = parse_uses_ref(val.text, val.start, val.end)
														$jobs = update_last_job($jobs, |job| { ..job, uses: Uses(uses_ref) })
													}
													"with" => {
														if field.has_value {
															if field.raw_value != "{}" {
																return Err(incomplete(field.val_start, field.val_end, "inline or flow with mapping is not supported"))
															}
														} else {
															$job_section = JobWith(indent)
														}
													}
													"env" => {
														if field.has_value {
															if field.raw_value != "{}" {
																return Err(incomplete(field.val_start, field.val_end, "inline or flow env mapping is not supported"))
															}
														} else {
															$job_section = JobEnv(indent)
														}
													}
													"steps" => {
														if field.has_value {
															if field.raw_value != "[]" {
																return Err(incomplete(field.val_start, field.val_end, "inline or flow steps sequence is not supported"))
															}
														} else {
															$job_section = JobSteps(indent)
															$step_section = StepTop
														}
													}
													_ => {
														if field.is_block {
															$block_scalar = InBlock(indent)
														} else if !field.has_value {
															$job_section = JobIgnore(indent)
														}
													}
												}
											}
											JobSteps(_) => {
												is_dash = first_byte == '-' and (trimmed_bytes.len() == 1 or (trimmed_bytes.get(1) ?? 0) == ' ')
												if is_dash and ($step_section == StepTop or indent == $step_dash_indent) {
													$step_dash_indent = indent
													$step_section = StepTop
													$jobs = update_last_job($jobs, |job| { ..job, steps: job.steps.append({ uses: NoUses, with_entries: [], env_entries: [] }) })
													after_dash = trimmed_bytes.drop_first(1)
													(extra_spaces, dash_has_tab) = count_indent(after_dash)
													if dash_has_tab {
														return Err(incomplete(line.start, line.end, "tabs are not allowed for YAML indentation"))
													}
													rest_bytes = after_dash.drop_first(extra_spaces)
													if !rest_bytes.is_empty() and (rest_bytes.first() ?? 0) != '#' {
														rest_start = content_start + 1 + extra_spaces
														step_key_indent = indent + 1 + extra_spaces
														rest_text = Str.from_utf8_lossy(rest_bytes)
														step_field = parse_key_value_line(rest_text, rest_start, line.end)?
														result = apply_step_field($jobs, step_field, step_key_indent)?
														$jobs = result.jobs
														$step_section = result.step_section
														$block_scalar = result.block_scalar
													}
												} else {
													match $step_section {
														StepIgnore(_) => {}
														StepWith(_) => {
															entry = parse_mapping_entry(trimmed, content_start, line.end)?
															if entry.is_block {
																$block_scalar = InBlock(indent)
															}
															$jobs = update_last_step($jobs, |step| { ..step, with_entries: step.with_entries.append({ key: entry.key, value: entry.value, start: entry.start, end: entry.end }) })
														}
														StepEnv(_) => {
															entry = parse_mapping_entry(trimmed, content_start, line.end)?
															if entry.is_block {
																$block_scalar = InBlock(indent)
															}
															$jobs = update_last_step($jobs, |step| { ..step, env_entries: step.env_entries.append({ key: entry.key, value: entry.value, start: entry.start, end: entry.end }) })
														}
														StepTop => {
															step_field = parse_key_value_line(trimmed, content_start, line.end)?
															result = apply_step_field($jobs, step_field, indent)?
															$jobs = result.jobs
															$step_section = result.step_section
															$block_scalar = result.block_scalar
														}
													}
												}
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}

		Ok({ env_entries: $env_entries, jobs: $jobs })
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

incomplete : U64, U64, Str -> WorkflowPins.Issue
incomplete = |start, end, message| { rule: "workflow/incomplete", message, start, end }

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

apply_step_field : List(WorkflowPins.Job), KeyValueLine, U64 -> Try({ jobs : List(WorkflowPins.Job), step_section : [StepTop, StepWith(U64), StepEnv(U64), StepIgnore(U64)], block_scalar : [NoBlock, InBlock(U64)] }, WorkflowPins.Issue)
apply_step_field = |jobs, field, key_indent| {
	if field.key == "<<" {
		return Err(incomplete(field.val_start, field.val_end, "YAML merge keys are not supported in workflow steps"))
	}
	match field.key {
		"uses" => {
			if !field.has_value or field.is_block {
				return Err(incomplete(field.val_start, field.val_end, "step uses must be a single-line scalar"))
			}
			val = parse_scalar(field.raw_value, field.val_start, field.val_end)?
			uses_ref = parse_uses_ref(val.text, val.start, val.end)
			Ok({ jobs: update_last_step(jobs, |step| { ..step, uses: Uses(uses_ref) }), step_section: StepTop, block_scalar: NoBlock })
		}
		"with" => {
			if field.has_value {
				if field.raw_value == "{}" {
					Ok({ jobs, step_section: StepTop, block_scalar: NoBlock })
				} else {
					Err(incomplete(field.val_start, field.val_end, "inline or flow with mapping is not supported"))
				}
			} else {
				Ok({ jobs, step_section: StepWith(key_indent), block_scalar: NoBlock })
			}
		}
		"env" => {
			if field.has_value {
				if field.raw_value == "{}" {
					Ok({ jobs, step_section: StepTop, block_scalar: NoBlock })
				} else {
					Err(incomplete(field.val_start, field.val_end, "inline or flow env mapping is not supported"))
				}
			} else {
				Ok({ jobs, step_section: StepEnv(key_indent), block_scalar: NoBlock })
			}
		}
		_ => {
			if field.is_block {
				Ok({ jobs, step_section: StepTop, block_scalar: InBlock(key_indent) })
			} else if !field.has_value {
				Ok({ jobs, step_section: StepIgnore(key_indent), block_scalar: NoBlock })
			} else {
				Ok({ jobs, step_section: StepTop, block_scalar: NoBlock })
			}
		}
	}
}

update_last_job : List(WorkflowPins.Job), (WorkflowPins.Job -> WorkflowPins.Job) -> List(WorkflowPins.Job)
update_last_job = |jobs, update| {
	match jobs.last() {
		Ok(last) => jobs.drop_last(1).append(update(last))
		Err(_) => jobs
	}
}

update_last_step : List(WorkflowPins.Job), (WorkflowPins.Step -> WorkflowPins.Step) -> List(WorkflowPins.Job)
update_last_step = |jobs, update| {
	update_last_job(
		jobs,
		|job| match job.steps.last() {
			Ok(last_step) => { ..job, steps: job.steps.drop_last(1).append(update(last_step)) }
			Err(_) => job
		},
	)
}

Line : { start : U64, end : U64, text : Str }

split_lines : List(U8), Str -> List(Line)
split_lines = |bytes, _text| {
	var $lines = []
	var $start = 0.U64
	var $i = 0.U64
	while $i < bytes.len() {
		if (bytes.get($i) ?? 0) == '\n' {
			line_end = if ($i > $start and (bytes.get($i - 1) ?? 0) == '\r') $i - 1 else $i
			line_text = Str.from_utf8_lossy(bytes.sublist({ start: $start, len: line_end - $start }))
			$lines = $lines.append({ start: $start, end: line_end, text: line_text })
			$start = $i + 1
		}
		$i = $i + 1
	}
	if $start < bytes.len() {
		line_end = if (bytes.len() > $start and (bytes.get(bytes.len() - 1) ?? 0) == '\r') bytes.len() - 1 else bytes.len()
		line_text = Str.from_utf8_lossy(bytes.sublist({ start: $start, len: line_end - $start }))
		$lines = $lines.append({ start: $start, end: line_end, text: line_text })
	}
	$lines
}

count_indent : List(U8) -> (U64, Bool)
count_indent = |bytes| {
	var $i = 0.U64
	var $has_tab = False
	while $i < bytes.len() {
		b = bytes.get($i) ?? 0
		if b == ' ' {
			$i = $i + 1
		} else if b == '\t' {
			$has_tab = True
			$i = $i + 1
		} else {
			return ($i, $has_tab)
		}
	}
	($i, $has_tab)
}

KeyValueLine : { key : Str, has_value : Bool, raw_value : Str, val_start : U64, val_end : U64, is_block : Bool }

parse_key_value_line : Str, U64, U64 -> Try(KeyValueLine, WorkflowPins.Issue)
parse_key_value_line = |text, line_start, line_end| {
	bytes = text.to_utf8()
	colon = match find_mapping_colon(bytes) {
		Found(idx) => idx
		NotFound => return Err(incomplete(line_start, line_end, "expected YAML key: value mapping"))
	}
	raw_key = trim_right(Str.from_utf8_lossy(bytes.sublist({ start: 0, len: colon })))
	key_scalar = parse_key(raw_key, line_start, line_start + colon)?
	after_colon_bytes = bytes.drop_first(colon + 1)
	(leading_ws, _) = count_indent(after_colon_bytes)
	rest_bytes = after_colon_bytes.drop_first(leading_ws)
	val_start = line_start + colon + 1 + leading_ws
	if rest_bytes.is_empty() or (rest_bytes.first() ?? 0) == '#' {
		Ok({ key: key_scalar, has_value: False, raw_value: "", val_start, val_end: val_start, is_block: False })
	} else {
		raw_rest = Str.from_utf8_lossy(rest_bytes)
		first_val = rest_bytes.first() ?? 0
		if first_val == '&' or first_val == '*' {
			return Err(incomplete(val_start, line_end, "YAML anchors and aliases are not supported"))
		}
		is_block = is_block_scalar_header(raw_rest)
		if is_block {
			Ok({ key: key_scalar, has_value: True, raw_value: raw_rest, val_start, val_end: line_end, is_block: True })
		} else {
			uncommented = if (first_val == '\'' or first_val == '"') trim_right(raw_rest) else trim_right(strip_unquoted_comment(raw_rest))
			val_end = val_start + uncommented.to_utf8().len()
			Ok({ key: key_scalar, has_value: True, raw_value: uncommented, val_start, val_end, is_block: False })
		}
	}
}

parse_mapping_entry : Str, U64, U64 -> Try({ key : Str, value : Str, start : U64, end : U64, is_block : Bool }, WorkflowPins.Issue)
parse_mapping_entry = |text, line_start, line_end| {
	field = parse_key_value_line(text, line_start, line_end)?
	if field.key == "<<" {
		return Err(incomplete(line_start, line_end, "YAML merge keys are not supported in workflow mappings"))
	}
	if field.is_block {
		Ok({ key: field.key, value: "", start: field.val_start, end: field.val_end, is_block: True })
	} else if !field.has_value {
		Ok({ key: field.key, value: "", start: field.val_start, end: field.val_end, is_block: False })
	} else {
		first = field.raw_value.to_utf8().first() ?? 0
		if first == '{' or first == '[' {
			return Err(incomplete(field.val_start, field.val_end, "flow collections are not supported in workflow mapping values"))
		}
		scalar = parse_scalar(field.raw_value, field.val_start, field.val_end)?
		Ok({ key: field.key, value: scalar.text, start: scalar.start, end: scalar.end, is_block: False })
	}
}

find_mapping_colon : List(U8) -> [Found(U64), NotFound]
find_mapping_colon = |bytes| {
	var $i = 0.U64
	var $quote = NoQuote
	while $i < bytes.len() {
		b = bytes.get($i) ?? 0
		match $quote {
			NoQuote => {
				if b == '\'' {
					$quote = SingleQuote
				} else if b == '"' {
					$quote = DoubleQuote
				} else if b == ':' {
					if $i + 1 == bytes.len() {
						return Found($i)
					}
					next = bytes.get($i + 1) ?? 0
					if next == ' ' or next == '\t' {
						return Found($i)
					}
				} else if b == '#' and $i > 0 and ((bytes.get($i - 1) ?? 0) == ' ' or (bytes.get($i - 1) ?? 0) == '\t') {
					return NotFound
				}
			}
			SingleQuote => {
				if b == '\'' {
					if $i + 1 < bytes.len() and (bytes.get($i + 1) ?? 0) == '\'' {
						$i = $i + 1
					} else {
						$quote = NoQuote
					}
				}
			}
			DoubleQuote => {
				if b == '\\' and $i + 1 < bytes.len() {
					$i = $i + 1
				} else if b == '"' {
					$quote = NoQuote
				}
			}
		}
		$i = $i + 1
	}
	NotFound
}

parse_key : Str, U64, U64 -> Try(Str, WorkflowPins.Issue)
parse_key = |raw, start, end| {
	if raw.is_empty() {
		return Err(incomplete(start, end, "empty YAML mapping key"))
	}
	first = raw.to_utf8().first() ?? 0
	if first == '\'' or first == '"' {
		scalar = parse_scalar(raw, start, end)?
		Ok(scalar.text)
	} else {
		Ok(raw)
	}
}

parse_scalar : Str, U64, U64 -> Try({ text : Str, start : U64, end : U64 }, WorkflowPins.Issue)
parse_scalar = |raw, start, end| {
	bytes = raw.to_utf8()
	first = bytes.first() ?? 0
	if first == '\'' {
		var $out = []
		var $i = 1.U64
		while $i < bytes.len() {
			b = bytes.get($i) ?? 0
			if b == '\'' {
				if $i + 1 < bytes.len() and (bytes.get($i + 1) ?? 0) == '\'' {
					$out = $out.append('\'')
					$i = $i + 2
				} else {
					after = bytes.drop_first($i + 1)
					if !is_trailing_ws_or_comment(after) {
						return Err(incomplete(start + $i + 1, end, "unexpected characters after single-quoted YAML string"))
					}
					return Ok({ text: Str.from_utf8_lossy($out), start, end: start + $i + 1 })
				}
			} else {
				$out = $out.append(b)
				$i = $i + 1
			}
		}
		Err(incomplete(start, end, "unterminated single-quoted YAML string"))
	} else if first == '"' {
		var $out = []
		var $i = 1.U64
		while $i < bytes.len() {
			b = bytes.get($i) ?? 0
			if b == '\\' {
				$i = $i + 1
				if $i >= bytes.len() {
					return Err(incomplete(start, end, "unterminated escape in double-quoted YAML string"))
				}
				escaped = match bytes.get($i) ?? 0 {
					'\\' => '\\'
					'"' => '"'
					'/' => '/'
					'n' => '\n'
					'r' => '\r'
					't' => '\t'
					other => return Err(incomplete(start + $i, start + $i + 1, "unsupported escape sequence \\${Str.from_utf8_lossy([other])} in YAML string"))
				}
				$out = $out.append(escaped)
				$i = $i + 1
			} else if b == '"' {
				after = bytes.drop_first($i + 1)
				if !is_trailing_ws_or_comment(after) {
					return Err(incomplete(start + $i + 1, end, "unexpected characters after double-quoted YAML string"))
				}
				return Ok({ text: Str.from_utf8_lossy($out), start, end: start + $i + 1 })
			} else {
				$out = $out.append(b)
				$i = $i + 1
			}
		}
		Err(incomplete(start, end, "unterminated double-quoted YAML string"))
	} else {
		cleaned = trim_right(strip_unquoted_comment(raw))
		Ok({ text: cleaned, start, end: start + cleaned.to_utf8().len() })
	}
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

is_block_scalar_header : Str -> Bool
is_block_scalar_header = |raw| {
	cleaned = trim_right(strip_unquoted_comment(raw))
	bytes = cleaned.to_utf8()
	first = bytes.first() ?? 0
	if first != '|' and first != '>' {
		return False
	}
	rest = bytes.drop_first(1)
	if rest.is_empty() {
		return True
	}
	if rest.len() == 1 {
		b = rest.first() ?? 0
		return b == '-' or b == '+' or (b >= '1' and b <= '9')
	}
	if rest.len() == 2 {
		a = rest.get(0) ?? 0
		b = rest.get(1) ?? 0
		a_chomp = a == '-' or a == '+'
		b_chomp = b == '-' or b == '+'
		a_digit = a >= '1' and a <= '9'
		b_digit = b >= '1' and b <= '9'
		return (a_chomp and b_digit) or (a_digit and b_chomp)
	}
	False
}

is_trailing_ws_or_comment : List(U8) -> Bool
is_trailing_ws_or_comment = |bytes| {
	var $i = 0.U64
	while $i < bytes.len() {
		b = bytes.get($i) ?? 0
		if b == ' ' or b == '\t' {
			$i = $i + 1
		} else if b == '#' {
			return $i > 0
		} else {
			return False
		}
	}
	True
}

strip_unquoted_comment : Str -> Str
strip_unquoted_comment = |raw| {
	bytes = raw.to_utf8()
	var $i = 0.U64
	while $i < bytes.len() {
		b = bytes.get($i) ?? 0
		if b == '#' and ($i == 0 or (bytes.get($i - 1) ?? 0) == ' ' or (bytes.get($i - 1) ?? 0) == '\t') {
			return Str.from_utf8_lossy(bytes.sublist({ start: 0, len: $i }))
		}
		$i = $i + 1
	}
	raw
}

trim_right : Str -> Str
trim_right = |s| {
	bytes = s.to_utf8()
	var $len = bytes.len()
	while $len > 0 {
		b = bytes.get($len - 1) ?? 0
		if b == ' ' or b == '\t' {
			$len = $len - 1
		} else {
			return Str.from_utf8_lossy(bytes.sublist({ start: 0, len: $len }))
		}
	}
	""
}
