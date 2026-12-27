--- Official Google Antigravity Runtime Adapter (`agy acp` / `agy --print --output-format stream-json`).
---
--- Automatically probes the locally installed official `agy` CLI:
---   1. ACP transport (`agy acp`, JSON-RPC 2.0: `initialize`, `session/new`,
---      `session/prompt`, `session/update`, `session/request_permission`, `session/cancel`)
---      when supported by the installed CLI version.
---   2. Official CLI `stream-json` transport (`agy --print --output-format stream-json
---      --sandbox [--conversation <id>] [--model <m>] [--effort <e>] [--mode plan]`)
---      on CLI versions (e.g. `agy 1.1.27`) that expose print-mode NDJSON streaming.
---
--- Terms & Auth compliance (Phase 10):
---   - Uses official Antigravity CLI/ACP harness & user's own authentication only.
---   - NEVER extracts OAuth tokens, NEVER calls unofficial APIs, NEVER bypasses
---     the official harness, NEVER passes `--dangerously-skip-permissions` by default.
---   - Safe `argv` spawning only (no shell interpolation).
local util = require('coagent.core.util')
local Watchdog = require('coagent.runtime.watchdog')

local M = {
  id = 'antigravity',
  label = 'Antigravity (Official CLI / ACP)',
  kind = 'external',
  billing_unit = 'google_antigravity',
  held = false,
  capabilities = {
    streaming = true,
    session_resume = true,
    cancellation = true,
    approval_events = false, -- dynamically upgraded to true when `agy acp` is detected
    structured_results = true,
    usage_reporting = false, -- upgraded only when stream actually reports token counts
    readonly_enforcement = false, -- conservative: external CLI cannot hard-guarantee readonly
  },
}

local probe_cache = {}

local function agy_cfg(config)
  local rt = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime or {}
  return type(rt.antigravity) == 'table' and rt.antigravity or {}
end

local function detect_rate_limit(msg)
  local low = tostring(msg or ''):lower()
  return low:find('rate limit', 1, true) ~= nil
    or low:find('quota', 1, true) ~= nil
    or low:find('resource_exhausted', 1, true) ~= nil
    or low:find('429', 1, true) ~= nil
end

---@param config table?
---@return boolean ok, table info
function M.available(config)
  local cfg = agy_cfg(config)
  if cfg.enabled == false then
    return false, { reason = 'disabled in config (runtime.antigravity.enabled = false)', capabilities = M.capabilities }
  end
  if type(cfg.transport_factory) == 'function' then
    local mode = cfg.transport or 'acp'
    local caps = vim.tbl_extend('force', M.capabilities, {
      approval_events = (mode == 'acp'),
      usage_reporting = (mode == 'acp'),
    })
    return true, { version = cfg.mock_version or 'agy-fixture', transport = mode, capabilities = caps }
  end
  local bin = type(cfg.cmd) == 'string' and cfg.cmd ~= '' and cfg.cmd or 'agy'
  if probe_cache[bin] ~= nil then
    return probe_cache[bin].ok, probe_cache[bin].info
  end
  if vim.fn.executable(bin) ~= 1 then
    local info = {
      reason = string.format('`%s` CLI not found in PATH (install official Google Antigravity CLI)', bin),
      capabilities = M.capabilities,
    }
    probe_cache[bin] = { ok = false, info = info }
    return false, info
  end
  local ok_v, vres = pcall(function()
    return vim.system({ bin, '--version' }, { text = true }):wait(3000)
  end)
  local ver = (ok_v and vres and vres.code == 0) and vim.trim(vres.stdout or '') or 'unknown'
  local ok_h, hres = pcall(function()
    return vim.system({ bin, '--help' }, { text = true }):wait(3000)
  end)
  local help_txt = (ok_h and hres) and ((hres.stdout or '') .. (hres.stderr or '')) or ''
  local has_acp = help_txt:match('\n%s+acp%s+') ~= nil
  local transport = (cfg.transport == 'acp' and has_acp) and 'acp'
    or (cfg.transport == 'stream-json' and 'stream-json')
    or (has_acp and 'acp' or 'stream-json')
  local caps = vim.tbl_extend('force', M.capabilities, {
    approval_events = (transport == 'acp'),
  })
  local info = {
    version = ver ~= '' and ver or 'unknown',
    transport = transport,
    capabilities = caps,
  }
  probe_cache[bin] = { ok = true, info = info }
  return true, info
end

function M._clear_probe_cache()
  probe_cache = {}
end

local function spawn_pipe(bin, args, cwd)
  local uv = vim.uv or vim.loop
  local stdin = uv.new_pipe(false)
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)
  local on_line_cb, on_exit_cb, on_err_cb
  local buf = ''
  local closed = false

  local proc, pid = uv.spawn(bin, {
    args = args,
    cwd = cwd,
    stdio = { stdin, stdout, stderr },
  }, function(code, signal)
    closed = true
    if not stdin:is_closing() then stdin:close() end
    if not stdout:is_closing() then stdout:close() end
    if not stderr:is_closing() then stderr:close() end
    vim.schedule(function()
      if on_exit_cb then on_exit_cb(code, signal) end
    end)
  end)

  if not proc then
    if not stdin:is_closing() then stdin:close() end
    if not stdout:is_closing() then stdout:close() end
    if not stderr:is_closing() then stderr:close() end
    return nil, 'failed to spawn `' .. bin .. '`: ' .. tostring(pid)
  end

  stdout:read_start(function(err, chunk)
    if err or not chunk then return end
    buf = buf .. chunk
    while true do
      local nl = buf:find('\n', 1, true)
      if not nl then break end
      local line = buf:sub(1, nl - 1):gsub('\r$', '')
      buf = buf:sub(nl + 1)
      if line ~= '' and on_line_cb then
        vim.schedule(function() on_line_cb(line) end)
      end
    end
  end)

  stderr:read_start(function(_, chunk)
    if chunk and chunk ~= '' and on_err_cb then
      vim.schedule(function() on_err_cb(chunk) end)
    end
  end)

  return {
    send = function(msg_tbl)
      if closed or stdin:is_closing() then return false end
      local ok_e, line = pcall(vim.json.encode, msg_tbl)
      if not ok_e then return false end
      stdin:write(line .. '\n')
      return true
    end,
    close_stdin = function()
      if not closed and not stdin:is_closing() then
        stdin:shutdown(function()
          if not stdin:is_closing() then stdin:close() end
        end)
      end
    end,
    on_line = function(fn) on_line_cb = fn end,
    on_stderr = function(fn) on_err_cb = fn end,
    on_exit = function(fn) on_exit_cb = fn end,
    kill = function()
      if not closed and proc and not proc:is_closing() then
        pcall(proc.kill, proc, 'sigterm')
      end
    end,
  }
end

--- Run via official ACP JSON-RPC 2.0 (`agy acp`).
local function start_acp(transport, task, context, callbacks, cfg, version, t0)
  local cwd = task.cwd or context.cwd or context.workspace_root or vim.fn.getcwd()
  local Runtime = require('coagent.runtime')
  local rcfg = Runtime.resolve_config(context.config)
  local to = Runtime.resolve_timeouts(M.id, context.config, task)
  local next_id = 0
  local pending = {}
  local session_id = task.resume_session_id
  local loading_session = false
  local done, cancelled = false, false
  local text_chunks, approvals_log = {}, {}
  local responded_approvals = {}
  local usage_data = nil
  local requested_model = task.model or cfg.model
  if requested_model == '' then
    requested_model = nil
  end
  -- Round-6 P1-3: NEVER record an unconfirmed requested model as the actual
  -- model used! Only set `model_used` when confirmed by the ACP server.
  local model_used = nil
  local server_current_model = nil
  local model_fallback = false
  local effort_fallback = false
  local notices = {}
  local last_stop_reason = nil
  local effort_req = task.effort or cfg.effort
  if effort_req == '' or effort_req == 'off' then
    effort_req = nil
  end
  local stderr_buf = {}
  local wd = nil

  local function send_req(method, params, cb)
    next_id = next_id + 1
    local id = next_id
    pending[id] = cb
    transport.send({ jsonrpc = '2.0', id = id, method = method, params = params or vim.empty_dict() })
    return id
  end
  local function send_resp(id, result)
    transport.send({ jsonrpc = '2.0', id = id, result = result })
  end

  local function finish(status, err_msg, timeout_info)
    if done then return end
    done = true
    local stats = wd and wd:stats() or nil
    if wd then wd:stop() end
    pcall(transport.kill)
    local stderr_txt = #stderr_buf > 0 and util.clip(util.redact(vim.trim(table.concat(stderr_buf, ''))), 500) or nil
    local combined_err = err_msg
    if status ~= 'completed' and stderr_txt and stderr_txt ~= '' then
      combined_err = combined_err and (combined_err .. ': ' .. stderr_txt) or stderr_txt
    end
    local now_ms = type(rcfg._watchdog_clock) == 'function' and rcfg._watchdog_clock() or util.now()
    local res = Runtime.normalize_result({
      version = version,
      model = model_used,
      requested_model = requested_model,
      model_fallback = model_fallback,
      effort_fallback = effort_fallback,
      notices = notices,
      stop_reason = last_stop_reason,
      session_id = session_id,
      status = status,
      text = table.concat(text_chunks, ''),
      approvals = approvals_log,
      usage = usage_data,
      error = combined_err,
      rate_limited = detect_rate_limit(combined_err),
      cancelled = cancelled,
      timeout_kind = timeout_info and timeout_info.kind or nil,
      last_activity_ago_ms = (timeout_info and timeout_info.last_activity_ago_ms) or (stats and stats.last_activity_ago_ms) or nil,
      last_activity_kind = (timeout_info and timeout_info.last_activity_kind) or (stats and stats.last_activity_kind) or nil,
      duration_ms = (timeout_info and timeout_info.elapsed_ms) or math.max(0, now_ms - t0),
    }, M.id)
    if callbacks.on_done then callbacks.on_done(res) end
  end

  wd = Watchdog.new({
    runtime_id = M.id,
    runtime_label = 'Antigravity',
    hard_timeout_ms = to.hard_timeout_ms,
    idle_timeout_ms = to.idle_timeout_ms,
    tool_idle_timeout_ms = to.tool_idle_timeout_ms,
    approval_timeout_ms = to.approval_timeout_ms,
    clock = rcfg._watchdog_clock,
    timer_factory = rcfg._watchdog_timer_factory,
    on_timeout = function(info)
      if done then return end
      if session_id then
        pcall(transport.send, { jsonrpc = '2.0', method = 'session/cancel', params = { sessionId = session_id } })
      end
      finish('timeout', info.message, info)
    end,
  })

  local function extract_acp_usage(raw)
    if type(raw) ~= 'table' then return nil end
    local u = (type(raw.usage) == 'table' and raw.usage)
      or (type(raw._meta) == 'table' and type(raw._meta.antigravity) == 'table' and type(raw._meta.antigravity.turnUsage) == 'table' and raw._meta.antigravity.turnUsage)
      or raw
    local inp = tonumber(u.inputTokens or u.input_tokens)
    local out = tonumber(u.outputTokens or u.output_tokens)
    local tot = tonumber(u.totalTokens or u.total_tokens)
    local cached = tonumber(u.cachedReadTokens or u.cached_read_tokens or u.cachedTokens or u.cached_tokens)
    local cache_w = tonumber(u.cachedWriteTokens or u.cached_write_tokens or u.cache_write_tokens)
    local reason = tonumber(u.thoughtTokens or u.thought_tokens or u.reasoningTokens or u.reasoning_tokens)
    if not inp and not out and not tot then
      return nil
    end
    return {
      input_tokens = inp,
      output_tokens = out,
      cached_tokens = cached,
      cache_write_tokens = cache_w,
      reasoning_tokens = reason,
      total_tokens = tot or ((inp or 0) + (out or 0)),
      cache_accounting = 'exclusive',
    }
  end

  local function send_prompt()
    send_req('session/prompt', {
      sessionId = session_id,
      prompt = { { type = 'text', text = tostring(task.prompt or '') } },
    }, function(res, err)
      if err then
        return finish('failed', 'ACP session/prompt failed: ' .. tostring(err.message or vim.inspect(err)))
      end
      local final_u = extract_acp_usage(res)
      if final_u then
        usage_data = final_u
        if callbacks.on_usage then callbacks.on_usage(usage_data) end
      end
      local stop_reason = type(res) == 'table' and tostring(res.stopReason or 'end_turn') or 'end_turn'
      last_stop_reason = stop_reason
      if stop_reason == 'cancelled' then
        cancelled = true
        finish('cancelled', nil)
      elseif stop_reason == 'end_turn' or stop_reason == '' then
        finish('completed', nil)
      else
        -- Round-6 P1-3: Non-normal ACP stopReason (`max_tokens`, `refusal`,
        -- `max_turn_requests`, etc.) MUST NOT be treated as normal completion!
        finish('failed', 'ACP session/prompt stopped abnormally: stopReason=' .. stop_reason)
      end
    end)
  end

  transport.on_stderr(function(c) table.insert(stderr_buf, c) end)
  transport.on_exit(function(code)
    if not done then
      finish(cancelled and 'cancelled' or 'failed', cancelled and 'cancelled' or ('Antigravity ACP exited with code ' .. tostring(code)))
    end
  end)

  transport.on_line(function(line)
    if done or cancelled then return end
    local ok_d, msg = pcall(vim.json.decode, line)
    if not ok_d or type(msg) ~= 'table' then return end

    if msg.id ~= nil and msg.method == nil then
      local cb = pending[msg.id]
      pending[msg.id] = nil
      if cb then
        wd:touch('rpc_response')
        cb(msg.result, msg.error)
      end
      return
    end

    if msg.id ~= nil and msg.method == 'session/request_permission' then
      local p = type(msg.params) == 'table' and msg.params or {}
      local tc = type(p.toolCall) == 'table' and p.toolCall or {}
      local req_info = {
        id = tostring(msg.id),
        runtime = M.id,
        kind = 'exec',
        method = msg.method,
        title = tc.title or p.title,
        command = tc.command or (tc.rawInput and tc.rawInput.command),
        path = tc.path or (tc.rawInput and tc.rawInput.path),
        options = p.options,
        raw = p,
      }
      table.insert(approvals_log, { id = req_info.id, method = msg.method, title = req_info.title })
      local function reply_once(approved)
        if done or responded_approvals[req_info.id] then return end
        responded_approvals[req_info.id] = true
        wd:approval_end(req_info.id)
        local chosen = nil
        for _, opt in ipairs(p.options or {}) do
          local k = tostring(opt.kind or ''):lower()
          if approved and (k == 'allow_once' or k == 'allow') then chosen = opt.optionId; break end
          if (not approved) and (k == 'reject_once' or k == 'reject' or k == 'deny') then chosen = opt.optionId; break end
        end
        send_resp(msg.id, {
          outcome = chosen and { outcome = 'selected', optionId = chosen }
            or { outcome = approved and 'allow_once' or 'cancelled' },
        })
      end
      if type(callbacks.on_approval) == 'function' then
        wd:approval_start(req_info.id, to.approval_timeout_ms, function()
          reply_once(false)
        end)
        callbacks.on_approval(req_info, reply_once)
      else
        reply_once(false)
      end
      return
    end

    if msg.method == 'session/update' then
      local p = type(msg.params) == 'table' and msg.params or {}
      local upd = type(p.update) == 'table' and p.update or p
      local utype = upd.sessionUpdate or upd.type
      if utype == 'agent_message_chunk' then
        if not loading_session then
          local txt = type(upd.content) == 'table' and upd.content.text or upd.text or ''
          if txt ~= '' then
            wd:touch('text_delta')
            table.insert(text_chunks, txt)
            if callbacks.on_delta then callbacks.on_delta(txt) end
          end
        end
      elseif utype == 'agent_thought_chunk' or utype == 'thought_chunk' then
        if not loading_session then
          local txt = type(upd.content) == 'table' and upd.content.text or upd.text or ''
          if txt ~= '' then
            wd:touch('reasoning_delta')
          end
        end
      elseif utype == 'tool_call' or utype == 'tool_call_update' then
        if not loading_session then
          local tid = tostring(upd.toolCallId or upd.id or upd.title or 'tool')
          local st = tostring(upd.status or ''):lower()
          if st == 'completed' or st == 'failed' or st == 'cancelled' or st == 'error' or st == 'done' then
            wd:tool_end(tid)
          elseif utype == 'tool_call' or st == 'in_progress' or st == 'running' or st == 'pending' then
            wd:tool_start(tid, upd.title or upd.kind or tid)
          else
            wd:touch('tool_progress')
          end
        end
        if callbacks.on_item then
          callbacks.on_item(tostring(utype), upd)
        end
      elseif utype == 'usage_update' then
        local parsed_u = extract_acp_usage(upd)
        if parsed_u then
          local has_pos = (parsed_u.total_tokens and parsed_u.total_tokens > 0)
            or (parsed_u.input_tokens and parsed_u.input_tokens > 0)
            or (parsed_u.output_tokens and parsed_u.output_tokens > 0)
          if has_pos then
            wd:touch('usage')
          end
          usage_data = parsed_u
          if callbacks.on_usage then callbacks.on_usage(usage_data) end
        end
      elseif utype == 'current_model_update' or type(upd.modelId) == 'string' then
        local mid = upd.modelId or upd.model
        if type(mid) == 'string' and mid ~= '' then
          wd:touch('model_update')
          model_used = mid
        end
      elseif utype == 'available_commands_update' or utype == 'heartbeat' or utype == 'ping' then
        -- Non-progress metadata/heartbeat: explicitly do NOT refresh idle timer!
        if callbacks.on_item then
          callbacks.on_item(tostring(utype), upd)
        end
      elseif callbacks.on_item then
        callbacks.on_item(tostring(utype or 'session/update'), upd)
      end
    end
  end)

  send_req('initialize', {
    protocolVersion = 1,
    clientCapabilities = { fs = { readTextFile = false, writeTextFile = false } },
    clientInfo = { name = 'coagent.nvim', version = '1.0.0' },
  }, function(res, err)
    if err then
      return finish('failed', 'ACP initialize failed: ' .. tostring(err.message or vim.inspect(err)))
    end
    if type(res) == 'table' and type(res.agentInfo) == 'table' and res.agentInfo.version then
      version = res.agentInfo.version
    end
    local function configure_session_and_prompt(session_res)
      if type(session_res) == 'table' and type(session_res.models) == 'table' and type(session_res.models.currentModelId) == 'string' and session_res.models.currentModelId ~= '' then
        server_current_model = session_res.models.currentModelId
        if not requested_model then
          model_used = server_current_model
        end
      end
      local function apply_effort_then_prompt()
        if not effort_req then
          return send_prompt()
        end
        local effort_config_id = 'reasoning_effort'
        if type(session_res) == 'table' and type(session_res.configOptions) == 'table' then
          for _, opt in ipairs(session_res.configOptions) do
            if type(opt) == 'table' and type(opt.id) == 'string' then
              local low = opt.id:lower()
              if low:find('effort', 1, true) or low:find('reasoning', 1, true) or low:find('thinking', 1, true) then
                effort_config_id = opt.id
                break
              end
            end
          end
        end
        send_req('session/set_config_option', {
          sessionId = session_id,
          configId = effort_config_id,
          value = tostring(effort_req),
        }, function(_, eerr)
          if eerr then
            effort_fallback = true
            local emsg = type(eerr) == 'table' and (eerr.message or vim.inspect(eerr)) or tostring(eerr)
            table.insert(notices, string.format('Antigravity ACP effort `%s` rejected (%s); continuing with server default', tostring(effort_req), tostring(emsg)))
          end
          send_prompt()
        end)
      end
      if requested_model then
        send_req('session/set_model', {
          sessionId = session_id,
          modelId = requested_model,
        }, function(mres, merr)
          if not merr then
            if type(mres) == 'table' and type(mres.modelId or mres.model) == 'string' and (mres.modelId or mres.model) ~= '' then
              model_used = mres.modelId or mres.model
            else
              model_used = requested_model
            end
          else
            model_fallback = true
            -- Strictly record ONLY the server-confirmed model (or nil if unknown), NEVER the rejected model!
            model_used = server_current_model
            local mmsg = type(merr) == 'table' and (merr.message or vim.inspect(merr)) or tostring(merr)
            table.insert(notices, string.format('Antigravity ACP model `%s` rejected (%s); fell back to %s', tostring(requested_model), tostring(mmsg), tostring(server_current_model or 'server default (unknown)')))
          end
          apply_effort_then_prompt()
        end)
      else
        apply_effort_then_prompt()
      end
    end
    local function create_new_session()
      send_req('session/new', { cwd = cwd, mcpServers = {} }, function(sres, serr)
        if serr then
          return finish('failed', 'ACP session/new failed: ' .. tostring(serr.message or vim.inspect(serr)))
        end
        session_id = type(sres) == 'table' and sres.sessionId or nil
        configure_session_and_prompt(sres)
      end)
    end
    if session_id and session_id ~= '' then
      -- Official ACP requires `session/load` in a new process before `session/prompt`;
      -- suppress replayed history chunks during load and fall back to `session/new` if expired.
      loading_session = true
      send_req('session/load', { sessionId = session_id, cwd = cwd, mcpServers = {} }, function(lres, lerr)
        loading_session = false
        if lerr then
          session_id = nil
          return create_new_session()
        end
        if type(lres) == 'table' and lres.sessionId then
          session_id = lres.sessionId
        end
        configure_session_and_prompt(lres)
      end)
    else
      create_new_session()
    end
  end)

  return {
    id = M.id,
    ok = true,
    cancel = function()
      if done then return end
      cancelled = true
      if wd then wd:cancel() end
      if session_id then
        pcall(transport.send, { jsonrpc = '2.0', method = 'session/cancel', params = { sessionId = session_id } })
      end
      vim.defer_fn(function()
        if not done then finish('cancelled', 'cancelled by user') end
      end, 50)
    end,
  }
end

--- Run via official `agy --print --output-format stream-json --sandbox`.
local function start_cli_stream(transport, task, context, callbacks, cfg, version, t0)
  local Runtime = require('coagent.runtime')
  local rcfg = Runtime.resolve_config(context and context.config)
  local to = Runtime.resolve_timeouts(M.id, context and context.config, task)
  local done, cancelled = false, false
  local text_chunks = {}
  local session_id = task.resume_session_id
  local model_used = task.model or cfg.model
  local usage_data = nil
  local stderr_buf = {}
  local wd = nil

  local function finish(status, err_msg, timeout_info)
    if done then return end
    done = true
    local stats = wd and wd:stats() or nil
    if wd then wd:stop() end
    pcall(transport.kill)
    local stderr_txt = #stderr_buf > 0 and util.clip(util.redact(vim.trim(table.concat(stderr_buf, ''))), 500) or nil
    local combined_err = err_msg
    if status ~= 'completed' and stderr_txt and stderr_txt ~= '' then
      combined_err = combined_err and (combined_err .. ': ' .. stderr_txt) or stderr_txt
    end
    local now_ms = type(rcfg._watchdog_clock) == 'function' and rcfg._watchdog_clock() or util.now()
    local res = Runtime.normalize_result({
      version = version,
      model = model_used,
      session_id = session_id,
      status = status,
      text = table.concat(text_chunks, ''),
      usage = usage_data,
      error = combined_err,
      rate_limited = detect_rate_limit(combined_err),
      cancelled = cancelled,
      timeout_kind = timeout_info and timeout_info.kind or nil,
      last_activity_ago_ms = (timeout_info and timeout_info.last_activity_ago_ms) or (stats and stats.last_activity_ago_ms) or nil,
      last_activity_kind = (timeout_info and timeout_info.last_activity_kind) or (stats and stats.last_activity_kind) or nil,
      duration_ms = (timeout_info and timeout_info.elapsed_ms) or math.max(0, now_ms - t0),
    }, M.id)
    if callbacks.on_done then callbacks.on_done(res) end
  end

  wd = Watchdog.new({
    runtime_id = M.id,
    runtime_label = 'Antigravity',
    hard_timeout_ms = to.hard_timeout_ms,
    idle_timeout_ms = to.idle_timeout_ms,
    tool_idle_timeout_ms = to.tool_idle_timeout_ms,
    approval_timeout_ms = to.approval_timeout_ms,
    clock = rcfg._watchdog_clock,
    timer_factory = rcfg._watchdog_timer_factory,
    on_timeout = function(info)
      if not done then finish('timeout', info.message, info) end
    end,
  })

  transport.on_stderr(function(c) table.insert(stderr_buf, c) end)
  transport.on_line(function(line)
    if done or cancelled then return end
    local ok_d, ev = pcall(vim.json.decode, line)
    if not ok_d or type(ev) ~= 'table' then
      -- Plain text fallback line (skip pure whitespace so empty lines don't reset idle)
      if vim.trim(tostring(line or '')) ~= '' then
        wd:touch('stdout')
      end
      table.insert(text_chunks, line .. '\n')
      if callbacks.on_delta then callbacks.on_delta(line .. '\n') end
      return
    end
    local ev_name = ev.event or ev.type
    if ev_name == 'heartbeat' or ev_name == 'ping' or ev_name == 'keepalive' then
      return
    end
    local su = type(ev.step_update) == 'table' and ev.step_update or nil
    local res_obj = type(ev.result) == 'table' and ev.result or nil
    session_id = ev.conversation_id
      or ev.session_id
      or ev.conversationId
      or (su and su.conversation_id)
      or (res_obj and res_obj.conversation_id)
      or session_id
    model_used = ev.model or (res_obj and res_obj.model) or model_used

    local raw_u = (type(ev.usage) == 'table' and ev.usage)
      or (su and type(su.usage) == 'table' and su.usage)
      or (res_obj and type(res_obj.usage) == 'table' and res_obj.usage)
      or nil
    if raw_u then
      local inp = tonumber(raw_u.input_tokens or raw_u.inputTokens)
      local out = tonumber(raw_u.output_tokens or raw_u.outputTokens)
      local tot = tonumber(raw_u.total_tokens or raw_u.totalTokens)
      if (inp and inp > 0) or (out and out > 0) or (tot and tot > 0) then
        wd:touch('usage')
      end
      usage_data = {
        input_tokens = inp,
        output_tokens = out,
        cached_tokens = tonumber(raw_u.cache_read_tokens or raw_u.cachedReadTokens or raw_u.cached_tokens or raw_u.cachedInputTokens),
        cache_write_tokens = tonumber(raw_u.cache_write_tokens or raw_u.cachedWriteTokens or raw_u.cached_write_tokens),
        reasoning_tokens = tonumber(raw_u.reasoning_tokens or raw_u.reasoningTokens or raw_u.thought_tokens or raw_u.thoughtTokens),
        total_tokens = tot,
        cache_accounting = 'exclusive',
      }
      if callbacks.on_usage then callbacks.on_usage(usage_data) end
    end

    -- Tool execution lifecycle in stream-json
    if su and (su.step_type == 'tool_call' or su.step_type == 'command' or su.step_type == 'shell') then
      local tid = tostring(su.step_id or su.id or su.tool_name or su.step_type)
      local st = tostring(su.status or ''):lower()
      if st == 'completed' or st == 'failed' or st == 'done' or st == 'cancelled' then
        wd:tool_end(tid)
      else
        wd:tool_start(tid, su.tool_name or su.step_type)
      end
    elseif ev_name == 'tool_start' or ev_name == 'tool_call' then
      wd:tool_start(ev.id or ev.tool_call_id or ev.tool, ev.tool or ev.name)
    elseif ev_name == 'tool_end' or ev_name == 'tool_result' then
      wd:tool_end(ev.id or ev.tool_call_id or ev.tool)
    end

    -- Real `agy 1.1.27` stream-json events:
    --   `event="step_update"` with `step_update.step_type="agent_response"` & `step_update.text_delta`
    --   `event="result"` with `result.response` (fallback only if no deltas streamed)
    local delta = nil
    if su and type(su.text_delta) == 'string' and su.text_delta ~= '' then
      delta = su.text_delta
    elseif ev.delta and type(ev.delta) == 'string' and ev.delta ~= '' then
      delta = ev.delta
    elseif ev.text and type(ev.text) == 'string' and ev.text ~= '' then
      delta = ev.text
    elseif ev.type == 'message' and (ev.role == nil or ev.role == 'assistant') and type(ev.content) == 'string' and ev.content ~= '' then
      delta = ev.content
    elseif type(ev.message) == 'table' and type(ev.message.content) == 'string' and ev.message.content ~= '' then
      delta = ev.message.content
    elseif ev.type == 'result' and type(ev.result) == 'string' and ev.result ~= '' and #text_chunks == 0 then
      delta = ev.result
    elseif res_obj and type(res_obj.response) == 'string' and res_obj.response ~= '' and #text_chunks == 0 then
      delta = res_obj.response
    end
    if type(delta) == 'string' and delta ~= '' then
      wd:touch('text_delta')
      table.insert(text_chunks, delta)
      if callbacks.on_delta then callbacks.on_delta(delta) end
    end

    if ev_name == 'error' or ev.error or (res_obj and res_obj.status and tostring(res_obj.status):upper() ~= 'SUCCESS' and tostring(res_obj.status):upper() ~= 'COMPLETED') then
      local em = ev.error or (res_obj and (res_obj.error or res_obj.message or ('status=' .. tostring(res_obj.status)))) or ev.message or 'Antigravity CLI error'
      finish('failed', tostring(em))
    elseif callbacks.on_item and ev_name and ev_name ~= 'delta' then
      if su then
        if su.step_type ~= 'agent_response' and su.step_type ~= 'user_input' then
          callbacks.on_item(tostring(su.step_type or 'step_update'), su)
        end
      elseif ev_name ~= 'result' then
        callbacks.on_item(tostring(ev_name), ev)
      end
    end
  end)

  transport.on_exit(function(code)
    if not done then
      if cancelled then
        finish('cancelled', 'cancelled by user')
      elseif code == 0 then
        finish('completed', nil)
      else
        finish('failed', 'Antigravity CLI exited with code ' .. tostring(code))
      end
    end
  end)

  if transport.close_stdin then transport.close_stdin() end

  return {
    id = M.id,
    ok = true,
    cancel = function()
      if done then return end
      cancelled = true
      if wd then wd:cancel() end
      pcall(transport.kill)
      vim.defer_fn(function()
        if not done then finish('cancelled', 'cancelled by user') end
      end, 50)
    end,
  }
end

---@param task table
---@param context table
---@param callbacks table
---@return table handle
function M.start(task, context, callbacks)
  task = task or {}
  context = context or {}
  callbacks = callbacks or {}
  local cfg = agy_cfg(context.config)
  local cwd = task.cwd or context.cwd or context.workspace_root or vim.fn.getcwd()
  local rcfg = require('coagent.runtime').resolve_config(context.config)
  local t0 = type(rcfg._watchdog_clock) == 'function' and rcfg._watchdog_clock() or util.now()
  local ok_av, info = M.available(context.config)
  if not ok_av then
    local res = require('coagent.runtime').normalize_result({
      status = 'failed',
      error = info and info.reason or 'Antigravity runtime unavailable',
      duration_ms = 0,
    }, M.id)
    if callbacks.on_done then vim.schedule(function() callbacks.on_done(res) end) end
    return { id = M.id, ok = false, err = res.error, cancel = function() end }
  end

  local transport_kind = info.transport or 'stream-json'
  local transport, terr
  if type(cfg.transport_factory) == 'function' then
    transport, terr = cfg.transport_factory(task, context, transport_kind)
  else
    local bin = type(cfg.cmd) == 'string' and cfg.cmd ~= '' and cfg.cmd or 'agy'
    if transport_kind == 'acp' then
      transport, terr = spawn_pipe(bin, { 'acp' }, cwd)
    else
      -- Safe argv array; NEVER passes `--dangerously-skip-permissions` by default!
      -- Note: `agy` takes the prompt as the value of `--print=<prompt>` (Go flag);
      -- placing `--output-format` and other flags BEFORE `--print=<prompt>` avoids
      -- `--print` consuming the next flag as prompt text.
      local args = { '--output-format', 'stream-json' }
      if cfg.sandbox ~= false then
        table.insert(args, '--sandbox')
      end
      if task.resume_session_id and task.resume_session_id ~= '' then
        table.insert(args, '--conversation')
        table.insert(args, tostring(task.resume_session_id))
      end
      local model = task.model or cfg.model
      if model and model ~= '' then
        table.insert(args, '--model')
        table.insert(args, tostring(model))
      end
      local effort = task.effort or cfg.effort
      if effort and effort ~= '' and effort ~= 'off' then
        table.insert(args, '--effort')
        table.insert(args, tostring(effort))
      end
      if task.plan then
        table.insert(args, '--mode')
        table.insert(args, 'plan')
      elseif cfg.mode == 'accept-edits' then
        table.insert(args, '--mode')
        table.insert(args, 'accept-edits')
      end
      table.insert(args, '--print=' .. tostring(task.prompt or ''))
      transport, terr = spawn_pipe(bin, args, cwd)
    end
  end

  if not transport then
    local res = require('coagent.runtime').normalize_result({
      status = 'failed',
      error = terr or 'could not start Antigravity runtime',
      duration_ms = util.now() - t0,
    }, M.id)
    if callbacks.on_done then vim.schedule(function() callbacks.on_done(res) end) end
    return { id = M.id, ok = false, err = terr, cancel = function() end }
  end

  if transport_kind == 'acp' then
    return start_acp(transport, task, context, callbacks, cfg, info.version, t0)
  end
  return start_cli_stream(transport, task, context, callbacks, cfg, info.version, t0)
end

function M.cancel(handle)
  if handle and type(handle.cancel) == 'function' then
    handle.cancel()
  end
end

M.resume = M.start

local function classify_agy_error(msg)
  local low = tostring(msg or ''):lower()
  if low:find('method not found', 1, true) or low:find('-32601', 1, true) or low:find('unsupported', 1, true) then
    return 'unsupported'
  end
  if low:find('auth', 1, true) or low:find('login', 1, true) or low:find('sign in', 1, true) or low:find('unauthenticated', 1, true) or low:find('401', 1, true) then
    return 'not_authenticated'
  end
  return 'error'
end

local function extract_acp_models(res)
  local out = {}
  local seen = {}
  local function add(id, name, desc, is_cur)
    if type(id) ~= 'string' or id == '' or seen[id] then
      return
    end
    seen[id] = true
    table.insert(out, {
      runtime = M.id,
      runtime_label = 'Antigravity',
      id = id,
      name = (type(name) == 'string' and name ~= '') and name or id,
      description = type(desc) == 'string' and desc or nil,
      is_default = is_cur == true,
      source = 'runtime_catalog',
      availability = 'reported',
    })
  end
  if type(res) ~= 'table' then
    return out
  end
  local cur_id = (type(res.models) == 'table' and res.models.currentModelId) or res.currentModelId or nil
  local avail = (type(res.models) == 'table' and res.models.availableModels)
    or res.availableModels
    or (vim.islist(res.models) and res.models)
    or nil
  if type(avail) == 'table' then
    for _, item in ipairs(avail) do
      if type(item) == 'table' then
        local id = item.modelId or item.id or item.value
        add(id, item.name or item.displayName or item.label, item.description, id == cur_id)
      elseif type(item) == 'string' then
        add(item, item, nil, item == cur_id)
      end
    end
  end
  if #out == 0 and type(res.configOptions) == 'table' then
    for _, opt in ipairs(res.configOptions) do
      if type(opt) == 'table' then
        local oid = tostring(opt.id or opt.category or ''):lower()
        if oid == 'model' or oid:find('model', 1, true) then
          local cur_val = opt.currentValue
          local choices = opt.options or opt.values or {}
          for _, c in ipairs(choices) do
            if type(c) == 'table' then
              local id = c.value or c.id or c.modelId
              add(id, c.name or c.label or c.displayName, c.description, id == cur_val)
            elseif type(c) == 'string' then
              add(c, c, nil, c == cur_val)
            end
          end
        end
      end
    end
  end
  if #out == 0 and type(cur_id) == 'string' and cur_id ~= '' then
    add(cur_id, cur_id, nil, true)
  end
  return out
end

--- List models reported by the official Antigravity ACP harness (`session/options`
--- with fallback to `session/new` `availableModels` / `configOptions`).
--- NEVER invokes `session/prompt` or `--print` inference, and always uses an
--- isolated empty scratch directory so zero project source code is sent.
---@param config table?
---@param opts {timeout_ms:integer?}?
---@param cb fun(res:{ok:boolean, status:string, models:table[], reason:string?})
function M.list_models(config, opts, cb)
  opts = opts or {}
  local cfg = agy_cfg(config)
  if cfg.enabled == false then
    vim.schedule(function()
      cb({ ok = false, status = 'disabled', models = {}, reason = 'Antigravity runtime is disabled in config' })
    end)
    return
  end
  local ok_av, info = M.available(config)
  if not ok_av then
    vim.schedule(function()
      cb({ ok = false, status = 'not_installed', models = {}, reason = (info and info.reason) or 'Antigravity CLI not available' })
    end)
    return
  end
  local transport_kind = (info and info.transport) or 'stream-json'
  if transport_kind ~= 'acp' then
    vim.schedule(function()
      cb({
        ok = false,
        status = 'unsupported',
        models = {},
        reason = 'Antigravity stream-json CLI does not expose a model catalog (ACP transport required)',
      })
    end)
    return
  end

  local scratch_cwd = vim.fn.tempname() .. '-agy-models'
  vim.fn.mkdir(scratch_cwd, 'p')
  local function cleanup_scratch()
    pcall(vim.fn.delete, scratch_cwd, 'rf')
  end

  local transport, terr
  if type(cfg.transport_factory) == 'function' then
    transport, terr = cfg.transport_factory({ list_models = true, cwd = scratch_cwd }, { config = config, cwd = scratch_cwd, list_models = true }, 'acp')
  else
    local bin = type(cfg.cmd) == 'string' and cfg.cmd ~= '' and cfg.cmd or 'agy'
    transport, terr = spawn_pipe(bin, { 'acp' }, scratch_cwd)
  end
  if not transport then
    cleanup_scratch()
    vim.schedule(function()
      cb({ ok = false, status = 'error', models = {}, reason = terr or 'could not start Antigravity ACP' })
    end)
    return
  end

  local done = false
  local next_id = 0
  local pending = {}
  local models = {}
  local stderr_buf = {}
  local timeout_ms = tonumber(opts.timeout_ms) or 5000
  local timer = nil

  local function finish(ok, status, reason)
    if done then return end
    done = true
    if timer then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
      timer = nil
    end
    pcall(transport.kill)
    cleanup_scratch()
    local err_reason = reason
    if not ok and not err_reason and #stderr_buf > 0 then
      err_reason = util.clip(util.redact(vim.trim(table.concat(stderr_buf, ''))), 300)
    end
    vim.schedule(function()
      cb({ ok = ok, status = status, models = models, reason = err_reason })
    end)
  end

  local uv = vim.uv or vim.loop
  timer = uv.new_timer()
  timer:start(timeout_ms, 0, function()
    vim.schedule(function()
      finish(false, 'timeout', string.format('Antigravity ACP model catalog timed out after %dms', timeout_ms))
    end)
  end)

  local function send_req(method, params, on_resp)
    next_id = next_id + 1
    local id = next_id
    pending[id] = on_resp
    transport.send({ jsonrpc = '2.0', id = id, method = method, params = params or vim.empty_dict() })
  end

  transport.on_stderr(function(chunk)
    table.insert(stderr_buf, chunk)
  end)

  transport.on_exit(function(code)
    if not done then
      local stderr_txt = #stderr_buf > 0 and util.clip(util.redact(vim.trim(table.concat(stderr_buf, ''))), 300) or nil
      local status = stderr_txt and classify_agy_error(stderr_txt) or 'error'
      finish(false, status, stderr_txt or ('Antigravity ACP exited with code ' .. tostring(code)))
    end
  end)

  transport.on_line(function(line)
    if done then return end
    local ok_d, msg = pcall(vim.json.decode, line)
    if not ok_d or type(msg) ~= 'table' then return end
    if msg.id ~= nil and msg.method == nil then
      local handler = pending[msg.id]
      pending[msg.id] = nil
      if handler then
        handler(msg.result, msg.error)
      end
    end
  end)

  local function query_via_session_new()
    send_req('session/new', { cwd = scratch_cwd, mcpServers = {} }, function(sres, serr)
      if serr then
        local emsg = type(serr) == 'table' and (serr.message or vim.inspect(serr)) or tostring(serr)
        return finish(false, classify_agy_error(emsg), 'ACP session/new failed: ' .. emsg)
      end
      models = extract_acp_models(sres)
      if #models == 0 then
        return finish(false, 'unsupported', 'Antigravity ACP did not report availableModels or model configOptions')
      end
      finish(true, 'ok', nil)
    end)
  end

  send_req('initialize', {
    protocolVersion = 1,
    clientCapabilities = { fs = { readTextFile = false, writeTextFile = false } },
    clientInfo = { name = 'coagent.nvim', version = '1.0.0' },
  }, function(init_res, init_err)
    if init_err then
      local emsg = type(init_err) == 'table' and (init_err.message or vim.inspect(init_err)) or tostring(init_err)
      return finish(false, classify_agy_error(emsg), 'ACP initialize failed: ' .. emsg)
    end
    local init_models = extract_acp_models(init_res)
    if #init_models > 0 then
      models = init_models
      return finish(true, 'ok', nil)
    end
    -- Try official `session/options` first; if unsupported (-32601), fall back to `session/new`.
    send_req('session/options', { cwd = scratch_cwd }, function(ores, oerr)
      if not oerr then
        local opt_models = extract_acp_models(ores)
        if #opt_models > 0 then
          models = opt_models
          return finish(true, 'ok', nil)
        end
      else
        local emsg = type(oerr) == 'table' and (oerr.message or tostring(oerr.code or vim.inspect(oerr))) or tostring(oerr)
        local kind = classify_agy_error(emsg)
        if kind ~= 'unsupported' then
          return finish(false, kind, 'ACP session/options failed: ' .. emsg)
        end
      end
      query_via_session_new()
    end)
  end)
end

return M
