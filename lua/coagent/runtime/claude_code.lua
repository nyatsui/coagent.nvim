--- Claude Code Runtime Slot (HELD).
---
--- Reserved in the Runtime Adapter architecture so future official Claude Code
--- CLI integration requires zero orchestration redesign. Execution is strictly
--- disabled until official OSS distribution/integration terms are confirmed
--- with Anthropic (`https://code.claude.com/docs/en/legal-and-compliance`).
local M = {
  id = 'claude_code',
  label = 'Claude Code (Held — OSS terms confirmation pending)',
  kind = 'external',
  billing_unit = 'anthropic_subscription',
  held = true,
  hold_reason = 'pending confirmation of Anthropic OSS integration terms (https://code.claude.com/docs/en/legal-and-compliance)',
  capabilities = {
    streaming = false,
    session_resume = false,
    cancellation = false,
    approval_events = false,
    structured_results = false,
    usage_reporting = false,
    readonly_enforcement = false,
  },
}

function M.available()
  return false, {
    reason = M.hold_reason,
    held = true,
    capabilities = M.capabilities,
  }
end

function M.start(_, _, callbacks)
  local res = require('coagent.runtime').normalize_result({
    status = 'failed',
    error = 'Claude Code runtime is held: ' .. M.hold_reason,
  }, M.id)
  if callbacks and callbacks.on_done then
    vim.schedule(function()
      callbacks.on_done(res)
    end)
  end
  return { id = M.id, ok = false, err = res.error, cancel = function() end }
end

function M.cancel() end

M.resume = M.start

function M.list_models(_, _, cb)
  vim.schedule(function()
    cb({ ok = false, status = 'policy_blocked', models = {}, reason = M.hold_reason })
  end)
end

return M
