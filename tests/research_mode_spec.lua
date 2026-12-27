-- Research Mode (hybrid profile, bundled skills, Research/Evidence Ledger,
-- Experiment planning/dedup, Scientific Review, and bounded Research Loop) tests.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')
local Research = require('coagent.agent.research')
local ResearchLedger = require('coagent.agent.research_ledger')
local RepoIntel = require('coagent.agent.repo_intel')
local Session = require('coagent.agent.session')

local function tmpdir(files)
  local root = h.workspace(files or {})
  return root, function()
    vim.fn.delete(root, 'rf')
  end
end

local function build(root, handler, cfg)
  local backend = Mock.new(handler)
  local store_dir = vim.fn.tempname()
  local store = Session.store(store_dir)
  local c = agent.build({
    config = h.config(root, vim.tbl_deep_extend('force', {
      experiments = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname() },
      usage = { dir = vim.fn.tempname() },
      session = { persist = true },
    }, cfg or {})),
    backend = backend,
    store = store,
  })
  local r = { c = c, backend = backend, store = store }
  c.events:on('done', function(s)
    r.done = s
  end)
  c.events:on('approval_request', function(item)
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

describe('Research Mode: isolation, toggle, and bundled skills', function()
  it('1. leaves normal mode completely unaffected when disabled (default)', function()
    local root, clean = tmpdir()
    local r = build(root, function()
      return { content = 'Normal reply.' }
    end)

    assert.is_false(r.c:research().enabled)
    assert.are.equal(0, #r.c.skills:names())

    run(r, 'Explain how main.lua works')
    local req = by_role(r, 'builder')[1]
    assert.is_falsy(req.system_prompt:find('<research_mode', 1, true))
    assert.is_falsy(req.system_prompt:find('research-experiment-planning', 1, true))
    assert.is_falsy(req.messages[1].content:find('<research_ledger', 1, true))
    clean()
  end)

  it('2. toggles Research Mode on/off dynamically, loads 11 domain-agnostic skills, and lets user/repo skills override builtins', function()
    local root, clean = tmpdir({
      ['.agents/skills/research-paper-reading/SKILL.md'] = '---\nname: research-paper-reading\ndescription: Repo custom paper reader override\n---\nCustom body\n',
    })
    local r = build(root, function()
      return { content = 'OK' }
    end)

    -- Disabled: only the repo skill is visible (no bundled research skills)
    assert.are.same({ 'research-paper-reading' }, r.c.skills:names())

    -- Enable Research Mode -> all 11 bundled methodology skills become visible,
    -- while repo override keeps precedence over builtin for research-paper-reading
    assert.is_true(r.c:set_research({ enabled = true, granularity = 'planning' }))
    assert.is_true(r.c:research().enabled)
    assert.are.equal('planning', r.c:research().granularity)
    local names = r.c.skills:names()
    assert.are.equal(11, #names)
    assert.is_true(vim.tbl_contains(names, 'research-figure-generation'))
    local figure_skill, err = r.c.skills:load('research-figure-generation')
    assert.is_nil(err)
    assert.is_truthy(figure_skill:find('target', 1, true))
    assert.is_truthy(figure_skill:find('style.md', 1, true))
    assert.is_true(vim.tbl_contains(names, 'research-experiment-planning'))
    assert.is_true(vim.tbl_contains(names, 'research-critical-review'))
    assert.is_true(vim.tbl_contains(names, 'research-debugging'))
    assert.are.equal('repo', r.c.skills:get('research-paper-reading').source)
    assert.are.equal('builtin', r.c.skills:get('research-experiment-planning').source)

    run(r, 'Design a baseline check')
    local req = by_role(r, 'builder')[1]
    assert.is_truthy(req.system_prompt:find('<research_mode granularity="planning">', 1, true))
    assert.is_truthy(req.system_prompt:find('research-experiment-planning', 1, true))

    -- Disable Research Mode -> bundled skills cleanly unloaded
    assert.is_true(r.c:set_research({ enabled = false }))
    assert.are.same({ 'research-paper-reading' }, r.c.skills:names())
    clean()
  end)

  it('3 & 4. selects task-appropriate skills and avoids heavy overhead on brief consultations', function()
    assert.are.equal('research-figure-generation', Research.recommend_skills('論文向けのモデル構造を図解して報告して')[1])
    assert.are.equal('research-figure-generation', Research.recommend_skills('Draw a methodology diagram for the paper')[1])
    assert.is_false(vim.tbl_contains(Research.recommend_skills('Plot experiment results and variance'), 'research-figure-generation'))
    assert.is_true(vim.tbl_contains(Research.recommend_skills('Design an ablation experiment plan with fair baselines'), 'research-experiment-planning'))
    assert.is_true(vim.tbl_contains(Research.recommend_skills('Analyze experiment results variance and confidence interval'), 'research-experiment-analysis'))
    assert.is_true(vim.tbl_contains(Research.recommend_skills('Perform critical peer review for data leakage'), 'research-critical-review'))
    -- Brief unrelated / generic question recommends 0 skills
    assert.are.same({}, Research.recommend_skills('What does this helper function return?'))

    -- Brief consultation with Research Mode + Director + Critic + Supervisor:
    -- Director passthrough & ReviewGate skip keep it to minimal calls (no unnecessary multi-agent loop)
    local root, clean = tmpdir()
    local r = build(root, function(_, _, req)
      if req.role == 'director' then
        return { content = vim.json.encode({ version = 1, action = 'passthrough', intent = 'consultation' }) }
      elseif req.role == 'review_gate' then
        return { content = '{"decision":"skip","category":"dialogue","reason":"brief consultation"}' }
      end
      return { content = 'A p-value measures compatibility with the null hypothesis, not probability the hypothesis is true.' }
    end, {
      research = { enabled = true, granularity = 'advisory', multi_perspective_review = false },
      roles = {
        prompt_director = { enabled = true },
        final_check = 'critic',
        critic_model = 'crit-m',
        supervisor = true,
        supervisor_model = 'sup-m',
        review_gate = { mode = 'auto' },
      },
    })

    run(r, 'Quick conceptual check: what does a p-value mean?')
    assert.are.equal(1, #by_role(r, 'builder'))
    assert.are.equal(0, #by_role(r, 'critic'))
    assert.are.equal(0, #by_role(r, 'supervisor'))
    clean()
  end)
end)

describe('Research Ledger / Evidence Ledger, traceability, and integrity', function()
  it('5, 7, 8, 9. records RQ->H->EP->EXP->EV->CLM lineage, preserves negative results, and detects ungrounded claims/citations', function()
    local root, clean = tmpdir()
    local r = build(root, function()
      return { content = 'ok' }
    end, {
      research = { enabled = true },
    })
    local ledger = r.c.ledger
    local exps = r.c.experiments

    -- Record Research Question -> Hypothesis -> Prior Work -> Experiment Plan
    local rq = assert(ResearchLedger.upsert(ledger, 'rq', {
      title = 'Adaptive step size under non-stationary noise',
      fields = { question = 'Does adaptive damping reduce divergence under sudden noise shifts?', status = 'active' },
    }))
    assert.are.equal('RQ-001', rq.id)

    local hyp = assert(ResearchLedger.upsert(ledger, 'hypothesis', {
      title = 'Adaptive damping improves stability',
      fields = {
        rq = 'RQ-001',
        statement = 'Adaptive damping reduces divergence rate by >=30% compared to fixed damping.',
        competing = 'H-null: fixed tuned damping matches adaptive damping at equal compute.',
        falsification = 'Divergence rate is unchanged or worse across 5 seeds on shift benchmarks.',
        status = 'open',
      },
    }))
    assert.are.equal('H-001', hyp.id)

    -- Unverified prior work citation (should be flagged by audit)
    local pw = assert(ResearchLedger.upsert(ledger, 'prior_work', {
      title = 'Smith et al. 2024',
      fields = { citation = 'Smith et al., Adaptive Damping, 2024', verification = 'unverified' },
    }))
    assert.are.equal('PW-001', pw.id)

    local ep = assert(ResearchLedger.upsert(ledger, 'plan', {
      title = 'Shift benchmark adaptive vs fixed damping',
      fields = {
        rq = 'RQ-001',
        hypothesis = 'H-001',
        baseline = 'Fixed damping (grid-tuned on val)',
        independent_vars = 'damping schedule (adaptive vs fixed)',
        dependent_vars = 'divergence_rate, rmse',
        dataset_split = 'shift_bench val/test',
        runs = 'EXP-#1',
      },
    }))
    assert.are.equal('EP-001', ep.id)

    -- Record an experiment run in experiments.jsonl and link it to RQ/H/EP
    local handle = assert(exps:begin('python3 eval_damping.py --seed 42 --mode adaptive', root, { force = true, name = 'adaptive_damping_seed42' }))
    local e = handle:finish({ code = 0, output = 'rmse=0.412\n' })
    exps:link_research(e.id, { rq_id = 'RQ-001', hypothesis_id = 'H-001', plan_id = 'EP-001', seed = 42, dataset_split = 'shift_bench_val', outcome = 'negative' })

    -- Preserve a NEGATIVE result as first-class Evidence and refute H-001
    local ev = assert(ResearchLedger.upsert(ledger, 'evidence', {
      title = 'Adaptive damping did not beat tuned fixed baseline',
      fields = {
        kind = 'negative_result',
        rq = 'RQ-001',
        hypothesis = 'H-001',
        plan = 'EP-001',
        source = 'EXP-#1',
        summary = 'Divergence rate 12.1% (adaptive) vs 11.8% (fixed) across 5 seeds; no statistically significant improvement.',
        statistics = 'mean diff +0.3%, 95% CI [-1.4%, +2.0%]',
        verification = 'verified',
      },
    }))
    assert.are.equal('EV-001', ev.id)

    assert(ResearchLedger.upsert(ledger, 'hypothesis', {
      id = 'H-001',
      fields = { status = 'refuted', evidence = 'EV-001, EXP-#1' },
    }))

    -- Guardrail: attempting to mark an unbacked claim "supported" automatically downgrades it to "unverified"
    local clm_bad = assert(ResearchLedger.upsert(ledger, 'claim', {
      title = 'Unsupported claim',
      fields = { statement = 'Method is 10x faster everywhere.', status = 'supported' },
    }))
    assert.are.equal('unverified', clm_bad.status)

    -- Properly linked claim
    local clm_good = assert(ResearchLedger.upsert(ledger, 'claim', {
      title = 'Adaptive damping refuted on shift_bench',
      fields = { statement = 'Adaptive damping does not outperform tuned fixed damping on shift_bench.', status = 'supported', evidence = 'EV-001, EXP-#1', rq = 'RQ-001', hypothesis = 'H-001' },
    }))
    assert.are.equal('supported', clm_good.status)

    -- Traceability across RQ -> H -> EP -> EXP-#1 -> EV -> CLM
    local tr = ResearchLedger.trace(ledger, 'RQ-001', exps)
    assert.are.equal('RQ-001', tr.root.id)
    local rel_ids = vim.tbl_map(function(x)
      return x.id
    end, tr.related)
    assert.is_true(vim.tbl_contains(rel_ids, 'H-001'))
    assert.is_true(vim.tbl_contains(rel_ids, 'EP-001'))
    assert.is_true(vim.tbl_contains(rel_ids, 'EV-001'))
    assert.is_true(vim.tbl_contains(rel_ids, 'CLM-002'))
    assert.are.equal(1, #tr.experiments)
    assert.are.equal(e.id, tr.experiments[1].id)
    assert.are.equal('negative', tr.experiments[1].outcome)

    -- Integrity audit catches unbacked CLM-001 and unverified PW-001
    local audit = ResearchLedger.audit_integrity(ledger)
    local flagged = {}
    for _, is in ipairs(audit.issues) do
      flagged[is.id] = is.severity
    end
    assert.are.equal('major', flagged['CLM-001'])
    assert.are.equal('minor', flagged['PW-001'])

    -- Zero-LLM RepoIntel.search finds Research Ledger entries
    local hits = RepoIntel.search(ledger, 'adaptive damping shift_bench', { files = { 'research' } })
    assert.is_true(#hits >= 1)

    -- 6. Duplicate experiment detection finds BOTH existing plan EP-001 and run EXP-#1
    local sim = ResearchLedger.find_similar_experiments(ledger, exps, 'Evaluate adaptive damping on shift_bench baseline')
    local sim_ids = vim.tbl_map(function(x)
      return x.id
    end, sim)
    assert.is_true(vim.tbl_contains(sim_ids, 'EP-001'))
    assert.is_true(vim.tbl_contains(sim_ids, 'EXP-#1'))
    -- Plan prompt surfaces duplicate warning automatically
    local pprompt = Research.plan_prompt(r.c, 'adaptive damping on shift_bench')
    assert.is_truthy(pprompt:find('EP-001', 1, true))
    assert.is_truthy(pprompt:find('EXP-#1', 1, true))
    clean()
  end)

  it('10. preserves Research Mode state and Evidence Ledger across session save & restore', function()
    local root, clean = tmpdir()
    local r1 = build(root, function()
      return { content = 'Recorded initial analysis.' }
    end)
    assert.is_true(r1.c:set_research({ enabled = true, granularity = 'execution' }))
    ResearchLedger.upsert(r1.c.ledger, 'rq', { title = 'RQ persistence', fields = { question = 'Can state resume cleanly across sessions?' } })
    run(r1, 'Summarize current research state')
    local sid = r1.c.session.id

    -- Restore into a fresh controller pointing to the same ledger & store
    local loaded, lerr = r1.store:load(root, sid)
    assert.is_truthy(loaded, lerr)
    assert.is_true(loaded.research.enabled)
    assert.are.equal('execution', loaded.research.granularity)

    local backend2 = Mock.new(function()
      return { content = 'Continued seamlessly.' }
    end)
    local c2 = agent.build({
      config = r1.c.config,
      backend = backend2,
      session = loaded,
      store = r1.store,
    })
    assert.is_true(c2:research().enabled)
    assert.are.equal('execution', c2:research().granularity)
    assert.are.equal(11, #c2.skills:names())
    assert.is_true(vim.tbl_contains(c2.skills:names(), 'research-figure-generation'))
    assert.are.equal(1, #ResearchLedger.list(c2.ledger, 'rq'))
    clean()
  end)
end)

describe('Research Mode: Director lens, Scientific Review, and bounded Research Loop', function()
  it('12. injects Research Director lens and Scientific Review rubric (including optional 2-perspective Skeptic)', function()
    local root, clean = tmpdir()
    local dir_sys = nil
    local critic_prompts = {}
    local critic_calls = 0
    local r = build(root, function(_, _, req)
      if req.role == 'director' then
        dir_sys = req.system_prompt
        return {
          content = vim.json.encode({
            version = 1,
            action = 'enhance',
            intent = 'execution',
            objective = 'Evaluate noise robustness',
            execution_prompt = 'Compare baseline vs filtered method across 3 seeds.',
            relevant_skills = { 'research-experiment-analysis' },
            research = {
              research_question = 'RQ-001',
              hypotheses = { 'H-001: filtering lowers variance' },
              competing_hypotheses = { 'H-null: improvement is seed noise' },
              stop_criteria = { '3-seed CI computed' },
            },
          }),
        }
      elseif req.role == 'critic' then
        critic_calls = critic_calls + 1
        table.insert(critic_prompts, req.system_prompt)
        return { content = 'LGTM: experimental protocol and claims are well-grounded.' }
      elseif req.role == 'review_gate' then
        return { content = '{"decision":"review","reason":"research analysis"}' }
      end
      return { content = 'Completed 3-seed evaluation with CI and observed facts.' }
    end, {
      research = { enabled = true, granularity = 'execution', scientific_review = true, multi_perspective_review = true },
      roles = {
        prompt_director = { enabled = true },
        final_check = 'critic',
        critic_model = 'crit-m',
        review_gate = { mode = 'always' },
      },
    })

    run(r, 'Run the noise robustness evaluation')
    assert.is_truthy(dir_sys:find('Research Mode Director Lens', 1, true))
    assert.is_truthy(by_role(r, 'builder')[1].messages[1].content:find('Competing hypotheses:', 1, true))
    -- 2 perspectives ran: primary Critic (with scientific validity rubric) + Skeptic
    assert.are.equal(2, critic_calls)
    assert.is_truthy(critic_prompts[1]:find('Scientific Validity Review Criteria', 1, true))
    assert.is_truthy(critic_prompts[2]:find('Scientific Skeptic', 1, true))
    clean()
  end)

  it('11. enforces Research Loop stop guards: hypothesis resolved, no-new-insight brake, RQ change approval, and error/stop safety', function()
    -- 11a. Stops automatically when target hypothesis becomes 'refuted'
    local root1, clean1 = tmpdir()
    local r1 = build(root1, function(_, n)
      if n == 1 then
        return {
          tool_calls = {
            {
              id = 'l1',
              name = 'ledger',
              arguments = {
                action = 'research_upsert',
                kind = 'hypothesis',
                id = 'H-001',
                fields = { status = 'refuted', evidence = 'EV-001' },
              },
            },
          },
        }
      end
      return { content = 'Updated H-001 to refuted based on evidence.' }
    end, {
      research = { enabled = true, granularity = 'iterative', loop = { max_iterations = 5, max_no_insight = 2 } },
    })
    ResearchLedger.upsert(r1.c.ledger, 'hypothesis', { title = 'Test hyp', fields = { statement = 'X improves Y', status = 'open' } })
    local ok1, err1 = r1.c.research_loop:start({ goal = 'Test H-001', hypothesis = 'H-001' })
    assert.is_true(ok1, err1)
    h.wait(function()
      return not r1.c.research_loop:active()
    end, 15000)
    assert.are.equal(1, r1.c.research_loop.iteration)
    assert.is_truthy(r1.c.research_loop.stop_reason:find('resolved (refuted)', 1, true))
    clean1()

    -- 11b. Consecutive no-new-insight brake stops unproductive cycles (prevents endless sweeps)
    local root2, clean2 = tmpdir()
    local r2 = build(root2, function()
      return { content = 'Tweaked learning rate slightly without recording new evidence.' }
    end, {
      research = { enabled = true, granularity = 'iterative', loop = { max_iterations = 5, max_no_insight = 2 } },
    })
    local ok2, err2 = r2.c.research_loop:start({ goal = 'Explore regularization' })
    assert.is_true(ok2, err2)
    h.wait(function()
      return not r2.c.research_loop:active()
    end, 15000)
    assert.are.equal(2, r2.c.research_loop.iteration)
    assert.is_truthy(r2.c.research_loop.stop_reason:find('no new evidence', 1, true))
    clean2()

    -- 11c. RQ change approval guard stops loop if active RQ changes
    local root3, clean3 = tmpdir()
    local r3 = build(root3, function(_, n)
      if n == 1 then
        return {
          tool_calls = {
            {
              id = 'rq1',
              name = 'ledger',
              arguments = {
                action = 'research_upsert',
                kind = 'rq',
                title = 'Changed RQ',
                fields = { question = 'Pivot to a completely different research question' },
              },
            },
          },
        }
      end
      return { content = 'Pivoted research question.' }
    end, {
      research = { enabled = true, granularity = 'iterative', loop = { max_iterations = 5, require_rq_approval = true } },
    })
    ResearchLedger.upsert(r3.c.ledger, 'rq', { title = 'Original RQ', fields = { question = 'Original question' } })
    local ok3, err3 = r3.c.research_loop:start({ goal = 'Investigate original RQ' })
    assert.is_true(ok3, err3)
    h.wait(function()
      return not r3.c.research_loop:active()
    end, 15000)
    assert.are.equal(1, r3.c.research_loop.iteration)
    assert.is_truthy(r3.c.research_loop.stop_reason:find('Research Question changed', 1, true))
    clean3()

    -- 11d. Stops safely on task error / failure
    local root4, clean4 = tmpdir()
    local r4 = build(root4, function()
      return { error = 'backend error during cycle' }
    end, {
      research = { enabled = true, granularity = 'iterative', loop = { max_iterations = 5 } },
    })
    local ok4, err4 = r4.c.research_loop:start({ goal = 'Run experiment' })
    assert.is_true(ok4, err4)
    h.wait(function()
      return not r4.c.research_loop:active()
    end, 15000)
    assert.are.equal(1, r4.c.research_loop.iteration)
    assert.is_truthy(r4.c.research_loop.stop_reason:find('FAILED', 1, true))
    clean4()
  end)

  it('13. uses structural zero-LLM progress detection (rejects cosmetic/duplicate edits; accepts non-experimental analysis)', function()
    local root, clean = tmpdir()
    local r = build(root, function()
      return { content = 'ok' }
    end, {
      research = { enabled = true, granularity = 'iterative' },
    })
    local l = r.c.ledger
    local exps = r.c.experiments

    ResearchLedger.upsert(l, 'hypothesis', { title = 'H1', fields = { statement = 'X improves Y', falsification = 'No gain over baseline', status = 'open' } })
    ResearchLedger.upsert(l, 'open_question', { title = 'OQ1', fields = { description = 'Does theory bound the variance?', status = 'open' } })
    local snap0 = ResearchLedger.progress_snapshot(l, exps)

    -- Cosmetic edit (updating only Next Action or re-writing identical hypothesis) MUST NOT count as progress
    ResearchLedger.upsert(l, 'next_action', { title = 'NA1', fields = { action = 'Re-check wording' } })
    ResearchLedger.upsert(l, 'hypothesis', { id = 'H-001', fields = { statement = 'X improves Y', falsification = 'No gain over baseline', status = 'open' } })
    local d_cosmetic = ResearchLedger.diff_progress(snap0, ResearchLedger.progress_snapshot(l, exps))
    assert.is_false(d_cosmetic.progressed)

    -- Non-experimental theoretical/literature progress (resolving OQ-001 or adding verified PW-001) MUST count as progress even with 0 experiments!
    ResearchLedger.upsert(l, 'open_question', { id = 'OQ-001', fields = { status = 'resolved' } })
    local snap1 = ResearchLedger.progress_snapshot(l, exps)
    local d_theory = ResearchLedger.diff_progress(snap0, snap1)
    assert.is_true(d_theory.progressed)

    -- Re-analysis of existing data (new EV-*) counts once, and duplicating it does NOT count again
    ResearchLedger.upsert(l, 'evidence', { title = 'Slice re-analysis', fields = { kind = 'statistical', source = 'results.json', summary = 'Error concentrates in tail regime' } })
    local snap2 = ResearchLedger.progress_snapshot(l, exps)
    assert.is_true(ResearchLedger.diff_progress(snap1, snap2).progressed)

    ResearchLedger.upsert(l, 'evidence', { title = 'Duplicate slice', fields = { kind = 'statistical', source = 'results.json', summary = 'Error concentrates in tail regime' } })
    local snap3 = ResearchLedger.progress_snapshot(l, exps)
    assert.is_false(ResearchLedger.diff_progress(snap2, snap3).progressed)
    clean()
  end)

  it('14. enforces execution granularities physically (advisory=readonly, planning=plan phase, execution blocks loop)', function()
    local root, clean = tmpdir({ ['app.py'] = 'x = 1\n' })
    local seen_tools = nil
    local r = build(root, function(_, _, req)
      seen_tools = {}
      for _, t in ipairs(req.tools or {}) do
        seen_tools[t.name] = true
      end
      return { content = '## Plan\n1. Check baseline\n2. Verify' }
    end, {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'python3' } } },
      research = { enabled = true, granularity = 'advisory' },
    })

    -- Advisory physically enforces read-only (no edit_file / write_file / run_command)
    run(r, 'Discuss regularization trade-offs')
    assert.is_true(seen_tools.read_file)
    assert.is_true(seen_tools.ledger)
    assert.is_nil(seen_tools.edit_file)
    assert.is_nil(seen_tools.write_file)
    assert.is_nil(seen_tools.run_command)

    -- Planning physically enters the Plan phase and waits for approval without running experiments
    assert.is_true(r.c:set_research({ enabled = true, granularity = 'planning' }))
    run(r, 'Design a baseline experiment')
    assert.are.equal('ready', r.c:plan_phase())
    assert.is_nil(seen_tools.run_command)
    assert.is_true(r.c:plan_discard())

    -- Execution refuses ResearchLoop unless granularity == 'iterative'
    assert.is_true(r.c:set_research({ enabled = true, granularity = 'execution' }))
    local ok_loop, lerr = r.c.research_loop:start({ goal = 'Should fail in execution mode' })
    assert.is_false(ok_loop)
    assert.is_truthy(lerr:find('iterative', 1, true))
    clean()
  end)

  it('15. detects broken references, duplicate entries, and emits traceability warning for unlinked experiments', function()
    local root, clean = tmpdir()
    local r
    r = build(root, function(_, n)
      if n == 1 then
        -- Simulate an experiment run occurring during the task without linking it in research.md
        local handle = assert(r.c.experiments:begin('python3 run_exp.py --seed 1', root, { force = true, name = 'unlinked_run' }))
        handle:finish({ code = 0, output = 'loss=0.25\n' })
        return { content = 'Finished running experiment.' }
      end
      return { content = 'Done.' }
    end, {
      research = { enabled = true, granularity = 'execution' },
    })

    -- Broken reference & duplicate check in audit_integrity
    ResearchLedger.upsert(r.c.ledger, 'hypothesis', { title = 'Broken RQ link', fields = { rq = 'RQ-999', statement = 'Unique stmt', falsification = 'Test' } })
    ResearchLedger.upsert(r.c.ledger, 'hypothesis', { title = 'Duplicate stmt', fields = { statement = 'Unique stmt', falsification = 'Test' } })
    local audit = ResearchLedger.audit_integrity(r.c.ledger, r.c.experiments)
    local has_broken, has_dup = false, false
    for _, is in ipairs(audit.issues) do
      if is.reason:find('Broken reference', 1, true) then
        has_broken = true
      end
      if is.reason:find('Possible duplicate', 1, true) then
        has_dup = true
      end
    end
    assert.is_true(has_broken)
    assert.is_true(has_dup)

    -- Unlinked experiment run during Research Mode emits a concise traceability warning notice
    run(r, 'Run the training script')
    local all_notices = {}
    for _, item in ipairs(r.c.session.items) do
      if item.type == 'notice' then
        table.insert(all_notices, item.text or '')
      end
    end
    local joined = table.concat(all_notices, '\n')
    assert.is_truthy(joined:find('Research traceability: EXP-#1', 1, true))
    assert.is_truthy(joined:find('/research analyze #1', 1, true))
    clean()
  end)
end)
