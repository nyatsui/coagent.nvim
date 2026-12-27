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

--- Canonical role identifiers and external-runtime support table.
--- Only roles with real external-runtime execution paths may select non-native
--- runtimes (UI never exposes unsupported external-runtime selections).
M.EXTERNAL_CAPABLE_ROLES = {
  builder = true,
  critic = true,
  gate = true,
  supervisor = true,
  prompt_director = true,
  task_director = true,
}

M.ORCHESTRATION_ROLES = {
  critic = true,
  gate = true,
  supervisor = true,
  prompt_director = true,
  task_director = true,
}

M.PICKER_ROLES = {
  'builder',
  'lead',
  'worker_strong',
  'explorer',
  'advisor',
  'strong',
  'critic',
  'gate',
  'supervisor',
  'director',
  'task_director',
}

---@param role string?
---@return string
function M.canonical_role(role)
  local r = tostring(role or 'builder'):lower()
  if r == 'director' then
    return 'prompt_director'
  end
  if r == 'worker' then
    return 'builder'
  end
  return r
end

---@param role string?
---@return boolean
function M.supports_external_runtime(role)
  return M.EXTERNAL_CAPABLE_ROLES[M.canonical_role(role)] == true
end

--- Internal single source of truth for resolving a role's Runtime ID, whether it
--- was explicitly pinned, and its layer source (`task_override`, `session_override`,
--- `config`, `routed`, `default`).
--- Shared verbatim by BOTH `M.runtime_for()` AND `M.resolve_role_target()` so UI,
--- Controller, Directors, FinalCheck, Supervisor, GraphEngine, and `/config status`
--- NEVER disagree (P1-2).
---
--- Non-external-capable roles (`lead`, `worker_strong`, `strong`, `explorer`,
--- `advisor`) ALWAYS resolve to `'native'`.
--- External-capable roles (`builder`, `critic`, `gate`, `supervisor`,
--- `prompt_director`, `task_director`) follow strict L5 -> L4 -> L3/L1 -> L0 order:
---   1. L5: `opts.runtime` (task/node override)
---   2. L4 role-specific: `session.roles.<role>_runtime`
---   3. L4 builder via `/runtime`: `session.runtime` (when `role == 'builder'`)
---   4. L1..L3 role-specific: `config.roles.<role>_runtime`
---   5. Routed fallback: `opts.routed_runtime`
---   6. L4 session-common fallback: `session.runtime` (for non-builder roles without role pin)
---   7. L1..L3 global default: `config.runtime.default`
---   8. L0: `'native'`
---@param config table?
---@param session table?
---@param canon string
---@param opts {runtime:string?, routed_runtime:string?}?
---@return string runtime_id, boolean explicit_override, string source
local function resolve_role_runtime(config, session, canon, opts)
  opts = opts or {}
  if not M.supports_external_runtime(canon) then
    return 'native', false, 'default'
  end
  local key = canon .. '_runtime'
  local sr = type(session) == 'table' and type(session.roles) == 'table' and session.roles or nil
  local cr = type(config) == 'table' and type(config.roles) == 'table' and config.roles or nil
  local rcfg = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime or nil
  local ses_rt = type(session) == 'table' and type(session.runtime) == 'string' and session.runtime ~= '' and session.runtime or nil

  if type(opts.runtime) == 'string' and opts.runtime ~= '' then
    return opts.runtime, true, 'task_override'
  end
  if sr and type(sr[key]) == 'string' and sr[key] ~= '' then
    return sr[key], true, 'session_override'
  end
  if canon == 'builder' and ses_rt then
    return ses_rt, true, 'session_override'
  end
  if cr and type(cr[key]) == 'string' and cr[key] ~= '' then
    return cr[key], true, 'config'
  end
  if type(opts.routed_runtime) == 'string' and opts.routed_runtime ~= '' then
    return opts.routed_runtime, false, 'routed'
  end
  if ses_rt then
    return ses_rt, false, 'session_override'
  end
  local def = rcfg and type(rcfg.default) == 'string' and rcfg.default ~= '' and rcfg.default or nil
  if def then
    return def, false, 'config'
  end
  return 'native', false, 'default'
end

--- Resolve the effective Runtime ID for a specific role.
--- Delegates directly to `resolve_role_runtime()` (identical to `resolve_role_target`).
---@param config table?
---@param session table?
---@param role string
---@param opts {runtime:string?, routed_runtime:string?}?
---@return string runtime_id, boolean explicit_override
function M.runtime_for(config, session, role, opts)
  local rt_id, explicit = resolve_role_runtime(config, session, M.canonical_role(role), opts)
  return rt_id, explicit
end

local function non_empty_str(v)
  return (type(v) == 'string' and v ~= '') and v or nil
end

--- Unified helper: determine the owning runtime for a session-level model override.
--- Shared by `resolve_role_target()`, model catalog fallback (`collect_configured_models_by_runtime`),
--- and Critic/Supervisor/Director inheritance so cross-runtime ownership checks are
--- 100% consistent everywhere (P1-5 / R2-06).
--- Pre-runtime legacy sessions (`session.runtime == nil or 'native'`) own their
--- models on `'native'`; ambiguous external-runtime sessions without explicit
--- `*_model_runtime` / `model_runtime` return `'unknown'` and are NEVER leaked.
---@param session table?
---@param role string
---@return string
function M.session_model_owner(session, role)
  session = type(session) == 'table' and session or {}
  local canon = M.canonical_role(role)
  if not M.supports_external_runtime(canon) then
    return 'native'
  end
  local sr = type(session.roles) == 'table' and session.roles or {}
  local mrk = non_empty_str(sr[canon .. '_model_runtime'])
  if mrk then
    return mrk
  end
  local rk = non_empty_str(sr[canon .. '_runtime'])
  if rk then
    return rk
  end
  if canon == 'builder' then
    local smr = non_empty_str(session.model_runtime)
    if smr then
      return smr
    end
  end
  local ses_rt = non_empty_str(session.runtime)
  if not ses_rt or ses_rt == 'native' then
    return 'native'
  end
  return 'unknown'
end

--- Unified helper: determine the owning runtime for a config/overlay-layer role
--- model (`config.roles.<role>_model`, `prompt_director.model`, `task_director.model`).
--- When an L3 Overlay is active and did NOT define that role's model, ownership
--- stays bound to the pre-overlay L0..L2 role runtime (`Overlay.base_role_runtime(canon)`),
--- even if the Overlay changed `roles.<canon>_runtime` OR `runtime.default` (R2-01)!
---@param config table?
---@param role string
---@return string
function M.config_model_owner(config, role)
  config = type(config) == 'table' and config or {}
  local canon = M.canonical_role(role)
  if not M.supports_external_runtime(canon) then
    return 'native'
  end
  local cr = type(config.roles) == 'table' and config.roles or {}
  local rcfg = type(config.runtime) == 'table' and config.runtime or {}

  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  if ok_ov and Overlay.is_active and Overlay.is_active() then
    local ov_data = Overlay.data and Overlay.data() or nil
    if type(ov_data) == 'table' then
      local ov_roles = type(ov_data.roles) == 'table' and ov_data.roles or nil
      local ov_set_model = ov_roles and (
        ov_roles[canon .. '_model'] ~= nil
        or (canon == 'prompt_director' and type(ov_roles.prompt_director) == 'table' and ov_roles.prompt_director.model ~= nil)
        or (canon == 'task_director' and type(ov_roles.task_director) == 'table' and ov_roles.task_director.model ~= nil)
      )
      if not ov_set_model then
        local base_rt = Overlay.base_role_runtime and Overlay.base_role_runtime(canon)
          or (Overlay.base_runtime_default and Overlay.base_runtime_default())
          or 'native'
        return non_empty_str(base_rt) or 'native'
      end
    end
  end

  local explicit_cfg_rt = non_empty_str(cr[canon .. '_runtime'])
  if explicit_cfg_rt then
    return explicit_cfg_rt
  end
  return non_empty_str(rcfg.default) or 'native'
end

--- Unified Role Runtime + Model Target Resolution (Section 5.3).
--- Single source of truth shared by UI (`:CoagentModel` / `/model`), Controller,
--- Directors, FinalCheck (`critic`, `critic_loop`, `gate`), Supervisor,
--- GraphEngine, and `/config status`.
--- Strictly prevents leaking a model configured for one runtime (including legacy
--- sessions without `model_runtime` and base configs shadowed by an L3 Overlay
--- runtime switch) into a different runtime.
---@param config table?
---@param session table?
---@param role string
---@param opts {runtime:string?, routed_runtime:string?, model:string?, default_native_model:string?}?
---@return {role:string, runtime:string, model:string?, explicit_runtime:boolean, explicit_model:boolean, source:string, enabled:boolean, supports_external:boolean}
function M.resolve_role_target(config, session, role, opts)
  opts = opts or {}
  config = type(config) == 'table' and config or {}
  session = type(session) == 'table' and session or {}
  local canon = M.canonical_role(role)
  local supports_ext = M.supports_external_runtime(canon)
  local sr = type(session.roles) == 'table' and session.roles or {}
  local cr = type(config.roles) == 'table' and config.roles or {}
  local rcfg = type(config.runtime) == 'table' and config.runtime or {}

  local non_empty = non_empty_str

  local ov_active = false
  local ov_data = nil
  do
    local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
    if ok_ov and Overlay.is_active and Overlay.is_active() then
      ov_active = true
      ov_data = Overlay.data and Overlay.data() or nil
    end
  end

  local function ses_model_owner(rname)
    return M.session_model_owner(session, rname)
  end

  local function cfg_model_owner(rname)
    return M.config_model_owner(config, rname)
  end

  -- Resolve an explicitly configured Native Critic model (verifying owning runtime == 'native')
  -- for Supervisor / Prompt Director / Task Director inheritance (R2-02).
  local function owned_native_critic_model()
    local crit_rt = resolve_role_runtime(config, session, 'critic')
    if crit_rt ~= 'native' then
      return nil
    end
    local ses_cm = non_empty(sr.critic_model)
    if ses_cm and ses_model_owner('critic') == 'native' then
      return ses_cm
    end
    if not non_empty(sr.critic_runtime) and non_empty(cr.critic_model) and cfg_model_owner('critic') == 'native' then
      return cr.critic_model
    end
    return nil
  end

  local native_ses_model = nil
  if non_empty(session.model) and ses_model_owner('builder') == 'native' then
    native_ses_model = session.model
  end
  local default_native = opts.default_native_model
    or native_ses_model
    or non_empty(config.model)
    or 'auto'

  local roles = M.resolve(config, session, default_native)
  -- Explicit advisor_model only (never `roles.advisor_model`'s builder fallback)
  local explicit_advisor = non_empty(sr.advisor_model) or non_empty(cr.advisor_model)
  if explicit_advisor == default_native then
    explicit_advisor = nil
  end

  -- 1. Resolve Runtime + source via the SINGLE shared resolver
  local rt_id, explicit_rt, rt_source = resolve_role_runtime(config, session, canon, opts)

  local function rt_default_model(rid)
    if rid == 'native' then
      return non_empty(config.model) or non_empty(opts.default_native_model) or 'auto'
    end
    local sub = type(rcfg[rid]) == 'table' and rcfg[rid] or nil
    if sub and non_empty(sub.model) then
      return sub.model
    end
    return nil
  end

  -- 2. Resolve Model + source
  local model = nil
  local explicit_model = false
  local model_source = rt_source

  if non_empty(opts.model) then
    model, explicit_model, model_source = opts.model, true, 'task_override'
  elseif canon == 'builder' then
    local ses_bm = non_empty(sr.builder_model)
    local owner = ses_model_owner('builder')
    if ses_bm and owner == rt_id then
      model, explicit_model, model_source = ses_bm, true, 'session_override'
    elseif non_empty(session.model) and owner == rt_id then
      model, explicit_model, model_source = session.model, true, 'session_override'
    end
    if not model then
      local rtm = rt_default_model(rt_id)
      if rtm then
        model = rtm
        model_source = (rt_id ~= 'native' and type(rcfg[rt_id]) == 'table' and non_empty(rcfg[rt_id].model)) and 'config'
          or (rt_id == 'native' and non_empty(config.model) and 'config')
          or 'default'
      else
        model_source = 'runtime_default'
      end
    end
  elseif canon == 'critic' then
    local ses_m = non_empty(sr.critic_model)
    if ses_m and ses_model_owner('critic') == rt_id then
      model, explicit_model, model_source = ses_m, true, 'session_override'
    elseif not non_empty(sr.critic_runtime) and non_empty(cr.critic_model) and cfg_model_owner('critic') == rt_id then
      model, explicit_model, model_source = cr.critic_model, true, 'config'
    elseif rt_id == 'native' then
      model = non_empty(roles.strong_model) or non_empty(roles.lead_model) or explicit_advisor or nil
      model_source = model and 'config' or 'default'
    else
      model = rt_default_model(rt_id)
      model_source = model and 'config' or 'runtime_default'
    end
  elseif canon == 'gate' then
    local ses_m = non_empty(sr.gate_model)
    if ses_m and ses_model_owner('gate') == rt_id then
      model, explicit_model, model_source = ses_m, true, 'session_override'
    elseif not non_empty(sr.gate_runtime) and non_empty(cr.gate_model) and cfg_model_owner('gate') == rt_id then
      model, explicit_model, model_source = cr.gate_model, true, 'config'
    elseif rt_id == 'native' then
      model = non_empty(roles.strong_model) or non_empty(roles.lead_model) or nil
      model_source = model and 'config' or 'default'
    else
      model = rt_default_model(rt_id)
      model_source = model and 'config' or 'runtime_default'
    end
  elseif canon == 'supervisor' then
    local ses_m = non_empty(sr.supervisor_model)
    if ses_m and ses_model_owner('supervisor') == rt_id then
      model, explicit_model, model_source = ses_m, true, 'session_override'
    elseif not non_empty(sr.supervisor_runtime) and non_empty(cr.supervisor_model) and cfg_model_owner('supervisor') == rt_id then
      model, explicit_model, model_source = cr.supervisor_model, true, 'config'
    elseif rt_id == 'native' then
      local crit_m = owned_native_critic_model()
      model = crit_m or non_empty(roles.strong_model) or non_empty(roles.lead_model) or explicit_advisor or nil
      model_source = model and 'config' or 'default'
    else
      model = rt_default_model(rt_id)
      model_source = model and 'config' or 'runtime_default'
    end
  elseif canon == 'prompt_director' then
    local ses_pd = type(sr.prompt_director) == 'table' and sr.prompt_director or nil
    local cfg_pd = type(cr.prompt_director) == 'table' and cr.prompt_director or nil
    local ses_m = non_empty(sr.prompt_director_model) or (ses_pd and non_empty(ses_pd.model))
    if ses_m and ses_model_owner('prompt_director') == rt_id then
      model, explicit_model, model_source = ses_m, true, 'session_override'
    elseif not non_empty(sr.prompt_director_runtime) and cfg_pd and non_empty(cfg_pd.model) and cfg_model_owner('prompt_director') == rt_id then
      model, explicit_model, model_source = cfg_pd.model, true, 'config'
    elseif rt_id == 'native' then
      local crit_m = owned_native_critic_model()
      model = non_empty(roles.strong_model) or non_empty(roles.lead_model) or explicit_advisor or crit_m or default_native
      model_source = 'config'
    else
      model = rt_default_model(rt_id)
      model_source = model and 'config' or 'runtime_default'
    end
  elseif canon == 'task_director' then
    local ses_td = type(sr.task_director) == 'table' and sr.task_director or nil
    local cfg_td = type(cr.task_director) == 'table' and cr.task_director or nil
    local ses_m = non_empty(sr.task_director_model) or (ses_td and non_empty(ses_td.model))
    if ses_m and ses_model_owner('task_director') == rt_id then
      model, explicit_model, model_source = ses_m, true, 'session_override'
    elseif not non_empty(sr.task_director_runtime) and cfg_td and non_empty(cfg_td.model) and cfg_model_owner('task_director') == rt_id then
      model, explicit_model, model_source = cfg_td.model, true, 'config'
    elseif rt_id == 'native' then
      local crit_m = owned_native_critic_model()
      model = non_empty(roles.strong_model) or non_empty(roles.lead_model) or explicit_advisor or crit_m or default_native
      model_source = 'config'
    else
      model = rt_default_model(rt_id)
      model_source = model and 'config' or 'runtime_default'
    end
  else
    -- Native-only roles: lead, worker_strong, strong, explorer, advisor
    local k = canon .. '_model'
    if non_empty(sr[k]) then
      model, explicit_model, model_source = sr[k], true, 'session_override'
    elseif non_empty(cr[k]) then
      model, explicit_model, model_source = cr[k], true, 'config'
    else
      model = ({
        lead = roles.lead_model,
        worker_strong = roles.worker_strong_model,
        strong = roles.strong_model,
        explorer = roles.explorer_model,
        advisor = roles.advisor_model,
      })[canon]
      model_source = model and 'config' or 'default'
    end
  end

  -- Distinguish L3 config_overlay from L0..L2 config when an overlay is active
  if ov_active and type(ov_data) == 'table' and (model_source == 'config' or rt_source == 'config' or model_source == 'runtime_default') then
    local ov_roles = type(ov_data.roles) == 'table' and ov_data.roles or nil
    local ov_rt = type(ov_data.runtime) == 'table' and ov_data.runtime or nil
    local touched_rt = ov_roles and ov_roles[canon .. '_runtime'] ~= nil
      or (ov_rt and ov_rt.default ~= nil and not explicit_rt)
    local touched_m = ov_roles and (ov_roles[canon .. '_model'] ~= nil
        or (canon == 'prompt_director' and type(ov_roles.prompt_director) == 'table' and ov_roles.prompt_director.model ~= nil)
        or (canon == 'task_director' and type(ov_roles.task_director) == 'table' and ov_roles.task_director.model ~= nil))
      or (canon == 'builder' and (ov_data.model ~= nil or (ov_rt and type(ov_rt[rt_id]) == 'table' and ov_rt[rt_id].model ~= nil)))
    if (touched_m or touched_rt) and (model_source == 'config' or model_source == 'runtime_default') then
      model_source = 'config_overlay'
    end
  end

  -- 3. Role enabled status (read-only indicator; setting model NEVER toggles enabled)
  local enabled = false
  if canon == 'builder' then
    enabled = true
  elseif canon == 'lead' or canon == 'worker_strong' then
    enabled = roles.lead_wanted == true
  elseif canon == 'explorer' then
    enabled = roles.explorer == true
  elseif canon == 'advisor' then
    enabled = roles.advisor == true
  elseif canon == 'strong' then
    enabled = roles.final_check == 'gate' or roles.escalate == true
  elseif canon == 'critic' then
    enabled = roles.final_check == 'critic' or roles.final_check == 'critic_loop'
  elseif canon == 'gate' then
    enabled = roles.final_check == 'gate'
  elseif canon == 'supervisor' then
    enabled = roles.supervisor == true
  elseif canon == 'prompt_director' then
    enabled = roles.prompt_director and roles.prompt_director.enabled == true or false
  elseif canon == 'task_director' then
    local gcfg = type(config.graph) == 'table' and config.graph or {}
    local sgcfg = type(session.graph_cfg) == 'table' and session.graph_cfg or {}
    local graph_on = (sgcfg.enabled ~= nil and sgcfg.enabled == true) or (sgcfg.enabled == nil and gcfg.enabled == true)
    enabled = (roles.task_director and roles.task_director.enabled == true) or graph_on
  end

  local final_source = explicit_model and model_source
    or (explicit_rt and rt_source)
    or model_source

  return {
    role = canon,
    runtime = rt_id,
    model = model,
    explicit_runtime = explicit_rt,
    explicit_model = explicit_model,
    source = final_source,
    enabled = enabled,
    supports_external = supports_ext,
  }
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
    gate_runtime = (type(r.gate_runtime) == 'string' and r.gate_runtime ~= '') and r.gate_runtime or nil,
    supervisor_runtime = (type(r.supervisor_runtime) == 'string' and r.supervisor_runtime ~= '') and r.supervisor_runtime or nil,
    prompt_director_runtime = (type(r.prompt_director_runtime) == 'string' and r.prompt_director_runtime ~= '') and r.prompt_director_runtime or nil,
    task_director_runtime = (type(r.task_director_runtime) == 'string' and r.task_director_runtime ~= '') and r.task_director_runtime or nil,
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
