--- Thin helpers over plenary.async (already a dependency of CopilotChat.nvim,
--- whose client must be called from inside a plenary coroutine).
local async = require('plenary.async')

local M = {}

local active_cos = setmetatable({}, { __mode = 'k' })

function M.run(fn, cb)
  return async.run(function()
    local co = coroutine.running()
    if co then
      active_cos[co] = true
    end
    return fn()
  end, cb)
end

---@return boolean
function M.in_async()
  local co = coroutine.running()
  return co ~= nil and active_cos[co] == true
end

M.wrap = async.wrap

--- Make sure we are on the main loop (not in a fast libuv callback) before
--- touching Neovim APIs.
M.main = async.wrap(function(cb)
  if vim.in_fast_event() then
    vim.schedule(cb)
  else
    cb()
  end
end, 1)

--- Yield to the event loop for `ms` milliseconds.
M.sleep = async.wrap(function(ms, cb)
  vim.defer_fn(cb, ms)
end, 2)

--- A one-shot "future": `wait()` suspends the current coroutine until
--- `resolve(value)` is called from anywhere (UI keymap, timer, ...).
---@return {wait: fun():any, resolve: fun(value:any), resolved: fun():boolean}
function M.future()
  local done, value, waiter = false, nil, nil
  local f = {}
  f.resolve = function(v)
    if done then
      return
    end
    done, value = true, v
    if waiter then
      local w = waiter
      waiter = nil
      w(v)
    end
  end
  f.resolved = function()
    return done
  end
  f.wait = async.wrap(function(cb)
    if done then
      cb(value)
    else
      waiter = cb
    end
  end, 1)
  return f
end

--- Run one timed headless backend request with cancel & timeout handling,
--- recording role usage on completion.
---@param ctrl Coagent.Controller
---@param req table
---@param timeout_ms integer
---@param opts {role:string?, record_only_on_res:boolean?}?
---@return {res:table?, err:any?, timeout:boolean?, cancelled:boolean?}
function M.ask_timed(ctrl, req, timeout_ms, opts)
  opts = opts or {}
  local fut = M.future()
  local settled = false
  local function settle(val)
    if settled then
      return
    end
    settled = true
    fut.resolve(val)
  end
  local backend = (ctrl.orchestration_backend and ctrl:orchestration_backend()) or ctrl.backend
  local timer = vim.defer_fn(function()
    if settled then
      return
    end
    settled = true
    pcall(backend.cancel, backend)
    fut.resolve({ timeout = true })
  end, timeout_ms)
  ctrl.cancel_fn = function()
    pcall(backend.cancel, backend)
    settle({ cancelled = true })
  end
  M.run(function()
    if not req.role and opts.role then
      req = vim.tbl_extend('force', req, { role = opts.role })
    end
    local ok, res, err = pcall(backend.ask, backend, req)
    M.main()
    if not ok then
      res, err = nil, res
    end
    if not opts.record_only_on_res or res then
      pcall(ctrl._record_role, ctrl, opts.role or req.role, req.model, res)
    end
    settle({ res = res, err = err })
  end)
  local r = fut.wait()
  M.main()
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
  ctrl.cancel_fn = nil
  return r
end

return M
