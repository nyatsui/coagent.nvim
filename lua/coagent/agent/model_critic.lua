--- Method A: Low-cost, zero-LLM Post-hoc Model Selection Critic.
---
--- Analyzes realized task execution telemetry (outcome, tests/verification,
--- retries, Supervisor/Final Check verdicts, tool/permission errors, cost tier,
--- and historical frequency) to estimate whether:
---   - the model was likely overprovisioned (cheaper candidate may suffice),
---   - the model was likely underprovisioned (stronger candidate warranted),
---   - cross-family complementarity is untested/uncertain,
---   - failure was a non-model issue (prompt/tool/sandbox/permission/env),
---   - or the model was well-matched.
---
--- IMPORTANT: Outputs are explicitly tagged `kind = 'estimate'` and NEVER
--- treated as empirical ground truth for unexecuted models.
local RoutingLedger = require('coagent.agent.routing_ledger')
local Pricing = require('coagent.agent.pricing')

local M = {}

--- Name-only fallback cost tier when NEITHER monetary rates (user `usage.rates`
--- or built-in official Copilot pricing table) NOR backend multipliers exist.
--- Strictly for cost ordering; NEVER infers model capability.
local function heuristic_cost_rank(model_id)
  local low = tostring(model_id or ''):lower()
  if
    low:find('luna', 1, true)
    or low:find('mini', 1, true)
    or low:find('nano', 1, true)
    or low:find('haiku', 1, true)
    or low:find('flash', 1, true)
    or low:find('small', 1, true)
  then
    return 0.25
  end
  if
    low:find('astra', 1, true)
    or low:find('fable', 1, true)
    or low:find('opus', 1, true)
    or low:find('o1', 1, true)
    or low:find('o3', 1, true)
    or low:find('pro', 1, true)
    or low:find('max', 1, true)
  then
    return 3.0
  end
  return 1.0
end

--- Monetary price rank for a single candidate model.
--- Priority:
---   1. Unified `Pricing.unit_price_index()` (`usage.rates` > built-in official
---      Copilot pricing table) -> USD/1M blended price (`basis = 'monetary'`)
---   2. Backend `model_infos[id].multiplier` ONLY when monetary price is unknown
---      (`basis = 'multiplier'`)
---   3. Name heuristic fallback (`basis = 'heuristic'`)
--- NOTE: Price is strictly a cost measure and NEVER implies higher capability.
---@param model_id string
---@param opts {rates:table?, model_infos:table<string,table>?, use_catalog:boolean?}?
---@return number score (lower = cheaper), 'monetary'|'multiplier'|'heuristic' basis
function M.relative_cost_rank(model_id, opts)
  opts = opts or {}
  local idx = Pricing.unit_price_index(model_id, opts.rates, { use_catalog = opts.use_catalog ~= false })
  if idx ~= nil then
    return idx, 'monetary'
  end
  local infos = opts.model_infos
  if type(infos) == 'table' and infos[model_id] and tonumber(infos[model_id].multiplier) then
    return tonumber(infos[model_id].multiplier), 'multiplier'
  end
  return heuristic_cost_rank(model_id), 'heuristic'
end

--- Compute comparable cost ranks across a list of candidate models on ONE
--- uniform scale so monetary USD prices and legacy multipliers/heuristics are
--- NEVER mixed in the same comparison.
---@param candidates string[]
---@param opts {rates:table?, model_infos:table<string,table>?, use_catalog:boolean?}?
---@return table<string, number> ranks, 'monetary'|'multiplier'|'heuristic' basis
function M.compare_cost_ranks(candidates, opts)
  opts = opts or {}
  local ranks = {}
  if type(candidates) ~= 'table' or #candidates == 0 then
    return ranks, 'monetary'
  end

  local all_monetary, all_mult = true, true
  local mon_vals, mult_vals = {}, {}
  local infos = opts.model_infos
  for _, mid in ipairs(candidates) do
    local p = Pricing.unit_price_index(mid, opts.rates, { use_catalog = opts.use_catalog ~= false })
    if p ~= nil then
      mon_vals[mid] = p
    else
      all_monetary = false
    end
    if type(infos) == 'table' and infos[mid] and tonumber(infos[mid].multiplier) then
      mult_vals[mid] = tonumber(infos[mid].multiplier)
    else
      all_mult = false
    end
  end

  if all_monetary then
    return mon_vals, 'monetary'
  end
  if all_mult then
    return mult_vals, 'multiplier'
  end
  for _, mid in ipairs(candidates) do
    ranks[mid] = heuristic_cost_rank(mid)
  end
  return ranks, 'heuristic'
end

--- Pick the best candidate for downgrade (cheaper), upgrade (higher empirical
--- quality or untested alternative — NEVER assuming price == capability), or
--- cross-family comparison.
---@param chosen string
---@param candidates string[]
---@param direction 'cheaper'|'stronger'|'cross_family'
---@param opts {rates:table?, model_infos:table<string,table>?, stats:table<string,table>?}?
---@return string? alt, number? ratio
local function pick_alternative(chosen, candidates, direction, opts)
  opts = opts or {}
  if type(candidates) ~= 'table' or #candidates == 0 then
    return nil, nil
  end
  local all_ids = { chosen }
  for _, c in ipairs(candidates) do
    if c ~= chosen then
      table.insert(all_ids, c)
    end
  end
  local ranks = M.compare_cost_ranks(all_ids, opts)
  local chosen_rank = ranks[chosen] or 1.0
  local chosen_fam = RoutingLedger.model_family(chosen)
  local stats = opts.stats or {}
  local chosen_q = stats[chosen] and stats[chosen].avg_quality or nil

  local best, best_score = nil, nil
  for _, c in ipairs(candidates) do
    if c ~= chosen then
      local r = ranks[c] or 1.0
      local fam = RoutingLedger.model_family(c)
      local st = stats[c]
      local n_emp = (st and st.n_empirical) or 0
      local c_q = st and st.avg_quality or nil
      if direction == 'cheaper' and r < chosen_rank then
        -- Prefer cheaper candidates with least data first, then cheapest
        local sc = (chosen_rank - r) / math.max(0.01, chosen_rank) + 0.15 / (n_emp + 1)
        if not best_score or sc > best_score then
          best, best_score = c, sc
        end
      elseif direction == 'stronger' then
        -- Separate capability from price:
        --   1. If empirical quality exists and is higher than chosen's quality,
        --      prefer empirically stronger candidates regardless of price!
        --   2. If empirical quality is KNOWN to be worse, do NOT recommend it
        --      just because it is expensive.
        --   3. Only when empirical evidence is absent (n_emp == 0), allow
        --      higher-priced/other candidates as unverified hypotheses.
        local emp_better = (c_q ~= nil and chosen_q ~= nil and c_q > chosen_q + 0.02)
        local emp_worse = (n_emp >= 2 and c_q ~= nil and chosen_q ~= nil and c_q <= chosen_q)
        if not emp_worse and (emp_better or (n_emp == 0 and r > chosen_rank) or (c_q ~= nil and chosen_q == nil and c_q >= 0.80)) then
          local q_bonus = emp_better and ((c_q - chosen_q) * 2.0) or 0
          local explore_bonus = 0.20 / (n_emp + 1)
          local sc = q_bonus + explore_bonus + (r > chosen_rank and 0.05 or 0)
          if not best_score or sc > best_score then
            best, best_score = c, sc
          end
        end
      elseif direction == 'cross_family' and fam ~= chosen_fam then
        -- Prefer complementary family with fewest observations
        local sc = 1.0 / (n_emp + 1)
        if not best_score or sc > best_score then
          best, best_score = c, sc
        end
      end
    end
  end
  if not best then
    return nil, nil
  end
  local alt_rank = ranks[best] or 1.0
  local ratio = chosen_rank > 0 and math.max(0, (chosen_rank - alt_rank) / chosen_rank) or 0
  return best, ratio
end

--- Choose the lowest-cost valid evaluation boundary for a task.
---@param record table
---@param ctx table
---@return string boundary, 'partial'|'branch' recommended_method
local function pick_boundary(record, ctx)
  local tc = record.task_class or 'general'
  local tool_calls = tonumber(ctx.tool_calls) or 0
  if record.role == 'director' then
    return 'director', 'partial'
  end
  if record.role == 'supervisor' or record.role == 'critic' then
    return 'review', 'partial'
  end
  if (tc == 'qa' or tc == 'explain' or tc == 'review' or tc == 'plan' or tc == 'analysis') and tool_calls == 0 then
    return tc == 'explain' and 'qa' or tc, 'partial'
  end
  if record.role == 'worker' then
    return 'worker', 'branch'
  end
  return 'task_start', 'branch'
end

--- Perform deterministic post-hoc estimation on a completed/failed task.
--- Produces a `kind = 'estimate'` record (never empirical ground truth).
---@param actual table realized 'actual' record
---@param ctx {candidates:string[]?, rates:table?, model_infos:table<string,table>?, ledger:Coagent.RoutingLedger?, steps:integer?, tool_calls:integer?, permission_denials:integer?, sandbox_errors:integer?, network_errors:integer?, user_stopped:boolean?, clarify_pause:boolean?, escalated:boolean?, critic_revisions:integer?, supervisor_rounds:integer?, tests_passed:boolean?, tests_failed:boolean?}?
---@return table estimate_record
function M.evaluate(actual, ctx)
  ctx = ctx or {}
  local candidates = ctx.candidates or actual.candidate_models or {}
  local ledger = ctx.ledger
  local stats = ledger and ledger:model_stats({ task_class = actual.task_class, role = actual.role, current_rates = ctx.rates }) or {}
  local freq_n, freq_total = 1, 1
  if ledger then
    freq_n, freq_total = ledger:task_class_frequency(actual.task_class or 'general')
  end
  local recurrence = freq_total > 0 and math.min(1.0, (freq_n + 1) / (freq_total + 4)) or 0.25

  local cost = actual.cost or {}
  local retries = tonumber(cost.retries) or 0
  local steps = tonumber(ctx.steps) or tonumber(cost.requests) or 1
  local q = tonumber(actual.quality) or 0.5
  local chosen = actual.model_id or ''
  local chosen_stats = stats[chosen] or { n_empirical = 0 }

  local root_cause = 'well_matched'
  local uncertainty = 0.25
  local alt, savings_ratio = nil, 0
  local reasons = {}

  -- 1. Check non-model issues FIRST so we do not waste evals on env/prompt/permission problems
  local non_model = (ctx.permission_denials or 0) > 0
    or (ctx.sandbox_errors or 0) > 0
    or (ctx.network_errors or 0) > 0
    or ctx.user_stopped == true
    or ctx.clarify_pause == true
  if non_model and actual.outcome ~= 'completed' then
    root_cause = 'non_model_issue'
    uncertainty = 0.15
    table.insert(reasons, 'Outcome driven by non-model factor (permission/sandbox/network/user-stop/clarify); avoid model-swap evaluation.')
  else
    -- 2. Underprovisioned suspect: failure, test failure, escalation, or heavy retry thrashing
    local struggled = actual.outcome == 'failed'
      or ctx.tests_failed == true
      or ctx.escalated == true
      or retries >= 2
      or (ctx.critic_revisions or 0) >= 1
      or (ctx.supervisor_rounds or 0) >= 2
      or q < 0.65

    if struggled then
      local up_alt = pick_alternative(chosen, candidates, 'stronger', {
        rates = ctx.rates,
        model_infos = ctx.model_infos,
        stats = stats,
      })
      if up_alt then
        root_cause = 'underprovisioned_suspect'
        alt = up_alt
        -- Higher retries imply stronger chance that an upfront stronger model avoids wasted retry cost
        savings_ratio = math.min(0.6, 0.15 + retries * 0.12)
        uncertainty = math.min(0.95, 0.55 + (retries >= 2 and 0.2 or 0) + (actual.outcome == 'failed' and 0.15 or 0))
        table.insert(reasons, string.format('Model %s struggled (outcome=%s, retries=%d, Q=%.2f); stronger candidate %s may reduce retries and raise completion.', chosen, tostring(actual.outcome), retries, q, up_alt))
      else
        local cf_alt = pick_alternative(chosen, candidates, 'cross_family', {
          rates = ctx.rates,
          model_infos = ctx.model_infos,
          stats = stats,
        })
        if cf_alt then
          root_cause = 'cross_family_uncertain'
          alt = cf_alt
          savings_ratio = 0.25
          uncertainty = 0.75
          table.insert(reasons, string.format('Top-tier model %s struggled (outcome=%s, retries=%d); cross-family candidate %s may complement it.', chosen, tostring(actual.outcome), retries, cf_alt))
        else
          root_cause = 'underprovisioned_suspect'
          uncertainty = 0.45
          table.insert(reasons, string.format('Model %s struggled (outcome=%s, retries=%d) with no higher/alternative candidate configured.', chosen, tostring(actual.outcome), retries))
        end
      end
    else
      -- 3. Overprovisioned suspect: expensive model solved an easy/short task effortlessly
      local easy_clean = actual.outcome == 'completed'
        and q >= 0.85
        and retries == 0
        and steps <= 3
        and (actual.difficulty == 'low' or (actual.difficulty == 'medium' and steps <= 2))
      local down_alt, down_ratio = pick_alternative(chosen, candidates, 'cheaper', {
        rates = ctx.rates,
        model_infos = ctx.model_infos,
        stats = stats,
      })
      if easy_clean and down_alt and (down_ratio or 0) > 0.10 then
        root_cause = 'overprovisioned_suspect'
        alt = down_alt
        savings_ratio = down_ratio or 0.5
        local alt_n = (stats[down_alt] and stats[down_alt].n_empirical) or 0
        uncertainty = math.min(0.9, 0.45 + 0.35 / (alt_n + 1))
        table.insert(reasons, string.format('Clean %d-step completion on %s (difficulty=%s); cheaper candidate %s may achieve comparable quality (~%d%% est. cost reduction).', steps, chosen, tostring(actual.difficulty), down_alt, math.floor(savings_ratio * 100 + 0.5)))
      else
        -- 4. Cross-family uncertainty on moderate/high tasks when another family has scarce data
        local cf_alt = pick_alternative(chosen, candidates, 'cross_family', {
          rates = ctx.rates,
          model_infos = ctx.model_infos,
          stats = stats,
        })
        local cf_n = cf_alt and ((stats[cf_alt] and stats[cf_alt].n_empirical) or 0) or 99
        if cf_alt and cf_n < 2 and actual.difficulty ~= 'low' then
          root_cause = 'cross_family_uncertain'
          alt = cf_alt
          savings_ratio = 0.2
          uncertainty = 0.6 / (cf_n + 1)
          table.insert(reasons, string.format('Limited empirical comparison between %s and cross-family candidate %s on %s tasks (n=%d).', chosen, cf_alt, tostring(actual.task_class), cf_n))
        else
          root_cause = 'well_matched'
          uncertainty = math.max(0.1, 0.35 / ((chosen_stats.n_empirical or 0) + 1))
          table.insert(reasons, string.format('Model %s appears well-matched for %s (%s difficulty).', chosen, tostring(actual.task_class), tostring(actual.difficulty)))
        end
      end
    end
  end

  local boundary, rec_method = pick_boundary(actual, ctx)

  -- Zero-LLM Execution Topology diagnostics (Method A estimates ONLY; never empirical ground truth)
  local topo = (ctx.execution_profile and ctx.execution_profile.topology) or actual.topology
  local alt_profile = nil
  local alt_profile_savings = nil
  local topology_hints = {}
  local cprofiles = type(ctx.candidate_profiles) == 'table' and ctx.candidate_profiles or {}
  local estats = ledger and ledger:execution_stats({ task_class = actual.task_class, difficulty = actual.difficulty, current_rates = ctx.rates }) or {}
  local Pricing = require('coagent.agent.pricing')
  local cur_pid = actual.initial_profile_id or actual.profile_id
  local function profile_obs(p)
    return (p and estats[p.id] and estats[p.id].n_empirical) or 0
  end
  local function find_profile(want_topo, prefer_unobserved)
    local best = nil
    for _, p in ipairs(cprofiles) do
      if (not want_topo or p.topology == want_topo) and (not cur_pid or p.id ~= cur_pid) then
        if not best then
          best = p
        elseif prefer_unobserved and profile_obs(p) < profile_obs(best) then
          best = p
        end
      end
    end
    return best
  end
  if topo and root_cause ~= 'non_model_issue' and #cprofiles > 1 then
    local w_reqs = tonumber(ctx.worker_requests) or 0
    local lead_reads = tonumber(ctx.lead_read_bytes) or 0
    local consults = type(ctx.consultations) == 'table' and #ctx.consultations or (tonumber(actual.consultations_count) or 0)
    local chosen_alt_p = nil
    if topo == 'lead_worker' then
      if actual.outcome == 'completed' and q >= 0.85 and steps <= 2 and w_reqs <= 2 and (tonumber(ctx.tool_calls) or 0) <= 3 then
        chosen_alt_p = find_profile('single_cheap', true) or find_profile('consultative', true) or find_profile('single_strong', true)
        table.insert(topology_hints, 'lead_overhead_suspect')
        table.insert(reasons, 'Small/short task on lead_worker may be cheaper directly in single execution.')
      end
      if lead_reads >= 16000 and w_reqs > 0 then
        table.insert(topology_hints, 'duplicate_investigation_suspect')
        table.insert(reasons, string.format('Lead read %dKB while also delegating to worker; possible duplicate codebase investigation.', math.floor(lead_reads / 1024)))
      end
      if steps >= 5 and w_reqs > 0 and w_reqs <= steps then
        table.insert(topology_hints, 'over_fragmented_delegation_suspect')
        table.insert(reasons, 'High lead step count relative to worker steps suggests overly fine-grained delegation.')
      end
      if not chosen_alt_p then
        chosen_alt_p = find_profile('consultative', true) or find_profile('single_strong', true)
      end
    elseif topo == 'single_strong' then
      if root_cause == 'overprovisioned_suspect' then
        chosen_alt_p = find_profile('single_cheap', true) or find_profile('consultative', true) or find_profile('lead_worker', true)
        table.insert(topology_hints, 'strong_single_overprovisioned')
      else
        -- Even on medium/high tasks where Sol single succeeded, check unobserved
        -- lower-cost topologies (lead_worker = Sol Lead + Luna Worker, or consultative = Luna + Sol)
        -- so cold-start profiles get counterfactually verified!
        local lw = find_profile('lead_worker', true)
        local cs = find_profile('consultative', true)
        local sc = find_profile('single_cheap', true)
        if lw and profile_obs(lw) == 0 then
          chosen_alt_p = lw
          table.insert(topology_hints, 'unverified_lead_worker_candidate')
          table.insert(reasons, 'Alternative topology lead_worker has 0 empirical observations for this task class/difficulty; counterfactual branch can verify cost savings vs single_strong.')
        elseif cs and profile_obs(cs) == 0 then
          chosen_alt_p = cs
          table.insert(topology_hints, 'unverified_consultative_candidate')
          table.insert(reasons, 'Alternative topology consultative has 0 empirical observations for this task class/difficulty; counterfactual branch can verify cost savings vs single_strong.')
        elseif sc and actual.difficulty == 'low' and profile_obs(sc) == 0 then
          chosen_alt_p = sc
          table.insert(topology_hints, 'unverified_single_cheap_candidate')
        else
          chosen_alt_p = lw or cs or sc
        end
      end
    elseif topo == 'single_cheap' then
      if root_cause == 'underprovisioned_suspect' then
        chosen_alt_p = find_profile('consultative', true) or find_profile('lead_worker', true) or find_profile('single_strong', true)
        table.insert(topology_hints, 'consultation_could_reduce_rework')
        table.insert(reasons, 'Struggled on single_cheap; consultative execution (on-demand strong consultation) may avoid rework at lower cost than full strong single.')
      else
        local cs = find_profile('consultative', true)
        if cs and profile_obs(cs) == 0 then
          chosen_alt_p = cs
          table.insert(topology_hints, 'unverified_consultative_candidate')
        end
      end
    elseif topo == 'consultative' then
      if consults == 0 and actual.outcome == 'completed' and q >= 0.85 then
        chosen_alt_p = find_profile('single_cheap', true)
        table.insert(topology_hints, 'zero_consultation_completed')
      elseif actual.outcome ~= 'completed' or q < 0.70 then
        chosen_alt_p = find_profile('lead_worker', true) or find_profile('single_strong', true)
      else
        local lw = find_profile('lead_worker', true)
        if lw and profile_obs(lw) == 0 then
          chosen_alt_p = lw
        end
      end
    end

    if chosen_alt_p then
      alt_profile = chosen_alt_p.id
      local cur_cr = (actual.cost and tonumber(actual.cost.credits))
        or (ctx.execution_profile and Pricing.estimate_profile_prior_cost(ctx.execution_profile, { difficulty = actual.difficulty, user_rates = ctx.rates }).credits)
      local alt_s = estats[chosen_alt_p.id]
      local alt_cr = (alt_s and alt_s.avg_credits)
        or Pricing.estimate_profile_prior_cost(chosen_alt_p, { difficulty = actual.difficulty, user_rates = ctx.rates }).credits
      if cur_cr and cur_cr > 0 and alt_cr then
        alt_profile_savings = math.max(0.15, math.min(0.95, math.abs(cur_cr - alt_cr) / cur_cr))
      else
        alt_profile_savings = 0.35
      end
      -- Cold-start profile exploration: ensure unobserved candidate profiles carry
      -- genuine epistemic uncertainty so EvalScheduler can evaluate them!
      if profile_obs(chosen_alt_p) == 0 then
        uncertainty = math.max(uncertainty, 0.70)
        savings_ratio = math.max(savings_ratio or 0, alt_profile_savings)
      end
    end
  end

  return {
    kind = 'estimate',
    empirical = false,
    purpose = 'eval_only',
    parent_record_id = actual.id,
    task_id = actual.task_id,
    task_class = actual.task_class,
    difficulty = actual.difficulty,
    role = actual.role,
    model_id = chosen,
    resolved_model = actual.resolved_model,
    model_family = actual.model_family or RoutingLedger.model_family(chosen),
    profile_id = actual.profile_id,
    initial_profile_id = actual.initial_profile_id,
    topology = topo,
    alternative_profile = alt_profile,
    estimated_profile_savings_ratio = alt_profile_savings and (math.floor(alt_profile_savings * 1000 + 0.5) / 1000) or nil,
    topology_hints = #topology_hints > 0 and topology_hints or nil,
    candidate_models = candidates,
    policy_version = actual.policy_version,
    routing_mode = actual.routing_mode,
    root_cause = root_cause,
    uncertainty = math.floor(uncertainty * 1000 + 0.5) / 1000,
    likely_recurrence = math.floor(recurrence * 1000 + 0.5) / 1000,
    estimated_savings_ratio = math.floor((savings_ratio or 0) * 1000 + 0.5) / 1000,
    alternative_model = alt,
    boundary = boundary,
    recommended_method = rec_method,
    confidence = math.floor((1 - uncertainty) * 1000 + 0.5) / 1000,
    reason = table.concat(reasons, ' '),
  }
end

--- Summarize actionable recommendations from post-hoc estimates AND empirical
--- counterfactual results, clearly separating unverified estimates from measured runs.
---@param ledger Coagent.RoutingLedger
---@param opts {limit:integer?}?
---@return string
function M.summarize_recommendations(ledger, opts)
  opts = opts or {}
  local estimates = ledger:list({ kind = 'estimate', limit = opts.limit or 30 })
  local branches = ledger:list({ kind = 'branch', limit = opts.limit or 30 })
  if #estimates == 0 and #branches == 0 then
    return 'No model selection recommendations yet. Run tasks with `/route mode recommend` (or higher).'
  end

  -- Group post-hoc estimates by (task_class, model_id, alternative_model, root_cause)
  local grouped = {}
  for _, e in ipairs(estimates) do
    if e.root_cause and e.root_cause ~= 'well_matched' and e.root_cause ~= 'non_model_issue' then
      local key = table.concat({ tostring(e.task_class), tostring(e.model_id), tostring(e.alternative_model or '-'), tostring(e.root_cause) }, '|')
      local g = grouped[key] or { count = 0, unc_sum = 0, sav_sum = 0, sample = e }
      g.count = g.count + 1
      g.unc_sum = g.unc_sum + (tonumber(e.uncertainty) or 0.5)
      g.sav_sum = g.sav_sum + (tonumber(e.estimated_savings_ratio) or 0)
      grouped[key] = g
    end
  end

  local lines = { '### Model Routing Recommendations', '' }
  if #branches > 0 then
    table.insert(lines, '#### Verified Counterfactual Comparisons (Empirical Branch Rollouts)')
    for i = math.max(1, #branches - 4), #branches do
      local b = branches[i]
      table.insert(
        lines,
        string.format(
          '- [%s] `%s` (%s): alt `%s` → outcome=%s, Q=%.2f, comparability=%s%s',
          tostring(b.task_id or b.id),
          tostring(b.task_class),
          tostring(b.boundary or 'task_start'),
          tostring(b.model_id),
          tostring(b.outcome),
          tonumber(b.quality) or 0,
          tostring(b.comparability or 'approximate'),
          b.reason and (' — ' .. b.reason) or ''
        )
      )
    end
    table.insert(lines, '')
  end

  local gkeys = vim.tbl_keys(grouped)
  table.sort(gkeys, function(a, b)
    return grouped[a].count > grouped[b].count
  end)
  table.insert(lines, '#### Post-hoc Estimates (Method A — Unverified Hypotheses, Not Ground Truth)')
  if #gkeys == 0 then
    table.insert(lines, '- Current model choices appear well-matched (or recent failures were non-model issues).')
  else
    for i = 1, math.min(8, #gkeys) do
      local g = grouped[gkeys[i]]
      local e = g.sample
      table.insert(
        lines,
        string.format(
          '- **%s** (%dx): `%s` → consider `%s` [%s] (avg uncertainty=%.2f, est. savings=%d%%, suggested eval: `%s` / `%s`)',
          tostring(e.task_class),
          g.count,
          tostring(e.model_id),
          tostring(e.alternative_model or 'alternative'),
          tostring(e.root_cause),
          g.unc_sum / g.count,
          math.floor((g.sav_sum / g.count) * 100 + 0.5),
          tostring(e.recommended_method or 'partial'),
          tostring(e.boundary or 'task_start')
        )
      )
    end
  end
  return table.concat(lines, '\n')
end

return M
