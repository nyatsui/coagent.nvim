-- Comprehensive verification of Official Copilot Pricing, Lossless Tier-Bucket
-- Accumulation, Cross-Subsystem Cost Unification, Price/Capability Separation,
-- Unknown-Cost Guards, and Non-Destructive Historical Price Re-evaluation.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local Pricing = require('coagent.agent.pricing')
local Usage = require('coagent.agent.usage')
local Monthly = require('coagent.agent.monthly')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ModelCritic = require('coagent.agent.model_critic')
local ExecutionProfile = require('coagent.agent.execution_profile')
local ExecutionRouter = require('coagent.agent.execution_router')
local ExecEval = require('coagent.eval.execution_routing')

local function approx_eq(a, b, eps)
  eps = eps or 1e-6
  assert.is_number(a, 'expected number, got ' .. tostring(a))
  assert.is_number(b, 'expected number, got ' .. tostring(b))
  assert.is_true(math.abs(a - b) <= eps, string.format('expected %.8f ≈ %.8f (diff %.8g)', a, b, math.abs(a - b)))
end

describe('Counterfactual Execution Routing: Pricing & Cost Integrity', function()
  describe('1. Official GitHub Copilot Pricing Table', function()
    it('stores verified official rates for GPT-6 Luna, GPT-6.2 Sol, and required GPT-6 family models with metadata', function()
      assert.is_truthy(Pricing.META.source_url:find('docs.github.com/ja/copilot/reference/copilot-billing/models-and-pricing', 1, true))
      assert.is_truthy(Pricing.META.fetched_at and Pricing.META.version)

      -- GPT-6 Luna (exact official default & long-context > 272,000)
      local luna = Pricing.MODELS['gpt-6-luna']
      assert.is_table(luna)
      assert.are.equal(0.10, luna.input)
      assert.are.equal(0.01, luna.cached)
      assert.are.equal(0.125, luna.cache_write)
      assert.are.equal(0.50, luna.output)
      assert.are.equal(272000, luna.long_context.threshold_input_tokens)
      assert.are.equal(0.20, luna.long_context.input)
      assert.are.equal(0.02, luna.long_context.cached)
      assert.are.equal(0.25, luna.long_context.cache_write)
      assert.are.equal(0.75, luna.long_context.output)

      -- GPT-6.2 Sol (exact official default & long-context > 272,000)
      local sol = Pricing.MODELS['gpt-6.2-sol']
      assert.is_table(sol)
      assert.are.equal(2.00, sol.input)
      assert.are.equal(0.10, sol.cached)
      assert.are.equal(2.50, sol.cache_write)
      assert.are.equal(10.00, sol.output)
      assert.are.equal(272000, sol.long_context.threshold_input_tokens)
      assert.are.equal(4.00, sol.long_context.input)
      assert.are.equal(0.20, sol.long_context.cached)
      assert.are.equal(5.00, sol.long_context.cache_write)
      assert.are.equal(15.00, sol.long_context.output)

      -- Other required GPT-6 models
      local req_models = {
        ['gpt-6-sol'] = { 2.00, 0.20, 2.50, 10.00, 4.00, 0.40, 5.00, 15.00 },
        ['gpt-6.1-sol'] = { 2.00, 0.10, 2.50, 10.00, 4.00, 0.20, 5.00, 15.00 },
        ['gpt-6.1-terra'] = { 1.00, 0.05, 1.25, 5.00, 2.00, 0.10, 2.50, 7.50 },
        ['gpt-6.2-astra'] = { 8.00, 0.40, 10.00, 40.00, 16.00, 0.80, 20.00, 60.00 },
        ['gpt-6.3-astra'] = { 8.00, 0.40, 10.00, 40.00, 16.00, 0.80, 20.00, 60.00 },
      }
      for k, exp in pairs(req_models) do
        local m = Pricing.MODELS[k]
        assert.is_table(m, 'missing required model ' .. k)
        assert.are.equal(exp[1], m.input, k .. ' input')
        assert.are.equal(exp[2], m.cached, k .. ' cached')
        assert.are.equal(exp[3], m.cache_write, k .. ' cache_write')
        assert.are.equal(exp[4], m.output, k .. ' output')
        assert.are.equal(272000, m.long_context.threshold_input_tokens, k .. ' threshold')
        assert.are.equal(exp[5], m.long_context.input, k .. ' lc input')
        assert.are.equal(exp[6], m.long_context.cached, k .. ' lc cached')
        assert.are.equal(exp[7], m.long_context.cache_write, k .. ' lc cache_write')
        assert.are.equal(exp[8], m.long_context.output, k .. ' lc output')
      end

      -- Unlisted / legacy guessed models must NOT be fabricated in official table
      assert.is_nil(Pricing.resolve('gpt-4.1', nil))
      assert.is_nil(Pricing.resolve('gpt-4o', nil))
      assert.is_nil(Pricing.resolve('claude-opus-4.6', nil))
      assert.is_nil(Pricing.resolve('unlisted-future-model', nil))
    end)

    it('resolves display names, backend IDs, provider prefixes, hyphenated versions, and date/effort suffixes', function()
      local cases = {
        { 'GPT-6 Luna', 'gpt-6-luna' },
        { 'GPT-6.2 Sol', 'gpt-6.2-sol' },
        { 'openai/gpt-6.2-sol:high', 'gpt-6.2-sol' },
        { 'copilot/gpt-6-2-sol-2026-10-01', 'gpt-6.2-sol' },
        { 'gpt_6_luna_20261001', nil }, -- underscore before date -> check explicit supported form
        { 'gpt_6_luna', 'gpt-6-luna' },
        { 'gpt-6-1-terra-preview', 'gpt-6.1-terra' },
        { 'Claude Opus 5.5', 'claude-opus-5.5' },
        { 'anthropic/claude-opus-5-5-20261001:medium', 'claude-opus-5.5' },
        { 'Gemini 4 Carbon', 'gemini-4-carbon' },
        { 'MAI Code 2 Flash', 'mai-code-2-flash' },
        { 'Kimi K3.1 Pro', 'kimi-k3.1-pro' },
      }
      for _, c in ipairs(cases) do
        if c[2] then
          local r, src, key = Pricing.resolve(c[1], nil)
          assert.is_table(r, 'failed to resolve ' .. c[1])
          assert.are.equal('builtin_table', src)
          assert.are.equal(c[2], key, 'mismatch for ' .. c[1])
        end
      end
      -- User usage.rates overrides built-in table
      local ur, usrc = Pricing.resolve('gpt-6.2-sol', { ['gpt-6.2-sol'] = { input = 1.23, output = 4.56 } })
      assert.are.equal('user_rates', usrc)
      assert.are.equal(1.23, ur.input)
    end)

    it('evaluates long-context boundary strictly per request (272,000 default vs 272,001 long_context) and never double-counts reasoning tokens', function()
      -- Exactly 272,000 -> default tier
      local p_at = Pricing.price_request({
        model = 'gpt-6.2-sol',
        input_tokens = 272000,
        cached_tokens = 0,
        output_tokens = 1000,
        reasoning_tokens = 600, -- included in output_tokens; must NOT be added again!
        total_tokens = 273000,
      })
      assert.are.equal('default', p_at.tier)
      -- (272k * 2.00 + 1k * 10.00) / 1e6 * 100 = 55.4 credits
      approx_eq(p_at.credits, 55.4)

      -- 272,001 -> long_context tier
      local p_over = Pricing.price_request({
        model = 'gpt-6.2-sol',
        input_tokens = 272001,
        cached_tokens = 0,
        output_tokens = 1000,
        reasoning_tokens = 600,
        total_tokens = 273001,
      })
      assert.are.equal('long_context', p_over.tier)
      -- (272001 * 4.00 + 1000 * 15.00) / 1e6 * 100 = 110.3004 credits
      approx_eq(p_over.credits, 110.3004)

      -- Cumulative input > 272,000 across 4 short requests MUST stay default tier
      local acc = Usage.new()
      for _ = 1, 4 do
        Usage.add(acc, 'builder', 'gpt-6-luna', {
          usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 1000, total_tokens = 101000 },
        })
      end
      local est = Pricing.estimate_usage(acc, nil)
      assert.are.equal(0, est.long_context_requests)
      assert.are.equal('monetary_estimated', est.cost_status)
      -- 4 * (100k*0.10 + 1k*0.50)/1e6 * 100 = 4.2 credits
      approx_eq(est.credits, 4.2)
    end)
  end)

  describe('2. Lossless Cost Accumulation & Re-evaluation (No Truncation Undercounting)', function()
    it('accumulates exact cost for 1, 64, 65, 256, 257, 300, and 1,000 requests at runtime AND on saved-ledger re-evaluation', function()
      local rates = { ['test-m'] = { input = 1.0, output = 1.0 } }
      for _, n in ipairs({ 1, 64, 65, 256, 257, 300, 1000 }) do
        local acc = Usage.new()
        for _ = 1, n do
          Usage.add(acc, 'builder', 'test-m', {
            usage = { input_tokens = 1000, cached_tokens = 0, output_tokens = 0, total_tokens = 1000 },
          }, 'builder', { rates = rates })
        end
        local expected = n * 0.1 -- 1,000 tokens * $1/1M * 100 cr/$ = 0.1 credits/req

        -- Runtime Usage.estimate & Pricing.estimate_usage
        local u_cr, u_unp, u_rough, u_det = Usage.estimate(acc, rates)
        approx_eq(u_cr, expected)
        assert.are.equal(0, u_unp)
        assert.is_false(u_rough)
        assert.are.equal('monetary_estimated', u_det.cost_status)

        -- RoutingLedger.build_cost (persisted through JSON roundtrip)
        local cost = RoutingLedger.build_cost(acc, { rates = rates })
        approx_eq(cost.credits, expected)
        assert.are.equal('monetary_estimated', cost.cost_status)
        -- Compact tier_buckets: constant size (1 bucket), NEVER grows with n!
        assert.are.equal(1, #cost.tier_buckets)
        if n > 64 then
          assert.is_true(cost.request_records_truncated)
          assert.are.equal(64, #cost.request_records)
        end

        local saved = vim.json.decode(vim.json.encode(cost))
        local re = Pricing.reevaluate_cost(saved, rates)
        approx_eq(re.credits, expected)
        assert.is_true(re.exact_tiers)
        assert.are.equal('monetary_estimated', re.cost_status)
        -- Re-evaluation under 2x price revision is exact too!
        local re2 = Pricing.reevaluate_cost(saved, { ['test-m'] = { input = 2.0, output = 2.0 } })
        approx_eq(re2.credits, expected * 2)
      end
    end)

    it('handles 300+ mixed default + long-context requests and honestly reports precision when threshold changes', function()
      local acc = Usage.new()
      -- 280 short requests (100k input + 1k output) + 20 long requests (300k input + 1k output) on GPT-6.2 Sol
      for _ = 1, 280 do
        Usage.add(acc, 'builder', 'gpt-6.2-sol', {
          usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 1000, total_tokens = 101000 },
        })
      end
      for _ = 1, 20 do
        Usage.add(acc, 'builder', 'gpt-6.2-sol', {
          usage = { input_tokens = 300000, cached_tokens = 0, output_tokens = 1000, total_tokens = 301000 },
        })
      end
      -- Short: 280 * (100k*2 + 1k*10)/1e6 * 100 = 280 * 21 = 5880 credits
      -- Long:  20  * (300k*4 + 1k*15)/1e6 * 100 = 20 * 121.5 = 2430 credits
      -- Total: 8310.0 credits
      local cost = RoutingLedger.build_cost(acc, {})
      approx_eq(cost.credits, 8310.0)
      assert.are.equal(20, cost.long_context_requests)
      assert.is_true(cost.exact_tiers)
      assert.are.equal('exact_same_threshold', cost.reeval_precision)

      -- Re-evaluate from saved ledger at SAME threshold (272k) with updated prices: EXACT
      local saved = vim.json.decode(vim.json.encode(cost))
      local re_same = Pricing.reevaluate_cost(saved, {
        ['gpt-6.2-sol'] = {
          input = 1.0,
          output = 5.0,
          long_context = { threshold_input_tokens = 272000, input = 2.0, output = 7.5 },
        },
      })
      approx_eq(re_same.credits, 4155.0)
      assert.is_true(re_same.exact_tiers)
      assert.are.equal('exact_same_threshold', re_same.reeval_precision)

      -- Re-evaluate when threshold changes to 150k: still exact because bucket 1 max=100k <= 150k and bucket 2 min=300k > 150k!
      local re_non_straddle = Pricing.reevaluate_cost(saved, {
        ['gpt-6.2-sol'] = {
          input = 2.0,
          output = 10.0,
          long_context = { threshold_input_tokens = 150000, input = 4.0, output = 15.0 },
        },
      })
      approx_eq(re_non_straddle.credits, 8310.0)
      assert.is_true(re_non_straddle.exact_tiers)

      -- Now build a truncated 300-req history whose single bucket straddles a new 150k threshold (100k..200k):
      -- MUST honestly report exact_tiers = false & approximate_threshold_changed!
      local acc_straddle = Usage.new()
      for i = 1, 300 do
        local inp = (i % 2 == 0) and 200000 or 100000
        Usage.add(acc_straddle, 'builder', 'gpt-6.2-sol', {
          usage = { input_tokens = inp, cached_tokens = 0, output_tokens = 1000, total_tokens = inp + 1000 },
        })
      end
      local saved_straddle = vim.json.decode(vim.json.encode(RoutingLedger.build_cost(acc_straddle, {})))
      local re_ambig = Pricing.reevaluate_cost(saved_straddle, {
        ['gpt-6.2-sol'] = {
          input = 2.0,
          output = 10.0,
          long_context = { threshold_input_tokens = 150000, input = 4.0, output = 15.0 },
        },
      })
      assert.is_false(re_ambig.exact_tiers)
      assert.are.equal('approximate_threshold_changed', re_ambig.reeval_precision)
      assert.are.equal('monetary_partial', re_ambig.cost_status)
    end)

    it('ensures sum(by_model) == sum(by_role) == total across Lead, Worker, Consultation, Director, Critic, and Supervisor', function()
      local acc = Usage.new()
      local entries = {
        { 'director', 'gpt-6-luna', 10000, 2000, 500 },
        { 'lead', 'gpt-6.2-sol', 20000, 10000, 1000 },
        { 'worker', 'gpt-6-luna', 50000, 30000, 4000 },
        { 'consultation', 'gpt-6.2-sol', 8000, 0, 600 },
        { 'critic', 'claude-opus-5.5', 15000, 5000, 800 },
        { 'supervisor', 'claude-opus-5.5', 12000, 4000, 500 },
      }
      for _, e in ipairs(entries) do
        Usage.add(acc, e[1], e[2], {
          usage = { input_tokens = e[3], cached_tokens = e[4], output_tokens = e[5], total_tokens = e[3] + e[5] },
        }, e[1])
      end
      local cost = RoutingLedger.build_cost(acc, {})
      assert.are.equal('monetary_estimated', cost.cost_status)
      local model_sum, role_sum = 0, 0
      for _, m in pairs(cost.by_model) do
        assert.is_number(m.credits)
        model_sum = model_sum + m.credits
      end
      for _, r in pairs(cost.by_role) do
        assert.is_number(r.credits)
        role_sum = role_sum + r.credits
      end
      approx_eq(model_sum, cost.credits)
      approx_eq(role_sum, cost.credits)
    end)
  end)

  describe('3. Price/Capability Separation & Model Selection Integration', function()
    it('distinguishes GPT-6 Luna vs GPT-6.2 Sol cost ranks when usage.rates is unset and builds heterogeneous Execution Profiles', function()
      local r_luna, b_luna = ModelCritic.relative_cost_rank('gpt-6-luna', {})
      local r_sol, b_sol = ModelCritic.relative_cost_rank('gpt-6.2-sol', {})
      assert.are.equal('monetary', b_luna)
      assert.are.equal('monetary', b_sol)
      assert.is_true(r_luna < r_sol, string.format('expected luna (%s) < sol (%s)', tostring(r_luna), tostring(r_sol)))
      approx_eq(r_sol / r_luna, 20.0) -- exact 20x ratio (5.0 / 0.25)

      local profiles = ExecutionProfile.build_candidates(
        { mode = 'adaptive', execution = { enabled = true, profiles = { single = true, lead_worker = true, consultative = true }, model_initiated_consultation = true } },
        { usage = { rates = {} } },
        {},
        'gpt-6.2-sol',
        { 'gpt-6.2-sol', 'gpt-6-luna' }
      )
      local has_lw, has_cons = false, false
      for _, p in ipairs(profiles) do
        if p.topology == 'lead_worker' and p.models.lead == 'gpt-6.2-sol' and p.models.worker == 'gpt-6-luna' then
          has_lw = true
        elseif p.topology == 'consultative' and p.models.primary == 'gpt-6-luna' and p.models.consultant == 'gpt-6.2-sol' then
          has_cons = true
        end
      end
      assert.is_true(has_lw)
      assert.is_true(has_cons)
    end)

    it('separates price from capability: never recommends an empirically worse expensive model just because its price is higher', function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local ledger = RoutingLedger.new(dir, { dir = dir .. '/rt' })
      -- Empirical history shows gpt-6-luna (cheap) outperforms gpt-6.2-sol (20x pricier) on this task_class
      for i = 1, 3 do
        ledger:append({
          kind = 'actual',
          task_id = 'sol-' .. i,
          task_class = 'bugfix',
          difficulty = 'medium',
          role = 'builder',
          model_id = 'gpt-6.2-sol',
          outcome = 'failed',
          quality = 0.45,
          quality_scale = 'objective_verified',
          cost = { tokens_billed_eq = 10000, credits = 5.0 },
        })
        ledger:append({
          kind = 'actual',
          task_id = 'luna-' .. i,
          task_class = 'bugfix',
          difficulty = 'medium',
          role = 'builder',
          model_id = 'gpt-6-luna',
          outcome = 'completed',
          quality = 0.92,
          quality_scale = 'objective_verified',
          cost = { tokens_billed_eq = 10000, credits = 0.25 },
        })
      end
      -- Suppose gpt-6-luna struggles once (Q=0.60); critic must NOT blindly propose empirically worse gpt-6.2-sol!
      local est = ModelCritic.evaluate({
        id = 't-x',
        task_id = 't-x',
        task_class = 'bugfix',
        difficulty = 'medium',
        role = 'builder',
        model_id = 'gpt-6-luna',
        candidate_models = { 'gpt-6-luna', 'gpt-6.2-sol' },
        outcome = 'failed',
        quality = 0.60,
        cost = { retries = 2, requests = 3 },
      }, { candidates = { 'gpt-6-luna', 'gpt-6.2-sol' }, ledger = ledger })
      assert.is_not.equal('gpt-6.2-sol', est.alternative_model)
      pcall(vim.fn.delete, dir, 'rf')
    end)
  end)

  describe('4. Unified Cost Calculation Across Usage, RoutingLedger, Monthly, Budgets, and Reports', function()
    it('produces identical credits across Usage, RoutingLedger, Monthly, Controller:budget_usage, and pauses on official model credit budget without usage.rates', function()
      local root = h.workspace({ ['a.txt'] = 'hello\n' })
      local mdir = vim.fn.tempname() .. '/monthly'
      -- 2 requests on GPT-6.2 Sol:
      --   req 1: 100k input (20k cached) + 10k output -> (80k*2 + 20k*0.1 + 10k*10)/1e6 * 100 = 26.2 credits
      --   req 2: 300k input (long context > 272k, 0 cached) + 5k output -> (300k*4 + 5k*15)/1e6 * 100 = 127.5 credits
      -- Total = 153.7 credits
      local backend = Mock.new({
        {
          tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } },
          usage = { input_tokens = 100000, cached_tokens = 20000, output_tokens = 10000, total_tokens = 110000 },
        },
        {
          content = 'done',
          usage = { input_tokens = 300000, cached_tokens = 0, output_tokens = 5000, total_tokens = 305000 },
        },
      })
      local cfg = h.config(root, {
        model = 'gpt-6.2-sol',
        usage = { dir = mdir, rates = {} }, -- NO user usage.rates!
      })
      local ctrl = Agent.build({ root = root, config = cfg, backend = backend })
      local done
      ctrl.events:on('done', function(s)
        done = s
      end)
      assert.is_true((ctrl:submit('inspect a.txt')))
      h.wait(function()
        return done ~= nil
      end)
      assert.are.equal('COMPLETED', done.state)

      local usage_cr = Usage.estimate(ctrl.task.usage, cfg.usage.rates)
      local ledger_cost = RoutingLedger.build_cost(ctrl.task.usage, { rates = cfg.usage.rates })
      local budget_cr = ctrl:budget_usage().credits
      local monthly_cr = ctrl:monthly().credits

      approx_eq(usage_cr, 153.7)
      approx_eq(ledger_cost.credits, 153.7)
      approx_eq(budget_cr, 153.7)
      approx_eq(monthly_cr, 153.7)
      assert.are.equal(1, ledger_cost.long_context_requests)

      -- Credit budget pauses cleanly on official model WITHOUT usage.rates!
      local backend2 = Mock.new({
        {
          tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } },
          usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 10000, total_tokens = 110000 }, -- 30 credits
        },
        { content = 'should pause before this' },
      })
      local ctrl2 = Agent.build({
        root = root,
        config = h.config(root, {
          model = 'gpt-6.2-sol',
          usage = { dir = vim.fn.tempname() .. '/m2', rates = {} },
          limits = { max_task_credits = 20 },
        }),
        backend = backend2,
      })
      ctrl2:submit('budget check')
      h.wait(function()
        return ctrl2:state() == 'PAUSED'
      end)
      assert.are.equal(1, #backend2.requests)
      approx_eq(ctrl2:budget_usage().credits, 30.0)
      ctrl2:stop()
      pcall(vim.fn.delete, mdir, 'rf')
    end)
  end)

  describe('5. Unknown / Incomplete Costs, Pareto Guard & Historical Price Revisions', function()
    it('distinguishes all 5 cost states and NEVER treats unknown models, missing usage, or partial breakdowns as 0 complete credits', function()
      -- 1. unavailable (empty accumulator)
      local c_empty = RoutingLedger.build_cost(Usage.new(), {})
      assert.are.equal('unavailable', c_empty.cost_status)
      assert.is_nil(c_empty.credits)

      -- 2. token_proxy (unlisted model with valid token telemetry)
      local acc_unlisted = Usage.new()
      Usage.add(acc_unlisted, 'builder', 'unlisted-model-x', {
        usage = { input_tokens = 5000, output_tokens = 500, total_tokens = 5500 },
      })
      local c_proxy = RoutingLedger.build_cost(acc_unlisted, {})
      assert.are.equal('token_proxy', c_proxy.cost_status)
      assert.is_nil(c_proxy.credits)

      -- 3. incomplete (unresolved actual model ID 'auto' or missing usage telemetry)
      local acc_auto = Usage.new()
      Usage.add(acc_auto, 'builder', 'auto', {
        usage = { input_tokens = 5000, output_tokens = 500, total_tokens = 5500 },
      })
      local c_auto = RoutingLedger.build_cost(acc_auto, {})
      assert.are.equal('incomplete', c_auto.cost_status)
      assert.is_nil(c_auto.credits)
      assert.are.equal(1, c_auto.unknown_model_requests)

      -- 4. monetary_partial (one priced request + one missing-usage request)
      local acc_miss = Usage.new()
      Usage.add(acc_miss, 'builder', 'gpt-6-luna', {
        usage = { input_tokens = 10000, output_tokens = 1000, total_tokens = 11000 },
      })
      Usage.add(acc_miss, 'builder', 'gpt-6-luna', nil) -- missing usage!
      local c_miss = RoutingLedger.build_cost(acc_miss, {})
      assert.are.equal('monetary_partial', c_miss.cost_status)
      assert.is_true(c_miss.cost_incomplete)
      assert.are.equal(1, c_miss.missing_usage_requests)

      -- 5. monetary_partial (partial input/output breakdown: output_tokens missing!)
      local acc_part = Usage.new()
      Usage.add(acc_part, 'builder', 'gpt-6-luna', {
        usage = { input_tokens = 10000, total_tokens = 12000 }, -- output_tokens missing!
      })
      local c_part = RoutingLedger.build_cost(acc_part, {})
      assert.are.equal('monetary_partial', c_part.cost_status)
      assert.are.equal(1, c_part.partial_breakdown_requests)
    end)

    it('excludes incomplete/unknown-cost policies from monetary Pareto frontier (never treats nil as 0)', function()
      local policies = {
        { policy_id = 'Unknown_Free_Trap', avg_quality = 0.99, total_with_eval_credits = nil, cost_status = 'token_proxy', monetary_comparable = false },
        { policy_id = 'Partial_Trap', avg_quality = 0.98, total_with_eval_credits = 0.01, cost_status = 'monetary_partial', monetary_comparable = false },
        { policy_id = 'Complete_Strong', avg_quality = 0.95, total_with_eval_credits = 10.0, cost_status = 'monetary_estimated', monetary_comparable = true },
        { policy_id = 'Complete_Cheap', avg_quality = 0.80, total_with_eval_credits = 1.0, cost_status = 'monetary_estimated', monetary_comparable = true },
        { policy_id = 'Complete_Dominated', avg_quality = 0.75, total_with_eval_credits = 5.0, cost_status = 'monetary_estimated', monetary_comparable = true },
      }
      local pf, excl = ExecEval.pareto_frontier(policies, 'avg_quality', 'total_with_eval_credits')
      assert.is_true(vim.tbl_contains(pf, 'Complete_Strong'))
      assert.is_true(vim.tbl_contains(pf, 'Complete_Cheap'))
      assert.is_false(vim.tbl_contains(pf, 'Unknown_Free_Trap'))
      assert.is_false(vim.tbl_contains(pf, 'Partial_Trap'))
      assert.is_false(vim.tbl_contains(pf, 'Complete_Dominated'))
      assert.is_true(vim.tbl_contains(excl, 'Unknown_Free_Trap'))
      assert.is_true(vim.tbl_contains(excl, 'Partial_Trap'))
    end)

    it('non-destructively re-evaluates historical records across price versions in execution_stats and flags uncertain legacy records', function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local ledger = RoutingLedger.new(dir, { dir = dir .. '/rt' })

      -- Build a historical record recorded under an OLD pricing version (e.g. when GPT-6 Luna was $1/1M -> 10 credits)
      local acc = Usage.new()
      Usage.add(acc, 'builder', 'gpt-6-luna', {
        usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 0, total_tokens = 100000 },
      })
      local old_cost = RoutingLedger.build_cost(acc, { rates = { ['gpt-6-luna'] = { input = 1.0, output = 1.0 } } })
      old_cost.pricing_version = '2025-01-01.1' -- old pricing snapshot
      approx_eq(old_cost.credits, 10.0) -- execution-time cost was 10.0 credits

      local saved_rec = ledger:append({
        kind = 'actual',
        task_id = 'hist-1',
        task_class = 'bugfix',
        difficulty = 'low',
        profile_id = 'single_cheap|primary=gpt-6-luna|c=0|rev=off',
        initial_profile_id = 'single_cheap|primary=gpt-6-luna|c=0|rev=off',
        topology = 'single_cheap',
        model_id = 'gpt-6-luna',
        outcome = 'completed',
        quality = 0.90,
        quality_scale = 'objective_verified',
        cost = old_cost,
      })

      -- Legacy record from old pricing version WITHOUT token breakdown -> must flag uncertainty!
      ledger:append({
        kind = 'actual',
        task_id = 'hist-legacy-no-tokens',
        task_class = 'bugfix',
        difficulty = 'low',
        profile_id = 'single_strong|primary=gpt-6.2-sol|c=0|rev=off',
        initial_profile_id = 'single_strong|primary=gpt-6.2-sol|c=0|rev=off',
        topology = 'single_strong',
        model_id = 'gpt-6.2-sol',
        outcome = 'completed',
        quality = 0.95,
        quality_scale = 'objective_verified',
        cost = { requests = 1, tokens_total = 50000, credits = 25.0, pricing_version = '2024-06-01.1' },
      })

      -- Query stats under current official pricing (GPT-6 Luna = $0.10/1M -> 100k input = 1.0 credit, NOT 10.0!)
      local estats = ledger:execution_stats({ task_class = 'bugfix', difficulty = 'low' })
      local st_luna = estats['single_cheap|primary=gpt-6-luna|c=0|rev=off']
      approx_eq(st_luna.avg_credits, 1.0)
      assert.are.equal(1, st_luna.cost_reevaluated_count)
      assert.are.equal(0, st_luna.cost_uncertain_count)

      -- Stored JSONL record MUST remain non-destructively intact (still 10.0 execution-time credits!)
      local reloaded = ledger:get(saved_rec.id)
      approx_eq(reloaded.cost.credits, 10.0)
      assert.are.equal('2025-01-01.1', reloaded.cost.pricing_version)

      -- Legacy record lacking token breakdown must be flagged uncertain, NOT blindly mixed!
      local st_sol = estats['single_strong|primary=gpt-6.2-sol|c=0|rev=off']
      assert.is_nil(st_sol.avg_credits)
      assert.are.equal(1, st_sol.cost_uncertain_count)

      pcall(vim.fn.delete, dir, 'rf')
    end)
  end)

  describe('6. Legacy UsageAcc Migration, Bucket Coverage Validation & Monthly Partial Guards', function()
    local Session = require('coagent.agent.session')

    it('migrates legacy 300-request UsageAcc without tier_buckets before adding a new request (30.0 + 0.1 = 30.1, never 0.1 or false exact_tiers)', function()
      local rates = { ['test-m'] = { input = 1.0, output = 1.0 } }
      -- Simulate a pre-tier_buckets legacy UsageAcc with 300 prior requests (30.0 credits)
      -- and truncated/missing request_records.
      local legacy_acc = {
        requests = 300,
        tokens = 300000,
        input_tokens = 300000,
        cached_tokens = 0,
        output_tokens = 0,
        detailed = 300,
        detailed_tokens = 300000,
        models = {
          ['test-m'] = {
            requests = 300,
            tokens = 300000,
            input_tokens = 300000,
            cached_tokens = 0,
            output_tokens = 0,
            detailed = 300,
            detailed_tokens = 300000,
          },
        },
        roles = { builder = { requests = 300, tokens = 300000 } },
        -- NO tier_buckets, NO request_records (legacy format)
      }

      -- Verify initial cost before adding new request
      local c0 = Usage.estimate(legacy_acc, rates)
      approx_eq(c0, 30.0)

      -- Add 1 new request (1,000 input tokens = 0.1 credits)
      Usage.add(legacy_acc, 'builder', 'test-m', {
        usage = { input_tokens = 1000, cached_tokens = 0, output_tokens = 0, total_tokens = 1000 },
      }, 'builder', { rates = rates })

      local c1, unp1, rough1, det1 = Usage.estimate(legacy_acc, rates)
      approx_eq(c1, 30.1) -- MUST be 30.1, NEVER 0.1!
      assert.are.equal(0, unp1)
      assert.is_true(rough1)
      assert.is_false(det1.exact_tiers) -- MUST NOT falsely claim exact_tiers = true!
      assert.are.equal('monetary_partial', det1.cost_status) -- MUST NOT falsely claim monetary_estimated!
      assert.are.equal('approximate_legacy_aggregate', det1.reeval_precision)

      -- Adding a second new request increments strictly by 0.1 (no double counting of legacy 300!)
      Usage.add(legacy_acc, 'builder', 'test-m', {
        usage = { input_tokens = 1000, cached_tokens = 0, output_tokens = 0, total_tokens = 1000 },
      }, 'builder', { rates = rates })
      local c2 = Usage.estimate(legacy_acc, rates)
      approx_eq(c2, 30.2)
    end)

    it('reconstructs exact tier_buckets from complete legacy request_records (including long-context tiers) and stays monetary_estimated', function()
      -- Legacy UsageAcc with 10 complete requests (8 short + 2 long context on GPT-6.2 Sol), NO tier_buckets
      local reqs = {}
      local tot_in, tot_out, tot_tok = 0, 0, 0
      for i = 1, 10 do
        local inp = i <= 8 and 100000 or 300000
        local out = 1000
        table.insert(reqs, {
          model = 'gpt-6.2-sol',
          role = 'builder',
          input_tokens = inp,
          cached_tokens = 0,
          output_tokens = out,
          total_tokens = inp + out,
        })
        tot_in = tot_in + inp
        tot_out = tot_out + out
        tot_tok = tot_tok + inp + out
      end
      local legacy_complete = {
        requests = 10,
        tokens = tot_tok,
        input_tokens = tot_in,
        cached_tokens = 0,
        output_tokens = tot_out,
        detailed = 10,
        detailed_tokens = tot_tok,
        models = {
          ['gpt-6.2-sol'] = {
            requests = 10,
            tokens = tot_tok,
            input_tokens = tot_in,
            cached_tokens = 0,
            output_tokens = tot_out,
            detailed = 10,
            detailed_tokens = tot_tok,
          },
        },
        roles = { builder = { requests = 10, tokens = tot_tok } },
        request_records = reqs,
      }

      -- Expected before add: 8 * 21.0 + 2 * 121.5 = 168 + 243 = 411.0 credits
      -- Add 1 short request (+21.0 credits) -> 432.0 credits exact!
      Usage.add(legacy_complete, 'builder', 'gpt-6.2-sol', {
        usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 1000, total_tokens = 101000 },
      })
      local cr, unp, rough, det = Usage.estimate(legacy_complete, nil)
      approx_eq(cr, 432.0)
      assert.are.equal(0, unp)
      assert.is_false(rough)
      assert.is_true(det.exact_tiers)
      assert.are.equal(2, det.long_context_requests)
      assert.are.equal('monetary_estimated', det.cost_status)
    end)

    it('preserves exact totals across 64/65/256/257/300 boundaries and repeated session save/reload + multiple adds without drift or double counting', function()
      local rates = { ['test-m'] = { input = 1.0, output = 1.0 } }
      for _, init_n in ipairs({ 64, 65, 256, 257, 300 }) do
        -- Build legacy session JSON (with capped 256 request_records as older versions saved, and NO tier_buckets)
        local recs = {}
        for _ = 1, math.min(init_n, 256) do
          table.insert(recs, {
            model = 'test-m',
            role = 'builder',
            input_tokens = 1000,
            cached_tokens = 0,
            output_tokens = 0,
            total_tokens = 1000,
          })
        end
        local s = Session.new({ root = '/tmp/legacy-sess-' .. init_n })
        s.usage_totals = {
          requests = init_n,
          tokens = init_n * 1000,
          input_tokens = init_n * 1000,
          cached_tokens = 0,
          output_tokens = 0,
          detailed = init_n,
          detailed_tokens = init_n * 1000,
          models = {
            ['test-m'] = {
              requests = init_n,
              tokens = init_n * 1000,
              input_tokens = init_n * 1000,
              cached_tokens = 0,
              output_tokens = 0,
              detailed = init_n,
              detailed_tokens = init_n * 1000,
            },
          },
          roles = { builder = { requests = init_n, tokens = init_n * 1000 } },
          request_records = recs,
        }

        -- Cycle 1: serialize -> deserialize (triggers migrate) -> verify unchanged cost
        local s1 = Session.deserialize(vim.json.decode(vim.json.encode(s:serialize()), { luanil = { object = true, array = true } }))
        local cr0, _, _, det0 = Usage.estimate(s1.usage_totals, rates)
        approx_eq(cr0, init_n * 0.1)
        if init_n <= 256 then
          assert.is_true(det0.exact_tiers, 'expected exact_tiers for complete legacy n=' .. init_n)
          assert.are.equal('monetary_estimated', det0.cost_status)
        else
          assert.is_false(det0.exact_tiers, 'expected approximate for truncated legacy n=' .. init_n)
          assert.are.equal('monetary_partial', det0.cost_status)
        end

        -- Add 3 requests across 3 save/reload cycles
        local cur = s1
        for k = 1, 3 do
          Usage.add(cur.usage_totals, 'builder', 'test-m', {
            usage = { input_tokens = 1000, cached_tokens = 0, output_tokens = 0, total_tokens = 1000 },
          }, 'builder', { rates = rates })
          -- Save & reload again — cost MUST stay identical!
          cur = Session.deserialize(vim.json.decode(vim.json.encode(cur:serialize()), { luanil = { object = true, array = true } }))
          local cr_k = Usage.estimate(cur.usage_totals, rates)
          approx_eq(cr_k, (init_n + k) * 0.1)
          assert.are.equal(init_n + k, cur.usage_totals.requests)
          assert.are.equal((init_n + k) * 1000, cur.usage_totals.tokens)
        end
      end
    end)

    it('detects incomplete or inconsistent tier_buckets, never undercounts when acc.models exists, and never marks as monetary_estimated', function()
      local rates = { ['test-m'] = { input = 1.0, output = 1.0 } }
      -- Corrupted UsageAcc: declares 301 requests / 301k tokens in acc & acc.models,
      -- but tier_buckets only contains 1 request / 1k tokens!
      local broken_acc = {
        requests = 301,
        tokens = 301000,
        input_tokens = 301000,
        cached_tokens = 0,
        output_tokens = 0,
        detailed = 301,
        detailed_tokens = 301000,
        models = {
          ['test-m'] = {
            requests = 301,
            tokens = 301000,
            input_tokens = 301000,
            cached_tokens = 0,
            output_tokens = 0,
            detailed = 301,
            detailed_tokens = 301000,
          },
        },
        tier_buckets = {
          ['only-one'] = {
            model_id = 'test-m',
            role = 'builder',
            pricing_tier = 'default',
            requests = 1,
            detailed_requests = 1,
            input_tokens = 1000,
            output_tokens = 0,
            total_tokens = 1000,
            detailed_tokens = 1000,
          },
        },
      }
      local est = Pricing.estimate_usage(broken_acc, rates)
      approx_eq(est.credits, 30.1) -- Recovered full 30.1 from acc.models, NEVER undercounted to 0.1!
      assert.is_true(est.buckets_incomplete)
      assert.is_false(est.exact_tiers)
      assert.are.equal('monetary_partial', est.cost_status)
      assert.is_truthy(est.coverage_error)

      -- Incomplete buckets WITHOUT acc.models fallback must ALSO never be marked exact/monetary_estimated
      local orphan_broken = {
        requests = 10,
        tokens = 10000,
        tier_buckets = broken_acc.tier_buckets,
      }
      local est2 = Pricing.estimate_usage(orphan_broken, rates)
      assert.is_true(est2.buckets_incomplete)
      assert.is_false(est2.exact_tiers)
      assert.are.equal('monetary_partial', est2.cost_status)

      -- Double-counted / over-counted buckets must ALSO fail coverage validation
      local over_acc = vim.deepcopy(broken_acc)
      over_acc.tier_buckets['only-one'].requests = 400
      over_acc.tier_buckets['only-one'].input_tokens = 400000
      over_acc.tier_buckets['only-one'].total_tokens = 400000
      local est3 = Pricing.estimate_usage(over_acc, rates)
      approx_eq(est3.credits, 30.1)
      assert.is_true(est3.buckets_incomplete)
      assert.are.equal('monetary_partial', est3.cost_status)
    end)

    it('prevents incomplete/migrated-approximate costs from being used as exact monetary costs in Counterfactual evaluation', function()
      local rates = { ['test-m'] = { input = 1.0, output = 1.0 } }
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local ledger = RoutingLedger.new(dir, { dir = dir .. '/rt' })

      -- Build a cost record from a legacy truncated UsageAcc (300 prior + 1 new = 30.1 credits, monetary_partial)
      local legacy_acc = {
        requests = 300,
        tokens = 300000,
        input_tokens = 300000,
        output_tokens = 0,
        detailed = 300,
        detailed_tokens = 300000,
        models = { ['test-m'] = { requests = 300, tokens = 300000, input_tokens = 300000, output_tokens = 0, detailed = 300, detailed_tokens = 300000 } },
      }
      Usage.add(legacy_acc, 'builder', 'test-m', { usage = { input_tokens = 1000, output_tokens = 0, total_tokens = 1000 } }, 'builder', { rates = rates })
      local partial_cost = RoutingLedger.build_cost(legacy_acc, { rates = rates })
      approx_eq(partial_cost.credits, 30.1)
      assert.are.equal('monetary_partial', partial_cost.cost_status)
      assert.is_true(partial_cost.cost_incomplete)

      -- 1. select_cost_basis MUST NOT treat it as complete 'credits' basis!
      assert.are.equal('tokens', RoutingLedger.select_cost_basis({ partial_cost }))

      -- 2. RoutingLedger:execution_stats MUST NOT mix it into exact avg_credits (marks cost_uncertain_count)!
      ledger:append({
        kind = 'actual',
        task_id = 'legacy-eval-1',
        task_class = 'bugfix',
        difficulty = 'low',
        profile_id = 'single_cheap|primary=test-m|c=0|rev=off',
        initial_profile_id = 'single_cheap|primary=test-m|c=0|rev=off',
        topology = 'single_cheap',
        model_id = 'test-m',
        outcome = 'completed',
        quality = 0.90,
        quality_scale = 'objective_verified',
        cost = partial_cost,
      })
      local estats = ledger:execution_stats({ task_class = 'bugfix', difficulty = 'low', current_rates = rates })
      local st = estats['single_cheap|primary=test-m|c=0|rev=off']
      assert.is_nil(st.avg_credits)
      assert.are.equal(1, st.cost_uncertain_count)

      -- 3. Pareto frontier MUST exclude policies with monetary_partial cost_status!
      local pf, excl = ExecEval.pareto_frontier({
        { policy_id = 'Legacy_Partial', avg_quality = 0.95, total_with_eval_credits = partial_cost.credits, cost_status = partial_cost.cost_status, monetary_comparable = false },
        { policy_id = 'Exact_Baseline', avg_quality = 0.90, total_with_eval_credits = 50.0, cost_status = 'monetary_estimated', monetary_comparable = true },
      }, 'avg_quality', 'total_with_eval_credits')
      assert.are.same({ 'Exact_Baseline' }, pf)
      assert.are.same({ 'Legacy_Partial' }, excl)

      pcall(vim.fn.delete, dir, 'rf')
    end)

    it('tracks monetary_partial vs monetary_estimated in monthly.lua and distinguishes known vs unknown spend in budget management', function()
      local root = h.workspace({ ['a.txt'] = 'hello\n' })
      local mdir = vim.fn.tempname() .. '/monthly-partial'
      local period = Monthly.period(1)

      -- 1 complete request on GPT-6.2 Sol + 1 partial-breakdown request (output_tokens missing) + 1 unpriced model request
      local e_exact = Monthly.entry('builder', 'gpt-6.2-sol', {
        usage = { input_tokens = 100000, cached_tokens = 0, output_tokens = 10000, total_tokens = 110000 },
      }, {})
      assert.are.equal('monetary_estimated', e_exact.cost_status)
      assert.is_nil(e_exact.partial)
      assert.is_true(Monthly.add(mdir, period, e_exact, root))
      assert.are.equal('monetary_estimated', Monthly.cost_status(Monthly.read(mdir, period, { fresh = true })))

      local e_part = Monthly.entry('builder', 'gpt-6.2-sol', {
        usage = { input_tokens = 50000, total_tokens = 60000 }, -- output_tokens missing -> monetary_partial!
      }, {})
      assert.are.equal('monetary_partial', e_part.cost_status)
      assert.is_true(e_part.partial)
      assert.is_true(Monthly.add(mdir, period, e_part, root))
      local d_after_part = Monthly.read(mdir, period, { fresh = true })
      assert.are.equal('monetary_partial', Monthly.cost_status(d_after_part))
      assert.are.equal(1, d_after_part.partial_requests)
      assert.is_true(d_after_part.partial_credits > 0)

      local e_unpriced = Monthly.entry('builder', 'unlisted-custom', {
        usage = { input_tokens = 10000, output_tokens = 1000, total_tokens = 11000 },
      }, {})
      assert.is_nil(e_unpriced.credits)
      assert.is_true(Monthly.add(mdir, period, e_unpriced, root))

      -- Controller:monthly() exposes known credits (so safety cap still works) while explicitly marking credits_complete = false!
      local ctrl = Agent.build({
        root = root,
        config = h.config(root, {
          model = 'gpt-6.2-sol',
          usage = { dir = mdir, rates = {} },
          limits = { max_monthly_credits = 10 },
        }),
        backend = Mock.new({ { content = 'should pause' } }),
      })
      local m = ctrl:monthly()
      assert.are.equal('monetary_partial', m.cost_status)
      assert.is_false(m.credits_complete)
      assert.is_true(m.credits > 30)
      assert.are.equal(1, m.partial_requests)
      assert.are.equal(11000, m.unpriced_tokens)

      -- Monthly budget check still protects user AND explicitly labels partial estimate!
      local msg, kind = ctrl:_check_monthly()
      assert.are.equal('monthly_credits', kind)
      assert.is_truthy(msg:find('partial estimate; excludes unknown/unpriced spend', 1, true), msg)

      -- Task budget_usage() also distinguishes known credits vs partial completeness
      ctrl.task = { usage = Usage.new() }
      Usage.add(ctrl.task.usage, 'builder', 'gpt-6.2-sol', {
        usage = { input_tokens = 50000, total_tokens = 60000 }, -- missing output_tokens
      })
      local bu = ctrl:budget_usage()
      assert.are.equal('monetary_partial', bu.credits_status)
      assert.is_false(bu.credits_complete)
      assert.is_true(bu.credits > 0)

      pcall(vim.fn.delete, mdir, 'rf')
    end)
  end)
end)
