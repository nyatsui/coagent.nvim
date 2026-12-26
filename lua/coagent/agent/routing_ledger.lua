--- Model Performance Ledger & versioned Routing Policy store.
---
--- Persists structured, secret-redacted model routing telemetry and
--- counterfactual evaluation outcomes under:
---   <stdpath('state')>/coagent/routing/<project-key>.jsonl       (0600)
---   <stdpath('state')>/coagent/routing/<project-key>.policy.json (0600)
---
--- Strictly distinguishes record kinds:
---   actual    realized primary task execution (empirical)
---   estimate  zero-LLM post-hoc critic hypothesis (NEVER empirical ground truth)
---   partial   Method B single-turn/boundary re-execution (never full-task success)
---   branch    Method C isolated closed-loop branching rollout (empirical)
---   control   Method C same-model control rerun for stochastic variance
---
--- Stores Off-Policy Evaluation (OPE) fields from day 1:
---   candidate_models, policy_version, selection_prob (propensity), routing_mode.
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')

local M = {}

M.VERSION = 1
M.VALID_KINDS = { actual = true, estimate = true, partial = true, branch = true, control = true }
M.VALID_PURPOSES = { primary = true, eval_only = true, rescue = true, rescue_and_eval = true }
M.VALID_COMPARABILITY = { exact = true, approximate = true, incomparable = true }

local DIR_MODE = tonumber('700', 8)
local FILE_MODE = tonumber('600', 8)
local uv = vim.uv or vim.loop

--- Clock (epoch seconds); tests may override.
M.clock = os.time

---@param root string
---@return string
function M.project_key(root)
  local norm = vim.fs.normalize(root or vim.fn.getcwd())
  local base = vim.fs.basename(norm):gsub('[^%w%._%-]', '_')
  if base == '' then
    base = 'root'
  end
  return base .. '-' .. vim.fn.sha256(norm):sub(1, 12)
end

---@param dir string?
---@return string
function M.base_dir(dir)
  return dir and vim.fs.normalize(dir) or (vim.fn.stdpath('state') .. '/coagent/routing')
end

local function ensure_dir(path)
  if uv.fs_stat(path) then
    return true
  end
  vim.fn.mkdir(path, 'p', DIR_MODE)
  pcall(uv.fs_chmod, path, DIR_MODE)
  return uv.fs_stat(path) ~= nil
end

local function atomic_write(path, content)
  local dir = vim.fs.dirname(path)
  if not ensure_dir(dir) then
    return false, 'failed to create routing ledger directory'
  end
  local tmp = string.format('%s.tmp.%d', path, uv.hrtime())
  local fd, err = io.open(tmp, 'wb')
  if not fd then
    return false, tostring(err)
  end
  fd:write(content)
  fd:close()
  pcall(uv.fs_chmod, tmp, FILE_MODE)
  local ok, rerr = uv.fs_rename(tmp, path)
  if not ok then
    pcall(os.remove, tmp)
    return false, tostring(rerr)
  end
  return true
end

--- Infer model family from model id string.
---@param model_id string?
---@return string
function M.model_family(model_id)
  local s = tostring(model_id or ''):lower()
  if s == '' then
    return 'unknown'
  end
  if s:find('claude', 1, true) or s:find('sonnet', 1, true) or s:find('opus', 1, true) or s:find('haiku', 1, true) then
    return 'claude'
  end
  if s:match('^o[134]') or s:find('/o[134]', 1, false) or s:find('o1%-') or s:find('o3%-') or s:find('o4%-') then
    return 'o-series'
  end
  if s:find('gpt', 1, true) or s:find('codex', 1, true) then
    return 'gpt'
  end
  if s:find('gemini', 1, true) then
    return 'gemini'
  end
  if s:find('grok', 1, true) then
    return 'grok'
  end
  if s:find('deepseek', 1, true) then
    return 'deepseek'
  end
  if s:find('llama', 1, true) or s:find('qwen', 1, true) or s:find('mistral', 1, true) then
    return 'open-weights'
  end
  return 'other'
end

--- Deterministic, zero-LLM task classification & difficulty estimate.
---@param prompt string?
---@param opts {task_spec:table?, research_enabled:boolean?, attachments:integer?, role:string?}?
---@return string task_class, 'low'|'medium'|'high' difficulty
function M.classify_task(prompt, opts)
  opts = opts or {}
  local spec = type(opts.task_spec) == 'table' and opts.task_spec or nil
  local p = tostring(prompt or '')
  local low = p:lower()

  local task_class = 'general'
  if opts.research_enabled or (spec and spec.research) or low:find('hypothes', 1, true) or low:find('ablation', 1, true) or low:find('falsif', 1, true) or low:find('controlled experiment', 1, true) or low:find('仮説', 1, true) or low:find('実験計画', 1, true) then
    task_class = 'research'
  elseif spec and spec.intent == 'explanation' then
    task_class = 'explain'
  elseif spec and spec.intent == 'consultation' then
    task_class = 'qa'
  elseif spec and spec.intent == 'review' then
    task_class = 'review'
  elseif spec and spec.intent == 'planning' then
    task_class = 'plan'
  elseif low:find('review', 1, true) or low:find('audit', 1, true) or low:find('査読', 1, true) or low:find('レビュー', 1, true) then
    task_class = 'review'
  elseif low:find('plan', 1, true) or low:find('design', 1, true) or low:find('architect', 1, true) or low:find('設計', 1, true) then
    task_class = 'plan'
  elseif low:find('refactor', 1, true) or low:find('rename', 1, true) or low:find('リファクタ', 1, true) then
    task_class = 'refactor'
  elseif low:find('fix', 1, true) or low:find('bug', 1, true) or low:find('error', 1, true) or low:find('fail', 1, true) or low:find('修正', 1, true) or low:find('バグ', 1, true) then
    task_class = 'bugfix'
  elseif low:find('analy', 1, true) or low:find('benchmark', 1, true) or low:find('compare', 1, true) or low:find('分析', 1, true) or low:find('比較', 1, true) then
    task_class = 'analysis'
  elseif low:find('implement', 1, true) or low:find('add ', 1, true) or low:find('create', 1, true) or low:find('build', 1, true) or low:find('実装', 1, true) or low:find('追加', 1, true) then
    task_class = 'feature'
  elseif low:find('explain', 1, true) or low:find('what is', 1, true) or low:find('how does', 1, true) or low:find('説明', 1, true) or low:find('とは', 1, true) then
    task_class = 'explain'
  elseif low:find('?', 1, true) or low:find('？', 1, true) then
    task_class = 'qa'
  end

  -- Difficulty estimation from observable structural signals
  local score = 0
  if #p > 600 then
    score = score + 2
  elseif #p > 180 then
    score = score + 1
  end
  if (opts.attachments or 0) > 0 then
    score = score + 1
  end
  if spec then
    if type(spec.acceptance_criteria) == 'table' and #spec.acceptance_criteria >= 3 then
      score = score + 1
    end
    if type(spec.constraints) == 'table' and #spec.constraints >= 3 then
      score = score + 1
    end
  end
  if task_class == 'research' or task_class == 'refactor' or task_class == 'plan' then
    score = score + 1
  end
  if low:find('multi%-file', 1, false) or low:find('across', 1, true) or low:find('architecture', 1, true) or low:find('debug', 1, true) or low:find('race', 1, true) or low:find('concurrency', 1, true) then
    score = score + 1
  end
  if task_class == 'qa' or task_class == 'explain' then
    score = math.max(0, score - 1)
  end

  local difficulty = score >= 3 and 'high' or (score >= 1 and 'medium' or 'low')
  return task_class, difficulty
end

--- Build a non-conflated cost vector from UsageAcc + runtime metrics.
--- Never fabricates unavailable credits or multipliers, never applies a single
--- model's multiplier across heterogeneous multi-model runs, and never treats
--- requests with missing usage telemetry as free.
---@param usage_acc table?
---@param opts {rates:table?, multiplier:number?, model_multipliers:table<string,number>?, duration_ms:integer?, retries:integer?, supervisor_requests:integer?, eval_requests:integer?, eval_tokens_billed_eq:number?, eval_credits:number?, eval_multiplier_units:number?, cache_invalidations:integer?, user_interventions:integer?, budget_counts:string?}?
---@return table
function M.build_cost(usage_acc, opts)
  opts = opts or {}
  usage_acc = usage_acc or Usage.new()
  local requests = tonumber(usage_acc.requests) or 0
  local tokens_total = tonumber(usage_acc.tokens) or 0
  local tokens_billed_eq = Usage.budget_tokens(usage_acc, opts.budget_counts or 'billed_equivalent')
  local missing_usage = tonumber(usage_acc.missing_usage_requests) or 0

  local Pricing = require('coagent.agent.pricing')
  local use_catalog = opts.use_pricing_catalog ~= false
  local pest = Pricing.estimate_usage(usage_acc, opts.rates, { use_catalog = use_catalog })
  local credits, unpriced, rough = pest.credits, pest.unpriced_tokens or 0, pest.rough == true
  if credits ~= nil and unpriced > 0 then
    rough = true
  end

  -- Per-model monetary & token breakdown (unified from Pricing engine so
  -- sum(by_model.credits) == sum(by_role.credits) == cost.credits!)
  local by_model = {}
  local model_count = 0
  local per_model_mult_sum = 0
  local all_models_have_mult = true
  local mmults = type(opts.model_multipliers) == 'table' and opts.model_multipliers or nil
  for name, m in pairs(usage_acc.models or {}) do
    model_count = model_count + 1
    local m_cr = pest.by_model_credits and pest.by_model_credits[name] or nil
    local c_tok = m.cached_tokens or 0
    local w_tok = m.cache_write_tokens or 0
    local uncached = m.input_tokens and math.max(0, m.input_tokens - c_tok - w_tok) or nil
    by_model[name] = {
      requests = m.requests or 0,
      tokens = m.tokens or 0,
      input_tokens = m.input_tokens,
      uncached_input_tokens = uncached,
      cached_tokens = m.cached_tokens,
      cache_write_tokens = m.cache_write_tokens,
      output_tokens = m.output_tokens,
      reasoning_tokens = m.reasoning_tokens,
      resolved = m.resolved,
      efforts = m.efforts and vim.deepcopy(m.efforts) or nil,
      credits = m_cr,
      credits_rough = (m_cr ~= nil and rough) or nil,
      missing_usage_requests = usage_acc.missing_usage_models and usage_acc.missing_usage_models[name] or m.missing_usage_requests,
    }
    if mmults and tonumber(mmults[name]) then
      per_model_mult_sum = per_model_mult_sum + (m.requests or 0) * tonumber(mmults[name])
    else
      all_models_have_mult = false
    end
  end

  local by_role = {}
  local role_src = (type(usage_acc.execution_roles) == 'table' and next(usage_acc.execution_roles) ~= nil) and usage_acc.execution_roles or (usage_acc.roles or {})
  for rname, rs in pairs(role_src) do
    by_role[rname] = {
      requests = rs.requests or 0,
      tokens = rs.tokens or 0,
      credits = pest.by_role_credits and pest.by_role_credits[rname] or nil,
    }
  end
  -- Ensure any role credited in tier_buckets (e.g. mixed execution_roles) is reflected
  for rname, rcr in pairs(pest.by_role_credits or {}) do
    if not by_role[rname] then
      by_role[rname] = { requests = 0, tokens = 0, credits = rcr }
    elseif by_role[rname].credits == nil then
      by_role[rname].credits = rcr
    end
  end

  -- Persist lossless tier_buckets (bounded by #models x #roles x 2 tiers) so
  -- saved-ledger re-evaluation NEVER undercounts long tasks (>64 or >256 reqs).
  local saved_buckets = nil
  if type(usage_acc.tier_buckets) == 'table' and next(usage_acc.tier_buckets) ~= nil then
    saved_buckets = {}
    local bkeys = vim.tbl_keys(usage_acc.tier_buckets)
    table.sort(bkeys)
    for _, bk in ipairs(bkeys) do
      local b = usage_acc.tier_buckets[bk]
      if type(b) == 'table' and (tonumber(b.requests) or 0) > 0 then
        table.insert(saved_buckets, vim.deepcopy(b))
      end
    end
    if #saved_buckets == 0 then
      saved_buckets = nil
    end
  end

  -- Compact per-request detail sample (up to 64); explicitly flag truncation
  -- whenever any request was omitted so re-evaluation NEVER treats a truncated
  -- sample as a complete history!
  local compact_reqs = nil
  local reqs_truncated = usage_acc.request_records_truncated == true
  if type(usage_acc.request_records) == 'table' and #usage_acc.request_records > 0 then
    compact_reqs = {}
    local cap = math.min(#usage_acc.request_records, 64)
    if #usage_acc.request_records > 64 then
      reqs_truncated = true
    end
    for i = 1, cap do
      table.insert(compact_reqs, vim.deepcopy(usage_acc.request_records[i]))
    end
  elseif requests > missing_usage then
    reqs_truncated = true
  end

  -- Never apply a single scalar multiplier across heterogeneous multi-model runs!
  local mult = tonumber(opts.multiplier)
  local mult_units = nil
  if model_count > 1 then
    if mmults and all_models_have_mult then
      mult_units = per_model_mult_sum
    end
    mult = nil
  elseif mult ~= nil then
    mult_units = requests * mult
  elseif model_count == 1 and mmults and all_models_have_mult then
    mult_units = per_model_mult_sum
  end

  local cost_status = pest.cost_status or 'unavailable'
  local cost_incomplete = (
    missing_usage > 0
    or (pest.unknown_model_requests or 0) > 0
    or (pest.partial_breakdown_requests or 0) > 0
    or pest.buckets_incomplete == true
    or (cost_status == 'monetary_partial' and not pest.exact_tiers)
    or cost_status == 'incomplete'
    or cost_status == 'unavailable'
  ) or nil

  return {
    requests = requests,
    tokens_total = tokens_total,
    tokens_billed_eq = tokens_billed_eq,
    input_tokens = tonumber(usage_acc.input_tokens),
    cached_tokens = tonumber(usage_acc.cached_tokens),
    cache_write_tokens = tonumber(usage_acc.cache_write_tokens),
    output_tokens = tonumber(usage_acc.output_tokens),
    reasoning_tokens = tonumber(usage_acc.reasoning_tokens),
    missing_usage_requests = missing_usage > 0 and missing_usage or nil,
    unknown_model_requests = (pest.unknown_model_requests or 0) > 0 and pest.unknown_model_requests or nil,
    partial_breakdown_requests = (pest.partial_breakdown_requests or 0) > 0 and pest.partial_breakdown_requests or nil,
    buckets_incomplete = pest.buckets_incomplete == true or nil,
    coverage_error = pest.coverage_error,
    cost_incomplete = cost_incomplete,
    cost_status = cost_status,
    cost_confidence = cost_status,
    heterogeneous_models = model_count > 1 or nil,
    by_model = next(by_model) ~= nil and by_model or nil,
    by_role = next(by_role) ~= nil and by_role or nil,
    tier_buckets = saved_buckets,
    request_records = compact_reqs,
    request_records_truncated = reqs_truncated or nil,
    exact_tiers = pest.exact_tiers == true,
    reeval_precision = pest.reeval_precision,
    pricing_version = credits ~= nil and pest.pricing_version or nil,
    pricing_source = credits ~= nil and pest.pricing_source or nil,
    long_context_requests = (pest.long_context_requests or 0) > 0 and pest.long_context_requests or nil,
    credits = credits,
    credits_unpriced_tokens = unpriced > 0 and unpriced or nil,
    credits_rough = rough or nil,
    multiplier = mult,
    multiplier_units = mult_units,
    duration_ms = math.max(0, math.floor(tonumber(opts.duration_ms) or 0)),
    retries = math.max(0, math.floor(tonumber(opts.retries) or 0)),
    supervisor_requests = math.max(0, math.floor(tonumber(opts.supervisor_requests) or 0)),
    consultation_requests = (by_role.consultation and by_role.consultation.requests) or 0,
    eval_requests = math.max(0, math.floor(tonumber(opts.eval_requests) or 0)),
    eval_tokens_billed_eq = tonumber(opts.eval_tokens_billed_eq) or 0,
    eval_credits = tonumber(opts.eval_credits),
    eval_multiplier_units = tonumber(opts.eval_multiplier_units),
    cache_invalidations = math.max(0, math.floor(tonumber(opts.cache_invalidations) or 0)),
    user_interventions = math.max(0, math.floor(tonumber(opts.user_interventions) or 0)),
  }
end

--- Choose a single common cost basis across a list of cost tables without
--- ever adding incompatible units. Priority: credits > multiplier > tokens.
--- Incomplete cost records (missing usage telemetry) are never treated as
--- complete monetary totals.
---@param costs table[]
---@return 'credits'|'multiplier'|'tokens'
function M.select_cost_basis(costs)
  if type(costs) ~= 'table' or #costs == 0 then
    return 'tokens'
  end
  local all_credits, all_mult = true, true
  for _, c in ipairs(costs) do
    local st = type(c) == 'table' and (c.cost_status or c.cost_confidence) or nil
    if
      type(c) ~= 'table'
      or tonumber(c.credits) == nil
      or (c.credits_unpriced_tokens and c.credits_unpriced_tokens > 0)
      or c.cost_incomplete == true
      or (st ~= nil and st ~= 'monetary_estimated')
    then
      all_credits = false
    end
    if type(c) ~= 'table' or tonumber(c.multiplier_units) == nil or c.heterogeneous_models == true then
      all_mult = false
    end
  end
  if all_credits then
    return 'credits'
  end
  if all_mult then
    return 'multiplier'
  end
  return 'tokens'
end

--- Extract scalar cost strictly on `basis` (returns nil if unavailable).
---@param cost table?
---@param basis 'credits'|'multiplier'|'tokens'
---@param include_eval boolean?
---@return number?
function M.cost_value(cost, basis, include_eval)
  if type(cost) ~= 'table' then
    return nil
  end
  if basis == 'credits' then
    local v = tonumber(cost.credits)
    if v == nil then
      return nil
    end
    if include_eval and tonumber(cost.eval_credits) then
      v = v + tonumber(cost.eval_credits)
    end
    return v
  elseif basis == 'multiplier' then
    local v = tonumber(cost.multiplier_units)
    if v == nil then
      return nil
    end
    if include_eval and tonumber(cost.eval_multiplier_units) then
      v = v + tonumber(cost.eval_multiplier_units)
    end
    return v
  else
    local v = tonumber(cost.tokens_billed_eq) or tonumber(cost.tokens_total) or 0
    if include_eval and tonumber(cost.eval_tokens_billed_eq) then
      v = v + tonumber(cost.eval_tokens_billed_eq)
    end
    return v
  end
end

--- Normalized scalar utility: U = w_q * Q - w_c * (C / ref_c) - w_t * (T / ref_t)
--- Weights default to { quality = 1.0, cost = 0.25, latency = 0.05 }.
---@param quality number 0..1
---@param cost_val number?
---@param duration_ms number?
---@param weights table?
---@param ref_cost number?
---@param ref_ms number?
---@return number
function M.utility(quality, cost_val, duration_ms, weights, ref_cost, ref_ms)
  weights = weights or {}
  local wq = tonumber(weights.quality) or 1.0
  local wc = tonumber(weights.cost) or 0.25
  local wt = tonumber(weights.latency) or 0.05
  local q = math.max(0, math.min(1, tonumber(quality) or 0))
  local c_norm = 0
  if tonumber(cost_val) and tonumber(ref_cost) and ref_cost > 0 then
    c_norm = math.min(5.0, math.max(0, cost_val / ref_cost))
  end
  local t_norm = 0
  if tonumber(duration_ms) and tonumber(ref_ms) and ref_ms > 0 then
    t_norm = math.min(5.0, math.max(0, duration_ms / ref_ms))
  end
  return wq * q - wc * c_norm - wt * t_norm
end

--- Compute observed candidate regret across ACTUALLY EXECUTED candidates only.
--- Never claims knowledge of unobserved models (`regret_scope = 'observed_candidates_only'`).
--- Refuses comparisons across mismatched task_class, difficulty, role, or quality_scale.
---@param primary table actual record
---@param alternatives table[] branch records
---@param weights table?
---@return number? regret, string? best_model, string? basis, table? meta
function M.observed_regret(primary, alternatives, weights)
  if type(primary) ~= 'table' or type(alternatives) ~= 'table' or #alternatives == 0 then
    return nil, nil, nil, nil
  end
  local p_scale = primary.quality_scale or 'execution_heuristic'
  local executed = { primary }
  local costs = { primary.cost }
  local scale_mismatches = 0
  for _, alt in ipairs(alternatives) do
    local same_ctx = (not alt.task_class or not primary.task_class or alt.task_class == primary.task_class)
      and (not alt.difficulty or not primary.difficulty or alt.difficulty == primary.difficulty)
      and (not alt.role or not primary.role or alt.role == primary.role)
    local a_scale = alt.quality_scale or p_scale
    local same_scale = (a_scale == p_scale)
    if not same_scale then
      scale_mismatches = scale_mismatches + 1
    end
    if
      alt.kind == 'branch'
      and alt.comparability ~= 'incomparable'
      and not alt.non_model_failure
      and same_ctx
      and same_scale
      and type(alt.cost) == 'table'
    then
      table.insert(executed, alt)
      table.insert(costs, alt.cost)
    end
  end
  if #executed < 2 then
    return nil, nil, nil, { scale_mismatches = scale_mismatches }
  end
  local basis = M.select_cost_basis(costs)
  local max_c, max_t = 0, 0
  for _, r in ipairs(executed) do
    local cv = M.cost_value(r.cost, basis, false) or 0
    if cv > max_c then
      max_c = cv
    end
    local tv = (r.cost and tonumber(r.cost.duration_ms)) or 0
    if tv > max_t then
      max_t = tv
    end
  end
  local ref_c = max_c > 0 and max_c or 1
  local ref_t = max_t > 0 and max_t or 1000
  local u_primary = M.utility(primary.quality, M.cost_value(primary.cost, basis, false), primary.cost and primary.cost.duration_ms, weights, ref_c, ref_t)
  local best_u, best_model = u_primary, primary.model_id
  for i = 2, #executed do
    local r = executed[i]
    local u = M.utility(r.quality, M.cost_value(r.cost, basis, false), r.cost and r.cost.duration_ms, weights, ref_c, ref_t)
    if u > best_u then
      best_u = u
      best_model = r.model_id
    end
  end
  return math.max(0, best_u - u_primary), best_model, basis, { quality_scale = p_scale, scale_mismatches = scale_mismatches }
end

--- Compute objective quality score in [0, 1] and its explicit evaluation scale.
--- Scales are never silently mixed during aggregation or regret comparisons:
---   'user_rating'          explicit user score
---   'objective_verified'   test suite / objective verification ran
---   'execution_heuristic'  completion, retries, supervisor/critic signals only
---@param signals {completed:boolean?, failed:boolean?, cancelled:boolean?, tests_passed:boolean?, tests_failed:boolean?, retries:integer?, escalated:boolean?, supervisor_verdict:string?, final_check_verdict:string?, user_rating:number?, research_issues:integer?}
---@return number quality, 'user_rating'|'objective_verified'|'execution_heuristic' scale
function M.score_quality(signals)
  signals = signals or {}
  if tonumber(signals.user_rating) then
    return math.max(0, math.min(1, tonumber(signals.user_rating))), 'user_rating'
  end
  local scale = (signals.tests_passed ~= nil or signals.tests_failed ~= nil) and 'objective_verified' or 'execution_heuristic'
  local q
  if signals.completed then
    q = 0.85
  elseif signals.cancelled then
    q = 0.35
  else
    q = 0.15
  end
  if signals.tests_passed == true then
    q = q + 0.15
  elseif signals.tests_failed == true then
    q = q - 0.35
  end
  if signals.supervisor_verdict == 'DONE' then
    q = q + 0.05
  elseif signals.supervisor_verdict == 'CONTINUE' then
    q = q - 0.10
  end
  if signals.final_check_verdict == 'LGTM' then
    q = q + 0.05
  elseif signals.final_check_verdict == 'ESCALATE' then
    q = q - 0.15
  end
  local retries = tonumber(signals.retries) or 0
  if retries > 0 then
    q = q - math.min(0.25, retries * 0.06)
  end
  if signals.escalated then
    q = q - 0.08
  end
  if (tonumber(signals.research_issues) or 0) > 0 then
    q = q - math.min(0.20, signals.research_issues * 0.05)
  end
  return math.max(0, math.min(1, q)), scale
end

------------------------------------------------------------------------------
-- Ledger instance
------------------------------------------------------------------------------

---@class Coagent.RoutingLedger
---@field root string
---@field project string
---@field dir string
---@field path string
---@field policy_path string
local Ledger = {}
Ledger.__index = Ledger

---@param root string
---@param opts {dir:string?}?
---@return Coagent.RoutingLedger
function M.new(root, opts)
  opts = opts or {}
  local norm = vim.fs.normalize(root or vim.fn.getcwd())
  local project = M.project_key(norm)
  local dir = M.base_dir(opts.dir)
  return setmetatable({
    root = norm,
    project = project,
    dir = dir,
    path = dir .. '/' .. project .. '.jsonl',
    policy_path = dir .. '/' .. project .. '.policy.json',
    _seq = 0,
  }, Ledger)
end

local function sanitize_record(rec)
  local out = vim.deepcopy(rec or {})
  out.version = M.VERSION
  out.ts = tonumber(out.ts) or M.clock()
  if not M.VALID_KINDS[out.kind] then
    out.kind = 'actual'
  end
  if not M.VALID_PURPOSES[out.purpose] then
    out.purpose = out.kind == 'actual' and 'primary' or 'eval_only'
  end
  if out.comparability and not M.VALID_COMPARABILITY[out.comparability] then
    out.comparability = 'approximate'
  end
  -- Redact free-text fields and bound their length
  for _, k in ipairs({ 'reason', 'prompt_summary', 'alternative_result_summary', 'error' }) do
    if type(out[k]) == 'string' then
      out[k] = util.clip(util.redact(out[k]), 400)
    end
  end
  if out.model_id and not out.model_family then
    out.model_family = M.model_family(out.model_id)
  end
  out.runtime_id = type(out.runtime_id) == 'string' and out.runtime_id ~= '' and out.runtime_id or 'native'
  if out.billing_unit == nil then
    out.billing_unit = out.runtime_id == 'native' and 'copilot_credits' or 'external_unknown'
  end
  return out
end

--- Append one record to the JSONL ledger (atomic per-line flush, 0600, redacted).
---@param rec table
---@return table? saved, string? err
function Ledger:append(rec)
  if not ensure_dir(self.dir) then
    return nil, 'failed to create routing ledger directory'
  end
  self._seq = self._seq + 1
  local clean = sanitize_record(rec)
  clean.project = clean.project or self.project
  clean.id = clean.id or string.format('RT-%d-%d', clean.ts, self._seq)
  local ok_enc, line = pcall(vim.json.encode, clean)
  if not ok_enc then
    return nil, tostring(line)
  end
  local existed = uv.fs_stat(self.path) ~= nil
  local fd, err = io.open(self.path, 'ab')
  if not fd then
    return nil, tostring(err)
  end
  fd:write(line .. '\n')
  fd:close()
  if not existed then
    pcall(uv.fs_chmod, self.path, FILE_MODE)
  end
  return clean
end

--- Read all records, optionally filtered.
---@param filter {kind:string?, task_id:string?, task_class:string?, role:string?, model_id:string?, limit:integer?}?
---@return table[]
function Ledger:list(filter)
  filter = filter or {}
  local fd = io.open(self.path, 'rb')
  if not fd then
    return {}
  end
  local raw = fd:read('*a')
  fd:close()
  if not raw or raw == '' then
    return {}
  end
  local out = {}
  for _, line in ipairs(vim.split(raw, '\n', { plain = true })) do
    if line ~= '' then
      local ok, rec = pcall(vim.json.decode, line)
      if ok and type(rec) == 'table' then
        local match = true
        if filter.kind and rec.kind ~= filter.kind then
          match = false
        end
        if filter.task_id and rec.task_id ~= filter.task_id then
          match = false
        end
        if filter.task_class and rec.task_class ~= filter.task_class then
          match = false
        end
        if filter.role and rec.role ~= filter.role then
          match = false
        end
        if filter.model_id and rec.model_id ~= filter.model_id then
          match = false
        end
        if match then
          table.insert(out, rec)
        end
      end
    end
  end
  if filter.limit and #out > filter.limit then
    local trimmed = {}
    for i = #out - filter.limit + 1, #out do
      table.insert(trimmed, out[i])
    end
    return trimmed
  end
  return out
end

--- Find a record by record id or task_id (prefers 'actual' when matching task_id).
---@param id string
---@return table?
function Ledger:get(id)
  if not id or id == '' then
    return nil
  end
  local recs = self:list()
  local fallback
  for i = #recs, 1, -1 do
    local r = recs[i]
    if r.id == id then
      return r
    end
    if r.task_id == id then
      if r.kind == 'actual' then
        return r
      end
      fallback = fallback or r
    end
  end
  return fallback
end

--- Latest actual task record.
---@return table?
function Ledger:latest_actual()
  local recs = self:list({ kind = 'actual' })
  return recs[#recs]
end

--- Count how often a task_class has appeared in actual runs.
---@param task_class string
---@return integer count, integer total
function Ledger:task_class_frequency(task_class)
  local recs = self:list({ kind = 'actual' })
  local n = 0
  for _, r in ipairs(recs) do
    if r.task_class == task_class then
      n = n + 1
    end
  end
  return n, #recs
end

--- Resolve effective credits for a historical cost record non-destructively:
---   * Preserves stored execution-time credits in JSONL (never mutates records).
---   * When `opts.reevaluate ~= false` and either `opts.current_rates` is given
---     or `c.pricing_version` differs from the current `Pricing.META.version`,
---     re-evaluates the stored token breakdown (`request_records` / `tier_buckets`
---     / `by_model`) under the latest rates so records across price revisions are
---     NEVER naively averaged together!
---   * Excludes incomplete/partial cost records from complete monetary averages
---     and flags `uncertain = true` when old records lack sufficient token details.
---@param c table?
---@param opts {current_rates:table?, reevaluate:boolean?}?
---@return number? credits, boolean reevaluated, boolean uncertain
local function effective_record_credits(c, opts)
  if type(c) ~= 'table' then
    return nil, false, false
  end
  local Pricing = require('coagent.agent.pricing')
  local st = c.cost_status or c.cost_confidence
  local has_tokens_for_reeval = (type(c.tier_buckets) == 'table' and next(c.tier_buckets) ~= nil)
    or (type(c.request_records) == 'table' and #c.request_records > 0)
    or (type(c.by_model) == 'table' and next(c.by_model) ~= nil)

  local want_reeval = opts.reevaluate ~= false
    and (
      (type(opts.current_rates) == 'table' and next(opts.current_rates) ~= nil)
      or (c.pricing_version ~= nil and c.pricing_version ~= Pricing.META.version)
    )

  if want_reeval then
    if has_tokens_for_reeval then
      local re = Pricing.reevaluate_cost(c, opts.current_rates, { use_catalog = true })
      if re.credits ~= nil and re.cost_status == 'monetary_estimated' then
        return re.credits, true, false
      end
      -- Old record had partial/approximate token info under new pricing:
      -- flag uncertainty rather than silently mixing into exact averages.
      return nil, true, true
    end
    -- Price version changed, and legacy record lacks token breakdown: flag uncertainty!
    if c.pricing_version ~= nil and c.pricing_version ~= Pricing.META.version then
      return nil, false, true
    end
  end

  -- Same pricing version (or re-evaluation disabled): accept only complete monetary costs
  local complete = tonumber(c.credits) ~= nil
    and not (c.credits_unpriced_tokens and c.credits_unpriced_tokens > 0)
    and not c.cost_incomplete
    and (st == nil or st == 'monetary_estimated')
  if complete then
    return tonumber(c.credits), false, false
  end
  if tonumber(c.credits) ~= nil then
    return nil, false, true
  end
  return nil, false, false
end

--- Aggregate per-model empirical statistics.
--- IMPORTANT:
---   * Only 'actual' and comparable 'branch' records feed full-task empirical stats.
---   * 'estimate' is NEVER included. 'partial' and 'control' are tracked separately.
---   * Records flagged `non_model_failure = true` (permission/sandbox/network/user-stop)
---     are excluded from model quality/completion statistics so non-model issues never
---     penalize a model.
---   * Quality scores from distinct `quality_scale`s are tracked separately per scale
---     and are NOT blindly mixed when a specific `opts.quality_scale` is requested or
---     when selecting a primary scale (priority: objective_verified > user_rating >
---     execution_heuristic).
---   * Historical costs from older pricing versions are non-destructively re-evaluated
---     under current pricing before averaging (and flagged uncertain if token details
---     are insufficient).
---@param opts {task_class:string?, difficulty:string?, role:string?, quality_scale:string?, current_versions:table<string,string>?, stale_weight:number?, current_rates:table?, reevaluate:boolean?}?
---@return table<string, table>
function Ledger:model_stats(opts)
  opts = opts or {}
  local stale_w = tonumber(opts.stale_weight) or 0.25
  local cur_ver = opts.current_versions or {}
  local recs = self:list()
  local stats = {}

  local function slot(mid)
    local s = stats[mid]
    if not s then
      s = {
        model_id = mid,
        family = M.model_family(mid),
        n_actual = 0,
        n_branch = 0,
        n_partial = 0,
        n_control = 0,
        n_estimate = 0,
        n_non_model_excluded = 0,
        weight_sum = 0,
        quality_wsum = 0,
        completed_wsum = 0,
        tokens_wsum = 0,
        credits_wsum = 0,
        credits_w = 0,
        cost_reevaluated_count = 0,
        cost_uncertain_count = 0,
        mult_wsum = 0,
        mult_w = 0,
        duration_wsum = 0,
        retries_sum = 0,
        latest_version = nil,
        latest_ts = 0,
        partial_quality_sum = 0,
        by_quality_scale = {},
      }
      stats[mid] = s
    end
    return s
  end

  for _, r in ipairs(recs) do
    if (not opts.task_class or r.task_class == opts.task_class)
      and (not opts.difficulty or r.difficulty == opts.difficulty)
      and (not opts.role or r.role == opts.role)
      and r.model_id
    then
      local s = slot(r.model_id)
      if (r.ts or 0) >= s.latest_ts then
        s.latest_ts = r.ts or 0
        s.latest_version = r.resolved_model or r.model_version_sig or s.latest_version
      end
      if r.kind == 'estimate' then
        s.n_estimate = s.n_estimate + 1
      elseif r.kind == 'partial' then
        s.n_partial = s.n_partial + 1
        s.partial_quality_sum = s.partial_quality_sum + (tonumber(r.quality) or 0)
      elseif r.kind == 'control' then
        s.n_control = s.n_control + 1
      elseif r.kind == 'actual' or (r.kind == 'branch' and r.comparability ~= 'incomparable') then
        if r.non_model_failure == true or r.root_cause == 'non_model_issue' then
          -- Never penalize a model for permission/sandbox/network/user-cancel failures
          s.n_non_model_excluded = s.n_non_model_excluded + 1
        else
          local qscale = r.quality_scale or 'execution_heuristic'
          if not opts.quality_scale or opts.quality_scale == qscale then
            if r.kind == 'actual' then
              s.n_actual = s.n_actual + 1
            else
              s.n_branch = s.n_branch + 1
            end
            local w = 1.0
            if r.comparability == 'approximate' then
              w = w * 0.6
            end
            local rec_ver = r.resolved_model or r.model_version_sig
            if cur_ver[r.model_id] and rec_ver and cur_ver[r.model_id] ~= rec_ver then
              w = w * stale_w
            end
            s.weight_sum = s.weight_sum + w
            s.quality_wsum = s.quality_wsum + w * (tonumber(r.quality) or 0)
            local sc = s.by_quality_scale[qscale]
            if not sc then
              sc = { n = 0, weight_sum = 0, quality_wsum = 0 }
              s.by_quality_scale[qscale] = sc
            end
            sc.n = sc.n + 1
            sc.weight_sum = sc.weight_sum + w
            sc.quality_wsum = sc.quality_wsum + w * (tonumber(r.quality) or 0)
            if r.outcome == 'completed' then
              s.completed_wsum = s.completed_wsum + w
            end
            local c = r.cost or {}
            s.tokens_wsum = s.tokens_wsum + w * (tonumber(c.tokens_billed_eq) or tonumber(c.tokens_total) or 0)
            local eff_cr, was_reeval, is_uncertain = effective_record_credits(c, opts)
            if was_reeval then
              s.cost_reevaluated_count = s.cost_reevaluated_count + 1
            end
            if is_uncertain then
              s.cost_uncertain_count = s.cost_uncertain_count + 1
            end
            if eff_cr ~= nil then
              s.credits_wsum = s.credits_wsum + w * eff_cr
              s.credits_w = s.credits_w + w
            end
            if tonumber(c.multiplier_units) then
              s.mult_wsum = s.mult_wsum + w * tonumber(c.multiplier_units)
              s.mult_w = s.mult_w + w
            end
            s.duration_wsum = s.duration_wsum + w * (tonumber(c.duration_ms) or 0)
            s.retries_sum = s.retries_sum + (tonumber(c.retries) or 0)
          end
        end
      end
    end
  end

  local SCALE_PRIORITY = { 'objective_verified', 'user_rating', 'execution_heuristic' }
  for _, s in pairs(stats) do
    local w = s.weight_sum
    s.n_empirical = s.n_actual + s.n_branch
    local scale_count = 0
    for _, sc in pairs(s.by_quality_scale) do
      scale_count = scale_count + 1
      sc.avg_quality = sc.weight_sum > 0 and (sc.quality_wsum / sc.weight_sum) or nil
    end
    s.quality_scales_mixed = scale_count > 1
    -- Choose highest-fidelity single scale rather than blindly averaging disparate scales
    local chosen_scale, chosen_sc = nil, nil
    for _, name in ipairs(SCALE_PRIORITY) do
      if s.by_quality_scale[name] and s.by_quality_scale[name].weight_sum > 0 then
        chosen_scale = name
        chosen_sc = s.by_quality_scale[name]
        break
      end
    end
    if not chosen_sc then
      for name, sc in pairs(s.by_quality_scale) do
        if sc.weight_sum > 0 then
          chosen_scale, chosen_sc = name, sc
          break
        end
      end
    end
    s.dominant_quality_scale = chosen_scale
    s.quality_wsum_consistent = chosen_sc and chosen_sc.quality_wsum or 0
    s.quality_weight_consistent = chosen_sc and chosen_sc.weight_sum or 0
    s.avg_quality = chosen_sc and chosen_sc.avg_quality or nil
    s.completion_rate = w > 0 and (s.completed_wsum / w) or nil
    s.avg_tokens = w > 0 and (s.tokens_wsum / w) or nil
    s.avg_credits = s.credits_w > 0 and (s.credits_wsum / s.credits_w) or nil
    s.avg_multiplier_units = s.mult_w > 0 and (s.mult_wsum / s.mult_w) or nil
    s.avg_duration_ms = w > 0 and (s.duration_wsum / w) or nil
    s.avg_retries = s.n_empirical > 0 and (s.retries_sum / s.n_empirical) or nil
    s.avg_partial_quality = s.n_partial > 0 and (s.partial_quality_sum / s.n_partial) or nil
  end
  return stats
end

--- Aggregate empirical performance keyed by Execution Profile ID so
--- heterogeneous topologies (e.g. `single_strong` vs `lead_worker` vs
--- `consultative`) are NEVER conflated even when they share the same primary
--- model ID.
--- Backward-compatible with legacy records without `profile_id` (derives
--- synthetic key `legacy_single:<model_id>` unless `opts.profiles_only`).
---@param opts {task_class:string?, difficulty:string?, topology:string?, quality_scale:string?, by_final_profile:boolean?, profiles_only:boolean?, current_versions:table<string,string>?, stale_weight:number?}?
---@return table<string, table>
function Ledger:execution_stats(opts)
  opts = opts or {}
  local stale_w = tonumber(opts.stale_weight) or 0.25
  local cur_ver = opts.current_versions or {}
  local recs = self:list()
  local stats = {}

  local function slot(pid, r)
    local s = stats[pid]
    if not s then
      s = {
        profile_id = pid,
        topology = r.topology or (pid:match('^([^|]+)|') or 'single'),
        label = r.profile_label or pid,
        model_id = r.model_id,
        n_actual = 0,
        n_branch = 0,
        n_partial = 0,
        n_control = 0,
        n_estimate = 0,
        n_non_model_excluded = 0,
        weight_sum = 0,
        quality_wsum = 0,
        completed_wsum = 0,
        tokens_wsum = 0,
        credits_wsum = 0,
        credits_w = 0,
        cost_reevaluated_count = 0,
        cost_uncertain_count = 0,
        duration_wsum = 0,
        retries_sum = 0,
        consultations_sum = 0,
        transitions_sum = 0,
        latest_ts = 0,
        by_quality_scale = {},
      }
      stats[pid] = s
    end
    return s
  end

  for _, r in ipairs(recs) do
    local pid = opts.by_final_profile and (r.profile_id or r.initial_profile_id) or (r.initial_profile_id or r.profile_id)
    if not pid and not opts.profiles_only and r.model_id then
      pid = 'legacy_single|' .. tostring(r.model_id)
    end
    if
      pid
      and (not opts.task_class or r.task_class == opts.task_class)
      and (not opts.difficulty or r.difficulty == opts.difficulty)
      and (not opts.topology or r.topology == opts.topology)
    then
      local s = slot(pid, r)
      if (r.ts or 0) >= s.latest_ts then
        s.latest_ts = r.ts or 0
        if r.profile_label then
          s.label = r.profile_label
        end
      end
      if r.kind == 'estimate' then
        s.n_estimate = s.n_estimate + 1
      elseif r.kind == 'partial' then
        s.n_partial = s.n_partial + 1
      elseif r.kind == 'control' then
        s.n_control = s.n_control + 1
      elseif r.kind == 'actual' or (r.kind == 'branch' and r.comparability ~= 'incomparable') then
        if r.non_model_failure == true or r.root_cause == 'non_model_issue' then
          s.n_non_model_excluded = s.n_non_model_excluded + 1
        else
          local qscale = r.quality_scale or 'execution_heuristic'
          if not opts.quality_scale or opts.quality_scale == qscale then
            if r.kind == 'actual' then
              s.n_actual = s.n_actual + 1
            else
              s.n_branch = s.n_branch + 1
            end
            local w = 1.0
            if r.comparability == 'approximate' then
              w = w * 0.6
            end
            local rec_ver = r.resolved_model or r.model_version_sig
            if r.model_id and cur_ver[r.model_id] and rec_ver and cur_ver[r.model_id] ~= rec_ver then
              w = w * stale_w
            end
            s.weight_sum = s.weight_sum + w
            s.quality_wsum = s.quality_wsum + w * (tonumber(r.quality) or 0)
            local sc = s.by_quality_scale[qscale]
            if not sc then
              sc = { n = 0, weight_sum = 0, quality_wsum = 0 }
              s.by_quality_scale[qscale] = sc
            end
            sc.n = sc.n + 1
            sc.weight_sum = sc.weight_sum + w
            sc.quality_wsum = sc.quality_wsum + w * (tonumber(r.quality) or 0)
            if r.outcome == 'completed' then
              s.completed_wsum = s.completed_wsum + w
            end
            local c = r.cost or {}
            s.tokens_wsum = s.tokens_wsum + w * (tonumber(c.tokens_billed_eq) or tonumber(c.tokens_total) or 0)
            local eff_cr, was_reeval, is_uncertain = effective_record_credits(c, opts)
            if was_reeval then
              s.cost_reevaluated_count = s.cost_reevaluated_count + 1
            end
            if is_uncertain then
              s.cost_uncertain_count = s.cost_uncertain_count + 1
            end
            if eff_cr ~= nil then
              s.credits_wsum = s.credits_wsum + w * eff_cr
              s.credits_w = s.credits_w + w
            end
            s.duration_wsum = s.duration_wsum + w * (tonumber(c.duration_ms) or 0)
            s.retries_sum = s.retries_sum + (tonumber(c.retries) or 0)
            s.consultations_sum = s.consultations_sum + (tonumber(r.consultations_count) or tonumber(c.consultation_requests) or 0)
            if (tonumber(r.transitions_count) or 0) > 0 then
              s.transitions_sum = s.transitions_sum + 1
            end
          end
        end
      end
    end
  end

  local SCALE_PRIORITY = { 'objective_verified', 'user_rating', 'execution_heuristic' }
  for _, s in pairs(stats) do
    local w = s.weight_sum
    s.n_empirical = s.n_actual + s.n_branch
    local chosen_scale, chosen_sc = nil, nil
    for _, name in ipairs(SCALE_PRIORITY) do
      if s.by_quality_scale[name] and s.by_quality_scale[name].weight_sum > 0 then
        chosen_scale = name
        chosen_sc = s.by_quality_scale[name]
        break
      end
    end
    if not chosen_sc then
      for name, sc in pairs(s.by_quality_scale) do
        if sc.weight_sum > 0 then
          chosen_scale, chosen_sc = name, sc
          break
        end
      end
    end
    s.dominant_quality_scale = chosen_scale
    s.quality_wsum_consistent = chosen_sc and chosen_sc.quality_wsum or 0
    s.quality_weight_consistent = chosen_sc and chosen_sc.weight_sum or 0
    s.avg_quality = chosen_sc and (chosen_sc.quality_wsum / chosen_sc.weight_sum) or nil
    s.completion_rate = w > 0 and (s.completed_wsum / w) or nil
    s.avg_tokens = w > 0 and (s.tokens_wsum / w) or nil
    s.avg_credits = s.credits_w > 0 and (s.credits_wsum / s.credits_w) or nil
    s.avg_duration_ms = w > 0 and (s.duration_wsum / w) or nil
    s.avg_retries = s.n_empirical > 0 and (s.retries_sum / s.n_empirical) or nil
    s.avg_consultations = s.n_empirical > 0 and (s.consultations_sum / s.n_empirical) or nil
    s.transition_rate = s.n_empirical > 0 and (s.transitions_sum / s.n_empirical) or nil
  end
  return stats
end

--- Measure stochastic repeatability / noise from same-model control reruns
--- paired with their parent 'actual' records.
---@param model_id string?
---@param opts {task_class:string?, role:string?}?
---@return {n_pairs:integer, mean_abs_delta:number?, max_abs_delta:number?}
function Ledger:control_variance(model_id, opts)
  opts = opts or {}
  local recs = self:list()
  local by_id = {}
  for _, r in ipairs(recs) do
    if r.id then
      by_id[r.id] = r
    end
  end
  local n, sum_d, max_d = 0, 0, 0
  for _, r in ipairs(recs) do
    if
      r.kind == 'control'
      and r.comparability ~= 'incomparable'
      and (not model_id or r.model_id == model_id)
      and (not opts.task_class or r.task_class == opts.task_class)
      and (not opts.role or r.role == opts.role)
    then
      local parent = r.parent_record_id and by_id[r.parent_record_id]
      if parent and tonumber(parent.quality) and tonumber(r.quality) then
        local d = math.abs(tonumber(r.quality) - tonumber(parent.quality))
        n = n + 1
        sum_d = sum_d + d
        if d > max_d then
          max_d = d
        end
      end
    end
  end
  return {
    n_pairs = n,
    mean_abs_delta = n > 0 and (sum_d / n) or nil,
    max_abs_delta = n > 0 and max_d or nil,
  }
end

--- Summarize cumulative evaluation overhead vs savings, strictly distinguishing:
---   1. expected_savings_*       (Method A post-hoc hypotheses — unverified, informational only)
---   2. counterfactual_savings_* (Method C branch counterfactuals — estimated if switched)
---   3. realized_savings_*       (actual adaptive routed runs vs baseline empirical avg)
---@return table
function Ledger:roi_summary()
  local recs = self:list()
  local eval_count = 0
  local eval_tokens = 0
  local eval_credits = 0
  local eval_credits_known = true
  local expected_savings_tokens = 0
  local counterfactual_savings_tokens = 0
  local counterfactual_savings_credits = 0
  local realized_savings_tokens = 0
  local realized_savings_credits = 0
  local improved_branches = 0
  local total_branches = 0

  local by_id = {}
  for _, r in ipairs(recs) do
    if r.id then
      by_id[r.id] = r
    end
  end

  for _, r in ipairs(recs) do
    if r.kind == 'estimate' then
      -- Expected (unverified hypothesis) savings from Method A — NEVER counted as realized ROI
      local parent = r.parent_record_id and by_id[r.parent_record_id]
      local p_tok = parent and parent.cost and (tonumber(parent.cost.tokens_billed_eq) or tonumber(parent.cost.tokens_total)) or 0
      if p_tok > 0 and tonumber(r.estimated_savings_ratio) and r.estimated_savings_ratio > 0 then
        expected_savings_tokens = expected_savings_tokens + p_tok * r.estimated_savings_ratio
      end
    elseif r.kind == 'partial' or r.kind == 'branch' or r.kind == 'control' then
      eval_count = eval_count + 1
      local c = r.cost or {}
      eval_tokens = eval_tokens + (tonumber(c.tokens_billed_eq) or tonumber(c.tokens_total) or 0)
      if tonumber(c.credits) then
        eval_credits = eval_credits + tonumber(c.credits)
      else
        eval_credits_known = false
      end
      if r.kind == 'branch' then
        total_branches = total_branches + 1
        if tonumber(r.savings_tokens) and r.savings_tokens > 0 then
          counterfactual_savings_tokens = counterfactual_savings_tokens + r.savings_tokens
          improved_branches = improved_branches + 1
        end
        if tonumber(r.savings_credits) and r.savings_credits > 0 then
          counterfactual_savings_credits = counterfactual_savings_credits + r.savings_credits
        end
      end
    elseif r.kind == 'actual' then
      -- Realized savings from actual adaptive routed tasks
      if tonumber(r.routed_savings_tokens) and r.routed_savings_tokens > 0 then
        realized_savings_tokens = realized_savings_tokens + r.routed_savings_tokens
      end
      if tonumber(r.routed_savings_credits) and r.routed_savings_credits > 0 then
        realized_savings_credits = realized_savings_credits + r.routed_savings_credits
      end
    end
  end

  local combined_empirical_tokens = realized_savings_tokens + counterfactual_savings_tokens
  local combined_empirical_credits = realized_savings_credits + counterfactual_savings_credits
  local net_realized_tokens = realized_savings_tokens - eval_tokens
  local net_tokens = combined_empirical_tokens - eval_tokens
  local net_credits = eval_credits_known and (combined_empirical_credits - eval_credits) or nil
  local net_realized_credits = eval_credits_known and (realized_savings_credits - eval_credits) or nil
  return {
    eval_count = eval_count,
    total_branches = total_branches,
    improved_branches = improved_branches,
    eval_tokens = eval_tokens,
    eval_credits = eval_credits_known and eval_credits or nil,
    expected_savings_tokens = expected_savings_tokens,
    counterfactual_savings_tokens = counterfactual_savings_tokens,
    counterfactual_savings_credits = eval_credits_known and counterfactual_savings_credits or nil,
    realized_savings_tokens = realized_savings_tokens,
    realized_savings_credits = eval_credits_known and realized_savings_credits or nil,
    combined_empirical_savings_tokens = combined_empirical_tokens,
    net_realized_tokens = net_realized_tokens,
    net_realized_credits = net_realized_credits,
    net_tokens = net_tokens,
    net_credits = net_credits,
    positive_roi = net_tokens >= 0,
    positive_realized_roi = net_realized_tokens >= 0,
  }
end

------------------------------------------------------------------------------
-- Versioned Routing Policy Store (supports /route policy, rollback, reset)
------------------------------------------------------------------------------

local function default_policy()
  return {
    version = 1,
    updated_at = M.clock(),
    rules = {}, -- optional learned/user overrides keyed by "role:task_class"
    roi_paused = false,
    roi_reason = nil,
    history = {}, -- stack of previous { version, updated_at, rules, roi_paused, roi_reason }
  }
end

---@return table
function Ledger:load_policy()
  local fd = io.open(self.policy_path, 'rb')
  if not fd then
    return default_policy()
  end
  local raw = fd:read('*a')
  fd:close()
  local ok, data = pcall(vim.json.decode, raw or '')
  if not ok or type(data) ~= 'table' then
    return default_policy()
  end
  data.version = tonumber(data.version) or 1
  data.rules = type(data.rules) == 'table' and data.rules or {}
  data.history = type(data.history) == 'table' and data.history or {}
  return data
end

---@param policy table
---@param reason string?
---@return table? saved, string? err
function Ledger:save_policy(policy, reason)
  local prev = self:load_policy()
  local next_p = vim.deepcopy(policy or default_policy())
  local hist = vim.deepcopy(prev.history or {})
  table.insert(hist, {
    version = prev.version,
    updated_at = prev.updated_at,
    rules = prev.rules,
    roi_paused = prev.roi_paused,
    roi_reason = prev.roi_reason,
    reason = reason,
  })
  while #hist > 20 do
    table.remove(hist, 1)
  end
  next_p.version = (tonumber(prev.version) or 1) + 1
  next_p.updated_at = M.clock()
  next_p.history = hist
  local ok_enc, encoded = pcall(vim.json.encode, next_p)
  if not ok_enc then
    return nil, tostring(encoded)
  end
  local ok, err = atomic_write(self.policy_path, encoded .. '\n')
  if not ok then
    return nil, err
  end
  return next_p
end

--- Roll back to the previous policy version.
---@return table? restored, string? err
function Ledger:rollback_policy()
  local cur = self:load_policy()
  local hist = cur.history or {}
  if #hist == 0 then
    return nil, 'no previous routing policy snapshot to roll back to'
  end
  local prev = table.remove(hist)
  local restored = {
    version = prev.version or math.max(1, (cur.version or 1) - 1),
    updated_at = M.clock(),
    rules = prev.rules or {},
    roi_paused = prev.roi_paused == true,
    roi_reason = prev.roi_reason,
    history = hist,
  }
  local ok_enc, encoded = pcall(vim.json.encode, restored)
  if not ok_enc then
    return nil, tostring(encoded)
  end
  local ok, err = atomic_write(self.policy_path, encoded .. '\n')
  if not ok then
    return nil, err
  end
  return restored
end

--- Per-runtime empirical statistics grouped by `runtime_id` (or `runtime_id|model_id|task_class`
--- when `opts.granular == true`). Strictly preserves `billing_unit` separation — NEVER sums
--- incompatible billing units (e.g. `copilot_credits` vs `openai_subscription` vs `google_antigravity`).
---@param filter {task_class:string?, runtime_id:string?, granular:boolean?}?
---@return table<string, table>
function Ledger:runtime_stats(filter)
  filter = filter or {}
  local recs = self:list({ task_class = filter.task_class })
  local stats = {}
  for _, r in ipairs(recs) do
    local rid = r.runtime_id or 'native'
    if not filter.runtime_id or filter.runtime_id == rid then
      local key = filter.granular and string.format('%s|%s|%s', rid, tostring(r.model_id or '-'), tostring(r.task_class or 'general')) or rid
      local s = stats[key]
      if not s then
        s = {
          key = key,
          runtime_id = rid,
          model_id = filter.granular and r.model_id or nil,
          task_class = filter.granular and r.task_class or nil,
          billing_unit = r.billing_unit or (rid == 'native' and 'copilot_credits' or 'external_unknown'),
          billing_units_seen = {},
          n_total = 0,
          n_empirical = 0,
          n_completed = 0,
          q_sum = 0,
          q_n = 0,
          dur_sum = 0,
          dur_n = 0,
          tokens_sum = 0,
          tokens_n = 0,
          credits_sum = 0,
          credits_n = 0,
        }
        stats[key] = s
      end
      s.billing_units_seen[r.billing_unit or s.billing_unit] = true
      s.n_total = s.n_total + 1
      local is_emp = (r.kind == 'actual' or r.kind == 'branch') and r.empirical ~= false and r.non_model_failure ~= true
      if is_emp then
        s.n_empirical = s.n_empirical + 1
        if r.outcome == 'completed' then
          s.n_completed = s.n_completed + 1
        end
        if tonumber(r.quality) then
          s.q_sum = s.q_sum + tonumber(r.quality)
          s.q_n = s.q_n + 1
        end
        local c = r.cost or {}
        if tonumber(c.duration_ms) then
          s.dur_sum = s.dur_sum + tonumber(c.duration_ms)
          s.dur_n = s.dur_n + 1
        end
        if tonumber(c.tokens_billed_eq) and tonumber(c.tokens_billed_eq) > 0 then
          s.tokens_sum = s.tokens_sum + tonumber(c.tokens_billed_eq)
          s.tokens_n = s.tokens_n + 1
        end
        -- Only aggregate credits within the native copilot_credits unit when complete
        if (r.billing_unit or s.billing_unit) == 'copilot_credits' and tonumber(c.credits) and not c.cost_incomplete then
          s.credits_sum = s.credits_sum + tonumber(c.credits)
          s.credits_n = s.credits_n + 1
        end
      end
    end
  end
  for _, s in pairs(stats) do
    s.avg_quality = s.q_n > 0 and (s.q_sum / s.q_n) or nil
    s.completion_rate = s.n_empirical > 0 and (s.n_completed / s.n_empirical) or nil
    s.avg_duration_ms = s.dur_n > 0 and (s.dur_sum / s.dur_n) or nil
    s.avg_tokens = s.tokens_n > 0 and (s.tokens_sum / s.tokens_n) or nil
    s.avg_credits = s.credits_n > 0 and (s.credits_sum / s.credits_n) or nil
    local units = vim.tbl_keys(s.billing_units_seen)
    table.sort(units)
    s.billing_units = units
    s.q_sum, s.q_n, s.dur_sum, s.dur_n, s.tokens_sum, s.tokens_n, s.credits_sum, s.credits_n, s.billing_units_seen = nil, nil, nil, nil, nil, nil, nil, nil, nil
  end
  return stats
end

--- Reset policy to clean defaults (keeps one snapshot in history so reset itself can be rolled back).
---@return table? reset_p, string? err
function Ledger:reset_policy()
  local fresh = default_policy()
  return self:save_policy(fresh, 'reset')
end

------------------------------------------------------------------------------
-- Human-readable Markdown reports (0 LLM calls)
------------------------------------------------------------------------------

---@param opts {task_class:string?, role:string?}?
---@return string
function Ledger:format_models_report(opts)
  local stats = self:model_stats(opts)
  local keys = vim.tbl_keys(stats)
  table.sort(keys)
  if #keys == 0 then
    return 'No routing performance records yet. Enable `/route mode observe` (or higher) and run tasks.'
  end
  local lines = {
    '### Model Performance Ledger (Empirical vs Partial/Estimate)',
    '',
    '| Model | Family | Actual | Branch | Partial | Avg Q | Done% | Avg Billed Tok | Avg Credits | Avg Mult | Avg Retries |',
    '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|',
  }
  for _, k in ipairs(keys) do
    local s = stats[k]
    table.insert(
      lines,
      string.format(
        '| %s | %s | %d | %d | %d | %s | %s | %s | %s | %s | %s |',
        s.model_id,
        s.family,
        s.n_actual,
        s.n_branch,
        s.n_partial,
        s.avg_quality and string.format('%.2f', s.avg_quality) or 'n/a',
        s.completion_rate and string.format('%d%%', math.floor(s.completion_rate * 100 + 0.5)) or 'n/a',
        s.avg_tokens and Usage.k(math.floor(s.avg_tokens + 0.5)) or 'n/a',
        s.avg_credits and string.format('%.2f', s.avg_credits) or 'n/a',
        s.avg_multiplier_units and string.format('%.2f', s.avg_multiplier_units) or 'n/a',
        s.avg_retries and string.format('%.1f', s.avg_retries) or 'n/a'
      )
    )
  end
  local estats = self:execution_stats({ profiles_only = true, task_class = opts and opts.task_class or nil })
  local ekeys = vim.tbl_keys(estats)
  table.sort(ekeys)
  if #ekeys > 0 then
    table.insert(lines, '')
    table.insert(lines, '### Execution Profile Performance (Separated by Topology & Roles)')
    table.insert(lines, '')
    table.insert(lines, '| Execution Profile | Topology | Actual | Branch | Avg Q | Done% | Avg Credits | Avg Billed Tok | Avg Consults |')
    table.insert(lines, '|---|---|---:|---:|---:|---:|---:|---:|---:|')
    for _, pid in ipairs(ekeys) do
      local s = estats[pid]
      table.insert(
        lines,
        string.format(
          '| %s | %s | %d | %d | %s | %s | %s | %s | %s |',
          s.label or s.profile_id,
          s.topology or '-',
          s.n_actual,
          s.n_branch,
          s.avg_quality and string.format('%.2f', s.avg_quality) or 'n/a',
          s.completion_rate and string.format('%d%%', math.floor(s.completion_rate * 100 + 0.5)) or 'n/a',
          s.avg_credits and string.format('%.2f', s.avg_credits) or 'n/a',
          s.avg_tokens and Usage.k(math.floor(s.avg_tokens + 0.5)) or 'n/a',
          s.avg_consultations and string.format('%.1f', s.avg_consultations) or 'n/a'
        )
      )
    end
  end
  local rstats = self:runtime_stats({ task_class = opts and opts.task_class or nil })
  local rkeys = vim.tbl_keys(rstats)
  table.sort(rkeys)
  local has_external_rt = false
  for _, rk in ipairs(rkeys) do
    if rk ~= 'native' then
      has_external_rt = true
      break
    end
  end
  if has_external_rt then
    table.insert(lines, '')
    table.insert(lines, '### Runtime Performance (Billing Units Strictly Separated)')
    table.insert(lines, '')
    table.insert(lines, '| Runtime | Billing Unit | Runs | Avg Q | Done% | Avg Duration | Avg Credits (native only) |')
    table.insert(lines, '|---|---|---:|---:|---:|---:|---:|')
    for _, rk in ipairs(rkeys) do
      local rs = rstats[rk]
      table.insert(lines, string.format(
        '| %s | %s | %d | %s | %s | %s | %s |',
        rs.runtime_id,
        rs.billing_unit,
        rs.n_empirical,
        rs.avg_quality and string.format('%.2f', rs.avg_quality) or 'n/a',
        rs.completion_rate and string.format('%d%%', math.floor(rs.completion_rate * 100 + 0.5)) or 'n/a',
        rs.avg_duration_ms and string.format('%.1fs', rs.avg_duration_ms / 1000) or 'n/a',
        rs.avg_credits and string.format('%.2f', rs.avg_credits) or 'n/a (non-credit unit)'
      ))
    end
  end
  return table.concat(lines, '\n')
end

return M
