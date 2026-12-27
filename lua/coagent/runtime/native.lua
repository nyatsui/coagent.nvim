--- Native Runtime Adapter: wraps coagent's built-in execution harness
--- (Controller + CopilotChat / Mock backend) as a first-class Runtime so
--- existing behavior stays 100% intact.
local M = {
  id = 'native',
  label = 'Native Execution (GitHub Copilot)',
  kind = 'native',
  billing_unit = 'copilot_credits',
  held = false,
  capabilities = {
    streaming = true,
    session_resume = true,
    cancellation = true,
    approval_events = true,
    structured_results = true,
    usage_reporting = true,
    readonly_enforcement = true,
  },
}

---@param config table?
---@return boolean ok, table info
function M.available(config)
  local backend_cfg = type(config) == 'table' and config.backend or nil
  if type(backend_cfg) == 'table' and type(backend_cfg.available) == 'function' then
    local ok, err = backend_cfg:available()
    return ok ~= false, {
      reason = err,
      version = 'coagent-native',
      transport = backend_cfg.name or 'custom',
      capabilities = M.capabilities,
    }
  end
  local ok_cc, cc = pcall(require, 'coagent.backend.copilotchat')
  if ok_cc and cc.available then
    local ok, err = cc.available()
    return ok == true, {
      reason = err,
      version = 'coagent-native',
      transport = 'copilotchat',
      capabilities = M.capabilities,
    }
  end
  return true, { version = 'coagent-native', transport = 'builtin', capabilities = M.capabilities }
end

--- Native tasks run directly through Controller's built-in loop; this entrypoint
--- satisfies the Runtime contract for uniform inspection & testing.
---@param task table
---@param context table
---@param callbacks table
---@return table handle
function M.start(task, context, callbacks)
  if context and context.controller then
    local ok, err = context.controller:submit(task.prompt or task.task or '', vim.tbl_extend('force', task.opts or {}, {
      runtime = 'native',
      on_done = callbacks and callbacks.on_done or nil,
    }))
    return {
      id = 'native',
      ok = ok,
      err = err,
      cancel = function()
        if context.controller then
          context.controller:stop('cancelled')
        end
      end,
    }
  end
  return { id = 'native', ok = false, err = 'native runtime requires controller context' }
end

function M.cancel(handle)
  if handle and type(handle.cancel) == 'function' then
    handle.cancel()
  end
end

M.resume = M.start

--- List selectable models from the native backend (`CopilotChat` / Mock)
--- asynchronously without blocking the UI or running any LLM inference.
---@param config table?
---@param opts {backend:table?, timeout_ms:integer?}?
---@param cb fun(res:{ok:boolean, status:string, models:table[], reason:string?})
function M.list_models(config, opts, cb)
  opts = opts or {}
  local backend = opts.backend
  if not backend and type(config) == 'table' and type(config.backend) == 'table' then
    backend = config.backend
  end
  if not backend or type(backend.models) ~= 'function' then
    local ok_av, info = M.available(config)
    local status = (not ok_av) and 'not_installed' or 'unsupported'
    vim.schedule(function()
      cb({
        ok = false,
        status = status,
        models = {},
        reason = (info and info.reason) or 'native backend does not expose models()',
      })
    end)
    return
  end
  if backend.unavailable_native then
    vim.schedule(function()
      cb({
        ok = false,
        status = 'not_installed',
        models = {},
        reason = 'GitHub CopilotChat is unavailable',
      })
    end)
    return
  end
  require('plenary.async').run(function()
    local ok, raw = pcall(backend.models, backend)
    vim.schedule(function()
      if not ok then
        local msg = tostring(raw or 'failed to list native models')
        local low = msg:lower()
        local status = (low:find('auth', 1, true) or low:find('token', 1, true) or low:find('login', 1, true) or low:find('401', 1, true))
            and 'not_authenticated'
          or 'error'
        cb({ ok = false, status = status, models = {}, reason = msg })
        return
      end
      if type(raw) ~= 'table' then
        cb({ ok = false, status = 'error', models = {}, reason = 'backend.models() returned non-table' })
        return
      end
      local out = {}
      for _, m in ipairs(raw) do
        if type(m) == 'table' and type(m.id) == 'string' and m.id ~= '' then
          if (m.tools or m.id == 'auto') and m.picker ~= false then
            table.insert(out, {
              runtime = M.id,
              runtime_label = 'Copilot',
              id = m.id,
              name = m.name or m.id,
              source = 'runtime_catalog',
              availability = 'reported',
              tools = m.tools,
              picker = m.picker,
              multiplier = m.multiplier,
              reasoning_efforts = m.reasoning_efforts,
            })
          end
        end
      end
      cb({ ok = true, status = 'ok', models = out })
    end)
  end)
end

return M
