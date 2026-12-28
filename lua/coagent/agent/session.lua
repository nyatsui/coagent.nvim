--- Sessions: conversation, timeline and change tracking for one task thread.
---
--- Persistence (see docs/architecture.md "Session storage"):
---   <stdpath('state')>/coagent/sessions/<project-key>/<session-id>.json
---   directory mode 0700, files 0600. Secrets are redacted before writing; tool
---   outputs are truncated (or dropped with session.save_tool_output = false).
local util = require('coagent.core.util')
local Changes = require('coagent.agent.changes')

local M = {}

---@class Coagent.Session
---@field id string
---@field root string
---@field title string
---@field created_at integer
---@field updated_at integer
---@field model string?
---@field mode string?
---@field mode_explicit boolean? true when the user explicitly changed mode in this session
---@field harness_profile string? 'standard'|'compact'|'minimal' override for this session
---@field harness_features table<string, any>? per-feature overrides for this session
---@field research table? Research Mode overrides for this session ({enabled, granularity, ...})
---@field plotscope_enabled boolean? PlotScope session override (/viz on|off|default)
---@field messages table[]
---@field items table[]
---@field changes Coagent.Changes
---@field status string last agent state
---@field pause_reason string? why it is PAUSED ('limit', 'user', 'interrupted')
---@field next_item integer
---@field usage_totals Coagent.UsageAcc? requests/tokens over the session's lifetime
---@field checkpoints Coagent.Checkpoint[] one per user prompt (/rewind)
---@field plan table? plan phase: {phase='planning'|'ready', start, item, reviewed, advice}
---@field director_pending table? Prompt Director review-mode pending execution state
---@field skills_disabled table<string,true> skills disabled for this session (/skills)
---@field todo table? the agent's step list {cp = checkpoint id of its prompt, items = {{text, status, note?}}, nudges}
---@field ledger_pass table? the automatic ledger pass: {item = timeline index it read up to, tasks = finished tasks since}
---@field judge_log table[]? judge mode: every judge verdict {at, item, tool, command, cwd, decision, risk, reason, model, cached, error, ms, outcome}
---@field terminal table? the attached terminal (:CoagentTerminal): {buf, chan, tag, host, root, python, shared}; re-attached on restore while that buffer is open
---@field waiting table? the task waits for a delegated subtask: {id, kind, call_id, results = {{call_id, content}}, since}
---@class Coagent.Checkpoint
---@field id integer
---@field text string the prompt as typed (put back into the input on rewind)
---@field messages integer #session.messages before the prompt
---@field items integer #session.items before the prompt
---@field changes integer change-tracker write sequence at the prompt
---@field plan table? plan phase state before the prompt
---@field created_at integer

local Session = {}
Session.__index = Session
M.Session = Session

---@param opts {root:string, id:string?, title:string?, model:string?, mode:string?}
---@return Coagent.Session
function M.new(opts)
  local now = os.time()
  return setmetatable({
    id = opts.id or util.session_id(),
    root = opts.root,
    title = opts.title or 'New session',
    created_at = now,
    updated_at = now,
    model = opts.model,
    mode = opts.mode,
    mode_explicit = opts.mode_explicit,
    harness_profile = opts.harness_profile,
    harness_features = opts.harness_features,
    messages = {},
    items = {},
    changes = Changes.new(),
    checkpoints = {},
    status = 'IDLE',
    next_item = 0,
    skills_disabled = {}, -- skill names disabled with /skills
  }, Session)
end

--- Add a timeline item and return it.
---@param item table
---@return table
function Session:add_item(item)
  self.next_item = self.next_item + 1
  item.id = item.id or self.next_item
  item.created_at = item.created_at or os.time()
  table.insert(self.items, item)
  return item
end

---@param id integer
---@return table?
function Session:get_item(id)
  for i = #self.items, 1, -1 do
    if self.items[i].id == id then
      return self.items[i]
    end
  end
end

--- Record a checkpoint right before a user prompt is added.
---@param text string
---@return Coagent.Checkpoint
function Session:checkpoint(text)
  local last = self.checkpoints[#self.checkpoints]
  local cp = {
    id = (last and last.id or 0) + 1,
    text = text,
    messages = #self.messages,
    items = #self.items,
    changes = self.changes:mark(),
    plan = self.plan and vim.deepcopy(self.plan) or nil,
    director_pending = self.director_pending and vim.deepcopy(self.director_pending) or nil,
    graph_state = self.graph_state and vim.deepcopy(self.graph_state) or nil,
    created_at = os.time(),
  }
  table.insert(self.checkpoints, cp)
  return cp
end

--- Drop the conversation from checkpoint `cp` on (its prompt included).
--- A `/compact` summary or watermark that reaches past the cut is reset.
---@param cp Coagent.Checkpoint
function Session:truncate(cp)
  for i = #self.messages, cp.messages + 1, -1 do
    self.messages[i] = nil
  end
  for i = #self.items, cp.items + 1, -1 do
    self.items[i] = nil
  end
  local n = #self.messages
  if self.compact_summary and self.compact_summary.upto > n then
    self.compact_summary = nil
    self.compact_watermark = nil
  end
  if self.compact_watermark then
    local sent = require('coagent.agent.context').with_summary(self.messages, self.compact_summary)
    if self.compact_watermark > #sent then
      self.compact_watermark = nil
    end
  end
  require('coagent.agent.context_manager').prune(self)
  self.checkpoints = vim.tbl_filter(function(c)
    return c.id < cp.id
  end, self.checkpoints)
  -- the step list of a dropped prompt (its id would be reused)
  if self.todo and self.todo.cp >= cp.id then
    self.todo = nil
  end
  -- back to the plan phase of that moment (a plan approved or revised later
  -- is waiting again)
  self.plan = cp.plan and vim.deepcopy(cp.plan) or nil
  local item = self.plan and self.plan.item and self:get_item(self.plan.item)
  if item and self.plan.phase == 'ready' then
    item.status = 'ready'
  end
  self.director_pending = cp.director_pending and vim.deepcopy(cp.director_pending) or nil
  local ditem = self.director_pending and self.director_pending.item and self:get_item(self.director_pending.item)
  if ditem then
    ditem.status = 'review'
  end
  self.graph_state = cp.graph_state and vim.deepcopy(cp.graph_state) or nil
end

function Session:touch()
  self.updated_at = os.time()
end

--- Ensure every assistant tool call has a matching tool result.
--- Calls that never ran (interrupted session, cancelled task) get a synthetic
--- result so they are NOT re-executed on resume, and so the provider accepts
--- the history.
---@param note string?
---@return integer repaired
function Session:repair(note)
  note = note or 'NOT EXECUTED: the task was interrupted before this tool call ran. Request it again if it is still needed.'
  local answered = {}
  for _, m in ipairs(self.messages) do
    if m.role == 'tool' and m.tool_call_id then
      answered[m.tool_call_id] = true
    end
  end
  -- the calls of a task waiting for a delegated subtask get their results
  -- when the result is imported (or the wait ends)
  for _, r in ipairs(self.waiting and self.waiting.results or {}) do
    answered[r.call_id] = true
  end
  local repaired = 0
  local out = {}
  local i = 1
  while i <= #self.messages do
    local m = self.messages[i]
    table.insert(out, m)
    i = i + 1
    if m.role == 'assistant' and m.tool_calls and #m.tool_calls > 0 then
      -- copy following tool results
      while i <= #self.messages and self.messages[i].role == 'tool' do
        table.insert(out, self.messages[i])
        i = i + 1
      end
      for _, tc in ipairs(m.tool_calls) do
        if not answered[tc.id] then
          table.insert(out, { role = 'tool', tool_call_id = tc.id, content = note })
          answered[tc.id] = true
          repaired = repaired + 1
        end
      end
    end
  end
  self.messages = out
  for _, item in ipairs(self.items) do
    if item.type == 'tool' and (item.status == 'pending' or item.status == 'awaiting_approval' or item.status == 'running') then
      item.status = 'interrupted'
    end
    if item.type == 'assistant' then
      item.streaming = false
    end
    if item.type == 'plan' and item.status == 'reviewing' then
      item.status = 'interrupted'
    end
    if item.type == 'director' and item.status == 'running' then
      item.streaming = false
      item.status = 'interrupted'
    end
    if item.type == 'graph' and item.status == 'running' then
      item.status = 'paused'
    end
    if item.type == 'review_loop' and item.status == 'running' then
      item.status = 'paused'
    end
  end
  return repaired
end

--- Is the model's turn pending (last message is a user prompt or tool results
--- the model has not answered yet)?
---@return boolean
function Session:can_continue()
  local last = self.messages[#self.messages]
  return last ~= nil and (last.role == 'tool' or last.role == 'user')
end

---@param opts {save_tool_output:boolean?}?
---@return table
function Session:serialize(opts)
  opts = opts or {}
  local function clean(s, max)
    if type(s) ~= 'string' then
      return s
    end
    s = util.redact(s)
    if max then
      s = util.truncate_middle(s, max)
    end
    return s
  end
  local messages = {}
  for _, m in ipairs(self.messages) do
    local c = vim.deepcopy(m)
    if c.role == 'tool' then
      c.content = opts.save_tool_output == false and '[tool output not saved]' or clean(c.content, 32 * 1024)
    else
      c.content = clean(c.content)
      if c.director_guidance then
        c.director_guidance = clean(c.director_guidance)
      end
    end
    table.insert(messages, c)
  end
  local items = {}
  for _, it in ipairs(self.items) do
    local c = vim.deepcopy(it)
    c.text = clean(c.text)
    if c.output then
      c.output = opts.save_tool_output == false and nil or clean(c.output, 64 * 1024)
    end
    c.prepared = nil
    c.preview = c.preview and { diff = clean(c.preview.diff, 64 * 1024), added = c.preview.added, removed = c.preview.removed, path = c.preview.path, text = clean(c.preview.text, 16 * 1024) } or nil
    table.insert(items, c)
  end
  return {
    version = 1,
    id = self.id,
    root = self.root,
    title = self.title,
    created_at = self.created_at,
    updated_at = self.updated_at,
    model = self.model,
    model_runtime = self.model_runtime,
    mode = self.mode,
    mode_explicit = self.mode_explicit or nil,
    harness_profile = self.harness_profile,
    harness_features = self.harness_features and next(self.harness_features) and vim.deepcopy(self.harness_features) or nil,
    research = self.research and next(self.research) and vim.deepcopy(self.research) or nil,
    plotscope_enabled = self.plotscope_enabled,
    evidence_loop_enabled = self.evidence_loop_enabled,
    routing = self.routing and next(self.routing) and vim.deepcopy(self.routing) or nil,
    runtime = self.runtime,
    runtime_sessions = self.runtime_sessions and next(self.runtime_sessions) and vim.deepcopy(self.runtime_sessions) or nil,
    status = self.status,
    pause_reason = self.pause_reason,
    next_item = self.next_item,
    compact_watermark = self.compact_watermark,
    compact_summary = self.compact_summary and vim.tbl_extend('force', self.compact_summary, { content = clean(self.compact_summary.content) }) or nil,
    context_ops = self.context_ops and vim.tbl_extend('force', self.context_ops, {
      replacements = vim.tbl_map(function(r)
        return vim.tbl_extend('force', r, { summary = clean(r.summary, 4000) })
      end, self.context_ops.replacements or {}),
    }) or nil,
    roles = self.roles,
    role_stats = self.role_stats,
    usage_totals = self.usage_totals,
    budget = self.budget,
    budget_offset = self.budget_offset,
    rewind_note = self.rewind_note,
    plan = self.plan and vim.tbl_extend('force', self.plan, { advice = clean(self.plan.advice) }) or nil,
    director_pending = self.director_pending and vim.tbl_extend('force', vim.deepcopy(self.director_pending), {
      text = clean(self.director_pending.text),
      clean = clean(self.director_pending.clean),
      content = clean(self.director_pending.content),
    }) or nil,
    graph_cfg = self.graph_cfg and next(self.graph_cfg) and vim.deepcopy(self.graph_cfg) or nil,
    graph_state = self.graph_state and vim.deepcopy(self.graph_state) or nil,
    review_state = self.review_state and require('coagent.agent.review_ledger').serialize(self.review_state) or nil,
    waiting = self.waiting and vim.tbl_extend('force', self.waiting, {
      results = vim.tbl_map(function(r)
        return { call_id = r.call_id, content = clean(r.content, 32 * 1024) }
      end, self.waiting.results or {}),
    }) or nil,
    skills_disabled = next(self.skills_disabled or {}) and vim.tbl_keys(self.skills_disabled) or nil,
    terminal = self.terminal,
    nested_notes = self.nested_notes,
    nested_notes_bytes = self.nested_notes_bytes,
    todo = self.todo,
    ledger_pass = self.ledger_pass,
    judge_log = self.judge_log and vim.tbl_map(function(e)
      return vim.tbl_extend('force', e, { command = clean(e.command, 2000), reason = clean(e.reason) })
    end, self.judge_log) or nil,
    checkpoints = vim.tbl_map(function(c)
      return vim.tbl_extend('force', c, { text = clean(c.text) })
    end, self.checkpoints),
    messages = messages,
    items = items,
    changes = self.changes:serialize(),
  }
end

---@param data table
---@return Coagent.Session
function M.deserialize(data)
  -- older versions could cut multi-byte titles in half
  local title = data.title and util.trim_partial(data.title) or nil
  local s = M.new({
    root = data.root,
    id = data.id,
    title = title,
    model = data.model,
    mode = data.mode,
    mode_explicit = data.mode_explicit == true or nil,
    harness_profile = data.harness_profile,
    harness_features = type(data.harness_features) == 'table' and data.harness_features or nil,
  })
  s.created_at = data.created_at or s.created_at
  s.updated_at = data.updated_at or s.updated_at
  s.runtime = type(data.runtime) == 'string' and data.runtime or nil
  -- Legacy session model-runtime migration (P1-5):
  -- Pre-runtime sessions (data.runtime == nil or 'native') stored Native Copilot
  -- models without `model_runtime`; pin their owning runtime to 'native' so an
  -- external Overlay/default can never leak a Copilot model into Codex/Antigravity.
  -- If an external `data.runtime` exists without `model_runtime`, mark ownership
  -- 'unknown' rather than guessing (never silently attributing unowned models).
  if type(data.model_runtime) == 'string' and data.model_runtime ~= '' then
    s.model_runtime = data.model_runtime
  elseif type(s.model) == 'string' and s.model ~= '' then
    local brt = type(data.roles) == 'table' and type(data.roles.builder_runtime) == 'string' and data.roles.builder_runtime ~= '' and data.roles.builder_runtime or nil
    if brt then
      s.model_runtime = brt
    elseif not s.runtime or s.runtime == 'native' then
      s.model_runtime = 'native'
    else
      s.model_runtime = 'unknown'
    end
  end
  s.messages = data.messages or {}
  s.items = data.items or {}
  s.status = data.status or 'IDLE'
  s.pause_reason = data.pause_reason
  s.next_item = data.next_item or #s.items
  s.compact_watermark = data.compact_watermark
  s.compact_summary = data.compact_summary
  s.context_ops = data.context_ops
  s.roles = data.roles
  if type(s.roles) == 'table' then
    local inferred_legacy_owner = (not s.runtime or s.runtime == 'native') and 'native' or 'unknown'
    for _, role_name in ipairs({ 'builder', 'critic', 'gate', 'supervisor', 'prompt_director', 'task_director' }) do
      local mk = role_name .. '_model'
      local rk = role_name .. '_runtime'
      local mrk = role_name .. '_model_runtime'
      local has_model = (type(s.roles[mk]) == 'string' and s.roles[mk] ~= '')
        or (role_name == 'prompt_director' and type(s.roles.prompt_director) == 'table' and type(s.roles.prompt_director.model) == 'string' and s.roles.prompt_director.model ~= '')
        or (role_name == 'task_director' and type(s.roles.task_director) == 'table' and type(s.roles.task_director.model) == 'string' and s.roles.task_director.model ~= '')
      if has_model and not (type(s.roles[mrk]) == 'string' and s.roles[mrk] ~= '') then
        if type(s.roles[rk]) == 'string' and s.roles[rk] ~= '' then
          s.roles[mrk] = s.roles[rk]
        elseif role_name == 'builder' and type(s.model_runtime) == 'string' and s.model_runtime ~= '' then
          s.roles[mrk] = s.model_runtime
        else
          s.roles[mrk] = inferred_legacy_owner
        end
      end
    end
  end
  s.research = type(data.research) == 'table' and data.research or nil
  s.plotscope_enabled = type(data.plotscope_enabled) == 'boolean' and data.plotscope_enabled or nil
  s.evidence_loop_enabled = type(data.evidence_loop_enabled) == 'boolean' and data.evidence_loop_enabled or nil
  s.routing = type(data.routing) == 'table' and data.routing or nil
  s.runtime_sessions = type(data.runtime_sessions) == 'table' and data.runtime_sessions or nil
  s.role_stats = data.role_stats
  s.usage_totals = type(data.usage_totals) == 'table' and require('coagent.agent.usage').migrate(data.usage_totals) or data.usage_totals
  s.budget = data.budget
  s.budget_offset = data.budget_offset
  s.checkpoints = data.checkpoints or {}
  s.rewind_note = data.rewind_note
  s.plan = data.plan
  s.director_pending = data.director_pending
  s.graph_cfg = type(data.graph_cfg) == 'table' and data.graph_cfg or nil
  s.graph_state = type(data.graph_state) == 'table' and data.graph_state or nil
  s.review_state = type(data.review_state) == 'table' and require('coagent.agent.review_ledger').deserialize(data.review_state) or nil
  s.waiting = data.waiting
  s.judge_log = data.judge_log
  s.todo = data.todo
  s.ledger_pass = data.ledger_pass
  s.nested_notes = data.nested_notes
  s.nested_notes_bytes = data.nested_notes_bytes
  s.terminal = data.terminal
  for _, name in ipairs(data.skills_disabled or {}) do
    s.skills_disabled[name] = true
  end
  s.changes = Changes.new(data.changes)
  return s
end

------------------------------------------------------------------------------
-- Store
------------------------------------------------------------------------------

---@class Coagent.SessionStore
local Store = {}
Store.__index = Store
M.Store = Store

---@param dir string?
function M.store(dir)
  return setmetatable({ dir = dir or (vim.fn.stdpath('state') .. '/coagent/sessions') }, Store)
end

---@param root string
---@return string
function Store:project_dir(root)
  local norm = (vim.fs.normalize(root):gsub('/+$', ''))
  if norm == '' then
    norm = '/'
  end
  local key = vim.fs.basename(norm):gsub('[^%w%-_%.]', '_') .. '-' .. vim.fn.sha256(norm):sub(1, 12)
  return self.dir .. '/' .. key
end

local ensure_dir = util.ensure_private_dir

---@param session Coagent.Session
---@param opts table?
---@return boolean, string?
function Store:save(session, opts)
  local dir = self:project_dir(session.root)
  ensure_dir(self.dir)
  ensure_dir(dir)
  local path = dir .. '/' .. session.id .. '.json'
  local ok, data = pcall(vim.json.encode, session:serialize(opts))
  if not ok then
    return false, data
  end
  local tmp = path .. '.tmp'
  local fd = vim.uv.fs_open(tmp, 'w', tonumber('600', 8))
  if not fd then
    return false, 'cannot write ' .. tmp
  end
  vim.uv.fs_write(fd, data)
  vim.uv.fs_close(fd)
  vim.uv.fs_chmod(tmp, tonumber('600', 8))
  vim.uv.fs_rename(tmp, path)
  return true
end

---@param dir string
---@param out table[]
local function scan_dir(dir, out)
  if vim.fn.isdirectory(dir) == 0 then
    return
  end
  for name, typ in vim.fs.dir(dir) do
    if (typ == 'file' or typ == nil) and name:match('%.json$') then
      local path = dir .. '/' .. name
      local raw = util.read_file(path)
      local ok, data = pcall(vim.json.decode, raw or '')
      if ok and type(data) == 'table' and data.id then
        local title = type(data.title) == 'string' and util.trim_partial(data.title) or data.title
        table.insert(out, {
          id = data.id,
          title = title,
          updated_at = data.updated_at or 0,
          status = data.status,
          root = data.root,
          path = path,
        })
      end
    end
  end
end

---@param root string
---@return {id:string, title:string, updated_at:integer, status:string, root:string?, path:string}[]
function Store:list(root)
  local out = {}
  scan_dir(self:project_dir(root), out)
  table.sort(out, function(a, b)
    return a.updated_at > b.updated_at
  end)
  return out
end

--- List saved sessions across all projects under `self.dir` (newest first).
---@return {id:string, title:string, updated_at:integer, status:string, root:string?, path:string}[]
function Store:list_all()
  local out = {}
  if vim.fn.isdirectory(self.dir) == 0 then
    return out
  end
  for name, typ in vim.fs.dir(self.dir) do
    if typ == 'directory' or (typ == nil and vim.fn.isdirectory(self.dir .. '/' .. name) == 1) then
      scan_dir(self.dir .. '/' .. name, out)
    end
  end
  table.sort(out, function(a, b)
    return a.updated_at > b.updated_at
  end)
  return out
end

--- Load a saved session directly from its JSON file path.
---@param path string
---@return Coagent.Session?, string?
function Store:load_path(path)
  local raw = util.read_file(path)
  if not raw then
    return nil, 'session file not found: ' .. tostring(path)
  end
  local ok, data = pcall(vim.json.decode, raw, { luanil = { object = true, array = true } })
  if not ok or type(data) ~= 'table' then
    return nil, 'corrupt session file: ' .. tostring(path)
  end
  return M.deserialize(data)
end

---@param root string
---@param id string
---@return Coagent.Session?, string?
function Store:load(root, id)
  local path = self:project_dir(root) .. '/' .. id .. '.json'
  local s, err = self:load_path(path)
  if not s and err and err:find('session file not found', 1, true) then
    return nil, 'session not found: ' .. id
  end
  return s, err
end

---@param root string
---@param id string
function Store:delete(root, id)
  os.remove(self:project_dir(root) .. '/' .. id .. '.json')
end

---@param root string
---@param keep integer
function Store:prune(root, keep)
  local list = self:list(root)
  for i = keep + 1, #list do
    os.remove(list[i].path)
  end
end

return M
