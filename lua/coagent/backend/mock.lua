--- Scripted mock LLM backend for tests (no network).
---
--- A script is a list of steps or a function(messages, n) -> step.
--- step = {
---   content = 'text',                       -- streamed in chunks
---   tool_calls = { { name = 'read_file', arguments = { path = 'a' } } },
---   error = 'message',                       -- request fails
---   delay_ms = 5,                            -- per chunk
---   hang = true,                             -- never answers (until cancelled)
---   effort = 'low',                          -- effort reported as sent (default: req.effort, never for 'auto')
---   notices = { 'text' },                    -- adapter notices returned with the result
--- }
local async = require('coagent.core.async')
local util = require('coagent.core.util')

---@class Coagent.MockBackend
local Mock = {}
Mock.__index = Mock

---@param script table|function
function Mock.new(script)
  return setmetatable({
    name = 'mock',
    script = script,
    requests = {},
    calls = 0,
    pending = nil,
    cancelled = 0,
  }, Mock)
end

function Mock.available()
  return true
end

function Mock:ensure_ready() end

function Mock:subscribe()
  return function() end
end

function Mock:default_model()
  return 'mock-model'
end

function Mock:models()
  return { { id = 'mock-model', name = 'Mock', tools = true, max_input_tokens = 64000 } }
end

function Mock:model_info()
  return self:models()[1]
end

-- Same shape as CopilotChat's copilot provider get_info() on a Copilot Free account.
Mock.usage_lines = {
  '  **Premium requests**',
  '   Usage: 0 / 0 (0.0%)',
  '   Remaining: 0',
  '  **Chat**',
  '   Usage: 12 / 50 (24.0%)',
  '   Remaining: 38',
  '  **Completions**',
  '   Usage: 100 / 2000 (5.0%)',
  '   Remaining: 1900',
  ' **Quota** resets on: 2026-11-01',
}

function Mock:usage()
  self.usage_calls = (self.usage_calls or 0) + 1
  local res = require('coagent.backend.copilotchat').parse_usage(Mock.usage_lines)
  res.fetched_at = os.time()
  return res
end

function Mock.is_account_limit(err)
  return require('coagent.backend.copilotchat').is_account_limit(err)
end

function Mock.retry_after_ms(err, now)
  return require('coagent.backend.copilotchat').retry_after_ms(err, now)
end

function Mock.is_model_unavailable(err)
  if Mock.is_account_limit(err) then
    return false
  end
  err = tostring(err)
  return err:find('429', 1, true) ~= nil
end

function Mock.is_retryable(err)
  if Mock.is_account_limit(err) then
    return false
  end
  err = tostring(err)
  return err:find('retryable', 1, true) ~= nil or err:find('429', 1, true) ~= nil
end

local function next_step(self, messages, req)
  self.calls = self.calls + 1
  if type(self.script) == 'function' then
    return self.script(messages, self.calls, req) or { content = 'done' }
  end
  return self.script[self.calls] or { content = 'done' }
end

Mock.ask = async.wrap(function(self, req, cb)
  table.insert(self.requests, {
    messages = vim.deepcopy(req.messages),
    tools = req.tools,
    system_prompt = req.system_prompt,
    model = req.model,
    headless = req.headless,
    effort = req.effort,
    role = req.role,
    temperature = req.temperature,
  })
  local step = next_step(self, req.messages, req)
  local finished = false
  local function finish(res, err)
    if finished then
      return
    end
    finished = true
    self.pending = nil
    vim.schedule(function()
      cb(res, err)
    end)
  end
  self.pending = function()
    self.cancelled = self.cancelled + 1
    finish({ cancelled = true, content = '', tool_calls = {}, usage = {} })
  end

  if step.hang then
    return
  end
  if step.error then
    finish(nil, step.error)
    return
  end

  local content = step.content or ''
  local chunks = {}
  local size = math.max(1, math.ceil(#content / (step.chunks or 4)))
  for i = 1, #content, size do
    table.insert(chunks, content:sub(i, i + size - 1))
  end

  local tool_calls = {}
  for i, tc in ipairs(step.tool_calls or {}) do
    table.insert(tool_calls, {
      id = tc.id or ('call_' .. self.calls .. '_' .. i),
      name = tc.name,
      arguments = type(tc.arguments) == 'table' and util.json_encode(tc.arguments) or (tc.arguments or '{}'),
    })
  end

  local i = 0
  local function tick()
    if finished then
      return
    end
    i = i + 1
    if i <= #chunks then
      if req.on_delta then
        req.on_delta(chunks[i], '')
      end
      vim.defer_fn(tick, step.delay_ms or 1)
    else
      local su = type(step.usage) == 'table' and step.usage or nil
      local usage_out
      if su and next(su) == nil and step.tokens == nil and step.input_tokens == nil and step.output_tokens == nil then
        usage_out = {}
      else
        local inp = (su and su.input_tokens ~= nil) and su.input_tokens or step.input_tokens
        local out = (su and su.output_tokens ~= nil) and su.output_tokens or step.output_tokens
        local tot = (su and su.total_tokens ~= nil) and su.total_tokens or step.tokens
        if tot == nil then
          tot = (su and (inp ~= nil or out ~= nil)) and ((inp or 0) + (out or 0)) or (#content + 100)
        end
        usage_out = {
          total_tokens = tot,
          max_tokens = (su and su.max_tokens) or step.max_tokens or 64000,
          input_tokens = inp,
          output_tokens = out,
          cached_tokens = (su and su.cached_tokens ~= nil) and su.cached_tokens or step.cached_tokens,
          cache_write_tokens = (su and su.cache_write_tokens ~= nil) and su.cache_write_tokens or step.cache_write_tokens,
          reasoning_tokens = (su and su.reasoning_tokens ~= nil) and su.reasoning_tokens or step.reasoning_tokens,
        }
      end
      finish({
        content = content,
        tool_calls = tool_calls,
        usage = usage_out,
        model = step.resolved_model or req.model,
        effort = step.effort or (req.model ~= 'auto' and req.effort or nil),
        notices = step.notices,
      })
    end
  end
  vim.defer_fn(tick, step.delay_ms or 1)
end, 3)

function Mock:cancel()
  if self.pending then
    self.pending()
    return true
  end
  return false
end

return Mock
