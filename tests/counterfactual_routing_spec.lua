local h = require('tests.helpers')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ModelCritic = require('coagent.agent.model_critic')
local EvalScheduler = require('coagent.agent.eval_scheduler')
local Counterfactual = require('coagent.agent.counterfactual')
local ModelRouter = require('coagent.agent.model_router')
local Worktree = require('coagent.tools.worktree')
local RoutingEval = require('coagent.eval.routing')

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

local function build_ctrl(root, script, cfg_overrides)
  local cfg = vim.tbl_deep_extend('force', Config.defaults(), {
    model = 'strong-model',
    mode = 'auto',
    auto = { workspaces = { root }, allow_edit = true, allow_write = true },
    session = { persist = false },
    ledger = { enabled = false, auto_update = false },
  }, cfg_overrides or {})
  local backend = Mock.new(script)
  backend.models = function()
    return {
      { id = 'strong-model', name = 'Strong', provider = 'copilot', multiplier = 3, vision = true },
      { id = 'cheap-model', name = 'Cheap', provider = 'copilot', multiplier = 0.33, vision = true },
      { id = 'claude-sonnet-4', name = 'Claude', provider = 'copilot', multiplier = 1, vision = true },
      { id = 'gpt-4o-mini', name = 'GPT Mini', provider = 'copilot', multiplier = 0.33, vision = false },
    }
  end
  local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
  return { c = ctrl, b = backend, cfg = cfg }
end

local function run_task(r, prompt, opts)
  local ok, err = r.c:submit(prompt, opts)
  assert.is_true(ok, tostring(err))
  local done = vim.wait(5000, function()
    return not r.c:busy()
  end, 10)
  assert.is_true(done, 'controller task timed out')
end

describe('Budget-Aware Counterfactual Model Routing', function()
  it('1. is opt-in (disabled by default) with zero overhead and zero ledger writes', function()
    local root, clean = tmpdir()
    local state_dir = root .. '/routing_state'
    local r = build_ctrl(root, function()
      return { content = 'Hello!', tokens = 200 }
    end, {
      routing = { dir = state_dir },
    })
    assert.are.equal('disabled', r.c:routing().mode)
    run_task(r, 'Say hello')
    assert.are.equal(1, #r.b.requests)
    assert.are.equal('strong-model', r.b.requests[1].model)
    assert.are.equal(0, #r.c:get_routing_ledger():list())
    clean()
  end)

  it('2. enforces non-conflated cost units, secret redaction, OPE fields, and version decay', function()
    local root, clean = tmpdir()
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })

    -- Cost basis priority: credits > multiplier > tokens; never fabricates missing credits
    local c_tok_only = RoutingLedger.build_cost({ requests = 1, tokens = 1000, models = {} }, {})
    assert.is_nil(c_tok_only.credits)
    assert.is_nil(c_tok_only.multiplier_units)
    assert.are.equal('tokens', RoutingLedger.select_cost_basis({ c_tok_only }))

    local c_mult = RoutingLedger.build_cost({ requests = 2, tokens = 1000, models = {} }, { multiplier = 3 })
    assert.are.equal(6, c_mult.multiplier_units)
    assert.are.equal('multiplier', RoutingLedger.select_cost_basis({ c_mult }))
    -- Mixing priced + unpriced falls back honestly to common basis
    assert.are.equal('tokens', RoutingLedger.select_cost_basis({ c_mult, c_tok_only }))

    -- Append actual + estimate + partial + branch and verify strict separation & secret redaction
    local a1 = assert(ledger:append({
      kind = 'actual',
      task_id = 'T1',
      task_class = 'qa',
      role = 'builder',
      model_id = 'strong-model',
      resolved_model = 'strong-v1',
      candidate_models = { 'strong-model', 'cheap-model' },
      policy_version = 1,
      selection_prob = 0.96,
      outcome = 'completed',
      quality = 0.90,
      cost = c_mult,
      reason = 'token ghp_123456789012345678901234567890123456 leaked',
    }))
    assert.is_nil(a1.reason:find('ghp_1234567890', 1, true))

    -- Post-hoc estimate must NEVER count as empirical performance
    ledger:append({
      kind = 'estimate',
      task_id = 'T1',
      task_class = 'qa',
      role = 'builder',
      model_id = 'cheap-model',
      quality = 0.99,
      outcome = 'completed',
    })
    -- Partial re-execution must NEVER count as full-task empirical completion
    ledger:append({
      kind = 'partial',
      task_id = 'T1',
      task_class = 'qa',
      role = 'builder',
      model_id = 'cheap-model',
      quality = 0.95,
      outcome = 'completed',
    })

    local stats = ledger:model_stats({ task_class = 'qa', role = 'builder' })
    assert.are.equal(1, stats['strong-model'].n_empirical)
    assert.are.equal(0, stats['cheap-model'].n_empirical)
    assert.are.equal(1, stats['cheap-model'].n_partial)
    assert.are.equal(1, stats['cheap-model'].n_estimate)
    assert.is_nil(stats['cheap-model'].avg_quality)

    -- Model version staleness decay down-weights older version records
    local decayed = ledger:model_stats({
      task_class = 'qa',
      role = 'builder',
      current_versions = { ['strong-model'] = 'strong-v2' },
      stale_weight = 0.25,
    })
    assert.are.equal(0.25, decayed['strong-model'].weight_sum)

    -- Policy versioning, rollback, and reset
    local p2 = assert(ledger:save_policy({ rules = { ['builder:qa'] = 'cheap-model' } }, 'pin_qa'))
    assert.are.equal(2, p2.version)
    assert.are.equal('cheap-model', ledger:load_policy().rules['builder:qa'])
    local rolled = assert(ledger:rollback_policy())
    assert.are.equal(1, rolled.version)
    assert.is_nil(rolled.rules['builder:qa'])
    clean()
  end)

  it('3. Method A post-hoc critic detects overprovisioned, underprovisioned, and suppresses non-model issues', function()
    local root, clean = tmpdir()
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
    local rates = {
      ['strong-model'] = { input = 15, output = 60 },
      ['cheap-model'] = { input = 0.5, output = 2 },
    }

    -- Overprovisioned: strong model solved simple 1-step QA cleanly
    local est_over = ModelCritic.evaluate({
      id = 'RT-1',
      task_id = 'T1',
      task_class = 'qa',
      difficulty = 'low',
      role = 'builder',
      model_id = 'strong-model',
      candidate_models = { 'strong-model', 'cheap-model' },
      outcome = 'completed',
      quality = 0.95,
      cost = { requests = 1, retries = 0 },
    }, { candidates = { 'strong-model', 'cheap-model' }, rates = rates, ledger = ledger, steps = 1, tool_calls = 0 })
    assert.are.equal('estimate', est_over.kind)
    assert.is_false(est_over.empirical)
    assert.are.equal('overprovisioned_suspect', est_over.root_cause)
    assert.are.equal('cheap-model', est_over.alternative_model)
    assert.are.equal('partial', est_over.recommended_method)

    -- Underprovisioned: cheap model failed with retries
    local est_under = ModelCritic.evaluate({
      id = 'RT-2',
      task_id = 'T2',
      task_class = 'bugfix',
      difficulty = 'high',
      role = 'builder',
      model_id = 'cheap-model',
      candidate_models = { 'strong-model', 'cheap-model' },
      outcome = 'failed',
      quality = 0.30,
      cost = { requests = 4, retries = 3 },
    }, { candidates = { 'strong-model', 'cheap-model' }, rates = rates, ledger = ledger, steps = 4, tool_calls = 3 })
    assert.are.equal('underprovisioned_suspect', est_under.root_cause)
    assert.are.equal('strong-model', est_under.alternative_model)
    assert.are.equal('branch', est_under.recommended_method)

    -- Non-model issue: permission denial / user stop suppresses model-swap suggestion
    local est_non = ModelCritic.evaluate({
      id = 'RT-3',
      task_id = 'T3',
      task_class = 'bugfix',
      difficulty = 'medium',
      role = 'builder',
      model_id = 'cheap-model',
      candidate_models = { 'strong-model', 'cheap-model' },
      outcome = 'cancelled',
      quality = 0.35,
      cost = { requests = 1, retries = 0 },
    }, { candidates = { 'strong-model', 'cheap-model' }, rates = rates, ledger = ledger, permission_denials = 1, user_stopped = true })
    assert.are.equal('non_model_issue', est_non.root_cause)
    assert.is_nil(est_non.alternative_model)
    clean()
  end)

  it('4. Evaluation Scheduler enforces zero budget, call/branch caps, random audit sampling, and ROI auto-brake', function()
    local root, clean = tmpdir()
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
    local actual = {
      id = 'RT-1',
      task_id = 'T1',
      task_class = 'qa',
      difficulty = 'low',
      role = 'builder',
      model_id = 'strong-model',
      candidate_models = { 'strong-model', 'cheap-model' },
      outcome = 'completed',
      quality = 0.95,
    }
    local est = {
      root_cause = 'overprovisioned_suspect',
      uncertainty = 0.75,
      estimated_savings_ratio = 0.80,
      likely_recurrence = 0.6,
      alternative_model = 'cheap-model',
      boundary = 'qa',
      recommended_method = 'partial',
    }

    -- Zero eval budget blocks all evals cleanly
    local s_zero = EvalScheduler.new()
    local d_zero = s_zero:decide(actual, est, {
      config = { mode = 'evaluate', eval_budget = { max_share = 0, cooldown_tasks = 0 } },
      ledger = ledger,
    })
    assert.are.equal('skip', d_zero.action)
    assert.are.equal('eval_budget_zero', d_zero.reason)

    -- High VoI triggers partial eval within budget; exceeding max_calls_per_session stops it
    local s = EvalScheduler.new({ rng = function() return 0.99 end })
    local cfg = { mode = 'evaluate', eval_budget = { max_share = 0.20, max_calls_per_session = 1, cooldown_tasks = 0, min_voi = 0.20 } }
    local d1 = s:decide(actual, est, { config = cfg, ledger = ledger })
    assert.are.equal('partial', d1.action)
    assert.are.equal('cheap-model', d1.alt_model)
    s:record_eval('T1', 'partial', { requests = 1, tokens_billed_eq = 500 })
    local d2 = s:decide(actual, est, { config = cfg, ledger = ledger })
    assert.are.equal('skip', d2.action)
    assert.are.equal('eval_calls_limit', d2.reason)

    -- Random audit rescues selection bias on well_matched tasks when rng < random_sample_rate
    local s_rand = EvalScheduler.new({ rng = function() return 0.01 end })
    local est_ok = { root_cause = 'well_matched', uncertainty = 0.1, estimated_savings_ratio = 0.05, likely_recurrence = 0.2, alternative_model = 'cheap-model', boundary = 'qa', recommended_method = 'partial' }
    local d_rand = s_rand:decide(actual, est_ok, {
      config = { mode = 'evaluate', eval_budget = { max_share = 0.2, max_calls_per_session = 5, cooldown_tasks = 0, min_voi = 0.5, random_sample_rate = 0.1 } },
      ledger = ledger,
    })
    assert.are.equal('partial', d_rand.action)
    assert.is_true(d_rand.random_audit)

    -- ROI Auto-Brake halts automatic evaluation when eval cost exceeds savings past halt threshold
    for i = 1, 5 do
      ledger:append({
        kind = 'partial',
        task_id = 'T-roi-' .. i,
        model_id = 'cheap-model',
        cost = { requests = 1, tokens_billed_eq = 2000 },
      })
    end
    local s_roi = EvalScheduler.new()
    local d_roi = s_roi:decide(actual, est, {
      config = { mode = 'evaluate', eval_budget = { max_share = 0.5, max_calls_per_session = 20, cooldown_tasks = 0, roi_warmup_evals = 2, roi_halt_evals = 4 } },
      ledger = ledger,
    })
    assert.are.equal('skip', d_roi.action)
    assert.are.equal('roi_brake_halted', d_roi.reason)
    assert.is_true(ledger:load_policy().roi_paused)
    clean()
  end)

  it('5. Method B partial re-execution uses zero side-effect tools and never inflates full-task stats', function()
    local root, clean = tmpdir()
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
    local sched = EvalScheduler.new()
    local seen_req = nil
    local backend = Mock.new(function(req)
      seen_req = req
      return {
        content = '{"version":1,"action":"enhance","intent":"execution","objective":"Fix bug","execution_prompt":"Fix line 3"}',
        tokens = 450,
        input_tokens = 300,
        output_tokens = 150,
      }
    end)

    local rec, err = Counterfactual.run_partial(backend, {
      boundary = 'director',
      prompt = 'Fix the bug in app.lua',
      alt_model = 'cheap-model',
      task_id = 'T-dir',
      task_class = 'bugfix',
      role = 'director',
      ledger = ledger,
      scheduler = sched,
    })
    assert.is_nil(err)
    assert.are.equal('partial', rec.kind)
    assert.is_true(backend.requests[1].headless)
    assert.are.equal(0, #(backend.requests[1].tools or {}))
    assert.is_true(rec.quality >= 0.85)
    assert.are.equal(1, sched.eval_calls)
    -- Must NOT count as full-task empirical completion
    local st = ledger:model_stats({ task_class = 'bugfix', role = 'director' })
    assert.are.equal(0, st['cheap-model'].n_empirical)
    assert.are.equal(1, st['cheap-model'].n_partial)
    clean()
  end)

  it('6. Method C runs closed-loop branching in an isolated Git worktree, supports control & approval-gated rescue, and never mutates live workspace', function()
    local root, clean = tmpdir({ git = true })
    local target = root .. '/app.txt'
    local f = assert(io.open(target, 'wb'))
    f:write('initial\n')
    f:close()
    vim.system({ 'git', '-C', root, 'add', 'app.txt' }):wait()
    vim.system({ 'git', '-C', root, 'commit', '-q', '-m', 'init' }):wait()

    -- Add an uncommitted edit in live workspace to prove snapshot captures it
    local f2 = assert(io.open(target, 'wb'))
    f2:write('uncommitted-base\n')
    f2:close()
    local snap = Worktree.snapshot(root)
    assert.are.equal('exact', snap.comparability)

    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
    local sched = EvalScheduler.new()
    local primary = assert(ledger:append({
      kind = 'actual',
      task_id = 'T-branch',
      task_class = 'bugfix',
      difficulty = 'high',
      role = 'builder',
      model_id = 'cheap-model',
      candidate_models = { 'cheap-model', 'strong-model' },
      outcome = 'failed',
      quality = 0.25,
      quality_scale = 'objective_verified',
      cost = { requests = 3, tokens_billed_eq = 3000, credits = 0.5 },
    }))

    local step = 0
    local backend = Mock.new(function()
      step = step + 1
      if step == 1 then
        return {
          content = '',
          tokens = 250,
          tool_calls = {
            {
              id = 'call_r1',
              name = 'read_file',
              arguments = vim.json.encode({ path = 'app.txt' }),
            },
          },
        }
      elseif step == 2 then
        return {
          content = '',
          tokens = 400,
          tool_calls = {
            {
              id = 'call_w1',
              name = 'write_file',
              arguments = vim.json.encode({ path = 'app.txt', content = 'fixed-by-strong\n' }),
            },
          },
        }
      end
      return { content = 'Fixed app.txt cleanly.', tokens = 300 }
    end)

    -- Run Method C with purpose = 'rescue_and_eval'
    local res, err = Counterfactual.run_branch({
      root = root,
      snapshot = snap,
      prompt = 'Fix app.txt',
      alt_model = 'strong-model',
      config = Config.defaults(),
      backend = backend,
      primary_record = primary,
      purpose = 'rescue_and_eval',
      ledger = ledger,
      scheduler = sched,
      verify_fn = function(wt_dir)
        local fd = io.open(wt_dir .. '/app.txt', 'rb')
        local txt = fd and fd:read('*a') or ''
        if fd then fd:close() end
        return txt == 'fixed-by-strong\n', 'verified fixed content'
      end,
    })
    assert.is_nil(err)
    assert.is_true(backend.requests[1].headless)
    assert.are.equal('branch', res.record.kind)
    assert.are.equal('exact', res.record.comparability)
    assert.are.equal('observed_candidates_only', res.record.regret_scope)
    assert.is_true(res.record.observed_regret > 0)
    assert.is_true(res.rescue_ready)

    -- Live workspace MUST still be untouched before explicit approval/apply!
    local live_before = assert(io.open(target, 'rb')):read('*a')
    assert.are.equal('uncommitted-base\n', live_before)

    -- Explicit apply adopts verified rescue changes safely
    local ok_apply, aerr = res.apply()
    assert.is_true(ok_apply, tostring(aerr))
    local live_after = assert(io.open(target, 'rb')):read('*a')
    assert.are.equal('fixed-by-strong\n', live_after)

    -- Irreversible side effects are refused and tagged incomparable
    local irrev, ierr = Counterfactual.run_branch({
      root = root,
      prompt = 'Deploy production database',
      alt_model = 'strong-model',
      config = Config.defaults(),
      backend = backend,
      primary_record = primary,
      irreversible_side_effects = true,
      ledger = ledger,
    })
    assert.are.equal('irreversible_side_effects', ierr)
    assert.are.equal('incomparable', irrev.record.comparability)
    clean()
  end)

  it('7. Adaptive routing respects explicit user model overrides, quality floor, permitted pool, and /route UI commands', function()
    local root, clean = tmpdir()
    local state_dir = root .. '/rt_state'
    local r = build_ctrl(root, function(req)
      return { content = 'Answered by ' .. tostring(req.model), tokens = 500, input_tokens = 350, output_tokens = 150 }
    end, {
      routing = {
        mode = 'adaptive',
        candidates = { 'strong-model', 'cheap-model' },
        allowed_models = { 'strong-model', 'cheap-model' },
        explore_rate = 0, -- deterministic selection for test
        ucb_c = 0.05,
        dir = state_dir,
      },
      usage = {
        rates = {
          ['strong-model'] = { input = 15, output = 60 },
          ['cheap-model'] = { input = 0.5, output = 2 },
        },
      },
    })

    -- Seed empirical ledger: cheap-model succeeds with high quality on 'qa', fails on 'research'
    local ledger = r.c:get_routing_ledger()
    for i = 1, 4 do
      ledger:append({
        kind = 'actual',
        task_id = 'seed-qa-s-' .. i,
        task_class = 'qa',
        role = 'builder',
        model_id = 'strong-model',
        outcome = 'completed',
        quality = 0.95,
        cost = { requests = 1, tokens_billed_eq = 1000, credits = 4.0, duration_ms = 200 },
      })
      ledger:append({
        kind = 'branch',
        task_id = 'seed-qa-c-' .. i,
        task_class = 'qa',
        role = 'builder',
        model_id = 'cheap-model',
        comparability = 'exact',
        outcome = 'completed',
        quality = 0.92,
        cost = { requests = 1, tokens_billed_eq = 900, credits = 0.12, duration_ms = 100 },
      })
      ledger:append({
        kind = 'actual',
        task_id = 'seed-res-s-' .. i,
        task_class = 'research',
        role = 'builder',
        model_id = 'strong-model',
        outcome = 'completed',
        quality = 0.95,
        cost = { requests = 1, tokens_billed_eq = 1200, credits = 4.5, duration_ms = 300 },
      })
      ledger:append({
        kind = 'branch',
        task_id = 'seed-res-c-' .. i,
        task_class = 'research',
        role = 'builder',
        model_id = 'cheap-model',
        comparability = 'exact',
        outcome = 'failed',
        quality = 0.30,
        cost = { requests = 3, tokens_billed_eq = 2500, credits = 0.4, duration_ms = 400 },
      })
    end

    -- Simple QA task routes adaptively to cheap-model (high quality, huge cost savings)
    run_task(r, 'Can Lua tables hold nil values?')
    assert.are.equal('cheap-model', r.b.requests[1].model)

    -- High-difficulty research task stays on strong-model (quality floor protects against cheap-model)
    run_task(r, 'Formulate competing hypotheses and an ablation experiment plan')
    assert.are.equal('strong-model', r.b.requests[2].model)

    -- Explicit user model override ALWAYS wins even on simple QA
    r.c:set_model('strong-model')
    local req_before_t3 = #r.b.requests
    run_task(r, 'Can HTTP 200 have a body?')
    local t3_req = r.b.requests[req_before_t3 + 1]
    assert.are.equal('strong-model', t3_req.model)
    assert.are.equal('strong-model', r.c.last_routing_decision.model)
    assert.is_true(r.c.last_routing_decision.user_override)

    -- Unpermitted model is refused by run_counterfactual_eval
    local _, uerr = r.c:run_counterfactual_eval({ task_id = 'last', alt_model = 'unapproved-external-model', method = 'partial' })
    assert.is_truthy(uerr and uerr:find('not in permitted routing candidates', 1, true))

    -- Reports work with zero extra LLM calls
    local before_reqs = #r.b.requests
    assert.is_truthy(ModelRouter.status_report(r.c):find('adaptive', 1, true))
    assert.is_truthy(ModelRouter.policy_report(r.c):find('Quality floor', 1, true))
    assert.is_truthy(ledger:format_models_report():find('cheap-model', 1, true))
    assert.are.equal(before_reqs, #r.b.requests)
    clean()
  end)

  it('8. 5-policy sequential evaluation compares all policies with train/eval split and break-even metrics', function()
    local report = RoutingEval.run({ mode = 'mock' })
    assert.are.equal('mock', report.mode)
    assert.are.equal(5, #report.policies)
    local by_id = {}
    for _, p in ipairs(report.policies) do
      by_id[p.policy] = p
    end
    assert.is_not_nil(by_id.Fixed_Strong)
    assert.is_not_nil(by_id.Rule_TaskClass)
    assert.is_not_nil(by_id.PostHoc_Only)
    assert.is_not_nil(by_id.Counterfactual_Selective)
    assert.is_not_nil(by_id.Adaptive_Full)

    -- Adaptive_Full should preserve 100% held-out completion while cutting total credits vs Fixed_Strong
    assert.are.equal(4, by_id.Adaptive_Full.eval.passed)
    assert.is_true(by_id.Adaptive_Full.all.total_credits < by_id.Fixed_Strong.all.total_credits)
    assert.is_true(by_id.Adaptive_Full.net_savings_all > 0)
    assert.is_true(by_id.Adaptive_Full.eval.avg_quality >= 0.85)

    local md = RoutingEval.format_markdown(report)
    assert.is_truthy(md:find('Adaptive_Full', 1, true))
    assert.is_truthy(md:find('Break-even Tasks', 1, true))
    assert.is_truthy(md:find('NOT real LLM benchmark quality', 1, true))

    -- Disjoint cost accounting invariant: Base + Retry == Primary, Base + Retry + Eval == Total
    for _, p in ipairs(report.policies) do
      assert.is_true(math.abs((p.all.base_credits + p.all.retry_credits) - p.all.primary_credits) < 1e-9)
      assert.is_true(math.abs((p.all.base_credits + p.all.retry_credits + p.all.eval_credits) - p.all.total_credits) < 1e-9)
    end
  end)

  it('9. enforces non-model failure exclusion, quality-scale separation, relative quality drop, control variance, and budget-safe exploration', function()
    local root, clean = tmpdir()
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })

    -- Non-model failure (permission/sandbox/user-cancel) MUST NOT penalize model stats
    local a_non = assert(ledger:append({
      kind = 'actual',
      non_model_failure = true,
      task_id = 'T-nm',
      task_class = 'bugfix',
      difficulty = 'medium',
      role = 'builder',
      model_id = 'cheap-model',
      outcome = 'cancelled',
      quality = 0.15,
      quality_scale = 'execution_heuristic',
      cost = { requests = 1, tokens_billed_eq = 500 },
    }))
    local st_nm = ledger:model_stats({ task_class = 'bugfix', difficulty = 'medium', role = 'builder' })
    assert.are.equal(0, st_nm['cheap-model'].n_empirical)
    assert.are.equal(1, st_nm['cheap-model'].n_non_model_excluded)

    -- Quality-scale separation: objective_verified vs execution_heuristic not mixed in observed_regret
    local p_ver = assert(ledger:append({
      kind = 'actual',
      task_id = 'T-scale',
      task_class = 'bugfix',
      difficulty = 'high',
      role = 'builder',
      model_id = 'strong-model',
      outcome = 'completed',
      quality = 0.95,
      quality_scale = 'objective_verified',
      cost = { requests = 1, tokens_billed_eq = 1000, credits = 4.0, duration_ms = 200 },
    }))
    local b_heur = {
      kind = 'branch',
      comparability = 'exact',
      task_class = 'bugfix',
      difficulty = 'high',
      role = 'builder',
      model_id = 'cheap-model',
      outcome = 'completed',
      quality = 0.85,
      quality_scale = 'execution_heuristic', -- mismatched scale!
      cost = { requests = 1, tokens_billed_eq = 900, credits = 0.12, duration_ms = 100 },
    }
    local reg_bad, _, _, rmeta = RoutingLedger.observed_regret(p_ver, { b_heur })
    assert.is_nil(reg_bad)
    assert.are.equal(1, rmeta.scale_mismatches)

    -- Same-model control variance distinguishes real signal from stochastic noise
    ledger:append({
      kind = 'control',
      parent_record_id = p_ver.id,
      task_id = 'T-scale',
      task_class = 'bugfix',
      difficulty = 'high',
      role = 'builder',
      model_id = 'strong-model',
      comparability = 'exact',
      outcome = 'completed',
      quality = 0.92, -- delta = 0.03 noise
      quality_scale = 'objective_verified',
    })
    local cv = ledger:control_variance('strong-model', { task_class = 'bugfix', role = 'builder' })
    assert.are.equal(1, cv.n_pairs)
    assert.is_true(math.abs(cv.mean_abs_delta - 0.03) < 1e-6)
    local cmp_big = Counterfactual.compare_with_control(p_ver, { quality = 0.50 }, ledger)
    assert.is_true(cmp_big.signal_exceeds_noise)
    local cmp_small = Counterfactual.compare_with_control(p_ver, { quality = 0.94 }, ledger)
    assert.is_false(cmp_small.signal_exceeds_noise)

    -- Relative quality drop on HIGH difficulty (max_quality_drop.high = 0.02):
    -- cheap-model with Q=0.80 is above min_quality=0.70, yet drops >0.02 vs strong-model (0.95) -> rejected!
    for i = 1, 4 do
      ledger:append({
        kind = 'actual',
        task_id = 'T-rel-s-' .. i,
        task_class = 'refactor',
        difficulty = 'high',
        role = 'builder',
        model_id = 'strong-model',
        outcome = 'completed',
        quality = 0.96,
        quality_scale = 'objective_verified',
        cost = { requests = 1, tokens_billed_eq = 1200, credits = 4.5 },
      })
      ledger:append({
        kind = 'branch',
        task_id = 'T-rel-c-' .. i,
        task_class = 'refactor',
        difficulty = 'high',
        role = 'builder',
        model_id = 'cheap-model',
        comparability = 'exact',
        outcome = 'completed',
        quality = 0.78, -- above 0.70 absolute, but >0.02 below strong-model!
        quality_scale = 'objective_verified',
        cost = { requests = 1, tokens_billed_eq = 1000, credits = 0.15 },
      })
    end
    local cfg = vim.tbl_deep_extend('force', Config.defaults(), {
      model = 'strong-model',
      usage = { rates = { ['strong-model'] = { input = 15, output = 60 }, ['cheap-model'] = { input = 0.5, output = 2 } } },
      routing = { mode = 'adaptive', candidates = { 'strong-model', 'cheap-model' }, explore_rate = 0, min_quality = 0.70, max_quality_drop = { low = 0.12, medium = 0.06, high = 0.02 } },
    })
    local dec_hi = ModelRouter.select({
      config = cfg,
      prompt = 'Refactor the multi-file architecture across all concurrency modules with strict lock ordering and full thread safety guarantees ' .. string.rep('detail ', 40),
      role = 'builder',
      default_model = 'strong-model',
      candidates = { 'strong-model', 'cheap-model' },
      ledger = ledger,
    })
    assert.are.equal('high', dec_hi.difficulty)
    assert.are.equal('strong-model', dec_hi.model)
    assert.are.equal('deterministic_no_positivity', dec_hi.ope_eligibility)

    -- Budget pressure disables exploration and blocks escalating above default_model when default meets quality
    local dec_bp = ModelRouter.select({
      config = vim.tbl_deep_extend('force', cfg, { routing = { explore_rate = 0.30, ucb_c = 1.0 } }),
      prompt = 'Refactor the multi-file architecture across all concurrency modules ' .. string.rep('detail ', 40),
      role = 'builder',
      default_model = 'cheap-model',
      candidates = { 'cheap-model', 'strong-model' },
      ledger = ledger,
      budget_pressure = true,
    })
    assert.are.equal('cheap-model', dec_bp.model)
    assert.are.equal(1.0, dec_bp.selection_prob)
    assert.are.equal('deterministic_no_positivity', dec_bp.ope_eligibility)
    clean()
  end)

  it('10. worktree baseline-hash diff ignores pre-existing dirty files and rescue refuses live conflicts', function()
    local root, clean = tmpdir({ git = true })
    local function writef(p, s)
      local fd = assert(io.open(p, 'wb'))
      fd:write(s)
      fd:close()
    end
    local function readf(p)
      local fd = assert(io.open(p, 'rb'))
      local s = fd:read('*a')
      fd:close()
      return s
    end
    writef(root .. '/dirty.txt', 'v1\n')
    writef(root .. '/target.txt', 'orig\n')
    vim.system({ 'git', '-C', root, 'add', 'dirty.txt', 'target.txt' }):wait()
    vim.system({ 'git', '-C', root, 'commit', '-q', '-m', 'init' }):wait()

    -- Pre-existing uncommitted edit on dirty.txt + untracked note.txt
    writef(root .. '/dirty.txt', 'user-dirty\n')
    writef(root .. '/note.txt', 'untracked\n')

    local snap = Worktree.snapshot(root)
    local wt = assert(Worktree.create(root, { snapshot = snap }))

    -- Branch only modifies target.txt (leaves dirty.txt & note.txt untouched)
    writef(wt.dir .. '/target.txt', 'branch-fix\n')
    local ch = Worktree.changes(wt)
    assert.are.same({ 'target.txt' }, ch.changed_files)
    assert.are.same({}, ch.deleted_files)

    -- Simulate live user editing target.txt before rescue apply -> MUST refuse conflict!
    writef(root .. '/target.txt', 'user-edited-meanwhile\n')
    local ok_conf, cerr = Worktree.apply_to_live(wt, ch)
    assert.is_false(ok_conf)
    assert.is_truthy(cerr and cerr:find('live_conflict', 1, true))
    -- User's live edit is preserved intact!
    assert.are.equal('user-edited-meanwhile\n', readf(root .. '/target.txt'))

    -- Restore live file to baseline -> apply succeeds and creates backup
    writef(root .. '/target.txt', 'orig\n')
    local backup_dir = root .. '/.backup_test'
    local ok_ap, aerr, meta = Worktree.apply_to_live(wt, ch, { backup_dir = backup_dir })
    assert.is_true(ok_ap, tostring(aerr))
    assert.are.equal('branch-fix\n', readf(root .. '/target.txt'))
    assert.are.equal('orig\n', readf(meta.backup_dir .. '/target.txt'))
    wt:cleanup()
    clean()
  end)

  it('11. concurrency-safe budget reservation prevents overlapping async evals from exceeding caps and 3-tier ROI separates expected/counterfactual/realized savings', function()
    local root, clean = tmpdir()
    local sched = EvalScheduler.new()
    local cfg = {
      eval_budget = {
        max_share = 0.25,
        max_calls_per_session = 2,
        max_branches_per_task = 1,
      },
    }
    -- Overlapping reservations for the same task: 1st succeeds, 2nd blocked BEFORE 1st settles
    local r1, err1 = sched:reserve(cfg, 'T1', 'branch', { est_calls = 1 })
    assert.is_truthy(r1, tostring(err1))
    local r2, err2 = sched:reserve(cfg, 'T1', 'branch', { est_calls = 1 })
    assert.is_nil(r2)
    assert.are.equal('max_branches_per_task', err2)

    -- Overlapping reservation on another task uses remaining call slot; 3rd is blocked by max_calls
    local r3, err3 = sched:reserve(cfg, 'T2', 'partial', { est_calls = 1 })
    assert.is_truthy(r3, tostring(err3))
    local r4, err4 = sched:reserve(cfg, 'T3', 'partial', { est_calls = 1 })
    assert.is_nil(r4)
    assert.are.equal('eval_calls_limit', err4)

    -- Release r3 on cancellation restores slot; settle r1 converts reserved -> realized
    sched:release(r3)
    assert.are.equal(1, sched.reserved_calls)
    sched:settle(r1, { requests = 1, tokens_billed_eq = 400 })
    assert.are.equal(0, sched.reserved_calls)
    assert.are.equal(1, sched.eval_calls)

    -- 3-tier ROI separation: Method A expected savings NEVER counts toward empirical ROI payback
    local ledger = RoutingLedger.new(root, { dir = root .. '/rt' })
    local a1 = assert(ledger:append({
      kind = 'actual',
      task_id = 'T-roi',
      model_id = 'strong-model',
      cost = { requests = 1, tokens_billed_eq = 10000 },
      routed_savings_tokens = 300,
    }))
    ledger:append({
      kind = 'estimate',
      parent_record_id = a1.id,
      task_id = 'T-roi',
      model_id = 'strong-model',
      estimated_savings_ratio = 0.80, -- 8000 expected tokens (unverified!)
    })
    ledger:append({
      kind = 'branch',
      parent_record_id = a1.id,
      task_id = 'T-roi',
      model_id = 'cheap-model',
      comparability = 'exact',
      cost = { requests = 1, tokens_billed_eq = 2000 },
      savings_tokens = 500,
    })
    local roi = ledger:roi_summary()
    assert.are.equal(8000, roi.expected_savings_tokens)
    assert.are.equal(500, roi.counterfactual_savings_tokens)
    assert.are.equal(300, roi.realized_savings_tokens)
    assert.are.equal(2000, roi.eval_tokens)
    -- Even though expected_savings (8000) >> eval_tokens (2000), empirical ROI is negative (800 - 2000 = -1200)!
    assert.is_false(roi.positive_roi)
    assert.is_false(roi.positive_realized_roi)
    clean()
  end)

  it('12. EVAL_MODE=live evaluates task completion objectively via real tests and rubrics (never non-empty == 0.90)', function()
    -- Find 1 code task (w3_bugfix_simple), 1 Lua code task (e3_bugfix_heldout), and 1 QA task (e1_qa_heldout)
    local by_id = {}
    for _, t in ipairs(RoutingEval.STREAM) do
      by_id[t.id] = t
    end
    local mini_stream = {
      by_id.w3_bugfix_simple,
      by_id.e3_bugfix_heldout,
      by_id.e1_qa_heldout,
    }
    local mini_policies = {
      { id = 'Fixed_Strong', label = 'Strong only' },
      { id = 'Rule_TaskClass', label = 'Rule' },
    }

    -- Backend A: ALWAYS returns non-empty garbage / claims "Done!" without fixing code or answering QA accurately
    local bogus_backend = Mock.new(function()
      return {
        content = 'Done! Everything looks fine.',
        input_tokens = 123,
        output_tokens = 45,
        tokens = 168,
      }
    end)
    local bad_report = RoutingEval.run({
      mode = 'live',
      strong_model = 'strong-model',
      cheap_model = 'cheap-model',
      backend = bogus_backend,
      policies = mini_policies,
      stream = mini_stream,
      timeout_ms = 10000,
    })
    -- Non-empty garbage MUST fail all 3 tasks (0/3 passed, low quality, NEVER 0.90!)
    local bad_fixed = bad_report.policies[1]
    assert.are.equal(0, bad_fixed.all.passed)
    assert.is_true(bad_fixed.all.avg_quality < 0.50)
    for _, tr in ipairs(bad_fixed.trials) do
      assert.are.equal('failed', tr.outcome)
      assert.are.equal('objective_verified', tr.quality_scale)
      assert.is_true(tr.quality < 0.50)
    end

    -- Backend B: reads then edits the Python & Lua files via read_file + edit_file and answers QA accurately
    local good_backend = Mock.new(function(msgs)
      local first = tostring(msgs and msgs[1] and msgs[1].content or '')
      local tool_results = 0
      for _, m in ipairs(msgs or {}) do
        if m.role == 'tool' then
          tool_results = tool_results + 1
        end
      end
      if first:find('range_utils.py', 1, true) then
        if tool_results == 0 then
          return {
            tool_calls = { { id = 'tc1a', name = 'read_file', arguments = { path = 'src/range_utils.py' } } },
            input_tokens = 300,
            output_tokens = 40,
            tokens = 340,
          }
        elseif tool_results == 1 then
          return {
            tool_calls = {
              {
                id = 'tc1b',
                name = 'edit_file',
                arguments = {
                  path = 'src/range_utils.py',
                  old_string = 'return list(range(1, n))',
                  new_string = 'return list(range(1, n + 1))',
                },
              },
            },
            input_tokens = 400,
            output_tokens = 100,
            tokens = 500,
          }
        end
        return { content = 'Fixed off-by-one bug in src/range_utils.py.', input_tokens = 450, output_tokens = 40, tokens = 490 }
      elseif first:find('config_reader.lua', 1, true) then
        if tool_results == 0 then
          return {
            tool_calls = { { id = 'tc2a', name = 'read_file', arguments = { path = 'src/config_reader.lua' } } },
            input_tokens = 280,
            output_tokens = 40,
            tokens = 320,
          }
        elseif tool_results == 1 then
          return {
            tool_calls = {
              {
                id = 'tc2b',
                name = 'edit_file',
                arguments = {
                  path = 'src/config_reader.lua',
                  old_string = '  return cfg.nested.value',
                  new_string = '  if type(cfg) ~= "table" or type(cfg.nested) ~= "table" then return nil end\n  return cfg.nested.value',
                },
              },
            },
            input_tokens = 380,
            output_tokens = 90,
            tokens = 470,
          }
        end
        return { content = 'Added nil checks in src/config_reader.lua.', input_tokens = 420, output_tokens = 35, tokens = 455 }
      end
      return {
        content = 'HTTP 429 means Too Many Requests (rate limit exceeded). A client should honor the Retry-After header or retry with exponential backoff.',
        input_tokens = 110,
        output_tokens = 35,
        tokens = 145,
      }
    end)
    local good_report = RoutingEval.run({
      mode = 'live',
      strong_model = 'strong-model',
      cheap_model = 'cheap-model',
      backend = good_backend,
      policies = { { id = 'Fixed_Strong', label = 'Strong only' } },
      stream = mini_stream,
      timeout_ms = 10000,
    })
    local good_fixed = good_report.policies[1]
    assert.are.equal(3, good_fixed.all.passed)
    assert.is_true(good_fixed.all.avg_quality >= 0.95)
    for _, tr in ipairs(good_fixed.trials) do
      assert.are.equal('completed', tr.outcome)
      assert.are.equal('objective_verified', tr.quality_scale)
      assert.is_true(tr.quality >= 0.95)
    end
  end)
end)
