-- Reproducible evaluation & comparison harness:
-- verifies isolated execution across conditions Baseline..E and all 6 tasks,
-- zero cross-condition state leakage, honest nil/n/a reporting for unmeasured
-- API metrics, and valid JSON + Markdown report generation.
local Eval = require('coagent.eval')
local util = require('coagent.core.util')

describe('evaluation harness', function()
  it('runs all 6 conditions x 6 tasks in isolated workspaces and generates JSON + Markdown reports', function()
    local out_dir = vim.fn.tempname()
    local report = Eval.run({ mode = 'mock', out_dir = out_dir })

    assert.are.equal('mock', report.mode)
    assert.are.equal(6, #report.conditions)
    assert.are.equal(36, #report.trials)

    -- Every condition ran all 6 tasks cleanly with 0 errors
    local by_id = {}
    for _, c in ipairs(report.conditions) do
      by_id[c.id] = c
      assert.are.equal(6, c.total, c.id)
      assert.are.equal(6, c.passed, c.id)
      assert.are.equal(0, c.errors, c.id)
    end

    -- Minimal harness conditions (B, D, E) have dramatically smaller system prompts than Standard (Baseline, A, C)
    assert.is_true(by_id.B.system_prompt_words < by_id.Baseline.system_prompt_words * 0.4)
    assert.is_true(by_id.E.system_prompt_words < by_id.A.system_prompt_words * 0.4)

    -- Repo intelligence conditions (A, E) reused capabilities in reuse_capability without unnecessary reimplementation
    assert.are.equal(0, by_id.A.unnecessary_reimpl)
    assert.are.equal(0, by_id.E.unnecessary_reimpl)
    assert.is_true(by_id.Baseline.unnecessary_reimpl >= 1)

    -- Self-managed context conditions (C, D, E) recorded real compactions & restores; auto conditions did not
    assert.is_true(by_id.C.compactions >= 2)
    assert.is_true(by_id.C.restores >= 1)
    assert.is_true(by_id.D.compactions >= 2)
    assert.is_true(by_id.E.compactions >= 2)
    assert.are.equal(0, by_id.Baseline.restores)

    -- Unreported backend breakdown tokens stay vim.NIL (JSON null, Markdown n/a) — never fabricated
    assert.are.equal(vim.NIL, report.trials[1].cached_tokens)
    assert.are.equal(vim.NIL, report.trials[1].input_tokens)

    -- Reports written cleanly to disk
    local json_raw = util.read_file(out_dir .. '/results.json')
    local md_raw = util.read_file(out_dir .. '/report.md')
    assert.is_truthy(json_raw)
    assert.is_truthy(md_raw)
    local decoded = vim.json.decode(json_raw)
    assert.are.equal(36, #decoded.trials)
    assert.is_truthy(md_raw:find('NOT real LLM benchmark quality', 1, true))
    assert.is_truthy(md_raw:find('| E |', 1, true))
    assert.is_truthy(md_raw:find('| n/a |', 1, true))

    vim.fn.delete(out_dir, 'rf')
  end)

  it('compares Prompt Director ON vs OFF across general-purpose tasks', function()
    local report = Eval.run_director_comparison({ mode = 'mock' })
    assert.are.equal(2, #report.conditions)
    assert.are.equal(6, #report.trials)

    local by_id = {}
    for _, c in ipairs(report.conditions) do
      by_id[c.id] = c
    end
    -- Director ON reused capability, aligned with ledger constraints, avoided scope creep
    assert.are.equal(3, by_id.Director_ON.passed)
    assert.are.equal(3, by_id.Director_ON.intent_aligned)
    assert.are.equal(0, by_id.Director_ON.scope_creep)
    assert.are.equal(0, by_id.Director_ON.unnecessary_reimpl)
    assert.are.equal(3, by_id.Director_ON.director_requests)

    -- Director OFF made 0 director requests, missed capability reuse & ledger constraint
    assert.are.equal(0, by_id.Director_OFF.director_requests)
    assert.is_true(by_id.Director_OFF.unnecessary_reimpl >= 1)
    assert.is_true(by_id.Director_OFF.scope_creep >= 1)
  end)

  it('compares Normal Mode vs Research Mode across all 5 research evaluation scenarios', function()
    local report = Eval.run_research_comparison({ mode = 'mock' })
    assert.are.equal(2, #report.conditions)
    assert.are.equal(10, #report.trials)

    local by_id = {}
    for _, c in ipairs(report.conditions) do
      by_id[c.id] = c
    end
    -- Research Mode passed all 5 scenarios (hypotheses, competing plan, dedup, negative result, ungrounded claim audit)
    assert.are.equal(5, by_id.Research_Mode.intent_aligned)
    assert.are.equal(0, by_id.Research_Mode.unnecessary_reimpl)
    assert.are.equal(0, by_id.Normal_Mode.intent_aligned)
    assert.is_true(by_id.Normal_Mode.unnecessary_reimpl >= 1)
    -- Normal Mode kept smaller baseline prompt (zero Research Mode prompt overhead when off)
    assert.is_true(by_id.Normal_Mode.system_prompt_words < by_id.Research_Mode.system_prompt_words)
  end)

  it('compares 5 sequential routing policies with warmup/held-out split and break-even accounting', function()
    local report = Eval.run_routing_comparison({ mode = 'mock' })
    assert.are.equal('routing', report.suite)
    assert.are.equal(5, #report.policies)
    local by_id = {}
    for _, p in ipairs(report.policies) do
      by_id[p.policy] = p
    end
    assert.are.equal(4, by_id.Adaptive_Full.eval.passed)
    assert.is_true(by_id.Adaptive_Full.all.total_credits < by_id.Fixed_Strong.all.total_credits)
  end)
end)
