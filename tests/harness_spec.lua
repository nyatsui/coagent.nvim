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

  it('provides a compact preset with file/git tools + concise prompt while omitting LSP, background, experiments, todo, and delegate', function()
    local c_std = setup({ harness = { profile = 'standard' } })
    assert.is_true(c_std:submit('inspect'))
    idle(c_std)
    local std_req = backend.requests[1]
    local std_size = #(std_req.system_prompt or '') + #vim.json.encode(std_req.tools or {})

    local c_cmp = setup({ harness = { profile = 'compact' } })
    assert.is_true(c_cmp:submit('inspect'))
    idle(c_cmp)
    local cmp_req = backend.requests[1]
    local cmp_size = #(cmp_req.system_prompt or '') + #vim.json.encode(cmp_req.tools or {})
    local names = tool_names(cmp_req)

    -- Keeps file editing (diff/hunk review), search, shell, ledger, recall_output
    assert.is_true(names.read_file)
    assert.is_true(names.edit_file)
    assert.is_true(names.write_file)
    assert.is_true(names.run_command)
    assert.is_true(names.ledger)
    assert.is_true(names.recall_output)
    -- Omits heavy optional groups
    assert.is_nil(names.lsp_definition)
    assert.is_nil(names.lsp_rename)
    assert.is_nil(names.start_process)
    assert.is_nil(names.experiments)
    assert.is_nil(names.todo)
    assert.is_nil(names.delegate)
    -- Combined prompt + schema payload is less than half of standard
    assert.is_true(cmp_size < std_size * 0.5, string.format('compact (%d) should be <50%% of standard (%d)', cmp_size, std_size))
  end)

  it('supports granular feature toggles via config, /harness +/-<feature>, session persistence, /new carry, and winbar indicator', function()
    -- Config overrides on top of minimal: add fs + lsp
    local c = setup({
      harness = {
        profile = 'minimal',
        features = { fs = true, lsp = true },
      },
    })
    assert.is_true(c:submit('check'))
    idle(c)
    local names = tool_names(backend.requests[1])
    assert.is_true(names.edit_file)
    assert.is_true(names.lsp_definition)
    assert.is_nil(names.start_process)
    assert.is_nil(names.todo)

    -- Session toggles via /harness
    local c2 = setup({ harness = { profile = 'standard' } })
    assert.is_true(agent.set_harness('-lsp -background -todo -delegate'))
    assert.is_true(agent.set_harness('prompt_style compact'))
    assert.is_false(agent.set_harness('+no_such_feature'))

    assert.is_true(c2:submit('check again'))
    idle(c2)
    local names2 = tool_names(backend.requests[1])
    assert.is_true(names2.edit_file)
    assert.is_true(names2.run_command)
    assert.is_nil(names2.lsp_definition)
    assert.is_nil(names2.start_process)
    assert.is_nil(names2.todo)
    assert.is_nil(names2.delegate)
    assert.is_nil(backend.requests[1].system_prompt:find('<workflow>', 1, true))

    -- Winbar indicates customized standard (`standard*`) and compact
    agent.open()
    assert.is_truthy(agent.view():bar():find('standard*', 1, true))

    -- /harness status prints overhead comparison without errors
    assert.is_true(agent.set_harness(''))

    -- Session serialization preserves harness_features
    local ser = c2.session:serialize()
    local restored = Session.deserialize(ser)
    assert.is_false(restored.harness_features.lsp)
    assert.are.equal('compact', restored.harness_features.prompt_style)

    -- /new carries feature overrides; /new default clears them
    assert.is_true(agent.new_session(''))
    assert.is_false(agent.controller():harness_features().lsp)
    assert.is_true(agent.new_session('default'))
    assert.is_true(agent.controller():harness_features().lsp)
  end)

  it('guides delete_file/stop_process in compact prompts, omits direct tool hints for hands-off Lead, and injects mid-session harness update notes', function()
    -- Compact prompt includes delete_file and stop_process guidance when enabled, and omits them for hands-off Lead
    local p_worker = Prompt.build_minimal({
      root = root,
      mode = 'judge',
      instruction_files = {},
      features = { fs = true, background = true },
    })
    assert.is_truthy(p_worker:find('delete_file (not rm)', 1, true))
    assert.is_truthy(p_worker:find('stop_process (not &, nohup, kill, or pkill', 1, true))
    assert.is_truthy(p_worker:find('Avoid redundant environment checks', 1, true))

    local p_lead = Prompt.build_minimal({
      root = root,
      mode = 'judge',
      instruction_files = {},
      lead = true,
      lead_hands = false,
      features = { fs = true, background = true },
    })
    assert.is_nil(p_lead:find('delete_file (not rm)', 1, true))
    assert.is_nil(p_lead:find('start_process, wait_process', 1, true))

    -- Mid-session `/harness +background` injects a single `[Harness updated ...]` note into session.messages
    -- and offers `start_process` immediately on the next request
    local c = setup({ harness = { profile = 'compact' }, mode = 'supervised' })
    assert.is_true(c:submit('initial question'))
    idle(c)
    assert.is_nil(tool_names(backend.requests[1]).start_process)

    assert.is_true(agent.set_harness('+background'))
    -- Running a second toggle updates the trailing injected note rather than duplicating it
    assert.is_true(agent.set_harness('+experiments'))
    local harness_notes = 0
    for _, m in ipairs(c.session.messages) do
      if m.role == 'user' and m.injected and (m.content or ''):find('^%[Harness updated') then
        harness_notes = harness_notes + 1
        assert.is_truthy(m.content:find('start_process', 1, true))
      end
    end
    assert.are.equal(1, harness_notes)

    assert.is_true(c:submit('now start training'))
    idle(c)
    assert.is_true(tool_names(backend.requests[2]).start_process)
  end)

  it('appends delete_file / stop_process hints when rm or kill commands are denied', function()
    local c = setup({ harness = { profile = 'compact', features = { background = true } }, mode = 'supervised' })
    table.insert(script, function(_, n)
      if n == 1 then
        return { tool_calls = { { id = 'tc_rm', name = 'run_command', arguments = { command = 'rm tmp.txt' } } } }
      elseif n == 2 then
        return { tool_calls = { { id = 'tc_kill', name = 'run_command', arguments = { command = 'pkill python' } } } }
      end
      return { content = 'switched to built-in tools' }
    end)

    c.events:on('approval_request', function(item)
      vim.schedule(function()
        c:approve(item.id, { action = 'deny', reason = 'use built-in tools' })
      end)
    end)

    assert.is_true(c:submit('clean up'))
    idle(c)

    local rm_msg, kill_msg
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' and m.tool_call_id == 'tc_rm' then
        rm_msg = m.content
      elseif m.role == 'tool' and m.tool_call_id == 'tc_kill' then
        kill_msg = m.content
      end
    end
    assert.is_truthy(rm_msg and rm_msg:find('delete_file', 1, true), tostring(rm_msg))
    assert.is_truthy(kill_msg and kill_msg:find('stop_process', 1, true), tostring(kill_msg))
  end)

  it('clears stale feature overrides on /harness <preset>, adapts run_command/prompts when background is off, and keeps harness state out of ledger prompts', function()
    local Worker = require('coagent.agent.worker')
    local Ledger = require('coagent.agent.ledger')

    -- 1. Preset switch after `-background` + `/new` cleanly restores `background = true` in `standard`
    local c = setup({ harness = { profile = 'standard' }, mode = 'supervised' })
    assert.is_true(agent.set_harness('-background'))
    assert.is_false(c:harness_features().background)
    assert.is_true(agent.new_session(''))
    assert.is_false(agent.controller():harness_features().background)
    assert.is_true(agent.set_harness('standard'))
    assert.is_true(agent.controller():harness_features().background)

    -- 2. In `compact` (background = false), run_command schema does NOT tell model to call start_process
    local c2 = setup({ harness = { profile = 'compact' }, mode = 'supervised' })
    table.insert(script, function(_, n)
      if n == 1 then
        -- Even if a model hallucinates start_process, denial guides it cleanly to run_command / +background
        return { tool_calls = { { id = 'tc_bg', name = 'start_process', arguments = { command = 'echo hi' } } } }
      end
      return { content = 'ok' }
    end)
    assert.is_true(c2:submit('run task'))
    idle(c2)

    local run_schema
    for _, s in ipairs(backend.requests[1].tools or {}) do
      if s.name == 'run_command' then
        run_schema = s
      end
    end
    assert.is_truthy(run_schema)
    assert.is_nil(run_schema.description:find('use start_process', 1, true), run_schema.description)
    assert.is_truthy(run_schema.description:find('/harness +background', 1, true), run_schema.description)

    local deny_msg
    for _, m in ipairs(c2.session.messages) do
      if m.role == 'tool' and m.tool_call_id == 'tc_bg' then
        deny_msg = m.content
      end
    end
    assert.is_truthy(deny_msg and deny_msg:find('Use run_command instead', 1, true), tostring(deny_msg))
    assert.is_truthy(deny_msg and deny_msg:find('/harness +background', 1, true), tostring(deny_msg))

    -- 3. Prompt.build (full style) and Worker.worker_role omit start_process/stop_process when background = false
    local p_no_bg = Prompt.build({ root = root, mode = 'judge', instruction_files = {}, features = { background = false } })
    assert.is_nil(p_no_bg:find('start_process', 1, true))
    assert.is_nil(p_no_bg:find('stop_process', 1, true))
    local w_no_bg = Worker.worker_role({ background = false, fs = true })
    assert.is_nil(w_no_bg:find('stop_process', 1, true))

    -- 4. Ledger prompts explicitly forbid recording transient harness/tool-availability states
    assert.is_truthy(Ledger.UPDATE_PROMPT:find('tool-availability states', 1, true))
    assert.is_truthy(Ledger.CAPTURE_PROMPT:find('tool-availability states', 1, true))
  end)
end)
