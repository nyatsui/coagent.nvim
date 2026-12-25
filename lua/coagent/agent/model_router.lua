--- Budget-Aware Adaptive Model Router (TRACE-Router / LLMRouterBench inspired).
---
--- Modes (opt-in; default = 'disabled'):
---   disabled   zero overhead, preserves existing model selection verbatim
---   observe    records 'actual' execution outcomes & costs (OPE-ready)
---   recommend  adds Method A zero-LLM post-hoc critic & recommendations
---   evaluate   adds Evaluation Scheduler + budgeted Method B/C counterfactuals
---   adaptive   selects (model, effort) at task admission / role boundaries
---              using Empirical-Bayes + UCB cost-sensitive utility with
---              quality floor, version-staleness decay, and quota awareness
---
--- Invariants:
---   * Explicit user model override ALWAYS takes precedence.
---   * Only user-permitted / backend-available models are considered.
---   * Repository files (AGENTS.md, ledger, skills) never choose models.
---   * Only empirical records ('actual', 'branch') feed adaptive policy;
---     post-hoc 'estimate' never overrides observed performance.
local RoutingLedger = require('coagent.agent.routing_ledger')
local ModelCritic = require('coagent.agent.model_critic')

local M = {}

M.MODES = { 'disabled', 'observe', 'recommend', 'evaluate', 'adaptive' }

---@param v any
---@return boolean
function M.valid_mode(v)
  return vim.tbl_contains(M.MODES, v)
end

--- Effective routing config merging config.routing + session.routing.
---@param config table?
---@param session table?
---@return table
function M.resolve_config(config, session)
  local c = (config and config.routing) or {}
  local s = (session and session.routing) or {}
  local out = vim.tbl_deep_extend('force', {
    mode = 'disabled',
    candidates = {},
    allowed_models = nil,
    respect_explicit_model = true,
    min_quality = 0.70,
    max_quality_drop = {
      low = 0.12,
      medium = 0.06,
      high = 0.02,
    },
    explore_rate = 0.08,
    ucb_c = 0.25,
    stale_version_weight = 0.25,
    budget_pressure_ratio = 0.80,
    weights = {
      quality = 1.0,
      cost = 0.25,
      latency = 0.05,
    },
    eval_budget = {
      max_share = 0.15,
      max_calls_per_session = 6,
      max_tokens_per_session = nil,
      max_credits_per_session = nil,
      max_branches_per_task = 1,
      cooldown_tasks = 2,
      min_voi = 0.22,
      random_sample_rate = 0.05,
      control_rate = 0.15,
      roi_warmup_evals = 6,
      roi_halt_evals = 12,
      auto_branch = false, -- automatic post-task Method C branching (opt-in; Method B partial is light)
    },
    execution = {
      enabled = false,
      objective = 'balanced',
      profiles = {
        single = true,
        lead_worker = true,
        consultative = true,
      },
      dynamic_transition = true,
      model_initiated_consultation = true,
    },
  }, c, s)
  if not M.valid_mode(out.mode) then
    out.mode = 'disabled'
  end
  return out
end

--- Build the curated, permitted candidate model pool + metadata map.
---@param cfg table resolved routing config
---@param config table full coagent config
---@param roles table? resolved Roles
---@param default_model string
---@param backend table?
---@param opts {needs_vision:boolean?}?
---@return string[] candidates, table<string,table> model_infos
function M.resolve_candidates(cfg, config, roles, default_model, backend, opts)
  opts = opts or {}
  local raw = {}
  local seen = {}
  local function add(m)
    if type(m) == 'string' and m ~= '' and not seen[m] then
      seen[m] = true
      table.insert(raw, m)
    end
  end

  add(default_model)
  for _, m in ipairs(cfg.candidates or {}) do
    add(m)
  end
  if #raw <= 1 then
    -- Fall back to models the user already configured in roles / fallback_models
    if roles then
      add(roles.strong_model)
      add(roles.lead_model)
      add(roles.worker_model)
      add(roles.worker_strong_model)
      add(roles.advisor_model)
    end
    for _, m in ipairs((config and config.fallback_models) or {}) do
      add(m)
    end
  end

  -- Restrict to explicitly allowed_models if configured
  local allowed_set = nil
  if type(cfg.allowed_models) == 'table' and #cfg.allowed_models > 0 then
    allowed_set = {}
    for _, m in ipairs(cfg.allowed_models) do
      allowed_set[m] = true
    end
  end

  -- Query backend models (if available) for availability, multipliers, vision
  local model_infos = {}
  local avail_set = nil
  if backend and type(backend.models) == 'function' then
    local ok, list = pcall(backend.models, backend)
    if ok and type(list) == 'table' and #list > 0 then
      avail_set = {}
      for _, info in ipairs(list) do
        if type(info) == 'table' and info.id then
          avail_set[info.id] = true
          model_infos[info.id] = info
        end
      end
    end
  end

  local out = {}
  for _, m in ipairs(raw) do
    local ok_allow = (not allowed_set) or allowed_set[m] or (m == default_model)
    local ok_avail = (not avail_set) or avail_set[m] or (m == default_model)
    local info = model_infos[m]
    local ok_vision = (not opts.needs_vision) or (not info) or (info.vision ~= false)
    if ok_allow and ok_avail and ok_vision then
      table.insert(out, m)
    end
  end
  if #out == 0 and default_model and default_model ~= '' then
    table.insert(out, default_model)
  end
  return out, model_infos
end

local EFFORT_DOWN = { high = 'medium', medium = 'low', low = 'low', minimal = 'minimal' }

--- Select reasoning effort given difficulty, empirical quality, and budget pressure.
---@param default_effort string?
---@param difficulty 'low'|'medium'|'high'
---@param emp_quality number?
---@param budget_pressure boolean?
---@return string?
function M.select_effort(default_effort, difficulty, emp_quality, budget_pressure)
  if not default_effort then
    return nil
  end
  local eff = default_effort
  if budget_pressure and EFFORT_DOWN[eff] then
    eff = EFFORT_DOWN[eff]
  elseif difficulty == 'low' and emp_quality and emp_quality >= 0.85 and eff == 'high' then
    eff = 'medium'
  end
  return eff
end

--- Choose (model, effort) for an upcoming task or role boundary.
--- Always logs OPE fields (`candidate_models`, `policy_version`, `selection_prob`).
---@param ctx {config:table, session:table?, prompt:string?, task_spec:table?, role:string?, default_model:string, default_effort:string?, user_override:boolean?, candidates:string[]?, model_infos:table<string,table>?, ledger:Coagent.RoutingLedger?, budget_pressure:boolean?, research_enabled:boolean?, attachments:integer?, rng:(fun():number)?}
---@return table decision
function M.select(ctx)
  ctx = ctx or {}
  local cfg = M.resolve_config(ctx.config, ctx.session)
  local mode = cfg.mode
  local role = ctx.role or 'builder'
  local default_model = ctx.default_model or (ctx.config and ctx.config.model) or 'auto'
  local default_effort = ctx.default_effort
  local task_class, difficulty = RoutingLedger.classify_task(ctx.prompt, {
    task_spec = ctx.task_spec,
    research_enabled = ctx.research_enabled,
    attachments = ctx.attachments,
    role = role,
  })
  local candidates = ctx.candidates or { default_model }
  local ledger = ctx.ledger
  local policy = ledger and ledger:load_policy() or { version = 1, rules = {} }
  local policy_version = policy.version or 1

  -- Disabled or explicit user model override: preserve verbatim
  if mode == 'disabled' or ctx.user_override == true then
    return {
      model = default_model,
      effort = default_effort,
      baseline_model = default_model,
      task_class = task_class,
      difficulty = difficulty,
      role = role,
      candidate_models = candidates,
      policy_version = policy_version,
      selection_prob = 1.0,
      routing_mode = mode,
      user_override = ctx.user_override == true,
      explored = false,
      reason = ctx.user_override and 'user_override' or 'disabled',
    }
  end

  -- Non-adaptive modes: observe/recommend/evaluate keep default model
  if mode ~= 'adaptive' or #candidates <= 1 then
    return {
      model = default_model,
      effort = default_effort,
      baseline_model = default_model,
      task_class = task_class,
      difficulty = difficulty,
      role = role,
      candidate_models = candidates,
      policy_version = policy_version,
      selection_prob = 1.0,
      routing_mode = mode,
      user_override = false,
      explored = false,
      reason = mode ~= 'adaptive' and ('mode:' .. mode) or 'single_candidate',
    }
  end

  -- 1. Explicit policy rule override (e.g. from pinned rule or /route policy)
  local rule_key = role .. ':' .. task_class
  local pinned = policy.rules and (policy.rules[rule_key] or policy.rules[task_class])
  if pinned and vim.tbl_contains(candidates, pinned) then
    return {
      model = pinned,
      effort = M.select_effort(default_effort, difficulty, 0.85, ctx.budget_pressure),
      baseline_model = default_model,
      task_class = task_class,
      difficulty = difficulty,
      role = role,
      candidate_models = candidates,
      policy_version = policy_version,
      selection_prob = 1.0,
      routing_mode = mode,
      user_override = false,
      explored = false,
      reason = 'policy_rule:' .. rule_key,
    }
  end

  -- 2. Empirical-Bayes + UCB1 cost-sensitive selection (actual + branch ONLY)
  local current_versions = {}
  for id, info in pairs(ctx.model_infos or {}) do
    if info.version then
      current_versions[id] = info.version
    end
  end
  local rates = ctx.config and ctx.config.usage and ctx.config.usage.rates or nil
  local stats = ledger and ledger:model_stats({
    task_class = task_class,
    difficulty = difficulty,
    role = role,
    current_versions = current_versions,
    stale_weight = cfg.stale_version_weight,
    current_rates = rates,
  }) or {}

  -- Fallback from (task_class, difficulty, role) -> (task_class, role) -> (role)
  local total_emp = 0
  for _, m in ipairs(candidates) do
    total_emp = total_emp + ((stats[m] and stats[m].weight_sum) or 0)
  end
  local stats_scope = 'task_class+difficulty'
  if total_emp == 0 and ledger then
    stats = ledger:model_stats({
      task_class = task_class,
      role = role,
      current_versions = current_versions,
      stale_weight = cfg.stale_version_weight,
      current_rates = rates,
    })
    stats_scope = 'task_class'
    for _, m in ipairs(candidates) do
      total_emp = total_emp + ((stats[m] and stats[m].weight_sum) or 0)
    end
  end
  if total_emp == 0 and ledger then
    stats = ledger:model_stats({
      role = role,
      current_versions = current_versions,
      stale_weight = cfg.stale_version_weight,
      current_rates = rates,
    })
    stats_scope = 'role_fallback'
    for _, m in ipairs(candidates) do
      total_emp = total_emp + ((stats[m] and stats[m].weight_sum) or 0)
    end
  end

  -- Choose a single consistent cost basis across candidates (never mix USD
  -- credits with legacy multipliers or dimensionless heuristics).
  local uniform_ranks = ModelCritic.compare_cost_ranks(candidates, { rates = rates, model_infos = ctx.model_infos })
  local default_rank = uniform_ranks[default_model] or 1.0
  local all_credits, all_mult, all_tokens = true, true, true
  for _, m in ipairs(candidates) do
    local s = stats[m]
    if not (s and s.avg_credits) then
      all_credits = false
    end
    if not (s and s.avg_multiplier_units) then
      all_mult = false
    end
    if not (s and s.avg_tokens) then
      all_tokens = false
    end
  end
  local cost_basis = all_credits and 'credits' or (all_mult and 'multiplier' or (all_tokens and 'tokens' or 'rank'))

  local raw_costs, raw_ms = {}, {}
  local max_c, max_t = 0, 0
  for _, m in ipairs(candidates) do
    local s = stats[m]
    local c
    if cost_basis == 'credits' then
      c = s.avg_credits
    elseif cost_basis == 'multiplier' then
      c = s.avg_multiplier_units
    elseif cost_basis == 'tokens' then
      c = s.avg_tokens
    else
      c = uniform_ranks[m]
    end
    raw_costs[m] = c or 1.0
    if raw_costs[m] > max_c then
      max_c = raw_costs[m]
    end
    local ms = (s and s.avg_duration_ms) or 1000
    raw_ms[m] = ms
    if ms > max_t then
      max_t = ms
    end
  end
  local ref_c = max_c > 0 and max_c or 1.0
  local ref_t = max_t > 0 and max_t or 1000

  local weights = vim.deepcopy(cfg.weights or {})
  -- Important / high-difficulty / research tasks weight quality higher over marginal cost savings
  if difficulty == 'high' or task_class == 'research' then
    weights.quality = (tonumber(weights.quality) or 1.0) * 1.35
  end
  if ctx.budget_pressure then
    weights.cost = (tonumber(weights.cost) or 0.25) * 1.8
  end
  local min_q = tonumber(cfg.min_quality) or 0.70
  local ucb_c = ctx.budget_pressure and 0 or (tonumber(cfg.ucb_c) or 0.25)
  local prior_n = 2.0
  local prior_q = 0.78

  -- Relative allowable quality drop vs default_model's empirical quality (per difficulty)
  local max_drop_cfg = cfg.max_quality_drop
  local allowed_drop
  if type(max_drop_cfg) == 'table' then
    allowed_drop = tonumber(max_drop_cfg[difficulty]) or tonumber(max_drop_cfg.medium) or 0.06
  elseif tonumber(max_drop_cfg) then
    allowed_drop = tonumber(max_drop_cfg)
  else
    allowed_drop = difficulty == 'high' and 0.02 or (difficulty == 'low' and 0.12 or 0.06)
  end
  local base_s = stats[default_model]
  local base_qw = (base_s and base_s.quality_weight_consistent) or (base_s and base_s.weight_sum) or 0
  local base_qsum = (base_s and base_s.quality_wsum_consistent) or (base_s and base_s.quality_wsum) or 0
  -- Compare on the SAME Empirical-Bayes posterior scale (apples-to-apples!)
  local base_post_q = base_qw > 0 and ((prior_n * prior_q + base_qsum) / (prior_n + base_qw)) or nil
  local rel_min_q = base_post_q and math.max(min_q, base_post_q - allowed_drop) or min_q
  local base_meets_floor = (not base_post_q) or (base_post_q >= min_q)

  local scored = {}
  local eligible = {}
  for _, m in ipairs(candidates) do
    local s = stats[m]
    -- Use scale-consistent quality weight/sum (never blindly averaging disparate quality scales)
    local qw = (s and s.quality_weight_consistent) or (s and s.weight_sum) or 0
    local qsum = (s and s.quality_wsum_consistent) or (s and s.quality_wsum) or 0
    local w = (s and s.weight_sum) or 0
    local q_post = (prior_n * prior_q + qsum) / (prior_n + qw)
    local u = RoutingLedger.utility(q_post, raw_costs[m], raw_ms[m], weights, ref_c, ref_t)
    local bonus = ucb_c * math.sqrt(math.log(total_emp + 2) / (w + 1))
    local m_rank = uniform_ranks[m] or 1.0
    -- Cold-start safety: do not blindly downgrade to an unverified (w == 0) cheaper
    -- model before counterfactual/empirical observation confirms it meets quality floor.
    local unverified_downgrade = (w == 0) and (m ~= default_model) and (m_rank < default_rank)
    -- Strict difficulty/context isolation: never downgrade a non-trivial task
    -- (medium/high) using cross-difficulty or role-fallback stats alone!
    local unsafe_fallback = (stats_scope ~= 'task_class+difficulty') and (difficulty ~= 'low') and (m ~= default_model) and (m_rank < default_rank)
    -- Budget pressure guard: never explore/escalate to a more expensive model than
    -- default_model when default_model already meets the quality floor.
    local budget_blocked = ctx.budget_pressure == true and base_meets_floor and (m ~= default_model) and (m_rank > default_rank)
    -- Effective quality floor: absolute min_quality AND relative max_quality_drop vs default_model
    local cand_floor = (m == default_model) and min_q or rel_min_q
    local meets_quality = (w == 0) or (q_post >= cand_floor)
    local entry = {
      model = m,
      q_post = q_post,
      cost = raw_costs[m],
      utility = u,
      score = u + bonus,
      n_emp = (s and s.n_empirical) or 0,
      avg_quality = s and s.avg_quality or nil,
      quality_scale = s and s.dominant_quality_scale or nil,
    }
    table.insert(scored, entry)
    if (not unverified_downgrade) and (not unsafe_fallback) and (not budget_blocked) and meets_quality then
      table.insert(eligible, entry)
    end
  end

  local pool = #eligible > 0 and eligible or scored
  table.sort(pool, function(a, b)
    if #eligible == 0 and math.abs(a.q_post - b.q_post) > 1e-6 then
      -- When nothing meets quality floor, recover quality first
      return a.q_post > b.q_post
    end
    return a.score > b.score
  end)

  local greedy = pool[1]
  local eps = math.max(0, math.min(0.5, tonumber(cfg.explore_rate) or 0.08))
  -- Never randomly explore when <=1 eligible arm, under budget pressure, or when ROI brake is paused
  if #pool <= 1 or ctx.budget_pressure == true or policy.roi_paused then
    eps = 0
  end

  local rng = ctx.rng or math.random
  local chosen = greedy
  local explored = false
  local selection_prob = 1.0
  if eps > 0 then
    if rng() < eps then
      local idx = math.min(#pool, math.max(1, math.floor(rng() * #pool) + 1))
      chosen = pool[idx]
      explored = chosen.model ~= greedy.model
      selection_prob = (chosen.model == greedy.model) and ((1 - eps) + eps / #pool) or (eps / #pool)
    else
      selection_prob = (1 - eps) + eps / #pool
    end
  end
  local ope_eligibility = (eps > 0 and #pool > 1) and 'stochastic_positive_support' or 'deterministic_no_positivity'

  local eff = M.select_effort(default_effort, difficulty, chosen.avg_quality or chosen.q_post, ctx.budget_pressure)
  local reason = string.format(
    'adaptive(%s, basis=%s, Q=%.2f, floor=%.2f, n=%d%s%s)',
    stats_scope,
    cost_basis,
    chosen.q_post,
    rel_min_q,
    chosen.n_emp,
    explored and ', explore' or '',
    ctx.budget_pressure and ', budget_pressure' or ''
  )

  return {
    model = chosen.model,
    effort = eff,
    baseline_model = default_model,
    task_class = task_class,
    difficulty = difficulty,
    role = role,
    candidate_models = candidates,
    policy_version = policy_version,
    selection_prob = math.floor(selection_prob * 10000 + 0.5) / 10000,
    ope_eligibility = ope_eligibility,
    routing_mode = mode,
    user_override = false,
    explored = explored,
    cost_basis = cost_basis,
    expected_quality = math.floor(chosen.q_post * 1000 + 0.5) / 1000,
    effective_quality_floor = math.floor(rel_min_q * 1000 + 0.5) / 1000,
    reason = reason,
  }
end

--- Status summary for `/route status` (0 LLM calls).
---@param ctrl table Controller
---@return string
function M.status_report(ctrl)
  local cfg = M.resolve_config(ctrl.config, ctrl.session)
  local ledger = ctrl.routing_ledger
  local policy = ledger and ledger:load_policy() or { version = 1, rules = {} }
  local roi = ledger and ledger:roi_summary() or { eval_count = 0, eval_tokens = 0, realized_savings_tokens = 0, net_tokens = 0, positive_roi = true }
  local bs = ctrl.eval_scheduler and ctrl.eval_scheduler:budget_status(cfg, ctrl.session and ctrl.session.usage_totals and ctrl.session.usage_totals.tokens or 0) or {}
  local cands = M.resolve_candidates(cfg, ctrl.config, ctrl:roles(), ctrl.model, ctrl.backend)
  local last = ctrl.last_routing_decision

  local lines = {
    '### Counterfactual Model Routing Status',
    '',
    string.format('- **Mode**: `%s`', cfg.mode),
    string.format('- **Policy version**: `v%d`%s', policy.version or 1, policy.roi_paused and (' (AUTO-EVAL PAUSED: ' .. tostring(policy.roi_reason) .. ')') or ''),
    string.format('- **Candidate pool**: %s', #cands > 0 and table.concat(cands, ', ') or '(none)'),
    string.format('- **Eval budget (session)**: calls `%d` (+%d reserved) / `%s` · share cap `%.0f%%` · cooldown `%d` tasks (since last: `%d`)',
      bs.eval_calls or 0,
      bs.reserved_calls or 0,
      tostring(bs.max_calls or '∞'),
      (bs.share or 0.15) * 100,
      bs.cooldown or 2,
      bs.tasks_since_eval or 0),
    string.format('- **Cumulative ROI (tokens)**: eval_cost=%d · realized_savings=%d · counterfactual_est=%d · expected_MethodA=%d · net_empirical=%+d',
      math.floor(roi.eval_tokens or 0),
      math.floor(roi.realized_savings_tokens or 0),
      math.floor(roi.counterfactual_savings_tokens or 0),
      math.floor(roi.expected_savings_tokens or 0),
      math.floor(roi.net_tokens or 0)),
  }
  if last then
    table.insert(lines, string.format('- **Last decision**: `%s` (%s/%s, p=%.2f) — %s',
      tostring(last.profile and last.profile.label or last.model), tostring(last.task_class), tostring(last.difficulty), tonumber(last.selection_prob) or 1.0, tostring(last.reason)))
  end
  if cfg.execution and cfg.execution.enabled then
    local ExecRouter = require('coagent.agent.execution_router')
    table.insert(lines, string.format('- **Execution routing**: `enabled` (objective=`%s`, dynamic_transition=`%s`, consultation=`%s`)',
      tostring(cfg.execution.objective or 'balanced'),
      tostring(cfg.execution.dynamic_transition == true),
      tostring(cfg.execution.model_initiated_consultation ~= false)))
    table.insert(lines, '')
    table.insert(lines, ExecRouter.format_execution_report(ctrl))
  end
  return table.concat(lines, '\n')
end

--- Policy details for `/route policy` (0 LLM calls).
---@param ctrl table Controller
---@return string
function M.policy_report(ctrl)
  local cfg = M.resolve_config(ctrl.config, ctrl.session)
  local ledger = ctrl.routing_ledger
  local policy = ledger and ledger:load_policy() or { version = 1, rules = {}, history = {} }
  local w = cfg.weights or {}
  local lines = {
    '### Routing Policy',
    '',
    string.format('- **Version**: `v%d` (rollback snapshots available: %d)', policy.version or 1, #(policy.history or {})),
    string.format('- **Mode**: `%s` · **Quality floor**: `%.2f` · **Explore rate (ε)**: `%.2f` · **UCB c**: `%.2f`',
      cfg.mode, tonumber(cfg.min_quality) or 0.70, tonumber(cfg.explore_rate) or 0.08, tonumber(cfg.ucb_c) or 0.25),
    string.format('- **Utility weights**: quality=`%.2f`, cost=`%.2f`, latency=`%.2f`',
      tonumber(w.quality) or 1.0, tonumber(w.cost) or 0.25, tonumber(w.latency) or 0.05),
    string.format('- **Explicit user model respected**: `%s`', tostring(cfg.respect_explicit_model ~= false)),
  }
  local rkeys = vim.tbl_keys(policy.rules or {})
  table.sort(rkeys)
  if #rkeys > 0 then
    table.insert(lines, '- **Pinned rules**:')
    for _, k in ipairs(rkeys) do
      table.insert(lines, string.format('  - `%s` → `%s`', k, tostring(policy.rules[k])))
    end
  else
    table.insert(lines, '- **Pinned rules**: _(none — empirical UCB/Bayes active when mode = adaptive)_')
  end
  return table.concat(lines, '\n')
end

return M
