--- Model roles (opt-in).
---
---   single     one model for everything (default)
---   advisor    builder + an advisor reviewing at critical moments
---   explorers  builder + read-only explorer subagents (`explore` tool)
---   full       builder + explorers + advisor
---   lead       the strong model leads (plans, decides, verifies) and hands
---              pieces of work to a worker on the selected model (`worker`
---              tool); explorers too
---
--- Every role keeps its OWN conversation history and only compact messages
--- travel between them (explorer -> summary, builder -> brief -> advisor), so
--- each history is append-only and provider prompt caches keep hitting. Model
--- choice lives in user config / session only; repository files (AGENTS.md)
--- cannot select models.
local M = {}

M.PRESETS = {
  single = { explorer = false, advisor = false, description = 'one model for everything' },
  advisor = { explorer = false, advisor = true, description = 'builder + advisor supervising at checkpoints (roles.supervision)' },
  explorers = { explorer = true, advisor = false, description = 'builder + parallel read-only explorer subagents' },
  full = { explorer = true, advisor = true, description = 'builder + explorers + advisor' },
  lead = { explorer = true, advisor = false, lead = true, description = 'the strong model leads and delegates work to the selected model (worker)' },
}

M.ORDER = { 'single', 'advisor', 'explorers', 'full', 'lead' }

--- Supervision levels (presets with an advisor): each is a set of
--- checkpoints where the advisor reviews the builder's work.
---   light     PLAN, REPEATED_FAILURE, BEFORE_DONE (the original behaviour)
---   standard  light + ANSWER, BEFORE_RUN, RESULTS, FAILURE, CRITICAL_EDIT
---   strict    standard + PROGRESS, EVERY_EDIT, STRONG_PLAN (the plan phase
---             runs on the advisor model)
--- `roles.advisor.checkpoints = { NAME = true/false }` overrides single ones.
M.SUPERVISION = { 'light', 'standard', 'strict' }

M.CHECKPOINTS = {
  'PLAN', 'REPEATED_FAILURE', 'BEFORE_DONE', -- light
  'ANSWER', 'BEFORE_RUN', 'RESULTS', 'FAILURE', 'CRITICAL_EDIT', -- standard
  'PROGRESS', 'EVERY_EDIT', 'STRONG_PLAN', -- strict
}

local LIGHT = { PLAN = true, REPEATED_FAILURE = true, BEFORE_DONE = true }
local STANDARD = vim.tbl_extend('force', LIGHT, { ANSWER = true, BEFORE_RUN = true, RESULTS = true, FAILURE = true, CRITICAL_EDIT = true })
local STRICT = vim.tbl_extend('force', STANDARD, { PROGRESS = true, EVERY_EDIT = true, STRONG_PLAN = true })
M.LEVELS = { light = LIGHT, standard = STANDARD, strict = STRICT }

M.SUPERVISION_DESCRIPTION = {
  light = 'plan, repeated failure, final diff (fewest advisor requests)',
  standard = 'light + answers, runs before/after, first failure, critical files',
  strict = 'standard + progress checks, every edit, plan written by the advisor model',
}

--- How the result is checked when the agent is about to finish
--- (final_check.lua). Any preset works with any of them.
M.FINAL_CHECKS = { 'off', 'gate', 'critic', 'critic_loop' }

M.FINAL_CHECK_DESCRIPTION = {
  off = 'no check of its own (with an advisor, its final review)',
  gate = 'a quality gate checks the draft; if it fails, the strong model takes over',
  critic = 'an independent critic (another model) reviews the draft; the author revises it once',
  critic_loop = 'independent iterative review loop with structured findings and isolated verification',
}

--- Default critical files for CRITICAL_EDIT (ML-sensitive code and configs).
M.CRITICAL_GLOBS = { '**/*loss*', '**/*metric*', '**/eval*', '**/*dataset*', '**/*split*', '**/*config*', '**/*config*/**' }

---@param v any
---@return boolean
function M.valid_supervision(v)
  return v == nil or vim.tbl_contains(M.SUPERVISION, v)
end

---@param v any
---@return boolean
function M.valid_final_check(v)
  return v == nil or vim.tbl_contains(M.FINAL_CHECKS, v)
end

--- Does `rel` (workspace-relative, '/' separated) match the glob? `**/`
--- matches zero or more directories, `**` anything, `*` and `?` stay within
--- one path segment. (vim.glob in Neovim 0.11 does not let a leading `*`
--- match an empty string, so `**/*loss*` would miss `loss.py`.)
---@param glob string
---@param rel string
---@return boolean
function M.glob_match(glob, rel)
  local variants = { '' }
  local i = 1
  while i <= #glob do
    local c = glob:sub(i, i)
    local piece
    if glob:sub(i, i + 2) == '**/' then
      local out = {}
      for _, v in ipairs(variants) do
        table.insert(out, v)
        table.insert(out, v .. '.*/')
      end
      variants = out
      i = i + 3
    else
      if glob:sub(i, i + 1) == '**' then
        piece, i = '.*', i + 2
      elseif c == '*' then
        piece, i = '[^/]*', i + 1
      elseif c == '?' then
        piece, i = '[^/]', i + 1
      else
        piece, i = c:gsub('[%^%$%(%)%%%.%[%]%+%-]', '%%%0'), i + 1
      end
      for k, v in ipairs(variants) do
        variants[k] = v .. piece
      end
    end
    if #variants > 64 then
      break
    end
  end
  for _, v in ipairs(variants) do
    if rel:match('^' .. v .. '$') then
      return true
    end
  end
  return false
end

---@class CopilotAgent.Roles
---@field preset string
---@field explorer boolean
---@field advisor boolean
---@field builder_model string
---@field explorer_model string
---@field advisor_model string
---@field builder_effort string? reasoning effort sent with the role's requests (nil = not sent)
---@field explorer_effort string?
---@field advisor_effort string?
---@field explorer_opts table
---@field advisor_opts table
---@field supervision 'light'|'standard'|'strict'|nil nil without an advisor
---@field checkpoints table<string, boolean> effective checkpoints (empty without an advisor)
---@field strong_model string? model for /strong and escalation (nil: none configured)
---@field escalate boolean finish a task on the strong model after REPEATED_FAILURE
---@field final_check 'off'|'gate'|'critic'
---@field gate_model string? the model of the quality gate
---@field critic_model string? the critic the user chose (final_check.critic_for picks one)
---@field gate_opts table
---@field critic_opts table
---@field review_gate table
---@field supervisor boolean
---@field supervisor_model string?
---@field supervisor_opts table
---@field prompt_director table resolved prompt_director config ({enabled, model, effort, mode, max_tool_calls, max_context_bytes, max_output_tokens, on_error})

--- Reasoning effort levels a user can choose (`reasoning_effort`, `/effort`).
M.EFFORTS = { 'minimal', 'low', 'medium', 'high' }

M.ROLES = { 'builder', 'explorer', 'advisor' }

---@param v any
---@return boolean
function M.valid_effort(v)
  return v == nil or v == false or v == 'off' or vim.tbl_contains(M.EFFORTS, v)
end

--- Reasoning effort of one role. First set value wins:
--- session role override > session override > config `roles.<role>_effort`
--- > config `reasoning_effort`. 'off' (or false) at any level means "do not send".
---@param config table
---@param session table
---@param role 'builder'|'explorer'|'advisor'
---@return string?
function M.effort(config, session, role)
  local s = session.roles or {}
  local c = config.roles or {}
  local key = role .. '_effort'
  local v = s[key]
  if v == nil then
    v = s.reasoning_effort
  end
  if v == nil then
    v = c[key]
  end
  if v == nil then
    v = config.reasoning_effort
  end
  if v == 'off' or v == false or not vim.tbl_contains(M.EFFORTS, v) then
    return nil
  end
  return v
end

--- Resolve the effective Runtime ID for a specific role (`builder`, `lead`,
--- `critic`, `supervisor`) with explicit deterministic precedence:
---   1. Explicit call/node override (`opts.runtime`)
---   2. Session role override (`session.roles.<role>_runtime`)
---   3. Config role override (`config.roles.<role>_runtime`)
---   4. Explicit fallback/routed runtime (`opts.routed_runtime`)
---   5. Session runtime (`session.runtime`) -> Config `runtime.default` -> `'native'`
--- Returns `rt_id, explicit_role_override` so callers know whether a role
--- explicitly pinned a runtime (preventing silent fallback if unavailable).
---@param config table?
---@param session table?
---@param role 'builder'|'lead'|'critic'|'supervisor'
---@param opts {runtime:string?, routed_runtime:string?}?
---@return string runtime_id, boolean explicit_override
function M.runtime_for(config, session, role, opts)
  opts = opts or {}
  if type(opts.runtime) == 'string' and opts.runtime ~= '' then
    return opts.runtime, true
  end
  local key = tostring(role or 'builder') .. '_runtime'
  local sr = type(session) == 'table' and type(session.roles) == 'table' and session.roles or nil
  if sr and type(sr[key]) == 'string' and sr[key] ~= '' then
    return sr[key], true
  end
  local cr = type(config) == 'table' and type(config.roles) == 'table' and config.roles or nil
  if cr and type(cr[key]) == 'string' and cr[key] ~= '' then
    return cr[key], true
  end
  if type(opts.routed_runtime) == 'string' and opts.routed_runtime ~= '' then
    return opts.routed_runtime, false
  end
  if type(session) == 'table' and type(session.runtime) == 'string' and session.runtime ~= '' then
    return session.runtime, false
  end
  local def = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime.default or nil
  if type(def) == 'string' and def ~= '' then
    return def, false
  end
  return 'native', false
end
--- Effective roles for a controller (session overrides config).
---@param config table
---@param session table
---@param builder_model string
---@return CopilotAgent.Roles
function M.resolve(config, session, builder_model)
  local r = vim.tbl_deep_extend('force', config.roles or {}, session.roles or {})
  local name = M.PRESETS[r.preset or 'single'] and (r.preset or 'single') or 'single'
  local p = M.PRESETS[name]
  local adv = r.advisor or {}
  local supervision, checkpoints = nil, {}
  if p.advisor then
    supervision = M.LEVELS[r.supervision] and r.supervision or 'standard'
    checkpoints = vim.deepcopy(M.LEVELS[supervision])
    -- the older switches still turn their checkpoint off
    if adv.on_plan == false then
      checkpoints.PLAN = nil
    end
    if adv.on_repeated_failure == false then
      checkpoints.REPEATED_FAILURE = nil
    end
    if adv.before_done == false then
      checkpoints.BEFORE_DONE = nil
    end
    for k, v in pairs(adv.checkpoints or {}) do
      checkpoints[k] = v and true or nil
    end
  end
  -- the strong model: explicit, else the advisor's (only when one is set)
  local strong = r.strong_model or r.advisor_model
  if strong == builder_model then
    strong = nil
  end
  -- lead preset: the lead's model (else the strong one); the worker is the selected model
  local lead_model = p.lead and (r.lead_model or r.strong_model or r.advisor_model) or nil
  if lead_model == builder_model then
    lead_model = nil
  end
  -- supervisor: boolean or { enabled = bool, ... } in config; session.roles.supervisor overrides enabled
  local cfg_sup = (config.roles or {}).supervisor
  local ses_sup = (session.roles or {}).supervisor
  local sup_enabled
  if type(ses_sup) == 'boolean' then
    sup_enabled = ses_sup
  elseif type(ses_sup) == 'table' and ses_sup.enabled ~= nil then
    sup_enabled = ses_sup.enabled == true
  elseif type(cfg_sup) == 'boolean' then
    sup_enabled = cfg_sup
  elseif type(cfg_sup) == 'table' then
    sup_enabled = cfg_sup.enabled == true
  else
    sup_enabled = false
  end
  local sup_table = vim.tbl_extend(
    'force',
    type(cfg_sup) == 'table' and cfg_sup or {},
    (config.roles or {}).supervisor_opts or {},
    type(ses_sup) == 'table' and ses_sup or {},
    (session.roles or {}).supervisor_opts or {}
  )
  sup_table.enabled = nil
  local supervisor_model = r.supervisor_model or r.critic_model or strong or lead_model or r.advisor_model
  -- prompt_director: table (or boolean shorthand) in config / session
  local cfg_pd = (config.roles or {}).prompt_director
  local ses_pd = (session.roles or {}).prompt_director
  local pd_merged = vim.tbl_extend(
    'force',
    {
      enabled = false,
      model = nil,
      effort = 'medium',
      mode = 'auto',
      max_tool_calls = 5,
      max_context_bytes = 16000,
      max_output_tokens = 2000,
      on_error = 'passthrough',
    },
    type(cfg_pd) == 'table' and cfg_pd or (type(cfg_pd) == 'boolean' and { enabled = cfg_pd } or {}),
    type(ses_pd) == 'table' and ses_pd or (type(ses_pd) == 'boolean' and { enabled = ses_pd } or {})
  )
  local pd_explicit_model = (session.roles and session.roles.prompt_director_model)
    or (type(ses_pd) == 'table' and ses_pd.model)
    or (type(cfg_pd) == 'table' and cfg_pd.model)
    or nil
  local pd_model = pd_explicit_model
    or r.strong_model
    or r.lead_model
    or r.advisor_model
    or r.critic_model
    or builder_model
  local pd_effort = pd_merged.effort
  if pd_effort == 'off' or pd_effort == false or not vim.tbl_contains(M.EFFORTS, pd_effort) then
    pd_effort = nil
  end
  local pd_resolved = {
    enabled = pd_merged.enabled == true,
    model = pd_model,
    explicit_model = pd_explicit_model,
    effort = pd_effort,
    mode = pd_merged.mode == 'review' and 'review' or 'auto',
    max_tool_calls = math.max(0, tonumber(pd_merged.max_tool_calls) or 5),
    max_context_bytes = math.max(2000, tonumber(pd_merged.max_context_bytes) or 16000),
    max_output_tokens = math.max(256, tonumber(pd_merged.max_output_tokens) or 2000),
    on_error = pd_merged.on_error == 'stop' and 'stop' or 'passthrough',
    timeout_ms = tonumber(pd_merged.timeout_ms),
  }
  -- task_director: table (or boolean shorthand) in config / session
  local cfg_td = (config.roles or {}).task_director
  local ses_td = (session.roles or {}).task_director
  local td_merged = vim.tbl_extend(
    'force',
    {
      enabled = false,
      model = nil,
      effort = 'medium',
      mode = 'auto',
    },
    type(cfg_td) == 'table' and cfg_td or (type(cfg_td) == 'boolean' and { enabled = cfg_td } or {}),
    type(ses_td) == 'table' and ses_td or (type(ses_td) == 'boolean' and { enabled = ses_td } or {})
  )
  local td_explicit_model = (session.roles and session.roles.task_director_model)
    or (type(ses_td) == 'table' and ses_td.model)
    or (type(cfg_td) == 'table' and cfg_td.model)
    or nil
  local td_model = td_explicit_model
    or r.strong_model
    or r.lead_model
    or r.advisor_model
    or r.critic_model
    or builder_model
  local td_effort = td_merged.effort
  if td_effort == 'off' or td_effort == false or not vim.tbl_contains(M.EFFORTS, td_effort) then
    td_effort = nil
  end
  local td_resolved = {
    enabled = td_merged.enabled == true,
    model = td_model,
    explicit_model = td_explicit_model,
    effort = td_effort,
    mode = (td_merged.mode == 'review' or td_merged.mode == 'off') and td_merged.mode or 'auto',
    timeout_ms = tonumber(td_merged.timeout_ms),
  }
  return {
    lead = lead_model ~= nil,
    lead_wanted = p.lead == true,
    lead_model = lead_model,
    worker_model = r.worker_model or builder_model,
    -- a stronger worker for failed or hard assignments (nil: none)
    worker_strong_model = (p.lead and r.worker_strong_model and r.worker_strong_model ~= (r.worker_model or builder_model)) and r.worker_strong_model or nil,
    worker_strong = vim.tbl_extend('force', { after_failures = 2, after_critic = true, lead_requests = 1 }, r.worker_strong or {}),
    worker_opts = vim.tbl_extend('force', { max_steps = 30, max_report_bytes = 6000, max_diff_bytes = 12000, max_continue_tokens = 30000 }, r.worker or {}),
    lead_reads = vim.tbl_extend('force', { max_lines = 300, budget_bytes = 60 * 1024, verify_lines = 40 }, r.lead_reads or {}),
    lead_hands = r.lead_hands == true,
    preset = name,
    explorer = p.explorer,
    advisor = p.advisor,
    builder_model = builder_model,
    explorer_model = r.explorer_model or builder_model,
    advisor_model = r.advisor_model or builder_model,
    builder_effort = M.effort(config, session, 'builder'),
    explorer_effort = M.effort(config, session, 'explorer'),
    advisor_effort = M.effort(config, session, 'advisor'),
    explorer_opts = vim.tbl_extend('force', { max_steps = 8, max_concurrent = 2, max_summary_bytes = 6000 }, r.explorer or {}),
    advisor_opts = vim.tbl_extend('force', {
      max_brief_bytes = 16000,
      tools = (supervision and supervision ~= 'light') and 'read' or 'none',
      max_tool_steps = 4,
      max_tool_result_bytes = 4000,
      answer_min_chars = 400,
      max_failure_reviews = 2,
      max_run_reviews = 3,
      max_results_reviews = 3,
      max_edit_reviews = 12,
      progress_every_steps = 8,
      critical_globs = M.CRITICAL_GLOBS,
    }, adv),
    supervision = supervision,
    checkpoints = checkpoints,
    strong_model = strong,
    escalate = r.escalate_on_repeated_failure == true,
    final_check = vim.tbl_contains(M.FINAL_CHECKS, r.final_check) and r.final_check or 'off',
    lead_runtime = (type(r.lead_runtime) == 'string' and r.lead_runtime ~= '') and r.lead_runtime or nil,
    builder_runtime = (type(r.builder_runtime) == 'string' and r.builder_runtime ~= '') and r.builder_runtime or nil,
    critic_runtime = (type(r.critic_runtime) == 'string' and r.critic_runtime ~= '') and r.critic_runtime or nil,
    supervisor_runtime = (type(r.supervisor_runtime) == 'string' and r.supervisor_runtime ~= '') and r.supervisor_runtime or nil,
    gate_model = r.gate_model or strong or lead_model,
    critic_model = r.critic_model,
    gate_opts = vim.tbl_extend('force', { max_brief_bytes = 24000, answer_min_chars = 400 }, r.gate or {}),
    critic_opts = vim.tbl_extend('force', {
      max_brief_bytes = 24000,
      tools = 'read',
      max_tool_steps = 4,
      max_tool_result_bytes = 4000,
      max_rounds = 5,
      max_no_progress = 2,
      max_same_failure = 2,
      independent_verification = true,
      allow_unsandboxed_verify = false,
      final_full_review = true,
      blocking_severities = { 'P0', 'P1' },
      timeout_ms = nil, -- nil = 120000 on native Copilot, or runtime.<rt>.timeout_ms on external runtimes
      idle_timeout_ms = nil,
    }, r.critic or {}),
    review_gate = vim.tbl_extend('force', { mode = 'auto', model = nil, timeout_ms = 10000 }, r.review_gate or {}),
    supervisor = sup_enabled,
    supervisor_model = supervisor_model,
    supervisor_opts = vim.tbl_extend('force', {
      max_rounds = 5,
      max_judge_overrides = 3,
      allow_judge_override = true,
      auto_resume = true,
      max_extensions = 5,
      tools = 'none',
      max_tool_steps = 4,
      max_tool_result_bytes = 4000,
      max_brief_bytes = 24000,
      judge_timeout_ms = 25000,
    }, sup_table),
    prompt_director = pd_resolved,
    task_director = td_resolved,
  }
end

return M
