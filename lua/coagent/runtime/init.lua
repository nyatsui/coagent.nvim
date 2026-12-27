--- Runtime Adapter Interface & Registry for Runtime-Agnostic Orchestration.
---
--- Separates coagent's outer Orchestration Layer (Task Graph, Evidence Loop,
--- Research Ledger, Experiment Lifecycle, Ledger Audit, Verified Consolidation,
--- Counterfactual Routing) from pluggable Execution Runtimes:
---   - `native`      : existing coagent harness + GitHub Copilot / Mock backend
---   - `codex`       : official OpenAI Codex App Server (`codex app-server`)
---   - `antigravity` : official Google Antigravity (`agy acp` / `agy --print --output-format stream-json`)
---   - `claude_code` : reserved/held stub pending Anthropic OSS distribution terms
---
--- Invariants (Phase 10):
---   - Official auth & harnesses only (never extract OAuth tokens or bypass limits).
---   - Unknown usage/cost is reported as `nil` / `unknown = true`, never fabricated as `0`.
---   - Forced readonly tasks are refused on runtimes without `readonly_enforcement`.
---   - Context packets are bounded, selective, secret-redacted, and never dump the full Ledger.
local util = require('coagent.core.util')

local M = {}

---@class Coagent.RuntimeCapabilities
---@field streaming boolean
---@field session_resume boolean
---@field cancellation boolean
---@field approval_events boolean
---@field structured_results boolean
---@field usage_reporting boolean
---@field readonly_enforcement boolean

M.DEFAULT_CAPABILITIES = {
  streaming = false,
  session_resume = false,
  cancellation = false,
  approval_events = false,
  structured_results = false,
  usage_reporting = false,
  readonly_enforcement = false,
}

M.BILLING_UNITS = {
  native = 'copilot_credits',
  codex = 'openai_subscription',
  antigravity = 'google_antigravity',
  claude_code = 'anthropic_subscription',
}

M.DISPLAY_NAMES = {
  native = 'Copilot',
  codex = 'Codex',
  antigravity = 'Antigravity',
  claude_code = 'Claude Code',
}

---@param rt_id string?
---@return string
function M.display_name(rt_id)
  if type(rt_id) ~= 'string' or rt_id == '' then
    return 'Copilot'
  end
  local known = M.DISPLAY_NAMES[rt_id]
  if known then
    return known
  end
  local rt = M.get(rt_id)
  if rt and type(rt.label) == 'string' and rt.label ~= '' then
    return rt.label
  end
  return rt_id
end

local registry = {}
local builtins_loaded = false

local function load_builtins()
  if builtins_loaded then
    return
  end
  builtins_loaded = true
  for _, mod in ipairs({
    'coagent.runtime.native',
    'coagent.runtime.codex',
    'coagent.runtime.antigravity',
    'coagent.runtime.claude_code',
  }) do
    local ok, adapter = pcall(require, mod)
    if ok and type(adapter) == 'table' and type(adapter.id) == 'string' then
      registry[adapter.id] = adapter
    end
  end
end

--- Normalize a capability table so every key is an explicit boolean.
---@param caps table?
---@return Coagent.RuntimeCapabilities
function M.normalize_capabilities(caps)
  local out = {}
  for k, def in pairs(M.DEFAULT_CAPABILITIES) do
    if type(caps) == 'table' and caps[k] ~= nil then
      out[k] = caps[k] == true
    else
      out[k] = def
    end
  end
  return out
end

--- Register a runtime adapter (used by built-ins, user extensions, and test mocks).
---@param adapter table
---@return boolean ok, string? err
function M.register(adapter)
  load_builtins()
  if type(adapter) ~= 'table' or type(adapter.id) ~= 'string' or adapter.id == '' then
    return false, 'runtime adapter requires a non-empty string id'
  end
  if type(adapter.available) ~= 'function' or type(adapter.start) ~= 'function' then
    return false, 'runtime adapter "' .. adapter.id .. '" must implement available() and start()'
  end
  local raw_caps = type(adapter.capabilities) == 'function' and adapter.capabilities() or adapter.capabilities
  adapter.capabilities = M.normalize_capabilities(raw_caps)
  registry[adapter.id] = adapter
  return true
end

--- Unregister a custom runtime adapter (mainly for tests).
---@param id string
function M.unregister(id)
  if id and id ~= 'native' and id ~= 'codex' and id ~= 'antigravity' and id ~= 'claude_code' then
    registry[id] = nil
  end
end

--- Look up a runtime adapter by ID.
---@param id string?
---@return table?
function M.get(id)
  load_builtins()
  if type(id) ~= 'string' or id == '' then
    return nil
  end
  return registry[id:lower()] or registry[id]
end

--- Ordered list of all registered runtimes (`native` first, then external runtimes).
---@return table[]
function M.list()
  load_builtins()
  local order = { native = 1, codex = 2, antigravity = 3, claude_code = 4 }
  local out = {}
  for _, rt in pairs(registry) do
    table.insert(out, rt)
  end
  table.sort(out, function(a, b)
    local oa, ob = order[a.id] or 50, order[b.id] or 50
    if oa ~= ob then
      return oa < ob
    end
    return a.id < b.id
  end)
  return out
end

--- Resolve effective runtime config with safe defaults.
---@param config table?
---@return table
function M.resolve_config(config)
  local rt = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime or {}
  return {
    default = type(rt.default) == 'string' and rt.default ~= '' and rt.default or 'native',
    allowed_runtimes = type(rt.allowed_runtimes) == 'table' and rt.allowed_runtimes or nil,
    project_policies = type(rt.project_policies) == 'table' and rt.project_policies or {},
    use_for_orchestration = rt.use_for_orchestration ~= false,
    strict_readonly_orchestration = rt.strict_readonly_orchestration == true,
    share_ledger = rt.share_ledger ~= false,
    share_experiments = rt.share_experiments ~= false,
    max_context_bytes = tonumber(rt.max_context_bytes) or 12000,
    confirm_external_context = rt.confirm_external_context == true,
    approval_timeout_ms = tonumber(rt.approval_timeout_ms) or 120000,
    default_timeout_ms = tonumber(rt.default_timeout_ms) or 900000,
    idle_timeout_ms = (rt.idle_timeout_ms ~= nil and tonumber(rt.idle_timeout_ms)) or 300000,
    tool_idle_timeout_ms = (rt.tool_idle_timeout_ms ~= nil and tonumber(rt.tool_idle_timeout_ms)) or 0,
    aux_timeout_ms = tonumber(rt.aux_timeout_ms) or 300000,
    routing_policy = type(rt.routing_policy) == 'string' and rt.routing_policy or 'manual',
    codex = type(rt.codex) == 'table' and rt.codex or {},
    antigravity = type(rt.antigravity) == 'table' and rt.antigravity or {},
    claude_code = type(rt.claude_code) == 'table' and rt.claude_code or {},
    _watchdog_clock = rt._watchdog_clock,
    _watchdog_timer_factory = rt._watchdog_timer_factory,
  }
end

--- Resolve hard, idle, tool-idle, and approval timeouts for an external runtime call.
--- Precedence (most specific wins; explicit `0` disables idle timeout cleanly):
---   task override > role override (`config.roles.<role>`) > runtime config (`config.runtime.<rt>`) > global runtime defaults.
---@param rt_id string
---@param config table?
---@param task table?
---@return {hard_timeout_ms:number, idle_timeout_ms:number, tool_idle_timeout_ms:number, approval_timeout_ms:number}
function M.resolve_timeouts(rt_id, config, task)
  task = type(task) == 'table' and task or {}
  local rcfg = M.resolve_config(config)
  local rt_tbl = (type(config) == 'table' and type(config.runtime) == 'table' and type(config.runtime[rt_id]) == 'table')
      and config.runtime[rt_id]
    or {}
  local role_tbl = {}
  if type(task.role) == 'string' and type(config) == 'table' and type(config.roles) == 'table' then
    local r = config.roles[task.role]
    if type(r) == 'table' then
      role_tbl = r
    elseif task.role == 'supervisor' and type(config.roles.supervisor_opts) == 'table' then
      role_tbl = config.roles.supervisor_opts
    end
  end

  local function pick_num(...)
    local n = select('#', ...)
    for i = 1, n do
      local v = select(i, ...)
      if v ~= nil then
        local num = tonumber(v)
        if num ~= nil then
          return num
        end
      end
    end
    return nil
  end

  local default_hard = task.aux_command and rcfg.aux_timeout_ms or rcfg.default_timeout_ms
  return {
    hard_timeout_ms = pick_num(task.timeout_ms, role_tbl.timeout_ms, rt_tbl.timeout_ms, default_hard, 900000),
    idle_timeout_ms = pick_num(task.idle_timeout_ms, role_tbl.idle_timeout_ms, rt_tbl.idle_timeout_ms, rcfg.idle_timeout_ms, 300000),
    tool_idle_timeout_ms = pick_num(task.tool_idle_timeout_ms, role_tbl.tool_idle_timeout_ms, rt_tbl.tool_idle_timeout_ms, rcfg.tool_idle_timeout_ms, 0),
    approval_timeout_ms = pick_num(task.approval_timeout_ms, role_tbl.approval_timeout_ms, rt_tbl.approval_timeout_ms, rcfg.approval_timeout_ms, 120000),
  }
end

--- Normalize a path strictly (no trailing slash except `/`) and return BOTH
--- logical normalized form and physical symlink-resolved form so symlinks can
--- NEVER bypass `project_policies` and sibling prefixes (e.g. `/repo` vs `/repo2`)
--- NEVER collide.
---@param p string
---@return string[] forms
local function path_forms(p)
  local norm = vim.fs.normalize(p)
  if #norm > 1 then
    norm = norm:gsub('/+$', '')
  end
  local real = vim.uv.fs_realpath(norm)
  if real and #real > 1 then
    real = real:gsub('/+$', '')
  end
  if real and real ~= norm then
    return { real, norm }
  end
  return { norm }
end

local function path_within_boundary(cand, prefix)
  if cand == prefix then
    return true
  end
  if prefix == '/' then
    return vim.startswith(cand, '/')
  end
  return vim.startswith(cand, prefix .. '/')
end

--- Resolve per-project policy matching `workspace_root` (longest matching prefix wins).
--- Checks both logical and symlink-resolved paths with strict directory boundary matching.
---@param config table?
---@param workspace_root string?
---@return table? policy, string? matched_prefix
function M.project_policy(config, workspace_root)
  if type(workspace_root) ~= 'string' or workspace_root == '' then
    return nil, nil
  end
  local cfg = M.resolve_config(config)
  local ws_forms = path_forms(workspace_root)
  local best_pol, best_prefix = nil, ''
  for raw_prefix, pol in pairs(cfg.project_policies or {}) do
    if type(raw_prefix) == 'string' and raw_prefix ~= '' and type(pol) == 'table' then
      local p_forms = path_forms(raw_prefix)
      for _, wf in ipairs(ws_forms) do
        for _, pf in ipairs(p_forms) do
          if path_within_boundary(wf, pf) and #pf > #best_prefix then
            best_prefix = pf
            best_pol = pol
          end
        end
      end
    end
  end
  return best_pol, best_prefix ~= '' and best_prefix or nil
end

--- Check availability & live capabilities for a runtime ID.
---@param id string
---@param config table?
---@return {id:string, available:boolean, reason:string?, version:string?, held:boolean, kind:string, billing_unit:string, capabilities:Coagent.RuntimeCapabilities, transport:string?}
function M.probe(id, config)
  local rt = M.get(id)
  if not rt then
    return {
      id = tostring(id or '?'),
      available = false,
      reason = 'unknown runtime: ' .. tostring(id),
      held = false,
      kind = 'unknown',
      billing_unit = 'unknown',
      capabilities = M.normalize_capabilities(nil),
    }
  end
  local ok, info = rt.available(config or {})
  local caps = type(rt.capabilities) == 'function' and rt.capabilities(config or {}) or rt.capabilities
  if type(info) == 'table' and type(info.capabilities) == 'table' then
    caps = info.capabilities
  end
  return {
    id = rt.id,
    label = rt.label or rt.id,
    available = ok == true and not rt.held,
    reason = type(info) == 'string' and info or (type(info) == 'table' and info.reason or nil),
    version = type(info) == 'table' and info.version or rt.version,
    transport = type(info) == 'table' and info.transport or rt.transport,
    held = rt.held == true,
    kind = rt.kind or (rt.id == 'native' and 'native' or 'external'),
    billing_unit = rt.billing_unit or M.BILLING_UNITS[rt.id] or 'unknown',
    capabilities = M.normalize_capabilities(caps),
  }
end

--- Probe all registered runtimes in display order.
---@param config table?
---@return table[]
function M.probe_all(config)
  local out = {}
  for _, rt in ipairs(M.list()) do
    table.insert(out, M.probe(rt.id, config))
  end
  return out
end

--- Enforce Phase 10 security, terms, allowlist, and readonly capability rules
--- before dispatching a task to a runtime.
---@param id string
---@param config table?
---@param opts {readonly:boolean?, require_approval_events:boolean?}?
---@return boolean ok, string? err, table? probe_info
function M.check_policy(id, config, opts)
  opts = opts or {}
  local rt = M.get(id)
  if not rt then
    return false, 'unknown runtime: ' .. tostring(id)
  end
  if rt.held then
    return false, string.format('runtime "%s" is held: %s', rt.id, tostring(rt.hold_reason or 'pending official OSS terms confirmation'))
  end
  local cfg = M.resolve_config(config)
  local proj_pol, matched_prefix = M.project_policy(config, opts.workspace_root)
  if proj_pol then
    if proj_pol.allow_external == false and rt.id ~= 'native' then
      return false, string.format('external runtime "%s" is disabled for project "%s" (runtime.project_policies)', rt.id, tostring(matched_prefix))
    end
    if type(proj_pol.allowed_runtimes) == 'table' then
      local permitted = false
      for _, allowed in ipairs(proj_pol.allowed_runtimes) do
        if allowed == rt.id then
          permitted = true
          break
        end
      end
      if not permitted then
        return false, string.format('runtime "%s" is not permitted for project "%s" (allowed: %s)', rt.id, tostring(matched_prefix), table.concat(proj_pol.allowed_runtimes, ', '))
      end
    end
  end
  if cfg.allowed_runtimes and #cfg.allowed_runtimes > 0 and rt.id ~= 'native' then
    local permitted = false
    for _, allowed in ipairs(cfg.allowed_runtimes) do
      if allowed == rt.id then
        permitted = true
        break
      end
    end
    if not permitted then
      return false, string.format('runtime "%s" is not in runtime.allowed_runtimes', rt.id)
    end
  end
  local info = M.probe(rt.id, config)
  if not info.available then
    return false, string.format('runtime "%s" is unavailable: %s', rt.id, tostring(info.reason or 'not installed or not configured')), info
  end
  if opts.readonly and not info.capabilities.readonly_enforcement then
    return false, string.format('runtime "%s" cannot guarantee readonly enforcement; refusing forced readonly task (use native runtime or a readonly-capable runtime)', rt.id), info
  end
  return true, nil, info
end

--- Determine whether a role requires OS/sandbox readonly enforcement under the
--- current config/opts (`strict_readonly_orchestration` applies to all
--- orchestration roles; explicit `readonly`/`strict_readonly` applies to all).
---@param role string?
---@param config table?
---@param opts {readonly:boolean?, strict_readonly:boolean?}?
---@return boolean
function M.role_requires_readonly(role, config, opts)
  opts = opts or {}
  if opts.readonly == true or opts.strict_readonly == true then
    return true
  end
  local Roles = require('coagent.agent.roles')
  local canon = Roles.canonical_role(role or 'builder')
  if Roles.ORCHESTRATION_ROLES[canon] then
    local rcfg = M.resolve_config(config)
    if rcfg.strict_readonly_orchestration == true then
      return true
    end
  end
  return false
end

--- Unified role-aware runtime policy check shared by model catalog listing,
--- `:CoagentModel` / `Controller:set_role_target`, `problem()` checks, and
--- execution dispatch (`Controller:orchestration_backend`, `submit`, `GraphEngine`).
--- Guarantees 100% consistent allow/deny behavior across listing, selection, and
--- execution — including `strict_readonly_orchestration`, `use_for_orchestration`,
--- `allowed_runtimes`, `project_policies`, `held`, and `readonly_enforcement`.
---@param id string
---@param role string?
---@param config table?
---@param opts {workspace_root:string?, readonly:boolean?, strict_readonly:boolean?}?
---@return boolean ok, string? err, table? probe_info
function M.check_role_policy(id, role, config, opts)
  opts = opts or {}
  local Roles = require('coagent.agent.roles')
  local canon = Roles.canonical_role(role or 'builder')
  if id ~= 'native' and not Roles.supports_external_runtime(canon) then
    return false, string.format('role %q only supports native runtime (external runtime %q is unsupported for this role)', canon, tostring(id))
  end
  local rcfg = M.resolve_config(config)
  if id ~= 'native' and Roles.ORCHESTRATION_ROLES[canon] and rcfg.use_for_orchestration == false then
    return false, 'external runtime orchestration is disabled (runtime.use_for_orchestration = false)'
  end
  local req_ro = M.role_requires_readonly(canon, config, opts)
  return M.check_policy(id, config, {
    workspace_root = opts.workspace_root,
    readonly = req_ro,
  })
end

--- Build a bounded, selective, secret-redacted context packet for an external
--- runtime — reusing existing ResearchLedger.digest, RepoIntel capabilities,
--- TaskSpec, and Experiment summaries without ever dumping the entire Ledger or
--- leaking credentials/account info.
---@param ctrl Coagent.Controller
---@param prompt string
---@param opts {task_spec:table?, graph_node_id:string?, objective:string?, verification:table?, readonly:boolean?, max_bytes:integer?, runtime_id:string?}?
---@return {prompt:string, context_bytes:integer, sections:string[], shared_sources:string[], redacted:boolean}
function M.build_context_packet(ctrl, prompt, opts)
  opts = opts or {}
  local cfg = M.resolve_config(ctrl and ctrl.config or nil)
  local max_bytes = math.max(1000, tonumber(opts.max_bytes) or cfg.max_context_bytes or 12000)
  local parts = {}
  local sections = {}
  local shared_sources = {}
  local used = 0

  local function push(tag, title, body)
    if type(body) ~= 'string' or vim.trim(body) == '' then
      return
    end
    local safe = util.redact(vim.trim(body))
    local block = string.format('<%s title="%s">\n%s\n</%s>', tag, title, safe, tag)
    if used + #block > max_bytes then
      local room = max_bytes - used - 64
      if room < 120 then
        return
      end
      block = string.format('<%s title="%s" truncated="true">\n%s\n</%s>', tag, title, util.clip(safe, room), tag)
    end
    table.insert(parts, block)
    table.insert(sections, tag)
    used = used + #block + 2
  end

  -- 1. Structured Task Spec / Graph Node metadata (if present)
  if type(opts.task_spec) == 'table' then
    local ok_ts, TS = pcall(require, 'coagent.agent.task_spec')
    if ok_ts and TS.format_for_execution then
      push('task_spec', 'Task Specification', TS.format_for_execution(opts.task_spec))
    end
  end
  if opts.graph_node_id then
    push('graph_node', 'Task Graph Node', 'Graph Node ID: ' .. tostring(opts.graph_node_id) .. (opts.objective and ('\nObjective: ' .. tostring(opts.objective)) or ''))
  end
  if type(opts.verification) == 'table' and #opts.verification > 0 then
    local vlines = {}
    for _, v in ipairs(opts.verification) do
      table.insert(vlines, '- ' .. tostring(v.command or v.criterion or v.path or v.kind or vim.inspect(v)))
    end
    push('verification_requirements', 'Objective Verification Criteria', table.concat(vlines, '\n'))
  end

  -- Strict non-weakening global sharing policy (P0-1):
  -- If global `runtime.share_ledger = false` (or `share_experiments = false`),
  -- NO caller `opts` can override it to `true`!
  local allow_ledger = (cfg.share_ledger ~= false) and (opts.share_ledger ~= false)
  local allow_experiments = (cfg.share_experiments ~= false) and (opts.share_experiments ~= false)
  local sctx = type(opts.structured_context) == 'table' and opts.structured_context or nil

  -- 2. Selective Ledger & Research Ledger digest (STRICTLY gated on `allow_ledger`!)
  if allow_ledger then
    if sctx and type(sctx.ledger_digest) == 'string' and vim.trim(sctx.ledger_digest) ~= '' then
      push('project_ledger', 'Project Ledger Digest', sctx.ledger_digest)
      table.insert(shared_sources, 'ledger:project_digest')
    end
    if sctx and type(sctx.research_digest) == 'string' and vim.trim(sctx.research_digest) ~= '' then
      push('research_ledger', 'Research Ledger Digest', sctx.research_digest)
      table.insert(shared_sources, 'ledger:research_context')
    end
    if ctrl and ctrl.ledger and ctrl.ledger:enabled() and ctrl.ledger:exists() then
      local ok_ri, RepoIntel = pcall(require, 'coagent.agent.repo_intel')
      if ok_ri and RepoIntel.digest_capabilities then
        local cap_d = RepoIntel.digest_capabilities(ctrl.ledger)
        if cap_d and cap_d ~= '' then
          push('capabilities', 'Existing Capabilities (reuse before reimplementing)', cap_d)
          table.insert(shared_sources, 'ledger:capabilities')
        end
      end
      if not (sctx and type(sctx.research_digest) == 'string' and vim.trim(sctx.research_digest) ~= '') then
        local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
        if ok_rl and RL.digest then
          local rd = RL.digest(ctrl.ledger, {
            query = prompt,
            max_bytes = math.min(2600, math.floor(max_bytes * 0.35)),
            exp_log = ctrl.experiments,
          })
          if rd and rd ~= '' then
            push('research_ledger_digest', 'Relevant Research Ledger Digest (past findings, refuted hypotheses, caveats)', rd)
            table.insert(shared_sources, 'ledger:research_digest')
          end
        end
      end
    end
  end

  -- 3. Compact recent active experiments table (STRICTLY gated on `allow_experiments`!)
  if allow_experiments and ctrl and ctrl.experiments and ctrl.experiments:enabled() then
    local recent = ctrl.experiments:list()
    if #recent > 0 then
      local tail = #recent > 5 and vim.list_slice(recent, #recent - 4, #recent) or recent
      local elines = {}
      for _, e in ipairs(tail) do
        local mparts = {}
        for _, k in ipairs(e.metric_order or {}) do
          table.insert(mparts, string.format('%s=%s', k, tostring(e.metrics and e.metrics[k])))
        end
        table.insert(elines, string.format('- EXP-#%d [%s]: `%s`%s', e.id, tostring(e.status or '?'), util.ellipsize(e.command or '', 80), #mparts > 0 and (' (' .. table.concat(mparts, ', ') .. ')') or ''))
      end
      push('recent_experiments', 'Recent Active Experiments', table.concat(elines, '\n'))
      table.insert(shared_sources, 'experiments:recent_active')
    end
  end

  -- 4. Execution constraints (readonly / lean coding / non-fabricating honesty)
  local constraints = {
    '- Prefer existing project capabilities and implement the smallest complete verified solution.',
    '- Do not fabricate test results or metrics; report exact observed outcomes.',
  }
  if opts.readonly then
    table.insert(constraints, 1, '- STRICT READ-ONLY TASK: Do NOT modify, create, or delete files or run mutating commands.')
  end
  if type(opts.extra) == 'string' and vim.trim(opts.extra) ~= '' then
    push('extra_context', 'Additional Task Guidance', opts.extra)
  end
  push('orchestration_constraints', 'Coagent Orchestration Constraints', table.concat(constraints, '\n'))

  local raw_prompt = tostring(prompt or '')
  local safe_prompt = util.redact(raw_prompt)
  local prompt_truncated = false
  local wrapper_overhead = #parts > 0 and (#table.concat(parts, '\n\n') + #'\n\n<user_task>\n\n</user_task>') or 0
  if opts.strict_max_bytes ~= false and (wrapper_overhead + #safe_prompt) > max_bytes then
    -- Preserve user task priority: drop auxiliary context blocks from the end first if needed,
    -- then bound `safe_prompt` so the TOTAL context packet strictly respects `max_bytes`.
    while #parts > 0 and (wrapper_overhead + math.min(#safe_prompt, math.floor(max_bytes * 0.6))) > max_bytes do
      table.remove(parts)
      table.remove(sections)
      wrapper_overhead = #parts > 0 and (#table.concat(parts, '\n\n') + #'\n\n<user_task>\n\n</user_task>') or 0
    end
    local room = math.max(128, max_bytes - wrapper_overhead)
    if #safe_prompt > room then
      local marker = '\n... [prompt truncated to respect runtime.max_context_bytes] ...\n'
      local avail = math.max(32, room - #marker)
      local head = math.floor(avail * 0.7)
      local tail = avail - head
      safe_prompt = safe_prompt:sub(1, head) .. marker .. (tail > 0 and safe_prompt:sub(-tail) or '')
      prompt_truncated = true
    end
  end
  local assembled = #parts > 0
      and (table.concat(parts, '\n\n') .. '\n\n<user_task>\n' .. safe_prompt .. '\n</user_task>')
    or safe_prompt

  return {
    prompt = assembled,
    context_bytes = #assembled,
    sections = sections,
    shared_sources = shared_sources,
    redacted = (safe_prompt ~= raw_prompt),
    prompt_truncated = prompt_truncated,
  }
end

--- Normalize a runtime execution result into coagent's standard RuntimeResult shape.
--- Unknown token/usage numbers remain `nil` with `usage.unknown = true` (NEVER 0!).
---@param raw table?
---@param rt_id string
---@param meta table?
---@return table
function M.normalize_result(raw, rt_id, meta)
  raw = type(raw) == 'table' and raw or {}
  meta = type(meta) == 'table' and meta or {}
  local u = type(raw.usage) == 'table' and raw.usage or nil
  local norm_usage
  if u and (tonumber(u.input_tokens) or tonumber(u.output_tokens) or tonumber(u.total_tokens)) then
    local inp = tonumber(u.input_tokens)
    local out = tonumber(u.output_tokens)
    local tot = tonumber(u.total_tokens) or ((inp or 0) + (out or 0))
    norm_usage = {
      input_tokens = inp,
      output_tokens = out,
      cached_tokens = tonumber(u.cached_tokens),
      cache_write_tokens = tonumber(u.cache_write_tokens),
      reasoning_tokens = tonumber(u.reasoning_tokens or u.thought_tokens),
      total_tokens = tot,
      cache_accounting = u.cache_accounting or (rt_id == 'antigravity' and 'exclusive' or 'inclusive'),
      unknown = false,
    }
  else
    norm_usage = {
      input_tokens = nil,
      output_tokens = nil,
      cached_tokens = nil,
      total_tokens = nil,
      unknown = true,
    }
  end

  local status = tostring(raw.status or (raw.cancelled and 'cancelled') or (raw.error and 'failed') or 'completed')
  return {
    runtime = rt_id,
    version = raw.version or meta.version,
    model = raw.model or meta.model,
    requested_model = raw.requested_model,
    model_fallback = raw.model_fallback == true,
    effort_fallback = raw.effort_fallback == true,
    notices = type(raw.notices) == 'table' and raw.notices or {},
    stop_reason = raw.stop_reason,
    session_id = raw.session_id or meta.session_id,
    billing_unit = raw.billing_unit or M.BILLING_UNITS[rt_id] or 'unknown',
    status = status,
    text = tostring(raw.text or raw.output or ''),
    changed_files = type(raw.changed_files) == 'table' and raw.changed_files or {},
    test_results = type(raw.test_results) == 'table' and raw.test_results or {},
    artifacts = type(raw.artifacts) == 'table' and raw.artifacts or {},
    error = raw.error,
    rate_limited = raw.rate_limited == true,
    cancelled = raw.cancelled == true,
    timeout_kind = raw.timeout_kind,
    last_activity_ago_ms = tonumber(raw.last_activity_ago_ms),
    last_activity_kind = raw.last_activity_kind,
    usage = norm_usage,
    duration_ms = tonumber(raw.duration_ms) or meta.duration_ms,
    approvals = type(raw.approvals) == 'table' and raw.approvals or {},
    self_reported_only = (rt_id ~= 'native'),
  }
end

--- Extract a canonical Usage payload from a normalized RuntimeResult, preserving
--- all token breakdown fields (`cache_write_tokens`, `reasoning_tokens`, `cache_accounting`)
--- consistently across Controller, GraphEngine, and auxiliary orchestration calls.
---@param res table?
---@return table?
function M.extract_usage_payload(res)
  local u = type(res) == 'table' and type(res.usage) == 'table' and res.usage or nil
  if not u or u.unknown == true then
    return nil
  end
  local inp = tonumber(u.input_tokens)
  local out = tonumber(u.output_tokens)
  local tot = tonumber(u.total_tokens)
  if not inp and not out and not tot then
    return nil
  end
  return {
    input_tokens = inp or 0,
    output_tokens = out or 0,
    cached_tokens = tonumber(u.cached_tokens) or 0,
    cache_write_tokens = tonumber(u.cache_write_tokens),
    reasoning_tokens = tonumber(u.reasoning_tokens or u.thought_tokens),
    total_tokens = tot or ((inp or 0) + (out or 0)),
    cache_accounting = u.cache_accounting,
  }
end

--- Snapshot workspace file hashes before/after an external runtime runs so
--- coagent objectively observes real filesystem changes instead of trusting
--- self-reported file lists alone.
---@param ws Coagent.Workspace
---@return table<string,string> snapshot
function M.snapshot_workspace_files(ws)
  local snap = {}
  if not ws or not ws.root then
    return snap
  end
  local ok_l, Ledger = pcall(require, 'coagent.agent.ledger')
  local paths = ok_l and Ledger.list_files(ws.root) or {}
  for _, rel in ipairs(paths) do
    local info = ws:check(rel)
    if info and info.inside and not info.symlink_escape and info.exists and not info.is_dir then
      local target = info.real or info.abs
      local st = vim.uv.fs_stat(target)
      if st then
        if not info.protected and (st.size or 0) <= 512 * 1024 then
          local body = util.read_file(target)
          if body ~= nil then
            snap[rel] = util.sha256(body)
          end
        else
          -- Large (>512KB) or protected files: track size + mtime metadata without reading contents
          local mt = st.mtime or {}
          snap[rel] = string.format('meta:%d:%d.%d', st.size or 0, mt.sec or 0, mt.nsec or 0)
        end
      end
    end
  end
  return snap
end

--- Diff two workspace snapshots to produce objectively observed changed/added/deleted paths.
---@param before table<string,string>
---@param after table<string,string>
---@return {changed:string[], added:string[], deleted:string[], all:string[]}
function M.diff_workspace_snapshots(before, after)
  local changed, added, deleted, all = {}, {}, {}, {}
  for p, h in pairs(after or {}) do
    if before[p] == nil then
      table.insert(added, p)
      table.insert(all, p)
    elseif before[p] ~= h then
      table.insert(changed, p)
      table.insert(all, p)
    end
  end
  for p in pairs(before or {}) do
    if after[p] == nil then
      table.insert(deleted, p)
      table.insert(all, p)
    end
  end
  table.sort(changed)
  table.sort(added)
  table.sort(deleted)
  table.sort(all)
  return { changed = changed, added = added, deleted = deleted, all = all }
end

--- Build a lightweight backend-compatible adapter backed by an external Runtime
--- for headless orchestration LLM calls (Prompt Director, Task Director,
--- Graph Decision / Replan, Supervisor, Critic/Advisor, Review Gate), so
--- coagent's entire orchestration stack works with ZERO GitHub Copilot calls!
---
--- Isolation & Read-Only Guarantee (strictly distinguished from prompt instructions):
---   - `'runtime_sandbox'`          (`strictly_enforced = true`):
---       Runtime enforces read-only technically (`capabilities.readonly_enforcement == true`).
---   - `'best_effort_isolated_cwd'` (`strictly_enforced = false`):
---       Runtime lacks OS/sandbox readonly enforcement; runs in a fresh empty temp
---       `cwd` AND verifies original `workspace_root` pre/post file snapshots to
---       detect any absolute-path or `../` escape mutation!
---   - `'refused'`:
---       When `strict_readonly == true` (or `runtime.strict_readonly_orchestration == true`)
---       and runtime lacks `readonly_enforcement`, execution is safely refused.
---   - Original `workspace_root` is ALWAYS preserved for `project_policies` checks
---     even when `cwd` is switched to an isolated temp directory.
---@param rt_id string
---@param config table?
---@param workspace_root string?
---@param opts {strict_readonly:boolean?, confirmed_external_context:boolean?, confirm_fn:function?}?
---@return table backend_like
function M.ask_backend(rt_id, config, workspace_root, opts)
  opts = opts or {}
  local active_handle = nil
  local active_fut = nil
  local confirm_cancel = nil
  local cancelled_flag = false
  local orig_ws_root = workspace_root
  return {
    is_runtime_bridge = true,
    runtime_id = rt_id,
    original_workspace_root = orig_ws_root,
    models = function()
      return {}
    end,
    cancel = function()
      cancelled_flag = true
      if confirm_cancel then
        local cc = confirm_cancel
        confirm_cancel = nil
        pcall(cc)
      end
      if active_handle and type(active_handle.cancel) == 'function' then
        pcall(active_handle.cancel)
        active_handle = nil
      end
      if active_fut then
        local f = active_fut
        active_fut = nil
        pcall(f.resolve, M.normalize_result({ status = 'cancelled', error = 'cancelled' }, rt_id))
      end
    end,
    ask = function(_, req)
      req = req or {}
      cancelled_flag = false
      local rt = M.get(rt_id)
      if not rt then
        return nil, 'unknown orchestration runtime: ' .. tostring(rt_id)
      end
      local cfg = M.resolve_config(config)
      local strict_ro = opts.strict_readonly == true or req.strict_readonly == true or cfg.strict_readonly_orchestration == true
      -- Always enforce project_policies against the ORIGINAL workspace_root, NEVER the temp scratch cwd!
      local ok_pol, perr, info = M.check_policy(rt_id, config, {
        workspace_root = orig_ws_root,
        readonly = strict_ro,
      })
      if not ok_pol then
        return nil, perr or 'orchestration runtime blocked by policy'
      end
      local async = require('coagent.core.async')
      local parts = {}
      if type(req.system_prompt) == 'string' and vim.trim(req.system_prompt) ~= '' then
        table.insert(parts, '<system_instructions>\n' .. util.redact(vim.trim(req.system_prompt)) .. '\n</system_instructions>')
      end
      table.insert(
        parts,
        '<orchestration_mode>\nHEADLESS READ-ONLY ANALYSIS REQUEST: All required context is explicitly included below (the working directory may be empty). Do NOT run shell or file tools, do NOT modify files, and respond ONLY in the requested output format.\n</orchestration_mode>'
      )
      for _, m in ipairs(req.messages or {}) do
        if type(m) == 'table' and type(m.content) == 'string' and vim.trim(m.content) ~= '' then
          table.insert(parts, string.format('[%s]\n%s', tostring(m.role or 'user'), util.redact(m.content)))
        end
      end
      local prompt = table.concat(parts, '\n\n')
      local has_ro_sandbox = info and info.capabilities and info.capabilities.readonly_enforcement == true
      if strict_ro and not has_ro_sandbox then
        return nil, string.format('strict readonly requested but runtime "%s" cannot technically enforce read-only (refused)', rt_id)
      end

      -- Maintain `runtime.confirm_external_context` for headless orchestration & auxiliary commands!
      if cfg.confirm_external_context == true and opts.confirmed_external_context ~= true and req.confirmed_external_context ~= true then
        local confirm_fn = opts.confirm_fn or (type(config) == 'table' and type(config.runtime) == 'table' and config.runtime.on_confirm_external_context)
        if type(confirm_fn) ~= 'function' then
          return {
            cancelled = true,
            denied = true,
            content = '',
            readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
            strictly_enforced = has_ro_sandbox,
          }, 'external context transfer requires user confirmation (runtime.confirm_external_context = true)'
        end
        local approved, deny_reason = confirm_fn(rt_id, {
          role = req.role or 'orchestration',
          bytes = #prompt,
          workspace_root = orig_ws_root,
          readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
          strictly_enforced = has_ro_sandbox,
          preview = util.clip(prompt, 1200),
        }, function(fn)
          confirm_cancel = fn
          if cancelled_flag and type(fn) == 'function' then
            confirm_cancel = nil
            pcall(fn)
          end
        end)
        confirm_cancel = nil
        if not approved then
          return {
            cancelled = true,
            denied = true,
            content = '',
            readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
            strictly_enforced = has_ro_sandbox,
          }, tostring(deny_reason or 'external context transfer denied by user')
        end
        -- Round-3 P0-1 / P0-3: Re-check runtime policy and privacy settings AFTER approval wait!
        local live_cfg = M.resolve_config(config)
        local ok_pol2, perr2 = M.check_policy(rt_id, config, {
          workspace_root = orig_ws_root,
          readonly = strict_ro,
        })
        if not ok_pol2 then
          return {
            cancelled = true,
            denied = true,
            policy_blocked = true,
            content = '',
            readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
            strictly_enforced = has_ro_sandbox,
          }, tostring(perr2 or 'orchestration runtime blocked by policy after approval')
        end
        if (cfg.share_ledger ~= false and live_cfg.share_ledger == false)
          or (cfg.share_experiments ~= false and live_cfg.share_experiments == false)
        then
          return {
            cancelled = true,
            denied = true,
            content = '',
            readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
            strictly_enforced = has_ro_sandbox,
          }, 'sharing policy tightened during approval wait; refusing to send pre-built prompt'
        end
      end

      if cancelled_flag then
        return {
          cancelled = true,
          content = '',
          readonly_guarantee = has_ro_sandbox and 'runtime_sandbox' or 'best_effort_isolated_cwd',
          strictly_enforced = has_ro_sandbox,
        }, 'cancelled'
      end

      -- Distinguish technical sandbox enforcement from best-effort isolated cwd!
      local exec_cwd = orig_ws_root or vim.fn.getcwd()
      local scratch_dir = nil
      local readonly_guarantee = 'runtime_sandbox'
      local strictly_enforced = true
      local orig_ws_obj = nil
      local before_ws_snap = nil
      if not has_ro_sandbox then
        scratch_dir = vim.fn.tempname() .. '-ro-judge'
        vim.fn.mkdir(scratch_dir, 'p')
        exec_cwd = scratch_dir
        readonly_guarantee = 'best_effort_isolated_cwd'
        strictly_enforced = false
        -- Snapshot original live workspace to detect any escape via absolute path or `../`
        if type(orig_ws_root) == 'string' and orig_ws_root ~= '' and vim.fn.isdirectory(orig_ws_root) == 1 then
          orig_ws_obj = require('coagent.tools.workspace').new(orig_ws_root)
          before_ws_snap = M.snapshot_workspace_files(orig_ws_obj)
        end
      end
      local function cleanup_scratch()
        if scratch_dir then
          pcall(vim.fn.delete, scratch_dir, 'rf')
          scratch_dir = nil
        end
      end
      local fut = async.future()
      active_fut = fut
      local rt_model = req.model
      if rt_model == rt_id then
        rt_model = nil
      end
      local resolved_to = M.resolve_timeouts(rt_id, config, {
        timeout_ms = req.timeout_ms,
        idle_timeout_ms = req.idle_timeout_ms,
        tool_idle_timeout_ms = req.tool_idle_timeout_ms,
        approval_timeout_ms = req.approval_timeout_ms,
        role = req.role,
        aux_command = req.aux_command,
      })
      local ok_s, handle, serr = pcall(rt.start, {
        prompt = prompt,
        cwd = exec_cwd,
        readonly = has_ro_sandbox,
        plan = true,
        headless_orchestration = true,
        readonly_guarantee = readonly_guarantee,
        strictly_enforced = strictly_enforced,
        original_workspace_root = orig_ws_root,
        role = req.role,
        model = rt_model,
        effort = req.effort,
        timeout_ms = resolved_to.hard_timeout_ms,
        idle_timeout_ms = resolved_to.idle_timeout_ms,
        tool_idle_timeout_ms = resolved_to.tool_idle_timeout_ms,
        approval_timeout_ms = resolved_to.approval_timeout_ms,
      }, {
        config = config,
        cwd = exec_cwd,
        workspace_root = exec_cwd,
        original_workspace_root = orig_ws_root,
      }, {
        on_delta = function(chunk)
          if type(req.on_delta) == 'function' then
            pcall(req.on_delta, chunk)
          end
        end,
        on_approval = function(_, respond)
          -- Headless orchestration requests NEVER execute mutating commands/writes
          respond(false, 'headless orchestration request is strictly read-only')
        end,
        on_done = function(raw_res)
          cleanup_scratch()
          if active_fut == fut then
            active_fut = nil
          end
          fut.resolve(M.normalize_result(raw_res, rt_id))
        end,
      })
      if not ok_s or not handle then
        active_fut = nil
        cleanup_scratch()
        return nil, 'orchestration runtime start failed: ' .. tostring(serr or handle)
      end
      active_handle = handle
      local res = fut.wait()
      async.main()
      active_handle = nil
      active_fut = nil
      cleanup_scratch()

      -- Post-call integrity check: detect absolute-path or `../` escape into live workspace!
      if before_ws_snap and orig_ws_obj then
        local after_ws_snap = M.snapshot_workspace_files(orig_ws_obj)
        local ws_diff = M.diff_workspace_snapshots(before_ws_snap, after_ws_snap)
        if #(ws_diff.all or {}) > 0 then
          return nil,
            string.format(
              'readonly_violation: judgment agent on "%s" (%s) modified live workspace files outside isolated cwd: %s',
              rt_id,
              readonly_guarantee,
              table.concat(ws_diff.all, ', ')
            )
        end
      end

      if not res then
        return nil, 'orchestration runtime returned empty result'
      end
      if res.status == 'cancelled' then
        return {
          cancelled = true,
          content = res.text or '',
          readonly_guarantee = readonly_guarantee,
          strictly_enforced = strictly_enforced,
        }, 'cancelled'
      end
      if res.status == 'timeout' then
        return {
          timeout = true,
          timeout_kind = res.timeout_kind or 'hard_timeout',
          last_activity_ago_ms = res.last_activity_ago_ms,
          duration_ms = res.duration_ms,
          content = res.text or '',
          readonly_guarantee = readonly_guarantee,
          strictly_enforced = strictly_enforced,
        }, tostring(res.error or 'orchestration runtime timed out')
      end
      if res.status ~= 'completed' then
        return nil, tostring(res.error or ('runtime returned status: ' .. tostring(res.status)))
      end
      local usage = M.extract_usage_payload(res)
      return {
        content = res.text or '',
        model = res.model or (res.model_fallback and 'unknown') or req.model or rt_id,
        model_fallback = res.model_fallback == true,
        effort_fallback = res.effort_fallback == true,
        notices = res.notices,
        usage = usage,
        runtime_id = rt_id,
        readonly_guarantee = readonly_guarantee,
        strictly_enforced = strictly_enforced,
      }, nil
    end,
  }
end

------------------------------------------------------------------------------
-- Unified Runtime Model Catalog (Section 4)
------------------------------------------------------------------------------

local model_catalog_cache = {}
local MODEL_CATALOG_TTL_MS = 60000

--- Clear cached runtime model catalogs (all runtimes or a single runtime ID).
---@param rt_id string?
function M.clear_model_cache(rt_id)
  if rt_id then
    for k in pairs(model_catalog_cache) do
      if vim.startswith(k, rt_id .. ':') then
        model_catalog_cache[k] = nil
      end
    end
  else
    model_catalog_cache = {}
  end
end

---@param entry table
---@param rt_id string
---@return table
function M.normalize_model_entry(entry, rt_id)
  local rid = (type(entry.runtime) == 'string' and entry.runtime ~= '' and entry.runtime) or rt_id
  local id = tostring(entry.id or '')
  local out = {
    runtime = rid,
    runtime_label = entry.runtime_label or M.display_name(rid),
    id = id,
    name = (type(entry.name) == 'string' and entry.name ~= '') and entry.name or id,
    description = entry.description,
    source = entry.source or 'runtime_catalog',
    availability = entry.availability or 'reported',
    is_default = entry.is_default == true,
  }
  -- Copilot-specific pricing/multiplier metadata ONLY for native runtime!
  if rid == 'native' then
    out.multiplier = entry.multiplier
    out.tools = entry.tools
    out.picker = entry.picker
    out.reasoning_efforts = entry.reasoning_efforts
  end
  return out
end

--- List models for a single Runtime ID, strictly enforcing policy checks BEFORE
--- ever calling `adapter.list_models()` (so forbidden/held/disabled runtimes
--- make ZERO catalog calls and spawn ZERO processes).
---@param rt_id string
---@param config table?
---@param opts {workspace_root:string?, backend:table?, refresh:boolean?, timeout_ms:integer?, for_orchestration:boolean?, readonly:boolean?, configured_models:string[]?}?
---@param cb fun(res:{runtime:string, runtime_label:string, ok:boolean, status:string, models:table[], reason:string?, cached:boolean?})
function M.list_models_for_runtime(rt_id, config, opts, cb)
  opts = opts or {}
  local rlabel = M.display_name(rt_id)
  local rt = M.get(rt_id)
  if not rt then
    vim.schedule(function()
      cb({ runtime = rt_id, runtime_label = rlabel, ok = false, status = 'not_installed', models = {}, reason = 'unknown runtime: ' .. tostring(rt_id) })
    end)
    return
  end
  if rt.held then
    vim.schedule(function()
      cb({ runtime = rt_id, runtime_label = rlabel, ok = false, status = 'policy_blocked', models = {}, reason = rt.hold_reason or 'runtime is held' })
    end)
    return
  end

  -- Policy check BEFORE spawning or querying adapter!
  -- Uses unified `check_role_policy` so catalog listing, picker selection, and
  -- execution (including `strict_readonly_orchestration`) always agree 100%.
  local role_for_pol = opts.role or (opts.for_orchestration == true and 'critic' or 'builder')
  local ok_pol, perr = M.check_role_policy(rt_id, role_for_pol, config, {
    workspace_root = opts.workspace_root,
    readonly = opts.readonly == true,
    strict_readonly = opts.strict_readonly == true,
  })
  if not ok_pol then
    -- Distinguish disabled / not_installed from policy blocks cleanly
    local low = tostring(perr or ''):lower()
    local st = 'policy_blocked'
    if low:find('disabled in config', 1, true) then
      st = 'disabled'
    elseif low:find('not found in path', 1, true) or low:find('not installed', 1, true) or low:find('unavailable', 1, true) then
      st = 'not_installed'
    end
    vim.schedule(function()
      cb({ runtime = rt_id, runtime_label = rlabel, ok = false, status = st, models = {}, reason = perr })
    end)
    return
  end

  -- Append configured-but-unverified fallback entries if catalog fetch fails/unsupported
  local function with_configured_unverified(base_res)
    if base_res.ok and #(base_res.models or {}) > 0 then
      return base_res
    end
    local fallback = {}
    local seen = {}
    for _, mid in ipairs(opts.configured_models or {}) do
      if type(mid) == 'string' and mid ~= '' and not seen[mid] then
        seen[mid] = true
        table.insert(fallback, M.normalize_model_entry({
          runtime = rt_id,
          id = mid,
          name = mid,
          source = 'configured_unverified',
          availability = 'unverified',
        }, rt_id))
      end
    end
    base_res.models = fallback
    return base_res
  end

  if type(rt.list_models) ~= 'function' then
    vim.schedule(function()
      cb(with_configured_unverified({
        runtime = rt_id,
        runtime_label = rlabel,
        ok = false,
        status = 'unsupported',
        models = {},
        reason = 'runtime adapter does not support model catalog listing',
      }))
    end)
    return
  end

  local rt_sub = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime[rt_id] or nil
  local cache_key = table.concat({
    rt_id,
    tostring(rt_sub and rt_sub.cmd or ''),
    tostring(rt_sub and rt_sub.transport or ''),
    tostring(opts.backend and tostring(opts.backend) or ''),
  }, ':')
  local now = util.now()
  local cached = model_catalog_cache[cache_key]
  if not opts.refresh and cached and (now - cached.ts) < MODEL_CATALOG_TTL_MS then
    local out = vim.deepcopy(cached.res)
    out.cached = true
    vim.schedule(function()
      cb(with_configured_unverified(out))
    end)
    return
  end

  local settled = false
  local timeout_ms = tonumber(opts.timeout_ms) or 5000
  local uv = vim.uv or vim.loop
  local timer = uv.new_timer()
  local function deliver(raw)
    if settled then return end
    settled = true
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
    local norm_models = {}
    local seen = {}
    for _, m in ipairs((type(raw) == 'table' and raw.models) or {}) do
      if type(m) == 'table' and type(m.id) == 'string' and m.id ~= '' and not seen[m.id] then
        seen[m.id] = true
        table.insert(norm_models, M.normalize_model_entry(m, rt_id))
      end
    end
    local result = {
      runtime = rt_id,
      runtime_label = rlabel,
      ok = type(raw) == 'table' and raw.ok == true,
      status = (type(raw) == 'table' and raw.status) or 'error',
      models = norm_models,
      reason = type(raw) == 'table' and raw.reason or nil,
      cached = false,
    }
    if result.ok then
      model_catalog_cache[cache_key] = { ts = util.now(), res = vim.deepcopy(result) }
    end
    cb(with_configured_unverified(result))
  end

  timer:start(timeout_ms + 500, 0, function()
    vim.schedule(function()
      deliver({ ok = false, status = 'timeout', models = {}, reason = rlabel .. ' model catalog timed out' })
    end)
  end)

  local ok_call, call_err = pcall(rt.list_models, config, {
    backend = opts.backend,
    timeout_ms = timeout_ms,
    refresh = opts.refresh == true,
  }, deliver)
  if not ok_call then
    vim.schedule(function()
      deliver({ ok = false, status = 'error', models = {}, reason = tostring(call_err) })
    end)
  end
end

--- Collect model catalogs across all permitted runtimes in parallel.
--- Failure or timeout of one runtime NEVER blocks or invalidates other runtimes.
--- Entries are keyed by `(runtime, id)` and are NEVER deduplicated across runtimes.
---@param config table?
---@param opts {runtimes:string[]?, workspace_root:string?, backend:table?, refresh:boolean?, timeout_ms:integer?, for_orchestration:boolean?, readonly:boolean?, configured_by_runtime:table<string, string[]>?}?
---@param cb fun(res:{models:table[], by_runtime:table<string, table>, order:string[]})
function M.list_models_all(config, opts, cb)
  opts = opts or {}
  load_builtins()
  local targets = {}
  if type(opts.runtimes) == 'table' then
    for _, id in ipairs(opts.runtimes) do
      if M.get(id) then
        table.insert(targets, id)
      end
    end
  else
    for _, rt in ipairs(M.list()) do
      if not rt.held then
        table.insert(targets, rt.id)
      end
    end
  end

  if #targets == 0 then
    vim.schedule(function()
      cb({ models = {}, by_runtime = {}, order = {} })
    end)
    return
  end

  local by_runtime = {}
  local remaining = #targets
  local cfg_by_rt = type(opts.configured_by_runtime) == 'table' and opts.configured_by_runtime or {}

  for _, rt_id in ipairs(targets) do
    M.list_models_for_runtime(rt_id, config, {
      workspace_root = opts.workspace_root,
      backend = opts.backend,
      refresh = opts.refresh,
      timeout_ms = opts.timeout_ms,
      role = opts.role,
      for_orchestration = opts.for_orchestration,
      readonly = opts.readonly,
      strict_readonly = opts.strict_readonly,
      configured_models = cfg_by_rt[rt_id],
    }, function(res)
      by_runtime[rt_id] = res
      remaining = remaining - 1
      if remaining == 0 then
        local combined = {}
        for _, id in ipairs(targets) do
          local r = by_runtime[id]
          if r and type(r.models) == 'table' then
            for _, m in ipairs(r.models) do
              table.insert(combined, m)
            end
          end
        end
        cb({
          models = combined,
          by_runtime = by_runtime,
          order = targets,
        })
      end
    end)
  end
end

return M
