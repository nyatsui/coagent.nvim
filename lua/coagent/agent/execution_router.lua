--- Counterfactual Execution Router: selects initial Execution Profiles and
--- evaluates model-initiated mid-task execution transitions without calling an
--- extra Router LLM per step.
---
--- Distinguishes three independent concepts:
---   1. Execution Profile    — initial execution topology & model roles
---   2. Execution Action     — mid-task decision (`continue`, `investigate_more`,
---                             `consult`, `delegate`, `escalate`, `switch_model`,
---                             `switch_topology`)
---   3. Execution Trajectory — realized sequence of profiles & actions taken
---
--- Objective presets (`economy` | `balanced` | `quality`) resolve directly onto
--- existing routing optimization parameters (`weights`, `min_quality`,
--- `max_quality_drop`) to avoid duplicate config management.
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')
local Pricing = require('coagent.agent.pricing')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ExecutionProfile = require('coagent.agent.execution_profile')
local TaskBoard = require('coagent.agent.task_board')

local M = {}

M.OBJECTIVES = {
  economy = {
    weights = { quality = 1.0, cost = 0.45, latency = 0.08 },
    min_quality = 0.68,
    max_quality_drop = { low = 0.14, medium = 0.08, high = 0.04 },
  },
  balanced = {
    weights = { quality = 1.0, cost = 0.25, latency = 0.05 },
    min_quality = 0.70,
    max_quality_drop = { low = 0.12, medium = 0.06, high = 0.02 },
  },
  quality = {
    weights = { quality = 1.35, cost = 0.12, latency = 0.03 },
    min_quality = 0.78,
    max_quality_drop = { low = 0.06, medium = 0.03, high = 0.01 },
  },
}

M.ACTIONS = {
  'continue',
  'investigate_more',
  'consult',
  'delegate',
  'escalate',
  'switch_model',
  'switch_topology',
}

---@param v any
---@return boolean
function M.valid_objective(v)
  return v ~= nil and M.OBJECTIVES[v] ~= nil
end

--- Resolve execution routing settings and apply objective preset cleanly onto
--- existing routing parameters without duplicating knobs.
---@param rt_cfg table resolved routing config
---@return table exec_cfg, table effective_rt_cfg
function M.resolve_config(rt_cfg)
  rt_cfg = rt_cfg or {}
  local raw = type(rt_cfg.execution) == 'table' and rt_cfg.execution or {}
  local obj = M.valid_objective(raw.objective) and raw.objective or 'balanced'
  local exec_cfg = vim.tbl_deep_extend('force', {
    enabled = false,
    objective = obj,
    profiles = {
      single = true,
      lead_worker = true,
      consultative = true,
    },
    dynamic_transition = true,
    model_initiated_consultation = true,
    switch_overhead_factor = 0.15, -- cache invalidation + handoff + re-investigation penalty
  }, raw)
  exec_cfg.objective = obj

  -- Apply objective preset onto effective routing parameters when user did
  -- not override them explicitly away from balanced defaults
  local eff = vim.deepcopy(rt_cfg)
  local preset = M.OBJECTIVES[obj]
  if preset and obj ~= 'balanced' then
    local def_bal = M.OBJECTIVES.balanced
    if vim.deep_equal(eff.weights, def_bal.weights) or not eff.weights then
      eff.weights = vim.deepcopy(preset.weights)
    end
    if eff.min_quality == def_bal.min_quality or eff.min_quality == nil then
      eff.min_quality = preset.min_quality
    end
    if vim.deep_equal(eff.max_quality_drop, def_bal.max_quality_drop) or not eff.max_quality_drop then
      eff.max_quality_drop = vim.deepcopy(preset.max_quality_drop)
    end
  end
  return exec_cfg, eff
end

--- Select the initial Execution Profile for an incoming task.
--- Uses Empirical-Bayes + UCB over `ledger:execution_stats()` (strictly
--- separated by profile_id so Sol single and Sol Lead + Luna Worker are never
--- conflated) with monetary cost priority (`credits` > `tokens` > prior rank).
---@param ctx {config:table, session:table?, rt_cfg:table, roles:table, prompt:string?, task_spec:table?, default_model:string, candidates:string[], model_infos:table<string,table>?, ledger:Coagent.RoutingLedger?, user_override:boolean?, budget_pressure:boolean?, research_enabled:boolean?, attachments:integer?, rng:(fun():number)?}
---@return table decision
function M.select_profile(ctx)
  ctx = ctx or {}
  local exec_cfg, eff_cfg = M.resolve_config(ctx.rt_cfg)
  local mode = eff_cfg.mode or 'disabled'
  local task_class, difficulty = RoutingLedger.classify_task(ctx.prompt, {
    task_spec = ctx.task_spec,
    research_enabled = ctx.research_enabled,
    attachments = ctx.attachments,
    role = 'execution',
  })

  local profiles, baseline = ExecutionProfile.build_candidates(
    eff_cfg,
    ctx.config,
    ctx.roles or {},
    ctx.default_model,
    ctx.candidates or { ctx.default_model },
    ctx.model_infos
  )
  local candidate_ids = vim.tbl_map(function(p)
    return p.id
  end, profiles)

  local ledger = ctx.ledger
  local policy = ledger and ledger:load_policy() or { version = 1, rules = {} }
  local policy_version = policy.version or 1

  -- Disabled, non-adaptive, execution routing off, or explicit user pin:
  -- keep baseline profile verbatim.
  if mode == 'disabled' or not exec_cfg.enabled or ctx.user_override == true then
    return {
      profile = baseline,
      baseline_profile = baseline,
      candidate_profiles = profiles,
      candidate_profile_ids = candidate_ids,
      model = baseline.models.primary,
      effort = baseline.efforts.primary,
      baseline_model = baseline.models.primary,
      candidate_models = ctx.candidates or { ctx.default_model },
      task_class = task_class,
      difficulty = difficulty,
      role = baseline.topology == 'lead_worker' and 'lead' or 'builder',
      policy_version = policy_version,
      selection_prob = 1.0,
      ope_eligibility = 'deterministic_no_positivity',
      routing_mode = mode,
      user_override = ctx.user_override == true,
      explored = false,
      reason = ctx.user_override and 'user_override' or (not exec_cfg.enabled and 'execution_routing_disabled' or 'disabled'),
    }
  end

  if mode ~= 'adaptive' or #profiles <= 1 then
    return {
      profile = baseline,
      baseline_profile = baseline,
      candidate_profiles = profiles,
      candidate_profile_ids = candidate_ids,
      model = baseline.models.primary,
      effort = baseline.efforts.primary,
      baseline_model = baseline.models.primary,
      candidate_models = ctx.candidates or { ctx.default_model },
      task_class = task_class,
      difficulty = difficulty,
      role = baseline.topology == 'lead_worker' and 'lead' or 'builder',
      policy_version = policy_version,
      selection_prob = 1.0,
      ope_eligibility = 'deterministic_no_positivity',
      routing_mode = mode,
      user_override = false,
      explored = false,
      reason = mode ~= 'adaptive' and ('mode:' .. mode) or 'single_profile',
    }
  end

  -- 1. Pinned execution policy rule (e.g. "exec:bugfix" -> profile_id or topology)
  local rule_key = 'exec:' .. task_class
  local pinned = policy.rules and policy.rules[rule_key]
  if pinned then
    for _, p in ipairs(profiles) do
      if p.id == pinned or p.topology == pinned then
        return {
          profile = p,
          baseline_profile = baseline,
          candidate_profiles = profiles,
          candidate_profile_ids = candidate_ids,
          model = p.models.primary,
          effort = p.efforts.primary,
          baseline_model = baseline.models.primary,
          candidate_models = ctx.candidates or { ctx.default_model },
          task_class = task_class,
          difficulty = difficulty,
          role = p.topology == 'lead_worker' and 'lead' or 'builder',
          policy_version = policy_version,
          selection_prob = 1.0,
          ope_eligibility = 'deterministic_no_positivity',
          routing_mode = mode,
          user_override = false,
          explored = false,
          reason = 'policy_rule:' .. rule_key,
        }
      end
    end
  end

  -- 2. Empirical-Bayes + UCB1 over profile-keyed execution_stats
  local current_versions = {}
  for id, info in pairs(ctx.model_infos or {}) do
    if info.version then
      current_versions[id] = info.version
    end
  end
  local rates = ctx.config and ctx.config.usage and ctx.config.usage.rates or nil
  local stats = ledger and ledger:execution_stats({
    task_class = task_class,
    difficulty = difficulty,
    current_versions = current_versions,
    stale_weight = eff_cfg.stale_version_weight,
    current_rates = rates,
  }) or {}

  local function count_emp(st)
    local sum = 0
    for _, p in ipairs(profiles) do
      sum = sum + ((st[p.id] and st[p.id].weight_sum) or 0)
    end
    return sum
  end

  local total_emp = count_emp(stats)
  local stats_scope = 'task_class+difficulty'
  if total_emp == 0 and ledger then
    stats = ledger:execution_stats({
      task_class = task_class,
      current_versions = current_versions,
      stale_weight = eff_cfg.stale_version_weight,
      current_rates = rates,
    })
    stats_scope = 'task_class'
    total_emp = count_emp(stats)
  end
  if total_emp == 0 and ledger then
    stats = ledger:execution_stats({
      current_versions = current_versions,
      stale_weight = eff_cfg.stale_version_weight,
      current_rates = rates,
    })
    stats_scope = 'global_fallback'
    total_emp = count_emp(stats)
  end

  -- Unified cost scale across ALL candidate profiles:
  -- NEVER mix empirical credits for one profile with dimensionless rank for another!
  -- When all profiles have monetary rates (via user usage.rates or built-in
  -- official Copilot pricing table), EVERY profile is evaluated in credits
  -- (Empirical-Bayes blend of observed credits + role-token monetary prior, so
  -- empirical observations supersede cold-start role ratios as data grows).
  -- Otherwise, ALL profiles fall back together to a unified token-proxy scale.
  local prior_ests = {}
  local all_monetary = true
  for _, p in ipairs(profiles) do
    local pe = Pricing.estimate_profile_prior_cost(p, {
      difficulty = difficulty,
      user_rates = rates,
      use_catalog = true,
    })
    prior_ests[p.id] = pe
    local s = stats[p.id]
    if not (s and s.avg_credits) and not pe.credits then
      all_monetary = false
    end
  end

  local cost_basis = all_monetary and 'credits' or 'token_proxy'
  local prior_cost_n = 1.0 -- low prior weight so empirical averages dominate rapidly
  local raw_costs, raw_ms, cost_sources, cost_uncertainties = {}, {}, {}, {}
  local max_c, max_t = 0, 0
  for _, p in ipairs(profiles) do
    local s = stats[p.id]
    local pe = prior_ests[p.id]
    local w_emp = (s and s.credits_w) or (s and s.weight_sum) or 0
    local c, c_src, c_unc
    if cost_basis == 'credits' then
      local emp_cr = s and s.avg_credits or nil
      local pr_cr = pe.credits or emp_cr or 1.0
      if emp_cr and w_emp > 0 then
        -- Empirical-Bayes shrinkage in the SAME monetary unit (credits):
        -- empirical measurements dominate over cold-start prior as w_emp increases.
        c = (prior_cost_n * pr_cr + w_emp * emp_cr) / (prior_cost_n + w_emp)
        c_src = w_emp >= 2 and 'empirical_credits' or 'empirical_blended'
        c_unc = pe.uncertainty / math.sqrt(w_emp + 1)
      else
        c = pr_cr
        c_src = 'prior_monetary_estimate'
        c_unc = pe.uncertainty
      end
    else
      local emp_tok = s and s.avg_tokens or nil
      local pr_tok = pe.est_tokens_billed_eq or 10000
      local w_t = (s and s.weight_sum) or 0
      if emp_tok and w_t > 0 then
        c = (prior_cost_n * pr_tok + w_t * emp_tok) / (prior_cost_n + w_t)
        c_src = w_t >= 2 and 'empirical_tokens' or 'empirical_blended'
        c_unc = pe.uncertainty / math.sqrt(w_t + 1)
      else
        c = pr_tok
        c_src = 'prior_token_estimate'
        c_unc = pe.uncertainty
      end
    end
    raw_costs[p.id] = c
    cost_sources[p.id] = c_src
    cost_uncertainties[p.id] = math.floor(c_unc * 1000 + 0.5) / 1000
    if c > max_c then
      max_c = c
    end
    local ms = (s and s.avg_duration_ms) or 1000
    raw_ms[p.id] = ms
    if ms > max_t then
      max_t = ms
    end
  end
  local ref_c = max_c > 0 and max_c or 1.0
  local ref_t = max_t > 0 and max_t or 1000
  local base_cost = raw_costs[baseline.id] or ref_c

  local weights = vim.deepcopy(eff_cfg.weights or {})
  if difficulty == 'high' or task_class == 'research' then
    weights.quality = (tonumber(weights.quality) or 1.0) * 1.35
  end
  if ctx.budget_pressure then
    weights.cost = (tonumber(weights.cost) or 0.25) * 1.8
  end
  local min_q = tonumber(eff_cfg.min_quality) or 0.70
  local ucb_c = ctx.budget_pressure and 0 or (tonumber(eff_cfg.ucb_c) or 0.25)
  local prior_n = 2.0
  local prior_q = 0.78

  local max_drop_cfg = eff_cfg.max_quality_drop
  local allowed_drop
  if type(max_drop_cfg) == 'table' then
    allowed_drop = tonumber(max_drop_cfg[difficulty]) or tonumber(max_drop_cfg.medium) or 0.06
  elseif tonumber(max_drop_cfg) then
    allowed_drop = tonumber(max_drop_cfg)
  else
    allowed_drop = difficulty == 'high' and 0.02 or (difficulty == 'low' and 0.12 or 0.06)
  end

  local base_s = stats[baseline.id]
  local base_qw = (base_s and base_s.quality_weight_consistent) or (base_s and base_s.weight_sum) or 0
  local base_qsum = (base_s and base_s.quality_wsum_consistent) or (base_s and base_s.quality_wsum) or 0
  local base_post_q = base_qw > 0 and ((prior_n * prior_q + base_qsum) / (prior_n + base_qw)) or nil
  local rel_min_q = base_post_q and math.max(min_q, base_post_q - allowed_drop) or min_q
  local base_meets_floor = (not base_post_q) or (base_post_q >= min_q)

  local scored, eligible = {}, {}
  for _, p in ipairs(profiles) do
    local s = stats[p.id]
    local qw = (s and s.quality_weight_consistent) or (s and s.weight_sum) or 0
    local qsum = (s and s.quality_wsum_consistent) or (s and s.quality_wsum) or 0
    local w = (s and s.weight_sum) or 0
    local q_post = (prior_n * prior_q + qsum) / (prior_n + qw)
    local u = RoutingLedger.utility(q_post, raw_costs[p.id], raw_ms[p.id], weights, ref_c, ref_t)
    -- Small risk penalty for unverified prior cost uncertainty (distinct from UCB exploration)
    local unc_penalty = (w == 0 and cost_sources[p.id] ~= 'empirical_credits') and (0.02 * (cost_uncertainties[p.id] or 0.5)) or 0
    local bonus = ucb_c * math.sqrt(math.log(total_emp + 2) / (w + 1))
    local p_cost = raw_costs[p.id] or base_cost

    -- Cold-start safety: do not blindly downgrade to an unverified cheaper profile
    -- before empirical observation confirms it meets quality floor.
    local unverified_downgrade = (w == 0) and (p.id ~= baseline.id) and (p_cost < base_cost)
    -- Strict context isolation: do not downgrade medium/high tasks on global fallback alone
    local unsafe_fallback = (stats_scope ~= 'task_class+difficulty') and (difficulty ~= 'low') and (p.id ~= baseline.id) and (p_cost < base_cost)
    -- Budget pressure guard: do not switch to a more expensive profile when baseline meets floor
    local budget_blocked = ctx.budget_pressure == true and base_meets_floor and (p.id ~= baseline.id) and (p_cost > base_cost)
    local cand_floor = (p.id == baseline.id) and min_q or rel_min_q
    local meets_quality = (w == 0) or (q_post >= cand_floor)

    local entry = {
      profile = p,
      q_post = q_post,
      cost = p_cost,
      cost_source = cost_sources[p.id],
      cost_uncertainty = cost_uncertainties[p.id],
      empirical_credits = s and s.avg_credits or nil,
      prior_credits = prior_ests[p.id] and prior_ests[p.id].credits or nil,
      utility = u - unc_penalty,
      score = (u - unc_penalty) + bonus,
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
      return a.q_post > b.q_post
    end
    return a.score > b.score
  end)

  local greedy = pool[1]
  local eps = math.max(0, math.min(0.5, tonumber(eff_cfg.explore_rate) or 0.08))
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
      explored = chosen.profile.id ~= greedy.profile.id
      selection_prob = (chosen.profile.id == greedy.profile.id) and ((1 - eps) + eps / #pool) or (eps / #pool)
    else
      selection_prob = (1 - eps) + eps / #pool
    end
  end
  local ope_eligibility = (eps > 0 and #pool > 1) and 'stochastic_positive_support' or 'deterministic_no_positivity'

  local cp = chosen.profile
  local reason = string.format(
    'exec_adaptive(%s, obj=%s, basis=%s, Q=%.2f, floor=%.2f, n=%d%s%s)',
    stats_scope,
    exec_cfg.objective,
    cost_basis,
    chosen.q_post,
    rel_min_q,
    chosen.n_emp,
    explored and ', explore' or '',
    ctx.budget_pressure and ', budget_pressure' or ''
  )

  return {
    profile = cp,
    baseline_profile = baseline,
    candidate_profiles = profiles,
    candidate_profile_ids = candidate_ids,
    model = cp.models.primary,
    effort = cp.efforts.primary,
    baseline_model = baseline.models.primary,
    candidate_models = ctx.candidates or { ctx.default_model },
    task_class = task_class,
    difficulty = difficulty,
    role = cp.topology == 'lead_worker' and 'lead' or 'builder',
    policy_version = policy_version,
    selection_prob = math.floor(selection_prob * 10000 + 0.5) / 10000,
    ope_eligibility = ope_eligibility,
    routing_mode = mode,
    user_override = false,
    explored = explored,
    cost_basis = cost_basis,
    cost_source = chosen.cost_source,
    cost_uncertainty = chosen.cost_uncertainty,
    empirical_credits = chosen.empirical_credits,
    prior_credits = chosen.prior_credits,
    expected_quality = math.floor(chosen.q_post * 1000 + 0.5) / 1000,
    effective_quality_floor = math.floor(rel_min_q * 1000 + 0.5) / 1000,
    reason = reason,
  }
end

--- Build a progress state signature used for state-based anti-oscillation
--- (returning to the same profile with zero workspace/context/verification
--- progress is blocked, while legitimate multi-phase transitions after real
--- progress are allowed).
---@param ctrl table
---@return string
local function progress_signature(ctrl)
  local t = ctrl and ctrl.task or {}
  local edit_seq = tonumber(t.edit_seq) or 0
  local rev = TaskBoard.revision(t)
  local checks = type(t.checks) == 'table' and #t.checks or 0
  return string.format('e%d:r%d:c%d', edit_seq, rev, checks)
end

--- Evaluate a mid-task execution transition using remaining-cost utility:
---   U_t(a | s_t) = E[Q_terminal | s_t, a] - lambda * E[C_remaining | s_t, a]
--- Uses historical execution_stats when available (falling back to unified
--- monetary priors from `pricing.lua`), distinguishes failures with vs without
--- progress and non-model failures, prevents oscillation via state-progress
--- tracking rather than a rigid transition count cap, and NEVER auto-switches
--- in `observe` / `recommend` / `evaluate` modes.
---@param ctrl table
---@param proposal {action:string, target_topology:string?, target_model:string?, reason:string?, expected_remaining_steps:integer?, consultant_recommended:boolean?}
---@return {approved:boolean, action:string, target_profile:table?, utility_stay:number?, utility_target:number?, overhead_cost:number?, cost_scale:string?, reason:string}
function M.evaluate_transition(ctrl, proposal)
  proposal = proposal or {}
  local action = tostring(proposal.action or 'continue')
  if not vim.tbl_contains(M.ACTIONS, action) then
    return { approved = false, action = 'continue', reason = 'unknown execution action: ' .. action }
  end
  if action == 'continue' or action == 'investigate_more' then
    return { approved = true, action = action, reason = 'staying on active execution profile' }
  end

  local t = ctrl.task
  if not t then
    return { approved = false, action = 'continue', reason = 'no active task' }
  end
  local rt_cfg = ctrl:routing()
  local exec_cfg, eff_cfg = M.resolve_config(rt_cfg)
  -- Strict mode guard: observe / recommend / evaluate NEVER auto-switch execution topology
  if eff_cfg.mode ~= 'adaptive' then
    return { approved = false, action = 'continue', reason = 'automatic transitions disabled in routing mode: ' .. tostring(eff_cfg.mode) }
  end
  if not (exec_cfg.enabled and exec_cfg.dynamic_transition) then
    return { approved = false, action = 'continue', reason = 'dynamic_transition is disabled' }
  end
  -- Never override explicit user pins (/strong, opts.model, pinned session model/preset)
  if t.strong or t.model_override or (t.routing_decision and t.routing_decision.user_override) then
    return { approved = false, action = 'continue', reason = 'explicit user model/role override is pinned' }
  end
  local limit = ctrl:_check_limits()
  if limit then
    return { approved = false, action = 'continue', reason = 'budget/limit reached: ' .. tostring(limit) }
  end

  local cur = t.execution_profile
  local cands = (t.routing_decision and t.routing_decision.candidate_profiles) or {}
  if not cur or #cands == 0 then
    return { approved = false, action = 'continue', reason = 'no candidate execution profiles available' }
  end

  -- Resolve target profile strictly from the user-permitted candidate pool
  local target = nil
  local want_topo = proposal.target_topology
  local want_model = proposal.target_model
  if action == 'escalate' and not want_topo then
    want_topo = 'single_strong'
  elseif action == 'delegate' and not want_topo then
    want_topo = 'lead_worker'
  elseif action == 'consult' and not want_topo then
    want_topo = 'consultative'
  end

  for _, p in ipairs(cands) do
    local topo_ok = (not want_topo) or (p.topology == want_topo)
    local model_ok = (not want_model) or (p.models and p.models.primary == want_model)
    if topo_ok and model_ok and p.id ~= cur.id then
      target = p
      break
    end
  end
  if not target then
    return {
      approved = false,
      action = 'continue',
      reason = string.format('requested transition (%s%s%s) is not in permitted candidate profiles',
        action, want_topo and (' topology=' .. want_topo) or '', want_model and (' model=' .. want_model) or ''),
    }
  end

  -- State-based anti-oscillation: block returning to the same profile under an
  -- unchanged (edit_seq, context_revision, checks) state!
  t.execution_state = t.execution_state or { transitions = 0, cache_invalidations = 0, visited_states = {} }
  t.execution_state.visited_states = t.execution_state.visited_states or {}
  local sig = progress_signature(ctrl)
  t.execution_state.visited_states[cur.id .. '@' .. sig] = true
  if t.execution_state.visited_states[target.id .. '@' .. sig] then
    return {
      approved = false,
      action = 'continue',
      reason = string.format('anti-oscillation: %s already visited under unchanged progress state (%s)', target.topology, sig),
    }
  end

  -- Progress-aware failure & cause diagnosis
  local fail_cnt = 0
  for _, v in pairs(t.fail_counts or {}) do
    fail_cnt = fail_cnt + (tonumber(v) or 0)
  end
  local non_model_denials = tonumber(t.denials) or 0
  if non_model_denials > 0 and fail_cnt == 0 and not proposal.consultant_recommended and action == 'escalate' then
    return {
      approved = false,
      action = 'continue',
      reason = 'recent blockage was a permission/user denial (non-model issue); avoid escalating model',
    }
  end
  local made_progress = (tonumber(t.edit_seq) or 0) > (tonumber(t.execution_state.last_transition_edit_seq) or 0)

  -- Unified remaining-cost estimation from historical execution_stats + official pricing table
  local rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates or nil
  local difficulty = (t.routing_decision and t.routing_decision.difficulty) or 'medium'
  local task_class = (t.routing_decision and t.routing_decision.task_class) or 'general'
  local elapsed_steps = math.max(0, tonumber(t.steps) or 0)
  local rem_steps = math.max(1, math.min(12, tonumber(proposal.expected_remaining_steps) or 4))
  local rem_frac = rem_steps / math.max(rem_steps + elapsed_steps, 4)

  local ledger = ctrl.routing_ledger
  local stats = ledger and ledger:execution_stats({ task_class = task_class, difficulty = difficulty, current_rates = rates }) or {}
  local cur_s = stats[cur.id]
  local tgt_s = stats[target.id]

  local cur_prior = Pricing.estimate_profile_prior_cost(cur, { difficulty = difficulty, user_rates = rates, use_catalog = true, remaining_fraction = rem_frac })
  local tgt_prior = Pricing.estimate_profile_prior_cost(target, { difficulty = difficulty, user_rates = rates, use_catalog = true, remaining_fraction = rem_frac })
  local use_credits = ((cur_s and cur_s.avg_credits) or cur_prior.credits) and ((tgt_s and tgt_s.avg_credits) or tgt_prior.credits)
  local cost_scale = use_credits and 'credits' or 'token_proxy'

  local function remaining_cost(s, prior_e)
    if use_credits then
      local emp = s and s.avg_credits and (s.avg_credits * rem_frac) or nil
      local pr = prior_e.credits or emp or 1.0
      local w = (s and s.credits_w) or 0
      return (emp and w > 0) and ((pr + w * emp) / (1 + w)) or pr
    end
    local emp = s and s.avg_tokens and (s.avg_tokens * rem_frac) or nil
    local pr = prior_e.est_tokens_billed_eq or 5000
    local w = (s and s.weight_sum) or 0
    return (emp and w > 0) and ((pr + w * emp) / (1 + w)) or pr
  end

  local c_rem_stay = remaining_cost(cur_s, cur_prior)
  local c_rem_tgt_base = remaining_cost(tgt_s, tgt_prior)

  -- Budget pressure guard: reject upgrading to a more expensive profile under
  -- severe budget pressure unless failures stalled without progress or consultant recommended takeover.
  local bud = ctrl:budgets()
  local bu = ctrl:budget_usage()
  local pressure_ratio = tonumber(eff_cfg.budget_pressure_ratio) or 0.80
  local under_pressure = false
  if bud and bud.tokens and bud.tokens > 0 and bu and bu.tokens and (bu.tokens / bud.tokens) >= pressure_ratio then
    under_pressure = true
  end
  if bud and bud.credits and bud.credits > 0 and bu and bu.credits and (bu.credits / bud.credits) >= pressure_ratio then
    under_pressure = true
  end
  if under_pressure and c_rem_tgt_base > c_rem_stay and fail_cnt == 0 and not proposal.consultant_recommended then
    return { approved = false, action = 'continue', cost_scale = cost_scale, reason = 'budget pressure blocks upgrading without stalled failures' }
  end

  -- Terminal quality estimate from empirical history (shrunk to cold-start prior)
  local prior_q_cur = cur.topology == 'single_cheap' and 0.72 or 0.84
  local prior_q_tgt = target.topology == 'single_strong' and 0.90 or (target.topology == 'lead_worker' and 0.88 or 0.84)
  local q_cur = (cur_s and cur_s.avg_quality) and ((2 * prior_q_cur + cur_s.weight_sum * cur_s.avg_quality) / (2 + cur_s.weight_sum)) or prior_q_cur
  local q_tgt = (tgt_s and tgt_s.avg_quality) and ((2 * prior_q_tgt + tgt_s.weight_sum * tgt_s.avg_quality) / (2 + tgt_s.weight_sum)) or prior_q_tgt

  -- Progress-aware quality adjustment: stalled failures drop q_cur more sharply
  -- than errors where real workspace progress is still occurring.
  if proposal.consultant_recommended == true then
    q_cur = math.min(q_cur - 0.25, 0.45)
  elseif action == 'escalate' or fail_cnt >= 2 then
    local stall_pen = made_progress and 0.14 or 0.28
    q_cur = math.max(0.25, q_cur - stall_pen - math.min(0.20, fail_cnt * 0.05))
  elseif action == 'delegate' and cur.topology == 'single_strong' then
    q_tgt = math.max(q_tgt, q_cur - 0.02)
  end

  -- Switching overhead in the EXACT SAME unit as c_rem_stay / c_rem_tgt_base:
  -- covers context handoff, prompt cache invalidation, and re-investigation.
  local switching_model = (cur.models and cur.models.primary) ~= (target.models and target.models.primary)
  local overhead = (tonumber(exec_cfg.switch_overhead_factor) or 0.15) * (switching_model and 0.35 or 0.15) * c_rem_tgt_base
  local c_rem_tgt = c_rem_tgt_base + overhead
  local ref_c = math.max(c_rem_stay, c_rem_tgt, 0.0001)

  local w_c = tonumber(eff_cfg.weights and eff_cfg.weights.cost) or 0.25
  local w_q = tonumber(eff_cfg.weights and eff_cfg.weights.quality) or 1.0
  local lambda = w_c / math.max(0.01, w_q)

  local u_stay = q_cur - lambda * (c_rem_stay / ref_c)
  local u_tgt = q_tgt - lambda * (c_rem_tgt / ref_c)

  if u_tgt + 1e-6 >= u_stay then
    return {
      approved = true,
      action = action,
      target_profile = target,
      cost_scale = cost_scale,
      utility_stay = math.floor(u_stay * 1000 + 0.5) / 1000,
      utility_target = math.floor(u_tgt * 1000 + 0.5) / 1000,
      overhead_cost = math.floor(overhead * 10000 + 0.5) / 10000,
      reason = string.format('approved %s -> %s (scale=%s, U_target=%.3f >= U_stay=%.3f, rem_frac=%.2f, overhead=%.4f)',
        cur.topology, target.topology, cost_scale, u_tgt, u_stay, rem_frac, overhead),
    }
  end
  return {
    approved = false,
    action = 'continue',
    cost_scale = cost_scale,
    utility_stay = math.floor(u_stay * 1000 + 0.5) / 1000,
    utility_target = math.floor(u_tgt * 1000 + 0.5) / 1000,
    overhead_cost = math.floor(overhead * 10000 + 0.5) / 10000,
    reason = string.format('kept %s (scale=%s, U_stay=%.3f > U_target=%.3f after switching overhead %.4f)',
      cur.topology, cost_scale, u_stay, u_tgt, overhead),
  }
end

--- Apply an approved execution profile transition strictly at a safe loop
--- boundary (after all tool calls in the current turn have committed their
--- results). Never mutates `session.roles` or `session.model`.
---@param ctrl table
---@param transition {action:string, target_profile:table, reason:string?, handoff_summary:string?}
---@return boolean applied
function M.apply_transition(ctrl, transition)
  local t = ctrl and ctrl.task
  if not (t and transition and transition.target_profile) then
    return false
  end
  local prev = t.execution_profile
  local next_p = transition.target_profile
  if prev and prev.id == next_p.id then
    return false
  end

  t.execution_profile = next_p
  t.routed_model = next_p.models and next_p.models.primary or nil
  t.routed_effort = next_p.efforts and next_p.efforts.primary or nil
  -- Force system prompt & tool schema refresh on next request
  t.system_prompt = nil
  t.system_mode = nil

  t.execution_state = t.execution_state or { transitions = 0, cache_invalidations = 0, visited_states = {} }
  t.execution_state.visited_states = t.execution_state.visited_states or {}
  local sig = progress_signature(ctrl)
  if prev then
    t.execution_state.visited_states[prev.id .. '@' .. sig] = true
  end
  t.execution_state.visited_states[next_p.id .. '@' .. sig] = true
  t.execution_state.last_transition_edit_seq = tonumber(t.edit_seq) or 0
  t.execution_state.transitions = (t.execution_state.transitions or 0) + 1
  if not prev or (prev.models and prev.models.primary) ~= (next_p.models and next_p.models.primary) then
    t.execution_state.cache_invalidations = (t.execution_state.cache_invalidations or 0) + 1
  end

  t.execution_trajectory = t.execution_trajectory or {}
  table.insert(t.execution_trajectory, {
    boundary = 'safe_loop_boundary',
    action = transition.action or 'switch_topology',
    from_profile_id = prev and prev.id or nil,
    from_topology = prev and prev.topology or nil,
    profile_id = next_p.id,
    topology = next_p.topology,
    model = next_p.models and next_p.models.primary or nil,
    reason = util.clip(tostring(transition.reason or ''), 200),
    -- Model-initiated transition: unknown propensity (never fabricate selection_prob!)
    selection_prob = nil,
    ts = os.time(),
  })

  -- Sync Task Context so the incoming profile knows already-applied edits and
  -- does not re-apply completed changes!
  local TaskBoard = require('coagent.agent.task_board')
  TaskBoard.sync_from_controller(ctrl)
  local changed = TaskBoard.get_context_item(t, 'CTX-CHANGES')
  local handoff = {
    string.format('[Execution transition: %s -> %s (%s).',
      prev and prev.label or 'initial', next_p.label, tostring(transition.reason or transition.action)),
  }
  if transition.handoff_summary and vim.trim(transition.handoff_summary) ~= '' then
    table.insert(handoff, 'Handoff summary: ' .. util.clip(vim.trim(transition.handoff_summary), 600))
  end
  if changed and changed.body and changed.body ~= '' then
    table.insert(handoff, 'Already-applied file edits (do NOT re-apply these completed edits): ' .. changed.body:gsub('\n', ', '))
  end
  table.insert(handoff, 'Continue cleanly from the current workspace state.]')
  table.insert(ctrl.session.messages, {
    role = 'user',
    content = table.concat(handoff, '\n'),
    injected = true,
  })

  ctrl.events:emit('model', ctrl:active_model())
  ctrl.events:emit('roles', ctrl:roles())
  ctrl.events:emit('routing', { transition = transition, profile = next_p })
  return true
end

--- Render detailed execution profile, per-model/role cost breakdown,
--- transition trace, and honest comparison against strong single baseline.
---@param ctrl table
---@return string
function M.format_execution_report(ctrl)
  local t = ctrl.task
  local last_rec = ctrl.last_routing_record
  local profile = (t and t.execution_profile) or nil
  local profile_label = (profile and profile.label)
    or (last_rec and (last_rec.profile_label or last_rec.profile_id))
    or ExecutionProfile.from_roles(ctrl:roles(), ctrl:active_model()).label

  local u = (t and t.usage) or (ctrl.session and ctrl.session.usage_totals) or Usage.new()
  local rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates or nil

  local lines = {
    'Execution profile: ' .. tostring(profile_label),
    '',
  }

  -- Unified monetary cost calculation via Pricing.estimate_usage so per-model,
  -- per-role, and total credits are strictly identical across all views.
  local pest = Pricing.estimate_usage(u, rates, { use_catalog = true })
  local models = vim.tbl_keys(u.models or {})
  table.sort(models)
  if #models > 0 then
    for _, mid in ipairs(models) do
      local m = u.models[mid]
      local cr = pest.by_model_credits and pest.by_model_credits[mid] or nil
      local cost_str
      if cr ~= nil then
        cost_str = string.format('~$%.4f (%s credits)', cr / 100, Usage.format_credits(cr))
      else
        cost_str = string.format('unknown monetary rate (%s tokens proxy)', Usage.k(m.tokens or 0))
      end
      table.insert(lines, string.format('%s execution', mid))
      table.insert(lines, string.format('  Requests: %d · Tokens: %s', m.requests or 0, Usage.k(m.tokens or 0)))
      table.insert(lines, string.format('  Estimated cost: %s', cost_str))
    end
  end

  local role_order = { 'lead', 'builder', 'worker', 'consultation', 'advisor', 'director', 'critic', 'supervisor', 'routing_evaluation' }
  local role_src = (type(u.execution_roles) == 'table' and next(u.execution_roles) ~= nil) and u.execution_roles or (u.roles or {})
  local role_lines = {}
  for _, rname in ipairs(role_order) do
    local rs = role_src[rname]
    if rs and (rs.requests or 0) > 0 then
      local rcr = pest.by_role_credits and pest.by_role_credits[rname] or nil
      table.insert(role_lines, string.format('  %-18s %d req · %s tokens%s',
        rname, rs.requests, Usage.k(rs.tokens or 0),
        rcr ~= nil and string.format(' · ~$%.4f (%s cr)', rcr / 100, Usage.format_credits(rcr)) or ''))
    end
  end
  if #role_lines > 0 then
    table.insert(lines, '')
    table.insert(lines, 'By execution role:')
    vim.list_extend(lines, role_lines)
  end

  local traj = (t and t.execution_trajectory) or (last_rec and last_rec.execution_trajectory) or {}
  if #traj > 0 then
    table.insert(lines, '')
    table.insert(lines, 'Transitions:')
    for _, step in ipairs(traj) do
      table.insert(lines, string.format('  [%s] %s%s%s',
        tostring(step.boundary or 'step'),
        tostring(step.action or 'step'),
        step.topology and (' -> ' .. tostring(step.topology)) or (step.model and (' (' .. tostring(step.model) .. ')') or ''),
        step.reason and step.reason ~= '' and (' — ' .. util.ellipsize(step.reason, 80)) or ''))
    end
  end

  table.insert(lines, '')
  if pest.credits ~= nil and pest.cost_status == 'monetary_estimated' then
    table.insert(lines, string.format('Total estimated cost: ~$%.4f (%s credits) [%s]',
      pest.credits / 100, Usage.format_credits(pest.credits), pest.cost_status))
  elseif pest.credits ~= nil then
    table.insert(lines, string.format('Total estimated cost: ~$%.4f (%s credits, partial — %s)',
      pest.credits / 100, Usage.format_credits(pest.credits), tostring(pest.cost_status)))
  else
    table.insert(lines, string.format('Total estimated cost: monetary cost unavailable [%s] (%s tokens proxy)',
      tostring(pest.cost_status), Usage.k(u.tokens or 0)))
  end

  -- Honest comparison vs single_strong baseline (measured vs historical vs unverified)
  local ledger = ctrl.routing_ledger
  if ledger and last_rec then
    local branches = ledger:list({ kind = 'branch', task_id = last_rec.task_id })
    local measured_strong = nil
    for _, b in ipairs(branches) do
      if b.topology == 'single_strong' or (b.profile_id and b.profile_id:match('^single_strong|')) then
        measured_strong = b
        break
      end
    end
    if measured_strong then
      table.insert(lines, string.format('Comparison vs single_strong [MEASURED branch]: Q=%.2f vs %.2f',
        tonumber(last_rec.quality) or 0, tonumber(measured_strong.quality) or 0))
    else
      local estats = ledger:execution_stats({ task_class = last_rec.task_class, difficulty = last_rec.difficulty })
      local hist_strong = nil
      for pid, st in pairs(estats) do
        if pid:match('^single_strong|') and (st.n_empirical or 0) > 0 then
          hist_strong = st
          break
        end
      end
      if hist_strong then
        table.insert(lines, string.format('Comparison vs single_strong [HISTORICAL expected, n=%d]: avg_Q=%.2f%s',
          hist_strong.n_empirical,
          tonumber(hist_strong.avg_quality) or 0,
          hist_strong.avg_credits and string.format(', avg_cost=%.2fcr', hist_strong.avg_credits) or ''))
      else
        table.insert(lines, 'Comparison vs single_strong [UNVERIFIED]: no measured or historical single_strong baseline yet.')
      end
    end
  end
  return table.concat(lines, '\n')
end

--- Tool enabling the executing model to propose a safe-boundary mid-task
--- execution transition (never executes mid-turn; queued on `ctrl.task.pending_transition`
--- and applied by `Controller:_loop` once all tool calls in the turn commit).
M.tool = {
  name = 'execution_control',
  kind = 'read',
  description = 'Propose a safe-boundary execution transition when remaining work strongly benefits from a different model or topology '
    .. '(e.g. `escalate` to a stronger model on unexpected complexity, `delegate` from single_strong to lead_worker after plan is clear, '
    .. '`switch_topology` from lead_worker to direct single execution, or `consult`). '
    .. 'Evaluated against remaining-cost utility, switching overhead, permissions, and budgets; applied cleanly after the current turn\'s tool calls finish.',
  schema = {
    type = 'object',
    required = { 'action', 'reason' },
    properties = {
      action = { type = 'string', enum = M.ACTIONS, description = 'Proposed action: continue | investigate_more | consult | delegate | escalate | switch_model | switch_topology' },
      target_topology = { type = 'string', enum = ExecutionProfile.TOPOLOGIES, description = 'Optional target topology.' },
      target_model = { type = 'string', description = 'Optional target primary model (must be in permitted candidates).' },
      expected_remaining_steps = { type = 'integer', description = 'Estimated remaining steps (1-12).' },
      handoff_summary = { type = 'string', description = 'Concise summary of findings and already-applied changes so the next phase avoids rework.' },
      reason = { type = 'string', description = 'Why this transition improves remaining quality/cost trade-off.' },
    },
  },
  title = function(args)
    return 'Execution: ' .. tostring(args.action or 'evaluate') .. (args.target_topology and (' -> ' .. tostring(args.target_topology)) or '')
  end,
  prepare = function(args, ctx)
    if not (ctx and ctx.ctrl and ctx.ctrl.task) then
      return nil, 'execution_control requires an active task'
    end
    local exec_cfg = M.resolve_config(ctx.ctrl:routing())
    if not (exec_cfg.enabled and exec_cfg.dynamic_transition) then
      return nil, 'execution_control requires routing.execution.enabled and dynamic_transition'
    end
    if type(args.action) ~= 'string' or not vim.tbl_contains(M.ACTIONS, args.action) then
      return nil, 'invalid action'
    end
    return {}
  end,
  run = function(args, ctx)
    local ctrl = ctx.ctrl
    local eval_res = M.evaluate_transition(ctrl, args)
    if eval_res.approved and eval_res.target_profile then
      ctrl.task.pending_transition = {
        action = eval_res.action,
        target_profile = eval_res.target_profile,
        reason = tostring(args.reason or eval_res.reason),
        handoff_summary = args.handoff_summary,
      }
      return {
        ok = true,
        output = string.format('Transition scheduled for end of turn: %s (%s). Finish this turn without redundant edits; already-applied changes will be preserved.',
          eval_res.target_profile.label, eval_res.reason),
        summary = 'scheduled -> ' .. eval_res.target_profile.topology,
        meta = { scheduled_transition = eval_res.target_profile.id },
      }
    end
    return {
      ok = true,
      output = 'Transition not applied: ' .. tostring(eval_res.reason) .. '. Continue on current execution profile.',
      summary = 'stay (' .. tostring(eval_res.action) .. ')',
    }
  end,
}

--- Runtime routing policies (Phase 9: deterministic, transparent, NO quota-avoidance hopping).
M.RUNTIME_POLICIES = {
  'manual',
  'fixed_graph',
  'node_specified',
  'capability_based',
  'empirical_assisted',
  'independent_verification',
}

--- Select an Execution Runtime for a task or Task Graph node under the configured
--- runtime routing policy. Never conflates incompatible billing units and NEVER
--- hops across providers to circumvent service quotas or rate limits.
---@param ctx {config:table?, default_runtime:string?, policy:string?, node:table?, readonly:boolean?, require_approvals:boolean?, previous_runtime:string?, task_class:string?, ledger:table?, min_samples:integer?, rate_limited_runtimes:table<string,boolean>?}
---@return {runtime_id:string, policy:string, reason:string, candidates:string[], quota_blocked:boolean?}
function M.select_runtime(ctx)
  ctx = ctx or {}
  local Runtime = require('coagent.runtime')
  local cfg = ctx.config or {}
  local rcfg = cfg.runtime or {}
  local policy = tostring(ctx.policy or rcfg.routing_policy or 'manual'):lower()
  local default_rt = tostring(ctx.default_runtime or rcfg.default or 'native')
  local ws_root = ctx.workspace_root
  local node = type(ctx.node) == 'table' and ctx.node or nil
  local need_readonly = ctx.readonly == true or (node and node.readonly == true) or false
  local need_approvals = ctx.require_approvals == true

  local function is_allowed(rid)
    return Runtime.check_policy(rid, cfg, {
      readonly = need_readonly,
      workspace_root = ws_root,
    })
  end

  -- Hard policy guard: never auto-hop away from a rate-limited runtime to dodge quotas
  if type(ctx.rate_limited_runtimes) == 'table' and ctx.rate_limited_runtimes[default_rt] then
    return {
      runtime_id = default_rt,
      policy = policy,
      reason = 'runtime `' .. default_rt .. '` reached official rate/quota limit; automatic quota-avoidance hopping is prohibited',
      candidates = { default_rt },
      quota_blocked = true,
    }
  end

  -- Node-specified / fixed_graph always honor explicit node.runtime ONLY when permitted by project/global policy
  if node and type(node.runtime) == 'string' and node.runtime ~= '' then
    local ok_pol, perr = is_allowed(node.runtime)
    if ok_pol then
      return {
        runtime_id = node.runtime,
        policy = policy,
        reason = 'node explicitly specified runtime=' .. node.runtime,
        candidates = { node.runtime },
      }
    end
    local ok_def, derr = is_allowed(default_rt)
    if ok_def then
      return {
        runtime_id = default_rt,
        policy = policy,
        reason = string.format('node runtime %s blocked (%s); falling back to permitted default %s', node.runtime, tostring(perr), default_rt),
        candidates = { default_rt },
      }
    end
    return {
      runtime_id = nil,
      policy = policy,
      policy_blocked = true,
      reason = string.format('node runtime %s blocked (%s) and default %s also blocked (%s)', node.runtime, tostring(perr), default_rt, tostring(derr)),
      candidates = {},
    }
  end

  -- Enforce project/global policy on default_rt even in manual/fixed_graph/node_specified modes!
  local def_ok, def_err = is_allowed(default_rt)
  if policy == 'manual' or policy == 'fixed_graph' or policy == 'node_specified' then
    if not def_ok then
      return {
        runtime_id = nil,
        policy = policy,
        policy_blocked = true,
        reason = string.format('configured runtime %s blocked by policy: %s', default_rt, tostring(def_err)),
        candidates = {},
      }
    end
    return {
      runtime_id = default_rt,
      policy = policy,
      reason = 'policy=' .. policy .. ' (using configured runtime)',
      candidates = { default_rt },
    }
  end

  -- Collect permitted, available, non-held candidate runtimes that satisfy hard safety & project policies
  local eligible = {}
  for _, st in ipairs(Runtime.probe_all(cfg)) do
    local ok_pol = is_allowed(st.id)
    local caps = st.capabilities or {}
    local cap_ok = (not need_readonly or caps.readonly_enforcement == true)
      and (not need_approvals or caps.approval_events == true)
      and not (type(ctx.rate_limited_runtimes) == 'table' and ctx.rate_limited_runtimes[st.id])
    if ok_pol and cap_ok then
      table.insert(eligible, st)
    end
  end
  local cand_ids = vim.tbl_map(function(s)
    return s.id
  end, eligible)
  if #eligible == 0 then
    if not def_ok then
      return {
        runtime_id = nil,
        policy = policy,
        policy_blocked = true,
        reason = string.format('no eligible runtime satisfies policy/project_policies (default %s blocked: %s)', default_rt, tostring(def_err)),
        candidates = {},
      }
    end
    return {
      runtime_id = default_rt,
      policy = policy,
      reason = 'no eligible alternative runtime satisfies policy/capabilities; keeping ' .. default_rt,
      candidates = { default_rt },
    }
  end

  if policy == 'independent_verification' then
    local prev = ctx.previous_runtime
    local is_ver_node = node and (node.type == 'verify' or (node.research_stage and tostring(node.research_stage):match('review|verify|skeptic')) or tostring(node.title or ''):lower():match('verify|review|audit|check'))
    if prev and prev ~= '' and (is_ver_node or ctx.force_independent == true) then
      for _, st in ipairs(eligible) do
        if st.id ~= prev then
          return {
            runtime_id = st.id,
            policy = policy,
            reason = string.format('independent verification assigned %s (distinct from producer %s)', st.id, prev),
            candidates = cand_ids,
          }
        end
      end
    end
    local fallback_id = def_ok and default_rt or eligible[1].id
    return {
      runtime_id = fallback_id,
      policy = policy,
      reason = 'independent_verification: keeping ' .. fallback_id,
      candidates = cand_ids,
    }
  end

  if policy == 'capability_based' then
    for _, st in ipairs(eligible) do
      if st.id == default_rt then
        return {
          runtime_id = st.id,
          policy = policy,
          reason = 'capability_based: default runtime satisfies required capabilities',
          candidates = cand_ids,
        }
      end
    end
    return {
      runtime_id = eligible[1].id,
      policy = policy,
      reason = 'capability_based: selected ' .. eligible[1].id .. ' to satisfy readonly/approval/project policy requirements',
      candidates = cand_ids,
    }
  end

  if policy == 'empirical_assisted' and ctx.ledger and ctx.ledger.runtime_stats then
    local min_n = math.max(1, tonumber(ctx.min_samples) or 3)
    local stats = ctx.ledger:runtime_stats({ task_class = ctx.task_class })
    local best, best_q = nil, -1
    for _, st in ipairs(eligible) do
      local rs = stats[st.id]
      if rs and (rs.n_empirical or 0) >= min_n and tonumber(rs.avg_quality) then
        if rs.avg_quality > best_q then
          best_q = rs.avg_quality
          best = st.id
        end
      end
    end
    if best then
      return {
        runtime_id = best,
        policy = policy,
        reason = string.format('empirical_assisted: selected %s (avg_Q=%.2f, n>=%d; billing units not conflated)', best, best_q, min_n),
        candidates = cand_ids,
      }
    end
    local fallback_id = def_ok and default_rt or eligible[1].id
    return {
      runtime_id = fallback_id,
      policy = policy,
      reason = string.format('empirical_assisted: insufficient empirical samples (<%d); staying on %s', min_n, fallback_id),
      candidates = cand_ids,
    }
  end

  local fallback_id = def_ok and default_rt or eligible[1].id
  return {
    runtime_id = fallback_id,
    policy = policy,
    reason = 'fallback to ' .. fallback_id,
    candidates = cand_ids,
  }
end

return M
