--- Token usage accounting (per task, per session) and monetary credit estimate.
---
--- CopilotChat itself only returns `total_tokens`; the adapter additionally
--- reads the token breakdown the API reports (input / cached input / cache
--- write / output / reasoning) when present. Copilot bills tokens in AI credits
--- (1 credit = $0.01) at per-model prices per 1M tokens. All credit estimates
--- flow through the single `coagent.agent.pricing` engine (`usage.rates` takes
--- precedence over the local official GitHub Copilot pricing table). Exact
--- billing numbers: GitHub's billing page (`:CoagentUsage billing`).
local Pricing = require('coagent.agent.pricing')

local M = {}

M.MAX_REQUEST_RECORDS = 256

-- token breakdown fields summed per model / role / total
M.FIELDS = { 'input_tokens', 'cached_tokens', 'cache_write_tokens', 'output_tokens', 'reasoning_tokens' }

---@param dst table
---@param u table? normalized usage of one response
local function add_breakdown(dst, u)
  if type(u) ~= 'table' or not (tonumber(u.input_tokens) or tonumber(u.output_tokens)) then
    return
  end
  dst.detailed = (dst.detailed or 0) + 1
  dst.detailed_tokens = (dst.detailed_tokens or 0) + (tonumber(u.total_tokens) or ((tonumber(u.input_tokens) or 0) + (tonumber(u.output_tokens) or 0)))
  for _, f in ipairs(M.FIELDS) do
    local v = tonumber(u[f])
    if not v and f == 'reasoning_tokens' then
      v = tonumber(u.thought_tokens)
    end
    if v then
      dst[f] = (dst[f] or 0) + v
    end
  end
  if u.cached_tokens ~= nil then
    dst.cache_reported = (dst.cache_reported or 0) + 1
  end
end

M.BILLING_URL = 'https://github.com/settings/billing'

---@class Coagent.UsageAcc
---@field requests integer
---@field tokens integer
---@field models table<string, {requests:integer, tokens:integer, resolved:string?}>
---@field roles table<string, {requests:integer, tokens:integer}>?

---@return Coagent.UsageAcc
function M.new()
  return { requests = 0, tokens = 0, models = {}, roles = {} }
end

--- Total tokens recorded in `acc`.
---@param acc table?
---@return number
function M.tokens(acc)
  return (type(acc) == 'table' and tonumber(acc.tokens)) or 0
end

--- Losslessly merge `src` UsageAcc into `dst` (preserving models, roles,
--- missing/partial request counters, and tier_buckets).
---@param dst table
---@param src table?
---@return table dst
function M.merge(dst, src)
  if type(dst) ~= 'table' or type(src) ~= 'table' then
    return dst
  end
  dst.requests = (tonumber(dst.requests) or 0) + (tonumber(src.requests) or 0)
  dst.tokens = (tonumber(dst.tokens) or 0) + (tonumber(src.tokens) or 0)
  dst.missing_usage_requests = (tonumber(dst.missing_usage_requests) or 0) + (tonumber(src.missing_usage_requests) or 0)
  dst.partial_breakdown_requests = (tonumber(dst.partial_breakdown_requests) or 0) + (tonumber(src.partial_breakdown_requests) or 0)
  dst.external_requests = (tonumber(dst.external_requests) or 0) + (tonumber(src.external_requests) or 0)
  dst.external_tokens = (tonumber(dst.external_tokens) or 0) + (tonumber(src.external_tokens) or 0)
  if type(src.by_runtime) == 'table' then
    dst.by_runtime = dst.by_runtime or {}
    for rt_id, sr in pairs(src.by_runtime) do
      local dr = dst.by_runtime[rt_id]
      if not dr then
        dst.by_runtime[rt_id] = vim.deepcopy(sr)
      else
        for _, f in ipairs({ 'requests', 'tokens', 'input_tokens', 'output_tokens', 'cached_tokens', 'cache_write_tokens', 'reasoning_tokens', 'missing_usage_requests' }) do
          if sr[f] then
            dr[f] = (tonumber(dr[f]) or 0) + (tonumber(sr[f]) or 0)
          end
        end
        if sr.cache_accounting and not dr.cache_accounting then
          dr.cache_accounting = sr.cache_accounting
        end
        dr.models = dr.models or {}
        for mk, mv in pairs(sr.models or {}) do
          dr.models[mk] = (tonumber(dr.models[mk]) or 0) + (tonumber(mv) or 0)
        end
      end
    end
  end
  dst.models = dst.models or {}
  for k, sm in pairs(src.models or {}) do
    local dm = dst.models[k]
    if not dm then
      dst.models[k] = vim.deepcopy(sm)
    else
      for _, f in ipairs({ 'requests', 'tokens', 'input', 'cached', 'cache_write', 'output', 'reasoning', 'missing_usage_requests', 'partial_breakdown_requests' }) do
        if sm[f] then
          dm[f] = (tonumber(dm[f]) or 0) + (tonumber(sm[f]) or 0)
        end
      end
    end
  end
  dst.roles = dst.roles or {}
  for r, sr in pairs(src.roles or {}) do
    local dr = dst.roles[r]
    if not dr then
      dst.roles[r] = vim.deepcopy(sr)
    else
      for _, f in ipairs({ 'requests', 'tokens', 'input', 'cached', 'cache_write', 'output', 'reasoning' }) do
        if sr[f] then
          dr[f] = (tonumber(dr[f]) or 0) + (tonumber(sr[f]) or 0)
        end
      end
    end
  end
  if type(src.tier_buckets) == 'table' then
    dst.tier_buckets = dst.tier_buckets or {}
    for bkey, sb in pairs(src.tier_buckets) do
      local db = dst.tier_buckets[bkey]
      if not db then
        dst.tier_buckets[bkey] = vim.deepcopy(sb)
      else
        for _, f in ipairs({
          'requests', 'detailed_requests', 'partial_breakdown_requests',
          'input_tokens', 'cached_tokens', 'cache_write_tokens',
          'output_tokens', 'reasoning_tokens', 'total_tokens', 'detailed_tokens',
        }) do
          db[f] = (tonumber(db[f]) or 0) + (tonumber(sb[f]) or 0)
        end
        if sb.min_input_tokens and (not db.min_input_tokens or sb.min_input_tokens < db.min_input_tokens) then
          db.min_input_tokens = sb.min_input_tokens
        end
        if sb.max_input_tokens and (not db.max_input_tokens or sb.max_input_tokens > db.max_input_tokens) then
          db.max_input_tokens = sb.max_input_tokens
        end
      end
    end
  end
  return dst
end

--- Record one usage-bearing request into `acc.tier_buckets`.
---@param acc table
---@param key string
---@param resolved_id string?
---@param canon_role string?
---@param inp_tok number?
---@param cached_tok number?
---@param write_tok number?
---@param out_tok number?
---@param reason_tok number?
---@param tokens number
---@param opts {rates:table?, use_catalog:boolean?}?
---@return boolean partial_breakdown
local function add_request_to_buckets(acc, key, resolved_id, canon_role, inp_tok, cached_tok, write_tok, out_tok, reason_tok, tokens, opts)
  local rates = opts and opts.rates or nil
  local use_cat = not opts or opts.use_catalog ~= false
  local thresh = Pricing.active_threshold(key, rates, resolved_id, { use_catalog = use_cat })
  local tier = (thresh and inp_tok and inp_tok > thresh) and 'long_context' or 'default'
  acc.tier_buckets = acc.tier_buckets or {}
  local bkey = table.concat({ key, tostring(resolved_id or ''), tostring(canon_role or 'builder'), tostring(thresh or 0), tier }, '|')
  local b = acc.tier_buckets[bkey]
  if not b then
    b = {
      model_id = key,
      resolved_model_id = resolved_id,
      role = canon_role or 'builder',
      pricing_tier = tier,
      tier_threshold = thresh,
      requests = 0,
      detailed_requests = 0,
      partial_breakdown_requests = 0,
      input_tokens = 0,
      cached_tokens = 0,
      cache_write_tokens = 0,
      output_tokens = 0,
      reasoning_tokens = 0,
      total_tokens = 0,
      detailed_tokens = 0,
      min_input_tokens = nil,
      max_input_tokens = nil,
    }
    acc.tier_buckets[bkey] = b
  end
  b.requests = b.requests + 1
  b.total_tokens = b.total_tokens + tokens
  local is_partial = false
  if inp_tok ~= nil and out_tok ~= nil then
    b.detailed_requests = b.detailed_requests + 1
    b.detailed_tokens = b.detailed_tokens + tokens
    b.input_tokens = b.input_tokens + inp_tok
    b.cached_tokens = b.cached_tokens + (cached_tok or 0)
    b.cache_write_tokens = b.cache_write_tokens + (write_tok or 0)
    b.output_tokens = b.output_tokens + out_tok
    b.reasoning_tokens = b.reasoning_tokens + (reason_tok or 0)
  elseif inp_tok ~= nil or out_tok ~= nil then
    b.detailed_requests = b.detailed_requests + 1
    b.partial_breakdown_requests = b.partial_breakdown_requests + 1
    b.detailed_tokens = b.detailed_tokens + ((inp_tok or 0) + (out_tok or 0))
    b.input_tokens = b.input_tokens + (inp_tok or 0)
    b.cached_tokens = b.cached_tokens + (cached_tok or 0)
    b.cache_write_tokens = b.cache_write_tokens + (write_tok or 0)
    b.output_tokens = b.output_tokens + (out_tok or 0)
    b.reasoning_tokens = b.reasoning_tokens + (reason_tok or 0)
    is_partial = true
  else
    b.partial_breakdown_requests = b.partial_breakdown_requests + 1
    is_partial = true
  end
  if inp_tok ~= nil then
    b.min_input_tokens = b.min_input_tokens and math.min(b.min_input_tokens, inp_tok) or inp_tok
    b.max_input_tokens = b.max_input_tokens and math.max(b.max_input_tokens, inp_tok) or inp_tok
  end
  return is_partial
end

--- Migrate a legacy `UsageAcc` (without `tier_buckets`, e.g., restored from an
--- older session file) into `tier_buckets` safely and idempotently before any
--- new requests are added:
---   1. If `acc.tier_buckets` already exists and is non-empty, normalizes array
---      form to keyed map form if needed and returns without modifying totals.
---   2. If complete `acc.request_records` exist (not truncated, count and token
---      sums match prior totals), rebuilds exact per-request `tier_buckets`.
---   3. Otherwise, preserves all historical usage from `acc.models` in clearly
---      tagged `legacy_aggregate = true` buckets (disjoint keys from new live
---      buckets so no double counting occurs, while flagging approximate tier
---      precision honestly).
---@param acc Coagent.UsageAcc?
---@param opts {rates:table?, use_catalog:boolean?}?
---@return Coagent.UsageAcc?
function M.migrate(acc, opts)
  if type(acc) ~= 'table' then
    return acc
  end

  -- Normalize array-encoded tier_buckets (if ever deserialized as a list) into
  -- a deterministic string-keyed map so repeated save/load + add never duplicates.
  if type(acc.tier_buckets) == 'table' and next(acc.tier_buckets) ~= nil then
    if #acc.tier_buckets > 0 and acc.tier_buckets[1] ~= nil then
      local map = {}
      for idx, b in ipairs(acc.tier_buckets) do
        if type(b) == 'table' then
          local k = b.legacy_aggregate
              and table.concat({ 'legacy', tostring(b.model_id or '?'), tostring(b.resolved_model_id or ''), tostring(idx) }, '|')
            or table.concat({
              tostring(b.model_id or '?'),
              tostring(b.resolved_model_id or ''),
              tostring(b.role or 'builder'),
              tostring(b.tier_threshold or 0),
              tostring(b.pricing_tier or 'default'),
            }, '|')
          map[k] = b
        end
      end
      acc.tier_buckets = map
    end
    return acc
  end

  local prior_reqs = tonumber(acc.requests) or 0
  local has_models = type(acc.models) == 'table' and next(acc.models) ~= nil
  if prior_reqs == 0 and not has_models then
    return acc
  end
  if prior_reqs == 0 and has_models then
    for _, m in pairs(acc.models) do
      prior_reqs = prior_reqs + (tonumber(m.requests) or 0)
    end
  end

  local missing = tonumber(acc.missing_usage_requests) or 0
  if missing == 0 and type(acc.missing_usage_models) == 'table' then
    for _, cnt in pairs(acc.missing_usage_models) do
      missing = missing + (tonumber(cnt) or 0)
    end
  end
  local expected_usage_reqs = math.max(0, prior_reqs - missing)
  if expected_usage_reqs == 0 and (tonumber(acc.tokens) or 0) == 0 then
    return acc
  end

  -- Path A: Complete, untruncated `request_records` -> exact bucket rebuild
  local reqs = type(acc.request_records) == 'table' and acc.request_records or nil
  local reqs_usable = false
  if reqs and #reqs > 0 and acc.request_records_truncated ~= true and #reqs == expected_usage_reqs then
    local sum_tok = 0
    local per_model_reqs, per_model_tok = {}, {}
    for _, r in ipairs(reqs) do
      local rt = tonumber(r.total_tokens) or ((tonumber(r.input_tokens) or 0) + (tonumber(r.output_tokens) or 0))
      sum_tok = sum_tok + rt
      local mk = tostring(r.model or r.resolved or '?')
      per_model_reqs[mk] = (per_model_reqs[mk] or 0) + 1
      per_model_tok[mk] = (per_model_tok[mk] or 0) + rt
    end
    local tok_match = (tonumber(acc.tokens) == nil) or (sum_tok == tonumber(acc.tokens))
    local models_match = true
    if has_models then
      for mname, m in pairs(acc.models) do
        local mm = (acc.missing_usage_models and tonumber(acc.missing_usage_models[mname])) or tonumber(m.missing_usage_requests) or 0
        local exp_mr = math.max(0, (tonumber(m.requests) or 0) - mm)
        local exp_mt = tonumber(m.tokens) or 0
        if (exp_mr > 0 or exp_mt > 0) and ((per_model_reqs[mname] or 0) ~= exp_mr or (per_model_tok[mname] or 0) ~= exp_mt) then
          models_match = false
          break
        end
      end
    end
    reqs_usable = tok_match and models_match
  end

  if reqs_usable then
    acc.tier_buckets = {}
    local partial_cnt = 0
    for _, r in ipairs(reqs) do
      local mk = tostring(r.model or r.resolved or '?')
      local inp = tonumber(r.input_tokens)
      local out = tonumber(r.output_tokens)
      local tot = tonumber(r.total_tokens) or ((inp or 0) + (out or 0))
      if add_request_to_buckets(acc, mk, r.resolved, r.role or 'builder', inp, tonumber(r.cached_tokens), tonumber(r.cache_write_tokens), out, tonumber(r.reasoning_tokens), tot, opts) then
        partial_cnt = partial_cnt + 1
      end
    end
    if partial_cnt > 0 and (tonumber(acc.partial_breakdown_requests) or 0) == 0 then
      acc.partial_breakdown_requests = partial_cnt
    end
    return acc
  end

  -- Path B: Truncated or absent `request_records` -> preserve full historical
  -- totals from `acc.models` in disjoint `legacy_aggregate = true` buckets so
  -- NO past usage is dropped and NO double counting occurs on future adds,
  -- while explicitly marking that exact per-request tiers cannot be verified.
  acc.request_records_truncated = true
  acc.legacy_migrated_aggregate = true
  acc.tier_buckets = {}

  -- Determine single role if unambiguous from acc.roles
  local single_role = 'legacy_migrated'
  local role_src = (type(acc.execution_roles) == 'table' and next(acc.execution_roles) ~= nil) and acc.execution_roles or (acc.roles or {})
  local rnames = vim.tbl_keys(role_src)
  if #rnames == 1 then
    single_role = rnames[1]
  end

  if has_models then
    local mnames = vim.tbl_keys(acc.models)
    table.sort(mnames)
    for _, mname in ipairs(mnames) do
      local m = acc.models[mname]
      local m_miss = (acc.missing_usage_models and tonumber(acc.missing_usage_models[mname])) or tonumber(m.missing_usage_requests) or 0
      local m_reqs = math.max(0, (tonumber(m.requests) or 0) - m_miss)
      local m_tok = tonumber(m.tokens) or ((tonumber(m.input_tokens) or 0) + (tonumber(m.output_tokens) or 0))
      if m_reqs > 0 or m_tok > 0 then
        local has_in = tonumber(m.input_tokens) ~= nil
        local has_out = tonumber(m.output_tokens) ~= nil
        local m_det_reqs = tonumber(m.detailed) or ((has_in or has_out) and m_reqs or 0)
        local m_det_tok = tonumber(m.detailed_tokens)
        if m_det_tok == nil then
          m_det_tok = (has_in or has_out) and ((tonumber(m.input_tokens) or 0) + (tonumber(m.output_tokens) or 0)) or 0
        end
        local m_partial = math.max(0, m_reqs - m_det_reqs)
        if (has_in ~= has_out) and m_det_reqs > 0 then
          m_partial = m_reqs
        end
        local lkey = table.concat({ 'legacy', mname, tostring(m.resolved or '') }, '|')
        acc.tier_buckets[lkey] = {
          model_id = mname,
          resolved_model_id = m.resolved,
          role = single_role,
          pricing_tier = 'default',
          tier_threshold = nil,
          legacy_aggregate = true,
          requests = m_reqs,
          detailed_requests = m_det_reqs,
          partial_breakdown_requests = m_partial,
          input_tokens = tonumber(m.input_tokens) or 0,
          cached_tokens = tonumber(m.cached_tokens) or 0,
          cache_write_tokens = tonumber(m.cache_write_tokens) or 0,
          output_tokens = tonumber(m.output_tokens) or 0,
          reasoning_tokens = tonumber(m.reasoning_tokens) or 0,
          total_tokens = m_tok,
          detailed_tokens = m_det_tok,
          min_input_tokens = nil,
          max_input_tokens = nil,
        }
      end
    end
  end
  return acc
end

--- Count one request.
---@param acc Coagent.UsageAcc
---@param role string
---@param model string requested model id
---@param res table? backend response ({usage = {total_tokens}, model, runtime_id?})
---@param exec_role string? optional canonical execution role (lead|builder|worker|consultation|advisor|director|critic|supervisor|routing_evaluation)
---@param opts {rates:table?, use_catalog:boolean?, runtime_id:string?, billing_unit:string?}?
function M.add(acc, role, model, res, exec_role, opts)
  -- Migrate legacy `UsageAcc` (loaded from older sessions without `tier_buckets`)
  -- BEFORE adding the new request so prior usage is never dropped or double-counted.
  M.migrate(acc, opts)

  local rt_id = (opts and opts.runtime_id) or (type(res) == 'table' and res.runtime_id) or 'native'
  local is_external = (rt_id ~= nil and rt_id ~= 'native')
  local u = res and res.usage or nil
  local inp_tok = u and tonumber(u.input_tokens) or nil
  local out_tok = u and tonumber(u.output_tokens) or nil
  local cached_tok = u and tonumber(u.cached_tokens) or nil
  local write_tok = u and tonumber(u.cache_write_tokens) or nil
  local reason_tok = u and tonumber(u.reasoning_tokens or u.thought_tokens) or nil
  local has_usage = type(u) == 'table' and (tonumber(u.total_tokens) ~= nil or inp_tok ~= nil or out_tok ~= nil)
  local tokens = (u and tonumber(u.total_tokens)) or 0
  if tokens == 0 and (inp_tok or out_tok) then
    tokens = (inp_tok or 0) + (out_tok or 0)
  end
  acc.requests = acc.requests + 1
  acc.tokens = acc.tokens + tokens
  local key = tostring(model or (res and res.model) or (is_external and rt_id) or '?')
  local resolved_id = res and res.model or nil
  local canon_role = exec_role or role

  -- Track per-runtime usage strictly separated by billing_unit so external
  -- runtime tokens (Codex, Antigravity) are NEVER priced as Copilot credits!
  acc.by_runtime = acc.by_runtime or {}
  local ok_rt, Runtime = pcall(require, 'coagent.runtime')
  local bu = (opts and opts.billing_unit)
    or (type(res) == 'table' and res.billing_unit)
    or (ok_rt and Runtime.BILLING_UNITS and Runtime.BILLING_UNITS[rt_id])
    or (is_external and 'unknown' or 'copilot_credits')
  local br = acc.by_runtime[rt_id] or {
    runtime = rt_id,
    billing_unit = bu,
    cache_accounting = (u and u.cache_accounting) or (rt_id == 'antigravity' and 'exclusive' or 'inclusive'),
    requests = 0,
    tokens = 0,
    input_tokens = 0,
    output_tokens = 0,
    cached_tokens = 0,
    cache_write_tokens = 0,
    reasoning_tokens = 0,
    missing_usage_requests = 0,
    models = {},
  }
  acc.by_runtime[rt_id] = br
  if u and u.cache_accounting and not br.cache_accounting then
    br.cache_accounting = u.cache_accounting
  end
  br.requests = br.requests + 1
  br.tokens = br.tokens + tokens
  br.input_tokens = br.input_tokens + (inp_tok or 0)
  br.output_tokens = br.output_tokens + (out_tok or 0)
  br.cached_tokens = br.cached_tokens + (cached_tok or 0)
  br.cache_write_tokens = (br.cache_write_tokens or 0) + (write_tok or 0)
  br.reasoning_tokens = (br.reasoning_tokens or 0) + (reason_tok or 0)
  if not has_usage then
    br.missing_usage_requests = br.missing_usage_requests + 1
  end
  br.models[resolved_id or key] = (br.models[resolved_id or key] or 0) + 1

  if is_external then
    acc.external_requests = (acc.external_requests or 0) + 1
    acc.external_tokens = (acc.external_tokens or 0) + tokens
    if not has_usage then
      acc.missing_usage_requests = (acc.missing_usage_requests or 0) + 1
    end
    add_breakdown(acc, u)
  else
    acc.models = acc.models or {}
    local m = acc.models[key] or { requests = 0, tokens = 0 }
    acc.models[key] = m
    m.requests = m.requests + 1
    m.tokens = m.tokens + tokens
    if not has_usage then
      acc.missing_usage_requests = (acc.missing_usage_requests or 0) + 1
      acc.missing_usage_models = acc.missing_usage_models or {}
      acc.missing_usage_models[key] = (acc.missing_usage_models[key] or 0) + 1
    else
      -- 1. Lossless tier-bucket aggregation: every single request is reflected
      --    here regardless of history caps, preserving per-request long-context
      --    tier classification and min/max input bounds for threshold checks.
      if add_request_to_buckets(acc, key, resolved_id, canon_role, inp_tok, cached_tok, write_tok, out_tok, reason_tok, tokens, opts) then
        acc.partial_breakdown_requests = (acc.partial_breakdown_requests or 0) + 1
      end

      -- 2. Bounded per-request detail log (allows exact re-evaluation even if
      --    long-context thresholds change while under MAX_REQUEST_RECORDS).
      acc.request_records = acc.request_records or {}
      if not acc.request_records_truncated and #acc.request_records < M.MAX_REQUEST_RECORDS then
        table.insert(acc.request_records, {
          model = key,
          resolved = resolved_id,
          role = canon_role,
          input_tokens = inp_tok,
          cached_tokens = cached_tok,
          cache_write_tokens = write_tok,
          output_tokens = out_tok,
          reasoning_tokens = reason_tok,
          total_tokens = tokens,
        })
      else
        acc.request_records_truncated = true
      end
    end
    add_breakdown(m, u)
    add_breakdown(acc, u)
    if res and res.model and res.model ~= key then
      m.resolved = res.model
    end
    if res and res.effort then
      m.efforts = m.efforts or {}
      m.efforts[res.effort] = (m.efforts[res.effort] or 0) + 1
    end
  end
  acc.roles = acc.roles or {}
  local r = acc.roles[role] or { requests = 0, tokens = 0 }
  acc.roles[role] = r
  r.requests = r.requests + 1
  r.tokens = r.tokens + tokens
  if exec_role then
    acc.execution_roles = acc.execution_roles or {}
    local er = acc.execution_roles[exec_role] or { requests = 0, tokens = 0, models = {} }
    acc.execution_roles[exec_role] = er
    er.requests = er.requests + 1
    er.tokens = er.tokens + tokens
    er.models[key] = (er.models[key] or 0) + 1
  end
end

--- Tokens counted against a budget.
---   'billed_equivalent' (default): uncached input + cache writes + output +
---   0.1 x cached input (cached input costs about a tenth); requests without a
---   breakdown count with their total tokens.
---   'total': all tokens.
---@param acc table? accumulator (task / session usage)
---@param mode string?
---@return number
function M.budget_tokens(acc, mode)
  if not acc then
    return 0
  end
  local total = tonumber(acc.tokens) or 0
  if mode == 'total' or not tonumber(acc.input_tokens) then
    return total
  end
  local cached = acc.cached_tokens or 0
  local write = acc.cache_write_tokens or 0
  local fresh = math.max(0, (acc.input_tokens or 0) - cached - write)
  local detailed = fresh + write + (acc.output_tokens or 0) + 0.1 * cached
  local rest = math.max(0, total - (acc.detailed_tokens or 0))
  return detailed + rest
end

--- Quotas worth showing: drops the ones named in `usage.hide_quotas` (by
--- default the legacy "Premium requests", which does not describe token
--- billing) and Completions (unlimited on paid plans).
---@param quotas table[]?
---@param hide string[]?
---@return table[]
function M.visible_quotas(quotas, hide)
  local skip = { Completions = true }
  for _, name in ipairs(hide or {}) do
    skip[name] = true
  end
  return vim.tbl_filter(function(q)
    return not skip[q.name]
  end, quotas or {})
end

--- "; effort high x3, low x1" (empty without efforts).
---@param efforts table<string, integer>?
---@param prefix string
---@return string
function M.efforts_text(efforts, prefix)
  if type(efforts) ~= 'table' or next(efforts) == nil then
    return ''
  end
  local parts = {}
  for e, n in pairs(efforts) do
    table.insert(parts, e .. ' x' .. n)
  end
  table.sort(parts)
  return prefix .. table.concat(parts, ', ')
end

--- Compact token count: 950, 4.2k, 48k, 1.3M.
---@param n integer
---@return string
function M.k(n)
  n = n or 0
  if n < 1000 then
    return tostring(n)
  elseif n < 10000 then
    return string.format('%.1fk', n / 1000)
  elseif n < 1000000 then
    return string.format('%dk', math.floor(n / 1000 + 0.5))
  end
  return string.format('%.1fM', n / 1000000)
end

--- Rate entry for a model: the resolved model (what actually ran) first, then
--- the requested id, then `default`.
---@return table|number?
function M.rate_for(rates, name, resolved)
  if type(rates) ~= 'table' then
    return nil
  end
  return (resolved and rates[resolved]) or rates[name] or rates.default
end

--- Estimate credits for a single model entry from `acc.models[name]` via the
--- unified `Pricing` engine (`usage.rates` > built-in official pricing table).
---@param m table
---@param name string
---@param rates table?
---@param opts {use_catalog:boolean?}?
---@return number? credits, boolean rough
function M.estimate_model(m, name, rates, opts)
  if type(m) ~= 'table' then
    return nil, false
  end
  local use_catalog = not (opts and opts.use_catalog == false)
  local est = Pricing.estimate_usage({
    requests = m.requests or 1,
    tokens = m.tokens or 0,
    models = { [name] = m },
  }, rates, { use_catalog = use_catalog })
  return est.credits, est.rough == true
end

--- Estimated credits via the unified `Pricing` engine (1 credit = $0.01).
--- User `usage.rates` always takes precedence over the built-in official
--- GitHub Copilot pricing table (`opts.use_catalog ~= false` by default).
--- Evaluates per-request long-context pricing tiers and lossless `tier_buckets`
--- so long tasks never undercount past the 256-request detail buffer.
---@param acc Coagent.UsageAcc?
---@param rates table?
---@param opts {use_catalog:boolean?}?
---@return number? credits nil when no rates apply
---@return integer unpriced tokens of models without a rate (and no default)
---@return boolean rough some tokens were priced without a complete breakdown
---@return table? detail full Pricing.estimate_usage result
function M.estimate(acc, rates, opts)
  if type(acc) ~= 'table' then
    return nil, 0, false, nil
  end
  local ext_reqs = tonumber(acc.external_requests) or 0
  local ext_toks = tonumber(acc.external_tokens) or 0
  local has_native_models = type(acc.models) == 'table' and next(acc.models) ~= nil
  local has_native_buckets = type(acc.tier_buckets) == 'table' and next(acc.tier_buckets) ~= nil
  if ext_reqs > 0 and not has_native_models and not has_native_buckets then
    return nil, ext_toks, false, {
      credits = nil,
      unpriced_tokens = ext_toks,
      cost_status = 'external_runtime',
      pricing_source = 'external_runtime',
      by_runtime = acc.by_runtime,
    }
  end
  local use_catalog = not (opts and opts.use_catalog == false)
  local est = Pricing.estimate_usage(acc, rates, { use_catalog = use_catalog })
  if ext_toks > 0 then
    est.unpriced_tokens = (est.unpriced_tokens or 0) + ext_toks
    est.external_tokens = ext_toks
    est.by_runtime = acc.by_runtime
  end
  return est.credits, est.unpriced_tokens or 0, est.rough == true, est
end

--- Share of input tokens served from the prompt cache, or nil when the API
--- did not report cached tokens.
---@param u table usage of one response or an accumulator
---@return number? 0..1
function M.cache_ratio(u)
  if type(u) ~= 'table' then
    return nil
  end
  local input = tonumber(u.input_tokens)
  local cached = tonumber(u.cached_tokens)
  if not input or input <= 0 or not cached or (u.cache_reported ~= nil and u.cache_reported == 0) then
    return nil
  end
  return math.min(1, cached / input)
end

--- "in 12k (cached 11k, 92%) · out 450 · reasoning 300" for one response, or
--- nil without a breakdown.
---@param u table?
---@param sep string?
---@return string?
function M.breakdown(u, sep)
  if type(u) ~= 'table' or not (tonumber(u.input_tokens) or tonumber(u.output_tokens)) then
    return nil
  end
  sep = sep or ' · '
  local parts = {}
  if tonumber(u.input_tokens) then
    local s = 'in ' .. M.k(u.input_tokens)
    local ratio = M.cache_ratio(u)
    if ratio then
      s = s .. string.format(' (cached %s, %d%%)', M.k(u.cached_tokens), math.floor(ratio * 100 + 0.5))
    elseif u.cached_tokens == nil and u.cache_reported == nil then
      s = s .. ' (cache not reported)'
    end
    if tonumber(u.cache_write_tokens) and u.cache_write_tokens > 0 then
      s = s .. ', cache write ' .. M.k(u.cache_write_tokens)
    end
    table.insert(parts, s)
  end
  if tonumber(u.output_tokens) then
    table.insert(parts, 'out ' .. M.k(u.output_tokens))
  end
  if tonumber(u.reasoning_tokens) and u.reasoning_tokens > 0 then
    table.insert(parts, 'reasoning ' .. M.k(u.reasoning_tokens))
  end
  return table.concat(parts, sep)
end

--- "$3/$15 per 1M (cached $0.3)" for the model picker, or nil.
---@param r table|number?
---@return string?
function M.price_label(r)
  if type(r) ~= 'table' or not tonumber(r.input) then
    return nil
  end
  local function usd(v)
    return '$' .. (string.format('%.3f', v):gsub('0+$', ''):gsub('%.$', ''))
  end
  local s = usd(r.input) .. '/' .. usd(tonumber(r.output) or r.input) .. ' per 1M'
  if tonumber(r.cached) then
    s = s .. ' (cached ' .. usd(r.cached) .. ')'
  end
  return s
end

--- Flat copy of an accumulator's totals (no per-model/role tables) with the
--- estimate attached, for the task-completed summary.
---@param acc Coagent.UsageAcc
---@param rates table?
---@return table
function M.summary(acc, rates)
  local out = { requests = acc.requests, tokens = acc.tokens }
  for _, f in ipairs(M.FIELDS) do
    out[f] = acc[f]
  end
  out.detailed, out.cache_reported = acc.detailed, acc.cache_reported
  local credits, _, rough = M.estimate(acc, rates)
  out.credits = credits
  out.rough = credits and rough or nil
  return out
end

---@param credits number
---@return string
function M.format_credits(credits)
  if credits >= 100 then
    return string.format('%d', math.floor(credits + 0.5))
  elseif credits >= 10 then
    return string.format('%.1f', credits)
  end
  return string.format('%.2f', credits)
end

--- Short form for the status bar: "6req 48k" (+ " c91%" cache hit ratio when
--- reported, + " ≈1.20cr" with rates).
---@param acc Coagent.UsageAcc
---@param rates table?
---@param approx string? estimate marker (icon set), default '≈'
---@return string
function M.short(acc, rates, approx)
  local text = string.format('%dreq %s', acc.requests, M.k(acc.tokens))
  local ratio = M.cache_ratio(acc)
  if ratio then
    text = text .. string.format(' c%d%%', math.floor(ratio * 100 + 0.5))
  end
  local credits = M.estimate(acc, rates)
  if credits then
    text = text .. ' ' .. (approx or '≈') .. M.format_credits(credits) .. 'cr'
  end
  return text
end

--- Long form: "6 requests · 48k tokens · ≈1.20 credits (estimate)".
---@param acc {requests:integer, tokens:integer, credits:number?, rough:boolean?}
---@param sep string?
---@param approx string?
---@return string
function M.long(acc, sep, approx)
  sep = sep or ' · '
  local plural = acc.requests == 1 and '' or 's'
  local text = string.format('%d request%s%s%s tokens', acc.requests, plural, sep, M.k(acc.tokens))
  local b = M.breakdown(acc, ', ')
  if b then
    text = text .. ' (' .. b .. ')'
  end
  if acc.credits then
    text = text .. sep .. (approx or '≈') .. M.format_credits(acc.credits) .. ' credits (' .. (acc.rough and 'rough estimate' or 'estimate') .. ')'
  end
  return text
end

return M
