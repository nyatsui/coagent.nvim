--- Budget-Aware Evaluation Scheduler (Value of Information + Exploration Guards).
---
--- Decides whether a completed task warrants spending evaluation budget on:
---   - 'partial' (Method B: single-turn side-effect-free boundary re-execution)
---   - 'branch'  (Method C: isolated closed-loop branching rollout)
---   - 'skip'    (do not spend additional eval tokens)
---
--- Guarantees:
---   * Hard evaluation budget caps (share, calls, tokens, credits, branches/task).
---   * Concurrency-safe in-flight budget reservation (`reserve` / `settle` / `release`)
---     so overlapping async evaluations can NEVER double-spend past hard caps.
---   * Random audit sampling (`random_sample_rate`) to mitigate failure-only bias.
---   * Automatic ROI brake based strictly on empirical savings (realized +
---     counterfactual), NEVER unverified Method A expected savings.
local M = {}

---@class Coagent.EvalScheduler
---@field eval_calls integer
---@field eval_tokens number
---@field eval_credits number
---@field reserved_calls integer
---@field reserved_tokens number
---@field reserved_credits number
---@field tasks_since_eval integer
---@field branches_by_task table<string, integer>
---@field reserved_branches_by_task table<string, integer>
---@field reservations table<integer, table>
---@field _res_seq integer
---@field rng fun():number
local Scheduler = {}
Scheduler.__index = Scheduler

---@param opts {rng:(fun():number)?}?
---@return Coagent.EvalScheduler
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    eval_calls = 0,
    eval_tokens = 0,
    eval_credits = 0,
    reserved_calls = 0,
    reserved_tokens = 0,
    reserved_credits = 0,
    tasks_since_eval = 999,
    branches_by_task = {},
    reserved_branches_by_task = {},
    controls_by_task = {},
    reserved_controls_by_task = {},
    reservations = {},
    _res_seq = 0,
    rng = opts.rng or math.random,
  }, Scheduler)
end

--- Record a primary task completion (advances cooldown counter).
function Scheduler:on_task_complete()
  self.tasks_since_eval = self.tasks_since_eval + 1
end

--- Record realized evaluation spending against session counters.
---@param task_id string?
---@param method 'partial'|'branch'|'control'
---@param cost table?
function Scheduler:record_eval(task_id, method, cost)
  cost = cost or {}
  self.eval_calls = self.eval_calls + math.max(1, tonumber(cost.requests) or 1)
  self.eval_tokens = self.eval_tokens + (tonumber(cost.tokens_billed_eq) or tonumber(cost.tokens_total) or 0)
  if tonumber(cost.credits) then
    self.eval_credits = self.eval_credits + tonumber(cost.credits)
  end
  self.tasks_since_eval = 0
  if task_id and method == 'branch' then
    self.branches_by_task[task_id] = (self.branches_by_task[task_id] or 0) + 1
  elseif task_id and method == 'control' then
    self.controls_by_task[task_id] = (self.controls_by_task[task_id] or 0) + 1
  end
end

--- Atomically reserve evaluation budget BEFORE launching an async evaluation,
--- preventing overlapping async evaluations from overshooting budget caps.
---@param cfg table
---@param task_id string?
---@param method 'partial'|'branch'|'control'
---@param opts {session_tokens:number?, est_calls:integer?, est_tokens:number?, est_credits:number?}?
---@return integer? res_id, string? reason
function Scheduler:reserve(cfg, task_id, method, opts)
  opts = opts or {}
  local ok, reason = self:check_budget(cfg, task_id, method, opts.session_tokens, {
    add_calls = opts.est_calls or ((method == 'branch' or method == 'control') and 2 or 1),
    add_tokens = opts.est_tokens or 0,
    add_credits = opts.est_credits or 0,
  })
  if not ok then
    return nil, reason
  end
  self._res_seq = self._res_seq + 1
  local id = self._res_seq
  local est_calls = math.max(1, math.floor(tonumber(opts.est_calls) or ((method == 'branch' or method == 'control') and 2 or 1)))
  local est_tokens = math.max(0, tonumber(opts.est_tokens) or 0)
  local est_credits = math.max(0, tonumber(opts.est_credits) or 0)
  self.reservations[id] = {
    id = id,
    task_id = task_id,
    method = method,
    calls = est_calls,
    tokens = est_tokens,
    credits = est_credits,
    is_branch = method == 'branch',
    is_control = method == 'control',
  }
  self.reserved_calls = self.reserved_calls + est_calls
  self.reserved_tokens = self.reserved_tokens + est_tokens
  self.reserved_credits = self.reserved_credits + est_credits
  if method == 'branch' and task_id then
    self.reserved_branches_by_task[task_id] = (self.reserved_branches_by_task[task_id] or 0) + 1
  elseif method == 'control' and task_id then
    self.reserved_controls_by_task[task_id] = (self.reserved_controls_by_task[task_id] or 0) + 1
  end
  self.tasks_since_eval = 0
  return id
end

--- Release a reservation without recording realized spend (e.g. cancelled/failed before call).
---@param res_id integer?
function Scheduler:release(res_id)
  local r = res_id and self.reservations[res_id]
  if not r then
    return
  end
  self.reservations[res_id] = nil
  self.reserved_calls = math.max(0, self.reserved_calls - r.calls)
  self.reserved_tokens = math.max(0, self.reserved_tokens - r.tokens)
  self.reserved_credits = math.max(0, self.reserved_credits - r.credits)
  if r.is_branch and r.task_id then
    local cur = (self.reserved_branches_by_task[r.task_id] or 1) - 1
    self.reserved_branches_by_task[r.task_id] = cur > 0 and cur or nil
  elseif r.is_control and r.task_id then
    local cur = (self.reserved_controls_by_task[r.task_id] or 1) - 1
    self.reserved_controls_by_task[r.task_id] = cur > 0 and cur or nil
  end
end

--- Settle a reservation with actual observed cost (releases reservation + records realized spend).
---@param res_id integer?
---@param actual_cost table?
function Scheduler:settle(res_id, actual_cost)
  local r = res_id and self.reservations[res_id]
  if not r then
    return
  end
  self:release(res_id)
  if actual_cost then
    self:record_eval(r.task_id, r.method, actual_cost)
  end
end

--- Remaining session evaluation budget snapshot (includes in-flight reservations).
---@param cfg table routing config
---@param session_tokens number?
---@return table
function Scheduler:budget_status(cfg, session_tokens)
  local eb = (cfg and cfg.eval_budget) or {}
  local share = tonumber(eb.max_share)
  if share == nil then
    share = 0.15
  end
  local max_calls = tonumber(eb.max_calls_per_session) or 6
  local max_tokens = tonumber(eb.max_tokens_per_session)
  local max_credits = tonumber(eb.max_credits_per_session)
  local eff_calls = self.eval_calls + self.reserved_calls
  local eff_tokens = self.eval_tokens + self.reserved_tokens
  local eff_credits = self.eval_credits + self.reserved_credits
  local share_cap_tokens = nil
  if share <= 0 then
    share_cap_tokens = 0
  elseif tonumber(session_tokens) and session_tokens > 0 then
    share_cap_tokens = session_tokens * share
  end
  return {
    eval_calls = self.eval_calls,
    reserved_calls = self.reserved_calls,
    max_calls = max_calls,
    calls_left = math.max(0, max_calls - eff_calls),
    eval_tokens = self.eval_tokens,
    reserved_tokens = self.reserved_tokens,
    max_tokens = max_tokens,
    share = share,
    share_cap_tokens = share_cap_tokens,
    eval_credits = self.eval_credits,
    reserved_credits = self.reserved_credits,
    max_credits = max_credits,
    tasks_since_eval = self.tasks_since_eval,
    cooldown = tonumber(eb.cooldown_tasks) or 2,
  }
end

--- Check whether hard budget caps (realized + in-flight reserved) allow another evaluation.
---@param cfg table
---@param task_id string?
---@param method 'partial'|'branch'
---@param session_tokens number?
---@param pending {add_calls:integer?, add_tokens:number?, add_credits:number?}?
---@return boolean ok, string? reason
function Scheduler:check_budget(cfg, task_id, method, session_tokens, pending)
  local eb = (cfg and cfg.eval_budget) or {}
  pending = pending or {}
  local share = tonumber(eb.max_share)
  if share == nil then
    share = 0.15
  end
  if share <= 0 then
    return false, 'eval_budget_zero'
  end
  local eff_calls = self.eval_calls + self.reserved_calls
  local eff_tokens = self.eval_tokens + self.reserved_tokens
  local eff_credits = self.eval_credits + self.reserved_credits

  local max_calls = tonumber(eb.max_calls_per_session)
  if max_calls ~= nil and max_calls <= 0 then
    return false, 'eval_budget_zero'
  end
  if max_calls ~= nil and (eff_calls >= max_calls or (pending.add_calls and eff_calls + pending.add_calls > max_calls and eff_calls > 0)) then
    return false, 'eval_calls_limit'
  end
  local max_tokens = tonumber(eb.max_tokens_per_session)
  if max_tokens ~= nil and max_tokens <= 0 then
    return false, 'eval_budget_zero'
  end
  if max_tokens ~= nil and (eff_tokens >= max_tokens or (pending.add_tokens and eff_tokens + pending.add_tokens > max_tokens and eff_tokens > 0)) then
    return false, 'eval_tokens_limit'
  end
  local max_credits = tonumber(eb.max_credits_per_session)
  if max_credits ~= nil and max_credits <= 0 then
    return false, 'eval_budget_zero'
  end
  if max_credits ~= nil and (eff_credits >= max_credits or (pending.add_credits and eff_credits + pending.add_credits > max_credits and eff_credits > 0)) then
    return false, 'eval_credits_limit'
  end
  if tonumber(session_tokens) and session_tokens > 0 and eff_tokens > 0 then
    if eff_tokens / math.max(1, session_tokens + eff_tokens) >= share then
      return false, 'eval_share_limit'
    end
  end
  if method == 'branch' and task_id then
    local max_branches = tonumber(eb.max_branches_per_task)
    if max_branches == nil then
      max_branches = 1
    end
    local used_b = (self.branches_by_task[task_id] or 0) + (self.reserved_branches_by_task[task_id] or 0)
    if max_branches <= 0 or used_b >= max_branches then
      return false, 'max_branches_per_task'
    end
  elseif method == 'control' and task_id then
    -- Paired same-profile control run has its own 1-per-branch slot (still subject
    -- to all session call / token / credit / share caps above).
    local max_branches = tonumber(eb.max_branches_per_task)
    if max_branches == nil then
      max_branches = 1
    end
    local used_c = (self.controls_by_task[task_id] or 0) + (self.reserved_controls_by_task[task_id] or 0)
    if max_branches <= 0 or used_c >= max_branches then
      return false, 'max_controls_per_task'
    end
  end
  return true
end

--- Decide whether to run an automatic counterfactual evaluation for a task.
--- Verify that every model across all roles of an Execution Profile is in
--- the permitted / available candidate model set.
---@param profile table?
---@param permitted_set table<string, boolean>?
---@return boolean
local function profile_models_permitted(profile, permitted_set)
  if type(profile) ~= 'table' or type(profile.models) ~= 'table' then
    return false
  end
  if not permitted_set or next(permitted_set) == nil then
    return true
  end
  for _, role_key in ipairs({ 'primary', 'lead', 'worker', 'consultant' }) do
    local mid = profile.models[role_key]
    if type(mid) == 'string' and mid ~= '' and not permitted_set[mid] then
      return false
    end
  end
  return true
end

--- Decide whether to run an automatic counterfactual evaluation for a task.
--- Supports both model-level evaluation AND Execution Profile-level evaluation
--- (including same-primary-model different topologies such as `Sol single` vs
--- `Sol Lead + Luna Worker`, or `Luna single` vs `Luna + Sol Consult`).
---@param actual table realized 'actual' record
---@param estimate table Method A 'estimate' record
---@param ctx {config:table, ledger:Coagent.RoutingLedger?, session_tokens:number?, version_changed:boolean?, irreversible_side_effects:boolean?, allow_branch:boolean?, candidate_profiles:table[]?, primary_profile:table?, permitted_models:string[]?}?
---@return {action:'skip'|'partial'|'branch', reason:string, voi:number, alt_model:string?, alt_profile:table?, primary_profile:table?, boundary:string?, random_audit:boolean?, run_control:boolean?, roi_throttled:boolean?}
function Scheduler:decide(actual, estimate, ctx)
  ctx = ctx or {}
  local cfg = ctx.config or {}
  local mode = cfg.mode or 'disabled'
  if mode ~= 'evaluate' and mode ~= 'adaptive' then
    return { action = 'skip', reason = 'mode_not_evaluating:' .. tostring(mode), voi = 0 }
  end
  if not estimate or estimate.root_cause == 'non_model_issue' or actual.non_model_failure == true then
    return { action = 'skip', reason = 'non_model_issue', voi = 0 }
  end

  local ledger = ctx.ledger
  local permitted_set = nil
  local perm_list = ctx.permitted_models or actual.candidate_models
  if type(perm_list) == 'table' and #perm_list > 0 then
    permitted_set = {}
    for _, m in ipairs(perm_list) do
      permitted_set[m] = true
    end
  end

  -- 1. Execution Profile-level target resolution (allows same primary model with
  -- a different topology, e.g., Sol single vs Sol Lead + Luna Worker!)
  local cprofiles = type(ctx.candidate_profiles) == 'table' and ctx.candidate_profiles or nil
  local primary_pid = (ctx.primary_profile and ctx.primary_profile.id) or actual.initial_profile_id or actual.profile_id
  local alt_profile = nil
  local estats = (cprofiles and #cprofiles > 1 and ledger)
      and ledger:execution_stats({ task_class = actual.task_class, difficulty = actual.difficulty })
    or {}

  if cprofiles and #cprofiles > 1 then
    -- Prefer Method A's suggested alternative_profile if permitted and distinct from primary_pid
    if estimate.alternative_profile and estimate.alternative_profile ~= primary_pid then
      for _, p in ipairs(cprofiles) do
        if p.id == estimate.alternative_profile and profile_models_permitted(p, permitted_set) then
          alt_profile = p
          break
        end
      end
    end
    -- Fallback: pick least-observed permitted candidate profile distinct from primary_pid
    if not alt_profile then
      local best_p, best_n = nil, math.huge
      for _, p in ipairs(cprofiles) do
        if p.id ~= primary_pid and profile_models_permitted(p, permitted_set) then
          local n = (estats[p.id] and estats[p.id].n_empirical) or 0
          if n < best_n then
            best_p, best_n = p, n
          end
        end
      end
      alt_profile = best_p
    end
  end

  local alt = alt_profile and alt_profile.models and alt_profile.models.primary or estimate.alternative_model
  if not alt_profile then
    if not alt or alt == '' or alt == actual.model_id then
      local cands = actual.candidate_models or {}
      for _, c in ipairs(cands) do
        if c ~= actual.model_id then
          alt = c
          break
        end
      end
    end
  end
  if not alt_profile and (not alt or alt == '') then
    return { action = 'skip', reason = 'no_alternative_candidate', voi = 0 }
  end

  local eb = cfg.eval_budget or {}
  local roi = ledger and ledger:roi_summary() or nil
  local policy = ledger and ledger:load_policy() or nil
  if policy and policy.roi_paused then
    return { action = 'skip', reason = 'roi_brake_paused', voi = 0, roi_throttled = true }
  end

  -- Automatic ROI brake: uses ONLY empirical savings (realized + counterfactual),
  -- NEVER unverified Method A expected_savings_tokens.
  local roi_throttled = false
  local warmup = tonumber(eb.roi_warmup_evals) or 6
  local halt_at = tonumber(eb.roi_halt_evals) or 12
  if roi and roi.eval_count >= warmup and not roi.positive_roi then
    local emp_sav = tonumber(roi.combined_empirical_savings_tokens) or 0
    if roi.eval_count >= halt_at and roi.eval_tokens > 0 and emp_sav < roi.eval_tokens * 0.4 then
      if ledger then
        policy.roi_paused = true
        policy.roi_reason = string.format('Auto-paused after %d evals (eval_tokens=%d, empirical_savings=%d)', roi.eval_count, math.floor(roi.eval_tokens), math.floor(emp_sav))
        ledger:save_policy(policy, 'roi_brake')
      end
      return { action = 'skip', reason = 'roi_brake_halted', voi = 0, roi_throttled = true }
    end
    roi_throttled = true
  end

  local cooldown = tonumber(eb.cooldown_tasks)
  if cooldown == nil then
    cooldown = 2
  end
  if roi_throttled then
    cooldown = math.max(1, cooldown * 2)
  end
  if self.tasks_since_eval < cooldown then
    return { action = 'skip', reason = 'cooldown', voi = 0, roi_throttled = roi_throttled }
  end

  -- Lightweight Value-of-Information (VoI) heuristic:
  -- Uses Profile-level empirical stats when evaluating Execution Profiles,
  -- or model-level stats otherwise.
  local alt_n
  if alt_profile then
    alt_n = (estats[alt_profile.id] and estats[alt_profile.id].n_empirical) or 0
  else
    local stats = ledger and ledger:model_stats({ task_class = actual.task_class, difficulty = actual.difficulty, role = actual.role }) or {}
    alt_n = (stats[alt] and stats[alt].n_empirical) or 0
  end
  local uncertainty = tonumber(estimate.uncertainty) or 0.3
  if alt_profile and alt_n == 0 then
    -- Cold-start epistemic uncertainty for unobserved Execution Profiles
    uncertainty = math.max(uncertainty, 0.70)
  end
  local savings = math.max(0.1, tonumber(estimate.estimated_profile_savings_ratio) or tonumber(estimate.estimated_savings_ratio) or 0.1)
  local freq_w = 0.5 + (tonumber(estimate.likely_recurrence) or 0.25)
  local imp_w = actual.difficulty == 'high' and 1.3 or (actual.difficulty == 'medium' and 1.0 or 0.85)
  local gap_w = 1.0 + (alt_profile and 0.8 or 0.6) / (alt_n + 1)
  local drift_w = ctx.version_changed and 1.4 or 1.0
  local voi = uncertainty * savings * freq_w * imp_w * gap_w * drift_w
  voi = math.floor(voi * 1000 + 0.5) / 1000

  -- Cross-topology Execution Profile comparisons require full-task Method C branching
  local is_topology_diff = alt_profile ~= nil and (alt_profile.topology ~= actual.topology or alt_profile.id ~= primary_pid)
  local method = (is_topology_diff and 'branch') or (estimate.recommended_method == 'partial' and 'partial' or 'branch')
  if method == 'branch' and (ctx.allow_branch == false or ctx.irreversible_side_effects == true) then
    if ctx.irreversible_side_effects == true then
      return { action = 'skip', reason = 'irreversible_side_effects', voi = voi }
    end
    if is_topology_diff and alt_profile.models and alt_profile.models.primary == actual.model_id then
      -- Cannot test same-model different topology with single-turn Method B
      return { action = 'skip', reason = 'branch_disabled_for_topology_eval', voi = voi }
    end
    method = 'partial'
  end

  local min_voi = tonumber(eb.min_voi)
  if min_voi == nil then
    min_voi = 0.22
  end
  local random_audit = false
  if voi < min_voi then
    local sample_rate = tonumber(eb.random_sample_rate)
    if sample_rate == nil then
      sample_rate = 0.05
    end
    if sample_rate > 0 and self.rng() < sample_rate then
      random_audit = true
    else
      return { action = 'skip', reason = string.format('low_voi:%.3f<%.3f', voi, min_voi), voi = voi, roi_throttled = roi_throttled }
    end
  end

  local ok_b, b_reason = self:check_budget(cfg, actual.task_id, method, ctx.session_tokens)
  if not ok_b then
    if method == 'branch' and not is_topology_diff and b_reason == 'max_branches_per_task' and estimate.boundary ~= 'task_start' then
      local ok_p = self:check_budget(cfg, actual.task_id, 'partial', ctx.session_tokens)
      if ok_p then
        method = 'partial'
      else
        return { action = 'skip', reason = b_reason, voi = voi }
      end
    else
      return { action = 'skip', reason = b_reason, voi = voi }
    end
  end

  local control_rate = tonumber(eb.control_rate)
  if control_rate == nil then
    control_rate = 0.15
  end
  local run_control = method == 'branch' and control_rate > 0 and (self.rng() < control_rate)

  return {
    action = method,
    reason = random_audit and 'random_audit' or (alt_profile and ('voi_profile:' .. tostring(alt_profile.topology)) or ('voi:' .. tostring(estimate.root_cause))),
    voi = voi,
    alt_model = alt,
    alt_profile = alt_profile,
    primary_profile = ctx.primary_profile,
    boundary = estimate.boundary or (method == 'partial' and 'qa' or 'task_start'),
    random_audit = random_audit,
    run_control = run_control,
    roi_throttled = roi_throttled,
  }
end

return M
