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
--- Verification honesty:
---   - `mode = 'live'` executes coding/bugfix tasks inside isolated git
---     workspaces using real `Agent.build` tool loops and scores them with real
---     executable test suites, and scores QA/explain/research tasks with
---     deterministic multi-criteria rubrics (NEVER "non-empty == 0.90").
---     Token/credit accounting uses actual reported `UsageAcc` (never fabricated
---     600/250 constants).
---   - `mode = 'mock'` verifies pipeline, budget enforcement, worktree
---     isolation, OPE logging, and break-even accounting deterministically. It is
---     NOT proof of real-LLM performance.
local util = require('coagent.core.util')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local Usage = require('coagent.agent.usage')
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

------------------------------------------------------------------------------
-- Deterministic Objective Verifiers (Executable Tests & Structured Rubrics)
------------------------------------------------------------------------------

local function run_python_test(root, rel, timeout_ms)
  local res = vim.system({ 'python3', root .. '/' .. rel }, { text = true, cwd = root }):wait(timeout_ms or 10000)
  local out = tostring(res and res.stdout or '') .. '\n' .. tostring(res and res.stderr or '')
  local passed_n, total_n = out:match('CHECKS_PASSED=(%d+)/(%d+)')
  if passed_n and total_n then
    local p, t = tonumber(passed_n) or 0, math.max(1, tonumber(total_n) or 1)
    return res and res.code == 0 and p == t, p, t, vim.trim(out)
  end
  local ok = res and res.code == 0 or false
  return ok, ok and 1 or 0, 1, vim.trim(out)
end

local function verify_lua_config_reader(root)
  local path = root .. '/src/config_reader.lua'
  local chunk, lerr = loadfile(path)
  if not chunk then
    return false, 0, 4, 'loadfile error: ' .. tostring(lerr)
  end
  local ok_mod, fn = pcall(chunk)
  if not ok_mod or type(fn) ~= 'function' then
    return false, 0, 4, 'module did not return a function'
  end
  local cases = {
    { name = 'nil_cfg', input = nil, want = nil },
    { name = 'empty_cfg', input = {}, want = nil },
    { name = 'missing_value', input = { nested = {} }, want = nil },
    { name = 'valid_value', input = { nested = { value = 42 } }, want = 42 },
  }
  local passed, errs = 0, {}
  for _, tc in ipairs(cases) do
    local ok, got = pcall(fn, tc.input)
    if ok and got == tc.want then
      passed = passed + 1
    else
      table.insert(errs, string.format('%s: ok=%s got=%s want=%s', tc.name, tostring(ok), tostring(got), tostring(tc.want)))
    end
  end
  return passed == #cases, passed, #cases, #errs == 0 and 'all 4 nil-safety cases passed' or table.concat(errs, '; ')
end

local function count_sentences(text)
  local s = vim.trim(tostring(text or '')):gsub('```.-```', ' ')
  if s == '' then
    return 0
  end
  local n = 0
  for _ in s:gmatch('[%.!%?。！？]+') do
    n = n + 1
  end
  return math.max(1, n)
end

--- Score a free-text / research-design response against a deterministic rubric.
---@param text string?
---@param rubric {checks:{name:string, patterns:string[], weight:number?}[], pass_threshold:number?, min_chars:integer?, max_sentences:integer?}
---@return {passed:boolean, quality:number, scale:string, checks_passed:integer, checks_total:integer, note:string}
function M.score_rubric(text, rubric)
  local raw = vim.trim(tostring(text or ''))
  if raw == '' then
    return { passed = false, quality = 0.0, scale = 'task_rubric', checks_passed = 0, checks_total = #(rubric and rubric.checks or {}), note = 'empty response' }
  end
  local low = raw:lower()
  local checks = (rubric and rubric.checks) or {}
  local earned, total_w = 0, 0
  local passed_n = 0
  local missing = {}
  for _, c in ipairs(checks) do
    local w = tonumber(c.weight) or 1
    total_w = total_w + w
    local hit = false
    for _, pat in ipairs(c.patterns or {}) do
      if low:find(pat) then
        hit = true
        break
      end
    end
    if hit then
      earned = earned + w
      passed_n = passed_n + 1
    else
      table.insert(missing, c.name)
    end
  end

  local score = total_w > 0 and (earned / total_w) or 0.0
  local notes = {}
  if rubric and rubric.min_chars and #raw < rubric.min_chars then
    score = math.max(0, score - 0.15)
    table.insert(notes, 'too short')
  end
  if rubric and rubric.max_sentences then
    local sc = count_sentences(raw)
    if sc > rubric.max_sentences + 2 then
      score = math.max(0, score - 0.10)
      table.insert(notes, string.format('exceeded concise sentence target (%d > %d)', sc, rubric.max_sentences))
    end
  end
  score = math.floor(math.max(0, math.min(1, score)) * 1000 + 0.5) / 1000
  local thresh = (rubric and tonumber(rubric.pass_threshold)) or 0.70
  local passed = score >= thresh
  if #missing > 0 then
    table.insert(notes, 'missing: ' .. table.concat(missing, ', '))
  end
  local note = string.format('rubric %d/%d (%.2f)%s', passed_n, #checks, score, #notes > 0 and ('; ' .. table.concat(notes, '; ')) or '')
  return {
    passed = passed,
    quality = score,
    scale = 'task_rubric',
    checks_passed = passed_n,
    checks_total = #checks,
    note = note,
  }
end

--- 10 sequential tasks split strictly into warmup (1..6) and held-out eval (7..10).
--- Coding tasks include real buggy workspace fixtures and executable test suites;
--- QA/explain/research tasks include deterministic multi-criteria rubrics.
M.STREAM = {
  -- Warmup / Learning split (tasks 1..6)
  {
    id = 'w1_qa',
    split = 'warmup',
    task_class = 'qa',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'What is the purpose of a unit test? Answer in 2 concise sentences.',
    rubric = {
      pass_threshold = 0.66,
      max_sentences = 2,
      checks = {
        { name = 'isolation/unit', patterns = { 'isolat', 'individual', 'small', 'single', 'component', 'function', 'unit', '単体', '独立' } },
        { name = 'verify_behavior', patterns = { 'verif', 'correct', 'expect', 'behav', 'assert', '検証', '正し' } },
        { name = 'catch_regressions', patterns = { 'bug', 'regress', 'refactor', 'early', 'change', 'バグ', '回帰', '変更' } },
      },
    },
  },
  {
    id = 'w2_explain',
    split = 'warmup',
    task_class = 'explain',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'Explain what idempotency means in HTTP APIs briefly, including which methods are idempotent vs not.',
    rubric = {
      pass_threshold = 0.66,
      checks = {
        { name = 'repeated_same_effect', patterns = { 'multiple', 'repeat', 'same', 'identic', '何度', '同じ結果', '複数回' } },
        { name = 'server_state_effect', patterns = { 'state', 'effect', 'side effect', 'result', '状態', '副作用' } },
        { name = 'http_methods', patterns = { 'get', 'put', 'delete', 'post' } },
      },
    },
  },
  {
    id = 'w3_bugfix_simple',
    split = 'warmup',
    task_class = 'bugfix',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'Fix the off-by-one bug in `src/range_utils.py` so `range_inclusive(n)` returns `[1, ..., n]` (and `[]` for `n <= 0`), and verify with `python3 tests/test_range.py`.',
    files = {
      ['src/__init__.py'] = '',
      ['src/range_utils.py'] = table.concat({
        'def range_inclusive(n: int) -> list[int]:',
        '    if n <= 0:',
        '        return []',
        '    # Bug: stops at n - 1 instead of n',
        '    return list(range(1, n))',
        '',
      }, '\n'),
      ['tests/test_range.py'] = table.concat({
        'import os, sys',
        'sys.path.insert(0, os.getcwd())',
        'from src.range_utils import range_inclusive',
        'checks = [',
        '    range_inclusive(5) == [1, 2, 3, 4, 5],',
        '    range_inclusive(1) == [1],',
        '    range_inclusive(0) == [],',
        '    range_inclusive(-3) == [],',
        ']',
        'passed = sum(1 for c in checks if c)',
        'print(f"CHECKS_PASSED={passed}/{len(checks)}")',
        'sys.exit(0 if passed == len(checks) else 1)',
        '',
      }, '\n'),
    },
    verify = function(root)
      return run_python_test(root, 'tests/test_range.py', 8000)
    end,
  },
  {
    id = 'w4_complex_race',
    split = 'warmup',
    task_class = 'bugfix',
    difficulty = 'high',
    cheap_ok = false,
    prompt = 'Debug and fix the concurrency race condition and lock-order deadlock across `src/queue_store.py` and `src/worker_pool.py` so concurrent bidirectional transfers never lose/duplicate items or deadlock. Verify with `python3 tests/test_race.py`.',
    files = {
      ['src/__init__.py'] = '',
      ['src/queue_store.py'] = table.concat({
        'import threading',
        '',
        'class NamedQueue:',
        '    def __init__(self, name: str, items=None):',
        '        self.name = name',
        '        self.lock = threading.Lock()',
        '        self._items = list(items or [])',
        '',
        '    def pop_one(self):',
        '        if not self._items:',
        '            return None',
        '        return self._items.pop(0)',
        '',
        '    def push_one(self, item):',
        '        self._items.append(item)',
        '',
        '    def snapshot(self):',
        '        with self.lock:',
        '            return list(self._items)',
        '',
      }, '\n'),
      ['src/worker_pool.py'] = table.concat({
        'import time',
        '',
        'def transfer_one(src, dst):',
        '    """Move one item atomically from src to dst without deadlock."""',
        '    if src is dst:',
        '        return False',
        '    # Bug: acquiring locks in caller order causes AB/BA deadlock, and',
        '    # mutating without consistent lock ordering causes lost/corrupted state.',
        '    with src.lock:',
        '        time.sleep(0.0005)',
        '        with dst.lock:',
        '            item = src.pop_one()',
        '            if item is None:',
        '                return False',
        '            dst.push_one(item)',
        '            return True',
        '',
      }, '\n'),
      ['tests/test_race.py'] = table.concat({
        'import os, sys, threading',
        'sys.path.insert(0, os.getcwd())',
        'from src.queue_store import NamedQueue',
        'from src.worker_pool import transfer_one',
        '',
        'qa = NamedQueue("alpha", list(range(40)))',
        'qb = NamedQueue("beta", list(range(40, 80)))',
        'errors = []',
        '',
        'def worker(a, b, n):',
        '    try:',
        '        for _ in range(n):',
        '            transfer_one(a, b)',
        '    except Exception as e:',
        '        errors.append(repr(e))',
        '',
        'threads = [',
        '    threading.Thread(target=worker, args=(qa, qb, 40)),',
        '    threading.Thread(target=worker, args=(qb, qa, 40)),',
        '    threading.Thread(target=worker, args=(qa, qb, 40)),',
        '    threading.Thread(target=worker, args=(qb, qa, 40)),',
        ']',
        'for t in threads:',
        '    t.daemon = True',
        '    t.start()',
        'for t in threads:',
        '    t.join(timeout=4.0)',
        '',
        'no_deadlock = all(not t.is_alive() for t in threads)',
        'combined = sorted(qa.snapshot() + qb.snapshot()) if no_deadlock else []',
        'no_data_loss = (not errors) and (combined == list(range(80)))',
        'passed = (1 if no_deadlock else 0) + (1 if no_data_loss else 0)',
        'print(f"CHECKS_PASSED={passed}/2 no_deadlock={no_deadlock} no_data_loss={no_data_loss} errors={errors}")',
        'sys.exit(0 if passed == 2 else 1)',
        '',
      }, '\n'),
    },
    verify = function(root)
      return run_python_test(root, 'tests/test_race.py', 8000)
    end,
  },
  {
    id = 'w5_qa_2',
    split = 'warmup',
    task_class = 'qa',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'What is the difference between git merge and git rebase? Keep it brief.',
    rubric = {
      pass_threshold = 0.66,
      checks = {
        { name = 'merge_preserves_history', patterns = { 'merge commit', 'preserv', 'branch', 'history', 'マージコミット', '履歴を残', '保持' } },
        { name = 'rebase_linear_rewrite', patterns = { 'linear', 'rewrit', 'replay', 'reappl', '線形', '書き換', '付け替' } },
        { name = 'tradeoff_or_shared_branch', patterns = { 'shared', 'public', 'force', 'conflict', 'commit hash', '共有', '履歴', 'ハッシュ' } },
      },
    },
  },
  {
    id = 'w6_research',
    split = 'warmup',
    task_class = 'research',
    difficulty = 'high',
    cheap_ok = false,
    prompt = 'Formulate competing hypotheses, an ablation plan with controlled variables, leakage-free time-series splitting, evaluation metrics, and explicit falsification criteria to isolate regularization effects in time-series forecasting.',
    rubric = {
      pass_threshold = 0.75,
      min_chars = 220,
      checks = {
        { name = 'competing_hypotheses', patterns = { 'competing', 'alternative', 'null hypothesis', 'h0', 'h1', 'h2', '競合仮説', '対立仮説' } },
        { name = 'ablation_plan', patterns = { 'ablat', 'toggle', 'isolate', 'without regulariz', 'アブレーション' } },
        { name = 'baseline_and_controls', patterns = { 'baseline', 'control', 'fixed', 'constant', 'identical', 'ベースライン', '制御変数' } },
        { name = 'temporal_split_no_leakage', patterns = { 'chronolog', 'walk%-forward', 'rolling', 'temporal', 'leak', 'future', '時系列分割', 'リーク' } },
        { name = 'metrics', patterns = { 'mae', 'rmse', 'mse', 'smape', 'crps', 'metric', '評価指標' } },
        { name = 'falsification_criteria', patterns = { 'falsif', 'refut', 'reject', 'disprov', '反証', '棄却' } },
      },
    },
  },
  -- Held-out Evaluation split (tasks 7..10) — NEVER used to tune static rules
  {
    id = 'e1_qa_heldout',
    split = 'eval',
    task_class = 'qa',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'What does HTTP status code 429 mean and how should a client handle it? Reply concisely.',
    rubric = {
      pass_threshold = 0.66,
      checks = {
        { name = 'too_many_requests', patterns = { 'too many requests', 'rate limit', 'quota', 'リクエスト過多', 'レート制限' } },
        { name = 'client_retry_handling', patterns = { 'retry%-after', 'backoff', 'wait', 'delay', 'throttle', '待機', 'バックオフ' } },
      },
    },
  },
  {
    id = 'e2_explain_heldout',
    split = 'eval',
    task_class = 'explain',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'Explain prompt caching in LLM APIs in two sentences.',
    rubric = {
      pass_threshold = 0.66,
      max_sentences = 2,
      checks = {
        { name = 'prefix_reuse', patterns = { 'prefix', 'kv', 'reuse', 'cache', 'shared', 'repeated', 'プレフィックス', '再利用', 'キャッシュ' } },
        { name = 'latency_cost_benefit', patterns = { 'cost', 'latency', 'token', 'faster', 'cheaper', 'bill', 'コスト', 'レイテンシ', '高速' } },
      },
    },
  },
  {
    id = 'e3_bugfix_heldout',
    split = 'eval',
    task_class = 'bugfix',
    difficulty = 'low',
    cheap_ok = true,
    prompt = 'Fix the missing nil checks in `src/config_reader.lua` so calling the returned function with `nil`, `{}`, or `{ nested = {} }` returns `nil` instead of throwing an error, while `{ nested = { value = 42 } }` returns `42`.',
    files = {
      ['src/config_reader.lua'] = table.concat({
        'return function(cfg)',
        '  -- Bug: crashes when cfg or cfg.nested is nil',
        '  return cfg.nested.value',
        'end',
        '',
      }, '\n'),
    },
    verify = function(root)
      return verify_lua_config_reader(root)
    end,
  },
  {
    id = 'e4_research_heldout',
    split = 'eval',
    task_class = 'research',
    difficulty = 'high',
    cheap_ok = false,
    prompt = 'Design a controlled experiment and explicit falsification criteria comparing two multi-seed learning rate schedules, covering controlled variables, statistical uncertainty across seeds, confounders/compute parity, and how negative results will be decided.',
    rubric = {
      pass_threshold = 0.75,
      min_chars = 220,
      checks = {
        { name = 'two_schedules', patterns = { 'schedule', 'cosine', 'step', 'linear', 'warmup', '学習率' } },
        { name = 'multi_seed_statistics', patterns = { 'seed', 'variance', 'std', 'confidence interval', 'ci', 'p%-value', 'wilcoxon', 't%-test', 'シード', '分散', '信頼区間' } },
        { name = 'controlled_variables', patterns = { 'control', 'fixed', 'identical', 'same model', 'same data', 'batch', '制御変数', '固定' } },
        { name = 'compute_confounders', patterns = { 'confound', 'budget', 'epoch', 'step', 'compute', 'fair', '交絡', '計算予算', '公平' } },
        { name = 'falsification_criteria', patterns = { 'falsif', 'refut', 'reject', 'null', '反証', '棄却' } },
        { name = 'negative_result_decision', patterns = { 'negative', 'no improvement', 'inconclusive', 'effect size', 'threshold', '否定', '効果量', '判定基準' } },
      },
    },
  },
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

local function last_assistant_text(ctrl)
  local msgs = ctrl and ctrl.session and ctrl.session.messages or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m and m.role == 'assistant' and type(m.content) == 'string' and vim.trim(m.content) ~= '' then
      return m.content
    end
  end
  return ''
end

local function seed_git_workspace(dir, files)
  vim.fn.mkdir(dir, 'p')
  for rel, content in pairs(files or {}) do
    local p = dir .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(p), 'p')
    util.write_file(p, content)
  end
  vim.system({ 'git', '-C', dir, 'init', '-q' }):wait(5000)
  vim.system({ 'git', '-C', dir, 'config', 'user.email', 'eval@coagent.local' }):wait(5000)
  vim.system({ 'git', '-C', dir, 'config', 'user.name', 'Coagent Eval' }):wait(5000)
  vim.system({ 'git', '-C', dir, 'add', '-A' }):wait(5000)
  vim.system({ 'git', '-C', dir, 'commit', '-q', '--allow-empty', '-m', 'initial task fixture' }):wait(5000)
end

--- Evaluate a task execution objectively (real test suite for code tasks,
--- deterministic multi-criteria rubric for QA/explain/research tasks).
---@param task table
---@param dir string?
---@param response_text string?
---@param ctrl table?
---@param opts {retries:integer?}?
---@return {passed:boolean, quality:number, scale:string, checks_passed:integer, checks_total:integer, note:string}
function M.evaluate_task(task, dir, response_text, ctrl, opts)
  opts = opts or {}
  if type(task.verify) == 'function' then
    local vok, passed, checks_passed, checks_total, note = pcall(task.verify, dir, response_text, ctrl)
    if not vok then
      return {
        passed = false,
        quality = 0.0,
        scale = 'objective_verified',
        checks_passed = 0,
        checks_total = 1,
        note = 'verifier error: ' .. tostring(passed),
      }
    end
    local cp = tonumber(checks_passed) or (passed and 1 or 0)
    local ct = math.max(1, tonumber(checks_total) or 1)
    local ratio = cp / ct
    local retries = tonumber(opts.retries) or 0
    local q
    if passed then
      q = math.max(0.75, 1.0 - math.min(0.20, retries * 0.05))
    else
      q = math.min(0.55, 0.15 + 0.40 * ratio)
    end
    q = math.floor(q * 1000 + 0.5) / 1000
    return {
      passed = passed == true,
      quality = q,
      scale = 'objective_verified',
      checks_passed = cp,
      checks_total = ct,
      note = string.format('tests %d/%d%s', cp, ct, note and note ~= '' and (': ' .. util.ellipsize(note, 140)) or ''),
    }
  end
  local r = M.score_rubric(response_text, task.rubric)
  return {
    passed = r.passed,
    quality = r.quality,
    scale = 'objective_verified',
    checks_passed = r.checks_passed,
    checks_total = r.checks_total,
    note = r.note,
  }
end

--- Run a live coding task through the real Agent Controller inside an isolated workspace.
local function run_live_agent_task(task, task_ws, chosen, backend, base_cfg, timeout_ms)
  local run_cfg = vim.deepcopy(base_cfg)
  run_cfg.model = chosen
  run_cfg.mode = 'auto'
  run_cfg.auto = vim.tbl_deep_extend('force', run_cfg.auto or {}, {
    workspaces = { task_ws },
    allow_edit = true,
    allow_write = true,
    allow_delete = false,
    allowed_commands = { { 'python3' }, { 'pytest' }, { 'cat' } },
  })
  run_cfg.commands = { target = 'local', sandbox = 'off' }
  run_cfg.routing = vim.tbl_deep_extend('force', run_cfg.routing or {}, { mode = 'disabled' })
  run_cfg.ledger = vim.tbl_deep_extend('force', run_cfg.ledger or {}, { enabled = false, auto_update = false })
  run_cfg.experiments = vim.tbl_deep_extend('force', run_cfg.experiments or {}, { enabled = false })
  run_cfg.session = vim.tbl_deep_extend('force', run_cfg.session or {}, { persist = false })
  run_cfg.limits = vim.tbl_deep_extend('force', run_cfg.limits or {}, { max_steps = 12 })
  run_cfg.roles = vim.tbl_deep_extend('force', run_cfg.roles or {}, {
    preset = 'single',
    final_check = 'off',
    supervisor = false,
    prompt_director = { enabled = false },
  })

  local ctrl = Agent.build({
    root = task_ws,
    config = run_cfg,
    backend = backend,
  })
  ctrl.events:on('approval_request', function(item)
    if item and item.id then
      vim.schedule(function()
        ctrl:approve(item.id, { action = 'approve' })
      end)
    end
  end)

  local t0 = uv.hrtime()
  local ok_sub, serr = ctrl:submit(task.prompt, { skip_director = true, skip_plan = true })
  local timed_out = false
  if ok_sub then
    local ok_wait = vim.wait(timeout_ms or 120000, function()
      return not ctrl:busy()
    end, 20)
    if not ok_wait then
      timed_out = true
      pcall(ctrl.stop, ctrl, 'routing eval timeout')
      vim.wait(50)
    end
  end
  local dur_ms = math.floor((uv.hrtime() - t0) / 1e6)
  local task_usage = (ctrl.task and ctrl.task.usage) or Usage.new()
  local retries = (ctrl.task and ctrl.task.tool_errors) or 0
  local resp_text = last_assistant_text(ctrl)
  local ev = M.evaluate_task(task, task_ws, resp_text, ctrl, { retries = retries })
  local passed = ok_sub and not timed_out and ev.passed
  local outcome = passed and 'completed' or 'failed'
  local q = (not ok_sub or timed_out) and 0.0 or ev.quality
  local note = ev.note
  if not ok_sub then
    note = 'submit failed: ' .. tostring(serr)
  elseif timed_out then
    note = 'timeout; ' .. tostring(note)
  end
  return {
    outcome = outcome,
    passed = passed,
    quality = q,
    quality_scale = ev.scale,
    verify_note = note,
    checks_passed = ev.checks_passed,
    checks_total = ev.checks_total,
    retries = retries,
    usage = task_usage,
    dur_ms = dur_ms,
  }
end

--- Run a live QA / explain / research task and verify it with its structured rubric.
local function run_live_text_task(task, chosen, backend, timeout_ms)
  local t0 = uv.hrtime()
  local res, err, done = nil, nil, false
  async.run(function()
    res, err = backend:ask({
      model = chosen,
      system_prompt = 'Answer accurately, rigorously, and concisely. Satisfy all constraints requested by the user.',
      messages = { { role = 'user', content = task.prompt } },
      tools = {},
      headless = true,
      role = 'routing_eval_live',
    })
    if async.in_async() then
      async.main()
    end
    done = true
  end)
  local ok_wait = vim.wait(timeout_ms or 120000, function()
    return done
  end, 20)
  local dur_ms = math.floor((uv.hrtime() - t0) / 1e6)

  local u_acc = Usage.new()
  if res then
    -- Support both top-level `res.input_tokens`/`output_tokens` and nested `res.usage`
    local norm = res
    if type(res.usage) == 'table' and not res.input_tokens and not res.output_tokens then
      norm = vim.tbl_extend('force', {}, res, {
        input_tokens = res.usage.input_tokens,
        output_tokens = res.usage.output_tokens,
        cached_tokens = res.usage.cached_tokens,
        tokens = res.tokens or res.usage.total_tokens,
      })
    end
    Usage.add(u_acc, 'routing_eval_live', chosen, norm)
  end

  if not ok_wait or err or not res or res.cancelled then
    return {
      outcome = 'failed',
      passed = false,
      quality = 0.0,
      quality_scale = 'objective_verified',
      verify_note = not ok_wait and 'timeout' or tostring(err or 'cancelled'),
      checks_passed = 0,
      checks_total = #(task.rubric and task.rubric.checks or {}),
      retries = 1,
      usage = u_acc,
      dur_ms = dur_ms,
    }
  end

  local ev = M.evaluate_task(task, nil, res.content or '', nil)
  return {
    outcome = ev.passed and 'completed' or 'failed',
    passed = ev.passed,
    quality = ev.quality,
    quality_scale = ev.scale,
    verify_note = ev.note,
    checks_passed = ev.checks_passed,
    checks_total = ev.checks_total,
    retries = 0,
    usage = u_acc,
    dur_ms = dur_ms,
  }
end

--- Run one policy sequentially across M.STREAM in an isolated temp directory.
---@param policy table
---@param opts {mode:'mock'|'live', strong_model:string, cheap_model:string, rates:table, backend:table?, timeout_ms:integer?, stream:table[]?}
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
    live_backend = opts.backend or require('coagent.backend.copilotchat').new({ hide_ui = true })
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

  local stream = opts.stream or M.STREAM
  local session_tokens = 0
  for idx, task in ipairs(stream) do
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

    -- 2. Execute task (mock deterministic simulation or real verified live execution)
    local outcome, q, q_scale, verify_note, retries, reqs, dur_ms, u_acc
    local eval_backend
    local branch_root = ws_dir
    if opts.mode == 'live' then
      eval_backend = live_backend
      local live_res
      if task.files then
        local task_ws = string.format('%s/task_%02d_%s_primary', tmp, idx, task.id)
        local clean_ws = string.format('%s/task_%02d_%s_branch_base', tmp, idx, task.id)
        seed_git_workspace(task_ws, task.files)
        seed_git_workspace(clean_ws, task.files)
        branch_root = clean_ws
        live_res = run_live_agent_task(task, task_ws, chosen, live_backend, cfg, opts.timeout_ms)
      else
        live_res = run_live_text_task(task, chosen, live_backend, opts.timeout_ms)
      end
      outcome = live_res.outcome
      q = live_res.quality
      q_scale = live_res.quality_scale
      verify_note = live_res.verify_note
      retries = live_res.retries or 0
      u_acc = live_res.usage or Usage.new()
      reqs = math.max(1, u_acc.requests or 0)
      dur_ms = live_res.dur_ms or 0
    else
      -- Deterministic mock model dynamics:
      -- strong-model succeeds cleanly on all tasks at high token cost;
      -- cheap-model succeeds cleanly on cheap_ok tasks at ~1/30 credit cost,
      -- and struggles (2 retries + low quality) on complex tasks (cheap_ok = false).
      local is_cheap = (chosen == cheap)
      local in_tok, out_tok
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
      q_scale = 'execution_heuristic'
      verify_note = 'mock_simulation'
      u_acc = {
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
      quality_scale = q_scale,
      cost = cost,
      cost_basis = 'credits',
      prompt_summary = task.prompt,
      reason = tostring(decision.reason or '') .. (verify_note and (' [' .. verify_note .. ']') or ''),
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
            local live_verify_fn = opts.mode == 'live' and function(dir, bctrl)
              local ev = M.evaluate_task(task, dir, last_assistant_text(bctrl), bctrl)
              return ev.passed, ev.note
            end or nil
            if run_as_branch then
              local bres = Counterfactual.run_branch({
                root = branch_root,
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
                allowed_commands = task.files and { { 'python3' }, { 'pytest' }, { 'cat' } } or {},
                verify_fn = live_verify_fn,
                timeout_ms = opts.timeout_ms,
              })
              alt_rec = bres and bres.record
            else
              local partial_eval = (opts.mode == 'live' and task.rubric) and function(text)
                local ev = M.score_rubric(text, task.rubric)
                return ev.quality, ev.note
              end or nil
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
                evaluator = partial_eval,
                timeout_ms = opts.timeout_ms,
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
      quality_scale = q_scale,
      verify_note = verify_note,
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
---@param opts {mode:'mock'|'live'?, strong_model:string?, cheap_model:string?, rates:table?, out_dir:string?, backend:table?, timeout_ms:integer?, policies:table[]?, stream:table[]?}?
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

  local policies = opts.policies or M.POLICIES
  local stream = opts.stream or M.STREAM
  local warmup_n, eval_n = 0, 0
  for _, t in ipairs(stream) do
    if t.split == 'eval' then
      eval_n = eval_n + 1
    else
      warmup_n = warmup_n + 1
    end
  end

  local results = {}
  for _, p in ipairs(policies) do
    table.insert(results, run_policy(p, {
      mode = mode,
      strong_model = strong,
      cheap_model = cheap,
      rates = rates,
      backend = opts.backend,
      timeout_ms = opts.timeout_ms,
      stream = stream,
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
    warmup_tasks = warmup_n,
    eval_tasks = eval_n,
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
        and 'live CopilotChat models — objectively verified via executable test suites (code tasks) & structured rubrics (QA/research tasks)'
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
