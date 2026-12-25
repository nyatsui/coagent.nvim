--- Local Model Pricing Table & Monetary Cost Engine (GitHub Copilot official reference).
---
--- Separated cleanly from routing logic so pricing updates require editing ONLY
--- this data module (or overriding via user `usage.rates`), with ZERO web access
--- and ZERO LLM calls during normal task execution.
---
--- Official source reference (directly verified 2026-12-25):
---   https://docs.github.com/ja/copilot/reference/copilot-billing/models-and-pricing
---   https://docs.github.com/en/copilot/reference/copilot-billing/models-and-pricing
---
--- Key invariants:
---   * ONLY models explicitly listed on the official GitHub Copilot pricing page
---     are registered in `M.MODELS`; unlisted models are NEVER guessed.
---   * User-configured `usage.rates` ALWAYS takes precedence over the built-in table.
---   * Price is strictly separated from model capability: this module computes
---     monetary cost ONLY and never infers quality from price.
---   * Long-context pricing tier is evaluated strictly per INDIVIDUAL request's
---     `input_tokens` vs `long_context.threshold_input_tokens` — NEVER against
---     cumulative task tokens.
---   * Reasoning tokens included inside provider `output_tokens` are NEVER
---     double-counted.
---   * Lossless `tier_buckets` ensure long tasks (>256 requests) and saved ledger
---     records (>64 detailed request records) NEVER undercount costs, while
---     honestly distinguishing re-evaluation precision when thresholds change.
---   * Unknown models, missing usage telemetry, and partial input/output
---     breakdowns are NEVER silently priced as 0 credits.
local M = {}

M.META = {
  source_url = 'https://docs.github.com/ja/copilot/reference/copilot-billing/models-and-pricing',
  source_url_en = 'https://docs.github.com/en/copilot/reference/copilot-billing/models-and-pricing',
  fetched_at = '2026-12-25',
  version = '2026-12-25.2',
  unit = 'USD_per_1M_tokens',
  credit_usd = 0.01, -- 1 GitHub AI credit = $0.01 USD
}

--- Official GitHub Copilot model pricing catalog (USD per 1M tokens).
--- Verified directly against the official GitHub Docs tables (2026-12-25).
--- Fields per entry:
---   display_name : official GitHub Docs model name
---   provider     : model vendor
---   input        : standard uncached input USD / 1M tokens
---   cached       : cached input read USD / 1M tokens
---   cache_write  : cache write USD / 1M tokens (nil = not applicable)
---   output       : output (incl. reasoning) USD / 1M tokens
---   long_context : optional { threshold_input_tokens, input, cached, cache_write?, output }
M.MODELS = {
  -- OpenAI (12 models)
  ['gpt-5.3-codex'] = {
    display_name = 'GPT-5.3-Codex',
    provider = 'OpenAI',
    input = 1.75,
    cached = 0.175,
    cache_write = nil,
    output = 14.00,
  },
  ['gpt-5.4-nano'] = {
    display_name = 'GPT-5.4 nano',
    provider = 'OpenAI',
    input = 0.20,
    cached = 0.02,
    cache_write = nil,
    output = 1.25,
  },
  ['gpt-5.6-luna'] = {
    display_name = 'GPT-5.6 Luna',
    provider = 'OpenAI',
    input = 0.20,
    cached = 0.02,
    cache_write = 0.25,
    output = 1.20,
    long_context = { threshold_input_tokens = 200000, input = 0.40, cached = 0.04, cache_write = 0.50, output = 1.80 },
  },
  ['gpt-5.6-sol'] = {
    display_name = 'GPT-5.6 Sol',
    provider = 'OpenAI',
    input = 4.00,
    cached = 0.40,
    cache_write = 5.00,
    output = 20.00,
    long_context = { threshold_input_tokens = 272000, input = 8.00, cached = 0.80, cache_write = 10.00, output = 30.00 },
  },
  ['gpt-6-astra'] = {
    display_name = 'GPT-6 Astra',
    provider = 'OpenAI',
    input = 10.00,
    cached = 1.00,
    cache_write = 12.50,
    output = 50.00,
    long_context = { threshold_input_tokens = 272000, input = 20.00, cached = 2.00, cache_write = 25.00, output = 75.00 },
  },
  ['gpt-6-luna'] = {
    display_name = 'GPT-6 Luna',
    provider = 'OpenAI',
    input = 0.10,
    cached = 0.01,
    cache_write = 0.125,
    output = 0.50,
    long_context = { threshold_input_tokens = 272000, input = 0.20, cached = 0.02, cache_write = 0.25, output = 0.75 },
  },
  ['gpt-6-sol'] = {
    display_name = 'GPT-6 Sol',
    provider = 'OpenAI',
    input = 2.00,
    cached = 0.20,
    cache_write = 2.50,
    output = 10.00,
    long_context = { threshold_input_tokens = 272000, input = 4.00, cached = 0.40, cache_write = 5.00, output = 15.00 },
  },
  ['gpt-6.1-sol'] = {
    display_name = 'GPT-6.1 Sol',
    provider = 'OpenAI',
    input = 2.00,
    cached = 0.10,
    cache_write = 2.50,
    output = 10.00,
    long_context = { threshold_input_tokens = 272000, input = 4.00, cached = 0.20, cache_write = 5.00, output = 15.00 },
  },
  ['gpt-6.1-terra'] = {
    display_name = 'GPT-6.1 Terra',
    provider = 'OpenAI',
    input = 1.00,
    cached = 0.05,
    cache_write = 1.25,
    output = 5.00,
    long_context = { threshold_input_tokens = 272000, input = 2.00, cached = 0.10, cache_write = 2.50, output = 7.50 },
  },
  ['gpt-6.2-astra'] = {
    display_name = 'GPT-6.2 Astra',
    provider = 'OpenAI',
    input = 8.00,
    cached = 0.40,
    cache_write = 10.00,
    output = 40.00,
    long_context = { threshold_input_tokens = 272000, input = 16.00, cached = 0.80, cache_write = 20.00, output = 60.00 },
  },
  ['gpt-6.2-sol'] = {
    display_name = 'GPT-6.2 Sol',
    provider = 'OpenAI',
    input = 2.00,
    cached = 0.10,
    cache_write = 2.50,
    output = 10.00,
    long_context = { threshold_input_tokens = 272000, input = 4.00, cached = 0.20, cache_write = 5.00, output = 15.00 },
  },
  ['gpt-6.3-astra'] = {
    display_name = 'GPT-6.3 Astra',
    provider = 'OpenAI',
    input = 8.00,
    cached = 0.40,
    cache_write = 10.00,
    output = 40.00,
    long_context = { threshold_input_tokens = 272000, input = 16.00, cached = 0.80, cache_write = 20.00, output = 60.00 },
  },

  -- Anthropic (12 models)
  ['claude-haiku-4.5'] = {
    display_name = 'Claude Haiku 4.5',
    provider = 'Anthropic',
    input = 1.00,
    cached = 0.10,
    cache_write = 1.25,
    output = 5.00,
  },
  ['claude-haiku-5.5'] = {
    display_name = 'Claude Haiku 5.5',
    provider = 'Anthropic',
    input = 0.10,
    cached = 0.01,
    cache_write = 0.125,
    output = 0.50,
    long_context = { threshold_input_tokens = 100000, input = 0.50, cached = 0.05, cache_write = 0.625, output = 2.50 },
  },
  ['claude-sonnet-4'] = {
    display_name = 'Claude Sonnet 4',
    provider = 'Anthropic',
    input = 3.00,
    cached = 0.30,
    cache_write = 3.75,
    output = 15.00,
  },
  ['claude-sonnet-4.6'] = {
    display_name = 'Claude Sonnet 4.6',
    provider = 'Anthropic',
    input = 3.00,
    cached = 0.30,
    cache_write = 3.75,
    output = 15.00,
  },
  ['claude-opus-4.8'] = {
    display_name = 'Claude Opus 4.8',
    provider = 'Anthropic',
    input = 5.00,
    cached = 0.50,
    cache_write = 6.25,
    output = 25.00,
  },
  ['claude-opus-5.5'] = {
    display_name = 'Claude Opus 5.5',
    provider = 'Anthropic',
    input = 4.00,
    cached = 0.20,
    cache_write = 5.00,
    output = 20.00,
  },
  ['claude-opus-5.6'] = {
    display_name = 'Claude Opus 5.6',
    provider = 'Anthropic',
    input = 4.00,
    cached = 0.20,
    cache_write = 5.00,
    output = 20.00,
  },
  ['claude-sonnet-5'] = {
    display_name = 'Claude Sonnet 5',
    provider = 'Anthropic',
    input = 2.00,
    cached = 0.20,
    cache_write = 2.50,
    output = 10.00,
  },
  ['claude-sonnet-5.5'] = {
    display_name = 'Claude Sonnet 5.5',
    provider = 'Anthropic',
    input = 2.00,
    cached = 0.10,
    cache_write = 2.50,
    output = 10.00,
  },
  ['claude-sonnet-5.6'] = {
    display_name = 'Claude Sonnet 5.6',
    provider = 'Anthropic',
    input = 2.00,
    cached = 0.10,
    cache_write = 2.50,
    output = 10.00,
  },
  ['claude-fable-5.1'] = {
    display_name = 'Claude Fable 5.1',
    provider = 'Anthropic',
    input = 10.00,
    cached = 0.25,
    cache_write = 12.50,
    output = 50.00,
  },
  ['claude-fable-5.2'] = {
    display_name = 'Claude Fable 5.2',
    provider = 'Anthropic',
    input = 8.00,
    cached = 0.20,
    cache_write = 10.00,
    output = 40.00,
  },

  -- Google (4 models)
  ['gemini-4-carbon'] = {
    display_name = 'Gemini 4 Carbon',
    provider = 'Google',
    input = 4.00,
    cached = 0.20,
    cache_write = nil,
    output = 20.00,
  },
  ['gemini-4-hydrogen'] = {
    display_name = 'Gemini 4 Hydrogen',
    provider = 'Google',
    input = 1.50,
    cached = 0.075,
    cache_write = nil,
    output = 7.50,
  },
  ['gemini-helium'] = {
    display_name = 'Gemini Helium',
    provider = 'Google',
    input = 1.50,
    cached = 0.075,
    cache_write = nil,
    output = 7.50,
  },
  ['gemini-4-neon'] = {
    display_name = 'Gemini 4 Neon',
    provider = 'Google',
    input = 3.00,
    cached = 0.15,
    cache_write = nil,
    output = 15.00,
  },

  -- Microsoft (2 models)
  ['mai-code-2'] = {
    display_name = 'MAI Code 2',
    provider = 'Microsoft',
    input = 0.50,
    cached = 0.025,
    cache_write = nil,
    output = 2.50,
  },
  ['mai-code-2-flash'] = {
    display_name = 'MAI Code 2 Flash',
    provider = 'Microsoft',
    input = 0.05,
    cached = 0.005,
    cache_write = nil,
    output = 0.25,
  },

  -- xAI (2 models)
  ['grok-4.5'] = {
    display_name = 'Grok 4.5',
    provider = 'xAI',
    input = 2.00,
    cached = 0.50,
    cache_write = nil,
    output = 6.00,
    long_context = { threshold_input_tokens = 200000, input = 4.00, cached = 1.00, cache_write = nil, output = 12.00 },
  },
  ['grok-4.7'] = {
    display_name = 'Grok 4.7',
    provider = 'xAI',
    input = 2.00,
    cached = 0.50,
    cache_write = nil,
    output = 6.00,
    long_context = { threshold_input_tokens = 200000, input = 4.00, cached = 1.00, cache_write = nil, output = 12.00 },
  },

  -- Moonshot AI (1 model)
  ['kimi-k3.1-pro'] = {
    display_name = 'Kimi K3.1 Pro',
    provider = 'Moonshot AI',
    input = 2.00,
    cached = 0.20,
    cache_write = nil,
    output = 10.00,
  },
}

local UNKNOWN_IDS = { [''] = true, ['?'] = true, ['auto'] = true, ['unknown'] = true }

--- True when the effective model identifier is unknown or unresolved (e.g.
--- `auto`, `?`, or empty with no concrete `resolved_model`).
---@param model_id string?
---@param resolved_model string?
---@return boolean
function M.is_unknown_model(model_id, resolved_model)
  local r = type(resolved_model) == 'string' and vim.trim(resolved_model):lower() or ''
  if r ~= '' and not UNKNOWN_IDS[r] then
    return false
  end
  local m = type(model_id) == 'string' and vim.trim(model_id):lower() or ''
  return UNKNOWN_IDS[m] == true
end

--- Normalize a backend-returned model ID or official display name into
--- candidate canonical keys for lookup against the pricing table.
--- Handles:
---   - display names (`GPT-6 Luna` -> `gpt-6-luna`, `GPT-6.2 Sol` -> `gpt-6.2-sol`)
---   - provider prefixes (`openai/gpt-6.2-sol`, `copilot/gpt-6-luna`, `anthropic/...`)
---   - effort suffixes (`gpt-6.2-sol:high`)
---   - underscores (`gpt_6_2_sol`, `gpt_6_luna`)
---   - hyphenated minor versions (`gpt-6-2-sol` -> `gpt-6.2-sol`, `claude-opus-5-5` -> `claude-opus-5.5`)
---   - trailing date / release tags (`-2026-10-01`, `-20261001`, `-preview`, `-latest`, `-v1`)
---@param model_id string?
---@return string[] keys
function M.normalize_keys(model_id)
  if type(model_id) ~= 'string' or vim.trim(model_id) == '' then
    return {}
  end
  local raw = vim.trim(model_id):lower()
  local out, seen = {}, {}
  local function add(k)
    if k and k ~= '' and not seen[k] then
      seen[k] = true
      table.insert(out, k)
    end
  end

  add(raw)
  -- Strip effort variant suffix (`model:high`)
  local no_eff = raw:gsub(':[%w_%-]+$', '')
  add(no_eff)
  -- Strip provider prefix (`copilot/`, `anthropic/`, `openai/`, `google/`, ...)
  local no_prov = no_eff:gsub('^[^/]+/', '')
  add(no_prov)
  -- Normalize spaces & underscores to hyphens (`GPT-6.2 Sol` -> `gpt-6.2-sol`, `gpt_6_luna` -> `gpt-6-luna`)
  local slug = no_prov:gsub('[%s_]+', '-'):gsub('%-+', '-'):gsub('^%-', ''):gsub('%-$', '')
  add(slug)

  -- Strip trailing ISO/compact date stamps, version tags, and preview/latest markers
  local function strip_suffixes(s)
    local cur = s
    for _ = 1, 3 do
      local nxt = cur
        :gsub('%-%d%d%d%d%-%d%d%-%d%d$', '')
        :gsub('%-%d%d%d%d%d%d%d%d$', '')
        :gsub('%-preview$', '')
        :gsub('%-latest$', '')
        :gsub('%-v%d+$', '')
      if nxt == cur then
        break
      end
      cur = nxt
    end
    return cur
  end

  local stripped = strip_suffixes(slug)
  add(stripped)
  -- Normalize hyphenated minor versions (`gpt-6-2-sol` -> `gpt-6.2-sol`, `claude-opus-5-5` -> `claude-opus-5.5`)
  local dotted = stripped:gsub('(%d)%-(%d)', '%1.%2')
  add(dotted)
  local dotted_raw = slug:gsub('(%d)%-(%d)', '%1.%2')
  add(dotted_raw)
  add(strip_suffixes(dotted_raw))
  return out
end

--- Resolve effective pricing rate for `(model_id, resolved_model)`.
--- Priority:
---   1. User-configured `user_rates` (resolved > requested > normalized > default)
---   2. Built-in local official pricing table (resolved > requested > normalized)
--- Unknown/unresolved model IDs (`auto`, `?`, empty) return `nil` unless the
--- user explicitly configured that exact key in `user_rates`.
---@param model_id string?
---@param user_rates table?
---@param resolved_model string?
---@param opts {use_catalog:boolean?}?
---@return table|number? rate, 'user_rates'|'builtin_table'|nil source, string? matched_key
function M.resolve(model_id, user_rates, resolved_model, opts)
  opts = opts or {}
  local use_catalog = opts.use_catalog ~= false

  local candidates = {}
  if type(resolved_model) == 'string' and vim.trim(resolved_model) ~= '' and not UNKNOWN_IDS[vim.trim(resolved_model):lower()] then
    table.insert(candidates, resolved_model)
  end
  if type(model_id) == 'string' and vim.trim(model_id) ~= '' and model_id ~= resolved_model then
    if not UNKNOWN_IDS[vim.trim(model_id):lower()] then
      table.insert(candidates, model_id)
    end
  end

  local is_unknown = (#candidates == 0)

  if type(user_rates) == 'table' then
    -- Allow explicit user_rates['auto'] only if user explicitly keyed it
    if is_unknown and type(model_id) == 'string' and user_rates[model_id] ~= nil then
      return user_rates[model_id], 'user_rates', model_id
    end
    if not is_unknown then
      -- 1a. Exact match on resolved_model or model_id
      for _, cid in ipairs(candidates) do
        if user_rates[cid] ~= nil then
          return user_rates[cid], 'user_rates', cid
        end
      end
      -- 1b. Normalized key match against user_rates
      for _, cid in ipairs(candidates) do
        for _, k in ipairs(M.normalize_keys(cid)) do
          if user_rates[k] ~= nil then
            return user_rates[k], 'user_rates', k
          end
        end
      end
      -- 1c. Explicit user default fallback (never applied to unknown/unresolved `auto`)
      if user_rates.default ~= nil then
        return user_rates.default, 'user_rates', 'default'
      end
    end
  end

  if use_catalog and not is_unknown then
    for _, cid in ipairs(candidates) do
      for _, k in ipairs(M.normalize_keys(cid)) do
        if M.MODELS[k] ~= nil then
          return M.MODELS[k], 'builtin_table', k
        end
      end
    end
  end

  return nil, nil, nil
end

--- Return the long-context input-token threshold for a rate table, or nil.
---@param rate table|number?
---@return integer?
function M.rate_threshold(rate)
  if type(rate) ~= 'table' or type(rate.long_context) ~= 'table' then
    return nil
  end
  local t = tonumber(rate.long_context.threshold_input_tokens) or tonumber(rate.long_context.threshold)
  return (t and t > 0) and t or nil
end

--- Return the active long-context threshold for `(model_id, resolved_model)`.
---@param model_id string?
---@param user_rates table?
---@param resolved_model string?
---@param opts {use_catalog:boolean?}?
---@return integer? threshold
function M.active_threshold(model_id, user_rates, resolved_model, opts)
  local rate = M.resolve(model_id, user_rates, resolved_model, opts)
  return M.rate_threshold(rate)
end

--- Strictly monetary unit-price index (USD/1M blended: input + 0.3 * output)
--- for cost ordering ONLY. Returns `nil` if the model has no monetary pricing.
--- Never mixes legacy multipliers and never conflates price with capability.
---@param model_id string?
---@param user_rates table?
---@param opts {use_catalog:boolean?, resolved_model:string?}?
---@return number? index, string? source
function M.unit_price_index(model_id, user_rates, opts)
  opts = opts or {}
  local rate, source = M.resolve(model_id, user_rates, opts.resolved_model, { use_catalog = opts.use_catalog ~= false })
  if not rate then
    return nil, nil
  end
  if type(rate) == 'number' then
    -- legacy credits per 1k tokens -> USD per 1M tokens equivalent (rate * 10)
    return rate * 10, source
  end
  if type(rate) == 'table' then
    if tonumber(rate.input) then
      local pin = tonumber(rate.input)
      local pout = tonumber(rate.output) or pin
      return pin + pout * 0.3, source
    end
    if tonumber(rate.per_1k_tokens) then
      return tonumber(rate.per_1k_tokens) * 10, source
    end
  end
  return nil, nil
end

--- Select the applicable pricing tier (default vs long_context) for a SINGLE
--- model request based strictly on that request's `input_tokens`.
---@param rate table|number
---@param request_input_tokens number?
---@return table|number tier_rate, 'default'|'long_context' tier_name
function M.select_tier(rate, request_input_tokens)
  if type(rate) ~= 'table' or type(rate.long_context) ~= 'table' then
    return rate, 'default'
  end
  local lc = rate.long_context
  local thresh = M.rate_threshold(rate)
  local inp = tonumber(request_input_tokens) or 0
  if thresh and inp > thresh then
    return {
      input = tonumber(lc.input) or tonumber(rate.input),
      cached = tonumber(lc.cached) or tonumber(rate.cached) or tonumber(lc.input) or tonumber(rate.input),
      cache_write = tonumber(lc.cache_write) or tonumber(rate.cache_write),
      output = tonumber(lc.output) or tonumber(rate.output) or tonumber(lc.input) or tonumber(rate.input),
    }, 'long_context'
  end
  return rate, 'default'
end

local function tier_rate_for_name(rate, tier_name)
  if tier_name == 'long_context' and type(rate) == 'table' and type(rate.long_context) == 'table' then
    local lc = rate.long_context
    return {
      input = tonumber(lc.input) or tonumber(rate.input),
      cached = tonumber(lc.cached) or tonumber(rate.cached) or tonumber(lc.input) or tonumber(rate.input),
      cache_write = tonumber(lc.cache_write) or tonumber(rate.cache_write),
      output = tonumber(lc.output) or tonumber(rate.output) or tonumber(lc.input) or tonumber(rate.input),
    }
  end
  return rate
end

--- Compute monetary cost (USD and GitHub AI credits) for ONE individual request.
--- Reasoning tokens included inside `output_tokens` are never double-counted.
--- Missing usage, unknown model IDs, and partial input/output breakdowns are
--- explicitly flagged and never silently treated as 0 complete credits.
---@param req {model:string?, resolved:string?, input_tokens:number?, cached_tokens:number?, cache_write_tokens:number?, output_tokens:number?, total_tokens:number?}
---@param user_rates table?
---@param opts {use_catalog:boolean?}?
---@return {credits:number, usd:number, tier:'default'|'long_context', source:string, rough:boolean, partial_breakdown:boolean, pricing_version:string}?, string? err_reason
function M.price_request(req, user_rates, opts)
  if type(req) ~= 'table' then
    return nil, 'invalid_request'
  end
  local inp_tok = tonumber(req.input_tokens)
  local out_tok = tonumber(req.output_tokens)
  local tot_tok = tonumber(req.total_tokens)
  if inp_tok == nil and out_tok == nil and tot_tok == nil then
    return nil, 'missing_usage'
  end
  if M.is_unknown_model(req.model, req.resolved) and not (type(user_rates) == 'table' and req.model and user_rates[req.model] ~= nil) then
    return nil, 'unknown_model'
  end
  local rate, source = M.resolve(req.model, user_rates, req.resolved, opts)
  if not rate then
    return nil, 'unpriced_model'
  end

  local total = tot_tok or ((inp_tok or 0) + (out_tok or 0))
  if type(rate) == 'number' then
    local credits = total / 1000 * rate
    return {
      credits = credits,
      usd = credits * M.META.credit_usd,
      tier = 'default',
      source = source,
      rough = false,
      partial_breakdown = false,
      pricing_version = M.META.version,
    }
  end
  if tonumber(rate.per_1k_tokens) and not tonumber(rate.input) then
    local credits = total / 1000 * tonumber(rate.per_1k_tokens)
    return {
      credits = credits,
      usd = credits * M.META.credit_usd,
      tier = 'default',
      source = source,
      rough = false,
      partial_breakdown = false,
      pricing_version = M.META.version,
    }
  end

  local tier_rate, tier_name = M.select_tier(rate, inp_tok)
  local p_in = tonumber(tier_rate.input)
  if not p_in then
    return nil, 'invalid_rate'
  end
  local p_cached = tonumber(tier_rate.cached) or p_in
  local p_write = tonumber(tier_rate.cache_write) or p_in
  local p_out = tonumber(tier_rate.output) or p_in

  local usd, rough, partial_breakdown
  if inp_tok ~= nil and out_tok ~= nil then
    local c = tonumber(req.cached_tokens) or 0
    local w = tonumber(req.cache_write_tokens) or 0
    local fresh = math.max(0, inp_tok - c - w)
    usd = (fresh * p_in + c * p_cached + w * p_write + out_tok * p_out) / 1e6
    rough = false
    partial_breakdown = false
  elseif inp_tok ~= nil or out_tok ~= nil then
    -- Partial breakdown (one of input_tokens / output_tokens is missing!):
    -- price known portion + any residual total_tokens at input rate, and flag
    -- BOTH `rough = true` and `partial_breakdown = true` so callers never
    -- treat this as complete monetary cost.
    local c = tonumber(req.cached_tokens) or 0
    local w = tonumber(req.cache_write_tokens) or 0
    local known_in = inp_tok or 0
    local known_out = out_tok or 0
    local fresh = math.max(0, known_in - c - w)
    local known_sum = known_in + known_out
    local rest = math.max(0, total - known_sum)
    usd = (fresh * p_in + c * p_cached + w * p_write + known_out * p_out + rest * p_in) / 1e6
    rough = true
    partial_breakdown = true
  else
    usd = total * p_in / 1e6
    rough = total > 0
    partial_breakdown = total > 0
  end

  return {
    credits = usd * 100,
    usd = usd,
    tier = tier_name,
    source = source,
    rough = rough,
    partial_breakdown = partial_breakdown,
    pricing_version = M.META.version,
  }
end

--- Price one aggregated tier bucket under `tier_rate`.
---@param b table
---@param rate table|number
---@param tier_name 'default'|'long_context'
---@return number? credits, boolean rough, boolean partial_breakdown
local function price_bucket(b, rate, tier_name)
  local total = tonumber(b.total_tokens) or ((tonumber(b.input_tokens) or 0) + (tonumber(b.output_tokens) or 0))
  if type(rate) == 'number' then
    return total / 1000 * rate, false, false
  end
  if type(rate) ~= 'table' then
    return nil, false, false
  end
  if tonumber(rate.per_1k_tokens) and not tonumber(rate.input) then
    return total / 1000 * tonumber(rate.per_1k_tokens), false, false
  end

  local tr = tier_rate_for_name(rate, tier_name)
  local p_in = tonumber(tr.input)
  if not p_in then
    return nil, false, false
  end
  local p_cached = tonumber(tr.cached) or p_in
  local p_write = tonumber(tr.cache_write) or p_in
  local p_out = tonumber(tr.output) or p_in

  local has_detailed = (tonumber(b.detailed_requests) or 0) > 0
    or tonumber(b.input_tokens) ~= nil
    or tonumber(b.output_tokens) ~= nil
  local partial_reqs = tonumber(b.partial_breakdown_requests) or 0

  if has_detailed then
    local inp = tonumber(b.input_tokens) or 0
    local c = tonumber(b.cached_tokens) or 0
    local w = tonumber(b.cache_write_tokens) or 0
    local out = tonumber(b.output_tokens) or 0
    local fresh = math.max(0, inp - c - w)
    local det_tok = tonumber(b.detailed_tokens)
    if det_tok == nil then
      det_tok = inp + out
    end
    local rest = math.max(0, total - det_tok)
    local usd = (fresh * p_in + c * p_cached + w * p_write + out * p_out + rest * p_in) / 1e6
    local rough = (rest > 0) or (partial_reqs > 0)
    return usd * 100, rough, (partial_reqs > 0) or (rest > 0)
  end

  local usd = total * p_in / 1e6
  return usd * 100, total > 0, total > 0
end

--- Build on-the-fly exact tier buckets from a COMPLETE (untruncated) list of
--- request_records using `user_rates`'s current thresholds. Grouping per-bucket
--- also eliminates IEEE-754 summation drift across hundreds of requests.
---@param reqs table[]
---@param user_rates table?
---@param opts table?
---@return table[] buckets
local function buckets_from_complete_requests(reqs, user_rates, opts)
  local by_key = {}
  local list = {}
  for _, r in ipairs(reqs) do
    local model_id = tostring(r.model or r.resolved or '?')
    local resolved = r.resolved
    local role = tostring(r.role or 'builder')
    local inp = tonumber(r.input_tokens)
    local out = tonumber(r.output_tokens)
    local tot = tonumber(r.total_tokens) or ((inp or 0) + (out or 0))
    local rate = M.resolve(model_id, user_rates, resolved, opts)
    local thresh = M.rate_threshold(rate)
    local _, tier_name = M.select_tier(rate or {}, inp)
    local key = table.concat({ model_id, tostring(resolved or ''), role, tostring(thresh or 0), tier_name }, '|')
    local b = by_key[key]
    if not b then
      b = {
        model_id = model_id,
        resolved_model_id = resolved,
        role = role,
        pricing_tier = tier_name,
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
      by_key[key] = b
      table.insert(list, b)
    end
    b.requests = b.requests + 1
    b.total_tokens = b.total_tokens + tot
    if inp ~= nil and out ~= nil then
      b.detailed_requests = b.detailed_requests + 1
      b.detailed_tokens = b.detailed_tokens + tot
      b.input_tokens = b.input_tokens + inp
      b.cached_tokens = b.cached_tokens + (tonumber(r.cached_tokens) or 0)
      b.cache_write_tokens = b.cache_write_tokens + (tonumber(r.cache_write_tokens) or 0)
      b.output_tokens = b.output_tokens + out
      b.reasoning_tokens = b.reasoning_tokens + (tonumber(r.reasoning_tokens) or 0)
    elseif inp ~= nil or out ~= nil then
      b.detailed_requests = b.detailed_requests + 1
      b.partial_breakdown_requests = b.partial_breakdown_requests + 1
      b.detailed_tokens = b.detailed_tokens + ((inp or 0) + (out or 0))
      b.input_tokens = b.input_tokens + (inp or 0)
      b.cached_tokens = b.cached_tokens + (tonumber(r.cached_tokens) or 0)
      b.cache_write_tokens = b.cache_write_tokens + (tonumber(r.cache_write_tokens) or 0)
      b.output_tokens = b.output_tokens + (out or 0)
      b.reasoning_tokens = b.reasoning_tokens + (tonumber(r.reasoning_tokens) or 0)
    else
      b.partial_breakdown_requests = b.partial_breakdown_requests + 1
    end
    if inp ~= nil then
      b.min_input_tokens = b.min_input_tokens and math.min(b.min_input_tokens, inp) or inp
      b.max_input_tokens = b.max_input_tokens and math.max(b.max_input_tokens, inp) or inp
    end
  end
  return list
end

--- Classify canonical cost status across 5 honest states:
---   'monetary_estimated' | 'monetary_partial' | 'token_proxy' | 'incomplete' | 'unavailable'
---@param info table
---@return 'monetary_estimated'|'monetary_partial'|'token_proxy'|'incomplete'|'unavailable'
function M.classify_cost_status(info)
  local reqs = tonumber(info.total_requests) or 0
  local tokens = tonumber(info.total_tokens) or 0
  local missing = tonumber(info.missing_usage_requests) or 0
  local unknown = tonumber(info.unknown_model_requests) or 0
  local partial = tonumber(info.partial_breakdown_requests) or 0
  local unpriced = tonumber(info.unpriced_tokens) or 0
  local priced_any = info.priced_any == true
  local exact_tiers = info.exact_tiers ~= false
  local rough = info.rough == true

  if reqs == 0 or (tokens == 0 and missing >= reqs and not priced_any) then
    return 'unavailable'
  end
  if priced_any then
    if unpriced == 0 and missing == 0 and unknown == 0 and partial == 0 and not rough and exact_tiers then
      return 'monetary_estimated'
    end
    return 'monetary_partial'
  end
  if missing > 0 or unknown > 0 or partial > 0 then
    return 'incomplete'
  end
  if tokens > 0 then
    return 'token_proxy'
  end
  return 'unavailable'
end

--- Validate that `buckets` exhaustively cover `acc` (request counts, token
--- totals, and per-model breakdowns) so incomplete/corrupted `tier_buckets`
--- NEVER silently undercount costs or masquerade as `monetary_estimated`.
---@param acc table
---@param buckets table[]
---@param missing_usage integer
---@return boolean ok, string? reason
local function validate_bucket_coverage(acc, buckets, missing_usage)
  if type(buckets) ~= 'table' or #buckets == 0 then
    return false, 'empty_buckets'
  end
  local b_reqs, b_tok = 0, 0
  local by_model = {}
  for _, b in ipairs(buckets) do
    local r = tonumber(b.requests) or 0
    local t = tonumber(b.total_tokens) or ((tonumber(b.input_tokens) or 0) + (tonumber(b.output_tokens) or 0))
    b_reqs = b_reqs + r
    b_tok = b_tok + t
    local mk = tostring(b.model_id or b.resolved_model_id or '?')
    local bm = by_model[mk]
    if not bm then
      bm = { requests = 0, tokens = 0 }
      by_model[mk] = bm
    end
    bm.requests = bm.requests + r
    bm.tokens = bm.tokens + t
  end

  local declared_reqs = tonumber(acc.requests)
  if declared_reqs ~= nil then
    local expected_reqs = math.max(0, declared_reqs - (missing_usage or 0))
    if b_reqs ~= expected_reqs then
      return false, string.format('bucket_request_count_mismatch:%d!=%d', b_reqs, expected_reqs)
    end
  end

  local declared_tok = tonumber(acc.tokens) or tonumber(acc.tokens_total)
  if declared_tok ~= nil and b_tok ~= declared_tok then
    return false, string.format('bucket_token_count_mismatch:%d!=%d', b_tok, declared_tok)
  end

  local models = type(acc.models) == 'table' and acc.models or nil
  if models and next(models) ~= nil then
    for mname, m in pairs(models) do
      local m_miss = (acc.missing_usage_models and tonumber(acc.missing_usage_models[mname])) or tonumber(m.missing_usage_requests) or 0
      local exp_mr = math.max(0, (tonumber(m.requests) or 0) - m_miss)
      local exp_mt = tonumber(m.tokens) or 0
      local bm = by_model[mname]
      if exp_mr > 0 or exp_mt > 0 then
        if not bm or bm.requests ~= exp_mr or bm.tokens ~= exp_mt then
          return false, 'bucket_model_mismatch:' .. tostring(mname)
        end
      end
    end
    -- Also catch extra unknown buckets referencing models not in acc.models
    for mk, bm in pairs(by_model) do
      if (bm.requests > 0 or bm.tokens > 0) and models[mk] == nil then
        return false, 'bucket_extra_model:' .. tostring(mk)
      end
    end
  end

  return true, nil
end

--- Validate that `request_records` exhaustively cover `acc` (request count,
--- token sum, and per-model totals) before trusting `per_request_complete`.
---@param acc table
---@param reqs table[]
---@param missing_usage integer
---@return boolean
local function validate_request_records_coverage(acc, reqs, missing_usage)
  if type(reqs) ~= 'table' or #reqs == 0 or acc.request_records_truncated == true then
    return false
  end
  local declared_reqs = tonumber(acc.requests)
  if declared_reqs ~= nil then
    local expected_reqs = math.max(0, declared_reqs - (missing_usage or 0))
    if #reqs ~= expected_reqs then
      return false
    end
  end
  local sum_tok = 0
  local by_model = {}
  for _, r in ipairs(reqs) do
    local rt = tonumber(r.total_tokens) or ((tonumber(r.input_tokens) or 0) + (tonumber(r.output_tokens) or 0))
    sum_tok = sum_tok + rt
    local mk = tostring(r.model or r.resolved or '?')
    local bm = by_model[mk] or { requests = 0, tokens = 0 }
    bm.requests = bm.requests + 1
    bm.tokens = bm.tokens + rt
    by_model[mk] = bm
  end
  local declared_tok = tonumber(acc.tokens) or tonumber(acc.tokens_total)
  if declared_tok ~= nil and sum_tok ~= declared_tok then
    return false
  end
  if type(acc.models) == 'table' and next(acc.models) ~= nil then
    for mname, m in pairs(acc.models) do
      local m_miss = (acc.missing_usage_models and tonumber(acc.missing_usage_models[mname])) or tonumber(m.missing_usage_requests) or 0
      local exp_mr = math.max(0, (tonumber(m.requests) or 0) - m_miss)
      local exp_mt = tonumber(m.tokens) or 0
      local bm = by_model[mname]
      if (exp_mr > 0 or exp_mt > 0) and (not bm or bm.requests ~= exp_mr or bm.tokens ~= exp_mt) then
        return false
      end
    end
  end
  return true
end

--- Estimate monetary cost across a `UsageAcc` (or compatible saved structure).
---
--- Accuracy guarantee:
---   1. If `request_records` is COMPLETE (not truncated and verified against
---      `requests`, `tokens`, and `models`), prices every request individually
---      against `user_rates`'s current thresholds (`exact_any_threshold`).
---   2. Else if lossless `tier_buckets` is present AND passes exhaustive
---      coverage validation (`requests`, `missing_usage_requests`, `tokens`,
---      and per-model totals), sums EVERY bucket so NO request is ever dropped,
---      checking `legacy_aggregate` and `min/max` input bounds against active
---      thresholds to report precision honestly.
---   3. If `tier_buckets` fails coverage validation (incomplete/corrupted),
---      NEVER silently undercounts from partial buckets: falls back to
---      `acc.models` when available and ALWAYS flags `buckets_incomplete = true`,
---      `exact_tiers = false`, and `cost_status = 'monetary_partial'` / `'incomplete'`.
---   4. Computes `by_model_credits` and `by_role_credits` in the same loop so
---      `sum(by_model_credits) == sum(by_role_credits) == credits`.
---@param acc table
---@param user_rates table?
---@param opts {use_catalog:boolean?}?
---@return table estimate
function M.estimate_usage(acc, user_rates, opts)
  opts = opts or {}
  local res = {
    credits = nil,
    usd = nil,
    unpriced_tokens = 0,
    rough = false,
    long_context_requests = 0,
    pricing_source = 'none',
    pricing_version = M.META.version,
    by_model_credits = {},
    by_role_credits = {},
    exact_tiers = false,
    buckets_incomplete = false,
    coverage_error = nil,
    reeval_precision = 'insufficient_tokens',
    basis = 'unavailable',
    missing_usage_requests = 0,
    unknown_model_requests = 0,
    partial_breakdown_requests = 0,
    cost_status = 'unavailable',
  }
  if type(acc) ~= 'table' then
    return res
  end

  local missing_usage = tonumber(acc.missing_usage_requests) or 0
  res.missing_usage_requests = missing_usage

  local reqs = type(acc.request_records) == 'table' and acc.request_records or nil
  local reqs_complete = reqs ~= nil and validate_request_records_coverage(acc, reqs, missing_usage)

  -- Extract tier_buckets as a list whether keyed map or array
  local buckets = nil
  if type(acc.tier_buckets) == 'table' and next(acc.tier_buckets) ~= nil then
    buckets = {}
    for _, b in pairs(acc.tier_buckets) do
      if type(b) == 'table' and (tonumber(b.requests) or 0) > 0 then
        table.insert(buckets, b)
      end
    end
  end

  local buckets_ok, buckets_err = false, nil
  if buckets and #buckets > 0 then
    buckets_ok, buckets_err = validate_bucket_coverage(acc, buckets, missing_usage)
  end

  local sources = {}
  local total_cr, priced_any = 0, false
  local total_tokens = tonumber(acc.tokens) or tonumber(acc.tokens_total) or 0
  local total_reqs = tonumber(acc.requests) or 0

  local function run_buckets(blist, is_from_complete_reqs, incomplete_coverage_reason)
    local all_exact = (incomplete_coverage_reason == nil)
    local threshold_changed_ambig = false
    local has_legacy_aggregate = false
    local sum_tok, sum_reqs = 0, 0
    for _, b in ipairs(blist) do
      local b_reqs = tonumber(b.requests) or 0
      local b_tok = tonumber(b.total_tokens) or ((tonumber(b.input_tokens) or 0) + (tonumber(b.output_tokens) or 0))
      sum_tok = sum_tok + b_tok
      sum_reqs = sum_reqs + b_reqs
      local mkey = tostring(b.model_id or b.resolved_model_id or '?')
      local rkey = tostring(b.role or 'builder')

      if b.legacy_aggregate == true then
        has_legacy_aggregate = true
        all_exact = false
      end

      if M.is_unknown_model(b.model_id, b.resolved_model_id) and not (type(user_rates) == 'table' and b.model_id and user_rates[b.model_id] ~= nil) then
        res.unknown_model_requests = res.unknown_model_requests + b_reqs
        res.unpriced_tokens = res.unpriced_tokens + b_tok
      else
        local rate, source = M.resolve(b.model_id, user_rates, b.resolved_model_id, opts)
        if rate then
          local new_thresh = M.rate_threshold(rate)
          local tier_name = b.pricing_tier or 'default'
          if not is_from_complete_reqs then
            if b.legacy_aggregate == true then
              tier_name = 'default'
              if new_thresh ~= nil then
                threshold_changed_ambig = true
              end
            elseif new_thresh == nil then
              tier_name = 'default'
            elseif b.max_input_tokens ~= nil and b.max_input_tokens <= new_thresh then
              tier_name = 'default'
            elseif b.min_input_tokens ~= nil and b.min_input_tokens > new_thresh then
              tier_name = 'long_context'
            elseif b.tier_threshold ~= nil and b.tier_threshold == new_thresh then
              tier_name = b.pricing_tier or 'default'
            else
              -- Bucket straddles the new threshold (or lacks bounds after threshold change)
              all_exact = false
              threshold_changed_ambig = true
              tier_name = b.pricing_tier or 'default'
            end
          end

          local cr, b_rough, b_partial = price_bucket(b, rate, tier_name)
          if cr ~= nil then
            priced_any = true
            total_cr = total_cr + cr
            sources[source] = true
            if b_rough or threshold_changed_ambig or b.legacy_aggregate == true or incomplete_coverage_reason ~= nil then
              res.rough = true
            end
            if b_partial then
              res.partial_breakdown_requests = res.partial_breakdown_requests + math.max(1, tonumber(b.partial_breakdown_requests) or b_reqs)
            end
            if tier_name == 'long_context' then
              res.long_context_requests = res.long_context_requests + b_reqs
            end
            res.by_model_credits[mkey] = (res.by_model_credits[mkey] or 0) + cr
            res.by_role_credits[rkey] = (res.by_role_credits[rkey] or 0) + cr
          else
            res.unpriced_tokens = res.unpriced_tokens + b_tok
          end
        else
          res.unpriced_tokens = res.unpriced_tokens + b_tok
        end
      end
    end

    if total_tokens == 0 then
      total_tokens = sum_tok
    end
    if total_reqs == 0 then
      total_reqs = sum_reqs + missing_usage
    end
    res.exact_tiers = all_exact
    if incomplete_coverage_reason ~= nil then
      res.buckets_incomplete = true
      res.coverage_error = incomplete_coverage_reason
      res.basis = 'incomplete_buckets'
      res.reeval_precision = 'incomplete_buckets'
    elseif is_from_complete_reqs then
      res.basis = 'per_request_complete'
      res.reeval_precision = 'exact_any_threshold'
    elseif has_legacy_aggregate then
      res.basis = 'legacy_migrated_buckets'
      res.reeval_precision = 'approximate_legacy_aggregate'
    elseif all_exact then
      res.basis = 'tier_buckets'
      res.reeval_precision = 'exact_same_threshold'
    else
      res.basis = 'tier_buckets'
      res.reeval_precision = 'approximate_threshold_changed'
    end
  end

  local function run_models_aggregate(incomplete_buckets_err)
    local any_lc_model = false
    local sum_tok, sum_reqs = 0, 0
    for name, m in pairs(acc.models) do
      local m_miss = (acc.missing_usage_models and tonumber(acc.missing_usage_models[name])) or tonumber(m.missing_usage_requests) or 0
      local m_tok = tonumber(m.tokens) or ((tonumber(m.input_tokens) or 0) + (tonumber(m.output_tokens) or 0))
      local m_reqs = math.max(0, (tonumber(m.requests) or 1) - m_miss)
      sum_tok = sum_tok + m_tok
      sum_reqs = sum_reqs + m_reqs
      if m_reqs > 0 or m_tok > 0 then
        if M.is_unknown_model(name, m.resolved) and not (type(user_rates) == 'table' and user_rates[name] ~= nil) then
          res.unknown_model_requests = res.unknown_model_requests + m_reqs
          res.unpriced_tokens = res.unpriced_tokens + m_tok
        else
          local rate, source = M.resolve(name, user_rates, m.resolved, opts)
          if rate then
            if M.rate_threshold(rate) ~= nil then
              any_lc_model = true
            end
            local has_in = tonumber(m.input_tokens) ~= nil
            local has_out = tonumber(m.output_tokens) ~= nil
            local m_det_reqs = tonumber(m.detailed) or ((has_in or has_out) and m_reqs or 0)
            local m_partial = tonumber(m.partial_breakdown_requests)
            if m_partial == nil then
              m_partial = math.max(0, m_reqs - m_det_reqs)
              if (has_in ~= has_out) and m_det_reqs > 0 then
                m_partial = m_reqs
              end
            end
            local cr, m_rough, m_part = price_bucket({
              input_tokens = m.input_tokens,
              cached_tokens = m.cached_tokens,
              cache_write_tokens = m.cache_write_tokens,
              output_tokens = m.output_tokens,
              total_tokens = m_tok,
              detailed_tokens = m.detailed_tokens,
              detailed_requests = m_det_reqs,
              partial_breakdown_requests = m_partial,
            }, rate, 'default')
            if cr ~= nil then
              priced_any = true
              total_cr = total_cr + cr
              sources[source] = true
              if m_rough or incomplete_buckets_err ~= nil or any_lc_model then
                res.rough = true
              end
              if m_part then
                res.partial_breakdown_requests = res.partial_breakdown_requests + math.max(1, m_partial)
              end
              res.by_model_credits[name] = cr
            else
              res.unpriced_tokens = res.unpriced_tokens + m_tok
            end
          else
            res.unpriced_tokens = res.unpriced_tokens + m_tok
          end
        end
      end
    end
    if total_tokens == 0 then
      total_tokens = sum_tok
    end
    if total_reqs == 0 then
      total_reqs = sum_reqs + missing_usage
    end
    res.basis = 'by_model_aggregate'
    if incomplete_buckets_err ~= nil then
      res.buckets_incomplete = true
      res.coverage_error = incomplete_buckets_err
      res.exact_tiers = false
      res.rough = true
      res.reeval_precision = 'approximate_incomplete_buckets'
    else
      res.exact_tiers = not any_lc_model
      res.reeval_precision = any_lc_model and 'approximate_aggregate' or 'exact_no_long_context'
    end
  end

  if reqs_complete then
    local blist = buckets_from_complete_requests(reqs, user_rates, opts)
    run_buckets(blist, true, nil)
  elseif buckets_ok then
    run_buckets(buckets, false, nil)
  elseif type(acc.models) == 'table' and next(acc.models) ~= nil then
    -- Either no tier_buckets existed (legacy UsageAcc) OR tier_buckets failed
    -- exhaustive coverage validation -> recover full totals from `acc.models`
    -- (never undercounting!) and flag `buckets_incomplete` when applicable.
    run_models_aggregate(buckets_err)
  elseif buckets and #buckets > 0 then
    -- Incomplete buckets with no `acc.models` fallback: return observable sum
    -- explicitly flagged as incomplete (NEVER `monetary_estimated`!).
    run_buckets(buckets, false, buckets_err or 'incomplete_buckets')
  end

  if priced_any then
    res.credits = total_cr
    res.usd = total_cr * M.META.credit_usd
    if sources.user_rates and sources.builtin_table then
      res.pricing_source = 'mixed'
    elseif sources.user_rates then
      res.pricing_source = 'user_rates'
    elseif sources.builtin_table then
      res.pricing_source = 'builtin_table'
    end
  end

  res.cost_status = M.classify_cost_status({
    total_requests = total_reqs,
    total_tokens = total_tokens,
    missing_usage_requests = res.missing_usage_requests,
    unknown_model_requests = res.unknown_model_requests,
    partial_breakdown_requests = res.partial_breakdown_requests,
    unpriced_tokens = res.unpriced_tokens,
    priced_any = priced_any,
    exact_tiers = res.exact_tiers,
    rough = res.rough or res.buckets_incomplete,
  })
  if res.buckets_incomplete and res.cost_status == 'monetary_estimated' then
    res.cost_status = 'monetary_partial'
  elseif res.buckets_incomplete and not priced_any and res.cost_status == 'token_proxy' then
    res.cost_status = 'incomplete'
  end
  return res
end

--- Re-evaluate a historical RoutingLedger `cost` object using the latest
--- pricing table (or custom `new_rates`), non-destructively preserving the
--- original snapshot, verifying bucket/history coverage, and honestly
--- reporting re-evaluation precision.
---@param cost table
---@param new_rates table?
---@param opts {use_catalog:boolean?}?
---@return table reevaluated
function M.reevaluate_cost(cost, new_rates, opts)
  opts = opts or {}
  if type(cost) ~= 'table' then
    return {
      credits = nil,
      usd = nil,
      pricing_version = M.META.version,
      basis = 'unavailable',
      reeval_precision = 'insufficient_tokens',
      exact_tiers = false,
      buckets_incomplete = false,
      unpriced_tokens = 0,
      cost_status = 'unavailable',
    }
  end

  local missing = tonumber(cost.missing_usage_requests) or 0
  local reqs = type(cost.request_records) == 'table' and cost.request_records or nil
  local truncated = cost.request_records_truncated == true
  local declared_reqs = tonumber(cost.requests)
  -- Guard against truncated saved request_records (e.g. 64-entry cap in ledger)!
  if reqs and declared_reqs and #reqs < math.max(0, declared_reqs - missing) then
    truncated = true
  end

  local fake_models = nil
  local missing_models = nil
  if type(cost.by_model) == 'table' and next(cost.by_model) ~= nil then
    fake_models = {}
    for mid, m in pairs(cost.by_model) do
      local mm = tonumber(m.missing_usage_requests) or 0
      if mm > 0 then
        missing_models = missing_models or {}
        missing_models[mid] = mm
      end
      fake_models[mid] = {
        requests = m.requests or 1,
        tokens = m.tokens or 0,
        input_tokens = m.input_tokens,
        cached_tokens = m.cached_tokens,
        cache_write_tokens = m.cache_write_tokens,
        output_tokens = m.output_tokens,
        resolved = m.resolved,
        missing_usage_requests = mm > 0 and mm or nil,
        detailed = (m.input_tokens ~= nil or m.output_tokens ~= nil) and math.max(0, (m.requests or 1) - mm) or 0,
      }
    end
  end

  local has_buckets = type(cost.tier_buckets) == 'table' and next(cost.tier_buckets) ~= nil

  if (reqs and #reqs > 0 and not truncated) or has_buckets or fake_models ~= nil then
    local est = M.estimate_usage({
      requests = declared_reqs,
      tokens = cost.tokens_total,
      missing_usage_requests = missing,
      missing_usage_models = missing_models,
      request_records = not truncated and reqs or nil,
      request_records_truncated = truncated,
      tier_buckets = has_buckets and cost.tier_buckets or nil,
      models = fake_models,
    }, new_rates, opts)
    est.original_credits = cost.credits
    est.original_pricing_version = cost.pricing_version
    return est
  end

  return {
    credits = nil,
    usd = nil,
    original_credits = cost.credits,
    original_pricing_version = cost.pricing_version,
    pricing_version = M.META.version,
    basis = 'insufficient_tokens',
    reeval_precision = 'insufficient_tokens',
    exact_tiers = false,
    buckets_incomplete = false,
    unpriced_tokens = tonumber(cost.tokens_total) or 0,
    cost_status = (missing > 0 or (tonumber(cost.tokens_total) or 0) == 0) and 'incomplete' or 'token_proxy',
  }
end

------------------------------------------------------------------------------
-- Cold-start Role-Token Priors for Unified Monetary Cost Estimation
-- (Explicitly cold-start priors ONLY; empirical execution_stats supersede them
-- as soon as real measurements accumulate for an Execution Profile.)
------------------------------------------------------------------------------

local DIFFICULTY_TOKEN_SCALE = {
  low = 0.55,
  medium = 1.00,
  high = 1.85,
}

-- Prior token shapes (uncached_in, cached_in, out) per topology at medium difficulty.
local ROLE_TOKEN_PRIORS = {
  single_cheap = {
    primary = { uncached = 6000, cached = 12000, output = 1800 },
  },
  single_strong = {
    primary = { uncached = 6000, cached = 12000, output = 1600 },
  },
  lead_worker = {
    -- Cold-start prior: Lead orchestrates (~35% token share), Worker executes (~70%)
    lead = { uncached = 2800, cached = 6500, output = 650 },
    worker = { uncached = 5500, cached = 14000, output = 1900 },
    consultant = { uncached = 1200, cached = 0, output = 160 },
  },
  consultative = {
    -- Cold-start prior: cheap primary + occasional focused side consultation (~12% share)
    primary = { uncached = 6200, cached = 13000, output = 1800 },
    consultant = { uncached = 1500, cached = 0, output = 200 },
  },
}

--- Estimate cold-start expected monetary cost (in GitHub AI credits) for an
--- Execution Profile using role-specific token priors x actual per-model rates.
--- Returns `credits = nil` if ANY role's model lacks pricing information so
--- callers NEVER silently mix priced credits with unpriced proxies.
---@param profile table ExecutionProfile
---@param opts {difficulty:'low'|'medium'|'high'?, user_rates:table?, use_catalog:boolean?, remaining_fraction:number?}?
---@return {credits:number?, usd:number?, est_tokens_billed_eq:number, priced:boolean, uncertainty:number, source:string}
function M.estimate_profile_prior_cost(profile, opts)
  opts = opts or {}
  local topo = (profile and profile.topology) or 'single_strong'
  local m = (profile and profile.models) or {}
  local scale = (DIFFICULTY_TOKEN_SCALE[opts.difficulty or 'medium'] or 1.0) * math.max(0.05, tonumber(opts.remaining_fraction) or 1.0)
  local shape = ROLE_TOKEN_PRIORS[topo] or ROLE_TOKEN_PRIORS.single_strong

  local total_cr, total_billed_eq = 0, 0
  local all_priced = true

  local function add_role(role_key, model_id)
    local spec = shape[role_key]
    if not spec or not model_id or model_id == '' then
      return
    end
    local uncached = math.floor(spec.uncached * scale)
    local cached = math.floor(spec.cached * scale)
    local out = math.floor(spec.output * scale)
    total_billed_eq = total_billed_eq + uncached + out + 0.1 * cached
    local pr = M.price_request({
      model = model_id,
      input_tokens = uncached + cached,
      cached_tokens = cached,
      output_tokens = out,
      total_tokens = uncached + cached + out,
    }, opts.user_rates, { use_catalog = opts.use_catalog ~= false })
    if pr then
      total_cr = total_cr + pr.credits
    else
      all_priced = false
    end
  end

  if topo == 'lead_worker' then
    add_role('lead', m.lead or m.primary)
    add_role('worker', m.worker)
    if profile.consultation_enabled then
      add_role('consultant', m.consultant or m.lead or m.primary)
    end
  elseif topo == 'consultative' then
    add_role('primary', m.primary)
    if profile.consultation_enabled then
      add_role('consultant', m.consultant)
    end
  else
    add_role('primary', m.primary)
  end

  return {
    credits = all_priced and (math.floor(total_cr * 10000 + 0.5) / 10000) or nil,
    usd = all_priced and (total_cr * M.META.credit_usd) or nil,
    est_tokens_billed_eq = math.floor(total_billed_eq + 0.5),
    priced = all_priced,
    uncertainty = 0.50, -- explicit prior uncertainty until empirical runs accumulate
    source = all_priced and 'prior_monetary_estimate' or 'prior_token_estimate',
  }
end

return M
