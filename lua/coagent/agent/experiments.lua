--- Experiment log for ML work (training / evaluation runs).
---
--- Training / evaluation runs that go through run_command or start_process
--- (flagged by the model with experiment = true, an entry command of the
--- project ledger, or an `experiments.commands` pattern; see "Detection"),
--- or `/exp run <cmd>`, are recorded per project in
---   <stdpath('state')>/coagent/experiments/<project-key>.jsonl   (dir 0700, file 0600)
--- outside the repository: command, cwd, git HEAD, a short hash of `git diff
--- HEAD` (the diff itself capped), duration, exit code, metrics parsed from the
--- output (`key=value` / `key: value` for known names, JSON lines, configured
--- patterns; the last value per key wins) and from metrics files the run wrote
--- (`experiments.log_files`, CSV / JSON / JSONL). Secrets are redacted.
---
--- The file is append-only (one full record per line, the last line of an id
--- wins) and compacted when it grows. Views (/exp ...) and the read-only
--- `experiments` tool only read this file: no model request.
local util = require('coagent.core.util')
local Workspace = require('coagent.tools.workspace')

local M = {}

local function now_s()
  return os.time()
end

local function set_of(list)
  local s = {}
  for _, v in ipairs(list or {}) do
    s[v] = true
  end
  return s
end

------------------------------------------------------------------------------
-- Metric extraction
------------------------------------------------------------------------------

--- Parse a number written in logs ("0.91", "1e-4", "91.5%", "3/10" -> 3).
---@param s string?
---@return number?
local function num(s)
  if type(s) ~= 'string' then
    return nil
  end
  local n = tonumber(s)
  if not n then
    n = tonumber((s:gsub('%.+$', '')))
  end
  if n and n == n and n ~= math.huge and n ~= -math.huge then
    return n
  end
  return nil
end
M.num = num

--- Is `key` a metric we keep from `key=value` text? Known names, or a known
--- name with a split prefix: val_acc, train/loss, test-f1, eval.loss.
local function known(key, names, prefixes)
  if names[key] then
    return true
  end
  local prefix, rest = key:match('^(%a+)[_/%.%-](.+)$')
  return prefix ~= nil and prefixes[prefix] == true and names[rest] == true
end

--- Is `key` a metric name of `cfg` (experiments config)?
---@param key string
---@param cfg table
function M.known(key, cfg)
  return known(key, set_of(cfg.metrics), set_of(cfg.metric_prefixes))
end

---@class Coagent.Metrics
---@field values table<string, number>
---@field order string[] keys in order of first appearance

local function put(m, key, value)
  if value == nil then
    return
  end
  if m.values[key] == nil then
    table.insert(m.order, key)
  end
  m.values[key] = value
end

---@return Coagent.Metrics
function M.new_metrics()
  return { values = {}, order = {} }
end

--- Merge `src` into `dst` (src wins).
function M.merge_metrics(dst, src)
  for _, k in ipairs(src.order) do
    put(dst, k, src.values[k])
  end
  return dst
end

--- Extract metrics from command output. The last value per key wins.
---@param text string
---@param cfg table experiments config
---@return Coagent.Metrics
function M.extract(text, cfg)
  cfg = cfg or {}
  local m = M.new_metrics()
  if type(text) ~= 'string' or text == '' then
    return m
  end
  local names = set_of(cfg.metrics)
  local prefixes = set_of(cfg.metric_prefixes)
  -- each line in its final state: a tqdm bar redrawn with \r counts once,
  -- with the metrics of its last redraw (set_postfix loss=0.41)
  text = util.cr_text(text)
  for line in text:gmatch('[^\n]+') do
    local trimmed = vim.trim(line)
    if cfg.json_lines ~= false and trimmed:sub(1, 1) == '{' and trimmed:sub(-1) == '}' then
      local obj = util.json_decode(trimmed)
      if type(obj) ~= 'table' and trimmed:find("'", 1, true) then
        -- a Python dict ({'loss': 0.69, 'epoch': 0.5}, Hugging Face Trainer)
        obj = util.json_decode((trimmed:gsub("'", '"')))
      end
      if type(obj) == 'table' then
        -- vim.tbl_keys order is arbitrary: sort for a stable first-seen order
        local keys = vim.tbl_keys(obj)
        table.sort(keys)
        for _, k in ipairs(keys) do
          if type(obj[k]) == 'number' then
            put(m, tostring(k), obj[k])
          end
        end
      end
    else
      for key, value in line:gmatch('([%a_][%w_/%.%-]*)%s*[=:]%s*([-+]?%d*%.?%d+[eE]?[-+]?%d*%%?)') do
        local k = key:lower()
        if known(k, names, prefixes) then
          put(m, k, num((value:gsub('%%$', ''))))
        end
      end
    end
    for _, p in ipairs(cfg.patterns or {}) do
      local pat, key = p, nil
      if type(p) == 'table' then
        pat, key = p.pattern or p[1], p.key or p[2]
      end
      local ok, a, b = pcall(string.match, line, pat)
      if ok and a then
        if key then
          put(m, key, num(a))
        elseif b then
          put(m, tostring(a):lower(), num(b))
        end
      end
    end
  end
  return m
end

--- Metrics from a file the run wrote: CSV/TSV (last non-empty value per
--- numeric column), JSON (object, or array of objects) or JSONL.
---@param path string
---@param text string
---@return Coagent.Metrics
function M.parse_file(path, text)
  local m = M.new_metrics()
  local ext = (path:match('%.(%w+)$') or ''):lower()
  local function from_obj(obj)
    if type(obj) ~= 'table' or vim.islist(obj) then
      return
    end
    local keys = vim.tbl_keys(obj)
    table.sort(keys)
    for _, k in ipairs(keys) do
      if type(obj[k]) == 'number' then
        put(m, tostring(k), obj[k])
      end
    end
  end
  if ext == 'csv' or ext == 'tsv' then
    local sep = ext == 'tsv' and '\t' or ','
    local header
    for line in text:gmatch('[^\r\n]+') do
      local cells = vim.split(line, sep, { plain = true })
      if not header then
        header = vim.tbl_map(function(c)
          return vim.trim((c:gsub('^"(.*)"$', '%1')))
        end, cells)
      else
        for i, c in ipairs(cells) do
          local key = header[i]
          local v = num(vim.trim((c:gsub('^"(.*)"$', '%1'))))
          if key and key ~= '' and v then
            put(m, key, v)
          end
        end
      end
    end
  elseif ext == 'jsonl' or ext == 'ndjson' then
    for line in text:gmatch('[^\r\n]+') do
      from_obj(util.json_decode(line))
    end
  else
    local obj = util.json_decode(text)
    if type(obj) == 'table' and vim.islist(obj) then
      for _, o in ipairs(obj) do
        from_obj(o)
      end
    else
      from_obj(obj)
    end
  end
  return m
end

------------------------------------------------------------------------------
-- Settings (hyper-parameters from the command line)
------------------------------------------------------------------------------

--- `--lr 1e-3`, `--epochs=10`, `--amp`, `LR=0.1 python ...`, Hydra-style
--- `model.lr=0.01` become settings.
---@param command string
---@return table<string,string> values, string[] order
function M.settings(command)
  local values, order = {}, {}
  local function set(k, v)
    if values[k] == nil then
      table.insert(order, k)
    end
    values[k] = v
  end
  local words = {}
  for w in (command or ''):gmatch('%S+') do
    table.insert(words, (w:gsub([=[^["']]=], ''):gsub([=[["']$]=], '')))
  end
  local i = 1
  while i <= #words do
    local w = words[i]
    local k, v = w:match('^%-%-([%w][%w_%-%.]*)=(.*)$')
    if k then
      set(k, v)
    else
      k = w:match('^%-%-([%w][%w_%-%.]*)$')
      if k then
        local nxt = words[i + 1]
        if nxt and (not nxt:match('^%-') or tonumber(nxt)) and not nxt:match('^[;&|]') then
          set(k, nxt)
          i = i + 1
        else
          set(k, 'true')
        end
      else
        k, v = w:match('^([%a_][%w_%.]*)=(.*)$')
        if k then
          set(k, v)
        end
      end
    end
    i = i + 1
  end
  return values, order
end

------------------------------------------------------------------------------
-- Formatting helpers
------------------------------------------------------------------------------

---@param v number?
---@return string
function M.fmt(v)
  if v == nil then
    return '-'
  end
  if v == math.floor(v) and math.abs(v) < 1e7 then
    return string.format('%d', v)
  end
  local s = string.format('%.4g', v)
  return s
end

---@param d number
---@return string
local function fmt_delta(d)
  if d == 0 then
    return '0'
  end
  if d == math.floor(d) and math.abs(d) < 1e7 then
    return string.format('%+d', d)
  end
  return string.format('%+.3g', d)
end

local function short_time(t)
  return os.date('%m-%d %H:%M', t or 0)
end

local function status_text(e)
  if e.status == 'running' then
    return 'running'
  elseif e.status == 'timeout' then
    return 'timeout'
  elseif e.status == 'killed' then
    return 'killed'
  elseif e.code == 0 then
    return 'ok'
  elseif e.error then
    return 'error'
  end
  return 'exit ' .. tostring(e.code)
end
M.status_text = status_text

--- Command without a leading `cd x &&` / env noise, ellipsized.
local function short_command(cmd, max)
  cmd = (cmd or ''):gsub('^%s*cd%s+%S+%s*&&%s*', ''):gsub('%s+', ' ')
  return util.ellipsize(vim.trim(cmd), max or 48)
end
M.short_command = short_command

local function pad(s, w)
  local n = vim.fn.strdisplaywidth(s)
  return s .. string.rep(' ', math.max(0, w - n))
end

------------------------------------------------------------------------------
-- Log (per project)
------------------------------------------------------------------------------

---@class Coagent.ExperimentEntry
---@field id integer
---@field time integer
---@field command string
---@field cwd string relative to the workspace root
---@field source string 'agent' | 'agent:bg' | 'user'
---@field name string? short run name given by the model (experiment = true)
---@field detected string? 'flag' (experiment = true) | 'ledger' | 'pattern' | 'manual' (/exp run)
---@field status string 'running' | 'done' | 'killed' | 'timeout'
---@field code integer?
---@field duration_ms integer?
---@field head string? git HEAD
---@field branch string?
---@field diff string? `git diff HEAD` (redacted, capped)
---@field diff_hash string? short sha256 of the full diff (nil: clean tree)
---@field diff_truncated boolean?
---@field diff_stat {file:string, added:integer|string, removed:integer|string}[]?
---@field untracked string[]?
---@field settings table<string,string>
---@field settings_order string[]
---@field metrics table<string,number>
---@field metric_order string[]
---@field files string[]? metrics files that were parsed
---@field output_tail string?
---@field notes {time:integer, text:string}[]
---@field series table? per-metric series of the run, capped (agent/monitor.lua Series:export)

---@class Coagent.Experiments
---@field config table experiments config
---@field ws table workspace
local Log = {}
Log.__index = Log
M.Log = Log

---@param config table full coagent config
---@param ws table workspace
---@return Coagent.Experiments
function M.new(config, ws)
  return setmetatable({ config = (config and config.experiments) or {}, ws = ws, cache = nil }, Log)
end

function Log:enabled()
  return self.config.enabled ~= false
end

--- Same project key as the session store: <basename>-<sha256(root)[1..12]>.
---@return string
function Log:path()
  local dir = self.config.dir and vim.fs.normalize(self.config.dir) or (vim.fn.stdpath('state') .. '/coagent/experiments')
  local root = self.ws.root
  local key = vim.fs.basename(root):gsub('[^%w%-_%.]', '_') .. '-' .. vim.fn.sha256(root):sub(1, 12)
  return dir .. '/' .. key .. '.jsonl'
end

local ensure_dir = util.ensure_private_dir

---@return string archive JSONL path for older experiments (never deleted on compaction)
function Log:archive_path()
  return (self:path():gsub('%.jsonl$', '.archive.jsonl'))
end

---@return string artifact index JSON path (lightweight refs; never duplicates weights/datasets)
function Log:artifact_index_path()
  return (self:path():gsub('%.jsonl$', '.artifacts.json'))
end

---@param id integer|string
---@return string snapshot directory for a single experiment
function Log:snapshot_dir(id)
  local base = vim.fs.dirname(self:path())
  local key = vim.fn.sha256(self.ws.root):sub(1, 12)
  return base .. '/snapshots/' .. key .. '/exp-' .. tostring(id)
end

local function read_jsonl(path, cache_ref)
  local st = vim.uv.fs_stat(path)
  if not st then
    return {}, {}, 0, nil
  end
  local stamp = st.size .. ':' .. st.mtime.sec .. ':' .. st.mtime.nsec
  if cache_ref and cache_ref.stamp == stamp then
    return cache_ref.entries, cache_ref.by_id, cache_ref.lines, stamp
  end
  local by_id, order, lines = {}, {}, 0
  local text = util.read_file(path) or ''
  for line in text:gmatch('[^\n]+') do
    lines = lines + 1
    local e = util.json_decode(line)
    if type(e) == 'table' and type(e.id) == 'number' then
      if not by_id[e.id] then
        table.insert(order, e.id)
      end
      e.metrics = type(e.metrics) == 'table' and e.metrics or {}
      e.metric_order = type(e.metric_order) == 'table' and e.metric_order or vim.tbl_keys(e.metrics)
      e.settings = type(e.settings) == 'table' and e.settings or {}
      e.settings_order = type(e.settings_order) == 'table' and e.settings_order or vim.tbl_keys(e.settings)
      e.notes = type(e.notes) == 'table' and e.notes or {}
      by_id[e.id] = e
    end
  end
  table.sort(order)
  local entries = {}
  for _, id in ipairs(order) do
    table.insert(entries, by_id[id])
  end
  return entries, by_id, lines, stamp
end

--- Archived entries, oldest first (cached by mtime+size).
---@return Coagent.ExperimentEntry[]
function Log:list_archived()
  local path = self:archive_path()
  local entries, by_id, lines, stamp = read_jsonl(path, self.archive_cache)
  if not stamp then
    self.archive_cache = nil
    return {}
  end
  for _, e in ipairs(entries) do
    e.archived = true
  end
  self.archive_cache = { stamp = stamp, entries = entries, by_id = by_id, lines = lines }
  return entries
end

--- Active entries (default), or merged Active + Archived when `opts.include_archived == true`.
---@param opts {include_archived:boolean?}?
---@return Coagent.ExperimentEntry[]
function Log:list(opts)
  local path = self:path()
  local entries, by_id, lines, stamp = read_jsonl(path, self.cache)
  if not stamp then
    self.cache = nil
    entries = {}
  else
    self.cache = { stamp = stamp, entries = entries, by_id = by_id, lines = lines }
  end
  if opts and opts.include_archived then
    local arch = self:list_archived()
    if #arch == 0 then
      return entries
    end
    local merged, order = {}, {}
    for _, e in ipairs(arch) do
      if not merged[e.id] then
        table.insert(order, e.id)
      end
      merged[e.id] = e
    end
    for _, e in ipairs(entries) do
      if not merged[e.id] then
        table.insert(order, e.id)
      end
      merged[e.id] = e
    end
    table.sort(order)
    local out = {}
    for _, id in ipairs(order) do
      table.insert(out, merged[id])
    end
    return out
  end
  return entries
end

--- Next monotonically increasing ID across BOTH Active and Archived logs.
---@return integer
function Log:_next_id()
  local max_id = 0
  for _, e in ipairs(self:list()) do
    if e.id and e.id > max_id then
      max_id = e.id
    end
  end
  for _, e in ipairs(self:list_archived()) do
    if e.id and e.id > max_id then
      max_id = e.id
    end
  end
  return max_id + 1
end

---@param id integer|string
---@return Coagent.ExperimentEntry?
function Log:get(id)
  local s = vim.trim(tostring(id or ''))
  id = tonumber(s:match('^[Ee][Xx][Pp]%-#?(%d+)$') or s:match('^[#eE]?(%d+)$'))
  if not id then
    return nil
  end
  self:list()
  local active = self.cache and self.cache.by_id[id] or nil
  if active then
    return active
  end
  self:list_archived()
  return self.archive_cache and self.archive_cache.by_id[id] or nil
end

local function encode(e)
  local copy = vim.deepcopy(e)
  if next(copy.metrics or {}) == nil then
    copy.metrics = vim.empty_dict()
  end
  if next(copy.settings or {}) == nil then
    copy.settings = vim.empty_dict()
  end
  local ok, json = pcall(vim.json.encode, copy)
  if not ok then
    -- e.g. binary bytes in the diff or the output: keep the rest of the record
    copy.diff, copy.output_tail = nil, nil
    json = vim.json.encode(copy)
  end
  return json
end

--- Append a full record (the last record of an id wins).
---@param e Coagent.ExperimentEntry
function Log:_write(e)
  local path = self:path()
  ensure_dir(vim.fs.dirname(path))
  local fd = vim.uv.fs_open(path, 'a', tonumber('600', 8))
  if not fd then
    return false
  end
  vim.uv.fs_write(fd, encode(e) .. '\n')
  vim.uv.fs_close(fd)
  vim.uv.fs_chmod(path, tonumber('600', 8))
  local entries = self:list()
  local lines = self.cache and self.cache.lines or 0
  if lines > 2 * #entries + 50 or #entries > (self.config.max_entries or 500) then
    self:_compact()
  end
  return true
end

--- Link an experiment entry to Research Ledger metadata (RQ, Hypothesis, Plan,
--- seed, dataset split, outcome). Persisted in active or archived JSONL without duplicating IDs.
---@param id integer|string
---@param meta {rq_id:string?, hypothesis_id:string?, plan_id:string?, seed:string|number?, dataset_split:string?, outcome:string?}
---@return Coagent.ExperimentEntry?, string?
function Log:link_research(id, meta)
  local e = self:get(id)
  if not e then
    return nil, 'unknown experiment: ' .. tostring(id)
  end
  e = vim.deepcopy(e)
  meta = meta or {}
  for _, k in ipairs({ 'rq_id', 'hypothesis_id', 'plan_id', 'seed', 'dataset_split', 'outcome' }) do
    if meta[k] ~= nil then
      e[k] = tostring(meta[k])
    end
  end
  if e.archived then
    self:_append_archive({ e })
  else
    self:_write(e)
  end
  return e
end

--- Append/upsert entries into the Archived Experiment Log atomically (temp + rename),
--- deduplicating by ID so crashes mid-archive can never corrupt JSONL or duplicate IDs.
---@param entries table[]
---@return boolean
function Log:_append_archive(entries)
  if type(entries) ~= 'table' or #entries == 0 then
    return true
  end
  local apath = self:archive_path()
  ensure_dir(vim.fs.dirname(apath))
  local existing = self:list_archived()
  local by_id, order = {}, {}
  for _, e in ipairs(existing) do
    if not by_id[e.id] then
      table.insert(order, e.id)
    end
    by_id[e.id] = e
  end
  for _, e in ipairs(entries) do
    local copy = vim.deepcopy(e)
    copy.archived = true
    if not by_id[copy.id] then
      table.insert(order, copy.id)
    end
    by_id[copy.id] = copy
  end
  table.sort(order)
  local lines = {}
  for _, id in ipairs(order) do
    table.insert(lines, encode(by_id[id]))
  end
  local tmp = apath .. '.tmp'
  local fd = vim.uv.fs_open(tmp, 'w', tonumber('600', 8))
  if not fd then
    return false
  end
  vim.uv.fs_write(fd, table.concat(lines, '\n') .. (#lines > 0 and '\n' or ''))
  vim.uv.fs_close(fd)
  vim.uv.fs_chmod(tmp, tonumber('600', 8))
  local ok_ren = vim.uv.fs_rename(tmp, apath)
  if not ok_ren then
    pcall(vim.uv.fs_unlink, tmp)
    return false
  end
  self.archive_cache = nil
  return true
end

--- Rewrite the active file with one line per entry; non-running entries older than
--- `max_entries` are moved atomically to the Archived Experiment Log (NEVER deleted).
--- Running experiments always remain in Active.
function Log:_compact()
  local entries = self:list()
  local max = self.config.max_entries or 500
  local first = math.max(1, #entries - max + 1)
  local displaced, kept = {}, {}
  for i, e in ipairs(entries) do
    if i < first and e.status ~= 'running' then
      table.insert(displaced, e)
    else
      table.insert(kept, e)
    end
  end
  if #displaced > 0 then
    -- Commit archive FIRST atomically; if archive fails, abort compaction to prevent data loss!
    if not self:_append_archive(displaced) then
      return
    end
  end
  local out = {}
  for _, e in ipairs(kept) do
    table.insert(out, encode(e))
  end
  local path = self:path()
  local tmp = path .. '.tmp'
  local fd = vim.uv.fs_open(tmp, 'w', tonumber('600', 8))
  if not fd then
    return
  end
  vim.uv.fs_write(fd, table.concat(out, '\n') .. (#out > 0 and '\n' or ''))
  vim.uv.fs_close(fd)
  vim.uv.fs_chmod(tmp, tonumber('600', 8))
  vim.uv.fs_rename(tmp, path)
  self.cache = nil
end

--- Archive older non-running experiments into `.archive.jsonl` while keeping
--- `keep_n` newest runs and runs linked to active research items. IDs never change.
---@param opts {keep_n:integer?, keep_ids:table<integer,boolean>?}?
---@return {archived_count:integer, kept_count:integer, archive_path:string, ok:boolean}
function Log:archive(opts)
  opts = opts or {}
  local entries = self:list()
  local keep_n = math.max(0, tonumber(opts.keep_n) or 50)
  local keep_ids = opts.keep_ids or {}
  local cutoff = math.max(1, #entries - keep_n + 1)
  local to_archive, to_keep = {}, {}
  for i, e in ipairs(entries) do
    local keep = (i >= cutoff) or (e.status == 'running') or (keep_ids[e.id] == true)
    if keep then
      table.insert(to_keep, e)
    else
      table.insert(to_archive, e)
    end
  end
  if #to_archive > 0 then
    if not self:_append_archive(to_archive) then
      return {
        ok = false,
        archived_count = 0,
        kept_count = #entries,
        archive_path = self:archive_path(),
      }
    end
    local out = {}
    for _, e in ipairs(to_keep) do
      table.insert(out, encode(e))
    end
    local path = self:path()
    local tmp = path .. '.tmp'
    local fd = vim.uv.fs_open(tmp, 'w', tonumber('600', 8))
    if fd then
      vim.uv.fs_write(fd, table.concat(out, '\n') .. (#out > 0 and '\n' or ''))
      vim.uv.fs_close(fd)
      vim.uv.fs_chmod(tmp, tonumber('600', 8))
      vim.uv.fs_rename(tmp, path)
      self.cache = nil
    end
  end
  return {
    ok = true,
    archived_count = #to_archive,
    kept_count = #to_keep,
    archive_path = self:archive_path(),
  }
end

--- Search active and archived experiments by command, name, notes, settings,
--- or linked research IDs.
---@param query string
---@param opts {include_archived:boolean?, limit:integer?}?
---@return Coagent.ExperimentEntry[]
function Log:search(query, opts)
  opts = opts or {}
  local q = vim.trim(tostring(query or '')):lower()
  local inc = opts.include_archived ~= false
  local all = self:list({ include_archived = inc })
  if q == '' then
    return all
  end
  local limit = tonumber(opts.limit) or 50
  local hits = {}
  for i = #all, 1, -1 do
    local e = all[i]
    local hay = table.concat({
      tostring(e.id or ''),
      tostring(e.name or ''),
      tostring(e.command or ''),
      tostring(e.rq_id or ''),
      tostring(e.hypothesis_id or ''),
      tostring(e.plan_id or ''),
      tostring(e.outcome or ''),
      table.concat(vim.tbl_map(function(n)
        return type(n) == 'table' and tostring(n.text or '') or tostring(n)
      end, e.notes or {}), ' '),
    }, ' '):lower()
    if hay:find(q, 1, true) then
      table.insert(hits, e)
      if #hits >= limit then
        break
      end
    end
  end
  return hits
end

------------------------------------------------------------------------------
-- Detection: which commands are runs
------------------------------------------------------------------------------
-- A command is recorded when
--   * the model says so (run_command / start_process with experiment = true),
--   * it starts like an entry command of the project ledger ("How to run" of
--     overview.md: the commands in backticks there, e.g. `bash scripts/run.sh`,
--     `python -m pkg.train`, `torchrun ... main.py`), or
--   * it matches an `experiments.commands` Lua pattern (launchers included),
-- unless it matches `experiments.exclude`. /exp run records any command.

-- programs that set up, test or inspect a project rather than run it
local NOT_RUNS = {
  pip = true, pip3 = true, conda = true, mamba = true, micromamba = true, poetry = true, pipenv = true, uv = true,
  npm = true, yarn = true, pnpm = true, apt = true, ['apt-get'] = true, brew = true, git = true, cd = true,
  source = true, ['.'] = true, export = true, cp = true, mv = true, mkdir = true, ls = true, cat = true, echo = true,
  rm = true, pytest = true, tox = true, nox = true, ['pre-commit'] = true, ruff = true, black = true, flake8 = true,
  mypy = true, isort = true, tensorboard = true, wandb = true, ['huggingface-cli'] = true, ['nvidia-smi'] = true,
  jupyter = true, streamlit = true, uvicorn = true, gunicorn = true, flask = true, docker = true, curl = true, wget = true, tail = true, head = true, watch = true, sudo = true,
}
local NOT_TARGETS = { install = true, setup = true, test = true, tests = true, lint = true, format = true, fmt = true, clean = true, docs = true, check = true, deps = true }
local NOT_RUN_MODULES = { pip = true, venv = true, pytest = true, unittest = true, tensorboard = true, ['http.server'] = true, build = true }
-- `python -m <launcher> ... script.py`: the script is the entry
local LAUNCHER_MODULES = { ['torch.distributed.run'] = true, ['torch.distributed.launch'] = true, ['accelerate.commands.launch'] = true, ['deepspeed.launcher.runner'] = true }
-- `<launcher> [options] script.py`
local LAUNCHERS = { torchrun = true, deepspeed = true, accelerate = true, horovodrun = true, mpirun = true, srun = true }
-- prefixes that only wrap the real command
local WRAPPERS = { nohup = true, time = true, env = true, exec = true, nice = true, stdbuf = true }

--- Words of the shell segments of a command (`&&`, `;`, `|` split), each
--- without leading VAR=value assignments and wrappers (nohup, time, env,
--- `uv run`, `poetry run`, `conda run -n x`); `python3.10` -> `python`,
--- `./x` -> `x`, quotes dropped.
---@param command string
---@return string[][]
function M.segments(command)
  local out = {}
  for seg in ((command or '') .. ';'):gmatch('(.-)%s*[;&|]+%s*') do
    local words = {}
    for w in seg:gmatch('%S+') do
      w = w:gsub([=[^["']]=], ''):gsub([=[["']$]=], '')
      table.insert(words, w)
    end
    local i = 1
    while i <= #words do
      local w = words[i]
      if w:match('^[%a_][%w_]*=') or WRAPPERS[w] then
        i = i + 1
      elseif (w == 'uv' or w == 'poetry' or w == 'pipenv' or w == 'pdm' or w == 'rye') and words[i + 1] == 'run' then
        i = i + 2
      elseif (w == 'conda' or w == 'mamba' or w == 'micromamba') and words[i + 1] == 'run' then
        i = i + 2
        while words[i] and words[i]:match('^%-') do
          i = i + ((words[i] == '-n' or words[i] == '-p' or words[i] == '--name' or words[i] == '--prefix') and 2 or 1)
        end
      else
        break
      end
    end
    local norm = {}
    for k = i, #words do
      local w = words[k]
      if k == i and w:match('^python[%d%.]*$') then
        w = 'python'
      end
      w = w:gsub('^%./', '')
      table.insert(norm, w)
    end
    if #norm > 0 then
      table.insert(out, norm)
    end
  end
  return out
end

local function is_script(w)
  return w:match('%.py$') or w:match('%.sh$') or w:match('%.bash$')
end

--- Prefix of a run command: the program and its entry (script or module),
--- e.g. { 'python', '-m', 'pkg.train' }, { 'torchrun', 'train.py' },
--- { 'bash', 'scripts/run.sh' }, { 'make', 'train' }. nil: not a run (setup,
--- tests, tools) or no entry.
---@param words string[] a segment from M.segments
---@return string[]?
function M.entry_prefix(words)
  local prog = words[1]
  if not prog or NOT_RUNS[prog] or prog:match('^<') then
    return nil
  end
  if prog == 'python' then
    local i = 2
    while words[i] do
      local w = words[i]
      if w == '-m' then
        local mod = words[i + 1]
        if not mod or NOT_RUN_MODULES[mod] then
          return nil
        end
        if LAUNCHER_MODULES[mod] then
          for k = i + 2, #words do
            if is_script(words[k]) then
              return { 'python', '-m', mod, words[k] }
            end
          end
          return { 'python', '-m', mod }
        end
        return { 'python', '-m', mod }
      elseif w == '-c' then
        return nil
      elseif w:match('^%-') then
        i = i + 1
      elseif is_script(w) then
        if w == 'setup.py' or w:match('/setup%.py$') or w == 'manage.py' then
          return nil
        end
        return { 'python', w }
      else
        return nil
      end
    end
    return nil
  end
  if LAUNCHERS[prog] then
    local first = prog == 'accelerate' and 3 or 2
    if prog == 'accelerate' and words[2] ~= 'launch' then
      return nil
    end
    for k = first, #words do
      local w, module = words[k], false
      if w == '-m' and words[k + 1] then
        w, module = words[k + 1], true -- torchrun -m pkg.train
      end
      if module or is_script(w) then
        return vim.list_extend(prog == 'accelerate' and { 'accelerate', 'launch' } or { prog }, { w })
      end
    end
    return nil
  end
  if prog == 'bash' or prog == 'sh' or prog == 'zsh' then
    local w = words[2]
    return (w and not w:match('^%-')) and { prog, w } or nil
  end
  -- `train.sh`, `scripts/run.sh` (arguments vary between runs): the script;
  -- `make train`, `just train`, a console script: the program and its first
  -- plain word
  if is_script(prog) or prog:find('/', 1, true) then
    return { prog }
  end
  local w = words[2]
  if (prog == 'make' or prog == 'just' or prog == 'task') and (not w or NOT_TARGETS[w]) then
    return nil
  end
  if w and not (w:match('^%-') or w:match('[<>{}%$%[%]=]') or w:match('%.%.%.')) then
    return { prog, w }
  end
  return { prog }
end

--- Entry commands of the "How to run" section of the ledger's overview.md:
--- every command in backticks (inline or in a fenced block) that is a run.
---@param text string overview.md
---@return {command:string, prefix:string[]}[]
function M.ledger_commands(text)
  local Ledger = require('coagent.agent.ledger')
  local doc = Ledger.parse(text or '')
  local sec = Ledger.section(doc, 'How to run')
  if not sec then
    return {}
  end
  local cmds = {}
  local fence = false
  for _, line in ipairs(vim.split(sec.body, '\n', { plain = true })) do
    if line:match('^%s*```') or line:match('^%s*~~~') then
      fence = not fence
    elseif fence then
      local l = vim.trim((line:gsub('^%s*%$%s+', '')))
      if l ~= '' and not l:match('^#') then
        table.insert(cmds, l)
      end
    else
      for tok in line:gmatch('`([^`\n]+)`') do
        table.insert(cmds, vim.trim((tok:gsub('^%$%s+', ''))))
      end
    end
  end
  local out, seen = {}, {}
  for _, cmd in ipairs(cmds) do
    for _, words in ipairs(M.segments(cmd)) do
      local prefix = M.entry_prefix(words)
      -- a single word without arguments is a path mentioned in the text
      -- (`configs/train.yaml`), not a command, unless it is a script
      if prefix and (#words > 1 or is_script(words[1])) then
        local key = table.concat(prefix, ' ')
        if not seen[key] then
          seen[key] = true
          table.insert(out, { command = cmd, prefix = prefix })
        end
      end
    end
  end
  return out
end

--- Does a segment run the entry `prefix`? Same program; the other words of
--- the prefix appear in order (launcher options and arguments may sit in
--- between: `torchrun --nproc_per_node 8 train.py --lr 1e-3`).
local function runs(words, prefix)
  if words[1] ~= prefix[1] then
    return false
  end
  local k = 2
  for i = 2, #words do
    if k > #prefix then
      break
    end
    if words[i] == prefix[k] then
      k = k + 1
    end
  end
  return k > #prefix
end

--- Entry prefixes from the project ledger (re-read when overview.md changes).
---@return {command:string, prefix:string[]}[]
function Log:ledger_entries()
  if self.config.from_ledger == false or not self.ledger or not self.ledger:enabled() then
    return {}
  end
  local path = self.ledger:path('overview')
  local st = vim.uv.fs_stat(path)
  if not st then
    self.ledger_cache = nil
    return {}
  end
  local stamp = path .. ':' .. st.size .. ':' .. st.mtime.sec .. ':' .. (st.mtime.nsec or 0)
  if not (self.ledger_cache and self.ledger_cache.stamp == stamp) then
    self.ledger_cache = { stamp = stamp, entries = M.ledger_commands(util.read_file(path) or '') }
  end
  return self.ledger_cache.entries
end

--- Does `command` look like a training / evaluation run? Returns how it was
--- recognized: 'ledger' (an entry command of the project ledger) or
--- 'pattern' (experiments.commands).
---@param command string
---@return boolean, string?
function Log:matches(command)
  if not self:enabled() or type(command) ~= 'string' then
    return false
  end
  for _, p in ipairs(self.config.exclude or {}) do
    local ok, hit = pcall(string.find, command, p)
    if ok and hit then
      return false
    end
  end
  local entries = self:ledger_entries()
  if #entries > 0 then
    for _, words in ipairs(M.segments(command)) do
      for _, e in ipairs(entries) do
        if runs(words, e.prefix) then
          return true, 'ledger'
        end
      end
    end
  end
  for _, p in ipairs(self.config.commands or {}) do
    local ok, hit = pcall(string.find, command, p)
    if ok and hit then
      return true, 'pattern'
    end
  end
  return false
end

local function git(root, args, max)
  local ok, obj = pcall(function()
    return vim.system(vim.list_extend({ 'git', '-C', root, '--no-pager' }, args), { text = true }):wait(5000)
  end)
  if not ok or not obj or obj.code ~= 0 then
    return nil
  end
  local out = obj.stdout or ''
  if max and #out > max then
    return out, true
  end
  return out, false
end

local SNAPSHOT_SECRET_PATTERNS = {
  '^%.env',
  '/%.env',
  'secret',
  'credential',
  'private_key',
  'id_rsa',
  'id_ed25519',
  '%.pem$',
  '%.key$',
  '%.p12$',
  '%.pfx$',
  '%.netrc$',
}

local SNAPSHOT_BINARY_EXT = {
  pt = true, pth = true, ckpt = true, onnx = true, bin = true, safetensors = true,
  npz = true, npy = true, h5 = true, hdf5 = true, parquet = true, feather = true,
  zip = true, tar = true, gz = true, tgz = true, bz2 = true, xz = true, zst = true,
  png = true, jpg = true, jpeg = true, gif = true, webp = true, pdf = true,
  so = true, dylib = true, dll = true, exe = true, o = true, a = true, wav = true, mp4 = true,
}

local SNAPSHOT_SKIP_DIR = {
  ['.git'] = true, ['.coagent'] = true, ['node_modules'] = true,
  ['.venv'] = true, ['venv'] = true, ['__pycache__'] = true,
  ['dist'] = true, ['build'] = true, ['target'] = true, ['.mypy_cache'] = true,
  ['.pytest_cache'] = true, ['.ruff_cache'] = true,
}

local function is_safe_snapshot_file(rel, abs, max_file_bytes)
  if type(rel) ~= 'string' or rel == '' then
    return false, 'invalid_path'
  end
  local low = rel:lower()
  for seg in rel:gmatch('[^/]+') do
    if SNAPSHOT_SKIP_DIR[seg] then
      return false, 'ignored_dir'
    end
  end
  for _, pat in ipairs(SNAPSHOT_SECRET_PATTERNS) do
    if low:match(pat) then
      return false, 'secret_excluded'
    end
  end
  local ext = low:match('%.([%w]+)$')
  if ext and SNAPSHOT_BINARY_EXT[ext] then
    return false, 'binary_or_weights_excluded'
  end
  local st = vim.uv.fs_stat(abs)
  if not st or st.type ~= 'file' then
    return false, 'not_a_file'
  end
  if (st.size or 0) > (max_file_bytes or (256 * 1024)) then
    return false, 'too_large'
  end
  return true, nil
end

--- Capture a non-destructive code snapshot for experiment `id` without touching
--- the user's git branch, index, or working tree. Never copies secrets or large
--- binaries/datasets/weights.
---@param id integer
---@param git_info table
--- Detect external/absolute path dependencies (datasets, configs, outputs) in a command.
---@param command string
---@param settings table?
---@param root string
---@return string[] external_deps, string[] unsafe_write_paths
local function inspect_command_paths(command, settings, root)
  local ext_deps, unsafe_writes = {}, {}
  local seen_ext, seen_wr = {}, {}
  local norm_root = vim.fs.normalize(root or '')
  local function push_ext(p)
    if p and p ~= '' and not seen_ext[p] then
      seen_ext[p] = true
      table.insert(ext_deps, p)
    end
  end
  local function push_wr(p)
    if p and p ~= '' and not seen_wr[p] then
      seen_wr[p] = true
      table.insert(unsafe_writes, p)
    end
  end
  local cmd = tostring(command or '')
  -- Check output redirections targeting absolute or parent-escaping paths
  for redir_target in cmd:gmatch('>>?%s*["\']?([^%s"\';|&]+)') do
    if redir_target:sub(1, 1) == '/' or redir_target:find('%.%.', 1, false) then
      if not vim.startswith(redir_target, '/dev/') then
        push_wr(redir_target)
        push_ext(redir_target)
      end
    end
  end
  -- Check tokens for absolute paths (ignoring standard system binaries like /usr/bin/python3)
  local tokens = {}
  for tok in cmd:gmatch('%S+') do
    local clean_tok = tok:gsub('^["\']', ''):gsub('["\']$', '')
    table.insert(tokens, clean_tok)
  end
  for i, tok in ipairs(tokens) do
    local flag, val = tok:match('^(%-%-[%w_%-]+)=(.+)$')
    if not val then
      val = tok
      flag = i > 1 and tokens[i - 1]:match('^(%-%-[%w_%-]+)$') or nil
    end
    local is_abs = val:sub(1, 1) == '/' and not vim.startswith(val, '/usr/bin/') and not vim.startswith(val, '/bin/') and not vim.startswith(val, '/opt/homebrew/bin/') and not vim.startswith(val, '/dev/')
    local is_parent = val:find('^%.%./') ~= nil or val:find('/%.%./') ~= nil
    if is_abs or is_parent then
      -- Ignore first token if it's the interpreter executable path
      if i > 1 then
        push_ext(val)
        local low_flag = tostring(flag or ''):lower()
        local looks_write = low_flag:find('out') or low_flag:find('save') or low_flag:find('log') or low_flag:find('ckpt') or low_flag:find('checkpoint') or low_flag:find('dir') or low_flag:find('result')
        if looks_write or (norm_root ~= '' and vim.startswith(vim.fs.normalize(val), norm_root)) then
          push_wr(val)
        end
      end
    end
  end
  -- Also inspect parsed settings for external config/dataset references
  for _, key in ipairs({ 'dataset', 'data', 'config', 'cfg', 'checkpoint', 'ckpt', 'output_dir' }) do
    local v = settings and settings[key]
    if type(v) == 'string' and (v:sub(1, 1) == '/' or v:find('^%.%./')) then
      push_ext(v)
    end
  end
  return ext_deps, unsafe_writes
end

--- Lightweight fingerprint of workspace code state (to detect edits occurring
--- DURING an experiment run, which invalidate reproducibility).
---@return string
function Log:_code_state_fingerprint()
  local root = self.ws.root
  local head = git(root, { 'rev-parse', 'HEAD' })
  if head then
    local st = git(root, { 'status', '--porcelain' }) or ''
    local diff = git(root, vim.list_extend({ 'diff', 'HEAD', '--no-color', '--no-ext-diff' }, Workspace.git_pathspec())) or ''
    return util.sha256(head .. '\n\031\n' .. st .. '\n\031\n' .. diff)
  end
  -- Non-git: hash relative paths + size + mtime of top-level & nested source files
  local parts = {}
  local function walk(dir, prefix, depth)
    if depth > 4 then return end
    local h = vim.uv.fs_scandir(dir)
    if not h then return end
    while true do
      local name, typ = vim.uv.fs_scandir_next(h)
      if not name then break end
      if not SNAPSHOT_SKIP_DIR[name] then
        local rel = prefix ~= '' and (prefix .. '/' .. name) or name
        local abs = dir .. '/' .. name
        if typ == 'directory' then
          walk(abs, rel, depth + 1)
        elseif typ == 'file' then
          local ok_s = is_safe_snapshot_file(rel, abs, 256 * 1024)
          if ok_s then
            local st = vim.uv.fs_stat(abs)
            table.insert(parts, string.format('%s:%d:%d', rel, st and st.size or 0, st and st.mtime and st.mtime.sec or 0))
          end
        end
      end
    end
  end
  walk(root, '', 0)
  table.sort(parts)
  return util.sha256(table.concat(parts, '\n'))
end

---@param opts {host:string?, command:string?, settings:table?}?
---@return table source_manifest
function Log:_capture_snapshot(id, git_info, opts)
  opts = opts or {}
  local root = self.ws.root
  local max_file = tonumber(self.config.max_snapshot_file_bytes) or (256 * 1024)
  local max_total = tonumber(self.config.max_snapshot_total_bytes) or (2 * 1024 * 1024)
  local is_remote = opts.host ~= nil and tostring(opts.host) ~= ''
  local ext_deps = inspect_command_paths(opts.command or '', opts.settings, root)

  if git_info and git_info.head then
    local full_diff = git(root, vim.list_extend({ 'diff', 'HEAD', '--no-color', '--no-ext-diff' }, Workspace.git_pathspec())) or ''
    local binary_changes = (full_diff:find('Binary files ', 1, true) ~= nil) or (full_diff:find('GIT binary patch', 1, true) ~= nil)
    local dirty = (full_diff ~= '') or (type(git_info.untracked) == 'table' and #git_info.untracked > 0)
    if not dirty then
      return {
        vcs = 'git',
        git_commit = git_info.head,
        branch = git_info.branch,
        dirty = false,
        snapshot_ref = git_info.head,
        snapshot_hash = git_info.head:sub(1, 12),
        binary_changes = binary_changes or nil,
        external_dependencies = #ext_deps > 0 and ext_deps or nil,
        remote = is_remote,
      }
    end
    local sdir = self:snapshot_dir(id)
    ensure_dir(sdir)
    local hash_parts = { git_info.head }
    local total_bytes = 0
    local patch_truncated = false
    local patch_sha256 = nil
    local redacted_any = false
    local file_hashes = {}
    if full_diff ~= '' then
      local redacted = util.redact(full_diff)
      if redacted ~= full_diff then
        redacted_any = true
      end
      if #redacted <= max_total then
        util.write_file(sdir .. '/changes.patch', redacted)
        vim.uv.fs_chmod(sdir .. '/changes.patch', tonumber('600', 8))
        total_bytes = total_bytes + #redacted
        patch_sha256 = util.sha256(redacted)
        table.insert(hash_parts, patch_sha256)
      else
        patch_truncated = true
      end
    end
    local captured, omitted = {}, {}
    for _, rel in ipairs(git_info.untracked or {}) do
      local info = self.ws:check(rel)
      if info and info.inside and not info.symlink_escape then
        local ok_safe, why = is_safe_snapshot_file(rel, info.real or info.abs, max_file)
        if ok_safe then
          local body = util.read_file(info.real or info.abs)
          if body and (total_bytes + #body) <= max_total then
            local safe_body = util.redact(body)
            if safe_body ~= body then
              redacted_any = true
            end
            local dst = sdir .. '/untracked/' .. rel
            vim.fn.mkdir(vim.fs.dirname(dst), 'p')
            util.write_file(dst, safe_body)
            vim.uv.fs_chmod(dst, tonumber('600', 8))
            total_bytes = total_bytes + #safe_body
            local fh = util.sha256(safe_body)
            file_hashes[rel] = fh
            table.insert(captured, rel)
            table.insert(hash_parts, rel .. ':' .. fh)
          else
            table.insert(omitted, { path = rel, reason = 'snapshot_budget_exceeded' })
          end
        else
          table.insert(omitted, { path = rel, reason = why })
        end
      end
    end
    return {
      vcs = 'git',
      git_commit = git_info.head,
      branch = git_info.branch,
      dirty = true,
      snapshot_ref = sdir,
      snapshot_hash = util.sha256(table.concat(hash_parts, '|')):sub(1, 16),
      patch_saved = full_diff ~= '' and vim.uv.fs_stat(sdir .. '/changes.patch') ~= nil,
      patch_sha256 = patch_sha256,
      file_hashes = next(file_hashes) and file_hashes or nil,
      redacted = redacted_any or nil,
      diff_truncated = patch_truncated or nil,
      binary_changes = binary_changes or nil,
      untracked_captured = #captured > 0 and captured or nil,
      untracked_omitted = #omitted > 0 and omitted or nil,
      external_dependencies = #ext_deps > 0 and ext_deps or nil,
      remote = is_remote,
    }
  end

  -- Non-Git workspace: capture permitted small source/config files safely
  local sdir = self:snapshot_dir(id)
  ensure_dir(sdir)
  local captured, omitted, hash_parts = {}, {}, {}
  local file_hashes = {}
  local redacted_any = false
  local total_bytes = 0
  local function walk(dir, prefix)
    local h = vim.uv.fs_scandir(dir)
    if not h then
      return
    end
    while true do
      local name, typ = vim.uv.fs_scandir_next(h)
      if not name then
        break
      end
      local rel = prefix ~= '' and (prefix .. '/' .. name) or name
      local abs = dir .. '/' .. name
      if typ == 'directory' then
        if not SNAPSHOT_SKIP_DIR[name] then
          walk(abs, rel)
        end
      elseif typ == 'file' then
        local ok_safe, why = is_safe_snapshot_file(rel, abs, max_file)
        if ok_safe then
          local body = util.read_file(abs)
          if body and (total_bytes + #body) <= max_total then
            local safe_body = util.redact(body)
            if safe_body ~= body then
              redacted_any = true
            end
            local dst = sdir .. '/files/' .. rel
            vim.fn.mkdir(vim.fs.dirname(dst), 'p')
            util.write_file(dst, safe_body)
            vim.uv.fs_chmod(dst, tonumber('600', 8))
            total_bytes = total_bytes + #safe_body
            local fh = util.sha256(safe_body)
            file_hashes[rel] = fh
            table.insert(captured, rel)
            table.insert(hash_parts, rel .. ':' .. fh)
          else
            table.insert(omitted, { path = rel, reason = 'snapshot_budget_exceeded' })
          end
        else
          table.insert(omitted, { path = rel, reason = why })
        end
      end
    end
  end
  walk(root, '')
  table.sort(hash_parts)
  return {
    vcs = 'none',
    dirty = false,
    snapshot_ref = sdir,
    snapshot_hash = #hash_parts > 0 and util.sha256(table.concat(hash_parts, '|')):sub(1, 16) or nil,
    file_hashes = next(file_hashes) and file_hashes or nil,
    redacted = redacted_any or nil,
    files_captured = #captured,
    untracked_omitted = #omitted > 0 and omitted or nil,
    external_dependencies = #ext_deps > 0 and ext_deps or nil,
    remote = is_remote,
  }
end

--- Lightweight local environment fingerprint (zero slow subprocesses).
---@param python string?
---@return table env
function Log:_env_fingerprint(python)
  local root = self.ws.root
  local lock_file, lock_hash = nil, nil
  for _, cand in ipairs({ 'uv.lock', 'poetry.lock', 'requirements.txt', 'pyproject.toml', 'conda-lock.yml', 'environment.yml', 'package-lock.json', 'Cargo.lock' }) do
    local p = root .. '/' .. cand
    local st = vim.uv.fs_stat(p)
    if st and st.type == 'file' and (st.size or 0) <= 4 * 1024 * 1024 then
      local body = util.read_file(p)
      if body then
        lock_file = cand
        lock_hash = util.sha256(body):sub(1, 16)
        break
      end
    end
  end
  local container_digest = nil
  local df = root .. '/Dockerfile'
  if vim.uv.fs_stat(df) then
    local body = util.read_file(df)
    if body then
      container_digest = 'dockerfile:' .. util.sha256(body):sub(1, 16)
    end
  end
  return {
    python_version = python,
    lock_file = lock_file,
    dependency_lock_hash = lock_hash,
    container_digest = container_digest,
  }
end

--- Update lightweight Artifact Index (`<stem>.artifacts.json`).
---@param id integer
---@param artifacts table
function Log:_update_artifact_index(id, artifacts)
  if type(artifacts) ~= 'table' or next(artifacts) == nil then
    return
  end
  local ipath = self:artifact_index_path()
  ensure_dir(vim.fs.dirname(ipath))
  local cur = util.json_decode(util.read_file(ipath) or '') or {}
  cur[tostring(id)] = {
    experiment_id = 'EXP-#' .. tostring(id),
    updated_at = now_s(),
    artifacts = artifacts,
  }
  local tmp = ipath .. '.tmp'
  util.write_file(tmp, vim.json.encode(cur))
  vim.uv.fs_chmod(tmp, tonumber('600', 8))
  vim.uv.fs_rename(tmp, ipath)
end

--- Compute honest reproducibility status (`complete | partial | unavailable | unverified`).
---@param manifest table
---@param root string
---@return string status, string[] missing
function M.evaluate_reproducibility(manifest, root)
  local missing = {}
  local exec = manifest.execution or {}
  local src = manifest.source or {}
  local env = manifest.environment or {}

  if not exec.command or vim.trim(tostring(exec.command)) == '' then
    table.insert(missing, 'execution.command')
  end
  if exec.remote or src.remote then
    table.insert(missing, 'remote_host_snapshot_unverified')
  end
  if exec.unobserved_internals == true then
    table.insert(missing, 'execution.external_runtime_internals_unobserved')
  end

  local source_unavailable = false
  if src.vcs == 'git' then
    if not src.git_commit then
      source_unavailable = true
      table.insert(missing, 'source.git_commit')
    else
      local ok_obj = git(root, { 'cat-file', '-e', src.git_commit .. '^{commit}' })
      if ok_obj == nil then
        source_unavailable = true
        table.insert(missing, 'source.git_commit_unreachable:' .. tostring(src.git_commit))
      end
    end
    if src.dirty then
      if not src.snapshot_ref or vim.fn.isdirectory(tostring(src.snapshot_ref)) ~= 1 then
        source_unavailable = true
        table.insert(missing, 'source.dirty_snapshot_missing')
      end
      if src.diff_truncated and not src.patch_saved then
        table.insert(missing, 'source.diff_truncated')
      end
    end
  elseif src.vcs == 'none' then
    if not src.snapshot_ref or vim.fn.isdirectory(tostring(src.snapshot_ref)) ~= 1 then
      source_unavailable = true
      table.insert(missing, 'source.local_snapshot_missing')
    end
  else
    source_unavailable = true
    table.insert(missing, 'source.snapshot_unavailable')
  end

  if src.binary_changes then
    table.insert(missing, 'source.binary_changes_unrestorable')
  end
  if src.redacted then
    table.insert(missing, 'source.redacted_content_differs')
  end
  if src.modified_during_run then
    table.insert(missing, 'source.modified_during_run')
  end
  if type(src.untracked_omitted) == 'table' and #src.untracked_omitted > 0 then
    table.insert(missing, string.format('source.untracked_omitted(%d)', #src.untracked_omitted))
  end
  if type(src.external_dependencies) == 'table' and #src.external_dependencies > 0 then
    table.insert(missing, string.format('source.external_dependencies(%d)', #src.external_dependencies))
  end
  if not env.dependency_lock_hash and not env.container_digest then
    table.insert(missing, 'environment.dependency_lock_hash')
  end

  if source_unavailable then
    return 'unavailable', missing
  end
  if #missing > 0 then
    return 'partial', missing
  end
  local repro = manifest.reproducibility or {}
  -- Strict: `complete` requires BOTH code reproduction AND explicit numeric/result verification!
  if repro.code_reproduced == true and repro.result_reproduced == true then
    return 'complete', {}
  end
  if repro.code_reproduced == true and repro.result_reproduced == nil then
    return 'partial', { 'reproducibility.no_comparable_metrics_verified' }
  end
  return 'unverified', {}
end

--- Build or refresh the Experiment Manifest v1 for entry `e` without fabricating
--- missing information for legacy entries.
---@param id integer|string
---@return table? manifest, string? err
function Log:manifest(id)
  local e = self:get(id)
  if not e then
    return nil, 'unknown experiment: ' .. tostring(id)
  end
  local m = type(e.manifest) == 'table' and vim.deepcopy(e.manifest) or nil
  if not m then
    -- Synthesize honest manifest for legacy pre-Phase-2 records
    local s = e.settings or {}
    m = {
      schema_version = 1,
      experiment_id = 'EXP-#' .. tostring(e.id),
      research = {
        rq_id = e.rq_id,
        hypothesis_id = e.hypothesis_id,
        plan_id = e.plan_id,
      },
      execution = {
        command = e.command,
        working_directory = e.cwd,
        host = e.host,
        remote = e.host ~= nil and tostring(e.host) ~= '',
        seed = e.seed or s.seed,
      },
      source = {
        vcs = e.head and 'git' or 'unknown',
        git_commit = e.head,
        branch = e.branch,
        dirty = (e.diff_hash ~= nil) or (type(e.untracked) == 'table' and #e.untracked > 0),
        snapshot_ref = e.head,
        snapshot_hash = e.diff_hash or (e.head and e.head:sub(1, 12) or nil),
        diff_truncated = e.diff_truncated == true,
      },
      environment = {
        python_version = e.python,
        dependency_lock_hash = nil,
        container_digest = nil,
      },
      data = {
        dataset_id = s.dataset or s.data,
        dataset_version = s.dataset_version or s.data_version,
        split_hash = e.dataset_split or s.split,
      },
      artifacts = {
        config = s.config or s.cfg,
        metrics = e.files and e.files[1] or nil,
        checkpoint = s.checkpoint or s.ckpt or s.output_dir,
        predictions = s.predictions or s.pred_out,
        log = nil,
      },
      reproducibility = {
        status = 'partial',
        missing_requirements = {},
        reproduction_runs = {},
      },
    }
  else
    -- Sync any newly linked research metadata
    m.research = m.research or {}
    m.research.rq_id = e.rq_id or m.research.rq_id
    m.research.hypothesis_id = e.hypothesis_id or m.research.hypothesis_id
    m.research.plan_id = e.plan_id or m.research.plan_id
    if e.seed then
      m.execution = m.execution or {}
      m.execution.seed = e.seed
    end
  end
  local st, missing = M.evaluate_reproducibility(m, self.ws.root)
  m.reproducibility = m.reproducibility or {}
  m.reproducibility.status = st
  m.reproducibility.missing_requirements = missing
  return m
end

--- Format Experiment Manifest as Markdown for `/exp manifest <id>`.
---@param log Coagent.Experiments
---@param id integer|string
---@return string[]? lines, string? err
function M.manifest_text(log, id)
  local m, err = log:manifest(id)
  if not m then
    return nil, err
  end
  local e = log:get(id)
  local lines = {
    string.format('# Experiment Manifest · %s%s', tostring(m.experiment_id), (e and e.archived) and ' (archived)' or ''),
    '',
    string.format('- **Reproducibility**: `%s`', tostring(m.reproducibility.status)),
  }
  if #(m.reproducibility.missing_requirements or {}) > 0 then
    table.insert(lines, '- **Missing requirements**: ' .. table.concat(m.reproducibility.missing_requirements, ', '))
  end
  if m.reproducibility.last_verified_at then
    table.insert(
      lines,
      string.format(
        '- **Last reproduction check**: %s · code_reproduced=%s · result_reproduced=%s',
        os.date('%Y-%m-%d %H:%M', m.reproducibility.last_verified_at),
        tostring(m.reproducibility.code_reproduced),
        tostring(m.reproducibility.result_reproduced)
      )
    )
  end
  table.insert(lines, '')
  table.insert(lines, '```json')
  table.insert(lines, vim.json.encode(m))
  table.insert(lines, '```')
  return lines
end

--- Inspect whether experiment `id` can be reproduced in an isolated workspace.
---@param id integer|string
---@return table plan
function Log:reproduce_plan(id)
  local e = self:get(id)
  if not e then
    return { ok = false, err = 'unknown experiment: ' .. tostring(id) }
  end
  local m = self:manifest(id)
  local st = m.reproducibility.status
  local cmd = m.execution and m.execution.command or e.command
  local ext_deps, unsafe_writes = inspect_command_paths(cmd, e.settings, self.ws.root)
  local Sandbox = require('coagent.tools.sandbox')
  local os_sb = Sandbox.backend()
  local ws_sep = (m.source and m.source.vcs == 'git') and 'git_worktree' or 'temp_copy'
  local iso_level = os_sb and (ws_sep .. '+os_sandbox:' .. os_sb) or (ws_sep .. '_only_no_os_sandbox')
  local iso_limitation = os_sb
      and ('OS write sandbox (' .. os_sb .. ') confines writes to the isolated directory and temp dirs; file reads and network are not restricted.')
    or ('Workspace separation ONLY (' .. ws_sep .. ' — no OS sandbox available: ' .. Sandbox.unavailable_reason() .. '). Code/config-internal writes to external paths cannot be prevented at the OS level.')
  return {
    ok = st ~= 'unavailable',
    entry = e,
    manifest = m,
    status = st,
    missing = m.reproducibility.missing_requirements or {},
    command = cmd,
    external_dependencies = ext_deps,
    unsafe_external_paths = unsafe_writes,
    workspace_separation = ws_sep,
    os_sandbox_backend = os_sb,
    isolation_level = iso_level,
    isolation_limitation = iso_limitation,
  }
end

--- Reproduce experiment `id` in an isolated workspace (Git worktree or temp
--- copy — NEVER modifying the live workspace), separating code reproduction
--- from numeric/statistical metric reproduction.
---@param id integer|string
---@param opts {approved:boolean?, allow_external_paths:boolean?, run_fn:(fun(cmd:string, cwd:string):{ok:boolean, code:integer?, output:string?})?, metric_tol:number?, metric_keys:string[]?}?
---@return table result
function Log:reproduce(id, opts)
  opts = opts or {}
  local plan = self:reproduce_plan(id)
  if not plan.ok then
    return {
      ok = false,
      status = plan.status or 'unavailable',
      err = plan.err or ('reproduction unavailable: ' .. table.concat(plan.missing or {}, ', ')),
      missing = plan.missing,
    }
  end
  if opts.approved ~= true then
    return {
      ok = false,
      needs_approval = true,
      plan = plan,
      err = 'explicit approval required before running isolated reproduction',
    }
  end
  if #(plan.unsafe_external_paths or {}) > 0 and opts.allow_external_paths ~= true then
    return {
      ok = false,
      blocked_external_paths = plan.unsafe_external_paths,
      err = 'refused isolated reproduction: command targets live/external path(s) that could overwrite existing assets: ' .. table.concat(plan.unsafe_external_paths, ', '),
    }
  end
  local e, m = plan.entry, plan.manifest
  local src = m.source or {}
  local iso_dir = nil
  local cleanup = function() end

  if src.vcs == 'git' and src.git_commit then
    iso_dir = vim.fn.tempname()
    local add = vim.system({ 'git', '-C', self.ws.root, 'worktree', 'add', '--detach', iso_dir, src.git_commit }, { text = true }):wait(10000)
    if not add or add.code ~= 0 then
      pcall(vim.fn.delete, iso_dir, 'rf')
      return { ok = false, status = 'unavailable', err = 'could not create isolated worktree at ' .. tostring(src.git_commit) .. ': ' .. tostring(add and add.stderr or '') }
    end
    local root_dir = self.ws.root
    cleanup = function()
      pcall(function()
        vim.system({ 'git', '-C', root_dir, 'worktree', 'remove', '--force', iso_dir }, { text = true }):wait(5000)
      end)
      pcall(vim.fn.delete, iso_dir, 'rf')
    end
    -- Verify saved patch & untracked snapshot hashes before restoring!
    if src.dirty and src.snapshot_ref and vim.fn.isdirectory(src.snapshot_ref) == 1 then
      local pfile = src.snapshot_ref .. '/changes.patch'
      if src.patch_saved or vim.uv.fs_stat(pfile) then
        local patch_body = util.read_file(pfile)
        if not patch_body then
          cleanup()
          return { ok = false, status = 'unavailable', integrity_failed = true, err = 'snapshot integrity check failed: missing changes.patch' }
        end
        if src.patch_sha256 and util.sha256(patch_body) ~= src.patch_sha256 then
          cleanup()
          return { ok = false, status = 'unavailable', integrity_failed = true, err = 'snapshot integrity check failed: changes.patch hash mismatch' }
        end
        local ap = vim.system({ 'git', '-C', iso_dir, 'apply', '--whitespace=nowarn', pfile }, { text = true }):wait(10000)
        if not ap or ap.code ~= 0 then
          cleanup()
          return { ok = false, status = 'unavailable', err = 'failed to apply snapshot patch: ' .. tostring(ap and ap.stderr or '') }
        end
      end
      local udir = src.snapshot_ref .. '/untracked'
      if vim.fn.isdirectory(udir) == 1 then
        for _, rel in ipairs(src.untracked_captured or {}) do
          local body = util.read_file(udir .. '/' .. rel)
          if not body then
            cleanup()
            return { ok = false, status = 'unavailable', integrity_failed = true, err = 'snapshot integrity check failed: missing untracked file ' .. rel }
          end
          if src.file_hashes and src.file_hashes[rel] and util.sha256(body) ~= src.file_hashes[rel] then
            cleanup()
            return { ok = false, status = 'unavailable', integrity_failed = true, err = 'snapshot integrity check failed: untracked file hash mismatch: ' .. rel }
          end
          vim.fn.mkdir(vim.fs.dirname(iso_dir .. '/' .. rel), 'p')
          util.write_file(iso_dir .. '/' .. rel, body)
        end
      end
    end
  elseif src.vcs == 'none' and src.snapshot_ref and vim.fn.isdirectory(src.snapshot_ref .. '/files') == 1 then
    iso_dir = vim.fn.tempname()
    vim.fn.mkdir(iso_dir, 'p')
    cleanup = function()
      pcall(vim.fn.delete, iso_dir, 'rf')
    end
    local integrity_err = nil
    local function copy_tree(from_d, to_d, rel_prefix)
      if integrity_err then return end
      local h = vim.uv.fs_scandir(from_d)
      if not h then
        return
      end
      while true do
        local name, typ = vim.uv.fs_scandir_next(h)
        if not name then
          break
        end
        local rel = rel_prefix ~= '' and (rel_prefix .. '/' .. name) or name
        if typ == 'directory' then
          vim.fn.mkdir(to_d .. '/' .. name, 'p')
          copy_tree(from_d .. '/' .. name, to_d .. '/' .. name, rel)
        elseif typ == 'file' then
          local body = util.read_file(from_d .. '/' .. name)
          if body then
            if src.file_hashes and src.file_hashes[rel] and util.sha256(body) ~= src.file_hashes[rel] then
              integrity_err = 'snapshot integrity check failed: file hash mismatch: ' .. rel
              return
            end
            util.write_file(to_d .. '/' .. name, body)
          end
        end
      end
    end
    copy_tree(src.snapshot_ref .. '/files', iso_dir, '')
    if not integrity_err and type(src.file_hashes) == 'table' then
      for rel in pairs(src.file_hashes) do
        if not vim.uv.fs_stat(iso_dir .. '/' .. rel) then
          integrity_err = 'snapshot integrity check failed: missing snapshot file ' .. rel
          break
        end
      end
    end
    if integrity_err then
      cleanup()
      return { ok = false, status = 'unavailable', integrity_failed = true, err = integrity_err }
    end
  else
    return { ok = false, status = 'unavailable', err = 'no restorable code snapshot available for experiment #' .. tostring(e.id) }
  end

  local Sandbox = require('coagent.tools.sandbox')
  local iso_tmp = iso_dir .. '/.coagent_repro_tmp'
  vim.fn.mkdir(iso_tmp, 'p')
  local os_sandbox_used = nil
  local ok_run, run_res_or_err = pcall(function()
    if type(opts.run_fn) == 'function' then
      return opts.run_fn(plan.command, iso_dir)
    end
    local argv = { 'sh', '-c', plan.command }
    if opts.sandbox ~= false then
      local wrapped, sb_backend = Sandbox.wrap(argv, iso_dir)
      if wrapped then
        argv, os_sandbox_used = wrapped, sb_backend
      end
    end
    local sp = vim.system(argv, {
      cwd = iso_dir,
      text = true,
      env = {
        TMPDIR = iso_tmp,
        COAGENT_REPRO_ISOLATED = '1',
      },
    }):wait(tonumber(opts.timeout_ms) or 60000)
    return {
      ok = sp and sp.code == 0,
      code = sp and sp.code or 1,
      output = (sp and ((sp.stdout or '') .. (sp.stderr or ''))) or '',
    }
  end)
  -- Always clean up isolated worktree/temp dir even if execution errored/interrupted
  cleanup()

  local ws_sep = plan.workspace_separation or ((src.vcs == 'git') and 'git_worktree' or 'temp_copy')
  local effective_isolation = os_sandbox_used and (ws_sep .. '+os_sandbox:' .. os_sandbox_used) or (ws_sep .. '_only_no_os_sandbox')

  local run_res = ok_run and run_res_or_err or { ok = false, code = 1, output = tostring(run_res_or_err) }
  local code_reproduced = (run_res and run_res.ok == true) and ((e.code == nil) or (run_res.code == e.code))
  local repro_metrics = M.extract(run_res and run_res.output or '', self.config)
  local tol = tonumber(opts.metric_tol) or 1e-3
  local metric_deltas = {}
  local missing_metrics = {}
  local comparable_metrics = 0
  local expected_numeric = 0
  local all_within_tol = true
  local check_keys = opts.metric_keys or vim.tbl_keys(e.metrics or {})
  for _, k in ipairs(check_keys) do
    local orig_v = e.metrics and e.metrics[k]
    if type(orig_v) == 'number' then
      expected_numeric = expected_numeric + 1
      local new_v = repro_metrics.values and repro_metrics.values[k]
      if type(new_v) == 'number' then
        comparable_metrics = comparable_metrics + 1
        local diff = math.abs(new_v - orig_v)
        metric_deltas[k] = { original = orig_v, reproduced = new_v, abs_diff = diff, within_tol = diff <= tol }
        if diff > tol then
          all_within_tol = false
        end
      else
        table.insert(missing_metrics, k)
        all_within_tol = false
      end
    end
  end

  -- Never claim `result_reproduced = true` purely from exit code 0!
  local result_reproduced = nil
  local metric_status = 'verified'
  if expected_numeric > 0 then
    result_reproduced = code_reproduced and (comparable_metrics == expected_numeric) and all_within_tol
    metric_status = result_reproduced and 'within_tolerance' or (#missing_metrics > 0 and 'missing_metrics' or 'out_of_tolerance')
  else
    -- No predefined numeric metrics to compare: code ran, but numeric result reproduction is unverified (nil)
    if code_reproduced then
      result_reproduced = nil
      metric_status = 'no_comparable_metrics'
    else
      result_reproduced = false
      metric_status = 'execution_failed'
    end
  end

  local record = {
    verified_at = now_s(),
    exit_code = run_res and run_res.code or 1,
    code_reproduced = code_reproduced,
    result_reproduced = result_reproduced,
    metric_status = metric_status,
    metric_tol = tol,
    metric_deltas = metric_deltas,
    missing_metrics = #missing_metrics > 0 and missing_metrics or nil,
    isolation_level = effective_isolation,
    os_sandbox_used = os_sandbox_used,
    snapshot_hash_verified = true,
  }
  m.reproducibility.code_reproduced = code_reproduced
  m.reproducibility.result_reproduced = result_reproduced
  m.reproducibility.last_verified_at = record.verified_at
  m.reproducibility.reproduction_runs = m.reproducibility.reproduction_runs or {}
  table.insert(m.reproducibility.reproduction_runs, record)
  local new_st, new_missing = M.evaluate_reproducibility(m, self.ws.root)
  m.reproducibility.status = new_st
  m.reproducibility.missing_requirements = new_missing
  e.manifest = m
  if e.archived then
    self:_append_archive({ e })
  else
    self:_write(e)
  end

  return {
    ok = code_reproduced,
    code_reproduced = code_reproduced,
    result_reproduced = result_reproduced,
    status = new_st,
    isolation_level = effective_isolation,
    os_sandbox_used = os_sandbox_used,
    isolation_limitation = plan.isolation_limitation,
    metric_deltas = metric_deltas,
    record = record,
  }
end

--- Deterministic 0-LLM Experiment Audit (Phase 3.2):
--- detects semantic duplicates, missing reproducibility, broken artifacts,
--- missing snapshots, dataset/split inconsistencies, unlinked runs, and
--- finished runs without conclusions.
---@param log Coagent.Experiments
---@param ledger table?
---@return {issues:table[], summary:table}
function M.audit(log, ledger)
  local issues = {}
  if not log or not log:enabled() then
    return { issues = issues, summary = { total = 0, active = 0, archived = 0 } }
  end
  local active = log:list()
  local archived = log:list_archived()
  local all = log:list({ include_archived = true })

  -- Check linked IDs in Research Ledger if available
  local linked_ids = {}
  if ledger then
    local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
    if ok_rl then
      local parsed = RL.read(ledger)
      for _, it in ipairs((parsed and parsed.entries) or {}) do
        for _, v in pairs(it.fields or {}) do
          for num in tostring(v):gmatch('EXP%-#?(%d+)') do
            linked_ids[tonumber(num)] = true
          end
        end
      end
    end
  end

  local seen_sig = {}
  local hyp_splits = {}
  local repro_counts = { complete = 0, unverified = 0, partial = 0, unavailable = 0 }

  for _, e in ipairs(all) do
    local eid = 'EXP-#' .. tostring(e.id)
    local m = log:manifest(e.id)
    local rst = m and m.reproducibility and m.reproducibility.status or 'unavailable'
    repro_counts[rst] = (repro_counts[rst] or 0) + 1

    if rst == 'unavailable' then
      table.insert(issues, { id = eid, kind = 'missing_snapshot', severity = 'error', reason = 'reproducibility unavailable: ' .. table.concat(m.reproducibility.missing_requirements or {}, ', ') })
    elseif rst == 'partial' then
      table.insert(issues, { id = eid, kind = 'partial_reproducibility', severity = 'warn', reason = 'reproducibility partial: ' .. table.concat(m.reproducibility.missing_requirements or {}, ', ') })
    end

    -- Check artifact paths referenced on disk
    for _, f in ipairs(e.files or {}) do
      local info = log.ws and log.ws:check(f)
      if info and info.inside and not info.exists then
        table.insert(issues, { id = eid, kind = 'missing_artifact', severity = 'warn', reason = 'referenced artifact missing on disk: ' .. tostring(f) })
      end
    end

    -- Semantic duplicate detection (same command + settings + diff_hash)
    local sig = table.concat({
      tostring(e.command or ''):gsub('%s+', ' '),
      tostring(e.diff_hash or e.head or ''),
      vim.json.encode(e.settings or {}),
    }, '|')
    if seen_sig[sig] then
      table.insert(issues, { id = eid, kind = 'duplicate_experiment', severity = 'warn', reason = 'semantically duplicates EXP-#' .. tostring(seen_sig[sig]) .. ' (same command, settings, and code hash)' })
    else
      seen_sig[sig] = e.id
    end

    -- Dataset/split consistency within same hypothesis
    if e.hypothesis_id and m and m.data and m.data.split_hash then
      local prev_split = hyp_splits[e.hypothesis_id]
      if prev_split and prev_split.split ~= m.data.split_hash then
        table.insert(issues, {
          id = eid,
          kind = 'dataset_split_mismatch',
          severity = 'warn',
          reason = string.format('dataset split (%s) differs from EXP-#%d (%s) under %s', tostring(m.data.split_hash), prev_split.id, tostring(prev_split.split), tostring(e.hypothesis_id)),
        })
      else
        hyp_splits[e.hypothesis_id] = { id = e.id, split = m.data.split_hash }
      end
    end

    -- Unlinked to Research Ledger & missing conclusion on finished runs
    if ledger and not linked_ids[e.id] and not e.hypothesis_id and not e.plan_id then
      table.insert(issues, { id = eid, kind = 'unlinked_experiment', severity = 'info', reason = 'not linked to any Research Ledger hypothesis/plan/evidence' })
    end
    if e.status == 'done' and not e.outcome and #(e.notes or {}) == 0 and not linked_ids[e.id] then
      table.insert(issues, { id = eid, kind = 'no_conclusion', severity = 'info', reason = 'finished run has no recorded outcome, note, or linked evidence' })
    end
  end

  return {
    issues = issues,
    summary = {
      total = #all,
      active = #active,
      archived = #archived,
      reproducibility = repro_counts,
    },
  }
end

--- Git HEAD, branch, `git diff HEAD` (hash of the full diff, capped copy),
--- numstat and untracked files of the workspace.
---@return table
function Log:_git_info()
  local root = self.ws.root
  local head = git(root, { 'rev-parse', 'HEAD' })
  if not head then
    return {}
  end
  local info = { head = vim.trim(head) }
  local branch = git(root, { 'rev-parse', '--abbrev-ref', 'HEAD' })
  info.branch = branch and vim.trim(branch) or nil
  local diff = git(root, vim.list_extend({ 'diff', 'HEAD', '--no-color', '--no-ext-diff' }, Workspace.git_pathspec())) or ''
  if diff ~= '' then
    info.diff_hash = util.sha256(diff):sub(1, 8)
    local max = self.config.max_diff_bytes or (100 * 1024)
    local redacted = util.redact(diff)
    if #redacted > max then
      info.diff = util.clip(redacted, max)
      info.diff_truncated = true
    else
      info.diff = redacted
    end
    local stat = {}
    for line in (git(root, vim.list_extend({ 'diff', 'HEAD', '--numstat' }, Workspace.git_pathspec())) or ''):gmatch('[^\n]+') do
      local a, r, f = line:match('^(%S+)%s+(%S+)%s+(.+)$')
      if f then
        table.insert(stat, { file = f, added = tonumber(a) or a, removed = tonumber(r) or r })
      end
    end
    info.diff_stat = stat
  end
  local untracked = {}
  for f in (git(root, vim.list_extend({ 'ls-files', '--others', '--exclude-standard' }, Workspace.git_pathspec(true))) or ''):gmatch('[^\n]+') do
    if #untracked >= 50 then
      break
    end
    table.insert(untracked, f)
  end
  info.untracked = #untracked > 0 and untracked or nil
  return info
end

--- Metrics files the run wrote (`experiments.log_files`, globs relative to
--- the run's cwd; only files modified since the run started; the newest per
--- pattern).
---@param cwd string absolute
---@param since integer seconds
---@return Coagent.Metrics, string[]
function Log:_log_files(cwd, since)
  local m, files = M.new_metrics(), {}
  for _, pat in ipairs(self.config.log_files or {}) do
    local base = pat:sub(1, 1) == '/' and '' or (cwd .. '/')
    local best, best_t
    for _, f in ipairs(vim.fn.glob(base .. pat, false, true)) do
      local st = vim.uv.fs_stat(f)
      if st and st.type == 'file' and st.mtime.sec >= since - 1 and st.size <= 8 * 1024 * 1024 then
        if not best_t or st.mtime.sec > best_t then
          best, best_t = f, st.mtime.sec
        end
      end
    end
    if best then
      local text = util.read_file(best)
      if text then
        M.merge_metrics(m, M.parse_file(best, text))
        table.insert(files, self.ws:display(best))
      end
    end
  end
  return m, files
end

---@class Coagent.ExperimentRun
---@field entry Coagent.ExperimentEntry
---@field finish fun(res:{code:integer?, output:string?, duration_ms:integer?, timed_out:boolean?, killed:boolean?, error:string?, series:table?}):Coagent.ExperimentEntry

--- Start recording a run when `command` matches (or `opts.force`: the
--- model's experiment = true, /exp run).
---@param command string
---@param cwd string absolute working directory
---@param opts {source:string?, force:boolean?, name:string?, host:string?, python:string?}?
---@return Coagent.ExperimentRun?
function Log:begin(command, cwd, opts)
  opts = opts or {}
  if not self:enabled() then
    return nil
  end
  local detected
  if opts.force then
    detected = opts.source == 'user' and 'manual' or 'flag'
  else
    local hit, how = self:matches(command)
    if not hit then
      return nil
    end
    detected = how
  end
  local name = type(opts.name) == 'string' and vim.trim(opts.name) ~= '' and util.ellipsize(util.redact(vim.trim(opts.name)), 80) or nil
  local id = self:_next_id()
  local settings, settings_order = M.settings(util.redact(command))
  local started_ms, started_s = util.now(), now_s()
  local git_info = self:_git_info()
  local begin_code_fp = self:_code_state_fingerprint()
  local snap = self:_capture_snapshot(id, git_info, vim.tbl_extend('force', opts, { command = command, settings = settings }))
  local env_fp = self:_env_fingerprint(opts.python)
  local e = vim.tbl_extend('force', {
    id = id,
    time = started_s,
    command = util.redact(command),
    cwd = self.ws:display(cwd or self.ws.root),
    host = opts.host, -- where it ran (the attached terminal's host, else this machine)
    python = opts.python,
    source = opts.source or 'agent',
    runtime = opts.runtime,
    runtime_version = opts.runtime_version,
    runtime_session_id = opts.runtime_session_id,
    model = opts.model,
    graph_node_id = opts.graph_node_id,
    name = name,
    detected = detected,
    status = 'running',
    settings = settings,
    settings_order = settings_order,
    metrics = {},
    metric_order = {},
    notes = {},
  }, git_info)
  e.manifest = {
    schema_version = 1,
    experiment_id = 'EXP-#' .. tostring(id),
    research = { rq_id = nil, hypothesis_id = nil, plan_id = nil },
    execution = {
      command = e.command,
      working_directory = e.cwd,
      host = opts.host,
      remote = opts.host ~= nil and tostring(opts.host) ~= '',
      seed = settings.seed,
      runtime = opts.runtime or 'native',
      runtime_version = opts.runtime_version,
      runtime_session_id = opts.runtime_session_id,
      model = opts.model,
      graph_node_id = opts.graph_node_id,
      unobserved_internals = opts.unobserved_internals == true or nil,
    },
    source = snap,
    environment = env_fp,
    data = {
      dataset_id = settings.dataset or settings.data,
      dataset_version = settings.dataset_version or settings.data_version,
      split_hash = settings.split or settings.dataset_split,
    },
    artifacts = {
      config = settings.config or settings.cfg,
      metrics = nil,
      checkpoint = settings.checkpoint or settings.ckpt or settings.output_dir,
      predictions = settings.predictions or settings.pred_out,
      log = nil,
    },
    reproducibility = {
      status = 'unverified',
      missing_requirements = {},
      reproduction_runs = {},
    },
  }
  local rst, rmiss = M.evaluate_reproducibility(e.manifest, self.ws.root)
  e.manifest.reproducibility.status = rst
  e.manifest.reproducibility.missing_requirements = rmiss
  self:_write(e)
  local log = self
  local finished = false
  return {
    entry = e,
    finish = function(res)
      if finished then
        return e
      end
      finished = true
      res = res or {}
      local out = res.output or ''
      e.code = res.code
      e.duration_ms = res.duration_ms or (util.now() - started_ms)
      e.status = res.timed_out and 'timeout' or (res.killed and 'killed' or 'done')
      e.error = res.error
      local m = M.extract(out, log.config)
      local fm, files = log:_log_files(cwd or log.ws.root, started_s)
      M.merge_metrics(m, fm)
      e.metrics, e.metric_order = m.values, m.order
      e.files = #files > 0 and files or nil
      e.series = res.series
      e.output_tail = util.clip_tail(util.redact((out:gsub('\27%[[%d;?]*%a', ''))), log.config.max_output_tail or 8192)
      -- keep notes & research links added while the run was going
      local cur = log:get(e.id)
      if cur then
        if cur.notes then e.notes = cur.notes end
        for _, rk in ipairs({ 'rq_id', 'hypothesis_id', 'plan_id', 'seed', 'dataset_split', 'outcome' }) do
          if cur[rk] ~= nil then e[rk] = cur[rk] end
        end
      end
      if type(e.manifest) == 'table' then
        -- Detect code modifications that occurred DURING the run!
        local end_code_fp = log:_code_state_fingerprint()
        if begin_code_fp and end_code_fp and end_code_fp ~= begin_code_fp then
          e.manifest.source = e.manifest.source or {}
          e.manifest.source.modified_during_run = true
          local rst2, rmiss2 = M.evaluate_reproducibility(e.manifest, log.ws.root)
          e.manifest.reproducibility = e.manifest.reproducibility or {}
          e.manifest.reproducibility.status = rst2
          e.manifest.reproducibility.missing_requirements = rmiss2
        end
        e.manifest.artifacts = e.manifest.artifacts or {}
        if e.files and #e.files > 0 then
          e.manifest.artifacts.metrics = e.files[1]
          e.manifest.artifacts.files = e.files
        end
        log:_update_artifact_index(e.id, e.manifest.artifacts)
      end
      log:_write(e)
      return e
    end,
  }
end

--- How a run was recognized (show_text).
M.DETECTED = {
  flag = 'marked by the agent',
  ledger = 'ledger entry command',
  pattern = 'experiments.commands',
  manual = '/exp run',
}

---@param id integer|string
---@param text string
---@return boolean ok, string? err
function Log:note(id, text)
  local e = self:get(id)
  if not e then
    return false, 'unknown experiment ' .. tostring(id)
  end
  text = vim.trim(text or '')
  if text == '' then
    return false, 'empty note'
  end
  e = vim.deepcopy(e)
  table.insert(e.notes, { time = now_s(), text = util.redact(text) })
  if e.archived then
    self:_append_archive({ e })
  else
    self:_write(e)
  end
  return true
end

--- Store the (capped) metric series of a run that is still going, so a
--- crash of Neovim keeps it; the final record replaces it.
---@param id integer
---@param series table
function Log:set_series(id, series)
  local e = self:get(id)
  if not e or e.status ~= 'running' then
    return false
  end
  e = vim.deepcopy(e)
  e.series = series
  return self:_write(e)
end

------------------------------------------------------------------------------
-- Analysis
------------------------------------------------------------------------------

--- 'min' | 'max' | nil (neutral: epoch, lr, ...).
---@param key string
---@param cfg table
---@return string?
function M.direction(key, cfg)
  local base = key:lower():gsub('^%a+[_/%.%-]', function(p)
    local pre = p:sub(1, -2)
    return vim.tbl_contains(cfg.metric_prefixes or {}, pre) and '' or p
  end)
  for _, n in ipairs(cfg.neutral or {}) do
    if base == n then
      return nil
    end
  end
  for _, n in ipairs(cfg.lower_is_better or {}) do
    if base == n or base:find(n, 1, true) then
      return 'min'
    end
  end
  return 'max'
end

--- Best value of each metric over the entries: { key = {value, id} }.
---@param entries Coagent.ExperimentEntry[]
---@param cfg table
function M.bests(entries, cfg)
  local best = {}
  for _, e in ipairs(entries) do
    if e.status ~= 'running' then
      for k, v in pairs(e.metrics or {}) do
        local dir = M.direction(k, cfg)
        if dir then
          local b = best[k]
          if not b or (dir == 'max' and v > b.value) or (dir == 'min' and v < b.value) then
            best[k] = { value = v, id = e.id }
          end
        end
      end
    end
  end
  return best
end

--- Metric columns: `experiments.columns`, or the keys of the shown runs
--- (newest run's order first, neutral ones last), at most max_columns.
---@param entries Coagent.ExperimentEntry[]
---@param cfg table
---@return string[]
function M.columns(entries, cfg)
  if type(cfg.columns) == 'table' and #cfg.columns > 0 then
    return cfg.columns
  end
  local seen, keys = {}, {}
  for i = #entries, 1, -1 do
    for _, k in ipairs(entries[i].metric_order or {}) do
      if not seen[k] and entries[i].metrics[k] ~= nil then
        seen[k] = true
        table.insert(keys, k)
      end
    end
  end
  local main, neutral = {}, {}
  for _, k in ipairs(keys) do
    table.insert(M.direction(k, cfg) and main or neutral, k)
  end
  local out = vim.list_extend(main, neutral)
  return vim.list_slice(out, 1, cfg.max_columns or 5)
end

--- Previous entry (before `idx` in `all`) that has metric `key`.
local function previous(all, idx, key)
  for i = idx - 1, 1, -1 do
    local v = all[i].metrics and all[i].metrics[key]
    if v ~= nil and all[i].status ~= 'running' then
      return v, all[i].id
    end
  end
end

--- Table rows for entries (subset of `all`, which gives the history for
--- deltas): each metric cell is "value Δprev/Δbest" ("*" = the best run).
---@param all Coagent.ExperimentEntry[]
---@param shown Coagent.ExperimentEntry[]
---@param cfg table
---@param opts {columns:string[]?, command_width:integer?}?
---@return string[] lines
function M.table_lines(all, shown, cfg, opts)
  opts = opts or {}
  local cols = opts.columns or M.columns(shown, cfg)
  local best = M.bests(all, cfg)
  local index = {}
  for i, e in ipairs(all) do
    index[e.id] = i
  end
  local header = { 'id', 'time', 'status', 'dur', 'command' }
  vim.list_extend(header, cols)
  table.insert(header, 'note')
  local rows = { header }
  for _, e in ipairs(shown) do
    local row = {
      '#' .. e.id,
      short_time(e.time),
      status_text(e),
      e.duration_ms and util.format_duration(e.duration_ms) or '-',
      short_command(e.name and ('[' .. e.name .. '] ' .. e.command) or e.command, opts.command_width or 40),
    }
    for _, k in ipairs(cols) do
      local v = e.metrics and e.metrics[k]
      local cell = M.fmt(v)
      if v ~= nil then
        local dir = M.direction(k, cfg)
        local pv = previous(all, index[e.id] or (#all + 1), k)
        local b = best[k]
        if dir then
          local dp = pv and fmt_delta(v - pv) or '-'
          if b and b.id == e.id then
            cell = cell .. ' ' .. dp .. '/*'
          elseif b then
            cell = cell .. ' ' .. dp .. '/' .. fmt_delta(v - b.value)
          end
        elseif pv then
          cell = cell .. ' ' .. fmt_delta(v - pv)
        end
      end
      table.insert(row, cell)
    end
    local note = e.notes and e.notes[#e.notes]
    table.insert(row, note and util.ellipsize((note.text:gsub('%s+', ' ')), 30) or '')
    table.insert(rows, row)
  end
  local widths = {}
  for _, r in ipairs(rows) do
    for i, c in ipairs(r) do
      widths[i] = math.max(widths[i] or 0, vim.fn.strdisplaywidth(c))
    end
  end
  local lines = {}
  for _, r in ipairs(rows) do
    local cells = {}
    for i, c in ipairs(r) do
      table.insert(cells, i == #r and c or pad(c, widths[i]))
    end
    table.insert(lines, (table.concat(cells, '  '):gsub('%s+$', '')))
  end
  return lines
end

--- "Best: val_acc 0.921 (#7), val_loss 0.29 (#5)".
---@param all Coagent.ExperimentEntry[]
---@param cfg table
---@param cols string[]?
function M.best_line(all, cfg, cols)
  local best = M.bests(all, cfg)
  local keys = cols or vim.tbl_keys(best)
  local parts = {}
  for _, k in ipairs(keys) do
    if best[k] then
      table.insert(parts, string.format('%s %s (#%d)', k, M.fmt(best[k].value), best[k].id))
    end
  end
  if #parts == 0 then
    return nil
  end
  return 'Best: ' .. table.concat(parts, ', ')
end

--- Text of the /exp table.
---@param log Coagent.Experiments
---@param opts {limit:integer?, filter:string?}?
---@return string[]
function M.table_text(log, opts)
  opts = opts or {}
  local all = log:list()
  if #all == 0 then
    return {
      'No experiments recorded for this project yet.',
      'Runs are recorded when the agent marks a command as an experiment, when it starts like a "How to run"',
      'command of the project ledger (/ledger init), or when it matches experiments.commands (python train.py,',
      'torchrun, accelerate launch, python -m pkg.train, ...); record any command with /exp run <command>.',
    }
  end
  local shown = all
  if opts.filter and opts.filter ~= '' then
    local f = opts.filter:lower()
    shown = vim.tbl_filter(function(e)
      if e.command:lower():find(f, 1, true) or (e.name or ''):lower():find(f, 1, true) then
        return true
      end
      for _, n in ipairs(e.notes or {}) do
        if n.text:lower():find(f, 1, true) then
          return true
        end
      end
      return false
    end, all)
  end
  if opts.limit and #shown > opts.limit then
    shown = vim.list_slice(shown, #shown - opts.limit + 1)
  end
  local cols = M.columns(shown, log.config)
  local lines = M.table_lines(all, shown, log.config, { columns = cols })
  local bl = M.best_line(all, log.config, cols)
  table.insert(lines, '')
  if bl then
    table.insert(lines, bl)
  end
  table.insert(lines, string.format('%d run(s) shown of %d. Metric cells: value Δprev/Δbest ("*" = best run).', #shown, #all))
  return lines
end

local function git_line(e)
  if not e.head then
    return 'Git: (not a git repository)'
  end
  local s = string.format('Git: HEAD %s%s', e.head:sub(1, 10), e.branch and (' (' .. e.branch .. ')') or '')
  if e.diff_hash then
    local add, rem = 0, 0
    for _, f in ipairs(e.diff_stat or {}) do
      add = add + (tonumber(f.added) or 0)
      rem = rem + (tonumber(f.removed) or 0)
    end
    s = s .. string.format(', uncommitted diff %s (%d file%s, +%d -%d)', e.diff_hash, #(e.diff_stat or {}), #(e.diff_stat or {}) == 1 and '' or 's', add, rem)
  else
    s = s .. ', clean working tree'
  end
  if e.untracked then
    s = s .. ', untracked: ' .. util.ellipsize(table.concat(e.untracked, ' '), 80)
  end
  return s
end

local function metrics_line(e, best)
  local parts = {}
  for _, k in ipairs(e.metric_order or {}) do
    local v = e.metrics[k]
    if v ~= nil then
      local b = best and best[k]
      local mark = ''
      if b and b.id == e.id then
        mark = ' (best)'
      elseif b then
        mark = string.format(' (best %s #%d)', M.fmt(b.value), b.id)
      end
      table.insert(parts, k .. '=' .. M.fmt(v) .. mark)
    end
  end
  return #parts > 0 and table.concat(parts, ', ') or '(none found)'
end

--- Markdown details of one run.
---@param log Coagent.Experiments
---@param e Coagent.ExperimentEntry
---@param opts {diff:boolean?, tail:integer?}?
---@return string[]
function M.show_text(log, e, opts)
  opts = opts or {}
  local best = M.bests(log:list(), log.config)
  local lines = {
    string.format('# Experiment #%d%s', e.id, e.name and (' ' .. e.name) or ''),
    '',
    string.format('- When: %s  (%s, %s%s%s)', os.date('%Y-%m-%d %H:%M:%S', e.time), e.source or '?', status_text(e),
      e.duration_ms and (', ' .. util.format_duration(e.duration_ms)) or '', e.detected and (', recorded: ' .. (M.DETECTED[e.detected] or e.detected)) or ''),
    '- Command: `' .. e.command .. '`',
    '- Cwd: ' .. (e.cwd or '.') .. (e.host and ('  (host ' .. e.host .. (e.python and (', ' .. e.python) or '') .. ')') or ''),
    '- ' .. git_line(e),
    '- Metrics: ' .. metrics_line(e, best),
  }
  if #(e.settings_order or {}) > 0 then
    local parts = {}
    for _, k in ipairs(e.settings_order) do
      table.insert(parts, k .. '=' .. tostring(e.settings[k]))
    end
    table.insert(lines, '- Settings: ' .. table.concat(parts, ', '))
  end
  if e.files then
    table.insert(lines, '- Metrics files: ' .. table.concat(e.files, ', '))
  end
  local rlinks = {}
  for _, pair in ipairs({
    { 'RQ', e.rq_id },
    { 'Hypothesis', e.hypothesis_id },
    { 'Plan', e.plan_id },
    { 'Seed', e.seed },
    { 'Split', e.dataset_split },
    { 'Outcome', e.outcome },
  }) do
    if pair[2] and tostring(pair[2]) ~= '' then
      table.insert(rlinks, pair[1] .. '=' .. tostring(pair[2]))
    end
  end
  if #rlinks > 0 then
    table.insert(lines, '- Research links: ' .. table.concat(rlinks, ', '))
  end
  if #(e.notes or {}) > 0 then
    table.insert(lines, '- Notes:')
    for _, n in ipairs(e.notes) do
      table.insert(lines, string.format('  - %s %s', short_time(n.time), n.text))
    end
  end
  if e.diff_stat and #e.diff_stat > 0 then
    table.insert(lines, '')
    table.insert(lines, '## Changed files (vs HEAD)')
    for _, f in ipairs(e.diff_stat) do
      table.insert(lines, string.format('- %s +%s -%s', f.file, tostring(f.added), tostring(f.removed)))
    end
  end
  if opts.diff ~= false and e.diff and e.diff ~= '' then
    table.insert(lines, '')
    table.insert(lines, '## Diff' .. (e.diff_truncated and ' (truncated)' or ''))
    table.insert(lines, '```diff')
    vim.list_extend(lines, util.lines(e.diff))
    table.insert(lines, '```')
  end
  if e.output_tail and e.output_tail ~= '' then
    local tail = e.output_tail
    if opts.tail then
      tail = util.clip_tail(tail, opts.tail)
    end
    table.insert(lines, '')
    table.insert(lines, '## Output (tail)')
    table.insert(lines, '```')
    vim.list_extend(lines, util.lines(tail))
    table.insert(lines, '```')
  end
  return lines
end

--- Unified diff between the recorded diffs of two runs.
---@param log Coagent.Experiments
---@param a Coagent.ExperimentEntry
---@param b Coagent.ExperimentEntry
---@return string[]
function M.diff_text(log, a, b)
  local lines = {
    string.format('# Experiment #%d -> #%d: difference between the recorded working-tree diffs', a.id, b.id),
    string.format('# #%d: %s', a.id, git_line(a)),
    string.format('# #%d: %s', b.id, git_line(b)),
  }
  if a.head and b.head and a.head ~= b.head then
    table.insert(lines, string.format('# HEAD changed: committed changes %s..%s:', a.head:sub(1, 10), b.head:sub(1, 10)))
    local stat = git(log.ws.root, vim.list_extend({ 'diff', '--stat', a.head, b.head }, Workspace.git_pathspec()))
    for _, l in ipairs(util.lines(stat or '(not available)')) do
      if l ~= '' then
        table.insert(lines, '#   ' .. l)
      end
    end
  end
  if a.diff_truncated or b.diff_truncated then
    table.insert(lines, '# note: a recorded diff was truncated (experiments.max_diff_bytes)')
  end
  local da, db = a.diff or '', b.diff or ''
  if da == db then
    table.insert(lines, '# The recorded diffs are identical.')
    return lines
  end
  local d = vim.diff(da, db, { result_type = 'unified', ctxlen = 3 }) or ''
  table.insert(lines, string.format('--- #%d diff', a.id))
  table.insert(lines, string.format('+++ #%d diff', b.id))
  vim.list_extend(lines, util.lines((d:gsub('\n$', ''))))
  return lines
end

--- Compact Markdown comparison of runs (metrics, differing settings, code
--- summary, notes) for pasting into a web chat or for the agent.
---@param log Coagent.Experiments
---@param ids (integer|string)[]? default: the last compare_runs runs plus the best run
---@return string? text, string? err
function M.compare_markdown(log, ids)
  local all = log:list()
  if #all == 0 then
    return nil, 'no experiments recorded yet'
  end
  local cfg = log.config
  local runs = {}
  if ids and #ids > 0 then
    for _, id in ipairs(ids) do
      local e = log:get(id)
      if not e then
        return nil, 'unknown experiment ' .. tostring(id)
      end
      table.insert(runs, e)
    end
  else
    local n = cfg.compare_runs or 5
    runs = vim.list_slice(all, math.max(1, #all - n + 1))
    local cols = M.columns(runs, cfg)
    local best = M.bests(all, cfg)
    local primary = cfg.primary or cols[1]
    local b = primary and best[primary]
    if b and not vim.tbl_contains(vim.tbl_map(function(e)
      return e.id
    end, runs), b.id) then
      table.insert(runs, 1, log:get(b.id))
    end
  end
  local cols = M.columns(runs, cfg)
  local best = M.bests(all, cfg)
  -- settings that differ between the runs become columns; the rest is common
  local skeys, seen = {}, {}
  for _, e in ipairs(runs) do
    for _, k in ipairs(e.settings_order or {}) do
      if not seen[k] then
        seen[k] = true
        table.insert(skeys, k)
      end
    end
  end
  local differing, common = {}, {}
  for _, k in ipairs(skeys) do
    local first, same = runs[1].settings[k], true
    for _, e in ipairs(runs) do
      if e.settings[k] ~= first then
        same = false
      end
    end
    if same then
      table.insert(common, k .. '=' .. tostring(first))
    else
      table.insert(differing, k)
    end
  end
  local out = {}
  local root_name = vim.fs.basename(log.ws.root)
  table.insert(out, string.format('## Experiments: %s (%d runs)', root_name, #runs))
  local bl = M.best_line(all, cfg, cols)
  if bl then
    table.insert(out, bl .. ' (over all ' .. #all .. ' runs)')
  end
  table.insert(out, '')
  local header = { 'run', 'status', 'dur' }
  vim.list_extend(header, cols)
  vim.list_extend(header, differing)
  table.insert(header, 'code')
  table.insert(out, '| ' .. table.concat(header, ' | ') .. ' |')
  table.insert(out, '|' .. string.rep('---|', #header))
  for _, e in ipairs(runs) do
    local row = { '#' .. e.id, status_text(e), e.duration_ms and util.format_duration(e.duration_ms) or '-' }
    for _, k in ipairs(cols) do
      local v = e.metrics[k]
      local cell = M.fmt(v)
      if v ~= nil and best[k] and best[k].id == e.id then
        cell = '**' .. cell .. '**'
      end
      table.insert(row, cell)
    end
    for _, k in ipairs(differing) do
      table.insert(row, e.settings[k] ~= nil and tostring(e.settings[k]) or '-')
    end
    table.insert(row, (e.head and e.head:sub(1, 7) or '-') .. (e.diff_hash and ('+' .. e.diff_hash) or ''))
    row = vim.tbl_map(function(c)
      return (c:gsub('|', '\\|'))
    end, row)
    table.insert(out, '| ' .. table.concat(row, ' | ') .. ' |')
  end
  if #common > 0 then
    table.insert(out, '')
    table.insert(out, 'Common settings: ' .. table.concat(common, ', '))
  end
  table.insert(out, '')
  table.insert(out, 'Commands:')
  for _, e in ipairs(runs) do
    table.insert(out, string.format('- #%d `%s`', e.id, util.ellipsize(e.command, 160)))
  end
  table.insert(out, '')
  table.insert(out, 'Code (uncommitted changes vs HEAD):')
  local prev
  for _, e in ipairs(runs) do
    local desc
    if not e.head then
      desc = 'no git'
    elseif not e.diff_hash then
      desc = 'clean at ' .. e.head:sub(1, 7)
    else
      local parts = {}
      for i, f in ipairs(e.diff_stat or {}) do
        if i > 6 then
          table.insert(parts, string.format('+%d more', #e.diff_stat - 6))
          break
        end
        table.insert(parts, string.format('%s +%s -%s', f.file, tostring(f.added), tostring(f.removed)))
      end
      desc = string.format('%s + diff %s: %s', e.head:sub(1, 7), e.diff_hash, table.concat(parts, ', '))
    end
    if prev and prev.head == e.head and prev.diff_hash == e.diff_hash then
      desc = 'same code as #' .. prev.id
    end
    table.insert(out, string.format('- #%d %s', e.id, desc))
    prev = e
  end
  local notes = {}
  for _, e in ipairs(runs) do
    for _, n in ipairs(e.notes or {}) do
      table.insert(notes, string.format('- #%d: %s', e.id, n.text))
    end
  end
  if #notes > 0 then
    table.insert(out, '')
    table.insert(out, 'Notes:')
    vim.list_extend(out, notes)
  end
  return table.concat(out, '\n') .. '\n'
end

--- "val_acc=0.91 (best 0.92 #3), val_loss=0.3 (best)" for the main columns.
---@param log Coagent.Experiments
---@param e Coagent.ExperimentEntry
---@return string
function M.metrics_summary(log, e)
  local best = M.bests(log:list(), log.config)
  local cols = M.columns({ e }, log.config)
  local parts = {}
  for _, k in ipairs(cols) do
    local v = e.metrics[k]
    local b = best[k]
    local mark = ''
    if b and b.id == e.id then
      mark = ' (best)'
    elseif b then
      mark = string.format(' (best %s #%d)', M.fmt(b.value), b.id)
    end
    table.insert(parts, k .. '=' .. M.fmt(v) .. mark)
  end
  return #parts > 0 and table.concat(parts, ', ') or 'no metrics found'
end

--- One line appended to run_command results.
---@param log Coagent.Experiments
---@param e Coagent.ExperimentEntry
---@return string
function M.brief(log, e)
  return string.format('[experiment #%d recorded: %s]', e.id, M.metrics_summary(log, e))
end

------------------------------------------------------------------------------
-- Tool
------------------------------------------------------------------------------

M.tool = {
  name = 'experiments',
  kind = 'read',
  description = 'Read the local experiment log of this project (training / evaluation runs recorded with their command, '
    .. 'git state, metrics and notes). No query: a compact table of recent runs with deltas vs the previous and the best run. '
    .. 'query = a run id ("12"): details of that run (settings, changed files, output tail). '
    .. 'query = "compare" or several ids ("3 7"): a Markdown comparison. Other text: runs whose command or notes contain it.',
  schema = {
    type = 'object',
    properties = {
      query = { type = 'string', description = 'Empty, a run id, several ids, "compare", or a filter text.' },
      limit = { type = 'integer', description = 'Max runs in the table (default 10).' },
    },
  },
  title = function(args)
    return 'Experiments' .. ((args.query and args.query ~= '') and (' ' .. args.query) or '')
  end,
  prepare = function(_, ctx)
    if not ctx.experiments or not ctx.experiments:enabled() then
      return nil, 'the experiment log is disabled (experiments.enabled = false)'
    end
    return {}
  end,
  run = function(args, ctx)
    local log = ctx.experiments
    local q = vim.trim(tostring(args.query or ''))
    local ids = {}
    for w in q:gmatch('%S+') do
      local id = w:match('^[#e]?(%d+),?$')
      if not id then
        ids = nil
        break
      end
      table.insert(ids, id)
    end
    local text
    if q == 'compare' then
      local md, err = M.compare_markdown(log)
      text = md or ('No comparison: ' .. tostring(err))
    elseif ids and #ids == 1 then
      local e = log:get(ids[1])
      if not e then
        return { ok = false, output = 'Error: unknown experiment ' .. ids[1] }
      end
      text = table.concat(M.show_text(log, e, { diff = false, tail = 1500 }), '\n')
    elseif ids and #ids > 1 then
      local md, err = M.compare_markdown(log, ids)
      if not md then
        return { ok = false, output = 'Error: ' .. tostring(err) }
      end
      text = md
    else
      text = table.concat(M.table_text(log, { limit = tonumber(args.limit) or 10, filter = q ~= '' and q or nil }), '\n')
    end
    return { ok = true, output = text, summary = #log:list() .. ' runs' }
  end,
}

return M
