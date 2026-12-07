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
end

return M
