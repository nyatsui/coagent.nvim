local Agent = require('coagent.agent')
local Config = require('coagent.config')
local EvidenceLoop = require('coagent.agent.evidence_loop')
local util = require('coagent.core.util')

describe('Evidence-driven Loop (Phase 1)', function()
  it('completes with SUCCESS when deterministic test evidence passes', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      has_edits = true,
      edit_seq = 1,
      evidence = {
        {
          type = 'test_result',
          provenance = 'deterministic',
          source = 'tc_1',
          seq = 2,
          ok = true,
          exit_code = 0,
          passed = 12,
          failed = 0,
          command = 'pytest',
          summary = '12 passed',
        },
      },
      applied_changes = { 'app.py' },
    })
    assert.are.equal('completed', res.execution_status)
    assert.are.equal('passed', res.verification_status)
    assert.are.equal('achieved', res.goal_status)
    assert.is_true(res.objective_verified)
    assert.is_nil(res.failure_type)

    local st = EvidenceLoop.new_state({ max_attempts = 3 })
    local dec = EvidenceLoop.decide_transition(res, st)
    assert.are.equal('SUCCESS', dec.action)
  end)

  it('triggers REPAIR with structured failure feedback on test_failure', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      has_edits = true,
      edit_seq = 1,
      evidence = {
        {
          type = 'test_result',
          provenance = 'deterministic',
          source = 'tc_2',
          seq = 2,
          ok = false,
          exit_code = 1,
          passed = 92,
          failed = 3,
          command = 'pytest tests/',
          summary = '92 passed, 3 failed',
        },
      },
      applied_changes = { 'calc.py' },
    })
    assert.are.equal('completed', res.execution_status)
    assert.are.equal('failed', res.verification_status)
    assert.are.equal('not_achieved', res.goal_status)
    assert.are.equal('test_failure', res.failure_type)
    assert.is_true(res.retryable)

    local st = EvidenceLoop.new_state({ max_attempts = 3 })
    local dec = EvidenceLoop.decide_transition(res, st)
    assert.are.equal('REPAIR', dec.action)
    assert.is_string(dec.feedback)
    assert.is_truthy(dec.feedback:match('test_failure'))
    assert.is_truthy(dec.feedback:match('exit=1'))
    assert.is_truthy(dec.feedback:match('passed=92 failed=3'))
  end)

  it('stops (or replans when enabled) when the same failure repeats without progress', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      evidence = {
        {
          type = 'test_result',
          provenance = 'deterministic',
          ok = false,
          exit_code = 1,
          passed = 10,
          failed = 2,
          command = 'pytest',
          summary = 'AssertionError in test_foo',
        },
      },
    })

    local st_stop = EvidenceLoop.new_state({ max_attempts = 5, max_same_failure = 2, allow_replan = false })
    assert.are.equal('REPAIR', EvidenceLoop.decide_transition(res, st_stop).action)
    local d2 = EvidenceLoop.decide_transition(res, st_stop)
    assert.are.equal('STOP', d2.action)
    assert.is_truthy(d2.reason:match('repeated 2 times'))

    local st_replan = EvidenceLoop.new_state({ max_attempts = 5, max_same_failure = 2, allow_replan = true })
    assert.are.equal('REPAIR', EvidenceLoop.decide_transition(res, st_replan).action)
    assert.are.equal('REPLAN', EvidenceLoop.decide_transition(res, st_replan).action)
  end)

  it('distinguishes scientific hypothesis_refuted from implementation/execution errors', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      hypothesis_status = 'refuted',
      evidence = {
        {
          type = 'experiment_result',
          provenance = 'deterministic',
          exp_id = 'EXP-001',
          ok = true,
          status = 'completed',
          summary = 'Experiment ran cleanly; hypothesis H-001 refuted (delta=-0.04)',
        },
      },
    })
    assert.are.equal('completed', res.execution_status)
    assert.are.equal('passed', res.verification_status)
    assert.are.equal('hypothesis_refuted', res.goal_status)
    assert.is_nil(res.failure_type)

    local st = EvidenceLoop.new_state({ max_attempts = 3 })
    local dec = EvidenceLoop.decide_transition(res, st)
    assert.are.equal('SUCCESS', dec.action)
    assert.is_truthy(dec.reason:match('hypothesis_refuted'))
  end)

  it('enforces budget, attempt, duration, and manual stop limits immediately', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      evidence = {
        { type = 'command_result', provenance = 'deterministic', ok = false, exit_code = 1, command = 'check', summary = 'connection refused' },
      },
    })
    assert.are.equal('environment_error', res.failure_type)

    -- Transient environment_error normally retries
    local st_retry = EvidenceLoop.new_state({ max_attempts = 3 })
    assert.are.equal('RETRY', EvidenceLoop.decide_transition(res, st_retry).action)

    -- Budget exceeded forces STOP immediately
    local st_bud = EvidenceLoop.new_state({ max_attempts = 3 })
    assert.are.equal('STOP', EvidenceLoop.decide_transition(res, st_bud, { budget_exceeded = true, budget_reason = 'credit cap' }).action)

    -- Duration limit forces STOP immediately
    local st_dur = EvidenceLoop.new_state({ max_attempts = 3, max_duration_ms = 5000 })
    assert.are.equal('STOP', EvidenceLoop.decide_transition(res, st_dur, { now_ms = st_dur.started_ms + 6000 }).action)

    -- User stop forces STOP immediately
    local st_user = EvidenceLoop.new_state({ max_attempts = 3 })
    assert.are.equal('STOP', EvidenceLoop.decide_transition(res, st_user, { user_stopped = true }).action)
  end)

  it('never treats LLM self-evaluation or Critic/Supervisor opinions alone as objective verification', function()
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      has_edits = true,
      edit_seq = 1,
      evidence = {
        {
          type = 'review_verdict',
          provenance = 'model_inferred',
          source = 'final_check:critic',
          ok = true,
          status = 'LGTM',
          summary = 'Looks good to me',
        },
        {
          type = 'review_verdict',
          provenance = 'model_inferred',
          source = 'supervisor',
          ok = true,
          status = 'DONE',
          summary = 'Task complete',
        },
        {
          type = 'model_claim',
          provenance = 'model_inferred',
          ok = true,
          summary = 'I verified all tests pass',
        },
      },
      applied_changes = { 'module.lua' },
    })
    assert.are.equal('unverified', res.verification_status)
    assert.is_false(res.objective_verified)
    assert.are.equal('not_achieved', res.goal_status)
    assert.are.equal(0, #res.evidence)
    assert.are.equal(3, #res.inferred_notes)

    local st = EvidenceLoop.new_state({ max_attempts = 2 })
    local dec = EvidenceLoop.decide_transition(res, st)
    assert.are.equal('REPAIR', dec.action)
  end)

  it('integrates standalone Evidence-driven Loop with Controller to repair unverified edits', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    util.write_file(root .. '/calc.lua', 'return function(a,b) return a-b end\n')
    util.write_file(root .. '/check.lua', 'local f=dofile("calc.lua"); assert(f(2,3)==5); print("1 passed, 0 failed")\n')

    local cfg = Config.defaults()
    cfg.root = root
    cfg.mode = 'auto'
    cfg.auto.workspaces = { root }
    cfg.model = 'gpt-6.2-sol'
    cfg.evidence_loop = {
      enabled = true,
      max_attempts = 3,
      max_same_failure = 2,
      max_no_progress = 2,
      require_verification_on_edits = true,
    }

    local Mock = require('coagent.backend.mock')
    local step = 0
    local backend = Mock.new(function(messages, _, _)
      step = step + 1
      local last = messages[#messages] and messages[#messages].content or ''
      if step == 1 then
        return {
          content = '',
          tool_calls = {
            { id = 'tc0', name = 'read_file', arguments = { path = 'calc.lua' } },
            { id = 'tc1', name = 'write_file', arguments = { path = 'calc.lua', content = 'return function(a,b) return a*b end\n' } },
          },
          usage = { input_tokens = 200, output_tokens = 50 },
        }
      elseif step == 2 then
        -- Prematurely finishes without running any verification check
        return { content = 'Edited calc.lua and done.', usage = { input_tokens = 200, output_tokens = 40 } }
      elseif step == 3 then
        -- Receives Evidence-driven Loop REPAIR feedback -> fixes and runs objective test
        assert.is_truthy(last:match('Evidence%-driven Loop'))
        return {
          content = '',
          tool_calls = {
            { id = 'tc2', name = 'write_file', arguments = { path = 'calc.lua', content = 'return function(a,b) return a+b end\n' } },
            { id = 'tc3', name = 'run_command', arguments = { command = 'nvim --headless --clean -u NONE -c "lua dofile(\'check.lua\')" -c "qa!"' } },
          },
          usage = { input_tokens = 300, output_tokens = 80 },
        }
      end
      return { content = 'Verified: 1 passed, 0 failed.', usage = { input_tokens = 250, output_tokens = 40 } }
    end)

    local ctrl = Agent.build({ config = cfg, backend = backend, root = root })
    ctrl.events:on('approval_request', function(item)
      vim.schedule(function()
        ctrl:approve(item.id, { action = 'approve' })
      end)
    end)
    local done = false
    ctrl.events:on('done', function()
      done = true
    end)
    ctrl:submit('Fix calc.lua')
    vim.wait(6000, function()
      return done and not ctrl:busy()
    end, 15)

    local last_sum
    for i = #ctrl.session.items, 1, -1 do
      if ctrl.session.items[i].type == 'summary' then
        last_sum = ctrl.session.items[i]
        break
      end
    end
    assert.is_not_nil(last_sum)
    assert.is_not_nil(last_sum.evidence_result)
    assert.are.equal('passed', last_sum.evidence_result.verification_status)
    assert.is_true(last_sum.evidence_result.objective_verified)
    assert.is_truthy((util.read_file(root .. '/calc.lua') or ''):match('a%+b'))

    vim.fn.delete(root, 'rf')
  end)

  it('rejects stale pre-edit test results after a subsequent file edit and ignores read-only past experiment listings', function()
    -- Pre-edit passing test at seq=1, followed by edit at edit_seq=2 -> MUST be unverified & marked stale!
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      require_verification = true,
      has_edits = true,
      edit_seq = 2,
      evidence = {
        {
          type = 'test_result',
          provenance = 'deterministic',
          seq = 1,
          ok = true,
          exit_code = 0,
          passed = 10,
          failed = 0,
          command = 'pytest',
          summary = '10 passed (before edit)',
        },
      },
      applied_changes = { 'app.py' },
    })
    assert.are.equal('unverified', res.verification_status)
    assert.is_false(res.objective_verified)
    assert.is_true(res.evidence[1].stale)

    -- Read-only `experiments` listing of old run (exp_id <= exp_id_start) must NOT become fresh evidence
    local fake_task = { seq = 3, exp_id_start = 5, evidence_log = {} }
    EvidenceLoop.record_tool_result(
      fake_task,
      { id = 'tc_list' },
      { name = 'experiments', kind = 'read' },
      {},
      { ok = true, summary = 'listed 5 past runs', meta = { experiment = { id = 3 } } }
    )
    assert.are.equal(0, #fake_task.evidence_log)

    -- Genuinely new experiment run (exp_id > exp_id_start) IS recorded
    EvidenceLoop.record_tool_result(
      fake_task,
      { id = 'tc_new' },
      { name = 'run_command', kind = 'exec' },
      { command = 'python train.py' },
      { ok = true, summary = 'run #6 complete', meta = { exit_code = 0, experiment = { id = 6 }, new_run = true } }
    )
    assert.are.equal(1, #fake_task.evidence_log)
  end)

  it('adds zero extra evidence_result state when both evidence_loop and graph are disabled', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local cfg = Config.defaults()
    cfg.root = root
    cfg.mode = 'auto'
    cfg.auto.workspaces = { root }
    cfg.model = 'gpt-6.2-sol'
    local Mock = require('coagent.backend.mock')
    local backend = Mock.new(function()
      return { content = 'Simple reply.', usage = { input_tokens = 100, output_tokens = 20 } }
    end)
    local ctrl = Agent.build({ config = cfg, backend = backend, root = root })
    local done = false
    ctrl.events:on('done', function()
      done = true
    end)
    ctrl:submit('Hi')
    vim.wait(2000, function()
      return done and not ctrl:busy()
    end, 10)
    local last_sum
    for i = #ctrl.session.items, 1, -1 do
      if ctrl.session.items[i].type == 'summary' then
        last_sum = ctrl.session.items[i]
        break
      end
    end
    assert.is_not_nil(last_sum)
    assert.is_nil(last_sum.evidence_result)
    vim.fn.delete(root, 'rf')
  end)
end)
