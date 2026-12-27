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
---@param opts {role:string?, record_only_on_res:boolean?, aux:boolean?, runtime_id:string?, backend:table?, backend_opts:table?, skip_record:boolean?}?
---@return {res:table?, err:any?, timeout:boolean?, cancelled:boolean?, denied:boolean?, policy_blocked:boolean?, backend:table?}
function M.ask_timed(ctrl, req, timeout_ms, opts)
  opts = opts or {}
  local backend = opts.backend
    or (ctrl and ctrl.orchestration_backend and ctrl:orchestration_backend(opts.runtime_id, opts.backend_opts))
    or (ctrl and ctrl.backend)
  if not backend or type(backend.ask) ~= 'function' then
    return { err = 'no backend' }
  end
  local fut = M.future()
  local settled = false
  local function settle(val)
    if settled then
      return
    end
    settled = true
    fut.resolve(val)
  end
  local effective_timeout = tonumber(timeout_ms) or (ctrl and ctrl.aux_timeout_ms and ctrl:aux_timeout_ms()) or 120000
  local timer = vim.defer_fn(function()
    if settled then
      return
    end
    settled = true
    if type(backend.cancel) == 'function' then
      pcall(backend.cancel, backend)
    end
    fut.resolve({
      timeout = true,
      err = 'request timed out after ' .. tostring(effective_timeout) .. 'ms',
      policy_blocked = backend.policy_blocked == true,
      backend = backend,
    })
  end, effective_timeout)
  local unreg_aux = nil
  local prev_cancel_fn = nil
  local cancel_cb = function()
    if type(backend.cancel) == 'function' then
      pcall(backend.cancel, backend)
    end
    settle({
      cancelled = true,
      err = 'cancelled',
      policy_blocked = backend.policy_blocked == true,
      backend = backend,
    })
  end
  if opts.aux and ctrl and ctrl.register_aux_cancel then
    unreg_aux = ctrl:register_aux_cancel(cancel_cb)
  elseif ctrl then
    prev_cancel_fn = ctrl.cancel_fn
    ctrl.cancel_fn = cancel_cb
  end
  M.run(function()
    local call_req = req
    if (not req.role and opts.role) or not req.timeout_ms then
      call_req = vim.tbl_extend('force', req, {
        role = req.role or opts.role,
        timeout_ms = req.timeout_ms or effective_timeout,
      })
    end
    local ok, res, err = pcall(backend.ask, backend, call_req)
    M.main()
    if not ok then
      res, err = nil, res
    end
    if not opts.skip_record and ctrl and ctrl._record_role and (not opts.record_only_on_res or res) then
      local eff_rt = (backend.is_runtime_bridge and backend.runtime_id) or 'native'
      local rec_model = (res and res.model) or call_req.model or backend.runtime_id
      local rec_res = res
      if backend.is_runtime_bridge and backend.runtime_id then
        if type(rec_res) == 'table' then
          if not rec_res.runtime_id then
            rec_res = vim.tbl_extend('force', {}, rec_res, { runtime_id = backend.runtime_id })
          end
        else
          rec_res = { runtime_id = backend.runtime_id }
        end
      end
      pcall(ctrl._record_role, ctrl, opts.role or call_req.role, rec_model, rec_res, { runtime_id = eff_rt })
    end
    local is_timeout = (res and res.timeout == true)
      or (type(err) == 'string' and (err:lower():find('timed out', 1, true) ~= nil or err:lower():find('timeout', 1, true) ~= nil))
    local is_cancelled = (res and res.cancelled == true)
      or (type(err) == 'string' and err:lower() == 'cancelled')
    settle({
      res = res,
      err = err,
      timeout = is_timeout or nil,
      cancelled = is_cancelled or nil,
      policy_blocked = backend.policy_blocked == true or nil,
      backend = backend,
    })
  end)
  local r = fut.wait()
  M.main()
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
  if unreg_aux then
    unreg_aux()
  elseif ctrl and ctrl.cancel_fn == cancel_cb then
    ctrl.cancel_fn = prev_cancel_fn
  end
  return r
end

return M
