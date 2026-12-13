--- Model-driven Self-managed Context (`context.management = "agent" | "hybrid"`).
---
--- Inspired by Microsoft FreeHand's self-managed transcript concept, adapted
--- safely for coagent.nvim:
---   - Strict separation between immutable Session History (`session.messages`)
---     and Active Context (projected via `session.context_ops`).
---   - Protected items (system prompt, first user message / original task,
---     in-flight tool-call group, permissions, approval states) can NEVER be
---     modified or removed.
---   - Every context edit is validated atomically against IDs, protected
---     indices, `assistant.tool_calls` <-> `tool.tool_call_id` pairing, role
---     validity, and budget ceiling on restore; invalid edits roll back with
---     zero state change.
---   - Dropped tool outputs are archived via `Archive:put` and restorable via
---     both `recall_output(id=...)` and `context(action="restore", ids=...)`.
---   - Tracks `cache_invalidations` honestly whenever edits modify messages
---     inside the previously sent prefix.
local util = require('coagent.core.util')
local Context = require('coagent.agent.context')
local Archive = require('coagent.agent.archive')

local M = {}

M.MODES = { 'auto', 'agent', 'hybrid' }

---@param config table?
---@return 'auto'|'agent'|'hybrid'
function M.mode(config)
  local m = config and config.context and config.context.management
  if m == 'agent' or m == 'hybrid' then
    return m
  end
  return 'auto'
end

---@param config table?
---@return boolean
function M.enabled(config)
  return M.mode(config) ~= 'auto'
end

--- Ensure `session.context_ops` has a normalized structure.
--- Keys in `dropped` are stringified 1-based indices ("4") so vim.json.encode
--- always emits a JSON object rather than a sparse array.
---@param session table
---@return table ops
function M.ensure(session)
  local ops = session.context_ops
  if type(ops) ~= 'table' then
    ops = {}
    session.context_ops = ops
  end
  if type(ops.dropped) ~= 'table' then
    ops.dropped = {}
  end
  if type(ops.replacements) ~= 'table' then
    ops.replacements = {}
  end
  ops.next_rep = tonumber(ops.next_rep) or #ops.replacements
  ops.last_sent_count = tonumber(ops.last_sent_count) or 0
  if type(ops.stats) ~= 'table' then
    ops.stats = {}
  end
  for _, k in ipairs({ 'drops', 'replaces', 'compacts', 'restores', 'rejected', 'cache_invalidations' }) do
    ops.stats[k] = tonumber(ops.stats[k]) or 0
  end
  return ops
end

--- Clean up overlay entries that point past `#messages` (called on /rewind).
---@param session table
function M.prune(session)
  local ops = session and session.context_ops
  if type(ops) ~= 'table' then
    return
  end
  local n = #(session.messages or {})
  if type(ops.dropped) == 'table' then
    for k in pairs(ops.dropped) do
      local idx = tonumber(k)
      if not idx or idx < 1 or idx > n then
        ops.dropped[k] = nil
      end
    end
  end
  if type(ops.replacements) == 'table' then
    local kept = {}
    for _, rep in ipairs(ops.replacements) do
      if type(rep) == 'table' and tonumber(rep.from) and tonumber(rep.to) and rep.from >= 1 and rep.to <= n and rep.from <= rep.to then
        table.insert(kept, rep)
      end
    end
    ops.replacements = kept
  end
  if (tonumber(ops.last_sent_count) or 0) > n then
    ops.last_sent_count = n
  end
end

--- Compute the set of protected 1-based message indices in `messages`:
---   1. `1..first_user` (preserves original task & constraints).
---   2. Any active / in-flight tool-call group at the tail of `messages`
---      (assistant with tool_calls whose results are still arriving or match
---      `opts.active_call_id`).
---@param messages table[]
---@param opts {active_call_id:string?}?
---@return table<integer, string> idx -> reason
function M.protected_indices(messages, opts)
  opts = opts or {}
  local prot = {}
  messages = messages or {}
  -- 1. First user message (original task) and anything preceding it
  for i, m in ipairs(messages) do
    prot[i] = 'original task (first user message)'
    if m.role == 'user' then
      break
    end
  end

  -- 2. In-flight / active tool-call group (including the current `context` call)
  local active_call_id = opts.active_call_id
  local n = #messages
  for i = n, 1, -1 do
    local m = messages[i]
    if m.role == 'assistant' and type(m.tool_calls) == 'table' and #m.tool_calls > 0 then
      local expected = {}
      local matches_active = false
      for _, tc in ipairs(m.tool_calls) do
        expected[tc.id] = true
        if active_call_id and tc.id == active_call_id then
          matches_active = true
        end
      end
      local j = i + 1
      local answered = {}
      while j <= n and messages[j].role == 'tool' do
        if messages[j].tool_call_id then
          answered[messages[j].tool_call_id] = true
        end
        j = j + 1
      end
      local incomplete = false
      for id in pairs(expected) do
        if not answered[id] then
          incomplete = true
          break
        end
      end
      if matches_active or incomplete then
        for k = i, j - 1 do
          prot[k] = 'active tool-call group'
        end
      end
      if matches_active then
        break
      end
    end
  end
  return prot
end

--- Parse message IDs (`"m4"`, `"4"`, `"m3-m6"`, `"r1"`, `"all"`) into lists.
---@param ids string[]
---@return {indices:integer[], reps:string[], all:boolean}?, string? err
function M.parse_ids(ids)
  if type(ids) ~= 'table' or #ids == 0 then
    return nil, 'ids must be a non-empty array (e.g. ["m4"] or ["m3-m6"] or ["r1"])'
  end
  local indices, seen_idx = {}, {}
  local reps, seen_rep = {}, {}
  local all = false
  local function push_idx(i)
    if not seen_idx[i] then
      seen_idx[i] = true
      table.insert(indices, i)
    end
  end
  for _, raw in ipairs(ids) do
    local s = vim.trim(tostring(raw or '')):lower()
    if s == 'all' then
      all = true
    elseif s:match('^r%d+$') then
      if not seen_rep[s] then
        seen_rep[s] = true
        table.insert(reps, s)
      end
    else
      local a, b = s:match('^m?(%d+)%s*%-%s*m?(%d+)$')
      if a and b then
        a, b = tonumber(a), tonumber(b)
        if a > b or a < 1 then
          return nil, 'invalid range "' .. tostring(raw) .. '"'
        end
        for k = a, b do
          push_idx(k)
        end
      else
        local one = s:match('^m?(%d+)$')
        if not one then
          return nil, 'invalid id "' .. tostring(raw) .. '" (expected m<n>, m<a>-m<b>, r<n>, or all)'
        end
        local num = tonumber(one)
        if num < 1 then
          return nil, 'invalid id "' .. tostring(raw) .. '" (indices start at 1)'
        end
        push_idx(num)
      end
    end
  end
  table.sort(indices)
  return { indices = indices, reps = reps, all = all }, nil
end

--- Project immutable `messages` through `ops` into the Active Context array.
--- Never mutates `messages`.
---@param messages table[]
---@param ops table?
---@return table[] active_messages, {dropped_count:integer, replaced_ranges:integer, replaced_msgs:integer}
function M.apply(messages, ops)
  messages = messages or {}
  local meta = { dropped_count = 0, replaced_ranges = 0, replaced_msgs = 0 }
  if type(ops) ~= 'table' then
    return messages, meta
  end
  local dropped = type(ops.dropped) == 'table' and ops.dropped or {}
  local reps = type(ops.replacements) == 'table' and ops.replacements or {}
  if not next(dropped) and #reps == 0 then
    return messages, meta
  end

  local rep_by_start = {}
  local covered = {}
  for _, r in ipairs(reps) do
    if type(r) == 'table' and tonumber(r.from) and tonumber(r.to) and r.from >= 1 and r.to <= #messages and r.from <= r.to then
      rep_by_start[r.from] = r
      for k = r.from, r.to do
        covered[k] = r
      end
    end
  end

  local out = {}
  local i = 1
  while i <= #messages do
    local rep = rep_by_start[i]
    if rep then
      meta.replaced_ranges = meta.replaced_ranges + 1
      meta.replaced_msgs = meta.replaced_msgs + (rep.to - rep.from + 1)
      local kept_user = {}
      for k = rep.from, rep.to do
        local ut = Context.user_text(messages[k])
        if ut and vim.trim(ut) ~= '' then
          table.insert(kept_user, '- ' .. util.clip(vim.trim(ut), 500))
        end
      end
      local lines = {
        string.format('[Context summary %s covering m%d-m%d (%d messages):', rep.id or 'r?', rep.from, rep.to, rep.to - rep.from + 1),
      }
      if #kept_user > 0 then
        table.insert(lines, 'User instructions inside range (verbatim):')
        vim.list_extend(lines, kept_user)
        table.insert(lines, 'Summary:')
      end
      table.insert(lines, tostring(rep.summary or ''))
      table.insert(lines, string.format('Use context(action="restore", ids=["%s"]) to restore the original messages.]', rep.id or 'r?'))
      table.insert(out, { role = 'user', content = table.concat(lines, '\n'), injected = true, _context_rep = rep.id })
      i = rep.to + 1
    else
      local m = messages[i]
      local d = dropped[tostring(i)]
      if d and m.role == 'tool' then
        meta.dropped_count = meta.dropped_count + 1
        local copy = vim.deepcopy(m)
        local ref_hint = d.ref and (' ' .. Archive.call(d.ref) .. ' or') or ''
        copy.content = string.format('[tool output dropped by context manager (%d bytes). Restore with%s context(action="restore", ids=["m%d"]).]',
          tonumber(d.bytes) or #(m.content or ''), ref_hint, i)
        table.insert(out, copy)
      else
        table.insert(out, m)
      end
      i = i + 1
    end
  end
  return out, meta
end

--- Return the 1-based inclusive range `(from, to)` of `messages` collapsed by
--- `session.compact_summary`, or `nil, nil` when no summary applies.
---@param messages table[]
---@param summary {upto:integer}?
---@return integer? from, integer? to
function M.summary_covered_range(messages, summary)
  if not (summary and tonumber(summary.upto)) then
    return nil, nil
  end
  local fu
  for i, m in ipairs(messages or {}) do
    if m.role == 'user' then
      fu = i
      break
    end
  end
  if fu and summary.upto > fu and summary.upto <= #(messages or {}) then
    return fu + 1, summary.upto
  end
  return nil, nil
end

--- Project `messages` combining an optional `/compact summary` (`summary`) and
--- self-managed `ops` without index-shift conflicts. Indices inside
--- `(first_user, summary.upto]` are already covered by `summary`; `ops`
--- applies cleanly to any remaining messages outside that range.
---@param messages table[]
---@param summary {upto:integer, content:string, kept:{i:integer}[]?}?
---@param ops table?
---@return table[] active_messages, {dropped_count:integer, replaced_ranges:integer, replaced_msgs:integer}
function M.project(messages, summary, ops)
  local sum_from, sum_to = M.summary_covered_range(messages, summary)
  if not sum_from then
    return M.apply(messages, ops)
  end
  local base = Context.with_summary(messages, summary)
  if type(ops) ~= 'table' or (not next(ops.dropped or {}) and #(ops.replacements or {}) == 0) then
    return base, { dropped_count = 0, replaced_ranges = 0, replaced_msgs = 0 }
  end
  -- Build filtered ops covering only indices > sum_to, shifted into the tail
  -- slice after `with_summary` collapses `[sum_from, sum_to]`.
  -- In `base`, indices 1..(sum_from-1) are `messages[1..fu]`, index `sum_from`
  -- is the summary message, and `sum_from + k` maps to `messages[sum_to + k]`.
  local shift = sum_from - sum_to
  local shifted = { dropped = {}, replacements = {} }
  for k, v in pairs(ops.dropped or {}) do
    local idx = tonumber(k)
    if idx and idx > sum_to then
      shifted.dropped[tostring(idx + shift)] = v
    end
  end
  for _, r in ipairs(ops.replacements or {}) do
    if tonumber(r.from) and tonumber(r.to) and r.from > sum_to then
      local copy = vim.deepcopy(r)
      copy.from = r.from + shift
      copy.to = r.to + shift
      table.insert(shifted.replacements, copy)
    end
  end
  return M.apply(base, shifted)
end

--- Validate message sequence invariants required by LLM APIs:
---   - valid roles
---   - every assistant.tool_calls has matching immediately following tool results
---   - no orphan tool messages
---@param msgs table[]
---@return boolean ok, string? err
function M.validate_messages(msgs)
  local i = 1
  local n = #msgs
  while i <= n do
    local m = msgs[i]
    if type(m) ~= 'table' or (m.role ~= 'user' and m.role ~= 'assistant' and m.role ~= 'tool') then
      return false, string.format('invalid message role at position %d: %s', i, tostring(m and m.role))
    end
    if m.role == 'tool' then
      return false, string.format('orphan tool result at position %d (tool_call_id=%s) without preceding assistant tool_calls', i, tostring(m.tool_call_id))
    end
    if m.role == 'assistant' and type(m.tool_calls) == 'table' and #m.tool_calls > 0 then
      local expected = {}
      local count = 0
      for _, tc in ipairs(m.tool_calls) do
        if type(tc) == 'table' and tc.id then
          expected[tc.id] = false
          count = count + 1
        end
      end
      local j = i + 1
      local seen = 0
      while j <= n and msgs[j].role == 'tool' do
        local id = msgs[j].tool_call_id
        if not id or expected[id] == nil then
          return false, string.format('unexpected tool_call_id %s at position %d', tostring(id), j)
        end
        if expected[id] then
          return false, string.format('duplicate tool_call_id %s at position %d', tostring(id), j)
        end
        expected[id] = true
        seen = seen + 1
        j = j + 1
      end
      -- Allow an in-flight tool-call group ONLY if it is at the very end of `msgs`
      if seen < count and j <= n then
        return false, string.format('incomplete tool-call group at position %d (%d of %d results present before next message)', i, seen, count)
      end
      i = j
    else
      i = i + 1
    end
  end
  return true, nil
end

--- Validate a candidate `context_ops` overlay atomically before committing.
---@param messages table[]
---@param candidate table
---@param opts {active_call_id:string?, budget:integer?, system_prompt:string?, check_budget:boolean?}?
---@return boolean ok, string? err, table[]? active_msgs
function M.validate(messages, candidate, opts)
  opts = opts or {}
  messages = messages or {}
  local n = #messages
  local prot = M.protected_indices(messages, { active_call_id = opts.active_call_id })

  -- Validate dropped tool outputs
  for k in pairs(candidate.dropped or {}) do
    local idx = tonumber(k)
    if not idx or idx < 1 or idx > n then
      return false, string.format('invalid message index m%s (history has %d messages)', tostring(k), n)
    end
    if prot[idx] then
      return false, string.format('m%d is protected (%s) and cannot be dropped', idx, prot[idx])
    end
    if messages[idx].role ~= 'tool' then
      return false, string.format('m%d has role "%s" (drop_outputs only applies to tool results)', idx, tostring(messages[idx].role))
    end
  end

  -- Validate replacement ranges
  local used = {}
  local reps = vim.deepcopy(candidate.replacements or {})
  table.sort(reps, function(a, b)
    return (a.from or 0) < (b.from or 0)
  end)
  for _, rep in ipairs(reps) do
    local from, to = tonumber(rep.from), tonumber(rep.to)
    if not from or not to or from < 1 or to > n or from > to then
      return false, string.format('invalid replacement range m%s-m%s (history has %d messages)', tostring(rep.from), tostring(rep.to), n)
    end
    if type(rep.summary) ~= 'string' or vim.trim(rep.summary) == '' then
      return false, 'replacement summary must be non-empty'
    end
    for idx = from, to do
      if prot[idx] then
        return false, string.format('m%d is protected (%s) and cannot be replaced', idx, prot[idx])
      end
      if used[idx] then
        return false, string.format('m%d is already covered by another replacement (%s)', idx, used[idx])
      end
      used[idx] = rep.id or '?'
    end
    -- Boundary check: range cannot split an assistant.tool_calls group from its tool results
    if messages[from].role == 'tool' then
      return false, string.format('replacement range m%d-m%d starts on a tool result and would orphan it from its assistant tool_calls; include the preceding assistant message', from, to)
    end
    if to < n and messages[to + 1].role == 'tool' then
      return false, string.format('replacement range m%d-m%d ends inside a tool-call group (m%d is a tool result); include all tool results of the assistant turn', from, to, to + 1)
    end
  end

  local active = M.project(messages, opts.summary, candidate)
  local mok, merr = M.validate_messages(active)
  if not mok then
    return false, merr
  end

  if opts.check_budget and tonumber(opts.budget) and opts.budget > 0 then
    local est = Context.estimate(active, opts.system_prompt)
    if est > opts.budget then
      return false, string.format('restoring would exceed the context budget (~%d > %d tokens); drop or replace other turns first', est, opts.budget)
    end
  end

  return true, nil, active
end

local function record_cache_impact(ops, touched_indices)
  local sent = tonumber(ops.last_sent_count) or 0
  if sent <= 0 then
    return false
  end
  for _, idx in ipairs(touched_indices or {}) do
    if idx <= sent then
      ops.stats.cache_invalidations = (ops.stats.cache_invalidations or 0) + 1
      return true
    end
  end
  return false
end

--- Inspect active context and session history (bounded so inspect itself is compact).
---@param ctrl Coagent.Controller
---@param args {start:integer?, limit:integer?}
---@param active_call_id string?
---@return table result
function M.inspect(ctrl, args, active_call_id)
  local session = ctrl.session
  local messages = session.messages or {}
  local ops = M.ensure(session)
  local prot = M.protected_indices(messages, { active_call_id = active_call_id })
  local sum_from, sum_to = M.summary_covered_range(messages, session.compact_summary)
  local active, meta = M.project(messages, session.compact_summary, ops)
  local sp = ctrl.task and ctrl.task.system_prompt or ''
  local budget = ctrl:_budget(ctrl:active_model())
  local active_tok = Context.estimate(active, sp)
  local full_tok = Context.estimate(messages, sp)

  local rep_of = {}
  for _, r in ipairs(ops.replacements) do
    for k = r.from, r.to do
      rep_of[k] = r
    end
  end

  local start = math.max(1, tonumber(args and args.start) or 1)
  local limit = math.max(1, math.min(80, tonumber(args and args.limit) or 40))
  local stop = math.min(#messages, start + limit - 1)

  local lines = {
    string.format('Active context: ~%d / %d tokens (est, %.0f%% of budget) | Full session history: %d messages (~%d tokens)',
      active_tok, budget, budget > 0 and (active_tok / budget * 100) or 0, #messages, full_tok),
    string.format('Overlay: %d dropped tool output(s), %d replaced range(s) (%d msgs) | cache_invalidations=%d, rejected=%d',
      meta.dropped_count, meta.replaced_ranges, meta.replaced_msgs, ops.stats.cache_invalidations, ops.stats.rejected),
  }
  if sum_from then
    table.insert(lines, string.format('Compact summary: covers m%d-m%d (already collapsed in active context; edit only m%d..m%d)', sum_from, sum_to, sum_to + 1, #messages))
  end
  if #ops.replacements > 0 then
    table.insert(lines, 'Replacements:')
    for _, r in ipairs(ops.replacements) do
      table.insert(lines, string.format('  - %s: m%d-m%d | %s', r.id, r.from, r.to, util.ellipsize((r.summary or ''):gsub('%s+', ' '), 100)))
    end
  end
  table.insert(lines, string.format('Messages m%d..m%d of %d:', start, stop, #messages))
  for i = start, stop do
    local m = messages[i]
    local mtok = math.ceil((#(m.content or '') + (m.tool_calls and 120 * #m.tool_calls or 0)) / 3.5)
    local flags = {}
    if prot[i] then
      table.insert(flags, 'protected')
    end
    if sum_from and i >= sum_from and i <= sum_to then
      table.insert(flags, 'summarized')
    end
    if ops.dropped[tostring(i)] then
      table.insert(flags, 'dropped')
    end
    if rep_of[i] then
      table.insert(flags, 'replaced:' .. tostring(rep_of[i].id))
    end
    local preview = util.ellipsize((tostring(m.content or ''):gsub('%s+', ' ')), 80)
    if m.role == 'assistant' and m.tool_calls and #m.tool_calls > 0 then
      local names = vim.tbl_map(function(tc)
        return tc.name
      end, m.tool_calls)
      preview = string.format('[calls: %s] %s', table.concat(names, ', '), preview)
    elseif m.role == 'tool' and m.tool_call_id then
      preview = string.format('[%s] %s', m.tool_call_id, preview)
    end
    local fstr = #flags > 0 and (' [' .. table.concat(flags, ', ') .. ']') or ''
    table.insert(lines, string.format('  m%d (%s, ~%dtok)%s: %s', i, m.role, mtok, fstr, preview))
  end
  if stop < #messages then
    table.insert(lines, string.format('... %d more message(s); call context(action="inspect", start=%d) to view.', #messages - stop, stop + 1))
  end
  return { ok = true, output = table.concat(lines, '\n'), summary = string.format('~%d/%d tok', active_tok, budget) }
end

--- Drop specific tool outputs from Active Context (archived & restorable).
---@param ctrl Coagent.Controller
---@param ids string[]
---@param active_call_id string?
---@return table result
function M.drop_outputs(ctrl, ids, active_call_id)
  local parsed, perr = M.parse_ids(ids)
  if not parsed then
    return { ok = false, output = 'Error: ' .. perr }
  end
  if #parsed.indices == 0 then
    return { ok = false, output = 'Error: drop_outputs requires message IDs like ["m4", "m6"]' }
  end
  local session = ctrl.session
  local messages = session.messages or {}
  local ops = M.ensure(session)
  local sum_from, sum_to = M.summary_covered_range(messages, session.compact_summary)
  for _, idx in ipairs(parsed.indices) do
    if sum_from and idx >= sum_from and idx <= sum_to then
      ops.stats.rejected = ops.stats.rejected + 1
      return { ok = false, output = string.format('Context edit rejected (state unchanged): m%d is already collapsed by compact_summary (m%d-m%d)', idx, sum_from, sum_to), summary = 'rejected' }
    end
  end
  local sp = ctrl.task and ctrl.task.system_prompt or ''
  local before_tok = Context.estimate(M.project(messages, session.compact_summary, ops), sp)

  local candidate = vim.deepcopy(ops)
  local archiver = ctrl._archiver and ctrl:_archiver() or nil
  local newly_dropped = {}
  for _, idx in ipairs(parsed.indices) do
    local key = tostring(idx)
    if not candidate.dropped[key] then
      local m = messages[idx]
      local ref = (m and m.role == 'tool' and archiver and #(m.content or '') > 0) and archiver(m.content) or nil
      candidate.dropped[key] = { ref = ref, bytes = m and #(m.content or '') or 0, at = os.time() }
      table.insert(newly_dropped, idx)
    end
  end

  local ok, err, active = M.validate(messages, candidate, { active_call_id = active_call_id, summary = session.compact_summary })
  if not ok then
    ops.stats.rejected = ops.stats.rejected + 1
    return { ok = false, output = 'Context edit rejected (state unchanged): ' .. err, summary = 'rejected' }
  end

  candidate.stats.drops = candidate.stats.drops + #newly_dropped
  local invalidated = record_cache_impact(candidate, newly_dropped)
  session.context_ops = candidate
  local after_tok = Context.estimate(active, sp)
  local id_list = vim.tbl_map(function(i)
    return 'm' .. i
  end, newly_dropped)
  return {
    ok = true,
    output = string.format('Dropped %d tool output(s) (%s): active context ~%d -> ~%d tokens (saved ~%d).%s',
      #newly_dropped, #id_list > 0 and table.concat(id_list, ', ') or 'already dropped', before_tok, after_tok, math.max(0, before_tok - after_tok),
      invalidated and ' Note: edited earlier prefix (prompt cache miss expected on next request).' or ''),
    summary = string.format('dropped %d (~%d->~%d)', #newly_dropped, before_tok, after_tok),
  }
end

--- Replace a validated contiguous range of turns with a concise summary in Active Context.
---@param ctrl Coagent.Controller
---@param ids string[]
---@param summary string
---@param active_call_id string?
---@return table result
function M.replace(ctrl, ids, summary, active_call_id)
  if type(summary) ~= 'string' or vim.trim(summary) == '' then
    return { ok = false, output = 'Error: summary is required for action="replace"' }
  end
  local parsed, perr = M.parse_ids(ids)
  if not parsed then
    return { ok = false, output = 'Error: ' .. perr }
  end
  if #parsed.indices == 0 then
    return { ok = false, output = 'Error: replace requires message IDs or a range (e.g. ["m2-m5"])' }
  end
  local from, to = parsed.indices[1], parsed.indices[#parsed.indices]
  -- Ensure contiguous indices when listed individually
  if #parsed.indices ~= (to - from + 1) then
    return { ok = false, output = 'Error: replace ids must form a contiguous range (e.g. ["m2-m5"])' }
  end

  local session = ctrl.session
  local messages = session.messages or {}
  local ops = M.ensure(session)
  local sum_from, sum_to = M.summary_covered_range(messages, session.compact_summary)
  if sum_from and from <= sum_to and to >= sum_from then
    ops.stats.rejected = ops.stats.rejected + 1
    return {
      ok = false,
      output = string.format('Context edit rejected (state unchanged): m%d-m%d overlaps compact_summary (m%d-m%d); summarize only turns after m%d', from, to, sum_from, sum_to, sum_to),
      summary = 'rejected',
    }
  end
  local sp = ctrl.task and ctrl.task.system_prompt or ''
  local before_tok = Context.estimate(M.project(messages, session.compact_summary, ops), sp)

  local candidate = vim.deepcopy(ops)
  candidate.next_rep = (tonumber(candidate.next_rep) or 0) + 1
  local rep_id = 'r' .. candidate.next_rep
  table.insert(candidate.replacements, {
    id = rep_id,
    from = from,
    to = to,
    summary = util.clip(util.redact(vim.trim(summary)), 4000),
    at = os.time(),
  })

  local ok, err, active = M.validate(messages, candidate, { active_call_id = active_call_id, summary = session.compact_summary })
  if not ok then
    ops.stats.rejected = ops.stats.rejected + 1
    return { ok = false, output = 'Context edit rejected (state unchanged): ' .. err, summary = 'rejected' }
  end

  local touched = {}
  for k = from, to do
    table.insert(touched, k)
  end
  candidate.stats.replaces = candidate.stats.replaces + 1
  local invalidated = record_cache_impact(candidate, touched)
  session.context_ops = candidate
  local after_tok = Context.estimate(active, sp)
  return {
    ok = true,
    output = string.format('Replaced m%d-m%d with summary %s: active context ~%d -> ~%d tokens (saved ~%d). Restore with context(action="restore", ids=["%s"]).%s',
      from, to, rep_id, before_tok, after_tok, math.max(0, before_tok - after_tok), rep_id,
      invalidated and ' Note: edited earlier prefix (prompt cache miss expected on next request).' or ''),
    summary = string.format('%s m%d-m%d', rep_id, from, to),
  }
end

--- Lossless compaction of older large tool outputs before the recent tail.
---@param ctrl Coagent.Controller
---@param args {keep_recent:integer?, min_bytes:integer?}
---@param active_call_id string?
---@return table result
function M.compact(ctrl, args, active_call_id)
  args = args or {}
  local keep_recent = math.max(2, tonumber(args.keep_recent) or 6)
  local min_bytes = math.max(200, tonumber(args.min_bytes) or 600)
  local session = ctrl.session
  local messages = session.messages or {}
  local ops = M.ensure(session)
  local prot = M.protected_indices(messages, { active_call_id = active_call_id })
  local sum_from, sum_to = M.summary_covered_range(messages, session.compact_summary)
  local replaced = {}
  for _, r in ipairs(ops.replacements or {}) do
    if tonumber(r.from) and tonumber(r.to) then
      for k = r.from, r.to do
        replaced[k] = true
      end
    end
  end
  local cutoff = #messages - keep_recent
  local targets = {}
  for i = 1, cutoff do
    local m = messages[i]
    local in_summary = sum_from and i >= sum_from and i <= sum_to
    if m and m.role == 'tool' and not prot[i] and not in_summary and not replaced[i] and not ops.dropped[tostring(i)] and #(m.content or '') >= min_bytes then
      table.insert(targets, 'm' .. i)
    end
  end
  if #targets == 0 then
    return { ok = true, output = 'Nothing to compact: no large un-dropped tool outputs outside the recent tail.', summary = 'no change' }
  end
  local res = M.drop_outputs(ctrl, targets, active_call_id)
  if res.ok then
    session.context_ops.stats.compacts = session.context_ops.stats.compacts + 1
  end
  return res
end

--- Restore previously dropped outputs or replaced ranges back into Active Context,
--- validated against the context budget so restore never causes an overflow.
---@param ctrl Coagent.Controller
---@param ids string[]
---@param active_call_id string?
---@return table result
function M.restore(ctrl, ids, active_call_id)
  local parsed, perr = M.parse_ids(ids)
  if not parsed then
    return { ok = false, output = 'Error: ' .. perr }
  end
  local session = ctrl.session
  local messages = session.messages or {}
  local ops = M.ensure(session)
  local sp = ctrl.task and ctrl.task.system_prompt or ''
  local budget = ctrl:_budget(ctrl:active_model())
  local before_tok = Context.estimate(M.project(messages, session.compact_summary, ops), sp)

  local candidate = vim.deepcopy(ops)
  local restored_labels, touched = {}, {}

  if parsed.all then
    for k in pairs(candidate.dropped) do
      table.insert(restored_labels, 'm' .. k)
      table.insert(touched, tonumber(k))
    end
    for _, r in ipairs(candidate.replacements) do
      table.insert(restored_labels, r.id)
      for k = r.from, r.to do
        table.insert(touched, k)
      end
    end
    candidate.dropped = {}
    candidate.replacements = {}
  else
    for _, idx in ipairs(parsed.indices) do
      local key = tostring(idx)
      if candidate.dropped[key] then
        candidate.dropped[key] = nil
        table.insert(restored_labels, 'm' .. idx)
        table.insert(touched, idx)
      end
    end
    if #parsed.reps > 0 then
      local want = {}
      for _, rid in ipairs(parsed.reps) do
        want[rid] = true
      end
      local kept = {}
      for _, r in ipairs(candidate.replacements) do
        if want[tostring(r.id or ''):lower()] then
          table.insert(restored_labels, r.id)
          for k = r.from, r.to do
            table.insert(touched, k)
          end
        else
          table.insert(kept, r)
        end
      end
      candidate.replacements = kept
    end
  end

  if #restored_labels == 0 then
    return { ok = false, output = 'Error: none of the requested ids are currently dropped or replaced' }
  end

  local ok, err, active = M.validate(messages, candidate, {
    active_call_id = active_call_id,
    budget = budget,
    system_prompt = sp,
    check_budget = true,
    summary = session.compact_summary,
  })
  if not ok then
    ops.stats.rejected = ops.stats.rejected + 1
    return { ok = false, output = 'Context restore rejected (state unchanged): ' .. err, summary = 'rejected' }
  end

  candidate.stats.restores = candidate.stats.restores + #restored_labels
  local invalidated = record_cache_impact(candidate, touched)
  session.context_ops = candidate
  local after_tok = Context.estimate(active, sp)
  return {
    ok = true,
    output = string.format('Restored %s into active context (~%d -> ~%d / %d tokens).%s',
      table.concat(restored_labels, ', '), before_tok, after_tok, budget,
      invalidated and ' Note: edited earlier prefix (prompt cache miss expected on next request).' or ''),
    summary = string.format('restored %d', #restored_labels),
  }
end

------------------------------------------------------------------------------
-- Tool definition (`context`)
------------------------------------------------------------------------------

M.tool = {
  name = 'context',
  kind = 'read',
  available = function(config)
    return M.enabled(config)
  end,
  description = 'Manage your own active context window without altering immutable session history. '
    .. 'action "inspect": list message IDs (m1..mN), token sizes, protected items, and budget usage. '
    .. 'action "drop_outputs" + ids: archive and replace bulky tool outputs with compact stubs (restorable via recall_output or context restore). '
    .. 'action "replace" + ids + summary: collapse a contiguous range of completed turns (e.g. ["m2-m5"]) into a concise summary (cannot split a tool-call group or touch protected turns). '
    .. 'action "compact": archive/drop large older tool outputs outside the recent tail. '
    .. 'action "restore" + ids: restore dropped outputs ("m4") or replaced ranges ("r1") if they fit the budget. '
    .. 'Prefer keeping edits infrequent to preserve prompt caching.',
  schema = {
    type = 'object',
    required = { 'action' },
    properties = {
      action = { type = 'string', enum = { 'inspect', 'drop_outputs', 'replace', 'compact', 'restore' } },
      ids = { type = 'array', items = { type = 'string' }, description = 'Message IDs ("m4"), ranges ("m2-m5"), replacement IDs ("r1"), or ["all"] for restore' },
      summary = { type = 'string', description = 'replace: concise summary preserving key findings, file paths, decisions, and next steps' },
      start = { type = 'integer', description = 'inspect: 1-based message index to start listing from (default 1)' },
      limit = { type = 'integer', description = 'inspect: max messages to list (default 40, max 80)' },
      keep_recent = { type = 'integer', description = 'compact: number of recent messages to keep intact (default 6)' },
      min_bytes = { type = 'integer', description = 'compact: minimum tool output bytes to drop (default 600)' },
    },
  },
  title = function(args)
    local a = tostring(args.action or '')
    if a == 'inspect' then
      return 'Context: inspect'
    elseif a == 'compact' then
      return 'Context: compact'
    end
    local ids = type(args.ids) == 'table' and table.concat(args.ids, ', ') or ''
    return 'Context: ' .. a .. (ids ~= '' and (' ' .. util.ellipsize(ids, 40)) or '')
  end,
  prepare = function(args, ctx)
    if not (ctx and ctx.ctrl) then
      return nil, 'context tool requires an active controller session'
    end
    if not M.enabled(ctx.ctrl.config) then
      return nil, 'self-managed context is disabled (context.management = "auto")'
    end
    local a = args.action
    if a ~= 'inspect' and a ~= 'drop_outputs' and a ~= 'replace' and a ~= 'compact' and a ~= 'restore' then
      return nil, 'action must be inspect | drop_outputs | replace | compact | restore'
    end
    if a == 'drop_outputs' or a == 'replace' or a == 'restore' then
      local parsed, err = M.parse_ids(args.ids)
      if not parsed then
        return nil, err
      end
    end
    if a == 'replace' and (type(args.summary) ~= 'string' or vim.trim(args.summary) == '') then
      return nil, 'summary is required for action="replace"'
    end
    return { action = a }
  end,
  run = function(args, ctx)
    local ctrl = ctx.ctrl
    local active_call_id = ctx.item and ctx.item.call_id or nil
    local a = args.action
    if a == 'inspect' then
      return M.inspect(ctrl, args, active_call_id)
    elseif a == 'drop_outputs' then
      return M.drop_outputs(ctrl, args.ids, active_call_id)
    elseif a == 'replace' then
      return M.replace(ctrl, args.ids, args.summary, active_call_id)
    elseif a == 'compact' then
      return M.compact(ctrl, args, active_call_id)
    elseif a == 'restore' then
      return M.restore(ctrl, args.ids, active_call_id)
    end
    return { ok = false, output = 'Error: unknown context action' }
  end,
}

return M
