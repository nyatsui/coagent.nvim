-- Big-picture critic & autonomous supervisor (roles.supervisor, /supervise).
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')
local Roles = require('coagent.agent.roles')
local FinalCheck = require('coagent.agent.final_check')
local Supervisor = require('coagent.agent.supervisor')
local ReviewGate = require('coagent.agent.review_gate')
local Judge = require('coagent.agent.judge')

local function build(root, handler, cfg)
  local backend = Mock.new(handler)
  local c = agent.build({
    config = h.config(root, vim.tbl_deep_extend('force', {
      experiments = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname() },
      usage = { dir = vim.fn.tempname() },
    }, cfg or {})),
    backend = backend,
  })
  local r = { c = c, backend = backend, approvals = 0 }
  c.events:on('done', function(s)
    r.done = s
  end)
  c.events:on('approval_request', function(item)
    r.approvals = r.approvals + 1
    vim.schedule(function()
      c:approve(item.id, { action = 'approve' })
    end)
  end)
  return r
end

local function run(r, text, opts)
  r.done = nil
  local ok, err = r.c:submit(text, opts)
  assert(ok, err)
  h.wait(function()
    return r.done ~= nil
  end, 15000)
  assert(r.done, 'not done; state=' .. r.c:state())
  return r.done
end

local function by_role(r, role)
  return vim.tbl_filter(function(q)
    return q.role == role
  end, r.backend.requests)
end

local function notices(r)
  local out = {}
  for _, i in ipairs(r.c.session.items) do
    if i.type == 'notice' then
      table.insert(out, i.text or '')
    end
  end
  return table.concat(out, '\n')
end

local function seed_ledger(c, goals_body, status_body)
  c.ledger:ensure()
  c.ledger:update_sections('goals', { ['Main objective'] = goals_body })
  c.ledger:update_sections('status', { ['Current status'] = status_body })
end

describe('supervisor settings and parsers', function()
  it('resolves boolean and table config plus model fallback chain', function()
    -- default: off, no model
    local r = Roles.resolve({ roles = {} }, {}, 'cheap')
    assert.is_false(r.supervisor)
    assert.is_nil(r.supervisor_model)
    assert.is_truthy(Supervisor.problem(r):find('no supervisor model', 1, true))

    -- falls back to critic_model automatically
    r = Roles.resolve({ roles = { supervisor = true, critic_model = 'opus-5.5', lead_model = 'gpt-6.1' } }, {}, 'luna')
    assert.is_true(r.supervisor)
    assert.are.equal('opus-5.5', r.supervisor_model)
    assert.is_nil(Supervisor.problem(r))

    -- explicit supervisor_model wins over critic_model
    r = Roles.resolve({ roles = { supervisor = { enabled = true, max_rounds = 7 }, supervisor_model = 'sup-model', critic_model = 'opus-5.5' } }, {}, 'luna')
    assert.is_true(r.supervisor)
    assert.are.equal('sup-model', r.supervisor_model)
    assert.are.equal(7, r.supervisor_opts.max_rounds)

    -- session boolean toggle preserves config table options
    r = Roles.resolve({ roles = { supervisor = { enabled = true, max_rounds = 9 }, critic_model = 'opus-5.5' } }, { roles = { supervisor = false } }, 'luna')
    assert.is_false(r.supervisor)
    assert.are.equal(9, r.supervisor_opts.max_rounds)
  end)

  it('parses DONE, CONTINUE, NEED_USER, and strict judge JSON', function()
    local v, d = Supervisor.parse('DONE: all checks pass')
    assert.are.equal('done', v)
    assert.are.equal('all checks pass', d)

    v, d = Supervisor.parse('**CONTINUE**: run the evaluation script and compare metrics')
    assert.are.equal('continue', v)
    assert.are.equal('run the evaluation script and compare metrics', d)

    v, d = Supervisor.parse('NEED_USER: choose between approach A and B')
    assert.are.equal('need_user', v)
    assert.are.equal('choose between approach A and B', d)

    assert.is_nil(Supervisor.parse('CONTINUE:'))
    assert.is_nil(Supervisor.parse('Maybe we should think about it.'))

    local jv = Supervisor.parse_judge('{"decision":"allow","risk":"low","reason":"safe eval script"}')
    assert.are.equal('allow', jv.decision)
    assert.are.equal('low', jv.risk)

    -- high risk is forced to block even if model returned allow
    local jv_hi = Supervisor.parse_judge('{"decision":"allow","risk":"high","reason":"risky"}')
    assert.are.equal('block', jv_hi.decision)
    assert.is_truthy(jv_hi.reason:find('high risk', 1, true))

    assert.is_nil(Supervisor.parse_judge('not json'))
  end)
end)

describe('big-picture critic upgrade', function()
  local root

  before_each(function()
    root = h.workspace({ ['src/train.py'] = 'print("ok")\n' })
  end)

  it('passes ledger goals/status and overall session request to critic and skips dialogue while catching short premature stops via unified review_gate', function()
    local builder_turn = 0
    local gate_turn = 0
    local r = build(root, function(_, _, req)
      if req.role == 'review_gate' then
        gate_turn = gate_turn + 1
        if gate_turn == 1 then
          return { content = '{"decision":"skip","category":"dialogue","reason":"user is just sharing context"}' }
        end
        return { content = '{"decision":"review","category":"premature_stop","reason":"clear execution request stopped early"}' }
      elseif req.role == 'critic' then
        return { content = '1. You only inspected src/train.py and stopped early; implement the validation split required by the project goal.' }
      elseif req.role ~= 'builder' then
        return { content = '{}' }
      end
      builder_turn = builder_turn + 1
      if builder_turn == 1 then
        return { content = string.rep('Noted, happy to discuss the architecture in detail. ', 12) } -- even a long dialogue skips!
      elseif builder_turn == 2 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'src/train.py' } } } }
      elseif builder_turn == 3 then
        -- Short premature stop: still reviewed by critic via review_gate!
        return { content = 'I read src/train.py. Should I continue?' }
      end
      return { content = 'Completed the follow-up.' }
    end, {
      ledger = { auto_update = false },
      roles = { final_check = 'critic', critic_model = 'opus-5.5', review_gate = { mode = 'auto', model = 'cheap-gate' } },
    })

    seed_ledger(r.c, 'Reach 90% validation accuracy with a proper train/val split.', 'Still missing train/val split.')
    r.c.ledger:update_sections('methods', {
      ['Data loading'] = 'Stream binary HDF5 shards from datasets/raw with 4 workers.',
      Evaluation = 'Always call eval_utils.run_eval() on the held-out validation split.',
      Visualization = 'Reuse plot_utils.render_report() for matplotlib trajectory plots.',
    })

    -- Turn 1: long pure dialogue -> review_gate skips critic (0 Opus calls!)
    local d1 = run(r, 'let us discuss this goal')
    assert.are.equal(0, #by_role(r, 'critic'))
    assert.is_truthy(d1.final_check:find('skipped (dialogue)', 1, true))
    assert.are.equal('cheap-gate', by_role(r, 'review_gate')[1].model)

    -- Turn 2: short premature stop -> review_gate triggers critic with ledger + selective methods!
    local d = run(r, 'go ahead and implement the evaluation validation split and matplotlib plot')
    assert.are.equal('COMPLETED', d.state)
    local critics = by_role(r, 'critic')
    assert.are.equal(1, #critics)
    local brief = critics[1].messages[1].content
    assert.is_truthy(brief:find('Project goals & status', 1, true))
    assert.is_truthy(brief:find('Reach 90% validation accuracy', 1, true))
    assert.is_truthy(brief:find('## Relevant methods', 1, true))
    assert.is_truthy(brief:find('eval_utils.run_eval', 1, true))
    assert.is_truthy(brief:find('plot_utils.render_report', 1, true))
    -- Unrelated Data loading section is omitted (only listed in the 1-line index)
    assert.is_nil(brief:find('HDF5 shards', 1, true))
    assert.is_truthy(brief:find('Other methods sections', 1, true))
    assert.is_truthy(brief:find('Data loading', 1, true))
    -- Completely unrelated query injects zero methods sections
    local FinalCheck = require('coagent.agent.final_check')
    local unrelated_ctx = FinalCheck.ledger_goal_context(r.c, 4000, 'fix typo in README badge')
    assert.is_nil(unrelated_ctx:find('## Relevant methods', 1, true))
    assert.is_truthy(brief:find('Overall session request', 1, true))
    assert.is_truthy(brief:find('let us discuss this goal', 1, true))
    assert.is_truthy(critics[1].system_prompt:find('Goal alignment', 1, true))
    assert.is_truthy(critics[1].system_prompt:find('consultations', 1, true))
  end)
end)

describe('unified review_gate shared by critic and supervisor', function()
  local root

  before_each(function()
    root = h.workspace({ ['src/app.py'] = 'x = 1\n' })
  end)

  it('skips BOTH critic and supervisor with ONE cheap gate call on dialogue and ambiguous clarification (regardless of length)', function()
    local r = build(root, function(_, _, req)
      if req.role == 'review_gate' then
        return { content = '{"decision":"skip","category":"clarify","reason":"goal is ambiguous and agent asks user to choose"}' }
      elseif req.role == 'critic' or req.role == 'supervisor' then
        error('critic/supervisor must not run when review_gate returns skip')
      end
      return { content = string.rep('Before editing, could you clarify whether we should optimize latency or accuracy? ', 10) }
    end, {
      judge = { model = 'cheap-luna' },
      roles = {
        preset = 'lead',
        lead_model = 'gpt-6.1',
        worker_model = 'cheap-luna',
        final_check = 'critic',
        critic_model = 'opus-5.5',
        supervisor = true,
        review_gate = { mode = 'auto' },
      },
    })

    local d = run(r, 'improve the model')
    assert.are.equal('COMPLETED', d.state)
    -- Only 1 cheap review_gate call shared by both critic & supervisor; 0 Opus calls!
    local gates = by_role(r, 'review_gate')
    assert.are.equal(1, #gates)
    assert.are.equal('cheap-luna', gates[1].model)
    assert.are.equal(0, #by_role(r, 'critic'))
    assert.are.equal(0, #by_role(r, 'supervisor'))
    assert.is_truthy(d.final_check:find('skipped (clarify)', 1, true))
  end)

  it('triggers BOTH critic and supervisor with ONE shared gate call even on a very short premature stop', function()
    local b_step = 0
    local r = build(root, function(_, _, req)
      if req.role == 'review_gate' then
        return { content = '{"decision":"review","category":"premature_stop","reason":"unambiguous task stopped prematurely"}' }
      elseif req.role == 'critic' then
        return { content = 'LGTM' }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: checked' }
      end
      b_step = b_step + 1
      return { content = 'Ready. Proceed?' } -- 15 chars, 0 tool calls, 0 edits -> still triggers!
    end, {
      roles = {
        final_check = 'critic',
        critic_model = 'opus-5.5',
        supervisor = true,
        review_gate = { mode = 'auto', model = 'cheap-luna' },
      },
    })

    local d = run(r, 'implement feature X now')
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal(1, #by_role(r, 'review_gate'))
    assert.are.equal(1, #by_role(r, 'critic'))
    assert.are.equal(1, #by_role(r, 'supervisor'))
  end)

  it('bypasses review_gate (0 extra calls) when files were edited, and supports edits_only mode', function()
    -- 1. With edits in mode = 'auto': 0 review_gate calls
    local b_step = 0
    local r_edit = build(root, function(_, _, req)
      if req.role == 'review_gate' then
        error('review_gate should not be called when files were edited')
      elseif req.role == 'critic' then
        return { content = 'LGTM' }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: ok' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'src/app.py', old_string = 'x = 1', new_string = 'x = 2' } } } }
      end
      return { content = 'Done.' }
    end, {
      roles = { final_check = 'critic', critic_model = 'opus-5.5', supervisor = true, review_gate = { mode = 'auto' } },
    })
    run(r_edit, 'change x')
    assert.are.equal(0, #by_role(r_edit, 'review_gate'))
    assert.are.equal(1, #by_role(r_edit, 'critic'))
    assert.are.equal(1, #by_role(r_edit, 'supervisor'))

    -- 2. mode = 'edits_only' with no edits: skips both with 0 gate calls
    local r_eo = build(root, function(_, _, req)
      if req.role == 'review_gate' or req.role == 'critic' or req.role == 'supervisor' then
        error('should skip without calling review_gate/critic/supervisor')
      end
      return { content = string.rep('Detailed explanation. ', 30) }
    end, {
      roles = { final_check = 'critic', critic_model = 'opus-5.5', supervisor = true, review_gate = { mode = 'edits_only' } },
    })
    run(r_eo, 'explain how it works')
    assert.are.equal(0, #by_role(r_eo, 'review_gate'))
    assert.are.equal(0, #by_role(r_eo, 'critic'))
    assert.are.equal(0, #by_role(r_eo, 'supervisor'))

    -- 3. ReviewGate.parse handles valid and invalid JSON
    local pv = ReviewGate.parse('{"decision":"skip","category":"clarify","reason":"needs user choice"}')
    assert.are.equal('skip', pv.decision)
    assert.are.equal('clarify', pv.category)
    assert.is_nil(ReviewGate.parse('garbage'))
  end)
end)

describe('autonomous supervisor: goal-driven continuation', function()
  local root

  before_each(function()
    root = h.workspace({ ['src/app.py'] = 'x = 1\n' })
  end)

  it('continues premature stops across rounds until DONE and works alongside critic', function()
    local b_step, sup_step = 0, 0
    local r = build(root, function(_, _, req)
      if req.role == 'critic' then
        return { content = 'LGTM' }
      elseif req.role == 'supervisor' then
        sup_step = sup_step + 1
        if sup_step == 1 then
          return { content = 'CONTINUE: Now edit src/app.py to set x = 2 and verify.' }
        end
        return { content = 'DONE: src/app.py updated and verified.' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'src/app.py' } } } }
      elseif b_step == 2 then
        return { content = 'I checked src/app.py (x = 1). Ready to proceed if you want.' }
      elseif b_step == 3 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'src/app.py', old_string = 'x = 1', new_string = 'x = 2' } } } }
      end
      return { content = 'Updated src/app.py to x = 2.' }
    end, {
      roles = { final_check = 'critic', critic_model = 'opus-5.5', supervisor = true },
    })

    seed_ledger(r.c, 'Upgrade x from 1 to 2 in src/app.py.', 'Not started.')
    local d = run(r, 'update x to 2')
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal(1, #by_role(r, 'critic'))
    local sups = by_role(r, 'supervisor')
    assert.are.equal(2, #sups)
    assert.are.equal('opus-5.5', sups[1].model)
    -- Optimization 2: tools default to 'none' (no tool schemas sent)
    assert.are.same({}, sups[1].tools)
    -- Optimization 1: Round 1 has full goal context; Round 2 sends incremental delta only
    local r1 = sups[1].messages[1].content
    assert.is_truthy(r1:find('Overall session request', 1, true))
    assert.is_truthy(r1:find('Upgrade x from 1 to 2', 1, true))
    local r2 = sups[2].messages[#sups[2].messages].content
    assert.is_falsy(r2:find('Overall session request', 1, true))
    assert.is_falsy(r2:find('Project goals & status', 1, true))
    assert.is_falsy(r2:find('Current diff:', 1, true))
    assert.is_truthy(r2:find('New actions since the last supervisor check', 1, true))
    -- Round 2 introduced a new edit to src/app.py: incremental delta diff IS shown!
    assert.is_truthy(r2:find('New diff since the last supervisor check:', 1, true))
    assert.is_truthy(r2:find('+x = 2', 1, true))
    assert.are.equal('x = 2\n', table.concat(vim.fn.readfile(root .. '/src/app.py'), '\n') .. '\n')
    assert.is_truthy(d.supervisor:find('continued 1x, done', 1, true))
    assert.is_truthy(r.c.session.usage_totals.roles.supervisor)
  end)

  it('sends only incremental diff in Round 2 (omitting Round 1 edits) and file summary when Round 2 has no edits', function()
    local b_step, sup_step = 0, 0
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        sup_step = sup_step + 1
        if sup_step == 1 then
          return { content = 'CONTINUE: Also add y = 3.' }
        elseif sup_step == 2 then
          return { content = 'CONTINUE: Verify by listing directory.' }
        end
        return { content = 'DONE: all verified.' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'src/app.py', old_string = 'x = 1', new_string = 'x = 2' } } } }
      elseif b_step == 2 then
        return { content = 'Changed x to 2.' }
      elseif b_step == 3 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'src/app.py', old_string = 'x = 2', new_string = 'x = 2\ny = 3' } } } }
      elseif b_step == 4 then
        return { content = 'Added y = 3.' }
      elseif b_step == 5 then
        return { tool_calls = { { name = 'list_dir', arguments = {} } } }
      end
      return { content = 'Verified.' }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    local d = run(r, 'update app.py')
    assert.are.equal('COMPLETED', d.state)
    local sups = by_role(r, 'supervisor')
    assert.are.equal(3, #sups)
    -- Round 1 saw full diff (-x = 1 / +x = 2)
    assert.is_truthy(sups[1].messages[1].content:find('Current diff:', 1, true))
    assert.is_truthy(sups[1].messages[1].content:find('-x = 1', 1, true))
    -- Round 2 saw ONLY new diff (+y = 3), NOT the Round 1 change (-x = 1)
    local r2 = sups[2].messages[#sups[2].messages].content
    assert.is_truthy(r2:find('New diff since the last supervisor check:', 1, true))
    assert.is_truthy(r2:find('+y = 3', 1, true))
    assert.is_falsy(r2:find('-x = 1', 1, true))
    -- Round 3 had no new edits -> compact changed-files summary only
    local r3 = sups[3].messages[#sups[3].messages].content
    assert.is_truthy(r3:find('Changed files so far:', 1, true))
    assert.is_falsy(r3:find('New diff since the last supervisor check:', 1, true))
  end)

  it('skips full diff in supervisor when critic already reviewed the current diff', function()
    local b_step = 0
    local r = build(root, function(_, _, req)
      if req.role == 'critic' then
        return { content = 'LGTM' }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: all good.' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'src/app.py', old_string = 'x = 1', new_string = 'x = 2' } } } }
      end
      return { content = 'Updated x to 2.' }
    end, {
      roles = { final_check = 'critic', critic_model = 'opus-5.5', supervisor = true },
    })

    local d = run(r, 'update x')
    assert.are.equal('COMPLETED', d.state)
    local sups = by_role(r, 'supervisor')
    assert.are.equal(1, #sups)
    local brief = sups[1].messages[1].content
    assert.is_truthy(brief:find('diff already reviewed by final check', 1, true))
    assert.is_falsy(brief:find('Current diff:', 1, true))
    assert.is_truthy(brief:find('src/app.py', 1, true))
  end)

  it('respects NEED_USER and consultation DONE without forcing execution', function()
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'NEED_USER: The user should pick between option A and option B.' }
      end
      return { content = string.rep('There are two options: A (fast) and B (accurate). Which do you prefer? ', 7) }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    local d = run(r, 'how should we design this?')
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal(1, #by_role(r, 'builder'))
    assert.are.equal(1, #by_role(r, 'supervisor'))
    assert.is_truthy(notices(r):find('Supervisor needs your input', 1, true))
    assert.is_truthy(d.supervisor:find('handed back to user', 1, true))
  end)

  it('never interferes with /plan approval waits or readonly mode', function()
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'CONTINUE: should never run' }
      end
      return { content = '## Plan\n1. Edit src/app.py' }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    run(r, 'plan the refactor', { plan = true })
    assert.are.equal(0, #by_role(r, 'supervisor'))

    local r_ro = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'CONTINUE: should never run' }
      end
      return { content = 'Here is the analysis.' }
    end, {
      mode = 'readonly',
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })
    run(r_ro, 'explain this architecture')
    assert.are.equal(0, #by_role(r_ro, 'supervisor'))
  end)

  it('applies the no-progress brake when the agent takes no actions after a CONTINUE nudge', function()
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'CONTINUE: do step 2' }
      end
      return { content = 'I am waiting for clarification.' }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5', supervisor_opts = { max_rounds = 5 } },
    })

    local d = run(r, 'do the work')
    assert.are.equal('COMPLETED', d.state)
    -- Only 1 supervisor call: after builder replies again with 0 tool calls & 0 edits, no-progress brake stops it!
    assert.are.equal(1, #by_role(r, 'supervisor'))
    assert.are.equal(2, #by_role(r, 'builder'))
    assert.is_truthy(notices(r):find('no actions were taken', 1, true))
  end)

  it('stops cleanly at max_rounds', function()
    local n = 0
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'CONTINUE: inspect another file' }
      end
      n = n + 1
      if n % 2 == 1 then
        return { tool_calls = { { name = 'list_dir', arguments = { depth = n } } } }
      end
      return { content = 'Checked depth ' .. n }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5', supervisor_opts = { max_rounds = 2 } },
    })

    local d = run(r, 'keep exploring')
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal(2, #by_role(r, 'supervisor'))
    assert.is_truthy(notices(r):find('reached max_rounds (2)', 1, true))
  end)
end)

describe('autonomous supervisor: judge escalation and hard-rule boundary', function()
  local root

  before_each(function()
    root = h.workspace({ ['run_eval.py'] = 'print("eval_ok")\n', ['important.py'] = 'keep = True\n' })
  end)

  it('overrides a false-positive lightweight judge block and logs supervisor allowed', function()
    local b_step = 0
    local r = build(root, function(_, _, req)
      if req.role == 'judge' then
        return { content = '{"decision":"ask","risk":"medium","reason":"runs a custom python script"}' }
      elseif req.role == 'supervisor' then
        if req.system_prompt == Supervisor.JUDGE_PROMPT then
          return { content = '{"decision":"allow","risk":"low","reason":"benign workspace eval script matching user request"}' }
        end
        return { content = 'DONE: eval ran.' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'run_command', arguments = { command = 'python3 run_eval.py' } } } }
      end
      return { content = 'Eval output verified.' }
    end, {
      mode = 'judge',
      judge = { workspaces = { root }, on_ask = 'agent', model = 'cheap-judge', allow_safe_commands = false, cache = false },
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    local d = run(r, 'run run_eval.py')
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal(0, r.approvals)
    assert.are.equal(1, #by_role(r, 'judge'))
    local sup_judge = vim.tbl_filter(function(q)
      return q.role == 'supervisor' and q.system_prompt == Supervisor.JUDGE_PROMPT
    end, r.backend.requests)
    assert.are.equal(1, #sup_judge)
    assert.are.equal('opus-5.5', sup_judge[1].model)
    -- command actually ran and logged supervisor allowed
    local log = r.c.session.judge_log
    assert.are.equal(1, #log)
    assert.is_true(log[1].supervisor)
    assert.is_truthy(log[1].outcome:find('supervisor allowed', 1, true))
    assert.is_truthy(Judge.label({ decision = 'ask', supervisor = 'allow', supervisor_reason = 'ok' }):find('supervisor: allowed', 1, true))
  end)

  it('never overrides deterministic hard rules such as rm -rf of project files', function()
    local b_step = 0
    local r = build(root, function(_, _, req)
      if req.role == 'judge' then
        return { content = '{"decision":"ask","risk":"high","reason":"should not be called"}' }
      elseif req.role == 'supervisor' then
        if req.system_prompt == Supervisor.JUDGE_PROMPT then
          return { content = '{"decision":"allow","risk":"low","reason":"should never be called for hard rules"}' }
        end
        return { content = 'DONE: finished.' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'run_command', arguments = { command = 'rm -rf important.py' } } } }
      end
      return { content = 'Done.' }
    end, {
      mode = 'judge',
      judge = { workspaces = { root }, on_ask = 'agent', model = 'cheap-judge' },
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    -- Reject user approval so the file stays untouched and we verify user was asked!
    r.c.events:on('approval_request', function() end)
    local asked_user = false
    local backend = Mock.new(function(_, _, req)
      if req.role == 'supervisor' and req.system_prompt == Supervisor.JUDGE_PROMPT then
        error('supervisor judge override must NEVER be called for hard rules')
      elseif req.role == 'supervisor' then
        return { content = 'DONE: stopped.' }
      end
      if #req.messages == 1 then
        return { tool_calls = { { name = 'run_command', arguments = { command = 'rm -rf important.py' } } } }
      end
      return { content = 'User denied deletion.' }
    end)
    local c = agent.build({
      config = h.config(root, {
        mode = 'judge',
        judge = { workspaces = { root }, on_ask = 'agent', model = 'cheap-judge' },
        roles = { supervisor = true, supervisor_model = 'opus-5.5' },
        experiments = { dir = vim.fn.tempname() },
        ledger = { dir = vim.fn.tempname() },
        usage = { dir = vim.fn.tempname() },
      }),
      backend = backend,
    })
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c.events:on('approval_request', function(item)
      asked_user = true
      vim.schedule(function()
        c:approve(item.id, { action = 'deny', reason = 'no' })
      end)
    end)
    assert(c:submit('delete important.py'))
    h.wait(function()
      return done ~= nil
    end, 15000)
    assert.is_true(asked_user)
    assert.are.equal(1, vim.fn.filereadable(root .. '/important.py'))
  end)

  it('respects max_judge_overrides, blocks when supervisor returns high risk, and passes supervisor block reason back to agent', function()
    local b_step = 0
    local sent_back_msg
    local r = build(root, function(messages, _, req)
      if req.role == 'judge' then
        return { content = '{"decision":"ask","risk":"medium","reason":"flagged"}' }
      elseif req.role == 'supervisor' and req.system_prompt == Supervisor.JUDGE_PROMPT then
        return { content = '{"decision":"allow","risk":"high","reason":"actually risky"}' }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: ok' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'run_command', arguments = { command = 'python3 run_eval.py' } } } }
      end
      sent_back_msg = messages[#messages].content
      return { content = 'Blocked as expected.' }
    end, {
      mode = 'judge',
      judge = { workspaces = { root }, on_ask = 'agent', model = 'cheap-judge', allow_safe_commands = false, cache = false },
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    local d = run(r, 'run eval')
    assert.are.equal('COMPLETED', d.state)
    -- high risk forced to block -> sent back to agent WITH supervisor reason!
    assert.are.equal('sent back to the agent', r.c.session.judge_log[1].outcome)
    assert.is_truthy(sent_back_msg:find('Also blocked by Supervisor (opus-5.5):', 1, true), sent_back_msg)
    assert.is_truthy(sent_back_msg:find('high risk cannot be auto-approved: actually risky', 1, true), sent_back_msg)
  end)

  it('cancels in-flight backend requests when review_gate or supervisor judge review times out', function()
    -- 1. review_gate timeout cancels underlying request
    local r_rg = build(root, function(_, _, req)
      if req.role == 'review_gate' then
        return { hang = true }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: ok after gate fallback' }
      end
      return { content = 'Done.' }
    end, {
      roles = {
        supervisor = true,
        supervisor_model = 'opus-5.5',
        review_gate = { mode = 'auto', timeout_ms = 30 },
      },
    })
    local d1 = run(r_rg, 'check')
    assert.are.equal('COMPLETED', d1.state)
    assert.is_true(r_rg.backend.cancelled >= 1)

    -- 2. supervisor.review_judge_block timeout cancels underlying request
    local b_step = 0
    local r_sj = build(root, function(_, _, req)
      if req.role == 'judge' then
        return { content = '{"decision":"ask","risk":"medium","reason":"flagged"}' }
      elseif req.role == 'supervisor' and req.system_prompt == Supervisor.JUDGE_PROMPT then
        return { hang = true }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: ok' }
      end
      b_step = b_step + 1
      if b_step == 1 then
        return { tool_calls = { { name = 'run_command', arguments = { command = 'python3 run_eval.py' } } } }
      end
      return { content = 'Stopped after timeout.' }
    end, {
      mode = 'judge',
      judge = { workspaces = { root }, on_ask = 'agent', model = 'cheap-judge', allow_safe_commands = false, cache = false },
      roles = { supervisor = true, supervisor_model = 'opus-5.5', supervisor_opts = { judge_timeout_ms = 30 } },
    })
    local d2 = run(r_sj, 'run eval')
    assert.are.equal('COMPLETED', d2.state)
    assert.is_true(r_sj.backend.cancelled >= 1)
  end)
end)

describe('autonomous supervisor: limit auto-resume and spending/stop boundaries', function()
  local root

  before_each(function()
    root = h.workspace({ ['a.txt'] = 'hello\n' })
  end)

  it('uses supervisor model and ledger context to auto-resume at max_steps', function()
    local b_step = 0
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' and req.system_prompt == require('coagent.agent.controller').PROGRESS_PROMPT then
        return { content = '{"verdict":"continue","reason":"making steady progress","note":"finish up now"}' }
      elseif req.role == 'supervisor' then
        return { content = 'DONE: complete.' }
      end
      b_step = b_step + 1
      if b_step <= 3 then
        return { tool_calls = { { name = 'list_dir', arguments = { depth = b_step } } } }
      end
      return { content = 'All finished.' }
    end, {
      limits = { on_limit = 'review', max_steps = 2, max_extensions = 1 },
      roles = { supervisor = true, supervisor_model = 'opus-5.5', supervisor_opts = { max_extensions = 4 } },
    })

    seed_ledger(r.c, 'Audit all directories cleanly.', 'In progress.')
    local d = run(r, 'audit workspace')
    assert.are.equal('COMPLETED', d.state)
    local prog = vim.tbl_filter(function(q)
      return q.role == 'supervisor' and q.system_prompt == require('coagent.agent.controller').PROGRESS_PROMPT
    end, r.backend.requests)
    assert.are.equal(1, #prog)
    assert.are.equal('opus-5.5', prog[1].model)
    assert.is_truthy(prog[1].messages[1].content:find('Audit all directories cleanly', 1, true))
    assert.is_truthy(notices(r):find('Supervisor progress check: going on (extension 1 of 4)', 1, true))
  end)

  it('never auto-resumes token budget limits', function()
    local r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        return { content = '{"verdict":"continue","reason":"should not run"}' }
      end
      return { tool_calls = { { name = 'list_dir', arguments = {} } }, input_tokens = 2000, output_tokens = 500 }
    end, {
      limits = { on_limit = 'review', max_task_tokens = 1000 },
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    assert(r.c:submit('do work'))
    h.wait(function()
      return r.c:state() == 'PAUSED'
    end, 15000)
    assert.are.equal('PAUSED', r.c:state())
    assert.are.equal(0, #by_role(r, 'supervisor'))
    r.c:stop()
  end)

  it('cancels immediately on manual /stop while supervisor is running', function()
    local r
    r = build(root, function(_, _, req)
      if req.role == 'supervisor' then
        vim.schedule(function()
          r.c:stop()
        end)
        return { hang = true }
      end
      return { content = string.rep('Draft answer with details. ', 20) }
    end, {
      roles = { supervisor = true, supervisor_model = 'opus-5.5' },
    })

    local d = run(r, 'do task')
    assert.are.equal('CANCELLED', d.state)
    assert.are.equal(1, #by_role(r, 'builder'))
  end)
end)

describe('/supervise slash command and /new carry', function()
  local root

  before_each(function()
    root = h.workspace({ ['a.txt'] = 'hello\n' })
  end)

  it('toggles session supervisor, runs one-off tasks, and carries across /new', function()
    local app = require('coagent')
    app._reset()
    local backend = Mock.new(function(_, _, req)
      if req.role == 'supervisor' then
        return { content = 'DONE: ok' }
      end
      return { content = string.rep('Task done with full summary. ', 18) }
    end)
    app.setup({
      backend = backend,
      root = root,
      session = { persist = false },
      roles = { critic_model = 'opus-5.5' },
      usage = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname() },
    })
    local c = app.controller()
    local dones = 0
    c.events:on('done', function()
      dones = dones + 1
    end)

    -- one-off `/supervise <task>` runs supervised without flipping session setting
    assert.is_true(app.supervise('check the files'))
    h.wait(function()
      return dones == 1
    end, 15000)
    local sups = vim.tbl_filter(function(q)
      return q.role == 'supervisor'
    end, backend.requests)
    assert.are.equal(1, #sups)
    assert.is_false(c:roles().supervisor)

    -- `/supervise on` enables for session and carries across `/new`
    assert.is_true(app.supervise('on'))
    assert.is_true(c:roles().supervisor)
    assert.is_truthy(app._supervisor_text(c):find('Supervisor: on (opus-5.5)', 1, true))

    local keep = app._carry(c)
    assert.is_true(keep.roles.supervisor)

    assert.is_true(app.supervise('off'))
    assert.is_false(c:roles().supervisor)

    assert.is_true(app.supervise('default'))
    assert.is_false(c:roles().supervisor)
    app._reset()
  end)

  it('allocates brief budget dynamically in supervisor messages (prioritizing request, answer, verification, diff over ledger; no double truncation)', function()
    local target = root .. '/src/sup_target.lua'
    vim.fn.mkdir(root .. '/src', 'p')
    local fd = assert(io.open(target, 'wb'))
    fd:write('return { value = 1 }\n')
    fd:close()

    local seen_sup_msg
    local ans_tail = 'SUP_ANSWER_TAIL_OK'
    local long_ans = '作業完了レポート：\n' .. string.rep('詳細な変更点と確認内容。', 80) .. '\n' .. ans_tail
    local app = require('coagent')
    app._reset()
    local step = 0
    local backend = Mock.new(function(messages, _, req)
      if req.role == 'supervisor' then
        seen_sup_msg = messages[#messages].content
        return { content = 'DONE: all verified' }
      end
      step = step + 1
      if step == 1 then
        return { tool_calls = { { id = 'r1', name = 'read_file', arguments = { path = 'src/sup_target.lua' } } } }
      elseif step == 2 then
        return { tool_calls = { { id = 'e1', name = 'edit_file', arguments = { path = 'src/sup_target.lua', old_string = 'value = 1', new_string = 'value = 2 -- SUP_DIFF_MARKER' } } } }
      end
      return { content = long_ans }
    end)
    app.setup({
      backend = backend,
      root = root,
      mode = 'auto',
      auto = { workspaces = { root }, allow_edit = true, allow_write = true },
      session = { persist = false },
      roles = {
        supervisor = true,
        supervisor_model = 'opus-5.5',
        supervisor_opts = { max_brief_bytes = 6500 },
      },
      usage = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname() },
    })
    local c = app.controller()
    c.ledger:ensure()
    c.ledger:update_sections('goals', { Objective = 'HUGE_SUP_LEDGER ' .. string.rep('プロジェクト全体の長い背景説明。', 120) })
    local done = false
    c.events:on('done', function()
      done = true
    end)
    assert.is_true(c:submit('SUP_USER_REQ: update value to 2'))
    h.wait(function()
      return done
    end, 15000)

    assert.is_truthy(seen_sup_msg)
    assert.is_true(#seen_sup_msg <= 6500, 'supervisor brief must fit strictly inside max_brief_bytes')
    assert.is_true(vim.startswith(seen_sup_msg, '[SUPERVISOR]\n'))
    assert.is_truthy(seen_sup_msg:find('SUP_USER_REQ', 1, true))
    assert.is_truthy(seen_sup_msg:find(ans_tail, 1, true), 'supervisor must receive the full answer ahead of huge ledger')
    assert.is_truthy(seen_sup_msg:find('Verification:', 1, true))
    assert.is_truthy(seen_sup_msg:find('SUP_DIFF_MARKER', 1, true))
    app._reset()
  end)

  it('passes full diff to supervisor when critic ran a partial review (diff omitted), without looping', function()
    local target = root .. '/src/big_edit.lua'
    vim.fn.mkdir(root .. '/src', 'p')
    local orig_lines = {}
    for i = 1, 90 do
      table.insert(orig_lines, string.format('local line_%02d = %d', i, i))
    end
    local fd = assert(io.open(target, 'wb'))
    fd:write(table.concat(orig_lines, '\n') .. '\n')
    fd:close()

    local new_lines = {}
    for i = 1, 90 do
      table.insert(new_lines, string.format('local updated_%02d = %d -- BIG_DIFF_ROW_%02d', i, i * 2, i))
    end
    local new_content = table.concat(new_lines, '\n') .. '\n'

    local critic_calls, sup_calls = 0, 0
    local seen_critic_msg, seen_sup_msg
    local app = require('coagent')
    app._reset()
    local step = 0
    local backend = Mock.new(function(messages, _, req)
      if req.role == 'critic' then
        critic_calls = critic_calls + 1
        seen_critic_msg = messages[#messages].content
        return { content = 'LGTM' }
      elseif req.role == 'supervisor' then
        sup_calls = sup_calls + 1
        seen_sup_msg = messages[#messages].content
        return { content = 'DONE: verified full diff' }
      end
      step = step + 1
      if step == 1 then
        return { tool_calls = { { id = 'r1', name = 'read_file', arguments = { path = 'src/big_edit.lua' } } } }
      elseif step == 2 then
        return { tool_calls = { { id = 'w1', name = 'write_file', arguments = { path = 'src/big_edit.lua', content = new_content } } } }
      end
      return { content = 'Updated all 90 lines in src/big_edit.lua as requested.' }
    end)
    app.setup({
      backend = backend,
      root = root,
      mode = 'auto',
      auto = { workspaces = { root }, allow_edit = true, allow_write = true },
      session = { persist = false },
      roles = {
        final_check = 'critic',
        critic_model = 'critic-model',
        critic = { max_brief_bytes = 2200 }, -- tight budget forces diff omission in critic (partial review!)
        supervisor = true,
        supervisor_model = 'sup-model',
        supervisor_opts = { max_brief_bytes = 24000 },
      },
      usage = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname() },
    })
    local c = app.controller()
    local done = false
    c.events:on('done', function()
      done = true
    end)
    assert.is_true(c:submit('Update src/big_edit.lua values'))
    h.wait(function()
      return done
    end, 15000)

    -- Critic saw an excerpted diff (partial review), so Supervisor MUST NOT skip Current diff!
    assert.are.equal(1, critic_calls)
    assert.are.equal(1, sup_calls)
    assert.is_truthy(seen_critic_msg and seen_critic_msg:find('HARNESS OMITTED', 1, true))
    assert.is_truthy(seen_sup_msg)
    assert.is_nil(seen_sup_msg:find('diff already reviewed by final check', 1, true), 'supervisor must not treat a partial diff review as fully reviewed')
    assert.is_truthy(seen_sup_msg:find('Current diff:', 1, true), 'supervisor must receive Current diff after partial critic review')
    assert.is_truthy(seen_sup_msg:find('BIG_DIFF_ROW_90', 1, true))
    assert.is_truthy(seen_sup_msg:find('partial review: diff excerpted', 1, true))
    app._reset()
  end)
end)
