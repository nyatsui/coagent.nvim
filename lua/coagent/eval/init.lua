--- Reproducible evaluation & comparison harness for coagent.nvim extensions:
--- compares Baseline and Conditions A..E across isolated temporary workspaces.
---
--- Conditions:
---   Baseline : standard harness + auto context   + repo_intelligence OFF
---   A        : standard harness + auto context   + repo_intelligence ON
---   B        : minimal harness  + auto context   + repo_intelligence OFF
---   C        : standard harness + agent context  + repo_intelligence OFF
---   D        : minimal harness  + agent context  + repo_intelligence OFF
---   E        : minimal harness  + agent context  + repo_intelligence ON
---
--- Modes:
---   - `mock` (default, CI-safe): deterministic scripted backend verifying the
---     full harness pipeline, tool routing, isolation, and metric collection.
---   - `live` (opt-in only): real CopilotChat backend; requires authenticated
---     Neovim CopilotChat session.
---
--- Metric honesty: fields not reported by the backend (e.g. cached_tokens or
--- input/output breakdown when unavailable) are stored as `vim.NIL` (JSON null)
--- and rendered as `n/a` in Markdown — never fabricated.
local util = require('coagent.core.util')
local Context = require('coagent.agent.context')
local Prompt = require('coagent.agent.prompt')
local Mock = require('coagent.backend.mock')
local Tasks = require('coagent.eval.tasks')

local M = {}

M.CONDITIONS = {
  { id = 'Baseline', harness = 'standard', context_management = 'auto', repo_intelligence = false, label = 'Standard + AutoCtx' },
  { id = 'A', harness = 'standard', context_management = 'auto', repo_intelligence = true, label = 'Standard + AutoCtx + RepoIntel' },
  { id = 'B', harness = 'minimal', context_management = 'auto', repo_intelligence = false, label = 'Minimal + AutoCtx' },
  { id = 'C', harness = 'standard', context_management = 'agent', repo_intelligence = false, label = 'Standard + SelfCtx' },
  { id = 'D', harness = 'minimal', context_management = 'agent', repo_intelligence = false, label = 'Minimal + SelfCtx' },
  { id = 'E', harness = 'minimal', context_management = 'agent', repo_intelligence = true, label = 'Minimal + SelfCtx + RepoIntel' },
}

M.DIRECTOR_CONDITIONS = {
  { id = 'Director_OFF', harness = 'standard', context_management = 'auto', repo_intelligence = true, prompt_director = false, label = 'Prompt Director OFF' },
  { id = 'Director_ON', harness = 'standard', context_management = 'auto', repo_intelligence = true, prompt_director = true, label = 'Prompt Director ON (auto)' },
}

M.RESEARCH_CONDITIONS = {
  { id = 'Normal_Mode', harness = 'standard', context_management = 'auto', repo_intelligence = true, research = false, label = 'Normal Mode (research OFF)' },
  { id = 'Research_Mode', harness = 'standard', context_management = 'auto', repo_intelligence = true, research = true, label = 'Research Mode (hybrid ON)' },
}

local function create_workspace(files)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  for rel, content in pairs(files or {}) do
    local p = root .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(p), 'p')
    util.write_file(p, content)
  end
  return vim.uv.fs_realpath(root) or root
end

local function select_list(all, filter)
  if not filter or #filter == 0 then
    return all
  end
  local want = {}
  for _, id in ipairs(filter) do
    want[id] = true
  end
  local out = {}
  for _, item in ipairs(all) do
    if want[item.id] then
      table.insert(out, item)
    end
  end
  return out
end

local function num_or_nil(v)
  return type(v) == 'number' and v or vim.NIL
end

local function fmt_num(v)
  if v == nil or v == vim.NIL then
    return 'n/a'
  end
  return tostring(v)
end

local function fmt_bool(v)
  if v == nil or v == vim.NIL then
    return 'n/a'
  end
  return v and 'yes' or 'no'
end

--- Run a single isolated (condition, task) trial and return structured metrics.
---@param cond table
---@param task table
---@param opts {mode:'mock'|'live'?, timeout_ms:integer?, model:string?}
---@return table trial
function M.run_trial(cond, task, opts)
  opts = opts or {}
  local mode = opts.mode or 'mock'
  local timeout_ms = tonumber(opts.timeout_ms) or 15000

  local root = create_workspace(task.files)
  local state_dir = vim.fn.tempname()
  vim.fn.mkdir(state_dir, 'p')

  local agent = require('coagent')
  agent._reset()

  local backend
  if mode == 'mock' then
    backend = Mock.new(task.mock_script(cond, task))
  else
    backend = require('coagent.backend.copilotchat')
  end

  local max_ctx_est = 0
  local prompt_words, prompt_est_tokens = nil, nil
  local auto_compactions = 0

  -- Wrap backend:ask to observe exact request payloads without changing behavior
  local orig_ask = backend.ask
  backend.ask = function(self, req)
    local est = Context.estimate(req.messages or {}, req.system_prompt or '')
    if est > max_ctx_est then
      max_ctx_est = est
    end
    if not prompt_words and type(req.system_prompt) == 'string' then
      local pm = Prompt.measure(req.system_prompt)
      prompt_words = pm.words
      prompt_est_tokens = pm.est_tokens
    end
    return orig_ask(self, req)
  end

  agent.setup({
    backend = backend,
    model = opts.model,
    root = root,
    mode = 'auto',
    auto = {
      workspaces = { root },
      allowed_commands = { { 'python3' }, { 'cat' }, { 'sh' }, { 'pytest' } },
    },
    commands = {
      sandbox = 'off',
    },
    harness = {
      profile = cond.harness,
      minimal = {
        extra_tools = { 'ledger', 'use_skill', 'context', 'recall_output' },
        background = false,
        meter = true,
      },
    },
    context = {
      management = cond.context_management,
      archive_dir = state_dir .. '/archive',
    },
    ledger = {
      dir = state_dir .. '/ledger',
      auto_update = false,
      auto_create = false,
      repo_intelligence = { enabled = cond.repo_intelligence },
    },
    roles = {
      prompt_director = {
        enabled = cond.prompt_director == true,
        mode = cond.director_mode or 'auto',
      },
      supervisor = cond.supervisor == true,
    },
    research = {
      enabled = cond.research == true,
      granularity = cond.research_granularity or 'execution',
    },
    experiments = { dir = state_dir .. '/experiments' },
    session = { persist = false, dir = state_dir .. '/sessions' },
    ui = { render_throttle_ms = 0 },
  })

  local ctrl = agent.controller()
  ctrl.events:on('context_compacted', function()
    auto_compactions = auto_compactions + 1
  end)
  -- Approve routine tool calls inside this throwaway eval workspace automatically
  ctrl.events:on('approval_request', function(item)
    vim.schedule(function()
      ctrl:approve(item.id, { action = 'approve' })
    end)
  end)

  if task.seed_ledger then
    task.seed_ledger(ctrl.ledger, cond)
  end

  local t0 = util.now()
  local submitted, serr = ctrl:submit(task.prompt)
  local timed_out = false
  if submitted then
    local ok_wait = vim.wait(timeout_ms, function()
      return not ctrl:busy()
    end, 10)
    if not ok_wait then
      timed_out = true
      ctrl:stop('eval timeout')
    end
    vim.wait(20)
  end
  local duration_ms = math.max(0, util.now() - t0)

  local v = task.verify(root, ctrl)
  local usage = ctrl.task and ctrl.task.usage or nil
  local ops = ctrl.session and ctrl.session.context_ops or nil
  local stats = ops and ops.stats or {}
  local errors = 0
  if not submitted or timed_out or ctrl:state() == 'FAILED' then
    errors = errors + 1
  end
  for _, item in ipairs(ctrl.session and ctrl.session.items or {}) do
    if item.type == 'tool' and (item.status == 'failed' or item.status == 'denied') then
      errors = errors + 1
    end
  end

  local requests = (usage and usage.requests) or (backend.requests and #backend.requests) or 0
  local tool_calls = (ctrl.task and ctrl.task.tool_calls) or 0
  local compactions = auto_compactions + (stats.drops or 0) + (stats.replaces or 0) + (stats.compacts or 0)
  local dir_stats = ctrl.session and ctrl.session.role_stats and ctrl.session.role_stats.director or nil
  local dir_spec = ctrl.task and ctrl.task.director_spec or nil

  local trial = {
    condition = cond.id,
    condition_label = cond.label,
    task = task.id,
    task_title = task.title,
    mode = mode,
    passed = v.passed == true and not timed_out and submitted == true,
    tests_passed = v.tests_passed == true,
    intent_aligned = v.intent_aligned == nil and vim.NIL or v.intent_aligned,
    scope_creep = v.scope_creep == nil and vim.NIL or v.scope_creep,
    reused_capability = v.reused_capability == nil and vim.NIL or v.reused_capability,
    unnecessary_reimpl = v.unnecessary_reimpl == nil and vim.NIL or v.unnecessary_reimpl,
    supervisor_continuations = (ctrl.task and ctrl.task.supervisor_rounds) or 0,
    director_requests = (dir_stats and dir_stats.requests) or 0,
    director_action = (dir_spec and dir_spec.action) or vim.NIL,
    -- API-reported token fields: nil/null when backend did not report breakdown
    input_tokens = num_or_nil(usage and usage.input_tokens),
    output_tokens = num_or_nil(usage and usage.output_tokens),
    cached_tokens = num_or_nil(usage and usage.cached_tokens),
    max_context_tokens_est = max_ctx_est,
    system_prompt_words = num_or_nil(prompt_words),
    system_prompt_est_tokens = num_or_nil(prompt_est_tokens),
    requests = requests,
    tool_calls = tool_calls,
    duration_ms = duration_ms,
    compactions = compactions,
    restores = stats.restores or 0,
    cache_invalidations = stats.cache_invalidations or 0,
    errors = errors,
    submit_error = serr or vim.NIL,
    state = ctrl:state(),
  }

  backend.ask = orig_ask
  agent._reset()
  vim.fn.delete(root, 'rf')
  vim.fn.delete(state_dir, 'rf')
  return trial
end

--- Run the full comparison matrix across selected conditions and tasks.
---@param opts {mode:'mock'|'live'?, conditions:string[]?, tasks:string[]?, out_dir:string?, model:string?, timeout_ms:integer?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode or 'mock'
  local conditions = opts._conditions or select_list(M.CONDITIONS, opts.conditions)
  local tasks = opts._tasks or select_list(Tasks.TASKS, opts.tasks)

  local trials = {}
  local by_cond = {}
  for _, cond in ipairs(conditions) do
    local agg = {
      id = cond.id,
      label = cond.label,
      harness = cond.harness,
      context_management = cond.context_management,
      repo_intelligence = cond.repo_intelligence,
      total = 0,
      passed = 0,
      intent_aligned = 0,
      intent_applicable = 0,
      scope_creep = 0,
      reused = 0,
      reused_applicable = 0,
      unnecessary_reimpl = 0,
      supervisor_continuations = 0,
      director_requests = 0,
      requests = 0,
      tool_calls = 0,
      max_context_tokens_est = 0,
      system_prompt_words = nil,
      compactions = 0,
      restores = 0,
      cache_invalidations = 0,
      errors = 0,
      duration_ms = 0,
    }
    for _, task in ipairs(tasks) do
      local tr = M.run_trial(cond, task, opts)
      table.insert(trials, tr)
      agg.total = agg.total + 1
      if tr.passed then
        agg.passed = agg.passed + 1
      end
      if tr.intent_aligned ~= vim.NIL then
        agg.intent_applicable = agg.intent_applicable + 1
        if tr.intent_aligned == true then
          agg.intent_aligned = agg.intent_aligned + 1
        end
      end
      if tr.scope_creep == true then
        agg.scope_creep = agg.scope_creep + 1
      end
      agg.supervisor_continuations = agg.supervisor_continuations + (tr.supervisor_continuations or 0)
      agg.director_requests = agg.director_requests + (tr.director_requests or 0)
      if tr.reused_capability ~= vim.NIL then
        agg.reused_applicable = agg.reused_applicable + 1
        if tr.reused_capability == true then
          agg.reused = agg.reused + 1
        end
      end
      if tr.unnecessary_reimpl == true then
        agg.unnecessary_reimpl = agg.unnecessary_reimpl + 1
      end
      agg.requests = agg.requests + (tr.requests or 0)
      agg.tool_calls = agg.tool_calls + (tr.tool_calls or 0)
      if (tr.max_context_tokens_est or 0) > agg.max_context_tokens_est then
        agg.max_context_tokens_est = tr.max_context_tokens_est
      end
      if not agg.system_prompt_words and tr.system_prompt_words ~= vim.NIL then
        agg.system_prompt_words = tr.system_prompt_words
      end
      agg.compactions = agg.compactions + (tr.compactions or 0)
      agg.restores = agg.restores + (tr.restores or 0)
      agg.cache_invalidations = agg.cache_invalidations + (tr.cache_invalidations or 0)
      agg.errors = agg.errors + (tr.errors or 0)
      agg.duration_ms = agg.duration_ms + (tr.duration_ms or 0)
    end
    agg.system_prompt_words = agg.system_prompt_words or vim.NIL
    table.insert(by_cond, agg)
  end

  local report = {
    generated_at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    mode = mode,
    model = opts.model or (mode == 'mock' and 'mock-model' or 'copilotchat-default'),
    conditions = by_cond,
    trials = trials,
  }

  if opts.out_dir then
    vim.fn.mkdir(opts.out_dir, 'p')
    util.write_file(opts.out_dir .. '/results.json', vim.json.encode(report) .. '\n')
    util.write_file(opts.out_dir .. '/report.md', M.format_markdown(report))
  end
  return report
end

--- Render a Markdown comparison report clearly distinguishing mock vs live runs.
---@param report table
---@return string
function M.format_markdown(report)
  local mode_banner = report.mode == 'live'
    and '**Mode**: `live` (CopilotChat backend — real LLM evaluation)'
    or '**Mode**: `mock` (deterministic scripted verification of harness, tool routing, isolation, and metrics — NOT real LLM benchmark quality)'
  local lines = {
    '# coagent.nvim Extension Evaluation Report',
    '',
    '- ' .. mode_banner,
    '- **Model**: `' .. tostring(report.model or 'unknown') .. '`',
    '- **Generated at**: `' .. tostring(report.generated_at) .. '`',
    '- Note: Fields not reported by the backend (`input_tokens`, `output_tokens`, `cached_tokens`) are shown as `n/a`. `max_ctx_est` is measured locally (~3.5 chars/token).',
    '',
    '## Condition Summary',
    '',
    '| Condition | Config | Passed | Reused Cap | Unnec. Reimpl | Prompt Words | Max Ctx (est) | Reqs | Tools | Compacts | Restores | Cache Inv. | Errors | Time (ms) |',
    '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|',
  }
  for _, c in ipairs(report.conditions or {}) do
    table.insert(lines, string.format(
      '| %s | %s | %d/%d | %d/%d | %d | %s | %d | %d | %d | %d | %d | %d | %d | %d |',
      c.id,
      c.label,
      c.passed,
      c.total,
      c.reused,
      c.reused_applicable,
      c.unnecessary_reimpl,
      fmt_num(c.system_prompt_words),
      c.max_context_tokens_est,
      c.requests,
      c.tool_calls,
      c.compactions,
      c.restores,
      c.cache_invalidations,
      c.errors,
      c.duration_ms
    ))
  end

  table.insert(lines, '')
  table.insert(lines, '## Per-Task Trials')
  table.insert(lines, '')
  table.insert(lines, '| Condition | Task | Pass | Tests | Reused | Reimpl | Max Ctx (est) | In Tok | Out Tok | Cached | Reqs | Tools | Compacts | Restores | Cache Inv. | Errors |')
  table.insert(lines, '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|')
  for _, t in ipairs(report.trials or {}) do
    table.insert(lines, string.format(
      '| %s | %s | %s | %s | %s | %s | %d | %s | %s | %s | %d | %d | %d | %d | %d | %d |',
      t.condition,
      t.task,
      fmt_bool(t.passed),
      fmt_bool(t.tests_passed),
      fmt_bool(t.reused_capability),
      fmt_bool(t.unnecessary_reimpl),
      t.max_context_tokens_est or 0,
      fmt_num(t.input_tokens),
      fmt_num(t.output_tokens),
      fmt_num(t.cached_tokens),
      t.requests or 0,
      t.tool_calls or 0,
      t.compactions or 0,
      t.restores or 0,
      t.cache_invalidations or 0,
      t.errors or 0
    ))
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

--- Run Prompt Director ON vs OFF comparison across `Tasks.DIRECTOR_TASKS`.
---@param opts {mode:'mock'|'live'?, conditions:string[]?, tasks:string[]?, out_dir:string?, model:string?, timeout_ms:integer?}?
---@return table report
function M.run_director_comparison(opts)
  opts = opts or {}
  local conds = select_list(M.DIRECTOR_CONDITIONS, opts.conditions)
  local tasks = select_list(Tasks.DIRECTOR_TASKS, opts.tasks)
  return M.run(vim.tbl_extend('force', opts, {
    _conditions = conds,
    _tasks = tasks,
  }))
end

--- Run Normal Mode vs Research Mode comparison across `Tasks.RESEARCH_TASKS`.
---@param opts {mode:'mock'|'live'?, conditions:string[]?, tasks:string[]?, out_dir:string?, model:string?, timeout_ms:integer?}?
---@return table report
function M.run_research_comparison(opts)
  opts = opts or {}
  local conds = select_list(M.RESEARCH_CONDITIONS, opts.conditions)
  local tasks = select_list(Tasks.RESEARCH_TASKS, opts.tasks)
  return M.run(vim.tbl_extend('force', opts, {
    _conditions = conds,
    _tasks = tasks,
  }))
end

--- Run 5-policy sequential Counterfactual Model Routing evaluation.
---@param opts table?
---@return table report
function M.run_routing_comparison(opts)
  return require('coagent.eval.routing').run(opts)
end

--- Run 6-policy x 7-category Counterfactual Execution Routing evaluation.
---@param opts table?
---@return table report
function M.run_execution_routing_comparison(opts)
  return require('coagent.eval.execution_routing').run(opts)
end

--- Run A/B/C/D Evidence-driven Loop & Task Graph comparison.
---@param opts table?
---@return table report
function M.run_graph_comparison(opts)
  return require('coagent.eval.graph_loop').run(opts)
end

--- Run 5-condition Continuous Code & Research Consolidation comparison.
---@param opts table?
---@return table report
function M.run_consolidation_comparison(opts)
  return require('coagent.eval.consolidation').run(opts)
end

--- Run 8-condition (A..H) Runtime-Agnostic Orchestration comparison.
---@param opts table?
---@return table report
function M.run_orchestration_comparison(opts)
  return require('coagent.eval.orchestration').run(opts)
end

return M
