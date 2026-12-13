-- Repository Intelligence: Capability Catalog, Ledger search (EN + JA),
-- read-only /ledger audit (whole repo and scoped), /ledger init --audit,
-- plan-first /ledger consolidate, local /ledger check (git & non-git),
-- digest cap, ledger tool search/capability, and disablement toggle.
local h = require('tests.helpers')
local Ledger = require('coagent.agent.ledger')
local RepoIntel = require('coagent.agent.repo_intel')
local Mock = require('coagent.backend.mock')

local SAMPLE_FILES = {
  ['README.md'] = '# SignalLab\nTime-series analysis and visualization toolkit.\n',
  ['src/visualization/timeseries.py'] = table.concat({
    'def plot_timeseries(timestamps, signals, labels):',
    '    """Compare multiple time-series signals and export PNG/PDF."""',
    '    return "plot.png"',
    '',
  }, '\n'),
  ['src/analysis/metrics.py'] = table.concat({
    'def compute_rmse(y_true, y_pred):',
    '    return 0.0',
    '',
    'def normalize_signal(x):',
    '    return x',
    '',
  }, '\n'),
  ['src/experiments/exp_a.py'] = table.concat({
    'def normalize_signal(x):',
    '    return x',
    '',
  }, '\n'),
  ['tests/test_timeseries.py'] = 'def test_plot():\n    assert True\n',
}

local AUDIT_JSON = vim.json.encode({
  scope = 'entire repository',
  existing = '- `src/visualization/timeseries.py` (`plot_timeseries`): compares multiple time-series signals.\n- `src/analysis/metrics.py` (`compute_rmse`, `normalize_signal`): evaluation metrics and normalization.',
  duplication = '- `normalize_signal` appears in both `src/analysis/metrics.py` and `src/experiments/exp_a.py`; check whether exp_a has distinct scaling semantics before merging.',
  consistency = '- `exp_a.py` bypasses `src/analysis/metrics.py`.',
  recommendations = '- Consolidate `normalize_signal` if semantics match; keep verified tests.',
  capabilities = {
    {
      title = 'Compare time-series signals',
      purpose = 'Compare multiple time-series signals visually and export figures.',
      applicability = 'Multi-channel numeric series sharing a time axis.',
      implementation = '`src/visualization/timeseries.py`',
      entry_point = '`plot_timeseries()`',
      inputs = 'timestamps, signals, labels',
      outputs = 'PNG, PDF',
      usage = 'plot_timeseries(ts, signals, labels)',
      constraints = 'Equal-length series required.',
      related_methods = 'Visualization',
      related_tests = '`tests/test_timeseries.py`',
      status = 'draft',
    },
    {
      title = 'Compute RMSE evaluation metric',
      purpose = 'Compute root mean squared error between predictions and targets.',
      applicability = 'Regression or signal reconstruction evaluation.',
      implementation = '`src/analysis/metrics.py`',
      entry_point = '`compute_rmse()`',
      inputs = 'y_true, y_pred',
      outputs = 'float RMSE',
      usage = 'compute_rmse(y_true, y_pred)',
      constraints = 'Non-empty aligned arrays.',
      related_methods = 'Evaluation',
      related_tests = '`tests/test_timeseries.py`',
      status = 'draft',
    },
  },
})

local OVERVIEW_MD = [[
## Purpose
SignalLab compares and evaluates time-series signals.

## Directory tree
```text
src/
  visualization/timeseries.py
  analysis/metrics.py
```

## Files
- `src/visualization/timeseries.py` — `plot_timeseries`
- `src/analysis/metrics.py` — `compute_rmse`

## Data flow
1. Load -> normalize -> evaluate -> plot

## Configs and hyperparameters
None.

## How to run
`pytest`

## Outputs and metrics
RMSE and PNG plots.
]]

describe('ledger repository intelligence', function()
  local agent, backend, root, script

  local function setup(extra, opts)
    opts = opts or {}
    script = {}
    backend = Mock.new(function(messages, n, req)
      for _, s in ipairs(script) do
        local step = s(messages, n, req)
        if step then
          return step
        end
      end
      return { content = 'done' }
    end)
    agent = require('coagent')
    agent._reset()
    root = h.workspace(opts.files or SAMPLE_FILES, { git = opts.git ~= false })
    agent.setup(vim.tbl_deep_extend('force', {
      backend = backend,
      root = root,
      session = { persist = false },
      ui = { render_throttle_ms = 0 },
      experiments = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname(), auto_update = false },
    }, extra or {}))
    return agent.controller()
  end

  local function idle(c)
    assert.is_true(h.wait(function()
      return not c.ledger:busy() and not c:busy()
    end))
    vim.wait(20)
  end

  after_each(function()
    if agent then
      agent._reset()
    end
    vim.cmd('silent! tabonly | silent! only')
  end)

  it('parses both ### CAP-NNN and ## CAP-NNN entries and preserves verified capabilities on upsert', function()
    local c = setup()
    local l = c.ledger
    l:ensure()
    local raw = table.concat({
      '# Capabilities',
      '',
      '## Catalog',
      '',
      '## CAP-001: Compare time-series signals',
      '- Purpose: Compare multiple time-series signals.',
      '- Implementation: `src/visualization/timeseries.py`',
      '- Entry point: `plot_timeseries()`',
      '- Status: verified',
      '',
    }, '\n')
    h.write(l:path('capabilities'), raw)

    local parsed = RepoIntel.parse_capabilities(l:read('capabilities'))
    assert.are.equal(1, #parsed)
    assert.are.equal('CAP-001', parsed[1].id)
    assert.are.equal('verified', parsed[1].status)
    assert.are.equal('`src/visualization/timeseries.py`', parsed[1].implementation)

    -- Upserting same implementation+entry_point does not overwrite verified entry; new entry gets CAP-002
    local res = RepoIntel.upsert_capabilities(l, {
      {
        title = 'Compare time-series signals',
        purpose = 'Should not overwrite verified',
        implementation = 'src/visualization/timeseries.py',
        entry_point = 'plot_timeseries()',
        status = 'draft',
      },
      {
        title = 'Compute RMSE metric',
        purpose = 'Compute root mean squared error.',
        implementation = '`src/analysis/metrics.py`',
        entry_point = '`compute_rmse()`',
        status = 'draft',
      },
    })
    assert.are.same({ 'CAP-002' }, res.added)
    assert.are.same({ 'CAP-001' }, res.skipped)
    assert.are.equal(2, res.total)

    -- Digest includes capabilities capped by config and never dumps full audit
    local digest = l:digest()
    assert.is_truthy(digest)
    assert.is_truthy(digest:find('### Capabilities', 1, true))
    assert.is_truthy(digest:find('CAP-001', 1, true))
    assert.is_truthy(digest:find('ledger(action="search"', 1, true))
  end)

  it('performs read-only /ledger audit without modifying any repository source file', function()
    local c = setup()
    table.insert(script, function(_, _, req)
      if req.system_prompt == RepoIntel.AUDIT_PROMPT then
        return { content = '```json\n' .. AUDIT_JSON .. '\n```' }
      end
    end)

    local before = {}
    for rel in pairs(SAMPLE_FILES) do
      before[rel] = h.read(root .. '/' .. rel)
    end

    assert.is_true(agent.ledger('audit'))
    idle(c)

    -- Source code is strictly untouched
    for rel, content in pairs(before) do
      assert.are.equal(content, h.read(root .. '/' .. rel), 'source modified: ' .. rel)
    end

    assert.are.equal(1, #backend.requests)
    assert.are.same({}, backend.requests[1].tools)
    assert.is_true(backend.requests[1].headless)

    -- audit.md and capabilities.md populated
    local audit_doc = Ledger.parse(c.ledger:read('audit'))
    assert.is_truthy(Ledger.section(audit_doc, 'Existing functionality').body:find('plot_timeseries', 1, true))
    assert.is_truthy(Ledger.section(audit_doc, 'Duplication and reusability').body:find('normalize_signal', 1, true))
    local caps = RepoIntel.parse_capabilities(c.ledger:read('capabilities'))
    assert.are.equal(2, #caps)
    assert.are.equal('CAP-001', caps[1].id)
    assert.are.equal('CAP-002', caps[2].id)

    -- Scoped audit validates path inside workspace and rejects outside paths
    assert.is_false(agent.ledger('audit ../outside'))
    assert.is_true(agent.ledger('audit src/visualization'))
    idle(c)
    local scoped_req = backend.requests[#backend.requests]
    assert.is_truthy(scoped_req.messages[1].content:find('scope: src/visualization', 1, true))
    assert.is_truthy(scoped_req.messages[1].content:find('src/visualization/timeseries.py', 1, true))
    assert.is_nil(scoped_req.messages[1].content:find('src/experiments/exp_a.py', 1, true))
  end)

  it('chains /ledger init --audit cleanly in two read-only headless requests', function()
    local c = setup()
    table.insert(script, function(_, _, req)
      if req.system_prompt == Ledger.INIT_PROMPT then
        return { content = OVERVIEW_MD }
      elseif req.system_prompt == RepoIntel.AUDIT_PROMPT then
        return { content = AUDIT_JSON }
      end
    end)

    assert.is_true(agent.ledger('init --audit'))
    idle(c)
    assert.are.equal(2, #backend.requests)
    assert.is_true(c.ledger:initialized())
    assert.are.equal(2, #RepoIntel.parse_capabilities(c.ledger:read('capabilities')))
  end)

  it('searches capabilities and ledger entries by English and Japanese intent without external embeddings', function()
    local c = setup()
    local l = c.ledger
    l:ensure()
    RepoIntel.upsert_capabilities(l, {
      {
        title = 'Compare time-series signals',
        purpose = 'Compare multiple time-series signals visually (時系列シグナルの比較可視化).',
        implementation = '`src/visualization/timeseries.py`',
        entry_point = '`plot_timeseries()`',
        status = 'verified',
      },
      {
        title = 'Compute RMSE evaluation metric',
        purpose = 'Evaluate prediction error using RMSE.',
        implementation = '`src/analysis/metrics.py`',
        entry_point = '`compute_rmse()`',
        status = 'draft',
      },
    })
    l:update_sections('methods', { Evaluation = 'Always evaluate using RMSE on held-out folds.' })

    local ok, hits = agent.ledger('search "compare multiple signals"')
    assert.is_true(ok)
    assert.is_true(#hits >= 1)
    assert.are.equal('CAP-001', hits[1].id)

    local eval_hits = l:search('evaluation')
    assert.is_true(#eval_hits >= 1)

    local ja_hits = l:search('時系列 比較')
    assert.is_true(#ja_hits >= 1)
    assert.are.equal('CAP-001', ja_hits[1].id)

    -- Agent ledger tool supports action="search" and action="capability"
    local ctx = { ledger = l }
    local prep, perr = Ledger.tool.prepare({ action = 'search', query = 'time-series visualization' }, ctx)
    assert.is_nil(perr)
    local res = Ledger.tool.run({ action = 'search', query = 'time-series visualization' }, ctx, prep)
    assert.is_true(res.ok)
    assert.is_truthy(res.output:find('CAP-001', 1, true))

    local cprep, cperr = Ledger.tool.prepare({
      action = 'capability',
      title = 'Normalize signal amplitude',
      purpose = 'Standardize signal scale before analysis.',
      implementation = '`src/analysis/metrics.py`',
      entry_point = '`normalize_signal()`',
    }, ctx)
    assert.is_nil(cperr)
    local cres = Ledger.tool.run({
      action = 'capability',
      title = 'Normalize signal amplitude',
      purpose = 'Standardize signal scale before analysis.',
      implementation = '`src/analysis/metrics.py`',
      entry_point = '`normalize_signal()`',
    }, ctx, cprep)
    assert.is_true(cres.ok)
    assert.is_truthy(cres.output:find('CAP-003', 1, true))
  end)

  it('runs /ledger check locally in both git and non-git repositories and catches drift', function()
    -- Non-git repository
    local c = setup({}, { git = false })
    local l = c.ledger
    l:ensure()
    RepoIntel.upsert_capabilities(l, {
      {
        title = 'Compare time-series signals',
        purpose = 'Plot signals.',
        implementation = '`src/visualization/timeseries.py`',
        entry_point = '`plot_timeseries()`',
        status = 'verified',
      },
      {
        title = 'Ghost capability',
        purpose = 'Points to missing file.',
        implementation = '`src/missing/gone.py`',
        entry_point = '`missing_fn()`',
        status = 'draft',
      },
    })

    local ok, report = agent.ledger('check')
    assert.is_true(ok)
    assert.is_false(report.git)
    assert.is_false(report.ok)
    assert.are.equal(1, #report.issues)
    assert.is_truthy(report.issues[1]:find('gone.py', 1, true))
    -- Duplicate symbol hint detected for normalize_signal
    assert.is_true(#report.duplicate_hints >= 1)
    assert.are.equal(0, #backend.requests)

    -- Add a new file and re-run check: incremental fingerprint delta catches it without git
    h.write(root .. '/src/analysis/new_helper.py', 'def new_helper_fn():\n    return 1\n')
    local ok2, report2 = agent.ledger('check')
    assert.is_true(ok2)
    assert.is_true(vim.tbl_contains(report2.added, 'src/analysis/new_helper.py'))

    -- Git repository check
    local cg = setup({}, { git = true })
    cg.ledger:ensure()
    local okg, rg = agent.ledger('check')
    assert.is_true(okg)
    assert.is_true(rg.git)
    assert.is_truthy(rg.commit)
    assert.is_true(rg.ok)
  end)

  it('launches /ledger consolidate as a plan-first read-only investigation respecting permissions', function()
    local c = setup()
    local l = c.ledger
    l:ensure()
    l:update_sections('audit', {
      ['Duplication and reusability'] = '- Duplicate `normalize_signal` in `src/experiments/exp_a.py`',
    })
    table.insert(script, function()
      return { content = 'Plan:\n1. Scope: src/experiments/exp_a.py\n2. Reuse src/analysis/metrics.py\n3. Verify with pytest' }
    end)

    assert.is_true(agent.ledger('consolidate'))
    idle(c)
    assert.are.equal(1, #backend.requests)
    -- Plan phase only exposes read-only tools (no write_file / edit_file / run_command)
    local names = {}
    for _, t in ipairs(backend.requests[1].tools or {}) do
      names[t.name or (t['function'] and t['function'].name)] = true
    end
    assert.is_nil(names.write_file)
    assert.is_nil(names.edit_file)
    assert.is_nil(names.run_command)
    assert.is_truthy(backend.requests[1].messages[1].content:find('Strict invariants:', 1, true))
    assert.is_truthy(c.session.plan ~= nil)
    assert.are.equal('ready', c.session.plan.phase)
  end)

  it('can be disabled independently via ledger.repo_intelligence.enabled = false', function()
    local c = setup({ ledger = { repo_intelligence = { enabled = false } } })
    c.ledger:ensure()
    assert.is_false(agent.ledger('audit'))
    assert.is_false(agent.ledger('search metrics'))
    assert.is_false(agent.ledger('check'))
    assert.is_false(agent.ledger('consolidate'))
    local _, perr = Ledger.tool.prepare({ action = 'search', query = 'metrics' }, { ledger = c.ledger })
    assert.is_truthy(perr)
    assert.are.equal(0, #backend.requests)
  end)

  it('keeps repo-wide check commit intact after a scoped subdir check, and verifies symbols without comment/substring false positives', function()
    local c = setup({}, { git = true })
    local l = c.ledger
    l:ensure()

    -- Add Lua module using `M.foo = function(...)` and a file whose only match is a comment/longer identifier
    h.write(root .. '/src/analysis/lua_mod.lua', 'local M = {}\nM.compute_delta = function(a, b)\n  return a - b\nend\nreturn M\n')
    h.write(root .. '/src/visualization/only_comment.lua', '-- plot_bar() was removed\nlocal my_plot_bar_extra = 1\n')
    vim.fn.system({ 'git', '-C', root, 'add', '-A' })
    vim.fn.system({ 'git', '-C', root, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'add lua fixtures' })

    RepoIntel.upsert_capabilities(l, {
      {
        title = 'Removed plot_bar',
        purpose = 'Should fail verification when only mentioned in comments/longer names.',
        implementation = '`src/visualization/only_comment.lua`',
        entry_point = '`plot_bar()`',
        status = 'draft',
      },
    })

    -- Baseline full repo check records repo-wide commit C1
    local ok1, r1 = agent.ledger('check')
    assert.is_true(ok1)
    local c1 = r1.commit
    -- Entry point verification rejects comment/substring-only match!
    assert.is_false(r1.ok)
    assert.is_truthy(table.concat(r1.issues, '\n'):find('plot_bar', 1, true))
    -- Lua `M.compute_delta = function(...)` is extracted in uncataloged modules!
    local found_lua_sym = false
    for _, u in ipairs(r1.uncataloged) do
      if u.path == 'src/analysis/lua_mod.lua' and vim.tbl_contains(u.symbols, 'compute_delta') then
        found_lua_sym = true
      end
    end
    assert.is_true(found_lua_sym)

    -- Make a new commit C2 touching BOTH src/analysis and src/experiments
    h.write(root .. '/src/analysis/metrics.py', 'def compute_rmse(y_true, y_pred):\n    return 0.0\n')
    h.write(root .. '/src/experiments/exp_a.py', 'def normalize_signal(xs):\n    return list(xs)\n# changed in c2\n')
    vim.fn.system({ 'git', '-C', root, 'add', '-A' })
    vim.fn.system({ 'git', '-C', root, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'touch both dirs' })

    -- Run scoped check on src/analysis ONLY -> must NOT overwrite repo-wide commit C1!
    local ok_sub, r_sub = agent.ledger('check src/analysis')
    assert.is_true(ok_sub)
    assert.is_true(vim.tbl_contains(r_sub.changed, 'src/analysis/metrics.py'))
    local meta_after_sub = l:_meta()
    assert.are.equal(c1, meta_after_sub.repo_check.commit)
    assert.are.equal(r_sub.commit, meta_after_sub.repo_check.scope_commits['src/analysis'])

    -- Now run check on src/experiments -> still detects exp_a.py from git diff C1..C2!
    local ok_other, r_other = agent.ledger('check src/experiments')
    assert.is_true(ok_other)
    assert.is_true(vim.tbl_contains(r_other.changed, 'src/experiments/exp_a.py'))
  end)
end)
