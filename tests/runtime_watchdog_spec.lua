local Watchdog = require('coagent.runtime.watchdog')
local Runtime = require('coagent.runtime')
local Codex = require('coagent.runtime.codex')
local Agy = require('coagent.runtime.antigravity')
local Agent = require('coagent.agent')
local GraphEngine = require('coagent.agent.graph_engine')
local config = require('coagent.config')
local util = require('coagent.core.util')

--- Deterministic virtual clock + timer scheduler (zero real-time sleeping).
local function make_virtual_clock(start_ms)
  local now = start_ms or 0
  local timers = {}
  local next_id = 0

  local function clock()
    return now
  end

  local function timer_factory()
    next_id = next_id + 1
    local rec = { id = next_id, active = false, closed = false, due = nil, cb = nil }
    timers[rec.id] = rec
    return {
      start = function(_, delay_ms, cb)
        if rec.closed then return end
        rec.active = true
        rec.due = now + math.max(1, math.floor(tonumber(delay_ms) or 1))
        rec.cb = cb
      end,
      stop = function(_)
        rec.active = false
        rec.due = nil
      end,
      close = function(_)
        rec.active = false
        rec.closed = true
        rec.due = nil
        rec.cb = nil
      end,
    }
  end

  local function advance(delta_ms)
    local target = now + delta_ms
    while true do
      local earliest = nil
      for _, rec in pairs(timers) do
        if rec.active and not rec.closed and rec.due <= target then
          if not earliest or rec.due < earliest.due or (rec.due == earliest.due and rec.id < earliest.id) then
            earliest = rec
          end
        end
      end
      if not earliest then
        break
      end
      now = earliest.due
      earliest.active = false
      earliest.due = nil
      local fn = earliest.cb
      if fn then
        fn()
      end
    end
    now = target
  end

  local function open_timer_count()
    local n = 0
    for _, rec in pairs(timers) do
      if not rec.closed then n = n + 1 end
    end
    return n
  end

  local function active_timer_count()
    local n = 0
    for _, rec in pairs(timers) do
      if rec.active and not rec.closed then n = n + 1 end
    end
    return n
  end

  return {
    clock = clock,
    timer_factory = timer_factory,
    advance = advance,
    open_timer_count = open_timer_count,
    active_timer_count = active_timer_count,
  }
end

local function make_mock_transport(on_send)
  local line_cb, stderr_cb, exit_cb
  local killed = false
  local sent = {}
  return {
    send = function(msg)
      table.insert(sent, msg)
      if on_send then on_send(msg, function(raw) if line_cb then line_cb(raw) end end) end
      return true
    end,
    on_line = function(fn) line_cb = fn end,
    on_stderr = function(fn) stderr_cb = fn end,
    on_exit = function(fn) exit_cb = fn end,
    close_stdin = function() end,
    kill = function() killed = true end,
    emit_line = function(raw) if line_cb then line_cb(raw) end end,
    emit_json = function(tbl) if line_cb then line_cb(vim.json.encode(tbl)) end end,
    emit_stderr = function(s) if stderr_cb then stderr_cb(s) end end,
    emit_exit = function(code) if exit_cb then exit_cb(code) end end,
    was_killed = function() return killed end,
    sent = sent,
  }
end

describe('Runtime Watchdog & Idle Timeout', function()
  local temp_dirs = {}
  local function track(d) table.insert(temp_dirs, d) end

  after_each(function()
    for _, d in ipairs(temp_dirs) do
      pcall(vim.fn.delete, d, 'rf')
    end
    temp_dirs = {}
  end)

  local function mkrepo()
    local root = vim.fn.tempname() .. '-wd-repo'
    vim.fn.mkdir(root, 'p')
    util.write_file(root .. '/app.lua', 'return { v = 1 }\n')
    vim.system({ 'git', 'init', '-q' }, { cwd = root }):wait()
    vim.system({ 'git', 'config', 'user.email', 'wd@example.com' }, { cwd = root }):wait()
    vim.system({ 'git', 'config', 'user.name', 'WD Test' }, { cwd = root }):wait()
    vim.system({ 'git', 'add', '-A' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '-q', '-m', 'init' }, { cwd = root }):wait()
    local real = vim.uv.fs_realpath(root) or root
    track(real)
    return real
  end

  it('1. Continuous valid progress extends idle timeout past idle_timeout_ms without firing', function()
    local vc = make_virtual_clock(0)
    local fired = {}
    local wd = Watchdog.new({
      runtime_id = 'antigravity',
      runtime_label = 'Antigravity',
      hard_timeout_ms = 900000, -- 15m
      idle_timeout_ms = 300000, -- 5m
      clock = vc.clock,
      timer_factory = vc.timer_factory,
      on_timeout = function(info) table.insert(fired, info) end,
    })

    -- Advance 4m + touch, repeat 3 times (12m total > 5m idle, < 15m hard)
    vc.advance(240000)
    assert.are.equal(0, #fired)
    wd:touch('text_delta')
    vc.advance(240000)
    assert.are.equal(0, #fired)
    wd:touch('text_delta')
    vc.advance(240000)
    assert.are.equal(0, #fired)
    assert.are.equal(720000, wd:stats().elapsed_ms)
    wd:stop()
    assert.are.equal(0, vc.open_timer_count())
  end)

  it('2. Inactivity fires idle_timeout with structured Runtime/Elapsed/Last activity/Result report', function()
    local vc = make_virtual_clock(0)
    local fired = {}
    local wd = Watchdog.new({
      runtime_id = 'antigravity',
      runtime_label = 'Antigravity',
      hard_timeout_ms = 900000,
      idle_timeout_ms = 300000,
      clock = vc.clock,
      timer_factory = vc.timer_factory,
      on_timeout = function(info) table.insert(fired, info) end,
    })

    vc.advance(200000)
    wd:touch('text_delta')
    vc.advance(300000) -- 5m since last touch, 8m20s total
    assert.are.equal(1, #fired)
    assert.are.equal('idle_timeout', fired[1].kind)
    assert.are.equal(500000, fired[1].elapsed_ms)
    assert.are.equal(300000, fired[1].last_activity_ago_ms)
    assert.is_truthy(fired[1].message:find('Runtime: Antigravity', 1, true))
    assert.is_truthy(fired[1].message:find('Elapsed: 8m 20s', 1, true))
    assert.is_truthy(fired[1].message:find('Last activity: 5m 00s ago', 1, true))
    assert.is_truthy(fired[1].message:find('Result: idle_timeout', 1, true))
    assert.are.equal(0, vc.open_timer_count())
  end)

  it('3. Hard timeout stops execution at hard_timeout_ms even while progress continues', function()
    local vc = make_virtual_clock(0)
    local fired = {}
    local wd = Watchdog.new({
      runtime_id = 'codex',
      runtime_label = 'Codex',
      hard_timeout_ms = 900000, -- 15m
      idle_timeout_ms = 300000, -- 5m
      clock = vc.clock,
      timer_factory = vc.timer_factory,
      on_timeout = function(info) table.insert(fired, info) end,
    })

    for _ = 1, 7 do
      vc.advance(120000) -- 2m steps
      wd:touch('text_delta')
    end
    assert.are.equal(0, #fired) -- at 14m
    vc.advance(60000) -- hits 15m hard timeout even though last touch was 1m ago!
    assert.are.equal(1, #fired)
    assert.are.equal('hard_timeout', fired[1].kind)
    assert.are.equal(900000, fired[1].elapsed_ms)
    assert.are.equal(60000, fired[1].last_activity_ago_ms)
    assert.is_truthy(fired[1].message:find('Result: hard_timeout', 1, true))
    -- Advancing further never fires a second time
    vc.advance(600000)
    assert.are.equal(1, #fired)
  end)

  it('4. Long-running confirmed tool execution pauses idle timeout (Codex & Antigravity ACP) while hard timeout still holds', function()
    -- A. Antigravity ACP adapter with virtual clock
    local vc = make_virtual_clock(0)
    local tr = make_mock_transport(function(msg, emit)
      if msg.method == 'initialize' then
        emit(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } }))
      elseif msg.method == 'session/new' then
        emit(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { sessionId = 's-tool', models = { currentModelId = 'gemini-helium-low' } } }))
      end
    end)
    local done_res = nil
    local cfg = {
      runtime = {
        _watchdog_clock = vc.clock,
        _watchdog_timer_factory = vc.timer_factory,
        antigravity = {
          enabled = true,
          transport = 'acp',
          timeout_ms = 900000, -- 15m hard
          idle_timeout_ms = 300000, -- 5m idle
          tool_idle_timeout_ms = 0, -- pause idle during active tools
          transport_factory = function() return tr end,
        },
      },
    }
    Agy.start({ prompt = 'Train model', cwd = vim.fn.getcwd() }, { config = cfg, cwd = vim.fn.getcwd() }, {
      on_done = function(r) done_res = r end,
    })
    -- Start a long tool call (e.g. 8-minute training run with silent stdout)
    tr.emit_json({
      jsonrpc = '2.0',
      method = 'session/update',
      params = { update = { sessionUpdate = 'tool_call', toolCallId = 'tc-train', title = 'python train.py', status = 'in_progress' } },
    })
    vc.advance(480000) -- 8m > 5m idle timeout: MUST NOT idle-timeout during active tool!
    assert.is_nil(done_res)

    -- Finish tool call -> idle timer resumes -> 5m of silence afterwards DOES idle-timeout!
    tr.emit_json({
      jsonrpc = '2.0',
      method = 'session/update',
      params = { update = { sessionUpdate = 'tool_call_update', toolCallId = 'tc-train', status = 'completed' } },
    })
    vc.advance(299000)
    assert.is_nil(done_res)
    -- Non-progress events (heartbeat, empty chunk, available_commands_update, used=0 usage_update) MUST NOT extend idle!
    tr.emit_json({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'available_commands_update' } } })
    tr.emit_json({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'usage_update', used = 0, size = 1048576 } } })
    tr.emit_json({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = '' } } } })
    vc.advance(1000)
    assert.is_not_nil(done_res)
    assert.are.equal('timeout', done_res.status)
    assert.are.equal('idle_timeout', done_res.timeout_kind)
    assert.are.equal(0, vc.open_timer_count())

    -- B. Hard timeout STILL enforces cap even if tool never finishes
    local vc2 = make_virtual_clock(0)
    local tr2 = make_mock_transport(function(msg, emit)
      if msg.method == 'initialize' then
        emit(vim.json.encode({ id = msg.id, result = { serverInfo = { version = '0.180.0' } } }))
      elseif msg.method == 'thread/start' then
        emit(vim.json.encode({ id = msg.id, result = { thread = { id = 'th-1', model = 'gpt-6.1-sol' } } }))
      elseif msg.method == 'turn/start' then
        emit(vim.json.encode({ id = msg.id, result = { turn = { id = 'tu-1' } } }))
      end
    end)
    local res2 = nil
    Codex.start({ prompt = 'Long tool', cwd = vim.fn.getcwd() }, {
      config = {
        runtime = {
          _watchdog_clock = vc2.clock,
          _watchdog_timer_factory = vc2.timer_factory,
          codex = { enabled = true, timeout_ms = 900000, idle_timeout_ms = 300000, transport_factory = function() return tr2 end },
        },
      },
      cwd = vim.fn.getcwd(),
    }, { on_done = function(r) res2 = r end })
    tr2.emit_json({ method = 'item/started', params = { item = { id = 'cmd-1', type = 'commandExecution' } } })
    vc2.advance(899000)
    assert.is_nil(res2)
    vc2.advance(1000)
    assert.is_not_nil(res2)
    assert.are.equal('timeout', res2.status)
    assert.are.equal('hard_timeout', res2.timeout_kind)
    assert.are.equal(0, vc2.open_timer_count())
  end)

  it('5. Approval wait pauses idle timeout, fires approval_timeout independently, and resumes idle after approval', function()
    local vc = make_virtual_clock(0)
    local ap_timeouts, wd_timeouts = {}, {}
    local wd = Watchdog.new({
      runtime_id = 'codex',
      runtime_label = 'Codex',
      hard_timeout_ms = 900000,
      idle_timeout_ms = 60000, -- 1m idle
      approval_timeout_ms = 120000, -- 2m approval
      clock = vc.clock,
      timer_factory = vc.timer_factory,
      on_timeout = function(info) table.insert(wd_timeouts, info) end,
    })

    vc.advance(50000)
    wd:approval_start('ap-1', 120000, function(info) table.insert(ap_timeouts, info) end)
    -- Wait 90s (> 60s idle timeout, < 120s approval timeout): MUST NOT idle-timeout!
    vc.advance(90000)
    assert.are.equal(0, #wd_timeouts)
    assert.are.equal(0, #ap_timeouts)
    -- Complete approval -> idle timer resumes cleanly
    wd:approval_end('ap-1')
    vc.advance(59000)
    assert.are.equal(0, #wd_timeouts)
    -- Start second approval and let approval_timeout expire at 120s
    wd:approval_start('ap-2', 120000, function(info) table.insert(ap_timeouts, info) end)
    vc.advance(120000)
    assert.are.equal(1, #ap_timeouts)
    assert.are.equal('approval_timeout', ap_timeouts[1].kind)
    assert.are.equal(0, #wd_timeouts)
    -- After approval timed out, idle timer resumed and fires after 60s of inactivity
    vc.advance(60000)
    assert.are.equal(1, #wd_timeouts)
    assert.are.equal('idle_timeout', wd_timeouts[1].kind)
    assert.are.equal(0, vc.open_timer_count())
  end)

  it('6. idle_timeout_ms = 0 disables idle timeout only, and runtime/role/task override precedence works cleanly', function()
    local cfg = vim.tbl_deep_extend('force', config.defaults(), {
      runtime = {
        default_timeout_ms = 900000,
        idle_timeout_ms = 300000,
        codex = { timeout_ms = 800000, idle_timeout_ms = 0 },
        antigravity = { timeout_ms = 700000, idle_timeout_ms = 180000 },
      },
      roles = {
        critic = { timeout_ms = nil, idle_timeout_ms = 240000 },
      },
    })
    local t_cdx = Runtime.resolve_timeouts('codex', cfg, {})
    assert.are.equal(800000, t_cdx.hard_timeout_ms)
    assert.are.equal(0, t_cdx.idle_timeout_ms)

    local t_agy = Runtime.resolve_timeouts('antigravity', cfg, {})
    assert.are.equal(700000, t_agy.hard_timeout_ms)
    assert.are.equal(180000, t_agy.idle_timeout_ms)

    -- Role override beats runtime config; task override beats role override
    local t_role = Runtime.resolve_timeouts('antigravity', cfg, { role = 'critic' })
    assert.are.equal(700000, t_role.hard_timeout_ms) -- critic.timeout_ms=nil does NOT shorten external runtime!
    assert.are.equal(240000, t_role.idle_timeout_ms)

    local t_task = Runtime.resolve_timeouts('antigravity', cfg, { role = 'critic', timeout_ms = 500000, idle_timeout_ms = 0 })
    assert.are.equal(500000, t_task.hard_timeout_ms)
    assert.are.equal(0, t_task.idle_timeout_ms)

    -- Verify idle_timeout_ms = 0 in Watchdog never fires idle_timeout, only hard_timeout
    local vc = make_virtual_clock(0)
    local fired = {}
    local wd = Watchdog.new({
      runtime_id = 'codex',
      hard_timeout_ms = 900000,
      idle_timeout_ms = 0,
      clock = vc.clock,
      timer_factory = vc.timer_factory,
      on_timeout = function(info) table.insert(fired, info) end,
    })
    vc.advance(899000)
    assert.are.equal(0, #fired)
    vc.advance(1000)
    assert.are.equal(1, #fired)
    assert.are.equal('hard_timeout', fired[1].kind)
  end)

  it('7 & 8. Cancel releases all timers AND late transport events after timeout/cancel never re-fire on_done or double-record usage', function()
    local vc = make_virtual_clock(0)
    local tr = make_mock_transport()
    local done_calls = 0
    local delta_calls = 0
    local handle = Agy.start({ prompt = 'stream test', cwd = vim.fn.getcwd() }, {
      config = {
        runtime = {
          _watchdog_clock = vc.clock,
          _watchdog_timer_factory = vc.timer_factory,
          antigravity = {
            enabled = true,
            transport = 'stream-json',
            timeout_ms = 900000,
            idle_timeout_ms = 60000,
            transport_factory = function() return tr end,
          },
        },
      },
      cwd = vim.fn.getcwd(),
    }, {
      on_delta = function() delta_calls = delta_calls + 1 end,
      on_done = function() done_calls = done_calls + 1 end,
    })

    tr.emit_json({ event = 'step_update', step_update = { step_type = 'agent_response', text_delta = 'hi' } })
    assert.are.equal(1, delta_calls)
    handle.cancel()
    -- Timers immediately released on cancel
    assert.are.equal(0, vc.open_timer_count())
    -- Late events after cancel MUST be ignored
    vc.advance(1000000)
    tr.emit_json({ event = 'step_update', step_update = { step_type = 'agent_response', text_delta = 'late' } })
    tr.emit_exit(0)
    assert.is_true(vim.wait(300, function() return done_calls >= 1 end, 10))
    assert.are.equal(1, done_calls)
    assert.are.equal(1, delta_calls)

    -- Same check on idle_timeout: late exit/deltas NEVER trigger a second on_done
    local vc2 = make_virtual_clock(0)
    local tr2 = make_mock_transport()
    local results = {}
    Agy.start({ prompt = 'hang test', cwd = vim.fn.getcwd() }, {
      config = {
        runtime = {
          _watchdog_clock = vc2.clock,
          _watchdog_timer_factory = vc2.timer_factory,
          antigravity = {
            enabled = true,
            transport = 'stream-json',
            timeout_ms = 900000,
            idle_timeout_ms = 60000,
            transport_factory = function() return tr2 end,
          },
        },
      },
      cwd = vim.fn.getcwd(),
    }, {
      on_done = function(r) table.insert(results, r) end,
    })
    -- Heartbeat lines must not reset idle timer
    vc2.advance(30000)
    tr2.emit_json({ event = 'heartbeat' })
    tr2.emit_line('   ')
    vc2.advance(30000)
    assert.are.equal(1, #results)
    assert.are.equal('timeout', results[1].status)
    assert.are.equal('idle_timeout', results[1].timeout_kind)
    tr2.emit_json({ event = 'step_update', step_update = { step_type = 'agent_response', text_delta = 'too late' } })
    tr2.emit_exit(0)
    assert.are.equal(1, #results)
    assert.are.equal(0, vc2.open_timer_count())
  end)

  it('9. Builder, external Critic (one-shot & critic_loop), and Task Graph propagate timeouts and never treat Critic timeout as success', function()
    local root = mkrepo()
    local sbase = vim.fn.tempname() .. '-wd-state'
    track(sbase)
    vim.fn.mkdir(sbase .. '/sessions', 'p')
    vim.fn.mkdir(sbase .. '/usage', 'p')
    vim.fn.mkdir(sbase .. '/ledger', 'p')

    local seen_builder_to, seen_critic_to = nil, nil
    Runtime.register({
      id = 'wd_mock_builder',
      label = 'WD Mock Builder',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_builder_to = { hard = task.timeout_ms, idle = task.idle_timeout_ms }
        util.write_file(root .. '/app.lua', 'return { v = 2 }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'b', text = 'Edited app.lua' })
        end)
        return { id = 'wd_mock_builder', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'wd_mock_critic_timeout',
      label = 'WD Mock Critic Timeout',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_critic_to = { hard = task.timeout_ms, idle = task.idle_timeout_ms }
        vim.schedule(function()
          cbs.on_done({
            status = 'timeout',
            timeout_kind = 'idle_timeout',
            error = Watchdog.format_timeout_report({
              runtime_label = 'WD Mock Critic',
              elapsed_ms = 501000,
              last_activity_ago_ms = 301000,
              kind = 'idle_timeout',
            }),
          })
        end)
        return { id = 'wd_mock_critic_timeout', ok = true, cancel = function() end }
      end,
    })

    local poison = {
      ask = function() error('COPILOT MUST NOT BE CALLED') end,
      stream = function() error('COPILOT MUST NOT BE CALLED') end,
      models = function() return {} end,
    }
    local cfg = vim.tbl_deep_extend('force', config.defaults(), {
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = {
        default = 'wd_mock_builder',
        default_timeout_ms = 900000,
        idle_timeout_ms = 300000,
        wd_mock_critic_timeout = { timeout_ms = 900000, idle_timeout_ms = 300000 },
      },
      roles = {
        builder_runtime = 'wd_mock_builder',
        critic_runtime = 'wd_mock_critic_timeout',
        final_check = 'critic_loop',
        review_gate = { mode = 'edits_only' },
        critic = { independent_verification = false },
      },
    })
    local ctrl = Agent.build({ config = cfg, backend = poison, root = root })
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Update app.lua')
    assert.is_true(vim.wait(5000, function() return done end, 15))

    -- Builder & external Critic both got 900s hard / 300s idle (NOT shortened to native 120s!)
    assert.are.equal(900000, seen_builder_to.hard)
    assert.are.equal(300000, seen_builder_to.idle)
    assert.are.equal(900000, seen_critic_to.hard)
    assert.are.equal(300000, seen_critic_to.idle)

    -- Critic idle_timeout MUST fail closed (NEVER treated as review success!)
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_timeout', sum.reason)
    assert.are.equal('idle_timeout', sum.timeout_kind)
    assert.are.equal('idle_timeout', ctrl.session.review_state.timeout_kind)
    pcall(function() ctrl:dispose() end)

    -- Verify GraphEngine propagates node/runtime timeout_ms & idle_timeout_ms into worktree rt.start
    local seen_graph_to = nil
    Runtime.register({
      id = 'wd_mock_graph_rt',
      label = 'WD Mock Graph RT',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_graph_to = { hard = task.timeout_ms, idle = task.idle_timeout_ms }
        util.write_file(task.cwd .. '/graph_out.txt', 'ok\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'g', text = 'Done' })
          -- Duplicate late on_done MUST be ignored by single-shot guard!
          cbs.on_done({ status = 'completed', model = 'g', text = 'Duplicate' })
        end)
        return { id = 'wd_mock_graph_rt', ok = true, cancel = function() end }
      end,
    })
    local gcfg = vim.tbl_deep_extend('force', config.defaults(), {
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = {
        default = 'wd_mock_graph_rt',
        default_timeout_ms = 900000,
        idle_timeout_ms = 300000,
      },
      roles = { final_check = 'off' },
    })
    local gctrl = Agent.build({ config = gcfg, backend = poison, root = root })
    local ok_g, gerr = gctrl.graph_engine:start({
      id = 'g-wd',
      objective = 'test graph timeout propagation',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'Node 1',
          task = 'Write graph_out.txt',
          runtime = 'wd_mock_graph_rt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'graph_out.txt' } },
          timeout_ms = 600000,
          idle_timeout_ms = 180000,
        },
      },
      edges = {},
    })
    assert.is_true(ok_g, tostring(gerr))
    assert.is_true(vim.wait(5000, function()
      local r = gctrl.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'cancelled')
    end, 15))
    local run = gctrl.graph_engine:run()
    assert.is_table(run)
    assert.are.equal('completed', run.state)
    assert.are.equal(600000, seen_graph_to.hard)
    assert.are.equal(180000, seen_graph_to.idle)
    assert.are.equal(1, run.usage.requests) -- duplicate on_done did NOT double-count usage!
    pcall(function() gctrl:dispose() end)
  end)

  it('10. Native Runtime (Copilot) preserves existing 120s critic default and behavior with zero regression', function()
    local root = mkrepo()
    local sbase = vim.fn.tempname() .. '-wd-native'
    track(sbase)
    vim.fn.mkdir(sbase .. '/sessions', 'p')
    vim.fn.mkdir(sbase .. '/usage', 'p')
    vim.fn.mkdir(sbase .. '/ledger', 'p')

    local seen_req = nil
    local backend = {
      models = function() return { { id = 'builder-m' }, { id = 'critic-m' } } end,
      ask = function(_, req)
        if req.role == 'critic' then
          seen_req = req
          return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'critic-m', usage = { total_tokens = 100 } }
        end
        return { content = 'Native builder answer', model = 'builder-m', usage = { total_tokens = 100 } }
      end,
      stream = function(_, req)
        return { content = 'Native builder answer', model = 'builder-m', usage = { total_tokens = 100 } }
      end,
    }
    local cfg = vim.tbl_deep_extend('force', config.defaults(), {
      model = 'builder-m',
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = { default = 'native' },
      roles = {
        critic_model = 'critic-m',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { independent_verification = false },
      },
    })
    local ctrl = Agent.build({ config = cfg, backend = backend, root = root })
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Native regression check')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(seen_req)
    assert.are.equal(120000, seen_req.timeout_ms) -- Native Copilot default 120s preserved!
    pcall(function() ctrl:dispose() end)
  end)

  it('11. Review regressions: global timeout inheritance, stale idle callback race, sequential graph timeouts, native one-shot critic 120s, monthly usage breakdown, and evidence-backed verification_mode', function()
    -- R1: Global runtime defaults (default_timeout_ms=1200000, idle_timeout_ms=0) apply to BOTH codex & antigravity
    local g_cfg = vim.tbl_deep_extend('force', config.defaults(), {
      runtime = {
        default_timeout_ms = 1200000,
        idle_timeout_ms = 0,
      },
    })
    for _, rt_id in ipairs({ 'codex', 'antigravity' }) do
      local to = Runtime.resolve_timeouts(rt_id, g_cfg, {})
      assert.are.equal(1200000, to.hard_timeout_ms, rt_id .. ' must inherit global default_timeout_ms')
      assert.are.equal(0, to.idle_timeout_ms, rt_id .. ' must inherit global idle_timeout_ms = 0')
    end

    -- R2: Stale idle timer callback captured BEFORE a fresh touch (1ms ago) MUST NOT fire idle_timeout!
    local now_ms = 0
    local captured_cb = nil
    local fired = {}
    local stale_timer_factory = function()
      return {
        start = function(_, delay_ms, cb)
          if delay_ms == 1000 then
            captured_cb = cb
          end
        end,
        stop = function(_) end,
        close = function(_) end,
      }
    end
    local wd = Watchdog.new({
      runtime_id = 'antigravity',
      runtime_label = 'Antigravity',
      hard_timeout_ms = 10000,
      idle_timeout_ms = 1000,
      clock = function() return now_ms end,
      timer_factory = stale_timer_factory,
      on_timeout = function(info) table.insert(fired, info) end,
    })
    local old_cb = captured_cb
    assert.is_function(old_cb)
    now_ms = 999
    wd:touch('text_delta') -- fresh progress arrives 1ms before old timer expires!
    now_ms = 1000
    old_cb() -- stale callback executes 1ms after touch -> MUST be discarded!
    assert.are.equal(0, #fired)
    wd:stop()

    -- R3: Sequential Task Graph node propagates node-level timeout_ms & idle_timeout_ms into rt.start
    local root = mkrepo()
    local sbase = vim.fn.tempname() .. '-wd-r3'
    track(sbase)
    vim.fn.mkdir(sbase .. '/sessions', 'p')
    vim.fn.mkdir(sbase .. '/usage', 'p')
    vim.fn.mkdir(sbase .. '/ledger', 'p')
    local seen_seq_to = nil
    Runtime.register({
      id = 'wd_mock_seq_rt',
      label = 'WD Mock Seq RT',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_seq_to = { hard = task.timeout_ms, idle = task.idle_timeout_ms }
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 's', text = 'Sequential done' })
        end)
        return { id = 'wd_mock_seq_rt', ok = true, cancel = function() end }
      end,
    })
    local poison = {
      ask = function() error('COPILOT MUST NOT BE CALLED') end,
      stream = function() error('COPILOT MUST NOT BE CALLED') end,
      models = function() return {} end,
    }
    local scfg = vim.tbl_deep_extend('force', config.defaults(), {
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = { default = 'wd_mock_seq_rt', default_timeout_ms = 900000, idle_timeout_ms = 300000 },
      roles = { final_check = 'off' },
    })
    local sctrl = Agent.build({ config = scfg, backend = poison, root = root })
    local ok_s, serr = sctrl.graph_engine:start({
      id = 'g-seq-to',
      objective = 'test sequential graph timeout propagation',
      nodes = {
        {
          id = 'n_seq',
          type = 'agent',
          title = 'Seq Node',
          task = 'Run sequential step',
          runtime = 'wd_mock_seq_rt',
          timeout_ms = 720000,
          idle_timeout_ms = 210000,
        },
      },
      edges = {},
    })
    assert.is_true(ok_s, tostring(serr))
    assert.is_true(vim.wait(5000, function()
      local r = sctrl.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'cancelled')
    end, 15))
    assert.are.equal('completed', sctrl.graph_engine:run().state)
    assert.is_table(seen_seq_to)
    assert.are.equal(720000, seen_seq_to.hard)
    assert.are.equal(210000, seen_seq_to.idle)
    pcall(function() sctrl:dispose() end)

    -- R4: Native one-shot `critic` preserves legacy 120s timeout_ms
    local seen_oneshot_to = nil
    local nat_backend = {
      models = function() return { { id = 'builder-m' }, { id = 'critic-m' } } end,
      ask = function(_, req)
        if req.role == 'critic' then
          seen_oneshot_to = req.timeout_ms
          return { content = 'LGTM', model = 'critic-m', usage = { total_tokens = 50 } }
        end
        return { content = 'Done', model = 'builder-m', usage = { total_tokens = 50 } }
      end,
      stream = function() return { content = 'Done', model = 'builder-m', usage = { total_tokens = 50 } } end,
    }
    local ncfg = vim.tbl_deep_extend('force', config.defaults(), {
      model = 'builder-m',
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = { default = 'native' },
      roles = {
        critic_model = 'critic-m',
        final_check = 'critic',
        review_gate = { mode = 'always' },
      },
    })
    local nctrl = Agent.build({ config = ncfg, backend = nat_backend, root = root })
    local ndone = false
    nctrl.events:on('done', function() ndone = true end)
    nctrl:submit('One-shot native critic timeout check')
    assert.is_true(vim.wait(5000, function() return ndone end, 15))
    assert.are.equal(120000, seen_oneshot_to)
    pcall(function() nctrl:dispose() end)

    -- R5: Monthly persistence preserves cache_write_tokens, reasoning_tokens, cached_tokens, cache_accounting
    local Monthly = require('coagent.agent.monthly')
    local mdir = vim.fn.tempname() .. '-wd-monthly'
    track(mdir)
    vim.fn.mkdir(mdir, 'p')
    local period = Monthly.period(1, os.time())
    local entry = Monthly.entry('builder', 'gemini-helium-low', {
      model = 'gemini-helium-low',
      runtime_id = 'antigravity',
      billing_unit = 'google_antigravity',
      usage = {
        input_tokens = 11545,
        output_tokens = 18,
        cached_tokens = 4096,
        cache_write_tokens = 128,
        reasoning_tokens = 16,
        total_tokens = 15659,
        cache_accounting = 'exclusive',
      },
    }, nil, 'antigravity')
    assert.is_true(Monthly.add(mdir, period, entry, root))
    local loaded = Monthly.read(mdir, period)
    assert.are.equal(128, loaded.cache_write_tokens)
    assert.are.equal(16, loaded.reasoning_tokens)
    assert.are.equal(4096, loaded.cached_tokens)
    assert.are.equal(128, loaded.by_runtime.antigravity.cache_write_tokens)
    assert.are.equal(16, loaded.by_runtime.antigravity.reasoning_tokens)
    assert.are.equal('exclusive', loaded.by_runtime.antigravity.cache_accounting)

    -- R6: Native critic_loop with independent_verification=true that runs 0 tests MUST be `review_only`
    local vbackend = {
      models = function() return { { id = 'builder-m' }, { id = 'critic-m' } } end,
      ask = function(_, req)
        if req.role == 'critic' then
          return { content = '{"verdict":"ACCEPT","summary":"Static review only","findings":[]}', model = 'critic-m', usage = { total_tokens = 80 } }
        end
        return { content = 'Done', model = 'builder-m', usage = { total_tokens = 80 } }
      end,
      stream = function() return { content = 'Done', model = 'builder-m', usage = { total_tokens = 80 } } end,
    }
    local vcfg = vim.tbl_deep_extend('force', config.defaults(), {
      model = 'builder-m',
      data_dir = sbase .. '/sessions',
      usage = { dir = sbase .. '/usage' },
      ledger = { enabled = false, dir = sbase .. '/ledger' },
      mode = 'auto',
      auto = { workspaces = { root } },
      prompt_director = { enabled = false },
      supervisor = { enabled = false },
      runtime = { default = 'native' },
      roles = {
        critic_model = 'critic-m',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { independent_verification = true },
      },
    })
    local vctrl = Agent.build({ config = vcfg, backend = vbackend, root = root })
    local vdone, vsum = false, nil
    vctrl.events:on('done', function(s) vsum, vdone = s, true end)
    vctrl:submit('Static review accept without running verifier tools')
    assert.is_true(vim.wait(5000, function() return vdone end, 15))
    assert.are.equal('COMPLETED', vsum.state)
    assert.are.equal('review_only', vctrl.session.review_state.verification_mode)
    assert.is_truthy(tostring(vsum.final_check):find('review accepted', 1, true))
    pcall(function() vctrl:dispose() end)
  end)
end)
