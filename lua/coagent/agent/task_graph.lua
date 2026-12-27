--- Versioned Task Graph Schema, Safe Condition Evaluator, Validator & Diff
--- for coagent.nvim.
---
--- Separation of responsibilities:
---   - `TaskSpec` (`task_spec.lua`): WHAT should be achieved (user intent,
---     constraints, acceptance criteria).
---   - `TaskGraph` (`task_graph.lua`): HOW work is structured into explicit
---     nodes, dependencies, verification gates, bounded cycles, and approvals.
---
--- Safety invariants:
---   1. LLM-generated graphs are NEVER executed without passing `M.validate()`.
---   2. Edge conditions NEVER execute arbitrary Lua code (strict enum + safe
---      structured field/operator comparisons only).
---   3. Every cycle MUST carry an explicit finite bound (`max_traversals`).
---   4. Graphs can NEVER escalate permissions, tools, roles, or budgets beyond
---      existing Controller/session/user limits.
---   5. Consultation/explanation intents cannot be silently turned into
---      mutating execution nodes.
local util = require('coagent.core.util')

local M = {}

M.VERSION = 1

M.NODE_TYPES = { 'agent', 'verify', 'decision', 'approval', 'terminal' }
local VALID_NODE_TYPE = {}
for _, t in ipairs(M.NODE_TYPES) do
  VALID_NODE_TYPE[t] = true
end

M.VALID_ROLES = {
  single = true,
  lead = true,
  consultative = true,
  explorer = true,
  builder = true,
  advisor = true,
}

M.VALID_EFFORTS = {
  low = true,
  medium = true,
  high = true,
  xhigh = true,
  off = true,
}

M.STRING_CONDITIONS = {
  always = true,
  default = true,
  success = true,
  failure = true,
  verified = true,
  unverified = true,
  goal_achieved = true,
  goal_not_achieved = true,
  hypothesis_supported = true,
  hypothesis_refuted = true,
  inconclusive = true,
  retryable = true,
  approved = true,
  rejected = true,
}

M.SAFE_COMPARE_FIELDS = {
  exit_code = true,
  passed = true,
  failed = true,
  attempt = true,
  decision = true,
  failure_type = true,
  execution_status = true,
  verification_status = true,
  goal_status = true,
}

M.SAFE_COMPARE_OPS = {
  eq = true,
  ne = true,
  gt = true,
  gte = true,
  lt = true,
  lte = true,
  ['in'] = true,
}

local FORBIDDEN_ESCALATION_KEYS = {
  'allow_tools',
  'allowed_tools',
  'grant_permissions',
  'bypass_sandbox',
  'bypass_permissions',
  'mode_override',
  'permission_mode',
}

local NON_EXEC_INTENTS = {
  consultation = true,
  explanation = true,
}

local DEFAULT_MAX_NODES = 20
local DEFAULT_MAX_ATTEMPTS = 3
local DEFAULT_MAX_CYCLE_TRAVERSALS = 3

---@param v any
---@param max_bytes integer
---@return string?
local function clean_str(v, max_bytes)
  if type(v) ~= 'string' then
    return nil
  end
  local s = vim.trim(v:gsub('\r', ''))
  if s == '' then
    return nil
  end
  if #s > max_bytes then
    s = util.truncate_middle(s, max_bytes)
  end
  return s
end

---@param v any
---@param max_items integer?
---@return string[]
local function clean_str_list(v, max_items)
  local out, seen = {}, {}
  if type(v) ~= 'table' then
    return out
  end
  local cap = max_items or 20
  for _, item in ipairs(v) do
    local s = clean_str(item, 600)
    if s and not seen[s] then
      seen[s] = true
      table.insert(out, s)
      if #out >= cap then
        break
      end
    end
  end
  return out
end

--- Validate a single condition (safe enum, `decision:<label>`, or structured comparison).
---@param cond any
---@return any? normalized, string? err
function M.validate_condition(cond)
  if cond == nil then
    return 'success', nil
  end
  if type(cond) == 'string' then
    local c = vim.trim(cond)
    if M.STRING_CONDITIONS[c] then
      return c, nil
    end
    local dec = c:match('^decision:([%w_%-]+)$')
    if dec then
      return 'decision:' .. dec, nil
    end
    return nil, 'unsupported or unsafe edge condition: ' .. tostring(cond)
  end
  if type(cond) == 'table' and not vim.islist(cond) then
    local field = type(cond.field) == 'string' and vim.trim(cond.field) or ''
    local is_metric = field:match('^metric%.([%w_%-]+)$') ~= nil
    if not M.SAFE_COMPARE_FIELDS[field] and not is_metric then
      return nil, 'unsupported condition field: ' .. tostring(cond.field)
    end
    local op = type(cond.op) == 'string' and vim.trim(cond.op):lower() or ''
    if not M.SAFE_COMPARE_OPS[op] then
      return nil, 'unsupported condition operator: ' .. tostring(cond.op)
    end
    if cond.value == nil then
      return nil, 'condition comparison requires value'
    end
    if op == 'in' and type(cond.value) ~= 'table' then
      return nil, 'operator "in" requires a list value'
    end
    if (op == 'gt' or op == 'gte' or op == 'lt' or op == 'lte') and type(cond.value) ~= 'number' then
      return nil, 'numeric operator "' .. op .. '" requires a number value'
    end
    return {
      field = field,
      op = op,
      value = vim.deepcopy(cond.value),
    }, nil
  end
  return nil, 'edge condition must be a safe enum string or structured comparison object'
end

--- Deterministic signature for a validated condition (for ambiguity checks).
---@param cond any
---@return string
function M.condition_key(cond)
  if type(cond) == 'string' then
    return cond
  end
  if type(cond) == 'table' then
    return string.format('%s:%s:%s', tostring(cond.field), tostring(cond.op), vim.json.encode(cond.value))
  end
  return tostring(cond)
end

--- Extract a safe field value from a structured execution result / context.
---@param field string
---@param result table?
---@param ctx table?
---@return any
local function read_cond_field(field, result, ctx)
  result = result or {}
  ctx = ctx or {}
  if field == 'decision' then
    return ctx.decision or result.decision
  elseif field == 'execution_status' or field == 'verification_status' or field == 'goal_status' or field == 'failure_type' or field == 'attempt' then
    return result[field]
  elseif field == 'exit_code' or field == 'passed' or field == 'failed' then
    for i = #(result.evidence or {}), 1, -1 do
      local e = result.evidence[i]
      if e.provenance == 'deterministic' and e[field] ~= nil then
        return e[field]
      end
    end
    return nil
  end
  local mname = field:match('^metric%.([%w_%-]+)$')
  if mname then
    if type(ctx.metrics) == 'table' and ctx.metrics[mname] ~= nil then
      return ctx.metrics[mname]
    end
    for i = #(result.evidence or {}), 1, -1 do
      local e = result.evidence[i]
      if e.provenance == 'deterministic' and type(e.metrics) == 'table' and e.metrics[mname] ~= nil then
        return e.metrics[mname]
      end
    end
  end
  return nil
end

--- Evaluate a validated safe condition against a node's execution result.
---@param cond any
---@param result table?
---@param ctx {decision:string?, approved:boolean?, metrics:table?}?
---@return boolean
function M.eval_condition(cond, result, ctx)
  result = result or {}
  ctx = ctx or {}
  if type(cond) == 'string' then
    if cond == 'always' or cond == 'default' then
      return true
    elseif cond == 'success' then
      return result.execution_status == 'completed'
        and result.verification_status ~= 'failed'
        and result.goal_status ~= 'not_achieved'
    elseif cond == 'failure' then
      return result.execution_status == 'failed'
        or result.execution_status == 'blocked'
        or result.verification_status == 'failed'
    elseif cond == 'verified' then
      return result.verification_status == 'passed' and result.objective_verified ~= false
    elseif cond == 'unverified' then
      return result.verification_status == 'unverified'
    elseif cond == 'goal_achieved' then
      return result.goal_status == 'achieved' or result.goal_status == 'hypothesis_supported'
    elseif cond == 'goal_not_achieved' then
      return result.goal_status == 'not_achieved'
    elseif cond == 'hypothesis_supported' then
      return result.goal_status == 'hypothesis_supported'
    elseif cond == 'hypothesis_refuted' then
      return result.goal_status == 'hypothesis_refuted'
    elseif cond == 'inconclusive' then
      return result.goal_status == 'inconclusive' or result.verification_status == 'inconclusive'
    elseif cond == 'retryable' then
      return result.retryable == true
    elseif cond == 'approved' then
      return ctx.approved == true
    elseif cond == 'rejected' then
      return ctx.approved == false
    end
    local dec = cond:match('^decision:([%w_%-]+)$')
    if dec then
      local actual = tostring(ctx.decision or result.decision or ''):lower()
      return actual == dec:lower()
    end
    return false
  elseif type(cond) == 'table' then
    local val = read_cond_field(cond.field, result, ctx)
    if val == nil then
      return false
    end
    local op, target = cond.op, cond.value
    if op == 'eq' then
      return val == target
    elseif op == 'ne' then
      return val ~= target
    elseif op == 'in' then
      for _, item in ipairs(target) do
        if val == item then
          return true
        end
      end
      return false
    elseif type(val) == 'number' and type(target) == 'number' then
      if op == 'gt' then
        return val > target
      elseif op == 'gte' then
        return val >= target
      elseif op == 'lt' then
        return val < target
      elseif op == 'lte' then
        return val <= target
      end
    end
  end
  return false
end

--- Validate a budget table and ensure it never exceeds parent/controller caps.
---@param raw any
---@param caps {max_tokens:number?, max_credits:number?, max_duration_ms:number?}?
---@param label string
---@return table? budget, string? err
local function validate_budget(raw, caps, label)
  if raw == nil then
    return nil, nil
  end
  if type(raw) ~= 'table' or vim.islist(raw) then
    return nil, label .. ' budget must be an object'
  end
  local b = {}
  for _, field in ipairs({ 'max_tokens', 'max_credits', 'max_duration_ms' }) do
    if raw[field] ~= nil then
      local n = tonumber(raw[field])
      if not n or n <= 0 then
        return nil, string.format('%s budget.%s must be a positive number', label, field)
      end
      if caps and caps[field] and n > caps[field] then
        return nil, string.format('%s budget.%s (%s) exceeds configured limit (%s)', label, field, tostring(n), tostring(caps[field]))
      end
      b[field] = n
    end
  end
  return next(b) ~= nil and b or nil, nil
end

--- Validate verification spec entries on a node.
---@param raw any
---@param node_id string
---@return table[]? specs, string? err
local function validate_verifications(raw, node_id)
  if raw == nil then
    return {}, nil
  end
  if type(raw) ~= 'table' then
    return nil, string.format('node %s verification must be a list', node_id)
  end
  local out = {}
  for i, item in ipairs(raw) do
    if type(item) == 'string' then
      local s = clean_str(item, 400)
      if s then
        table.insert(out, { type = 'criterion', description = s })
      end
    elseif type(item) == 'table' then
      local vtype = type(item.type) == 'string' and vim.trim(item.type):lower() or 'criterion'
      if vtype == 'command' or vtype == 'test_suite' or vtype == 'build' then
        local cmd = clean_str(item.command, 600)
        if not cmd then
          return nil, string.format('node %s verification[%d] of type %s requires command', node_id, i, vtype)
        end
        table.insert(out, {
          type = vtype,
          command = cmd,
          expect_exit = item.expect_exit ~= nil and tonumber(item.expect_exit) or 0,
          description = clean_str(item.description, 300),
        })
      elseif vtype == 'artifact' then
        local p = clean_str(item.path, 400)
        if not p then
          return nil, string.format('node %s verification[%d] of type artifact requires path', node_id, i)
        end
        table.insert(out, {
          type = 'artifact',
          path = p,
          non_empty = item.non_empty ~= false,
          description = clean_str(item.description, 300),
        })
      elseif vtype == 'research_ledger' then
        table.insert(out, {
          type = 'research_ledger',
          expect = clean_str(item.expect, 80) or 'evidence_or_hypothesis',
          hypothesis_id = clean_str(item.hypothesis_id, 40),
          description = clean_str(item.description, 300),
        })
      elseif vtype == 'criterion' then
        local d = clean_str(item.description or item.text, 400)
        if d then
          table.insert(out, { type = 'criterion', description = d })
        end
      else
        return nil, string.format('node %s verification[%d] has unsupported type: %s', node_id, i, tostring(item.type))
      end
    end
  end
  return out, nil
end

--- Validate and normalize a Task Graph object before execution.
---@param raw any
---@param opts {max_nodes:integer?, max_node_attempts:integer?, max_task_tokens:number?, max_task_credits:number?, max_duration_ms:number?, allowed_models:string[]?, session_readonly:boolean?, approved_constraints:string[]?, source_intent:string?}?
---@return table? graph, string[]? errors
function M.validate(raw, opts)
  opts = opts or {}
  local errors = {}
  local function fail(msg)
    table.insert(errors, msg)
  end

  if type(raw) ~= 'table' or vim.islist(raw) then
    return nil, { 'Task Graph must be a JSON object' }
  end

  -- Check forbidden escalation keys at graph root
  for _, fk in ipairs(FORBIDDEN_ESCALATION_KEYS) do
    if raw[fk] ~= nil then
      fail('graph must not specify privilege-escalation key: ' .. fk)
    end
  end

  local version = raw.version
  if version ~= nil and version ~= M.VERSION then
    fail('unsupported Task Graph version: ' .. tostring(version))
  end

  local objective = clean_str(raw.objective, 1500)
  if not objective then
    fail('Task Graph requires a non-empty objective')
  end

  if type(raw.nodes) ~= 'table' or #raw.nodes == 0 then
    fail('Task Graph requires a non-empty nodes list')
    return nil, errors
  end

  local max_nodes = math.max(1, tonumber(opts.max_nodes) or DEFAULT_MAX_NODES)
  if #raw.nodes > max_nodes then
    fail(string.format('Task Graph has %d nodes, exceeding max_nodes (%d)', #raw.nodes, max_nodes))
  end

  local caps = {
    max_tokens = opts.max_task_tokens,
    max_credits = opts.max_task_credits,
    max_duration_ms = opts.max_duration_ms,
  }
  local g_budget, g_berr = validate_budget(raw.budget, caps, 'graph')
  if g_berr then
    fail(g_berr)
  end

  local allowed_set = nil
  if type(opts.allowed_models) == 'table' and #opts.allowed_models > 0 then
    allowed_set = {}
    for _, m in ipairs(opts.allowed_models) do
      allowed_set[m] = true
    end
  end

  local source_intent = clean_str(raw.source_intent or opts.source_intent, 40) or 'execution'
  local constraints = clean_str_list(raw.constraints, 30)

  -- Ensure user-approved immutable constraints were not dropped
  if type(opts.approved_constraints) == 'table' and #opts.approved_constraints > 0 then
    local have = {}
    for _, c in ipairs(constraints) do
      have[c] = true
    end
    for _, req in ipairs(opts.approved_constraints) do
      if type(req) == 'string' and vim.trim(req) ~= '' and not have[vim.trim(req)] then
        fail('graph dropped user-approved constraint: ' .. vim.trim(req))
      end
    end
  end

  local default_runtime = clean_str(raw.default_runtime, 64)
  if default_runtime then
    default_runtime = default_runtime:lower()
    local Runtime = require('coagent.runtime')
    local rt = Runtime.get(default_runtime)
    if not rt then
      fail('graph default_runtime is unknown: ' .. tostring(default_runtime))
    elseif rt.held then
      fail('graph default_runtime is held and cannot be used: ' .. tostring(default_runtime))
    elseif opts.config then
      local ok_pol, perr = Runtime.check_policy(default_runtime, opts.config, { workspace_root = opts.workspace_root })
      if not ok_pol then
        fail('graph default_runtime ' .. default_runtime .. ' blocked by policy: ' .. tostring(perr))
      end
    end
  end

  local max_concurrency = 1
  if raw.max_concurrency ~= nil then
    local mc = tonumber(raw.max_concurrency)
    if not mc or mc < 1 or mc > 4 then
      fail('graph max_concurrency must be an integer in [1, 4]')
    else
      max_concurrency = math.floor(mc)
    end
  end

  local default_max_att = math.max(1, tonumber(opts.max_node_attempts) or DEFAULT_MAX_ATTEMPTS)
  local nodes = {}
  local node_map = {}

  for idx, n in ipairs(raw.nodes) do
    if type(n) ~= 'table' or vim.islist(n) then
      fail(string.format('node[%d] must be an object', idx))
    else
      for _, fk in ipairs(FORBIDDEN_ESCALATION_KEYS) do
        if n[fk] ~= nil then
          fail(string.format('node[%d] must not specify privilege-escalation key: %s', idx, fk))
        end
      end
      local id = clean_str(n.id, 64)
      if not id or not id:match('^[%w_%-]+$') then
        fail(string.format('node[%d] has invalid id: %s', idx, tostring(n.id)))
      elseif node_map[id] then
        fail('duplicate node id: ' .. id)
      else
        local ntype = clean_str(n.type, 32) or 'agent'
        ntype = ntype:lower()
        if not VALID_NODE_TYPE[ntype] then
          fail(string.format('node %s has unsupported type: %s', id, tostring(n.type)))
        end
        local task = clean_str(n.task, 4000)
        if ntype == 'agent' and not task then
          fail(string.format('agent node %s requires a non-empty task', id))
        end
        local role = clean_str(n.role, 32)
        if role then
          role = role:lower()
          if not M.VALID_ROLES[role] then
            fail(string.format('node %s has unsupported role: %s', id, tostring(n.role)))
          end
        end
        local model = clean_str(n.model, 120)
        if model and allowed_set and not allowed_set[model] then
          fail(string.format('node %s model "%s" is not in allowed_models', id, model))
        end
        local effort = clean_str(n.effort, 20)
        if effort then
          effort = effort:lower()
          if not M.VALID_EFFORTS[effort] then
            fail(string.format('node %s has unsupported effort: %s', id, tostring(n.effort)))
          end
        end
        local max_attempts = default_max_att
        if n.max_attempts ~= nil then
          local ma = tonumber(n.max_attempts)
          if not ma or ma < 1 or ma > 20 then
            fail(string.format('node %s max_attempts must be in [1, 20]', id))
          else
            max_attempts = math.floor(ma)
          end
        end
        local nb, nberr = validate_budget(n.budget, caps, 'node ' .. id)
        if nberr then
          fail(nberr)
        end
        local verifs, verr = validate_verifications(n.verification, id)
        if verr then
          fail(verr)
        end

        local readonly = n.readonly == true
        local node_runtime = clean_str(n.runtime, 64)
        if node_runtime then
          node_runtime = node_runtime:lower()
          local Runtime = require('coagent.runtime')
          local rt = Runtime.get(node_runtime)
          if not rt then
            fail(string.format('node %s specifies unknown runtime: %s', id, tostring(node_runtime)))
          elseif rt.held then
            fail(string.format('node %s specifies held runtime: %s', id, tostring(node_runtime)))
          elseif opts.config then
            local ok_pol, perr = Runtime.check_policy(node_runtime, opts.config, {
              readonly = readonly,
              workspace_root = opts.workspace_root,
            })
            if not ok_pol then
              fail(string.format('node %s runtime %s blocked by policy: %s', id, node_runtime, tostring(perr)))
            end
          end
        end
        local isolation = clean_str(n.isolation, 24)
        if isolation then
          isolation = isolation:lower()
          if isolation ~= 'shared' and isolation ~= 'worktree' then
            fail(string.format('node %s has unsupported isolation: %s (expected shared | worktree)', id, tostring(isolation)))
          end
        end
        local parallel_group = clean_str(n.parallel_group, 64)
        if ntype == 'agent' and NON_EXEC_INTENTS[source_intent] and not readonly then
          fail(string.format('node %s cannot be a mutating agent node when source_intent is "%s" (mark readonly=true or avoid graph execution)', id, source_intent))
        end
        if ntype == 'agent' and opts.session_readonly == true and not readonly then
          fail(string.format('node %s requires write access but session is readonly', id))
        end

        local node = {
          id = id,
          type = ntype,
          title = clean_str(n.title, 140) or clean_str(task, 100) or id,
          task = task,
          depends_on = clean_str_list(n.depends_on, 20),
          inputs = clean_str_list(n.inputs, 20),
          outputs = clean_str_list(n.outputs, 20),
          role = role,
          model = model,
          effort = effort,
          runtime = node_runtime,
          isolation = isolation,
          parallel_group = parallel_group,
          timeout_ms = tonumber(n.timeout_ms),
          idle_timeout_ms = (n.idle_timeout_ms ~= nil) and tonumber(n.idle_timeout_ms) or nil,
          tool_idle_timeout_ms = (n.tool_idle_timeout_ms ~= nil) and tonumber(n.tool_idle_timeout_ms) or nil,
          approval_timeout_ms = tonumber(n.approval_timeout_ms),
          acceptance_criteria = clean_str_list(n.acceptance_criteria, 20),
          verification = verifs or {},
          approval_required = n.approval_required == true,
          approval_prompt = clean_str(n.approval_prompt, 500),
          decision_options = clean_str_list(n.decision_options, 12),
          max_attempts = max_attempts,
          budget = nb,
          readonly = readonly,
          research_stage = clean_str(n.research_stage, 60),
        }
        table.insert(nodes, node)
        node_map[id] = node
      end
    end
  end

  if #errors > 0 then
    return nil, errors
  end

  -- Validate depends_on references
  for _, n in ipairs(nodes) do
    for _, dep in ipairs(n.depends_on) do
      if not node_map[dep] then
        fail(string.format('node %s depends_on unknown node: %s', n.id, dep))
      elseif dep == n.id then
        fail(string.format('node %s cannot depend on itself', n.id))
      end
    end
  end

  -- Validate edges
  local edges = {}
  local out_edges = {}
  local in_edges = {}
  for _, n in ipairs(nodes) do
    out_edges[n.id] = {}
    in_edges[n.id] = {}
  end

  for idx, e in ipairs(raw.edges or {}) do
    if type(e) ~= 'table' or vim.islist(e) then
      fail(string.format('edge[%d] must be an object', idx))
    else
      local from_id = clean_str(e.from, 64)
      local to_id = clean_str(e.to, 64)
      if not from_id or not node_map[from_id] then
        fail(string.format('edge[%d] references unknown from node: %s', idx, tostring(e.from)))
      end
      if not to_id or not node_map[to_id] then
        fail(string.format('edge[%d] references unknown to node: %s', idx, tostring(e.to)))
      end
      local cond, cerr = M.validate_condition(e.condition)
      if cerr then
        fail(string.format('edge[%d] (%s->%s): %s', idx, tostring(from_id), tostring(to_id), cerr))
      end
      local max_trav = nil
      if e.max_traversals ~= nil then
        local mt = tonumber(e.max_traversals)
        if not mt or mt < 1 or mt > 20 then
          fail(string.format('edge[%d] max_traversals must be in [1, 20]', idx))
        else
          max_trav = math.floor(mt)
        end
      end
      if from_id == to_id and not max_trav then
        fail(string.format('self-loop edge %s->%s requires max_traversals', from_id, to_id))
      end
      if from_id and to_id and node_map[from_id] and node_map[to_id] and cond then
        local edge = {
          from = from_id,
          to = to_id,
          condition = cond,
          priority = tonumber(e.priority) or idx,
          max_traversals = max_trav,
          label = clean_str(e.label, 80),
        }
        table.insert(edges, edge)
        table.insert(out_edges[from_id], edge)
        table.insert(in_edges[to_id], edge)
      end
    end
  end

  if #errors > 0 then
    return nil, errors
  end

  -- Check ambiguous branching: duplicate condition+priority on outgoing edges
  -- to DIFFERENT targets (fan-out to same condition with distinct priorities or
  -- non-conflicting parallel targets is allowed only when conditions are distinct
  -- or marked explicit fan-out via depends_on; duplicate identical conditions on
  -- decision/branching nodes without distinct priority is rejected).
  for _, n in ipairs(nodes) do
    local oe = out_edges[n.id]
    if #oe > 1 then
      local seen_cond_prio = {}
      for _, e in ipairs(oe) do
        local ck = M.condition_key(e.condition)
        local key = ck .. '@' .. tostring(e.priority)
        -- Allow multiple 'always'/'success' fan-out edges to different nodes ONLY if
        -- not a decision/approval node; on decision/approval or duplicate condition
        -- with same priority, reject ambiguity!
        if seen_cond_prio[ck] and (n.type == 'decision' or n.type == 'approval' or seen_cond_prio[key]) then
          fail(string.format('ambiguous outgoing edges from node %s for condition "%s" (specify distinct conditions or priorities)', n.id, ck))
        end
        seen_cond_prio[ck] = true
        seen_cond_prio[key] = true
      end
    end
  end

  -- Determine entry nodes (ignoring bounded cycle back-edges when inferring roots)
  local entry_nodes = clean_str_list(raw.entry_nodes, 20)
  if #entry_nodes > 0 then
    for _, eid in ipairs(entry_nodes) do
      if not node_map[eid] then
        fail('entry_nodes contains unknown node: ' .. eid)
      end
    end
  else
    for _, n in ipairs(nodes) do
      local non_back = 0
      for _, ie in ipairs(in_edges[n.id]) do
        if ie.max_traversals == nil then
          non_back = non_back + 1
        end
      end
      if non_back == 0 and #n.depends_on == 0 then
        table.insert(entry_nodes, n.id)
      end
    end
  end
  if #entry_nodes == 0 then
    fail('Task Graph has no entry node (all nodes have incoming dependencies; specify entry_nodes or remove cycle on start node)')
  end

  if #errors > 0 then
    return nil, errors
  end

  -- Build adjacency combining edges + depends_on (dep -> node)
  local adj = {}
  for _, n in ipairs(nodes) do
    adj[n.id] = {}
  end
  for _, e in ipairs(edges) do
    table.insert(adj[e.from], { to = e.to, edge = e })
  end
  for _, n in ipairs(nodes) do
    for _, dep in ipairs(n.depends_on) do
      table.insert(adj[dep], { to = n.id, edge = nil })
    end
  end

  -- Reachability check (BFS from entry_nodes)
  local reachable = {}
  local queue = {}
  for _, eid in ipairs(entry_nodes) do
    if not reachable[eid] then
      reachable[eid] = true
      table.insert(queue, eid)
    end
  end
  local qi = 1
  while qi <= #queue do
    local cur = queue[qi]
    qi = qi + 1
    for _, step in ipairs(adj[cur] or {}) do
      if not reachable[step.to] then
        reachable[step.to] = true
        table.insert(queue, step.to)
      end
    end
  end
  for _, n in ipairs(nodes) do
    if not reachable[n.id] then
      fail('unreachable node in Task Graph: ' .. n.id)
    end
  end

  -- Termination check: must have at least one terminal node OR sink node (no outgoing edges)
  local has_exit = false
  for _, n in ipairs(nodes) do
    if n.type == 'terminal' or #out_edges[n.id] == 0 then
      has_exit = true
      break
    end
  end
  if not has_exit then
    fail('Task Graph has no termination point (add a terminal node or sink node)')
  end

  -- Cycle detection (DFS): every cycle MUST contain at least one edge with
  -- explicit finite `max_traversals` (depends_on-only cycles are always invalid!)
  local color = {} -- 0/nil = white, 1 = gray, 2 = black
  local stack_edges = {}
  local stack_nodes = {}

  local function dfs(u)
    color[u] = 1
    table.insert(stack_nodes, u)
    for _, step in ipairs(adj[u] or {}) do
      local v = step.to
      if color[v] == 1 then
        -- Found cycle from v .. u -> v
        local bounded = (step.edge and step.edge.max_traversals ~= nil)
        local only_deps = (step.edge == nil)
        local start_i = nil
        for i = #stack_nodes, 1, -1 do
          if stack_nodes[i] == v then
            start_i = i
            break
          end
        end
        if start_i then
          for i = start_i, #stack_edges do
            local se = stack_edges[i]
            if se then
              only_deps = false
              if se.max_traversals ~= nil then
                bounded = true
              end
            end
          end
        end
        if only_deps then
          fail(string.format('cyclic depends_on dependency involving %s -> %s', u, v))
        elseif not bounded then
          fail(string.format('unbounded cycle detected (%s -> %s): at least one edge in every cycle must set max_traversals', u, v))
        end
      elseif not color[v] then
        table.insert(stack_edges, step.edge or false)
        dfs(v)
        table.remove(stack_edges)
      end
    end
    table.remove(stack_nodes)
    color[u] = 2
  end

  for _, eid in ipairs(entry_nodes) do
    if not color[eid] then
      dfs(eid)
    end
  end

  if #errors > 0 then
    return nil, errors
  end

  local graph = {
    version = M.VERSION,
    graph_id = clean_str(raw.graph_id, 64) or ('G-' .. tostring(os.time()):sub(-6)),
    revision = math.max(1, math.floor(tonumber(raw.revision) or 1)),
    objective = objective,
    source_intent = source_intent,
    default_runtime = default_runtime,
    max_concurrency = max_concurrency,
    entry_nodes = entry_nodes,
    nodes = nodes,
    edges = edges,
    constraints = constraints,
    budget = g_budget,
    max_total_steps = raw.max_total_steps and math.max(1, math.floor(tonumber(raw.max_total_steps))) or nil,
    replan_history = type(raw.replan_history) == 'table' and vim.deepcopy(raw.replan_history) or {},
  }
  return graph, nil
end

--- Parse and validate a Task Graph from raw JSON / model output.
---@param raw string?
---@param opts table?
---@return table? graph, string[]? errors
function M.parse(raw, opts)
  if type(raw) ~= 'string' or vim.trim(raw) == '' then
    return nil, { 'empty graph response' }
  end
  local obj, err = util.extract_json(raw, { 'nodes', 'objective' })
  if not obj then
    obj, err = util.extract_json(raw)
  end
  if not obj then
    return nil, { 'invalid JSON (' .. tostring(err or 'parse failed') .. ')' }
  end
  return M.validate(obj, opts)
end

--- Lookup helpers.
---@param graph table
---@return table<string, table>
function M.node_map(graph)
  local map = {}
  for _, n in ipairs((graph and graph.nodes) or {}) do
    map[n.id] = n
  end
  return map
end

---@param graph table
---@param node_id string
---@return table[]
function M.outgoing_edges(graph, node_id)
  local out = {}
  for _, e in ipairs((graph and graph.edges) or {}) do
    if e.from == node_id then
      table.insert(out, e)
    end
  end
  table.sort(out, function(a, b)
    return (tonumber(a.priority) or 0) < (tonumber(b.priority) or 0)
  end)
  return out
end

--- Compute a human-readable structural diff between two graph revisions.
---@param old_graph table?
---@param new_graph table
---@return {added_nodes:string[], removed_nodes:string[], modified_nodes:string[], added_edges:string[], removed_edges:string[], summary:string}
function M.diff(old_graph, new_graph)
  local old_n = M.node_map(old_graph or {})
  local new_n = M.node_map(new_graph or {})
  local added_nodes, removed_nodes, modified_nodes = {}, {}, {}

  for _, n in ipairs((new_graph and new_graph.nodes) or {}) do
    if not old_n[n.id] then
      table.insert(added_nodes, n.id)
    elseif vim.json.encode(old_n[n.id]) ~= vim.json.encode(n) then
      table.insert(modified_nodes, n.id)
    end
  end
  for _, n in ipairs((old_graph and old_graph.nodes) or {}) do
    if not new_n[n.id] then
      table.insert(removed_nodes, n.id)
    end
  end

  local function edge_set(g)
    local s = {}
    for _, e in ipairs((g and g.edges) or {}) do
      local k = string.format('%s->%s[%s]', e.from, e.to, M.condition_key(e.condition))
      s[k] = true
    end
    return s
  end
  local old_e, new_e = edge_set(old_graph), edge_set(new_graph)
  local added_edges, removed_edges = {}, {}
  for k in pairs(new_e) do
    if not old_e[k] then
      table.insert(added_edges, k)
    end
  end
  for k in pairs(old_e) do
    if not new_e[k] then
      table.insert(removed_edges, k)
    end
  end
  table.sort(added_edges)
  table.sort(removed_edges)

  local parts = {}
  if #added_nodes > 0 then
    table.insert(parts, '+nodes: ' .. table.concat(added_nodes, ', '))
  end
  if #removed_nodes > 0 then
    table.insert(parts, '-nodes: ' .. table.concat(removed_nodes, ', '))
  end
  if #modified_nodes > 0 then
    table.insert(parts, '~nodes: ' .. table.concat(modified_nodes, ', '))
  end
  if #added_edges > 0 then
    table.insert(parts, '+edges: ' .. table.concat(added_edges, ', '))
  end
  if #removed_edges > 0 then
    table.insert(parts, '-edges: ' .. table.concat(removed_edges, ', '))
  end
  return {
    added_nodes = added_nodes,
    removed_nodes = removed_nodes,
    modified_nodes = modified_nodes,
    added_edges = added_edges,
    removed_edges = removed_edges,
    summary = #parts > 0 and table.concat(parts, '; ') or 'no structural changes',
  }
end

--- Build a Research Mode Task Graph template (Phase 6) with bounded
--- hypothesis-refutation / inconclusive cycles and explicit Research Ledger
--- states (`supported | refuted | inconclusive`).
---@param goal string
---@param opts {max_cycles:integer?, max_node_attempts:integer?, require_approval:boolean?}?
---@return table graph
function M.research_template(goal, opts)
  opts = opts or {}
  local max_cycles = math.max(1, tonumber(opts.max_cycles) or DEFAULT_MAX_CYCLE_TRAVERSALS)
  local max_att = math.max(1, tonumber(opts.max_node_attempts) or 2)
  local g = {
    version = M.VERSION,
    graph_id = 'RG-' .. tostring(os.time()):sub(-6),
    revision = 1,
    objective = goal,
    source_intent = 'execution',
    entry_nodes = { 'baseline' },
    nodes = {
      {
        id = 'baseline',
        type = 'agent',
        title = 'Baseline & Research Framing',
        task = 'Inspect Research Ledger (`research.md`), prior experiments, and establish or verify the baseline metrics and active Research Question/Hypotheses for: ' .. goal,
        research_stage = 'baseline_evaluation',
        max_attempts = max_att,
      },
      {
        id = 'experiment',
        type = 'agent',
        title = 'Experiment Design & Execution',
        task = 'Design and run the single most discriminating experiment for the active hypothesis (avoiding duplicate runs), then record objective metrics and Evidence (`EV-*`) in `research.md`.',
        research_stage = 'experiment_execution',
        max_attempts = max_att,
      },
      {
        id = 'evaluate',
        type = 'agent',
        title = 'Evidence & Hypothesis Evaluation',
        task = 'Analyze observed experimental evidence against competing hypotheses, check confounding factors and statistical validity, and update Hypothesis status (`supported` / `refuted` / `inconclusive`) in `research.md`.',
        research_stage = 'hypothesis_evaluation',
        max_attempts = 1,
        verification = { { type = 'research_ledger', expect = 'evidence_or_hypothesis' } },
      },
      {
        id = 'verify_supported',
        type = 'agent',
        title = 'Additional Verification',
        task = 'Run targeted verification / ablation / reproducibility check on the supported hypothesis and record Evidence (`EV-*`).',
        research_stage = 'additional_verification',
        max_attempts = max_att,
      },
      {
        id = 'alternative_hypothesis',
        type = 'agent',
        title = 'Alternative Hypothesis',
        task = 'Record the negative/refuted result as durable insight in `research.md` and formulate a revised discriminating alternative hypothesis.',
        research_stage = 'alternative_hypothesis',
        max_attempts = 1,
      },
      {
        id = 'report',
        type = 'agent',
        title = 'Research Report',
        task = 'Synthesize verified findings, supporting/refuted hypotheses, limitations, and next open questions grounded strictly in `research.md` evidence.',
        research_stage = 'research_report',
        readonly = true,
        max_attempts = 1,
      },
    },
    edges = {
      { from = 'baseline', to = 'experiment', condition = 'success', priority = 1 },
      { from = 'experiment', to = 'evaluate', condition = 'success', priority = 1 },
      { from = 'evaluate', to = 'verify_supported', condition = 'hypothesis_supported', priority = 1 },
      { from = 'evaluate', to = 'alternative_hypothesis', condition = 'hypothesis_refuted', priority = 2, max_traversals = max_cycles },
      { from = 'evaluate', to = 'experiment', condition = 'inconclusive', priority = 3, max_traversals = max_cycles },
      { from = 'evaluate', to = 'report', condition = 'default', priority = 4 },
      { from = 'alternative_hypothesis', to = 'experiment', condition = 'success', priority = 1, max_traversals = max_cycles },
      { from = 'verify_supported', to = 'report', condition = 'always', priority = 1 },
    },
  }
  if opts.require_approval then
    table.insert(g.nodes, 2, {
      id = 'approve_plan',
      type = 'approval',
      title = 'Approve Research Experiment Plan',
      approval_prompt = 'Review baseline findings and approve proceeding to experiment execution.',
    })
    g.edges[1] = { from = 'baseline', to = 'approve_plan', condition = 'success', priority = 1 }
    table.insert(g.edges, 2, { from = 'approve_plan', to = 'experiment', condition = 'approved', priority = 1 })
    table.insert(g.edges, 3, { from = 'approve_plan', to = 'report', condition = 'rejected', priority = 2 })
  end
  local valid, errs = M.validate(g, { max_nodes = 20, max_node_attempts = 5 })
  assert(valid, 'invalid research_template: ' .. table.concat(errs or {}, '; '))
  return valid
end

local STATE_ICON = {
  succeeded = '✓',
  running = '↻',
  ready = '◉',
  pending = '○',
  failed = '✗',
  blocked = '⚠',
  skipped = '–',
  cancelled = '⊘',
}

--- Format the TUI status checklist (Section 21) for Timeline & `/graph status`.
---@param graph table?
---@param run_state table?
---@param opts {budget_pct:number?}?
---@return string
function M.format_status(graph, run_state, opts)
  if type(graph) ~= 'table' then
    return 'No active Task Graph.'
  end
  opts = opts or {}
  run_state = run_state or {}
  local nstates = run_state.node_states or {}
  local attempts = run_state.node_attempts or {}
  local lines = {
    string.format(
      'Task Graph · %s · revision %d%s',
      tostring(graph.graph_id or 'G'),
      tonumber(graph.revision) or 1,
      run_state.state and (' · ' .. tostring(run_state.state)) or ''
    ),
  }
  for _, n in ipairs(graph.nodes or {}) do
    local st = nstates[n.id] or 'pending'
    local icon = STATE_ICON[st] or '○'
    local suffix = ''
    local att = tonumber(attempts[n.id]) or 0
    if st == 'running' or (att > 1 and st ~= 'pending') then
      suffix = string.format(' (attempt %d/%d)', math.max(1, att), tonumber(n.max_attempts) or 1)
    elseif st == 'blocked' then
      suffix = ' (needs user)'
    elseif st == 'failed' then
      local last_fail = run_state.node_last_failure and run_state.node_last_failure[n.id]
      suffix = last_fail and (' (' .. tostring(last_fail) .. ')') or ' (failed)'
    end
    table.insert(lines, string.format('%s %s: %s%s', icon, n.id, tostring(n.title or n.id), suffix))
  end
  if opts.budget_pct ~= nil then
    table.insert(lines, string.format('Budget: %d%% consumed', math.floor(opts.budget_pct + 0.5)))
  elseif run_state.usage and run_state.usage.requests and run_state.usage.requests > 0 then
    local Usage = require('coagent.agent.usage')
    local tok = Usage.tokens(run_state.usage)
    table.insert(lines, string.format('Graph usage: %d req · %s tokens', run_state.usage.requests, Usage.k(tok)))
  end
  if run_state.replan_count and run_state.replan_count > 0 then
    table.insert(lines, string.format('Replans: %d', run_state.replan_count))
  end
  return table.concat(lines, '\n')
end

--- Compact Graph state summary for Task Board / node prompts (never floods context).
---@param graph table?
---@param run_state table?
---@param active_node_id string?
---@return string
function M.compact_summary(graph, run_state, active_node_id)
  if type(graph) ~= 'table' then
    return ''
  end
  run_state = run_state or {}
  local nstates = run_state.node_states or {}
  local lines = {
    string.format('Graph %s (rev %d) — Objective: %s', tostring(graph.graph_id), tonumber(graph.revision) or 1, tostring(graph.objective or '')),
  }
  if #(graph.constraints or {}) > 0 then
    table.insert(lines, 'Approved constraints: ' .. table.concat(graph.constraints, ' | '))
  end
  local done_parts, todo_parts = {}, {}
  for _, n in ipairs(graph.nodes or {}) do
    local st = nstates[n.id] or 'pending'
    if n.id == active_node_id then
      table.insert(lines, string.format('Active Node [%s] (%s): %s', n.id, n.type, tostring(n.title or n.id)))
    elseif st == 'succeeded' then
      local out_s = run_state.completed_summaries and run_state.completed_summaries[n.id]
      table.insert(done_parts, n.id .. (out_s and (': ' .. util.clip(out_s, 140)) or ''))
    elseif st == 'pending' or st == 'ready' then
      table.insert(todo_parts, n.id .. '(' .. tostring(n.title or n.type) .. ')')
    end
  end
  if #done_parts > 0 then
    table.insert(lines, 'Completed nodes: ' .. table.concat(done_parts, ' ; '))
  end
  if #todo_parts > 0 then
    table.insert(lines, 'Remaining nodes: ' .. table.concat(todo_parts, ', '))
  end
  return util.clip(table.concat(lines, '\n'), 2200)
end

return M
