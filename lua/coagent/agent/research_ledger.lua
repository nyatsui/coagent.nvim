--- Research Ledger / Evidence Ledger (`research.md` inside existing Ledger).
---
--- Extends `coagent.nvim`'s single Project Ledger with structured, traceable
--- scientific records without introducing a parallel memory system:
---   Research Question (RQ) -> Hypothesis (H) -> Experiment Plan (EP)
---     -> Experiment Run (EXP-#n in experiments.jsonl)
---     -> Evidence (EV) -> Claim (CLM)
--- plus Prior Work (PW), Limitations (LIM), Open Questions (OQ), Next Actions (NA).
---
--- Reuses `ledger.lua`'s `.history/` snapshots, `/ledger undo`, `.meta.json`
--- user-edit protection, and `repo_intel.lua`'s zero-LLM EN/JA tokenization.
local util = require('coagent.core.util')
local RepoIntel = require('coagent.agent.repo_intel')

local M = {}

M.SECTION_NAMES = {
  'Research Questions',
  'Hypotheses',
  'Prior Work',
  'Experiment Plans',
  'Claims and Evidence',
  'Limitations and Open Questions',
  'Next Actions',
}

--- Mapping from entry kind / ID prefix to its canonical section & schema metadata.
M.KINDS = {
  rq = { prefix = 'RQ', section = 'Research Questions', fields = { 'Question', 'Motivation', 'Scope', 'Success criteria', 'Status', 'Updated' } },
  hypothesis = { prefix = 'H', section = 'Hypotheses', fields = { 'RQ', 'Statement', 'Competing', 'Falsification', 'Status', 'Evidence', 'Updated' } },
  prior_work = { prefix = 'PW', section = 'Prior Work', fields = { 'Citation', 'Source', 'Locator', 'Checked scope', 'Verification', 'Summary', 'Limitations', 'Related', 'Updated' } },
  plan = { prefix = 'EP', section = 'Experiment Plans', fields = { 'RQ', 'Hypothesis', 'Competing', 'Purpose', 'Baseline', 'Independent vars', 'Dependent vars', 'Controlled vars', 'Dataset/Split', 'Ablations', 'Confounders', 'Reproducibility', 'Budget', 'Decision criteria', 'Falsification condition', 'Duplicate check', 'Runs', 'Status', 'Updated' } },
  evidence = { prefix = 'EV', section = 'Claims and Evidence', fields = { 'Kind', 'Trust', 'RQ', 'Hypothesis', 'Plan', 'Source', 'Locator', 'Commit', 'Summary', 'Statistics', 'Artifacts', 'Source updated', 'Ingested', 'Verification', 'Updated' } },
  claim = { prefix = 'CLM', section = 'Claims and Evidence', fields = { 'Statement', 'Status', 'Trust', 'Evidence', 'Source', 'Locator', 'RQ', 'Hypothesis', 'Caveats', 'Updated' } },
  limitation = { prefix = 'LIM', section = 'Limitations and Open Questions', fields = { 'Related', 'Description', 'Impact', 'Status', 'Updated' } },
  open_question = { prefix = 'OQ', section = 'Limitations and Open Questions', fields = { 'Related', 'Description', 'Next step', 'Status', 'Updated' } },
  next_action = { prefix = 'NA', section = 'Next Actions', fields = { 'Priority', 'Related', 'Action', 'Stop criteria', 'Status', 'Updated' } },
}

M.PREFIX_TO_KIND = {}
for k, spec in pairs(M.KINDS) do
  M.PREFIX_TO_KIND[spec.prefix] = k
end

M.EVIDENCE_KINDS = {
  observed_fact = true,
  statistical = true,
  inference = true,
  negative_result = true,
  literature = true,
}

M.EVIDENCE_TRUST = {
  observed_by_coagent = true,
  historical_log = true,
  report_claimed = true,
  code_inferred = true,
  researcher_interpretation = true,
  llm_inferred = true,
  unverified = true,
}

M.HYPOTHESIS_STATUS = {
  open = true,
  supported = true,
  refuted = true,
  inconclusive = true,
}

M.VERIFICATION_STATUS = {
  verified = true,
  partial = true,
  unverified = true,
  refuted = true,
}

M.CLAIM_STATUS = {
  supported = true,
  tentative = true,
  refuted = true,
  unverified = true,
}

local function is_fence(line)
  return line:match('^%s*```') ~= nil or line:match('^%s*~~~') ~= nil
end

local function norm_key(k)
  return (tostring(k or ''):lower():gsub('[%s/%-]+', '_'):gsub('^_+', ''):gsub('_+$', ''))
end

local function clean_val(v)
  if v == nil then
    return nil
  end
  if type(v) == 'table' then
    local parts = {}
    for _, x in ipairs(v) do
      local s = vim.trim(tostring(x or ''))
      if s ~= '' then
        table.insert(parts, s)
      end
    end
    v = table.concat(parts, ', ')
  end
  local s = vim.trim(util.redact(tostring(v)):gsub('\r', ''):gsub('\n+', ' '))
  return s ~= '' and s or nil
end

--- Extract all structured research / experiment IDs referenced in text.
--- Supports `RQ-001`, `H-001`, `PW-001`, `EP-001`, `EV-001`, `CLM-001`,
--- `LIM-001`, `OQ-001`, `NA-001`, and `EXP-#1` / `EXP-1`.
---@param text string?
---@return string[]
function M.extract_refs(text)
  if type(text) ~= 'string' or text == '' then
    return {}
  end
  local out, seen = {}, {}
  local function add(id)
    if not seen[id] then
      seen[id] = true
      table.insert(out, id)
    end
  end
  for prefix, num in text:gmatch('(%u%u?%u?)%-(%d+)') do
    if M.PREFIX_TO_KIND[prefix] then
      add(string.format('%s-%03d', prefix, tonumber(num)))
    elseif prefix == 'EXP' then
      add('EXP-#' .. tostring(tonumber(num)))
    end
  end
  for num in text:gmatch('EXP%-#(%d+)') do
    add('EXP-#' .. tostring(tonumber(num)))
  end
  return out
end

--- Parse `research.md` into structured entries indexed by ID and kind.
---@param text string?
---@return {items:table[], by_id:table<string,table>, by_kind:table<string,table[]>}
function M.parse(text)
  local items, by_id, by_kind = {}, {}, {}
  for k in pairs(M.KINDS) do
    by_kind[k] = {}
  end
  local cur, fence = nil, false
  for _, line in ipairs(vim.split(text or '', '\n', { plain = true })) do
    if is_fence(line) then
      fence = not fence
    end
    local prefix, num, title
    if not fence then
      prefix, num, title = line:match('^###%s+(%u%u?%u?)%-(%d+)%s*[:%-·]?%s*(.-)%s*$')
    end
    if prefix and M.PREFIX_TO_KIND[prefix] then
      local kind = M.PREFIX_TO_KIND[prefix]
      local id = string.format('%s-%03d', prefix, tonumber(num))
      cur = {
        id = id,
        num = tonumber(num),
        prefix = prefix,
        kind = kind,
        section = M.KINDS[kind].section,
        title = vim.trim(title or ''),
        fields = {},
        raw_lines = {},
      }
      table.insert(items, cur)
      by_id[id] = cur
      table.insert(by_kind[kind], cur)
    elseif cur then
      if not fence and line:match('^##%s+') then
        cur = nil
      else
        table.insert(cur.raw_lines, line)
        local k, v = line:match('^%-%s*([^:]+):%s*(.*)$')
        if k then
          local nk = norm_key(k)
          local val = vim.trim(v or '')
          if val ~= '' then
            cur.fields[nk] = val
          end
        end
      end
    end
  end
  for _, it in ipairs(items) do
    it.raw = vim.trim(table.concat(it.raw_lines, '\n'))
    it.raw_lines = nil
    local refs = {}
    for _, v in pairs(it.fields) do
      for _, r in ipairs(M.extract_refs(v)) do
        if r ~= it.id then
          refs[r] = true
        end
      end
    end
    it.refs = vim.tbl_keys(refs)
    table.sort(it.refs)
  end
  return { items = items, by_id = by_id, by_kind = by_kind }
end

--- Render one structured entry into Markdown (`### PREFIX-NNN: Title` + bullets).
---@param kind string
---@param id string
---@param title string
---@param fields table<string, any>
---@return string
function M.format_entry(kind, id, title, fields)
  local spec = M.KINDS[kind]
  local lines = { string.format('### %s: %s', id, clean_val(title) or id) }
  local emitted = {}
  local norm_fields = {}
  for k, v in pairs(fields or {}) do
    norm_fields[norm_key(k)] = clean_val(v)
  end
  for _, label in ipairs(spec.fields) do
    local nk = norm_key(label)
    local val = norm_fields[nk]
    if val then
      table.insert(lines, string.format('- %s: %s', label, val))
      emitted[nk] = true
    end
  end
  -- Preserve any extra custom fields deterministically
  local extra = {}
  for nk, val in pairs(norm_fields) do
    if val and not emitted[nk] then
      table.insert(extra, nk)
    end
  end
  table.sort(extra)
  for _, nk in ipairs(extra) do
    local label = nk:gsub('_', ' '):gsub('^%l', string.upper)
    table.insert(lines, string.format('- %s: %s', label, norm_fields[nk]))
  end
  return table.concat(lines, '\n')
end

--- Read and parse `research.md` from a `Ledger` instance.
---@param ledger Coagent.Ledger?
---@return {items:table[], by_id:table<string,table>, by_kind:table<string,table[]>}
function M.read(ledger)
  if not ledger then
    return M.parse('')
  end
  return M.parse(ledger:read('research') or '')
end

---@param ledger Coagent.Ledger?
---@param id string
---@return table?
function M.get(ledger, id)
  if not ledger or type(id) ~= 'string' then
    return nil
  end
  local norm = id:upper():gsub('^%s+', ''):gsub('%s+$', '')
  local prefix, num = norm:match('^(%u%u?%u?)%-(%d+)$')
  if prefix and num then
    norm = string.format('%s-%03d', prefix, tonumber(num))
  end
  return M.read(ledger).by_id[norm]
end

---@param ledger Coagent.Ledger?
---@param kind string?
---@return table[]
function M.list(ledger, kind)
  local parsed = M.read(ledger)
  if kind then
    return parsed.by_kind[kind] or {}
  end
  return parsed.items
end

--- Insert or update a structured research entry inside `research.md` via
--- `Ledger:update_sections`, preserving snapshots and user-edit protection.
---@param ledger Coagent.Ledger
---@param kind string key of `M.KINDS` (rq|hypothesis|prior_work|plan|evidence|claim|limitation|open_question|next_action)
---@param opts table { id?, title, fields? (or top-level field keys) }
---@return table? res { id, created, pending }, string? err
function M.upsert(ledger, kind, opts)
  local spec = M.KINDS[kind]
  if not spec then
    return nil, 'unknown research ledger kind: ' .. tostring(kind)
  end
  if not ledger then
    return nil, 'ledger is not available'
  end
  opts = opts or {}
  ledger:ensure()
  -- Ensure `research.md` exists on disk if this ledger was created before Research Mode
  if not ledger:read('research') then
    ledger:ensure_file('research')
  end

  local parsed = M.read(ledger)
  local id = opts.id
  if type(id) == 'string' and vim.trim(id) ~= '' then
    local p, n = vim.trim(id):upper():match('^(%u%u?%u?)%-(%d+)$')
    if not p or p ~= spec.prefix then
      return nil, string.format('id "%s" does not match prefix "%s-" for kind "%s"', tostring(id), spec.prefix, kind)
    end
    id = string.format('%s-%03d', p, tonumber(n))
  else
    local max_n = 0
    for _, it in ipairs(parsed.by_kind[kind] or {}) do
      if (it.num or 0) > max_n then
        max_n = it.num
      end
    end
    id = string.format('%s-%03d', spec.prefix, max_n + 1)
  end

  local existing = parsed.by_id[id]
  local fields = existing and vim.deepcopy(existing.fields) or {}
  -- Accept fields nested in `opts.fields` or directly on `opts`
  for k, v in pairs(opts.fields or {}) do
    fields[norm_key(k)] = v
  end
  local reserved = { id = true, kind = true, title = true, fields = true, action = true, name = true }
  for k, v in pairs(opts) do
    if not reserved[k] then
      fields[norm_key(k)] = v
    end
  end

  -- Apply sensible defaults & validate enums gently
  if kind == 'rq' and not fields.status then
    fields.status = 'active'
  elseif kind == 'hypothesis' then
    if fields.status and not M.HYPOTHESIS_STATUS[tostring(fields.status):lower()] then
      return nil, 'invalid hypothesis status: ' .. tostring(fields.status) .. ' (open|supported|refuted|inconclusive)'
    end
    fields.status = (fields.status and tostring(fields.status):lower()) or 'open'
  elseif kind == 'prior_work' then
    if fields.verification and not M.VERIFICATION_STATUS[tostring(fields.verification):lower()] then
      return nil, 'invalid verification status: ' .. tostring(fields.verification) .. ' (verified|partial|unverified|refuted)'
    end
    fields.verification = (fields.verification and tostring(fields.verification):lower()) or 'unverified'
  elseif kind == 'plan' and not fields.status then
    fields.status = 'planned'
  elseif kind == 'evidence' then
    if fields.kind and not M.EVIDENCE_KINDS[tostring(fields.kind):lower()] then
      return nil, 'invalid evidence kind: ' .. tostring(fields.kind) .. ' (observed_fact|statistical|inference|negative_result|literature)'
    end
    fields.kind = (fields.kind and tostring(fields.kind):lower()) or 'observed_fact'
    fields.verification = (fields.verification and tostring(fields.verification):lower()) or 'verified'
  elseif kind == 'claim' then
    if fields.status and not M.CLAIM_STATUS[tostring(fields.status):lower()] then
      return nil, 'invalid claim status: ' .. tostring(fields.status) .. ' (supported|tentative|refuted|unverified)'
    end
    -- Guardrail: a claim without any backing evidence cannot be marked 'supported'
    if (fields.status == 'supported') and not clean_val(fields.evidence) then
      fields.status = 'unverified'
      fields.caveats = clean_val(fields.caveats) or 'Downgraded to unverified: no linked evidence (EV-*/EXP-*/PW-*).'
    end
    fields.status = (fields.status and tostring(fields.status):lower()) or (clean_val(fields.evidence) and 'tentative' or 'unverified')
  elseif (kind == 'limitation' or kind == 'open_question' or kind == 'next_action') and not fields.status then
    fields.status = 'open'
  end
  fields.updated = os.date('%Y-%m-%d')

  local title = clean_val(opts.title) or (existing and existing.title) or clean_val(fields.question) or clean_val(fields.statement) or clean_val(fields.action) or id

  -- Rebuild only the target section preserving all other entries in that section
  local blocks = {}
  local replaced = false
  for _, it in ipairs(parsed.items) do
    if it.section == spec.section then
      if it.id == id then
        table.insert(blocks, M.format_entry(kind, id, title, fields))
        replaced = true
      else
        table.insert(blocks, M.format_entry(it.kind, it.id, it.title, it.fields))
      end
    end
  end
  if not replaced then
    table.insert(blocks, M.format_entry(kind, id, title, fields))
  end

  local ures = ledger:update_sections('research', { [spec.section] = table.concat(blocks, '\n\n') })
  local pending = ures and ures.pending and #ures.pending > 0 or false
  -- Updating an existing entry directly re-verifies it; clear any stale flag in meta.research_init
  if not pending and ledger._meta and ledger._save_meta then
    local meta = ledger:_meta()
    if type(meta.research_init) == 'table' and type(meta.research_init.stale_entries) == 'table' and meta.research_init.stale_entries[id] then
      meta.research_init.stale_entries[id] = nil
      ledger:_save_meta(meta)
    end
  end
  return {
    id = id,
    kind = kind,
    section = spec.section,
    created = existing == nil,
    pending = pending,
    status = fields.status or fields.verification,
  }
end

--- Trace full upstream/downstream lineage around an ID (RQ <-> H <-> EP <-> EXP <-> EV <-> CLM <-> PW).
---@param ledger Coagent.Ledger
---@param id string
---@param exp_log Coagent.Experiments?
---@return {root:table?, related:table[], experiments:table[]}
function M.trace(ledger, id, exp_log)
  local parsed = M.read(ledger)
  local root = M.get(ledger, id)
  if not root then
    return { root = nil, related = {}, experiments = {} }
  end
  -- Build undirected adjacency graph across research entries
  local adj = {}
  local function link(a, b)
    adj[a] = adj[a] or {}
    adj[b] = adj[b] or {}
    adj[a][b] = true
    adj[b][a] = true
  end
  for _, it in ipairs(parsed.items) do
    for _, r in ipairs(it.refs or {}) do
      link(it.id, r)
    end
  end
  local visited = { [root.id] = true }
  local queue = { root.id }
  local related, exp_ids = {}, {}
  while #queue > 0 do
    local cur_id = table.remove(queue, 1)
    for nb in pairs(adj[cur_id] or {}) do
      if not visited[nb] then
        visited[nb] = true
        if nb:match('^EXP%-#(%d+)$') then
          table.insert(exp_ids, tonumber(nb:match('^EXP%-#(%d+)$')))
        elseif parsed.by_id[nb] then
          table.insert(related, parsed.by_id[nb])
          table.insert(queue, nb)
        end
      end
    end
  end
  table.sort(related, function(a, b)
    return a.id < b.id
  end)
  table.sort(exp_ids)
  local experiments = {}
  if exp_log then
    for _, eid in ipairs(exp_ids) do
      local e = exp_log:get(eid)
      if e then
        table.insert(experiments, e)
      end
    end
  end
  return { root = root, related = related, experiments = experiments }
end

--- Find the last `<research_ledger rev="...">` already injected into `messages`
--- (mirrors `Ledger.injected_rev` so `/rewind`, `/compact`, and session restore
--- stay automatically consistent without a separate state field).
---@param messages table[]?
---@return string?
function M.injected_rev(messages)
  for i = #(messages or {}), 1, -1 do
    local m = messages[i]
    if m and m.role == 'user' and type(m.content) == 'string' then
      local rev = m.content:match('<research_ledger rev="([^"]+)">')
      if rev then
        return rev
      end
    end
  end
  return nil
end

--- Detect experiments in `experiments.jsonl` that are NOT linked to any
--- Research Question, Hypothesis, Experiment Plan, or Evidence entry.
---@param ledger Coagent.Ledger?
---@param exp_log Coagent.Experiments?
---@param opts {since_id:integer?}?
---@return {id:integer, name:string?, command:string, status:string?}[]
function M.unlinked_experiments(ledger, exp_log, opts)
  opts = opts or {}
  if not (exp_log and exp_log:enabled()) then
    return {}
  end
  local parsed = M.read(ledger)
  local linked_exp = {}
  for _, it in ipairs(parsed.items) do
    for _, r in ipairs(it.refs or {}) do
      local num = r:match('^EXP%-#(%d+)$')
      if num then
        linked_exp[tonumber(num)] = true
      end
    end
  end
  local out = {}
  local since_id = tonumber(opts.since_id) or 0
  for _, e in ipairs(exp_log:list() or {}) do
    if (e.id or 0) > since_id then
      local has_meta = (e.rq_id and e.rq_id ~= '') or (e.hypothesis_id and e.hypothesis_id ~= '') or (e.plan_id and e.plan_id ~= '')
      if not has_meta and not linked_exp[e.id] then
        table.insert(out, {
          id = e.id,
          name = e.name,
          command = e.command or '',
          status = e.status,
        })
      end
    end
  end
  return out
end

--- Normalized signature string for duplicate / structural change detection.
local function norm_sig(s)
  return vim.trim(tostring(s or ''):lower():gsub('%s+', ' '))
end

--- Capture a zero-LLM structural snapshot of Research Ledger + Experiment Log
--- for deterministic progress evaluation in Research Loop.
---@param ledger Coagent.Ledger?
---@param exp_log Coagent.Experiments?
---@return table
function M.progress_snapshot(ledger, exp_log)
  local parsed = M.read(ledger)
  local snap = {
    ev_sigs = {},
    hyp_status = {},
    hyp_sigs = {},
    clm_grounded = {},
    resolved_oq_lim = {},
    verified_pw = {},
    ep_sigs = {},
    exp_sigs = {},
  }
  for _, it in ipairs(parsed.by_kind.evidence or {}) do
    local sig = norm_sig((it.fields.kind or '') .. '|' .. (it.fields.summary or it.title or '') .. '|' .. (it.fields.source or ''))
    if sig ~= '||' then
      snap.ev_sigs[sig] = it.id
    end
  end
  for _, it in ipairs(parsed.by_kind.hypothesis or {}) do
    snap.hyp_status[it.id] = (it.fields.status or 'open'):lower()
    if it.fields.falsification then
      local sig = norm_sig((it.fields.statement or it.title or '') .. '|' .. it.fields.falsification)
      snap.hyp_sigs[sig] = it.id
    end
  end
  for _, it in ipairs(parsed.by_kind.claim or {}) do
    local refs = M.extract_refs(it.fields.evidence or '')
    if #refs > 0 then
      snap.clm_grounded[it.id] = (it.fields.status or 'tentative'):lower()
    end
  end
  for _, kind in ipairs({ 'open_question', 'limitation' }) do
    for _, it in ipairs(parsed.by_kind[kind] or {}) do
      if (it.fields.status or 'open'):lower() == 'resolved' then
        snap.resolved_oq_lim[it.id] = true
      end
    end
  end
  for _, it in ipairs(parsed.by_kind.prior_work or {}) do
    local v = (it.fields.verification or 'unverified'):lower()
    if v == 'verified' or v == 'partial' then
      snap.verified_pw[it.id] = v
    end
  end
  for _, it in ipairs(parsed.by_kind.plan or {}) do
    local sig = norm_sig((it.fields.purpose or it.title or '') .. '|' .. (it.fields.baseline or '') .. '|' .. (it.fields.independent_vars or ''))
    if sig ~= '||' then
      snap.ep_sigs[sig] = it.id
    end
  end
  if exp_log and exp_log:enabled() then
    for _, e in ipairs(exp_log:list() or {}) do
      local sig = norm_sig(e.command or '')
      if sig ~= '' then
        snap.exp_sigs[sig] = e.id
      end
    end
  end
  return snap
end

--- Compare two structural snapshots (`before`, `after`) without any LLM calls.
--- Recognizes genuine scientific progress (new non-duplicate Evidence,
--- Hypothesis status transition or new falsifiable Hypothesis, grounded Claim
--- update, resolved Open Question/Limitation, newly verified Prior Work, new
--- non-duplicate Experiment Plan or Experiment Run) while rejecting cosmetic
--- wording edits, date bumps, Next Action rewrites, and duplicate entries.
---@param before table?
---@param after table?
---@return {progressed:boolean, reasons:string[]}
function M.diff_progress(before, after)
  before = before or {}
  after = after or {}
  local reasons = {}

  local new_ev = 0
  for sig in pairs(after.ev_sigs or {}) do
    if not (before.ev_sigs or {})[sig] then
      new_ev = new_ev + 1
    end
  end
  if new_ev > 0 then
    table.insert(reasons, string.format('+%d new evidence', new_ev))
  end

  local hyp_changed = 0
  for id, st in pairs(after.hyp_status or {}) do
    local prev = (before.hyp_status or {})[id]
    if prev and prev ~= st then
      hyp_changed = hyp_changed + 1
    end
  end
  if hyp_changed > 0 then
    table.insert(reasons, string.format('%d hypothesis status transition(s)', hyp_changed))
  end

  local new_hyp = 0
  for sig in pairs(after.hyp_sigs or {}) do
    if not (before.hyp_sigs or {})[sig] then
      new_hyp = new_hyp + 1
    end
  end
  if new_hyp > 0 then
    table.insert(reasons, string.format('+%d new falsifiable hypothesis', new_hyp))
  end

  local clm_upd = 0
  for id, st in pairs(after.clm_grounded or {}) do
    if (before.clm_grounded or {})[id] ~= st then
      clm_upd = clm_upd + 1
    end
  end
  if clm_upd > 0 then
    table.insert(reasons, string.format('%d grounded claim update(s)', clm_upd))
  end

  local resolved_q = 0
  for id in pairs(after.resolved_oq_lim or {}) do
    if not (before.resolved_oq_lim or {})[id] then
      resolved_q = resolved_q + 1
    end
  end
  if resolved_q > 0 then
    table.insert(reasons, string.format('%d open question/limitation resolved', resolved_q))
  end

  local new_pw = 0
  for id in pairs(after.verified_pw or {}) do
    if not (before.verified_pw or {})[id] then
      new_pw = new_pw + 1
    end
  end
  if new_pw > 0 then
    table.insert(reasons, string.format('+%d verified prior work', new_pw))
  end

  local new_ep = 0
  for sig in pairs(after.ep_sigs or {}) do
    if not (before.ep_sigs or {})[sig] then
      new_ep = new_ep + 1
    end
  end
  if new_ep > 0 then
    table.insert(reasons, string.format('+%d new experiment plan', new_ep))
  end

  local new_exp = 0
  for sig in pairs(after.exp_sigs or {}) do
    if not (before.exp_sigs or {})[sig] then
      new_exp = new_exp + 1
    end
  end
  if new_exp > 0 then
    table.insert(reasons, string.format('+%d new experiment run', new_exp))
  end

  return { progressed = #reasons > 0, reasons = reasons }
end

--- Local 0-LLM audit detecting ungrounded claims, unverified citations, broken
--- cross-references, duplicate entries, hypotheses without falsification
--- criteria, and unlinked experiments.
---@param ledger Coagent.Ledger?
---@param exp_log Coagent.Experiments?
---@return {issues:{id:string, severity:string, reason:string}[]}
function M.audit_integrity(ledger, exp_log)
  local parsed = M.read(ledger)
  local issues = {}
  local meta = (ledger and ledger._meta) and ledger:_meta() or {}
  local stale_entries = (type(meta.research_init) == 'table' and type(meta.research_init.stale_entries) == 'table')
      and meta.research_init.stale_entries
    or {}

  -- 1. Broken references (dangling RQ/H/PW/EP/EV/CLM/EXP links)
  for _, it in ipairs(parsed.items) do
    for _, ref in ipairs(it.refs or {}) do
      local exp_num = ref:match('^EXP%-#(%d+)$')
      if exp_num then
        if exp_log and exp_log:enabled() and not exp_log:get(tonumber(exp_num)) then
          table.insert(issues, { id = it.id, severity = 'major', reason = 'Broken reference to missing experiment ' .. ref .. '.' })
        end
      elseif not parsed.by_id[ref] then
        table.insert(issues, { id = it.id, severity = 'major', reason = 'Broken reference to missing entry ' .. ref .. '.' })
      end
    end
  end

  -- 2. Duplicate normalized statements/titles within the same kind
  for kind, list in pairs(parsed.by_kind or {}) do
    local seen = {}
    for _, it in ipairs(list) do
      local key = norm_sig(it.fields.statement or it.fields.question or it.fields.summary or it.title)
      if key ~= '' then
        if seen[key] then
          table.insert(issues, { id = it.id, severity = 'minor', reason = string.format('Possible duplicate %s entry (matches %s).', kind, seen[key]) })
        else
          seen[key] = it.id
        end
      end
    end
  end

  -- 3. Ungrounded claims
  for _, clm in ipairs(parsed.by_kind.claim or {}) do
    local ev_refs = M.extract_refs(clm.fields.evidence or '')
    if #ev_refs == 0 then
      table.insert(issues, { id = clm.id, severity = 'major', reason = 'Claim has no linked evidence (EV-*, EXP-#*, or PW-*).' })
    else
      local all_unverified = true
      local all_stale = true
      for _, ref in ipairs(ev_refs) do
        local target = parsed.by_id[ref]
        local is_stale = stale_entries[ref] ~= nil
        if not is_stale then
          all_stale = false
        end
        if ref:match('^EXP%-#') or (target and (target.fields.verification == 'verified' or target.fields.verification == 'partial') and not is_stale) then
          all_unverified = false
          break
        end
      end
      if all_stale and clm.fields.status == 'supported' then
        table.insert(issues, { id = clm.id, severity = 'major', reason = 'Claim marked "supported" relies only on stale evidence whose source changed or was deleted.' })
      elseif all_unverified and clm.fields.status == 'supported' then
        table.insert(issues, { id = clm.id, severity = 'major', reason = 'Claim marked "supported" relies only on unverified evidence/citations.' })
      end
    end
  end

  -- 4. Unverified citations & missing locators
  for _, pw in ipairs(parsed.by_kind.prior_work or {}) do
    if (pw.fields.verification or 'unverified') == 'unverified' then
      table.insert(issues, { id = pw.id, severity = 'minor', reason = 'Prior work citation is still marked unverified (inspect source/locator).' })
    elseif not pw.fields.locator then
      table.insert(issues, { id = pw.id, severity = 'minor', reason = 'Prior work entry is missing source locator (section/page/table/equation).' })
    end
  end

  -- 5. Hypotheses lacking falsification criteria
  for _, h in ipairs(parsed.by_kind.hypothesis or {}) do
    if not h.fields.falsification then
      table.insert(issues, { id = h.id, severity = 'minor', reason = 'Hypothesis lacks an explicit falsification criterion.' })
    end
  end

  -- 6. Unlinked experiments in experiments.jsonl
  local unlinked = M.unlinked_experiments(ledger, exp_log)
  if #unlinked > 0 then
    local ids = {}
    for i = 1, math.min(5, #unlinked) do
      table.insert(ids, 'EXP-#' .. tostring(unlinked[i].id))
    end
    table.insert(issues, {
      id = ids[1],
      severity = 'minor',
      reason = string.format(
        '%d experiment run(s) not linked to any Hypothesis/Plan/Evidence (%s%s); run /research analyze or record EV-*.',
        #unlinked,
        table.concat(ids, ', '),
        #unlinked > 5 and ', ...' or ''
      ),
    })
  end

  -- 7. Stale Research Init entries (modified/deleted underlying source or dependent claim)
  local stale_ids = vim.tbl_keys(stale_entries)
  table.sort(stale_ids)
  for _, sid in ipairs(stale_ids) do
    if parsed.by_id[sid] then
      local info = stale_entries[sid]
      local reason_txt = type(info) == 'table'
          and string.format(
            'Underlying source is stale (%s: %s); do not rely on this entry as currently valid until re-verified.',
            tostring(info.reason or 'source_changed'),
            tostring(info.source or info.via or 'unknown')
          )
        or 'Underlying source changed or was deleted; re-verify before relying on this entry.'
      table.insert(issues, { id = sid, severity = 'major', reason = reason_txt })
    end
  end

  return { issues = issues }
end

--- Local 0-LLM duplicate-experiment detector comparing a proposed experiment
--- description against existing Experiment Plans (`EP-*`) and `experiments.jsonl`.
---@param ledger Coagent.Ledger?
---@param exp_log Coagent.Experiments?
---@param query string
---@param opts {limit:integer?, min_score:number?}?
---@return {kind:'plan'|'run', id:string, title:string, score:number, summary:string}[]
function M.find_similar_experiments(ledger, exp_log, query, opts)
  opts = opts or {}
  local q_tokens = RepoIntel.tokenize(query or '')
  if #q_tokens == 0 then
    return {}
  end
  local qset = {}
  for _, tok in ipairs(q_tokens) do
    qset[tok] = true
  end
  local min_score = tonumber(opts.min_score) or 0.25
  local limit = tonumber(opts.limit) or 5
  local hits = {}

  local function overlap(text)
    local tks = RepoIntel.tokenize(text or '')
    if #tks == 0 then
      return 0
    end
    local seen, matched = {}, 0
    for _, tok in ipairs(tks) do
      if qset[tok] and not seen[tok] then
        seen[tok] = true
        matched = matched + 1
      end
    end
    return matched / math.max(1, math.min(#q_tokens, 8))
  end

  if ledger then
    local parsed = M.read(ledger)
    for _, ep in ipairs(parsed.by_kind.plan or {}) do
      local blob = table.concat({
        ep.title or '',
        ep.fields.purpose or '',
        ep.fields.baseline or '',
        ep.fields.independent_vars or '',
        ep.fields.dataset_split or '',
        ep.fields.ablations or '',
      }, ' ')
      local sc = overlap(blob)
      if sc >= min_score then
        table.insert(hits, {
          kind = 'plan',
          id = ep.id,
          title = ep.title,
          score = sc,
          summary = string.format('status=%s%s%s', ep.fields.status or 'planned', ep.fields.hypothesis and (', ' .. ep.fields.hypothesis) or '', ep.fields.runs and (', runs=' .. ep.fields.runs) or ''),
        })
      end
    end
  end

  if exp_log and exp_log:enabled() then
    local entries = exp_log:list() or {}
    for _, e in ipairs(entries) do
      local notes_parts = {}
      for _, n in ipairs(e.notes or {}) do
        table.insert(notes_parts, n.text or '')
      end
      local set_parts = {}
      for k, v in pairs(e.settings or {}) do
        table.insert(set_parts, tostring(k) .. '=' .. tostring(v))
      end
      local blob = table.concat({ e.name or '', e.command or '', e.hypothesis_id or '', e.dataset_split or '', table.concat(set_parts, ' '), table.concat(notes_parts, ' ') }, ' ')
      local sc = overlap(blob)
      if sc >= min_score then
        local mparts = {}
        for _, k in ipairs(e.metric_order or {}) do
          table.insert(mparts, string.format('%s=%s', k, tostring(e.metrics[k])))
          if #mparts >= 4 then
            break
          end
        end
        table.insert(hits, {
          kind = 'run',
          id = 'EXP-#' .. tostring(e.id),
          title = e.name or util.ellipsize(e.command or '', 60),
          score = sc,
          summary = string.format('status=%s%s%s', tostring(e.status or '?'), e.hypothesis_id and (', ' .. e.hypothesis_id) or '', #mparts > 0 and (', ' .. table.concat(mparts, ' ')) or ''),
        })
      end
    end
  end

  table.sort(hits, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    return a.id < b.id
  end)
  if #hits > limit then
    hits = vim.list_slice(hits, 1, limit)
  end
  return hits
end

--- Compact, selective digest of `research.md` for Prompt Director, Critic,
--- Supervisor, and task context (bounded by `max_bytes`, never dumps everything).
---@param ledger Coagent.Ledger?
---@param opts {query:string?, max_bytes:integer?}?
---@return string?
function M.digest(ledger, opts)
  opts = opts or {}
  local parsed = M.read(ledger)
  if #parsed.items == 0 then
    return nil
  end
  local max_bytes = math.max(600, tonumber(opts.max_bytes) or 2600)
  local parts = {}
  local used = 0
  local function push(s)
    if not s or s == '' then
      return false
    end
    if used + #s + 2 > max_bytes then
      local room = max_bytes - used - 2
      if room < 120 then
        return false
      end
      s = util.truncate_middle(s, room)
    end
    table.insert(parts, s)
    used = used + #s + 2
    return true
  end

  -- 1. Active Research Questions
  local rqs = {}
  for _, it in ipairs(parsed.by_kind.rq or {}) do
    if (it.fields.status or 'active') == 'active' then
      table.insert(rqs, string.format('- %s: %s', it.id, it.fields.question or it.title))
    end
  end
  if #rqs > 0 then
    push('Active Research Questions:\n' .. table.concat(rqs, '\n'))
  end

  -- 2. Hypotheses (prioritize open, then most recent resolved)
  local hyps = {}
  for _, it in ipairs(parsed.by_kind.hypothesis or {}) do
    local st = it.fields.status or 'open'
    local extra = {}
    if it.fields.rq then
      table.insert(extra, it.fields.rq)
    end
    if it.fields.competing then
      table.insert(extra, 'vs ' .. it.fields.competing)
    end
    if it.fields.falsification then
      table.insert(extra, 'falsify: ' .. util.clip(it.fields.falsification, 80))
    end
    table.insert(hyps, string.format('- %s [%s]: %s%s', it.id, st, it.fields.statement or it.title, #extra > 0 and (' (' .. table.concat(extra, '; ') .. ')') or ''))
  end
  if #hyps > 0 then
    local slice = #hyps > 6 and vim.list_slice(hyps, #hyps - 5, #hyps) or hyps
    push('Hypotheses:\n' .. table.concat(slice, '\n'))
  end

  -- 3. Recent Claims & Negative/Key Evidence
  local meta = (ledger and ledger._meta) and ledger:_meta() or {}
  local stale_entries = (type(meta.research_init) == 'table' and type(meta.research_init.stale_entries) == 'table')
      and meta.research_init.stale_entries
    or {}
  local ev_lines = {}
  local evs = parsed.by_kind.evidence or {}
  for i = math.max(1, #evs - 4), #evs do
    local it = evs[i]
    local stale_tag = stale_entries[it.id] and ' [STALE SOURCE - REVERIFY]' or ''
    table.insert(ev_lines, string.format('- %s [%s/%s]%s: %s%s', it.id, it.fields.kind or 'fact', it.fields.verification or '?', stale_tag, it.fields.summary or it.title, it.fields.source and (' (' .. it.fields.source .. ')') or ''))
  end
  local clms = parsed.by_kind.claim or {}
  for i = math.max(1, #clms - 4), #clms do
    local it = clms[i]
    local stale_tag = stale_entries[it.id] and ' [STALE SOURCE - REVERIFY]' or ''
    table.insert(ev_lines, string.format('- %s [%s]%s: %s%s', it.id, it.fields.status or '?', stale_tag, it.fields.statement or it.title, it.fields.evidence and (' [ev: ' .. it.fields.evidence .. ']') or ' [NO EVIDENCE]'))
  end
  if #ev_lines > 0 then
    push('Recent Evidence & Claims:\n' .. table.concat(ev_lines, '\n'))
  end

  -- 4. Open Questions & High-priority Next Actions
  local next_lines = {}
  for _, it in ipairs(parsed.by_kind.open_question or {}) do
    if (it.fields.status or 'open') == 'open' then
      table.insert(next_lines, string.format('- %s: %s', it.id, it.fields.description or it.title))
    end
  end
  for _, it in ipairs(parsed.by_kind.next_action or {}) do
    if (it.fields.status or 'open') == 'open' then
      table.insert(next_lines, string.format('- %s [%s]: %s', it.id, it.fields.priority or 'medium', it.fields.action or it.title))
    end
  end
  if #next_lines > 0 then
    local slice = #next_lines > 6 and vim.list_slice(next_lines, 1, 6) or next_lines
    push('Open Questions & Next Actions:\n' .. table.concat(slice, '\n'))
  end

  -- 5. Integrity warnings (if any ungrounded claims / unverified citations)
  local audit = M.audit_integrity(ledger, exp_log)
  if #audit.issues > 0 then
    local warn_lines = {}
    for i = 1, math.min(4, #audit.issues) do
      local is = audit.issues[i]
      table.insert(warn_lines, string.format('- %s (%s): %s', is.id, is.severity, is.reason))
    end
    push('Evidence Integrity Warnings:\n' .. table.concat(warn_lines, '\n'))
  end

  return #parts > 0 and table.concat(parts, '\n\n') or nil
end

--- Local 0-LLM formatted status report for `/research status` and `/research next`.
---@param ledger Coagent.Ledger?
---@param exp_log Coagent.Experiments?
---@param opts {only_next:boolean?}?
---@return string
function M.status_report(ledger, exp_log, opts)
  opts = opts or {}
  local parsed = M.read(ledger)
  local lines = {}
  if not opts.only_next then
    table.insert(lines, string.format(
      'Research Ledger: %d RQ, %d hypotheses, %d prior works, %d plans, %d evidence, %d claims, %d open questions, %d next actions.',
      #(parsed.by_kind.rq or {}),
      #(parsed.by_kind.hypothesis or {}),
      #(parsed.by_kind.prior_work or {}),
      #(parsed.by_kind.plan or {}),
      #(parsed.by_kind.evidence or {}),
      #(parsed.by_kind.claim or {}),
      #(parsed.by_kind.open_question or {}),
      #(parsed.by_kind.next_action or {})
    ))
    for _, it in ipairs(parsed.by_kind.rq or {}) do
      table.insert(lines, string.format('  %s [%s]: %s', it.id, it.fields.status or 'active', it.fields.question or it.title))
    end
    for _, it in ipairs(parsed.by_kind.hypothesis or {}) do
      table.insert(lines, string.format('  %s [%s]%s: %s', it.id, it.fields.status or 'open', it.fields.rq and (' (' .. it.fields.rq .. ')') or '', it.fields.statement or it.title))
    end
    if exp_log and exp_log:enabled() then
      local runs = exp_log:list() or {}
      table.insert(lines, string.format('  Experiments recorded: %d', #runs))
    end
  end
  local open_q = vim.tbl_filter(function(it)
    return (it.fields.status or 'open') == 'open'
  end, parsed.by_kind.open_question or {})
  if #open_q > 0 then
    table.insert(lines, 'Open Questions:')
    for _, it in ipairs(open_q) do
      table.insert(lines, string.format('  %s: %s', it.id, it.fields.description or it.title))
    end
  end
  local next_a = vim.tbl_filter(function(it)
    return (it.fields.status or 'open') == 'open'
  end, parsed.by_kind.next_action or {})
  if #next_a > 0 then
    table.insert(lines, 'Next Actions / Candidate Experiments:')
    for _, it in ipairs(next_a) do
      table.insert(lines, string.format('  %s [%s]: %s', it.id, it.fields.priority or 'medium', it.fields.action or it.title))
    end
  end
  local audit = M.audit_integrity(ledger, exp_log)
  if #audit.issues > 0 then
    table.insert(lines, string.format('Integrity warnings (%d):', #audit.issues))
    for i = 1, math.min(5, #audit.issues) do
      local is = audit.issues[i]
      table.insert(lines, string.format('  ! %s (%s): %s', is.id, is.severity, is.reason))
    end
  end
  if #lines == 0 then
    return 'No open questions or next actions recorded yet. Use /research rq <question> or /research plan [topic].'
  end
  return table.concat(lines, '\n')
end

return M
