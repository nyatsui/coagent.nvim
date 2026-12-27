-- Unified Runtime-Aware Model Picker (`:CoagentModel`, `/model`)
-- Covers T01..T20 + Section 10 multi-runtime & Copilot-only completion checks.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local Overlay = require('coagent.agent.config_overlay')
local Roles = require('coagent.agent.roles')
local Runtime = require('coagent.runtime')
local State = require('coagent.agent.state')
local util = require('coagent.core.util')

--- Create an in-memory JSON-RPC line transport driven by a responder function.
local function make_rpc_transport(on_send)
  local line_cb, exit_cb, stderr_cb
  local sent = {}
  local killed = false
  local transport
  transport = {
    sent = sent,
    killed = function() return killed end,
    emit_line = function(tbl_or_str)
      local s = type(tbl_or_str) == 'string' and tbl_or_str or vim.json.encode(tbl_or_str)
      vim.schedule(function()
        if not killed and line_cb then
          line_cb(s)
        end
      end)
    end,
    send = function(msg)
      table.insert(sent, msg)
      if on_send then
        on_send(msg, transport)
      end
      return true
    end,
    close_stdin = function() end,
    on_line = function(fn) line_cb = fn end,
    on_stderr = function(fn) stderr_cb = fn end,
    on_exit = function(fn) exit_cb = fn end,
    emit_stderr = function(chunk)
      if stderr_cb then vim.schedule(function() stderr_cb(chunk) end) end
    end,
    emit_exit = function(code)
      if exit_cb then vim.schedule(function() exit_cb(code) end) end
    end,
    kill = function() killed = true end,
  }
  return transport
end

describe('Unified Runtime-Aware Model Picker', function()
  local agent, backend, ws_root, settings_file
  local temp_dirs = {}
  local orig_select
  local orig_codex, orig_agy

  local function track(d)
    table.insert(temp_dirs, d)
  end

  local function mk_git_ws(files)
    local dir = h.workspace(files or { ['app.lua'] = 'return { v = 0 }\n' })
    track(dir)
    dir = vim.uv.fs_realpath(dir) or dir
    vim.system({ 'git', 'init' }, { cwd = dir }):wait()
    vim.system({ 'git', 'config', 'user.email', 'test@example.com' }, { cwd = dir }):wait()
    vim.system({ 'git', 'config', 'user.name', 'Test' }, { cwd = dir }):wait()
    vim.system({ 'git', 'add', '.' }, { cwd = dir }):wait()
    vim.system({ 'git', 'commit', '-m', 'init' }, { cwd = dir }):wait()
    return dir
  end

  local function make_backend(models_list, ask_fn)
    local b = Mock.new(ask_fn or function(_, _, req)
      return { content = 'native ok', model = (req and req.model) or 'gpt-6.2-sol', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } }
    end)
    b.models = function()
      return vim.deepcopy(models_list or {
        { id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol', tools = true, multiplier = 1 },
        { id = 'gpt-6.2-sol', name = 'GPT-6.2 Sol', tools = true, multiplier = 1 },
        { id = 'claude-opus-5.5', name = 'Claude Opus 5.5', tools = true, multiplier = 3 },
        { id = 'auto', name = 'Auto', tools = false },
      })
    end
    b.default_model = function() return 'gpt-6.2-sol' end
    return b
  end

  local function setup_app(extra, models_list, ask_fn)
    ws_root = (extra and extra.root) or mk_git_ws()
    backend = make_backend(models_list, ask_fn)
    agent = require('coagent')
    agent._reset()
    Runtime.clear_model_cache()
    agent.setup(vim.tbl_deep_extend('force', {
      backend = backend,
      root = ws_root,
      session = { persist = false },
      ui = { render_throttle_ms = 0, show_multiplier = true },
      ledger = { enabled = false },
      settings_file = settings_file,
      usage = {
        rates = {
          ['gpt-6.1-sol'] = { input = 1.0, output = 4.0 },
          ['claude-opus-5.5'] = { input = 5.0, output = 25.0 },
        },
      },
      limits = { max_steps = 40 },
    }, extra or {}))
    return agent.controller()
  end

  --- Run `agent.select_model(role, opts)` while intercepting `vim.ui.select` calls.
  local function run_picker(role, pick_fn, opts)
    local captured = {}
    local done = false
    vim.ui.select = function(items, sopts, cb)
      local formatted = {}
      for _, it in ipairs(items) do
        table.insert(formatted, sopts.format_item and sopts.format_item(it) or tostring(it))
      end
      table.insert(captured, { prompt = sopts.prompt, items = items, formatted = formatted, cb = cb })
      local choice = pick_fn and pick_fn(items, sopts, formatted, #captured) or nil
      if choice == '__DEFER__' then
        done = true
        return
      end
      cb(choice)
      if not choice or #captured >= 2 or role ~= nil then
        done = true
      end
    end
    agent.select_model(role, opts)
    vim.wait(3000, function() return done end, 10)
    return captured
  end

  before_each(function()
    orig_select = vim.ui.select
    orig_codex = Runtime.get('codex')
    orig_agy = Runtime.get('antigravity')
    settings_file = vim.fn.tempname() .. '/settings.json'
    track(vim.fs.dirname(settings_file))
    Runtime.clear_model_cache()
  end)

  after_each(function()
    vim.ui.select = orig_select
    if orig_codex then Runtime.register(orig_codex) end
    if orig_agy then Runtime.register(orig_agy) end
    Runtime.clear_model_cache()
    if agent then agent._reset() end
    Overlay.reset()
    for _, d in ipairs(temp_dirs) do
      pcall(vim.fn.delete, d, 'rf')
    end
    temp_dirs = {}
  end)

  it('T01. Copilot-only environment shows only Copilot models (preserving auto & pricing) and works across all roles', function()
    local c = setup_app({
      runtime = {
        default = 'native',
        allowed_runtimes = { 'native' },
      },
    })
    local calls = run_picker('builder', function(items)
      for _, it in ipairs(items) do
        if it.kind == 'model' and it.id == 'claude-opus-5.5' then
          return it
        end
      end
    end)
    assert.are.equal(1, #calls)
    local models = vim.tbl_filter(function(it) return it.kind == 'model' end, calls[1].items)
    assert.are.equal(4, #models)
    for _, m in ipairs(models) do
      assert.are.equal('native', m.runtime)
    end
    -- Auto is preserved; Copilot pricing/multiplier shown
    local joined = table.concat(calls[1].formatted, '\n')
    assert.is_truthy(joined:find('Auto (Copilot)', 1, true))
    assert.is_truthy(joined:find('legacy x3', 1, true))
    assert.are.equal('native', c:role_target('builder').runtime)
    assert.are.equal('claude-opus-5.5', c:role_target('builder').model)
  end)

  it('T02 & T03 & Section 10. Integrates 3 runtimes without cross-runtime dedup, isolates Copilot pricing, and configures full 5-role mixed setup via picker', function()
    -- Register mock catalog providers for codex & antigravity (with gpt-6.1-sol present on BOTH Copilot and Codex!)
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(_, _, cbs)
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({
            ok = true,
            status = 'ok',
            models = {
              { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol', source = 'runtime_catalog', availability = 'reported' },
              { runtime = 'codex', id = 'gpt-6.3-astra', name = 'GPT-6.3 Astra', source = 'runtime_catalog', availability = 'reported' },
            },
          })
        end)
      end,
    })
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(_, _, cbs)
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({
            ok = true,
            status = 'ok',
            models = {
              { runtime = 'antigravity', id = 'gemini-helium-low', name = 'Gemini Helium Low', source = 'runtime_catalog', availability = 'reported' },
              { runtime = 'antigravity', id = 'gemini-4-carbon-low', name = 'Gemini 4 Carbon Low', source = 'runtime_catalog', availability = 'reported' },
            },
          })
        end)
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
    })

    -- Verify T02 + T03 on Critic picker
    local calls = run_picker('critic', function(items, _, formatted)
      -- Confirm BOTH native gpt-6.1-sol AND codex gpt-6.1-sol exist independently!
      local native_sol_idx, codex_sol_idx
      for i, it in ipairs(items) do
        if it.kind == 'model' and it.id == 'gpt-6.1-sol' then
          if it.runtime == 'native' then native_sol_idx = i end
          if it.runtime == 'codex' then codex_sol_idx = i end
        end
      end
      assert.is_number(native_sol_idx)
      assert.is_number(codex_sol_idx)
      -- Copilot pricing/multiplier appears ONLY on Copilot entry, NEVER on Codex entry!
      assert.is_truthy(formatted[native_sol_idx]:find('legacy x1', 1, true))
      assert.is_nil(formatted[codex_sol_idx]:find('legacy', 1, true))
      assert.is_nil(formatted[codex_sol_idx]:find('/1M', 1, true))
      return items[codex_sol_idx]
    end)
    assert.are.equal(1, #calls)

    -- Configure remaining 4 roles purely via `:CoagentModel` / `select_model` (Section 10 completion check!)
    local function pick_rt_model(role, rt_id, mid)
      run_picker(role, function(items)
        for _, it in ipairs(items) do
          if it.kind == 'model' and it.runtime == rt_id and it.id == mid then
            return it
          end
        end
      end)
    end
    pick_rt_model('builder', 'antigravity', 'gemini-helium-low')
    pick_rt_model('supervisor', 'native', 'claude-opus-5.5')
    pick_rt_model('director', 'antigravity', 'gemini-helium-low')
    pick_rt_model('task_director', 'codex', 'gpt-6.1-sol')

    -- Assert all 5 targets match Section 10 table exactly!
    assert.are.equal('antigravity', c:role_target('builder').runtime)
    assert.are.equal('gemini-helium-low', c:role_target('builder').model)
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('gpt-6.1-sol', c:role_target('critic').model)
    assert.are.equal('native', c:role_target('supervisor').runtime)
    assert.are.equal('claude-opus-5.5', c:role_target('supervisor').model)
    assert.are.equal('antigravity', c:role_target('prompt_director').runtime)
    assert.are.equal('gemini-helium-low', c:role_target('prompt_director').model)
    assert.are.equal('codex', c:role_target('task_director').runtime)
    assert.are.equal('gpt-6.1-sol', c:role_target('task_director').model)
  end)

  it('T04, T05 & T06. Shows Critic as On for critic_loop, allows pre-configuring Off roles without auto-enabling them', function()
    local c = setup_app({
      runtime = { allowed_runtimes = { 'native' } },
      roles = {
        final_check = 'critic_loop',
        supervisor = false,
        prompt_director = { enabled = false },
        task_director = { enabled = false },
      },
    })

    local role_calls = run_picker(nil, function(items, _, formatted, step)
      if step == 1 then
        local txt = table.concat(formatted, '\n')
        assert.is_truthy(txt:find('Final Check — Critic', 1, true))
        -- Critic must be On when final_check == 'critic_loop'
        for i, r in ipairs(items) do
          if r == 'critic' then assert.is_truthy(formatted[i]:find('On', 1, true)) end
          if r == 'supervisor' then assert.is_truthy(formatted[i]:find('Off', 1, true)) end
          if r == 'director' then assert.is_truthy(formatted[i]:find('Off', 1, true)) end
          if r == 'task_director' then assert.is_truthy(formatted[i]:find('Off', 1, true)) end
        end
        return 'supervisor'
      else
        for _, it in ipairs(items) do
          if it.kind == 'model' and it.id == 'claude-opus-5.5' then return it end
        end
      end
    end)
    assert.are.equal(2, #role_calls)
    -- Supervisor model was pre-configured, yet supervisor remains OFF!
    assert.are.equal('claude-opus-5.5', c:role_target('supervisor').model)
    assert.is_false(c:roles().supervisor)
    assert.is_false(c:role_target('supervisor').enabled)

    -- Same for Prompt Director & Task Director
    run_picker('director', function(items)
      for _, it in ipairs(items) do
        if it.kind == 'model' and it.id == 'gpt-6.1-sol' then return it end
      end
    end)
    assert.are.equal('gpt-6.1-sol', c:role_target('prompt_director').model)
    assert.is_false(c:roles().prompt_director.enabled)
  end)

  it('T07, T08 & T19. Propagates Builder (Antigravity), Critic (Codex), and Supervisor (Copilot) selections to real execution & attributes usage to each Runtime', function()
    local builder_seen, critic_seen, native_seen = {}, {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(builder_seen, { runtime = 'antigravity', model = task.model })
        local n = #builder_seen
        util.write_file(task.cwd .. '/app.lua', n == 1 and 'return { v = 1 }\n' or 'return { v = 2 }\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = task.model,
            text = 'Builder pass ' .. n,
            usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 },
          })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({ ok = true, status = 'ok', models = { { runtime = 'antigravity', id = 'gemini-helium-low', name = 'Gemini Helium Low' } } })
        end)
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(critic_seen, { runtime = 'codex', model = task.model, role = task.role })
        local n = #critic_seen
        local reply = n == 1
          and '{"verdict":"REPAIR","summary":"set v=2","findings":[{"severity":"P1","category":"bug","path":"app.lua","line":1,"description":"v must be 2"}]}'
          or '{"verdict":"ACCEPT","summary":"v=2 ok","resolved_ids":["F001"],"findings":[]}'
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = task.model,
            text = reply,
            usage = { input_tokens = 40, output_tokens = 20, total_tokens = 60 },
          })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({ ok = true, status = 'ok', models = { { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol' } } })
        end)
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
      roles = {
        final_check = 'critic_loop',
        supervisor = true,
        critic = { max_rounds = 4, independent_verification = false, final_full_review = true },
      },
    }, nil, function(_, _, req)
      table.insert(native_seen, { role = req and req.role, model = req and req.model })
      return {
        content = '{"verdict":"DONE","reason":"goal verified"}',
        model = req and req.model,
        usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 },
      }
    end)

    -- Pick via unified picker: Builder = Antigravity/gemini-helium-low, Critic = Codex/gpt-6.1-sol, Supervisor = Copilot/claude-opus-5.5
    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))
    assert.is_true(c:set_role_target('critic', 'codex', 'gpt-6.1-sol'))
    assert.is_true(c:set_role_target('supervisor', 'native', 'claude-opus-5.5'))

    c:submit('Set v = 2 in app.lua')
    local done = vim.wait(8000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20)
    assert.is_true(done, 'expected task completion; state=' .. tostring(c:state()))

    -- T07: Builder ran BOTH initial turn and repair turn with Antigravity + gemini-helium-low
    assert.are.equal(2, #builder_seen)
    assert.are.equal('gemini-helium-low', builder_seen[1].model)
    assert.are.equal('gemini-helium-low', builder_seen[2].model)
    -- T08: Critic ran on Codex + gpt-6.1-sol, Supervisor ran on Native Copilot + claude-opus-5.5
    assert.is_true(#critic_seen >= 2)
    assert.are.equal('gpt-6.1-sol', critic_seen[1].model)
    assert.are.equal(1, #native_seen)
    assert.are.equal('supervisor', native_seen[1].role)
    assert.are.equal('claude-opus-5.5', native_seen[1].model)

    -- T19: Usage accurately attributed per Runtime (`by_runtime`)!
    local br = c.session.usage_totals.by_runtime
    assert.is_truthy(br.antigravity and br.antigravity.requests == 2)
    assert.is_truthy(br.codex and br.codex.requests >= 2)
    assert.is_truthy(br.native and br.native.requests == 1)
  end)

  it('T09 & T10. Propagates Prompt Director (Antigravity) & Task Director (Codex) selections and preserves Builder target after Prompt Director approval', function()
    local agy_calls, codex_calls = {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { role = task.role, model = task.model, headless = task.headless_orchestration })
        local txt = task.role == 'director'
          and '{"version":1,"action":"enhance","intent":"execution","objective":"Update app.lua","execution_prompt":"Update app.lua cleanly","verification_methods":["check v"]}'
          or 'Builder completed after director approval'
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = txt, usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        local txt = '{"action":"single_task","reason":"simple task"}'
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = txt, usage = { input_tokens = 25, output_tokens = 12, total_tokens = 37 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
      roles = {
        prompt_director = { enabled = true, mode = 'review', max_tool_calls = 0 },
        task_director = { enabled = true },
      },
      graph = { enabled = true },
    })

    -- Builder = Antigravity/gemini-4-carbon-low, Prompt Director = Antigravity/gemini-helium-low, Task Director = Codex/gpt-6.1-sol
    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-4-carbon-low'))
    assert.is_true(c:set_role_target('director', 'antigravity', 'gemini-helium-low'))
    assert.is_true(c:set_role_target('task_director', 'codex', 'gpt-6.1-sol'))

    -- Submit pauses at Prompt Director review (mode = 'review')
    c:submit('Refactor app.lua')
    local paused_dir = vim.wait(5000, function() return not c:busy() and c:director_pending() ~= nil end, 20)
    assert.is_true(paused_dir, 'expected director_pending review')
    assert.are.equal(1, #agy_calls)
    assert.are.equal('director', agy_calls[1].role)
    assert.are.equal('gemini-helium-low', agy_calls[1].model)

    -- T10: Approving Prompt Director hands off to Builder's selected Antigravity + gemini-4-carbon-low!
    local ok_ap, ap_err = c:director_approve()
    assert.is_true(ok_ap, tostring(ap_err))
    local done = vim.wait(5000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20)
    assert.is_true(done)
    assert.are.equal(2, #agy_calls)
    assert.are.equal('gemini-4-carbon-low', agy_calls[2].model)

    -- T09: Task Director call routes to Codex + gpt-6.1-sol
    c:submit('Simple graph check', { skip_director = true, force_graph = true })
    local done2 = vim.wait(5000, function() return not c:busy() and #codex_calls >= 1 end, 20)
    assert.is_true(done2)
    assert.are.equal('task_director', codex_calls[1].role)
    assert.are.equal('gpt-6.1-sol', codex_calls[1].model)
  end)

  it('T11. Distinguishes Quality Gate runtime/model from Builder and Strong takeover model', function()
    local codex_gate_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_gate_calls, { role = task.role, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'ESCALATE: needs stronger pass', usage = { input_tokens = 15, output_tokens = 8, total_tokens = 23 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      model = 'gpt-6-luna',
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
      },
      roles = {
        final_check = 'gate',
        strong_model = 'claude-opus-5.5',
        gate = { answer_min_chars = 10 },
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return {
        content = 'Detailed builder response exceeding ten characters.',
        model = req and req.model,
        usage = { input_tokens = 10, output_tokens = 10, total_tokens = 20 },
      }
    end)

    -- Gate runs on Codex/gpt-6.1-sol; Builder stays Native/gpt-6-luna; Strong takeover stays Native/claude-opus-5.5!
    assert.is_true(c:set_role_target('gate', 'codex', 'gpt-6.1-sol'))
    c:submit('Write an explanation')
    local done = vim.wait(5000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20)
    assert.is_true(done)

    assert.are.equal(1, #codex_gate_calls)
    assert.are.equal('gate', codex_gate_calls[1].role)
    assert.are.equal('gpt-6.1-sol', codex_gate_calls[1].model)
    -- Native ran 1st draft on Builder (gpt-6-luna), then 2nd repair on Strong takeover (claude-opus-5.5)
    assert.are.equal(2, #native_calls)
    assert.are.equal('gpt-6-luna', native_calls[1].model)
    assert.are.equal('claude-opus-5.5', native_calls[2].model)
  end)

  it('T12. Propagates Builder and Task Director runtime/model selections across Task Graph sequential, parallel, and worktree nodes', function()
    local agy_nodes, codex_decisions = {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_nodes, { node = task.graph_node_id, model = task.model, cwd = task.cwd })
        if task.graph_node_id == 'n_wt1' then
          util.write_file(task.cwd .. '/wt1.txt', 'one\n')
        elseif task.graph_node_id == 'n_wt2' then
          util.write_file(task.cwd .. '/wt2.txt', 'two\n')
        end
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'done ' .. tostring(task.graph_node_id), usage = { input_tokens = 15, output_tokens = 5, total_tokens = 20 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_decisions, { role = task.role, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = '{"decision":"proceed","reason":"ok"}', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
      graph = { enabled = true, max_concurrency = 2 },
    })

    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))
    assert.is_true(c:set_role_target('task_director', 'codex', 'gpt-6.1-sol'))

    local graph = {
      id = 'g-t12',
      objective = 'Verify graph propagation',
      max_concurrency = 2,
      nodes = {
        { id = 'n_dec', type = 'decision', title = 'Decide', task = 'Proceed?', decision_options = { 'proceed', 'stop' } },
        { id = 'n_seq', type = 'agent', title = 'Sequential node', task = 'Run seq', depends_on = { 'n_dec' } },
        {
          id = 'n_wt1',
          type = 'agent',
          title = 'WT 1',
          task = 'Write wt1',
          depends_on = { 'n_seq' },
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'wt1.txt' } },
        },
        {
          id = 'n_wt2',
          type = 'agent',
          title = 'WT 2',
          task = 'Write wt2',
          depends_on = { 'n_seq' },
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'wt2.txt' } },
        },
      },
      edges = {
        { from = 'n_dec', to = 'n_seq', condition = 'decision:proceed' },
        { from = 'n_seq', to = 'n_wt1', condition = 'success' },
        { from = 'n_seq', to = 'n_wt2', condition = 'success' },
      },
    }

    local ok_g, gerr = c.graph_engine:start(graph, { mode = 'auto' })
    assert.is_true(ok_g, tostring(gerr))
    local done = vim.wait(10000, function()
      local r = c.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'blocked')
    end, 30)
    assert.is_true(done)

    -- All 3 agent nodes (1 sequential + 2 parallel worktree) received Antigravity + gemini-helium-low!
    assert.are.equal(3, #agy_nodes)
    for _, call in ipairs(agy_nodes) do
      assert.are.equal('gemini-helium-low', call.model)
    end
    -- Decision node received Task Director's Codex + gpt-6.1-sol!
    assert.are.equal(1, #codex_decisions)
    assert.are.equal('gpt-6.1-sol', codex_decisions[1].model)
  end)

  it('T13. Makes ZERO model-catalog calls for policy-forbidden, project-blocked, or orchestration-disabled runtimes', function()
    local codex_catalog_calls, agy_catalog_calls = 0, 0
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function() return { id = 'codex', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        codex_catalog_calls = codex_catalog_calls + 1
        vim.schedule(function() cb({ ok = true, status = 'ok', models = {} }) end)
      end,
    })
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function() return { id = 'antigravity', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        agy_catalog_calls = agy_catalog_calls + 1
        vim.schedule(function() cb({ ok = true, status = 'ok', models = {} }) end)
      end,
    })

    -- 1. allowed_runtimes = { 'native' } -> 0 calls to codex & antigravity
    setup_app({ runtime = { allowed_runtimes = { 'native' } } })
    run_picker('builder', function() return nil end)
    assert.are.equal(0, codex_catalog_calls)
    assert.are.equal(0, agy_catalog_calls)

    -- 2. project_policies allow_external = false -> 0 calls to codex & antigravity
    local blocked_dir = mk_git_ws()
    local c2 = setup_app({
      root = blocked_dir,
      runtime = {
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        project_policies = { [blocked_dir] = { allow_external = false } },
      },
    })
    run_picker('builder', function() return nil end)
    assert.are.equal(0, codex_catalog_calls)
    assert.are.equal(0, agy_catalog_calls)
    -- Direct set_role_target also blocked by policy
    local ok_blk = c2:set_role_target('builder', 'codex', 'gpt-6.1-sol')
    assert.is_false(ok_blk)

    -- 3. use_for_orchestration = false -> Critic picker makes 0 calls to external runtimes
    local c3 = setup_app({
      runtime = {
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        use_for_orchestration = false,
      },
    })
    run_picker('critic', function() return nil end)
    assert.are.equal(0, codex_catalog_calls)
    assert.are.equal(0, agy_catalog_calls)
    assert.is_false(c3:set_role_target('critic', 'codex', 'gpt-6.1-sol'))
  end)

  it('T14. Isolates catalog failure/timeout per runtime and marks fallback configured models as unverified', function()
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function() return { id = 'codex', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        -- Simulate timeout (never invokes cb -> Runtime timeout guard fires)
      end,
    })
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.1.27', transport = 'stream-json' } end,
      start = function() return { id = 'antigravity', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({ ok = false, status = 'unsupported', models = {}, reason = 'stream-json has no catalog' })
        end)
      end,
    })

    local c = setup_app({
      runtime = {
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        antigravity = { model = 'my-configured-agy' },
      },
    })

    local calls = run_picker('builder', function(items, _, formatted)
      -- Native Copilot models are STILL selectable despite Codex timeout & Antigravity unsupported!
      local has_native = false
      local unverified_label = nil
      for i, it in ipairs(items) do
        if it.kind == 'model' and it.runtime == 'native' and it.id == 'gpt-6.2-sol' then
          has_native = true
        end
        if it.kind == 'model' and it.runtime == 'antigravity' and it.id == 'my-configured-agy' then
          assert.are.equal('unverified', it.availability)
          assert.are.equal('configured_unverified', it.source)
          unverified_label = formatted[i]
        end
      end
      assert.is_true(has_native)
      assert.is_truthy(unverified_label and unverified_label:find('unverified', 1, true))
      for _, it in ipairs(items) do
        if it.kind == 'model' and it.runtime == 'native' and it.id == 'gpt-6.2-sol' then
          return it
        end
      end
    end, { timeout_ms = 80 })
    assert.are.equal(1, #calls)
    assert.are.equal('gpt-6.2-sol', c:role_target('builder').model)
  end)

  it('T15, T16 & T17. Keeps L3 Overlay & settings_file untouched (L4 only), supports per-role reset & /new default, and persists across session save/restore', function()
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function() return { id = 'codex', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        vim.schedule(function()
          cb({ ok = true, status = 'ok', models = { { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol' } } })
        end)
      end,
    })

    local sdir = vim.fn.tempname() .. '-sess-t17'
    track(sdir)
    vim.fn.mkdir(sdir, 'p')

    local c = setup_app({
      session = { persist = true, dir = sdir },
      runtime = { allowed_runtimes = { 'native', 'codex' } },
      roles = { critic_runtime = 'native', critic_model = 'gpt-6.2-sol' },
    })

    -- Load L3 Overlay setting critic_model = 'claude-opus-5.5'
    util.write_file(ws_root .. '/ov.json', vim.json.encode({ roles = { critic_runtime = 'native', critic_model = 'claude-opus-5.5' } }) .. '\n')
    assert.is_true(agent.config_cmd('load ov.json'))
    local ov_before = vim.deepcopy(Overlay.get())

    -- T15: Model picker changes Critic to Codex/gpt-6.1-sol (L4 ONLY; settings_file & L3 Overlay untouched!)
    assert.is_true(c:set_role_target('critic', 'codex', 'gpt-6.1-sol'))
    assert.is_true(c:set_role_target('supervisor', 'native', 'claude-opus-5.5'))
    assert.are.equal('session_override', c:role_target('critic').source)
    assert.are.same(ov_before.data, Overlay.get().data)
    assert.is_nil(vim.uv.fs_stat(settings_file))

    -- T17: Save session BEFORE resetting `c`, then `/new default` (T16b) resets all L4 while preserving L3 Overlay
    table.insert(c.session.messages, { role = 'user', content = 'persist me' })
    table.insert(c.session.messages, { role = 'assistant', content = 'persisted' })
    c:save(true)
    local saved_id = c.session.id
    local saved_path = agent.store():project_dir(ws_root) .. '/' .. saved_id .. '.json'
    assert.is_truthy(vim.uv.fs_stat(saved_path))

    -- T16b: `/new default` resets ALL L4 overrides while preserving L3 Overlay
    assert.is_true(agent.new_session('default'))
    local c_new = agent.controller()
    assert.is_true(Overlay.is_active())
    assert.are.equal('claude-opus-5.5', c_new:role_target('critic').model)
    assert.is_nil(c_new.session.roles and c_new.session.roles.supervisor_model)

    -- T17 verify restore: loading saved session brings back Codex/gpt-6.1-sol + Supervisor Copilot/claude-opus-5.5
    agent.load_session(saved_id, { path = saved_path })
    local c_restored = agent.controller()
    assert.are.equal('codex', c_restored:role_target('critic').runtime)
    assert.are.equal('gpt-6.1-sol', c_restored:role_target('critic').model)
    assert.are.equal('native', c_restored:role_target('supervisor').runtime)
    assert.are.equal('claude-opus-5.5', c_restored:role_target('supervisor').model)

    -- T16a: Reset ONLY Critic back to L3 Overlay (leaves Supervisor L4 untouched!)
    run_picker('critic', function(items)
      for _, it in ipairs(items) do
        if it.kind == 'reset' then return it end
      end
    end)
    assert.are.equal('native', c_restored:role_target('critic').runtime)
    assert.are.equal('claude-opus-5.5', c_restored:role_target('critic').model)
    assert.are.equal('claude-opus-5.5', c_restored:role_target('supervisor').model)
  end)

  it('T18. Rejects model changes while busy and ignores stale async picker callbacks after session switch', function()
    local c = setup_app({ runtime = { allowed_runtimes = { 'native' } } })

    -- Busy guard blocks opening picker & direct set_role_target
    c.machine.current = State.THINKING
    assert.is_false(agent.select_model('builder'))
    assert.is_false(c:set_role_target('builder', 'native', 'claude-opus-5.5'))
    c.machine.current = State.IDLE

    -- Capture deferred picker callback while idle
    local calls = run_picker('builder', function() return '__DEFER__' end)
    assert.are.equal(1, #calls)
    local stale_cb = calls[1].cb
    local target_item
    for _, it in ipairs(calls[1].items) do
      if it.kind == 'model' and it.id == 'claude-opus-5.5' then target_item = it end
    end
    assert.is_truthy(target_item)

    -- Switch to a brand new session BEFORE invoking stale callback
    assert.is_true(agent.new_session('default'))
    local c2 = agent.controller()
    assert.are_not.equal(c, c2)

    -- Invoke stale callback -> MUST NOT mutate either old session `c` or new session `c2`!
    stale_cb(target_item)
    assert.are_not.equal('claude-opus-5.5', c:role_target('builder').model)
    assert.are_not.equal('claude-opus-5.5', c2:role_target('builder').model)
  end)

  it('T20. Protocol fixtures: Codex model/list (pagination + hidden filter) and Antigravity ACP (session/options + session/new fallback) execute ZERO LLM inference', function()
    -- 1. Codex App Server `model/list` pagination fixture
    local codex_methods = {}
    local codex_cfg = {
      runtime = {
        codex = {
          transport_factory = function()
            return make_rpc_transport(function(msg, tr)
              table.insert(codex_methods, msg.method)
              if msg.method == 'initialize' then
                tr.emit_line({ id = msg.id, result = { serverInfo = { version = '0.180.0' } } })
              elseif msg.method == 'model/list' then
                local cur = type(msg.params) == 'table' and msg.params.cursor or nil
                if not cur then
                  tr.emit_line({
                    id = msg.id,
                    result = {
                      data = {
                        { id = 'gpt-6.1-sol', displayName = 'GPT-6.1 Sol', hidden = false },
                        { id = 'internal-hidden', displayName = 'Hidden', hidden = true },
                      },
                      nextCursor = 'page-2',
                    },
                  })
                else
                  tr.emit_line({
                    id = msg.id,
                    result = {
                      data = {
                        { id = 'gpt-6.3-astra', displayName = 'GPT-6.3 Astra', hidden = false },
                      },
                    },
                  })
                end
              end
            end)
          end,
        },
      },
    }
    local codex_res
    orig_codex.list_models(codex_cfg, { timeout_ms = 2000 }, function(r) codex_res = r end)
    assert.is_true(vim.wait(3000, function() return codex_res ~= nil end, 10))
    assert.is_true(codex_res.ok)
    assert.are.equal(2, #codex_res.models)
    assert.are.equal('gpt-6.1-sol', codex_res.models[1].id)
    assert.are.equal('gpt-6.3-astra', codex_res.models[2].id)
    -- Strictly ZERO thread/start or turn/start inference calls!
    assert.is_false(vim.tbl_contains(codex_methods, 'thread/start'))
    assert.is_false(vim.tbl_contains(codex_methods, 'turn/start'))

    -- 2. Antigravity ACP fixture: session/options returns -32601 -> falls back to session/new `availableModels` with ZERO session/prompt!
    local agy_methods = {}
    local agy_cfg = {
      runtime = {
        antigravity = {
          transport = 'acp',
          transport_factory = function()
            return make_rpc_transport(function(msg, tr)
              table.insert(agy_methods, msg.method)
              if msg.method == 'initialize' then
                tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } })
              elseif msg.method == 'session/options' then
                tr.emit_line({ jsonrpc = '2.0', id = msg.id, error = { code = -32601, message = 'Method not found' } })
              elseif msg.method == 'session/new' then
                tr.emit_line({
                  jsonrpc = '2.0',
                  id = msg.id,
                  result = {
                    sessionId = 'sess-probe-1',
                    models = {
                      currentModelId = 'gemini-helium-low',
                      availableModels = {
                        { modelId = 'gemini-helium-low', name = 'Gemini Helium Low' },
                        { modelId = 'gemini-4-carbon-low', name = 'Gemini 4 Carbon Low' },
                      },
                    },
                  },
                })
              end
            end)
          end,
        },
      },
    }
    local agy_res
    orig_agy.list_models(agy_cfg, { timeout_ms = 2000 }, function(r) agy_res = r end)
    assert.is_true(vim.wait(3000, function() return agy_res ~= nil end, 10))
    assert.is_true(agy_res.ok)
    assert.are.equal(2, #agy_res.models)
    assert.are.equal('gemini-helium-low', agy_res.models[1].id)
    assert.are.equal('gemini-4-carbon-low', agy_res.models[2].id)
    -- Strictly ZERO session/prompt inference calls!
    assert.is_false(vim.tbl_contains(agy_methods, 'session/prompt'))
  end)

  it('R1-01. Builder target change and reset NEVER alter Critic, Supervisor, or Director inheritance from session.runtime', function()
    local agy_calls, codex_calls = {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { role = task.role, model = task.model })
        util.write_file(task.cwd .. '/app.lua', 'return { v = 10 }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'agy builder ok', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = true, status = 'ok', models = { { runtime = 'antigravity', id = 'gemini-helium-low', name = 'Gemini Helium Low' } } }) end)
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        local txt = task.role == 'supervisor' and '{"verdict":"DONE","reason":"ok"}'
          or 'LGTM'
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = txt, usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = true, status = 'ok', models = { { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol' } } }) end)
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        codex = { model = 'gpt-6.1-sol' },
      },
      roles = {
        final_check = 'critic',
        supervisor = true,
      },
    })

    -- Set session-common runtime to Codex via `/runtime codex`
    assert.is_true(c:set_runtime('codex'))
    assert.are.equal('codex', c:role_target('builder').runtime)
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('codex', c:role_target('supervisor').runtime)
    assert.are.equal('codex', c:role_target('prompt_director').runtime)

    -- Change ONLY Builder via `/model builder` to Antigravity/gemini-helium-low
    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))
    assert.are.equal('antigravity', c:role_target('builder').runtime)
    assert.are.equal('gemini-helium-low', c:role_target('builder').model)
    -- Critic, Supervisor, Prompt Director MUST still inherit session-common Codex!
    assert.are.equal('codex', c.session.runtime)
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('codex', c:role_target('supervisor').runtime)
    assert.are.equal('codex', c:role_target('prompt_director').runtime)

    -- Verify real execution: Builder -> Antigravity/gemini-helium-low; Critic & Supervisor -> Codex/gpt-6.1-sol
    c:submit('Update app.lua to v=10')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(1, #agy_calls)
    assert.are.equal('gemini-helium-low', agy_calls[1].model)
    assert.is_true(#codex_calls >= 2)
    for _, call in ipairs(codex_calls) do
      assert.are.equal('gpt-6.1-sol', call.model)
    end

    -- Reset ONLY Builder -> Builder falls back to session-common `codex`, and other roles remain `codex`!
    assert.is_true(c:reset_role_target('builder'))
    assert.are.equal('codex', c.session.runtime)
    assert.are.equal('codex', c:role_target('builder').runtime)
    assert.are.equal('gpt-6.1-sol', c:role_target('builder').model)
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('codex', c:role_target('supervisor').runtime)
  end)

  it('R1-02. L0..L5 precedence matches identically across Roles.runtime_for, resolve_role_target, UI, and real execution', function()
    local codex_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { model = task.model })
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = 'codex ok' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = true, status = 'ok', models = { { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol' } } }) end)
      end,
    })

    -- Exact review scenario: L1 config.roles.builder_runtime = 'codex', L4 session.runtime = 'native'
    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'gpt-6.1-sol' },
      },
      roles = {
        builder_runtime = 'codex',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model })
      return { content = 'native ok', model = req and req.model }
    end)

    -- Before L4 override: L1 config.roles.builder_runtime = 'codex' wins everywhere
    assert.are.equal('codex', Roles.runtime_for(c.config, c.session, 'builder'))
    assert.are.equal('codex', c:role_target('builder').runtime)

    -- Set L4 session-common runtime = 'native' via `/runtime native`
    assert.is_true(c:set_runtime('native'))
    -- BOTH `Roles.runtime_for` AND `resolve_role_target` MUST agree on `'native'`!
    assert.are.equal('native', Roles.runtime_for(c.config, c.session, 'builder'))
    assert.are.equal('native', c:role_target('builder').runtime)
    assert.are.equal('gpt-6.2-sol', c:role_target('builder').model)

    -- UI role picker shows Copilot for Builder
    local calls = run_picker(nil, function(_, _, formatted)
      local txt = table.concat(formatted, '\n')
      assert.is_truthy(txt:find('gpt-6.2-sol (Copilot)', 1, true))
      return nil
    end)
    assert.are.equal(1, #calls)

    -- Real execution runs on Native (0 Codex calls)
    c:submit('Run on native L4')
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(0, #codex_calls)
    assert.are.equal(1, #native_calls)
    assert.are.equal('gpt-6.2-sol', native_calls[1].model)

    -- L5 task override (`runtime = 'codex', model = 'gpt-6.1-sol'`) wins over L4
    assert.are.equal('codex', Roles.runtime_for(c.config, c.session, 'builder', { runtime = 'codex' }))
    assert.are.equal('codex', c:role_target('builder', { runtime = 'codex', model = 'gpt-6.1-sol' }).runtime)
    c:submit('Run on codex L5', { runtime = 'codex', model = 'gpt-6.1-sol' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and #codex_calls == 1 end, 20))
    assert.are.equal('gpt-6.1-sol', codex_calls[1].model)
  end)

  it('R1-03. Lead preset matches display, Roles.runtime_for, resolve_role_target, and real Native execution even when runtime.default is external', function()
    local codex_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { model = task.model })
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = 'codex should not run' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      model = 'gpt-6.1-sol',
      runtime = {
        default = 'codex',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
      },
      roles = {
        preset = 'lead',
        lead_model = 'claude-opus-5.5',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model, role = req and req.role })
      return { content = 'lead native answer', model = req and req.model }
    end)

    -- Lead is Native-only across ALL resolvers & UI
    assert.are.equal('native', Roles.runtime_for(c.config, c.session, 'lead'))
    assert.are.equal('native', c:role_target('lead').runtime)
    assert.are.equal('claude-opus-5.5', c:role_target('lead').model)

    local role_calls = run_picker(nil, function(items, _, formatted)
      for i, r in ipairs(items) do
        if r == 'lead' then
          assert.is_truthy(formatted[i]:find('claude-opus-5.5 (Copilot)', 1, true))
          assert.is_truthy(formatted[i]:find('On', 1, true))
        end
      end
      return nil
    end)
    assert.are.equal(1, #role_calls)

    -- Real execution runs on Native with lead_model (0 Codex calls!)
    c:submit('Plan and execute as lead')
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(0, #codex_calls)
    assert.are.equal(1, #native_calls)
    assert.are.equal('claude-opus-5.5', native_calls[1].model)
  end)

  it('R1-04. Prompt Director preserves L5 runtime/model across approve, edit, skip, session restore, and re-evaluates policy before execution', function()
    local codex_calls, agy_calls = {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { role = task.role, model = task.model })
        local txt = task.role == 'director'
          and '{"version":1,"action":"enhance","intent":"execution","objective":"Edit app.lua","execution_prompt":"Edit app.lua cleanly"}'
          or 'agy builder ok'
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = txt, usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'codex L5 ok', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local sdir = vim.fn.tempname() .. '-r104-sess'
    track(sdir)
    vim.fn.mkdir(sdir, 'p')

    local c = setup_app({
      session = { persist = true, dir = sdir },
      runtime = {
        default = 'antigravity',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        antigravity = { model = 'gemini-helium-low' },
      },
      roles = {
        prompt_director = { enabled = true, mode = 'review', max_tool_calls = 0 },
        prompt_director_runtime = 'antigravity',
        prompt_director_model = 'gemini-helium-low',
      },
    })

    -- 1. L5 `runtime='codex', model='gpt-6.3-astra'` preserved through `approve`
    c:submit('Task 1', { runtime = 'codex', model = 'gpt-6.3-astra' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    assert.is_true(c:director_approve())
    assert.is_true(vim.wait(4000, function() return not c:busy() and #codex_calls == 1 end, 20))
    assert.are.equal('gpt-6.3-astra', codex_calls[1].model)

    -- 2. Preserved through `edit`
    c:submit('Task 2', { runtime = 'codex', model = 'gpt-6.1-sol' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    assert.is_true(c:director_edit('Edited guidance for Task 2'))
    assert.is_true(vim.wait(4000, function() return not c:busy() and #codex_calls == 2 end, 20))
    assert.are.equal('gpt-6.1-sol', codex_calls[2].model)

    -- 3. Preserved through `skip` AND session save/restore
    c:submit('Task 3', { runtime = 'codex', model = 'gpt-6.3-astra' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    c:save(true)
    local sid = c.session.id
    local spath = agent.store():project_dir(ws_root) .. '/' .. sid .. '.json'
    agent.load_session(sid, { path = spath })
    local c_restored = agent.controller()
    assert.is_truthy(c_restored:director_pending())

    -- 4. Policy tightened while pending -> execution MUST be refused before clearing pending!
    c_restored.config.runtime.allowed_runtimes = { 'native', 'antigravity' }
    local ok_blk, blk_err = c_restored:director_skip()
    assert.is_false(ok_blk)
    assert.is_truthy(tostring(blk_err):find('allowed_runtimes', 1, true))
    assert.is_truthy(c_restored:director_pending())

    -- Re-allow Codex -> `skip` now succeeds and still runs Codex + gpt-6.3-astra!
    c_restored.config.runtime.allowed_runtimes = { 'native', 'codex', 'antigravity' }
    assert.is_true(c_restored:director_skip())
    assert.is_true(vim.wait(4000, function() return not c_restored:busy() and #codex_calls == 3 end, 20))
    assert.are.equal('gpt-6.3-astra', codex_calls[3].model)
  end)

  it('R1-05 & R1-06. Task Graph resolves model AFTER Runtime Routing (zero cross-runtime leak) and uses Native model for Native-pinned nodes under external default', function()
    local agy_calls, codex_calls, native_calls = {}, {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { node = task.graph_node_id, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'agy node done', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { node = task.graph_node_id, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'codex node done', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- R1-05: capability_based routing switches readonly node from Antigravity -> Codex;
    -- model MUST be resolved AFTER routing so Codex receives `gpt-6.1-sol`, NEVER `gemini-4-carbon-low`!
    local ws_r105 = mk_git_ws()
    local c = setup_app({
      root = ws_r105,
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'antigravity',
        routing_policy = 'capability_based',
        confirm_external_context = false,
        allowed_runtimes = { 'codex', 'antigravity' },
        project_policies = { [ws_r105] = { allowed_runtimes = { 'codex', 'antigravity' } } },
        antigravity = { model = 'gemini-helium-low' },
        codex = { model = 'gpt-6.1-sol' },
      },
      graph = { enabled = true },
    })

    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-4-carbon-low'))
    local graph_r105 = {
      id = 'g-r105',
      objective = 'Verify post-routing model resolution',
      nodes = {
        { id = 'n_build', type = 'agent', title = 'Build', task = 'Build feature' },
        { id = 'n_verify', type = 'agent', title = 'Verify', readonly = true, task = 'Audit feature readonly', depends_on = { 'n_build' } },
      },
      edges = {
        { from = 'n_build', to = 'n_verify', condition = 'success' },
      },
    }
    local ok_g, gerr = c.graph_engine:start(graph_r105, { mode = 'auto' })
    assert.is_true(ok_g, tostring(gerr))
    assert.is_true(vim.wait(8000, function()
      local r = c.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'blocked')
    end, 20))
    assert.are.equal('completed', c.graph_engine:run().state)
    assert.are.equal(1, #agy_calls)
    assert.are.equal('gemini-4-carbon-low', agy_calls[1].model)
    assert.are.equal(1, #codex_calls)
    assert.are.equal('gpt-6.1-sol', codex_calls[1].model)

    -- R1-06: External default (`antigravity` / `gemini-4-carbon-low`) with a Native-pinned node (`runtime = 'native'`)
    local c2 = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'antigravity',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        antigravity = { model = 'gemini-helium-low' },
      },
      graph = { enabled = true },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model })
      return { content = 'native node done', model = req and req.model }
    end)
    assert.is_true(c2:set_role_target('builder', 'antigravity', 'gemini-4-carbon-low'))
    local graph_r106 = {
      id = 'g-r106',
      objective = 'Verify native-pinned node uses Native model under external default',
      nodes = {
        { id = 'n_ext', type = 'agent', title = 'External step', task = 'Do external work' },
        { id = 'n_native', type = 'agent', title = 'Native step', runtime = 'native', task = 'Summarize natively', depends_on = { 'n_ext' } },
      },
      edges = {
        { from = 'n_ext', to = 'n_native', condition = 'success' },
      },
    }
    local ok_g2, gerr2 = c2.graph_engine:start(graph_r106, { mode = 'auto' })
    assert.is_true(ok_g2, tostring(gerr2))
    assert.is_true(vim.wait(8000, function()
      local r = c2.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'blocked')
    end, 20))
    assert.are.equal('completed', c2.graph_engine:run().state)
    assert.are.equal(2, #agy_calls)
    assert.are.equal('gemini-4-carbon-low', agy_calls[2].model)
    assert.are.equal(1, #native_calls)
    assert.are.equal('gpt-6.2-sol', native_calls[1].model)
  end)

  it('R1-07 & R1-08. Legacy session migration preserves owning runtime and Overlay runtime switches NEVER leak models across runtimes', function()
    local Session = require('coagent.agent.session')
    local codex_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        local txt = task.role == 'critic' and '{"verdict":"ACCEPT","summary":"ok","findings":[]}' or 'codex ok'
        if task.role ~= 'critic' then
          util.write_file(task.cwd .. '/app.lua', 'return { v = 7 }\n')
        end
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = txt }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- R1-07a: Legacy pre-runtime session JSON (NO `runtime`, NO `model_runtime`, NO `*_runtime`)
    local legacy_sess = Session.deserialize({
      id = 'legacy-1',
      root = '/tmp/ws',
      model = 'claude-opus-5.5',
      roles = {
        critic_model = 'gpt-6.2-sol',
        supervisor_model = 'gpt-6.1-sol',
        gate_model = 'gpt-6.2-sol',
        prompt_director = { enabled = false, model = 'claude-opus-5.5' },
      },
    })
    assert.are.equal('native', legacy_sess.model_runtime)
    assert.are.equal('native', legacy_sess.roles.critic_model_runtime)
    assert.are.equal('native', legacy_sess.roles.supervisor_model_runtime)
    assert.are.equal('native', legacy_sess.roles.gate_model_runtime)
    assert.are.equal('native', legacy_sess.roles.prompt_director_model_runtime)

    -- Under Native default -> preserved!
    local cfg_native = { model = 'gpt-6.1-sol', runtime = { default = 'native' } }
    assert.are.equal('claude-opus-5.5', Roles.resolve_role_target(cfg_native, legacy_sess, 'builder').model)
    assert.are.equal('gpt-6.2-sol', Roles.resolve_role_target(cfg_native, legacy_sess, 'critic').model)

    -- Under Codex default -> ZERO leakage of legacy Native models into Codex!
    local cfg_codex = { model = 'gpt-6.1-sol', runtime = { default = 'codex', codex = { model = 'gpt-6.3-astra' } } }
    local bt_cdx = Roles.resolve_role_target(cfg_codex, legacy_sess, 'builder')
    local ct_cdx = Roles.resolve_role_target(cfg_codex, legacy_sess, 'critic')
    local st_cdx = Roles.resolve_role_target(cfg_codex, legacy_sess, 'supervisor')
    assert.are.equal('codex', bt_cdx.runtime)
    assert.are.equal('gpt-6.3-astra', bt_cdx.model)
    assert.are.equal('codex', ct_cdx.runtime)
    assert.are.equal('gpt-6.3-astra', ct_cdx.model)
    assert.are.equal('codex', st_cdx.runtime)
    assert.are.equal('gpt-6.3-astra', st_cdx.model)

    -- R1-07b: Ambiguous legacy session (`runtime = 'codex'`, `model = 'claude-opus-5.5'`, NO `model_runtime`) -> owner `'unknown'`, NEVER leaked!
    local ambig = Session.deserialize({ id = 'legacy-2', root = '/tmp/ws', runtime = 'codex', model = 'claude-opus-5.5' })
    assert.are.equal('unknown', ambig.model_runtime)
    assert.are.not_equal('claude-opus-5.5', Roles.resolve_role_target(cfg_codex, ambig, 'builder').model)

    -- R1-08: Base config has Native models (`gpt-6.2-sol` + `critic_model = 'claude-opus-5.5'`);
    -- loading L3 Overlay `{ runtime = { default = 'codex' } }` MUST NOT leak base Native models into Codex!
    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'gpt-6.3-astra' },
      },
      roles = {
        final_check = 'critic',
        critic_model = 'claude-opus-5.5',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model })
      return { content = 'native ok', model = req and req.model }
    end)

    util.write_file(ws_root .. '/ov_codex.json', vim.json.encode({ runtime = { default = 'codex' } }) .. '\n')
    assert.is_true(agent.config_cmd('load ov_codex.json'))
    assert.are.equal('codex', c:role_target('builder').runtime)
    assert.are.equal('gpt-6.3-astra', c:role_target('builder').model)
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('gpt-6.3-astra', c:role_target('critic').model)

    -- Real execution confirms Codex receives `gpt-6.3-astra` (NOT `gpt-6.2-sol` or `claude-opus-5.5`) and 0 Native calls!
    c:submit('Edit app.lua via overlay codex')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(0, #native_calls)
    assert.is_true(#codex_calls >= 2)
    for _, call in ipairs(codex_calls) do
      assert.are.equal('gpt-6.3-astra', call.model)
    end

    -- Unload Overlay -> Native models restored intact!
    assert.is_true(agent.config_cmd('unload'))
    assert.are.equal('native', c:role_target('builder').runtime)
    assert.are.equal('gpt-6.2-sol', c:role_target('builder').model)
    assert.are.equal('native', c:role_target('critic').runtime)
    assert.are.equal('claude-opus-5.5', c:role_target('critic').model)
  end)

  it('R1-09. Strict Readonly policy agrees 100% across catalog listing, model picker selection, problem(), and execution', function()
    local agy_catalog_calls, agy_exec_calls = 0, 0
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(_, _, cbs)
        agy_exec_calls = agy_exec_calls + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'agy ran' }) end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        agy_catalog_calls = agy_catalog_calls + 1
        vim.schedule(function() cb({ ok = true, status = 'ok', models = { { runtime = 'antigravity', id = 'gemini-helium-low', name = 'Gemini Helium Low' } } }) end)
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = '{"verdict":"DONE","reason":"ok"}' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = true, status = 'ok', models = { { runtime = 'codex', id = 'gpt-6.1-sol', name = 'GPT-6.1 Sol' } } }) end)
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        strict_readonly_orchestration = true,
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
    })

    -- 1. Orchestration role (`critic`): Antigravity (no readonly_enforcement) is BLOCKED in listing (0 calls), selection, AND execution!
    local critic_calls = run_picker('critic', function(items)
      for _, it in ipairs(items) do
        assert.are_not.equal('antigravity', it.runtime)
      end
      return nil
    end)
    assert.are.equal(1, #critic_calls)
    assert.are.equal(0, agy_catalog_calls)
    assert.is_false(c:set_role_target('critic', 'antigravity', 'gemini-helium-low'))
    assert.is_false(c:set_role_target('supervisor', 'antigravity', 'gemini-helium-low'))
    assert.is_false(c:set_role_target('director', 'antigravity', 'gemini-helium-low'))
    -- Execution orchestration_backend also refuses Antigravity!
    local ob = c:orchestration_backend('antigravity', { role = 'critic' })
    assert.is_true(ob.policy_blocked)

    -- Codex (readonly_enforcement = true) IS allowed across listing, selection, and execution!
    assert.is_true(c:set_role_target('critic', 'codex', 'gpt-6.1-sol'))
    assert.is_true(c:set_role_target('supervisor', 'codex', 'gpt-6.1-sol'))

    -- 2. Builder in supervised mode (not readonly): Antigravity IS listed and selectable
    local builder_calls = run_picker('builder', function(items)
      local found_agy = false
      for _, it in ipairs(items) do
        if it.kind == 'model' and it.runtime == 'antigravity' and it.id == 'gemini-helium-low' then
          found_agy = true
        end
      end
      assert.is_true(found_agy)
      return nil
    end)
    assert.are.equal(1, #builder_calls)
    assert.are.equal(1, agy_catalog_calls)
    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))

    -- 3. Switch mode to readonly -> Builder on Antigravity is now BLOCKED in listing, selection, AND execution!
    c.permissions:set_mode('readonly')
    Runtime.clear_model_cache()
    local agy_before = agy_catalog_calls
    run_picker('builder', function(items)
      for _, it in ipairs(items) do
        assert.are_not.equal('antigravity', it.runtime)
      end
      return nil
    end)
    assert.are.equal(agy_before, agy_catalog_calls)
    assert.is_false(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))
    local ok_sub = c:submit('Readonly submit on non-readonly runtime')
    assert.is_false(ok_sub)
    assert.are.equal(0, agy_exec_calls)
  end)

  it('R1-10. /config status, model picker role screen, and actual Mock Runtime execution agree 100%', function()
    local agy_calls, codex_calls, native_calls = {}, {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { role = task.role, model = task.model })
        util.write_file(task.cwd .. '/app.lua', 'return { v = 42 }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'agy ok', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = '{"verdict":"ACCEPT","summary":"ok","findings":[]}', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
      },
      roles = {
        final_check = 'critic_loop',
        supervisor = true,
        prompt_director = { enabled = false },
        task_director = { enabled = false },
        critic = { max_rounds = 2, independent_verification = false, final_full_review = true },
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return { content = '{"verdict":"DONE","reason":"verified"}', model = req and req.model }
    end)

    -- Apply L4 overrides via unified model picker API
    assert.is_true(c:set_role_target('builder', 'antigravity', 'gemini-helium-low'))
    assert.is_true(c:set_role_target('critic', 'codex', 'gpt-6.1-sol'))
    assert.is_true(c:set_role_target('supervisor', 'native', 'claude-opus-5.5'))
    assert.is_true(c:set_role_target('director', 'antigravity', 'gemini-4-carbon-low'))
    assert.is_true(c:set_role_target('task_director', 'codex', 'gpt-6.3-astra'))

    -- 1. Check `/config status` output matches every L4 selection + Off flags!
    local st = Overlay.format_status(c)
    assert.is_truthy(st:find('Builder:', 1, true))
    assert.is_truthy(st:find('gemini-helium-low (Antigravity)', 1, true))
    assert.is_truthy(st:find('Critic:', 1, true))
    assert.is_truthy(st:find('gpt-6.1-sol (Codex)', 1, true))
    assert.is_truthy(st:find('Supervisor:', 1, true))
    assert.is_truthy(st:find('claude-opus-5.5 (Copilot)', 1, true))
    assert.is_truthy(st:find('Prompt Director:', 1, true))
    assert.is_truthy(st:find('gemini-4-carbon-low (Antigravity) [Off', 1, true))
    assert.is_truthy(st:find('Task Director:', 1, true))
    assert.is_truthy(st:find('gpt-6.3-astra (Codex) [Off', 1, true))
    assert.is_truthy(st:find('Final Check: critic_loop', 1, true))

    -- 2. Check model picker role screen shows the EXACT same targets!
    local picker_calls = run_picker(nil, function(_, _, formatted)
      local txt = table.concat(formatted, '\n')
      assert.is_truthy(txt:find('gemini-helium-low (Antigravity)', 1, true))
      assert.is_truthy(txt:find('gpt-6.1-sol (Codex)', 1, true))
      assert.is_truthy(txt:find('claude-opus-5.5 (Copilot)', 1, true))
      assert.is_truthy(txt:find('gemini-4-carbon-low (Antigravity)', 1, true))
      assert.is_truthy(txt:find('gpt-6.3-astra (Codex)', 1, true))
      return nil
    end)
    assert.are.equal(1, #picker_calls)

    -- 3. Check REAL execution sends the exact `(runtime, model)` pairs!
    c:submit('Set v = 42 in app.lua')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(1, #agy_calls)
    assert.are.equal('gemini-helium-low', agy_calls[1].model)
    assert.is_true(#codex_calls >= 1)
    assert.are.equal('gpt-6.1-sol', codex_calls[1].model)
    assert.are.equal(1, #native_calls)
    assert.are.equal('supervisor', native_calls[1].role)
    assert.are.equal('claude-opus-5.5', native_calls[1].model)
  end)

  it('R2-01. Overlay changing ONLY per-role runtime (critic/gate/supervisor/director/task_director) NEVER leaks base-config models into the new runtime', function()
    local codex_calls = {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        local txt = task.role == 'supervisor' and '{"verdict":"DONE","reason":"ok"}'
          or 'LGTM'
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = txt }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- Base config explicitly pins Native runtime + Native models for EVERY role
    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'gpt-6.3-astra' },
      },
      roles = {
        final_check = 'critic',
        supervisor = true,
        critic_runtime = 'native',
        critic_model = 'copilot-critic-only',
        gate_runtime = 'native',
        gate_model = 'copilot-gate-only',
        supervisor_runtime = 'native',
        supervisor_model = 'copilot-sup-only',
        prompt_director_runtime = 'native',
        prompt_director = { enabled = false, model = 'copilot-pd-only' },
        task_director_runtime = 'native',
        task_director = { enabled = false, model = 'copilot-td-only' },
      },
    }, nil, function(_, _, req)
      return { content = 'builder draft answer', model = req and req.model }
    end)

    -- Overlay changes ONLY per-role runtimes to `codex` (does NOT touch any *_model!)
    util.write_file(ws_root .. '/ov_role_rts.json', vim.json.encode({
      roles = {
        critic_runtime = 'codex',
        gate_runtime = 'codex',
        supervisor_runtime = 'codex',
        prompt_director_runtime = 'codex',
        task_director_runtime = 'codex',
      },
    }) .. '\n')
    assert.is_true(agent.config_cmd('load ov_role_rts.json'))

    -- EVERY role MUST resolve to Codex's `gpt-6.3-astra`, NEVER base `copilot-*-only`!
    for _, role_name in ipairs({ 'critic', 'gate', 'supervisor', 'prompt_director', 'task_director' }) do
      local tgt = c:role_target(role_name)
      assert.are.equal('codex', tgt.runtime, 'role=' .. role_name)
      assert.are.equal('gpt-6.3-astra', tgt.model, 'role=' .. role_name)
    end

    -- Real execution: Builder stays Native; Critic + Supervisor run on Codex with `gpt-6.3-astra`!
    c:submit('Explain app.lua')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.is_true(#codex_calls >= 2)
    for _, call in ipairs(codex_calls) do
      assert.are.equal('gpt-6.3-astra', call.model)
    end
  end)

  it('R2-02. Native Critic (one-shot and critic_loop) and Supervisor/Director inheritance use unified role_target without cross-runtime leakage', function()
    local FinalCheck = require('coagent.agent.final_check')
    local Session = require('coagent.agent.session')
    local native_calls, codex_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        util.write_file(task.cwd .. '/app.lua', 'return { v = 99 }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = 'codex builder done', usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- Case A: External Builder (Codex / codex-only-model) + Native Critic with NO critic/strong model
    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'codex',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'codex-only-model' },
      },
      roles = {
        final_check = 'critic_loop',
        critic_runtime = 'native',
        critic = { max_rounds = 2, independent_verification = false, final_full_review = true },
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return { content = '{"verdict":"ACCEPT","summary":"native critic ok","findings":[]}', model = req and req.model }
    end)

    -- One-shot `critic`: problem() agrees no Native critic model is configured (does NOT fall back to `codex-only-model`!)
    assert.is_truthy(FinalCheck.problem(c:roles(), 'critic', c))
    local m_one, rt_one = FinalCheck.resolve_critic_model(c, c:roles(), 'critic')
    assert.is_nil(m_one)
    assert.are.equal('native', rt_one)

    -- Iterative `critic_loop`: runs Native Critic on Native Copilot `gpt-6.2-sol` (NEVER `codex-only-model`!)
    local m_loop, rt_loop = FinalCheck.resolve_critic_model(c, c:roles(), 'critic_loop')
    assert.are.equal('gpt-6.2-sol', m_loop)
    assert.are.equal('native', rt_loop)

    c:submit('Set v = 99 in app.lua')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(1, #codex_calls)
    assert.are.equal('codex-only-model', codex_calls[1].model)
    assert.is_true(#native_calls >= 1)
    for _, nc in ipairs(native_calls) do
      assert.are.equal('gpt-6.2-sol', nc.model)
    end

    -- Case B: Legacy unowned external critic_model (`owner == 'unknown'`) MUST NOT leak into Native Critic, Supervisor, or Director!
    local c2 = setup_app({
      model = 'gpt-6.2-sol',
      runtime = { default = 'native', confirm_external_context = false, allowed_runtimes = { 'native', 'codex' } },
      roles = {
        final_check = 'critic',
        strong_model = 'claude-opus-5.5',
        critic_runtime = 'native',
        supervisor_runtime = 'native',
        prompt_director_runtime = 'native',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return { content = (req and req.role == 'critic') and 'LGTM' or 'draft answer', model = req and req.model }
    end)
    local legacy = Session.deserialize({
      id = 'leg-r202',
      root = ws_root,
      runtime = 'codex',
      roles = { critic_model = 'codex-only-model' },
    })
    assert.are.equal('unknown', legacy.roles.critic_model_runtime)
    c2.session.roles = legacy.roles
    assert.are.equal('claude-opus-5.5', c2:role_target('critic').model)
    assert.are.equal('claude-opus-5.5', c2:role_target('supervisor').model)
    assert.are.equal('claude-opus-5.5', c2:role_target('prompt_director').model)

    local before_n = #native_calls
    c2:submit('Review this change')
    assert.is_true(vim.wait(6000, function() return not c2:busy() and c2:state() == 'COMPLETED' end, 20))
    local saw_critic = false
    for i = before_n + 1, #native_calls do
      assert.are_not.equal('codex-only-model', native_calls[i].model)
      if native_calls[i].role == 'critic' then
        saw_critic = true
        assert.are.equal('claude-opus-5.5', native_calls[i].model)
      end
    end
    assert.is_true(saw_critic)
  end)

  it('R2-03. Lead preset delegates to Worker on Native Copilot model even when Builder is configured for an external runtime', function()
    local codex_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { model = task.model })
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = 'codex should not run' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'codex',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'codex-only-model' },
      },
      roles = {
        preset = 'lead',
        lead_model = 'claude-opus-5.5',
      },
    }, nil, function(_, _, req)
      local role = req and req.role
      local model = req and req.model
      table.insert(native_calls, { role = role, model = model })
      if role == 'worker' then
        return { content = 'worker finished subtask', model = model }
      end
      if #native_calls == 1 then
        return {
          content = '',
          tool_calls = {
            { id = 'tc-w1', name = 'worker', arguments = { task = 'Inspect app.lua and report its value' } },
          },
          model = model,
        }
      end
      return { content = 'lead integrated worker result', model = model }
    end)

    -- Native-only role models MUST be Native (`gpt-6.2-sol`), NEVER `codex-only-model`!
    local r = c:roles()
    assert.are.equal('claude-opus-5.5', r.lead_model)
    assert.are.equal('gpt-6.2-sol', r.worker_model)
    assert.are.equal('gpt-6.2-sol', r.explorer_model)
    assert.are.equal('gpt-6.2-sol', r.advisor_model)

    -- Real execution: Lead runs on `claude-opus-5.5`, delegates to Worker on Native `gpt-6.2-sol` (0 Codex calls!)
    c:submit('Delegate inspection to worker')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(0, #codex_calls)
    local saw_lead, saw_worker = false, false
    for _, call in ipairs(native_calls) do
      assert.are_not.equal('codex-only-model', call.model)
      if call.role == 'worker' then
        saw_worker = true
        assert.are.equal('gpt-6.2-sol', call.model)
      else
        saw_lead = true
        assert.are.equal('claude-opus-5.5', call.model)
      end
    end
    assert.is_true(saw_lead)
    assert.is_true(saw_worker)
  end)

  it('R2-04. Explicit non-native roles.lead_runtime fails closed in both Overlay validation and execution (never silently falls back)', function()
    local native_calls = {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(_, _, cbs)
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'codex' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = { default = 'native', allowed_runtimes = { 'native', 'codex' } },
      roles = {
        preset = 'lead',
        lead_model = 'claude-opus-5.5',
        lead_runtime = 'codex',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model })
      return { content = 'should not run silently', model = req and req.model }
    end)

    -- 1. Explicit non-native `lead_runtime` MUST fail closed on submit (never silently running Native!)
    local ok_sub, err_sub = c:submit('Run lead')
    assert.is_false(ok_sub)
    assert.is_truthy(tostring(err_sub):find('lead_runtime', 1, true))
    assert.are.equal(0, #native_calls)

    -- 2. Overlay rejecting non-native `roles.lead_runtime`, while allowing `native` or `null`
    local c2 = setup_app({
      model = 'gpt-6.2-sol',
      runtime = { default = 'native', allowed_runtimes = { 'native', 'codex' } },
      roles = { preset = 'lead', lead_model = 'claude-opus-5.5' },
    })
    util.write_file(ws_root .. '/ov_bad_lead.json', vim.json.encode({ roles = { lead_runtime = 'codex' } }) .. '\n')
    local ok_bad, err_bad = Overlay.load('ov_bad_lead.json', { workspace_root = ws_root, ctrl = c2 })
    assert.is_false(ok_bad)
    assert.is_truthy(tostring(err_bad):find('lead_runtime', 1, true))

    util.write_file(ws_root .. '/ov_ok_lead.json', vim.json.encode({ roles = { lead_runtime = 'native' } }) .. '\n')
    assert.is_true(Overlay.load('ov_ok_lead.json', { workspace_root = ws_root, ctrl = c2 }))
  end)

  it('R2-05. Prompt Director approve, edit, and skip record task.runtime_id and attribute usage accurately in by_runtime', function()
    local agy_calls, native_calls = {}, {}
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4', transport = 'acp' } end,
      start = function(task, _, cbs)
        table.insert(agy_calls, { role = task.role, model = task.model })
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = task.model,
            text = '{"version":1,"action":"enhance","intent":"execution","objective":"Do work","execution_prompt":"Do work cleanly"}',
            usage = { input_tokens = 15, output_tokens = 10, total_tokens = 25 },
          })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })

    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'antigravity',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'antigravity' },
        antigravity = { model = 'gemini-helium-low' },
      },
      roles = {
        prompt_director = { enabled = true, mode = 'review', max_tool_calls = 0 },
        prompt_director_runtime = 'antigravity',
        prompt_director_model = 'gemini-helium-low',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { model = req and req.model, task_rt = c and c.task and c.task.runtime_id })
      return {
        content = 'native execution ok',
        model = req and req.model,
        usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 },
      }
    end)

    -- 1. approve -> task.runtime_id == 'native', by_runtime.native increments (separate from Antigravity director!)
    c:submit('Task approve', { runtime = 'native', model = 'claude-opus-5.5' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    assert.is_true(c:director_approve())
    assert.is_true(vim.wait(4000, function() return not c:busy() and #native_calls == 1 end, 20))
    assert.are.equal('native', c.task.runtime_id)
    assert.are.equal('claude-opus-5.5', native_calls[1].model)

    -- 2. edit
    c:submit('Task edit', { runtime = 'native', model = 'gpt-6.2-sol' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    assert.is_true(c:director_edit('Edited task guidance'))
    assert.is_true(vim.wait(4000, function() return not c:busy() and #native_calls == 2 end, 20))
    assert.are.equal('native', c.task.runtime_id)
    assert.are.equal('gpt-6.2-sol', native_calls[2].model)

    -- 3. skip
    c:submit('Task skip', { runtime = 'native', model = 'claude-opus-5.5' })
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:director_pending() ~= nil end, 20))
    assert.is_true(c:director_skip())
    assert.is_true(vim.wait(4000, function() return not c:busy() and #native_calls == 3 end, 20))
    assert.are.equal('native', c.task.runtime_id)
    assert.are.equal('claude-opus-5.5', native_calls[3].model)

    -- Verify exact `by_runtime` usage attribution: 3 Antigravity (Director) + 3 Native (Builder)!
    local br = c.session.usage_totals.by_runtime
    assert.are.equal(3, br.antigravity and br.antigravity.requests)
    assert.are.equal(3, br.native and br.native.requests)
  end)

  it('R2-06. Model catalog failure fallback NEVER registers foreign-runtime or unknown-owner models as configured_unverified', function()
    local Session = require('coagent.agent.session')
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function() return { id = 'codex', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = false, status = 'error', models = {}, reason = 'simulated catalog failure' }) end)
      end,
    })
    Runtime.register({
      id = 'antigravity',
      label = 'Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.1.27', transport = 'stream-json' } end,
      start = function() return { id = 'antigravity', ok = true, cancel = function() end } end,
      list_models = function(_, _, cb)
        vim.schedule(function() cb({ ok = false, status = 'unsupported', models = {}, reason = 'stream-json has no catalog' }) end)
      end,
    })

    -- Base config has Native critic_model; Overlay switches critic_runtime -> codex;
    -- plus session holds an ambiguous unknown-owner legacy model.
    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'native',
        allowed_runtimes = { 'native', 'codex', 'antigravity' },
        codex = { model = 'codex-verified-cfg' },
      },
      roles = {
        critic_runtime = 'native',
        critic_model = 'copilot-only-critic',
      },
    })
    util.write_file(ws_root .. '/ov_r206.json', vim.json.encode({ roles = { critic_runtime = 'codex' } }) .. '\n')
    assert.is_true(agent.config_cmd('load ov_r206.json'))

    -- Inject ambiguous unknown-owner legacy session role model
    local leg = Session.deserialize({ id = 'leg-r206', root = ws_root, runtime = 'antigravity', roles = { critic_model = 'unknown-legacy-critic' } })
    assert.are.equal('unknown', leg.roles.critic_model_runtime)
    c.session.roles = leg.roles

    local calls = run_picker('critic', function(items)
      local codex_ids, agy_ids = {}, {}
      for _, it in ipairs(items) do
        if it.kind == 'model' then
          if it.runtime == 'codex' then codex_ids[it.id] = it end
          if it.runtime == 'antigravity' then agy_ids[it.id] = it end
        end
      end
      -- Codex fallback contains ONLY its genuinely owned configured model (`codex-verified-cfg`)!
      assert.is_truthy(codex_ids['codex-verified-cfg'])
      assert.are.equal('unverified', codex_ids['codex-verified-cfg'].availability)
      -- Neither Native's `copilot-only-critic` nor unknown-owner `unknown-legacy-critic` may appear under Codex or Antigravity!
      assert.is_nil(codex_ids['copilot-only-critic'])
      assert.is_nil(codex_ids['unknown-legacy-critic'])
      assert.is_nil(agy_ids['copilot-only-critic'])
      assert.is_nil(agy_ids['unknown-legacy-critic'])
      return nil
    end)
    assert.are.equal(1, #calls)
  end)

  it('R3-01 & R3-02. FinalCheck.problem() and Gate/Critic execution never fall back to unowned legacy models when role_target returns nil', function()
    local FinalCheck = require('coagent.agent.final_check')
    local Session = require('coagent.agent.session')
    local native_calls = {}

    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = { default = 'native', allowed_runtimes = { 'native', 'codex' } },
      roles = {
        critic_runtime = 'native',
        gate_runtime = 'native',
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return { content = 'builder answer with no edits', model = req and req.model }
    end)

    -- Inject legacy session models whose owning runtime is `'unknown'` (NOT `'native'`)
    local leg = Session.deserialize({
      id = 'leg-r301',
      root = ws_root,
      runtime = 'codex',
      roles = {
        critic_model = 'codex-only-critic',
        gate_model = 'codex-only-gate',
      },
    })
    assert.are.equal('unknown', leg.roles.critic_model_runtime)
    assert.are.equal('unknown', leg.roles.gate_model_runtime)
    c.session.roles = leg.roles

    -- R3-01: resolve_critic_model() returns nil AND FinalCheck.problem('critic') MUST also block (never falling back to legacy critic_for()!)
    local cm, crt = FinalCheck.resolve_critic_model(c, c:roles(), 'critic')
    assert.is_nil(cm)
    assert.are.equal('native', crt)
    assert.is_truthy(FinalCheck.problem(c:roles(), 'critic', c))
    local ok_set_c = c:set_final_check('critic')
    assert.is_false(ok_set_c)

    -- R3-02: Gate target returns nil AND FinalCheck.problem('gate') MUST block (never re-reading unowned roles.gate_model!)
    local gt = c:role_target('gate')
    assert.are.equal('native', gt.runtime)
    assert.is_nil(gt.model)
    assert.is_truthy(FinalCheck.problem(c:roles(), 'gate', c))
    local ok_set_g = c:set_final_check('gate')
    assert.is_false(ok_set_g)

    -- Even if gate is forced onto a running task with no valid native model, Native backend MUST NOT be called with `codex-only-gate`!
    c.config.roles.final_check = 'gate'
    c.config.roles.gate.answer_min_chars = 1
    c:submit('Explain something')
    assert.is_true(vim.wait(4000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    for _, call in ipairs(native_calls) do
      assert.are_not.equal('codex-only-gate', call.model)
      assert.are_not.equal('gate', call.role)
    end
  end)

  it('R3-03. Review Gate on non-edit tasks under external Builder uses the external Runtime model (never Copilot model)', function()
    local ReviewGate = require('coagent.agent.review_gate')
    local codex_calls, native_calls = {}, {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        local txt
        if task.role == 'review_gate' then
          txt = '{"decision":"skip","category":"dialogue","reason":"pure Q&A"}'
        elseif task.role == 'critic' then
          txt = 'LGTM'
        else
          txt = 'This is an analysis answer with no file edits.'
        end
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model, text = txt, usage = { input_tokens = 10, output_tokens = 5, total_tokens = 15 } })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- Case 1: External Builder with explicit Codex model (`codex-builder-model`)
    local c = setup_app({
      model = 'copilot-only-model',
      runtime = {
        default = 'codex',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'codex-builder-model' },
      },
      roles = {
        final_check = 'critic',
        critic_runtime = 'codex',
        critic_model = 'codex-critic-model',
        review_gate = { mode = 'auto' },
      },
    }, nil, function(_, _, req)
      table.insert(native_calls, { role = req and req.role, model = req and req.model })
      return { content = 'native should not be called', model = req and req.model }
    end)

    assert.are.equal('codex', ReviewGate.runtime_for(c))
    assert.are.equal('codex-builder-model', ReviewGate.model_for(c))

    -- Non-edit Q&A task triggers ReviewGate LLM call (NOT edit fast-path!)
    c:submit('Explain how app.lua works without editing files')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(0, #native_calls)
    local saw_rg = false
    for _, call in ipairs(codex_calls) do
      assert.are_not.equal('copilot-only-model', call.model)
      if call.role == 'review_gate' then
        saw_rg = true
        assert.are.equal('codex-builder-model', call.model)
      end
    end
    assert.is_true(saw_rg)

    -- Case 2: External Builder with NO explicit Codex model -> ReviewGate sends `nil` (runtime default), NEVER `copilot-only-model`!
    local c2 = setup_app({
      model = 'copilot-only-model',
      runtime = {
        default = 'codex',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
      },
      roles = { final_check = 'critic', critic_runtime = 'codex', review_gate = { mode = 'auto' } },
    })
    assert.are.equal('codex', ReviewGate.runtime_for(c2))
    assert.is_nil(ReviewGate.model_for(c2))
  end)

  it('R3-04 & R3-05. config.reload() with active Overlay atomically refreshes base_role_runtimes on success and preserves prior state on failure', function()
    local config = require('coagent.config')
    local codex_calls = {}
    Runtime.register({
      id = 'codex',
      label = 'Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(codex_calls, { role = task.role, model = task.model })
        vim.schedule(function() cbs.on_done({ status = 'completed', model = task.model, text = 'LGTM' }) end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    -- Start with L2 persistent settings_file configuring Native critic
    vim.fn.mkdir(vim.fs.dirname(settings_file), 'p')
    util.write_file(settings_file, vim.json.encode({
      roles = {
        critic_runtime = 'native',
        critic_model = 'copilot-old',
      },
    }) .. '\n')

    local c = setup_app({
      model = 'gpt-6.2-sol',
      runtime = {
        default = 'native',
        confirm_external_context = false,
        allowed_runtimes = { 'native', 'codex' },
        codex = { model = 'codex-default' },
      },
    }, nil, function(_, _, req)
      return { content = 'draft answer', model = req and req.model }
    end)

    -- Load active L3 Overlay (does NOT touch critic_runtime or critic_model)
    util.write_file(ws_root .. '/ov_r304.json', vim.json.encode({
      roles = { final_check = 'critic' },
    }) .. '\n')
    assert.is_true(agent.config_cmd('load ov_r304.json'))
    assert.are.equal('native', Overlay.base_role_runtime('critic'))
    assert.are.equal('native', c:role_target('critic').runtime)
    assert.are.equal('copilot-old', c:role_target('critic').model)

    -- R3-04: Update L2 settings_file to Codex + `codex-new` and call `config.reload()`!
    util.write_file(settings_file, vim.json.encode({
      roles = {
        critic_runtime = 'codex',
        critic_model = 'codex-new',
      },
    }) .. '\n')
    local _, rerr = config.reload()
    assert.is_nil(rerr)
    assert.is_true(Overlay.is_active())
    -- Ownership metadata updated atomically -> `codex-new` is honored (NOT dropped to `codex-default`)!
    assert.are.equal('codex', Overlay.base_role_runtime('critic'))
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('codex-new', c:role_target('critic').model)

    -- Real execution confirms Mock Codex Critic receives `codex-new`!
    c:submit('Check app.lua')
    assert.is_true(vim.wait(6000, function() return not c:busy() and c:state() == 'COMPLETED' end, 20))
    assert.are.equal(1, #codex_calls)
    assert.are.equal('codex-new', codex_calls[1].model)

    -- R3-05: Corrupt settings_file -> `config.reload()` fails cleanly and preserves BOTH config AND Overlay base ownership!
    util.write_file(settings_file, '{ invalid json !!!\n')
    local _, bad_err = config.reload()
    assert.is_truthy(bad_err)
    assert.is_true(Overlay.is_active())
    assert.are.equal('codex', Overlay.base_role_runtime('critic'))
    assert.are.equal('codex', c:role_target('critic').runtime)
    assert.are.equal('codex-new', c:role_target('critic').model)
  end)
end)
