--- Shared Runtime Watchdog (`coagent.runtime.watchdog`).
---
--- Manages hard timeout, progress-driven idle timeout, active-tool execution
--- awareness, and independent user-approval wait timeouts across external
--- execution runtimes (Codex App Server, Antigravity ACP, Antigravity
--- stream-json, and future runtimes).
---
--- Design invariants:
---   * Hard timeout (`hard_timeout_ms`) is an absolute cap on one runtime turn
---     and is NEVER extended by progress events, tool runs, or approvals.
---   * Idle timeout (`idle_timeout_ms`, 0 disables) is refreshed ONLY by valid
---     progress events (`touch`, `tool_start`, `tool_end`, `approval_end`).
---     Empty output / heartbeats must not call `touch()`.
---   * While awaiting user approval (`approval_start` .. `approval_end`), idle
---     timeout is paused and an independent `approval_timeout_ms` timer runs.
---   * While confirmed tool execution is active (`tool_start` .. `tool_end`),
---     idle timeout is paused (when `tool_idle_timeout_ms <= 0`) or switched to
---     `tool_idle_timeout_ms`, while hard timeout stays strictly enforced.
---   * Single-shot firing + idempotent `stop()`/`cancel()` guarantee zero
---     duplicate callbacks and zero leaked timers.
---   * Injectable `clock` and `timer_factory` allow deterministic virtual-clock
---     unit testing without sleeping in real time.
local util = require('coagent.core.util')

local M = {}

---@param ms number?
---@return string
function M.format_duration(ms)
  local total_s = math.max(0, math.floor((tonumber(ms) or 0) / 1000))
  local h = math.floor(total_s / 3600)
  local m = math.floor((total_s % 3600) / 60)
  local s = total_s % 60
  if h > 0 then
    return string.format('%dh %02dm %02ds', h, m, s)
  elseif m > 0 then
    return string.format('%dm %02ds', m, s)
  end
  return string.format('%ds', s)
end

--- Format a structured multi-line runtime timeout diagnostic block.
---@param opts {runtime_label:string?, runtime_id:string?, elapsed_ms:number?, last_activity_ago_ms:number?, kind:string}
---@return string
function M.format_timeout_report(opts)
  opts = opts or {}
  local label = opts.runtime_label or opts.runtime_id or 'External Runtime'
  local lines = {
    'Runtime: ' .. tostring(label),
    'Elapsed: ' .. M.format_duration(opts.elapsed_ms),
    'Last activity: ' .. M.format_duration(opts.last_activity_ago_ms) .. ' ago',
    'Result: ' .. tostring(opts.kind or 'hard_timeout'),
  }
  return table.concat(lines, '\n')
end

--- Default timer backed by `vim.uv.new_timer()`.
--- Captures a per-start generation (`run_seq`) so an already-queued `vim.schedule`
--- callback from an older start/stop cycle is always discarded safely.
local function default_timer_factory()
  local uv = vim.uv or vim.loop
  local t = uv.new_timer()
  local closed = false
  local run_seq = 0
  return {
    start = function(_, delay_ms, cb)
      if closed or not t or t:is_closing() then return end
      run_seq = run_seq + 1
      local seq = run_seq
      local ms = math.max(1, math.floor(tonumber(delay_ms) or 1))
      t:stop()
      t:start(ms, 0, function()
        vim.schedule(function()
          if not closed and seq == run_seq then
            cb()
          end
        end)
      end)
    end,
    stop = function(_)
      run_seq = run_seq + 1
      if not closed and t and not t:is_closing() then
        pcall(t.stop, t)
      end
    end,
    close = function(_)
      if closed then return end
      run_seq = run_seq + 1
      closed = true
      if t and not t:is_closing() then
        pcall(t.stop, t)
        pcall(t.close, t)
      end
    end,
  }
end

local function close_timer(t)
  if t then
    pcall(t.stop, t)
    pcall(t.close, t)
  end
end

---@class Coagent.RuntimeWatchdogOpts
---@field runtime_id string?
---@field runtime_label string?
---@field hard_timeout_ms number?
---@field idle_timeout_ms number?
---@field tool_idle_timeout_ms number?
---@field approval_timeout_ms number?
---@field on_timeout fun(info:table)?
---@field clock (fun():number)?
---@field timer_factory (fun():table)?

---@param opts Coagent.RuntimeWatchdogOpts?
---@return table watchdog
function M.new(opts)
  opts = opts or {}
  local clock = type(opts.clock) == 'function' and opts.clock or util.now
  local make_timer = type(opts.timer_factory) == 'function' and opts.timer_factory or default_timer_factory

  local hard_ms = tonumber(opts.hard_timeout_ms)
  if hard_ms == nil then hard_ms = 900000 end
  local idle_ms = tonumber(opts.idle_timeout_ms)
  if idle_ms == nil then idle_ms = 300000 end
  local tool_idle_ms = tonumber(opts.tool_idle_timeout_ms)
  if tool_idle_ms == nil then tool_idle_ms = 0 end
  local default_ap_ms = tonumber(opts.approval_timeout_ms)
  if default_ap_ms == nil then default_ap_ms = 120000 end

  local runtime_id = tostring(opts.runtime_id or 'external')
  local runtime_label = tostring(opts.runtime_label or runtime_id)
  local on_timeout = opts.on_timeout

  local started_at = clock()
  local last_activity_at = started_at
  local last_activity_kind = 'start'
  local active_tools = {}
  local active_tool_count = 0
  local pending_approvals = {}
  local pending_approval_count = 0
  local closed = false
  local fired = false
  local hard_timer = nil
  local idle_timer = nil
  local idle_gen = 0

  local self = {}

  local function build_info(kind, extra)
    local now = clock()
    local elapsed_ms = math.max(0, now - started_at)
    local ago_ms = math.max(0, now - last_activity_at)
    local info = {
      kind = kind,
      runtime_id = runtime_id,
      runtime_label = runtime_label,
      elapsed_ms = elapsed_ms,
      last_activity_ago_ms = ago_ms,
      last_activity_kind = last_activity_kind,
      hard_timeout_ms = hard_ms,
      idle_timeout_ms = idle_ms,
      tool_idle_timeout_ms = tool_idle_ms,
      active_tools = active_tool_count,
      pending_approvals = pending_approval_count,
    }
    if type(extra) == 'table' then
      for k, v in pairs(extra) do
        info[k] = v
      end
    end
    info.message = M.format_timeout_report(info)
    return info
  end

  local function stop_all_timers()
    idle_gen = idle_gen + 1
    close_timer(hard_timer)
    hard_timer = nil
    close_timer(idle_timer)
    idle_timer = nil
    for id, ap in pairs(pending_approvals) do
      close_timer(ap.timer)
      ap.timer = nil
      pending_approvals[id] = nil
    end
    pending_approval_count = 0
  end

  local function fire_timeout(kind)
    if closed or fired then
      return
    end
    fired = true
    closed = true
    local info = build_info(kind)
    stop_all_timers()
    if type(on_timeout) == 'function' then
      on_timeout(info)
    end
  end

  local function effective_idle_ms()
    if idle_ms <= 0 then
      return 0
    end
    -- Approval wait ALWAYS pauses idle timeout (approval has its own timer).
    if pending_approval_count > 0 then
      return 0
    end
    -- Confirmed active tool execution: pause idle timer when tool_idle_timeout_ms <= 0,
    -- or use the longer tool_idle_timeout_ms threshold.
    if active_tool_count > 0 then
      if tool_idle_ms > 0 then
        return tool_idle_ms
      end
      return 0
    end
    return idle_ms
  end

  local function reschedule_idle()
    if closed or fired then
      return
    end
    idle_gen = idle_gen + 1
    local my_gen = idle_gen
    local delay = effective_idle_ms()
    if delay <= 0 then
      if idle_timer then
        idle_timer:stop()
      end
      return
    end
    if not idle_timer then
      idle_timer = make_timer()
    end
    idle_timer:start(delay, function()
      -- Discard stale timer callbacks invalidated by newer progress, tool/approval
      -- pause, or stop/cancel; also guard against queued callbacks firing early.
      if closed or fired or my_gen ~= idle_gen then
        return
      end
      local cur_delay = effective_idle_ms()
      if cur_delay <= 0 then
        return
      end
      local elapsed_idle = clock() - last_activity_at
      if elapsed_idle < cur_delay then
        reschedule_idle()
        return
      end
      fire_timeout('idle_timeout')
    end)
  end

  -- Arm hard timeout once at start; NEVER rescheduled.
  if hard_ms > 0 then
    hard_timer = make_timer()
    hard_timer:start(hard_ms, function()
      fire_timeout('hard_timeout')
    end)
  end
  reschedule_idle()

  --- Record a valid progress event and refresh the idle timer (never extends hard timeout).
  ---@param kind string?
  function self:touch(kind)
    if closed or fired then
      return false
    end
    last_activity_at = clock()
    if type(kind) == 'string' and kind ~= '' then
      last_activity_kind = kind
    end
    reschedule_idle()
    return true
  end

  --- Mark a confirmed tool execution as active (pauses idle timeout or applies tool_idle_timeout_ms).
  ---@param id string?
  ---@param name string?
  function self:tool_start(id, name)
    if closed or fired then
      return false
    end
    local key = tostring(id or name or ('tool_' .. tostring(active_tool_count + 1)))
    if not active_tools[key] then
      active_tools[key] = { started_at = clock(), name = name or key }
      active_tool_count = active_tool_count + 1
    end
    last_activity_at = clock()
    last_activity_kind = 'tool_start:' .. tostring(name or key)
    reschedule_idle()
    return true
  end

  --- Mark a tool execution as finished (resumes normal idle timer once all tools finish).
  ---@param id string?
  function self:tool_end(id)
    if closed or fired then
      return false
    end
    local key = tostring(id or '')
    if key ~= '' and active_tools[key] then
      active_tools[key] = nil
      active_tool_count = math.max(0, active_tool_count - 1)
    elseif key == '' and active_tool_count > 0 then
      -- Clear one arbitrary entry if runtime omitted call id on completion
      local first_k = next(active_tools)
      if first_k then
        active_tools[first_k] = nil
        active_tool_count = math.max(0, active_tool_count - 1)
      end
    end
    last_activity_at = clock()
    last_activity_kind = 'tool_end'
    reschedule_idle()
    return true
  end

  --- Pause idle timeout while waiting for user approval and start an independent approval timer.
  ---@param id string
  ---@param ap_timeout_ms number?
  ---@param on_ap_timeout fun(info:table)?
  function self:approval_start(id, ap_timeout_ms, on_ap_timeout)
    if closed or fired then
      return false
    end
    local key = tostring(id)
    if pending_approvals[key] then
      return true
    end
    local entry = { started_at = clock(), settled = false, timer = nil }
    pending_approvals[key] = entry
    pending_approval_count = pending_approval_count + 1
    last_activity_at = clock()
    last_activity_kind = 'awaiting_approval'
    reschedule_idle()

    local ap_ms = tonumber(ap_timeout_ms)
    if ap_ms == nil then ap_ms = default_ap_ms end
    if ap_ms > 0 then
      entry.timer = make_timer()
      entry.timer:start(ap_ms, function()
        if closed or fired or entry.settled then
          return
        end
        entry.settled = true
        close_timer(entry.timer)
        entry.timer = nil
        if pending_approvals[key] then
          pending_approvals[key] = nil
          pending_approval_count = math.max(0, pending_approval_count - 1)
        end
        local info = build_info('approval_timeout', { approval_id = key, approval_timeout_ms = ap_ms })
        reschedule_idle()
        if type(on_ap_timeout) == 'function' then
          on_ap_timeout(info)
        end
      end)
    end
    return true
  end

  --- Mark user approval completed (cancels approval timer and resumes idle timeout).
  ---@param id string
  function self:approval_end(id)
    local key = tostring(id)
    local entry = pending_approvals[key]
    if entry then
      entry.settled = true
      close_timer(entry.timer)
      entry.timer = nil
      pending_approvals[key] = nil
      pending_approval_count = math.max(0, pending_approval_count - 1)
    end
    if closed or fired then
      return false
    end
    last_activity_at = clock()
    last_activity_kind = 'approval_completed'
    reschedule_idle()
    return true
  end

  --- Stop and release all timers idempotently.
  function self:stop()
    if closed then
      return
    end
    closed = true
    stop_all_timers()
  end

  self.cancel = self.stop

  function self:is_closed()
    return closed
  end

  function self:has_fired()
    return fired
  end

  function self:stats()
    local now = clock()
    return {
      elapsed_ms = math.max(0, now - started_at),
      last_activity_ago_ms = math.max(0, now - last_activity_at),
      last_activity_kind = last_activity_kind,
      active_tools = active_tool_count,
      pending_approvals = pending_approval_count,
      closed = closed,
      fired = fired,
    }
  end

  return self
end

return M
