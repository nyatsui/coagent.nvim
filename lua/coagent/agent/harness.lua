--- Harness profile and feature-toggle management (`standard` | `compact` | `minimal`).
---
--- Inspired by Microsoft FreeHand (https://github.com/microsoft/FreeHand,
--- MIT License; arXiv:2612.02442), adapted for coagent.nvim's permission,
--- approval, workspace, and safety architecture:
---   - `standard` (default): all feature groups enabled (100% backward compatible).
---   - `compact`: concise prompt + file/git tools (diff & hunk review) + shell +
---     ledger/recall/skills + meter; omits LSP, background processes, experiments,
---     todo, and delegate by default to sharply cut per-request token overhead.
---   - `minimal`: concise prompt + shell-centric (`run_command`) + opt-in extras
---     (`harness.minimal.*` or `harness.features.*`).
---
--- Individual feature blocks can be toggled on top of any profile via
--- `harness.features` (config) or `/harness +<feature> | -<feature>` (session):
---   prompt_style ('full'|'compact'), fs, lsp, background, experiments,
---   todo, delegate, ledger, recall, skills, meter.
---
--- Safety invariant: in `readonly` or `plan` mode, `run_command` (and every
--- non-read tool) is NEVER exposed; when `fs` is off, minimal read-only tools
--- (`read_file`, `list_dir`, `glob`, `search`) remain available for investigation.
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')

local M = {}

M.PROFILES = { 'standard', 'compact', 'minimal' }

M.FEATURE_KEYS = {
  'prompt_style',
  'fs',
  'lsp',
  'background',
  'experiments',
  'todo',
  'delegate',
  'ledger',
  'recall',
  'skills',
  'meter',
}

M.BOOL_FEATURES = {
  'fs',
  'lsp',
  'background',
  'experiments',
  'todo',
  'delegate',
  'ledger',
  'recall',
  'skills',
  'meter',
}

M.PRESETS = {
  standard = {
    prompt_style = 'full',
    fs = true,
    lsp = true,
    background = true,
    experiments = true,
    todo = true,
    delegate = true,
    ledger = true,
    recall = true,
    skills = true,
    meter = false,
  },
  compact = {
    prompt_style = 'compact',
    fs = true,
    lsp = false,
    background = false,
    experiments = false,
    todo = false,
    delegate = false,
    ledger = true,
    recall = true,
    skills = true,
    meter = true,
  },
  minimal = {
    prompt_style = 'compact',
    fs = false,
    lsp = false,
    background = false,
    experiments = false,
    todo = false,
    delegate = false,
    ledger = true,
    recall = true,
    skills = true,
    meter = true,
  },
}

M.MINIMAL_READONLY_TOOLS = {
  read_file = true,
  list_dir = true,
  glob = true,
  search = true,
}

M.TOOL_GROUPS = {
  -- fs: file reading/editing & git inspection
  list_dir = 'fs',
  glob = 'fs',
  search = 'fs',
  read_file = 'fs',
  read_symbol = 'fs',
  diagnostics = 'fs',
  git_status = 'fs',
  git_diff = 'fs',
  edit_file = 'fs',
  write_file = 'fs',
  delete_file = 'fs',
  -- lsp: language server navigation & refactoring
  lsp_definition = 'lsp',
  lsp_references = 'lsp',
  lsp_symbols = 'lsp',
  lsp_hover = 'lsp',
  lsp_code_actions = 'lsp',
  lsp_rename = 'lsp',
  lsp_code_action = 'lsp',
  -- background: long-running process management
  start_process = 'background',
  wait_process = 'background',
  read_process_output = 'background',
  list_processes = 'background',
  stop_process = 'background',
  -- individual feature blocks
  experiments = 'experiments',
  todo = 'todo',
  delegate = 'delegate',
  ledger = 'ledger',
  recall_output = 'recall',
  use_skill = 'skills',
}

-- Keep legacy constants exported for callers/tests
M.BACKGROUND_TOOLS = {
  start_process = true,
  read_process_output = true,
  wait_process = true,
  stop_process = true,
  list_processes = true,
}

M.DEFAULT_EXTRA_TOOLS = { 'ledger', 'use_skill', 'context', 'recall_output' }

---@param name any
---@return boolean
function M.valid(name)
  return name == 'standard' or name == 'compact' or name == 'minimal'
end

---@param key string
---@return boolean
function M.valid_feature(key)
  return M.PRESETS.standard[key] ~= nil
end

---@param config table?
---@param session table?
---@return 'standard'|'compact'|'minimal'
function M.profile(config, session)
  local s = session and session.harness_profile
  if M.valid(s) then
    return s
  end
  local c = config and config.harness and config.harness.profile
  if M.valid(c) then
    return c
  end
  return 'standard'
end

---@param config table?
---@param session table?
---@return boolean
function M.is_minimal(config, session)
  return M.profile(config, session) == 'minimal'
end

---@param config table?
---@return table
function M.minimal_cfg(config)
  local h = config and config.harness
  return type(h) == 'table' and type(h.minimal) == 'table' and h.minimal or {}
end

local function extra_set(list)
  local set = {}
  for _, name in ipairs(list or {}) do
    if type(name) == 'string' and name ~= '' then
      set[name] = true
    end
  end
  return set
end

--- Resolve effective feature flags for the active profile + config overrides +
--- session overrides (plus backward-compatible `harness.minimal.*` options).
---@param config table?
---@param session table?
---@return table<string, any>
function M.features(config, session)
  local prof = M.profile(config, session)
  local out = vim.deepcopy(M.PRESETS[prof] or M.PRESETS.standard)

  local hcfg = config and config.harness
  local cfeat = type(hcfg) == 'table' and type(hcfg.features) == 'table' and hcfg.features or {}
  local sfeat = session and type(session.harness_features) == 'table' and session.harness_features or {}

  -- Backward compatibility with `harness.minimal.{background, meter, extra_tools}`
  if prof == 'minimal' then
    local mcfg = M.minimal_cfg(config)
    if type(mcfg.background) == 'boolean' then
      out.background = mcfg.background
    end
    if type(mcfg.meter) == 'boolean' then
      out.meter = mcfg.meter
    end
    if type(mcfg.extra_tools) == 'table' then
      local extras = extra_set(mcfg.extra_tools)
      out.ledger = extras.ledger == true
      out.skills = extras.use_skill == true
      out.recall = extras.recall_output == true
      out._minimal_extra_tools = extras
    end
  end

  local function apply_overrides(src)
    for _, k in ipairs(M.FEATURE_KEYS) do
      local v = src[k]
      if v ~= nil then
        if k == 'prompt_style' then
          if v == 'full' or v == 'compact' then
            out[k] = v
          end
        elseif type(v) == 'boolean' then
          out[k] = v
        end
      end
    end
  end

  apply_overrides(cfeat)
  apply_overrides(sfeat)
  return out
end

--- Compact deterministic signature of profile + features (used for prompt caching).
---@param config table?
---@param session table?
---@return string
function M.signature(config, session)
  local prof = M.profile(config, session)
  local f = M.features(config, session)
  local parts = { prof, tostring(f.prompt_style) }
  for _, k in ipairs(M.BOOL_FEATURES) do
    table.insert(parts, k .. '=' .. (f[k] and '1' or '0'))
  end
  return table.concat(parts, ';')
end

--- Return list of feature overrides that differ from the active profile preset.
---@param config table?
---@param session table?
---@return string[]
function M.diff_from_preset(config, session)
  local prof = M.profile(config, session)
  local base = M.PRESETS[prof] or M.PRESETS.standard
  local cur = M.features(config, session)
  local out = {}
  for _, k in ipairs(M.FEATURE_KEYS) do
    if cur[k] ~= base[k] then
      if k == 'prompt_style' then
        table.insert(out, 'prompt_style=' .. tostring(cur[k]))
      else
        table.insert(out, (cur[k] and '+' or '-') .. k)
      end
    end
  end
  return out
end

--- Decide whether a tool may be offered / executed under the active harness
--- profile and feature toggles.
--- This NEVER overrides permissions (`permissions:offers(kind)` is checked
--- independently); it only narrows the surface according to enabled features.
---@param name string
---@param kind string 'read'|'write'|'exec'
---@param mode string effective permission mode ('readonly'|'supervised'|'auto'|'judge')
---@param config table?
---@param ctx {session:table?, planning:boolean?, lead:boolean?, explorer:boolean?, loop:boolean?}?
---@return boolean
function M.allows_tool(name, kind, mode, config, ctx)
  ctx = ctx or {}
  local f = M.features(config, ctx.session)
  local readonly = mode == 'readonly' or ctx.planning == true

  -- Safety invariant: in readonly / plan mode, NEVER expose non-read tools.
  if readonly and kind ~= 'read' then
    return false
  end

  -- Orchestration tools follow their own explicit feature flags.
  if name == 'worker' then
    return ctx.lead == true
  end
  if name == 'task_board' then
    return ctx.lead == true or ctx.consultation == true
  end
  if name == 'consult' then
    return ctx.consultation == true
  end
  if name == 'execution_control' then
    return ctx.dynamic_transition == true
  end
  if name == 'explore' then
    return ctx.explorer == true
  end
  if name == 'loop_control' then
    return ctx.loop == true
  end

  -- Core shell tool (writable modes only; blocked above in readonly/plan).
  if name == 'run_command' then
    return not readonly
  end

  -- Self-managed context tool (gated by context.management ~= 'auto' and optional minimal extra_tools)
  if name == 'context' then
    if f._minimal_extra_tools and not f._minimal_extra_tools.context then
      return false
    end
    return true
  end

  -- Read-only safety fallback when `fs = false` in readonly / plan mode:
  -- since `run_command` is blocked, allow minimal read-only file tools so the
  -- agent can still investigate the codebase.
  if readonly and not f.fs and M.MINIMAL_READONLY_TOOLS[name] then
    return true
  end

  local group = M.TOOL_GROUPS[name]
  if group then
    if f[group] == true then
      return true
    end
    -- Allow explicit inclusion via legacy `harness.minimal.extra_tools`
    if f._minimal_extra_tools and f._minimal_extra_tools[name] then
      return true
    end
    return false
  end

  -- Optional document / image tools or user-registered custom tools:
  -- keep enabled unless minimal mode explicitly omits non-extra tools.
  if M.is_minimal(config, ctx.session) and not f.fs then
    if f._minimal_extra_tools and f._minimal_extra_tools[name] then
      return true
    end
    if name == 'read_images' or name == 'read_document' or name == 'plotscope' or name == 'plotscope_export' then
      return false
    end
  end
  return true
end

--- Build a compact 1-line resource meter appended to tool outputs when
--- `features.meter` is enabled. Strictly distinguishes API-reported vs
--- estimated values and never fabricates unmeasured metrics.
---@param ctrl Coagent.Controller
---@return string?
function M.meter(ctrl)
  if not ctrl then
    return nil
  end
  local f = M.features(ctrl.config, ctrl.session)
  if not f.meter then
    return nil
  end

  local parts = {}
  local ctx = ctrl.session and ctrl.session.context
  if type(ctx) == 'table' then
    local budget = tonumber(ctx.budget) or tonumber(ctx.max)
    if tonumber(ctx.reported) then
      table.insert(parts, string.format('ctx %s/%s', Usage.k(ctx.reported), budget and Usage.k(budget) or '?'))
    elseif tonumber(ctx.estimate) then
      table.insert(parts, string.format('ctx ~%s/%s (est)', Usage.k(ctx.estimate), budget and Usage.k(budget) or '?'))
    end
  end

  local t = ctrl.task
  if type(t) == 'table' then
    local u = t.usage
    if type(u) == 'table' and (u.requests or 0) > 0 then
      local last = t.last_request_usage
      if type(last) == 'table' and tonumber(last.cached_tokens) and last.cached_tokens > 0 and tonumber(last.input_tokens) and last.input_tokens > 0 then
        local pct = math.floor(last.cached_tokens / last.input_tokens * 100 + 0.5)
        table.insert(parts, string.format('cached %s (%d%%)', Usage.k(last.cached_tokens), pct))
      end
      table.insert(parts, string.format('reqs %d', u.requests))
    end
    local max_tools = ctrl.config and ctrl.config.limits and ctrl.config.limits.max_tool_calls
    if tonumber(t.tool_calls) then
      table.insert(parts, string.format('tools %d%s', t.tool_calls, max_tools and ('/' .. max_tools) or ''))
    end
    if tonumber(t.started_at) then
      local elapsed_ms = math.max(0, util.now() - t.started_at - (t.waiting_ms or 0))
      table.insert(parts, string.format('elapsed %ds', math.floor(elapsed_ms / 1000)))
    end
  end

  if #parts == 0 then
    return nil
  end
  return '\n[meter: ' .. table.concat(parts, ' · ') .. ']'
end

return M
