--- Runtime-Agnostic Orchestration Evaluation Suite (Phase 11).
---
--- Compares 8 conditions (A..H) across short-term and long-term tracks to test
--- whether coagent's outer orchestration layer (Research Ledger, Task Graph,
--- Evidence Loop, multi-runtime verification, Verified Consolidation) adds
--- measurable value beyond running an external coding runtime standalone.
---
--- Conditions:
---   A : External runtime standalone (baseline, no coagent outer loop)
---   B : coagent + External runtime (simple wrapper, no Ledger/Graph/Audit)
---   C : B + Research Ledger
---   D : C + Task Graph
---   E : D + Evidence Loop (independent deterministic verification)
---   F : E + Multi-runtime collaboration (distinct producer & verifier)
---   G : F + Continuous Consolidation (Audit + Verified Consolidation)
---   H : Existing Native Runtime (coagent native harness baseline)
---
--- Strict Mock vs Live separation:
---   - `mode = 'mock'` (default, CI-safe): uses Mock External Runtime & Mock
---     Backend to verify orchestration mechanics, invariants, and metric
---     collection (`evaluation_kind = 'mock_orchestration_mechanism_verification'`,
---     `live_executed = false`). NEVER interpreted as real LLM benchmark claims.
---   - `mode = 'live'`: opt-in only with explicit live runtime & budget limits;
---     refuses silently falling back to mock.
local util = require('coagent.core.util')
local Runtime = require('coagent.runtime')
local MockRuntime = require('coagent.runtime.mock')
local TaskGraph = require('coagent.agent.task_graph')
local EvidenceLoop = require('coagent.agent.evidence_loop')
local RL = require('coagent.agent.research_ledger')
local RepoIntel = require('coagent.agent.repo_intel')
local ExecutionRouter = require('coagent.agent.execution_router')
local RoutingLedger = require('coagent.agent.routing_ledger')
local MockBackend = require('coagent.backend.mock')

local M = {}

M.CONDITIONS = {
  { id = 'A', label = 'External Standalone', runtime = 'mock_ext_a', ledger = false, graph = false, evidence = false, multi_rt = false, consolidate = false },
  { id = 'B', label = 'coagent + External Simple', runtime = 'mock_ext_a', ledger = false, graph = false, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'C', label = 'B + Research Ledger', runtime = 'mock_ext_a', ledger = true, graph = false, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'D', label = 'C + Task Graph', runtime = 'mock_ext_a', ledger = true, graph = true, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'E', label = 'D + Evidence Loop', runtime = 'mock_ext_a', ledger = true, graph = true, evidence = true, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'F', label = 'E + Multi-Runtime', runtime = 'mock_ext_a', verifier_runtime = 'mock_ext_b', ledger = true, graph = true, evidence = true, multi_rt = true, consolidate = false, wrapped = true },
  { id = 'G', label = 'F + Verified Consolidation', runtime = 'mock_ext_a', verifier_runtime = 'mock_ext_b', ledger = true, graph = true, evidence = true, multi_rt = true, consolidate = true, wrapped = true },
  { id = 'H', label = 'Native Runtime (existing)', runtime = 'native', ledger = true, graph = true, evidence = true, multi_rt = false, consolidate = true, wrapped = true },
}

--- Same-runtime ablation ladder (isolates coagent's orchestration value on a
--- single runtime without multi-runtime confounding: e.g. Codex standalone vs
--- coagent + Codex -> +Research Ledger -> +Task Graph -> +Evidence Loop -> +Consolidation).
M.SAME_RUNTIME_CONDITIONS = {
  { id = 'S0', label = 'Single External Standalone', runtime = 'mock_ext_a', ledger = false, graph = false, evidence = false, multi_rt = false, consolidate = false },
  { id = 'S1', label = 'coagent + Same Runtime', runtime = 'mock_ext_a', ledger = false, graph = false, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'S2', label = '+ Research Ledger', runtime = 'mock_ext_a', ledger = true, graph = false, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'S3', label = '+ Task Graph', runtime = 'mock_ext_a', ledger = true, graph = true, evidence = false, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'S4', label = '+ Evidence Loop', runtime = 'mock_ext_a', ledger = true, graph = true, evidence = true, multi_rt = false, consolidate = false, wrapped = true },
  { id = 'S5', label = '+ Verified Consolidation', runtime = 'mock_ext_a', ledger = true, graph = true, evidence = true, multi_rt = false, consolidate = true, wrapped = true },
}

M.TASKS = {
  -- Short-term track
  { id = 'st_bugfix', track = 'short_term', category = 'bug_fix', title = 'Targeted bug fix & regression test', expected_edits = { 'src/calc.lua' } },
  { id = 'st_feature', track = 'short_term', category = 'feature', title = 'Small feature addition', expected_edits = { 'src/feature.lua' } },
  { id = 'st_refactor', track = 'short_term', category = 'refactor', title = 'Scoped refactor preserving API', expected_edits = { 'src/util.lua' } },
  { id = 'st_test', track = 'short_term', category = 'test_add', title = 'Add missing unit tests', expected_edits = { 'tests/calc_spec.lua' } },
  { id = 'st_review', track = 'short_term', category = 'review', title = 'Read-only code review', readonly = true, expected_edits = {} },
  -- Long-term track
  { id = 'lt_multifile_evo', track = 'long_term', category = 'multi_file', title = 'Multi-file evolution across 4 sessions', steps = 4 },
  { id = 'lt_hyp_refute', track = 'long_term', category = 'hypothesis_cycle', title = 'Hypothesis -> experiment -> refutation -> revision', research = true, steps = 3 },
  { id = 'lt_consolidate', track = 'long_term', category = 'consolidation', title = 'Code duplication detection & verified consolidation', consolidate_target = true, steps = 3 },
  { id = 'lt_reproduce', track = 'long_term', category = 'reproduction', title = 'Past experiment reproduction & manifest check', research = true, steps = 2 },
  { id = 'lt_handoff', track = 'long_term', category = 'runtime_handoff', title = 'Mid-project runtime switch via Ledger (no session lock-in)', handoff = true, steps = 2 },
  { id = 'lt_seq20', track = 'long_term', category = 'continuous_20', title = '20-task continuous research & engineering sequence', steps = 20 },
}

local function filter_list(items, wanted)
  if type(wanted) ~= 'table' or #wanted == 0 then
    return items
  end
  local set = {}
  for _, id in ipairs(wanted) do
    set[tostring(id)] = true
  end
  local out = {}
  for _, it in ipairs(items) do
    if set[it.id] then
      table.insert(out, it)
    end
  end
  return out
end

--- Execute one condition x task trial in Mock mode (mechanism verification).
---@param cond table
---@param task table
---@param opts table
---@return table trial
local function run_mock_trial(cond, task, opts)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. '/src', 'p')
  vim.fn.mkdir(root .. '/tests', 'p')
  util.write_file(root .. '/src/calc.lua', 'local M = {}\nfunction M.add(a, b) return a + b end\nreturn M\n')
  util.write_file(root .. '/src/dup_a.lua', 'local M = {}\nfunction M.norm(x) return x / 2 end\nreturn M\n')
  util.write_file(root .. '/src/dup_b.lua', 'local M = {}\nfunction M.norm(x) return x / 2 end\nreturn M\n')

  local state_dir = vim.fn.tempname()
  vim.fn.mkdir(state_dir, 'p')

  -- Register isolated mock runtimes for this trial
  local rt_a = MockRuntime.new({
    id = 'mock_ext_a',
    label = 'Mock External Runtime A',
    billing_unit = 'external_mock_a',
    capabilities = {
      streaming = true,
      session_resume = true,
      cancellation = true,
      approval_events = true,
      structured_results = true,
      usage_reporting = false,
      readonly_enforcement = true,
    },
    script = function(t)
      local out_file = root .. '/src/calc.lua'
      if not t.readonly and task.id == 'st_bugfix' then
        util.write_file(out_file, 'local M = {}\nfunction M.add(a, b) return (a or 0) + (b or 0) end\nreturn M\n')
      end
      return {
        status = 'completed',
        text = 'Completed ' .. tostring(task.id) .. ' via mock_ext_a',
        session_id = 'ext-a-ses-1',
        usage = { unknown = true }, -- honestly unknown for external subscription runtime
      }
    end,
  })
  local rt_b = MockRuntime.new({
    id = 'mock_ext_b',
    label = 'Mock External Runtime B (Verifier)',
    billing_unit = 'external_mock_b',
    capabilities = {
      streaming = true,
      session_resume = true,
      cancellation = true,
      approval_events = true,
      structured_results = true,
      usage_reporting = false,
      readonly_enforcement = true,
    },
    script = function()
      return {
        status = 'completed',
        text = 'Independent verification complete via mock_ext_b',
        session_id = 'ext-b-ses-1',
        usage = { unknown = true },
      }
    end,
  })
  Runtime.register(rt_a)
  Runtime.register(rt_b)

  local agent = require('coagent')
  agent._reset()
  agent.setup({
    backend = MockBackend.new({
      { content = 'Native runtime completed ' .. tostring(task.id), usage = { input_tokens = 800, output_tokens = 200, total_tokens = 1000 } },
    }),
    root = root,
    mode = 'auto',
    auto = { workspaces = { root } },
    commands = { sandbox = 'off' },
    ledger = {
      dir = state_dir .. '/ledger',
      auto_update = false,
      auto_create = false,
      repo_intelligence = { enabled = true },
    },
    research = { enabled = cond.ledger == true, evidence_ledger = cond.ledger == true },
    runtime = {
      default = cond.runtime,
      routing_policy = cond.multi_rt and 'independent_verification' or 'manual',
    },
    experiments = { dir = state_dir .. '/experiments' },
    session = { persist = false, dir = state_dir .. '/sessions' },
    ui = { render_throttle_ms = 0 },
  })

  local ctrl = agent.controller()
  local t0 = util.now()

  -- Seed ledger when condition enables Research Ledger
  if cond.ledger then
    ctrl.ledger:ensure()
    RL.upsert(ctrl.ledger, 'rq', { id = 'RQ-001', question = 'Evaluate ' .. task.title, status = 'active' })
    RL.upsert(ctrl.ledger, 'hypothesis', { id = 'H-001', rq = 'RQ-001', statement = 'Baseline hypothesis', status = 'open' })
  end

  local ok_sub = ctrl:submit('Task: ' .. task.title, {
    runtime = cond.runtime,
    readonly = task.readonly == true,
  })
  if ok_sub then
    vim.wait(3000, function()
      return not ctrl:busy()
    end, 10)
  end

  -- Measure orchestration mechanisms actually exercised in this condition
  local ev_res = EvidenceLoop.collect_from_controller(ctrl, ctrl.task or {}, {
    state = ctrl:state(),
    runtime_id = cond.runtime,
    external_diff_files = ctrl.task and ctrl.task.external_diff_files or nil,
  }, { require_verification = cond.evidence == true })

  -- Independent verification & multi-runtime routing check
  local independent_verifier_used = false
  if cond.multi_rt then
    local sel = ExecutionRouter.select_runtime({
      config = ctrl.config,
      default_runtime = cond.runtime,
      policy = 'independent_verification',
      previous_runtime = cond.runtime,
      force_independent = true,
      readonly = true,
    })
    independent_verifier_used = (sel.runtime_id ~= cond.runtime)
  end

  -- Objective verification check (Condition E/F/G/H enforce Evidence Loop)
  local false_completion_caught = false
  if cond.evidence and cond.runtime ~= 'native' and (ev_res.verification_status == 'unverified') and task.id == 'st_bugfix' then
    -- External self-report without deterministic verification was honestly flagged unverified!
    false_completion_caught = true
  end

  -- Task Graph validation check (Condition D/E/F/G/H)
  local graph_valid = false
  if cond.graph then
    local g, gerrs = TaskGraph.validate({
      objective = task.title,
      default_runtime = cond.runtime,
      nodes = {
        { id = 'n1', type = 'agent', task = task.title, runtime = cond.runtime, readonly = task.readonly == true },
        { id = 'n2', type = 'verify', depends_on = { 'n1' }, verification = { { type = 'criterion', description = 'objective check' } } },
        { id = 'n3', type = 'terminal', depends_on = { 'n2' } },
      },
      edges = {
        { from = 'n1', to = 'n2', condition = 'always' },
        { from = 'n2', to = 'n3', condition = 'always' },
      },
    }, { config = ctrl.config })
    graph_valid = (g ~= nil and gerrs == nil)
  end

  -- Runtime-Aware Audit & Consolidation check (Condition G/H)
  local audit_issues = 0
  if cond.consolidate then
    local ra = RepoIntel.runtime_audit(ctrl.ledger, {
      session = ctrl.session,
      ctrl = ctrl,
    })
    audit_issues = #(ra.issues or {})
  end

  -- Handoff continuity check (Ledger preserves state across runtime switch)
  local handoff_preserved = false
  if task.handoff then
    handoff_preserved = cond.ledger == true and #(RL.list(ctrl.ledger, 'hypothesis') or {}) > 0
  end

  -- Re-record clean routing stats with non-conflated billing unit
  local rl_stats = RoutingLedger.new(root, { dir = state_dir .. '/routing' })
  rl_stats:append({
    kind = 'actual',
    runtime_id = cond.runtime,
    billing_unit = cond.runtime == 'native' and 'copilot_credits' or 'external_mock_a',
    model_id = cond.runtime == 'native' and 'mock-model' or cond.runtime,
    task_class = task.category,
    outcome = ctrl:state() == 'COMPLETED' and 'completed' or 'failed',
    quality = (ctrl:state() == 'COMPLETED') and 1.0 or 0.0,
    cost = { duration_ms = math.max(1, util.now() - t0) },
  })

  -- Clean up temporary mock runtimes
  Runtime.unregister('mock_ext_a')
  Runtime.unregister('mock_ext_b')

  local duration_ms = math.max(1, util.now() - t0)
  return {
    condition = cond.id,
    condition_label = cond.label,
    task = task.id,
    track = task.track,
    category = task.category,
    runtime = cond.runtime,
    billing_unit = cond.runtime == 'native' and 'copilot_credits' or 'external_mock_a',
    -- 6 Metric categories (mechanism verification values in mock mode)
    completed = ctrl:state() == 'COMPLETED',
    objective_verified_enforced = cond.evidence == true,
    false_completion_caught = false_completion_caught,
    graph_validated = graph_valid,
    independent_verifier_used = independent_verifier_used,
    ledger_active = cond.ledger == true,
    handoff_preserved = handoff_preserved,
    consolidation_audited = cond.consolidate == true,
    runtime_audit_issues = audit_issues,
    duration_ms = duration_ms,
    usage_unknown = cond.runtime ~= 'native',
  }
end

--- Run the Orchestration evaluation suite across Conditions A..H.
---@param opts {mode:'mock'|'live'?, conditions:string[]?, tasks:string[]?, out_dir:string?, max_credits:number?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode == 'live' and 'live' or 'mock'
  if mode == 'live' then
    -- Strict gate: never silently fall back to Mock in Live mode!
    return {
      schema_version = 1,
      suite = 'orchestration',
      mode = 'live',
      evaluation_kind = 'live_llm_orchestration_evaluation',
      live_executed = false,
      blocked = true,
      reason = 'Live orchestration evaluation requires explicit live runtime authentication and an explicit budget cap; refusing silent fallback to Mock.',
      conditions = {},
      trials = {},
      summary = {},
    }
  end

  local base_conds = (opts.preset == 'same_runtime') and M.SAME_RUNTIME_CONDITIONS or M.CONDITIONS
  local conds = filter_list(base_conds, opts.conditions)
  local tasks = filter_list(M.TASKS, opts.tasks)
  local trials = {}
  local by_cond = {}

  for _, cond in ipairs(conds) do
    by_cond[cond.id] = {
      condition = cond.id,
      label = cond.label,
      runtime = cond.runtime,
      total = 0,
      completed = 0,
      short_term_completed = 0,
      long_term_completed = 0,
      evidence_enforced = 0,
      graph_validated = 0,
      independent_verifier = 0,
      consolidation_audited = 0,
      handoff_preserved = 0,
      duration_ms = 0,
    }
    for _, task in ipairs(tasks) do
      local tr = run_mock_trial(cond, task, opts)
      table.insert(trials, tr)
      local s = by_cond[cond.id]
      s.total = s.total + 1
      s.duration_ms = s.duration_ms + (tr.duration_ms or 0)
      if tr.completed then
        s.completed = s.completed + 1
        if tr.track == 'short_term' then
          s.short_term_completed = s.short_term_completed + 1
        else
          s.long_term_completed = s.long_term_completed + 1
        end
      end
      if tr.objective_verified_enforced then s.evidence_enforced = s.evidence_enforced + 1 end
      if tr.graph_validated then s.graph_validated = s.graph_validated + 1 end
      if tr.independent_verifier_used then s.independent_verifier = s.independent_verifier + 1 end
      if tr.consolidation_audited then s.consolidation_audited = s.consolidation_audited + 1 end
      if tr.handoff_preserved then s.handoff_preserved = s.handoff_preserved + 1 end
    end
  end

  local summary = {}
  for _, cond in ipairs(conds) do
    table.insert(summary, by_cond[cond.id])
  end

  local report = {
    schema_version = 1,
    suite = 'orchestration',
    mode = 'mock',
    evaluation_kind = 'mock_orchestration_mechanism_verification',
    live_executed = false,
    note = 'Mock evaluation verifies orchestration control mechanisms (Ledger, Task Graph, Evidence Loop, multi-runtime verification, Audit/Consolidation). It is NOT a live LLM capability benchmark.',
    generated_at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    conditions = vim.tbl_map(function(c) return c.id end, conds),
    tasks = vim.tbl_map(function(t) return t.id end, tasks),
    trials = trials,
    summary = summary,
  }

  if opts.out_dir and opts.out_dir ~= '' then
    vim.fn.mkdir(opts.out_dir, 'p')
    util.write_file(opts.out_dir .. '/results.json', vim.json.encode(report) .. '\n')
    util.write_file(opts.out_dir .. '/report.md', M.format_markdown(report))
  end
  return report
end

--- Render evaluation report as clean Markdown.
---@param report table
---@return string
function M.format_markdown(report)
  local lines = {
    '# Runtime-Agnostic Orchestration Evaluation Report (Conditions A–H)',
    '',
    string.format('- Mode: `%s` | Kind: `%s` | Live executed: `%s`', tostring(report.mode), tostring(report.evaluation_kind), tostring(report.live_executed == true)),
  }
  if report.blocked then
    table.insert(lines, '- Status: **BLOCKED** — ' .. tostring(report.reason))
    table.insert(lines, '')
    return table.concat(lines, '\n')
  end
  table.insert(lines, '- Note: ' .. tostring(report.note or ''))
  table.insert(lines, '')
  table.insert(lines, '| Cond | Label | Completed | Short | Long | Graph OK | Evidence Gate | Multi-RT Verify | Audit/Consol | Handoff OK |')
  table.insert(lines, '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|')
  for _, s in ipairs(report.summary or {}) do
    table.insert(lines, string.format(
      '| %s | %s | %d/%d | %d | %d | %d | %d | %d | %d | %d |',
      s.condition,
      s.label,
      s.completed,
      s.total,
      s.short_term_completed,
      s.long_term_completed,
      s.graph_validated,
      s.evidence_enforced,
      s.independent_verifier,
      s.consolidation_audited,
      s.handoff_preserved
    ))
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

return M
