--- Deterministic Mock External Runtime for unit/contract/Graph/eval testing
--- (zero network access, works without Codex or Antigravity installed).
local util = require('coagent.core.util')

local M = {}

---@param opts {id:string?, label:string?, version:string?, billing_unit:string?, capabilities:table?, script:fun(task:table, ctx:table, callbacks:table):table?}?
---@return table adapter
function M.new(opts)
  opts = opts or {}
  local id = opts.id or 'mock_ext'
  local calls = {}
  local adapter = {
    id = id,
    label = opts.label or ('Mock External (' .. id .. ')'),
    kind = 'external',
    version = opts.version or 'mock-1.0',
    billing_unit = opts.billing_unit or 'mock_unit',
    held = opts.held == true,
    calls = calls,
    capabilities = opts.capabilities or {
      streaming = true,
      session_resume = true,
      cancellation = true,
      approval_events = true,
      structured_results = true,
      usage_reporting = true,
      readonly_enforcement = true,
    },
  }

  function adapter.available()
    if opts.unavailable then
      return false, { reason = tostring(opts.unavailable), capabilities = adapter.capabilities }
    end
    return not adapter.held, { version = adapter.version, transport = 'mock', capabilities = adapter.capabilities }
  end

  function adapter.start(task, context, callbacks)
    callbacks = callbacks or {}
    local t0 = util.now()
    local cancelled = false
    table.insert(calls, {
      prompt = task.prompt,
      model = task.model,
      readonly = task.readonly,
      resume_session_id = task.resume_session_id,
      cwd = task.cwd or (context and context.cwd),
      graph_node_id = task.graph_node_id,
    })

    local handle = {
      id = id,
      ok = true,
      cancel = function()
        cancelled = true
      end,
    }

    vim.schedule(function()
      if cancelled then
        if callbacks.on_done then
          callbacks.on_done(require('coagent.runtime').normalize_result({
            status = 'cancelled',
            cancelled = true,
            duration_ms = util.now() - t0,
          }, id))
        end
        return
      end

      local scripted = type(opts.script) == 'function' and opts.script(task, context, callbacks, #calls) or {}
      if type(scripted) == 'table' and scripted.async then
        -- Script itself drives callbacks and calls `on_done`
        return
      end

      local function finalize(override)
        local out = type(override) == 'table' and override or (type(scripted) == 'table' and scripted or {})
        if out.text and out.text ~= '' and callbacks.on_delta then
          callbacks.on_delta(out.text)
        end
        if out.usage and callbacks.on_usage then
          callbacks.on_usage(out.usage)
        end
        if type(out.write_files) == 'table' then
          local base = task.cwd or (context and (context.cwd or context.workspace_root))
          if base then
            for rel, content in pairs(out.write_files) do
              local p = base .. '/' .. rel
              vim.fn.mkdir(vim.fs.dirname(p), 'p')
              util.write_file(p, content)
            end
          end
        end
        if callbacks.on_done then
          callbacks.on_done(require('coagent.runtime').normalize_result(vim.tbl_extend('force', {
            version = adapter.version,
            model = out.model or task.model or 'mock-ext-model',
            session_id = out.session_id or task.resume_session_id or (id .. '-sess-' .. tostring(#calls)),
            billing_unit = adapter.billing_unit,
            duration_ms = math.max(1, util.now() - t0),
          }, out), id))
        end
      end

      if type(scripted) == 'table' and scripted.approval_request and type(callbacks.on_approval) == 'function' then
        callbacks.on_approval(scripted.approval_request, function(approved)
          if approved then
            finalize(scripted.after_approval or scripted)
          else
            finalize({ status = 'failed', error = 'approval declined by user', text = 'Declined.' })
          end
        end)
      else
        finalize()
      end
    end)

    return handle
  end

  function adapter.cancel(handle)
    if handle and type(handle.cancel) == 'function' then
      handle.cancel()
    end
  end

  adapter.resume = adapter.start
  return adapter
end

return M
