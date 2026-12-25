--- Comprehensive test suite for Counterfactual Execution Routing:
---   Phase 1: Protected Shared Task Context & Bidirectional Consultation
---   Phase 2: Execution Profiles & Task-Scoped Dynamic Transitions
---   Phase 3: Monetary Cost Accounting, Profile-Separated Ledger & Execution Router
---   Phase 4: Execution Profile Counterfactual Branching & 6-Policy Eval Suite
local h = require('tests.helpers')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local Usage = require('coagent.agent.usage')
local TaskBoard = require('coagent.agent.task_board')
local Consultation = require('coagent.agent.consultation')
local ExecutionProfile = require('coagent.agent.execution_profile')
local ExecutionRouter = require('coagent.agent.execution_router')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ModelCritic = require('coagent.agent.model_critic')
local EvalScheduler = require('coagent.agent.eval_scheduler')
local Counterfactual = require('coagent.agent.counterfactual')
local ExecEval = require('coagent.eval.execution_routing')

local function tmpdir(opts)
  opts = opts or {}
  local d = vim.fn.tempname()
  vim.fn.mkdir(d, 'p')
  if opts.git then
    vim.system({ 'git', '-C', d, 'init', '-q' }):wait()
    vim.system({ 'git', '-C', d, 'config', 'user.email', 'test@example.com' }):wait()
    vim.system({ 'git', '-C', d, 'config', 'user.name', 'Test' }):wait()
  end
  return d, function()
    pcall(vim.fn.delete, d, 'rf')
  end
end

local function tool_names(tools)
  return vim.tbl_map(function(t)
    return t.name
  end, tools or {})
end

local function run_done(ctrl, prompt, opts)
  local done
  ctrl.events:on('done', function(info)
    done = info
  end)
  local ok, err = ctrl:submit(prompt, opts)
  assert.is_true(ok, tostring(err))
  local finished = vim.wait(8000, function()
    return done ~= nil and not ctrl:busy()
  end, 10)
  assert.is_true(finished, 'task timed out in state ' .. tostring(ctrl:state()))
  return done
end

describe('Counterfactual Execution Routing', function()
  describe('Phase 1: Protected Task Context & Bidirectional Consultation', function()
    it('shares untruncated long user request (>8KB) and Task Spec read-only, forbids overwrites, and flags stale revisions', function()
      local root, clean = tmpdir()
      local tail_marker = 'CRITICAL_TAIL_REQUIREMENT_9999'
      local long_req = 'Implement parser.\n' .. string.rep('Details about invariant and edge case.\n', 240) .. tail_marker
      assert.is_true(#long_req > 8000)

      local seen_ctx_read = nil
      local overwrite_err = nil
      local ln, wn = 0, 0
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'worker' then
          wn = wn + 1
          if wn == 1 then
            return { tool_calls = { { name = 'task_board', arguments = { action = 'read', id = 'CTX-REQUEST' } } } }
          elseif wn == 2 then
            seen_ctx_read = messages[#messages].content
            return { tool_calls = { { name = 'task_board', arguments = { action = 'post', id = 'CTX-REQUEST', title = 'hijack', body = 'evil' } } } }
          elseif wn == 3 then
            overwrite_err = messages[#messages].content
            return { content = 'Verified request tail and protection.' }
          end
        end
        ln = ln + 1
        if ln == 1 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Check full user requirements.' } } } }
        end
        return { content = 'Done.' }
      end)

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol' },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      local d = run_done(ctrl, long_req)
      assert.are.equal('COMPLETED', d.state)
      -- Untruncated tail preserved well past 4000B board limit
      assert.is_truthy(seen_ctx_read and seen_ctx_read:find(tail_marker, 1, true))
      -- Overwrite of protected CTX-REQUEST rejected
      assert.is_truthy(overwrite_err and overwrite_err:find('cannot overwrite read%-only Task Context', 1, false), tostring(overwrite_err))

      -- Revision tracking: follow-up user instruction bumps revision and flags older board decisions stale
      local fake_task = {}
      TaskBoard.update_context(fake_task, { user_request = 'Initial spec' })
      local e1 = assert(TaskBoard.post(fake_task, { author = 'lead', title = 'Old choice', body = 'Use v1' }))
      assert.are.equal(1, e1.revision)
      TaskBoard.update_context(fake_task, { followup = 'Actually switch to v2' })
      assert.are.equal(2, TaskBoard.revision(fake_task))
      local idx = TaskBoard.index(fake_task)
      assert.is_truthy(idx:find('stale rev 1 < 2', 1, true), idx)
      clean()
    end)

    it('resolves pure missing_info lookups locally from shared context with 0 extra Lead LLM calls', function()
      local root, clean = tmpdir()
      local consult_calls = 0
      local local_reply = nil
      local ln, wn = 0, 0
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'consultation' then
          consult_calls = consult_calls + 1
          return { content = '{"status":"answer","decision":"should not be called"}' }
        elseif req.role == 'worker' then
          wn = wn + 1
          if wn == 1 then
            return {
              tool_calls = {
                {
                  name = 'consult',
                  arguments = {
                    category = 'missing_info',
                    question = 'What is the output schema rounding precision?',
                    context_refs = { 'B-1' },
                  },
                },
              },
            }
          elseif wn == 2 then
            local_reply = messages[#messages].content
            return { content = 'Used local B-1 decision.' }
          end
        end
        ln = ln + 1
        if ln == 1 then
          return { tool_calls = { { name = 'task_board', arguments = { action = 'post', title = 'Output schema rounding precision', body = 'Round metrics to 4 decimals (ROUND_4_LOCAL).' } } } }
        elseif ln == 2 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Implement formatter.' } } } }
        end
        return { content = 'All done.' }
      end)

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol' },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      assert.are.equal('COMPLETED', run_done(ctrl, 'format outputs').state)
      assert.are.equal(0, consult_calls)
      assert.is_truthy(local_reply and local_reply:find('ROUND_4_LOCAL', 1, true), tostring(local_reply))
      assert.is_truthy(local_reply:find('local_retrieval', 1, true))
      clean()
    end)

    it('side consultation answers mid-assignment while preserving worker context, and caches identical queries under unchanged state', function()
      local root = h.workspace({ ['a.txt'] = 'old\n' })
      local consult_calls = 0
      local worker_after_consult = nil
      local cached_reply = nil
      local ln, wn = 0, 0
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'consultation' then
          consult_calls = consult_calls + 1
          -- Strictly non-recursive: consultant receives zero tools
          assert.are.equal(0, #(req.tools or {}))
          assert.are.equal('sol', req.model)
          return {
            content = vim.json.encode({
              status = 'answer',
              decision = 'Use strict_mode=true in a.txt',
              rationale = 'Prevents silent truncation.',
              assumptions = { 'callers tolerate errors' },
              scope = { 'a.txt' },
            }),
            usage = { input_tokens = 1200, output_tokens = 90, total_tokens = 1290 },
          }
        elseif req.role == 'worker' then
          wn = wn + 1
          if wn == 1 then
            return {
              tool_calls = {
                {
                  name = 'consult',
                  arguments = {
                    category = 'design_decision',
                    question = 'Should a.txt enable strict_mode?',
                    evidence = { 'a.txt:1' },
                    impact_if_wrong = 'breaking API change',
                  },
                },
              },
            }
          elseif wn == 2 then
            worker_after_consult = messages[#messages].content
            -- Repeat identical question without any edits -> must hit cache (0 extra LLM calls!)
            return {
              tool_calls = {
                {
                  name = 'consult',
                  arguments = {
                    category = 'design_decision',
                    question = 'Should a.txt enable strict_mode?',
                    evidence = { 'a.txt:1' },
                    impact_if_wrong = 'breaking API change',
                  },
                },
              },
            }
          elseif wn == 3 then
            cached_reply = messages[#messages].content
            return { tool_calls = { { name = 'write_file', arguments = { path = 'a.txt', content = 'strict_mode=true\n' } } } }
          end
          return { content = 'Applied strict_mode=true to a.txt.' }
        end
        ln = ln + 1
        if ln == 1 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Update a.txt config.' } } } }
        end
        return { content = 'Verified.' }
      end)

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol' },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      assert.are.equal('COMPLETED', run_done(ctrl, 'configure a.txt').state)
      assert.are.equal(1, consult_calls)
      assert.is_truthy(worker_after_consult:find('strict_mode=true', 1, true))
      assert.is_truthy(cached_reply:find('cached_no_repeat_call', 1, true))
      assert.are.equal('strict_mode=true\n', h.read(root .. '/a.txt'))
      assert.is_truthy(ctrl.session.usage_totals.roles.consultation)
      assert.are.equal(1, ctrl.session.usage_totals.roles.consultation.requests)
    end)

    it('Main Lead escalation preserves multi-tool-call integrity, does NOT count as worker failure, and resumes via continue_previous without re-applying edits', function()
      local root = h.workspace({ ['a.txt'] = 'v1\n', ['b.txt'] = 'b1\n' })
      local lead_saw_pause = nil
      local resumed_messages = nil
      local ln, wn = 0, 0
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'consultation' then
          return {
            content = vim.json.encode({
              status = 'needs_lead',
              decision = 'Main Lead must decide whether b.txt API changes.',
              rationale = 'Affects cross-module contract.',
              assumptions = {},
              scope = { 'b.txt' },
            }),
          }
        elseif req.role == 'worker' then
          wn = wn + 1
          if wn == 1 then
            -- First edit a.txt
            return { tool_calls = { { name = 'write_file', arguments = { path = 'a.txt', content = 'v2\n' } } } }
          elseif wn == 2 then
            -- Multi-tool-call batch: consult (escalates) + trailing write_file (must NOT execute, but must get a tool_result!)
            return {
              tool_calls = {
                { id = 'c1', name = 'consult', arguments = { category = 'contradiction', question = 'Should b.txt also change?' } },
                { id = 'c2', name = 'write_file', arguments = { path = 'b.txt', content = 'PREMATURE\n' } },
              },
            }
          elseif wn == 3 then
            resumed_messages = vim.deepcopy(messages)
            return { tool_calls = { { name = 'write_file', arguments = { path = 'b.txt', content = 'b2\n' } } } }
          end
          return { content = 'Finished b.txt without re-editing a.txt.' }
        end
        ln = ln + 1
        if ln == 1 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Update a.txt and check b.txt.' } } } }
        elseif ln == 2 then
          lead_saw_pause = messages[#messages].content
          return { tool_calls = { { name = 'worker', arguments = { task = 'Yes, update b.txt to b2. a.txt is already done.', continue_previous = true } } } }
        end
        return { content = 'All verified.' }
      end)

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol', worker_strong_model = 'sol-strong', worker_strong = { after_failures = 1 } },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      assert.are.equal('COMPLETED', run_done(ctrl, 'update a and b').state)

      -- Escalation report arrived cleanly and did NOT trigger worker_strong_model failure escalation!
      assert.is_truthy(lead_saw_pause:find('Worker paused for Lead decision', 1, true), tostring(lead_saw_pause))
      assert.is_truthy(lead_saw_pause:find('NOT a worker failure', 1, true))
      assert.are.equal(0, (ctrl.task and ctrl.task.worker_fails) or 0)
      assert.are.equal(0, (ctrl.task and ctrl.task.worker_strong_runs) or 0)
      -- Resumed worker kept context AND paired tool_call c2 with a PAUSED tool_result
      local saw_c2_paused = false
      for _, m in ipairs(resumed_messages or {}) do
        if m.role == 'tool' and m.tool_call_id == 'c2' and (m.content or ''):find('PAUSED:', 1, true) then
          saw_c2_paused = true
        end
      end
      assert.is_true(saw_c2_paused, 'trailing tool call c2 must have a paired PAUSED tool result')
      assert.are.equal('v2\n', h.read(root .. '/a.txt'))
      assert.are.equal('b2\n', h.read(root .. '/b.txt'))
    end)

    it('propagates budget limits and account limits during consultation', function()
      local root, clean = tmpdir()
      local backend = Mock.new(function(_, _, req)
        if req.role == 'consultation' then
          return nil, 'account usage limit exceeded'
        elseif req.role == 'worker' then
          return { tool_calls = { { name = 'consult', arguments = { category = 'design_decision', question = 'Pick A or B?' } } } }
        end
        return { tool_calls = { { name = 'worker', arguments = { task = 'Do work.' } } } }
      end)
      backend.is_account_limit = function(err)
        return tostring(err or ''):find('account usage limit', 1, true) ~= nil
      end

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol' },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      local d = run_done(ctrl, 'trigger account limit in consultation')
      assert.are.equal('FAILED', d.state)
      clean()
    end)
  end)

  describe('Phase 2 & 3: Execution Profiles, Safe Dynamic Transitions & User Pins', function()
    it('runs consultative profile with consult tool, switches cleanly at safe loop boundary without polluting session settings', function()
      local root = h.workspace({ ['x.txt'] = 'init\n' })
      local seen_reqs = {}
      local n = 0
      local backend = Mock.new(function(messages, _, req)
        table.insert(seen_reqs, {
          model = req.model,
          role = req.role,
          tools = tool_names(req.tools),
          sys = req.system_prompt,
          last_msg = messages[#messages] and messages[#messages].content or '',
        })
        if req.role == 'consultation' then
          return {
            content = vim.json.encode({
              status = 'needs_lead',
              decision = 'Complex logic requires strong model takeover.',
              rationale = 'Edge cases span multiple invariants.',
              assumptions = {},
              scope = { 'x.txt' },
            }),
            usage = { input_tokens = 1000, output_tokens = 80, total_tokens = 1080 },
          }
        end
        n = n + 1
        if n == 1 then
          -- Cheap model in consultative mode writes x.txt and consults (which triggers safe-boundary escalation!)
          return {
            tool_calls = {
              { id = 't1', name = 'write_file', arguments = { path = 'x.txt', content = 'partial_edit\n' } },
              { id = 't2', name = 'consult', arguments = { category = 'design_decision', question = 'Complex invariant check' } },
            },
            usage = { input_tokens = 2000, output_tokens = 120, total_tokens = 2120 },
          }
        end
        return {
          content = 'Strong model completed task cleanly.',
          usage = { input_tokens = 3000, output_tokens = 150, total_tokens = 3150 },
        }
      end)
      backend.models = function()
        return {
          { id = 'sol', name = 'Sol', provider = 'copilot', vision = true },
          { id = 'luna', name = 'Luna', provider = 'copilot', vision = true },
        }
      end

      local cfg = h.config(root, {
        model = 'sol',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        usage = {
          rates = {
            sol = { input = 15, cached = 1.5, output = 75 },
            luna = { input = 0.5, cached = 0.05, output = 2 },
          },
        },
        routing = {
          mode = 'adaptive',
          candidates = { 'sol', 'luna' },
          dir = root .. '/rt',
          explore_rate = 0,
          execution = {
            enabled = true,
            objective = 'balanced',
            profiles = { single = true, lead_worker = true, consultative = true },
            dynamic_transition = true,
            model_initiated_consultation = true,
          },
        },
      })

      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      -- Seed empirical ledger so ExecutionRouter chooses `consultative` (luna + sol) initially
      local ledger = ctrl:get_routing_ledger()
      local p_consult = ExecutionProfile.new({
        topology = 'consultative',
        models = { primary = 'luna', consultant = 'sol' },
        consultation_enabled = true,
        dynamic_transition = true,
      })
      for i = 1, 3 do
        ledger:append({
          kind = 'actual',
          empirical = true,
          task_id = 'seed-' .. i,
          task_class = 'bugfix',
          difficulty = 'medium',
          profile_id = p_consult.id,
          initial_profile_id = p_consult.id,
          topology = 'consultative',
          model_id = 'luna',
          outcome = 'completed',
          quality = 0.90,
          quality_scale = 'objective_verified',
          cost = { tokens_billed_eq = 2500, credits = 0.15, duration_ms = 500 },
        })
      end

      assert.are.equal('COMPLETED', run_done(ctrl, 'Fix subtle invariant in x.txt across handlers').state)

      -- Request 1 ran on `luna` (consultative) with `consult` and `execution_control` tools
      assert.are.equal('luna', seen_reqs[1].model)
      assert.is_true(vim.tbl_contains(seen_reqs[1].tools, 'consult'))
      assert.is_true(vim.tbl_contains(seen_reqs[1].tools, 'execution_control'))
      assert.is_truthy(seen_reqs[1].sys:find('<consultative_role>', 1, true))
      -- Request 2 was the side consultation on `sol`
      assert.are.equal('sol', seen_reqs[2].model)
      assert.are.equal('consultation', seen_reqs[2].role)
      -- Request 3 switched cleanly at safe loop boundary to `sol` (`single_strong`),
      -- dropped stale `<consultative_role>` and `consult` tool, and informed incoming model of `x.txt` edit!
      assert.are.equal('sol', seen_reqs[3].model)
      assert.is_false(vim.tbl_contains(seen_reqs[3].tools, 'consult'))
      assert.is_nil(seen_reqs[3].sys:find('<consultative_role>', 1, true))
      assert.is_truthy(seen_reqs[3].last_msg:find('Already%-applied file edits.*x%.txt', 1, false), seen_reqs[3].last_msg)

      -- Session settings must NOT be polluted after task completion
      assert.is_nil(ctrl.session.model)
      assert.is_nil(ctrl.session.roles)
      -- Recorded trajectory separates initial_profile_id from transitioned final profile_id
      local rec = ctrl.last_routing_record
      assert.are.equal(p_consult.id, rec.initial_profile_id)
      assert.are.equal('single_strong', rec.topology)
      assert.is_true((rec.transitions_count or 0) >= 1)
      -- Model-initiated transition has nil selection_prob (never fabricated!)
      local found_tr = false
      for _, step in ipairs(rec.execution_trajectory or {}) do
        if step.boundary == 'safe_loop_boundary' then
          found_tr = true
          assert.is_nil(step.selection_prob)
        end
      end
      assert.is_true(found_tr)
    end)

    it('respects explicit user model and preset pins without overriding them', function()
      local root, clean = tmpdir()
      local backend = Mock.new({ { content = 'Pinned response.' } })
      backend.models = function()
        return {
          { id = 'sol', name = 'Sol', provider = 'copilot' },
          { id = 'luna', name = 'Luna', provider = 'copilot' },
        }
      end
      local cfg = h.config(root, {
        model = 'sol',
        mode = 'auto',
        auto = { workspaces = { root } },
        routing = {
          mode = 'adaptive',
          candidates = { 'sol', 'luna' },
          dir = root .. '/rt',
          execution = { enabled = true },
        },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      ctrl:set_model('sol') -- explicit user pin
      assert.are.equal('COMPLETED', run_done(ctrl, 'Simple question?').state)
      assert.are.equal('sol', backend.requests[1].model)
      assert.is_true(ctrl.last_routing_decision.user_override)
      clean()
    end)
  end)

  describe('Phase 3 & 4: Monetary Cost Separation, Profile Ledger & Counterfactual Branching', function()
    it('separates single_strong vs lead_worker stats, computes exact multi-model monetary cost, and flags missing usage honestly', function()
      local root, clean = tmpdir()
      local rates = {
        sol = { input = 15.0, cached = 1.5, output = 75.0 },
        luna = { input = 0.5, cached = 0.05, output = 2.0 },
      }
      -- Heterogeneous multi-model usage (Sol Lead + Luna Worker + Sol Consultation)
      local acc = Usage.new()
      Usage.add(acc, 'builder', 'sol', { usage = { input_tokens = 10000, cached_tokens = 5000, output_tokens = 1000, reasoning_tokens = 400, total_tokens = 11000 } }, 'lead')
      Usage.add(acc, 'worker', 'luna', { usage = { input_tokens = 40000, cached_tokens = 20000, output_tokens = 4000, total_tokens = 44000 } }, 'worker')
      Usage.add(acc, 'consultation', 'sol', { usage = { input_tokens = 2000, cached_tokens = 0, output_tokens = 200, total_tokens = 2200 } }, 'consultation')

      -- Pass a single scalar multiplier on purpose -> MUST NOT be applied across heterogeneous models!
      local cost = RoutingLedger.build_cost(acc, { rates = rates, multiplier = 3 })
      assert.is_true(cost.heterogeneous_models)
      assert.is_nil(cost.multiplier_units)
      assert.are.equal('monetary_estimated', cost.cost_confidence)
      assert.are.equal(1, cost.consultation_requests)
      assert.is_truthy(cost.by_model.sol and cost.by_model.luna)
      -- Reasoning tokens (400) included inside output_tokens (1000) must NOT be double-counted:
      -- Sol lead + consult: uncached in (5k+2k)*15 + cached 5k*1.5 + out 1.2k*75 = (105 + 7.5 + 90)/1e3 USD = $0.2025 = 20.25cr
      -- Luna worker: uncached in 20k*0.5 + cached 20k*0.05 + out 4k*2 = (10 + 1 + 8)/1e3 USD = $0.019 = 1.90cr
      assert.is_true(math.abs(cost.credits - 22.15) < 0.01, 'expected 22.15 credits, got ' .. tostring(cost.credits))

      -- Missing usage telemetry must NEVER be treated as complete/free
      local acc_missing = Usage.new()
      Usage.add(acc_missing, 'builder', 'sol', { content = 'ok' }, 'builder')
      local cost_inc = RoutingLedger.build_cost(acc_missing, { rates = rates })
      assert.is_true(cost_inc.cost_incomplete)
      assert.are.equal(1, cost_inc.missing_usage_requests)
      assert.are.not_equal('monetary_estimated', cost_inc.cost_confidence)
      -- Incomplete cost must NOT allow credits cost_basis comparison
      assert.are.equal('tokens', RoutingLedger.select_cost_basis({ cost, cost_inc }))

      -- Execution stats MUST keep Sol single and Sol Lead + Luna Worker strictly separate
      local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
      local p_sol = ExecutionProfile.new({ topology = 'single_strong', models = { primary = 'sol' } })
      local p_lead = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = 'sol', lead = 'sol', worker = 'luna' } })
      ledger:append({ kind = 'actual', empirical = true, task_id = 'T1', task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = p_sol.id, initial_profile_id = p_sol.id, topology = 'single_strong', outcome = 'completed', quality = 0.92, quality_scale = 'objective_verified', cost = { credits = 45.0, tokens_billed_eq = 20000 } })
      ledger:append({ kind = 'actual', empirical = true, task_id = 'T2', task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = p_lead.id, initial_profile_id = p_lead.id, topology = 'lead_worker', outcome = 'completed', quality = 0.88, quality_scale = 'objective_verified', cost = { credits = 22.15, tokens_billed_eq = 30000 } })
      -- Post-hoc estimate & partial must stay separated from empirical execution_stats
      ledger:append({ kind = 'estimate', empirical = false, task_id = 'T2', task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = p_lead.id, quality = 0.10 })
      ledger:append({ kind = 'partial', empirical = false, boundary = 'consultation', task_id = 'T2', task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = p_lead.id, quality = 0.99 })

      local estats = ledger:execution_stats({ task_class = 'feature', difficulty = 'medium' })
      assert.are.equal(1, estats[p_sol.id].n_empirical)
      assert.are.equal(1, estats[p_lead.id].n_empirical)
      assert.is_true(math.abs(estats[p_sol.id].avg_credits - 45.0) < 0.01)
      assert.is_true(math.abs(estats[p_lead.id].avg_credits - 22.15) < 0.01)
      assert.is_true(math.abs(estats[p_lead.id].avg_quality - 0.88) < 0.01)
      clean()
    end)

    it('runs Method C counterfactual branching with explicit alternative Execution Profile in isolated worktree without mutating live workspace', function()
      local root, clean = tmpdir({ git = true })
      local fpath = root .. '/app.lua'
      local fd = assert(io.open(fpath, 'wb'))
      fd:write('return { ok = false }\n')
      fd:close()
      vim.system({ 'git', '-C', root, 'add', '-A' }):wait()
      vim.system({ 'git', '-C', root, 'commit', '-q', '-m', 'init' }):wait()

      local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
      local sched = EvalScheduler.new()
      local rates = {
        sol = { input = 15.0, cached = 1.5, output = 75.0 },
        luna = { input = 0.5, cached = 0.05, output = 2.0 },
      }

      local saw_consult_in_branch = false
      local branch_backend = Mock.new(function(_, _, req)
        if req.role == 'consultation' then
          saw_consult_in_branch = true
          return {
            content = '{"status":"answer","decision":"set ok = true","rationale":"requested fix","assumptions":[],"scope":["app.lua"]}',
            usage = { input_tokens = 1000, output_tokens = 80, total_tokens = 1080 },
          }
        end
        if not saw_consult_in_branch then
          return {
            tool_calls = { { name = 'consult', arguments = { category = 'design_decision', question = 'Confirm ok value' } } },
            usage = { input_tokens = 1500, output_tokens = 90, total_tokens = 1590 },
          }
        end
        return {
          tool_calls = { { name = 'write_file', arguments = { path = 'app.lua', content = 'return { ok = true }\n' } } },
          usage = { input_tokens = 1800, output_tokens = 100, total_tokens = 1900 },
        }
      end)
      -- Second turn after write_file finishes
      local orig_ask = branch_backend.ask
      local write_done = false
      branch_backend.ask = function(self, req)
        if req.role ~= 'consultation' and write_done then
          return { content = 'Fixed app.lua', usage = { input_tokens = 2000, output_tokens = 60, total_tokens = 2060 } }
        end
        local res = orig_ask(self, req)
        if res and res.tool_calls and res.tool_calls[1] and res.tool_calls[1].name == 'write_file' then
          write_done = true
        end
        return res
      end

      local alt_profile = ExecutionProfile.new({
        topology = 'consultative',
        models = { primary = 'luna', consultant = 'sol' },
        consultation_enabled = true,
      })
      local res, err = Counterfactual.run_branch({
        root = root,
        prompt = 'Set ok = true in app.lua',
        alternative_profile = alt_profile,
        config = Config.defaults(),
        backend = branch_backend,
        rates = rates,
        ledger = ledger,
        scheduler = sched,
        verify_fn = function(wt_dir)
          local f = io.open(wt_dir .. '/app.lua', 'rb')
          local txt = f and f:read('*a') or ''
          if f then
            f:close()
          end
          return txt:find('ok = true', 1, true) ~= nil, 'verified in worktree'
        end,
      })
      assert.is_nil(err)
      assert.is_truthy(res and res.record)
      assert.is_true(saw_consult_in_branch)
      assert.are.equal('branch', res.record.kind)
      assert.are.equal('consultative', res.record.topology)
      assert.are.equal(alt_profile.id, res.record.initial_profile_id)
      assert.are.equal('completed', res.record.outcome)
      assert.is_true(res.record.cost.credits > 0)
      -- Live workspace MUST remain completely untouched!
      assert.are.equal('return { ok = false }\n', h.read(fpath))
      clean()
    end)

    it('runs the 6-policy x 7-category Execution Routing evaluation suite deterministically in mock mode with Pareto frontier', function()
      local report = ExecEval.run({ mode = 'mock' })
      assert.are.equal('mock', report.mode)
      assert.are.equal(6, #report.policies)
      assert.is_true(#report.pareto_frontier >= 1)
      local by_id = {}
      for _, p in ipairs(report.policies) do
        by_id[p.policy_id] = p
        assert.are.equal(7, p.tasks_total)
        assert.is_true(p.total_monetary_credits > 0)
      end
      -- Consultative and Bidirectional_Lead actually used consultation and beat Fixed_Cheap on quality
      assert.is_true(by_id.Consultative.consultations > 0)
      assert.is_true(by_id.Bidirectional_Lead.consultations > 0)
      assert.is_true(by_id.Consultative.avg_quality > by_id.Fixed_Cheap.avg_quality)
      -- Consultative is substantially cheaper in monetary credits than Fixed_Strong
      assert.is_true(by_id.Consultative.total_monetary_credits < by_id.Fixed_Strong.total_monetary_credits)
      -- Fixed_Lead recorded duplicate investigation reads that Bidirectional_Lead avoided
      assert.is_true(by_id.Fixed_Lead.duplicate_reads > by_id.Bidirectional_Lead.duplicate_reads)
      -- Zero duplicate ledger records: each policy recorded exactly 7 actual tasks
      for _, p in ipairs(report.policies) do
        assert.are.equal(7, p.ledger_actual_records)
        assert.are.equal(4, p.warmup.tasks_total)
        assert.are.equal(3, p.eval.tasks_total)
      end
      assert.is_false(report.live_executed)
      assert.are.equal('mock', report.backend_type)
    end)
  end)

  describe('Phase 5: Official Pricing, Unified Scales, Profile Auto-Loop, AssignmentSpec & Live Eval', function()
    it('evaluates per-request long-context tiers (not cumulative tokens), honors user rates, and re-evaluates historical records', function()
      local Pricing = require('coagent.agent.pricing')
      assert.is_truthy(Pricing.META.source_url:find('models%-and%-pricing', 1, false))
      assert.is_truthy(Pricing.META.fetched_at and Pricing.META.version)

      -- Backend ID normalization maps provider/date/hyphen variants to official catalog
      local r_norm, src_norm, key_norm = Pricing.resolve('anthropic/claude-sonnet-4-6-20260217', nil, nil)
      assert.are.equal('builtin_table', src_norm)
      assert.are.equal('claude-sonnet-4.6', key_norm)
      assert.are.equal(3.00, r_norm.input)
      assert.is_nil(r_norm.long_context) -- official GitHub Docs: Default only (Not applicable)

      local r_sol, src_sol, key_sol = Pricing.resolve('openai/gpt-6-2-sol-20261001', nil, nil)
      assert.are.equal('builtin_table', src_sol)
      assert.are.equal('gpt-6.2-sol', key_sol)
      assert.are.equal(2.00, r_sol.input)
      assert.are.equal(272000, r_sol.long_context.threshold_input_tokens)

      -- User usage.rates ALWAYS overrides built-in catalog
      local r_user, src_user = Pricing.resolve('gpt-6.2-sol', { ['gpt-6.2-sol'] = { input = 1.0, output = 5.0 } })
      assert.are.equal('user_rates', src_user)
      assert.are.equal(1.0, r_user.input)

      -- Per-request long-context tier check on GPT-6.2 Sol (threshold > 272,000):
      -- 3 separate requests x 100K input = 300K cumulative (> 272K!), STILL default tier!
      local acc_multi_short = Usage.new()
      for _ = 1, 3 do
        Usage.add(acc_multi_short, 'builder', 'gpt-6.2-sol', {
          usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 1000, total_tokens = 101000 },
        })
      end
      local cost_short = RoutingLedger.build_cost(acc_multi_short, {})
      assert.is_nil(cost_short.long_context_requests)
      -- 3 * (100k*2 + 1k*10)/1e6 USD = $0.63 = 63.0 credits
      assert.is_true(math.abs(cost_short.credits - 63.0) < 0.05, 'expected 63.0cr, got ' .. tostring(cost_short.credits))

      -- 1 single request with 300K input (> 272K threshold) -> long_context tier ($4 in, $15 out)
      local acc_one_long = Usage.new()
      Usage.add(acc_one_long, 'builder', 'gpt-6.2-sol', {
        usage = { input_tokens = 300000, cached_tokens = 0, output_tokens = 1000, total_tokens = 301000 },
      })
      local cost_long = RoutingLedger.build_cost(acc_one_long, {})
      assert.are.equal(1, cost_long.long_context_requests)
      -- (300k*4 + 1k*15)/1e6 USD = $1.215 = 121.5 credits
      assert.is_true(math.abs(cost_long.credits - 121.5) < 0.05, 'expected 121.5cr, got ' .. tostring(cost_long.credits))

      -- Historical re-evaluation under updated rates preserves execution-time cost snapshot
      local reeval = Pricing.reevaluate_cost(cost_long, {
        ['gpt-6.2-sol'] = {
          input = 1.5,
          output = 8.0,
          long_context = { threshold_input_tokens = 272000, input = 3.0, output = 12.0 },
        },
      })
      assert.are.equal('per_request_complete', reeval.basis)
      assert.are.equal('exact_any_threshold', reeval.reeval_precision)
      assert.is_true(reeval.exact_tiers)
      assert.are.equal(cost_long.credits, reeval.original_credits)
      -- (300k*3 + 1k*12)/1e6 USD = $0.912 = 91.2 credits
      assert.is_true(math.abs(reeval.credits - 91.2) < 0.05, 'expected 91.2cr, got ' .. tostring(reeval.credits))
    end)

    it('unifies monetary cost scale across empirical & cold-start profiles and distinguishes empirical vs prior estimates', function()
      local root, clean = tmpdir()
      local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
      local cfg = vim.tbl_deep_extend('force', Config.defaults(), {
        usage = {
          rates = {
            sol = { input = 15.0, cached = 1.5, output = 75.0 },
            luna = { input = 0.5, cached = 0.05, output = 2.0 },
          },
        },
        routing = {
          mode = 'adaptive',
          candidates = { 'sol', 'luna' },
          explore_rate = 0,
          execution = { enabled = true, objective = 'balanced' },
        },
      })

      -- Cold start: zero empirical observations -> unified monetary credits scale via priors
      local d_cold = ExecutionRouter.select_profile({
        config = cfg,
        rt_cfg = cfg.routing,
        roles = { builder_model = 'sol', final_check = 'off' },
        prompt = 'Implement parser feature',
        default_model = 'sol',
        candidates = { 'sol', 'luna' },
        ledger = ledger,
      })
      assert.are.equal('credits', d_cold.cost_basis)
      assert.are.equal('prior_monetary_estimate', d_cold.cost_source)
      assert.is_nil(d_cold.empirical_credits)
      assert.is_true((d_cold.prior_credits or 0) > 0)
      assert.is_true((d_cold.cost_uncertainty or 0) >= 0.4)

      -- Once empirical runs accumulate for lead_worker, empirical credits dominate & uncertainty drops
      local lw = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = 'sol', lead = 'sol', worker = 'luna', consultant = 'sol' }, consultation_enabled = true, dynamic_transition = true })
      local ss = ExecutionProfile.new({ topology = 'single_strong', models = { primary = 'sol' }, consultation_enabled = false, dynamic_transition = true })
      for i = 1, 5 do
        ledger:append({ kind = 'actual', empirical = true, task_id = 'S' .. i, task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = ss.id, initial_profile_id = ss.id, topology = 'single_strong', outcome = 'completed', quality = 0.90, quality_scale = 'objective_verified', cost = { credits = 40.0, tokens_billed_eq = 20000 } })
        ledger:append({ kind = 'branch', empirical = true, comparability = 'exact', task_id = 'S' .. i, task_class = 'feature', difficulty = 'medium', model_id = 'sol', profile_id = lw.id, initial_profile_id = lw.id, topology = 'lead_worker', outcome = 'completed', quality = 0.91, quality_scale = 'objective_verified', cost = { credits = 12.0, tokens_billed_eq = 22000 } })
      end

      local d_warm = ExecutionRouter.select_profile({
        config = cfg,
        rt_cfg = cfg.routing,
        roles = { builder_model = 'sol', final_check = 'off' },
        prompt = 'Implement parser feature',
        default_model = 'sol',
        candidates = { 'sol', 'luna' },
        ledger = ledger,
      })
      assert.are.equal('credits', d_warm.cost_basis)
      assert.are.equal('lead_worker', d_warm.profile.topology)
      assert.are.equal('empirical_credits', d_warm.cost_source)
      assert.is_true(math.abs(d_warm.empirical_credits - 12.0) < 0.01)
      assert.is_true(d_warm.cost_uncertainty < d_cold.cost_uncertainty)
      clean()
    end)

    it('closes the profile-level auto counterfactual loop: Sol single vs Sol Lead + Luna Worker (same primary model) updates next task routing', function()
      local root, clean = tmpdir({ git = true })
      local fd = assert(io.open(root .. '/work.txt', 'wb'))
      fd:write('v0\n')
      fd:close()
      vim.system({ 'git', '-C', root, 'add', '-A' }):wait()
      vim.system({ 'git', '-C', root, 'commit', '-q', '-m', 'init' }):wait()

      local saw_branch_lead_worker = false
      local saw_control_single_strong = false
      local task2_lead_ran = false
      local t1_steps = 0
      local backend = Mock.new(function(_, _, req)
        local has_worker = vim.tbl_contains(tool_names(req.tools), 'worker')
        if req.eval_branch then
          if req.role == 'routing_control' and not has_worker then
            saw_control_single_strong = true
            return { content = 'control sol single done', usage = { input_tokens = 12000, cached_tokens = 0, output_tokens = 1200, total_tokens = 13200 } }
          end
          if has_worker and not saw_branch_lead_worker then
            saw_branch_lead_worker = true
            return {
              tool_calls = { { name = 'worker', arguments = { task = 'Update work.txt cleanly' } } },
              usage = { input_tokens = 2000, cached_tokens = 0, output_tokens = 200, total_tokens = 2200 },
            }
          end
          if req.role == 'worker' then
            return { content = 'worker done cleanly', usage = { input_tokens = 5000, cached_tokens = 0, output_tokens = 500, total_tokens = 5500 } }
          end
          return { content = 'branch verified', usage = { input_tokens = 2500, cached_tokens = 1500, output_tokens = 150, total_tokens = 2650 } }
        end
        if has_worker then
          task2_lead_ran = true
          return { content = 'lead_worker executed task 2', usage = { input_tokens = 2000, cached_tokens = 0, output_tokens = 150, total_tokens = 2150 } }
        end
        t1_steps = t1_steps + 1
        if t1_steps == 1 then
          return { tool_calls = { { name = 'read_file', arguments = { path = 'work.txt' } } }, usage = { input_tokens = 6000, cached_tokens = 0, output_tokens = 400, total_tokens = 6400 } }
        elseif t1_steps == 2 then
          return { tool_calls = { { name = 'write_file', arguments = { path = 'work.txt', content = 'v1\n' } } }, usage = { input_tokens = 8000, cached_tokens = 2000, output_tokens = 600, total_tokens = 8600 } }
        end
        return { content = 'sol single completed task 1', usage = { input_tokens = 12000, cached_tokens = 4000, output_tokens = 1500, total_tokens = 13500 } }
      end)
      backend.models = function()
        return {
          { id = 'sol', name = 'Sol', provider = 'copilot', vision = true },
          { id = 'luna', name = 'Luna', provider = 'copilot', vision = true },
        }
      end

      local cfg = h.config(root, {
        model = 'sol',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        usage = {
          rates = {
            sol = { input = 15.0, cached = 1.5, output = 75.0 },
            luna = { input = 0.5, cached = 0.05, output = 2.0 },
          },
        },
        routing = {
          mode = 'adaptive',
          candidates = { 'sol', 'luna' },
          dir = root .. '/rt',
          explore_rate = 0,
          ucb_c = 0.05,
          eval_budget = {
            auto_branch = true,
            sync_eval = true,
            cooldown_tasks = 0,
            min_voi = 0.10,
            max_share = 0.60, -- allow both branch + paired control on a 1-task test session
            control_rate = 1.0, -- force control rerun to verify full profile restoration
            max_calls_per_session = 10,
          },
          execution = {
            enabled = true,
            objective = 'balanced',
            profiles = { single = true, lead_worker = true, consultative = false },
            dynamic_transition = true,
            model_initiated_consultation = true,
          },
        },
      })

      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      -- Task 1 (high-difficulty multi-step refactor task): cold-start safety
      -- keeps baseline `single_strong` (Sol single), then Method A + EvalScheduler
      -- automatically branch-evaluates `lead_worker` (SAME primary model `sol`,
      -- DIFFERENT topology!) + control (`single_strong`)!
      local hi_prompt_1 = 'Refactor multi-file concurrency handling across worker modules and state stores. ' .. string.rep('Preserve backward compatibility and test every edge case. ', 12)
      local hi_prompt_2 = 'Refactor another multi-file concurrency subsystem across parser modules and caches. ' .. string.rep('Preserve backward compatibility and test every edge case. ', 12)
      assert.are.equal('COMPLETED', run_done(ctrl, hi_prompt_1).state)
      assert.is_true(vim.wait(6000, function()
        return (ctrl._routing_eval_inflight or 0) == 0
      end, 10), 'auto counterfactual branch + control timed out')
      assert.are.equal('single_strong', ctrl.last_routing_record.topology)
      assert.is_true(saw_branch_lead_worker, 'auto counterfactual branch must execute lead_worker profile')
      assert.is_true(saw_control_single_strong, 'control run must restore original single_strong profile')

      -- Verify branch record was stored under lead_worker profile_id separately from single_strong
      local estats = ctrl:get_routing_ledger():execution_stats({ task_class = 'refactor' })
      local lw_stats, ss_stats = nil, nil
      for _, s in pairs(estats) do
        if s.topology == 'lead_worker' then
          lw_stats = s
        elseif s.topology == 'single_strong' then
          ss_stats = s
        end
      end
      assert.is_truthy(lw_stats and lw_stats.n_branch >= 1)
      assert.is_truthy(ss_stats and ss_stats.n_actual >= 1)
      assert.is_true(lw_stats.avg_credits < ss_stats.avg_credits)

      -- Task 2 (same high-difficulty refactor class): now that lead_worker is
      -- empirically verified cheaper at equal quality, ExecutionRouter automatically
      -- selects `lead_worker` on Task 2!
      assert.are.equal('COMPLETED', run_done(ctrl, hi_prompt_2).state)
      assert.are.equal('lead_worker', ctrl.last_routing_record.initial_profile_id:match('^([^|]+)|'))
      assert.is_true(task2_lead_ran)

      -- Also verify Luna single vs Luna + Sol Consultative automatic selection in EvalScheduler
      local sched = EvalScheduler.new({ rng = function() return 0.99 end })
      local p_luna = ExecutionProfile.new({ topology = 'single_cheap', models = { primary = 'luna' }, consultation_enabled = false })
      local p_cons = ExecutionProfile.new({ topology = 'consultative', models = { primary = 'luna', consultant = 'sol' }, consultation_enabled = true })
      local luna_actual = {
        id = 'A-luna',
        task_id = 'T-luna',
        task_class = 'bugfix',
        difficulty = 'medium',
        role = 'builder',
        model_id = 'luna',
        profile_id = p_luna.id,
        initial_profile_id = p_luna.id,
        topology = 'single_cheap',
        candidate_models = { 'luna', 'sol' },
        outcome = 'failed',
        quality = 0.35,
        cost = { credits = 0.5, tokens_billed_eq = 4000, retries = 2 },
      }
      local luna_est = ModelCritic.evaluate(luna_actual, {
        candidates = { 'luna', 'sol' },
        candidate_profiles = { p_luna, p_cons },
        execution_profile = p_luna,
        rates = cfg.usage.rates,
        tests_failed = true,
      })
      assert.are.equal(p_cons.id, luna_est.alternative_profile)
      local sd_luna = sched:decide(luna_actual, luna_est, {
        config = { mode = 'adaptive', eval_budget = { cooldown_tasks = 0, min_voi = 0.10, max_calls_per_session = 6 } },
        allow_branch = true,
        candidate_profiles = { p_luna, p_cons },
        primary_profile = p_luna,
        permitted_models = { 'luna', 'sol' },
      })
      assert.are.equal('branch', sd_luna.action)
      assert.are.equal(p_cons.id, sd_luna.alt_profile.id)
      clean()
    end)

    it('never auto-switches topology in observe/recommend/evaluate and blocks state-unchanged oscillation while allowing post-progress transitions', function()
      local root, clean = tmpdir()
      local p_cheap = ExecutionProfile.new({ topology = 'single_cheap', models = { primary = 'luna' }, dynamic_transition = true })
      local p_strong = ExecutionProfile.new({ topology = 'single_strong', models = { primary = 'sol' }, dynamic_transition = true })

      for _, non_adaptive in ipairs({ 'observe', 'recommend', 'evaluate' }) do
        local ctrl = Agent.build({
          root = root,
          config = h.config(root, {
            model = 'luna',
            routing = {
              mode = non_adaptive,
              candidates = { 'luna', 'sol' },
              execution = { enabled = true, dynamic_transition = true },
            },
          }),
          backend = Mock.new({}),
        })
        ctrl.task = {
          execution_profile = p_cheap,
          routing_decision = { candidate_profiles = { p_cheap, p_strong }, task_class = 'bugfix', difficulty = 'high' },
          fail_counts = { a = 3 },
        }
        local res = ExecutionRouter.evaluate_transition(ctrl, { action = 'escalate', consultant_recommended = true })
        assert.is_false(res.approved, 'mode=' .. non_adaptive .. ' must NEVER auto-switch')
      end

      -- State-based anti-oscillation in adaptive mode
      local ctrl = Agent.build({
        root = root,
        config = h.config(root, {
          model = 'luna',
          usage = { rates = { sol = { input = 15, output = 75 }, luna = { input = 0.5, output = 2 } } },
          routing = {
            mode = 'adaptive',
            candidates = { 'luna', 'sol' },
            execution = { enabled = true, dynamic_transition = true },
          },
        }),
        backend = Mock.new({}),
      })
      ctrl.task = {
        execution_profile = p_cheap,
        edit_seq = 0,
        checks = {},
        steps = 2,
        tool_calls = 1,
        started = vim.uv.hrtime() / 1e6,
        waiting_ms = 0,
        denials = 0,
        usage = Usage.new(),
        routing_decision = { candidate_profiles = { p_cheap, p_strong }, task_class = 'bugfix', difficulty = 'high' },
        execution_state = { transitions = 0, cache_invalidations = 0, visited_states = {} },
        execution_trajectory = {},
      }
      -- First switch luna -> sol approved
      local r1 = ExecutionRouter.evaluate_transition(ctrl, { action = 'escalate', consultant_recommended = true })
      assert.is_true(r1.approved)
      ExecutionRouter.apply_transition(ctrl, { action = 'escalate', target_profile = r1.target_profile, reason = 'complex' })
      -- Immediate bounce back sol -> luna under UNCHANGED state (edit_seq=0) MUST be blocked!
      local r2 = ExecutionRouter.evaluate_transition(ctrl, { action = 'switch_topology', target_topology = 'single_cheap' })
      assert.is_false(r2.approved)
      assert.is_truthy(r2.reason:find('anti%-oscillation', 1, false), r2.reason)
      -- After real workspace progress (edit_seq advances), returning to cheaper topology is permitted!
      ctrl.task.edit_seq = 2
      local r3 = ExecutionRouter.evaluate_transition(ctrl, { action = 'switch_topology', target_topology = 'single_cheap' })
      assert.is_true(r3.approved, tostring(r3.reason))
      clean()
    end)

    it('supports AssignmentSpec in worker, persists in CTX-ASSIGNMENT across consultation/resume, and records telemetry', function()
      local root = h.workspace({ ['mod.lua'] = 'return { v = 1 }\n' })
      local worker_brief_1 = nil
      local ctx_assignment_text = nil
      local ln, wn = 0, 0
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'consultation' then
          return {
            content = vim.json.encode({
              status = 'answer',
              decision = 'Return table with v = 2 and strict = true',
              rationale = 'Honors Lead fixed design decision.',
              assumptions = {},
              scope = { 'mod.lua' },
            }),
          }
        elseif req.role == 'worker' then
          wn = wn + 1
          if wn == 1 then
            worker_brief_1 = messages[1].content
            return { tool_calls = { { name = 'task_board', arguments = { action = 'read', id = 'CTX-ASSIGNMENT' } } } }
          elseif wn == 2 then
            ctx_assignment_text = messages[#messages].content
            return { tool_calls = { { name = 'consult', arguments = { category = 'design_decision', question = 'Confirm return table shape' } } } }
          elseif wn == 3 then
            return { tool_calls = { { name = 'write_file', arguments = { path = 'mod.lua', content = 'return { v = 2, strict = true }\n' } } } }
          end
          return { content = 'Completed AssignmentSpec cleanly.' }
        end
        ln = ln + 1
        if ln == 1 then
          return {
            tool_calls = {
              {
                name = 'worker',
                arguments = {
                  assignment_spec = {
                    objective = 'Upgrade mod.lua to v2 safely',
                    intent = 'Ensure callers receive explicit strict flag',
                    scope = { 'mod.lua' },
                    context_refs = { 'CTX-REQUEST' },
                    constraints = { 'Keep module pure Lua' },
                    design_decisions = { 'Export strict boolean flag' },
                    decision_boundaries = { 'Internal helper naming is up to worker' },
                    dependencies = { 'None' },
                    acceptance_criteria = { 'mod.lua returns { v = 2, strict = true }' },
                    verification_methods = { 'Load mod.lua and check v == 2' },
                    expected_output = 'Updated mod.lua',
                  },
                },
              },
            },
          }
        end
        return { content = 'Verified assignment.' }
      end)

      local cfg = h.config(root, {
        model = 'luna',
        mode = 'auto',
        auto = { workspaces = { root }, allow_edit = true, allow_write = true },
        roles = { preset = 'lead', lead_model = 'sol' },
        routing = { mode = 'observe', dir = root .. '/rt' },
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      assert.are.equal('COMPLETED', run_done(ctrl, 'Upgrade mod.lua').state)
      assert.is_truthy(worker_brief_1:find('Fixed Design Decisions', 1, true), worker_brief_1)
      assert.is_truthy(worker_brief_1:find('Worker Decision Boundaries', 1, true), worker_brief_1)
      assert.is_truthy(worker_brief_1:find('CTX%-REQUEST', 1, false), worker_brief_1)
      assert.is_truthy(ctx_assignment_text:find('Upgrade mod.lua to v2 safely', 1, true), tostring(ctx_assignment_text))
      assert.is_truthy(ctx_assignment_text:find('Internal helper naming is up to worker', 1, true), tostring(ctx_assignment_text))
      -- Linked telemetry on RoutingLedger
      local rec = ctrl.last_routing_record
      assert.is_truthy(rec and type(rec.assignment_specs) == 'table' and #rec.assignment_specs == 1)
      assert.is_true(rec.assignment_specs[1].spec.structured)
      assert.are.equal(1, rec.assignment_specs[1].consultations)
      assert.are.equal(1, rec.assignment_specs[1].files_changed)
    end)

    it('live eval mode uses the provided real backend (never Mock), fails honestly when unavailable, and prevents duplicate ledger records', function()
      -- 1. Live mode with unavailable backend must error honestly (never silently mock!)
      local ok_unavail, err_unavail = pcall(ExecEval.run, {
        mode = 'live',
        backend = {
          available = function()
            return false
          end,
        },
      })
      assert.is_false(ok_unavail)
      assert.is_truthy(tostring(err_unavail):find('real backend', 1, true))

      -- 2. Live mode with an explicit live-probe backend invokes THAT backend (never make_mock_backend!)
      local live_calls = 0
      local probe_backend = {
        ask = function(_, req)
          live_calls = live_calls + 1
          if live_calls == 1 then
            return {
              tool_calls = {
                {
                  id = 'live_tc_1',
                  name = 'read_file',
                  arguments = vim.json.encode({ path = 'src/range.lua' }),
                },
              },
              usage = { input_tokens = 1000, cached_tokens = 0, output_tokens = 60, total_tokens = 1060 },
            }
          elseif live_calls == 2 then
            return {
              tool_calls = {
                {
                  id = 'live_tc_2',
                  name = 'write_file',
                  arguments = vim.json.encode({
                    path = 'src/range.lua',
                    content = 'return function(n) local o={} if n<=0 then return o end for i=1,n do o[i]=i end return o end\n',
                  }),
                },
              },
              usage = { input_tokens = 1200, cached_tokens = 600, output_tokens = 120, total_tokens = 1320 },
            }
          end
          return {
            content = 'Fixed src/range.lua cleanly.',
            usage = { input_tokens = 1500, cached_tokens = 800, output_tokens = 80, total_tokens = 1580 },
          }
        end,
        models = function()
          return {
            { id = 'claude-sonnet-4.6', name = 'Sonnet', provider = 'copilot', vision = true },
            { id = 'gpt-5-mini', name = 'Mini', provider = 'copilot', vision = true },
          }
        end,
      }
      local live_report = ExecEval.run({
        mode = 'live',
        backend = probe_backend,
        conditions = { 'Fixed_Strong' },
        tasks = { ExecEval.TASKS[1] },
        strong_model = 'claude-sonnet-4.6',
        cheap_model = 'gpt-5-mini',
      })
      assert.is_true(live_report.live_executed)
      assert.are.equal('live', live_report.backend_type)
      assert.is_true(live_calls >= 2)
      assert.are.equal(1, live_report.policies[1].tasks_passed)
      assert.are.equal(1.0, live_report.policies[1].avg_quality)
      assert.are.equal(1, live_report.policies[1].ledger_actual_records)
      -- Built-in official pricing table priced claude-sonnet-4.6 even without custom rates!
      assert.is_true(live_report.policies[1].total_monetary_credits > 0)
    end)
  end)
end)
