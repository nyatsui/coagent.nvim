--- Official OpenAI Codex App Server Runtime Adapter (`codex app-server`).
---
--- Connects to the official local `codex app-server` subprocess over stdio using
--- line-delimited JSON-RPC 2.0:
---   - Handshake    : `initialize` -> `initialized`
---   - Session      : `thread/start` / `thread/resume`
---   - Execution    : `turn/start` / `turn/interrupt`
---   - Streaming    : `item/agentMessage/delta`, `item/started`,
---                    `item/commandExecution/outputDelta`, `item/completed`,
---                    `thread/tokenUsage/updated`, `turn/completed`
---   - Approvals    : server-initiated `item/commandExecution/requestApproval`
---                    and `item/fileChange/requestApproval` forwarded to coagent's
---                    approval UI (NEVER auto-approved!).
---
--- Terms & Auth compliance (Phase 10):
---   - Assumes user has authenticated via official Codex CLI.
---   - NEVER reads Codex OAuth tokens or calls unofficial APIs.
---   - Respects official sandbox policy (`read-only` / `workspace-write`).
---   - Uses safe `argv` arrays (never shell string interpolation).
local util = require('coagent.core.util')
local Watchdog = require('coagent.runtime.watchdog')

local M = {
  id = 'codex',
  label = 'Codex (Official App Server)',
  kind = 'external',
  billing_unit = 'openai_subscription',
  transport = 'codex-app-server-stdio',
  held = false,
  capabilities = {
    streaming = true,
    session_resume = true,
    cancellation = true,
    approval_events = true,
    structured_results = true,
    usage_reporting = true,
    readonly_enforcement = true, -- official `sandbox = "read-only"`
  },
}

local probe_cache = {}

local function codex_cfg(config)
  local rt = type(config) == 'table' and type(config.runtime) == 'table' and config.runtime or {}
  return type(rt.codex) == 'table' and rt.codex or {}
end

local function detect_rate_limit(msg)
  local low = tostring(msg or ''):lower()
  return low:find('rate limit', 1, true) ~= nil
    or low:find('usage limit', 1, true) ~= nil
    or low:find('quota', 1, true) ~= nil
    or low:find('too many requests', 1, true) ~= nil
    or low:find('429', 1, true) ~= nil
end

---@param config table?
---@return boolean ok, table info
function M.available(config)
  local cfg = codex_cfg(config)
  if cfg.enabled == false then
    return false, { reason = 'disabled in config (runtime.codex.enabled = false)', capabilities = M.capabilities }
  end
  if type(cfg.transport_factory) == 'function' then
    return true, { version = cfg.mock_version or 'codex-fixture', transport = 'injected', capabilities = M.capabilities }
  end
  local bin = type(cfg.cmd) == 'string' and cfg.cmd ~= '' and cfg.cmd or 'codex'
  if probe_cache[bin] ~= nil then
    return probe_cache[bin].ok, probe_cache[bin].info
  end
  if vim.fn.executable(bin) ~= 1 then
    local info = { reason = string.format('`%s` CLI not found in PATH (install official OpenAI Codex CLI and sign in)', bin), capabilities = M.capabilities }
    probe_cache[bin] = { ok = false, info = info }
    return false, info
  end
  local ok_v, res = pcall(function()
    return vim.system({ bin, '--version' }, { text = true }):wait(3000)
  end)
  local ver = (ok_v and res and res.code == 0) and vim.trim(res.stdout or '') or 'unknown'
  local info = {
    version = ver ~= '' and ver or 'unknown',
    transport = M.transport,
    capabilities = M.capabilities,
  }
  probe_cache[bin] = { ok = true, info = info }
  return true, info
end

function M._clear_probe_cache()
  probe_cache = {}
end

--- Spawn a real `codex app-server` libuv stdio pipe transport using safe `argv`.
---@param cfg table
---@param cwd string
---@return table? transport, string? err
local function spawn_stdio_transport(cfg, cwd)
  local uv = vim.uv or vim.loop
  local bin = type(cfg.cmd) == 'string' and cfg.cmd ~= '' and cfg.cmd or 'codex'
  local args = type(cfg.args) == 'table' and vim.deepcopy(cfg.args) or { 'app-server' }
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
    return nil, 'failed to spawn `' .. bin .. ' ' .. table.concat(args, ' ') .. '`: ' .. tostring(pid)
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
        vim.schedule(function()
          on_line_cb(line)
        end)
      end
    end
  end)

  stderr:read_start(function(_, chunk)
    if chunk and chunk ~= '' and on_err_cb then
      vim.schedule(function()
        on_err_cb(chunk)
      end)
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

--- Core JSON-RPC 2.0 Codex App Server session driver (testable with injected transport).
---@param task table { prompt, model?, readonly?, timeout_ms?, resume_session_id?, cwd? }
---@param context table { config?, cwd?, workspace_root? }
---@param callbacks table { on_delta?, on_item?, on_approval?, on_usage?, on_done? }
---@return table handle
function M.start(task, context, callbacks)
  task = task or {}
  context = context or {}
  callbacks = callbacks or {}
  local cfg = codex_cfg(context.config)
  local cwd = task.cwd or context.cwd or context.workspace_root or vim.fn.getcwd()
  local Runtime = require('coagent.runtime')
  local rcfg = Runtime.resolve_config(context.config)
  local to = Runtime.resolve_timeouts(M.id, context.config, task)
  local t0 = type(rcfg._watchdog_clock) == 'function' and rcfg._watchdog_clock() or util.now()

  local transport, terr
  if type(cfg.transport_factory) == 'function' then
    transport, terr = cfg.transport_factory(task, context)
  else
    transport, terr = spawn_stdio_transport(cfg, cwd)
  end
  if not transport then
    local res = require('coagent.runtime').normalize_result({
      status = 'failed',
      error = terr or 'could not connect to Codex App Server',
      duration_ms = util.now() - t0,
    }, M.id)
    if callbacks.on_done then
      vim.schedule(function() callbacks.on_done(res) end)
    end
    return { id = M.id, ok = false, err = terr, cancel = function() end }
  end

  local next_id = 0
  local pending = {}
  local thread_id = task.resume_session_id
  local turn_id = nil
  local done = false
  local cancelled = false
  local text_chunks = {}
  local changed_files, changed_seen = {}, {}
  local approvals_log = {}
  local responded_approvals = {}
  local usage_data = nil
  local server_version = nil
  local model_used = task.model or cfg.model
  local effort_req = task.effort or cfg.effort
  if effort_req == '' or effort_req == 'off' then
    effort_req = nil
  end
  local stderr_buf = {}
  local wd = nil

  local function send_req(method, params, on_resp)
    next_id = next_id + 1
    local id = next_id
    pending[id] = on_resp
    transport.send({ id = id, method = method, params = params or vim.empty_dict() })
    return id
  end

  local function send_notif(method, params)
    transport.send({ method = method, params = params or vim.empty_dict() })
  end

  local function send_resp(id, result)
    transport.send({ id = id, result = result })
  end

  local function finish(status, err_msg, timeout_info)
    if done then return end
    done = true
    local stats = wd and wd:stats() or nil
    if wd then
      wd:stop()
    end
    pcall(transport.kill)
    local full_text = table.concat(text_chunks, '')
    local combined_err = err_msg
    if not combined_err and status == 'failed' and #stderr_buf > 0 then
      combined_err = util.clip(util.redact(table.concat(stderr_buf, '')), 500)
    end
    local now_ms = type(rcfg._watchdog_clock) == 'function' and rcfg._watchdog_clock() or util.now()
    local result = Runtime.normalize_result({
      version = server_version,
      model = model_used,
      session_id = thread_id,
      status = status,
      text = full_text,
      changed_files = changed_files,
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
    if callbacks.on_done then
      callbacks.on_done(result)
    end
  end

  wd = Watchdog.new({
    runtime_id = M.id,
    runtime_label = 'Codex',
    hard_timeout_ms = to.hard_timeout_ms,
    idle_timeout_ms = to.idle_timeout_ms,
    tool_idle_timeout_ms = to.tool_idle_timeout_ms,
    approval_timeout_ms = to.approval_timeout_ms,
    clock = rcfg._watchdog_clock,
    timer_factory = rcfg._watchdog_timer_factory,
    on_timeout = function(info)
      if done then return end
      if thread_id and turn_id then
        pcall(send_req, 'turn/interrupt', { threadId = thread_id, turnId = turn_id }, function() end)
      end
      finish('timeout', info.message, info)
    end,
  })

  local function start_turn()
    local turn_params = {
      threadId = thread_id,
      input = { { type = 'text', text = tostring(task.prompt or '') } },
    }
    if model_used and model_used ~= '' then
      turn_params.model = model_used
    end
    if effort_req then
      turn_params.effort = effort_req
    end
    send_req('turn/start', turn_params, function(res, err)
      if err then
        return finish('failed', 'turn/start failed: ' .. tostring(err.message or vim.inspect(err)))
      end
      if type(res) == 'table' then
        if type(res.turn) == 'table' then
          turn_id = res.turn.id
          if type(res.turn.model) == 'string' and res.turn.model ~= '' then
            model_used = res.turn.model
          end
        end
        if type(res.model) == 'string' and res.model ~= '' then
          model_used = res.model
        end
      end
    end)
  end

  local function open_thread()
    local sandbox_mode = task.readonly and 'read-only' or (cfg.sandbox or 'workspace-write')
    if thread_id and thread_id ~= '' then
      local resume_params = {
        threadId = thread_id,
        cwd = cwd,
        sandbox = sandbox_mode,
      }
      if model_used and model_used ~= '' then
        resume_params.model = model_used
      end
      if effort_req then
        resume_params.config = { model_reasoning_effort = effort_req }
      end
      send_req('thread/resume', resume_params, function(res, err)
        if err then
          -- Fallback: start a fresh thread if old thread ID expired
          thread_id = nil
          open_thread()
          return
        end
        if type(res) == 'table' then
          if type(res.thread) == 'table' then
            if res.thread.id then
              thread_id = res.thread.id
            end
            if type(res.thread.model) == 'string' and res.thread.model ~= '' then
              model_used = res.thread.model
            end
          end
          if type(res.model) == 'string' and res.model ~= '' then
            model_used = res.model
          end
        end
        start_turn()
      end)
      return
    end
    local params = {
      cwd = cwd,
      sandbox = sandbox_mode,
      approvalPolicy = cfg.approval_policy or 'on-request',
    }
    if model_used and model_used ~= '' then
      params.model = model_used
    end
    if effort_req then
      params.config = { model_reasoning_effort = effort_req }
    end
    send_req('thread/start', params, function(res, err)
      if err then
        return finish('failed', 'thread/start failed: ' .. tostring(err.message or vim.inspect(err)))
      end
      if type(res) == 'table' then
        if type(res.thread) == 'table' then
          thread_id = res.thread.id
          if type(res.thread.model) == 'string' and res.thread.model ~= '' then
            model_used = res.thread.model
          end
        end
        if type(res.model) == 'string' and res.model ~= '' then
          model_used = res.model
        end
      end
      start_turn()
    end)
  end

  transport.on_stderr(function(chunk)
    table.insert(stderr_buf, chunk)
  end)

  transport.on_exit(function(code)
    if not done then
      finish(cancelled and 'cancelled' or 'failed', cancelled and 'cancelled' or ('Codex App Server exited unexpectedly with code ' .. tostring(code)))
    end
  end)

  transport.on_line(function(line)
    if done or cancelled then return end
    local ok_d, msg = pcall(vim.json.decode, line)
    if not ok_d or type(msg) ~= 'table' then return end

    -- 1. Response to client-initiated request
    if msg.id ~= nil and msg.method == nil then
      local cb = pending[msg.id]
      pending[msg.id] = nil
      if cb then
        wd:touch('rpc_response')
        cb(msg.result, msg.error)
      end
      return
    end

    -- 2. Server-initiated reverse request (Approvals — NEVER auto-approved!)
    if msg.id ~= nil and type(msg.method) == 'string' then
      local method = msg.method
      local params = type(msg.params) == 'table' and msg.params or {}
      if method == 'item/commandExecution/requestApproval' or method == 'item/fileChange/requestApproval' then
        local req_info = {
          id = tostring(msg.id),
          runtime = M.id,
          kind = method == 'item/fileChange/requestApproval' and 'write' or 'exec',
          method = method,
          command = params.command,
          path = params.path or params.filePath,
          diff = params.diff,
          reason = params.reason,
          raw = params,
        }
        table.insert(approvals_log, { id = req_info.id, method = method, command = params.command, path = req_info.path })
        local function reply_once(approved, reason)
          if done or responded_approvals[req_info.id] then
            return
          end
          responded_approvals[req_info.id] = true
          wd:approval_end(req_info.id)
          -- Official Codex App Server response: `accept` or `decline`
          send_resp(msg.id, { decision = approved and 'accept' or 'decline', reason = reason })
        end
        if type(callbacks.on_approval) == 'function' then
          wd:approval_start(req_info.id, to.approval_timeout_ms, function()
            reply_once(false, 'approval_timeout: approval timed out (auto-declined safely)')
          end)
          callbacks.on_approval(req_info, reply_once)
        else
          -- Safe default: NEVER auto-approve when no approval handler is attached!
          reply_once(false, 'no approval UI attached')
        end
      else
        send_resp(msg.id, { error = 'unsupported client method: ' .. method })
      end
      return
    end

    -- 3. Server notifications (streaming deltas, items, usage, completion)
    local method = msg.method
    local params = type(msg.params) == 'table' and msg.params or {}
    local function is_tool_item_type(t)
      return t == 'commandExecution' or t == 'fileChange' or t == 'mcpToolCall' or t == 'toolCall' or t == 'webSearch'
    end
    if method == 'item/agentMessage/delta' then
      local delta = tostring(params.delta or params.text or '')
      if delta ~= '' then
        wd:touch('text_delta')
        table.insert(text_chunks, delta)
        if callbacks.on_delta then callbacks.on_delta(delta) end
      end
    elseif method == 'item/reasoning/summaryTextDelta' or method == 'item/reasoning/textDelta' then
      local delta = tostring(params.delta or params.text or '')
      if delta ~= '' then
        wd:touch('reasoning_delta')
      end
    elseif method == 'item/started' or method == 'item/completed' then
      local it = type(params.item) == 'table' and params.item or params
      if is_tool_item_type(it.type) then
        local tid = tostring(it.id or it.callId or it.type)
        if method == 'item/started' then
          wd:tool_start(tid, it.type)
        else
          wd:tool_end(tid)
        end
      else
        wd:touch(method)
      end
      if it.type == 'agentMessage' and method == 'item/completed' and type(it.text) == 'string' and #text_chunks == 0 then
        table.insert(text_chunks, it.text)
        if callbacks.on_delta then callbacks.on_delta(it.text) end
      end
      if it.type == 'fileChange' and type(it.changes) == 'table' then
        for _, ch in ipairs(it.changes) do
          local p = ch.path or ch.filePath
          if type(p) == 'string' and p ~= '' and not changed_seen[p] then
            changed_seen[p] = true
            table.insert(changed_files, p)
          end
        end
      end
      if callbacks.on_item then
        callbacks.on_item(method, it)
      end
    elseif method == 'item/commandExecution/outputDelta' then
      local out_d = tostring(params.delta or params.output or params.text or '')
      if out_d ~= '' then
        wd:touch('tool_output')
      end
      if callbacks.on_item then
        callbacks.on_item(method, params)
      end
    elseif method == 'thread/tokenUsage/updated' then
      local tok = type(params.tokenUsage) == 'table' and params.tokenUsage or (type(params.usage) == 'table' and params.usage or params)
      local last = type(tok.last) == 'table' and tok.last or tok
      local inp = tonumber(last.inputTokens or last.input_tokens)
      local out = tonumber(last.outputTokens or last.output_tokens)
      local tot = tonumber(last.totalTokens or last.total_tokens)
      if (inp and inp > 0) or (out and out > 0) or (tot and tot > 0) then
        wd:touch('usage')
        usage_data = {
          input_tokens = inp,
          output_tokens = out,
          cached_tokens = tonumber(last.cachedInputTokens or last.cached_tokens),
          reasoning_tokens = tonumber(last.reasoningOutputTokens or last.reasoning_tokens),
          total_tokens = tot,
          cache_accounting = 'inclusive',
        }
        if callbacks.on_usage then callbacks.on_usage(usage_data) end
      end
    elseif method == 'turn/started' then
      wd:touch('turn_started')
      if type(params.turn) == 'table' then
        if params.turn.id then
          turn_id = params.turn.id
        end
        if type(params.turn.model) == 'string' and params.turn.model ~= '' then
          model_used = params.turn.model
        end
      end
    elseif method == 'turn/completed' then
      wd:touch('turn_completed')
      local turn = type(params.turn) == 'table' and params.turn or {}
      if type(turn.model) == 'string' and turn.model ~= '' then
        model_used = turn.model
      end
      local st = tostring(turn.status or 'completed')
      local err_msg = type(turn.error) == 'table' and (turn.error.message or vim.inspect(turn.error)) or (type(turn.error) == 'string' and turn.error or nil)
      if st == 'interrupted' then
        cancelled = true
        finish('cancelled', err_msg)
      elseif st == 'failed' or err_msg then
        finish('failed', err_msg or 'Codex turn failed')
      else
        finish('completed', nil)
      end
    elseif method == 'error' then
      local em = type(params.error) == 'table' and params.error.message or tostring(params.message or vim.inspect(params))
      finish('failed', em)
    end
  end)

  -- Begin official Codex App Server handshake
  send_req('initialize', {
    clientInfo = { name = 'coagent.nvim', version = '1.0.0' },
  }, function(res, err)
    if err then
      return finish('failed', 'Codex initialize failed: ' .. tostring(err.message or vim.inspect(err)))
    end
    if type(res) == 'table' then
      server_version = (type(res.serverInfo) == 'table' and res.serverInfo.version) or res.userAgent or res.version or server_version
    end
    send_notif('initialized', {})
    open_thread()
  end)

  return {
    id = M.id,
    ok = true,
    cancel = function()
      if done then return end
      cancelled = true
      if wd then wd:cancel() end
      if thread_id and turn_id then
        pcall(send_req, 'turn/interrupt', { threadId = thread_id, turnId = turn_id }, function() end)
      end
      vim.defer_fn(function()
        if not done then
          finish('cancelled', 'cancelled by user')
        end
      end, 50)
    end,
  }
end

function M.cancel(handle)
  if handle and type(handle.cancel) == 'function' then
    handle.cancel()
  end
end

M.resume = M.start

local function classify_codex_error(msg)
  local low = tostring(msg or ''):lower()
  if low:find('method not found', 1, true) or low:find('-32601', 1, true) or low:find('unsupported', 1, true) then
    return 'unsupported'
  end
  if low:find('auth', 1, true) or low:find('login', 1, true) or low:find('sign in', 1, true) or low:find('unauthorized', 1, true) or low:find('401', 1, true) then
    return 'not_authenticated'
  end
  return 'error'
end

--- List models reported by the official Codex App Server via `model/list` RPC
--- (with cursor pagination, filtering hidden models, zero LLM inference, and
--- zero workspace context transmitted).
---@param config table?
---@param opts {timeout_ms:integer?, include_hidden:boolean?}?
---@param cb fun(res:{ok:boolean, status:string, models:table[], reason:string?})
function M.list_models(config, opts, cb)
  opts = opts or {}
  local cfg = codex_cfg(config)
  if cfg.enabled == false then
    vim.schedule(function()
      cb({ ok = false, status = 'disabled', models = {}, reason = 'Codex runtime is disabled in config' })
    end)
    return
  end
  local ok_av, av_info = M.available(config)
  if not ok_av then
    vim.schedule(function()
      cb({ ok = false, status = 'not_installed', models = {}, reason = (av_info and av_info.reason) or 'Codex CLI not available' })
    end)
    return
  end

  -- Always use an empty temporary directory so zero project source code is exposed.
  local scratch_cwd = vim.fn.tempname() .. '-codex-models'
  vim.fn.mkdir(scratch_cwd, 'p')
  local function cleanup_scratch()
    pcall(vim.fn.delete, scratch_cwd, 'rf')
  end

  local transport, terr
  if type(cfg.transport_factory) == 'function' then
    transport, terr = cfg.transport_factory({ list_models = true, cwd = scratch_cwd }, { config = config, cwd = scratch_cwd, list_models = true })
  else
    transport, terr = spawn_stdio_transport(cfg, scratch_cwd)
  end
  if not transport then
    cleanup_scratch()
    vim.schedule(function()
      cb({ ok = false, status = 'error', models = {}, reason = terr or 'could not connect to Codex App Server' })
    end)
    return
  end

  local done = false
  local next_id = 0
  local pending = {}
  local models = {}
  local seen_ids = {}
  local stderr_buf = {}
  local pages = 0
  local max_pages = 10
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
      finish(false, 'timeout', string.format('Codex model/list timed out after %dms', timeout_ms))
    end)
  end)

  local function send_req(method, params, on_resp)
    next_id = next_id + 1
    local id = next_id
    pending[id] = on_resp
    transport.send({ id = id, method = method, params = params or vim.empty_dict() })
  end

  local function send_notif(method, params)
    transport.send({ method = method, params = params or vim.empty_dict() })
  end

  local function fetch_page(cursor)
    pages = pages + 1
    local params = {}
    if type(cursor) == 'string' and cursor ~= '' then
      params.cursor = cursor
    end
    if opts.include_hidden == true then
      params.includeHidden = true
    end
    send_req('model/list', next(params) ~= nil and params or vim.empty_dict(), function(res, err)
      if err then
        local emsg = type(err) == 'table' and (err.message or tostring(err.code or vim.inspect(err))) or tostring(err)
        return finish(false, classify_codex_error(emsg), 'Codex model/list failed: ' .. emsg)
      end
      local list = type(res) == 'table' and (res.data or res.models or (vim.islist(res) and res)) or {}
      for _, item in ipairs(list) do
        if type(item) == 'table' then
          local id = item.id or item.model or item.slug
          local hidden = item.hidden == true
          if type(id) == 'string' and id ~= '' and (opts.include_hidden == true or not hidden) and not seen_ids[id] then
            seen_ids[id] = true
            table.insert(models, {
              runtime = M.id,
              runtime_label = 'Codex',
              id = id,
              name = item.displayName or item.name or id,
              description = item.description,
              is_default = item.isDefault == true,
              source = 'runtime_catalog',
              availability = 'reported',
            })
          end
        elseif type(item) == 'string' and item ~= '' and not seen_ids[item] then
          seen_ids[item] = true
          table.insert(models, {
            runtime = M.id,
            runtime_label = 'Codex',
            id = item,
            name = item,
            source = 'runtime_catalog',
            availability = 'reported',
          })
        end
      end
      local next_cursor = type(res) == 'table' and (res.nextCursor or res.next_cursor) or nil
      if type(next_cursor) == 'string' and next_cursor ~= '' and pages < max_pages then
        fetch_page(next_cursor)
      else
        finish(true, 'ok', nil)
      end
    end)
  end

  transport.on_stderr(function(chunk)
    table.insert(stderr_buf, chunk)
  end)

  transport.on_exit(function(code)
    if not done then
      local stderr_txt = #stderr_buf > 0 and util.clip(util.redact(vim.trim(table.concat(stderr_buf, ''))), 300) or nil
      local status = stderr_txt and classify_codex_error(stderr_txt) or 'error'
      finish(false, status, stderr_txt or ('Codex App Server exited with code ' .. tostring(code)))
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

  send_req('initialize', {
    clientInfo = { name = 'coagent.nvim', version = '1.0.0' },
  }, function(_, err)
    if err then
      local emsg = type(err) == 'table' and (err.message or vim.inspect(err)) or tostring(err)
      return finish(false, classify_codex_error(emsg), 'Codex initialize failed: ' .. emsg)
    end
    send_notif('initialized', {})
    fetch_page(nil)
  end)
end

return M
