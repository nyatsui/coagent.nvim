-- Local static code analysis (Tree-sitter + fallback):
-- dependency graph, similar-script clustering, representative file selection
-- under tight audit byte budgets, /ledger audit --local (0 LLM requests),
-- and /ledger check integration.
local h = require('tests.helpers')
local CA = require('coagent.agent.code_analysis')
local Ledger = require('coagent.agent.ledger')
local RepoIntel = require('coagent.agent.repo_intel')
local Workspace = require('coagent.tools.workspace')
local Mock = require('coagent.backend.mock')

local function make_exp_script(tag, lr, epochs, out_name)
  return table.concat({
    '"""Run experiment ' .. tag .. ' on the primary dataset."""',
    'import argparse',
    'import common_utils',
    '',
    'def load_dataset(path, limit=100):',
    '    rows = common_utils.read_rows(path)',
    '    cleaned = [r for r in rows if r is not None]',
    '    return cleaned[:limit]',
    '',
    'def train_model(data, lr=' .. tostring(lr) .. ', epochs=' .. tostring(epochs) .. '):',
    '    weights = [0.0] * len(data)',
    '    for ep in range(epochs):',
    '        loss = common_utils.compute_loss(weights, data)',
    '        weights = [w - lr * loss for w in weights]',
    '    return weights',
    '',
    'def evaluate_and_save(weights, out_path):',
    '    score = common_utils.evaluate_score(weights)',
    '    common_utils.write_report(out_path, score)',
    '    return score',
    '',
    'if __name__ == "__main__":',
    '    p = argparse.ArgumentParser()',
    '    p.add_argument("--lr", type=float, default=' .. tostring(lr) .. ')',
    '    p.add_argument("--epochs", type=int, default=' .. tostring(epochs) .. ')',
    '    p.add_argument("--out", type=str, default="' .. out_name .. '")',
    '    args = p.parse_args()',
    '    data = load_dataset("data.csv")',
    '    w = train_model(data, args.lr, args.epochs)',
    '    evaluate_and_save(w, args.out)',
    '',
  }, '\n')
end

local FLAT_REPO_FILES = {
  ['common_utils.py'] = table.concat({
    '"""Shared I/O and metric utilities."""',
    'def read_rows(path):',
    '    return [1.0, 2.0, 3.0]',
    '',
    'def compute_loss(weights, data):',
    '    return sum(weights) - sum(data)',
    '',
    'def evaluate_score(weights):',
    '    return sum(weights)',
    '',
    'def write_report(path, score):',
    '    return f"{path}:{score}"',
    '',
  }, '\n'),
  ['run_exp_v1.py'] = make_exp_script('v1', 0.01, 10, 'out_v1.json'),
  ['run_exp_v2.py'] = make_exp_script('v2', 0.005, 25, 'out_v2.json'),
  ['run_exp_v3.py'] = make_exp_script('v3', 0.001, 50, 'out_v3.json'),
  ['run_exp_v4.py'] = make_exp_script('v4', 0.0005, 100, 'out_v4.json'),
  ['distinct_exporter.py'] = table.concat({
    '"""Export summary tables into HTML and Markdown formats."""',
    'import json',
    'import common_utils',
    '',
    'class TableFormatter:',
    '    def format_html(self, headers, records):',
    '        cells = ["".join(f"<td>{c}</td>" for c in row) for row in records]',
    '        body = "".join(f"<tr>{r}</tr>" for r in cells)',
    '        head = "".join(f"<th>{h}</th>" for h in headers)',
    '        return f"<table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table>"',
    '',
    '    def format_markdown(self, headers, records):',
    '        sep = " | ".join("---" for _ in headers)',
    '        lines = [" | ".join(headers), sep]',
    '        for rec in records:',
    '            lines.append(" | ".join(str(x) for x in rec))',
    '        return "\\n".join(lines)',
    '',
    'def build_bundle(path):',
    '    raw = common_utils.read_rows(path)',
    '    return json.dumps({"count": len(raw), "items": raw})',
    '',
  }, '\n'),
  ['isolated_probe.py'] = table.concat({
    '# Quick standalone probe with zero local imports',
    'import math',
    '',
    'def check_prime_grid(limit):',
    '    primes = []',
    '    for candidate in range(2, limit):',
    '        root = int(math.sqrt(candidate)) + 1',
    '        if all(candidate % d != 0 for d in range(2, root)):',
    '            primes.append(candidate)',
    '    return primes',
    '',
    'if __name__ == "__main__":',
    '    print(len(check_prime_grid(200)))',
    '',
  }, '\n'),
}

describe('static code analysis and ledger audit integration', function()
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
    root = h.workspace(opts.files or FLAT_REPO_FILES, { git = opts.git ~= false })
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

  it('extracts symbols, imports, docstrings, CLI flags, and ignores comments in both treesitter and fallback modes', function()
    local py_src = table.concat({
      '"""Signal processing helper module."""',
      '# def commented_out_fn(x): pass',
      'import os, sys',
      'from . import helper_mod',
      'from pkg.sub import util_fn',
      '',
      'class FilterPipeline:',
      '    def apply_filter(self, xs):',
      '        return xs',
      '',
      'def normalize_batch(xs):',
      '    return xs',
      '',
      'if __name__ == "__main__":',
      '    parser.add_argument("--window", type=int)',
      '    parser.add_argument("--output-dir", type=str)',
      '',
    }, '\n')

    for _, force_fb in ipairs({ false, true }) do
      local card = CA.analyze_file('src/proc.py', py_src, { force_fallback = force_fb })
      assert.are.equal('python', card.lang)
      assert.are.equal('Signal processing helper module.', card.summary)
      assert.is_true(card.is_entrypoint)
      assert.is_true(vim.tbl_contains(card.symbols, 'FilterPipeline'))
      assert.is_true(vim.tbl_contains(card.symbols, 'normalize_batch'))
      assert.is_false(vim.tbl_contains(card.symbols, 'commented_out_fn'))
      assert.is_true(vim.tbl_contains(card.imports, 'pkg.sub'))
      assert.is_true(vim.tbl_contains(card.imports, '.helper_mod'))
      assert.is_true(vim.tbl_contains(card.cli_flags, '--window'))
      assert.is_true(vim.tbl_contains(card.cli_flags, '--output-dir'))
    end

    local lua_src = table.concat({
      '--- Formatter utilities for tables.',
      'local util = require("coagent.core.util")',
      'local M = {}',
      'function M.render_table(rows) return rows end',
      'M.align_cell = function(s) return s end',
      'return M',
    }, '\n')
    for _, force_fb in ipairs({ false, true }) do
      local card = CA.analyze_file('lua/coagent/ui/tbl.lua', lua_src, { force_fallback = force_fb })
      assert.are.equal('lua', card.lang)
      assert.are.equal('Formatter utilities for tables.', card.summary)
      assert.is_true(vim.tbl_contains(card.symbols, 'render_table'))
      assert.is_true(vim.tbl_contains(card.symbols, 'align_cell'))
      assert.is_true(vim.tbl_contains(card.imports, 'coagent.core.util'))
    end
  end)

  it('builds local dependency graph and clusters near-duplicate scripts in a flat directory', function()
    local dir = h.workspace(FLAT_REPO_FILES, { git = false })
    local ws = Workspace.new(dir)
    local paths = Ledger.list_files(dir)

    local analysis = CA.analyze_repo(ws, paths)
    assert.are.equal(7, analysis.analyzed_files)

    -- Dependency hub: common_utils.py is imported by 5 files (4 run_exp_v* + distinct_exporter)
    assert.are.equal(1, #analysis.hubs)
    assert.are.equal('common_utils.py', analysis.hubs[1].path)
    assert.are.equal(5, analysis.hubs[1].in_degree)

    -- Isolated script: isolated_probe.py has 0 local deps and 0 dependents
    assert.are.equal(1, #analysis.isolated)
    assert.are.equal('isolated_probe.py', analysis.isolated[1].path)

    -- Similar-script cluster: all 4 run_exp_v*.py grouped together; distinct_exporter & isolated_probe stay out
    assert.are.equal(1, #analysis.clusters)
    local cl = analysis.clusters[1]
    assert.are.equal(4, #cl.files)
    assert.is_true(cl.avg_similarity >= 0.7)
    assert.is_true(vim.tbl_contains(cl.files, 'run_exp_v1.py'))
    assert.is_true(vim.tbl_contains(cl.files, 'run_exp_v4.py'))
    assert.is_false(vim.tbl_contains(cl.files, 'distinct_exporter.py'))
    assert.is_false(vim.tbl_contains(cl.files, 'isolated_probe.py'))
    assert.is_true(vim.tbl_contains(cl.shared_deps, 'common_utils.py'))
  end)

  it('runs /ledger audit --local with 0 LLM requests and writes static map & clusters to audit.md', function()
    local c = setup()
    local before = {}
    for rel in pairs(FLAT_REPO_FILES) do
      before[rel] = h.read(root .. '/' .. rel)
    end

    local ok, res = agent.ledger('audit --local')
    assert.is_true(ok)
    assert.is_true(res.local_only)
    assert.are.equal(0, #backend.requests)
    assert.are.equal(7, res.files)

    -- Strictly read-only
    for rel, content in pairs(before) do
      assert.are.equal(content, h.read(root .. '/' .. rel))
    end

    local audit_md = c.ledger:read('audit')
    assert.is_truthy(audit_md:find('0 LLM requests', 1, true))
    assert.is_truthy(audit_md:find('common_utils.py', 1, true))
    assert.is_truthy(audit_md:find('Cluster #1', 1, true))
    assert.is_truthy(audit_md:find('isolated_probe.py', 1, true))
  end)

  it('prioritizes hubs, cluster representatives, and unique scripts under a tight audit byte budget while indexing ALL files', function()
    -- Tight budget (~2300 bytes): fits the 4 distinct roles (hub + 1 cluster rep + 2 unique scripts)
    -- Under the old filename-only scorer, 3 copies of run_exp_v*.py would have eaten the entire budget.
    local c = setup({
      ledger = {
        repo_intelligence = {
          audit_max_bytes = 2300,
        },
      },
    })
    table.insert(script, function(_, _, req)
      if req.system_prompt == RepoIntel.AUDIT_PROMPT then
        return {
          content = vim.json.encode({
            scope = 'entire repository',
            existing = '- `common_utils.py`: shared helpers.\n- `distinct_exporter.py`: table export.\n- `run_exp_v1.py`..`v4.py`: experiment runners.',
            duplication = '- Cluster #1 (`run_exp_v1.py`..`v4.py`) duplicates the same training pipeline.',
            consistency = '- `isolated_probe.py` is standalone.',
            recommendations = '- Consolidate `run_exp_v1..v4.py` behind CLI flags.',
            capabilities = {},
          }),
        }
      end
    end)

    assert.is_true(agent.ledger('audit'))
    idle(c)

    assert.are.equal(1, #backend.requests)
    local prompt = backend.requests[1].messages[1].content

    -- <static_analysis> covers ALL 7 files, the hub, and Cluster #1
    assert.is_truthy(prompt:find('<static_analysis analyzed="7"', 1, true))
    assert.is_truthy(prompt:find('Cluster #1 (4 files', 1, true))
    for rel in pairs(FLAT_REPO_FILES) do
      assert.is_truthy(prompt:find(rel, 1, true), 'missing from static analysis: ' .. rel)
    end

    -- Extract the <files> section to verify which full source bodies were selected
    local files_xml = prompt:match('<files[^>]*>(.-)</files>') or ''
    assert.is_truthy(files_xml:find('<file path="common_utils.py"', 1, true), 'hub must be read in full')
    assert.is_truthy(files_xml:find('<file path="distinct_exporter.py"', 1, true), 'unique module must be read in full')
    assert.is_truthy(files_xml:find('<file path="isolated_probe.py"', 1, true), 'unique isolated script must be read in full')

    -- Exactly 1 representative of the 4 near-duplicate run_exp_v*.py files is read in full (not wasting budget on 4 copies!)
    local exp_full_reads = 0
    for i = 1, 4 do
      if files_xml:find('<file path="run_exp_v' .. i .. '.py"', 1, true) then
        exp_full_reads = exp_full_reads + 1
      end
    end
    assert.are.equal(1, exp_full_reads, 'expected exactly 1 cluster representative read in full under tight budget')
  end)

  it('surfaces similar-script clusters and static structure in /ledger check with 0 LLM requests', function()
    local c = setup()
    local ok, report = agent.ledger('check')
    assert.is_true(ok)
    assert.are.equal(0, #backend.requests)
    assert.are.equal(1, #report.clusters)
    assert.are.equal(4, #report.clusters[1].files)
    local summary = table.concat(report.summary_lines, '\n')
    assert.is_truthy(summary:find('Static structure:', 1, true))
    assert.is_truthy(summary:find('similar-script cluster #1', 1, true))
  end)

  it('excludes custom-named venvs and site-packages while keeping legitimate project folders', function()
    local files_with_venv = vim.tbl_extend('force', {}, FLAT_REPO_FILES, {
      -- Custom-named virtualenv with pyvenv.cfg (not named .venv or venv!)
      ['my_ml_env/pyvenv.cfg'] = 'home = /usr/bin\nversion = 3.11.0\n',
      ['my_ml_env/lib/python3.11/site-packages/fake_pkg/core.py'] = 'def third_party_fn():\n    return 1\n',
      ['my_ml_env/bin/activate'] = '#!/bin/sh\n',
      -- Standard nested venv
      ['sub/.venv/pyvenv.cfg'] = 'home = /usr/bin\n',
      ['sub/.venv/lib/python3.11/site-packages/other.py'] = 'def nested_pkg_fn():\n    return 2\n',
      -- Legitimate user directory named `env/` (NOT a virtualenv - no pyvenv.cfg/activate)
      ['env/sim_env.py'] = '"""Simulation environment."""\ndef step_simulation(state):\n    return state\n',
    })

    for _, use_git in ipairs({ true, false }) do
      local c = setup({}, { files = files_with_venv, git = use_git })
      local listed = Ledger.list_files(root)
      for _, p in ipairs(listed) do
        assert.is_nil(p:find('my_ml_env', 1, true), 'custom venv leaked into list_files (git=' .. tostring(use_git) .. '): ' .. p)
        assert.is_nil(p:find('site-packages', 1, true), 'site-packages leaked: ' .. p)
        assert.is_nil(p:find('sub/.venv', 1, true), 'nested .venv leaked: ' .. p)
      end
      assert.is_true(vim.tbl_contains(listed, 'env/sim_env.py'), 'legitimate env/ source dir must be preserved')

      local ok, res = agent.ledger('audit --local')
      assert.is_true(ok)
      assert.are.equal(8, res.files) -- 7 FLAT_REPO_FILES + env/sim_env.py; zero venv files
      assert.is_nil(res.analysis.by_path['my_ml_env/lib/python3.11/site-packages/fake_pkg/core.py'])
      assert.is_truthy(res.analysis.by_path['env/sim_env.py'])
    end
  end)

  it('uses Python stdlib AST for .py files in batch and falls back gracefully on syntax errors', function()
    if vim.fn.executable('python3') ~= 1 and vim.fn.executable('python') ~= 1 then
      pending('python3 not available in test environment')
      return
    end
    local files = vim.tbl_extend('force', {}, FLAT_REPO_FILES, {
      ['broken_syntax.py'] = 'def incomplete_fn(:\n    pass\n',
    })
    local dir = h.workspace(files, { git = false })
    local ws = Workspace.new(dir)
    local paths = Ledger.list_files(dir)

    local analysis = CA.analyze_repo(ws, paths)
    -- All 7 valid .py files parsed with python_ast (zero fallback for valid Python!)
    assert.are.equal(7, analysis.parsers.python_ast)
    assert.are.equal('python_ast', analysis.by_path['common_utils.py'].parser)
    assert.are.equal('python_ast', analysis.by_path['run_exp_v1.py'].parser)
    assert.are.equal('Shared I/O and metric utilities.', analysis.by_path['common_utils.py'].summary)
    assert.is_true(vim.tbl_contains(analysis.by_path['run_exp_v1.py'].cli_flags, '--lr'))
    -- Broken syntax file falls back gracefully without crashing the batch
    assert.is_truthy(analysis.by_path['broken_syntax.py'])
    assert.is_not.equal('python_ast', analysis.by_path['broken_syntax.py'].parser)
  end)

  it('supports excluding directories via config, /ledger exclude (per-project), and --exclude flags', function()
    local files = vim.tbl_extend('force', {}, FLAT_REPO_FILES, {
      ['third_party/lib_a.py'] = 'def vendor_fn():\n    return 1\n',
      ['src/legacy/old_runner.py'] = 'def legacy_fn():\n    return 2\n',
      ['old_scratch/tmp_script.py'] = 'def scratch_fn():\n    return 3\n',
      ['archive/backup.py'] = 'def archive_fn():\n    return 4\n',
    })

    for _, use_git in ipairs({ true, false }) do
      -- 1. Global config excludes `third_party` and glob `old_*`
      local c = setup({
        ledger = {
          exclude_dirs = { 'third_party', 'old_*' },
        },
      }, { files = files, git = use_git })

      local ok1, r1 = agent.ledger('audit --local')
      assert.is_true(ok1)
      assert.is_nil(r1.analysis.by_path['third_party/lib_a.py'])
      assert.is_nil(r1.analysis.by_path['old_scratch/tmp_script.py'])
      assert.is_truthy(r1.analysis.by_path['src/legacy/old_runner.py'])
      assert.is_truthy(r1.analysis.by_path['archive/backup.py'])

      -- 2. One-shot `--exclude` on `/ledger audit --local` and `/ledger check`
      local ok2, r2 = agent.ledger('audit --local --exclude archive,src/legacy')
      assert.is_true(ok2)
      assert.is_nil(r2.analysis.by_path['archive/backup.py'])
      assert.is_nil(r2.analysis.by_path['src/legacy/old_runner.py'])
      assert.are.equal(7, r2.files)

      local ok_chk, rep = agent.ledger('check --exclude=archive')
      assert.is_true(ok_chk)
      assert.is_nil(rep.analysis.by_path['archive/backup.py'])
      assert.is_truthy(rep.analysis.by_path['src/legacy/old_runner.py'])

      -- 3. Persistent per-project `/ledger exclude add|list|rm|clear`
      local ok_add, cur = agent.ledger('exclude add src/legacy archive')
      assert.is_true(ok_add)
      assert.are.same({ 'archive', 'src/legacy' }, cur)

      local ok_list, info = agent.ledger('exclude')
      assert.is_true(ok_list)
      assert.are.same({ 'archive', 'src/legacy' }, info.project)

      local ok3, r3 = agent.ledger('audit --local')
      assert.is_true(ok3)
      assert.is_nil(r3.analysis.by_path['src/legacy/old_runner.py'])
      assert.is_nil(r3.analysis.by_path['archive/backup.py'])
      assert.are.equal(7, r3.files)

      local ok_rm, after_rm = agent.ledger('exclude rm archive')
      assert.is_true(ok_rm)
      assert.are.same({ 'src/legacy' }, after_rm)

      local ok4, r4 = agent.ledger('audit --local')
      assert.is_true(ok4)
      assert.is_nil(r4.analysis.by_path['src/legacy/old_runner.py'])
      assert.is_truthy(r4.analysis.by_path['archive/backup.py'])

      local ok_clr = agent.ledger('exclude clear')
      assert.is_true(ok_clr)
      assert.are.same({}, c.ledger:project_exclude_dirs())
    end
  end)

  it('audits BOTH git-tracked and untracked files even with many untracked data/binary files', function()
    local c = setup({}, { git = true })
    -- Add an untracked script plus many untracked binary/data files alongside git-tracked FLAT_REPO_FILES
    h.write(root .. '/untracked_script.py', '"""Untracked helper."""\nimport common_utils\ndef extra_step(x):\n    return common_utils.evaluate_score(x)\n')
    for i = 1, 50 do
      h.write(string.format('%s/data/frame_%04d.png', root, i), 'PNG')
    end

    local ok, res = agent.ledger('audit --local')
    assert.is_true(ok)
    -- Every tracked file AND the untracked script must be analyzed
    assert.is_truthy(res.analysis.by_path['common_utils.py'], 'tracked hub must be audited')
    assert.is_truthy(res.analysis.by_path['distinct_exporter.py'], 'tracked module must be audited')
    assert.is_truthy(res.analysis.by_path['run_exp_v1.py'], 'tracked script must be audited')
    assert.is_truthy(res.analysis.by_path['untracked_script.py'], 'untracked script must be audited')
    assert.are.equal(8, res.files)
  end)

  it('writes uncapped local audit entries sorted by impact and clips per section for /ledger consolidate', function()
    -- Create 2 files sharing 25 duplicate symbol names (> old 20-item cap)
    local fn_lines = {}
    for i = 1, 25 do
      table.insert(fn_lines, string.format('def shared_func_%02d(x):\n    return x + %d\n', i, i))
    end
    local body = table.concat(fn_lines, '\n')
    local c = setup({}, {
      files = {
        ['mod_a.py'] = body,
        ['mod_b.py'] = body,
      },
      git = false,
    })

    local ok, res = agent.ledger('audit --local')
    assert.is_true(ok)
    assert.are.equal(25, #res.analysis.duplicate_symbols)
    local audit_md = c.ledger:read('audit')
    for i = 1, 25 do
      assert.is_truthy(audit_md:find(string.format('shared_func_%02d', i), 1, true), 'missing duplicate symbol #' .. i)
    end

    -- Even when Existing functionality is huge (>16k chars), consolidate_prompt clips per section
    -- so Duplication and reusability still reaches the LLM and includes the on-demand read hint.
    c.ledger:update_sections('audit', {
      ['Existing functionality'] = string.rep('- `script_long_entry.py` description line\n', 450),
      ['Duplication and reusability'] = '- **Cluster #1**: `mod_a.py`, `mod_b.py`',
    })
    local prompt = RepoIntel.consolidate_prompt(c.ledger)
    assert.is_truthy(prompt:find('## Duplication and reusability', 1, true))
    assert.is_truthy(prompt:find('Cluster #1', 1, true))
    assert.is_truthy(prompt:find('ledger(action="read", file="audit")', 1, true))
  end)
end)
