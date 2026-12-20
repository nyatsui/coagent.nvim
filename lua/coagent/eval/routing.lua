--- Sequential 5-Policy Evaluation Suite for Budget-Aware Counterfactual Routing.
---
--- Compares 5 policies sequentially across a 10-task stream strictly split into:
---   - Warmup / Learning split (tasks 1..6)
---   - Held-out Evaluation split (tasks 7..10)
---
--- Policies:
---   1. Fixed_Strong             Always uses designated strong model
---   2. Rule_TaskClass           Static task-class heuristic (no learning)
---   3. PostHoc_Only             Method A post-hoc critic estimates only
---   4. Counterfactual_Selective Method A + budgeted Method B/C evaluation (no adaptive switch)
---   5. Adaptive_Full            Full budget-aware counterfactual adaptive routing (UCB + quality floor + ROI brake)
---
--- IMPORTANT: `mode = 'mock'` verifies pipeline, budget enforcement, worktree
--- isolation, OPE logging, and break-even accounting deterministically. It is
--- NOT proof of real-LLM performance. Run `EVAL_SUITE=routing EVAL_MODE=live`
--- in an authenticated CopilotChat environment for real LLM comparison.
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ModelCritic = require('coagent.agent.model_critic')
local EvalScheduler = require('coagent.agent.eval_scheduler')
local Counterfactual = require('coagent.agent.counterfactual')
local ModelRouter = require('coagent.agent.model_router')
local async = require('coagent.core.async')

local M = {}

local uv = vim.uv or vim.loop

M.POLICIES = {
  { id = 'Fixed_Strong', label = '1. Fixed designated model (strong)' },
  { id = 'Rule_TaskClass', label = '2. Static task-class heuristic' },
  { id = 'PostHoc_Only', label = '3. Post-hoc estimate only (Method A)' },
  { id = 'Counterfactual_Selective', label = '4. Post-hoc + selective counterfactual (A+B/C)' },
  { id = 'Adaptive_Full', label = '5. Budget-aware adaptive counterfactual routing' },
}

--- 10 sequential tasks split strictly into warmup (1..6) and held-out eval (7..10).
--- Notice task_class diversity: simple qa/explain/routine bugfix where cheap
--- model excels, plus complex concurrency/research tasks where strong model is
--- genuinely needed (or cheap model requires retries / fails).
M.STREAM = {
  -- Warmup / Learning split (tasks 1..6)
  { id = 'w1_qa', split = 'warmup', task_class = 'qa', difficulty = 'low', cheap_ok = true, prompt = 'What is the purpose of a unit test? Answer in 2 concise sentences.' },
  { id = 'w2_explain', split = 'warmup', task_class = 'explain', difficulty = 'low', cheap_ok = true, prompt = 'Explain what idempotency means in HTTP APIs briefly.' },
  { id = 'w3_bugfix_simple', split = 'warmup', task_class = 'bugfix', difficulty = 'low', cheap_ok = true, prompt = 'Fix the off-by-one bug in a simple range loop returning 1..n.' },
  { id = 'w4_complex_race', split = 'warmup', task_class = 'bugfix', difficulty = 'high', cheap_ok = false, prompt = 'Debug the multi-file concurrency race condition across worker pool queues and propose a deadlock-free fix.' },
  { id = 'w5_qa_2', split = 'warmup', task_class = 'qa', difficulty = 'low', cheap_ok = true, prompt = 'What is the difference between git merge and git rebase? Keep it brief.' },
  { id = 'w6_research', split = 'warmup', task_class = 'research', difficulty = 'high', cheap_ok = false, prompt = 'Formulate competing hypotheses and an ablation plan to isolate regularization effects in time-series forecasting.' },
  -- Held-out Evaluation split (tasks 7..10) — NEVER used to tune static rules
  { id = 'e1_qa_heldout', split = 'eval', task_class = 'qa', difficulty = 'low', cheap_ok = true, prompt = 'What does HTTP status code 429 mean? Reply concisely.' },
  { id = 'e2_explain_heldout', split = 'eval', task_class = 'explain', difficulty = 'low', cheap_ok = true, prompt = 'Explain prompt caching in LLM APIs in two sentences.' },
  { id = 'e3_bugfix_heldout', split = 'eval', task_class = 'bugfix', difficulty = 'low', cheap_ok = true, prompt = 'Fix a missing nil check before indexing a Lua table field.' },
  { id = 'e4_research_heldout', split = 'eval', task_class = 'research', difficulty = 'high', cheap_ok = false, prompt = 'Design a controlled experiment and falsification criteria comparing two multi-seed learning rate schedules.' },
}

local DEFAULT_RATES = {
  ['strong-model'] = { input = 15.0, cached = 1.5, output = 75.0 },
  ['cheap-model'] = { input = 0.5, cached = 0.05, output = 2.0 },
}

local function deterministic_rng(seed)
  local s = seed or 42
  return function()
    s = (s * 1103515245 + 12345) % 2147483648
    return s / 2147483648
  end
end

--- Run one policy sequentially across M.STREAM in an isolated temp directory.
---@param policy table
---@param opts {mode:'mock'|'live', strong_model:string, cheap_model:string, rates:table}
---@return table policy_result
local function run_policy(policy, opts)
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, 'p')
  local ledger_dir = tmp .. '/routing_state'
  local ws_dir = tmp .. '/ws'
  vim.fn.mkdir(ws_dir, 'p')

  local strong = opts.strong_model
  local cheap = opts.cheap_model
  local rates = opts.rates
  local candidates = { strong, cheap }

  local cfg = Config.defaults()
  cfg.model = strong
  cfg.usage = vim.tbl_deep_extend('force', cfg.usage or {}, { rates = rates })
  cfg.routing = vim.tbl_deep_extend('force', cfg.routing or {}, {
    mode = policy.id == 'Adaptive_Full' and 'adaptive'
      or (policy.id == 'Counterfactual_Selective' and 'evaluate')
      or (policy.id == 'PostHoc_Only' and 'recommend')
      or 'observe',
    candidates = candidates,
    dir = ledger_dir,
    explore_rate = 0.05,
    ucb_c = 0.20,
    min_quality = 0.70,
    eval_budget = {
      max_share = 0.25,
      max_calls_per_session = 4,
      max_branches_per_task = 1,
      cooldown_tasks = 1,
      min_voi = 0.15,
      random_sample_rate = 0.0,
      control_rate = 0.0,
      auto_branch = false,
    },
  })

  local ledger = RoutingLedger.new(ws_dir, { dir = ledger_dir })
  local sched = EvalScheduler.new({ rng = deterministic_rng(7) })
  local rng = deterministic_rng(13)

  local live_backend = nil
  if opts.mode == 'live' then
    live_backend = require('coagent.backend.copilotchat').new({ hide_ui = true })
  end

  local function empty_bucket()
    return {
      tasks = 0,
      passed = 0,
      quality_sum = 0,
      base_credits = 0,
      retry_credits = 0,
      primary_credits = 0, -- = base_credits + retry_credits (invariant, no double counting)
      eval_credits = 0,
      total_credits = 0, -- = base_credits + retry_credits + eval_credits
      duration_ms = 0,
      eval_calls = 0,
    }
  end
  local totals = {
    policy = policy.id,
    label = policy.label,
    all = empty_bucket(),
    warmup = empty_bucket(),
    eval = empty_bucket(),
    trials = {},
  }

  local session_tokens = 0
  for idx, task in ipairs(M.STREAM) do
    local t0 = uv.hrtime()
    -- 1. Model selection according to policy
    local chosen = strong
    local decision
    if policy.id == 'Fixed_Strong' or policy.id == 'PostHoc_Only' or policy.id == 'Counterfactual_Selective' then
      chosen = strong
      decision = {
        model = chosen,
        baseline_model = strong,
        task_class = task.task_class,
        difficulty = task.difficulty,
        role = 'builder',
        candidate_models = candidates,
        policy_version = ledger:load_policy().version or 1,
        selection_prob = 1.0,
        routing_mode = cfg.routing.mode,
        reason = policy.id,
      }
    elseif policy.id == 'Rule_TaskClass' then
      -- Simple static rule: qa/explain -> cheap, everything else -> strong
      chosen = (task.task_class == 'qa' or task.task_class == 'explain') and cheap or strong
      decision = {
        model = chosen,
        baseline_model = strong,
        task_class = task.task_class,
        difficulty = task.difficulty,
        role = 'builder',
        candidate_models = candidates,
        policy_version = 1,
        selection_prob = 1.0,
        routing_mode = 'rule',
        reason = 'static_rule:' .. task.task_class,
      }
    else
      -- Adaptive_Full: uses real ModelRouter.select over accumulated empirical ledger!
      decision = ModelRouter.select({
        config = cfg,
        prompt = task.prompt,
        role = 'builder',
        default_model = strong,
        candidates = candidates,
        ledger = ledger,
        rng = rng,
      })
      chosen = decision.model
    end

    -- 2. Execute task (mock deterministic simulation or live CopilotChat)
    local outcome, q, retries, reqs, in_tok, out_tok, dur_ms
    local eval_backend
    if opts.mode == 'live' then
      eval_backend = live_backend
      local res, err, done = nil, nil, false
      async.run(function()
        res, err = live_backend:ask({
          model = chosen,
          system_prompt = 'Answer accurately and concisely.',
          messages = { { role = 'user', content = task.prompt } },
          tools = {},
          headless = true,
          role = 'routing_eval_live',
        })
        done = true
      end)
      vim.wait(120000, function()
        return done
      end, 20)
      dur_ms = math.floor((uv.hrtime() - t0) / 1e6)
      outcome = (not err and res and vim.trim(res.content or '') ~= '') and 'completed' or 'failed'
      q = outcome == 'completed' and 0.90 or 0.15
      retries = outcome == 'completed' and 0 or 1
      reqs = 1
      in_tok = (res and res.usage and tonumber(res.usage.input_tokens)) or 600
      out_tok = (res and res.usage and tonumber(res.usage.output_tokens)) or 250
    else
      -- Deterministic mock model dynamics:
      -- strong-model succeeds cleanly on all tasks at high token cost;
      -- cheap-model succeeds cleanly on cheap_ok tasks at ~1/30 credit cost,
      -- and struggles (2 retries + low quality) on complex tasks (cheap_ok = false).
      local is_cheap = (chosen == cheap)
      if is_cheap and not task.cheap_ok then
        outcome = 'failed'
        retries = 2
        reqs = 3
        in_tok = 2400
        out_tok = 900
        q = 0.35
        dur_ms = 22
      elseif is_cheap then
        outcome = 'completed'
        retries = 0
        reqs = 1
        in_tok = 900
        out_tok = 280
        q = 0.90
        dur_ms = 8
      else
        outcome = 'completed'
        retries = 0
        reqs = 1
        in_tok = 1100
        out_tok = 350
        q = 0.95
        dur_ms = 18
      end
      eval_backend = Mock.new(function(req)
        local m = req.model
        if m == cheap and not task.cheap_ok then
          return { content = '', tokens = 800, input_tokens = 600, output_tokens = 200 }
        end
        return {
          content = 'Structured counterfactual answer for ' .. task.id .. ' by ' .. tostring(m) .. ' with verified rationale and clear steps.',
          tokens = 1100,
          input_tokens = 850,
          output_tokens = 250,
        }
      end)
    end

    local u_acc = {
      requests = reqs,
      tokens = in_tok + out_tok,
      input_tokens = in_tok,
      output_tokens = out_tok,
      detailed = reqs,
      detailed_tokens = in_tok + out_tok,
      models = {
        [chosen] = {
          requests = reqs,
          tokens = in_tok + out_tok,
          input_tokens = in_tok,
          output_tokens = out_tok,
          detailed = reqs,
          detailed_tokens = in_tok + out_tok,
        },
      },
    }
    local cost = RoutingLedger.build_cost(u_acc, {
      rates = rates,
      duration_ms = dur_ms,
      retries = retries,
    })
    session_tokens = session_tokens + (cost.tokens_billed_eq or 0)
    local primary_credits = cost.credits or 0
    local retry_credits = retries > 0 and (primary_credits * (retries / math.max(1, reqs))) or 0
    local base_credits = math.max(0, primary_credits - retry_credits)

    local actual = ledger:append({
      kind = 'actual',
      empirical = true,
      purpose = 'primary',
      task_id = string.format('%s-%02d-%s', policy.id, idx, task.id),
      task_class = task.task_class,
      difficulty = task.difficulty,
      role = 'builder',
      boundary = 'task_start',
      comparability = 'exact',
      model_id = chosen,
      candidate_models = candidates,
      policy_version = decision.policy_version,
      selection_prob = decision.selection_prob,
      ope_eligibility = decision.ope_eligibility or 'deterministic_no_positivity',
      routing_mode = decision.routing_mode,
      outcome = outcome,
      quality = q,
      quality_scale = 'execution_heuristic',
      cost = cost,
      cost_basis = 'credits',
      prompt_summary = task.prompt,
      reason = decision.reason,
    })
    sched:on_task_complete()

    -- 3. Post-hoc Method A + optional budgeted counterfactual eval (during warmup split)
    -- Strictly pure: Method B ('partial') NEVER writes a synthetic 'branch' record;
    -- full-task verification uses real isolated Method C ('branch') rollouts.
    local eval_credits = 0
    local eval_calls_task = 0
    if policy.id == 'PostHoc_Only' or policy.id == 'Counterfactual_Selective' or policy.id == 'Adaptive_Full' then
      local est = ModelCritic.evaluate(actual, {
        candidates = candidates,
        rates = rates,
        ledger = ledger,
        steps = reqs,
        tool_calls = 0,
      })
      est = ledger:append(est) or est

      if (policy.id == 'Counterfactual_Selective' or policy.id == 'Adaptive_Full') and task.split == 'warmup' then
        local sd = sched:decide(actual, est, {
          config = cfg.routing,
          ledger = ledger,
          session_tokens = session_tokens,
          allow_branch = true,
        })
        if sd.action == 'partial' or sd.action == 'branch' then
          -- For full-task routing adaptation, run genuine isolated Method C branch
          -- rollout so empirical stats come strictly from closed-loop full-task runs.
          local run_as_branch = (sd.action == 'branch') or (policy.id == 'Adaptive_Full')
          local res_id = sched:reserve(cfg.routing, actual.task_id, run_as_branch and 'branch' or 'partial', {
            session_tokens = session_tokens,
            est_calls = 1,
          })
          if res_id then
            local alt_rec
            if run_as_branch then
              local bres = Counterfactual.run_branch({
                root = ws_dir,
                prompt = task.prompt,
                alt_model = sd.alt_model,
                config = cfg,
                backend = eval_backend,
                primary_record = actual,
                purpose = 'eval_only',
                boundary = 'task_start',
                rates = rates,
                weights = cfg.routing.weights,
                ledger = ledger,
                scheduler = sched,
                reservation_id = res_id,
              })
              alt_rec = bres and bres.record
            else
              alt_rec = Counterfactual.run_partial(eval_backend, {
                boundary = sd.boundary or 'qa',
                prompt = task.prompt,
                alt_model = sd.alt_model,
                task_id = actual.task_id,
                task_class = task.task_class,
                difficulty = task.difficulty,
                role = 'builder',
                primary_record = actual,
                rates = rates,
                ledger = ledger,
                scheduler = sched,
                reservation_id = res_id,
                candidate_models = candidates,
              })
            end
            if alt_rec and alt_rec.cost then
              eval_credits = eval_credits + (alt_rec.cost.credits or 0)
              eval_calls_task = eval_calls_task + math.max(1, alt_rec.cost.requests or 1)
            else
              sched:release(res_id)
            end
          end
        end
      end
    end

    local function acc_bucket(b)
      b.tasks = b.tasks + 1
      if outcome == 'completed' then
        b.passed = b.passed + 1
      end
      b.quality_sum = b.quality_sum + q
      b.base_credits = b.base_credits + base_credits
      b.retry_credits = b.retry_credits + retry_credits
      b.primary_credits = b.primary_credits + primary_credits
      b.eval_credits = b.eval_credits + eval_credits
      b.total_credits = b.total_credits + base_credits + retry_credits + eval_credits
      b.duration_ms = b.duration_ms + dur_ms
      b.eval_calls = b.eval_calls + eval_calls_task
    end
    acc_bucket(totals.all)
    if task.split == 'eval' then
      acc_bucket(totals.eval)
    else
      acc_bucket(totals.warmup)
    end
    table.insert(totals.trials, {
      task_id = task.id,
      split = task.split,
      task_class = task.task_class,
      chosen = chosen,
      outcome = outcome,
      quality = q,
      base_credits = base_credits,
      retry_credits = retry_credits,
      primary_credits = primary_credits,
      eval_credits = eval_credits,
      total_credits = base_credits + retry_credits + eval_credits,
      retries = retries,
    })
  end

  pcall(vim.fn.delete, tmp, 'rf')
  return totals
end

--- Run the 5-policy sequential routing comparison.
---@param opts {mode:'mock'|'live'?, strong_model:string?, cheap_model:string?, rates:table?, out_dir:string?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode == 'live' and 'live' or 'mock'
  local strong = opts.strong_model or (mode == 'live' and (vim.env.EVAL_STRONG_MODEL or 'claude-sonnet-4') or 'strong-model')
  local cheap = opts.cheap_model or (mode == 'live' and (vim.env.EVAL_CHEAP_MODEL or 'gpt-4o-mini') or 'cheap-model')
  local rates = opts.rates or {
    [strong] = DEFAULT_RATES['strong-model'],
    [cheap] = DEFAULT_RATES['cheap-model'],
  }

  local results = {}
  for _, p in ipairs(M.POLICIES) do
    table.insert(results, run_policy(p, {
      mode = mode,
      strong_model = strong,
      cheap_model = cheap,
      rates = rates,
    }))
  end

  -- Compute savings vs Fixed_Strong and break-even task count (strictly including eval overhead)
  local base = results[1]
  local base_eval_total_avg = (base and base.eval.tasks > 0) and (base.eval.total_credits / base.eval.tasks) or 0
  for _, r in ipairs(results) do
    r.eval.avg_quality = r.eval.tasks > 0 and (r.eval.quality_sum / r.eval.tasks) or 0
    r.all.avg_quality = r.all.tasks > 0 and (r.all.quality_sum / r.all.tasks) or 0
    local cur_eval_total_avg = r.eval.tasks > 0 and (r.eval.total_credits / r.eval.tasks) or 0
    r.savings_per_heldout_task = base_eval_total_avg - cur_eval_total_avg
    r.net_savings_all = (base and base.all.total_credits or 0) - r.all.total_credits
    local overhead = r.all.eval_credits or 0
    if overhead > 0 and r.savings_per_heldout_task > 1e-6 then
      r.break_even_tasks = math.ceil(overhead / r.savings_per_heldout_task)
    else
      r.break_even_tasks = nil
    end
  end

  local report = {
    suite = 'routing',
    mode = mode,
    strong_model = strong,
    cheap_model = cheap,
    generated_at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    warmup_tasks = 6,
    eval_tasks = 4,
    policies = results,
  }

  if opts.out_dir and opts.out_dir ~= '' then
    vim.fn.mkdir(opts.out_dir, 'p')
    local jf = io.open(opts.out_dir .. '/results.json', 'wb')
    if jf then
      jf:write(vim.json.encode(report) .. '\n')
      jf:close()
    end
    local mf = io.open(opts.out_dir .. '/report.md', 'wb')
    if mf then
      mf:write(M.format_markdown(report))
      mf:close()
    end
  end
  return report
end

---@param report table
---@return string
function M.format_markdown(report)
  local lines = {
    '# coagent.nvim Counterfactual Model Routing Evaluation Report (5 Policies)',
    '',
    string.format(
      '- **Mode**: `%s` (%s)',
      tostring(report.mode),
      report.mode == 'live'
        and 'live CopilotChat models'
        or 'deterministic mock verification of routing pipeline, budgets, isolation & break-even accounting — NOT real LLM benchmark quality'
    ),
    string.format('- **Models**: strong=`%s`, cheap=`%s`', tostring(report.strong_model), tostring(report.cheap_model)),
    string.format('- **Sequential Split**: %d warmup/learning tasks + %d held-out evaluation tasks', report.warmup_tasks or 6, report.eval_tasks or 4),
    string.format('- **Generated at**: `%s`', tostring(report.generated_at)),
    '',
    '## Policy Comparison (Held-out Quality & Disjoint Total Cost Accounting)',
    '',
    '- **Cost identity (zero double counting)**: `Primary Cr = Base Cr + Retry Cr`, `Total Cr = Base Cr + Retry Cr + Eval Cr`.',
    '- **Break-even Tasks**: `ceil(Total Eval Cr / Held-out Net Savings per Task)` where `Held-out Net Savings/Task` includes any held-out eval spend.',
    '',
    '| Policy | Held-out Done | Held-out Q | Base Cr | Retry Cr | Eval Cr | Total Cr (All) | Held-out Savings/Task | Net Savings vs Fixed | Break-even Tasks | Time (ms) |',
    '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|',
  }
  for _, p in ipairs(report.policies or {}) do
    table.insert(
      lines,
      string.format(
        '| %s | %d/%d | %.2f | %.3f | %.3f | %.3f | %.3f | %+.3f | %+.3f | %s | %d |',
        p.policy,
        p.eval.passed,
        p.eval.tasks,
        p.eval.avg_quality or 0,
        p.all.base_credits or 0,
        p.all.retry_credits or 0,
        p.all.eval_credits or 0,
        p.all.total_credits or 0,
        p.savings_per_heldout_task or 0,
        p.net_savings_all or 0,
        p.break_even_tasks and tostring(p.break_even_tasks) or 'n/a',
        p.all.duration_ms or 0
      )
    )
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

return M
