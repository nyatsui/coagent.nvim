-- Interactive single-screen settings & feature toggle dashboard (`:CoagentSettings`, `/settings`).
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local Overlay = require('coagent.agent.config_overlay')
local State = require('coagent.agent.state')
local TaskDirector = require('coagent.agent.task_director')
local PlotScope = require('coagent.agent.plotscope')
local util = require('coagent.core.util')

describe('Coagent Settings Dashboard (:CoagentSettings / /settings)', function()
  local agent, ws_root, settings_file, handle
  local temp_dirs = {}

  local function track(d)
    table.insert(temp_dirs, d)
  end

  local function setup_app(extra)
    ws_root = h.workspace({ ['app.lua'] = 'return 1\n' })
    track(ws_root)
    ws_root = vim.uv.fs_realpath(ws_root) or ws_root
    local b = Mock.new(function()
      return { content = 'ok', model = 'gpt-6.2-sol' }
    end)
    b.models = function()
      return {
        { id = 'gpt-6.2-sol', name = 'GPT-6.2 Sol', tools = true },
        { id = 'claude-opus-5.5', name = 'Claude Opus 5.5', tools = true },
      }
    end
    b.default_model = function() return 'gpt-6.2-sol' end

    agent = require('coagent')
    agent._reset()
    agent.setup(vim.tbl_deep_extend('force', {
      backend = b,
      root = ws_root,
      model = 'gpt-6.2-sol',
      session = { persist = false },
      ui = { render_throttle_ms = 0 },
      ledger = { enabled = false },
      settings_file = settings_file,
      roles = {
        final_check = 'off',
        critic_model = 'claude-opus-5.5',
        supervisor = false,
        supervisor_model = 'claude-opus-5.5',
        strong_model = 'claude-opus-5.5',
        prompt_director = { enabled = false, mode = 'auto' },
      },
    }, extra or {}))
    return agent.controller()
  end

  before_each(function()
    settings_file = vim.fn.tempname() .. '/settings.json'
    track(vim.fs.dirname(settings_file))
    handle = nil
  end)

  after_each(function()
    if handle and handle.close then
      pcall(handle.close)
    end
    if agent then
      agent._reset()
    end
    Overlay.reset()
    for _, d in ipairs(temp_dirs) do
      pcall(vim.fn.delete, d, 'rf')
    end
    temp_dirs = {}
  end)

  it('opens a single floating window showing all major features and their ON/OFF states', function()
    setup_app()
    handle = agent.settings()
    assert.is_truthy(handle and handle.win and vim.api.nvim_win_is_valid(handle.win))
    assert.is_truthy(handle.buf and vim.api.nvim_buf_is_valid(handle.buf))

    local lines = vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false)
    local text = table.concat(lines, '\n')
    assert.is_truthy(text:find('Orchestration & Review', 1, true))
    assert.is_truthy(text:find('Execution & Safety', 1, true))
    assert.is_truthy(text:find('Native Harness', 1, true))
    assert.is_truthy(text:find('Tools & Extensions', 1, true))
    assert.is_truthy(text:find('Prompt Director', 1, true))
    assert.is_truthy(text:find('Supervisor', 1, true))
    assert.is_truthy(text:find('Final Check', 1, true))
    assert.is_truthy(text:find('Research Mode', 1, true))
    assert.is_truthy(text:find('Task Graph', 1, true))
    assert.is_truthy(text:find('Evidence Loop', 1, true))
    assert.is_truthy(text:find('Model Routing', 1, true))
    assert.is_truthy(text:find('Builder', 1, true))
    assert.is_truthy(text:find('Roles Preset', 1, true))
    assert.is_truthy(text:find('Harness Profile', 1, true))
    assert.is_truthy(text:find('Permission Mode', 1, true))
    -- Supervision child row is hidden when preset == 'single'
    assert.is_nil(text:find('└ Supervision', 1, true))

    -- Re-opening focuses/refreshes the single instance instead of stacking another float
    local h2 = agent.settings()
    assert.are.equal(handle.win, h2.win)

    handle.close()
    assert.is_false(vim.api.nvim_win_is_valid(handle.win))
  end)

  it('toggles and cycles Prompt Director, Supervisor, Final Check, Research, Graph, Routing, PlotScope, Roles, Supervision, and Harness', function()
    local c = setup_app()
    handle = agent.settings()

    -- Prompt Director toggle & mode cycle
    assert.is_false(c:roles().prompt_director.enabled)
    assert.is_true(handle.trigger('director', 'toggle'))
    assert.is_true(c:roles().prompt_director.enabled)
    assert.is_true(handle.trigger('director', 'cycle'))
    assert.are.equal('review', c:roles().prompt_director.mode)
    assert.is_true(handle.trigger('director', 'toggle'))
    assert.is_false(c:roles().prompt_director.enabled)

    -- Supervisor toggle
    assert.is_false(c:roles().supervisor)
    assert.is_true(handle.trigger('supervisor', 'toggle'))
    assert.is_true(c:roles().supervisor)
    assert.is_true(handle.trigger('supervisor', 'toggle'))
    assert.is_false(c:roles().supervisor)

    -- Final Check toggle & cycle
    assert.are.equal('off', c:roles().final_check)
    assert.is_true(handle.trigger('final_check', 'toggle'))
    assert.are.equal('critic_loop', c:roles().final_check)
    assert.is_true(handle.trigger('final_check', 'cycle'))
    assert.are.equal('gate', c:roles().final_check)
    assert.is_true(handle.trigger('final_check', 'toggle'))
    assert.are.equal('off', c:roles().final_check)

    -- Research Mode toggle & granularity cycle
    assert.is_false(c:research().enabled)
    assert.is_true(handle.trigger('research', 'toggle'))
    assert.is_true(c:research().enabled)
    assert.are.equal('advisory', c:research().granularity)
    assert.is_true(handle.trigger('research', 'cycle'))
    assert.are.equal('planning', c:research().granularity)
    assert.is_true(handle.trigger('research', 'cycle'))
    assert.are.equal('execution', c:research().granularity)

    -- Task Graph toggle & mode cycle
    assert.is_false(TaskDirector.graph_config(c).enabled)
    assert.is_true(handle.trigger('graph', 'toggle'))
    assert.is_true(TaskDirector.graph_config(c).enabled)
    assert.is_true(handle.trigger('graph', 'cycle'))
    assert.are.equal('review', TaskDirector.graph_config(c).mode)

    -- Evidence Loop toggle (L4) + reflected in /config status
    assert.is_false(c:evidence_loop_enabled())
    assert.is_true(handle.trigger('evidence_loop', 'toggle'))
    assert.is_true(c:evidence_loop_enabled())
    assert.is_truthy(Overlay.format_status(c):find('Evidence Loop: enabled', 1, true))

    -- Model Routing toggle & cycle
    assert.are.equal('disabled', c:routing().mode)
    assert.is_true(handle.trigger('routing', 'toggle'))
    assert.are.equal('recommend', c:routing().mode)
    assert.is_true(handle.trigger('routing', 'cycle'))
    assert.are.equal('evaluate', c:routing().mode)

    -- PlotScope toggle
    local p_before = PlotScope.enabled(c.config, c.session)
    assert.is_true(handle.trigger('plotscope', 'toggle'))
    assert.are.equal(not p_before, PlotScope.enabled(c.config, c.session))

    -- Roles Preset -> 'advisor' reveals child Supervision row!
    assert.is_false(handle.trigger('supervision', 'toggle'))
    assert.is_true(handle.trigger('roles_preset', 'toggle'))
    assert.are.equal('advisor', c:roles().preset)
    assert.is_truthy(table.concat(vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false), '\n'):find('└ Supervision', 1, true))
    assert.is_true(handle.trigger('supervision', 'toggle'))
    assert.are.equal('strict', c:roles().supervision)
    assert.is_true(handle.trigger('harness', 'toggle'))
    assert.are.equal('compact', c:harness_profile())

    -- L4 only: persistent settings_file was NEVER created/modified
    assert.is_nil(vim.uv.fs_stat(settings_file))
  end)

  it('enforces Busy Guard, Supervisor.problem() checks, per-item reset, and Reset All L4 without touching L3 Overlay', function()
    local c = setup_app({
      roles = {
        supervisor_model = vim.NIL,
        critic_model = vim.NIL,
        strong_model = vim.NIL,
      },
    })
    c.config.roles.supervisor_model = nil
    c.config.roles.critic_model = nil
    c.config.roles.strong_model = nil

    -- Load L3 Overlay setting Research Mode ON
    util.write_file(ws_root .. '/ov.json', vim.json.encode({ research = { enabled = true, granularity = 'execution' } }) .. '\n')
    assert.is_true(agent.config_cmd('load ov.json'))
    local ov_before = vim.deepcopy(Overlay.get().data)

    handle = agent.settings()

    -- Supervisor toggle fails cleanly when no supervisor model is configured
    assert.is_false(handle.trigger('supervisor', 'toggle'))
    assert.is_false(c:roles().supervisor)

    -- Override Research OFF and Prompt Director ON at L4, then reset
    assert.is_true(handle.trigger('research', 'toggle'))
    assert.is_false(c:research().enabled)
    assert.is_true(handle.trigger('director', 'toggle'))
    assert.is_true(c:roles().prompt_director.enabled)

    -- Busy Guard blocks mutations while THINKING
    c.machine.current = State.THINKING
    assert.is_false(handle.trigger('director', 'toggle'))
    assert.is_true(c:roles().prompt_director.enabled)
    c.machine.current = State.IDLE

    -- Reset All L4 restores L3 Overlay (`research.enabled = true, execution`) and base `director = false`
    assert.is_true(handle.reset_all())
    assert.is_true(c:research().enabled)
    assert.are.equal('execution', c:research().granularity)
    assert.is_false(c:roles().prompt_director.enabled)
    assert.are.same(ov_before, Overlay.get().data)
    assert.is_nil(vim.uv.fs_stat(settings_file))
  end)

  it('is accessible via the /settings slash command', function()
    setup_app()
    local slash = require('coagent.ui.slash')
    local parsed = slash.parse('/settings')
    assert.is_truthy(parsed and parsed.kind == 'command' and parsed.name == 'settings')
    assert.is_true(slash.run(parsed))
    local cur_buf = vim.api.nvim_get_current_buf()
    assert.are.equal('coagent-settings', vim.bo[cur_buf].filetype)
    vim.api.nvim_win_close(vim.api.nvim_get_current_win(), true)
  end)

  it('propagates toggled Prompt Director & Evidence Loop into real execution, carries across /new, persists across save/restore, and surfaces L4 shadows in /config status', function()
    local Session = require('coagent.agent.session')
    local seen_roles = {}
    local c = setup_app({
      evidence_loop = { enabled = false },
      graph = { enabled = false },
      roles = {
        prompt_director = { enabled = false, mode = 'auto', max_tool_calls = 0 },
      },
    })
    c.backend.script = function(_, _, req)
      local role = req and req.role or 'builder'
      table.insert(seen_roles, role)
      if role == 'director' then
        return { content = '{"version":1,"action":"passthrough","intent":"consultation"}', model = req.model }
      end
      return { content = 'done', model = req.model }
    end

    handle = agent.settings()
    -- Turn Prompt Director ON, Evidence Loop ON, Task Graph ON via settings screen
    assert.is_true(handle.trigger('director', 'toggle'))
    assert.is_true(handle.trigger('evidence_loop', 'toggle'))
    assert.is_true(handle.trigger('graph', 'toggle'))

    -- Real execution (skip graph so Prompt Director + Evidence Loop run on this turn)
    local done_info = nil
    c:submit('Explain app.lua', { skip_graph = true, on_done = function(info) done_info = info end })
    assert.is_true(vim.wait(4000, function() return done_info ~= nil and not c:busy() end, 20))
    assert.is_true(vim.tbl_contains(seen_roles, 'director'))
    assert.is_truthy(done_info.evidence_result)

    -- Session serialize / deserialize preserves evidence_loop_enabled & graph_cfg
    local restored = Session.deserialize(c.session:serialize())
    assert.is_true(restored.evidence_loop_enabled)
    assert.is_true(restored.graph_cfg and restored.graph_cfg.enabled)

    -- `/new` carries evidence_loop_enabled & graph_cfg; `/new default` resets them
    assert.is_true(agent.new_session())
    local c_carried = agent.controller()
    assert.is_true(c_carried:evidence_loop_enabled())
    assert.is_true(TaskDirector.graph_config(c_carried).enabled)

    assert.is_true(agent.new_session('default'))
    local c_def = agent.controller()
    assert.is_false(c_def:evidence_loop_enabled())
    assert.is_false(TaskDirector.graph_config(c_def).enabled)

    -- L3 Overlay sets evidence_loop & graph ON; toggling them OFF at L4 surfaces shadow lines in `/config status`
    util.write_file(ws_root .. '/ov_el.json', vim.json.encode({
      evidence_loop = { enabled = true },
      graph = { enabled = true },
    }) .. '\n')
    assert.is_true(agent.config_cmd('load ov_el.json'))
    assert.is_true(c_def:evidence_loop_enabled())
    assert.is_true(TaskDirector.graph_config(c_def).enabled)
    handle.close()
    handle = agent.settings()
    assert.is_true(handle.trigger('evidence_loop', 'toggle'))
    assert.is_true(handle.trigger('graph', 'toggle'))
    local st = Overlay.format_status(c_def)
    assert.is_truthy(st:find('Evidence Loop: disabled', 1, true))
    assert.is_truthy(st:find('Task Graph: disabled', 1, true))
    assert.is_truthy(st:find('evidence_loop.enabled: session=false overrides overlay=true', 1, true))
    assert.is_truthy(st:find('graph.enabled: session=false overrides overlay=true', 1, true))
  end)

  it('works with real buffer keymaps (j/k/<Space>/c/m/d/D/q) and refreshes after model pick', function()
    local c = setup_app()
    local orig_select = vim.ui.select
    local ok_run, run_err = pcall(function()
      vim.ui.select = function(items, _, cb)
        for _, it in ipairs(items) do
          if it.kind == 'model' and it.id == 'claude-opus-5.5' then
            cb(it)
            return
          end
        end
        cb(nil)
      end

      handle = agent.settings()
      -- Cursor starts on Prompt Director (first item) -> press <Space> to toggle ON, then `c` to switch to review
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Space>c', true, false, true), 'mx', false)
      assert.is_true(c:roles().prompt_director.enabled)
      assert.are.equal('review', c:roles().prompt_director.mode)

      -- Press `m` to pick `claude-opus-5.5` for Prompt Director -> settings buffer redraws with the picked model
      vim.api.nvim_feedkeys('m', 'mx', false)
      assert.is_true(vim.wait(2000, function()
        return c:role_target('prompt_director').model == 'claude-opus-5.5'
      end, 10))
      local txt = table.concat(vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false), '\n')
      assert.is_truthy(txt:find('claude-opus-5.5 (Copilot)', 1, true))

      -- Press `d` -> resets Prompt Director toggle/mode ONLY (preserves model override!)
      vim.api.nvim_feedkeys('d', 'mx', false)
      assert.is_false(c:roles().prompt_director.enabled)
      assert.are.equal('auto', c:roles().prompt_director.mode)
      assert.are.equal('claude-opus-5.5', c:role_target('prompt_director').model)

      -- Press `j` -> moves to Final Check; press `<Space>` -> turns on `critic_loop`
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('j<Space>', true, false, true), 'mx', false)
      assert.are.equal('critic_loop', c:roles().final_check)

      -- Press `D` -> resets ALL L4 overrides (including Final Check & Prompt Director model!)
      vim.api.nvim_feedkeys('D', 'mx', false)
      assert.are.equal('off', c:roles().final_check)
      assert.is_nil(c.session.roles and c.session.roles.prompt_director_model)

      -- Press `q` -> closes floating window cleanly
      vim.api.nvim_feedkeys('q', 'mx', false)
      assert.is_false(vim.api.nvim_win_is_valid(handle.win))
    end)
    vim.ui.select = orig_select
    assert.is_true(ok_run, tostring(run_err))
  end)
end)
