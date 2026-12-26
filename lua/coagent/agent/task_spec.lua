--- Structured Task Spec (v1) produced by Prompt Director.
---
--- Separates the immutable original user request (kept by Controller) from the
--- auxiliary execution specification produced by Prompt Director.
---
--- Schema v1 fields:
---   version: 1
---   action: 'enhance' | 'passthrough' | 'clarify'
---   intent: 'execution' | 'consultation' | 'explanation' | 'review' | 'planning'
---   objective?: string
---   execution_prompt?: string
---   constraints?: string[]
---   relevant_capabilities?: string[]
---   relevant_skills?: string[]
---   acceptance_criteria?: string[]
---   verification_methods?: string[]
---   assumptions?: string[]
---   unresolved_questions?: string[]
---
--- Reserved for future Task Director extensions (not executed in v1):
---   task_graph, dependencies, branches, role_assignments, budget,
---   approval_points, replanning
local util = require('coagent.core.util')

local M = {}

M.VERSION = 1

M.ACTIONS = { 'enhance', 'passthrough', 'clarify' }
M.INTENTS = { 'execution', 'consultation', 'explanation', 'review', 'planning' }

M.LIST_FIELDS = {
  'constraints',
  'relevant_capabilities',
  'relevant_skills',
  'lean_guidance',
  'acceptance_criteria',
  'verification_methods',
  'assumptions',
  'unresolved_questions',
}

local VALID_ACTION = {}
for _, a in ipairs(M.ACTIONS) do
  VALID_ACTION[a] = true
end

local VALID_INTENT = {}
for _, it in ipairs(M.INTENTS) do
  VALID_INTENT[it] = true
end

local MAX_STR_BYTES = 8000
local MAX_ITEM_BYTES = 1000
local MAX_LIST_ITEMS = 20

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
---@return string[]?
local function clean_list(v)
  if type(v) ~= 'table' then
    return nil
  end
  local out = {}
  local seen = {}
  for _, entry in ipairs(v) do
    local s
    if type(entry) == 'string' then
      s = clean_str(entry, MAX_ITEM_BYTES)
    elseif type(entry) == 'table' then
      -- Tolerate structured list entries such as { name = "...", reason = "..." }
      local parts = {}
      if type(entry.name) == 'string' and vim.trim(entry.name) ~= '' then
        table.insert(parts, vim.trim(entry.name))
      elseif type(entry.path) == 'string' and vim.trim(entry.path) ~= '' then
        table.insert(parts, vim.trim(entry.path))
      end
      if type(entry.summary) == 'string' and vim.trim(entry.summary) ~= '' then
        table.insert(parts, vim.trim(entry.summary))
      elseif type(entry.reason) == 'string' and vim.trim(entry.reason) ~= '' then
        table.insert(parts, vim.trim(entry.reason))
      elseif type(entry.description) == 'string' and vim.trim(entry.description) ~= '' then
        table.insert(parts, vim.trim(entry.description))
      end
      if #parts > 0 then
        s = clean_str(table.concat(parts, ' — '), MAX_ITEM_BYTES)
      end
    end
    if s and not seen[s] then
      seen[s] = true
      table.insert(out, s)
      if #out >= MAX_LIST_ITEMS then
        break
      end
    end
  end
  return #out > 0 and out or nil
end

--- Validate and normalize a decoded Task Spec table.
--- Empty optional fields are omitted so callers never force-fill blanks.
---@param obj any
---@return table? spec, string? err
function M.validate(obj)
  if type(obj) ~= 'table' or vim.islist(obj) then
    return nil, 'Task Spec must be a JSON object'
  end
  local version = obj.version
  if version ~= nil and version ~= M.VERSION then
    return nil, 'unsupported Task Spec version: ' .. tostring(version)
  end
  local action = type(obj.action) == 'string' and vim.trim(obj.action):lower() or nil
  if not action or not VALID_ACTION[action] then
    return nil, 'invalid or missing action (expected enhance, passthrough, or clarify)'
  end
  local intent = type(obj.intent) == 'string' and vim.trim(obj.intent):lower() or nil
  if not intent or not VALID_INTENT[intent] then
    return nil, 'invalid or missing intent (expected execution, consultation, explanation, review, or planning)'
  end

  local spec = {
    version = M.VERSION,
    action = action,
    intent = intent,
  }
  spec.objective = clean_str(obj.objective, 1500)
  spec.execution_prompt = clean_str(obj.execution_prompt, MAX_STR_BYTES)
  for _, field in ipairs(M.LIST_FIELDS) do
    spec[field] = clean_list(obj[field])
  end

  -- Optional Research Mode sub-object (backward-compatible; omitted when empty)
  if type(obj.research) == 'table' and not vim.islist(obj.research) then
    local r = {}
    r.research_question = clean_str(obj.research.research_question, 1000)
    r.next_experiment = clean_str(obj.research.next_experiment, 1500)
    r.priority = clean_str(obj.research.priority, 40)
    for _, rf in ipairs({ 'known_facts', 'open_questions', 'hypotheses', 'competing_hypotheses', 'stop_criteria' }) do
      r[rf] = clean_list(obj.research[rf])
    end
    if next(r) ~= nil then
      spec.research = r
    end
  end

  if action == 'enhance' and not (spec.execution_prompt or spec.objective) then
    return nil, 'action "enhance" requires non-empty execution_prompt or objective'
  end
  if action == 'clarify' and not (spec.unresolved_questions and #spec.unresolved_questions > 0) then
    return nil, 'action "clarify" requires at least one unresolved_question'
  end

  return spec
end

--- Extract and validate a Task Spec JSON object from raw model output.
---@param raw string?
---@return table? spec, string? err
function M.parse(raw)
  if type(raw) ~= 'string' or vim.trim(raw) == '' then
    return nil, 'empty response'
  end
  local obj, err = util.extract_json(raw, { 'action', 'intent' })
  if not obj then
    obj, err = util.extract_json(raw)
  end
  if not obj then
    return nil, 'invalid JSON (' .. tostring(err or 'parse failed') .. ')'
  end
  return M.validate(obj)
end

---@param lines string[]
---@param title string
---@param list string[]?
local function push_list(lines, title, list)
  if not list or #list == 0 then
    return
  end
  table.insert(lines, title .. ':')
  for _, item in ipairs(list) do
    table.insert(lines, '- ' .. item)
  end
end

local NON_EXEC_INTENTS = {
  consultation = true,
  explanation = true,
  review = true,
  planning = true,
}

--- Format an `enhance` Task Spec as an auxiliary non-user guidance block to
--- append alongside (never replacing) the immutable original user message.
---@param spec table?
---@param opts {edited:boolean?}?
---@return string?
function M.format_for_execution(spec, opts)
  if type(spec) ~= 'table' or spec.action ~= 'enhance' then
    return nil
  end
  opts = opts or {}
  local lines = {
    string.format('<prompt_director_guidance version="%d" intent="%s">', spec.version or M.VERSION, tostring(spec.intent or 'execution')),
    '[Auxiliary task specification generated by Prompt Director — NOT written by the user.',
    'The user\'s original message above is authoritative: if anything below conflicts with it, follow the user\'s original message.',
    'This guidance never overrides permission rules, approval requirements, budgets, or Lead/Builder planning autonomy.]',
  }
  if opts.edited or spec.edited then
    table.insert(lines, '[Note: the user reviewed and edited this guidance before execution.]')
  end
  if NON_EXEC_INTENTS[spec.intent] then
    table.insert(
      lines,
      string.format('Intent: %s — respond to the user\'s question/request accordingly; do NOT make unrequested edits or run unrequested implementations.', spec.intent)
    )
  end
  if spec.objective then
    table.insert(lines, '')
    table.insert(lines, 'Objective: ' .. spec.objective)
  end
  if spec.execution_prompt then
    table.insert(lines, '')
    table.insert(lines, 'Clarified context & focus:')
    table.insert(lines, spec.execution_prompt)
  end
  if spec.constraints then
    table.insert(lines, '')
    push_list(lines, 'Constraints', spec.constraints)
  end
  if spec.relevant_capabilities then
    table.insert(lines, '')
    push_list(lines, 'Relevant existing capabilities / code to consider reusing', spec.relevant_capabilities)
  end
  if spec.relevant_skills then
    table.insert(lines, '')
    push_list(lines, 'Relevant skills', spec.relevant_skills)
  end
  if spec.lean_guidance and not NON_EXEC_INTENTS[spec.intent] then
    table.insert(lines, '')
    push_list(lines, 'Lean coding guidance (keep scope minimal; do not refactor unrequested areas)', spec.lean_guidance)
  end
  if spec.acceptance_criteria then
    table.insert(lines, '')
    push_list(lines, 'Acceptance criteria (derived from user request)', spec.acceptance_criteria)
  end
  if spec.verification_methods then
    table.insert(lines, '')
    push_list(lines, 'Suggested verification methods', spec.verification_methods)
  end
  if spec.assumptions then
    table.insert(lines, '')
    push_list(lines, 'Assumptions (verify if uncertain)', spec.assumptions)
  end
  if type(spec.research) == 'table' then
    local r = spec.research
    table.insert(lines, '')
    table.insert(lines, 'Research framing:')
    if r.research_question then
      table.insert(lines, '- Research Question: ' .. r.research_question)
    end
    if r.priority then
      table.insert(lines, '- Priority: ' .. r.priority)
    end
    if r.next_experiment then
      table.insert(lines, '- Proposed Next Investigation/Experiment: ' .. r.next_experiment)
    end
    push_list(lines, 'Known facts', r.known_facts)
    push_list(lines, 'Hypotheses to test', r.hypotheses)
    push_list(lines, 'Competing hypotheses', r.competing_hypotheses)
    push_list(lines, 'Open research questions', r.open_questions)
    push_list(lines, 'Stop criteria', r.stop_criteria)
  end
  table.insert(lines, '</prompt_director_guidance>')
  return util.redact(table.concat(lines, '\n'))
end

--- Compact Task Spec summary for Supervisor / review context.
--- Returns nil if there is nothing meaningful beyond raw user input.
---@param spec table?
---@param max_bytes integer?
---@return string?
function M.format_for_supervisor(spec, max_bytes)
  if type(spec) ~= 'table' then
    return nil
  end
  local lines = {}
  table.insert(lines, string.format('Intent: %s (action: %s)', tostring(spec.intent or '?'), tostring(spec.action or '?')))
  if spec.objective then
    table.insert(lines, 'Objective: ' .. spec.objective)
  end
  push_list(lines, 'Constraints', spec.constraints)
  push_list(lines, 'Relevant capabilities', spec.relevant_capabilities)
  push_list(lines, 'Acceptance criteria', spec.acceptance_criteria)
  push_list(lines, 'Verification methods', spec.verification_methods)
  push_list(lines, 'Assumptions', spec.assumptions)
  push_list(lines, 'Unresolved questions', spec.unresolved_questions)
  if type(spec.research) == 'table' then
    local r = spec.research
    if r.research_question then
      table.insert(lines, 'Research Question: ' .. r.research_question)
    end
    push_list(lines, 'Hypotheses', r.hypotheses)
    push_list(lines, 'Competing hypotheses', r.competing_hypotheses)
    push_list(lines, 'Stop criteria', r.stop_criteria)
  end
  if #lines <= 1 then
    return nil
  end
  local out = util.redact(table.concat(lines, '\n'))
  local limit = max_bytes or 2400
  if #out > limit then
    out = util.truncate_middle(out, limit)
  end
  return out
end

--- Human-readable Markdown for the collapsible Prompt Director timeline item
--- and review-mode preview.
---@param spec table?
---@return string
function M.format_display(spec)
  if type(spec) ~= 'table' then
    return ''
  end
  local lines = {}
  if spec.objective then
    table.insert(lines, '**Objective:** ' .. spec.objective)
  end
  if spec.execution_prompt then
    if #lines > 0 then
      table.insert(lines, '')
    end
    table.insert(lines, '**Execution Guidance:**')
    table.insert(lines, spec.execution_prompt)
  end
  local sections = {
    { 'Constraints', spec.constraints },
    { 'Relevant Capabilities', spec.relevant_capabilities },
    { 'Relevant Skills', spec.relevant_skills },
    { 'Acceptance Criteria', spec.acceptance_criteria },
    { 'Verification Methods', spec.verification_methods },
    { 'Assumptions', spec.assumptions },
    { 'Questions for You', spec.unresolved_questions },
  }
  if type(spec.research) == 'table' then
    local r = spec.research
    if r.research_question then
      table.insert(sections, { 'Research Question', { r.research_question } })
    end
    if r.hypotheses then
      table.insert(sections, { 'Hypotheses', r.hypotheses })
    end
    if r.competing_hypotheses then
      table.insert(sections, { 'Competing Hypotheses', r.competing_hypotheses })
    end
    if r.next_experiment then
      table.insert(sections, { 'Next Experiment', { r.next_experiment } })
    end
    if r.stop_criteria then
      table.insert(sections, { 'Stop Criteria', r.stop_criteria })
    end
  end
  for _, sec in ipairs(sections) do
    local list = sec[2]
    if list and #list > 0 then
      if #lines > 0 then
        table.insert(lines, '')
      end
      table.insert(lines, '**' .. sec[1] .. ':**')
      for _, entry in ipairs(list) do
        table.insert(lines, '- ' .. entry)
      end
    end
  end
  if #lines == 0 then
    if spec.action == 'passthrough' then
      return 'Original user request is already clear and specific; passing through unchanged.'
    end
    return string.format('action=%s, intent=%s', tostring(spec.action or '?'), tostring(spec.intent or '?'))
  end
  return table.concat(lines, '\n')
end

--- Format clarifying questions when `action == 'clarify'`.
---@param spec table
---@return string
function M.format_clarify(spec)
  local lines = {
    'Before starting, Prompt Director identified questions that need your input:',
    '',
  }
  for idx, q in ipairs(spec.unresolved_questions or {}) do
    table.insert(lines, string.format('%d. %s', idx, q))
  end
  if spec.objective then
    table.insert(lines, '')
    table.insert(lines, 'Understood objective: ' .. spec.objective)
  end
  table.insert(lines, '')
  table.insert(lines, 'Reply with your answers to proceed.')
  return table.concat(lines, '\n')
end

--- Extract editable guidance text for review mode without touching original
--- user input.
---@param spec table?
---@return string
function M.to_editable_text(spec)
  if type(spec) ~= 'table' then
    return ''
  end
  return spec.execution_prompt or spec.objective or ''
end

--- Return a copy of `spec` with user-edited guidance applied. Original user
--- input is stored separately by Controller and never mutated here.
---@param spec table
---@param edited string
---@return table? updated, string? err
function M.apply_edited_text(spec, edited)
  if type(spec) ~= 'table' then
    return nil, 'no Task Spec to edit'
  end
  local s = clean_str(edited, MAX_STR_BYTES)
  if not s then
    return nil, 'edited guidance cannot be empty (use /director skip to run with the original prompt)'
  end
  local copy = vim.deepcopy(spec)
  copy.action = 'enhance'
  copy.execution_prompt = s
  copy.edited = true
  return copy
end

--- One-line compact summary for collapsed timeline headers.
---@param spec table?
---@return string
function M.one_line(spec)
  if type(spec) ~= 'table' then
    return ''
  end
  if spec.action == 'passthrough' then
    return 'passthrough (unchanged)'
  end
  if spec.action == 'clarify' then
    local n = #(spec.unresolved_questions or {})
    return string.format('%d question%s before running', n, n == 1 and '' or 's')
  end
  local s = spec.objective or spec.execution_prompt or ''
  s = s:gsub('%s+', ' ')
  if #s > 90 then
    s = util.clip(s, 90) .. '…'
  end
  return s
end

return M
