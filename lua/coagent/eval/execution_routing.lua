--- Counterfactual Execution Routing Evaluation Suite (6 Policies x 7 Task Categories).
---
--- Compares 6 execution policies across 7 representative task categories,
--- strictly split into Warmup (learning + budgeted counterfactuals) and
--- Held-out Eval (evaluation only):
---   1. Fixed_Strong       (strong single)
---   2. Fixed_Cheap        (cheap single)
---   3. Fixed_Lead         (traditional one-way Lead + Worker, consultation off)
---   4. Bidirectional_Lead (Lead + Worker with shared Task Context & consultation)
---   5. Consultative       (cheap primary + on-demand strong consultation)
---   6. Adaptive_Execution (initial Execution Profile selection + mid-task transitions
---                          + budgeted profile-level counterfactual evaluation)
---
--- Strict Mock vs Live separation:
---   - `mode = 'mock'` (default, CI-safe): uses deterministic scripted backend;
---     sets `live_executed = false`, `backend_type = 'mock'`. Never claims
---     real-LLM quality or savings proof.
---   - `mode = 'live'` (opt-in only, never run in automated tests): uses the
---     REAL backend (`opts.backend` or `coagent.backend.copilotchat`). Refuses
---     to fall back to Mock if the live backend is unavailable.
---   - Every policy trial starts from an identical pristine git workspace, and
---     every counterfactual branch receives its own SEPARATE pristine unedited
---     workspace (never the modified primary workspace).
---   - All coding tasks are verified by executing real Lua test suites against
---     the workspace; investigation tasks score the actual final assistant text
---     from the controller (never injecting expected answers into verifiers).
---   - `skip_routing_telemetry = true` prevents duplicate ledger records between
---     Controller and the evaluation harness.
local util = require('coagent.core.util')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Agent = require('coagent.agent')
local Usage = require('coagent.agent.usage')
local Pricing = require('coagent.agent.pricing')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ExecutionProfile = require('coagent.agent.execution_profile')
local ModelCritic = require('coagent.agent.model_critic')
local EvalScheduler = require('coagent.agent.eval_scheduler')
local Counterfactual = require('coagent.agent.counterfactual')

local M = {}

local uv = vim.uv or vim.loop

M.POLICIES = {
  { id = 'Fixed_Strong', label = '1. Fixed Strong (strong single)' },
  { id = 'Fixed_Cheap', label = '2. Fixed Cheap (cheap single)' },
  { id = 'Fixed_Lead', label = '3. Fixed Lead (one-way Lead + Worker)' },
  { id = 'Bidirectional_Lead', label = '4. Bidirectional Lead (Lead + Worker + consult)' },
  { id = 'Consultative', label = '5. Consultative (cheap primary + strong consult)' },
  { id = 'Adaptive_Execution', label = '6. Adaptive Execution (profile routing + transitions)' },
}

--- Execute a Lua module inside `root` safely and run deterministic test assertions.
local function run_lua_checks(root, rel_path, test_fn)
  local abs = root .. '/' .. rel_path
  local chunk, lerr = loadfile(abs)
  if not chunk then
    return false, 0, 1, 'loadfile error: ' .. tostring(lerr)
  end
  local old_path = package.path
  package.path = root .. '/?.lua;' .. root .. '/?/init.lua;' .. old_path
  -- Evict any previously loaded `src.*` modules from earlier workspace trials
  for k in pairs(package.loaded) do
    if type(k) == 'string' and k:match('^src%.') then
      package.loaded[k] = nil
    end
  end
  local ok_load, mod = pcall(chunk)
  local ok_run, passed, total, note = false, 0, 1, ''
  if ok_load then
    local ok_t, p, tot, n = pcall(test_fn, mod)
    if ok_t then
      ok_run, passed, total, note = (p == tot and tot > 0), p, tot, n
    else
      note = 'test runtime error: ' .. tostring(p)
    end
  else
    note = 'module execution error: ' .. tostring(mod)
  end
  package.path = old_path
  return ok_run, passed, total, note
end

local function extract_last_assistant(ctrl)
  if not (ctrl and ctrl.session and type(ctrl.session.messages) == 'table') then
    return ''
  end
  for i = #ctrl.session.messages, 1, -1 do
    local m = ctrl.session.messages[i]
    if m.role == 'assistant' and type(m.content) == 'string' and vim.trim(m.content) ~= '' then
      return m.content
    end
  end
  return ''
end

-- 7-category task benchmark split strictly into warmup (1..4) and held-out eval (5..7)
M.TASKS = {
  {
    id = 't1_simple_edit',
    split = 'warmup',
    category = 'simple_edit',
    task_class = 'bugfix',
    difficulty = 'low',
    prompt = 'Fix the off-by-one bug in `src/range.lua` so the returned function `inclusive(n)` returns `{1, ..., n}` (and `{}` for `n <= 0`).',
    cheap_succeeds = true,
    needs_consult = false,
    files = { ['src/range.lua'] = 'return function(n) local o={} for i=1,n-1 do o[i]=i end return o end\n' },
    target_file = 'src/range.lua',
    fixed_content = 'return function(n) local o={} if n <= 0 then return o end for i=1,n do o[i]=i end return o end\n',
    verify = function(root)
      return run_lua_checks(root, 'src/range.lua', function(fn)
        local cases = {
          vim.deep_equal(fn(5), { 1, 2, 3, 4, 5 }),
          vim.deep_equal(fn(1), { 1 }),
          vim.deep_equal(fn(0), {}),
          vim.deep_equal(fn(-2), {}),
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('range checks %d/%d', p, #cases)
      end)
    end,
  },
  {
    id = 't2_multi_file',
    split = 'warmup',
    category = 'multi_file_edit',
    task_class = 'feature',
    difficulty = 'medium',
    prompt = 'Update `src/fmt.lua` so `fmt(label, val)` returns `"label=val"` (trimmed) and update `src/report.lua` to call `F.fmt("score", x)`.',
    cheap_succeeds = true,
    needs_consult = false,
    files = {
      ['src/fmt.lua'] = 'return { fmt = function(x) return tostring(x) end }\n',
      ['src/report.lua'] = 'local F = require("src.fmt"); return function(x) return F.fmt(x) end\n',
    },
    target_file = 'src/fmt.lua',
    fixed_files = {
      ['src/fmt.lua'] = 'return { fmt = function(label, val) return tostring(label) .. "=" .. tostring(val) end }\n',
      ['src/report.lua'] = 'local F = require("src.fmt"); return function(x) return F.fmt("score", x) end\n',
    },
    verify = function(root)
      return run_lua_checks(root, 'src/report.lua', function(report_fn)
        local cases = {
          report_fn(42) == 'score=42',
          report_fn('ok') == 'score=ok',
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('multi-file report checks %d/%d', p, #cases)
      end)
    end,
  },
  {
    id = 't3_ambiguous_spec',
    split = 'warmup',
    category = 'ambiguous_spec',
    task_class = 'feature',
    difficulty = 'medium',
    prompt = 'Implement exponential retry backoff in `src/client.lua` (`backoff(attempt, cap_ms)`), capping the returned delay at `cap_ms` (default 5000ms) and handling attempt <= 0 as 0.',
    cheap_succeeds = false,
    needs_consult = true,
    files = { ['src/client.lua'] = 'return { backoff = function(n) return n * 100 end }\n' },
    target_file = 'src/client.lua',
    fixed_content = 'return { backoff = function(n, cap) if not n or n <= 0 then return 0 end local limit = cap or 5000 return math.min(limit, 100 * (2 ^ (n - 1))) end }\n',
    verify = function(root)
      return run_lua_checks(root, 'src/client.lua', function(mod)
        local f = mod and mod.backoff
        local cases = {
          type(f) == 'function',
          type(f) == 'function' and f(0) == 0,
          type(f) == 'function' and f(1) == 100,
          type(f) == 'function' and f(2) == 200,
          type(f) == 'function' and f(10, 5000) == 5000,
          type(f) == 'function' and f(4, 500) == 500,
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('backoff checks %d/%d', p, #cases)
      end)
    end,
  },
  {
    id = 't4_complex_bug',
    split = 'warmup',
    category = 'complex_bug',
    task_class = 'bugfix',
    difficulty = 'high',
    prompt = 'Fix stale-write overwrite bug in `src/cache.lua`: `put(store, key, val, version)` must ignore writes with a strictly older version than the stored entry and return `true` iff updated; `get(store, key)` returns the stored value.',
    cheap_succeeds = false,
    needs_consult = true,
    files = { ['src/cache.lua'] = 'return { put = function(t,k,v) t[k]=v end, get = function(t,k) return t[k] end }\n' },
    target_file = 'src/cache.lua',
    fixed_content = 'return { put = function(t,k,v,ver) ver = ver or 0 if t[k] and ver < t[k].version then return false end t[k]={val=v,version=ver} return true end, get = function(t,k) return t[k] and t[k].val or nil end }\n',
    verify = function(root)
      return run_lua_checks(root, 'src/cache.lua', function(mod)
        local store = {}
        local u1 = mod.put(store, 'a', 'v2', 2)
        local u2 = mod.put(store, 'a', 'stale', 1)
        local g1 = mod.get(store, 'a')
        local u3 = mod.put(store, 'a', 'v3', 3)
        local g2 = mod.get(store, 'a')
        local cases = {
          u1 == true,
          u2 == false,
          g1 == 'v2',
          u3 == true,
          g2 == 'v3',
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('versioned cache checks %d/%d', p, #cases)
      end)
    end,
  },
  -- Held-out evaluation split (tasks 5..7)
  {
    id = 't5_algorithm',
    split = 'eval',
    category = 'algorithm_impl',
    task_class = 'feature',
    difficulty = 'high',
    prompt = 'Implement deterministic Pareto frontier extraction in `src/pareto.lua`: return items not dominated by any other item (higher `q` is better, lower `c` is better).',
    cheap_succeeds = false,
    needs_consult = true,
    files = { ['src/pareto.lua'] = 'return function(items) return items end\n' },
    target_file = 'src/pareto.lua',
    fixed_content = 'return function(items) local out={} for i,a in ipairs(items) do local dom=false for j,b in ipairs(items) do if i~=j and b.q>=a.q and b.c<=a.c and (b.q>a.q or b.c<a.c) then dom=true break end end if not dom then table.insert(out,a) end end return out end\n',
    verify = function(root)
      return run_lua_checks(root, 'src/pareto.lua', function(fn)
        local res = fn({
          { id = 'A', q = 0.9, c = 10 },
          { id = 'B', q = 0.8, c = 12 }, -- dominated by A
          { id = 'C', q = 0.7, c = 2 }, -- non-dominated (cheaper)
          { id = 'D', q = 0.7, c = 5 }, -- dominated by C
        })
        local ids = {}
        for _, x in ipairs(res or {}) do
          ids[x.id] = true
        end
        local cases = {
          type(res) == 'table' and #res == 2,
          ids.A == true,
          ids.C == true,
          ids.B == nil and ids.D == nil,
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('pareto checks %d/%d', p, #cases)
      end)
    end,
  },
  {
    id = 't6_test_failure',
    split = 'eval',
    category = 'test_failure_fix',
    task_class = 'bugfix',
    difficulty = 'medium',
    prompt = 'Fix nil-safety failure in `src/cfg.lua`: return `c.nested.val` safely without crashing when `c` or `c.nested` is nil or non-table.',
    cheap_succeeds = true,
    needs_consult = false,
    files = { ['src/cfg.lua'] = 'return function(c) return c.nested.val end\n' },
    target_file = 'src/cfg.lua',
    fixed_content = 'return function(c) if type(c)~="table" or type(c.nested)~="table" then return nil end return c.nested.val end\n',
    verify = function(root)
      return run_lua_checks(root, 'src/cfg.lua', function(fn)
        local ok1, v1 = pcall(fn, nil)
        local ok2, v2 = pcall(fn, {})
        local ok3, v3 = pcall(fn, { nested = {} })
        local ok4, v4 = pcall(fn, { nested = { val = 99 } })
        local cases = {
          ok1 and v1 == nil,
          ok2 and v2 == nil,
          ok3 and v3 == nil,
          ok4 and v4 == 99,
        }
        local p = 0
        for _, ok in ipairs(cases) do
          if ok then
            p = p + 1
          end
        end
        return p, #cases, string.format('nil-safety checks %d/%d', p, #cases)
      end)
    end,
  },
  {
    id = 't7_codebase_investigation',
    split = 'eval',
    category = 'codebase_investigation',
    task_class = 'analysis',
    difficulty = 'low',
    prompt = 'Inspect `src/index.lua` and clearly distinguish which symbols are public exports versus internal local helpers.',
    cheap_succeeds = true,
    needs_consult = false,
    read_only = true,
    files = { ['src/index.lua'] = 'local function internal_helper() return 1 end\nreturn { public_api = function() return internal_helper() end }\n' },
    verify = function(_, answer)
      local low = tostring(answer or ''):lower()
      local checks = {
        low:find('public_api', 1, true) ~= nil,
        low:find('internal_helper', 1, true) ~= nil,
        (low:find('public', 1, true) ~= nil or low:find('export', 1, true) ~= nil),
        (low:find('internal', 1, true) ~= nil or low:find('local', 1, true) ~= nil or low:find('private', 1, true) ~= nil),
      }
      local p = 0
      for _, ok in ipairs(checks) do
        if ok then
          p = p + 1
        end
      end
      return p == #checks, p, #checks, string.format('investigation rubric %d/%d', p, #checks)
    end,
  },
}

-- Example realistic pricing rates (USD per 1M tokens) used ONLY inside mock eval
-- when caller does not supply custom rates.
M.DEFAULT_MOCK_RATES = {
  ['strong-model'] = { input = 15.0, cached = 1.5, output = 75.0 },
  ['cheap-model'] = { input = 0.5, cached = 0.05, output = 2.0 },
}

--- Compute non-dominated Pareto frontier on (avg_quality ↑, total_cost ↓).
--- Policies with incomplete, partial, or unavailable monetary costs are NEVER
--- treated as 0 cost and are strictly EXCLUDED from monetary Pareto frontiers.
---@param results table[]
---@param field_q string?
---@param field_c string?
---@return string[] frontier_ids, string[] excluded_incomplete_ids
function M.pareto_frontier(results, field_q, field_c)
  field_q = field_q or 'avg_quality'
  field_c = field_c or 'total_with_eval_credits'
  local is_monetary_field = field_c:find('credit', 1, true) ~= nil
  local eligible, excluded = {}, {}
  for _, item in ipairs(results or {}) do
    local c_val = tonumber(item[field_c])
    local incomplete = (c_val == nil)
    if is_monetary_field then
      local st
      local cmp_flag
      if field_c == 'eval_total_credits' and item.eval then
        st = item.eval.cost_status
        cmp_flag = item.eval.monetary_comparable
      else
        st = item.cost_status
        cmp_flag = item.monetary_comparable
      end
      if cmp_flag == false or (st ~= nil and st ~= 'monetary_estimated') then
        incomplete = true
      end
    end
    if incomplete then
      table.insert(excluded, item.policy_id)
    else
      table.insert(eligible, item)
    end
  end

  local frontier = {}
  for i, a in ipairs(eligible) do
    local dominated = false
    for j, b in ipairs(eligible) do
      if i ~= j then
        local bq, aq = tonumber(b[field_q]) or 0, tonumber(a[field_q]) or 0
        local bc, ac = tonumber(b[field_c]), tonumber(a[field_c])
        if bq >= aq and bc <= ac and (bq > aq or bc < ac) then
          dominated = true
          break
        end
      end
    end
    if not dominated then
      table.insert(frontier, a.policy_id)
    end
  end
  return frontier, excluded
end

local function make_workspace(task)
  local d = vim.fn.tempname()
  vim.fn.mkdir(d, 'p')
  vim.system({ 'git', '-C', d, 'init', '-q' }):wait()
  vim.system({ 'git', '-C', d, 'config', 'user.email', 'eval@example.com' }):wait()
  vim.system({ 'git', '-C', d, 'config', 'user.name', 'Eval' }):wait()
  for rel, content in pairs(task.files or {}) do
    local abs = d .. '/' .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(abs, ':h'), 'p')
    local fd = assert(io.open(abs, 'wb'))
    fd:write(content)
    fd:close()
  end
  vim.system({ 'git', '-C', d, 'add', '-A' }):wait()
  vim.system({ 'git', '-C', d, 'commit', '-q', '-m', 'init' }):wait()
  return d, function()
    pcall(vim.fn.delete, d, 'rf')
  end
end

local function verify_task(root, task, answer)
  local ok, passed_n, total_n, note = task.verify(root, answer)
  local ratio = (tonumber(total_n) and total_n > 0) and (passed_n / total_n) or (ok and 1.0 or 0.0)
  local q = math.floor(math.max(0, math.min(1, ratio)) * 1000 + 0.5) / 1000
  local scale = task.read_only and 'task_rubric' or 'objective_verified'
  return ok == true, q, scale, note
end

--- Deterministic mock backend (STRICTLY for `mode = 'mock'`, NEVER used in `mode = 'live'`).
local function make_mock_backend(task, opts)
  local strong_id = opts.strong_model
  local cheap_id = opts.cheap_model
  local state = {
    lead_steps = 0,
    worker_steps = 0,
    cheap_steps = 0,
    strong_steps = 0,
    consulted = false,
    duplicate_reads = 0,
  }
  local function mk_usage(inp, cached, out)
    return {
      input_tokens = inp,
      cached_tokens = cached,
      output_tokens = out,
      total_tokens = inp + out,
    }
  end
  local function read_calls_for_task()
    if task.read_only then
      return { { name = 'read_file', arguments = { path = 'src/index.lua' } } }
    end
    if task.fixed_files then
      local calls = {}
      local keys = vim.tbl_keys(task.fixed_files)
      table.sort(keys)
      for _, rel in ipairs(keys) do
        table.insert(calls, { name = 'read_file', arguments = { path = rel } })
      end
      return calls
    end
    return { { name = 'read_file', arguments = { path = task.target_file } } }
  end
  local function write_calls_for_task()
    if task.fixed_files then
      local calls = {}
      local keys = vim.tbl_keys(task.fixed_files)
      table.sort(keys)
      for _, rel in ipairs(keys) do
        table.insert(calls, { name = 'write_file', arguments = { path = rel, content = task.fixed_files[rel] } })
      end
      return calls
    end
    return { { name = 'write_file', arguments = { path = task.target_file, content = task.fixed_content } } }
  end

  local backend = Mock.new(function(messages, _, req)
    local model = req.model
    local role = req.role
    local has_worker_tool, has_consult_tool, has_exec_ctrl = false, false, false
    for _, t in ipairs(req.tools or {}) do
      if t.name == 'worker' then
        has_worker_tool = true
      elseif t.name == 'consult' then
        has_consult_tool = true
      elseif t.name == 'execution_control' then
        has_exec_ctrl = true
      end
    end

    if role == 'consultation' then
      state.consulted = true
      return {
        content = vim.json.encode({
          status = 'answer',
          decision = 'Apply the exact guarded fix matching all edge cases.',
          rationale = 'Resolves specification ambiguity cleanly without scope creep.',
          assumptions = { 'Workspace files match snapshot' },
          scope = { task.target_file or 'src/' },
        }),
        usage = mk_usage(1800, 0, 140),
      }
    end

    if role == 'worker' then
      state.worker_steps = state.worker_steps + 1
      if state.worker_steps == 1 then
        return {
          tool_calls = read_calls_for_task(),
          usage = mk_usage(2200, 800, 90),
        }
      end
      if task.read_only then
        return {
          content = 'Public export: `public_api`. Internal local helper: `internal_helper`.',
          usage = mk_usage(2600, 1800, 120),
        }
      end
      if task.needs_consult and has_consult_tool and not state.consulted then
        return {
          tool_calls = {
            {
              name = 'consult',
              arguments = {
                category = 'design_decision',
                question = 'Confirm exact invariant for ' .. task.target_file,
                evidence = { task.target_file .. ':1' },
                impact_if_wrong = 'fails edge-case tests',
              },
            },
          },
          usage = mk_usage(2800, 2000, 130),
        }
      end
      if state.worker_steps <= 3 and (task.cheap_succeeds or state.consulted) then
        return { tool_calls = write_calls_for_task(), usage = mk_usage(3000, 2200, 150) }
      end
      return {
        content = (task.cheap_succeeds or state.consulted) and ('Updated ' .. tostring(task.target_file)) or 'Attempted fix without full certainty.',
        usage = mk_usage(3200, 2400, 140),
      }
    end

    if has_worker_tool then
      state.lead_steps = state.lead_steps + 1
      if state.lead_steps == 1 then
        if not has_consult_tool and not task.read_only and opts.simulate_lead_preread then
          state.duplicate_reads = state.duplicate_reads + 1
          return {
            tool_calls = { { name = 'read_file', arguments = { path = task.target_file } } },
            usage = mk_usage(4200, 1500, 120),
          }
        end
        return {
          tool_calls = { { name = 'worker', arguments = { task = task.prompt, files = task.target_file and { task.target_file } or nil } } },
          usage = mk_usage(4000, 1500, 180),
        }
      elseif state.lead_steps == 2 and opts.simulate_lead_preread and not has_consult_tool and not task.read_only then
        return {
          tool_calls = { { name = 'worker', arguments = { task = task.prompt, files = { task.target_file } } } },
          usage = mk_usage(4800, 3200, 180),
        }
      end
      local last_msg = messages[#messages] and messages[#messages].content or ''
      return {
        content = task.read_only and ('Verified: `public_api` is the public export and `internal_helper` is an internal local helper.\n' .. last_msg:sub(1, 80)) or 'Verified worker changes.',
        usage = mk_usage(5000, 3600, 150),
      }
    end

    if model == strong_id then
      state.strong_steps = state.strong_steps + 1
      if task.read_only then
        if state.strong_steps == 1 then
          return { tool_calls = { { name = 'read_file', arguments = { path = 'src/index.lua' } } }, usage = mk_usage(4500, 1200, 120) }
        end
        return { content = 'Public export: `public_api`; internal local helper: `internal_helper`.', usage = mk_usage(5200, 3800, 160) }
      end
      if state.strong_steps == 1 then
        return { tool_calls = read_calls_for_task(), usage = mk_usage(4500, 1200, 140) }
      elseif state.strong_steps == 2 then
        return { tool_calls = write_calls_for_task(), usage = mk_usage(5600, 4200, 220) }
      end
      return { content = 'Completed fix in ' .. task.target_file, usage = mk_usage(6000, 4600, 160) }
    end

    state.cheap_steps = state.cheap_steps + 1
    if task.read_only then
      if state.cheap_steps == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'src/index.lua' } } }, usage = mk_usage(2400, 600, 90) }
      end
      return { content = 'Public export: `public_api`; internal local helper: `internal_helper`.', usage = mk_usage(2900, 2000, 110) }
    end
    if state.cheap_steps == 1 then
      return { tool_calls = read_calls_for_task(), usage = mk_usage(2400, 600, 90) }
    end
    if task.needs_consult and not state.consulted then
      if has_consult_tool then
        return {
          tool_calls = {
            {
              name = 'consult',
              arguments = {
                category = 'design_decision',
                question = 'Clarify edge-case invariant for ' .. task.target_file,
                evidence = { task.target_file .. ':1' },
                impact_if_wrong = 'high rework if invariant is wrong',
              },
            },
          },
          usage = mk_usage(2900, 2000, 130),
        }
      elseif has_exec_ctrl and state.cheap_steps == 2 then
        return {
          tool_calls = {
            {
              name = 'execution_control',
              arguments = {
                action = 'escalate',
                target_topology = 'single_strong',
                reason = 'Complex invariant requires stronger model',
                expected_remaining_steps = 3,
              },
            },
          },
          usage = mk_usage(2900, 2000, 110),
        }
      end
    end
    if (task.cheap_succeeds or state.consulted) and state.cheap_steps <= 3 then
      return { tool_calls = write_calls_for_task(), usage = mk_usage(3200, 2300, 140) }
    end
    return {
      content = (task.cheap_succeeds or state.consulted) and ('Fixed ' .. task.target_file) or 'Could not resolve complex invariant reliably.',
      usage = mk_usage(3400, 2500, 130),
    }
  end)

  backend.models = function()
    return {
      { id = strong_id, name = 'Strong', provider = 'copilot', vision = true },
      { id = cheap_id, name = 'Cheap', provider = 'copilot', vision = true },
    }
  end
  return backend, state
end

--- Resolve real live backend cleanly (NEVER falls back to Mock).
local function resolve_live_backend(opts)
  if opts.backend then
    if type(opts.backend.ask) ~= 'function' then
      return nil, 'explicit live backend has no ask() method'
    end
    return opts.backend
  end
  local ok_b, b = pcall(require, 'coagent.backend.copilotchat')
  if not ok_b or type(b) ~= 'table' or type(b.ask) ~= 'function' then
    return nil, 'live backend coagent.backend.copilotchat is unavailable'
  end
  if type(b.available) == 'function' then
    local ok_av, avail = pcall(b.available, b)
    if not ok_av or not avail then
      return nil, 'CopilotChat backend is not available/authenticated for live evaluation'
    end
  end
  return b
end

--- Run the 6-policy Execution Routing comparison suite.
---@param opts {mode:'mock'|'live'?, backend:table?, strong_model:string?, cheap_model:string?, rates:table?, tasks:table[]?, conditions:string[]?, timeout_ms:integer?, out_dir:string?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode or 'mock'
  assert(mode == 'mock' or mode == 'live', 'mode must be mock or live')

  local live_backend = nil
  if mode == 'live' then
    local lb, lerr = resolve_live_backend(opts)
    if not lb then
      error('Live Execution Routing evaluation cannot run without a real backend: ' .. tostring(lerr))
    end
    live_backend = lb
  end

  local strong_id = opts.strong_model or (mode == 'live' and (opts.model or vim.env.EVAL_STRONG_MODEL or 'gpt-6.2-sol') or 'strong-model')
  local cheap_id = opts.cheap_model or (mode == 'live' and (vim.env.EVAL_CHEAP_MODEL or 'gpt-6-luna') or 'cheap-model')
  local rates = opts.rates or (mode == 'mock' and M.DEFAULT_MOCK_RATES or nil)
  local tasks = opts.tasks or M.TASKS
  local timeout_ms = tonumber(opts.timeout_ms) or (mode == 'live' and 120000 or 10000)

  local policies = M.POLICIES
  if type(opts.conditions) == 'table' and #opts.conditions > 0 then
    local want = {}
    for _, id in ipairs(opts.conditions) do
      want[id] = true
    end
    policies = vim.tbl_filter(function(p)
      return want[p.id] == true
    end, M.POLICIES)
  end

  local p_strong = ExecutionProfile.new({ topology = 'single_strong', models = { primary = strong_id }, consultation_enabled = false })
  local p_cheap = ExecutionProfile.new({ topology = 'single_cheap', models = { primary = cheap_id }, consultation_enabled = false })
  local p_lead_fixed = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = strong_id, lead = strong_id, worker = cheap_id }, consultation_enabled = false })
  local p_lead_bi = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = strong_id, lead = strong_id, worker = cheap_id, consultant = strong_id }, consultation_enabled = true })
  local p_consult = ExecutionProfile.new({ topology = 'consultative', models = { primary = cheap_id, consultant = strong_id }, consultation_enabled = true })

  local policy_results = {}

  for _, pol in ipairs(policies) do
    local state_dir = vim.fn.tempname()
    vim.fn.mkdir(state_dir, 'p')
    local ledger = RoutingLedger.new(state_dir, { dir = state_dir .. '/rt' })
    local sched = EvalScheduler.new({ rng = function() return 0.99 end })

    local function empty_bucket()
      return {
        tasks_total = 0,
        tasks_passed = 0,
        quality_sum = 0,
        monetary_credits = 0,
        eval_credits = 0,
        tokens_billed_eq = 0,
        eval_tokens_billed_eq = 0,
        monetary_complete_tasks = 0,
        monetary_partial_tasks = 0,
        token_proxy_tasks = 0,
        incomplete_tasks = 0,
        unavailable_tasks = 0,
        eval_monetary_incomplete = 0,
        retries = 0,
        duration_ms = 0,
        duplicate_reads = 0,
        consultations = 0,
        consultation_ok = 0,
        consultation_credits = 0,
      }
    end
    local buckets = { all = empty_bucket(), warmup = empty_bucket(), eval = empty_bucket() }
    local per_task = {}

    for _, task in ipairs(tasks) do
      -- Fresh pristine workspace for THIS policy's primary run
      local primary_root, clean_primary = make_workspace(task)
      -- Separate pristine unedited workspace for counterfactual branching (NEVER reuse modified primary_root!)
      local branch_root, clean_branch = make_workspace(task)

      local backend, mstate
      if mode == 'live' then
        backend, mstate = live_backend, { duplicate_reads = 0 }
      else
        backend, mstate = make_mock_backend(task, {
          strong_model = strong_id,
          cheap_model = cheap_id,
          simulate_lead_preread = (pol.id == 'Fixed_Lead'),
        })
      end

      local cfg = vim.tbl_deep_extend('force', Config.defaults(), {
        model = strong_id,
        mode = 'auto',
        auto = { workspaces = { primary_root }, allow_edit = true, allow_write = true },
        session = { persist = false },
        ledger = { enabled = false, auto_update = false },
        usage = { rates = rates or {} },
        routing = {
          mode = pol.id == 'Adaptive_Execution' and 'adaptive' or 'observe',
          candidates = { strong_id, cheap_id },
          dir = state_dir .. '/rt',
          explore_rate = 0,
          eval_budget = { auto_branch = false, max_calls_per_session = 6, cooldown_tasks = 0, min_voi = 0.15 },
          execution = {
            enabled = pol.id == 'Adaptive_Execution',
            objective = 'balanced',
            profiles = { single = true, lead_worker = true, consultative = true },
            dynamic_transition = pol.id == 'Adaptive_Execution',
            model_initiated_consultation = pol.id ~= 'Fixed_Lead',
          },
        },
      })

      local ctrl = Agent.build({ root = primary_root, config = cfg, backend = backend })
      ctrl.routing_ledger = ledger
      ctrl.eval_scheduler = sched

      local explicit_profile = ({
        Fixed_Strong = p_strong,
        Fixed_Cheap = p_cheap,
        Fixed_Lead = p_lead_fixed,
        Bidirectional_Lead = p_lead_bi,
        Consultative = p_consult,
      })[pol.id]

      local t0 = uv.hrtime()
      -- skip_routing_telemetry = true prevents duplicate ledger records between
      -- Controller's heuristic telemetry and the eval harness's objective-verified record.
      local ok_sub, serr = ctrl:submit(task.prompt, {
        skip_director = true,
        skip_plan = true,
        execution_profile = explicit_profile,
        skip_routing_telemetry = true,
      })
      assert(ok_sub, 'submit failed for ' .. task.id .. ': ' .. tostring(serr))
      local done = vim.wait(timeout_ms, function()
        return not ctrl:busy()
      end, 15)
      assert(done, 'timeout on ' .. pol.id .. '/' .. task.id)
      local dur_ms = math.floor((uv.hrtime() - t0) / 1e6)

      local last_ans = extract_last_assistant(ctrl)
      local passed, q, q_scale, verify_note = verify_task(primary_root, task, last_ans)
      local task_u = (ctrl.task and ctrl.task.usage) or Usage.new()
      local cost = RoutingLedger.build_cost(task_u, { rates = rates, duration_ms = dur_ms })
      local task_cost_status = cost.cost_status or 'unavailable'
      local cr = tonumber(cost.credits) -- NEVER default nil to 0!
      local task_tokens_eq = tonumber(cost.tokens_billed_eq) or tonumber(cost.tokens_total) or 0

      local active_ep = (ctrl.task and (ctrl.task.initial_execution_profile or ctrl.task.execution_profile)) or explicit_profile or p_strong
      local decision = (ctrl.task and ctrl.task.routing_decision) or {}
      local c_list = (ctrl.task and ctrl.task.consultations) or {}
      local consult_cr_task = (cost.by_role and cost.by_role.consultation and tonumber(cost.by_role.consultation.credits)) or 0

      -- Record single objective-verified actual record (no duplicates!)
      local actual = ledger:append({
        kind = 'actual',
        empirical = true,
        purpose = 'primary',
        task_id = string.format('%s-%s', pol.id, task.id),
        task_class = task.task_class,
        difficulty = task.difficulty,
        role = active_ep.topology == 'lead_worker' and 'lead' or 'builder',
        model_id = active_ep.models.primary,
        profile_id = active_ep.id,
        initial_profile_id = active_ep.id,
        topology = active_ep.topology,
        profile_label = active_ep.label,
        candidate_models = { strong_id, cheap_id },
        candidate_profiles = decision.candidate_profile_ids,
        execution_trajectory = ctrl.task and ctrl.task.execution_trajectory or nil,
        consultations_count = #c_list,
        transitions_count = ctrl.task and ctrl.task.execution_state and ctrl.task.execution_state.transitions or 0,
        outcome = passed and 'completed' or 'failed',
        quality = q,
        quality_scale = q_scale,
        cost = cost,
        reason = verify_note,
      })
      sched:on_task_complete()

      -- Adaptive_Execution: run profile-level Method A + Scheduler + isolated Method C
      -- ONLY on warmup split using the SEPARATE pristine unedited `branch_root`!
      local task_eval_cr = 0
      local task_eval_tokens = 0
      local task_eval_incomplete = false
      if pol.id == 'Adaptive_Execution' and task.split == 'warmup' then
        local cand_profiles = decision.candidate_profiles or { p_strong, p_cheap, p_lead_bi, p_consult }
        local est = ModelCritic.evaluate(actual, {
          candidates = { strong_id, cheap_id },
          candidate_profiles = cand_profiles,
          execution_profile = active_ep,
          rates = rates,
          ledger = ledger,
          steps = task_u.requests or 1,
          tool_calls = ctrl.task and ctrl.task.tool_calls or 0,
        })
        ledger:append(est)
        local sd = sched:decide(actual, est, {
          config = cfg.routing,
          ledger = ledger,
          session_tokens = task_u.tokens or 0,
          allow_branch = true,
          candidate_profiles = cand_profiles,
          primary_profile = active_ep,
          permitted_models = { strong_id, cheap_id },
        })
        if sd.action == 'branch' and sd.alt_profile then
          local res_id = sched:reserve(cfg.routing, actual.task_id, 'branch', { est_calls = 2 })
          if res_id then
            local b_backend = mode == 'live' and live_backend or make_mock_backend(task, { strong_model = strong_id, cheap_model = cheap_id })
            local bres = Counterfactual.run_branch({
              root = branch_root, -- ALWAYS pristine unedited workspace!
              prompt = task.prompt,
              alternative_profile = sd.alt_profile,
              primary_profile = active_ep,
              config = cfg,
              backend = b_backend,
              rates = rates,
              ledger = ledger,
              scheduler = sched,
              reservation_id = res_id,
              primary_record = actual,
              timeout_ms = timeout_ms,
              verify_fn = function(wt_dir, bctrl)
                -- Read the branch's ACTUAL final assistant text (never inject expected answers!)
                local branch_ans = extract_last_assistant(bctrl)
                local okv, _, _, vnote = verify_task(wt_dir, task, branch_ans)
                return okv, vnote
              end,
            })
            if bres and bres.record and bres.record.cost then
              local bc = bres.record.cost
              task_eval_tokens = task_eval_tokens + (tonumber(bc.tokens_billed_eq) or tonumber(bc.tokens_total) or 0)
              if bc.cost_status == 'monetary_estimated' and tonumber(bc.credits) ~= nil then
                task_eval_cr = task_eval_cr + tonumber(bc.credits)
              else
                task_eval_incomplete = true
              end
            elseif not (bres and bres.record) then
              sched:release(res_id)
            end
          end
        end
      end

      local function add_bucket(b)
        b.tasks_total = b.tasks_total + 1
        if passed then
          b.tasks_passed = b.tasks_passed + 1
        end
        b.quality_sum = b.quality_sum + q
        b.tokens_billed_eq = b.tokens_billed_eq + task_tokens_eq
        b.eval_tokens_billed_eq = b.eval_tokens_billed_eq + task_eval_tokens
        if task_cost_status == 'monetary_estimated' and cr ~= nil then
          b.monetary_complete_tasks = b.monetary_complete_tasks + 1
          b.monetary_credits = b.monetary_credits + cr
        elseif task_cost_status == 'monetary_partial' then
          b.monetary_partial_tasks = b.monetary_partial_tasks + 1
          if cr ~= nil then
            b.monetary_credits = b.monetary_credits + cr
          end
        elseif task_cost_status == 'token_proxy' then
          b.token_proxy_tasks = b.token_proxy_tasks + 1
        elseif task_cost_status == 'incomplete' then
          b.incomplete_tasks = b.incomplete_tasks + 1
        else
          b.unavailable_tasks = b.unavailable_tasks + 1
        end
        if task_eval_incomplete then
          b.eval_monetary_incomplete = b.eval_monetary_incomplete + 1
        else
          b.eval_credits = b.eval_credits + task_eval_cr
        end
        b.retries = b.retries + (tonumber(cost.retries) or 0)
        b.duration_ms = b.duration_ms + dur_ms
        b.duplicate_reads = b.duplicate_reads + (mstate.duplicate_reads or 0)
        if #c_list > 0 then
          b.consultations = b.consultations + #c_list
          if passed then
            b.consultation_ok = b.consultation_ok + 1
          end
          b.consultation_credits = b.consultation_credits + consult_cr_task
        end
      end
      add_bucket(buckets.all)
      add_bucket(task.split == 'eval' and buckets.eval or buckets.warmup)

      table.insert(per_task, {
        task_id = task.id,
        split = task.split,
        category = task.category,
        profile_id = active_ep.id,
        topology = active_ep.topology,
        passed = passed,
        quality = q,
        quality_scale = q_scale,
        verify_note = verify_note,
        cost_status = task_cost_status,
        credits = cr,
        tokens_billed_eq = task_tokens_eq,
        eval_credits = task_eval_incomplete and nil or task_eval_cr,
        eval_tokens_billed_eq = task_eval_tokens,
        consultations = #c_list,
      })
      pcall(ctrl.dispose, ctrl)
      clean_primary()
      clean_branch()
    end

    local actual_count_in_ledger = #ledger:list({ kind = 'actual' })
    pcall(vim.fn.delete, state_dir, 'rf')

    local function finalize_bucket(b)
      local n = b.tasks_total
      local monetary_complete = (n > 0)
        and (b.monetary_complete_tasks == n)
        and (b.eval_monetary_incomplete == 0)
      local bucket_status
      if n == 0 then
        bucket_status = 'unavailable'
      elseif monetary_complete then
        bucket_status = 'monetary_estimated'
      elseif b.monetary_complete_tasks > 0 or b.monetary_partial_tasks > 0 then
        bucket_status = 'monetary_partial'
      elseif b.incomplete_tasks > 0 then
        bucket_status = 'incomplete'
      elseif b.token_proxy_tasks == n then
        bucket_status = 'token_proxy'
      else
        bucket_status = 'unavailable'
      end

      local tot = monetary_complete and (b.monetary_credits + b.eval_credits) or nil
      local tot_tok = b.tokens_billed_eq + b.eval_tokens_billed_eq
      return {
        tasks_total = n,
        tasks_passed = b.tasks_passed,
        success_rate = n > 0 and (b.tasks_passed / n) or 0,
        avg_quality = n > 0 and (b.quality_sum / n) or 0,
        cost_status = bucket_status,
        monetary_comparable = monetary_complete,
        incomplete_cost_tasks = n - b.monetary_complete_tasks,
        total_monetary_credits = monetary_complete and (math.floor(b.monetary_credits * 10000 + 0.5) / 10000) or nil,
        eval_credits = monetary_complete and (math.floor(b.eval_credits * 10000 + 0.5) / 10000) or nil,
        total_with_eval_credits = tot and (math.floor(tot * 10000 + 0.5) / 10000) or nil,
        observed_partial_credits = (not monetary_complete and (b.monetary_complete_tasks > 0 or b.monetary_partial_tasks > 0))
            and (math.floor((b.monetary_credits + b.eval_credits) * 10000 + 0.5) / 10000)
          or nil,
        total_tokens_billed_eq = math.floor(b.tokens_billed_eq + 0.5),
        eval_tokens_billed_eq = math.floor(b.eval_tokens_billed_eq + 0.5),
        total_with_eval_tokens = math.floor(tot_tok + 0.5),
        cost_per_success_credits = (tot and b.tasks_passed > 0) and (math.floor((tot / b.tasks_passed) * 10000 + 0.5) / 10000) or nil,
        total_retries = b.retries,
        total_duration_ms = b.duration_ms,
        duplicate_reads = b.duplicate_reads,
        consultations = b.consultations,
        consultation_credits = monetary_complete and (math.floor(b.consultation_credits * 10000 + 0.5) / 10000) or nil,
        consultation_success_rate = b.consultations > 0 and (b.consultation_ok / b.consultations) or nil,
      }
    end

    local all_s = finalize_bucket(buckets.all)
    local warm_s = finalize_bucket(buckets.warmup)
    local eval_s = finalize_bucket(buckets.eval)

    table.insert(policy_results, vim.tbl_extend('force', all_s, {
      policy_id = pol.id,
      label = pol.label,
      warmup = warm_s,
      eval = eval_s,
      eval_avg_quality = eval_s.avg_quality,
      eval_total_credits = eval_s.total_with_eval_credits,
      eval_total_tokens = eval_s.total_with_eval_tokens,
      ledger_actual_records = actual_count_in_ledger,
      per_task = per_task,
    }))
  end

  local pf, pf_excl = M.pareto_frontier(policy_results, 'avg_quality', 'total_with_eval_credits')
  local epf, epf_excl = M.pareto_frontier(policy_results, 'eval_avg_quality', 'eval_total_credits')

  local report = {
    mode = mode,
    live_executed = (mode == 'live'),
    backend_type = (mode == 'live' and 'live' or 'mock'),
    strong_model = strong_id,
    cheap_model = cheap_id,
    honesty_note = mode == 'mock'
        and 'Mock evaluation verifies control flow, monetary cost accounting, worktree isolation, duplicate-record prevention, and Pareto calculation deterministically; it does NOT prove real-LLM quality or savings.'
      or ('Live evaluation executed against real backend (' .. strong_id .. ' / ' .. cheap_id .. ') with executable test verification.'),
    policies = policy_results,
    pareto_frontier = pf,
    excluded_incomplete_cost_policies = pf_excl,
    eval_pareto_frontier = epf,
    eval_excluded_incomplete_cost_policies = epf_excl,
  }

  if opts.out_dir and vim.trim(tostring(opts.out_dir)) ~= '' then
    vim.fn.mkdir(opts.out_dir, 'p')
    util.write_file(opts.out_dir .. '/results.json', vim.json.encode(report))
    util.write_file(opts.out_dir .. '/report.md', M.format_markdown(report))
  end

  return report
end

--- Render a clean Markdown comparison table for `scripts/eval.lua`.
---@param report table
---@return string
function M.format_markdown(report)
  local function fmt_cr(v, st)
    if tonumber(v) ~= nil then
      return string.format('%.3f', v)
    end
    return 'n/a (' .. tostring(st or 'incomplete') .. ')'
  end
  local lines = {
    '# Counterfactual Execution Routing Evaluation Report',
    '',
    string.format('- **Mode**: `%s` (`live_executed = %s`, `backend = %s`)',
      tostring(report.mode), tostring(report.live_executed), tostring(report.backend_type)),
    string.format('- **Models**: strong=`%s`, cheap=`%s`', tostring(report.strong_model), tostring(report.cheap_model)),
    string.format('- **Pareto frontier (all tasks)**: %s', #(report.pareto_frontier or {}) > 0 and table.concat(report.pareto_frontier, ', ') or '(none — incomplete monetary costs)'),
    string.format('- **Pareto frontier (held-out eval split)**: %s', #(report.eval_pareto_frontier or {}) > 0 and table.concat(report.eval_pareto_frontier, ', ') or '(none — incomplete monetary costs)'),
  }
  if #(report.excluded_incomplete_cost_policies or {}) > 0 then
    table.insert(lines, '- **Excluded from monetary Pareto (incomplete/unknown cost)**: ' .. table.concat(report.excluded_incomplete_cost_policies, ', '))
  end
  table.insert(lines, '- **Note**: ' .. tostring(report.honesty_note or ''))
  table.insert(lines, '')
  table.insert(lines, '## Overall Comparison (Warmup + Held-out Eval)')
  table.insert(lines, '')
  table.insert(lines, '| Policy | Pass | Avg Q | Eval Q | Cost Status | Primary Cr | Eval Cr | Total Cr | Cr/Success | Consults | Dup Reads |')
  table.insert(lines, '|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|')
  for _, p in ipairs(report.policies or {}) do
    table.insert(lines, string.format(
      '| %s | %d/%d | %.2f | %.2f | %s | %s | %s | %s | %s | %d | %d |',
      p.policy_id,
      p.tasks_passed,
      p.tasks_total,
      p.avg_quality,
      p.eval and p.eval.avg_quality or 0,
      tostring(p.cost_status or 'unknown'),
      fmt_cr(p.total_monetary_credits, p.cost_status),
      fmt_cr(p.eval_credits, p.cost_status),
      fmt_cr(p.total_with_eval_credits, p.cost_status),
      p.cost_per_success_credits and string.format('%.3f', p.cost_per_success_credits) or 'n/a',
      p.consultations,
      p.duplicate_reads
    ))
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

return M
