--- Evidence-driven Loop foundation for coagent.nvim.
---
--- Separates objective, deterministically collected verification evidence from
--- model self-evaluation / reviewer opinions, models three independent status
--- axes (`execution_status`, `verification_status`, `goal_status`), classifies
--- failures, detects repeated identical failures and lack of structural
--- progress, and drives bounded transitions:
---   SUCCESS | RETRY | REPAIR | REPLAN | NEED_USER | STOP
---
--- Used both:
---   1. Standalone in `Controller:_loop()` when `config.evidence_loop.enabled`
---      is true (opt-in; zero behavior change when disabled).
---   2. Inside `GraphEngine` for every Task Graph node without duplicating
---      retries or conflicting with Supervisor / Research Loop.
local util = require('coagent.core.util')

local M = {}

M.VERSION = 1

M.EXECUTION_STATUSES = { 'completed', 'failed', 'cancelled', 'paused', 'blocked' }
M.VERIFICATION_STATUSES = { 'passed', 'failed', 'unverified', 'not_required', 'inconclusive' }
M.GOAL_STATUSES = {
  'achieved',
  'not_achieved',
  'partially_achieved',
  'hypothesis_supported',
  'hypothesis_refuted',
  'inconclusive',
  'unknown',
}

M.FAILURE_TYPES = {
  'implementation_error',
  'test_failure',
  'environment_error',
  'invalid_input',
  'missing_data',
  'permission_blocked',
  'resource_exhausted',
  'verification_failed',
  'goal_not_achieved',
  'inconclusive',
  'no_progress',
  'user_decision_required',
}

M.TRANSITIONS = { 'SUCCESS', 'RETRY', 'REPAIR', 'REPLAN', 'NEED_USER', 'STOP' }

local VALID_FAILURE = {}
for _, f in ipairs(M.FAILURE_TYPES) do
  VALID_FAILURE[f] = true
end

local OBJECTIVE_EVIDENCE_TYPES = {
  command_result = true,
  test_result = true,
  build_check = true,
  artifact = true,
  schema_check = true,
  experiment_result = true,
  data_fetch = true,
  background_process = true,
  user_approval = true,
  research_ledger = true,
}

--- Parse common test runner outputs deterministically (pytest, busted/plenary,
--- jest/vitest, go test, cargo test, unittest, lua spec summaries).
---@param command string?
---@param output string?
---@param exit_code integer?
---@return {is_test:boolean, is_build:boolean, passed:integer?, failed:integer?, skipped:integer?, errors:integer?}
function M.parse_command_output(command, output, exit_code)
  local cmd = tostring(command or ''):lower()
  local text = tostring(output or '')
  local res = { is_test = false, is_build = false }

  local is_test_cmd = cmd:match('pytest')
    or cmd:match('unittest')
    or cmd:match('make%s+test')
    or cmd:match('busted')
    or cmd:match('plenary')
    or cmd:match('jest')
    or cmd:match('vitest')
    or cmd:match('go%s+test')
    or cmd:match('cargo%s+test')
    or cmd:match('npm%s+test')
    or cmd:match('rspec')
    or cmd:match('_spec%.lua')
    or cmd:match('test_.*%.py')

  local is_build_cmd = cmd:match('cargo%s+build')
    or cmd:match('cargo%s+check')
    or cmd:match('go%s+build')
    or cmd:match('tsc')
    or cmd:match('mypy')
    or cmd:match('pyright')
    or cmd:match('ruff')
    or cmd:match('flake8')
    or cmd:match('eslint')
    or cmd:match('luacheck')
    or cmd:match('stylua%s+%-%-check')
    or cmd:match('make%s+build')
    or cmd:match('cmake')

  if is_test_cmd then
    res.is_test = true
  end
  if is_build_cmd then
    res.is_build = true
  end

  local passed, failed, skipped, errors = nil, nil, nil, nil

  -- Plenary / busted: "Success: 12", "Failed : 2", "Errors : 1"
  local pl_s = text:match('Success:%s*(%d+)')
  local pl_f = text:match('Failed%s*:%s*(%d+)')
  local pl_e = text:match('Errors%s*:%s*(%d+)')
  if pl_s or pl_f or pl_e then
    res.is_test = true
    passed = tonumber(pl_s) or 0
    failed = (tonumber(pl_f) or 0) + (tonumber(pl_e) or 0)
    errors = tonumber(pl_e) or 0
  end

  -- pytest / jest / vitest style: "92 passed", "3 failed", "1 skipped", "2 error"
  if not passed and not failed then
    local p = text:match('(%d+)%s+passed')
    local f = text:match('(%d+)%s+failed')
    local sk = text:match('(%d+)%s+skipped')
    local er = text:match('(%d+)%s+errors?')
    if p or f then
      res.is_test = true
      passed = tonumber(p) or 0
      failed = tonumber(f) or 0
      skipped = tonumber(sk)
      errors = tonumber(er)
    end
  end

  -- unittest: "Ran 10 tests ... OK" / "FAILED (failures=2, errors=1)"
  if not passed and not failed then
    local ran = text:match('Ran%s+(%d+)%s+tests?')
    if ran then
      res.is_test = true
      local total = tonumber(ran) or 0
      local uf = tonumber(text:match('failures=(%d+)')) or 0
      local ue = tonumber(text:match('errors=(%d+)')) or 0
      if text:match('\nOK') or text:match('^OK') or (uf == 0 and ue == 0 and exit_code == 0) then
        passed = total
        failed = 0
      else
        failed = math.max(uf + ue, exit_code and exit_code ~= 0 and 1 or 0)
        passed = math.max(0, total - failed)
        errors = ue
      end
    end
  end

  -- cargo test: "test result: ok. 12 passed; 0 failed;"
  if not passed and not failed then
    local cp, cf = text:match('test result:%s*[%a]+%.%s*(%d+)%s+passed;%s*(%d+)%s+failed')
    if cp and cf then
      res.is_test = true
      passed = tonumber(cp)
      failed = tonumber(cf)
    end
  end

  -- go test: count "--- PASS:" / "--- FAIL:"
  if not passed and not failed and (cmd:match('go%s+test') or text:match('%-%-%-%s+PASS:') or text:match('%-%-%-%s+FAIL:')) then
    local gp, gf = 0, 0
    for _ in text:gmatch('%-%-%-%s+PASS:') do
      gp = gp + 1
    end
    for _ in text:gmatch('%-%-%-%s+FAIL:') do
      gf = gf + 1
    end
    if gp > 0 or gf > 0 then
      res.is_test = true
      passed = gp
      failed = gf
    end
  end

  res.passed = passed
  res.failed = failed
  res.skipped = skipped
  res.errors = errors
  return res
end

--- Record a deterministic evidence item onto `task.evidence_log` (bounded
--- lightweight references, never duplicating huge tool outputs).
---@param task table?
---@param entry table
---@return table?
function M.record(task, entry)
  if type(task) ~= 'table' or type(entry) ~= 'table' then
    return nil
  end
  task.evidence_log = task.evidence_log or {}
  local rec = {
    type = tostring(entry.type or 'command_result'),
    provenance = entry.provenance == 'model_inferred' and 'model_inferred' or 'deterministic',
    source = entry.source and tostring(entry.source) or nil,
    seq = tonumber(entry.seq) or tonumber(task.seq) or 0,
    ok = entry.ok,
    exit_code = entry.exit_code ~= nil and tonumber(entry.exit_code) or nil,
    command = entry.command and util.clip(tostring(entry.command), 240) or nil,
    path = entry.path and tostring(entry.path) or nil,
    exp_id = entry.exp_id and tostring(entry.exp_id) or nil,
    passed = entry.passed ~= nil and tonumber(entry.passed) or nil,
    failed = entry.failed ~= nil and tonumber(entry.failed) or nil,
    skipped = entry.skipped ~= nil and tonumber(entry.skipped) or nil,
    status = entry.status and tostring(entry.status) or nil,
    metrics = type(entry.metrics) == 'table' and vim.deepcopy(entry.metrics) or nil,
    summary = entry.summary and util.clip(util.redact(tostring(entry.summary)), 400) or nil,
    ts = entry.ts or os.time(),
  }
  table.insert(task.evidence_log, rec)
  -- Keep bounded while preserving earliest baseline + recent records
  if #task.evidence_log > 64 then
    table.remove(task.evidence_log, 2)
  end
  return rec
end

--- Deterministic hook called from Controller:_execute after any tool completes.
---@param task table?
---@param tc table tool call `{id, name, arguments}`
---@param tool table tool definition
---@param prepared table?
---@param res table tool result `{ok, output, summary, meta}`
function M.record_tool_result(task, tc, tool, prepared, res)
  if type(task) ~= 'table' or type(tool) ~= 'table' or type(res) ~= 'table' then
    return
  end
  local call_id = tc and tc.id or nil
  local meta = type(res.meta) == 'table' and res.meta or {}

  if tool.name == 'run_command' then
    local cmd = type(prepared) == 'table' and prepared.command or ''
    local exit_code = tonumber(meta.exit_code or meta.code)
    if exit_code == nil then
      exit_code = res.ok and 0 or 1
    end
    local parsed = M.parse_command_output(cmd, res.output, exit_code)
    local etype = parsed.is_test and 'test_result' or (parsed.is_build and 'build_check' or 'command_result')
    M.record(task, {
      type = etype,
      provenance = 'deterministic',
      source = call_id,
      ok = res.ok == true and exit_code == 0 and (parsed.failed == nil or parsed.failed == 0),
      exit_code = exit_code,
      command = cmd,
      passed = parsed.passed,
      failed = parsed.failed,
      skipped = parsed.skipped,
      summary = res.summary or util.clip(res.output or '', 240),
    })
  elseif tool.kind == 'write' then
    local rel = type(prepared) == 'table' and type(prepared.path) == 'table' and prepared.path.rel or nil
    M.record(task, {
      type = 'artifact',
      provenance = 'deterministic',
      source = call_id,
      ok = res.ok == true,
      path = rel,
      status = res.ok and 'written' or 'write_failed',
      summary = res.summary,
    })
  elseif meta.experiment then
    -- Only treat genuinely NEW experiments created during this task as fresh
    -- execution evidence; read-only `experiments` list/show calls over past
    -- runs must NEVER be misattributed as new evidence for this task.
    local exp_id = meta.exp_id or (type(meta.experiment) == 'table' and meta.experiment.id) or nil
    local exp_num = tonumber(exp_id)
    local is_fresh = meta.new_run == true
      or (exp_num ~= nil and task.exp_id_start ~= nil and exp_num > task.exp_id_start)
      or (tool.name == 'run_command' or tool.name == 'start_process')
    if is_fresh then
      M.record(task, {
        type = 'experiment_result',
        provenance = 'deterministic',
        source = call_id,
        ok = res.ok == true,
        exp_id = exp_id,
        status = meta.status or (res.ok and 'recorded' or 'failed'),
        metrics = type(meta.metrics) == 'table' and meta.metrics or nil,
        summary = res.summary,
      })
    end
  elseif tool.name == 'wait_process' or tool.name == 'start_process' then
    if not meta.waiting then
      local exit_code = tonumber(meta.exit_code or meta.code)
      M.record(task, {
        type = 'background_process',
        provenance = 'deterministic',
        source = call_id,
        ok = res.ok == true and (exit_code == nil or exit_code == 0),
        exit_code = exit_code,
        status = meta.status or (res.ok and 'completed' or 'failed'),
        summary = res.summary,
      })
    end
  elseif tool.name == 'ledger' and type(prepared) == 'table' and prepared.action == 'research_upsert' and res.ok then
    M.record(task, {
      type = 'research_ledger',
      provenance = 'deterministic',
      source = call_id,
      ok = true,
      status = prepared.status or 'updated',
      summary = res.summary,
    })
  end
end

--- Classify a deterministic failure from execution state, evidence, and text.
---@param opts table
---@return string? failure_type, boolean retryable
function M.classify_failure(opts)
  opts = opts or {}
  if opts.explicit_failure_type and VALID_FAILURE[opts.explicit_failure_type] then
    local ft = opts.explicit_failure_type
    local retryable = ft ~= 'permission_blocked' and ft ~= 'resource_exhausted' and ft ~= 'user_decision_required'
    return ft, retryable
  end

  local reason = tostring(opts.reason or ''):lower()
  local message = tostring(opts.message or ''):lower()
  local state = tostring(opts.state or ''):upper()

  -- Resource / budget / limit exhaustion
  if reason:match('budget') or reason:match('credit') or reason:match('token') or reason:match('limit') or reason:match('duration') or message:match('budget') or message:match('quota') then
    return 'resource_exhausted', false
  end
  if state == 'PAUSED' and reason == 'limit' then
    return 'resource_exhausted', false
  end
  if (tonumber(opts.denials) or 0) > 0 and (reason:match('deni') or message:match('denied') or message:match('permission')) then
    return 'permission_blocked', false
  end
  if opts.needs_user or reason == 'need_user' or reason == 'user_decision_required' then
    return 'user_decision_required', false
  end

  -- Inspect failing deterministic evidence (most recent first)
  local evs = opts.evidence or {}
  for i = #evs, 1, -1 do
    local e = evs[i]
    if e.provenance == 'deterministic' and e.ok == false then
      local txt = (tostring(e.summary or '') .. ' ' .. tostring(e.command or '')):lower()
      if e.type == 'test_result' or (e.failed and e.failed > 0) or txt:match('assertion failed') or txt:match('expected ') then
        return 'test_failure', true
      end
      if e.exit_code == 126 or txt:match('permission denied') or txt:match('denied by user') or txt:match('denied by permission') or txt:match('permission blocked') then
        return 'permission_blocked', false
      end
      if txt:match('command not found') or txt:match('no module named') or txt:match('modulenotfounderror')
        or txt:match('connection refused') or txt:match('timed out') or txt:match('timeout')
        or txt:match('econnrefused') or txt:match('temporary failure') or txt:match('cuda out of memory')
        or txt:match('out of memory') or txt:match('disk full') or txt:match('enospc')
      then
        return 'environment_error', true
      end
      if txt:match('no such file') or txt:match('file not found') or txt:match('filenotfounderror') or txt:match('missing data') then
        return 'missing_data', true
      end
      if txt:match('invalid input') or txt:match('schema') or txt:match('json decode') or txt:match('valueerror') or txt:match('typeerror') then
        return 'invalid_input', true
      end
      if e.type == 'build_check' or txt:match('syntaxerror') or txt:match('compile error') or txt:match('compilation failed') then
        return 'implementation_error', true
      end
      if e.type == 'schema_check' then
        return 'invalid_input', true
      end
      if e.type == 'artifact' then
        return 'verification_failed', true
      end
      return 'verification_failed', true
    end
  end

  if opts.verification_status == 'failed' then
    return 'verification_failed', true
  end
  if opts.goal_status == 'not_achieved' then
    return 'goal_not_achieved', true
  end
  if opts.goal_status == 'inconclusive' then
    return 'inconclusive', true
  end
  if state == 'FAILED' then
    if message:match('timeout') or message:match('rate limit') or message:match('network') or message:match('503') or message:match('502') then
      return 'environment_error', true
    end
    return 'implementation_error', true
  end
  return nil, false
end

--- Compute a normalized signature of a failure so repeated identical failures
--- can be detected reliably without hashing noisy timestamps.
---@param failure_type string?
---@param evidence table[]?
---@param summary string?
---@return string?
function M.failure_signature(failure_type, evidence, summary)
  if not failure_type then
    return nil
  end
  local parts = { failure_type }
  for i = #(evidence or {}), 1, -1 do
    local e = evidence[i]
    if e.provenance == 'deterministic' and e.ok == false then
      table.insert(parts, tostring(e.type or ''))
      if e.command then
        table.insert(parts, tostring(e.command))
      elseif e.path then
        table.insert(parts, tostring(e.path))
      end
      if e.exit_code ~= nil then
        table.insert(parts, 'exit=' .. tostring(e.exit_code))
      end
      if e.failed ~= nil then
        table.insert(parts, 'fail=' .. tostring(e.failed))
      end
      if e.summary then
        local norm = tostring(e.summary):gsub('%d+%.?%d*%s*m?s', '<T>'):gsub('%s+', ' ')
        table.insert(parts, util.clip(norm, 120))
      end
      break
    end
  end
  if #parts == 1 and summary then
    table.insert(parts, util.clip(tostring(summary):gsub('%s+', ' '), 120))
  end
  return table.concat(parts, '|')
end

--- Compute a structural progress signature (changes, passed tests, artifacts,
--- research ledger counts). Cosmetic prose changes do NOT change this signature.
---@param opts {applied_changes:string[]?, evidence:table[]?, research_sig:string?, edit_seq:integer?}
---@return string
function M.progress_signature(opts)
  opts = opts or {}
  local changes = vim.deepcopy(opts.applied_changes or {})
  table.sort(changes)
  local passed_max, failed_min = 0, -1
  local artifacts = {}
  local exp_ids = {}
  for _, e in ipairs(opts.evidence or {}) do
    if e.provenance == 'deterministic' then
      if e.passed and e.passed > passed_max then
        passed_max = e.passed
      end
      if e.failed and (failed_min < 0 or e.failed < failed_min) then
        failed_min = e.failed
      end
      if e.type == 'artifact' and e.ok and e.path then
        artifacts[e.path] = true
      end
      if e.type == 'experiment_result' and e.exp_id then
        exp_ids[e.exp_id] = true
      end
    end
  end
  local art_list, exp_list = {}, {}
  for k in pairs(artifacts) do
    table.insert(art_list, k)
  end
  for k in pairs(exp_ids) do
    table.insert(exp_list, k)
  end
  table.sort(art_list)
  table.sort(exp_list)
  return table.concat({
    'ch=' .. table.concat(changes, ','),
    'es=' .. tostring(opts.edit_seq or 0),
    'p=' .. tostring(passed_max),
    'f=' .. tostring(failed_min),
    'a=' .. table.concat(art_list, ','),
    'x=' .. table.concat(exp_list, ','),
    'r=' .. tostring(opts.research_sig or ''),
  }, ';')
end

--- Build a normalized structured execution result from deterministic evidence
--- and (strictly separated) model/reviewer assessments.
---
--- Critical invariant: `model_inferred` reviews (Critic LGTM, Supervisor DONE,
--- or model self-claims) NEVER satisfy `verification_status = 'passed'` on their
--- own when objective verification is required or files were edited!
---@param opts table
---@return table result
function M.build_result(opts)
  opts = opts or {}
  local state = tostring(opts.state or 'COMPLETED'):upper()
  local attempt = math.max(1, tonumber(opts.attempt) or 1)
  local require_verification = opts.require_verification == true
  local has_edits = opts.has_edits == true
  local edit_seq = tonumber(opts.edit_seq) or 0

  -- Separate deterministic evidence from model-inferred notes
  local evidence = {}
  local inferred_notes = {}
  for _, e in ipairs(opts.evidence or {}) do
    if type(e) == 'table' then
      if e.provenance == 'model_inferred' or not OBJECTIVE_EVIDENCE_TYPES[e.type] then
        table.insert(inferred_notes, vim.deepcopy(e))
      else
        table.insert(evidence, vim.deepcopy(e))
      end
    end
  end

  -- 1. Execution status
  local execution_status = opts.execution_status
  if not execution_status then
    if state == 'COMPLETED' then
      execution_status = 'completed'
    elseif state == 'CANCELLED' then
      execution_status = 'cancelled'
    elseif state == 'PAUSED' then
      execution_status = 'paused'
    elseif state == 'BLOCKED' or (opts.permission_blocked == true) then
      execution_status = 'blocked'
    else
      execution_status = 'failed'
    end
  end

  -- 2. Objective verification status (strictly from FRESH deterministic evidence!)
  --    If files were edited (`has_edits`), ONLY evidence produced strictly AFTER
  --    the last edit (`seq > edit_seq` or `post_edit == true`) counts; pre-edit
  --    test runs are marked `stale = true` and NEVER reused as post-edit proof.
  local post_edit_checks = {}
  local all_checks = {}
  local artifact_checks = {}
  local user_approved = nil
  for _, e in ipairs(evidence) do
    if e.type == 'test_result' or e.type == 'command_result' or e.type == 'build_check' or e.type == 'schema_check' or e.type == 'experiment_result' or e.type == 'background_process' or e.type == 'research_ledger' then
      table.insert(all_checks, e)
      local is_post = (not has_edits) or (e.post_edit == true) or ((tonumber(e.seq) or 0) > edit_seq)
      if is_post then
        table.insert(post_edit_checks, e)
      else
        e.stale = true
      end
    elseif e.type == 'artifact' then
      table.insert(artifact_checks, e)
    elseif e.type == 'user_approval' then
      user_approved = e.ok == true
    end
  end

  local relevant = has_edits and post_edit_checks or all_checks
  local any_fail, any_pass = false, false
  for _, e in ipairs(relevant) do
    if e.ok == false then
      any_fail = true
    elseif e.ok == true then
      any_pass = true
    end
  end
  -- Also check explicit verification failures on artifacts (e.g., missing required output file)
  for _, e in ipairs(artifact_checks) do
    if e.ok == false then
      any_fail = true
    end
  end

  local verification_status = opts.verification_status
  if not verification_status then
    if user_approved == true then
      verification_status = 'passed'
    elseif user_approved == false then
      verification_status = 'failed'
    elseif any_fail then
      verification_status = 'failed'
    elseif any_pass then
      verification_status = 'passed'
    elseif opts.explicit_artifacts_verified == true then
      verification_status = 'passed'
    elseif require_verification or has_edits then
      -- Never mark verified from LLM self-evaluation alone!
      verification_status = 'unverified'
    else
      verification_status = 'not_required'
    end
  end

  -- Guard: cannot claim 'passed' when require_verification is true and ZERO FRESH deterministic positive evidence exists
  local has_det_positive = any_pass or (user_approved == true) or (opts.explicit_artifacts_verified == true)
  if not has_det_positive then
    for _, e in ipairs(evidence) do
      if e.ok == true and not e.stale and OBJECTIVE_EVIDENCE_TYPES[e.type] and (e.type ~= 'artifact' or e.status == 'verified') then
        has_det_positive = true
        break
      end
    end
  end
  if verification_status == 'passed' and require_verification and not has_det_positive then
    verification_status = 'unverified'
  end

  -- 3. Goal status (independent of execution_status: e.g. hypothesis_refuted is a
  --    valid scientific completion, while completed run with low metric can be goal_not_achieved)
  local goal_status = opts.goal_status
  if not goal_status then
    if opts.hypothesis_status == 'supported' then
      goal_status = 'hypothesis_supported'
    elseif opts.hypothesis_status == 'refuted' then
      goal_status = 'hypothesis_refuted'
    elseif opts.hypothesis_status == 'inconclusive' then
      goal_status = 'inconclusive'
    elseif execution_status ~= 'completed' then
      goal_status = 'not_achieved'
    elseif verification_status == 'failed' then
      goal_status = 'not_achieved'
    elseif opts.goal_metric_met == false then
      goal_status = 'not_achieved'
    elseif opts.needs_user == true then
      goal_status = 'partially_achieved'
    elseif verification_status == 'passed' or verification_status == 'not_required' then
      goal_status = 'achieved'
    elseif verification_status == 'unverified' then
      -- Unverified when verification was required: goal is NOT proven achieved
      goal_status = require_verification and 'not_achieved' or 'unknown'
    else
      goal_status = 'unknown'
    end
  end

  -- 4. Failure classification (note: hypothesis_refuted with completed execution is NOT a failure!)
  local is_failure = execution_status == 'failed'
    or execution_status == 'blocked'
    or verification_status == 'failed'
    or goal_status == 'not_achieved'
    or (opts.needs_user == true)
    or (require_verification and verification_status == 'unverified')

  local failure_type, retryable = nil, false
  if is_failure then
    failure_type, retryable = M.classify_failure({
      explicit_failure_type = opts.failure_type,
      state = state,
      reason = opts.reason,
      message = opts.message,
      denials = opts.denials,
      needs_user = opts.needs_user,
      evidence = evidence,
      verification_status = verification_status,
      goal_status = goal_status,
    })
    if not failure_type and require_verification and verification_status == 'unverified' then
      failure_type = 'verification_failed'
      retryable = true
    end
  elseif goal_status == 'inconclusive' then
    failure_type = 'inconclusive'
    retryable = true
  end

  local summary = opts.summary
  if not summary or summary == '' then
    local parts = {
      'exec=' .. execution_status,
      'verify=' .. verification_status,
      'goal=' .. goal_status,
    }
    if failure_type then
      table.insert(parts, 'failure=' .. failure_type)
    end
    for i = #evidence, 1, -1 do
      local e = evidence[i]
      if e.type == 'test_result' and (e.passed or e.failed) then
        table.insert(parts, string.format('tests=%d passed/%d failed', e.passed or 0, e.failed or 0))
        break
      elseif e.exit_code ~= nil then
        table.insert(parts, string.format('exit=%d', e.exit_code))
        break
      end
    end
    summary = table.concat(parts, ', ')
  end

  return {
    version = M.VERSION,
    execution_status = execution_status,
    verification_status = verification_status,
    goal_status = goal_status,
    failure_type = failure_type,
    evidence = evidence,
    inferred_notes = inferred_notes,
    objective_verified = verification_status == 'passed' and has_det_positive,
    attempt = attempt,
    retryable = retryable == true,
    failure_signature = M.failure_signature(failure_type, evidence, summary),
    progress_signature = M.progress_signature({
      applied_changes = opts.applied_changes,
      evidence = evidence,
      research_sig = opts.research_sig,
      edit_seq = edit_seq,
    }),
    summary = util.clip(util.redact(tostring(summary)), 800),
  }
end

--- Collect structured evidence directly from a finished Controller task.
---@param ctrl table
---@param task table
---@param summary table
---@param opts {attempt:integer?, require_verification:boolean?, hypothesis_status:string?, goal_metric_met:boolean?, research_sig:string?}?
---@return table result
function M.collect_from_controller(ctrl, task, summary, opts)
  opts = opts or {}
  local evidence = {}
  for _, e in ipairs((task and task.evidence_log) or {}) do
    table.insert(evidence, vim.deepcopy(e))
  end

  -- Fallback: if checks exist on task without evidence_log entries (e.g. legacy mock tests)
  if #evidence == 0 and task and type(task.checks) == 'table' then
    for _, c in ipairs(task.checks) do
      local parsed = M.parse_command_output(c.command, c.summary, c.ok and 0 or 1)
      table.insert(evidence, {
        type = parsed.is_test and 'test_result' or (parsed.is_build and 'build_check' or 'command_result'),
        provenance = 'deterministic',
        seq = c.seq or 0,
        ok = c.ok == true,
        exit_code = c.ok and 0 or 1,
        command = c.command,
        passed = parsed.passed,
        failed = parsed.failed,
        summary = c.summary,
      })
    end
  end

  -- Record LLM reviewer verdicts strictly as model_inferred (never deterministic verification)
  if task and type(task.final_check_result) == 'table' then
    table.insert(evidence, {
      type = 'review_verdict',
      provenance = 'model_inferred',
      source = 'final_check:' .. tostring(task.final_check_result.kind or 'critic'),
      ok = task.final_check_result.passed ~= false,
      status = tostring(task.final_check_result.verdict or ''),
      summary = tostring(task.final_check_result.reason or ''),
    })
  end
  if task and type(task.supervisor_result) == 'table' then
    table.insert(evidence, {
      type = 'review_verdict',
      provenance = 'model_inferred',
      source = 'supervisor',
      ok = task.supervisor_result.verdict == 'done',
      status = tostring(task.supervisor_result.verdict or ''),
      summary = tostring(task.supervisor_result.reason or ''),
    })
  end

  -- Detect hypothesis resolution from Research Ledger if active
  local hyp_status = opts.hypothesis_status
  local research_sig = opts.research_sig
  if ctrl and ctrl.ledger then
    local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
    if ok_rl then
      local snap = RL.progress_snapshot(ctrl.ledger, ctrl.experiments)
      if snap and type(snap.hypotheses) == 'table' then
        local hparts = {}
        for id, sig in pairs(snap.hypotheses) do
          table.insert(hparts, id .. ':' .. tostring(sig))
        end
        table.sort(hparts)
        research_sig = research_sig or table.concat(hparts, '|')
      end
      if not hyp_status and task and task.research_hyp_snap then
        -- Check if a hypothesis transitioned to supported / refuted during this task
        local hyps = RL.list(ctrl.ledger, 'hypothesis')
        for _, h in ipairs(hyps) do
          local st = h.fields and h.fields.status
          local prev = task.research_hyp_snap[h.id]
          if (st == 'supported' or st == 'refuted') and st ~= prev then
            hyp_status = st
            table.insert(evidence, {
              type = 'research_ledger',
              provenance = 'deterministic',
              source = h.id,
              ok = true,
              status = st,
              summary = string.format('%s -> %s', h.id, st),
            })
            break
          end
        end
      end
    end
  end

  local applied = {}
  if task and type(task.shared_context) == 'table' and type(task.shared_context.applied_changes) == 'table' then
    applied = vim.deepcopy(task.shared_context.applied_changes)
  elseif summary and type(summary.changes) == 'table' and type(summary.changes.files) == 'table' then
    applied = vim.deepcopy(summary.changes.files)
  end
  -- Include objectively observed external runtime filesystem changes
  local ext_diffs = (task and type(task.external_diff_files) == 'table' and task.external_diff_files)
    or (summary and type(summary.external_diff_files) == 'table' and summary.external_diff_files)
    or nil
  if ext_diffs then
    local seen = {}
    for _, f in ipairs(applied) do
      seen[f] = true
    end
    for _, d in ipairs(ext_diffs) do
      local p = type(d) == 'table' and d.path or tostring(d)
      if p ~= '' and not seen[p] then
        seen[p] = true
        table.insert(applied, p)
      end
    end
  end

  -- External runtime self-reported completion text is strictly `model_inferred`,
  -- NEVER objective verification.
  local rt_id = (task and task.runtime_id) or (summary and summary.runtime_id) or 'native'
  if rt_id ~= 'native' and task and type(task.runtime_result) == 'table' then
    table.insert(evidence, {
      type = 'runtime_output',
      provenance = 'model_inferred',
      source = 'external_runtime:' .. tostring(rt_id),
      ok = task.runtime_result.status == 'completed',
      status = tostring(task.runtime_result.status or ''),
      summary = util.clip(tostring(task.runtime_result.text or task.runtime_result.error or ''), 300),
    })
  end

  local has_edits = (task and task.edit_seq ~= nil) or (#applied > 0)
  local needs_user = (task and task.supervisor_result and task.supervisor_result.verdict == 'need_user')
    or (summary and (summary.director_clarify == true or summary.director_review == true))

  local out = M.build_result({
    state = summary and summary.state or 'COMPLETED',
    reason = summary and summary.reason or nil,
    message = summary and summary.message or nil,
    attempt = opts.attempt or 1,
    require_verification = opts.require_verification,
    has_edits = has_edits,
    edit_seq = task and task.edit_seq or 0,
    denials = task and task.denials or 0,
    needs_user = needs_user,
    hypothesis_status = hyp_status,
    goal_metric_met = opts.goal_metric_met,
    evidence = evidence,
    applied_changes = applied,
    research_sig = research_sig,
  })
  out.runtime_id = rt_id
  out.runtime_version = (task and task.runtime_version) or (summary and summary.runtime_version) or nil
  out.runtime_session_id = (task and task.runtime_session_id) or (summary and summary.runtime_session_id) or nil
  return out
end

--- Create mutable loop state tracking attempts, streaks, and stop guards.
---@param opts {max_attempts:integer?, max_same_failure:integer?, max_no_progress:integer?, max_duration_ms:integer?, allow_replan:boolean?}?
---@return table state
function M.new_state(opts)
  opts = opts or {}
  return {
    attempt = 0,
    max_attempts = math.max(1, tonumber(opts.max_attempts) or 3),
    max_same_failure = math.max(1, tonumber(opts.max_same_failure) or 2),
    max_no_progress = math.max(1, tonumber(opts.max_no_progress) or 2),
    max_duration_ms = opts.max_duration_ms and math.max(1000, tonumber(opts.max_duration_ms)) or nil,
    allow_replan = opts.allow_replan == true,
    started_ms = util.now(),
    same_failure_streak = 0,
    no_progress_streak = 0,
    last_failure_sig = nil,
    last_progress_sig = nil,
    history = {},
  }
end

--- Decide the next loop transition (`SUCCESS | RETRY | REPAIR | REPLAN | NEED_USER | STOP`)
--- and update `state` deterministically.
---@param result table structured result from `M.build_result`
---@param state table loop state from `M.new_state`
---@param opts {budget_exceeded:boolean?, budget_reason:string?, user_stopped:boolean?, now_ms:integer?}?
---@return {action:string, reason:string, failure_type:string?, attempt:integer, feedback:string?}
function M.decide_transition(result, state, opts)
  opts = opts or {}
  state.attempt = (tonumber(state.attempt) or 0) + 1
  local now = tonumber(opts.now_ms) or util.now()

  -- Update failure & progress streaks BEFORE checking thresholds
  if result.failure_signature then
    if state.last_failure_sig and state.last_failure_sig == result.failure_signature then
      state.same_failure_streak = (state.same_failure_streak or 0) + 1
    else
      state.same_failure_streak = 1
      state.last_failure_sig = result.failure_signature
    end
  else
    state.same_failure_streak = 0
    state.last_failure_sig = nil
  end

  if result.progress_signature then
    if state.last_progress_sig and state.last_progress_sig == result.progress_signature then
      state.no_progress_streak = (state.no_progress_streak or 0) + 1
    else
      state.no_progress_streak = 0
      state.last_progress_sig = result.progress_signature
    end
  end

  local function finish(action, reason)
    local dec = {
      action = action,
      reason = reason,
      failure_type = result.failure_type,
      attempt = state.attempt,
    }
    if action == 'RETRY' or action == 'REPAIR' then
      dec.feedback = M.format_feedback(result, dec, state)
    end
    table.insert(state.history, {
      attempt = state.attempt,
      execution_status = result.execution_status,
      verification_status = result.verification_status,
      goal_status = result.goal_status,
      failure_type = result.failure_type,
      action = action,
      reason = reason,
    })
    return dec
  end

  -- 1. Hard stops: user cancellation, pause, budget, time
  if opts.user_stopped or result.execution_status == 'cancelled' then
    return finish('STOP', 'cancelled by user')
  end
  if result.execution_status == 'paused' then
    return finish('STOP', 'execution paused')
  end
  if opts.budget_exceeded or result.failure_type == 'resource_exhausted' then
    return finish('STOP', opts.budget_reason or 'budget or resource limit reached')
  end
  if state.max_duration_ms and (now - (state.started_ms or now)) >= state.max_duration_ms then
    return finish('STOP', 'reached loop duration limit')
  end

  -- 2. Human decision / permission blocks
  if result.failure_type == 'user_decision_required' or result.failure_type == 'permission_blocked' or result.execution_status == 'blocked' then
    return finish('NEED_USER', result.failure_type == 'permission_blocked' and 'blocked by permissions/approval' or 'user decision required')
  end

  -- 3. Scientific hypothesis resolution: a refuted hypothesis with completed
  --    experiment is a SUCCESS of the execution step (not an error to blindly retry)
  if result.goal_status == 'hypothesis_supported' or result.goal_status == 'hypothesis_refuted' then
    if result.verification_status ~= 'failed' then
      return finish('SUCCESS', 'hypothesis resolved (' .. result.goal_status .. ')')
    end
  end

  -- 4. Normal success: completed + objectively verified (or verification not required) + goal achieved
  if result.execution_status == 'completed'
    and (result.verification_status == 'passed' or result.verification_status == 'not_required')
    and result.goal_status == 'achieved'
  then
    return finish('SUCCESS', 'verified completion')
  end

  -- 5. Unrecoverable / non-retryable
  if not result.retryable then
    if state.allow_replan and (result.goal_status == 'not_achieved' or result.goal_status == 'inconclusive') then
      return finish('REPLAN', 'current approach did not achieve goal')
    end
    return finish('STOP', 'non-retryable failure: ' .. tostring(result.failure_type or result.execution_status))
  end

  -- 6. Repeated identical failure brake
  if state.same_failure_streak >= state.max_same_failure then
    if state.allow_replan then
      return finish('REPLAN', string.format('same failure (%s) repeated %d times', tostring(result.failure_type), state.same_failure_streak))
    end
    return finish('STOP', string.format('same failure (%s) repeated %d times without resolution', tostring(result.failure_type), state.same_failure_streak))
  end

  -- 7. No-progress brake (only after at least 1 retry attempt)
  if state.attempt >= 2 and state.no_progress_streak >= state.max_no_progress then
    if state.allow_replan then
      return finish('REPLAN', string.format('no structural progress for %d consecutive attempts', state.no_progress_streak))
    end
    return finish('STOP', string.format('no structural progress for %d consecutive attempts', state.no_progress_streak))
  end

  -- 8. Attempt budget cap
  if state.attempt >= state.max_attempts then
    if state.allow_replan then
      return finish('REPLAN', string.format('exhausted %d attempt(s) (%s)', state.max_attempts, tostring(result.failure_type or 'unverified')))
    end
    return finish('STOP', string.format('reached max_attempts (%d)', state.max_attempts))
  end

  -- 9. Transient environment error -> RETRY; actionable failure -> REPAIR
  if result.failure_type == 'environment_error' then
    return finish('RETRY', string.format('transient environment error on attempt %d/%d', state.attempt, state.max_attempts))
  end
  return finish('REPAIR', string.format('repairing %s (attempt %d/%d)', tostring(result.failure_type or 'verification_failed'), state.attempt, state.max_attempts))
end

--- Build structured feedback passed into the next attempt on RETRY or REPAIR.
---@param result table
---@param transition table
---@param state table?
---@return string
function M.format_feedback(result, transition, state)
  local max_a = state and state.max_attempts or result.attempt
  local lines = {
    string.format('[Evidence-driven Loop — %s (attempt %d/%d)]', tostring(transition.action or 'REPAIR'), (tonumber(result.attempt) or 1) + 1, max_a),
    string.format(
      'Previous attempt status: execution=%s, verification=%s, goal=%s%s.',
      tostring(result.execution_status),
      tostring(result.verification_status),
      tostring(result.goal_status),
      result.failure_type and (', failure_type=' .. tostring(result.failure_type)) or ''
    ),
  }
  if result.summary and result.summary ~= '' then
    table.insert(lines, 'Summary: ' .. result.summary)
  end
  local ev_lines = {}
  for i = math.max(1, #(result.evidence or {}) - 4), #(result.evidence or {}) do
    local e = result.evidence[i]
    if e then
      local bits = { e.type }
      if e.command then
        table.insert(bits, 'cmd=`' .. e.command .. '`')
      end
      if e.path then
        table.insert(bits, 'path=`' .. e.path .. '`')
      end
      if e.exit_code ~= nil then
        table.insert(bits, 'exit=' .. tostring(e.exit_code))
      end
      if e.passed ~= nil or e.failed ~= nil then
        table.insert(bits, string.format('passed=%s failed=%s', tostring(e.passed or 0), tostring(e.failed or 0)))
      end
      if e.summary and e.summary ~= '' then
        table.insert(bits, util.clip(e.summary, 160))
      end
      table.insert(ev_lines, '- ' .. table.concat(bits, ' · '))
    end
  end
  if #ev_lines > 0 then
    table.insert(lines, 'Observed objective evidence:')
    for _, l in ipairs(ev_lines) do
      table.insert(lines, l)
    end
  end
  if result.verification_status == 'unverified' then
    table.insert(lines, 'Action required: run an objective verification check (tests, build, or artifact validation) so completion is backed by deterministic evidence, not self-assertion.')
  elseif transition.action == 'RETRY' then
    table.insert(lines, 'Action required: diagnose and recover from the transient environment failure, then re-verify objectively.')
  else
    table.insert(lines, 'Action required: fix the concrete failure above without repeating the exact same failing action, then re-run objective verification.')
  end
  return table.concat(lines, '\n')
end

--- Compact one-line summary for timeline / Task Board / status displays.
---@param result table?
---@return string
function M.one_line(result)
  if type(result) ~= 'table' then
    return 'no evidence'
  end
  local base = string.format(
    'exec=%s · verify=%s · goal=%s',
    tostring(result.execution_status or '?'),
    tostring(result.verification_status or '?'),
    tostring(result.goal_status or '?')
  )
  if result.failure_type then
    base = base .. ' · fail=' .. tostring(result.failure_type)
  end
  if result.objective_verified then
    base = base .. ' · verified'
  end
  return base
end

return M
