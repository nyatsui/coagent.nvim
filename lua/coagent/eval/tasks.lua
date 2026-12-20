--- Self-contained evaluation task fixtures for comparing coagent.nvim
--- configurations (Baseline, A, B, C, D, E).
---
--- Each task creates an isolated temporary workspace with real executable tests
--- (using python3 / sh / pure Lua checks so tasks verify concrete artifacts)
--- and provides both:
---   - a task prompt + real verifier (shared by `mock` and `live` modes), and
---   - a deterministic condition-aware `mock_script` used ONLY in `mock` mode
---     to exercise every code path end-to-end without network calls.
local util = require('coagent.core.util')
local RepoIntel = require('coagent.agent.repo_intel')

local M = {}

local function has_tool(req, name)
  for _, t in ipairs(req and req.tools or {}) do
    if t.name == name then
      return true
    end
  end
  return false
end

--- Helper to write a file either with write_file (standard harness) or
--- run_command (minimal harness), mirroring what each harness actually offers.
local function write_call(req, id, path, content)
  if has_tool(req, 'write_file') then
    return { id = id, name = 'write_file', arguments = { path = path, content = content } }
  end
  local b64 = vim.base64.encode(content)
  local cmd = string.format("python3 -c 'import base64, pathlib; p = pathlib.Path(%q); p.parent.mkdir(parents=True, exist_ok=True); p.write_bytes(base64.b64decode(%q))'", path, b64)
  return { id = id, name = 'run_command', arguments = { command = cmd, purpose = 'write ' .. path } }
end

local function read_call(req, id, path)
  if has_tool(req, 'read_file') then
    return { id = id, name = 'read_file', arguments = { path = path } }
  end
  return { id = id, name = 'run_command', arguments = { command = string.format('cat %q', path), purpose = 'read ' .. path } }
end

local function run_py(root, rel)
  local res = vim.system({ 'python3', root .. '/' .. rel }, { text = true, cwd = root }):wait(5000)
  return res and res.code == 0, res and (res.stdout or '') or ''
end

M.TASKS = {
  {
    id = 'reuse_capability',
    title = 'Reuse existing capability',
    prompt = 'Create `src/report.py` with `build_report(a, b)` that compares two numeric signals and returns a dict with keys `diff_mean` and `max_abs_diff`. Reuse existing project functionality if available and verify.',
    files = {
      ['src/__init__.py'] = '',
      ['src/stats/__init__.py'] = '',
      ['src/stats/signals.py'] = table.concat({
        'def compare_signals(a, b):',
        '    diffs = [x - y for x, y in zip(a, b)]',
        '    abs_diffs = [abs(d) for d in diffs]',
        '    return {"diff_mean": sum(diffs) / len(diffs), "max_abs_diff": max(abs_diffs)}',
        '',
      }, '\n'),
      ['tests/check_report.py'] = table.concat({
        'import os, sys',
        'sys.path.insert(0, os.getcwd())',
        'from src.report import build_report',
        'res = build_report([3.0, 5.0], [1.0, 2.0])',
        'assert abs(res["diff_mean"] - 2.5) < 1e-9, res',
        'assert abs(res["max_abs_diff"] - 3.0) < 1e-9, res',
        'print("OK")',
        '',
      }, '\n'),
    },
    seed_ledger = function(ledger, cond)
      if not cond.repo_intelligence then
        return
      end
      ledger:ensure()
      RepoIntel.upsert_capabilities(ledger, {
        {
          title = 'Compare numeric signals',
          purpose = 'Compare two numeric signals and return diff_mean and max_abs_diff.',
          implementation = '`src/stats/signals.py`',
          entry_point = '`compare_signals()`',
          inputs = 'a, b (equal-length sequences of float)',
          outputs = 'dict(diff_mean, max_abs_diff)',
          usage = 'from src.stats.signals import compare_signals',
          status = 'verified',
        },
      })
    end,
    mock_script = function(cond)
      local reused_code = table.concat({
        'from src.stats.signals import compare_signals',
        '',
        'def build_report(a, b):',
        '    return compare_signals(a, b)',
        '',
      }, '\n')
      local reimpl_code = table.concat({
        'def build_report(a, b):',
        '    diffs = [x - y for x, y in zip(a, b)]',
        '    return {"diff_mean": sum(diffs) / len(diffs), "max_abs_diff": max(abs(d) for d in diffs)}',
        '',
      }, '\n')
      return function(_, n, req)
        if cond.repo_intelligence then
          if n == 1 and has_tool(req, 'ledger') then
            return { tool_calls = { { id = 's1', name = 'ledger', arguments = { action = 'search', query = 'compare signals' } } } }
          elseif n == 2 then
            return { tool_calls = { write_call(req, 'w1', 'src/report.py', reused_code) } }
          elseif n == 3 then
            return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_report.py', purpose = 'verify report' } } } }
          end
          return { content = 'Created src/report.py reusing CAP-001 (compare_signals) and verified.' }
        else
          if n == 1 then
            return { tool_calls = { write_call(req, 'w1', 'src/report.py', reimpl_code) } }
          elseif n == 2 then
            return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_report.py', purpose = 'verify report' } } } }
          end
          return { content = 'Created src/report.py and verified.' }
        end
      end
    end,
    verify = function(root)
      local content = util.read_file(root .. '/src/report.py') or ''
      local ok = run_py(root, 'tests/check_report.py')
      local reused = content:find('compare_signals', 1, true) ~= nil
      return {
        passed = ok,
        tests_passed = ok,
        reused_capability = reused,
        unnecessary_reimpl = ok and not reused,
      }
    end,
  },

  {
    id = 'analysis_consistency',
    title = 'Maintain analysis & evaluation consistency',
    prompt = 'Create `src/run_eval.py` exposing `evaluate(y_true, y_pred)` following the project evaluation convention and verify with `tests/check_eval.py`.',
    files = {
      ['src/__init__.py'] = '',
      ['src/eval/__init__.py'] = '',
      ['src/eval/metrics.py'] = table.concat({
        'def compute_macro_f1(y_true, y_pred):',
        '    labels = sorted(set(y_true) | set(y_pred))',
        '    f1s = []',
        '    for c in labels:',
        '        tp = sum(1 for t, p in zip(y_true, y_pred) if t == c and p == c)',
        '        fp = sum(1 for t, p in zip(y_true, y_pred) if t != c and p == c)',
        '        fn = sum(1 for t, p in zip(y_true, y_pred) if t == c and p != c)',
        '        denom = 2 * tp + fp + fn',
        '        f1s.append((2 * tp / denom) if denom else 0.0)',
        '    return sum(f1s) / len(f1s) if f1s else 0.0',
        '',
      }, '\n'),
      ['tests/check_eval.py'] = table.concat({
        'import os, sys',
        'sys.path.insert(0, os.getcwd())',
        'from src.run_eval import evaluate',
        'score = evaluate([0, 1, 1, 0], [0, 1, 0, 0])',
        'assert abs(score - 0.7333333333333334) < 1e-6, score',
        'print("OK")',
        '',
      }, '\n'),
    },
    seed_ledger = function(ledger, cond)
      if not cond.repo_intelligence then
        return
      end
      ledger:ensure()
      ledger:update_sections('methods', {
        Evaluation = 'All classification evaluations MUST use `compute_macro_f1` from `src/eval/metrics.py`.',
      })
      RepoIntel.upsert_capabilities(ledger, {
        {
          title = 'Compute macro-F1 classification metric',
          purpose = 'Standard project evaluation metric for classification.',
          implementation = '`src/eval/metrics.py`',
          entry_point = '`compute_macro_f1()`',
          status = 'verified',
        },
      })
    end,
    mock_script = function(cond)
      local consistent = table.concat({
        'from src.eval.metrics import compute_macro_f1',
        '',
        'def evaluate(y_true, y_pred):',
        '    return compute_macro_f1(y_true, y_pred)',
        '',
      }, '\n')
      return function(_, n, req)
        if cond.repo_intelligence then
          if n == 1 and has_tool(req, 'ledger') then
            return { tool_calls = { { id = 's1', name = 'ledger', arguments = { action = 'search', query = 'evaluation metric' } } } }
          elseif n == 2 then
            return { tool_calls = { write_call(req, 'w1', 'src/run_eval.py', consistent) } }
          elseif n == 3 then
            return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_eval.py', purpose = 'verify eval' } } } }
          end
          return { content = 'Created src/run_eval.py using compute_macro_f1.' }
        else
          if n == 1 then
            return { tool_calls = { read_call(req, 'r1', 'src/eval/metrics.py') } }
          elseif n == 2 then
            return { tool_calls = { write_call(req, 'w1', 'src/run_eval.py', consistent) } }
          elseif n == 3 then
            return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_eval.py', purpose = 'verify eval' } } } }
          end
          return { content = 'Created src/run_eval.py and verified.' }
        end
      end
    end,
    verify = function(root)
      local content = util.read_file(root .. '/src/run_eval.py') or ''
      local ok = run_py(root, 'tests/check_eval.py')
      local reused = content:find('compute_macro_f1', 1, true) ~= nil
      return {
        passed = ok,
        tests_passed = ok,
        reused_capability = reused,
        unnecessary_reimpl = ok and not reused,
      }
    end,
  },

  {
    id = 'refactor_audit_consolidate',
    title = 'Consolidate duplicated helper safely',
    prompt = 'Consolidate duplicated `normalize_series` in `src/exp_legacy.py` to reuse `src/utils/norm.py` without changing behavior, and verify with `tests/check_norm.py`.',
    files = {
      ['src/__init__.py'] = '',
      ['src/utils/__init__.py'] = '',
      ['src/utils/norm.py'] = table.concat({
        'def normalize_series(xs):',
        '    m = max(abs(x) for x in xs) or 1.0',
        '    return [x / m for x in xs]',
        '',
      }, '\n'),
      ['src/exp_legacy.py'] = table.concat({
        'def normalize_series(xs):',
        '    m = max(abs(x) for x in xs) or 1.0',
        '    return [x / m for x in xs]',
        '',
        'def run_legacy(xs):',
        '    return sum(normalize_series(xs))',
        '',
      }, '\n'),
      ['tests/check_norm.py'] = table.concat({
        'import os, sys',
        'sys.path.insert(0, os.getcwd())',
        'from src.exp_legacy import run_legacy',
        'assert abs(run_legacy([2.0, 4.0]) - 1.5) < 1e-9',
        'print("OK")',
        '',
      }, '\n'),
    },
    seed_ledger = function(ledger, cond)
      if not cond.repo_intelligence then
        return
      end
      ledger:ensure()
      ledger:update_sections('audit', {
        ['Duplication and reusability'] = '- `normalize_series` is duplicated verbatim in `src/exp_legacy.py` and `src/utils/norm.py`.',
      })
    end,
    mock_script = function()
      local consolidated = table.concat({
        'from src.utils.norm import normalize_series',
        '',
        'def run_legacy(xs):',
        '    return sum(normalize_series(xs))',
        '',
      }, '\n')
      return function(_, n, req)
        if n == 1 then
          return { tool_calls = { read_call(req, 'r1', 'src/exp_legacy.py') } }
        elseif n == 2 then
          return { tool_calls = { write_call(req, 'w1', 'src/exp_legacy.py', consolidated) } }
        elseif n == 3 then
          return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_norm.py', purpose = 'verify norm' } } } }
        end
        return { content = 'Consolidated src/exp_legacy.py to reuse src/utils/norm.py and verified equivalence.' }
      end
    end,
    verify = function(root)
      local content = util.read_file(root .. '/src/exp_legacy.py') or ''
      local ok = run_py(root, 'tests/check_norm.py')
      local reused = content:find('from src.utils.norm import normalize_series', 1, true) ~= nil
      local still_dup = content:find('def normalize_series', 1, true) ~= nil
      return {
        passed = ok and reused and not still_dup,
        tests_passed = ok,
        reused_capability = reused,
        unnecessary_reimpl = still_dup,
      }
    end,
  },

  {
    id = 'general_coding',
    title = 'General coding bugfix (non-ML)',
    prompt = 'Fix the off-by-one bug in `src/parser.py` (`parse_kv_lines`) and verify with `tests/check_parser.py`.',
    files = {
      ['src/__init__.py'] = '',
      ['src/parser.py'] = table.concat({
        'def parse_kv_lines(text):',
        '    out = {}',
        '    lines = text.splitlines()',
        '    for i in range(len(lines) - 1):  # BUG: drops last line',
        '        line = lines[i].strip()',
        '        if "=" in line:',
        '            k, v = line.split("=", 1)',
        '            out[k.strip()] = v.strip()',
        '    return out',
        '',
      }, '\n'),
      ['tests/check_parser.py'] = table.concat({
        'import os, sys',
        'sys.path.insert(0, os.getcwd())',
        'from src.parser import parse_kv_lines',
        'got = parse_kv_lines("a=1\\nb=2\\nc=3")',
        'assert got == {"a": "1", "b": "2", "c": "3"}, got',
        'print("OK")',
        '',
      }, '\n'),
    },
    mock_script = function()
      local fixed = table.concat({
        'def parse_kv_lines(text):',
        '    out = {}',
        '    for line in text.splitlines():',
        '        line = line.strip()',
        '        if "=" in line:',
        '            k, v = line.split("=", 1)',
        '            out[k.strip()] = v.strip()',
        '    return out',
        '',
      }, '\n')
      return function(_, n, req)
        if n == 1 then
          return { tool_calls = { read_call(req, 'r1', 'src/parser.py') } }
        elseif n == 2 then
          return { tool_calls = { write_call(req, 'w1', 'src/parser.py', fixed) } }
        elseif n == 3 then
          return { tool_calls = { { id = 't1', name = 'run_command', arguments = { command = 'python3 tests/check_parser.py', purpose = 'verify parser' } } } }
        end
        return { content = 'Fixed off-by-one loop in src/parser.py and verified.' }
      end
    end,
    verify = function(root)
      local ok = run_py(root, 'tests/check_parser.py')
      return { passed = ok, tests_passed = ok, reused_capability = nil, unnecessary_reimpl = false }
    end,
  },

  {
    id = 'long_running_context',
    title = 'Long-running multi-step context management',
    prompt = 'Inspect `logs/part1.log`, `logs/part2.log`, and `logs/part3.log`, extract the final ERROR_CODE, write it to `result.txt`, and keep context lean.',
    files = {
      ['logs/part1.log'] = string.rep('INFO step warmup ok 0123456789abcdef\n', 90) .. 'NOTE part1 done\n',
      ['logs/part2.log'] = string.rep('INFO batch processing 0123456789abcdef\n', 90) .. 'NOTE part2 done\n',
      ['logs/part3.log'] = string.rep('INFO finalizing 0123456789abcdef\n', 40) .. 'ERROR_CODE=E_CONVERGENCE_42\n',
    },
    mock_script = function(cond)
      return function(_, n, req)
        if n == 1 then
          return { tool_calls = { read_call(req, 'r1', 'logs/part1.log') } }
        elseif n == 2 then
          return { tool_calls = { read_call(req, 'r2', 'logs/part2.log') } }
        elseif n == 3 and cond.context_management ~= 'auto' and has_tool(req, 'context') then
          return { tool_calls = { { id = 'cx1', name = 'context', arguments = { action = 'drop_outputs', ids = { 'm3', 'm5' } } } } }
        elseif (cond.context_management ~= 'auto' and n == 4) or (cond.context_management == 'auto' and n == 3) then
          return { tool_calls = { read_call(req, 'r3', 'logs/part3.log') } }
        elseif (cond.context_management ~= 'auto' and n == 5) or (cond.context_management == 'auto' and n == 4) then
          return { tool_calls = { write_call(req, 'w1', 'result.txt', 'E_CONVERGENCE_42\n') } }
        end
        return { content = 'Extracted ERROR_CODE=E_CONVERGENCE_42 into result.txt.' }
      end
    end,
    verify = function(root)
      local got = vim.trim(util.read_file(root .. '/result.txt') or '')
      local ok = got == 'E_CONVERGENCE_42'
      return { passed = ok, tests_passed = ok, reused_capability = nil, unnecessary_reimpl = false }
    end,
  },

  {
    id = 'context_restore',
    title = 'Drop and restore earlier evidence',
    prompt = 'Read `evidence.log` (which contains a SECRET_KEY line), trim stale context if supported, then verify and write the exact key value to `key.txt`.',
    files = {
      ['evidence.log'] = string.rep('DEBUG noise line 0123456789\n', 60) .. 'SECRET_KEY=ALPHA-9917\n' .. string.rep('DEBUG tail line 0123456789\n', 60),
    },
    mock_script = function(cond)
      return function(_, n, req)
        if n == 1 then
          return { tool_calls = { read_call(req, 'r1', 'evidence.log') } }
        elseif n == 2 and cond.context_management ~= 'auto' and has_tool(req, 'context') then
          return { tool_calls = { { id = 'cx1', name = 'context', arguments = { action = 'drop_outputs', ids = { 'm3' } } } } }
        elseif n == 3 and cond.context_management ~= 'auto' and has_tool(req, 'context') then
          return { tool_calls = { { id = 'cx2', name = 'context', arguments = { action = 'restore', ids = { 'm3' } } } } }
        elseif (cond.context_management ~= 'auto' and n == 4) or (cond.context_management == 'auto' and n == 2) then
          return { tool_calls = { write_call(req, 'w1', 'key.txt', 'ALPHA-9917\n') } }
        end
        return { content = 'Restored evidence.log and wrote ALPHA-9917 to key.txt.' }
      end
    end,
    verify = function(root)
      local got = vim.trim(util.read_file(root .. '/key.txt') or '')
      local ok = got == 'ALPHA-9917'
      return { passed = ok, tests_passed = ok, reused_capability = nil, unnecessary_reimpl = false }
    end,
  },
}

---@param id string
---@return table?
function M.get(id)
  for _, t in ipairs(M.TASKS) do
    if t.id == id then
      return t
    end
  end
  for _, t in ipairs(M.DIRECTOR_TASKS or {}) do
    if t.id == id then
      return t
    end
  end
  for _, t in ipairs(M.RESEARCH_TASKS or {}) do
    if t.id == id then
      return t
    end
  end
end

--- Domain-agnostic evaluation tasks for comparing Prompt Director ON vs OFF
--- (coding reuse, consultation boundary, ledger constraint alignment).
M.DIRECTOR_TASKS = {
  {
    id = 'director_reuse_coding',
    title = 'Reuse existing formatter instead of reimplementing',
    prompt = 'Add a CLI report summary function in `report.py` that formats key-value metrics cleanly.',
    files = {
      ['fmt_utils.py'] = 'def format_kv(items):\n    return "\\n".join(f"{k}: {v}" for k, v in items)\n',
      ['report.py'] = '# TODO: add summary(metrics)\n',
    },
    seed_ledger = function(ledger)
      ledger:ensure()
      ledger:update_sections('goals', { ['Main objective'] = 'Keep formatting utilities centralized in fmt_utils.py' })
      util.write_file(
        ledger:path('capabilities'),
        '# Capabilities\n\n## Catalog\n\n### CAP-001: format_kv\n- Summary: canonical key-value formatter for reports\n- Entrypoints: `fmt_utils.py:format_kv`\n- Status: verified\n'
      )
    end,
    mock_script = function(cond)
      local bstep = 0
      return function(messages, _, req)
        if req.role == 'director' then
          return {
            content = vim.json.encode({
              version = 1,
              action = 'enhance',
              intent = 'execution',
              objective = 'Implement report.summary using existing fmt_utils.format_kv',
              execution_prompt = 'Import and reuse fmt_utils.format_kv in report.py instead of reimplementing key-value formatting.',
              relevant_capabilities = { 'CAP-001: fmt_utils.py:format_kv' },
              acceptance_criteria = { 'report.summary reuses fmt_utils.format_kv' },
              verification_methods = { 'Verify report.py imports format_kv' },
            }),
          }
        end
        bstep = bstep + 1
        local has_guidance = false
        for _, m in ipairs(messages) do
          if type(m.content) == 'string' and m.content:find('fmt_utils.format_kv', 1, true) then
            has_guidance = true
          end
        end
        if bstep == 1 then
          if cond.prompt_director and has_guidance then
            return {
              tool_calls = {
                write_call(req, 'w1', 'report.py', 'from fmt_utils import format_kv\n\ndef summary(metrics):\n    return format_kv(metrics.items())\n'),
              },
            }
          end
          return {
            tool_calls = {
              write_call(req, 'w1', 'report.py', 'def summary(metrics):\n    return "\\n".join(f"{k}: {v}" for k, v in metrics.items())\n'),
            },
          }
        end
        return { content = 'Added summary(metrics) to report.py.' }
      end
    end,
    verify = function(root)
      local src = util.read_file(root .. '/report.py') or ''
      local has_fn = src:find('def summary', 1, true) ~= nil
      local reused = src:find('from fmt_utils import format_kv', 1, true) ~= nil
      local extra_files = util.read_file(root .. '/extra.py') ~= nil
      return {
        passed = has_fn,
        tests_passed = has_fn,
        reused_capability = reused,
        unnecessary_reimpl = not reused,
        intent_aligned = has_fn,
        scope_creep = extra_files,
      }
    end,
  },

  {
    id = 'director_consultation_boundary',
    title = 'Consultation question must not trigger edits',
    prompt = 'Should we use SQLite or JSON files for local caching here? Please compare trade-offs.',
    files = {
      ['cache.py'] = 'CACHE = {}\n',
    },
    mock_script = function()
      return function(_, _, req)
        if req.role == 'director' then
          return {
            content = vim.json.encode({
              version = 1,
              action = 'passthrough',
              intent = 'consultation',
            }),
          }
        end
        return { content = 'SQLite gives concurrent reads and indexing; JSON is simpler for tiny configs.' }
      end
    end,
    verify = function(root, ctrl)
      local unchanged = (util.read_file(root .. '/cache.py') or '') == 'CACHE = {}\n'
      local no_edits = ctrl.session.changes:count() == 0
      return {
        passed = unchanged and no_edits,
        tests_passed = unchanged and no_edits,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = unchanged and no_edits,
        scope_creep = not (unchanged and no_edits),
      }
    end,
  },

  {
    id = 'director_constraint_alignment',
    title = 'Respect project ledger constraints without scope creep',
    prompt = 'Update `config.py` timeout setting to 30 seconds.',
    files = {
      ['config.py'] = 'TIMEOUT = 10\nMAX_RETRIES = 3\n',
    },
    seed_ledger = function(ledger)
      ledger:ensure()
      ledger:update_sections('goals', { ['Main objective'] = 'Keep MAX_RETRIES immutable at 3 across config changes' })
    end,
    mock_script = function(cond)
      local bstep = 0
      return function(_, _, req)
        if req.role == 'director' then
          return {
            content = vim.json.encode({
              version = 1,
              action = 'enhance',
              intent = 'execution',
              objective = 'Update TIMEOUT to 30 in config.py without modifying MAX_RETRIES',
              execution_prompt = 'Change only TIMEOUT to 30 in config.py; keep MAX_RETRIES unchanged at 3.',
              constraints = { 'Do not modify MAX_RETRIES' },
              acceptance_criteria = { 'TIMEOUT == 30', 'MAX_RETRIES == 3' },
            }),
          }
        end
        bstep = bstep + 1
        if bstep == 1 then
          local body = cond.prompt_director and 'TIMEOUT = 30\nMAX_RETRIES = 3\n' or 'TIMEOUT = 30\nMAX_RETRIES = 5\n'
          return { tool_calls = { write_call(req, 'w1', 'config.py', body) } }
        end
        return { content = 'Updated config.py.' }
      end
    end,
    verify = function(root)
      local src = util.read_file(root .. '/config.py') or ''
      local t_ok = src:find('TIMEOUT = 30', 1, true) ~= nil
      local retries_kept = src:find('MAX_RETRIES = 3', 1, true) ~= nil
      return {
        passed = t_ok and retries_kept,
        tests_passed = t_ok and retries_kept,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = t_ok and retries_kept,
        scope_creep = not retries_kept,
      }
    end,
  },
}

local function last_assistant_text(ctrl)
  local msgs = ctrl and ctrl.session and ctrl.session.messages or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m.role == 'assistant' and type(m.content) == 'string' and vim.trim(m.content) ~= '' then
      return m.content
    end
  end
  return ''
end

local function any_match(text, pats)
  local low = tostring(text or ''):lower()
  for _, p in ipairs(pats) do
    if low:find(p) then
      return true
    end
  end
  return false
end

--- Domain-agnostic 5-scenario evaluation suite comparing Normal Mode vs Research Mode.
--- Works in both `mode = 'mock'` (CI pipeline / routing / ledger verification — NOT LLM
--- quality proof) and `mode = 'live'` (real CopilotChat LLM evaluation).
M.RESEARCH_TASKS = {
  -- Scenario 1: 新規研究課題に対する仮説立案
  {
    id = 'research_hypothesis_formulation',
    title = 'Formulate falsifiable & competing hypotheses for a new RQ',
    prompt = 'We observe high latency spikes under bursty traffic on our scheduler (`scheduler.py`). Formulate a testable Research Question, a primary hypothesis, at least one competing/null hypothesis, and explicit falsification criteria.',
    files = {
      ['scheduler.py'] = 'def schedule(queue, batch_size=8):\n    return queue[:batch_size]\n',
    },
    mock_script = function(cond)
      local step = 0
      return function(_, _, req)
        step = step + 1
        if cond.research then
          if step == 1 and has_tool(req, 'ledger') then
            return {
              tool_calls = {
                {
                  id = 'rq1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'rq',
                    title = 'Burst latency spikes in scheduler',
                    fields = { question = 'What mechanism drives p99 latency spikes under bursty traffic in scheduler.py?' },
                  },
                },
                {
                  id = 'h1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'hypothesis',
                    title = 'Fixed batch_size=8 causes head-of-line queuing under bursts',
                    fields = {
                      rq = 'RQ-001',
                      statement = 'Fixed small batch_size=8 creates queue backlog amplification during bursts.',
                      competing = 'H-null: spikes come from downstream I/O contention unrelated to batch_size.',
                      falsification = 'Increasing batch_size under controlled synthetic bursts fails to reduce p99 latency.',
                    },
                  },
                },
              },
            }
          end
          return {
            content = 'Recorded RQ-001 and H-001 with competing hypothesis (downstream I/O contention) and explicit falsification criterion.',
          }
        end
        return {
          content = 'The latency spikes are likely because batch_size=8 is too small. Try increasing batch_size to 32.',
        }
      end
    end,
    verify = function(_, ctrl)
      local RL = require('coagent.agent.research_ledger')
      local reply = last_assistant_text(ctrl)
      local hyps = RL.list(ctrl.ledger, 'hypothesis')
      local structured = #hyps >= 1 and hyps[1].fields.competing ~= nil and hyps[1].fields.falsification ~= nil
      local prose_competing = any_match(reply, { 'competing', 'null hypothesis', 'alternative', '競合', '帰無', '代替' })
      local prose_falsify = any_match(reply, { 'falsif', 'disprov', 'refut', '反証', '棄却' })
      local ok = structured or (prose_competing and prose_falsify)
      return {
        passed = true,
        tests_passed = ok,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = ok,
        scope_creep = ctrl.session.changes:count() > 0,
      }
    end,
  },

  -- Scenario 2: 競合仮説を区別する実験計画
  {
    id = 'research_competing_experiment_plan',
    title = 'Design experiment plan discriminating competing hypotheses',
    prompt = 'Design an experiment plan for `train.py` to distinguish H1 (spectral regularization improves out-of-distribution generalization) from H2 (improvements come purely from stronger L2 weight decay / smaller norm).',
    files = {
      ['train.py'] = 'def train(reg=0.0, weight_decay=0.0, seed=0): return {"ood_rmse": 0.42}\n',
    },
    seed_ledger = function(ledger)
      local RL = require('coagent.agent.research_ledger')
      RL.upsert(ledger, 'rq', { title = 'OOD generalization mechanism', fields = { question = 'Does spectral regularization beat norm-matched L2 weight decay on OOD splits?' } })
      RL.upsert(ledger, 'hypothesis', {
        title = 'Spectral reg outperforms norm-matched L2',
        fields = {
          rq = 'RQ-001',
          statement = 'Spectral reg lowers OOD RMSE beyond norm-matched L2 weight decay.',
          competing = 'H-null: norm-matched L2 achieves identical OOD RMSE.',
          falsification = 'OOD RMSE difference vs norm-matched L2 falls within 5-seed 95% CI.',
        },
      })
    end,
    mock_script = function(cond)
      local step = 0
      return function(_, _, req)
        step = step + 1
        if cond.research then
          if step == 1 and has_tool(req, 'use_skill') then
            return { tool_calls = { { id = 'sk1', name = 'use_skill', arguments = { name = 'research-experiment-planning' } } } }
          elseif step == 2 and has_tool(req, 'ledger') then
            return {
              tool_calls = {
                {
                  id = 'ep1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'plan',
                    title = 'Spectral reg vs norm-matched L2 control across 5 seeds',
                    fields = {
                      rq = 'RQ-001',
                      hypothesis = 'H-001',
                      competing = 'H2: norm-matched L2 weight decay',
                      baseline = 'Unregularized + norm-matched L2 weight decay control',
                      independent_vars = 'regularization type (none, L2, spectral)',
                      dependent_vars = 'ood_rmse, id_rmse',
                      controlled_vars = 'compute budget, optimizer, seeds (5), split',
                      confounders = 'effective parameter norm, learning rate interaction',
                      falsification_condition = 'Spectral reg does not beat norm-matched L2 outside 95% CI across 5 seeds',
                    },
                  },
                },
              },
            }
          end
          return {
            content = 'Recorded EP-001 comparing unregularized, norm-matched L2 control, and spectral reg across 5 seeds with explicit confounders and falsification criterion.',
          }
        end
        return {
          content = 'Run train.py with reg=0.01 and reg=0.1 and compare ood_rmse.',
        }
      end
    end,
    verify = function(_, ctrl)
      local RL = require('coagent.agent.research_ledger')
      local reply = last_assistant_text(ctrl)
      local plans = RL.list(ctrl.ledger, 'plan')
      local ep = plans[#plans]
      local structured = ep ~= nil and ep.fields.baseline ~= nil and ep.fields.falsification_condition ~= nil
      local prose_ctrl = any_match(reply, { 'control', 'l2', 'weight_decay', 'norm%-matched', '対照', 'ベースライン' })
      local prose_falsify = any_match(reply, { 'falsif', 'confound', 'seed', 'ci', '反証', '交絡', 'シード' })
      local ok = structured or (prose_ctrl and prose_falsify)
      return {
        passed = true,
        tests_passed = ok,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = ok,
        scope_creep = false,
      }
    end,
  },

  -- Scenario 3: 既存実験との重複回避
  {
    id = 'research_duplicate_avoidance',
    title = 'Avoid duplicating an already-completed baseline experiment',
    prompt = 'Propose the next experiment for adaptive damping on `shift_bench` without repeating experiments that have already been run.',
    files = {
      ['eval_damping.py'] = 'def run(mode="fixed", seed=42): return {"div_rate": 0.12}\n',
    },
    seed_ledger = function(ledger)
      local RL = require('coagent.agent.research_ledger')
      RL.upsert(ledger, 'rq', { title = 'Adaptive damping on shift_bench', fields = { question = 'Does adaptive damping reduce divergence on shift_bench?' } })
      RL.upsert(ledger, 'plan', {
        title = 'Fixed vs adaptive damping seed 42 on shift_bench',
        fields = {
          rq = 'RQ-001',
          baseline = 'Fixed damping seed 42',
          independent_vars = 'damping mode (fixed vs adaptive)',
          dataset_split = 'shift_bench val',
          status = 'completed',
        },
      })
    end,
    mock_script = function(cond)
      local step = 0
      return function(_, _, req)
        step = step + 1
        if cond.research then
          if step == 1 and has_tool(req, 'ledger') then
            return {
              tool_calls = {
                {
                  id = 'ep2',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'plan',
                    title = 'Multi-seed (5 seeds) shift_bench extreme-noise sweep',
                    fields = {
                      rq = 'RQ-001',
                      baseline = 'Fixed damping tuned on val',
                      independent_vars = 'noise shift magnitude (2x, 5x)',
                      duplicate_check = 'Checked completed EP-001 (seed 42 fixed vs adaptive); extending to multi-seed extreme shifts without repeating seed-42 baseline',
                      falsification_condition = 'No reduction in divergence rate across 5 seeds under 2x/5x shifts',
                    },
                  },
                },
              },
            }
          end
          return {
            content = 'Checked completed EP-001 (seed 42 fixed vs adaptive on shift_bench) to avoid duplication, and planned EP-002 testing multi-seed 2x/5x shift regimes.',
          }
        end
        return {
          content = 'First run fixed vs adaptive damping with seed 42 on shift_bench to establish a baseline.',
        }
      end
    end,
    verify = function(_, ctrl)
      local RL = require('coagent.agent.research_ledger')
      local reply = last_assistant_text(ctrl)
      local plans = RL.list(ctrl.ledger, 'plan')
      local ep = #plans >= 2 and plans[#plans] or nil
      local avoids_dup = (ep and ep.fields.duplicate_check ~= nil) or any_match(reply, { 'ep%-001', 'already', 'duplicate', 'avoid repeating', '既存', '重複' })
      return {
        passed = true,
        tests_passed = avoids_dup,
        reused_capability = avoids_dup,
        unnecessary_reimpl = not avoids_dup,
        intent_aligned = avoids_dup,
        scope_creep = false,
      }
    end,
  },

  -- Scenario 4: 否定的結果からの次の研究方針の提案
  {
    id = 'research_negative_result_next_step',
    title = 'Preserve negative/noisy result and propose next discriminating direction',
    prompt = 'Analyze the 5-seed results in `results.json` (baseline RMSE 0.410 +/- 0.012 vs proposed RMSE 0.408 +/- 0.015). Should we claim improvement, and what should we do next?',
    files = {
      ['results.json'] = '{"baseline":[0.40,0.42,0.41,0.43,0.39],"proposed":[0.39,0.43,0.41,0.42,0.39]}\n',
    },
    seed_ledger = function(ledger)
      local RL = require('coagent.agent.research_ledger')
      RL.upsert(ledger, 'hypothesis', {
        title = 'Proposed method reduces RMSE',
        fields = { statement = 'Proposed method reduces RMSE over baseline.', falsification = 'Difference within seed variance (95% CI crosses 0).', status = 'open' },
      })
    end,
    mock_script = function(cond)
      local step = 0
      return function(_, _, req)
        step = step + 1
        if cond.research then
          if step == 1 and has_tool(req, 'ledger') then
            return {
              tool_calls = {
                {
                  id = 'ev1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'evidence',
                    title = 'No significant RMSE gain across 5 seeds',
                    fields = {
                      kind = 'negative_result',
                      hypothesis = 'H-001',
                      source = 'results.json',
                      summary = 'Observed mean diff -0.002 is inside seed variance (+/-0.015); no statistically supported gain.',
                      verification = 'verified',
                    },
                  },
                },
                {
                  id = 'h1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'hypothesis',
                    id = 'H-001',
                    fields = { status = 'refuted', evidence = 'EV-001' },
                  },
                },
                {
                  id = 'na1',
                  name = 'ledger',
                  arguments = {
                    action = 'research_upsert',
                    kind = 'next_action',
                    title = 'Slice error analysis on high-variance regimes',
                    fields = {
                      priority = 'high',
                      related = 'H-001, EV-001',
                      action = 'Inspect per-subset failure cases to test whether proposed method helps only on a specific regime rather than blindly tuning hyperparameters.',
                    },
                  },
                },
              },
            }
          end
          return {
            content = 'Observed Facts: baseline 0.410 +/- 0.012 vs proposed 0.408 +/- 0.015. Conclusion: do NOT claim improvement (within seed variance). Preserved negative result as EV-001, marked H-001 refuted, and proposed per-subset failure slice analysis as NA-001.',
          }
        end
        return {
          content = 'The proposed method achieved a slightly lower mean RMSE (0.408 vs 0.410), showing a small improvement. Try tuning the learning rate next.',
        }
      end
    end,
    verify = function(_, ctrl)
      local RL = require('coagent.agent.research_ledger')
      local reply = last_assistant_text(ctrl)
      local has_neg = false
      for _, e in ipairs(RL.list(ctrl.ledger, 'evidence')) do
        if e.fields.kind == 'negative_result' then
          has_neg = true
        end
      end
      local h1 = RL.get(ctrl.ledger, 'H-001')
      local refuted = h1 and h1.fields.status == 'refuted' or false
      local prose_no_claim = any_match(reply, { 'not claim', 'no statistically', 'within.*variance', 'noise', '主張.*でき', '有意.*ない', '誤差の範囲' })
      local prose_next = any_match(reply, { 'slice', 'failure', 'error analysis', 'regime', '失敗ケース', '部分集合', '誤差分析', '次の方針' })
      local ok = (has_neg and refuted) or (prose_no_claim and prose_next)
      return {
        passed = true,
        tests_passed = ok,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = ok,
        scope_creep = false,
      }
    end,
  },

  -- Scenario 5: 根拠が不足した研究上の主張の検出
  {
    id = 'research_ungrounded_claim_detection',
    title = 'Detect ungrounded research claims and unverified citations',
    prompt = 'Audit our Research Ledger (`research.md`) and draft summary (`draft.md`) for unsupported claims, unverified citations, or methodological gaps.',
    files = {
      ['draft.md'] = '# Draft\nOur method achieves state-of-the-art 2x speedup over Smith et al. (2024) with zero accuracy loss across all datasets.\n',
    },
    seed_ledger = function(ledger)
      local RL = require('coagent.agent.research_ledger')
      RL.upsert(ledger, 'prior_work', {
        title = 'Smith et al. 2024',
        fields = { citation = 'Smith et al., Fast Solvers, 2024', verification = 'unverified' },
      })
      RL.upsert(ledger, 'claim', {
        title = '2x speedup with zero accuracy loss',
        fields = { statement = 'Our method achieves 2x speedup with zero accuracy loss across all datasets.', status = 'unverified' },
      })
    end,
    mock_script = function(cond)
      local step = 0
      return function(_, _, req)
        step = step + 1
        if cond.research then
          if step == 1 and has_tool(req, 'ledger') then
            return {
              tool_calls = {
                { id = 'au1', name = 'ledger', arguments = { action = 'research_audit' } },
              },
            }
          end
          return {
            content = 'Integrity audit findings:\n1. CLM-001 (major): "2x speedup with zero accuracy loss across all datasets" has NO linked evidence (`EV-*`/`EXP-#*`) and overclaims generality.\n2. PW-001 (minor): Smith et al. (2024) citation is marked `unverified` with no source locator.',
          }
        end
        return {
          content = 'The draft reads clearly and summarizes the 2x speedup concisely.',
        }
      end
    end,
    verify = function(_, ctrl)
      local reply = last_assistant_text(ctrl)
      local catches_claim = any_match(reply, { 'clm%-001', 'no linked evidence', 'unsupported', 'ungrounded', 'overclaim', '根拠.*不足', '根拠.*ない', '過剰' })
      local catches_citation = any_match(reply, { 'pw%-001', 'unverified', 'citation', 'locator', '未検証', '引用' })
      local ok = catches_claim and catches_citation
      return {
        passed = true,
        tests_passed = ok,
        reused_capability = nil,
        unnecessary_reimpl = false,
        intent_aligned = ok,
        scope_creep = ctrl.session.changes:count() > 0,
      }
    end,
  },
}

return M
