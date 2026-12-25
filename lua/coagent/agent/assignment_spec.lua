--- Assignment Spec: structured delegation contract produced by Lead (as
--- Assignment Director) directly inside the `worker` tool call — ZERO extra
--- LLM calls required.
---
--- Goals:
---   * Help the Worker understand objective, intent, constraints, dependencies,
---     and verification criteria so it can exercise autonomous local judgment.
---   * Clearly separate Lead's fixed `design_decisions` from Worker-owned
---     `decision_boundaries` without over-constraining implementation details.
---   * Reference shared Task Context (`CTX-REQUEST`, `CTX-SPEC`, `CTX-PLAN`,
---     `B-*`) via `context_refs` instead of duplicating full specs.
---   * Stay 100% backward-compatible with simple `worker({ task, files, done_when })`.
---   * Persist cleanly inside `CTX-ASSIGNMENT` across consultations, pause/resume,
---     and execution transitions, and link spec metadata to execution telemetry
---     (consultations, rework, quality, monetary cost) for future counterfactual
---     evaluation of delegation quality.
local util = require('coagent.core.util')

local M = {}

M.VERSION = 1

local function clean_str(v)
  if type(v) ~= 'string' then
    return nil
  end
  local s = vim.trim(v)
  return s ~= '' and s or nil
end

local function clean_list(v)
  if type(v) == 'string' then
    local s = vim.trim(v)
    return s ~= '' and { s } or {}
  end
  if type(v) ~= 'table' then
    return {}
  end
  local out = {}
  for _, item in ipairs(v) do
    local s = vim.trim(tostring(item or ''))
    if s ~= '' then
      table.insert(out, s)
    end
  end
  return out
end

--- Build a normalized AssignmentSpec from `worker` tool arguments (supporting
--- either nested `args.assignment_spec`, top-level structured fields, or the
--- concise legacy `{ task, intent, rejected, files, done_when }` form).
---@param args table
---@return table spec, boolean is_structured
function M.from_worker_args(args)
  args = args or {}
  local raw = type(args.assignment_spec) == 'table' and args.assignment_spec or {}

  local objective = clean_str(raw.objective) or clean_str(args.objective) or clean_str(args.task) or ''
  local intent = clean_str(raw.intent) or clean_str(args.intent)
  local scope = clean_list(raw.scope ~= nil and raw.scope or (args.scope ~= nil and args.scope or args.files))
  local context_refs = clean_list(raw.context_refs ~= nil and raw.context_refs or args.context_refs)
  local constraints = clean_list(raw.constraints ~= nil and raw.constraints or args.constraints)
  -- Merge legacy `rejected` entries into constraints cleanly
  for _, rej in ipairs(clean_list(args.rejected)) do
    table.insert(constraints, 'Do not: ' .. rej)
  end
  local design_decisions = clean_list(raw.design_decisions ~= nil and raw.design_decisions or args.design_decisions)
  local decision_boundaries = clean_list(raw.decision_boundaries ~= nil and raw.decision_boundaries or args.decision_boundaries)
  local dependencies = clean_list(raw.dependencies ~= nil and raw.dependencies or args.dependencies)
  local acceptance_criteria = clean_list(raw.acceptance_criteria ~= nil and raw.acceptance_criteria or (args.acceptance_criteria ~= nil and args.acceptance_criteria or args.done_when))
  local verification_methods = clean_list(raw.verification_methods ~= nil and raw.verification_methods or args.verification_methods)
  local expected_output = clean_str(raw.expected_output) or clean_str(args.expected_output)

  local is_structured = (type(args.assignment_spec) == 'table' and next(args.assignment_spec) ~= nil)
    or (#context_refs > 0)
    or (#design_decisions > 0)
    or (#decision_boundaries > 0)
    or (#dependencies > 0)
    or (#verification_methods > 0)
    or (expected_output ~= nil)
    or (raw.objective ~= nil)
    or (args.objective ~= nil)
    or (args.scope ~= nil)
    or (args.constraints ~= nil)
    or (args.acceptance_criteria ~= nil)

  local spec = {
    version = M.VERSION,
    objective = objective,
    intent = intent,
    scope = scope,
    context_refs = context_refs,
    constraints = constraints,
    design_decisions = design_decisions,
    decision_boundaries = decision_boundaries,
    dependencies = dependencies,
    acceptance_criteria = acceptance_criteria,
    verification_methods = verification_methods,
    expected_output = expected_output,
  }
  return spec, is_structured
end

--- Render a structured AssignmentSpec cleanly for the worker brief and for
--- `CTX-ASSIGNMENT`. Only emits populated sections (never inflates empty fields).
---@param spec table
---@return string
function M.format(spec)
  if type(spec) ~= 'table' then
    return tostring(spec or '')
  end
  local parts = {}
  if spec.objective and spec.objective ~= '' then
    table.insert(parts, 'Objective:\n' .. spec.objective)
  end
  if spec.intent and spec.intent ~= '' then
    table.insert(parts, 'Intent (why this matters): ' .. spec.intent)
  end
  local function add_bullets(heading, list)
    if type(list) == 'table' and #list > 0 then
      local lines = { heading .. ':' }
      for _, item in ipairs(list) do
        table.insert(lines, '- ' .. tostring(item))
      end
      table.insert(parts, table.concat(lines, '\n'))
    end
  end
  if type(spec.scope) == 'table' and #spec.scope > 0 then
    table.insert(parts, 'Scope / Files: ' .. table.concat(vim.tbl_map(tostring, spec.scope), ', '))
  end
  if type(spec.context_refs) == 'table' and #spec.context_refs > 0 then
    table.insert(parts, 'Shared Context Refs (read on demand via task_board): ' .. table.concat(vim.tbl_map(tostring, spec.context_refs), ', '))
  end
  add_bullets('Constraints', spec.constraints)
  add_bullets('Fixed Design Decisions (already settled by Lead)', spec.design_decisions)
  add_bullets('Worker Decision Boundaries (you may decide autonomously)', spec.decision_boundaries)
  add_bullets('Dependencies / Prerequisites', spec.dependencies)
  add_bullets('Acceptance Criteria', spec.acceptance_criteria)
  add_bullets('Verification Methods', spec.verification_methods)
  if spec.expected_output and spec.expected_output ~= '' then
    table.insert(parts, 'Expected Output: ' .. spec.expected_output)
  end
  return table.concat(parts, '\n\n')
end

--- Compact telemetry summary linked to consultations, rework, quality, and
--- monetary cost on RoutingLedger records (supports future counterfactual
--- evaluation of instruction quality).
---@param spec table
---@param is_structured boolean?
---@return table
function M.telemetry(spec, is_structured)
  spec = spec or {}
  local fields = 0
  for _, k in ipairs({ 'objective', 'intent', 'expected_output' }) do
    if type(spec[k]) == 'string' and spec[k] ~= '' then
      fields = fields + 1
    end
  end
  for _, k in ipairs({ 'scope', 'context_refs', 'constraints', 'design_decisions', 'decision_boundaries', 'dependencies', 'acceptance_criteria', 'verification_methods' }) do
    if type(spec[k]) == 'table' and #spec[k] > 0 then
      fields = fields + 1
    end
  end
  return {
    version = spec.version or M.VERSION,
    structured = is_structured == true,
    objective_preview = util.ellipsize((tostring(spec.objective or ''):gsub('%s+', ' ')), 120),
    populated_fields = fields,
    scope_count = type(spec.scope) == 'table' and #spec.scope or 0,
    context_refs_count = type(spec.context_refs) == 'table' and #spec.context_refs or 0,
    constraints_count = type(spec.constraints) == 'table' and #spec.constraints or 0,
    design_decisions_count = type(spec.design_decisions) == 'table' and #spec.design_decisions or 0,
    decision_boundaries_count = type(spec.decision_boundaries) == 'table' and #spec.decision_boundaries or 0,
    dependencies_count = type(spec.dependencies) == 'table' and #spec.dependencies or 0,
    acceptance_count = type(spec.acceptance_criteria) == 'table' and #spec.acceptance_criteria or 0,
    verification_count = type(spec.verification_methods) == 'table' and #spec.verification_methods or 0,
  }
end

return M
