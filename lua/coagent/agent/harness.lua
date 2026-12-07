--- Harness profile management (`standard` vs `minimal`).
---
--- Inspired by Microsoft FreeHand (https://github.com/microsoft/FreeHand,
--- MIT License; arXiv:2612.02442), adapted for coagent.nvim's permission,
--- approval, workspace, and safety architecture:
---   - `standard` (default): full coagent.nvim toolset, structured workflow
---     prompt, LSP/todo/monitoring integrations (100% backward compatible).
---   - `minimal`: compact ~180-word system prompt, shell-centric toolset
---     (`run_command` + opt-in extra_tools such as `ledger`, `use_skill`,
---     `context`, `recall_output`), model-driven execution (no todo nudges),
---     and a compact per-turn `<meter>` appended to tool outputs (preserving
---     a byte-identical system prompt for prompt caching).
---
--- Safety invariant: in `readonly` or `plan` mode, `run_command` is NEVER
--- exposed; minimal mode falls back to a minimal read-only toolset
--- (`read_file`, `list_dir`, `glob`, `search` + read-only extra_tools).
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')

local M = {}

M.PROFILES = { 'standard', 'minimal' }

M.MINIMAL_READONLY_TOOLS = {
  read_file = true,
  list_dir = true,
  glob = true,
  search = true,
}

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
  return name == 'standard' or name == 'minimal'
end

---@param config table?
---@param session table?
---@return 'standard'|'minimal'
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

local function extra_set(cfg)
  local list = type(cfg.extra_tools) == 'table' and cfg.extra_tools or M.DEFAULT_EXTRA_TOOLS
  local set = {}
  for _, name in ipairs(list) do
    if type(name) == 'string' and name ~= '' then
      set[name] = true
    end
  end
  return set
end

--- Decide whether a tool may be offered / executed under the active harness profile.
--- This NEVER overrides permissions (permissions:offers(kind) is checked independently);
--- it only narrows the surface in `minimal` mode.
---@param name string
---@param kind string 'read'|'write'|'exec'
---@param mode string effective permission mode ('readonly'|'supervised'|'auto'|'judge')
---@param config table?
---@param ctx {session:table?, planning:boolean?, lead:boolean?, explorer:boolean?, loop:boolean?}?
---@return boolean
function M.allows_tool(name, kind, mode, config, ctx)
  ctx = ctx or {}
  if not M.is_minimal(config, ctx.session) then
    return true
  end

  local readonly = mode == 'readonly' or ctx.planning == true
  local mcfg = M.minimal_cfg(config)
  local extras = extra_set(mcfg)

  -- In readonly / plan mode, NEVER expose run_command or any non-read tool.
  if readonly then
    if kind ~= 'read' then
      return false
    end
    if M.MINIMAL_READONLY_TOOLS[name] then
      return true
    end
    if extras[name] then
      return true
    end
    if name == 'explore' and ctx.explorer then
      return true
    end
    return false
  end

  -- Writable mode in minimal harness: shell-centric (`run_command`) + opt-in extras.
  if name == 'run_command' then
    return true
  end
  if mcfg.background == true and M.BACKGROUND_TOOLS[name] then
    return true
  end
  if extras[name] then
    return true
  end
  -- Keep Lead/Worker, explorer, and loop orchestration compatible when explicitly enabled.
  if name == 'worker' and ctx.lead then
    return true
  end
  if name == 'explore' and ctx.explorer then
    return true
  end
  if name == 'loop_control' and ctx.loop then
    return true
  end
  return false
end

--- Build a compact 1-line resource meter appended to tool outputs in minimal
--- harness mode. Strictly distinguishes API-reported vs estimated values and
--- never fabricates unmeasured metrics (such as cost or cached tokens when the
--- backend did not report them).
---@param ctrl Coagent.Controller
---@return string?
function M.meter(ctrl)
  if not (ctrl and M.is_minimal(ctrl.config, ctrl.session)) then
    return nil
  end
  local mcfg = M.minimal_cfg(ctrl.config)
  if mcfg.meter == false then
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
