--- Project Configuration Overlay (`coagent.agent.config_overlay`).
---
--- Manages a non-persistent, workspace-scoped L3 configuration overlay loaded
--- explicitly by the user via `/config load <path>` or `:CoagentConfig load <path>`.
---
--- Layer hierarchy (highest priority wins):
---   L0: Default (`coagent/config.lua`)
---   L1: User Setup (`require('coagent').setup(opts)`)
---   L2: Persistent Settings (`settings_file`)
---   L3: Project Configuration Overlay (`/config load <path>`)   <-- this module
---   L4: Session Overrides (`/runtime`, `/finalcheck`, `/model`, ...)
---   L5: Task / Node Overrides
---
--- Security & integrity invariants:
---   * NEVER auto-loads files from repositories; requires explicit user command.
---   * JSON files only (no executable Lua/script configs), strictly contained
---     within the resolved physical workspace root (no `../` or symlink escapes),
---     never reads protected files (`.env`, `.coagent/`, etc.).
---   * Explicit allowlist of safe experiment/orchestration keys; unknown keys,
---     forbidden/privileged keys, wrong types, and invalid enums reject the
---     ENTIRE overlay atomically before mutating `config.options`.
---   * Strictly non-weakening against L0..L2: cannot relax runtime policies,
---     sandbox/readonly/approval/sharing settings, or hard token/credit/step budgets.
---   * Preserves `config.options` table identity via `Settings.sync()` and never
---     touches `settings_file`, session history, or ledgers.
local util = require('coagent.core.util')

local M = {}

local MAX_OVERLAY_BYTES = 256 * 1024

--- Internal in-process overlay state (non-persistent; disappears on Neovim exit).
local state = {
  active = false,
  workspace_root = nil,
  path = nil,
  display_path = nil,
  sha256 = nil,
  loaded_at = nil,
  data = nil, -- validated raw JSON table (may contain vim.NIL for explicit nullable unsets)
  base_runtime_default = nil, -- L0..L2 runtime.default prior to applying overlay
  base_role_runtimes = nil, -- L0..L2 per-role effective runtimes prior to applying overlay
}

local function canonical_path(p)
  if type(p) ~= 'string' or p == '' then
    return nil
  end
  local norm = vim.fs.normalize(p)
  if #norm > 1 then
    norm = norm:gsub('/+$', '')
  end
  local real = vim.uv.fs_realpath(norm) or norm
  if #real > 1 then
    real = real:gsub('/+$', '')
  end
  return real
end

local function is_under_root(real_path, real_root)
  if not real_path or not real_root then
    return false
  end
  if real_root == '/' then
    return vim.startswith(real_path, '/')
  end
  return real_path == real_root or vim.startswith(real_path, real_root .. '/')
end

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())

local function is_empty_json_object(t)
  return type(t) == 'table' and next(t) == nil and EMPTY_DICT_MT ~= nil and getmetatable(t) == EMPTY_DICT_MT
end

--- Strict JSON array predicate (distinguishes decoded `[]` from decoded `{}`).
local function is_json_array(t)
  if type(t) ~= 'table' then
    return false
  end
  if is_empty_json_object(t) then
    return false
  end
  if next(t) == nil then
    return true -- decoded `[]` has no empty_dict metatable
  end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' or k < 1 or math.floor(k) ~= k then
      return false
    end
    n = n + 1
  end
  return n == #t
end

--- Strict JSON object predicate (distinguishes decoded `{}` from decoded `[]`).
local function is_json_object(t)
  if type(t) ~= 'table' then
    return false
  end
  if is_empty_json_object(t) then
    return true
  end
  if next(t) == nil then
    return false -- decoded `[]` is an array, not an object
  end
  return not is_json_array(t)
end

--- Predicate for plain Lua config tables (where `{}` may be an empty list or empty dict).
local function is_list_tbl(t)
  if type(t) ~= 'table' then
    return false
  end
  if is_empty_json_object(t) then
    return false
  end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' or k < 1 or math.floor(k) ~= k then
      return false
    end
    n = n + 1
  end
  return n > 0 and n == #t
end

local function is_nil_val(v)
  return v == nil or v == vim.NIL
end

local overlay_gen = 0

---@return integer
function M.generation()
  return overlay_gen
end

---@return boolean
function M.is_active()
  return state.active == true and type(state.data) == 'table'
end

---@return table?
function M.get()
  if not M.is_active() then
    return nil
  end
  return {
    active = true,
    workspace_root = state.workspace_root,
    path = state.path,
    display_path = state.display_path,
    sha256 = state.sha256,
    loaded_at = state.loaded_at,
    data = vim.deepcopy(state.data),
  }
end

---@return table?
function M.data()
  if not M.is_active() then
    return nil
  end
  return state.data
end

--- Pre-overlay L0..L2 `runtime.default` (used by `Roles.config_model_owner()`
--- to avoid attributing base-config models to a runtime introduced by Overlay).
---@return string?
function M.base_runtime_default()
  if not M.is_active() then
    return nil
  end
  return state.base_runtime_default
end

--- Pre-overlay L0..L2 effective runtime for a specific role (falls back to
--- `base_runtime_default` or `'native'`). Prevents Overlay changes to either
--- `runtime.default` or `roles.<role>_runtime` from leaking base-config models
--- across runtimes (R2-01).
---@param role string?
---@return string?
function M.base_role_runtime(role)
  if not M.is_active() then
    return nil
  end
  local map = state.base_role_runtimes
  if type(map) == 'table' then
    if type(role) == 'string' and type(map[role]) == 'string' and map[role] ~= '' then
      return map[role]
    end
    if type(map._default) == 'string' and map._default ~= '' then
      return map._default
    end
  end
  return state.base_runtime_default or 'native'
end

local function build_base_runtime_meta(base_opts)
  local base_rt_def = (type(base_opts) == 'table' and type(base_opts.runtime) == 'table' and type(base_opts.runtime.default) == 'string' and base_opts.runtime.default ~= '')
    and base_opts.runtime.default or 'native'
  local base_roles_tbl = (type(base_opts) == 'table' and type(base_opts.roles) == 'table') and base_opts.roles or {}
  local base_role_rts = { _default = base_rt_def }
  for _, rn in ipairs({ 'builder', 'critic', 'gate', 'supervisor', 'prompt_director', 'task_director' }) do
    local rk = rn .. '_runtime'
    base_role_rts[rn] = (type(base_roles_tbl[rk]) == 'string' and base_roles_tbl[rk] ~= '') and base_roles_tbl[rk] or base_rt_def
  end
  return base_rt_def, base_role_rts
end

--- Atomically refresh pre-overlay L0..L2 runtime ownership metadata when
--- `config.reload()` re-applies an active overlay onto newly reloaded base
--- options (R3-04 / R3-05). Never called when reload validation fails.
---@param base_opts table?
function M.update_base_runtime_meta(base_opts)
  if not state.active then
    return
  end
  local base_rt_def, base_role_rts = build_base_runtime_meta(base_opts)
  state.base_runtime_default = base_rt_def
  state.base_role_runtimes = base_role_rts
end

--- Clear in-memory overlay state without touching config.options (use `M.unload()` to restore).
function M.reset()
  if state.active then
    overlay_gen = overlay_gen + 1
  end
  state = {
    active = false,
    workspace_root = nil,
    path = nil,
    display_path = nil,
    sha256 = nil,
    loaded_at = nil,
    data = nil,
    base_runtime_default = nil,
    base_role_runtimes = nil,
  }
end

--- Apply a validated overlay table (which may contain `vim.NIL` for explicit nullable unsets
--- and `vim.empty_dict()` for empty JSON objects `{}`) onto `options` using recursive object
--- merge & whole-array/scalar replacement.
---@param options table
---@param overlay table?
function M.apply(options, overlay)
  if type(options) ~= 'table' or type(overlay) ~= 'table' then
    return
  end
  for k, v in pairs(overlay) do
    if v == vim.NIL then
      options[k] = nil
    elseif is_json_object(v) then
      -- Empty JSON object `{}` is a no-op merge onto an existing object table.
      if next(v) ~= nil then
        if type(options[k]) == 'table' and not is_list_tbl(options[k]) then
          M.apply(options[k], v)
        else
          local dst = {}
          M.apply(dst, v)
          options[k] = dst
        end
      end
    elseif is_json_array(v) then
      -- Arrays (including empty `[]`) always replace wholesale as plain Lua tables.
      local copy = {}
      for i, item in ipairs(v) do
        copy[i] = vim.deepcopy(item)
      end
      options[k] = copy
    else
      options[k] = vim.deepcopy(v)
    end
  end
end

------------------------------------------------------------------------------
-- Schema, Allowlist & Non-Weakening Security Validation
------------------------------------------------------------------------------

local FORBIDDEN_TOP = {
  backend = 'cannot change backend from a project overlay',
  settings_file = 'cannot change settings_file from a project overlay',
  root = 'cannot change workspace root from a project overlay',
  data_dir = 'cannot change data_dir from a project overlay',
  keymaps = 'cannot change keymaps from a project overlay',
  hide_copilotchat_ui = 'cannot change hide_copilotchat_ui from a project overlay',
  mode = 'cannot change permission mode from a project overlay',
  auto = 'cannot modify auto-approval settings from a project overlay',
  judge = 'cannot modify judge permission settings from a project overlay',
  commands = 'cannot modify command execution/sandbox settings from a project overlay',
  terminal = 'cannot modify terminal execution settings from a project overlay',
  delegate = 'cannot modify delegate settings from a project overlay',
  instruction_files = 'cannot modify instruction_files from a project overlay',
  instructions = 'cannot modify instructions settings from a project overlay',
  skills = 'cannot modify skills paths/settings from a project overlay',
  references = 'cannot modify reference fetching settings from a project overlay',
  documents = 'cannot modify document converter binaries/settings from a project overlay',
  plotscope = 'cannot modify plotscope server/CLI settings from a project overlay',
  experiments = 'cannot modify experiment runner settings from a project overlay',
  session = 'cannot modify session storage settings from a project overlay',
  usage = 'cannot modify usage storage/rates settings from a project overlay',
  ledger = 'cannot modify ledger storage/dir settings from a project overlay',
  lsp = 'cannot modify LSP settings from a project overlay',
  format = 'cannot modify formatter settings from a project overlay',
  format_after_edit = 'cannot modify format_after_edit from a project overlay',
  prompts = 'cannot modify prompt templates from a project overlay',
  images = 'cannot modify image storage settings from a project overlay',
  notify = 'cannot modify notification settings from a project overlay',
  loop = 'cannot modify loop scheduler settings from a project overlay',
  inline = 'cannot modify inline keymap settings from a project overlay',
  cache = 'cannot modify cache keepalive settings from a project overlay',
  fallback_models = 'cannot modify fallback_models from a project overlay',
}

local SANDBOX_RANK = { ['read-only'] = 2, ['workspace-write'] = 1 }
local APPROVAL_RANK = { untrusted = 3, ['on-request'] = 2, ['on-failure'] = 1 }

local VALID_EFFORTS = { minimal = true, low = true, medium = true, high = true, off = true }
local VALID_PRESETS = { single = true, advisor = true, explorers = true, full = true, lead = true }
local VALID_SUPERVISION = { light = true, standard = true, strict = true }
local VALID_FINAL_CHECK = { off = true, gate = true, critic = true, critic_loop = true }
local VALID_REVIEW_GATE_MODE = { auto = true, edits_only = true, always = true }
local VALID_DIRECTOR_MODE = { auto = true, review = true }
local VALID_TASK_DIRECTOR_MODE = { auto = true, review = true, off = true }
local VALID_ON_ERROR = { passthrough = true, stop = true }
local VALID_CRITIC_TOOLS = { read = true, none = true }
local VALID_SEVERITIES = { P0 = true, P1 = true, P2 = true, P3 = true }
local VALID_ROUTING_POLICY = {
  manual = true,
  fixed_graph = true,
  node_specified = true,
  capability_based = true,
  empirical_assisted = true,
  independent_verification = true,
}
local VALID_ROUTING_MODE = { disabled = true, observe = true, recommend = true, evaluate = true, adaptive = true }
local VALID_EXEC_OBJECTIVE = { economy = true, balanced = true, quality = true }
local VALID_GRANULARITY = { advisory = true, planning = true, execution = true, iterative = true }
local VALID_HARNESS_PROFILE = { standard = true, compact = true, minimal = true }
local VALID_PROMPT_STYLE = { full = true, compact = true }
local VALID_GRAPH_MODE = { auto = true, review = true, off = true }
local VALID_CONSOL_STRATEGY = { refactor = true, rebuild = true, archive = true }
local VALID_ON_LIMIT = { pause = true, review = true }
local VALID_CTX_MGMT = { auto = true, agent = true, hybrid = true }
local VALID_AGY_MODE = { default = true, plan = true }
local VALID_MARKDOWN = { auto = true, rich = true, treesitter = true, syntax = true, off = true }

-- Hard caps where positive N is a cap and `0`/`nil` means unlimited/disabled.
local POSITIVE_CAP_KEYS = {
  max_task_tokens = true,
  max_task_credits = true,
  max_session_tokens = true,
  max_monthly_credits = true,
  max_monthly_tokens = true,
  max_steps = true,
  max_tool_calls = true,
  max_duration_ms = true,
  max_read_bytes = true,
  max_tool_output_bytes = true,
}

-- Hard caps where `0` is the STRICTEST value (forbids extensions/retries/evals)
-- and `nil` means unlimited.
local ZERO_FORBID_CAP_KEYS = {
  max_extensions = true,
  max_request_retries = true,
}

local function check_enum(v, allowed, path, nullable)
  if is_nil_val(v) then
    if nullable then return true end
    return false, path .. ' cannot be null'
  end
  if type(v) ~= 'string' or not allowed[v] then
    local keys = vim.tbl_keys(allowed)
    table.sort(keys)
    return false, string.format('%s has invalid value %q (expected: %s)', path, tostring(v), table.concat(keys, ' | '))
  end
  return true
end

local function check_str(v, path, nullable)
  if is_nil_val(v) then
    if nullable then return true end
    return false, path .. ' cannot be null'
  end
  if type(v) ~= 'string' then
    return false, string.format('%s expects a string, got %s', path, type(v))
  end
  return true
end

local function check_bool(v, path, nullable)
  if is_nil_val(v) then
    if nullable then return true end
    return false, path .. ' cannot be null'
  end
  if type(v) ~= 'boolean' then
    return false, string.format('%s expects a boolean, got %s', path, type(v))
  end
  return true
end

local function check_num(v, path, opts)
  opts = opts or {}
  if is_nil_val(v) then
    if opts.nullable then return true end
    return false, path .. ' cannot be null'
  end
  if type(v) ~= 'number' or v ~= v or v == math.huge or v == -math.huge then
    return false, string.format('%s expects a finite number, got %s', path, type(v))
  end
  if opts.min ~= nil and v < opts.min then
    return false, string.format('%s must be >= %s (got %s)', path, tostring(opts.min), tostring(v))
  end
  if opts.max ~= nil and v > opts.max then
    return false, string.format('%s must be <= %s (got %s)', path, tostring(opts.max), tostring(v))
  end
  return true
end

local function check_str_array(v, path, opts)
  opts = opts or {}
  if is_nil_val(v) then
    if opts.nullable then return true end
    return false, path .. ' cannot be null'
  end
  if not is_json_array(v) then
    return false, string.format('%s expects a JSON array of strings', path)
  end
  for i, item in ipairs(v) do
    if type(item) ~= 'string' then
      return false, string.format('%s[%d] expects a string, got %s', path, i, type(item))
    end
    if opts.enum and not opts.enum[item] then
      return false, string.format('%s[%d] has invalid value %q', path, i, item)
    end
  end
  return true
end

local function check_runtime_id(v, path, base_opts, ctx, nullable)
  if is_nil_val(v) then
    if nullable then return true end
    return false, path .. ' cannot be null'
  end
  if type(v) ~= 'string' or v == '' then
    return false, string.format('%s expects a non-empty runtime id string', path)
  end
  local Runtime = require('coagent.runtime')
  local rt = Runtime.get(v)
  if not rt then
    return false, string.format('%s references unknown runtime %q', path, v)
  end
  if rt.held then
    return false, string.format('%s references held/unsupported runtime %q', path, v)
  end
  local ok_pol, perr = Runtime.check_policy(v, base_opts, {
    workspace_root = ctx and ctx.workspace_root or nil,
    readonly = (base_opts and base_opts.mode == 'readonly') or (ctx and ctx.readonly == true) or false,
  })
  if not ok_pol then
    return false, string.format('%s = %q violates runtime policy: %s', path, v, tostring(perr))
  end
  return true
end

--- Validate a sub-object against an allowlist specification table.
---@param tbl table
---@param spec table<string, fun(v:any, path:string, base_v:any):boolean,string?>
---@param prefix string
---@param base_tbl table?
---@param forbidden_map table<string, string>?
---@return boolean ok, string? err
local function validate_object(tbl, spec, prefix, base_tbl, forbidden_map)
  if not is_json_object(tbl) then
    return false, string.format('%s expects a JSON object', prefix ~= '' and prefix or '(root)')
  end
  local keys = vim.tbl_keys(tbl)
  table.sort(keys)
  for _, k in ipairs(keys) do
    local p = prefix ~= '' and (prefix .. '.' .. k) or k
    if forbidden_map and forbidden_map[k] then
      return false, string.format('%s is forbidden in project overlays: %s', p, forbidden_map[k])
    end
    local checker = spec[k]
    if not checker then
      return false, string.format('unknown or disallowed setting in project overlay: %s', p)
    end
    local base_val = nil
    if type(base_tbl) == 'table' then
      base_val = base_tbl[k]
    end
    local ok, err = checker(tbl[k], p, base_val)
    if not ok then
      return false, err
    end
  end
  return true
end

--- Enforce strict non-weakening on positive hard caps (where `nil` or `0` means unlimited/off
--- and positive `N` is a hard cap). Cannot raise `N`, set `0`, or clear via `null`.
local function check_positive_cap_limit(v, path, base_v, opts)
  opts = opts or {}
  local has_base = type(base_v) == 'number' and base_v > 0
  if is_nil_val(v) then
    if has_base then
      return false, string.format('%s cannot remove hard budget limit (%s) from a project overlay', path, tostring(base_v))
    end
    if opts.nullable then
      return true
    end
    return false, path .. ' cannot be null'
  end
  local ok, err = check_num(v, path, { min = opts.min or 0, max = opts.max })
  if not ok then
    return false, err
  end
  if has_base then
    if v == 0 then
      return false, string.format('%s cannot disable hard budget limit (%s) by setting 0', path, tostring(base_v))
    end
    if v > base_v then
      return false, string.format('%s = %s exceeds hard budget limit (%s); overlays may only tighten limits', path, tostring(v), tostring(base_v))
    end
  end
  return true
end

--- Enforce strict non-weakening on limits where `0` means FORBIDDEN (the strictest cap,
--- e.g. `limits.max_extensions`, `routing.eval_budget.*`, `supervisor_opts.max_extensions`).
--- Any numeric base value (including `0`) is an active cap: cannot clear via `null`,
--- cannot raise above `base_v` (so `0 -> >0` is rejected), while `0` is allowed as tightening.
local function check_zero_forbid_limit(v, path, base_v, opts)
  opts = opts or {}
  local has_base = type(base_v) == 'number'
  if is_nil_val(v) then
    if has_base then
      return false, string.format('%s cannot remove cap (%s) from a project overlay', path, tostring(base_v))
    end
    if opts.nullable then
      return true
    end
    return false, path .. ' cannot be null'
  end
  local ok, err = check_num(v, path, { min = opts.min or 0, max = opts.max })
  if not ok then
    return false, err
  end
  if has_base and v > base_v then
    return false, string.format('%s = %s exceeds cap (%s); overlays may only tighten limits (0 = forbidden)', path, tostring(v), tostring(base_v))
  end
  return true
end

--- Validate an entire decoded overlay JSON object against `base_opts` (L0..L2) and workspace context.
---@param data any
---@param base_opts table
---@param ctx {workspace_root:string?, readonly:boolean?}?
---@return boolean ok, string? err
function M.validate(data, base_opts, ctx)
  ctx = ctx or {}
  base_opts = base_opts or require('coagent.config').defaults()
  if not is_json_object(data) then
    return false, 'configuration overlay root must be a JSON object'
  end

  local runtime_codex_forbidden = {
    cmd = 'cannot override external CLI binary path',
    args = 'cannot override external CLI arguments',
    enabled = 'cannot enable/disable runtime adapters from overlay',
    transport_factory = 'internal option',
  }
  local runtime_agy_forbidden = {
    cmd = 'cannot override external CLI binary path',
    args = 'cannot override external CLI arguments',
    enabled = 'cannot enable/disable runtime adapters from overlay',
    transport = 'cannot change Antigravity transport from a project overlay (sandbox enforcement differs across transports; configure in L1/L2)',
    transport_factory = 'internal option',
  }
  local runtime_forbidden = {
    project_policies = 'cannot modify project runtime policies from overlay',
    allowed_runtimes = 'cannot modify allowed_runtimes allowlist from overlay',
    claude_code = 'cannot enable/configure held runtime from overlay',
    _watchdog_clock = 'internal option',
    _watchdog_timer_factory = 'internal option',
  }

  local roles_spec = {
    preset = function(v, p) return check_enum(v, VALID_PRESETS, p, false) end,
    builder_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    lead_runtime = function(v, p)
      if v == nil or v == vim.NIL then
        return true
      end
      if type(v) ~= 'string' then
        return false, string.format('%s must be "native" or null (Lead/Worker preset runs on native runtime only)', p)
      end
      if v ~= 'native' then
        return false, string.format('%s=%q is unsupported: Lead/Worker preset runs on native runtime only (use roles.builder_runtime or Task Graph node runtimes for external runtimes)', p, v)
      end
      return true
    end,
    critic_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    gate_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    supervisor_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    prompt_director_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    task_director_runtime = function(v, p) return check_runtime_id(v, p, base_opts, ctx, true) end,
    explorer_model = function(v, p) return check_str(v, p, true) end,
    advisor_model = function(v, p) return check_str(v, p, true) end,
    lead_model = function(v, p) return check_str(v, p, true) end,
    worker_model = function(v, p) return check_str(v, p, true) end,
    worker_strong_model = function(v, p) return check_str(v, p, true) end,
    strong_model = function(v, p) return check_str(v, p, true) end,
    gate_model = function(v, p) return check_str(v, p, true) end,
    critic_model = function(v, p) return check_str(v, p, true) end,
    supervisor_model = function(v, p) return check_str(v, p, true) end,
    builder_effort = function(v, p) return check_enum(v, VALID_EFFORTS, p, true) end,
    explorer_effort = function(v, p) return check_enum(v, VALID_EFFORTS, p, true) end,
    advisor_effort = function(v, p) return check_enum(v, VALID_EFFORTS, p, true) end,
    supervision = function(v, p) return check_enum(v, VALID_SUPERVISION, p, true) end,
    escalate_on_repeated_failure = function(v, p) return check_bool(v, p, false) end,
    lead_hands = function(v, p) return check_bool(v, p, false) end,
    final_check = function(v, p) return check_enum(v, VALID_FINAL_CHECK, p, false) end,
    supervisor = function(v, p) return check_bool(v, p, false) end,
    critic = function(v, p, bv)
      return validate_object(v, {
        max_brief_bytes = function(x, xp) return check_num(x, xp, { min = 512 }) end,
        tools = function(x, xp) return check_enum(x, VALID_CRITIC_TOOLS, xp, false) end,
        max_tool_steps = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_tool_result_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        max_rounds = function(x, xp) return check_num(x, xp, { min = 1, max = 20 }) end,
        max_no_progress = function(x, xp) return check_num(x, xp, { min = 1, max = 10 }) end,
        max_same_failure = function(x, xp) return check_num(x, xp, { min = 1, max = 10 }) end,
        independent_verification = function(x, xp) return check_bool(x, xp, false) end,
        final_full_review = function(x, xp) return check_bool(x, xp, false) end,
        blocking_severities = function(x, xp) return check_str_array(x, xp, { enum = VALID_SEVERITIES }) end,
        timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        idle_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
      }, p, bv, {
        allow_unsandboxed_verify = 'cannot relax OS sandbox requirement for critic verification',
      })
    end,
    gate = function(v, p, bv)
      return validate_object(v, {
        max_brief_bytes = function(x, xp) return check_num(x, xp, { min = 512 }) end,
        answer_min_chars = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    review_gate = function(v, p, bv)
      return validate_object(v, {
        mode = function(x, xp) return check_enum(x, VALID_REVIEW_GATE_MODE, xp, false) end,
        model = function(x, xp) return check_str(x, xp, true) end,
        timeout_ms = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    supervisor_opts = function(v, p, bv)
      return validate_object(v, {
        max_rounds = function(x, xp) return check_num(x, xp, { min = 1, max = 20 }) end,
        allow_judge_override = function(x, xp, xbv)
          local ok, err = check_bool(x, xp, false)
          if not ok then return false, err end
          if xbv == false and x == true then
            return false, xp .. ' cannot be relaxed from false to true in a project overlay'
          end
          return true
        end,
        max_judge_overrides = function(x, xp, xbv)
          return check_zero_forbid_limit(x, xp, xbv, { min = 0 })
        end,
        auto_resume = function(x, xp) return check_bool(x, xp, false) end,
        max_extensions = function(x, xp, xbv)
          return check_zero_forbid_limit(x, xp, xbv, { min = 0 })
        end,
        tools = function(x, xp) return check_enum(x, VALID_CRITIC_TOOLS, xp, false) end,
        max_tool_steps = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_tool_result_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        max_brief_bytes = function(x, xp) return check_num(x, xp, { min = 512 }) end,
        judge_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    prompt_director = function(v, p, bv)
      return validate_object(v, {
        enabled = function(x, xp) return check_bool(x, xp, false) end,
        model = function(x, xp) return check_str(x, xp, true) end,
        effort = function(x, xp) return check_enum(x, VALID_EFFORTS, xp, true) end,
        mode = function(x, xp) return check_enum(x, VALID_DIRECTOR_MODE, xp, false) end,
        max_tool_calls = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_context_bytes = function(x, xp) return check_num(x, xp, { min = 512 }) end,
        max_output_tokens = function(x, xp) return check_num(x, xp, { min = 128 }) end,
        on_error = function(x, xp) return check_enum(x, VALID_ON_ERROR, xp, false) end,
      }, p, bv)
    end,
    task_director = function(v, p, bv)
      return validate_object(v, {
        enabled = function(x, xp) return check_bool(x, xp, false) end,
        model = function(x, xp) return check_str(x, xp, true) end,
        effort = function(x, xp) return check_enum(x, VALID_EFFORTS, xp, true) end,
        mode = function(x, xp) return check_enum(x, VALID_TASK_DIRECTOR_MODE, xp, false) end,
      }, p, bv)
    end,
    worker = function(v, p, bv)
      return validate_object(v, {
        max_steps = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        plan_max_steps = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        max_report_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        max_diff_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        max_continue_tokens = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        share_ledger = function(x, xp, xbv)
          local ok, err = check_bool(x, xp, false)
          if not ok then return false, err end
          if xbv == false and x == true then
            return false, xp .. ' cannot be relaxed from false to true in a project overlay'
          end
          return true
        end,
        shared_board = function(x, xp) return check_bool(x, xp, false) end,
      }, p, bv)
    end,
    worker_strong = function(v, p, bv)
      return validate_object(v, {
        after_failures = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        after_critic = function(x, xp) return check_bool(x, xp, false) end,
        lead_requests = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    lead_reads = function(v, p, bv)
      return validate_object(v, {
        max_lines = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        budget_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        verify_lines = function(x, xp) return check_num(x, xp, { min = 1 }) end,
      }, p, bv)
    end,
    explorer = function(v, p, bv)
      return validate_object(v, {
        max_steps = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        max_concurrent = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        max_summary_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
      }, p, bv)
    end,
    advisor = function(v, p, bv)
      return validate_object(v, {
        max_brief_bytes = function(x, xp) return check_num(x, xp, { min = 512 }) end,
        tools = function(x, xp) return check_enum(x, VALID_CRITIC_TOOLS, xp, true) end,
        max_tool_steps = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_tool_result_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        answer_min_chars = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_failure_reviews = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_run_reviews = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_results_reviews = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_edit_reviews = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        progress_every_steps = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        critical_globs = function(x, xp) return check_str_array(x, xp) end,
      }, p, bv)
    end,
  }

  local runtime_spec = {
    default = function(v, p) return check_runtime_id(v, p, base_opts, ctx, false) end,
    routing_policy = function(v, p) return check_enum(v, VALID_ROUTING_POLICY, p, false) end,
    use_for_orchestration = function(v, p) return check_bool(v, p, false) end,
    max_context_bytes = function(v, p) return check_num(v, p, { min = 1024 }) end,
    default_timeout_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    idle_timeout_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    tool_idle_timeout_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    aux_timeout_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    approval_timeout_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    share_ledger = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == false and v == true then
        return false, p .. ' cannot be relaxed from false to true in a project overlay'
      end
      return true
    end,
    share_experiments = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == false and v == true then
        return false, p .. ' cannot be relaxed from false to true in a project overlay'
      end
      return true
    end,
    strict_readonly_orchestration = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == true and v == false then
        return false, p .. ' cannot be relaxed from true to false in a project overlay'
      end
      return true
    end,
    confirm_external_context = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == true and v == false then
        return false, p .. ' cannot be relaxed from true to false in a project overlay'
      end
      return true
    end,
    codex = function(v, p, bv)
      return validate_object(v, {
        model = function(x, xp) return check_str(x, xp, true) end,
        effort = function(x, xp) return check_enum(x, VALID_EFFORTS, xp, true) end,
        timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        idle_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        tool_idle_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        sandbox = function(x, xp, xbv)
          if type(x) ~= 'string' or not SANDBOX_RANK[x] then
            return false, string.format('%s has invalid or unsafe sandbox %q (expected: read-only | workspace-write)', xp, tostring(x))
          end
          local base_sb = type(xbv) == 'string' and xbv or 'workspace-write'
          local base_rank = SANDBOX_RANK[base_sb] or 1
          if SANDBOX_RANK[x] < base_rank then
            return false, string.format('%s cannot relax sandbox from %q to %q in a project overlay', xp, base_sb, x)
          end
          return true
        end,
        approval_policy = function(x, xp, xbv)
          if type(x) ~= 'string' or not APPROVAL_RANK[x] then
            return false, string.format('%s has invalid or unsafe approval_policy %q (expected: untrusted | on-request | on-failure)', xp, tostring(x))
          end
          local base_ap = type(xbv) == 'string' and xbv or 'on-request'
          local base_rank = APPROVAL_RANK[base_ap] or 2
          if APPROVAL_RANK[x] < base_rank then
            return false, string.format('%s cannot relax approval_policy from %q to %q in a project overlay', xp, base_ap, x)
          end
          return true
        end,
      }, p, bv, runtime_codex_forbidden)
    end,
    antigravity = function(v, p, bv)
      return validate_object(v, {
        model = function(x, xp) return check_str(x, xp, true) end,
        effort = function(x, xp) return check_enum(x, VALID_EFFORTS, xp, true) end,
        timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        idle_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        tool_idle_timeout_ms = function(x, xp) return check_num(x, xp, { min = 0, nullable = true }) end,
        sandbox = function(x, xp, xbv)
          local ok, err = check_bool(x, xp, false)
          if not ok then return false, err end
          local base_sb = (xbv ~= false)
          if base_sb and x == false then
            return false, xp .. ' cannot relax sandbox from true to false in a project overlay'
          end
          return true
        end,
        mode = function(x, xp)
          return check_enum(x, VALID_AGY_MODE, xp, true)
        end,
      }, p, bv, runtime_agy_forbidden)
    end,
  }

  local research_spec = {
    enabled = function(v, p) return check_bool(v, p, false) end,
    granularity = function(v, p) return check_enum(v, VALID_GRANULARITY, p, false) end,
    builtin_skills = function(v, p) return check_bool(v, p, false) end,
    evidence_ledger = function(v, p) return check_bool(v, p, false) end,
    scientific_review = function(v, p) return check_bool(v, p, false) end,
    multi_perspective_review = function(v, p) return check_bool(v, p, false) end,
    director_lens = function(v, p) return check_bool(v, p, false) end,
    loop = function(v, p, bv)
      return validate_object(v, {
        max_iterations = function(x, xp) return check_num(x, xp, { min = 1, max = 50 }) end,
        max_no_insight = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        max_duration_ms = function(x, xp, xbv) return check_positive_cap_limit(x, xp, xbv, { min = 1000 }) end,
        require_rq_approval = function(x, xp, xbv)
          local ok, err = check_bool(x, xp, false)
          if not ok then return false, err end
          if xbv ~= false and x == false then
            return false, xp .. ' cannot relax RQ approval requirement in a project overlay'
          end
          return true
        end,
        stop_on_resolved = function(x, xp) return check_bool(x, xp, false) end,
      }, p, bv)
    end,
    init = function(v, p, bv)
      return validate_object(v, {
        use_llm = function(x, xp) return check_bool(x, xp, false) end,
        auto_apply = function(x, xp, xbv)
          local ok, err = check_bool(x, xp, false)
          if not ok then return false, err end
          if xbv == false and x == true then
            return false, xp .. ' cannot enable auto_apply from a project overlay'
          end
          return true
        end,
        max_files = function(x, xp) return check_num(x, xp, { min = 1 }) end,
        max_total_bytes = function(x, xp) return check_num(x, xp, { min = 1024 }) end,
        max_file_bytes = function(x, xp) return check_num(x, xp, { min = 256 }) end,
        max_pdf_files = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        max_llm_requests = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        include_git_log = function(x, xp) return check_bool(x, xp, false) end,
        git_log_limit = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
  }

  local graph_spec = {
    enabled = function(v, p) return check_bool(v, p, false) end,
    mode = function(v, p) return check_enum(v, VALID_GRAPH_MODE, p, false) end,
    max_nodes = function(v, p) return check_num(v, p, { min = 1, max = 100 }) end,
    max_node_attempts = function(v, p) return check_num(v, p, { min = 1, max = 10 }) end,
    max_replans = function(v, p) return check_num(v, p, { min = 0, max = 10 }) end,
    max_concurrency = function(v, p) return check_num(v, p, { min = 1, max = 8 }) end,
    combine_with_prompt_director = function(v, p) return check_bool(v, p, false) end,
  }

  local evidence_loop_spec = {
    enabled = function(v, p) return check_bool(v, p, false) end,
    max_attempts = function(v, p) return check_num(v, p, { min = 1, max = 20 }) end,
    max_same_failure = function(v, p) return check_num(v, p, { min = 1, max = 10 }) end,
    max_no_progress = function(v, p) return check_num(v, p, { min = 1, max = 10 }) end,
    require_verification_on_edits = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == true and v == false then
        return false, p .. ' cannot relax require_verification_on_edits from true to false in a project overlay'
      end
      return true
    end,
  }

  local consolidation_spec = {
    auto = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv == false and v == true then
        return false, p .. ' cannot enable automatic consolidation from a project overlay'
      end
      return true
    end,
    builtin_skills = function(v, p) return check_bool(v, p, false) end,
    default_strategy = function(v, p) return check_enum(v, VALID_CONSOL_STRATEGY, p, false) end,
  }

  local routing_spec = {
    mode = function(v, p) return check_enum(v, VALID_ROUTING_MODE, p, false) end,
    candidates = function(v, p) return check_str_array(v, p) end,
    allowed_models = function(v, p, bv)
      local ok, err = check_str_array(v, p, { nullable = true })
      if not ok then return false, err end
      if type(bv) == 'table' and #bv > 0 then
        if is_nil_val(v) then
          return false, p .. ' cannot remove base allowed_models restriction in a project overlay'
        end
        if #v == 0 then
          return false, p .. ' cannot remove base allowed_models restriction by setting an empty array []'
        end
        local base_set = {}
        for _, m in ipairs(bv) do base_set[m] = true end
        for _, m in ipairs(v) do
          if not base_set[m] then
            return false, string.format('%s cannot add model %q outside base allowed_models', p, m)
          end
        end
      end
      return true
    end,
    respect_explicit_model = function(v, p) return check_bool(v, p, false) end,
    min_quality = function(v, p) return check_num(v, p, { min = 0, max = 1 }) end,
    explore_rate = function(v, p) return check_num(v, p, { min = 0, max = 1 }) end,
    ucb_c = function(v, p) return check_num(v, p, { min = 0 }) end,
    stale_version_weight = function(v, p) return check_num(v, p, { min = 0, max = 1 }) end,
    budget_pressure_ratio = function(v, p) return check_num(v, p, { min = 0, max = 1 }) end,
    max_quality_drop = function(v, p, bv)
      return validate_object(v, {
        low = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
        medium = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
        high = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
      }, p, bv)
    end,
    weights = function(v, p, bv)
      return validate_object(v, {
        quality = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        cost = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        latency = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    eval_budget = function(v, p, bv)
      return validate_object(v, {
        max_share = function(x, xp, xbv) return check_zero_forbid_limit(x, xp, xbv, { min = 0, max = 1 }) end,
        max_calls_per_session = function(x, xp, xbv) return check_zero_forbid_limit(x, xp, xbv, { min = 0 }) end,
        max_tokens_per_session = function(x, xp, xbv) return check_zero_forbid_limit(x, xp, xbv, { min = 0, nullable = true }) end,
        max_credits_per_session = function(x, xp, xbv) return check_zero_forbid_limit(x, xp, xbv, { min = 0, nullable = true }) end,
        max_branches_per_task = function(x, xp, xbv) return check_zero_forbid_limit(x, xp, xbv, { min = 0 }) end,
        cooldown_tasks = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        min_voi = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
        random_sample_rate = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
        control_rate = function(x, xp) return check_num(x, xp, { min = 0, max = 1 }) end,
        roi_warmup_evals = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        roi_halt_evals = function(x, xp) return check_num(x, xp, { min = 0 }) end,
        auto_branch = function(x, xp) return check_bool(x, xp, false) end,
      }, p, bv)
    end,
    execution = function(v, p, bv)
      return validate_object(v, {
        enabled = function(x, xp) return check_bool(x, xp, false) end,
        objective = function(x, xp) return check_enum(x, VALID_EXEC_OBJECTIVE, xp, false) end,
        profiles = function(x, xp, xbv)
          return validate_object(x, {
            single = function(y, yp) return check_bool(y, yp, false) end,
            lead_worker = function(y, yp) return check_bool(y, yp, false) end,
            consultative = function(y, yp) return check_bool(y, yp, false) end,
          }, xp, xbv)
        end,
        dynamic_transition = function(x, xp) return check_bool(x, xp, false) end,
        model_initiated_consultation = function(x, xp) return check_bool(x, xp, false) end,
      }, p, bv)
    end,
  }

  local limits_forbidden = {
    budget_counts = 'cannot change budget token accounting mode from a project overlay (would alter effective token budgets)',
  }
  local limits_spec = {
    on_limit = function(v, p, bv)
      local ok, err = check_enum(v, VALID_ON_LIMIT, p, false)
      if not ok then return false, err end
      if bv == 'pause' and v == 'review' then
        return false, p .. ' cannot relax on_limit from "pause" to "review" in a project overlay'
      end
      return true
    end,
    review_model = function(v, p) return check_str(v, p, true) end,
    max_identical_failures = function(v, p) return check_num(v, p, { min = 1 }) end,
    max_identical_calls = function(v, p) return check_num(v, p, { min = 1 }) end,
    max_consecutive_denials = function(v, p) return check_num(v, p, { min = 1 }) end,
    network_wait_ms = function(v, p) return check_num(v, p, { min = 0 }) end,
    budget_warn_at = function(v, p) return check_num(v, p, { min = 0.01, max = 1.0 }) end,
    context_budget = function(v, p, bv) return check_positive_cap_limit(v, p, bv, { min = 1024, nullable = true }) end,
    edit_requires_read = function(v, p, bv)
      local ok, err = check_bool(v, p, false)
      if not ok then return false, err end
      if bv ~= false and v == false then
        return false, p .. ' cannot relax edit_requires_read from true to false in a project overlay'
      end
      return true
    end,
  }
  for bk in pairs(POSITIVE_CAP_KEYS) do
    limits_spec[bk] = function(v, p, bv)
      return check_positive_cap_limit(v, p, bv, { min = 0, nullable = true })
    end
  end
  for bk in pairs(ZERO_FORBID_CAP_KEYS) do
    limits_spec[bk] = function(v, p, bv)
      return check_zero_forbid_limit(v, p, bv, { min = 0 })
    end
  end

  local harness_spec = {
    profile = function(v, p) return check_enum(v, VALID_HARNESS_PROFILE, p, false) end,
    features = function(v, p, bv)
      return validate_object(v, {
        prompt_style = function(x, xp) return check_enum(x, VALID_PROMPT_STYLE, xp, true) end,
        fs = function(x, xp) return check_bool(x, xp, true) end,
        lsp = function(x, xp) return check_bool(x, xp, true) end,
        background = function(x, xp) return check_bool(x, xp, true) end,
        experiments = function(x, xp) return check_bool(x, xp, true) end,
        todo = function(x, xp) return check_bool(x, xp, true) end,
        delegate = function(x, xp) return check_bool(x, xp, true) end,
        ledger = function(x, xp) return check_bool(x, xp, true) end,
        recall = function(x, xp) return check_bool(x, xp, true) end,
        skills = function(x, xp) return check_bool(x, xp, true) end,
        meter = function(x, xp) return check_bool(x, xp, true) end,
      }, p, bv)
    end,
  }

  local context_spec = {
    management = function(v, p) return check_enum(v, VALID_CTX_MGMT, p, false) end,
    agent_hint_ratio = function(v, p) return check_num(v, p, { min = 0.1, max = 0.99 }) end,
    auto_summary = function(v, p) return check_bool(v, p, false) end,
    auto_compact_tokens = function(v, p) return check_num(v, p, { min = 0, nullable = true }) end,
    summary_max_tokens = function(v, p) return check_num(v, p, { min = 256 }) end,
    keep_user_tokens = function(v, p) return check_num(v, p, { min = 0 }) end,
  }

  local ui_spec = {
    width = function(v, p) return check_num(v, p, { min = 0.1 }) end,
    collapse_tool_details = function(v, p) return check_bool(v, p, false) end,
    show_reasoning = function(v, p) return check_bool(v, p, false) end,
    show_context = function(v, p) return check_bool(v, p, false) end,
    auto_scroll = function(v, p) return check_bool(v, p, false) end,
    markdown = function(v, p) return check_enum(v, VALID_MARKDOWN, p, false) end,
  }

  local top_spec = {
    model = function(v, p) return check_str(v, p, true) end,
    temperature = function(v, p) return check_num(v, p, { min = 0, max = 2 }) end,
    reasoning_effort = function(v, p) return check_enum(v, VALID_EFFORTS, p, true) end,
    roles = function(v, p, bv) return validate_object(v, roles_spec, p, bv) end,
    runtime = function(v, p, bv) return validate_object(v, runtime_spec, p, bv, runtime_forbidden) end,
    research = function(v, p, bv) return validate_object(v, research_spec, p, bv) end,
    graph = function(v, p, bv) return validate_object(v, graph_spec, p, bv) end,
    evidence_loop = function(v, p, bv) return validate_object(v, evidence_loop_spec, p, bv) end,
    consolidation = function(v, p, bv) return validate_object(v, consolidation_spec, p, bv) end,
    routing = function(v, p, bv)
      return validate_object(v, routing_spec, p, bv, { dir = 'cannot change routing ledger storage directory from overlay' })
    end,
    limits = function(v, p, bv) return validate_object(v, limits_spec, p, bv, limits_forbidden) end,
    harness = function(v, p, bv) return validate_object(v, harness_spec, p, bv) end,
    plan = function(v, p, bv)
      return validate_object(v, { default = function(x, xp) return check_bool(x, xp, false) end }, p, bv)
    end,
    todo = function(v, p, bv)
      return validate_object(v, {
        enabled = function(x, xp) return check_bool(x, xp, false) end,
        max_nudges = function(x, xp) return check_num(x, xp, { min = 0 }) end,
      }, p, bv)
    end,
    context = function(v, p, bv)
      return validate_object(v, context_spec, p, bv, {
        archive_dir = 'cannot change archive storage directory from overlay',
      })
    end,
    ui = function(v, p, bv) return validate_object(v, ui_spec, p, bv) end,
  }

  return validate_object(data, top_spec, '', base_opts, FORBIDDEN_TOP)
end

------------------------------------------------------------------------------
-- File Resolution, Busy Guards, Diff Calculation, and Lifecycle
------------------------------------------------------------------------------

--- Resolve & read an explicit workspace-contained `.json` overlay file.
---@param raw_path string
---@param workspace_root string
---@param opts {protected_globs:string[]?}?
---@return table? parsed, {path:string, display_path:string, sha256:string}? meta, string? err
function M.read_file(raw_path, workspace_root, opts)
  raw_path = vim.trim(tostring(raw_path or ''))
  if raw_path == '' then
    return nil, nil, 'missing path (usage: /config load <path.json>)'
  end
  if not raw_path:lower():match('%.json$') then
    return nil, nil, 'configuration overlay must be a .json file (executable Lua/script configs are not supported)'
  end
  local real_root = canonical_path(workspace_root)
  if not real_root or vim.fn.isdirectory(real_root) ~= 1 then
    return nil, nil, 'invalid workspace root: ' .. tostring(workspace_root)
  end

  local candidate = raw_path
  if not vim.startswith(candidate, '/') and not candidate:match('^~') then
    candidate = real_root .. '/' .. candidate
  end
  candidate = vim.fs.normalize(vim.fn.expand(candidate))

  local lst = vim.uv.fs_stat(candidate)
  if not lst then
    return nil, nil, 'overlay file not found: ' .. raw_path
  end
  if lst.type ~= 'file' then
    return nil, nil, 'overlay path is not a regular file: ' .. raw_path
  end
  if (lst.size or 0) > MAX_OVERLAY_BYTES then
    return nil, nil, string.format('overlay file is too large (%d bytes; max %d)', lst.size or 0, MAX_OVERLAY_BYTES)
  end

  local real_file = canonical_path(candidate)
  if not is_under_root(real_file, real_root) then
    return nil, nil, 'overlay file must reside inside the current workspace (outside paths and symlink escapes are refused)'
  end

  local rel = real_file:sub(#real_root + 2)
  if rel == '.coagent' or vim.startswith(rel, '.coagent/') then
    return nil, nil, 'refusing to load overlay from internal .coagent/ directory'
  end
  local ok_ws, Workspace = pcall(require, 'coagent.tools.workspace')
  if ok_ws then
    local protected_globs = opts and opts.protected_globs
    if not protected_globs then
      local ok_cfg, cfg = pcall(require, 'coagent.config')
      if ok_cfg and cfg.build_base then
        local base = cfg.build_base()
        protected_globs = base and base.auto and base.auto.protected_globs
      end
    end
    local ok_ws_new, ws_or_err = pcall(Workspace.new, real_root, { protected_globs = protected_globs })
    if not ok_ws_new then
      return nil, nil, 'cannot verify workspace protection rules: ' .. tostring(ws_or_err)
    end
    local chk = ws_or_err:check(rel)
    if chk and (not chk.inside or chk.protected) then
      return nil, nil, 'refusing to load protected/inaccessible file as configuration overlay: ' .. rel
    end
  end

  local raw = util.read_file(real_file)
  if not raw then
    return nil, nil, 'could not read overlay file: ' .. rel
  end
  -- Keep vim.NIL sentinel so explicit JSON `null` can be validated (e.g., forbidding nulling hard budgets)
  -- and preserve Neovim's `vim.empty_dict()` metatable to strictly distinguish `{}` from `[]`.
  local ok_dec, decoded = pcall(vim.json.decode, raw, { luanil = { object = false, array = false } })
  if not ok_dec or not is_json_object(decoded) then
    return nil, nil, 'overlay file is not a valid JSON object: ' .. rel
  end
  return decoded, {
    path = real_file,
    display_path = rel,
    sha256 = util.sha256(raw),
    workspace_root = real_root,
  }, nil
end

--- Refuse overlay mutation while any task, Critic Loop, approval wait, Task Graph, or Research Loop is active.
---@param ctrl Coagent.Controller?
--- Check whether any active execution (task, approvals, auxiliary request,
--- Critic Loop, Task Graph, or Research Loop) is currently running on `ctrl`.
--- Unlike `M.check_idle()`, this excludes dormant resumable states (`PAUSED`,
--- `WAITING_EXTERNAL`) so users can still switch away from delegated/paused
--- sessions while strictly blocking mid-flight workspace switches.
---@param ctrl Coagent.Controller?
---@return boolean ok, string? err
function M.check_active_execution(ctrl)
  if not ctrl then
    return true
  end
  if ctrl.busy and ctrl:busy() then
    return false, 'cannot change configuration overlay while a task is running or awaiting approval (stop or finish it first)'
  end
  if ctrl.pending_approval ~= nil or (type(ctrl._approval_queue) == 'table' and #ctrl._approval_queue > 0) then
    return false, 'cannot change configuration overlay while an approval prompt is pending'
  end
  if ctrl.pending_rescue ~= nil then
    return false, 'cannot change configuration overlay while a rescue prompt is pending'
  end
  if type(ctrl._aux_cancels) == 'table' and next(ctrl._aux_cancels) ~= nil then
    return false, 'cannot change configuration overlay while an auxiliary runtime request is in flight'
  end
  local t = ctrl.task
  if t and not t.finished and type(t.review_state) == 'table' and t.review_state.status == 'running' then
    return false, 'cannot change configuration overlay while Independent Review Loop is active'
  end
  if ctrl.graph_engine then
    local ge_active = (type(ctrl.graph_engine.active) == 'function' and ctrl.graph_engine:active())
      or (type(ctrl.graph_engine.run) == 'function' and (function(gr)
        return gr ~= nil and (gr.state == 'running' or gr.state == 'waiting_approval' or gr.state == 'pending_approval')
      end)(ctrl.graph_engine:run()))
    if ge_active then
      return false, 'cannot change configuration overlay while a Task Graph is active'
    end
  end
  if type(ctrl.research_loop) == 'table' then
    local rl_active = type(ctrl.research_loop.active) == 'function' and ctrl.research_loop:active()
      or (ctrl.research_loop.active == true)
    if rl_active then
      return false, 'cannot change configuration overlay while a Research Loop is active'
    end
  end
  return true
end

--- Refuse overlay mutation while any task, approval prompt/queue, auxiliary runtime
--- request, Prompt Director review, plan approval, Critic Loop, Task Graph,
--- autonomous `/loop`, Research Loop, or paused/waiting-external resumable task is active.
---@param ctrl Coagent.Controller?
---@return boolean ok, string? err
function M.check_idle(ctrl)
  if not ctrl then
    return true
  end
  local ok_act, aerr = M.check_active_execution(ctrl)
  if not ok_act then
    return false, aerr
  end
  if type(ctrl.director_pending) == 'function' and ctrl:director_pending() ~= nil then
    return false, 'cannot change configuration overlay while a Prompt Director review is pending'
  end
  if type(ctrl.plan_phase) == 'function' and ctrl:plan_phase() == 'ready' then
    return false, 'cannot change configuration overlay while a plan is awaiting approval'
  end
  local st = type(ctrl.state) == 'function' and ctrl:state() or nil
  if st == 'PAUSED' or st == 'WAITING_EXTERNAL' then
    return false, string.format('cannot change configuration overlay while a resumable task is %s (resume or stop it first)', st)
  end
  if type(ctrl.loop) == 'table' and type(ctrl.loop.active) == 'function' and ctrl.loop:active() then
    return false, 'cannot change configuration overlay while an autonomous /loop is active'
  end
  return true
end

--- Re-synchronize initialized Controller components after `config.options` changes
--- (load, reload, unload, or persistent settings reload) without mutating L4 session overrides.
---@param ctrl Coagent.Controller?
function M.sync_controller(ctrl)
  if not ctrl then
    return
  end
  -- Re-sync Workspace protected/writable globs from effective config
  if ctrl.ws and type(ctrl.ws.set_globs) == 'function' and type(ctrl.config) == 'table' then
    local auto_cfg = type(ctrl.config.auto) == 'table' and ctrl.config.auto or {}
    ctrl.ws:set_globs({
      protected_globs = auto_cfg.protected_globs,
      writable_globs = auto_cfg.writable_globs,
    })
  end
  -- Re-sync Permissions mode from L0..L2 config ONLY when the user has NOT set
  -- an explicit L4 session mode override (`session.mode_explicit == true`).
  if ctrl.permissions and type(ctrl.permissions.set_mode) == 'function' and type(ctrl.config) == 'table' then
    local explicit_mode = ctrl.session and ctrl.session.mode_explicit == true
    if not explicit_mode then
      local target_mode = ctrl.config.mode or 'supervised'
      local ok_m = ctrl.permissions:set_mode(target_mode, false)
      if not ok_m then
        ctrl.permissions:set_mode('supervised', false)
      end
      if ctrl.session then
        ctrl.session.mode = ctrl.permissions.mode
      end
    end
  end
  -- Re-sync Research Mode & Consolidation builtin skills from effective config + session
  if ctrl.skills and type(ctrl.skills.set_builtin_paths) == 'function' then
    local ok_res, Research = pcall(require, 'coagent.agent.research')
    if ok_res and Research.builtin_skill_paths then
      ctrl.skills:set_builtin_paths(Research.builtin_skill_paths(ctrl.config, ctrl.session))
    end
  end
  -- Clear cached model lookups so new model/runtime config takes effect immediately
  if type(ctrl.model_cache) == 'table' then
    ctrl.model_cache = {}
  end
  -- Drop stale external runtime session handles across config/overlay transitions
  if ctrl.session and type(ctrl.session.runtime_sessions) == 'table' then
    ctrl.session.runtime_sessions = {}
  end
  -- Notify UI/listeners using effective config + session (never overwrites session overrides)
  if ctrl.events and type(ctrl.events.emit) == 'function' then
    if ctrl.permissions and ctrl.permissions.mode then
      pcall(ctrl.events.emit, ctrl.events, 'mode', ctrl.permissions.mode)
    end
    if type(ctrl.research) == 'function' then
      pcall(ctrl.events.emit, ctrl.events, 'research', ctrl:research())
    end
    if type(ctrl.harness_profile) == 'function' then
      pcall(ctrl.events.emit, ctrl.events, 'harness', ctrl:harness_profile())
    end
    if type(ctrl.roles) == 'function' then
      pcall(ctrl.events.emit, ctrl.events, 'roles', ctrl:roles())
    end
    pcall(ctrl.events.emit, ctrl.events, 'config', ctrl.config)
  end
end

--- Compute full effective leaf-level diff between `before` and `after` so replacing
--- one overlay with another reports both newly applied keys AND keys restored to base.
---@param before any
---@param after any
---@param prefix string?
---@param out Coagent.SettingsChange[]?
---@return Coagent.SettingsChange[]
local function compute_diff(before, after, prefix, out)
  out = out or {}
  if vim.deep_equal(before, after) then
    return out
  end
  local b_is_obj = type(before) == 'table' and not is_list_tbl(before) and next(before) ~= nil
  local a_is_obj = type(after) == 'table' and not is_list_tbl(after) and next(after) ~= nil
  if b_is_obj and a_is_obj then
    local seen = {}
    for k in pairs(before) do seen[k] = true end
    for k in pairs(after) do seen[k] = true end
    local keys = vim.tbl_keys(seen)
    table.sort(keys)
    for _, k in ipairs(keys) do
      local p = prefix and (prefix .. '.' .. tostring(k)) or tostring(k)
      compute_diff(before[k], after[k], p, out)
    end
  else
    table.insert(out, { path = prefix or '(root)', old = before, value = after })
  end
  return out
end

--- Load and atomically apply a project configuration overlay JSON file.
--- Replaces any existing overlay (never accumulates across overlays).
---@param raw_path string
---@param opts {workspace_root:string, ctrl:Coagent.Controller?}?
---@return boolean ok, table|string result_or_err
function M.load(raw_path, opts)
  opts = opts or {}
  local ok_idle, ierr = M.check_idle(opts.ctrl)
  if not ok_idle then
    return false, ierr
  end
  local ws_root = opts.workspace_root or (opts.ctrl and opts.ctrl.ws and opts.ctrl.ws.root) or vim.fn.getcwd()
  local config = require('coagent.config')
  local base_opts, _, berr = config.build_base()
  if not base_opts then
    return false, 'cannot load overlay because persistent settings failed to read: ' .. tostring(berr)
  end
  local parsed, meta, rerr = M.read_file(raw_path, ws_root, {
    protected_globs = base_opts and base_opts.auto and base_opts.auto.protected_globs,
  })
  if not parsed then
    return false, rerr
  end

  local ok_val, verr = M.validate(parsed, base_opts, {
    workspace_root = meta.workspace_root,
    readonly = (opts.ctrl and opts.ctrl.effective_readonly and opts.ctrl:effective_readonly()) or (base_opts.mode == 'readonly'),
  })
  if not ok_val then
    return false, verr
  end

  local before_snapshot = vim.deepcopy(config.options)
  local candidate = vim.deepcopy(base_opts)
  M.apply(candidate, parsed)

  -- Commit atomically in place (preserves `config.options` & subtable references!)
  overlay_gen = overlay_gen + 1
  local base_rt_def, base_role_rts = build_base_runtime_meta(base_opts)
  state = {
    active = true,
    workspace_root = meta.workspace_root,
    path = meta.path,
    display_path = meta.display_path,
    sha256 = meta.sha256,
    loaded_at = os.time(),
    data = vim.deepcopy(parsed),
    base_runtime_default = base_rt_def,
    base_role_runtimes = base_role_rts,
  }
  require('coagent.agent.settings').sync(config.options, candidate)
  M.sync_controller(opts.ctrl)

  local changes = compute_diff(before_snapshot, config.options)
  return true, {
    overlay = M.get(),
    changes = changes,
  }
end

--- Re-read and atomically re-validate the currently active overlay file.
--- On failure, the previously active valid overlay remains untouched.
---@param opts {ctrl:Coagent.Controller?}?
---@return boolean ok, table|string result_or_err
function M.reload(opts)
  opts = opts or {}
  if not M.is_active() then
    return false, 'no configuration overlay is currently loaded'
  end
  local ok_idle, ierr = M.check_idle(opts.ctrl)
  if not ok_idle then
    return false, ierr
  end
  return M.load(state.display_path or state.path, {
    workspace_root = state.workspace_root,
    ctrl = opts.ctrl,
  })
end

--- Unload the active configuration overlay and restore L0..L2 atomically in place.
--- Does NOT modify `settings_file`, session history, or any ledger.
--- Fails cleanly without mutating config if L2 `settings_file` is corrupted/unreadable.
---@param opts {ctrl:Coagent.Controller?, force:boolean?}?
---@return boolean ok, table|string result_or_err
function M.unload(opts)
  opts = opts or {}
  if not opts.force then
    local ok_idle, ierr = M.check_idle(opts.ctrl)
    if not ok_idle then
      return false, ierr
    end
  end
  if not M.is_active() then
    return false, 'no configuration overlay is currently loaded'
  end
  local config = require('coagent.config')
  local base_opts, _, berr = config.build_base()
  if not base_opts then
    return false, 'cannot unload overlay safely because persistent settings failed to read: ' .. tostring(berr)
  end
  local prev = M.get()
  local before_snapshot = vim.deepcopy(config.options)
  M.reset()
  require('coagent.agent.settings').sync(config.options, base_opts)
  M.sync_controller(opts.ctrl)

  return true, {
    unloaded = prev,
    changes = compute_diff(before_snapshot, config.options),
  }
end

--- Enforce workspace isolation: if an overlay belongs to a different workspace,
--- safely unload it and restore L0..L2 before the new workspace runs.
---@param workspace_root string?
---@param ctrl Coagent.Controller?
---@param opts {force:boolean?, session_switch:boolean?}?
---@return boolean unloaded, table? prev, string? err
function M.ensure_workspace(workspace_root, ctrl, opts)
  if not M.is_active() or type(workspace_root) ~= 'string' or workspace_root == '' then
    return false, nil, nil
  end
  local real_ws = canonical_path(workspace_root)
  if real_ws and state.workspace_root and real_ws ~= state.workspace_root then
    if opts and opts.session_switch and not opts.force then
      local ok_act, aerr = M.check_active_execution(ctrl)
      if not ok_act then
        return false, nil, aerr
      end
      local ok, res = M.unload({ ctrl = ctrl, force = true })
      if ok then
        return true, res.unloaded, nil
      end
      return false, nil, tostring(res)
    end
    local ok, res = M.unload({ ctrl = ctrl, force = opts and opts.force == true })
    if ok then
      return true, res.unloaded, nil
    end
    return false, nil, tostring(res)
  end
  return false, nil, nil
end

--- List candidate `.json` files inside `workspace_root` for command completion.
---@param workspace_root string?
---@param lead string?
---@return string[]
function M.complete_paths(workspace_root, lead)
  local real_root = canonical_path(workspace_root)
  if not real_root or vim.fn.isdirectory(real_root) ~= 1 then
    return {}
  end
  lead = tostring(lead or '')
  local ws = nil
  local ok_ws, Workspace = pcall(require, 'coagent.tools.workspace')
  if ok_ws then
    local ok_cfg, cfg = pcall(require, 'coagent.config')
    local base = ok_cfg and cfg.build_base and cfg.build_base() or nil
    local pglobs = (base and base.auto and base.auto.protected_globs)
      or (ok_cfg and cfg.options and cfg.options.auto and cfg.options.auto.protected_globs)
    local ok_new, ws_or_err = pcall(Workspace.new, real_root, { protected_globs = pglobs })
    if not ok_new then
      return {}
    end
    ws = ws_or_err
  end
  local out = {}
  local skip = { ['.git'] = true, ['.coagent'] = true, node_modules = true, ['.venv'] = true, venv = true, __pycache__ = true, dist = true, build = true }
  local function walk(dir, prefix, depth)
    if depth > 4 or #out >= 60 then return end
    local sc = vim.uv.fs_scandir(dir)
    if not sc then return end
    while #out < 60 do
      local name, typ = vim.uv.fs_scandir_next(sc)
      if not name then break end
      if not skip[name] then
        local rel = prefix ~= '' and (prefix .. '/' .. name) or name
        if typ == 'directory' then
          walk(dir .. '/' .. name, rel, depth + 1)
        elseif name:lower():match('%.json$') and (lead == '' or vim.startswith(rel, lead)) then
          local chk = ws and ws:check(rel) or nil
          if not (chk and (not chk.inside or chk.protected)) then
            table.insert(out, rel)
          end
        end
      end
    end
  end
  walk(real_root, '', 0)
  table.sort(out)
  return out
end

--- Format `/config status` report showing persistent settings, overlay provenance,
--- effective configuration, and any L4 session overrides shadowing L3 overlay values.
---@param ctrl Coagent.Controller
---@return string
function M.format_status(ctrl)
  local Settings = require('coagent.agent.settings')
  local Roles = require('coagent.agent.roles')
  local config = require('coagent.config')
  local opts = config.options
  local sess = ctrl and ctrl.session or {}
  local ws_root = (ctrl and ctrl.ws and ctrl.ws.root) or state.workspace_root or vim.fn.getcwd()
  local spath = Settings.path(opts)
  local ov = M.get()

  local lines = { 'Configuration Status' }
  table.insert(lines, '  Overlay: ' .. (ov and ('active (' .. ov.display_path .. ')') or 'inactive'))
  table.insert(lines, '  Workspace: ' .. vim.fn.fnamemodify(ws_root, ':~'))
  table.insert(lines, '  Persistent settings: ' .. (spath and vim.fn.fnamemodify(spath, ':~') or '(off: settings_file = false)'))
  if ov then
    table.insert(lines, '  Configuration overlay: ' .. ov.display_path)
    table.insert(lines, '  Overlay SHA-256: ' .. tostring(ov.sha256))
  end

  local Runtime = require('coagent.runtime')
  local r = ctrl and ctrl.roles and ctrl:roles() or Roles.resolve(opts, sess, opts.model or 'auto')
  local function get_target(role_name)
    if ctrl and ctrl.role_target then
      return ctrl:role_target(role_name)
    end
    return Roles.resolve_role_target(opts, sess, role_name)
  end
  local function format_role_line(label, role_name)
    local tgt = get_target(role_name)
    local rt_disp = Runtime.display_name(tgt and tgt.runtime or 'native')
    local model_disp
    if tgt and type(tgt.model) == 'string' and tgt.model ~= '' then
      model_disp = tgt.model
    elseif tgt and tgt.runtime and tgt.runtime ~= 'native' then
      model_disp = '(runtime default)'
    else
      model_disp = '(unset)'
    end
    local tags = {}
    if tgt and role_name ~= 'builder' and not tgt.enabled then
      table.insert(tags, 'Off')
    end
    if tgt and tgt.source and tgt.source ~= 'default' and tgt.source ~= 'runtime_default' then
      table.insert(tags, tgt.source)
    end
    local suffix = #tags > 0 and (' [' .. table.concat(tags, ', ') .. ']') or ''
    return string.format('  %-18s%s (%s)%s', label .. ':', model_disp, rt_disp, suffix)
  end

  local max_rounds = (r.critic_opts and r.critic_opts.max_rounds) or 5
  local res_on = opts.research and opts.research.enabled == true
  if type(sess.research) == 'table' and sess.research.enabled ~= nil then
    res_on = sess.research.enabled == true
  end
  local graph_on = opts.graph and opts.graph.enabled == true
  if type(sess.graph_cfg) == 'table' and type(sess.graph_cfg.enabled) == 'boolean' then
    graph_on = sess.graph_cfg.enabled == true
  end
  local el_on = opts.evidence_loop and opts.evidence_loop.enabled == true
  if type(sess.evidence_loop_enabled) == 'boolean' then
    el_on = sess.evidence_loop_enabled == true
  end
  local route_mode = (sess.routing and sess.routing.mode) or (opts.routing and opts.routing.mode) or 'disabled'

  table.insert(lines, '')
  table.insert(lines, 'Effective configuration:')
  table.insert(lines, format_role_line('Builder', 'builder'))
  if r.lead_wanted then
    table.insert(lines, format_role_line('Lead', 'lead'))
  end
  table.insert(lines, format_role_line('Critic', 'critic'))
  table.insert(lines, format_role_line('Gate', 'gate'))
  table.insert(lines, format_role_line('Supervisor', 'supervisor'))
  table.insert(lines, format_role_line('Prompt Director', 'prompt_director'))
  table.insert(lines, format_role_line('Task Director', 'task_director'))
  table.insert(lines, '')
  table.insert(lines, '  Final Check: ' .. tostring(r.final_check))
  table.insert(lines, '  Max review rounds: ' .. tostring(max_rounds))
  table.insert(lines, '  Research Mode: ' .. (res_on and 'enabled' or 'disabled'))
  table.insert(lines, '  Task Graph: ' .. (graph_on and 'enabled' or 'disabled'))
  table.insert(lines, '  Evidence Loop: ' .. (el_on and 'enabled' or 'disabled'))
  table.insert(lines, '  Routing Mode: ' .. tostring(route_mode))

  -- Detect & surface L4 Session Overrides shadowing L3 Overlay values
  if ov and type(ov.data) == 'table' then
    local shadows = {}
    local sr = type(sess.roles) == 'table' and sess.roles or {}
    local ov_roles = type(ov.data.roles) == 'table' and ov.data.roles or {}
    local ov_rt = type(ov.data.runtime) == 'table' and ov.data.runtime or {}
    local ov_lim = type(ov.data.limits) == 'table' and ov.data.limits or {}
    if sr.final_check ~= nil and ov_roles.final_check ~= nil and sr.final_check ~= ov_roles.final_check then
      table.insert(shadows, string.format('  roles.final_check: session=%q overrides overlay=%q', tostring(sr.final_check), tostring(ov_roles.final_check)))
    end
    if sr.preset ~= nil and ov_roles.preset ~= nil and sr.preset ~= ov_roles.preset then
      table.insert(shadows, string.format('  roles.preset: session=%q overrides overlay=%q', tostring(sr.preset), tostring(ov_roles.preset)))
    end
    if sr.critic_model ~= nil and ov_roles.critic_model ~= nil and sr.critic_model ~= ov_roles.critic_model then
      table.insert(shadows, string.format('  roles.critic_model: session=%q overrides overlay=%q', tostring(sr.critic_model), tostring(ov_roles.critic_model)))
    end
    if sr.builder_runtime ~= nil and ov_roles.builder_runtime ~= nil and sr.builder_runtime ~= ov_roles.builder_runtime then
      table.insert(shadows, string.format('  roles.builder_runtime: session=%q overrides overlay=%q', tostring(sr.builder_runtime), tostring(ov_roles.builder_runtime)))
    end
    if sr.critic_runtime ~= nil and ov_roles.critic_runtime ~= nil and sr.critic_runtime ~= ov_roles.critic_runtime then
      table.insert(shadows, string.format('  roles.critic_runtime: session=%q overrides overlay=%q', tostring(sr.critic_runtime), tostring(ov_roles.critic_runtime)))
    end
    if sess.runtime ~= nil and ov_rt.default ~= nil and sess.runtime ~= ov_rt.default then
      table.insert(shadows, string.format('  runtime.default: session=%q overrides overlay=%q', tostring(sess.runtime), tostring(ov_rt.default)))
    end
    if sess.model ~= nil and ov.data.model ~= nil and sess.model ~= ov.data.model then
      table.insert(shadows, string.format('  model: session=%q overrides overlay=%q', tostring(sess.model), tostring(ov.data.model)))
    end
    if type(sess.research) == 'table' and sess.research.enabled ~= nil and type(ov.data.research) == 'table' and ov.data.research.enabled ~= nil and sess.research.enabled ~= ov.data.research.enabled then
      table.insert(shadows, string.format('  research.enabled: session=%s overrides overlay=%s', tostring(sess.research.enabled), tostring(ov.data.research.enabled)))
    end
    if type(sess.graph_cfg) == 'table' and type(sess.graph_cfg.enabled) == 'boolean' and type(ov.data.graph) == 'table' and ov.data.graph.enabled ~= nil and sess.graph_cfg.enabled ~= ov.data.graph.enabled then
      table.insert(shadows, string.format('  graph.enabled: session=%s overrides overlay=%s', tostring(sess.graph_cfg.enabled), tostring(ov.data.graph.enabled)))
    end
    if type(sess.evidence_loop_enabled) == 'boolean' and type(ov.data.evidence_loop) == 'table' and ov.data.evidence_loop.enabled ~= nil and sess.evidence_loop_enabled ~= ov.data.evidence_loop.enabled then
      table.insert(shadows, string.format('  evidence_loop.enabled: session=%s overrides overlay=%s', tostring(sess.evidence_loop_enabled), tostring(ov.data.evidence_loop.enabled)))
    end
    if type(sess.budget) == 'table' then
      local bmap = { tokens = 'max_task_tokens', credits = 'max_task_credits', session_tokens = 'max_session_tokens' }
      for sk, lk in pairs(bmap) do
        if sess.budget[sk] ~= nil and ov_lim[lk] ~= nil and sess.budget[sk] ~= ov_lim[lk] then
          table.insert(shadows, string.format('  limits.%s: session.budget.%s=%s overrides overlay=%s', lk, sk, tostring(sess.budget[sk]), tostring(ov_lim[lk])))
        end
      end
    end
    if #shadows > 0 then
      table.insert(lines, '')
      table.insert(lines, 'Session overrides taking precedence over overlay (use /new default to reset session overrides):')
      vim.list_extend(lines, shadows)
    end
    table.insert(lines, '')
    table.insert(lines, 'Persistent settings have not been modified.')
  end

  return table.concat(lines, '\n')
end

return M
