-- Comprehensive unit & integration tests for Continuous Code & Research Consolidation (Phases 1–6)
local util = require('coagent.core.util')
local Prompt = require('coagent.agent.prompt')
local TaskSpec = require('coagent.agent.task_spec')
local PromptDirector = require('coagent.agent.prompt_director')
local Research = require('coagent.agent.research')
local ResearchLedger = require('coagent.agent.research_ledger')
local Experiments = require('coagent.agent.experiments')
local CA = require('coagent.agent.code_analysis')
local Consolidation = require('coagent.agent.consolidation')
local EvalConsolidation = require('coagent.eval.consolidation')
local Mock = require('coagent.backend.mock')

local function make_temp_dir()
  local d = vim.fn.tempname()
  vim.fn.mkdir(d, 'p')
  return vim.uv.fs_realpath(d) or d
end

local function write_files(root, files)
  for rel, body in pairs(files) do
    local p = root .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(p), 'p')
    util.write_file(p, body)
  end
end

local function git(root, args)
  local cmd = vim.list_extend({ 'git', '-C', root }, args)
  local r = vim.system(cmd, { text = true }):wait(10000)
  assert.equals(0, r.code, 'git failed: ' .. table.concat(args, ' ') .. ' -> ' .. tostring(r.stderr))
  return vim.trim(r.stdout or '')
end

local function setup_agent(root, state_dir, extra)
  local agent = require('coagent')
  agent._reset()
  local opts = vim.tbl_deep_extend('force', {
    backend = Mock.new({}),
    model = 'gpt-6-luna',
    root = root,
    mode = 'auto',
    auto = { workspaces = { root }, allowed_commands = { { 'python3' }, { 'sh' } } },
    commands = { sandbox = 'off' },
    ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false, repo_intelligence = { enabled = true } },
    research = { enabled = false },
    experiments = { dir = state_dir .. '/experiments', max_entries = 10 },
    session = { persist = false, dir = state_dir .. '/sessions' },
    ui = { render_throttle_ms = 0 },
  }, extra or {})
  agent.setup(opts)
  return agent, agent.controller()
end

describe('Continuous Code & Research Consolidation (Phases 1-6)', function()
  ---------------------------------------------------------------------------
  -- Phase 1: Lean Coding
  ---------------------------------------------------------------------------
  describe('Phase 1: Lean Coding in Prompt, TaskSpec, PromptDirector & Skills', function()
    it('includes concise Lean Coding principles in both standard and minimal prompts even with Prompt Director OFF', function()
      local root = make_temp_dir()
      local std_prompt = Prompt.build({ root = root, mode = 'supervised', tools = {} })
      assert.is_truthy(std_prompt:find('prefer existing capabilities', 1, true))
      assert.is_truthy(std_prompt:find('smallest complete solution', 1, true))
      assert.is_truthy(Prompt.MINIMAL_BASE:find('prefer existing capabilities', 1, true))
      assert.is_truthy(Prompt.MINIMAL_BASE:find('keep intentionally different research methods separate', 1, true))
      vim.fn.delete(root, 'rf')
    end)

    it('renders TaskSpec.lean_guidance for execution intent and omits it when empty or for consultation', function()
      local exec_spec, err = TaskSpec.validate({
        version = 1,
        action = 'enhance',
        intent = 'execution',
        objective = 'Add RMSE helper',
        lean_guidance = {
          'Reuse lib/metrics.py instead of reimplementing RMSE',
          'Avoid speculative abstraction layers',
        },
      })
      assert.is_nil(err)
      assert.equals(2, #exec_spec.lean_guidance)
      local txt = TaskSpec.format_for_execution(exec_spec)
      assert.is_truthy(txt:find('Lean coding guidance', 1, true))
      assert.is_truthy(txt:find('Reuse lib/metrics.py', 1, true))

      local consult_spec = TaskSpec.validate({
        version = 1,
        action = 'enhance',
        intent = 'consultation',
        objective = 'Explain RMSE vs MAE',
        lean_guidance = { 'Should not appear for pure consultation' },
      })
      local ctxt = TaskSpec.format_for_execution(consult_spec)
      assert.is_nil(ctxt:find('Lean coding guidance', 1, true))
    end)

    it('restricts Prompt Director Lean Coding guidance to execution intents and keeps consolidation skill opt-in', function()
      assert.is_truthy(PromptDirector.PROMPT:find('lean_guidance', 1, true))
      assert.is_truthy(PromptDirector.PROMPT:find('execution tasks only', 1, true))

      -- Opt-in default OFF preserves existing skill counts
      local default_paths = Research.builtin_skill_paths({ research = { enabled = false }, consolidation = { builtin_skills = false } })
      assert.equals(0, #default_paths)

      -- Opt-in ON discovers skills/consolidation/verified-consolidation/SKILL.md
      local optin_paths = Research.builtin_skill_paths({ research = { enabled = false }, consolidation = { builtin_skills = true } })
      assert.equals(1, #optin_paths)
      assert.is_truthy(optin_paths[1]:find('skills/consolidation', 1, true))
      assert.equals(1, vim.fn.filereadable(optin_paths[1] .. '/verified-consolidation/SKILL.md'))
    end)
  end)

  ---------------------------------------------------------------------------
  -- Phase 2: Experiment Lifecycle Management
  ---------------------------------------------------------------------------
  describe('Phase 2: Experiment Manifest, Lossless Snapshots, Archive Split & Isolated Reproduction', function()
    local root, state_dir, agent

    before_each(function()
      root = make_temp_dir()
      state_dir = make_temp_dir()
    end)

    after_each(function()
      if agent then agent._reset() end
      vim.fn.delete(root, 'rf')
      vim.fn.delete(state_dir, 'rf')
    end)

    it('captures full dirty diff + safe untracked files while excluding secrets & huge binaries, never mutating git state', function()
      write_files(root, {
        ['train.py'] = 'print("val_loss=0.42")\n',
      })
      git(root, { 'init' })
      git(root, { 'config', 'user.email', 'test@example.com' })
      git(root, { 'config', 'user.name', 'Tester' })
      git(root, { 'add', 'train.py' })
      git(root, { 'commit', '-m', 'init' })

      -- Make tracked file dirty + add safe untracked helper + secret .env + weight .pt
      write_files(root, {
        ['train.py'] = 'print("val_loss=0.31")\n',
        ['helper_cfg.py'] = 'LR = 0.01\n',
        ['.env'] = 'SECRET_KEY=supersecret\n',
        ['weights.pt'] = 'binary-weights-stub',
      })
      local status_before = git(root, { 'status', '--porcelain' })

      local ctrl
      agent, ctrl = setup_agent(root, state_dir)
      local run = ctrl.experiments:begin('python3 train.py --lr 0.01 --seed 7', root, { force = true })
      local e = run.finish({ code = 0, output = 'val_loss=0.31\n' })

      -- User's git working tree MUST remain completely untouched
      assert.equals(status_before, git(root, { 'status', '--porcelain' }))

      local manifest = ctrl.experiments:manifest(e.id)
      assert.equals(1, manifest.schema_version)
      assert.equals('EXP-#1', manifest.experiment_id)
      assert.equals('git', manifest.source.vcs)
      assert.is_true(manifest.source.dirty)
      assert.is_true(manifest.source.patch_saved)
      local patch_file = manifest.source.snapshot_ref .. '/changes.patch'
      assert.equals(1, vim.fn.filereadable(patch_file))
      assert.is_truthy((util.read_file(patch_file) or ''):find('0.31', 1, true))

      -- Safe untracked helper captured; secret .env and weights.pt excluded!
      -- Because secret/weight files were omitted, reproducibility honestly reports `partial`!
      local snap_dir = manifest.source.snapshot_ref .. '/untracked'
      assert.equals(1, vim.fn.filereadable(snap_dir .. '/helper_cfg.py'))
      assert.equals(0, vim.fn.filereadable(snap_dir .. '/.env'))
      assert.equals(0, vim.fn.filereadable(snap_dir .. '/weights.pt'))
      assert.equals('partial', manifest.reproducibility.status)
    end)

    it('reproduces a git_dirty experiment in an isolated worktree with approval gate and separates code vs result reproduction', function()
      write_files(root, {
        ['train.py'] = 'print("val_loss=0.50")\n',
        ['requirements.txt'] = 'numpy==1.26.4\n',
      })
      git(root, { 'init' })
      git(root, { 'config', 'user.email', 'test@example.com' })
      git(root, { 'config', 'user.name', 'Tester' })
      git(root, { 'add', 'train.py', 'requirements.txt' })
      git(root, { 'commit', '-m', 'init' })

      -- Dirty edit producing val_loss=0.25
      write_files(root, {
        ['train.py'] = 'print("val_loss=0.25")\n',
      })
      local ctrl
      agent, ctrl = setup_agent(root, state_dir)
      local run = ctrl.experiments:begin('python3 train.py', root, { force = true })
      local e = run.finish({ code = 0, output = 'val_loss=0.25\n' })

      -- Now change live workspace to something completely different
      write_files(root, {
        ['train.py'] = 'print("val_loss=9.99")\n',
      })

      -- Without approval, reproduction MUST refuse to run
      local unapproved = ctrl.experiments:reproduce(e.id, { approved = false })
      assert.is_false(unapproved.ok)
      assert.is_truthy(tostring(unapproved.err):find('approval', 1, true))

      -- With approval, reproduces the dirty snapshot (val_loss=0.25) in isolation!
      local repro = ctrl.experiments:reproduce(e.id, { approved = true })
      assert.is_true(repro.ok, tostring(repro.err))
      assert.is_true(repro.code_reproduced)
      assert.is_true(repro.result_reproduced)
      assert.equals('complete', repro.status)

      -- Live workspace MUST still have 9.99 untouched!
      assert.is_truthy((util.read_file(root .. '/train.py') or ''):find('9.99', 1, true))

      -- Manifest now reflects complete reproducibility + reproduction_runs record
      local m2 = ctrl.experiments:manifest(e.id)
      assert.equals('complete', m2.reproducibility.status)
      assert.equals(1, #(m2.reproducibility.reproduction_runs or {}))
    end)

    it('moves older experiments losslessly to Archive instead of deleting them and preserves IDs', function()
      write_files(root, { ['run.py'] = 'print("acc=0.8")\n' })
      local ctrl
      agent, ctrl = setup_agent(root, state_dir, { experiments = { dir = state_dir .. '/experiments', max_entries = 3 } })

      for i = 1, 5 do
        local r = ctrl.experiments:begin('python3 run.py --step ' .. i, root, { force = true })
        r.finish({ code = 0, output = string.format('acc=0.%d\n', 5 + i) })
      end

      -- Active has <=3 entries, Archived has the older ones, total = 5 (ZERO deleted!)
      local active = ctrl.experiments:list()
      local archived = ctrl.experiments:list_archived()
      local all = ctrl.experiments:list({ include_archived = true })
      assert.equals(3, #active)
      assert.equals(2, #archived)
      assert.equals(5, #all)

      -- Old archived ID #1 is still retrievable via get('EXP-#1') and search()
      local old1 = ctrl.experiments:get('EXP-#1')
      assert.is_not_nil(old1)
      assert.equals(1, old1.id)
      local found = ctrl.experiments:search('step 1', { include_archived = true })
      assert.equals(1, #found)
      assert.equals(1, found[1].id)

      -- Next ID continues monotonically (6), never colliding with archived IDs
      local r6 = ctrl.experiments:begin('python3 run.py --step 6', root, { force = true })
      local e6 = r6.finish({ code = 0, output = 'acc=0.99\n' })
      assert.equals(6, e6.id)
    end)

    it('handles remote experiment gracefully as partial/unavailable without claiming local code reproduction', function()
      write_files(root, { ['run.py'] = 'print("loss=0.1")\n' })
      local ctrl
      agent, ctrl = setup_agent(root, state_dir)
      local r = ctrl.experiments:begin('python3 run.py', root, { force = true, host = 'gpu-box.internal' })
      local e = r.finish({ code = 0, output = 'loss=0.1\n' })
      local m = ctrl.experiments:manifest(e.id)
      assert.is_true(m.source.remote)
      assert.equals('partial', m.reproducibility.status)
    end)
  end)

  ---------------------------------------------------------------------------
  -- Phase 3, 4 & 5: Extended Audit, Verified Consolidation & Knowledge Normalization
  ---------------------------------------------------------------------------
  describe('Phases 3-5: Extended Audit, Verified Consolidation & Research Ledger Normalization', function()
    local root, state_dir, agent, ctrl

    before_each(function()
      root = make_temp_dir()
      state_dir = make_temp_dir()
      write_files(root, {
        ['lib/math_util.py'] = [[
def scale_val(x, k):
    return round(x * k, 4)
]],
        ['exp_a.py'] = [[
import json
def normalize_and_score(xs, k):
    m = sum(xs) / len(xs)
    v = sum((x - m) ** 2 for x in xs) / len(xs)
    s = (v ** 0.5) or 1.0
    out = [(x - m) / s * k for x in xs]
    return round(sum(abs(z) for z in out) / len(out), 4)

if __name__ == "__main__":
    print(json.dumps({"score": normalize_and_score([1.0, 2.0, 3.0, 4.0], 1.0)}))
]],
        ['exp_b.py'] = [[
import json
def normalize_and_score(xs, k):
    m = sum(xs) / len(xs)
    v = sum((x - m) ** 2 for x in xs) / len(xs)
    s = (v ** 0.5) or 1.0
    out = [(x - m) / s * k for x in xs]
    return round(sum(abs(z) for z in out) / len(out), 4)

if __name__ == "__main__":
    print(json.dumps({"score": normalize_and_score([1.0, 2.0, 3.0, 4.0], 2.0)}))
]],
        ['tests/test_scores.py'] = [[
import subprocess, json, sys
a = json.loads(subprocess.check_output([sys.executable, "exp_a.py"], text=True))
b = json.loads(subprocess.check_output([sys.executable, "exp_b.py"], text=True))
assert a["score"] > 0 and abs(b["score"] - 2 * a["score"]) < 1e-3
print("SCORES_OK")
]],
      })
      agent, ctrl = setup_agent(root, state_dir, { research = { enabled = true } })
    end)

    after_each(function()
      if agent then agent._reset() end
      vim.fn.delete(root, 'rf')
      vim.fn.delete(state_dir, 'rf')
    end)

    it('runs extended /ledger audit --local with 0 LLM, generates CON-NNN candidates, and hits incremental analysis cache on 2nd run', function()
      local ok1, res1 = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok1)
      assert.equals(0, #ctrl.backend.requests)
      assert.is_true(#res1.candidates >= 1)
      assert.equals('CON-001', res1.candidates[1].id)
      assert.equals('static_analysis', res1.candidates[1].provenance)
      assert.is_true((res1.analysis.metrics.code_tokens_est or 0) > 0)
      assert.is_false(res1.analysis.metrics.exact_tokenizer)
      assert.equals(0, res1.analysis.cache_hits)
      assert.is_true(res1.analysis.cache_misses >= 3)

      -- Second run hits persistent incremental cache for unchanged files
      local ok2, res2 = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok2)
      assert.equals(0, #ctrl.backend.requests)
      assert.is_true(res2.analysis.cache_hits >= 3)
      assert.equals(0, res2.analysis.cache_misses)
    end)

    it('enforces Verified Consolidation tamper detection, independent verification, and acceptance gating', function()
      local ok_a, res_a = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok_a)
      local cand = res_a.candidates[1]
      assert.is_not_nil(cand)

      -- Acceptance MUST be refused before verification
      local acc_early, err_early = Consolidation.accept_candidate(ctrl.ledger, cand.id)
      assert.is_false(acc_early)
      assert.is_truthy(tostring(err_early):find('not passed independent verification', 1, true))

      -- Stage 3: Freeze baseline
      local fr = Consolidation.freeze_baseline(ctrl, cand, {
        frozen_tests = { 'tests/test_scores.py' },
        commands = { 'python3 tests/test_scores.py' },
      })
      assert.is_true(fr.ok, tostring(fr.err))

      -- Tampering with frozen test file MUST be caught by SHA-256 tamper detector!
      local orig_test = util.read_file(root .. '/tests/test_scores.py')
      util.write_file(root .. '/tests/test_scores.py', 'print("FAKE_PASS")\n')
      local tamper_res = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_false(tamper_res.ok)
      assert.equals(1, #(tamper_res.tampered_tests or {}))
      assert.equals('tests/test_scores.py', tamper_res.tampered_tests[1])

      -- Restore frozen test file and perform genuine deduplicating consolidation
      util.write_file(root .. '/tests/test_scores.py', orig_test)
      write_files(root, {
        ['lib/shared_score.py'] = [[
def normalize_and_score(xs, k):
    m = sum(xs) / len(xs)
    s = ((sum((x - m) ** 2 for x in xs) / len(xs)) ** 0.5) or 1.0
    return round(sum(abs((x - m) / s * k) for x in xs) / len(xs), 4)
]],
        ['exp_a.py'] = "import json\nfrom lib.shared_score import normalize_and_score\nif __name__=='__main__': print(json.dumps({'score': normalize_and_score([1.0,2.0,3.0,4.0], 1.0)}))\n",
        ['exp_b.py'] = "import json\nfrom lib.shared_score import normalize_and_score\nif __name__=='__main__': print(json.dumps({'score': normalize_and_score([1.0,2.0,3.0,4.0], 2.0)}))\n",
      })

      -- Independent verification succeeds with measurable token & cluster reduction!
      local vr = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_true(vr.ok, tostring(vr.err))
      assert.is_true(vr.frozen_tests_intact)
      assert.is_true(vr.commands_passed)
      assert.is_true(vr.reduction.target_tokens_delta < 0)

      -- Acceptance gate now passes and records Ledger entry
      local acc_ok, acc_err = Consolidation.accept_candidate(ctrl.ledger, cand.id)
      assert.is_true(acc_ok, tostring(acc_err))
      local saved = Consolidation.get_candidate(ctrl.ledger, cand.id)
      assert.equals('accepted', saved.status)
    end)

    it('detects Knowledge Audit issues, normalizes duplicate claims without losing IDs/refutations, and slims query digest', function()
      ctrl.ledger:ensure()
      ResearchLedger.upsert(ctrl.ledger, 'rq', { title = 'Resolved question', question = 'Is method X effective?', status = 'resolved' })
      ResearchLedger.upsert(ctrl.ledger, 'hypothesis', { title = 'Linear scaling fails', statement = 'Linear scaling improves accuracy on benchmark Y', status = 'refuted', rq = 'RQ-001' })
      ResearchLedger.upsert(ctrl.ledger, 'hypothesis', { title = 'Retry linear scaling', statement = 'Linear scaling improves accuracy on benchmark Y', status = 'open', rq = 'RQ-001' })
      ResearchLedger.upsert(ctrl.ledger, 'evidence', { title = 'Scoped subset test', summary = 'Measured accuracy=0.91 only on split A subset', status = 'verified' })
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Z-score stabilizes drift', statement = 'Z-score normalization stabilizes scale drift across runs', evidence = 'EV-001', status = 'supported' })
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Z-score stabilizes drift dup', statement = 'Z-score normalization stabilizes scale drift across runs', evidence = 'EV-001', caveats = 'Small sample', status = 'supported' })
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Refuted claim preserved', statement = 'Z-score normalization stabilizes scale drift across runs', evidence = 'EV-001', status = 'refuted' })
      ResearchLedger.upsert(ctrl.ledger, 'next_action', { title = 'Old todo', status = 'open', related = 'RQ-001' })

      -- Knowledge Audit detects reproposed refuted hypothesis, contradictory claims, missing caveat, and stale action on resolved RQ
      local ka = ResearchLedger.audit_integrity(ctrl.ledger, ctrl.experiments)
      local kinds = {}
      for _, iss in ipairs(ka.issues or {}) do
        if iss.kind then kinds[iss.kind] = true end
      end
      assert.is_true(kinds.reproposed_refuted_hypothesis == true)
      assert.is_true(kinds.contradictory_claims == true)
      assert.is_true(kinds.missing_applicability_caveat == true)
      assert.is_true(kinds.stale_action_on_resolved_rq == true)

      -- Digest BEFORE normalization includes both duplicate active claims
      local d_before = ResearchLedger.digest(ctrl.ledger, { query = 'Z-score normalization', max_bytes = 4000, exp_log = ctrl.experiments }) or ''
      assert.is_truthy(d_before:find('CLM-001', 1, true))
      assert.is_truthy(d_before:find('CLM-002', 1, true))

      -- Knowledge Normalization links CLM-002 -> CLM-001 as superseded, NEVER collapses refuted CLM-003, preserves ALL IDs
      local norm = ResearchLedger.normalize_knowledge(ctrl.ledger)
      assert.equals(1, norm.canonical_count)
      assert.equals(1, norm.superseded_count)
      local parsed = ResearchLedger.read(ctrl.ledger)
      assert.is_not_nil(parsed.by_id['CLM-001'])
      assert.is_not_nil(parsed.by_id['CLM-002'])
      assert.is_not_nil(parsed.by_id['CLM-003'])
      assert.equals('superseded', parsed.by_id['CLM-002'].fields.status)
      assert.equals('refuted', parsed.by_id['CLM-003'].fields.status)
      -- Caveat from CLM-002 was merged onto canonical CLM-001
      assert.is_truthy((parsed.by_id['CLM-001'].fields.caveats or ''):find('Small sample', 1, true))

      -- Digest AFTER normalization omits superseded CLM-002 while keeping canonical CLM-001 and refuted CLM-003
      local d_after = ResearchLedger.digest(ctrl.ledger, { query = 'Z-score normalization', max_bytes = 4000, exp_log = ctrl.experiments }) or ''
      assert.is_truthy(d_after:find('CLM-001', 1, true))
      assert.is_nil(d_after:find('CLM-002', 1, true))
      assert.is_truthy(d_after:find('CLM-003', 1, true))
      assert.is_true(#d_after < #d_before)
    end)
  end)

  ---------------------------------------------------------------------------
  -- Phase 6: Quantitative Evaluation Suite & Break-Even Math
  ---------------------------------------------------------------------------
  describe('Phase 6: Consolidation Evaluation Suite & Break-Even', function()
    it('runs the 5-condition mock evaluation suite and verifies reduction, preservation, and break-even metrics', function()
      local report = EvalConsolidation.run({ mode = 'mock' })
      assert.equals('consolidation', report.suite)
      assert.equals('mock_control_mechanism_verification', report.evaluation_kind)
      assert.is_false(report.live_executed)
      assert.equals(5, #report.conditions)

      local by_id = {}
      for _, c in ipairs(report.conditions) do by_id[c.id] = c end
      assert.is_true(by_id.Consolidated.code_tokens_est < by_id.Baseline.code_tokens_est)
      assert.equals(0, by_id.Consolidated.duplication_count)
      assert.is_true(by_id.Consolidated.behavior_preservation)
      assert.is_true(by_id.LedgerOptimized.context_tokens < by_id.Baseline.context_tokens)
      assert.is_true(by_id.Full.context_tokens < by_id.Baseline.context_tokens)
      assert.is_true(type(by_id.Consolidated.break_even_tasks) == 'number' and by_id.Consolidated.break_even_tasks > 0)

      local md = EvalConsolidation.format_markdown(report)
      assert.is_truthy(md:find('mock_control_mechanism_verification', 1, true))
      assert.is_truthy(md:find('Total Cr (3 tasks)', 1, true))
      assert.is_truthy(md:find('Avg Cr/task', 1, true))
      assert.is_truthy(md:find('Break%-Even', 1, false))
    end)
  end)

  ---------------------------------------------------------------------------
  -- Final Review Safety & Integrity Regressions (Items 1–6)
  ---------------------------------------------------------------------------
  describe('Final Review Safety & Integrity Regressions', function()
    local root, state_dir, agent, ctrl

    before_each(function()
      root = make_temp_dir()
      state_dir = make_temp_dir()
    end)

    after_each(function()
      if agent then agent._reset() end
      vim.fn.delete(root, 'rf')
      vim.fn.delete(state_dir, 'rf')
    end)

    it('1. invalidates --accept when code, frozen configs/expected outputs, or tolerances change, and refuses zero-command reduction', function()
      local body_dup = [[
import json
def calc_metric(xs):
    n = len(xs)
    m = sum(xs) / n
    var = sum((x - m) ** 2 for x in xs) / n
    return round(var, 4)

if __name__ == "__main__":
    print(calc_metric([1, 2, 3, 4]))
]]
      write_files(root, {
        ['dup_a.py'] = body_dup,
        ['dup_b.py'] = body_dup,
        ['tests/check.py'] = 'import subprocess, sys\nout = subprocess.check_output([sys.executable, "dup_a.py"], text=True).strip()\nassert out == "1.25"\n',
        ['tests/test_cfg.json'] = '{"expected": 1.25}\n',
        ['tests/expected.txt'] = '1.25\n',
      })
      agent, ctrl = setup_agent(root, state_dir)
      local ok_a, res_a = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok_a)
      local cand = res_a.candidates[1]
      assert.is_not_nil(cand)

      -- A. Zero verification commands MUST fail even if code is reduced!
      local fr0 = Consolidation.freeze_baseline(ctrl, cand, { frozen_tests = { 'tests/check.py' }, commands = {} })
      assert.is_true(fr0.ok)
      util.write_file(root .. '/dup_b.py', 'import dup_a\n')
      local vr0 = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_false(vr0.ok)
      assert.is_truthy(tostring(vr0.err):find('no frozen verification commands', 1, true))

      -- Restore and freeze with test + config + expected + command
      util.write_file(root .. '/dup_b.py', util.read_file(root .. '/dup_a.py'))
      local fr = Consolidation.freeze_baseline(ctrl, cand, {
        frozen_tests = { 'tests/check.py' },
        frozen_configs = { 'tests/test_cfg.json' },
        frozen_expected = { 'tests/expected.txt' },
        commands = { 'python3 tests/check.py' },
        tolerances = { rtol = 1e-4, atol = 1e-6 },
      })
      assert.is_true(fr.ok, tostring(fr.err))

      -- Consolidate dup_b -> delegates to dup_a (real reduction)
      util.write_file(root .. '/dup_b.py', 'import dup_a\n')

      -- B. Tampering frozen config file MUST be caught!
      util.write_file(root .. '/tests/test_cfg.json', '{"expected": 9.99}\n')
      local vr_cfg = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_false(vr_cfg.ok)
      assert.is_truthy(tostring(vr_cfg.err):find('tests/test_cfg.json', 1, true))
      util.write_file(root .. '/tests/test_cfg.json', '{"expected": 1.25}\n')

      -- C. Tampering numerical tolerance in baseline.json MUST be caught!
      local bpath = Consolidation.baseline_path(ctrl.ledger, cand.id)
      local borig = util.read_file(bpath)
      local bdec = util.json_decode(borig)
      bdec.spec.numerical_tolerances.rtol = 0.5
      util.write_file(bpath, vim.json.encode(bdec))
      local vr_tol = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_false(vr_tol.ok)
      assert.is_truthy(tostring(vr_tol.err):find('Behavior Spec', 1, true))
      util.write_file(bpath, borig)

      -- D. Valid independent verification passes
      local vr_ok = Consolidation.verify_independent(ctrl, cand.id)
      assert.is_true(vr_ok.ok, tostring(vr_ok.err))

      -- E. Modifying code AFTER --verify MUST invalidate --accept!
      util.write_file(root .. '/dup_b.py', 'import dup_a # post-verify unverified edit\n')
      local acc_stale, err_stale = Consolidation.accept_candidate(ctrl.ledger, cand.id)
      assert.is_false(acc_stale)
      assert.is_truthy(tostring(err_stale):find('workspace code changed after --verify', 1, true))
      assert.equals('stale_verification', Consolidation.get_candidate(ctrl.ledger, cand.id).status)
    end)

    it('2 & 3. prevents reproducibility overestimation (binary, external deps, mid-run edits, no-metric runs) and blocks unsafe external paths', function()
      write_files(root, {
        ['run.py'] = 'print("done_no_metrics")\n',
        ['blob.bin'] = '\0\1\2\3binary',
        ['requirements.txt'] = 'numpy==1.26.4\n',
      })
      git(root, { 'init' })
      git(root, { 'config', 'user.email', 'test@example.com' })
      git(root, { 'config', 'user.name', 'Tester' })
      git(root, { 'add', 'run.py', 'blob.bin', 'requirements.txt' })
      git(root, { 'commit', '-m', 'init' })

      agent, ctrl = setup_agent(root, state_dir)

      -- A. Binary modification -> partial (never complete)
      util.write_file(root .. '/blob.bin', '\0\1\2\9changed_binary')
      local r_bin = ctrl.experiments:begin('python3 run.py', root, { force = true })
      local e_bin = r_bin.finish({ code = 0, output = 'val_loss=0.1\n' })
      local m_bin = ctrl.experiments:manifest(e_bin.id)
      assert.is_true(m_bin.source.binary_changes == true)
      assert.equals('partial', m_bin.reproducibility.status)
      git(root, { 'checkout', '--', 'blob.bin' })

      -- B. Mid-run code edit -> modified_during_run = true -> partial
      local r_mid = ctrl.experiments:begin('python3 run.py', root, { force = true })
      util.write_file(root .. '/run.py', 'print("edited_mid_run")\n')
      local e_mid = r_mid.finish({ code = 0, output = 'val_loss=0.2\n' })
      local m_mid = ctrl.experiments:manifest(e_mid.id)
      assert.is_true(m_mid.source.modified_during_run == true)
      assert.equals('partial', m_mid.reproducibility.status)
      git(root, { 'checkout', '--', 'run.py' })

      -- C. External dataset/output absolute path -> partial + blocked in reproduce()
      local r_ext = ctrl.experiments:begin('python3 run.py --data /data/external.csv --out ' .. root .. '/leak.txt', root, { force = true })
      local e_ext = r_ext.finish({ code = 0, output = 'val_loss=0.3\n' })
      local m_ext = ctrl.experiments:manifest(e_ext.id)
      assert.equals('partial', m_ext.reproducibility.status)
      local rep_ext = ctrl.experiments:reproduce(e_ext.id, { approved = true })
      assert.is_false(rep_ext.ok)
      assert.is_truthy(tostring(rep_ext.err):find('live/external path', 1, true))

      -- D. Exit code 0 with NO numeric metrics MUST NOT set result_reproduced = true or status = complete!
      local r_nomet = ctrl.experiments:begin('python3 run.py', root, { force = true })
      local e_nomet = r_nomet.finish({ code = 0, output = 'done_no_metrics\n' })
      local rep_nomet = ctrl.experiments:reproduce(e_nomet.id, { approved = true })
      assert.is_true(rep_nomet.code_reproduced)
      assert.is_nil(rep_nomet.result_reproduced)
      assert.equals('partial', rep_nomet.status)

      -- E. Crash inside reproduce run_fn still cleans up isolated worktree without harming live repo
      local rep_crash = ctrl.experiments:reproduce(e_nomet.id, {
        approved = true,
        run_fn = function() error('simulated crash mid-repro') end,
      })
      assert.is_false(rep_crash.ok)
      local wt_list = git(root, { 'worktree', 'list' })
      assert.equals(1, #vim.split(wt_list, '\n', { trimempty = true }))

      -- F. Readonly mode blocks `/exp reproduce <id> --confirm`
      ctrl.permissions:set_mode('readonly')
      local ok_ro = agent.exp('reproduce ' .. tostring(e_nomet.id) .. ' --confirm')
      assert.is_false(ok_ro)
    end)

    it('4. preserves running experiments, Research Ledger links, legacy entries, restart persistence, and compact default context on archive', function()
      write_files(root, { ['run.py'] = 'print("acc=0.9")\n' })
      agent, ctrl = setup_agent(root, state_dir, { experiments = { dir = state_dir .. '/experiments', max_entries = 10 }, research = { enabled = true } })

      -- Seed 3 finished runs + 1 still-running experiment
      for i = 1, 3 do
        local r = ctrl.experiments:begin('python3 run.py --step ' .. i, root, { force = true })
        r.finish({ code = 0, output = 'acc=0.8' .. i .. '\n' })
      end
      local running_run = ctrl.experiments:begin('python3 run.py --step 4', root, { force = true })
      assert.equals('running', running_run.entry.status)

      -- Link EXP-#1 in Research Ledger BEFORE archiving
      ctrl.ledger:ensure()
      ResearchLedger.upsert(ctrl.ledger, 'evidence', { title = 'Archived run proof', experiment = 'EXP-#1', summary = 'acc=0.81', status = 'verified' })

      -- Archive keeping only 1 newest finished run -> EXP-#4 (running) MUST stay in Active!
      local ares = ctrl.experiments:archive({ keep_n = 1 })
      assert.is_true(ares.ok)
      local active_ids = {}
      for _, e in ipairs(ctrl.experiments:list()) do active_ids[e.id] = true end
      assert.is_true(active_ids[4] == true) -- running run kept active!
      assert.is_nil(active_ids[1])          -- EXP-#1 moved to archive

      -- Research Ledger audit MUST NOT report EXP-#1 as broken after archiving!
      local ka = ResearchLedger.audit_integrity(ctrl.ledger, ctrl.experiments)
      for _, iss in ipairs(ka.issues or {}) do
        assert.is_nil(tostring(iss.reason):find('missing experiment EXP-#1', 1, true))
      end

      -- Simulate crash duplicate: same ID #1 present in both Active and Archive + legacy entry without manifest
      local legacy_fd = vim.uv.fs_open(ctrl.experiments:path(), 'a', tonumber('600', 8))
      vim.uv.fs_write(legacy_fd, vim.json.encode({ id = 1, time = 1700000000, command = 'python3 old.py', status = 'done', metrics = { acc = 0.7 } }) .. '\n')
      vim.uv.fs_close(legacy_fd)

      -- Restart coagent (fresh instance reading persisted Active + Archive files)
      agent._reset()
      agent, ctrl = setup_agent(root, state_dir, { experiments = { dir = state_dir .. '/experiments', max_entries = 10 }, research = { enabled = true } })
      local all_after = ctrl.experiments:list({ include_archived = true })
      local id_counts = {}
      for _, e in ipairs(all_after) do id_counts[e.id] = (id_counts[e.id] or 0) + 1 end
      assert.equals(1, id_counts[1]) -- zero ID duplication!
      assert.equals(4, #all_after)
      -- Default active list omits archived EXP-#2 (doesn't flood prompt context), while search finds it
      local active_only = ctrl.experiments:list()
      local has_2_active = false
      for _, e in ipairs(active_only) do if e.id == 2 then has_2_active = true end end
      assert.is_false(has_2_active)
      local found_2 = ctrl.experiments:search('step 2', { include_archived = true })
      assert.equals(1, #found_2)
      -- Legacy entry without manifest degrades honestly to unavailable (no crash)
      local legacy_m = ctrl.experiments:manifest(1)
      assert.is_not_nil(legacy_m)
      assert.equals('unavailable', legacy_m.reproducibility.status)
    end)

    it('5. keeps CON-NNN IDs monotonic, invalidates stale verified candidates on code change, and detects duplicate symbol helpers', function()
      write_files(root, {
        ['mod_a.py'] = 'def ensure_project_dir(p):\n    return p\n',
        ['mod_b.py'] = 'def ensure_project_dir(p):\n    return p\n',
        ['mod_c.py'] = 'def ensure_project_dir(p):\n    return p\n',
      })
      agent, ctrl = setup_agent(root, state_dir)
      local ok1, res1 = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok1)
      local dup_cand = nil
      for _, c in ipairs(res1.candidates) do
        if c.kind == 'duplicate_symbol_candidate' and c.symbol == 'ensure_project_dir' then
          dup_cand = c
        end
      end
      assert.is_not_nil(dup_cand)
      assert.is_true(dup_cand.needs_semantic_review)
      assert.is_true((dup_cand.estimated_reduction and dup_cand.estimated_reduction.code_tokens_est or 0) > 0)
      local orig_id = dup_cand.id

      -- Pretend candidate was verified, then modify one target file -> re-audit MUST demote to `stale` and keep same ID
      local all_c = Consolidation.load_candidates(ctrl.ledger)
      for _, c in ipairs(all_c) do
        if c.id == orig_id then c.status = 'verified'; c.last_verification = { ok = true } end
      end
      Consolidation.save_candidates(ctrl.ledger, all_c)
      util.write_file(root .. '/mod_a.py', 'def ensure_project_dir(p):\n    # changed implementation\n    return str(p).strip()\n')

      local ok2, res2 = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok2)
      local updated = Consolidation.get_candidate(ctrl.ledger, orig_id)
      assert.is_not_nil(updated)
      assert.equals('stale', updated.status)
      assert.is_nil(updated.last_verification)

      -- Remove duplicate symbol completely -> candidate becomes `obsolete` and a brand-new candidate gets a NEW monotonic ID!
      util.write_file(root .. '/mod_b.py', 'def helper_b(): return 1\n')
      util.write_file(root .. '/mod_c.py', 'def helper_c(): return 2\n')
      util.write_file(root .. '/mod_d.py', 'def build_custom_hash(x):\n    return x\n')
      util.write_file(root .. '/mod_e.py', 'def build_custom_hash(x):\n    return x\n')
      util.write_file(root .. '/mod_f.py', 'def build_custom_hash(x):\n    return x\n')
      local ok3 = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      assert.is_true(ok3)
      assert.equals('obsolete', Consolidation.get_candidate(ctrl.ledger, orig_id).status)
      local all3 = Consolidation.load_candidates(ctrl.ledger)
      local new_cand = nil
      for _, c in ipairs(all3) do
        if c.symbol == 'build_custom_hash' then new_cand = c end
      end
      assert.is_not_nil(new_cand)
      assert.not_equals(orig_id, new_cand.id)
    end)

    it('6. classifies identical, similar, different_conditions, subset, and contradictory claims without falsely superseding distinct claims', function()
      agent, ctrl = setup_agent(root, state_dir, { research = { enabled = true } })
      ctrl.ledger:ensure()
      ResearchLedger.upsert(ctrl.ledger, 'evidence', { title = 'Eval proof', summary = 'Measured RMSE across splits', status = 'verified' })

      -- CLM-001 & CLM-002: exact identical duplicate -> ONLY CLM-002 should become superseded!
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'C1', statement = 'Kalman smoothing lowers yaw drift on indoor walks', evidence = 'EV-001', caveats = 'Indoor IMU benchmark', status = 'supported' })
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'C2', statement = 'Kalman smoothing lowers yaw drift on indoor walks', evidence = 'EV-001', caveats = 'Indoor IMU benchmark', status = 'supported' })
      -- CLM-003: different applicability condition (different caveats) -> MUST NOT supersede!
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'C3', statement = 'Kalman smoothing lowers yaw drift on indoor walks', evidence = 'EV-001', caveats = 'Outdoor high-speed cycling dataset', status = 'supported' })
      -- CLM-004: subset / much more specific claim -> MUST NOT supersede!
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'C4', statement = 'Kalman smoothing lowers yaw drift on indoor walks with adaptive gyroscope bias temperature compensation and robust magnetometer outlier rejection', evidence = 'EV-001', caveats = 'Indoor IMU benchmark', status = 'supported' })
      -- CLM-005: contradictory polarity -> MUST NOT supersede!
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'C5', statement = 'Kalman smoothing does not lower yaw drift on indoor walks', evidence = 'EV-001', caveats = 'Indoor IMU benchmark', status = 'supported' })

      local norm = ResearchLedger.normalize_knowledge(ctrl.ledger)
      assert.equals(1, norm.superseded_count)
      local parsed = ResearchLedger.read(ctrl.ledger)
      assert.equals('supported', parsed.by_id['CLM-001'].fields.status)
      assert.equals('superseded', parsed.by_id['CLM-002'].fields.status)
      assert.equals('supported', parsed.by_id['CLM-003'].fields.status) -- different conditions preserved!
      assert.equals('supported', parsed.by_id['CLM-004'].fields.status) -- subset/more specific preserved!
      assert.equals('supported', parsed.by_id['CLM-005'].fields.status) -- contradiction preserved!

      -- Verify review_candidates surfaces the distinct semantic relations accurately
      local rels = {}
      for _, rc in ipairs(norm.review_candidates or {}) do
        rels[rc.a .. ':' .. rc.b] = rc.relation
      end
      assert.equals('different_conditions', rels['CLM-001:CLM-003'])
      assert.equals('subset', rels['CLM-001:CLM-004'])
      assert.equals('contradictory', rels['CLM-001:CLM-005'])
    end)

    it('7. enforces permission checks on frozen verification commands, verifies snapshot hashes & redaction honesty, and protects word-order & EXP/PW refs in Knowledge Normalization', function()
      -- A. Frozen verification commands respect Permissions (refused in readonly, ask refused without approval)
      local dup_body = 'import math\ndef f(x):\n    a = x + 1\n    b = a * 2\n    return math.sqrt(b)\nprint(f(7))\n'
      write_files(root, {
        ['a.py'] = dup_body,
        ['b.py'] = dup_body,
        ['tests/t.py'] = 'print("OK")\n',
      })
      agent, ctrl = setup_agent(root, state_dir, { mode = 'readonly' })
      local _, ares = ctrl.ledger:audit({ local_only = true, experiments = ctrl.experiments })
      local cand = ares.candidates[1]
      local fr_ro = Consolidation.freeze_baseline(ctrl, cand, { frozen_tests = { 'tests/t.py' }, commands = { 'python3 tests/t.py' } })
      assert.is_false(fr_ro.ok)
      assert.is_truthy(tostring(fr_ro.err):find('denied by permission policy', 1, true))

      ctrl.permissions:set_mode('supervised')
      local fr_sup = Consolidation.freeze_baseline(ctrl, cand, { frozen_tests = { 'tests/t.py' }, commands = { 'python3 tests/t.py' } })
      assert.is_false(fr_sup.ok)
      assert.is_truthy(tostring(fr_sup.err):find('requires approval', 1, true))

      -- B. Snapshot hash verification & redaction honesty + isolation_level reporting
      write_files(root, {
        ['exp.py'] = 'print("val_loss=0.2")\n',
        ['requirements.txt'] = 'numpy==1.26.4\n',
      })
      git(root, { 'init' })
      git(root, { 'config', 'user.email', 'test@example.com' })
      git(root, { 'config', 'user.name', 'Tester' })
      git(root, { 'add', 'exp.py', 'requirements.txt' })
      git(root, { 'commit', '-m', 'init' })

      -- Dirty edit containing a token that util.redact() masks -> source.redacted = true -> status = partial!
      write_files(root, {
        ['exp.py'] = 'TOKEN = "ghp_1234567890abcdefghijklmnopqrstuvwxyz1234"\nprint("val_loss=0.15")\n',
      })
      local r_red = ctrl.experiments:begin('python3 exp.py', root, { force = true })
      local e_red = r_red.finish({ code = 0, output = 'val_loss=0.15\n' })
      local m_red = ctrl.experiments:manifest(e_red.id)
      assert.is_true(m_red.source.redacted == true)
      assert.equals('partial', m_red.reproducibility.status)
      assert.is_truthy(m_red.source.patch_sha256)

      -- Plan explicitly reports workspace separation vs OS sandbox isolation level & limitation
      local plan = ctrl.experiments:reproduce_plan(e_red.id)
      assert.equals('git_worktree', plan.workspace_separation)
      assert.is_truthy(plan.isolation_level)
      assert.is_truthy(plan.isolation_limitation)

      -- Tampering with saved changes.patch MUST fail snapshot hash integrity check!
      local pfile = m_red.source.snapshot_ref .. '/changes.patch'
      util.write_file(pfile, (util.read_file(pfile) or '') .. '\n# tampered\n')
      local rep_tamp = ctrl.experiments:reproduce(e_red.id, { approved = true })
      assert.is_false(rep_tamp.ok)
      assert.is_true(rep_tamp.integrity_failed == true)
      assert.is_truthy(tostring(rep_tamp.err):find('hash mismatch', 1, true))

      -- C. Knowledge Normalization: reversed word order is NOT identical, and EV/EXP/PW refs are ALL preserved
      ctrl.ledger:ensure()
      ResearchLedger.upsert(ctrl.ledger, 'evidence', { title = 'EV1', summary = 'result', status = 'verified' })
      ResearchLedger.upsert(ctrl.ledger, 'prior_work', { title = 'PW1', citation = 'Smith 2025', locator = 'Sec 3', verification = 'verified' })
      -- Reversed causal direction (identical bag of words!) MUST NOT be merged as identical
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Dir1', statement = 'Algorithm Alpha improves Algorithm Beta', evidence = 'EV-001', status = 'supported' })
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Dir2', statement = 'Algorithm Beta improves Algorithm Alpha', evidence = 'EV-001', status = 'supported' })
      -- Exact duplicate with EXP-#1 and PW-001 -> canonical MUST preserve EV-001, EXP-#1, and PW-001!
      ResearchLedger.upsert(ctrl.ledger, 'claim', { title = 'Dir1Dup', statement = 'Algorithm Alpha improves Algorithm Beta', evidence = 'EXP-#1, PW-001', status = 'supported' })

      local norm = ResearchLedger.normalize_knowledge(ctrl.ledger)
      assert.equals(1, norm.superseded_count)
      local parsed = ResearchLedger.read(ctrl.ledger)
      assert.equals('supported', parsed.by_id['CLM-001'].fields.status)
      assert.equals('supported', parsed.by_id['CLM-002'].fields.status) -- reversed order NOT superseded!
      assert.equals('superseded', parsed.by_id['CLM-003'].fields.status)
      local merged_ev = tostring(parsed.by_id['CLM-001'].fields.evidence or '')
      assert.is_truthy(merged_ev:find('EV-001', 1, true))
      assert.is_truthy(merged_ev:find('EXP-#1', 1, true))
      assert.is_truthy(merged_ev:find('PW-001', 1, true))

      -- D. Function-level structural similarity discovers differently-named equivalent functions
      write_files(root, {
        ['mod_one.lua'] = [[
local function compute_alpha(items)
  local acc = {}
  for _, v in ipairs(items) do
    if v > 0 then
      table.insert(acc, v * 2)
    end
  end
  return acc
end
return compute_alpha
]],
        ['mod_two.lua'] = [[
local function transform_beta(list)
  local out = {}
  for _, x in ipairs(list) do
    if x > 0 then
      table.insert(out, x * 2)
    end
  end
  return out
end
return transform_beta
]],
      })
      local fgroups = CA.find_similar_functions(ctrl.ws, { 'mod_one.lua', 'mod_two.lua' }, { threshold = 0.80, min_lines = 5 })
      assert.equals(1, #fgroups)
      assert.is_true(fgroups[1].different_names)
      assert.equals(1.0, fgroups[1].avg_similarity)

      -- E. Neovim 0.11-safe util.sha256 handles NUL bytes without E976 Blob errors and stays injective
      local h_nul = util.sha256('abc\0def')
      local h_cat = util.sha256('abcdef')
      assert.equals(64, #h_nul)
      assert.not_equals(h_nul, h_cat)
    end)
  end)
end)
