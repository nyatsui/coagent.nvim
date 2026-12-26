--- Shared priority-budgeted review brief builder for Critic, Gate, Supervisor,
--- and Advisor checkpoints.
---
--- Design invariants:
---   1. Dynamic per-section budget allocation over `max_brief_bytes` instead of
---      rigid per-answer caps: when everything fits, NOTHING is truncated and
---      the full answer is passed verbatim.
---   2. Priority order under budget pressure:
---        Tier 1 (highest): user request, final answer, verification status
---        Tier 2 (code review core): diff (preserves a guaranteed floor when files changed)
---        Tier 3 (auxiliary): agent notes, action digests, Task Spec, changed-file list
---        Tier 4 (lowest): project ledger context, tool evidence logs
---      Lower-priority tiers are compressed (and, if needed, dropped with an
---      explicit omission notice) BEFORE touching the final answer or core diff.
---   3. Single-pass budget enforcement: returns a string strictly <= `budget`
---      (accounting for the `[KIND]\n` header added by `Advisor:review`), so
---      `Advisor:review` never performs a second blind truncation.
---   4. Explicit distinction between harness omission vs model truncation:
---      - Unomitted text carries NO harness omission marker (so a real abrupt
---        model cutoff mid-sentence remains detectable as a genuine defect).
---      - Harness-omitted text carries an explicit `[HARNESS OMITTED ...]`
---        marker stating that the omitted span is UNREVIEWED and NOT model
---        truncation.
local util = require('coagent.core.util')

local M = {}

--- Recommended floor for small custom `max_brief_bytes` while still strictly
--- enforcing any smaller explicit caller cap via compact fallback.
M.MIN_BUDGET_BYTES = 256

M.HARNESS_OMISSION_GUIDANCE = 'If any section contains a `[HARNESS OMITTED ...]` marker, that omission was applied by the harness for brief budget (NOT model generation truncation): do NOT claim the agent\'s answer was cut off because of that marker, and treat omitted portions as unreviewed unless you inspect them via tools. Conversely, if an answer has NO harness omission marker and ends abruptly mid-sentence, that IS a real incomplete generation by the model.'

--- UTF-8 safe middle excerpt with explicit harness-omission marker (preserves
--- head 35% and tail 65% so conclusions/errors at the end remain visible).
---@param text string
---@param max_bytes integer
---@return string out, boolean omitted, integer omitted_bytes
function M.excerpt_middle(text, max_bytes)
  text = tostring(text or '')
  if #text <= max_bytes then
    return text, false, 0
  end
  if max_bytes <= 0 then
    return string.format('[HARNESS OMITTED %d BYTES FOR BRIEF BUDGET — UNREVIEWED; NOT MODEL TRUNCATION]', #text), true, #text
  end
  local probe_marker = string.format('\n\n... [HARNESS OMITTED %d BYTES FOR BRIEF BUDGET — UNREVIEWED; NOT MODEL TRUNCATION] ...\n\n', #text)
  local content_budget = max_bytes - #probe_marker
  if content_budget < 80 then
    -- Too tight for head+tail+full marker: emit concise explicit marker + tail if room permits
    local short_marker = string.format('[HARNESS OMITTED %d BYTES — UNREVIEWED; NOT MODEL TRUNCATION]', #text)
    if max_bytes < #short_marker then
      local tiny = string.format('[HARNESS OMITTED %dB — UNREVIEWED]', #text)
      if max_bytes < #tiny then
        return util.clip(tiny, max_bytes), true, #text
      end
      return tiny, true, #text
    end
    if max_bytes <= #short_marker + 24 then
      return short_marker, true, #text
    end
    local tail_room = max_bytes - #short_marker - 2
    local tail = util.clip_tail(text, tail_room)
    local omitted = math.max(0, #text - #tail)
    return string.format('[HARNESS OMITTED %d BYTES — UNREVIEWED; NOT MODEL TRUNCATION]\n%s', omitted, tail), true, omitted
  end
  local head_cap = math.floor(content_budget * 0.35)
  local tail_cap = content_budget - head_cap
  local head = util.clip(text, head_cap)
  local tail = util.clip_tail(text, tail_cap)
  local omitted = math.max(1, #text - #head - #tail)
  local marker = string.format('\n\n... [HARNESS OMITTED %d BYTES FOR BRIEF BUDGET — UNREVIEWED; NOT MODEL TRUNCATION] ...\n\n', omitted)
  return head .. marker .. tail, true, omitted
end

local function section_header(sec, omitted, omitted_bytes, orig_len)
  if sec.inline then
    return sec.header or ''
  end
  local base = sec.header or ''
  if not omitted then
    return base
  end
  local clean_base = base:gsub(':%s*$', '')
  if sec.is_answer then
    return string.format(
      '%s (EXCERPTED BY HARNESS: %d/%d bytes omitted for brief budget — UNREVIEWED; NOT model truncation):',
      clean_base,
      omitted_bytes,
      orig_len
    )
  end
  return string.format(
    '%s (EXCERPTED BY HARNESS: %d/%d bytes omitted — unreviewed):',
    clean_base,
    omitted_bytes,
    orig_len
  )
end

local function render_one(sec, alloc)
  local raw = sec.body
  if sec.inline then
    if alloc >= #raw then
      return (sec.header or '') .. raw
    end
    local ex = M.excerpt_middle(raw, alloc)
    return (sec.header or '') .. ex
  end
  if alloc >= #raw then
    if (sec.header or '') == '' then
      return raw
    end
    return sec.header .. '\n' .. raw
  end
  if alloc <= 0 then
    local hdr = section_header(sec, true, #raw, #raw)
    local body = string.format('[HARNESS OMITTED ENTIRE SECTION (%d bytes) FOR BRIEF BUDGET — UNREVIEWED]', #raw)
    return hdr ~= '' and (hdr .. '\n' .. body) or body
  end
  local ex, omitted, omitted_bytes = M.excerpt_middle(raw, alloc)
  local hdr = section_header(sec, omitted, omitted_bytes, #raw)
  return hdr ~= '' and (hdr .. '\n' .. ex) or ex
end

local function render_all(items, allocs)
  local blocks = {}
  for i, sec in ipairs(items) do
    table.insert(blocks, render_one(sec, allocs[i]))
  end
  return table.concat(blocks, '\n\n')
end

--- Minimum byte size below which omitting a section would actually add more
--- marker overhead than keeping the text verbatim.
local MIN_OMIT_WORTHWHILE = 160

--- Reduce `allocs` across indices `idxs` down to `floor_fn(sec)` until `excess <= 0`.
local function shrink_group(items, allocs, idxs, excess, floor_fn)
  if excess <= 0 or #idxs == 0 then
    return excess
  end
  local total_reducible = 0
  local reducibles = {}
  for _, i in ipairs(idxs) do
    local sec = items[i]
    local base_floor = (#sec.body <= MIN_OMIT_WORTHWHILE) and #sec.body or math.max(0, floor_fn(sec))
    local fl = math.min(allocs[i], base_floor)
    local r = math.max(0, allocs[i] - fl)
    reducibles[i] = r
    total_reducible = total_reducible + r
  end
  if total_reducible <= 0 then
    return excess
  end
  local take = math.min(excess, total_reducible)
  local taken = 0
  for _, i in ipairs(idxs) do
    local r = reducibles[i]
    if r > 0 then
      local cut = math.min(r, math.ceil(take * (r / total_reducible)))
      if taken + cut > take then
        cut = take - taken
      end
      allocs[i] = allocs[i] - cut
      taken = taken + cut
    end
  end
  -- Absorb any 1-byte rounding residue
  if taken < take then
    for _, i in ipairs(idxs) do
      local sec = items[i]
      local base_floor = (#sec.body <= MIN_OMIT_WORTHWHILE) and #sec.body or math.max(0, floor_fn(sec))
      local fl = math.min(allocs[i], base_floor)
      local rem = math.max(0, allocs[i] - fl)
      if rem > 0 then
        local cut = math.min(rem, take - taken)
        allocs[i] = allocs[i] - cut
        taken = taken + cut
        if taken >= take then
          break
        end
      end
    end
  end
  return excess - taken
end

--- Compose a review brief strictly within `max_bytes` using priority-based
--- dynamic budget allocation across sections.
---@param sections table[] list of { key?, header, body, inline?, priority (1..4), min_bytes?, is_answer? }
---@param max_bytes integer? total byte budget (default 24000)
---@param opts {reserve_overhead:integer?, redact:boolean?}?
---@return string brief, {truncated:boolean, truncated_keys:string[], bytes:integer, budget:integer}
function M.compose(sections, max_bytes, opts)
  opts = opts or {}
  local raw_max = tonumber(max_bytes) or 24000
  local overhead = math.max(0, tonumber(opts.reserve_overhead) or 32)
  if raw_max <= overhead then
    overhead = 0
  end
  local budget = math.max(1, raw_max - overhead)
  local do_redact = opts.redact ~= false

  local items = {}
  for _, sec in ipairs(sections or {}) do
    local raw = tostring(sec.body or '')
    if do_redact then
      raw = util.redact(raw)
    end
    if raw ~= '' or sec.keep_empty then
      table.insert(items, {
        key = sec.key or sec.header or 'section',
        header = sec.header or '',
        body = raw,
        inline = sec.inline == true,
        priority = tonumber(sec.priority) or 3,
        min_bytes = math.max(0, tonumber(sec.min_bytes) or 0),
        is_answer = sec.is_answer == true,
      })
    end
  end
  if #items == 0 then
    return '', { truncated = false, truncated_keys = {}, bytes = 0, budget = budget }
  end

  local allocs = {}
  for i, sec in ipairs(items) do
    allocs[i] = #sec.body
  end

  -- Fast path: everything fits verbatim with ZERO omission!
  local full = render_all(items, allocs)
  if #full <= budget then
    return full, { truncated = false, truncated_keys = {}, bytes = #full, budget = budget }
  end

  -- Group indices by priority tier (4 = lowest, 1 = highest)
  local by_tier = { {}, {}, {}, {} }
  for i, sec in ipairs(items) do
    local p = math.max(1, math.min(4, sec.priority))
    table.insert(by_tier[p], i)
  end

  -- Estimate header + omitted-notice overhead and iteratively fit within `budget`.
  -- Order of compression:
  --   1) Tier 4 (ledger, tool evidence) -> min_bytes
  --   2) Tier 3 (notes, action digests, Task Spec) -> min_bytes
  --   3) Tier 2 (diff) -> min_bytes (preserves code review core)
  --   4) Tier 4 -> 0 (drop entire low-priority sections before touching answer/diff floor)
  --   5) Tier 3 -> 0
  --   6) Tier 1 (answer/request) -> min_bytes (keeps short inline verification intact)
  --   7) Tier 2 -> 240, then Tier 1 -> 120 (only under extremely tight max_brief_bytes)
  local passes = {
    { tier = 4, floor = function(s) return s.min_bytes end },
    { tier = 3, floor = function(s) return s.min_bytes end },
    { tier = 2, floor = function(s) return s.min_bytes end },
    { tier = 4, floor = function() return 0 end },
    { tier = 3, floor = function() return 0 end },
    { tier = 1, floor = function(s) return s.inline and #s.body or s.min_bytes end },
    { tier = 2, floor = function() return 240 end },
    { tier = 1, floor = function(s) return s.inline and math.min(#s.body, 160) or 160 end },
    { tier = 2, floor = function() return 0 end },
    { tier = 1, floor = function(s) return s.inline and math.min(#s.body, 120) or 80 end },
  }

  local rendered = full
  for _, step in ipairs(passes) do
    local excess = #rendered - budget
    if excess <= 0 then
      break
    end
    -- Account for extra header/marker bytes that appear when a section transitions from full -> excerpted
    local extra_pad = 0
    for _, i in ipairs(by_tier[step.tier]) do
      if allocs[i] >= #items[i].body and step.floor(items[i]) < #items[i].body then
        extra_pad = extra_pad + 120
      end
    end
    shrink_group(items, allocs, by_tier[step.tier], excess + extra_pad, step.floor)
    rendered = render_all(items, allocs)
  end

  -- Final tightening loop (at most 3 quick iterations) so `Advisor:review` NEVER double-truncates
  for _ = 1, 3 do
    local excess = #rendered - budget
    if excess <= 0 then
      break
    end
    -- Trim from lowest priority non-zero section first, then largest excerpted section
    local trimmed = false
    for p = 4, 1, -1 do
      local idxs = {}
      for _, i in ipairs(by_tier[p]) do
        if allocs[i] > 0 and not (items[i].inline and #items[i].body <= 160) then
          table.insert(idxs, i)
        end
      end
      if #idxs > 0 then
        local before = excess
        excess = shrink_group(items, allocs, idxs, excess, function()
          return p == 1 and 80 or 0
        end)
        if excess < before then
          trimmed = true
          break
        end
      end
    end
    rendered = render_all(items, allocs)
    if not trimmed then
      break
    end
  end

  local truncated_keys = {}
  local truncated_set = {}
  local function mark_trunc(k)
    if not truncated_set[k] then
      truncated_set[k] = true
      table.insert(truncated_keys, k)
    end
  end
  for i, sec in ipairs(items) do
    if allocs[i] < #sec.body then
      mark_trunc(sec.key)
    end
  end

  -- Strict small-budget guarantee: if section headers + markers still exceed
  -- `budget` under very small `max_brief_bytes`, drop lowest-priority sections
  -- into one compact omitted-sections line first, then apply a single bounded
  -- fallback so `#rendered <= budget` ALWAYS holds without Advisor double-clipping.
  if #rendered > budget then
    local dropped_keys = {}
    local active = {}
    for i = 1, #items do
      active[i] = true
    end
    local function render_active()
      local blocks = {}
      for i, sec in ipairs(items) do
        if active[i] then
          table.insert(blocks, render_one(sec, allocs[i]))
        end
      end
      if #dropped_keys > 0 then
        table.insert(blocks, string.format('[HARNESS OMITTED SECTIONS FOR BRIEF BUDGET (%s) — UNREVIEWED]', table.concat(dropped_keys, ', ')))
      end
      return table.concat(blocks, '\n\n')
    end
    for p = 4, 2, -1 do
      if #rendered <= budget then
        break
      end
      for _, i in ipairs(by_tier[p]) do
        if active[i] and #rendered > budget then
          active[i] = false
          table.insert(dropped_keys, items[i].key)
          mark_trunc(items[i].key)
          rendered = render_active()
        end
      end
    end
    if #rendered > budget then
      -- Shrink remaining active Tier 1 bodies directly to fit the exact remaining budget
      local active_t1 = {}
      for _, i in ipairs(by_tier[1]) do
        if active[i] then
          table.insert(active_t1, i)
        end
      end
      for _ = 1, 3 do
        local ex = #rendered - budget
        if ex <= 0 then
          break
        end
        shrink_group(items, allocs, active_t1, ex, function()
          return 0
        end)
        rendered = render_active()
      end
      for _, i in ipairs(active_t1) do
        if allocs[i] < #items[i].body then
          mark_trunc(items[i].key)
        end
      end
    end
    if #rendered > budget then
      -- Absolute final guarantee for extreme budgets (e.g. max_brief_bytes < 400):
      -- single explicit excerpt keeping the end within `budget`.
      for i, sec in ipairs(items) do
        if active[i] then
          mark_trunc(sec.key)
        end
      end
      rendered = (M.excerpt_middle(rendered, budget))
      if #rendered > budget then
        rendered = util.clip(rendered, budget)
      end
    end
  end

  return rendered, {
    truncated = #truncated_keys > 0,
    truncated_keys = truncated_keys,
    bytes = #rendered,
    budget = budget,
  }
end

--- Collect session changes diff for review briefs, omitting protected file bodies.
---@param ctrl Coagent.Controller
---@param opts {protected_note:string?}?
---@return string
function M.changes_diff(ctrl, opts)
  local note = (opts and opts.protected_note) or 'its diff is not shown'
  local parts = {}
  for _, ch in ipairs(ctrl.session.changes:list()) do
    if ch.status == 'unchanged' then
      -- nothing to show
    elseif ctrl.ws:check(ch.rel, ctrl.ws.root).protected then
      table.insert(parts, ch.rel .. ': changed, a protected file (' .. note .. ')')
    else
      local d = ctrl.session.changes:diff(ch.abs)
      if d ~= '' then
        table.insert(parts, d)
      end
    end
  end
  return table.concat(parts, '\n')
end

return M
