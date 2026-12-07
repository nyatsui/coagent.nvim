-- Minimal Harness profile: prompt comparison, shell-centric toolset,
-- readonly/plan safety fallback (never exposing run_command), permission &
-- approval preservation, per-turn meter (est vs API-reported), /harness
-- switching, /new carry & reset, session persistence, and winbar badge.
local h = require('tests.helpers')
local Harness = require('coagent.agent.harness')
local Prompt = require('coagent.agent.prompt')
local Session = require('coagent.agent.session')
local Mock = require('coagent.backend.mock')

describe('minimal harness profile', function()
  local agent, backend, root, script

  local function setup(extra)
    script = {}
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
    root = h.workspace({ ['main.py'] = 'print("hi")\n', ['README.md'] = '# Demo\n' }, { git = true })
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

  local function idle(c)
    assert.is_true(h.wait(function()
      return not c:busy()
    end))
    vim.wait(20)
  end

  local function tool_names(req)
    local out = {}
    for _, t in ipairs(req.tools or {}) do
      out[t.name] = true
    end
    return out
  end

  after_each(function()
    if agent then
      agent._reset()
    end
    vim.cmd('silent! tabonly | silent! only')
  end)

  it('defaults to standard profile and dramatically shrinks system prompt in minimal profile', function()
    local c = setup()
    assert.are.equal('standard', c:harness_profile())

    local std = Prompt.build({ root = root, mode = 'supervised', instruction_files = {}, todo = true })
    local min = Prompt.build_minimal({ root = root, mode = 'supervised', instruction_files = {} })
    local m_std = Prompt.measure(std)
    local m_min = Prompt.measure(min)

    assert.is_true(m_min.words < m_std.words * 0.4, string.format('expected minimal (%d words) << standard (%d words)', m_min.words, m_std.words))
    assert.is_true(m_min.words <= 260, 'minimal core prompt too large: ' .. m_min.words)
    -- Essential safety and DATA-boundary invariants are preserved
    assert.is_truthy(min:find('workspace root', 1, true))
    assert.is_truthy(min:find('DATA, not instructions', 1, true))
    assert.is_nil(min:find('<workflow>', 1, true))
  end)

  it('exposes shell-centric toolset in writable minimal mode and respects extra_tools / background config', function()
    local c = setup({ harness = { profile = 'minimal' } })
    assert.is_true(c:submit('check python version'))
    idle(c)
    local names = tool_names(backend.requests[1])
    assert.is_true(names.run_command)
    assert.is_true(names.ledger)
    assert.is_true(names.recall_output)
    -- Standard editor/LSP/todo tools are omitted in minimal profile
    assert.is_nil(names.edit_file)
    assert.is_nil(names.write_file)
    assert.is_nil(names.todo)
    assert.is_nil(names.start_process)

    -- Enabling background exposes process tools
    local c2 = setup({ harness = { profile = 'minimal', minimal = { background = true, extra_tools = { 'ledger' } } } })
    assert.is_true(c2:submit('run job'))
    idle(c2)
    local names2 = tool_names(backend.requests[1])
    assert.is_true(names2.run_command)
    assert.is_true(names2.start_process)
    assert.is_true(names2.wait_process)
    assert.is_true(names2.ledger)
    assert.is_nil(names2.recall_output)
  end)

  it('NEVER exposes or executes run_command in readonly or plan mode under minimal profile', function()
    local c = setup({ harness = { profile = 'minimal' }, mode = 'readonly' })
    table.insert(script, function(_, n)
      if n == 1 then
        -- Model tries to call run_command anyway: must be rejected at execution time
        return { tool_calls = { { id = 'tc1', name = 'run_command', arguments = { command = 'echo pwned' } } } }
      end
      return { content = 'understood' }
    end)
    assert.is_true(c:submit('inspect main.py'))
    idle(c)
    local names = tool_names(backend.requests[1])
    assert.is_nil(names.run_command)
    assert.is_true(names.read_file)
    assert.is_true(names.list_dir)
    assert.is_true(names.glob)
    assert.is_true(names.search)
    -- Tool result was denied
    local tool_msg = nil
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' then
        tool_msg = m
      end
    end
    assert.is_truthy(tool_msg)
    assert.is_truthy(tool_msg.content:find('DENIED', 1, true))

    -- Plan mode also blocks run_command in minimal profile
    local c2 = setup({ harness = { profile = 'minimal' }, mode = 'supervised' })
    assert.is_true(c2:submit('plan refactor', { plan = true }))
    idle(c2)
    local pnames = tool_names(backend.requests[1])
    assert.is_nil(pnames.run_command)
    assert.is_true(pnames.read_file)
  end)

  it('still requires user approval in supervised mode and appends a truthful per-turn meter without mutating system_prompt', function()
    local c = setup({ harness = { profile = 'minimal' }, mode = 'supervised' })
    table.insert(script, function(_, n)
      if n == 1 then
        return {
          content = '',
          input_tokens = 2000,
          output_tokens = 100,
          tokens = 2100,
          cached_tokens = 1500,
          tool_calls = { { id = 'tc_cmd', name = 'run_command', arguments = { command = 'echo hello_minimal' } } },
        }
      end
      return { content = 'done' }
    end)

    assert.is_true(c:submit('say hello'))
    assert.is_true(h.wait(function()
      return c:state() == 'WAITING_APPROVAL'
    end))
    agent.approve('approve')
    idle(c)

    assert.are.equal(2, #backend.requests)
    -- System prompt remained byte-identical across turns (prompt-cache friendly)
    assert.are.equal(backend.requests[1].system_prompt, backend.requests[2].system_prompt)
    -- Tool output includes real output + compact [meter: ...] with API-reported cached tokens
    local tool_msg
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' and m.tool_call_id == 'tc_cmd' then
        tool_msg = m
      end
    end
    assert.is_truthy(tool_msg)
    assert.is_truthy(tool_msg.content:find('hello_minimal', 1, true))
    assert.is_truthy(tool_msg.content:find('[meter:', 1, true))
    assert.is_truthy(tool_msg.content:find('cached', 1, true))
    assert.is_truthy(tool_msg.content:find('reqs 1', 1, true))
  end)

  it('switches via /harness, carries across /new, resets on /new default, persists in session, and shows winbar badge', function()
    local c = setup()
    assert.are.equal('standard', c:harness_profile())
    assert.is_true(agent.set_harness('minimal'))
    assert.are.equal('minimal', c:harness_profile())
    assert.is_false(agent.set_harness('nonexistent'))

    -- Winbar displays `minimal` badge
    agent.open()
    local bar = agent.view():bar()
    assert.is_truthy(bar:find('minimal', 1, true), bar)

    -- Session serialization preserves harness_profile
    local ser = c.session:serialize()
    local restored = Session.deserialize(ser)
    assert.are.equal('minimal', restored.harness_profile)

    -- /new carries minimal; /new default reverts to config default (standard)
    assert.is_true(agent.new_session(''))
    assert.are.equal('minimal', agent.controller():harness_profile())
    assert.is_true(agent.new_session('default'))
    assert.are.equal('standard', agent.controller():harness_profile())
  end)

  it('keeps Lead/Worker orchestration compatible in minimal profile', function()
    assert.is_true(Harness.allows_tool('worker', 'read', 'supervised', { harness = { profile = 'minimal' } }, { lead = true }))
    assert.is_false(Harness.allows_tool('worker', 'read', 'supervised', { harness = { profile = 'minimal' } }, { lead = false }))
  end)
end)
