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

return M
