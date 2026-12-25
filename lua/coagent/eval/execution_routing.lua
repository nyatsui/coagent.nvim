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
local Context = require('coagent.agent.context')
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

M.WORKFLOW_MODES = { 'isolated', 'workflow' }

--- Resolve `opts.tasks` cleanly whether callers pass:
---   * nil / empty table -> all `M.TASKS`
---   * comma-separated string (`"t1_simple_edit,t3_ambiguous_spec"`)
---   * string[] of task IDs (`{ "t1_simple_edit", "t3_ambiguous_spec" }`, as from `EVAL_TASKS`)
---   * table[] of custom task definition objects
--- Raises a clear error listing valid task IDs if an unknown ID is requested.
---@param tasks_opt string|string[]|table[]?
---@return table[]
function M.resolve_tasks(tasks_opt)
  if tasks_opt == nil then
    return M.TASKS
  end
  local items = tasks_opt
  if type(items) == 'string' then
    local parts = {}
    for part in items:gmatch('[^,]+') do
      part = vim.trim(part)
      if part ~= '' then
        table.insert(parts, part)
      end
    end
    items = parts
  end
  if type(items) ~= 'table' or #items == 0 then
    return M.TASKS
  end

  local by_id = {}
  local valid_ids = {}
  for _, t in ipairs(M.TASKS) do
    by_id[t.id] = t
    table.insert(valid_ids, t.id)
  end

  local out, seen = {}, {}
  local unknown = {}
  for _, entry in ipairs(items) do
    if type(entry) == 'string' then
      local id = vim.trim(entry)
      local found = by_id[id]
      if found then
        if not seen[id] then
          seen[id] = true
          table.insert(out, found)
        end
      else
        table.insert(unknown, id)
      end
    elseif type(entry) == 'table' and entry.id then
      table.insert(out, entry)
    else
      error('Invalid task entry in opts.tasks: expected task ID string or task table, got ' .. type(entry))
    end
  end
  if #unknown > 0 then
    error(string.format('Unknown EVAL_TASKS id(s): %s (valid IDs: %s)', table.concat(unknown, ', '), table.concat(valid_ids, ', ')))
  end
  return out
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

local function canonical_task_set_key(ids)
  if type(ids) ~= 'table' or #ids == 0 then
    return ''
  end
  local copy = vim.deepcopy(ids)
  table.sort(copy)
  return table.concat(copy, ',')
end

--- Compute non-dominated Pareto frontier on (avg_quality ↑, total_cost ↓).
--- Enforces TWO strict scientific fairness guards:
---   1. Monetary completeness: policies with incomplete, partial, or unavailable
---      monetary costs are NEVER treated as 0 cost and are strictly EXCLUDED.
---   2. Identical task-set fairness: policies that executed different or
---      incomplete task subsets (e.g. due to budget stop) are NEVER compared
---      directly on the official Pareto frontier.
---@param results table[]
---@param field_q string?
---@param field_c string?
---@param opts {required_task_ids:string[]?, task_ids_field:string?}?
---@return string[] frontier_ids, string[] excluded_incomplete_cost_ids, string[] excluded_incomplete_taskset_ids
function M.pareto_frontier(results, field_q, field_c, opts)
  opts = opts or {}
  field_q = field_q or 'avg_quality'
  field_c = field_c or 'total_with_eval_credits'
  local is_monetary_field = field_c:find('credit', 1, true) ~= nil
  local required_key = opts.required_task_ids and canonical_task_set_key(opts.required_task_ids) or nil
  local tids_field = opts.task_ids_field or (field_c == 'eval_total_credits' and 'completed_eval_task_ids' or 'completed_task_ids')

  local eligible, excluded_cost, excluded_taskset = {}, {}, {}
  local seen_keys = {}
  for _, item in ipairs(results or {}) do
    local c_val = tonumber(item[field_c])
    local cost_incomplete = (c_val == nil)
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
        cost_incomplete = true
      end
    end

    local taskset_incomplete = false
    local item_tids = item[tids_field]
    if required_key ~= nil then
      if required_key == '' then
        taskset_incomplete = true
      elseif type(item_tids) ~= 'table' or canonical_task_set_key(item_tids) ~= required_key then
        taskset_incomplete = true
      end
    elseif item.task_set_complete == false then
      taskset_incomplete = true
    elseif type(item_tids) == 'table' then
      seen_keys[canonical_task_set_key(item_tids)] = true
    end

    if taskset_incomplete then
      table.insert(excluded_taskset, item.policy_id)
    elseif cost_incomplete then
      table.insert(excluded_cost, item.policy_id)
    else
      table.insert(eligible, item)
    end
  end

  -- Even without explicit required_task_ids, refuse to compute an official
  -- Pareto frontier across policies whose completed_task_ids disagree!
  if required_key == nil and #vim.tbl_keys(seen_keys) > 1 then
    for _, item in ipairs(eligible) do
      table.insert(excluded_taskset, item.policy_id)
    end
    return {}, excluded_cost, excluded_taskset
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
  return frontier, excluded_cost, excluded_taskset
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
  local workflow = opts.workflow_mode == 'workflow'
  local state = {
    lead_steps = 0,
    worker_steps = 0,
    cheap_steps = 0,
    strong_steps = 0,
    critic_calls = 0,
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

  local function is_plan_prompt(messages)
    for i = #messages, 1, -1 do
      local m = messages[i]
      if m.role == 'user' and type(m.content) == 'string' then
        if m.content:find('[Plan mode:', 1, true) then
          return true
        end
        if m.content:find('Plan approved. Execute it now.', 1, true) then
          return false
        end
      end
    end
    return false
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

    -- Prompt Director stage (active in `workflow` mode)
    if role == 'director' then
      return {
        content = vim.json.encode({
          version = 1,
          action = 'enhance',
          intent = 'execution',
          objective = 'Complete task accurately: ' .. tostring(task.id),
          execution_prompt = task.prompt,
          constraints = { 'Keep edits minimal and preserve existing APIs' },
          acceptance_criteria = { 'All verification checks pass' },
          verification_methods = { 'Run verification checks on target files' },
        }),
        usage = mk_usage(1400, 0, 120),
      }
    end

    -- Final Check Critic review stage (active in `workflow` mode)
    if role == 'critic' then
      state.critic_calls = state.critic_calls + 1
      -- Simulate realistic 1-time revision on complex tasks when cheap single missed edge cases
      if workflow and state.critic_calls == 1 and task.needs_consult and model == strong_id and state.cheap_steps > 0 and not state.consulted then
        return {
          content = 'VERDICT: REVISE\nEdge-case handling is incomplete; verify boundary conditions and update the implementation.',
          usage = mk_usage(2200, 0, 90),
        }
      end
      return {
        content = 'LGTM',
        usage = mk_usage(2000, 0, 60),
      }
    end

    -- Plan stage (active in `workflow` mode before plan approval)
    if workflow and role ~= 'worker' and role ~= 'consultation' and is_plan_prompt(messages) then
      return {
        content = string.format('Plan for %s:\n1. Inspect `%s`.\n2. Apply minimal fix matching edge cases.\n3. Verify behavior.',
          tostring(task.id), tostring(task.target_file or 'src/index.lua')),
        usage = mk_usage(2200, 0, 110),
      }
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
      local worker_args = { task = task.prompt, files = task.target_file and { task.target_file } or nil }
      if workflow then
        worker_args.assignment_spec = {
          version = 1,
          objective = 'Complete ' .. tostring(task.id),
          intent = task.read_only and 'analysis' or 'implementation',
          scope = task.target_file and { task.target_file } or { 'src/index.lua' },
          constraints = { 'Minimal targeted change' },
          acceptance_criteria = { 'Pass all edge-case checks' },
        }
      end
      if state.lead_steps == 1 then
        if not has_consult_tool and not task.read_only and opts.simulate_lead_preread then
          state.duplicate_reads = state.duplicate_reads + 1
          return {
            tool_calls = { { name = 'read_file', arguments = { path = task.target_file } } },
            usage = mk_usage(4200, 1500, 120),
          }
        end
        return {
          tool_calls = { { name = 'worker', arguments = worker_args } },
          usage = mk_usage(4000, 1500, 180),
        }
      elseif state.lead_steps == 2 and opts.simulate_lead_preread and not has_consult_tool and not task.read_only then
        return {
          tool_calls = { { name = 'worker', arguments = worker_args } },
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

--- Map an execution role to a disjoint canonical processing stage.
---@param role_name string
---@param in_plan_phase boolean?
---@return 'director'|'planning'|'execution'|'consultation'|'review'|'counterfactual_eval'
local function stage_for_role(role_name, in_plan_phase)
  if role_name == 'director' then
    return 'director'
  end
  if role_name == 'consultation' then
    return 'consultation'
  end
  if role_name == 'critic' or role_name == 'gate' or role_name == 'advisor' or role_name == 'supervisor' or role_name == 'review_gate' or role_name == 'judge' or role_name == 'judge_review' then
    return 'review'
  end
  if role_name == 'routing_evaluation' or role_name == 'routing_eval' or role_name == 'routing_branch' or role_name == 'routing_control' then
    return 'counterfactual_eval'
  end
  if in_plan_phase or role_name == 'plan' then
    return 'planning'
  end
  return 'execution'
end

local function add_breakdown_entry(dst, key, reqs, tokens, credits)
  local e = dst[key]
  if not e then
    e = { requests = 0, tokens = 0, credits = 0, has_credits = true }
    dst[key] = e
  end
  e.requests = e.requests + (tonumber(reqs) or 0)
  e.tokens = e.tokens + (tonumber(tokens) or 0)
  if credits ~= nil then
    e.credits = e.credits + credits
  elseif (tonumber(reqs) or 0) > 0 or (tonumber(tokens) or 0) > 0 then
    e.has_credits = false
  end
end

local function merge_breakdown_map(dst, src)
  for k, v in pairs(src or {}) do
    add_breakdown_entry(dst, k, v.requests, v.tokens, v.has_credits ~= false and v.credits or nil)
  end
end

local function finalize_breakdown_map(src)
  local out = {}
  for k, v in pairs(src or {}) do
    out[k] = {
      requests = v.requests,
      tokens = v.tokens,
      credits = v.has_credits and (math.floor(v.credits * 10000 + 0.5) / 10000) or nil,
    }
  end
  return out
end

--- Build disjoint per-stage breakdown across optional planning phase usage,
--- execution phase usage, and counterfactual evaluation usage.
local function build_stage_breakdown(plan_cost, exec_cost, eval_cost_list)
  local stages = {}
  if plan_cost and type(plan_cost.by_role) == 'table' then
    for rname, rs in pairs(plan_cost.by_role) do
      local st = stage_for_role(rname, true)
      add_breakdown_entry(stages, st, rs.requests, rs.tokens, rs.credits)
    end
  end
  if exec_cost and type(exec_cost.by_role) == 'table' then
    for rname, rs in pairs(exec_cost.by_role) do
      local st = stage_for_role(rname, false)
      add_breakdown_entry(stages, st, rs.requests, rs.tokens, rs.credits)
    end
  end
  for _, ec in ipairs(eval_cost_list or {}) do
    if type(ec) == 'table' then
      add_breakdown_entry(stages, 'counterfactual_eval', ec.requests, ec.tokens_total, ec.credits)
    end
  end
  return stages
end

--- Pre-call Soft Budget Guard wrapping every backend call across primary runs,
--- Director, Plan, Worker, Consultation, Critic, and Counterfactual branches.
---
--- Behavior when `max_credits` is set:
---   1. Before EVERY `ask(req)`, estimates request credit cost from input tokens
---      (`Context.estimate` + tool schema bytes), expected/max output tokens, and
---      `Pricing.price_request`.
---   2. If the model's monetary rate is unknown, aborts immediately before call
---      (`untracked_cost = true`) so budgeted evaluation NEVER runs blind.
---   3. If `remaining <= 0` or `est_req_credits > remaining`, blocks the call
---      BEFORE dispatch (`pre_call_blocked_requests += 1`).
---   4. After `ask(req)` returns, prices the actual response immediately; if
---      usage telemetry is missing/partial or the resolved model is unpriced,
---      stops further budgeted execution (`untracked_cost = true`).
---   5. Because an already-dispatched provider call can return more output
---      tokens than estimated, this is explicitly a **soft budget** and records
---      any `overshoot_credits = max(0, spent_credits - max_credits)` honestly.
---@param max_credits number?
---@param rates table?
---@param est_output_tokens integer?
---@return table guard
local function new_budget_guard(max_credits, rates, est_output_tokens)
  return {
    max_credits = max_credits,
    rates = rates,
    est_output_tokens = tonumber(est_output_tokens) or 512,
    spent_credits = 0,
    spent_tokens_billed_eq = 0,
    stopped = false,
    stopped_by_untracked_cost = false,
    stop_reason = nil,
    blocked_calls = 0,
    calls_made = 0,
    last_trial_aborted = false,
  }
end

local function estimate_request_credits(req, rates, default_out_tokens)
  local rate = Pricing.resolve(req.model, rates, nil, { use_catalog = true })
  if not rate then
    return nil, 'unknown_model_rate:' .. tostring(req.model)
  end
  local est_in = Context.estimate(req.messages or {}, req.system_prompt or '')
  if type(req.tools) == 'table' and #req.tools > 0 then
    local ok_j, enc = pcall(vim.json.encode, req.tools)
    if ok_j and type(enc) == 'string' then
      est_in = est_in + math.ceil(#enc / 3.5)
    end
  end
  local est_out = tonumber(req.max_output_tokens) or tonumber(req.max_tokens) or default_out_tokens or 512
  local pr = Pricing.price_request({
    model = req.model,
    input_tokens = est_in,
    cached_tokens = 0,
    output_tokens = est_out,
    total_tokens = est_in + est_out,
  }, rates, { use_catalog = true })
  if not pr or pr.credits == nil then
    return nil, 'unpriceable_request:' .. tostring(req.model)
  end
  return pr.credits, nil, est_in, est_out
end

--- Wrap a backend so EVERY LLM call passes through the shared `guard`.
local function wrap_budget_backend(inner, guard, context_label)
  return setmetatable({
    ask = function(_, req)
      local role_tag = tostring(req and req.role or 'builder')
      local model_tag = tostring(req and req.model or '?')
      if guard.max_credits ~= nil then
        if guard.stopped then
          guard.blocked_calls = guard.blocked_calls + 1
          guard.last_trial_aborted = true
          return nil, 'eval_budget_stopped: ' .. tostring(guard.stop_reason or 'budget limit reached')
        end
        local remaining = guard.max_credits - guard.spent_credits
        if remaining <= 0 then
          guard.stopped = true
          guard.blocked_calls = guard.blocked_calls + 1
          guard.last_trial_aborted = true
          guard.stop_reason = string.format('Soft budget exhausted before %s [%s/%s] (spent=%.4f / %.4f cr)',
            tostring(context_label), role_tag, model_tag, guard.spent_credits, guard.max_credits)
          return nil, 'eval_budget_stopped: ' .. guard.stop_reason
        end
        local est_cr, est_err = estimate_request_credits(req or {}, guard.rates, guard.est_output_tokens)
        if est_cr == nil then
          guard.stopped = true
          guard.stopped_by_untracked_cost = true
          guard.blocked_calls = guard.blocked_calls + 1
          guard.last_trial_aborted = true
          guard.stop_reason = string.format('Aborted budgeted eval before %s [%s/%s]: %s (cannot track monetary spend)',
            tostring(context_label), role_tag, model_tag, tostring(est_err))
          return nil, 'eval_untracked_cost: ' .. guard.stop_reason
        end
        if est_cr > remaining then
          guard.stopped = true
          guard.blocked_calls = guard.blocked_calls + 1
          guard.last_trial_aborted = true
          guard.stop_reason = string.format('Pre-call soft budget gate blocked %s [%s/%s] (est=%.4f cr > remaining=%.4f cr)',
            tostring(context_label), role_tag, model_tag, est_cr, remaining)
          return nil, 'eval_budget_stopped: ' .. guard.stop_reason
        end
      end

      guard.calls_made = guard.calls_made + 1
      local res, err = inner:ask(req)
      if err or not res or res.cancelled then
        return res, err
      end

      local u = res.usage
      local pr, perr = Pricing.price_request({
        model = model_tag,
        resolved = res.model,
        input_tokens = u and tonumber(u.input_tokens) or nil,
        cached_tokens = u and tonumber(u.cached_tokens) or nil,
        cache_write_tokens = u and tonumber(u.cache_write_tokens) or nil,
        output_tokens = u and tonumber(u.output_tokens) or nil,
        total_tokens = u and tonumber(u.total_tokens) or nil,
      }, guard.rates, { use_catalog = true })

      if type(u) == 'table' then
        guard.spent_tokens_billed_eq = guard.spent_tokens_billed_eq + Usage.budget_tokens({
          tokens = tonumber(u.total_tokens) or ((tonumber(u.input_tokens) or 0) + (tonumber(u.output_tokens) or 0)),
          input_tokens = tonumber(u.input_tokens),
          cached_tokens = tonumber(u.cached_tokens),
          cache_write_tokens = tonumber(u.cache_write_tokens),
          output_tokens = tonumber(u.output_tokens),
          detailed_tokens = (tonumber(u.input_tokens) or tonumber(u.output_tokens)) and (tonumber(u.total_tokens) or ((tonumber(u.input_tokens) or 0) + (tonumber(u.output_tokens) or 0))) or 0,
        }, 'billed_equivalent')
      end

      if pr and pr.credits ~= nil then
        guard.spent_credits = guard.spent_credits + pr.credits
      end

      if guard.max_credits ~= nil then
        if (not pr) or pr.partial_breakdown == true then
          guard.stopped = true
          guard.stopped_by_untracked_cost = true
          guard.last_trial_aborted = true
          guard.stop_reason = string.format('Aborted budgeted eval after %s [%s/%s]: %s (cannot track monetary spend reliably)',
            tostring(context_label), role_tag, tostring(res.model or model_tag), tostring(perr or 'partial_usage_breakdown'))
        elseif guard.spent_credits >= guard.max_credits then
          guard.stopped = true
          guard.stop_reason = string.format('Soft budget reached after %s [%s/%s] (spent=%.4f / %.4f cr)',
            tostring(context_label), role_tag, tostring(res.model or model_tag), guard.spent_credits, guard.max_credits)
        end
      end
      return res, err
    end,
    cancel = function()
      if inner.cancel then
        return inner:cancel()
      end
    end,
    models = function()
      return inner.models and inner:models() or {}
    end,
    model_info = function(_, id)
      return inner.model_info and inner:model_info(id) or nil
    end,
    is_retryable = function(err)
      local s = tostring(err or '')
      if s:find('eval_budget_stopped:', 1, true) or s:find('eval_untracked_cost:', 1, true) then
        return false
      end
      return inner.is_retryable and inner.is_retryable(err) or false
    end,
  }, { __index = inner })
end

--- Compute a provisional comparison strictly over the shared intersection of
--- completed tasks across policies when a run ended early (e.g. budget stop).
--- Preserves `warmup` vs `eval` split separation for Adaptive_Execution.
local function build_provisional_common_comparison(policy_results, selected_tasks)
  local with_completed = {}
  for _, p in ipairs(policy_results) do
    if type(p.completed_task_ids) == 'table' and #p.completed_task_ids > 0 then
      table.insert(with_completed, p)
    end
  end
  if #with_completed < 2 then
    return nil
  end
  local common_ids = {}
  for _, tid in ipairs(selected_tasks) do
    local all_have = true
    for _, p in ipairs(with_completed) do
      if not vim.tbl_contains(p.completed_task_ids, tid) then
        all_have = false
        break
      end
    end
    if all_have then
      table.insert(common_ids, tid)
    end
  end
  if #common_ids == 0 then
    return nil
  end

  local common_set = {}
  for _, tid in ipairs(common_ids) do
    common_set[tid] = true
  end

  local function round4(v)
    return math.floor(v * 10000 + 0.5) / 10000
  end

  local prov_policies = {}
  for _, p in ipairs(with_completed) do
    local function agg_split(want_split)
      local n, passed, qsum = 0, 0, 0
      local p_cr, e_cr, tok = 0, 0, 0
      local complete = true
      local tids = {}
      for _, pt in ipairs(p.per_task or {}) do
        if common_set[pt.task_id] and pt.completed_fully and (not want_split or pt.split == want_split) then
          n = n + 1
          table.insert(tids, pt.task_id)
          if pt.passed then
            passed = passed + 1
          end
          qsum = qsum + (tonumber(pt.quality) or 0)
          tok = tok + (tonumber(pt.tokens_billed_eq) or 0) + (tonumber(pt.eval_tokens_billed_eq) or 0)
          if pt.cost_status == 'monetary_estimated' and tonumber(pt.credits) ~= nil and tonumber(pt.eval_credits) ~= nil then
            p_cr = p_cr + tonumber(pt.credits)
            e_cr = e_cr + tonumber(pt.eval_credits)
          else
            complete = false
          end
        end
      end
      local tot = (n > 0 and complete) and (p_cr + e_cr) or nil
      return {
        tasks_total = n,
        tasks_passed = passed,
        success_rate = n > 0 and (passed / n) or 0,
        avg_quality = n > 0 and (qsum / n) or 0,
        cost_status = n == 0 and 'unavailable' or (complete and 'monetary_estimated' or 'monetary_partial'),
        monetary_comparable = (n > 0 and complete),
        total_monetary_credits = (n > 0 and complete) and round4(p_cr) or nil,
        eval_credits = (n > 0 and complete) and round4(e_cr) or nil,
        total_with_eval_credits = tot and round4(tot) or nil,
        cost_per_success_credits = (tot and passed > 0) and round4(tot / passed) or nil,
        total_with_eval_tokens = math.floor(tok + 0.5),
        completed_task_ids = tids,
      }
    end
    local all_a = agg_split(nil)
    local warm_a = agg_split('warmup')
    local eval_a = agg_split('eval')
    table.insert(prov_policies, vim.tbl_extend('force', all_a, {
      policy_id = p.policy_id,
      warmup = warm_a,
      eval = eval_a,
      task_set_complete = true,
    }))
  end

  local pf = M.pareto_frontier(prov_policies, 'avg_quality', 'total_with_eval_credits', { required_task_ids = common_ids })
  return {
    provisional = true,
    task_ids = common_ids,
    policies = prov_policies,
    pareto_frontier = pf,
    note = string.format('Provisional comparison over %d shared completed task(s) ONLY (%s); excluded from official full-benchmark Pareto.',
      #common_ids, table.concat(common_ids, ', ')),
  }
end

--- Run the 6-policy Execution Routing comparison suite.
---@param opts {mode:'mock'|'live'?, workflow_mode:'isolated'|'workflow'?, branch_workflow_mode:'match'|'lightweight'?, backend:table?, strong_model:string?, cheap_model:string?, rates:table?, tasks:string|string[]|table[]?, conditions:string[]?, max_credits:number?, est_output_tokens:integer?, timeout_ms:integer?, out_dir:string?}?
---@return table report
function M.run(opts)
  opts = opts or {}
  local mode = opts.mode or 'mock'
  assert(mode == 'mock' or mode == 'live', 'mode must be mock or live')

  local workflow_mode = (opts.workflow_mode or 'isolated'):lower()
  assert(workflow_mode == 'isolated' or workflow_mode == 'workflow', 'workflow_mode must be isolated or workflow')

  local branch_workflow_mode = (opts.branch_workflow_mode or 'match'):lower()
  assert(branch_workflow_mode == 'match' or branch_workflow_mode == 'lightweight', 'branch_workflow_mode must be match or lightweight')

  local max_credits = tonumber(opts.max_credits)
  if max_credits ~= nil then
    assert(max_credits > 0, 'max_credits must be a positive number')
  end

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
  local tasks = M.resolve_tasks(opts.tasks)
  local timeout_ms = tonumber(opts.timeout_ms) or (mode == 'live' and 120000 or 10000)

  local policies = M.POLICIES
  if type(opts.conditions) == 'table' and #opts.conditions > 0 then
    local by_pol_id = {}
    for _, p in ipairs(M.POLICIES) do
      by_pol_id[p.id] = p
    end
    local ordered, seen_p, unknown_pols = {}, {}, {}
    for _, id in ipairs(opts.conditions) do
      local found = by_pol_id[id]
      if found then
        if not seen_p[id] then
          seen_p[id] = true
          table.insert(ordered, found)
        end
      else
        table.insert(unknown_pols, tostring(id))
      end
    end
    if #unknown_pols > 0 then
      error('Unknown EVAL_CONDITIONS policy id(s): ' .. table.concat(unknown_pols, ', '))
    end
    policies = ordered
  end

  local review_policy = workflow_mode == 'workflow' and 'critic' or 'off'
  local p_strong = ExecutionProfile.new({ topology = 'single_strong', models = { primary = strong_id }, consultation_enabled = false, review_policy = review_policy })
  local p_cheap = ExecutionProfile.new({ topology = 'single_cheap', models = { primary = cheap_id }, consultation_enabled = false, review_policy = review_policy })
  local p_lead_fixed = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = strong_id, lead = strong_id, worker = cheap_id }, consultation_enabled = false, review_policy = review_policy })
  local p_lead_bi = ExecutionProfile.new({ topology = 'lead_worker', models = { primary = strong_id, lead = strong_id, worker = cheap_id, consultant = strong_id }, consultation_enabled = true, review_policy = review_policy })
  local p_consult = ExecutionProfile.new({ topology = 'consultative', models = { primary = cheap_id, consultant = strong_id }, consultation_enabled = true, review_policy = review_policy })

  local guard = new_budget_guard(max_credits, rates, opts.est_output_tokens)
  local policy_results = {}
  local run_tasks_skipped = 0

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
        eval_branches_run = 0,
        lightweight_eval_branches = 0,
        eval_skipped_budget = 0,
        retries = 0,
        retry_tasks = 0,
        retry_tasks_passed = 0,
        retry_credits = 0,
        duration_ms = 0,
        duplicate_reads = 0,
        consultations = 0,
        consultation_tasks = 0,
        consultation_ok = 0,
        consultation_credits = 0,
        consultation_tokens = 0,
        delegation_worker_calls = 0,
        delegation_tasks = 0,
        delegation_tasks_passed = 0,
        delegation_assignment_specs = 0,
        delegation_worker_credits = 0,
        delegation_lead_credits = 0,
        transitions = 0,
        transition_tasks = 0,
        transition_tasks_passed = 0,
        transition_cache_invalidations = 0,
        by_model = {},
        by_role = {},
        by_stage = {},
      }
    end
    local buckets = { all = empty_bucket(), warmup = empty_bucket(), eval = empty_bucket() }
    local per_task = {}
    local executed_task_ids = {}
    local completed_task_ids = {}
    local completed_eval_task_ids = {}
    local partial_task_ids = {}
    local skipped_task_ids = {}
    local policy_stopped_by_budget = false
    local branch_records_summary = {}

    for _, task in ipairs(tasks) do
      -- Global soft-budget guard BEFORE launching each trial
      if max_credits and (guard.stopped or guard.spent_credits >= max_credits) then
        guard.stopped = true
        guard.stop_reason = guard.stop_reason
          or string.format('Reached global soft budget (%.4f / %.4f credits) before %s/%s',
            guard.spent_credits, max_credits, pol.id, task.id)
        run_tasks_skipped = run_tasks_skipped + 1
        policy_stopped_by_budget = true
        table.insert(skipped_task_ids, task.id)
      else
        -- Fresh pristine workspace for THIS policy's primary run
        local primary_root, clean_primary = make_workspace(task)
        -- Separate pristine unedited workspace for counterfactual branching (NEVER reuse modified primary_root!)
        local branch_root, clean_branch = make_workspace(task)

        local raw_backend, mstate
        if mode == 'live' then
          raw_backend, mstate = live_backend, { duplicate_reads = 0 }
        else
          raw_backend, mstate = make_mock_backend(task, {
            strong_model = strong_id,
            cheap_model = cheap_id,
            workflow_mode = workflow_mode,
            simulate_lead_preread = (pol.id == 'Fixed_Lead'),
          })
        end
        guard.last_trial_aborted = false
        local backend = wrap_budget_backend(raw_backend, guard, pol.id .. '/' .. task.id)

        local remaining_for_task = max_credits and math.max(0.0001, max_credits - guard.spent_credits) or nil
        local cfg = vim.tbl_deep_extend('force', Config.defaults(), {
          model = strong_id,
          mode = 'auto',
          auto = { workspaces = { primary_root }, allow_edit = true, allow_write = true },
          session = { persist = false },
          ledger = { enabled = false, auto_update = false },
          plan = { default = (workflow_mode == 'workflow') },
          roles = workflow_mode == 'workflow' and {
            prompt_director = { enabled = true, mode = 'auto', model = cheap_id, max_tool_calls = 3 },
            final_check = 'critic',
            critic_model = strong_id,
          } or {},
          limits = remaining_for_task and { max_task_credits = remaining_for_task } or {},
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

        -- Auto-stop if a trial pauses on budget/limit so headless eval never hangs waiting for /resume
        local hit_task_budget = false
        ctrl.events:on('state', function(ev)
          if ev and ev.to == 'PAUSED' then
            if ev.info and ev.info.reason == 'limit' then
              hit_task_budget = true
            end
            vim.schedule(function()
              pcall(ctrl.stop, ctrl, 'eval budget limit reached')
            end)
          end
        end)

        local explicit_profile = ({
          Fixed_Strong = p_strong,
          Fixed_Cheap = p_cheap,
          Fixed_Lead = p_lead_fixed,
          Bidirectional_Lead = p_lead_bi,
          Consultative = p_consult,
        })[pol.id]

        local t0 = uv.hrtime()
        local plan_phase_usage = nil
        -- skip_routing_telemetry = true prevents duplicate ledger records between
        -- Controller's heuristic telemetry and the eval harness's objective-verified record.
        local ok_sub, serr = ctrl:submit(task.prompt, {
          skip_director = (workflow_mode ~= 'workflow'),
          skip_plan = (workflow_mode ~= 'workflow'),
          execution_profile = explicit_profile,
          skip_routing_telemetry = true,
        })
        assert(ok_sub, 'submit failed for ' .. task.id .. ': ' .. tostring(serr))
        local done = vim.wait(timeout_ms, function()
          return not ctrl:busy()
        end, 15)
        assert(done, 'timeout on ' .. pol.id .. '/' .. task.id)

        -- In `workflow` mode, if planning finished cleanly (`session.plan.phase == 'ready'`),
        -- snapshot plan-stage usage and approve execution within remaining credit budget!
        if workflow_mode == 'workflow' and not hit_task_budget and not guard.stopped and ctrl.session and ctrl.session.plan and ctrl.session.plan.phase == 'ready' then
          plan_phase_usage = ctrl.task and vim.deepcopy(ctrl.task.usage) or nil
          if max_credits and guard.spent_credits >= max_credits then
            hit_task_budget = true
            guard.stopped = true
            guard.stop_reason = guard.stop_reason
              or string.format('Soft budget reached after planning on %s/%s (%.4f / %.4f cr)', pol.id, task.id, guard.spent_credits, max_credits)
          else
            if max_credits then
              ctrl.config.limits.max_task_credits = math.max(0.0001, max_credits - guard.spent_credits)
            end
            local ok_ap, aerr = ctrl:plan_approve({
              execution_profile = explicit_profile,
              skip_routing_telemetry = true,
            })
            assert(ok_ap, 'plan_approve failed for ' .. task.id .. ': ' .. tostring(aerr))
            local done2 = vim.wait(timeout_ms, function()
              return not ctrl:busy()
            end, 15)
            assert(done2, 'timeout during post-plan execution on ' .. pol.id .. '/' .. task.id)
          end
        end

        local dur_ms = math.floor((uv.hrtime() - t0) / 1e6)
        local aborted_by_budget = hit_task_budget or guard.last_trial_aborted == true or (ctrl:state() ~= 'COMPLETED' and guard.stopped)
        if aborted_by_budget then
          policy_stopped_by_budget = true
          guard.stopped = true
        end

        local last_ans = extract_last_assistant(ctrl)
        local passed, q, q_scale, verify_note = verify_task(primary_root, task, last_ans)
        -- Combined usage across Director + Plan + Execution + Review lives on `ctrl.session.usage_totals`!
        local combined_u = (ctrl.session and ctrl.session.usage_totals) or (ctrl.task and ctrl.task.usage) or Usage.new()
        local exec_u = (plan_phase_usage and ctrl.task and ctrl.task.usage) or combined_u
        local plan_cost = plan_phase_usage and RoutingLedger.build_cost(plan_phase_usage, { rates = rates }) or nil
        local exec_cost = plan_phase_usage and RoutingLedger.build_cost(exec_u, { rates = rates }) or nil
        local cost = RoutingLedger.build_cost(combined_u, { rates = rates, duration_ms = dur_ms })

        -- Retry count (tool errors + escalations + critic/gate revisions + supervisor continuations)
        local tool_errs = 0
        for _, cnt in pairs((ctrl.task and ctrl.task.fail_counts) or {}) do
          tool_errs = tool_errs + (tonumber(cnt) or 0)
        end
        local fc_res = tostring((ctrl.task and ctrl.task.final_check_result) or '')
        local fc_revised = (fc_res:find('revised', 1, true) ~= nil or fc_res:find('repaired', 1, true) ~= nil or fc_res:find('escalated', 1, true) ~= nil) and 1 or 0
        local sup_reqs = (cost.by_role and cost.by_role.supervisor and cost.by_role.supervisor.requests) or 0
        local retries_n = tool_errs
          + ((ctrl.task and ctrl.task.escalated) and 1 or 0)
          + (sup_reqs > 1 and (sup_reqs - 1) or 0)
          + fc_revised
        cost.retries = retries_n

        local task_cost_status = cost.cost_status or 'unavailable'
        local cr = tonumber(cost.credits) -- NEVER default nil to 0!
        local task_tokens_eq = tonumber(cost.tokens_billed_eq) or tonumber(cost.tokens_total) or 0

        -- If pre-call gate blocked before the very first LLM call (0 requests, 0 spend),
        -- classify cleanly as skipped rather than scoring an unexecuted workspace.
        if aborted_by_budget and (combined_u.requests or 0) == 0 then
          run_tasks_skipped = run_tasks_skipped + 1
          table.insert(skipped_task_ids, task.id)
          pcall(ctrl.dispose, ctrl)
          clean_primary()
          clean_branch()
        else
        -- Track task execution vs completion status for fair Pareto comparison
        table.insert(executed_task_ids, task.id)
        local completed_fully = not aborted_by_budget and (combined_u.requests or 0) > 0
        if completed_fully then
          table.insert(completed_task_ids, task.id)
          if task.split == 'eval' then
            table.insert(completed_eval_task_ids, task.id)
          end
        else
          table.insert(partial_task_ids, task.id)
        end

        local active_ep = (ctrl.task and (ctrl.task.initial_execution_profile or ctrl.task.execution_profile)) or explicit_profile or p_strong
        local decision = (ctrl.task and ctrl.task.routing_decision) or {}
        local c_list = (ctrl.task and ctrl.task.consultations) or {}
        local assign_recs = (ctrl.task and ctrl.task.assignment_records) or {}
        local transitions_n = (ctrl.task and ctrl.task.execution_state and ctrl.task.execution_state.transitions) or 0
        local cache_invs = (ctrl.task and ctrl.task.execution_state and ctrl.task.execution_state.cache_invalidations) or 0
        local consult_cr_task = (cost.by_role and cost.by_role.consultation and tonumber(cost.by_role.consultation.credits)) or 0
        local consult_tok_task = (cost.by_role and cost.by_role.consultation and tonumber(cost.by_role.consultation.tokens)) or 0
        local worker_reqs_task = (cost.by_role and cost.by_role.worker and tonumber(cost.by_role.worker.requests)) or 0
        local worker_cr_task = (cost.by_role and cost.by_role.worker and tonumber(cost.by_role.worker.credits)) or 0
        local lead_cr_task = (cost.by_role and cost.by_role.lead and tonumber(cost.by_role.lead.credits)) or 0
        local retry_cr_task = 0
        if retries_n > 0 and cr ~= nil and (cost.requests or 0) > 0 then
          retry_cr_task = cr * math.min(1, retries_n / cost.requests)
        end

        local primary_workflow_stages = {
          director = (workflow_mode == 'workflow'),
          plan = (workflow_mode == 'workflow'),
          final_check = review_policy,
          supervisor = false,
        }

        -- Record single objective-verified actual record (no duplicates!)
        local actual = ledger:append({
          kind = 'actual',
          empirical = completed_fully,
          purpose = 'primary',
          task_id = string.format('%s-%s', pol.id, task.id),
          task_class = task.task_class,
          difficulty = task.difficulty,
          workflow_mode = workflow_mode,
          workflow_stages = primary_workflow_stages,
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
          transitions_count = transitions_n,
          assignment_specs = #assign_recs > 0 and assign_recs or nil,
          outcome = (completed_fully and passed) and 'completed' or (aborted_by_budget and 'cancelled' or 'failed'),
          non_model_failure = aborted_by_budget or nil,
          quality = q,
          quality_scale = q_scale,
          cost = cost,
          reason = aborted_by_budget and ('aborted_by_budget: ' .. tostring(guard.stop_reason or 'limit')) or verify_note,
        })
        sched:on_task_complete()

        -- Adaptive_Execution: run profile-level Method A + Scheduler + isolated Method C
        -- ONLY on warmup split using the SEPARATE pristine unedited `branch_root`,
        -- matching primary workflow stages in `workflow` mode (unless explicitly
        -- requested as `lightweight`, which is tagged incomparable & stored separately!),
        -- and strictly gated by the shared pre-call `BudgetGuard`!
        local task_eval_cr = 0
        local task_eval_tokens = 0
        local task_eval_incomplete = false
        local task_eval_branches = 0
        local task_lightweight_branches = 0
        local task_eval_skipped_budget = 0
        local eval_cost_records = {}
        if pol.id == 'Adaptive_Execution' and task.split == 'warmup' and completed_fully then
          local cand_profiles = decision.candidate_profiles or { p_strong, p_cheap, p_lead_bi, p_consult }
          local est = ModelCritic.evaluate(actual, {
            candidates = { strong_id, cheap_id },
            candidate_profiles = cand_profiles,
            execution_profile = active_ep,
            rates = rates,
            ledger = ledger,
            steps = combined_u.requests or 1,
            tool_calls = ctrl.task and ctrl.task.tool_calls or 0,
          })
          ledger:append(est)
          local sd = sched:decide(actual, est, {
            config = cfg.routing,
            ledger = ledger,
            session_tokens = combined_u.tokens or 0,
            allow_branch = true,
            candidate_profiles = cand_profiles,
            primary_profile = active_ep,
            permitted_models = { strong_id, cheap_id },
          })
          if sd.action == 'branch' and sd.alt_profile then
            if max_credits and (guard.stopped or guard.spent_credits >= max_credits) then
              task_eval_skipped_budget = task_eval_skipped_budget + 1
              guard.stopped = true
            else
              local res_id = sched:reserve(cfg.routing, actual.task_id, 'branch', { est_calls = 2 })
              if res_id then
                local b_cfg = vim.deepcopy(cfg)
                if max_credits then
                  b_cfg.limits = b_cfg.limits or {}
                  b_cfg.limits.max_task_credits = math.max(0.0001, max_credits - guard.spent_credits)
                end
                local match_wf = (workflow_mode == 'workflow') and (branch_workflow_mode == 'match')
                local b_wf_mode = (workflow_mode == 'workflow' and branch_workflow_mode == 'lightweight')
                    and 'lightweight_branch'
                  or workflow_mode
                local raw_b_backend = mode == 'live' and live_backend or make_mock_backend(task, {
                  strong_model = strong_id,
                  cheap_model = cheap_id,
                  workflow_mode = match_wf and 'workflow' or 'isolated',
                })
                local b_backend = wrap_budget_backend(raw_b_backend, guard, pol.id .. '/' .. task.id .. ':branch')
                local bres = Counterfactual.run_branch({
                  root = branch_root, -- ALWAYS pristine unedited workspace!
                  prompt = task.prompt,
                  alternative_profile = sd.alt_profile,
                  primary_profile = active_ep,
                  config = b_cfg,
                  backend = b_backend,
                  rates = rates,
                  ledger = ledger,
                  scheduler = sched,
                  reservation_id = res_id,
                  primary_record = actual,
                  timeout_ms = timeout_ms,
                  include_director = match_wf,
                  include_plan = match_wf,
                  include_final_check = match_wf,
                  workflow_mode = b_wf_mode,
                  verify_fn = function(wt_dir, bctrl)
                    -- Read the branch's ACTUAL final assistant text (never inject expected answers!)
                    local branch_ans = extract_last_assistant(bctrl)
                    local okv, _, _, vnote = verify_task(wt_dir, task, branch_ans)
                    return okv, vnote
                  end,
                })
                if bres and bres.record and bres.record.cost then
                  local bc = bres.record.cost
                  task_eval_branches = task_eval_branches + 1
                  if bres.record.workflow_mismatch then
                    task_lightweight_branches = task_lightweight_branches + 1
                  end
                  table.insert(branch_records_summary, {
                    task_id = task.id,
                    profile_id = bres.record.profile_id,
                    workflow_mode = bres.record.workflow_mode,
                    workflow_stages = bres.record.workflow_stages,
                    workflow_mismatch = bres.record.workflow_mismatch == true,
                    comparability = bres.record.comparability,
                    quality_scale = bres.record.quality_scale,
                    credits = bc.credits,
                  })
                  table.insert(eval_cost_records, bc)
                  local b_tok = tonumber(bc.tokens_billed_eq) or tonumber(bc.tokens_total) or 0
                  task_eval_tokens = task_eval_tokens + b_tok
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
        end

        local task_stages = plan_cost and build_stage_breakdown(plan_cost, exec_cost, eval_cost_records)
          or build_stage_breakdown(nil, cost, eval_cost_records)
        local task_by_model = {}
        for mid, m in pairs(cost.by_model or {}) do
          add_breakdown_entry(task_by_model, mid, m.requests, m.tokens, m.credits)
        end
        for _, ec in ipairs(eval_cost_records) do
          for mid, m in pairs(ec.by_model or {}) do
            add_breakdown_entry(task_by_model, mid, m.requests, m.tokens, m.credits)
          end
        end
        local task_by_role = {}
        for rname, rs in pairs(cost.by_role or {}) do
          add_breakdown_entry(task_by_role, rname, rs.requests, rs.tokens, rs.credits)
        end
        for _, ec in ipairs(eval_cost_records) do
          add_breakdown_entry(task_by_role, 'routing_evaluation', ec.requests, ec.tokens_total, ec.credits)
        end

        local function add_bucket(b)
          b.tasks_total = b.tasks_total + 1
          if passed then
            b.tasks_passed = b.tasks_passed + 1
          end
          b.quality_sum = b.quality_sum + q
          b.tokens_billed_eq = b.tokens_billed_eq + task_tokens_eq
          b.eval_tokens_billed_eq = b.eval_tokens_billed_eq + task_eval_tokens
          b.eval_branches_run = b.eval_branches_run + task_eval_branches
          b.lightweight_eval_branches = b.lightweight_eval_branches + task_lightweight_branches
          b.eval_skipped_budget = b.eval_skipped_budget + task_eval_skipped_budget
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
          b.retries = b.retries + retries_n
          if retries_n > 0 then
            b.retry_tasks = b.retry_tasks + 1
            if passed then
              b.retry_tasks_passed = b.retry_tasks_passed + 1
            end
            b.retry_credits = b.retry_credits + retry_cr_task
          end
          b.duration_ms = b.duration_ms + dur_ms
          b.duplicate_reads = b.duplicate_reads + (mstate.duplicate_reads or 0)
          if #c_list > 0 then
            b.consultations = b.consultations + #c_list
            b.consultation_tasks = b.consultation_tasks + 1
            if passed then
              b.consultation_ok = b.consultation_ok + 1
            end
            b.consultation_credits = b.consultation_credits + consult_cr_task
            b.consultation_tokens = b.consultation_tokens + consult_tok_task
          end
          if worker_reqs_task > 0 or #assign_recs > 0 then
            b.delegation_worker_calls = b.delegation_worker_calls + worker_reqs_task
            b.delegation_tasks = b.delegation_tasks + 1
            if passed then
              b.delegation_tasks_passed = b.delegation_tasks_passed + 1
            end
            b.delegation_assignment_specs = b.delegation_assignment_specs + #assign_recs
            b.delegation_worker_credits = b.delegation_worker_credits + worker_cr_task
            b.delegation_lead_credits = b.delegation_lead_credits + lead_cr_task
          end
          if transitions_n > 0 then
            b.transitions = b.transitions + transitions_n
            b.transition_tasks = b.transition_tasks + 1
            if passed then
              b.transition_tasks_passed = b.transition_tasks_passed + 1
            end
            b.transition_cache_invalidations = b.transition_cache_invalidations + cache_invs
          end
          merge_breakdown_map(b.by_model, task_by_model)
          merge_breakdown_map(b.by_role, task_by_role)
          merge_breakdown_map(b.by_stage, task_stages)
        end
        add_bucket(buckets.all)
        add_bucket(task.split == 'eval' and buckets.eval or buckets.warmup)

        table.insert(per_task, {
          task_id = task.id,
          split = task.split,
          category = task.category,
          profile_id = active_ep.id,
          topology = active_ep.topology,
          completed_fully = completed_fully,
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
          delegations = worker_reqs_task,
          assignment_specs = #assign_recs,
          transitions = transitions_n,
          retries = retries_n,
          stopped_by_budget = aborted_by_budget or nil,
          by_model = finalize_breakdown_map(task_by_model),
          by_role = finalize_breakdown_map(task_by_role),
          by_stage = finalize_breakdown_map(task_stages),
        })
        pcall(ctrl.dispose, ctrl)
        clean_primary()
        clean_branch()
        end
      end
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
      local function round4(v)
        return math.floor(v * 10000 + 0.5) / 10000
      end
      return {
        tasks_total = n,
        tasks_passed = b.tasks_passed,
        success_rate = n > 0 and (b.tasks_passed / n) or 0,
        avg_quality = n > 0 and (b.quality_sum / n) or 0,
        cost_status = bucket_status,
        monetary_comparable = monetary_complete,
        incomplete_cost_tasks = n - b.monetary_complete_tasks,
        total_monetary_credits = monetary_complete and round4(b.monetary_credits) or nil,
        eval_credits = monetary_complete and round4(b.eval_credits) or nil,
        total_with_eval_credits = tot and round4(tot) or nil,
        observed_partial_credits = (not monetary_complete and (b.monetary_complete_tasks > 0 or b.monetary_partial_tasks > 0))
            and round4(b.monetary_credits + b.eval_credits)
          or nil,
        total_tokens_billed_eq = math.floor(b.tokens_billed_eq + 0.5),
        eval_tokens_billed_eq = math.floor(b.eval_tokens_billed_eq + 0.5),
        total_with_eval_tokens = math.floor(tot_tok + 0.5),
        eval_branches_run = b.eval_branches_run,
        lightweight_eval_branches = b.lightweight_eval_branches,
        eval_skipped_budget = b.eval_skipped_budget,
        cost_per_success_credits = (tot and b.tasks_passed > 0) and round4(tot / b.tasks_passed) or nil,
        total_retries = b.retries,
        total_duration_ms = b.duration_ms,
        duplicate_reads = b.duplicate_reads,
        consultations = b.consultations,
        consultation_credits = monetary_complete and round4(b.consultation_credits) or nil,
        consultation_success_rate = b.consultation_tasks > 0 and (b.consultation_ok / b.consultation_tasks) or nil,
        by_model = finalize_breakdown_map(b.by_model),
        by_role = finalize_breakdown_map(b.by_role),
        by_stage = finalize_breakdown_map(b.by_stage),
        effects = {
          consultation = {
            count = b.consultations,
            tasks = b.consultation_tasks,
            tasks_passed = b.consultation_ok,
            success_rate = b.consultation_tasks > 0 and (b.consultation_ok / b.consultation_tasks) or nil,
            credits = monetary_complete and round4(b.consultation_credits) or nil,
            tokens = b.consultation_tokens,
          },
          delegation = {
            worker_requests = b.delegation_worker_calls,
            tasks = b.delegation_tasks,
            tasks_passed = b.delegation_tasks_passed,
            success_rate = b.delegation_tasks > 0 and (b.delegation_tasks_passed / b.delegation_tasks) or nil,
            assignment_specs = b.delegation_assignment_specs,
            worker_credits = monetary_complete and round4(b.delegation_worker_credits) or nil,
            lead_credits = monetary_complete and round4(b.delegation_lead_credits) or nil,
          },
          transitions = {
            count = b.transitions,
            tasks = b.transition_tasks,
            tasks_passed = b.transition_tasks_passed,
            success_rate = b.transition_tasks > 0 and (b.transition_tasks_passed / b.transition_tasks) or nil,
            cache_invalidations = b.transition_cache_invalidations,
          },
          retries = {
            count = b.retries,
            tasks = b.retry_tasks,
            tasks_passed = b.retry_tasks_passed,
            success_rate = b.retry_tasks > 0 and (b.retry_tasks_passed / b.retry_tasks) or nil,
            estimated_credits = monetary_complete and round4(b.retry_credits) or nil,
          },
        },
      }
    end

    local all_s = finalize_bucket(buckets.all)
    local warm_s = finalize_bucket(buckets.warmup)
    local eval_s = finalize_bucket(buckets.eval)
    local task_set_complete = (#completed_task_ids == #tasks) and (#skipped_task_ids == 0) and (#partial_task_ids == 0)

    table.insert(policy_results, vim.tbl_extend('force', all_s, {
      policy_id = pol.id,
      label = pol.label,
      executed_task_ids = executed_task_ids,
      completed_task_ids = completed_task_ids,
      completed_eval_task_ids = completed_eval_task_ids,
      partial_task_ids = partial_task_ids,
      skipped_task_ids = skipped_task_ids,
      tasks_skipped_budget = #skipped_task_ids,
      stopped_by_budget = policy_stopped_by_budget,
      task_set_complete = task_set_complete,
      warmup = warm_s,
      eval = eval_s,
      eval_avg_quality = eval_s.avg_quality,
      eval_total_credits = eval_s.total_with_eval_credits,
      eval_total_tokens = eval_s.total_with_eval_tokens,
      ledger_actual_records = actual_count_in_ledger,
      counterfactual_branches = #branch_records_summary > 0 and branch_records_summary or nil,
      per_task = per_task,
    }))
  end

  local selected_task_ids = vim.tbl_map(function(t) return t.id end, tasks)
  local selected_eval_task_ids = {}
  for _, t in ipairs(tasks) do
    if t.split == 'eval' then
      table.insert(selected_eval_task_ids, t.id)
    end
  end

  -- Official Pareto strictly enforces BOTH monetary completeness AND identical full task set!
  local pf, pf_excl_cost, pf_excl_taskset = M.pareto_frontier(
    policy_results,
    'avg_quality',
    'total_with_eval_credits',
    { required_task_ids = selected_task_ids, task_ids_field = 'completed_task_ids' }
  )
  local epf, epf_excl_cost, epf_excl_taskset = M.pareto_frontier(
    policy_results,
    'eval_avg_quality',
    'eval_total_credits',
    { required_task_ids = selected_eval_task_ids, task_ids_field = 'completed_eval_task_ids' }
  )

  local all_tasksets_complete = (#pf_excl_taskset == 0)
  local comparison_status = 'complete'
  if guard.stopped or not all_tasksets_complete then
    comparison_status = guard.stopped_by_untracked_cost and 'aborted_untracked_cost' or 'partial_budget_stopped'
  elseif #pf_excl_cost > 0 then
    comparison_status = 'incomplete_costs'
  end

  -- Separate incomplete policies from official comparison; provide provisional
  -- common-task comparison when policies completed overlapping subsets.
  local official_eligible_policies = {}
  local incomplete_policies = {}
  for _, p in ipairs(policy_results) do
    if p.task_set_complete and p.monetary_comparable then
      table.insert(official_eligible_policies, p.policy_id)
    else
      table.insert(incomplete_policies, {
        policy_id = p.policy_id,
        completed_task_ids = p.completed_task_ids,
        partial_task_ids = p.partial_task_ids,
        skipped_task_ids = p.skipped_task_ids,
        stopped_by_budget = p.stopped_by_budget,
        cost_status = p.cost_status,
      })
    end
  end
  local provisional_common = (comparison_status ~= 'complete')
      and build_provisional_common_comparison(policy_results, selected_task_ids)
    or nil

  local overshoot = max_credits and math.max(0, guard.spent_credits - max_credits) or 0
  local function round4(v)
    return math.floor(v * 10000 + 0.5) / 10000
  end

  local report = {
    mode = mode,
    workflow_mode = workflow_mode,
    branch_workflow_mode = branch_workflow_mode,
    live_executed = (mode == 'live'),
    backend_type = (mode == 'live' and 'live' or 'mock'),
    strong_model = strong_id,
    cheap_model = cheap_id,
    selected_tasks = selected_task_ids,
    selected_eval_tasks = selected_eval_task_ids,
    comparison_status = comparison_status,
    official_eligible_policies = official_eligible_policies,
    incomplete_policies = incomplete_policies,
    provisional_common_comparison = provisional_common,
    budget = {
      budget_type = max_credits and 'soft_budget_pre_call_gated' or 'unbounded',
      max_credits = max_credits,
      spent_credits = round4(guard.spent_credits),
      remaining_credits = max_credits and math.max(0, round4(max_credits - guard.spent_credits)) or nil,
      overshoot_credits = round4(overshoot),
      spent_tokens_billed_eq = math.floor(guard.spent_tokens_billed_eq + 0.5),
      pre_call_blocked_requests = guard.blocked_calls,
      stopped_by_budget = guard.stopped,
      stopped_by_untracked_cost = guard.stopped_by_untracked_cost,
      stop_reason = guard.stop_reason,
      tasks_skipped = run_tasks_skipped,
    },
    honesty_note = mode == 'mock'
        and 'Mock evaluation verifies control flow, monetary cost accounting, worktree isolation, duplicate-record prevention, and Pareto calculation deterministically; it does NOT prove real-LLM quality or savings.'
      or ('Live evaluation executed against real backend (' .. strong_id .. ' / ' .. cheap_id .. ') with executable test verification.'),
    policies = policy_results,
    pareto_frontier = pf,
    excluded_incomplete_cost_policies = pf_excl_cost,
    excluded_incomplete_taskset_policies = pf_excl_taskset,
    eval_pareto_frontier = epf,
    eval_excluded_incomplete_cost_policies = epf_excl_cost,
    eval_excluded_incomplete_taskset_policies = epf_excl_taskset,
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
  local function fmt_pct(v)
    if tonumber(v) ~= nil then
      return string.format('%d%%', math.floor(v * 100 + 0.5))
    end
    return 'n/a'
  end
  local lines = {
    '# Counterfactual Execution Routing Evaluation Report',
    '',
    string.format('- **Mode**: `%s` (`live_executed = %s`, `backend = %s`, `workflow_mode = %s`, `branch_workflow_mode = %s`)',
      tostring(report.mode), tostring(report.live_executed), tostring(report.backend_type),
      tostring(report.workflow_mode or 'isolated'), tostring(report.branch_workflow_mode or 'match')),
    string.format('- **Models**: strong=`%s`, cheap=`%s`', tostring(report.strong_model), tostring(report.cheap_model)),
    string.format('- **Target tasks**: %s', table.concat(report.selected_tasks or {}, ', ')),
    string.format('- **Comparison status**: `%s`', tostring(report.comparison_status or 'complete')),
  }
  if report.budget then
    local b = report.budget
    local cap_str = b.max_credits
        and string.format('%.3f / %.3f credits [%s] (remaining: %.3f, overshoot: %.3f, blocked pre-call: %d)',
          b.spent_credits or 0, b.max_credits, tostring(b.budget_type or 'soft_budget_pre_call_gated'),
          b.remaining_credits or 0, b.overshoot_credits or 0, b.pre_call_blocked_requests or 0)
      or string.format('%.3f credits (unbounded)', b.spent_credits or 0)
    if b.stopped_by_untracked_cost then
      cap_str = cap_str .. string.format(' — **ABORTED (UNTRACKED COST)** (%d task(s) skipped: %s)', b.tasks_skipped or 0, tostring(b.stop_reason or 'untracked'))
    elseif b.stopped_by_budget then
      cap_str = cap_str .. string.format(' — **STOPPED BY SOFT BUDGET** (%d task(s) skipped: %s)', b.tasks_skipped or 0, tostring(b.stop_reason or 'limit'))
    end
    table.insert(lines, '- **Total Run Budget (incl. Counterfactual eval)**: ' .. cap_str)
  end
  table.insert(lines, string.format('- **Official Pareto frontier (all target tasks, identical task set required)**: %s',
    #(report.pareto_frontier or {}) > 0 and table.concat(report.pareto_frontier, ', ') or '(none — no eligible complete-taskset monetary policies)'))
  table.insert(lines, string.format('- **Official Pareto frontier (held-out eval split)**: %s',
    #(report.eval_pareto_frontier or {}) > 0 and table.concat(report.eval_pareto_frontier, ', ') or '(none — incomplete/unmatched eval split)'))
  if #(report.excluded_incomplete_taskset_policies or {}) > 0 then
    table.insert(lines, '- **Excluded from official Pareto (incomplete/different task set)**: ' .. table.concat(report.excluded_incomplete_taskset_policies, ', '))
  end
  if #(report.excluded_incomplete_cost_policies or {}) > 0 then
    table.insert(lines, '- **Excluded from official Pareto (incomplete/unknown cost)**: ' .. table.concat(report.excluded_incomplete_cost_policies, ', '))
  end
  table.insert(lines, '- **Note**: ' .. tostring(report.honesty_note or ''))
  table.insert(lines, '')
  table.insert(lines, '## Overall Comparison (Official Complete vs. Incomplete Policies Separated)')
  table.insert(lines, '')
  table.insert(lines, '| Policy | Completed Tasks | Pass | Success% | Avg Q | Eval Q | Cost Status | Primary Cr | Eval Cr | Total Cr | Cr/Success | Budget Stop |')
  table.insert(lines, '|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---|')
  for _, p in ipairs(report.policies or {}) do
    table.insert(lines, string.format(
      '| %s | %d/%d | %d/%d | %s | %.2f | %.2f | %s | %s | %s | %s | %s | %s |',
      p.policy_id,
      #(p.completed_task_ids or {}),
      #(report.selected_tasks or {}),
      p.tasks_passed,
      p.tasks_total,
      fmt_pct(p.success_rate),
      p.avg_quality,
      p.eval and p.eval.avg_quality or 0,
      tostring(p.cost_status or 'unknown'),
      fmt_cr(p.total_monetary_credits, p.cost_status),
      fmt_cr(p.eval_credits, p.cost_status),
      fmt_cr(p.total_with_eval_credits, p.cost_status),
      p.cost_per_success_credits and string.format('%.3f', p.cost_per_success_credits) or 'n/a',
      p.stopped_by_budget and 'yes' or 'no'
    ))
  end

  if report.provisional_common_comparison then
    local pc = report.provisional_common_comparison
    table.insert(lines, '')
    table.insert(lines, '## Provisional Comparison on Shared Completed Tasks Only')
    table.insert(lines, '')
    table.insert(lines, '- ' .. tostring(pc.note))
    table.insert(lines, '- **Provisional Pareto (shared tasks)**: ' .. (#(pc.pareto_frontier or {}) > 0 and table.concat(pc.pareto_frontier, ', ') or '(none)'))
    table.insert(lines, '')
    table.insert(lines, '| Policy | Shared Tasks | Pass | Avg Q | Warmup Cr | Eval Cr | Total Cr | Cr/Success |')
    table.insert(lines, '|---|---:|---:|---:|---:|---:|---:|---:|')
    for _, pp in ipairs(pc.policies or {}) do
      table.insert(lines, string.format(
        '| %s | %d | %d/%d | %.2f | %s | %s | %s | %s |',
        pp.policy_id,
        pp.tasks_total,
        pp.tasks_passed,
        pp.tasks_total,
        pp.avg_quality,
        pp.warmup and pp.warmup.total_with_eval_credits and string.format('%.3f', pp.warmup.total_with_eval_credits) or 'n/a',
        pp.eval and pp.eval.total_with_eval_credits and string.format('%.3f', pp.eval.total_with_eval_credits) or 'n/a',
        fmt_cr(pp.total_with_eval_credits, pp.cost_status),
        pp.cost_per_success_credits and string.format('%.3f', pp.cost_per_success_credits) or 'n/a'
      ))
    end
  end

  table.insert(lines, '')
  table.insert(lines, '## Stage Breakdown (Credits)')
  table.insert(lines, '')
  table.insert(lines, '| Policy | Director | Planning | Execution | Consultation | Review | Counterfactual Eval |')
  table.insert(lines, '|---|---:|---:|---:|---:|---:|---:|')
  for _, p in ipairs(report.policies or {}) do
    local st = p.by_stage or {}
    local function sc(k)
      local e = st[k]
      if not e then
        return '0.000'
      end
      return e.credits ~= nil and string.format('%.3f', e.credits) or 'n/a'
    end
    table.insert(lines, string.format('| %s | %s | %s | %s | %s | %s | %s |',
      p.policy_id, sc('director'), sc('planning'), sc('execution'), sc('consultation'), sc('review'), sc('counterfactual_eval')))
  end

  table.insert(lines, '')
  table.insert(lines, '## Mechanism Cost & Effect (Consultation / Delegation / Transitions / Retries)')
  table.insert(lines, '')
  table.insert(lines, '| Policy | Consult (n / Cr / Pass%) | Delegation (worker req / specs / W+L Cr / Pass%) | Transitions (n / cache inv / Pass%) | Retries (n / est Cr / Pass%) | Eval (branches / Cr) |')
  table.insert(lines, '|---|---|---|---|---|---|')
  for _, p in ipairs(report.policies or {}) do
    local ef = p.effects or {}
    local c = ef.consultation or {}
    local d = ef.delegation or {}
    local tr = ef.transitions or {}
    local rt = ef.retries or {}
    table.insert(lines, string.format(
      '| %s | %d / %s / %s | %d / %d / %s+%s / %s | %d / %d / %s | %d / %s / %s | %d / %s |',
      p.policy_id,
      c.count or 0,
      c.credits and string.format('%.3f', c.credits) or 'n/a',
      fmt_pct(c.success_rate),
      d.worker_requests or 0,
      d.assignment_specs or 0,
      d.worker_credits and string.format('%.3f', d.worker_credits) or 'n/a',
      d.lead_credits and string.format('%.3f', d.lead_credits) or 'n/a',
      fmt_pct(d.success_rate),
      tr.count or 0,
      tr.cache_invalidations or 0,
      fmt_pct(tr.success_rate),
      rt.count or 0,
      rt.estimated_credits and string.format('%.3f', rt.estimated_credits) or 'n/a',
      fmt_pct(rt.success_rate),
      p.eval_branches_run or 0,
      fmt_cr(p.eval_credits, p.cost_status)
    ))
  end

  table.insert(lines, '')
  table.insert(lines, '## Model & Role Breakdown')
  table.insert(lines, '')
  for _, p in ipairs(report.policies or {}) do
    local mparts, rparts = {}, {}
    local mkeys = vim.tbl_keys(p.by_model or {})
    table.sort(mkeys)
    for _, mk in ipairs(mkeys) do
      local mv = p.by_model[mk]
      table.insert(mparts, string.format('`%s`: %d req / %s', mk, mv.requests or 0, mv.credits and string.format('%.3fcr', mv.credits) or 'n/a'))
    end
    local rkeys = vim.tbl_keys(p.by_role or {})
    table.sort(rkeys)
    for _, rk in ipairs(rkeys) do
      local rv = p.by_role[rk]
      table.insert(rparts, string.format('`%s`: %d req / %s', rk, rv.requests or 0, rv.credits and string.format('%.3fcr', rv.credits) or 'n/a'))
    end
    table.insert(lines, string.format('- **%s** — Models: %s · Roles: %s',
      p.policy_id,
      #mparts > 0 and table.concat(mparts, ', ') or 'none',
      #rparts > 0 and table.concat(rparts, ', ') or 'none'))
  end
  table.insert(lines, '')
  return table.concat(lines, '\n')
end

return M
