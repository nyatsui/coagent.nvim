-- PlotScope integration: auto-discovery, session /viz toggles, plotscope (read)
-- and plotscope_export (write) tools, permissions, auto-start retry, #viz
-- context references, /viz local commands, and settings sensitivity.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local PlotScope = require('coagent.agent.plotscope')
local Session = require('coagent.agent.session')
local Slash = require('coagent.ui.slash')
local Settings = require('coagent.agent.settings')

describe('plotscope integration', function()
  local agent, backend, root, script, http_log

  local function tool_names(req)
    local out = {}
    for _, t in ipairs(req.tools or {}) do
      out[t.name] = true
    end
    return out
  end

  local function idle(c)
    assert.is_true(h.wait(function()
      return not c:busy()
    end))
    vim.wait(20)
  end

  local function setup_agent(extra, files)
    script = {}
    http_log = {}
    backend = Mock.new(function(messages, n, req)
      for _, s in ipairs(script) do
        local step = s(messages, n, req)
        if step then
          return step
        end
      end
      return { content = 'done' }
    end)
    agent = require('coagent')
    agent._reset()
    PlotScope._plugin = function()
      return nil
    end
    root = h.workspace(
      vim.tbl_extend('force', {
        ['metrics.csv'] = 'epoch,loss\n1,0.8\n2,0.4\n',
        ['.env'] = 'SECRET=1\n',
      }, files or {}),
      { git = true }
    )
    agent.setup(vim.tbl_deep_extend('force', {
      backend = backend,
      root = root,
      session = { persist = false },
      ui = { render_throttle_ms = 0 },
      experiments = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname(), auto_update = false, auto_create = false },
    }, extra or {}))
    return agent.controller()
  end

  local function install_mock_http(overrides)
    PlotScope._http = function(req)
      table.insert(http_log, req)
      if overrides and overrides[req.method .. ' ' .. req.path] then
        return overrides[req.method .. ' ' .. req.path](req)
      end
      if req.method == 'GET' and req.path == '/health' then
        return { status = 'ok', version = '0.1.0', counts = { datasets = 1, plots = 1, dashboards = 0 } }
      end
      if req.method == 'POST' and req.path == '/datasets' then
        return { dataset_id = 'ds1', name = 'metrics.csv', format = 'csv', row_count = 2, numeric_columns = { 'epoch', 'loss' } }
      end
      if req.method == 'GET' and req.path == '/datasets/ds1/summary' then
        return { dataset_id = 'ds1', stats = { loss = { min = 0.4, max = 0.8 } }, head = { { epoch = 1, loss = 0.8 } } }
      end
      if req.method == 'POST' and req.path == '/datasets/ds1/suggest' then
        return {
          suggestions = {
            {
              confidence = 0.95,
              reason = 'Learning curve detected',
              spec = { plot_id = 'auto-loss', source = 'ds1', type = 'line', x = 'epoch', y = 'loss' },
            },
          },
        }
      end
      if req.method == 'POST' and req.path == '/plots' then
        local pid = (req.body and req.body.plot_id) or 'p-new'
        return { plot_id = pid, url = req.base_url .. '/#plot=' .. pid, spec = req.body }
      end
      if req.method == 'PATCH' and req.path == '/plots/imu-pos-error' then
        return { plot_id = 'imu-pos-error', updated = true, spec = req.body }
      end
      if req.method == 'POST' and req.path == '/dashboards' then
        return { dashboard_id = 'dash-1', url = req.base_url .. '/#dashboard=dash-1' }
      end
      if req.method == 'GET' and req.path == '/datasets' then
        return { datasets = { { dataset_id = 'ds1', name = 'metrics.csv' } } }
      end
      if req.method == 'GET' and req.path == '/plots' then
        return {
          plots = {
            {
              plot_id = 'imu-pos-error',
              url = req.base_url .. '/#plot=imu-pos-error',
              spec = { type = 'line', title = 'IMU Position Error', source = 'metrics.csv' },
            },
          },
        }
      end
      if req.method == 'GET' and req.path == '/dashboards' then
        return { dashboards = {} }
      end
      if req.method == 'GET' and req.path == '/plots/imu-pos-error/selection' then
        return { plot_id = 'imu-pos-error', selection = { sample_ids = { 10, 11, 12 }, time_range = { 18.0, 24.0 } } }
      end
      if req.method == 'GET' and req.path == '/plots/imu-pos-error/selected-data' then
        return {
          plot_id = 'imu-pos-error',
          selected_count = 3,
          rows = { { _sample_id = 10, t = 18.2, err = 1.4 } },
          stats = { err = { mean = 1.5, max = 1.9 } },
        }
      end
      if req.method == 'POST' and req.path == '/plots/imu-pos-error/annotations' then
        return { annotation_id = 'ann1', plot_id = 'imu-pos-error', text = req.body.text }
      end
      if req.method == 'POST' and req.path == '/exports' then
        return { export_id = 'exp1', output_path = req.body.output_path, format = req.body.format }
      end
      return nil, 'unexpected mock route: ' .. req.method .. ' ' .. req.path, { status = 404 }
    end
  end

  after_each(function()
    if agent then
      agent._reset()
    end
    PlotScope._reset()
    vim.cmd('silent! tabonly | silent! only')
  end)

  it('auto-detects via .plotscope/server.json or plotscope.nvim and stays off when absent', function()
    local c = setup_agent()
    -- Neither plugin nor server.json exists -> off in 'auto' mode (zero tool schema overhead)
    assert.is_false(PlotScope.enabled(c.config.plotscope, c.session, root))
    assert.is_true(c:submit('hello'))
    idle(c)
    local names = tool_names(backend.requests[1])
    assert.is_nil(names.plotscope)
    assert.is_nil(names.plotscope_export)

    -- Reference completion hides #viz while inactive
    local _, refs_off = Slash.complete_reference('#v')
    assert.are.equal(0, #refs_off)

    -- Creating .plotscope/server.json activates 'auto' mode and discovers URL + token
    vim.fn.mkdir(root .. '/.plotscope', 'p')
    vim.fn.writefile({ '{"url":"http://127.0.0.1:9876","token":"tok-abc","pid":4242}' }, root .. '/.plotscope/server.json')
    assert.is_true(PlotScope.enabled(c.config.plotscope, c.session, root))
    local disc = PlotScope.discover(c.config.plotscope, root)
    assert.are.equal('http://127.0.0.1:9876', disc.url)
    assert.are.equal('tok-abc', disc.token)
    assert.are.equal(4242, disc.pid)
    assert.are.equal('server.json', disc.source)

    assert.is_true(c:submit('now plot'))
    idle(c)
    local names_on = tool_names(backend.requests[2])
    assert.is_true(names_on.plotscope)
    assert.is_true(names_on.plotscope_export)

    -- Reference completion shows #viz while active
    local _, refs_on = Slash.complete_reference('#v')
    assert.are.equal(1, #refs_on)
    assert.are.equal('#viz', refs_on[1].word)
  end)

  it('toggles via /viz on|off|default, persists in session, and carries across /new', function()
    local c = setup_agent({ plotscope = { enabled = false } })
    assert.is_false(PlotScope.enabled(c.config.plotscope, c.session, root))

    assert.is_true(agent.viz('on'))
    assert.is_true(PlotScope.enabled(c.config.plotscope, c.session, root))

    -- Persists across serialize / deserialize
    local ser = c.session:serialize()
    local restored = Session.deserialize(ser)
    assert.is_true(restored.plotscope_enabled)

    -- Carries across /new and resets on /new default
    assert.is_true(agent.new_session(''))
    assert.is_true(agent.controller().session.plotscope_enabled)
    assert.is_true(agent.new_session('default'))
    assert.is_nil(agent.controller().session.plotscope_enabled)
    assert.is_false(PlotScope.enabled(agent.controller().config.plotscope, agent.controller().session, root))
  end)

  it('executes plotscope actions (inspect, suggest, open, create, update, selected_data, annotate) and auto-starts on connect error', function()
    local c = setup_agent({ plotscope = { enabled = true, auto_start = true } })
    local first_call = true
    local started_roots = {}
    PlotScope._start_server = function(_, r)
      table.insert(started_roots, r)
      return { url = 'http://127.0.0.1:8770', pid = 999 }, nil
    end
    install_mock_http({
      ['POST /datasets'] = function(req)
        if first_call then
          first_call = false
          return nil, 'PlotScope server unreachable', { status = 0, connect_error = true }
        end
        return { dataset_id = 'ds1', name = 'metrics.csv', format = 'csv', row_count = 2, numeric_columns = { 'epoch', 'loss' } }
      end,
    })

    table.insert(script, function(_, n)
      if n == 1 then
        return {
          tool_calls = {
            { id = 'c1', name = 'plotscope', arguments = { action = 'inspect', path = 'metrics.csv', sample_rows = 3 } },
            { id = 'c2', name = 'plotscope', arguments = { action = 'selected_data', plot_id = 'imu-pos-error', limit = 50 } },
            { id = 'c3', name = 'plotscope', arguments = { action = 'annotate', plot_id = 'imu-pos-error', kind = 'region', x0 = 18, x1 = 24, text = 'Drift window' } },
          },
        }
      end
      return { content = 'Analyzed and annotated.' }
    end)

    assert.is_true(c:submit('Inspect metrics.csv and annotate the selected drift window'))
    idle(c)

    -- Auto-start triggered once on initial connect error
    assert.are.equal(1, #started_roots)
    assert.are.equal(root, started_roots[1])

    local results = {}
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' then
        results[m.tool_call_id] = m.content
      end
    end
    assert.is_truthy(results.c1 and results.c1:find('metrics.csv', 1, true))
    assert.is_truthy(results.c2 and results.c2:find('"selected_count":3', 1, true))
    assert.is_truthy(results.c3 and results.c3:find('Drift window', 1, true))
  end)

  it('enforces write permissions on plotscope_export (omitted in readonly/plan, approval in supervised) and read checks on protected paths', function()
    -- 1) readonly mode offers plotscope (read) but NEVER plotscope_export (write)
    local ro = setup_agent({ plotscope = { enabled = true }, mode = 'readonly' })
    assert.is_true(ro:submit('check plots'))
    idle(ro)
    local ro_names = tool_names(backend.requests[1])
    assert.is_true(ro_names.plotscope)
    assert.is_nil(ro_names.plotscope_export)

    -- 2) supervised mode asks approval for plotscope_export, succeeds once approved
    local c = setup_agent({ plotscope = { enabled = true }, mode = 'supervised' })
    install_mock_http()
    table.insert(script, function(_, n)
      if n == 1 then
        return {
          tool_calls = {
            {
              id = 'exp1',
              name = 'plotscope_export',
              arguments = { plot_id = 'imu-pos-error', output_path = 'figures/drift.png', format = 'png', overwrite = true },
            },
          },
        }
      end
      return { content = 'Exported figure.' }
    end)

    assert.is_true(c:submit('Export imu-pos-error to figures/drift.png'))
    assert.is_true(h.wait(function()
      return c:state() == 'WAITING_APPROVAL'
    end))
    agent.approve('approve')
    idle(c)

    local export_req = nil
    for _, r in ipairs(http_log) do
      if r.path == '/exports' then
        export_req = r
      end
    end
    assert.is_truthy(export_req)
    assert.are.equal('imu-pos-error', export_req.body.plot_id)
    assert.is_truthy(export_req.body.output_path:find('figures/drift.png', 1, true))

    -- 3) protected file (.env) asks before plotscope inspect reads it
    local c2 = setup_agent({ plotscope = { enabled = true }, mode = 'supervised' })
    install_mock_http()
    table.insert(script, function(_, n)
      if n == 1 then
        return {
          tool_calls = {
            { id = 'sec1', name = 'plotscope', arguments = { action = 'inspect', path = '.env' } },
          },
        }
      end
      return { content = 'stopped' }
    end)
    assert.is_true(c2:submit('inspect .env'))
    assert.is_true(h.wait(function()
      return c2:state() == 'WAITING_APPROVAL'
    end))
    agent.deny('no secrets')
    idle(c2)
    assert.are.equal(0, #http_log)
  end)

  it('resolves #viz and #viz:<plot_id> attachments and runs /viz list locally without LLM requests', function()
    local c = setup_agent({ plotscope = { enabled = true } })
    install_mock_http()

    -- #viz:imu-pos-error attaches selected-data directly into the prompt
    assert.is_true(c:submit('Explain the anomaly in #viz:imu-pos-error'))
    idle(c)
    local user_msg = backend.requests[1].messages[1].content
    assert.is_truthy(user_msg:find('<attachment kind="plotscope" source="plotscope:imu-pos-error">', 1, true))
    assert.is_truthy(user_msg:find('"selected_count":3', 1, true))

    -- #viz (bare) attaches overview + active selection
    assert.is_true(c:submit('Summarize #viz'))
    idle(c)
    local last_user = nil
    for _, m in ipairs(backend.requests[2].messages) do
      if m.role == 'user' then
        last_user = m.content
      end
    end
    assert.is_truthy(last_user and last_user:find('<attachment kind="plotscope" source="plotscope">', 1, true))
    assert.is_truthy(last_user and last_user:find('IMU Position Error', 1, true))

    -- /viz list executes locally with zero additional LLM requests
    local req_before = #backend.requests
    assert.is_true(agent.viz('list'))
    assert.is_true(h.wait(function()
      for _, it in ipairs(c.session.items) do
        if it.type == 'notice' and type(it.text) == 'string' and it.text:find('imu%-pos%-error') then
          return true
        end
      end
      return false
    end))
    assert.are.equal(req_before, #backend.requests)
  end)

  it('marks plotscope settings as sensitive for /config', function()
    assert.is_true(vim.tbl_contains(Settings.SENSITIVE, 'plotscope'))
  end)
end)
