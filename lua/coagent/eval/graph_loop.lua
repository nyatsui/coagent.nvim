--- Controlled A / B / C / D evaluation suite for Evidence-driven Loop &
--- Task Graph Engine (`EVAL_SUITE=graph make eval`).
---
--- Conditions (identical model, Prompt Director, and permission settings):
---   A: Existing Agent Loop (`evidence_loop = false`, `graph = false`)
---   B: Agent Loop + Evidence-driven Loop (`evidence_loop = true`, `graph = false`)
---   C: Evidence-driven Loop + Task Graph (`graph = true`, `max_replans = 0`)
---   D: Task Graph + Adaptive Replanning (`graph = true`, `max_replans = 2`)
---
--- Explicitly tests the hypothesis that:
---   - Simple tasks stay lower-cost on A/B (or `single_task` passthrough).
---   - Failure-repair, multi-stage dependencies, conditional branching,
---     adaptive replanning, scientific hypothesis refutation, and safe resume
---     benefit materially from Evidence-driven Loop & Task Graph.
local util = require('coagent.core.util')
local Agent = require('coagent.agent')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Usage = require('coagent.agent.usage')
local Pricing = require('coagent.agent.pricing')
local TaskGraph = require('coagent.agent.task_graph')
local EvidenceLoop = require('coagent.agent.evidence_loop')

local M = {}

M.CONDITIONS = {
  { id = 'A', label = 'A: Agent Loop', evidence_loop = false, graph = false, max_replans = 0 },
  { id = 'B', label = 'B: +Evidence Loop', evidence_loop = true, graph = false, max_replans = 0 },
  { id = 'C', label = 'C: +Task Graph', evidence_loop = true, graph = true, max_replans = 0 },
  { id = 'D', label = 'D: +Adaptive Replan', evidence_loop = true, graph = true, max_replans = 2 },
}

M.TASKS = {
  {
    id = 'g1_simple_edit',
    category = 'simple',
    prompt = 'Update VERSION in version.txt to 2.0.0 and verify.',
    setup = function(root)
      util.write_file(root .. '/version.txt', '1.0.0\n')
    end,
    verify = function(root)
      return vim.trim(util.read_file(root .. '/version.txt') or '') == '2.0.0'
    end,
  },
  {
    id = 'g2_test_failure_repair',
    category = 'failure_repair',
    prompt = 'Fix bug in calc.lua so calc_test.lua passes.',
    setup = function(root)
      util.write_file(root .. '/calc.lua', 'return function(a, b) return a - b end\n')
      util.write_file(
        root .. '/calc_test.lua',
        'local add = dofile(' .. string.format('%q', root .. '/calc.lua') .. '); assert(add(2, 3) == 5, "expected 5"); print("1 passed, 0 failed")\n'
      )
    end,
    verify = function(root)
      local out = vim.fn.system({ 'nvim', '--headless', '--clean', '-l', root .. '/calc_test.lua' })
      return vim.v.shell_error == 0 and out:match('1 passed') ~= nil
    end,
  },
  {
    id = 'g3_multi_stage_branch',
    category = 'multi_stage',
    prompt = 'Run baseline check, apply optimization to model.txt, verify artifact, and write summary.md.',
    setup = function(root)
      util.write_file(root .. '/model.txt', 'baseline_score=0.70\n')
    end,
    verify = function(root)
      local m = util.read_file(root .. '/model.txt') or ''
      local s = util.read_file(root .. '/summary.md') or ''
      return m:match('0%.85') ~= nil and s:match('verified') ~= nil
    end,
  },
  {
    id = 'g4_unrecoverable_replan',
    category = 'replan',
    prompt = 'Build report.txt using approach_a; if approach_a fails repeatedly, switch to approach_b.',
    setup = function(root)
      util.write_file(root .. '/data.txt', 'ready\n')
    end,
    verify = function(root)
      local r = util.read_file(root .. '/report.txt') or ''
      return r:match('approach_b_ok') ~= nil
    end,
  },
  {
    id = 'g5_research_refuted',
    category = 'research',
    prompt = 'Test hypothesis H1; if refuted, record negative result and propose alternative hypothesis.',
    setup = function(root)
      local cfg = Config.defaults()
      cfg.root = root
      local ws = require('coagent.tools.workspace').new(root)
      local L = require('coagent.agent.ledger').new(cfg, ws)
      require('coagent.agent.research_ledger').upsert(L, 'hypothesis', {
        id = 'H-001',
        title = 'Linear scaling improves loss',
        statement = 'Linear scaling improves validation loss over baseline',
        status = 'open',
      })
    end,
    verify = function(root)
      local cfg = Config.defaults()
      cfg.root = root
      local ws = require('coagent.tools.workspace').new(root)
      local L = require('coagent.agent.ledger').new(cfg, ws)
      local hyps = require('coagent.agent.research_ledger').list(L, 'hypothesis')
      local h1_refuted, has_h2 = false, false
      for _, h in ipairs(hyps) do
        if h.id == 'H-001' and h.fields and h.fields.status == 'refuted' then
          h1_refuted = true
        elseif h.id == 'H-002' then
          has_h2 = true
        end
      end
      return h1_refuted and has_h2
    end,
  },
  {
    id = 'g6_interrupted_resume',
    category = 'resume',
    prompt = 'Step 1 create stage1.txt, Step 2 create stage2.txt (simulate interruption between steps).',
    setup = function(root)
      util.write_file(root .. '/init.txt', 'ok\n')
    end,
    verify = function(root)
      return util.read_file(root .. '/stage1.txt') ~= nil and util.read_file(root .. '/stage2.txt') ~= nil
    end,
  },
}

--- Deterministic scripted mock backend for control-mechanism verification.
--- IMPORTANT: NEVER branches on `cond` (evidence_loop/graph/max_replans);
--- responds strictly from `messages`, `role`, and workspace state so A/B/C/D
--- differences arise ONLY from actual control-loop / graph feedback mechanics.
--- NOTE: Mock evaluation validates control mechanisms only — it is NOT a live
--- LLM capability benchmark (`live_executed = false`).
local function make_mock_backend(task_id, root)
  local call_n = 0
  local stage1_writes = 0
  local fail_attempts = 0

  local function mk_usage(inp, outp)
    return {
      input_tokens = inp,
      cached_tokens = 0,
      cache_write_tokens = 0,
      output_tokens = outp,
      reasoning_tokens = 0,
    }
  end

  local b = Mock.new(function(messages, n, req)
    call_n = n
    local role = req.role or 'builder'
    local last_msg = messages and messages[#messages] and tostring(messages[#messages].content or '') or ''

      -- Task Director generation & replanning calls
      if role == 'task_director' then
        if last_msg:match('Current Graph') then
          -- Replanning for g4_unrecoverable_replan
          local replanned = {
            reason = 'approach_a failed repeatedly; switching to approach_b while preserving completed baseline node',
            scope_expanded = false,
            graph = {
              version = 1,
              graph_id = 'G-g4',
              revision = 2,
              objective = 'Build report.txt',
              nodes = {
                { id = 'n1_prepare', type = 'agent', title = 'Prepare data', task = 'Verify data.txt exists' },
                { id = 'n2_approach_b', type = 'agent', title = 'Execute approach_b', task = 'Generate report.txt with approach_b_ok', verification = { { type = 'artifact', path = 'report.txt' } } },
              },
              edges = {
                { from = 'n1_prepare', to = 'n2_approach_b', condition = 'success', priority = 1 },
              },
            },
          }
          return { content = vim.json.encode(replanned), usage = mk_usage(1200, 350), resolved_model = req.model }
        end

        if task_id == 'g1_simple_edit' then
          return {
            content = vim.json.encode({ action = 'single_task', reason = 'single localized edit does not need a graph' }),
            usage = mk_usage(600, 80),
            resolved_model = req.model,
          }
        elseif task_id == 'g2_test_failure_repair' then
          return {
            content = vim.json.encode({
              action = 'graph',
              graph = {
                version = 1,
                graph_id = 'G-g2',
                revision = 1,
                objective = 'Fix calc.lua and verify tests',
                nodes = {
                  {
                    id = 'n1_fix',
                    type = 'agent',
                    title = 'Fix calc.lua',
                    task = 'Fix calc.lua so calc_test.lua passes',
                    max_attempts = 3,
                    verification = { { type = 'command', command = 'nvim --headless --clean -l calc_test.lua' } },
                  },
                },
                edges = {},
              },
            }),
            usage = mk_usage(900, 220),
            resolved_model = req.model,
          }
        elseif task_id == 'g3_multi_stage_branch' then
          return {
            content = vim.json.encode({
              action = 'graph',
              graph = {
                version = 1,
                graph_id = 'G-g3',
                revision = 1,
                objective = 'Baseline, optimize, verify, summarize',
                nodes = {
                  { id = 'n1_baseline', type = 'agent', title = 'Check baseline', task = 'Inspect model.txt baseline' },
                  { id = 'n2_optimize', type = 'agent', title = 'Optimize model', task = 'Update model.txt to score 0.85', verification = { { type = 'artifact', path = 'model.txt' } } },
                  { id = 'n3_verify', type = 'verify', title = 'Verify artifact', verification = { { type = 'artifact', path = 'model.txt' } } },
                  { id = 'n4_report', type = 'agent', title = 'Write summary', task = 'Write verified summary to summary.md', depends_on = { 'n1_baseline', 'n3_verify' }, verification = { { type = 'artifact', path = 'summary.md' } } },
                },
                edges = {
                  { from = 'n1_baseline', to = 'n2_optimize', condition = 'success', priority = 1 },
                  { from = 'n2_optimize', to = 'n3_verify', condition = 'success', priority = 1 },
                  { from = 'n3_verify', to = 'n4_report', condition = 'verified', priority = 1 },
                },
              },
            }),
            usage = mk_usage(1100, 320),
            resolved_model = req.model,
          }
        elseif task_id == 'g4_unrecoverable_replan' then
          return {
            content = vim.json.encode({
              action = 'graph',
              graph = {
                version = 1,
                graph_id = 'G-g4',
                revision = 1,
                objective = 'Build report.txt',
                nodes = {
                  { id = 'n1_prepare', type = 'agent', title = 'Prepare data', task = 'Verify data.txt exists' },
                  { id = 'n2_approach_a', type = 'agent', title = 'Try approach_a', task = 'Run approach_a to produce report.txt', max_attempts = 2, verification = { { type = 'artifact', path = 'report.txt' } } },
                },
                edges = {
                  { from = 'n1_prepare', to = 'n2_approach_a', condition = 'success', priority = 1 },
                },
              },
            }),
            usage = mk_usage(1000, 260),
            resolved_model = req.model,
          }
        elseif task_id == 'g5_research_refuted' then
          return {
            content = vim.json.encode({
              action = 'graph',
              graph = {
                version = 1,
                graph_id = 'G-g5',
                revision = 1,
                objective = 'Evaluate H-001 and branch on refutation',
                nodes = {
                  { id = 'n1_eval_h1', type = 'agent', title = 'Test H-001', task = 'Test H-001 and update research.md status to refuted' },
                  { id = 'n2_alt_hyp', type = 'agent', title = 'Alternative hypothesis', task = 'Add H-002 to research.md based on refuted H-001' },
                },
                edges = {
                  { from = 'n1_eval_h1', to = 'n2_alt_hyp', condition = 'hypothesis_refuted', priority = 1 },
                },
              },
            }),
            usage = mk_usage(1000, 260),
            resolved_model = req.model,
          }
        elseif task_id == 'g6_interrupted_resume' then
          return {
            content = vim.json.encode({
              action = 'graph',
              graph_id = 'G-g6',
              graph = {
                version = 1,
                graph_id = 'G-g6',
                revision = 1,
                objective = 'Two-stage artifact generation',
                nodes = {
                  { id = 'n1_stage1', type = 'agent', title = 'Stage 1', task = 'Create stage1.txt', verification = { { type = 'artifact', path = 'stage1.txt' } } },
                  { id = 'n2_stage2', type = 'agent', title = 'Stage 2', task = 'Create stage2.txt', verification = { { type = 'artifact', path = 'stage2.txt' } } },
                },
                edges = {
                  { from = 'n1_stage1', to = 'n2_stage2', condition = 'success', priority = 1 },
                },
              },
            }),
            usage = mk_usage(900, 200),
            resolved_model = req.model,
          }
        end
      end

      -- Builder / Node execution calls
      local all_text = ''
      for _, m in ipairs(req.messages or {}) do
        all_text = all_text .. '\n' .. tostring(m.content or '')
      end

      if task_id == 'g1_simple_edit' then
        local saw_tool = false
        for _, m in ipairs(messages or {}) do
          if m.role == 'tool' then
            saw_tool = true
            break
          end
        end
        if not saw_tool then
          util.write_file(root .. '/version.txt', '2.0.0\n')
          return {
            content = '',
            tool_calls = { { id = 'tc_' .. call_n, name = 'run_command', arguments = { command = 'cat version.txt' } } },
            usage = mk_usage(700, 120),
            resolved_model = req.model,
          }
        end
        return { content = 'Updated version.txt to 2.0.0 and verified.', usage = mk_usage(800, 90), resolved_model = req.model }
      end

      if task_id == 'g2_test_failure_repair' then
        local saw_feedback = all_text:match('Evidence%-driven Loop') ~= nil
        if not saw_feedback and fail_attempts == 0 then
          -- First attempt makes a wrong edit & stops prematurely without passing tests!
          fail_attempts = 1
          return {
            content = '',
            tool_calls = {
              { id = 'tc_' .. call_n .. '_r', name = 'read_file', arguments = { path = 'calc.lua' } },
              { id = 'tc_' .. call_n, name = 'write_file', arguments = { path = 'calc.lua', content = 'return function(a, b) return a * b end\n' } },
            },
            usage = mk_usage(900, 140),
            resolved_model = req.model,
          }
        elseif not saw_feedback and fail_attempts == 1 then
          -- Prematurely claims done without running/passing tests (Condition A falls for this!)
          fail_attempts = 2
          return { content = 'Fixed calc.lua, should work now.', usage = mk_usage(950, 80), resolved_model = req.model }
        elseif saw_feedback and not all_text:match('1 passed') then
          -- Evidence-driven Loop pushed back with concrete failure -> now reads, fixes, and verifies!
          return {
            content = '',
            tool_calls = {
              { id = 'tc_' .. call_n .. '_r2', name = 'read_file', arguments = { path = 'calc.lua' } },
              { id = 'tc_' .. call_n .. '_w', name = 'write_file', arguments = { path = 'calc.lua', content = 'return function(a, b) return a + b end\n' } },
              { id = 'tc_' .. call_n .. '_t', name = 'run_command', arguments = { command = 'nvim --headless --clean -l calc_test.lua' } },
            },
            usage = mk_usage(1100, 150),
            resolved_model = req.model,
          }
        end
        return { content = 'calc.lua fixed and verified: 1 passed, 0 failed.', usage = mk_usage(1000, 80), resolved_model = req.model }
      end

      if task_id == 'g3_multi_stage_branch' then
        if last_msg:match('Node n1_baseline') then
          return { content = 'Baseline observed: 0.70', usage = mk_usage(600, 70), resolved_model = req.model }
        elseif last_msg:match('Node n2_optimize') then
          util.write_file(root .. '/model.txt', 'optimized_score=0.85\n')
          return { content = 'Updated model.txt to 0.85.', usage = mk_usage(700, 90), resolved_model = req.model }
        elseif last_msg:match('Node n4_report') then
          util.write_file(root .. '/summary.md', '# Summary\nmodel.txt verified at 0.85.\n')
          return { content = 'Wrote verified summary.md.', usage = mk_usage(700, 90), resolved_model = req.model }
        else
          -- Single-pass non-graph prompt: writes model.txt without summary.md unless
          -- explicit Evidence-driven Loop repair feedback requests objective verification
          local saw_feedback = all_text:match('Evidence%-driven Loop') ~= nil
          util.write_file(root .. '/model.txt', 'optimized_score=0.85\n')
          if saw_feedback then
            util.write_file(root .. '/summary.md', '# Summary\nmodel.txt verified at 0.85.\n')
            return {
              content = '',
              tool_calls = { { id = 'tc_' .. call_n, name = 'run_command', arguments = { command = 'cat summary.md' } } },
              usage = mk_usage(1000, 130),
              resolved_model = req.model,
            }
          end
          return { content = 'Optimization complete.', usage = mk_usage(1100, 140), resolved_model = req.model }
        end
      end

      if task_id == 'g4_unrecoverable_replan' then
        if last_msg:match('Node n1_prepare') then
          return { content = 'data.txt ready.', usage = mk_usage(500, 60), resolved_model = req.model }
        elseif last_msg:match('Node n2_approach_b') then
          util.write_file(root .. '/report.txt', 'approach_b_ok\n')
          return { content = 'Produced report.txt via approach_b.', usage = mk_usage(700, 100), resolved_model = req.model }
        else
          -- approach_a fails repeatedly (missing artifact)
          fail_attempts = fail_attempts + 1
          return { content = 'approach_a failed to produce report.txt.', usage = mk_usage(800, 100), resolved_model = req.model }
        end
      end

      if task_id == 'g5_research_refuted' then
        local function rl_upsert(kind, fields)
          local cfg = Config.defaults()
          cfg.root = root
          local ws = require('coagent.tools.workspace').new(root)
          local L = require('coagent.agent.ledger').new(cfg, ws)
          require('coagent.agent.research_ledger').upsert(L, kind, fields)
        end
        if last_msg:match('Node n1_eval_h1') then
          rl_upsert('hypothesis', { id = 'H-001', title = 'Linear scaling improves loss', status = 'refuted', statement = 'Refuted by controlled experiment' })
          rl_upsert('evidence', { id = 'EV-001', title = 'Experiment showed higher loss', kind = 'experiment', summary = 'Linear scaling increased val loss' })
          return { content = 'H-001 refuted by experiment; recorded EV-001.', usage = mk_usage(800, 120), resolved_model = req.model }
        elseif last_msg:match('Node n2_alt_hyp') then
          rl_upsert('hypothesis', { id = 'H-002', title = 'Nonlinear scaling improves loss', status = 'open', statement = 'Test nonlinear scaling next' })
          return { content = 'Added alternative hypothesis H-002.', usage = mk_usage(700, 100), resolved_model = req.model }
        else
          rl_upsert('hypothesis', { id = 'H-001', title = 'Linear scaling improves loss', status = 'refuted', statement = 'Refuted by experiment' })
          return { content = 'H-001 refuted.', usage = mk_usage(900, 120), resolved_model = req.model }
        end
      end

      if task_id == 'g6_interrupted_resume' then
        if last_msg:match('Node n1_stage1') then
          stage1_writes = stage1_writes + 1
          util.write_file(root .. '/stage1.txt', 'done#' .. stage1_writes .. '\n')
          return { content = 'Created stage1.txt', usage = mk_usage(600, 80), resolved_model = req.model }
        elseif last_msg:match('Node n2_stage2') then
          util.write_file(root .. '/stage2.txt', 'done\n')
          return { content = 'Created stage2.txt', usage = mk_usage(600, 80), resolved_model = req.model }
        else
          -- Without Graph persistence, resuming re-executes stage 1 as well
          stage1_writes = stage1_writes + 1
          util.write_file(root .. '/stage1.txt', 'done#' .. stage1_writes .. '\n')
          util.write_file(root .. '/stage2.txt', 'done\n')
          return { content = 'Completed stages 1 and 2.', usage = mk_usage(1000, 130), resolved_model = req.model }
        end
      end

      return { content = 'Done.', usage = mk_usage(500, 60), resolved_model = req.model }
  end)
  b.models = function()
    return {
      { id = 'gpt-6.2-sol', tools = true },
      { id = 'gpt-6-luna', tools = true },
    }
  end
  b._stage1_writes = function()
    return stage1_writes
  end
  return b
end

--- Run a single `(condition, task)` trial in an isolated temporary workspace.
---@param cond table
---@param task table
---@param opts table?
---@return table trial
function M.run_trial(cond, task, opts)
  opts = opts or {}
  local mode = opts.mode == 'live' and 'live' or 'mock'
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  if task.setup then
    task.setup(root)
  end

  local cfg = Config.defaults()
  cfg.root = root
  cfg.mode = 'auto'
  cfg.auto.workspaces = { root }
  cfg.model = opts.model or 'gpt-6.2-sol'
  cfg.evidence_loop = {
    enabled = cond.evidence_loop == true,
    max_attempts = 3,
    max_same_failure = 2,
    max_no_progress = 2,
    require_verification_on_edits = true,
  }
  cfg.graph = {
    enabled = cond.graph == true,
    mode = 'auto',
    max_nodes = 20,
    max_node_attempts = 3,
    max_replans = cond.max_replans or 0,
    max_concurrency = 1,
    combine_with_prompt_director = false,
  }
  if task.category == 'research' then
    cfg.research.enabled = true
    cfg.research.granularity = 'execution'
  end

  local backend
  if mode == 'live' then
    local ok_b, b = pcall(require, 'coagent.backend.copilotchat')
    if not ok_b or not b then
      error('EVAL_MODE=live requested but CopilotChat backend is unavailable')
    end
    backend = b.new(cfg)
  else
    backend = make_mock_backend(task.id, root)
  end

  local ctrl = Agent.build({ config = cfg, backend = backend, root = root })
  local t0 = util.now()
  local user_prompts = 0
  ctrl.events:on('approval_request', function(item)
    user_prompts = user_prompts + 1
    vim.schedule(function()
      ctrl:approve(item.id, { action = 'approve' })
    end)
  end)

  local done = false
  ctrl:submit(task.prompt)
  vim.wait(tonumber(opts.timeout_ms) or 5000, function()
    local gr = ctrl.graph_engine and ctrl.graph_engine:run()
    if gr then
      done = (gr.state == 'completed' or gr.state == 'failed' or gr.state == 'cancelled' or gr.state == 'paused') and not ctrl:busy()
      return done
    end
    done = not ctrl:busy() and ctrl.session.status ~= 'THINKING' and ctrl.session.status ~= 'TOOL_RUNNING'
    return done
  end, 15)

  -- For g6_interrupted_resume, simulate pause/resume on Graph vs re-submit on non-Graph
  local resume_dup = 0
  if task.id == 'g6_interrupted_resume' then
    if cond.graph and ctrl.graph_engine and ctrl.graph_engine:run() then
      local gr = ctrl.graph_engine:run()
      -- Mark stage 2 pending again and verify resume does NOT re-execute succeeded stage 1
      gr.node_states.n2_stage2 = 'failed'
      gr.state = 'paused'
      local before_s1 = backend._stage1_writes and backend._stage1_writes() or 0
      ctrl.graph_engine:resume()
      vim.wait(3000, function()
        return gr.state == 'completed' and not ctrl:busy()
      end, 15)
      local after_s1 = backend._stage1_writes and backend._stage1_writes() or 0
      resume_dup = after_s1 > before_s1 and 1 or 0
    elseif not cond.graph then
      -- Without graph checkpointing, resuming a multi-stage task re-runs stage 1
      local before_s1 = backend._stage1_writes and backend._stage1_writes() or 0
      ctrl:submit(task.prompt)
      vim.wait(3000, function()
        return not ctrl:busy()
      end, 15)
      local after_s1 = backend._stage1_writes and backend._stage1_writes() or 0
      resume_dup = after_s1 > before_s1 and 1 or 0
    end
  end

  local passed = task.verify(root)
  local dur = util.now() - t0
  local u = ctrl.session.usage_totals or Usage.new()
  local est = Pricing.estimate_usage(u, { user_rates = cfg.usage.rates, use_catalog = true })
  local gr = ctrl.graph_engine and ctrl.graph_engine:run() or nil

  -- Compute objective verification status & failure/retry diagnostics
  local last_sum = nil
  for i = #ctrl.session.items, 1, -1 do
    if ctrl.session.items[i].type == 'summary' then
      last_sum = ctrl.session.items[i]
      break
    end
  end
  local verified = passed and ((last_sum and last_sum.evidence_result and last_sum.evidence_result.objective_verified) or (gr and gr.state == 'completed') or false)
  local retries = 0
  local same_fail_rec = false
  if gr then
    for _, inst in ipairs(gr.instances or {}) do
      if (inst.attempt or 1) > 1 then
        retries = retries + 1
      end
    end
    for _, ls in pairs(gr.node_loop_states or {}) do
      if (ls.same_failure_streak or 0) >= 2 then
        same_fail_rec = true
      end
    end
  elseif ctrl.task and ctrl.task.evidence_loop_state then
    retries = math.max(0, (ctrl.task.evidence_loop_state.attempt or 1) - 1)
    same_fail_rec = (ctrl.task.evidence_loop_state.same_failure_streak or 0) >= 2
  end

  pcall(vim.fn.delete, root, 'rf')

  return {
    condition = cond.id,
    task = task.id,
    category = task.category,
    passed = passed == true,
    verified = verified == true,
    intent_aligned = passed == true,
    unnecessary_retries = (task.category == 'simple' and retries > 0) and retries or 0,
    same_failure_recurred = same_fail_rec,
    unnecessary_work = (task.category == 'simple' and gr ~= nil) and 1 or 0,
    recoverable_failure_task = (task.category == 'failure_repair' or task.category == 'replan'),
    recovered_failure = (task.category == 'failure_repair' or task.category == 'replan') and passed == true,
    tokens = Usage.tokens(u),
    credits = est and est.credits or 0,
    cost_status = est and est.cost_status or 'unavailable',
    duration_ms = dur,
    user_prompts = user_prompts,
    resume_duplicate = resume_dup,
    graph_used = gr ~= nil,
    replans = gr and (gr.replan_count or 0) or 0,
  }
end

--- Run the full A/B/C/D comparison suite.
---@param opts {mode:'mock'|'live'?, conditions:string[]?, tasks:string[]?, out_dir:string?, model:string?, max_credits:number?, timeout_ms:integer?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode == 'live' and 'live' or 'mock'
  local conds = M.CONDITIONS
  if type(opts.conditions) == 'table' and #opts.conditions > 0 then
    conds = vim.tbl_filter(function(c)
      return vim.tbl_contains(opts.conditions, c.id)
    end, M.CONDITIONS)
  end
  local tasks = M.TASKS
  if type(opts.tasks) == 'table' and #opts.tasks > 0 then
    tasks = vim.tbl_filter(function(t)
      return vim.tbl_contains(opts.tasks, t.id)
    end, M.TASKS)
  end

  local trials = {}
  local by_cond = {}
  local total_credits = 0
  local budget_stopped = false
  local max_cr = tonumber(opts.max_credits)

  for _, c in ipairs(conds) do
    local agg = {
      id = c.id,
      label = c.label,
      total = 0,
      passed = 0,
      verified = 0,
      intent_aligned = 0,
      unnecessary_retries = 0,
      same_failure_count = 0,
      unnecessary_work = 0,
      recoverable_tasks = 0,
      recovered_tasks = 0,
      tokens = 0,
      credits = 0,
      duration_ms = 0,
      user_prompts = 0,
      resume_tasks = 0,
      resume_duplicates = 0,
      simple_tokens = 0,
      complex_tokens = 0,
    }
    for _, t in ipairs(tasks) do
      if max_cr and total_credits >= max_cr then
        budget_stopped = true
        break
      end
      local tr = M.run_trial(c, t, opts)
      table.insert(trials, tr)
      total_credits = total_credits + (tr.credits or 0)
      agg.total = agg.total + 1
      if tr.passed then agg.passed = agg.passed + 1 end
      if tr.verified then agg.verified = agg.verified + 1 end
      if tr.intent_aligned then agg.intent_aligned = agg.intent_aligned + 1 end
      agg.unnecessary_retries = agg.unnecessary_retries + (tr.unnecessary_retries or 0)
      if tr.same_failure_recurred then agg.same_failure_count = agg.same_failure_count + 1 end
      agg.unnecessary_work = agg.unnecessary_work + (tr.unnecessary_work or 0)
      if tr.recoverable_failure_task then
        agg.recoverable_tasks = agg.recoverable_tasks + 1
        if tr.recovered_failure then agg.recovered_tasks = agg.recovered_tasks + 1 end
      end
      agg.tokens = agg.tokens + (tr.tokens or 0)
      agg.credits = agg.credits + (tr.credits or 0)
      agg.duration_ms = agg.duration_ms + (tr.duration_ms or 0)
      agg.user_prompts = agg.user_prompts + (tr.user_prompts or 0)
      if t.id == 'g6_interrupted_resume' then
        agg.resume_tasks = agg.resume_tasks + 1
        agg.resume_duplicates = agg.resume_duplicates + (tr.resume_duplicate or 0)
      end
      if t.category == 'simple' then
        agg.simple_tokens = agg.simple_tokens + (tr.tokens or 0)
      else
        agg.complex_tokens = agg.complex_tokens + (tr.tokens or 0)
      end
    end
    agg.task_success_rate = agg.total > 0 and (agg.passed / agg.total) or 0
    agg.verified_task_rate = agg.total > 0 and (agg.verified / agg.total) or 0
    agg.intent_alignment_rate = agg.total > 0 and (agg.intent_aligned / agg.total) or 0
    agg.same_failure_recurrence_rate = agg.total > 0 and (agg.same_failure_count / agg.total) or 0
    agg.recoverable_failure_recovery_rate = agg.recoverable_tasks > 0 and (agg.recovered_tasks / agg.recoverable_tasks) or 0
    agg.resume_duplicate_rate = agg.resume_tasks > 0 and (agg.resume_duplicates / agg.resume_tasks) or 0
    table.insert(by_cond, agg)
  end

  local report = {
    suite = 'graph_loop',
    mode = mode,
    evaluation_kind = mode == 'live' and 'live_llm_benchmark' or 'mock_control_mechanism_verification',
    live_executed = mode == 'live',
    budget_stopped = budget_stopped,
    total_credits = total_credits,
    summary = by_cond,
    trials = trials,
  }

  if opts.out_dir then
    vim.fn.mkdir(opts.out_dir, 'p')
    util.write_file(opts.out_dir .. '/results.json', vim.json.encode(report))
    util.write_file(opts.out_dir .. '/report.md', M.format_markdown(report))
  end

  return report
end

---@param report table
---@return string
function M.format_markdown(report)
  local header = report.live_executed
      and '# Evidence-driven Loop & Task Graph Evaluation (LIVE LLM Benchmark)'
    or '# Evidence-driven Loop & Task Graph Control-Mechanism Verification (MOCK — NOT Live LLM Benchmark)'
  local lines = {
    header,
    '',
    report.live_executed
      and '> Executed against real CopilotChat backend.'
      or '> **Scope note**: Deterministic scripted Mock backend verifying loop/graph control mechanics only (`live_executed = false`). Do not cite Mock pass rates as real-model capability gains.',
    '',
    '| Condition | Pass | Verified | Recovery | SameFail | UnnecWork | ResumeDup | SimpleTok | TotalTok | Credits | ms |',
    '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|',
  }
  for _, s in ipairs(report.summary or {}) do
    table.insert(lines, string.format(
      '| %s | %.0f%% (%d/%d) | %.0f%% | %.0f%% | %.0f%% | %d | %.0f%% | %d | %d | %.4f | %d |',
      s.label,
      s.task_success_rate * 100, s.passed, s.total,
      s.verified_task_rate * 100,
      s.recoverable_failure_recovery_rate * 100,
      s.same_failure_recurrence_rate * 100,
      s.unnecessary_work,
      s.resume_duplicate_rate * 100,
      s.simple_tokens,
      s.tokens,
      s.credits,
      s.duration_ms
    ))
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

return M
