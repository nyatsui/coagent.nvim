--- Execution Profile representation for Counterfactual Execution Routing.
---
--- Models an initial or active multi-model execution topology cleanly:
---   - `single_cheap`:  cheaper model runs standalone
---   - `single_strong`: stronger model runs standalone
---   - `lead_worker`:   stronger Lead + cheaper Worker (with optional consultation)
---   - `consultative`:  cheaper primary model + on-demand stronger Consultant
---
--- Profiles are strictly task-scoped: applying a profile overlays role
--- resolution for the active task ONLY without mutating `session.roles` or
--- `session.model`.
local ModelCritic = require('coagent.agent.model_critic')
local Pricing = require('coagent.agent.pricing')

local M = {}

M.TOPOLOGIES = { 'single_cheap', 'single_strong', 'lead_worker', 'consultative' }

---@param v any
---@return boolean
function M.valid_topology(v)
  return vim.tbl_contains(M.TOPOLOGIES, v)
end

--- Compute a canonical, deterministic profile ID from models, topology,
--- efforts, consultation flag, and review policy.
---@param p table
---@return string
function M.make_id(p)
  local topo = tostring(p.topology or 'single_strong')
  local m = p.models or {}
  local e = p.efforts or {}
  local parts = { topo }
  if topo == 'lead_worker' then
    table.insert(parts, 'lead=' .. tostring(m.lead or m.primary or '?') .. (e.lead and (':' .. e.lead) or ''))
    table.insert(parts, 'worker=' .. tostring(m.worker or '?') .. (e.worker and (':' .. e.worker) or ''))
    if m.consultant and m.consultant ~= (m.lead or m.primary) then
      table.insert(parts, 'consult=' .. tostring(m.consultant) .. (e.consultant and (':' .. e.consultant) or ''))
    end
  elseif topo == 'consultative' then
    table.insert(parts, 'primary=' .. tostring(m.primary or '?') .. (e.primary and (':' .. e.primary) or ''))
    table.insert(parts, 'consult=' .. tostring(m.consultant or '?') .. (e.consultant and (':' .. e.consultant) or ''))
  else
    table.insert(parts, 'primary=' .. tostring(m.primary or '?') .. (e.primary and (':' .. e.primary) or ''))
  end
  table.insert(parts, 'c=' .. (p.consultation_enabled and '1' or '0'))
  table.insert(parts, 'rev=' .. tostring(p.review_policy or 'off'))
  return table.concat(parts, '|')
end

--- Short human-readable label for timeline / status reports.
---@param p table
---@return string
function M.make_label(p)
  local topo = p.topology or 'single_strong'
  local m = p.models or {}
  if topo == 'lead_worker' then
    return string.format('%s Lead + %s Worker%s', tostring(m.lead or m.primary or '?'), tostring(m.worker or '?'), p.consultation_enabled and ' (consult)' or '')
  elseif topo == 'consultative' then
    return string.format('%s + %s Consult', tostring(m.primary or '?'), tostring(m.consultant or '?'))
  end
  return string.format('%s single', tostring(m.primary or '?'))
end

--- Construct a normalized Execution Profile.
---@param spec table
---@return table profile
function M.new(spec)
  spec = spec or {}
  local topo = M.valid_topology(spec.topology) and spec.topology or 'single_strong'
  local models = vim.deepcopy(spec.models or {})
  local efforts = vim.deepcopy(spec.efforts or {})
  if topo == 'lead_worker' then
    models.lead = models.lead or models.primary
    models.primary = models.primary or models.lead
    models.consultant = models.consultant or models.lead
  elseif topo == 'consultative' then
    models.consultant = models.consultant or models.lead
  end
  local consult = spec.consultation_enabled
  if consult == nil then
    consult = (topo == 'consultative' or topo == 'lead_worker')
  end
  local p = {
    topology = topo,
    models = models,
    efforts = efforts,
    consultation_enabled = consult == true,
    review_policy = tostring(spec.review_policy or 'off'),
    dynamic_transition = spec.dynamic_transition == true,
  }
  p.id = spec.id or M.make_id(p)
  p.label = spec.label or M.make_label(p)
  return p
end

--- Derive the baseline Execution Profile representing the user's current
--- resolved roles & default model (zero behavior change when routing is off).
---@param roles table
---@param default_model string
---@param opts {rates:table?, model_infos:table?, candidates:string[]?, consultation_enabled:boolean?}?
---@return table profile
function M.from_roles(roles, default_model, opts)
  opts = opts or {}
  local rev = roles.final_check or 'off'
  if roles.advisor then
    rev = 'advisor:' .. tostring(roles.supervision or 'standard')
  end
  if roles.lead and roles.lead_model and roles.worker_model then
    local wconsult = not (roles.worker_opts and roles.worker_opts.consultation == false)
    if opts.consultation_enabled ~= nil then
      wconsult = opts.consultation_enabled == true
    end
    return M.new({
      topology = 'lead_worker',
      models = {
        primary = roles.lead_model,
        lead = roles.lead_model,
        worker = roles.worker_model,
        consultant = roles.lead_model,
      },
      efforts = {
        primary = roles.advisor_effort,
        lead = roles.advisor_effort,
        worker = roles.builder_effort,
        consultant = roles.advisor_effort,
      },
      consultation_enabled = wconsult,
      review_policy = rev,
    })
  end

  local all_cands = type(opts.candidates) == 'table' and #opts.candidates > 1 and opts.candidates or nil
  local topo = 'single_strong'
  if all_cands then
    local ranks = ModelCritic.compare_cost_ranks(all_cands, { rates = opts.rates, model_infos = opts.model_infos })
    local my_r = ranks[default_model]
    local max_r = my_r or 0
    for _, r in pairs(ranks) do
      if r > max_r then
        max_r = r
      end
    end
    if my_r and max_r > 0 and my_r < max_r * 0.5 then
      topo = 'single_cheap'
    end
  else
    local rank, basis = ModelCritic.relative_cost_rank(default_model, { rates = opts.rates, model_infos = opts.model_infos })
    local cheap_cut = basis == 'monetary' and 1.0 or 0.8
    topo = rank < cheap_cut and 'single_cheap' or 'single_strong'
  end
  return M.new({
    topology = topo,
    models = { primary = default_model },
    efforts = { primary = roles.builder_effort },
    consultation_enabled = false,
    review_policy = rev,
  })
end

--- Build the candidate Execution Profiles from permitted models without
--- hardcoding any model names or price ratios (uses configured rates >
--- backend multiplier > cost rank heuristic).
---@param rt_cfg table resolved routing config
---@param config table full coagent config
---@param roles table resolved base roles
---@param default_model string
---@param candidates string[] permitted candidate model ids
---@param model_infos table<string,table>?
---@return table[] profiles, table baseline_profile
function M.build_candidates(rt_cfg, config, roles, default_model, candidates, model_infos)
  local rates = config and config.usage and config.usage.rates or nil
  local exec_cfg = type(rt_cfg.execution) == 'table' and rt_cfg.execution or {}
  local enabled_types = type(exec_cfg.profiles) == 'table' and exec_cfg.profiles or {}
  local allow_single = enabled_types.single ~= false
  local allow_lead = enabled_types.lead_worker ~= false
  local allow_consult = enabled_types.consultative ~= false
  local consult_allowed = exec_cfg.model_initiated_consultation ~= false
  -- Dynamic mid-task transitions are ONLY active in `adaptive` mode (never in observe/recommend/evaluate)
  local dyn = (rt_cfg.mode == 'adaptive') and (exec_cfg.dynamic_transition == true)

  local baseline = M.from_roles(roles, default_model, {
    rates = rates,
    model_infos = model_infos,
    candidates = candidates,
    consultation_enabled = consult_allowed,
  })
  baseline.dynamic_transition = dyn

  -- Order permitted candidates on ONE uniform cost scale (`monetary` via
  -- `Pricing.unit_price_index` > `multiplier` > `heuristic`, never mixed).
  -- NOTE: Cost ordering is strictly for cold-start cost separation; if explicit
  -- role models (`roles.lead_model`/`roles.strong_model`, `roles.worker_model`)
  -- or empirical quality stats are supplied, those define lead/consultant vs
  -- worker roles rather than assuming highest price == highest capability.
  local cost_ranks, cost_basis = ModelCritic.compare_cost_ranks(candidates or {}, { rates = rates, model_infos = model_infos })
  local ranked = {}
  for _, mid in ipairs(candidates or {}) do
    table.insert(ranked, { id = mid, rank = cost_ranks[mid] or 1.0 })
  end
  table.sort(ranked, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.id < b.id
  end)

  local cand_set = {}
  for _, r in ipairs(ranked) do
    cand_set[r.id] = true
  end

  local cheapest = ranked[1] and ranked[1].id or default_model
  local strongest = ranked[#ranked] and ranked[#ranked].id or default_model
  -- Respect explicit user Lead/Worker role designations when lead preset is active
  if roles.lead and roles.lead_model and roles.worker_model and roles.lead_model ~= roles.worker_model then
    if cand_set[roles.lead_model] and cand_set[roles.worker_model] then
      strongest = roles.lead_model
      cheapest = roles.worker_model
    end
  end
  local rev = baseline.review_policy

  local out = {}
  local seen = {}
  local function add(p)
    if p and not seen[p.id] then
      seen[p.id] = true
      table.insert(out, p)
    end
  end

  add(baseline)

  if allow_single then
    if cheapest then
      add(M.new({
        topology = (cheapest == strongest) and 'single_strong' or 'single_cheap',
        models = { primary = cheapest },
        efforts = { primary = roles.builder_effort },
        consultation_enabled = false,
        review_policy = rev,
        dynamic_transition = dyn,
      }))
    end
    if strongest and strongest ~= cheapest then
      add(M.new({
        topology = 'single_strong',
        models = { primary = strongest },
        efforts = { primary = roles.advisor_effort or roles.builder_effort },
        consultation_enabled = false,
        review_policy = rev,
        dynamic_transition = dyn,
      }))
    end
    -- Include any middle-tier single candidates explicitly listed by the user
    local cheap_cut = cost_basis == 'monetary' and 1.0 or 0.8
    for i = 2, #ranked - 1 do
      local mid = ranked[i].id
      add(M.new({
        topology = ranked[i].rank < cheap_cut and 'single_cheap' or 'single_strong',
        models = { primary = mid },
        efforts = { primary = roles.builder_effort },
        consultation_enabled = false,
        review_policy = rev,
        dynamic_transition = dyn,
      }))
    end
  end

  if cheapest and strongest and cheapest ~= strongest then
    if allow_lead then
      add(M.new({
        topology = 'lead_worker',
        models = {
          primary = strongest,
          lead = strongest,
          worker = cheapest,
          consultant = strongest,
        },
        efforts = {
          primary = roles.advisor_effort,
          lead = roles.advisor_effort,
          worker = roles.builder_effort,
          consultant = roles.advisor_effort,
        },
        consultation_enabled = consult_allowed,
        review_policy = rev,
        dynamic_transition = dyn,
      }))
    end
    if allow_consult and consult_allowed then
      add(M.new({
        topology = 'consultative',
        models = {
          primary = cheapest,
          consultant = strongest,
        },
        efforts = {
          primary = roles.builder_effort,
          consultant = roles.advisor_effort,
        },
        consultation_enabled = true,
        review_policy = rev,
        dynamic_transition = dyn,
      }))
    end
  end

  return out, baseline
end

--- Produce a task-scoped Roles overlay from `base_roles` and an active
--- Execution Profile without mutating `base_roles`, `session.roles`, or
--- `session.model`.
---@param base_roles table
---@param profile table?
---@return table
function M.apply_to_roles(base_roles, profile)
  if not profile then
    return base_roles
  end
  local r = vim.deepcopy(base_roles)
  local topo = profile.topology
  local m = profile.models or {}
  local e = profile.efforts or {}

  r.execution_profile_id = profile.id
  r.execution_topology = topo
  r.consultation_enabled = profile.consultation_enabled == true
  r.dynamic_transition = profile.dynamic_transition == true

  if topo == 'lead_worker' and m.lead and m.worker and m.lead ~= m.worker then
    r.preset = 'lead'
    r.lead = true
    r.lead_wanted = true
    r.lead_model = m.lead
    r.worker_model = m.worker
    r.builder_model = m.worker
    r.advisor = false
    r.explorer = true
    r.advisor_effort = e.lead or r.advisor_effort
    r.builder_effort = e.worker or r.builder_effort
    r.consultant_model = m.consultant or m.lead
    r.consultant_effort = e.consultant or e.lead or r.advisor_effort
  elseif topo == 'consultative' then
    r.preset = 'single'
    r.lead = false
    r.lead_wanted = false
    r.lead_model = nil
    r.advisor = false
    r.builder_model = m.primary or r.builder_model
    r.builder_effort = e.primary or r.builder_effort
    r.consultant_model = m.consultant or r.strong_model or r.advisor_model
    r.consultant_effort = e.consultant or r.advisor_effort
  else
    -- single_cheap / single_strong
    r.preset = 'single'
    r.lead = false
    r.lead_wanted = false
    r.lead_model = nil
    r.advisor = false
    r.builder_model = m.primary or r.builder_model
    r.builder_effort = e.primary or r.builder_effort
    r.consultant_model = m.consultant
    r.consultant_effort = e.consultant
  end

  if r.worker_opts then
    r.worker_opts.consultation = profile.consultation_enabled == true
  end
  return r
end

--- Deterministic signature for system prompt cache keys so mid-task topology
--- switches ALWAYS rebuild prompts and tool schemas cleanly.
---@param profile table?
---@return string
function M.signature(profile)
  if not profile then
    return 'base'
  end
  return table.concat({
    tostring(profile.topology or ''),
    tostring(profile.models and profile.models.primary or ''),
    tostring(profile.models and profile.models.lead or ''),
    tostring(profile.models and profile.models.worker or ''),
    tostring(profile.models and profile.models.consultant or ''),
    profile.consultation_enabled and 'c1' or 'c0',
    profile.dynamic_transition and 'd1' or 'd0',
  }, ':')
end

--- Optional prompt section injected when `consultative` or `dynamic_transition`
--- is active on the current task (zero overhead otherwise).
---@param profile table?
---@return string?
function M.prompt_section(profile)
  if not profile then
    return nil
  end
  local lines = {}
  if profile.topology == 'consultative' and profile.consultation_enabled then
    table.insert(lines, '<consultative_role>')
    table.insert(lines, 'You are the primary executing model with on-demand access to a stronger consultant via the `consult` tool.')
    table.insert(lines, '- Investigate, implement, and verify end-to-end autonomously; handle routine edits and easily reversible choices yourself.')
    table.insert(lines, '- When facing a high-impact design decision, subtle bug hypothesis, specification ambiguity, or contradiction, call `consult` with concise observed evidence (`path:line`, what you tried, and `impact_if_wrong`).')
    table.insert(lines, '- Shared Task Context (`CTX-REQUEST`, `CTX-SPEC`, `CTX-PLAN`) and decisions are available via `task_board`.')
    table.insert(lines, '</consultative_role>')
  end
  if profile.dynamic_transition then
    table.insert(lines, '<execution_control>')
    table.insert(lines, 'You may propose a mid-task execution transition via `execution_control` ONLY at a meaningful decision boundary (e.g., switching to a stronger model after deep complexity emerges, switching from single_strong to lead_worker once implementation direction is clear for multi-file execution, or collapsing lead_worker to direct execution when delegation overhead outweighs value).')
    table.insert(lines, 'Do not switch trivially; transitions take effect cleanly after the current turn\'s tool calls complete and preserve already-applied edits.')
    table.insert(lines, '</execution_control>')
  end
  if #lines == 0 then
    return nil
  end
  return table.concat(lines, '\n')
end

--- Estimate cold-start expected cost for a profile prior to empirical
--- observation (delegates to unified `Pricing.estimate_profile_prior_cost`
--- when monetary rates exist, falling back to uniform cost ranks otherwise).
---@param profile table
---@param opts {rates:table?, model_infos:table?, difficulty:string?}?
---@return number, string basis
function M.prior_cost_rank(profile, opts)
  opts = opts or {}
  local pe = Pricing.estimate_profile_prior_cost(profile, {
    difficulty = opts.difficulty or 'medium',
    user_rates = opts.rates,
    use_catalog = true,
  })
  if pe and pe.priced and pe.credits ~= nil then
    return pe.credits, 'monetary_credits'
  end
  local m = profile.models or {}
  local topo = profile.topology or 'single_strong'
  local ids = {}
  for _, k in ipairs({ 'primary', 'lead', 'worker', 'consultant' }) do
    if m[k] and m[k] ~= '' then
      table.insert(ids, m[k])
    end
  end
  local ranks, basis = ModelCritic.compare_cost_ranks(ids, opts)
  if topo == 'lead_worker' then
    local lr = ranks[m.lead or m.primary or ''] or 1.0
    local wr = ranks[m.worker or ''] or 1.0
    return lr * 0.35 + wr * 0.70, basis
  elseif topo == 'consultative' then
    local pr = ranks[m.primary or ''] or 1.0
    local cr = ranks[m.consultant or ''] or 1.0
    return pr * 1.0 + cr * 0.12, basis
  end
  return ranks[m.primary or ''] or 1.0, basis
end

return M
