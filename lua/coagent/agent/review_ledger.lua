--- Structured, task/session-scoped Review Ledger & Deterministic Acceptance Gate
--- for the Independent Iterative Review Loop (`roles.final_check = 'critic_loop'`).
---
--- Guarantees:
---   * Keeps temporary review findings strictly on `task.review_state` / `session.review_state`
---     (never pollutes Project Ledger or Research Ledger) and scopes acceptance strictly
---     by `(task_id, request, workspace_root, accepted_fingerprint)`.
---   * Applies `Workspace:check()` protection across ALL tracked, untracked, deleted,
---     and Git-diff paths: protected files (`.env`, private keys, custom `protected_globs`)
---     are NEVER read into diffs, `last_reviewed_diff`, or external prompts; only a safe
---     metadata-only out-of-scope notice is emitted.
---   * Captures a complete task baseline (`git_head` + full file content/mode snapshot across
---     tracked, untracked, large, committed, and non-git files) and flags any diff omissions
---     (e.g. >64KB/binary files) so partial diffs cannot silently pass as complete reviews.
---   * Enforces cryptographic verification binding on every reproduction test:
---       `(finding_id, workspace_fingerprint, repro_sha256, command, cwd_mode, expectations_hash, status == 'passed')`.
---     Changing the script content, command, cwd_mode, expectations, or workspace code
---     immediately invalidates prior pass results!
---   * Centralizes ALL completion invariants inside `M.evaluate_acceptance_gate(state, opts)`.
local util = require('coagent.core.util')

local M = {}

local uv = vim.uv or vim.loop

M.VERSION = 3

M.STATUSES = {
  open = true,
  repairing = true,
  pending_verification = true,
  resolved = true,
  reopened = true,
  rejected = true,
  deferred = true,
}

M.ACTIVE_STATUSES = {
  open = true,
  repairing = true,
  pending_verification = true,
  reopened = true,
}

M.SEVERITIES = { P0 = 0, P1 = 1, P2 = 2, P3 = 3 }

M.PHASES = {
  IMPLEMENT = 'IMPLEMENT',
  VERIFY = 'VERIFY',
  REVIEW = 'REVIEW',
  ASSESS = 'ASSESS',
  REPAIR = 'REPAIR',
  ACCEPT = 'ACCEPT',
  STOPPED = 'STOPPED',
  NEED_USER = 'NEED_USER',
  FAILED = 'FAILED',
}

local SKIP_DIRS = {
  ['.git'] = true,
  ['.coagent'] = true,
  ['node_modules'] = true,
  ['.venv'] = true,
  ['__pycache__'] = true,
}

local function norm_str(v, max_len)
  if type(v) ~= 'string' then
    return ''
  end
  local s = vim.trim(v:gsub('\r', ''))
  if max_len and #s > max_len then
    s = util.clip(s, max_len)
  end
  return s
end

local function norm_severity(v)
  local s = tostring(v or 'P1'):upper()
  if M.SEVERITIES[s] ~= nil then
    return s
  end
  if s:find('CRIT', 1, true) or s:find('HIGH', 1, true) or s == '0' then
    return 'P0'
  elseif s:find('MED', 1, true) or s == '1' then
    return 'P1'
  elseif s:find('LOW', 1, true) or s == '2' then
    return 'P2'
  end
  return 'P1'
end

local function norm_path(p)
  if type(p) ~= 'string' then
    return nil
  end
  local s = vim.trim(p):gsub('^%./', '')
  return s ~= '' and s or nil
end

local function tokenize(s)
  local set, count = {}, 0
  for w in tostring(s or ''):lower():gmatch('[%w_]+') do
    if #w >= 3 and not set[w] then
      set[w] = true
      count = count + 1
    end
  end
  return set, count
end

local function jaccard(a, b)
  local sa, ca = tokenize(a)
  local sb, cb = tokenize(b)
  if ca == 0 or cb == 0 then
    return 0
  end
  local inter = 0
  for k in pairs(sa) do
    if sb[k] then
      inter = inter + 1
    end
  end
  local union = ca + cb - inter
  return union > 0 and (inter / union) or 0
end

--- Deterministic hash of a reproduction test's expected verification criteria.
---@param rt table?
---@return string
function M.expectations_hash(rt)
  rt = type(rt) == 'table' and rt or {}
  local want_exit = tonumber(rt.expect_exit)
  if want_exit == nil then
    want_exit = 0
  end
  local payload = table.concat({
    'exit=' .. tostring(want_exit),
    'contains=' .. tostring(rt.expect_stdout_contains or ''),
    'not_contains=' .. tostring(rt.expect_stdout_not_contains or ''),
  }, '\0')
  return util.sha256(payload)
end

--- Normalize a reproduction command for consistent matching (replacing any resolved
--- scratch dir path back to `$CRITIC_SCRATCH_DIR` so restored sessions match cleanly).
---@param cmd string?
---@param scratch_dir string?
---@return string
function M.normalize_repro_command(cmd, scratch_dir)
  local s = vim.trim(tostring(cmd or ''))
  if type(scratch_dir) == 'string' and scratch_dir ~= '' and s ~= '' then
    local esc = scratch_dir:gsub('([%^%$%(%)%%%.%[%]%*%+%-%?])', '%%%1')
    s = s:gsub(esc, '$CRITIC_SCRATCH_DIR')
  end
  return s
end

--- Resolve a `Workspace` instance for `Workspace:check()` protection checks.
---@param ctrl table?
---@param root string?
---@return Coagent.Workspace?
local function resolve_ws(ctrl, root)
  if ctrl and ctrl.ws and type(ctrl.ws.check) == 'function' then
    return ctrl.ws
  end
  if type(root) == 'string' and root ~= '' and vim.fn.isdirectory(root) == 1 then
    local ok, Workspace = pcall(require, 'coagent.tools.workspace')
    if ok and Workspace and Workspace.new then
      local pglobs = ctrl and ctrl.config and ctrl.config.auto and ctrl.config.auto.protected_globs or nil
      return Workspace.new(root, { protected_globs = pglobs })
    end
  end
  return nil
end

---@param ws Coagent.Workspace?
---@param rel string?
---@return boolean
local function is_protected_path(ws, rel)
  if not (ws and type(rel) == 'string' and rel ~= '') then
    return false
  end
  local ok, info = pcall(ws.check, ws, rel)
  if not ok or type(info) ~= 'table' then
    -- P0-1: Fail closed if Workspace:check() errors!
    return true
  end
  return (info.protected ~= nil and info.protected ~= false) or info.symlink_escape == true or info.inside == false
end

--- Compute a deterministic content SHA-256 hash for ANY non-protected regular file
--- (including large files > 1MB via streaming 1MB chunks, never relying on mtime).
---@param abs string
---@param size integer
---@return string hash
local function hash_file_deterministic(abs, size)
  if size <= 1024 * 1024 then
    local body = util.read_file(abs)
    return util.sha256(body or '')
  end
  local fd = uv.fs_open(abs, 'r', 0)
  if not fd then
    return 'unreadable:' .. tostring(size)
  end
  local chunk_hashes = {}
  local offset = 0
  local chunk_size = 1024 * 1024
  while offset < size do
    local data = uv.fs_read(fd, math.min(chunk_size, size - offset), offset)
    if not data or #data == 0 then
      break
    end
    table.insert(chunk_hashes, util.sha256(data))
    offset = offset + #data
  end
  pcall(uv.fs_close, fd)
  return 'chunked:' .. tostring(size) .. ':' .. util.sha256(table.concat(chunk_hashes, ':'))
end

--- Walk all files under `root` when not in a git repository.
---@param root string
---@return string[]
local function walk_files_nongit(root)
  local out = {}
  local function walk(dir, prefix)
    local sc = uv.fs_scandir(dir)
    if not sc then
      return
    end
    while true do
      local name, typ = uv.fs_scandir_next(sc)
      if not name then
        break
      end
      if not SKIP_DIRS[name] then
        local rel = prefix ~= '' and (prefix .. '/' .. name) or name
        local abs = dir .. '/' .. name
        if typ == 'directory' then
          walk(abs, rel)
        elseif typ == 'file' or typ == 'link' then
          table.insert(out, rel)
        else
          local st = uv.fs_lstat(abs)
          if st and st.type == 'directory' then
            walk(abs, rel)
          elseif st and (st.type == 'file' or st.type == 'link') then
            table.insert(out, rel)
          end
        end
      end
    end
  end
  walk(root, '')
  table.sort(out)
  return out
end

--- List ALL tracked and non-ignored untracked workspace files (NO 200-file cap),
--- excluding `.git/` and `.coagent/`. Falls back to direct directory walk outside git.
---@param root string
---@return string[] files, boolean is_git
local function list_all_workspace_files(root)
  local is_git_res = vim.system({ 'git', '-C', root, 'rev-parse', '--is-inside-work-tree' }, { text = true }):wait(3000)
  if is_git_res and is_git_res.code == 0 and vim.trim(is_git_res.stdout or '') == 'true' then
    local seen, out = {}, {}
    local function add_nul(raw)
      if type(raw) ~= 'string' or raw == '' then
        return
      end
      for _, rel in ipairs(vim.split(raw, '\0', { plain = true, trimempty = true })) do
        if rel ~= '.coagent' and not vim.startswith(rel, '.coagent/') and not seen[rel] then
          seen[rel] = true
          table.insert(out, rel)
        end
      end
    end
    local r1 = vim.system({ 'git', '-C', root, '--no-pager', 'ls-files', '-z', '--', '.', ':(exclude).coagent' }, { text = false }):wait(5000)
    if r1 and r1.code == 0 then
      add_nul(r1.stdout)
    end
    local r2 = vim.system({ 'git', '-C', root, '--no-pager', 'ls-files', '--others', '--exclude-standard', '-z', '--', '.', ':(exclude).coagent' }, { text = false }):wait(5000)
    if r2 and r2.code == 0 then
      add_nul(r2.stdout)
    end
    table.sort(out)
    return out, true
  end
  return walk_files_nongit(root), false
end

--- Capture exact snapshot of ALL workspace files (tracked + untracked, content SHA-256 + mode bits).
--- For protected files (`Workspace:check(rel).protected`), NEVER reads contents; records
--- safe metadata only (`protected = true`, `size`, `mode`, `mtime`).
---@param root string
---@param ws Coagent.Workspace?
---@return table<string, {sha256:string, mode:integer, size:integer, type:string, protected:boolean?}> files, boolean is_git
function M.capture_workspace_files(root, ws)
  local files = {}
  if type(root) ~= 'string' or root == '' or vim.fn.isdirectory(root) ~= 1 then
    return files, false
  end
  local paths, is_git = list_all_workspace_files(root)
  for _, rel in ipairs(paths) do
    local abs = root .. '/' .. rel
    local lst = uv.fs_lstat(abs)
    if lst then
      local prot = is_protected_path(ws, rel)
      if prot then
        local mt = lst.mtime or {}
        files[rel] = {
          type = lst.type,
          mode = (lst.mode or 0) % 512,
          size = lst.size or 0,
          protected = true,
          sha256 = string.format('protected:%d:%d.%d', lst.size or 0, mt.sec or 0, mt.nsec or 0),
        }
      elseif lst.type == 'file' then
        files[rel] = {
          type = 'file',
          mode = (lst.mode or 0) % 512,
          size = lst.size or 0,
          sha256 = hash_file_deterministic(abs, lst.size or 0),
        }
      elseif lst.type == 'link' then
        local target = uv.fs_readlink(abs) or ''
        files[rel] = {
          type = 'link',
          mode = (lst.mode or 0) % 512,
          size = #target,
          sha256 = 'link:' .. util.sha256(target),
        }
      end
    end
  end
  return files, is_git
end

--- Hash a captured file-map deterministically.
---@param files table<string, table>
---@param git_head string?
---@return string
local function hash_workspace_snapshot(files, git_head)
  local keys = {}
  for rel in pairs(files or {}) do
    table.insert(keys, rel)
  end
  table.sort(keys)
  local parts = {}
  if git_head and git_head ~= '' then
    table.insert(parts, 'GIT_HEAD:' .. git_head)
  end
  for _, rel in ipairs(keys) do
    local f = files[rel]
    table.insert(parts, string.format('%s|%s|%04o|%d|%s', rel, tostring(f.type or 'file'), tonumber(f.mode) or 0, tonumber(f.size) or 0, tostring(f.sha256 or '')))
  end
  return util.sha256(table.concat(parts, '\n'))
end

--- Capture the real workspace baseline at task start (`git_head` + complete file snapshot).
---@param ctrl Coagent.Controller
---@return table baseline
function M.capture_baseline(ctrl)
  local root = ctrl and ctrl.ws and ctrl.ws.root or nil
  local ws = resolve_ws(ctrl, root)
  local files, is_git = M.capture_workspace_files(root, ws)
  local git_head = nil
  if is_git and root then
    local hr = vim.system({ 'git', '-C', root, 'rev-parse', 'HEAD' }, { text = true }):wait(3000)
    if hr and hr.code == 0 then
      git_head = vim.trim(hr.stdout or '')
    end
  end
  return {
    workspace_root = root,
    is_git = is_git,
    git_head = git_head,
    files = files,
    fingerprint = hash_workspace_snapshot(files, git_head),
    captured_at = os.time(),
  }
end

local function protected_placeholder_block(rel, kind)
  return table.concat({
    'diff --git a/' .. rel .. ' b/' .. rel,
    string.format('(protected file [%s] omitted from review diff — out of review scope; contents withheld per workspace protection policy)', tostring(kind or 'changed')),
  }, '\n')
end

--- Parse Git `--name-status -z` NUL-delimited machine output into `{status, old_path, path}[]`
--- (handles UTF-8/Japanese filenames, spaces, quotes, and renames/copies `R...`/`C...` with zero regex heuristics).
---@param raw string?
---@return table[]
local function parse_git_name_status_z(raw)
  local entries = {}
  if type(raw) ~= 'string' or raw == '' then
    return entries
  end
  local tokens = vim.split(raw, '\0', { plain = true })
  local i = 1
  while i <= #tokens do
    local st = tokens[i]
    if st == '' then
      break
    end
    local code = st:sub(1, 1)
    if code == 'R' or code == 'C' then
      local old_p = tokens[i + 1]
      local new_p = tokens[i + 2]
      if old_p and new_p then
        table.insert(entries, { status = st, old_path = old_p, path = new_p })
      end
      i = i + 3
    else
      local p = tokens[i + 1]
      if p then
        table.insert(entries, { status = st, path = p })
      end
      i = i + 2
    end
  end
  return entries
end

--- Parse Git `--numstat -z` output to detect binary files reliably (handles UTF-8/quoted names and renames).
---@param raw string?
---@return table<string, boolean>
local function parse_git_numstat_binary_z(raw)
  local bins = {}
  if type(raw) ~= 'string' or raw == '' then
    return bins
  end
  local tokens = vim.split(raw, '\0', { plain = true })
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if tok == '' then
      break
    end
    local a, d, rest = tok:match('^([^\t]+)\t([^\t]+)\t(.*)$')
    if a and d then
      local path = rest
      if rest == '' then
        -- Rename format in `numstat -z`: `a\td\t\0old\0new\0`
        path = tokens[i + 2]
        i = i + 3
      else
        i = i + 1
      end
      if (a == '-' or d == '-') and type(path) == 'string' and path ~= '' then
        bins[path] = true
      end
    else
      i = i + 1
    end
  end
  return bins
end

--- Allowlist-first Git diff: enumerates changed paths via NUL-delimited `--name-status -z`,
--- checks EVERY path (including both sides of renames/copies) via fail-closed `Workspace:check()`,
--- and invokes `git --literal-pathspecs diff` ONLY on explicitly allowed non-protected paths
--- (preventing glob/magic wildcard expansion such as `.e*` matching `.env`)!
--- Explicitly separates `fetched_files` from `failed_files` whenever any git chunk errors or times out.
---@param root string
---@param ws Coagent.Workspace?
---@param diff_args string[] e.g. `{ 'HEAD' }` or `{ '--staged' }` or `{}`
---@param path_filter string? optional single relative path
---@return {ok:boolean, partial:boolean?, diff:string, allowed_files:string[], fetched_files:string[], failed_files:string[], protected_files:string[], binary_files:table<string,boolean>, err:string?}
function M.safe_git_diff(root, ws, diff_args, path_filter)
  local base_cmd = { 'git', '-C', root, '--literal-pathspecs', '-c', 'core.quotepath=false', '--no-pager', 'diff' }
  local ns_cmd = vim.deepcopy(base_cmd)
  table.insert(ns_cmd, '--name-status')
  table.insert(ns_cmd, '-z')
  vim.list_extend(ns_cmd, diff_args or {})
  table.insert(ns_cmd, '--')
  if type(path_filter) == 'string' and path_filter ~= '' then
    table.insert(ns_cmd, path_filter)
  else
    table.insert(ns_cmd, '.')
  end
  local ns_res = vim.system(ns_cmd, { text = false }):wait(5000)
  if not ns_res or ns_res.code ~= 0 then
    return {
      ok = false,
      diff = '',
      allowed_files = {},
      fetched_files = {},
      failed_files = {},
      protected_files = {},
      binary_files = {},
      err = ns_res and (ns_res.stderr ~= '' and ns_res.stderr or ('exit ' .. tostring(ns_res.code))) or 'git diff --name-status timed out or failed',
    }
  end

  local entries = parse_git_name_status_z(ns_res.stdout)
  local allowed_list, allowed_seen = {}, {}
  local protected_list, protected_seen = {}, {}
  local all_entry_paths = {}

  for _, e in ipairs(entries) do
    local p = e.path
    local old_p = e.old_path
    if p and p ~= '' then
      table.insert(all_entry_paths, p)
    end
    if old_p and old_p ~= '' then
      table.insert(all_entry_paths, old_p)
    end
    local is_coagent = (p == '.coagent' or vim.startswith(p, '.coagent/'))
      or (old_p and (old_p == '.coagent' or vim.startswith(old_p, '.coagent/')))
    if not is_coagent then
      local prot = is_protected_path(ws, p) or (old_p and is_protected_path(ws, old_p))
      if prot then
        if not protected_seen[p] then
          protected_seen[p] = true
          table.insert(protected_list, p)
        end
        if old_p and not protected_seen[old_p] then
          protected_seen[old_p] = true
          table.insert(protected_list, old_p)
        end
      else
        if not allowed_seen[p] then
          allowed_seen[p] = true
          table.insert(allowed_list, p)
        end
      end
    end
  end
  table.sort(allowed_list)
  table.sort(protected_list)

  -- P0-1: Guard against file <-> directory pathspec prefix collisions!
  -- Even with `--literal-pathspecs`, Git expands a pathspec `foo` to match `foo/*`
  -- whenever `foo` is (or was) a directory. Exclude any path that is currently a
  -- directory on disk OR is a prefix ancestor of ANY changed/protected path!
  local function has_prefix_collision(p)
    if type(p) ~= 'string' or p == '' then
      return false
    end
    if vim.fn.isdirectory(root .. '/' .. p) == 1 then
      return true
    end
    local pref = p .. '/'
    for _, prot_p in ipairs(protected_list) do
      if vim.startswith(prot_p, pref) then
        return true
      end
    end
    for _, any_p in ipairs(all_entry_paths) do
      if vim.startswith(any_p, pref) then
        return true
      end
    end
    return false
  end

  local diff_pathspecs, ps_seen = {}, {}
  local fetched_set, failed_set = {}, {}
  local chunk_errs = {}
  local function add_ps(p)
    if p and p ~= '' and not ps_seen[p] then
      ps_seen[p] = true
      table.insert(diff_pathspecs, p)
    end
  end

  for _, e in ipairs(entries) do
    local p = e.path
    local old_p = e.old_path
    if allowed_seen[p] then
      if has_prefix_collision(p) or (old_p and has_prefix_collision(old_p)) then
        failed_set[p] = true
        table.insert(chunk_errs, 'pathspec_prefix_collision: ' .. tostring(p) .. ' overlaps a directory/child path (omitted for safety)')
      else
        add_ps(p)
        if old_p then
          add_ps(old_p)
        end
      end
    end
  end

  local out_blocks = {}
  local binary_files = {}
  -- Invoke `git --literal-pathspecs diff` ONLY on verified, collision-free allowlisted pathspecs
  local chunk_sz = 100
  for i = 1, #diff_pathspecs, chunk_sz do
    local chunk = {}
    for j = i, math.min(#diff_pathspecs, i + chunk_sz - 1) do
      table.insert(chunk, diff_pathspecs[j])
    end

    -- Defense-in-depth pre-diff verification: confirm Git's expansion of `chunk`
    -- yields ONLY strictly allowed non-protected paths BEFORE calling `git diff --no-color`!
    local chk_cmd = vim.deepcopy(base_cmd)
    vim.list_extend(chk_cmd, { '--name-status', '-z' })
    vim.list_extend(chk_cmd, diff_args or {})
    table.insert(chk_cmd, '--')
    vim.list_extend(chk_cmd, chunk)
    local chk_res = vim.system(chk_cmd, { text = false }):wait(5000)
    local chk_ok = (chk_res ~= nil and chk_res.code == 0)
    local unexpected_path = nil
    if chk_ok then
      for _, ce in ipairs(parse_git_name_status_z(chk_res.stdout)) do
        if (ce.path and (is_protected_path(ws, ce.path) or not allowed_seen[ce.path]))
          or (ce.old_path and is_protected_path(ws, ce.old_path))
        then
          unexpected_path = ce.path or ce.old_path
          break
        end
      end
    end

    if not chk_ok or unexpected_path then
      local err_detail = unexpected_path
          and ('pathspec expansion matched unexpected/protected path: ' .. tostring(unexpected_path))
        or ('git diff chunk verification failed: ' .. tostring(chk_res and (chk_res.stderr ~= '' and chk_res.stderr or ('exit ' .. tostring(chk_res.code))) or 'timeout'))
      table.insert(chunk_errs, err_detail)
      for _, p in ipairs(chunk) do
        if allowed_seen[p] then
          failed_set[p] = true
        end
      end
    else
      local d_cmd = vim.deepcopy(base_cmd)
      vim.list_extend(d_cmd, { '--no-color', '--no-ext-diff' })
      vim.list_extend(d_cmd, diff_args or {})
      table.insert(d_cmd, '--')
      vim.list_extend(d_cmd, chunk)
      local d_res = vim.system(d_cmd, { text = true }):wait(5000)
      local d_ok = (d_res ~= nil and d_res.code == 0)

      local num_cmd = vim.deepcopy(base_cmd)
      vim.list_extend(num_cmd, { '--numstat', '-z' })
      vim.list_extend(num_cmd, diff_args or {})
      table.insert(num_cmd, '--')
      vim.list_extend(num_cmd, chunk)
      local num_res = vim.system(num_cmd, { text = false }):wait(5000)
      local num_ok = (num_res ~= nil and num_res.code == 0)

      if d_ok and num_ok then
        if (d_res.stdout or '') ~= '' then
          table.insert(out_blocks, d_res.stdout)
        end
        for bf in pairs(parse_git_numstat_binary_z(num_res.stdout)) do
          binary_files[bf] = true
        end
        for _, p in ipairs(chunk) do
          if allowed_seen[p] then
            fetched_set[p] = true
          end
        end
      else
        local err_detail = not d_ok
            and ('git diff chunk failed: ' .. tostring(d_res and (d_res.stderr ~= '' and d_res.stderr or ('exit ' .. tostring(d_res.code))) or 'timeout'))
          or ('git diff --numstat chunk failed: ' .. tostring(num_res and (num_res.stderr ~= '' and num_res.stderr or ('exit ' .. tostring(num_res.code))) or 'timeout'))
        table.insert(chunk_errs, err_detail)
        for _, p in ipairs(chunk) do
          if allowed_seen[p] then
            failed_set[p] = true
          end
        end
      end
    end
  end

  local fetched_files, failed_files = {}, {}
  for _, p in ipairs(allowed_list) do
    if failed_set[p] then
      table.insert(failed_files, p)
    elseif fetched_set[p] then
      table.insert(fetched_files, p)
    end
  end

  for _, prot_rel in ipairs(protected_list) do
    table.insert(out_blocks, protected_placeholder_block(prot_rel, 'git'))
  end

  local has_failures = #failed_files > 0 or #chunk_errs > 0
  return {
    ok = not has_failures,
    partial = has_failures and (#fetched_files > 0) or false,
    diff = table.concat(out_blocks, '\n'),
    allowed_files = allowed_list,
    fetched_files = fetched_files,
    failed_files = failed_files,
    protected_files = protected_list,
    binary_files = binary_files,
    err = has_failures and table.concat(chunk_errs, '; ') or nil,
  }
end

--- Build a compact synthetic unified diff block for an added/modified/deleted/chmod file.
--- NEVER reads protected files! Reports `content_omitted = true` when large/binary file
--- contents were replaced with a summary placeholder.
---@param root string
---@param ws Coagent.Workspace?
---@param rel string
---@param kind 'added'|'modified'|'deleted'|'mode'
---@param prev table?
---@param cur table?
---@return string block, boolean content_omitted, boolean was_protected
local function synthetic_diff_block(root, ws, rel, kind, prev, cur)
  if is_protected_path(ws, rel) or (cur and cur.protected) or (prev and prev.protected) then
    return protected_placeholder_block(rel, kind), false, true
  end
  local lines = { 'diff --git a/' .. rel .. ' b/' .. rel }
  local omitted = false
  if kind == 'added' then
    table.insert(lines, string.format('new file mode %04o', cur and cur.mode or 0))
    table.insert(lines, '--- /dev/null')
    table.insert(lines, '+++ b/' .. rel)
    local abs = root .. '/' .. rel
    if cur and cur.type == 'file' and (cur.size or 0) <= 64 * 1024 then
      local body = util.read_file(abs) or ''
      if body:find('\0', 1, true) then
        omitted = true
        table.insert(lines, string.format('+(binary file omitted: %d bytes, sha256=%s)', cur.size or 0, tostring(cur.sha256 or '')))
      else
        local blines = vim.split(body, '\n', { plain = true })
        table.insert(lines, string.format('@@ -0,0 +1,%d @@', #blines))
        for _, l in ipairs(blines) do
          table.insert(lines, '+' .. l)
        end
      end
    else
      omitted = true
      table.insert(lines, string.format('+(binary or large file omitted: %d bytes, sha256=%s)', cur and cur.size or 0, tostring(cur and cur.sha256 or '')))
    end
  elseif kind == 'deleted' then
    table.insert(lines, string.format('deleted file mode %04o', prev and prev.mode or 0))
    table.insert(lines, '--- a/' .. rel)
    table.insert(lines, '+++ /dev/null')
  elseif kind == 'mode' then
    table.insert(lines, string.format('old mode %04o', prev and prev.mode or 0))
    table.insert(lines, string.format('new mode %04o', cur and cur.mode or 0))
  else
    if prev and cur and prev.mode ~= cur.mode then
      table.insert(lines, string.format('old mode %04o', prev.mode or 0))
      table.insert(lines, string.format('new mode %04o', cur.mode or 0))
    end
    table.insert(lines, '--- a/' .. rel)
    table.insert(lines, '+++ b/' .. rel)
    local abs = root .. '/' .. rel
    if cur and cur.type == 'file' and (cur.size or 0) <= 64 * 1024 then
      local body = util.read_file(abs) or ''
      if body:find('\0', 1, true) then
        omitted = true
        table.insert(lines, string.format('+(binary file omitted: %d bytes, sha256=%s)', cur.size or 0, tostring(cur.sha256 or '')))
      else
        local blines = vim.split(body, '\n', { plain = true })
        table.insert(lines, string.format('@@ +1,%d @@', #blines))
        for _, l in ipairs(blines) do
          table.insert(lines, '+' .. l)
        end
      end
    else
      omitted = true
      table.insert(lines, string.format('+(large/non-regular file omitted: %d bytes, sha256=%s)', cur and cur.size or 0, tostring(cur and cur.sha256 or '')))
    end
  end
  return table.concat(lines, '\n'), omitted, false
end

--- Count lines of a non-protected text file for partial-read coverage validation.
---@param root string
---@param rel string
---@param info table?
---@return integer?
local function count_file_lines(root, rel, info)
  if not info or info.protected or info.type ~= 'file' then
    return nil
  end
  local abs = root .. '/' .. rel
  local body = (info.size or 0) <= 2 * 1024 * 1024 and util.read_file(abs) or nil
  if not body or body:find('\0', 1, true) then
    return nil
  end
  local lines = vim.split(body, '\n', { plain = true })
  if lines[#lines] == '' then
    table.remove(lines)
  end
  return #lines
end

--- Compute deterministic workspace fingerprint, protected-filtered full diff since `baseline`
--- (covering tracked, committed, untracked, deleted, non-git, and permission-only `0600 -> 0644`
--- changes), sorted list of non-protected changed files, and rich metadata (`protected_files`,
--- `omitted_diff_files`, `file_lines`).
---@param ctrl Coagent.Controller
---@param baseline table?
---@return string fingerprint, string diff_text, string[] changed_files, table meta
function M.compute_changes(ctrl, baseline)
  local root = ctrl and ctrl.ws and ctrl.ws.root or nil
  local ws = resolve_ws(ctrl, root)
  local cur_files, is_git = M.capture_workspace_files(root, ws)
  local cur_head = nil
  if is_git and root then
    local hr = vim.system({ 'git', '-C', root, 'rev-parse', 'HEAD' }, { text = true }):wait(3000)
    if hr and hr.code == 0 then
      cur_head = vim.trim(hr.stdout or '')
    end
  end

  local diff_blocks = {}
  local diff_has_file = {}
  local changed_set = {}
  local protected_set = {}
  local omitted_set = {}

  -- 1. Allowlist-first literal-pathspec Git diff against the ACTUAL task baseline commit.
  --    Any failed/timed-out git diff or numstat chunk is explicitly flagged in `omitted_set`
  --    so unretrieved diffs NEVER silently pass as reviewed (P1-1)!
  local git_diff_err = nil
  if is_git and root then
    local base_ref = (baseline and baseline.git_head and baseline.git_head ~= '') and baseline.git_head or 'HEAD'
    local gd = M.safe_git_diff(root, ws, { base_ref })
    if gd.diff and gd.diff ~= '' then
      table.insert(diff_blocks, gd.diff)
    end
    for _, f in ipairs(gd.fetched_files or {}) do
      diff_has_file[f] = true
      changed_set[f] = true
    end
    for _, f in ipairs(gd.failed_files or {}) do
      diff_has_file[f] = true
      changed_set[f] = true
      omitted_set[f] = 'git_diff_failed'
    end
    for _, f in ipairs(gd.protected_files or {}) do
      diff_has_file[f] = true
      protected_set[f] = true
    end
    for f in pairs(gd.binary_files or {}) do
      omitted_set[f] = 'binary_omitted'
    end
    if not gd.ok then
      git_diff_err = tostring(gd.err or 'git diff failed')
      if #(gd.failed_files or {}) == 0 then
        -- Entire git diff failed before listing files!
        omitted_set['(git_diff)'] = 'git_diff_failed: ' .. git_diff_err
      end
    end
  end

  -- 2. Compare current snapshot vs baseline snapshot for ALL files (untracked, chmod, non-git, large)
  local base_files = baseline and baseline.files or nil
  if root and type(base_files) == 'table' then
    local all_paths = {}
    local seen = {}
    for p in pairs(cur_files) do
      seen[p] = true
      table.insert(all_paths, p)
    end
    for p in pairs(base_files) do
      if not seen[p] then
        table.insert(all_paths, p)
      end
    end
    table.sort(all_paths)
    for _, rel in ipairs(all_paths) do
      local prev = base_files[rel]
      local cur = cur_files[rel]
      if cur and not prev then
        local blk, omitted, prot = synthetic_diff_block(root, ws, rel, 'added', nil, cur)
        if prot then
          protected_set[rel] = true
        else
          changed_set[rel] = true
        end
        if omitted then
          omitted_set[rel] = 'large_or_binary_omitted'
        end
        if not diff_has_file[rel] then
          table.insert(diff_blocks, blk)
          diff_has_file[rel] = true
        end
      elseif prev and not cur then
        local blk, _, prot = synthetic_diff_block(root, ws, rel, 'deleted', prev, nil)
        if prot then
          protected_set[rel] = true
        else
          changed_set[rel] = true
        end
        if not diff_has_file[rel] then
          table.insert(diff_blocks, blk)
          diff_has_file[rel] = true
        end
      elseif prev and cur then
        local content_changed = (prev.sha256 ~= cur.sha256) or (prev.type ~= cur.type)
        local mode_changed = (prev.mode ~= cur.mode)
        if content_changed or mode_changed then
          if is_protected_path(ws, rel) or cur.protected or prev.protected then
            protected_set[rel] = true
            if not diff_has_file[rel] then
              table.insert(diff_blocks, protected_placeholder_block(rel, content_changed and 'modified' or 'mode'))
              diff_has_file[rel] = true
            end
          else
            changed_set[rel] = true
            if not diff_has_file[rel] then
              local blk, omitted = synthetic_diff_block(root, ws, rel, content_changed and 'modified' or 'mode', prev, cur)
              if omitted then
                omitted_set[rel] = 'large_or_binary_omitted'
              end
              table.insert(diff_blocks, blk)
              diff_has_file[rel] = true
            elseif mode_changed then
              local blk = synthetic_diff_block(root, ws, rel, 'mode', prev, cur)
              table.insert(diff_blocks, blk)
            end
          end
        end
      end
    end
  elseif is_git and root then
    -- No baseline provided: still include non-protected untracked files in diff!
    local u_res = vim.system({ 'git', '-C', root, '--no-pager', 'ls-files', '--others', '--exclude-standard', '-z', '--', '.', ':(exclude).coagent' }, { text = false }):wait(5000)
    if u_res and u_res.code == 0 and (u_res.stdout or '') ~= '' then
      local ufiles = vim.split(u_res.stdout, '\0', { plain = true, trimempty = true })
      table.sort(ufiles)
      for _, rel in ipairs(ufiles) do
        if rel ~= '.coagent' and not vim.startswith(rel, '.coagent/') and cur_files[rel] then
          local blk, omitted, prot = synthetic_diff_block(root, ws, rel, 'added', nil, cur_files[rel])
          if prot then
            protected_set[rel] = true
          else
            changed_set[rel] = true
          end
          if omitted then
            omitted_set[rel] = 'large_or_binary_omitted'
          end
          if not diff_has_file[rel] then
            table.insert(diff_blocks, blk)
            diff_has_file[rel] = true
          end
        end
      end
    end
  end

  local changed_files, protected_files, omitted_diff_files = {}, {}, {}
  local file_lines = {}
  for f in pairs(changed_set) do
    table.insert(changed_files, f)
    if root and cur_files[f] then
      file_lines[f] = count_file_lines(root, f, cur_files[f])
    end
  end
  for f in pairs(protected_set) do
    table.insert(protected_files, f)
  end
  for f, reason in pairs(omitted_set) do
    if not protected_set[f] then
      table.insert(omitted_diff_files, { path = f, reason = reason })
    end
  end
  table.sort(changed_files)
  table.sort(protected_files)
  table.sort(omitted_diff_files, function(a, b) return a.path < b.path end)

  local fp = hash_workspace_snapshot(cur_files, cur_head)
  local diff_text = table.concat(diff_blocks, '\n')
  if diff_text == '' and ctrl and ctrl.session and ctrl.session.changes and ctrl.session.changes.list then
    -- Fallback for non-git session changes: check EVERY path via Workspace:check() before reading diff!
    local sblocks = {}
    for _, ch in ipairs(ctrl.session.changes:list()) do
      if ch.status ~= 'unchanged' and ch.rel then
        if is_protected_path(ws, ch.rel) then
          table.insert(sblocks, protected_placeholder_block(ch.rel, ch.status))
        else
          local d = ctrl.session.changes:diff(ch.abs)
          if d and d ~= '' then
            table.insert(sblocks, d)
          end
        end
      end
    end
    diff_text = table.concat(sblocks, '\n')
  end
  return fp, diff_text, changed_files, {
    protected_files = protected_files,
    omitted_diff_files = omitted_diff_files,
    file_lines = file_lines,
    git_diff_err = git_diff_err,
  }
end

--- Backward-compatible wrapper returning `(fingerprint, diff_text, changed_files, meta)`.
---@param ctrl Coagent.Controller
---@param baseline table?
---@return string fingerprint, string diff_text, string[] changed_files, table meta
function M.compute_fingerprint(ctrl, baseline)
  return M.compute_changes(ctrl, baseline)
end

--- Create a fresh Review Ledger state for a task or post-integration graph run.
---@param opts table?
---@return table state
function M.new(opts)
  opts = opts or {}
  local blocking = {}
  for _, sev in ipairs(opts.blocking_severities or { 'P0', 'P1' }) do
    blocking[norm_severity(sev)] = true
  end
  return {
    version = M.VERSION,
    task_id = opts.task_id or tostring(uv.hrtime()),
    workspace_root = opts.workspace_root,
    request = norm_str(opts.request or '', 8000),
    phase = M.PHASES.IMPLEMENT,
    status = 'running',
    readonly_violated = false,
    repro_tampered = false,
    round = 0,
    max_rounds = math.max(1, tonumber(opts.max_rounds) or 5),
    max_no_progress = math.max(1, tonumber(opts.max_no_progress) or 2),
    max_same_failure = math.max(1, tonumber(opts.max_same_failure) or 2),
    final_full_review = opts.final_full_review ~= false,
    independent_verification = opts.independent_verification ~= false,
    verification_mode = nil, -- 'independently_verified' | 'review_only' (set on ACCEPT)
    blocking_severities = blocking,
    builder_runtime = opts.builder_runtime or 'native',
    builder_model = opts.builder_model,
    critic_runtime = opts.critic_runtime or 'native',
    critic_model = opts.critic_model,
    baseline_fingerprint = opts.baseline_fingerprint,
    baseline_snapshot = opts.baseline_snapshot,
    last_reviewed_fingerprint = nil,
    last_reviewed_diff = nil,
    accepted_fingerprint = nil,
    final_full_reviewed_fingerprint = nil,
    no_progress_streak = 0,
    same_failure_streak = 0,
    last_open_sig = nil,
    next_finding_num = 1,
    findings = {},
    round_history = {},
    activity = 'Implementing initial solution',
    stop_reason = nil,
    timeline_item_id = nil,
    usage = { requests = 0, tokens = 0 },
    created_at = os.time(),
    updated_at = os.time(),
  }
end

---@param state table
---@param sev string
---@return boolean
function M.is_blocking_severity(state, sev)
  local map = state and state.blocking_severities or { P0 = true, P1 = true }
  return map[norm_severity(sev)] == true
end

--- Cryptographically verify that a finding's required reproduction test PASSED against
--- the EXACT current `(finding_id, workspace_fingerprint, repro_sha256, command, cwd_mode,
--- expectations_hash)` tuple! Any edit to the script, command, cwd_mode, expectations,
--- or workspace code invalidates the verification immediately.
---@param f table
---@param cur_fp string?
---@param scratch_dir string?
---@return boolean ok, string? why_not
function M.finding_repro_verified(f, cur_fp, scratch_dir)
  local rt = type(f) == 'table' and type(f.reproduction_test) == 'table' and f.reproduction_test or nil
  if not rt or type(rt.command) ~= 'string' or vim.trim(rt.command) == '' then
    return true, nil
  end
  local v = type(f.verification) == 'table' and f.verification or nil
  if not v then
    return false, 'reproduction test was never executed'
  end
  if v.finding_id ~= nil and f.id ~= nil and v.finding_id ~= f.id then
    return false, 'verification finding_id mismatch'
  end
  if v.status ~= 'passed' then
    return false, 'reproduction test status is ' .. tostring(v.status or 'failed') .. (v.detail and (' (' .. tostring(v.detail) .. ')') or '')
  end
  local v_fp = v.workspace_fingerprint or v.fingerprint
  if cur_fp and v_fp ~= cur_fp then
    v.status = 'stale'
    return false, 'reproduction test verification is stale (workspace changed since test ran)'
  end
  -- Command binding check (e.g. changing `true` -> `false` invalidates!)
  local want_cmd = M.normalize_repro_command(rt.command, scratch_dir)
  local got_cmd = M.normalize_repro_command(v.command, scratch_dir)
  if got_cmd ~= '' and want_cmd ~= got_cmd then
    v.status = 'stale'
    return false, 'reproduction test command changed since last passing run'
  elseif got_cmd == '' and want_cmd ~= '' then
    v.status = 'stale'
    return false, 'verification record missing bound command'
  end
  -- cwd_mode binding check
  local want_cwd = rt.cwd_mode or 'workspace'
  local got_cwd = v.cwd_mode or 'workspace'
  if want_cwd ~= got_cwd then
    v.status = 'stale'
    return false, 'reproduction test cwd_mode changed since last passing run'
  end
  -- Expectations binding check (expect_exit / expect_stdout_contains / expect_stdout_not_contains)
  local want_exp = M.expectations_hash(rt)
  if v.expectations_hash ~= nil and v.expectations_hash ~= want_exp then
    v.status = 'stale'
    return false, 'reproduction test expectations changed since last passing run'
  elseif v.expectations_hash == nil then
    v.status = 'stale'
    return false, 'verification record missing bound expectations_hash'
  end
  -- Script content SHA-256 binding check (catches same-round script rewrites!)
  local current_sha = rt.sha256
  if type(rt.content) == 'string' then
    local computed = util.sha256(rt.content)
    if current_sha and current_sha ~= computed then
      v.status = 'stale'
      return false, 'reproduction script content/sha256 mismatch'
    end
    current_sha = computed
  end
  if current_sha and current_sha ~= '' then
    if v.repro_sha256 ~= current_sha then
      v.status = 'stale'
      return false, 'reproduction script content changed since last passing run'
    end
  end
  return true, nil
end

--- Invalidate any saved finding verification whose fingerprint or script/command/expectation
--- binding no longer matches the current state.
---@param state table
---@param cur_fp string?
---@param scratch_dir string?
function M.refresh_verification_freshness(state, cur_fp, scratch_dir)
  if not state then
    return
  end
  for _, f in ipairs(state.findings or {}) do
    if type(f.verification) == 'table' then
      local v_fp = f.verification.workspace_fingerprint or f.verification.fingerprint
      if cur_fp and v_fp and v_fp ~= cur_fp then
        f.verification.status = 'stale'
      elseif type(f.reproduction_test) == 'table' and f.verification.status == 'passed' then
        M.finding_repro_verified(f, cur_fp, scratch_dir)
      end
    end
  end
end

--- Find an existing finding by ID or deduplicated (path, category, description similarity).
---@param state table
---@param cand table
---@return table? finding
function M.find_match(state, cand)
  if not (state and type(state.findings) == 'table' and type(cand) == 'table') then
    return nil
  end
  if type(cand.id) == 'string' and cand.id ~= '' then
    for _, f in ipairs(state.findings) do
      if f.id == cand.id then
        return f
      end
    end
  end
  local cpath = norm_path(cand.path)
  local ccat = norm_str(cand.category or 'bug', 64):lower()
  local cdesc = norm_str(cand.description or '', 2000)
  local cline = tonumber(cand.line)
  for _, f in ipairs(state.findings) do
    local same_path = (cpath == f.path)
    local same_cat = (ccat == (f.category or ''):lower())
    local sim = jaccard(cdesc, f.description or '')
    local near_line = (not cline or not f.line) or (math.abs(cline - f.line) <= 15)
    if same_path and same_cat and near_line and (sim >= 0.45 or cdesc:lower() == (f.description or ''):lower()) then
      return f
    end
    if same_path and sim >= 0.70 then
      return f
    end
  end
  return nil
end

local function clone_repro(rt)
  if type(rt) ~= 'table' then
    return nil
  end
  return {
    name = type(rt.name) == 'string' and rt.name or nil,
    path = type(rt.path) == 'string' and rt.path or nil,
    command = type(rt.command) == 'string' and rt.command or nil,
    cwd_mode = rt.cwd_mode == 'scratch' and 'scratch' or (rt.cwd_mode == 'workspace' and 'workspace' or nil),
    content = type(rt.content) == 'string' and rt.content or nil,
    sha256 = type(rt.sha256) == 'string' and rt.sha256 or nil,
    expect_exit = tonumber(rt.expect_exit),
    expect_stdout_contains = type(rt.expect_stdout_contains) == 'string' and rt.expect_stdout_contains or nil,
    expect_stdout_not_contains = type(rt.expect_stdout_not_contains) == 'string' and rt.expect_stdout_not_contains or nil,
  }
end

--- Upsert a Critic finding into the Review Ledger, preventing duplicates across rounds.
---@param state table
---@param raw table
---@param round integer
---@return table finding, boolean is_new
function M.upsert_finding(state, raw, round)
  local existing = M.find_match(state, raw)
  local sev = norm_severity(raw.severity)
  if existing then
    if M.SEVERITIES[sev] < M.SEVERITIES[existing.severity] then
      existing.severity = sev
    end
    if existing.status == 'resolved' or existing.status == 'rejected' or existing.status == 'deferred' then
      existing.status = 'reopened'
    elseif existing.status == 'pending_verification' or existing.status == 'repairing' then
      existing.status = 'open'
    end
    existing.last_seen_round = round
    if raw.line then
      existing.line = tonumber(raw.line)
    end
    if type(raw.reproduction) == 'string' and vim.trim(raw.reproduction) ~= '' then
      existing.reproduction = norm_str(raw.reproduction, 1000)
    end
    if type(raw.expected) == 'string' and vim.trim(raw.expected) ~= '' then
      existing.expected = norm_str(raw.expected, 500)
    end
    if type(raw.actual) == 'string' and vim.trim(raw.actual) ~= '' then
      existing.actual = norm_str(raw.actual, 500)
    end
    if type(raw.evidence) == 'string' and vim.trim(raw.evidence) ~= '' then
      existing.evidence = existing.evidence or {}
      table.insert(existing.evidence, { round = round, summary = norm_str(raw.evidence, 600) })
    end
    if type(raw.reproduction_test) == 'table' then
      existing.reproduction_test = vim.tbl_extend('force', existing.reproduction_test or {}, clone_repro(raw.reproduction_test))
    end
    state.updated_at = os.time()
    return existing, false
  end

  local num = state.next_finding_num or (#(state.findings or {}) + 1)
  state.next_finding_num = num + 1
  local fid = string.format('F%03d', num)
  local rec = {
    id = fid,
    severity = sev,
    category = norm_str(raw.category or 'bug', 64):lower(),
    path = norm_path(raw.path),
    line = tonumber(raw.line),
    description = norm_str(raw.description or '(no description)', 1500),
    reproduction = norm_str(raw.reproduction or '', 1000),
    expected = norm_str(raw.expected or '', 500),
    actual = norm_str(raw.actual or '', 500),
    status = 'open',
    detected_round = round,
    last_seen_round = round,
    resolved_round = nil,
    evidence = (type(raw.evidence) == 'string' and vim.trim(raw.evidence) ~= '')
        and { { round = round, summary = norm_str(raw.evidence, 600) } }
      or {},
    reproduction_test = clone_repro(raw.reproduction_test),
    verification = nil,
    rebuttals = {},
    user_approved_defer = false,
  }
  table.insert(state.findings, rec)
  state.updated_at = os.time()
  return rec, true
end

--- Record a Builder rebuttal on an active finding.
--- STRICT INVARIANT: Builder may NEVER transition a finding to `resolved` or `rejected`!
---@param state table
---@param finding_id string
---@param rationale string
---@param evidence string?
---@return boolean ok
function M.record_rebuttal(state, finding_id, rationale, evidence)
  local target = M.find_match(state, { id = finding_id })
  if not target then
    return false
  end
  target.rebuttals = target.rebuttals or {}
  table.insert(target.rebuttals, {
    round = state.round or 0,
    rationale = norm_str(rationale, 1000),
    evidence = norm_str(evidence or '', 600),
    at = os.time(),
  })
  if M.ACTIVE_STATUSES[target.status] then
    target.status = 'pending_verification'
  end
  state.updated_at = os.time()
  return true
end

--- Mark all currently active findings as `repairing` when handing back to Builder.
---@param state table
function M.mark_repairing(state)
  for _, f in ipairs(state.findings or {}) do
    if f.status == 'open' or f.status == 'reopened' then
      f.status = 'repairing'
    end
  end
  state.phase = M.PHASES.REPAIR
  state.updated_at = os.time()
end

--- Mark `repairing` findings as `pending_verification` once Builder finishes its repair pass
--- (and parse any explicit Builder rebuttals `[REBUT F001]: ...`).
---@param state table
---@param builder_reply string?
function M.mark_builder_submitted(state, builder_reply)
  for _, f in ipairs(state.findings or {}) do
    if f.status == 'repairing' then
      f.status = 'pending_verification'
    end
  end
  if type(builder_reply) == 'string' and builder_reply ~= '' then
    for fid, rationale in builder_reply:gmatch('%[?REBUT%s+(F%d+)%]?%s*[:%-]%s*([^\n]+)') do
      M.record_rebuttal(state, fid, rationale)
    end
  end
  state.updated_at = os.time()
end

--- Apply structured Critic resolution verdicts (`resolved_ids`, `rejected_ids`, `deferred_ids`)
--- and newly/still-observed `findings` for `round`, enforcing deterministic verification gates:
---   * Findings with attached `reproduction_test` CANNOT become `resolved` unless their
---     cryptographically bound verification passed on `current_fingerprint`!
---   * Blocking findings with a deterministically FAILING required reproduction test CANNOT
---     be unilaterally dismissed via `rejected_ids` without counter-evidence / user decision!
---   * Blocking findings (`P0`/`P1`) CANNOT be deferred without explicit user approval, and
---     are NEVER auto-resolved by step 3!
---@param state table
---@param parsed table
---@param round integer
---@param opts {current_fingerprint:string?, scratch_dir:string?}?
---@return table stats
function M.apply_critic_verdict(state, parsed, round, opts)
  opts = opts or {}
  local cur_fp = opts.current_fingerprint
  local scratch_dir = opts.scratch_dir
  local stats = {
    added = 0,
    reopened = 0,
    resolved = 0,
    rejected = 0,
    unverified_resolutions = {},
    unapproved_deferrals = {},
    contradicted_rejections = {},
  }
  local seen_active = {}

  -- 1. Process explicit resolutions/rejections/deferrals from the independent Critic
  for _, id in ipairs(parsed.resolved_ids or {}) do
    local f = M.find_match(state, { id = id })
    if f and M.ACTIVE_STATUSES[f.status] then
      local vok, vwhy = M.finding_repro_verified(f, cur_fp, scratch_dir)
      if vok then
        f.status = 'resolved'
        f.resolved_round = round
        stats.resolved = stats.resolved + 1
      else
        f.status = 'open'
        f.last_seen_round = round
        seen_active[f.id] = true
        table.insert(stats.unverified_resolutions, { id = f.id, reason = vwhy })
      end
    end
  end
  for _, item in ipairs(parsed.rejected_ids or {}) do
    local id = type(item) == 'table' and item.id or item
    local reason = type(item) == 'table' and type(item.reason) == 'string' and norm_str(item.reason, 400) or nil
    local f = M.find_match(state, { id = id })
    if f and M.ACTIVE_STATUSES[f.status] then
      -- P0-2: Cannot unilaterally reject a blocking finding that has a deterministically
      -- FAILING required reproduction test (contradicts objective failing test evidence)!
      local has_failed_repro = type(f.reproduction_test) == 'table'
        and type(f.reproduction_test.command) == 'string'
        and vim.trim(f.reproduction_test.command) ~= ''
        and type(f.verification) == 'table'
        and f.verification.status == 'failed'
      if M.is_blocking_severity(state, f.severity) and has_failed_repro and f.user_approved_reject ~= true then
        f.status = 'open'
        f.last_seen_round = round
        seen_active[f.id] = true
        table.insert(stats.contradicted_rejections, {
          id = f.id,
          severity = f.severity,
          reason = 'cannot reject finding while required reproduction test is failing (' .. tostring(f.verification.detail or 'failed') .. ')',
        })
      else
        f.status = 'rejected'
        f.resolved_round = round
        if reason then
          f.reject_reason = reason
        end
        stats.rejected = stats.rejected + 1
      end
    end
  end
  for _, item in ipairs(parsed.deferred_ids or {}) do
    local id = type(item) == 'table' and item.id or item
    local reason = type(item) == 'table' and type(item.reason) == 'string' and norm_str(item.reason, 400) or nil
    local f = M.find_match(state, { id = id })
    if f and M.ACTIVE_STATUSES[f.status] then
      if M.is_blocking_severity(state, f.severity) and f.user_approved_defer ~= true then
        -- P0-2: Keep strictly OPEN and mark seen_active so step 3 CANNOT auto-resolve it!
        f.status = 'open'
        f.last_seen_round = round
        seen_active[f.id] = true
        table.insert(stats.unapproved_deferrals, {
          id = f.id,
          severity = f.severity,
          reason = reason or 'critic requested deferral of blocking finding',
        })
      else
        f.status = 'deferred'
        if reason then
          f.defer_reason = reason
        end
      end
    end
  end

  -- 2. Upsert every finding reported in this round
  for _, raw in ipairs(parsed.findings or {}) do
    local prev = M.find_match(state, raw)
    local was_closed = prev and (prev.status == 'resolved' or prev.status == 'rejected' or prev.status == 'deferred')
    local f, is_new = M.upsert_finding(state, raw, round)
    seen_active[f.id] = true
    if is_new then
      stats.added = stats.added + 1
    elseif was_closed then
      stats.reopened = stats.reopened + 1
    end
  end

  -- 3. If Critic returned explicit ACCEPT with ZERO reported findings,
  --    remaining `pending_verification` findings NOT held active transition to `resolved`
  --    ONLY IF their cryptographically bound reproduction test (when present) passed!
  if (parsed.verdict == 'accept' or parsed.verdict == 'lgtm') and #(parsed.findings or {}) == 0 then
    for _, f in ipairs(state.findings or {}) do
      if f.status == 'pending_verification' and not seen_active[f.id] then
        local vok, vwhy = M.finding_repro_verified(f, cur_fp, scratch_dir)
        if vok then
          f.status = 'resolved'
          f.resolved_round = round
          stats.resolved = stats.resolved + 1
        else
          f.status = 'open'
          f.last_seen_round = round
          seen_active[f.id] = true
          table.insert(stats.unverified_resolutions, { id = f.id, reason = vwhy })
        end
      end
    end
  end

  state.updated_at = os.time()
  return stats
end

--- Compute open / blocking / resolved counts and canonical open-blocking signature.
---@param state table
---@return table
function M.counts(state)
  local c = {
    open_total = 0,
    blocking_open = 0,
    resolved = 0,
    rejected = 0,
    deferred = 0,
    by_severity = { P0 = 0, P1 = 0, P2 = 0, P3 = 0 },
    blocking_list = {},
    active_list = {},
  }
  local sig_parts = {}
  for _, f in ipairs((state and state.findings) or {}) do
    if M.ACTIVE_STATUSES[f.status] then
      c.open_total = c.open_total + 1
      c.by_severity[f.severity] = (c.by_severity[f.severity] or 0) + 1
      table.insert(c.active_list, f)
      if M.is_blocking_severity(state, f.severity) then
        c.blocking_open = c.blocking_open + 1
        table.insert(c.blocking_list, f)
        table.insert(sig_parts, string.format('%s:%s:%s:%s', f.id, f.severity, tostring(f.path or ''), f.category or ''))
      end
    elseif f.status == 'resolved' then
      c.resolved = c.resolved + 1
    elseif f.status == 'rejected' then
      c.rejected = c.rejected + 1
    elseif f.status == 'deferred' then
      c.deferred = c.deferred + 1
    end
  end
  table.sort(sig_parts)
  c.open_signature = table.concat(sig_parts, '|')
  return c
end

--- Centralized **Deterministic Acceptance Gate**:
--- Single source of truth for EVERY invariant required before `ACCEPT` may be granted.
--- Returns `{ ok = true }` ONLY when ALL invariants hold simultaneously; otherwise returns
--- `{ ok = false, action = 'STOP'|'NEED_USER'|'REPAIR'|'FINAL_FULL_REVIEW', reason = ..., fatal = ... }`.
---@param state table
---@param opts table
---@return {ok:boolean, action:string?, reason:string?, fatal:boolean?}
function M.evaluate_acceptance_gate(state, opts)
  opts = opts or {}
  local cur_fp = opts.current_fingerprint
  local scratch_dir = opts.scratch_dir

  -- Invariant 1: No readonly violation or reproduction script tampering!
  if state.readonly_violated == true or opts.verdict == 'readonly_violation' then
    return { ok = false, action = 'STOP', fatal = true, reason = opts.reason or 'readonly_violation: critic attempted or performed live workspace mutation' }
  end
  if state.repro_tampered == true or opts.verdict == 'repro_tampered' then
    return { ok = false, action = 'STOP', fatal = true, reason = opts.reason or 'repro_tampered: reproduction script was modified or tampered with on disk' }
  end

  -- Invariant 2: No integrity / runtime / schema / policy / budget error
  if opts.repro_integrity_err then
    return { ok = false, action = 'STOP', fatal = true, reason = 'repro_integrity_error: ' .. tostring(opts.repro_integrity_err) }
  end
  if
    opts.verdict == 'error'
    or opts.verdict == 'timeout'
    or opts.verdict == 'idle_timeout'
    or opts.verdict == 'hard_timeout'
    or opts.verdict == 'malformed'
    or opts.verdict == 'policy_blocked'
    or opts.verdict == 'denied'
    or opts.verdict == 'cancelled'
  then
    return { ok = false, action = 'STOP', fatal = true, reason = opts.reason or ('critic ' .. tostring(opts.verdict)) }
  end
  if opts.budget_err then
    return { ok = false, action = 'STOP', reason = opts.budget_err }
  end

  -- Invariant 3: No unapproved blocking deferrals, contradicted rejections, or NEED_USER
  local unapproved = opts.round_stats and opts.round_stats.unapproved_deferrals or nil
  if type(unapproved) == 'table' and #unapproved > 0 then
    local ids = vim.tbl_map(function(x)
      return string.format('%s (%s)', tostring(x.id), tostring(x.severity))
    end, unapproved)
    return { ok = false, action = 'NEED_USER', reason = 'user approval required to defer blocking finding(s): ' .. table.concat(ids, ', ') }
  end
  local contradicted = opts.round_stats and opts.round_stats.contradicted_rejections or nil
  if type(contradicted) == 'table' and #contradicted > 0 then
    local ids = vim.tbl_map(function(x)
      return string.format('%s (%s)', tostring(x.id), tostring(x.reason))
    end, contradicted)
    return { ok = false, action = 'NEED_USER', reason = 'cannot reject finding(s) contradicted by failing reproduction test(s): ' .. table.concat(ids, '; ') }
  end
  if opts.verdict == 'need_user' then
    return { ok = false, action = 'NEED_USER', reason = opts.need_user_reason or opts.reason or 'critic requested user architectural decision' }
  end

  -- Invariant 4: Every finding's required reproduction test matches exact current contract & passed!
  local unverified_ids = {}
  if type(opts.round_stats) == 'table' and type(opts.round_stats.unverified_resolutions) == 'table' then
    for _, u in ipairs(opts.round_stats.unverified_resolutions) do
      table.insert(unverified_ids, string.format('%s (%s)', tostring(u.id), tostring(u.reason)))
    end
  end
  for _, f in ipairs(state.findings or {}) do
    if M.is_blocking_severity(state, f.severity) and (M.ACTIVE_STATUSES[f.status] or f.status == 'resolved') then
      local vok, vwhy = M.finding_repro_verified(f, cur_fp, scratch_dir)
      if not vok then
        if f.status == 'resolved' then
          f.status = 'reopened'
        end
        table.insert(unverified_ids, string.format('%s (%s)', tostring(f.id), tostring(vwhy)))
      end
    end
  end
  if #unverified_ids > 0 then
    return { ok = false, action = 'UNVERIFIED_REPRO', reason = 'required reproduction test(s) failed/unverified/stale: ' .. table.concat(unverified_ids, '; ') }
  end

  -- Invariant 5: Zero active blocking findings & explicit ACCEPT verdict
  local c = M.counts(state)
  if c.blocking_open > 0 or (opts.verdict ~= 'accept' and opts.verdict ~= 'lgtm') then
    return { ok = false, action = 'BLOCKING_OPEN', reason = string.format('%d blocking finding(s) require repair', c.blocking_open) }
  end

  -- Invariant 6: Complete diff coverage (no uninspected truncated / large-file changes)
  if opts.partial_diff_omitted then
    local uninsp = type(opts.uninspected_files) == 'table' and #opts.uninspected_files > 0
        and (' (uninspected: ' .. table.concat(opts.uninspected_files, ', ') .. ')')
      or ''
    return { ok = false, action = 'STOP', reason = 'partial review only: diff had uninspected/omitted changes' .. uninsp .. ' — cannot mark fully accepted' }
  end

  -- Invariant 7: Latest workspace state matches reviewed fingerprint & required Graph verification passed
  if opts.graph_verify_err then
    return { ok = false, action = 'GRAPH_VERIFY_FAILED', reason = 'post-repair graph node verification failed: ' .. tostring(opts.graph_verify_err) }
  end
  if opts.unverified_post_edit or (opts.reviewed_fingerprint and cur_fp and opts.reviewed_fingerprint ~= cur_fp) then
    return { ok = false, action = 'POST_EDIT_UNREVIEWED', reason = 'workspace changed after review/verification — fresh review required before acceptance' }
  end

  -- Invariant 8: Final full-diff review pass completed when required
  if state.final_full_review and state.round > 1 and not opts.is_final_full_pass and state.final_full_reviewed_fingerprint ~= cur_fp then
    return { ok = false, action = 'FINAL_FULL_REVIEW', reason = 'running final full-diff review against task baseline' }
  end

  return { ok = true, reason = 'all acceptance invariants satisfied' }
end

--- Deterministic loop transition decision after a Critic round finishes.
--- Evaluates: ACCEPT | FINAL_FULL_REVIEW | REPAIR | NEED_USER | STOP.
---@param state table
---@param opts table
---@return {action:'ACCEPT'|'FINAL_FULL_REVIEW'|'REPAIR'|'NEED_USER'|'STOP', reason:string, fatal:boolean?}
function M.decide_next(state, opts)
  opts = opts or {}
  local prev_sig = state.last_open_sig
  local prev_fp = state.last_reviewed_fingerprint
  local cur_fp = opts.current_fingerprint

  -- Evaluate centralized Acceptance Gate first!
  local gate = M.evaluate_acceptance_gate(state, opts)
  local c = M.counts(state)

  if gate.action == 'STOP' and gate.fatal then
    if state.readonly_violated or opts.verdict == 'readonly_violation' then
      state.readonly_violated = true
    end
    if state.repro_tampered or opts.verdict == 'repro_tampered' then
      state.repro_tampered = true
      for _, f in ipairs(state.findings or {}) do
        if type(f.verification) == 'table' then
          f.verification.status = 'stale'
        end
      end
    end
    state.phase = M.PHASES.FAILED
    state.status = 'failed'
    state.stop_reason = gate.reason
    return { action = 'STOP', fatal = true, reason = gate.reason }
  end
  if gate.action == 'NEED_USER' then
    state.phase = M.PHASES.NEED_USER
    state.status = 'need_user'
    state.stop_reason = gate.reason
    return { action = 'NEED_USER', reason = gate.reason }
  end
  if gate.action == 'STOP' then
    state.phase = M.PHASES.STOPPED
    state.status = 'stopped'
    state.stop_reason = gate.reason
    return { action = 'STOP', reason = gate.reason }
  end

  -- Update progress & same-failure streaks
  local resolved_this_round = opts.round_stats and (opts.round_stats.resolved or 0) or 0
  local rejected_this_round = opts.round_stats and (opts.round_stats.rejected or 0) or 0
  local made_progress = (resolved_this_round + rejected_this_round) > 0
    or (prev_fp ~= nil and cur_fp ~= prev_fp and c.blocking_open == 0 and gate.ok)

  if c.blocking_open > 0 then
    if prev_sig and prev_sig ~= '' and c.open_signature == prev_sig then
      state.same_failure_streak = (state.same_failure_streak or 0) + 1
    else
      state.same_failure_streak = 0
    end
    if state.round > 1 and not made_progress then
      state.no_progress_streak = (state.no_progress_streak or 0) + 1
    else
      state.no_progress_streak = 0
    end
  else
    state.same_failure_streak = 0
    state.no_progress_streak = 0
  end

  state.last_open_sig = c.open_signature
  state.last_reviewed_fingerprint = cur_fp

  if gate.ok then
    if opts.is_final_full_pass or state.round == 1 then
      state.final_full_reviewed_fingerprint = cur_fp
    end
    state.accepted_fingerprint = cur_fp
    state.phase = M.PHASES.ACCEPT
    state.status = 'accepted'
    state.stop_reason = nil
    return { action = 'ACCEPT', reason = 'all blocking findings resolved and latest changes independently verified' }
  end

  if gate.action == 'FINAL_FULL_REVIEW' then
    state.phase = M.PHASES.REVIEW
    return { action = 'FINAL_FULL_REVIEW', reason = gate.reason }
  end

  if gate.action == 'POST_EDIT_UNREVIEWED' then
    if state.round >= state.max_rounds then
      state.phase = M.PHASES.STOPPED
      state.status = 'stopped'
      state.stop_reason = 'unreviewed post-verification/post-edit changes remained at max_rounds'
      return { action = 'STOP', reason = state.stop_reason }
    end
    state.phase = M.PHASES.REVIEW
    return { action = 'FINAL_FULL_REVIEW', reason = gate.reason }
  end

  -- Enforce bounded stop thresholds before looping back to Builder REPAIR
  if gate.action == 'UNVERIFIED_REPRO' and (opts.verdict == 'accept' or opts.verdict == 'lgtm') then
    if state.same_failure_streak >= state.max_same_failure or state.round >= state.max_rounds then
      state.phase = M.PHASES.STOPPED
      state.status = 'stopped'
      state.stop_reason = 'refused ACCEPT: ' .. tostring(gate.reason)
      return { action = 'STOP', reason = state.stop_reason }
    end
    M.mark_repairing(state)
    return { action = 'REPAIR', reason = 'refused ACCEPT: ' .. tostring(gate.reason) }
  end
  if gate.action == 'GRAPH_VERIFY_FAILED' then
    if state.round >= state.max_rounds then
      state.phase = M.PHASES.STOPPED
      state.status = 'stopped'
      state.stop_reason = gate.reason
      return { action = 'STOP', reason = state.stop_reason }
    end
    M.mark_repairing(state)
    return { action = 'REPAIR', reason = gate.reason }
  end
  if state.same_failure_streak >= state.max_same_failure then
    state.phase = M.PHASES.STOPPED
    state.status = 'stopped'
    state.stop_reason = string.format('repeated identical unresolved findings (%d rounds in a row): %s', state.same_failure_streak + 1, c.open_signature)
    return { action = 'STOP', reason = state.stop_reason }
  end
  if state.no_progress_streak >= state.max_no_progress then
    state.phase = M.PHASES.STOPPED
    state.status = 'stopped'
    state.stop_reason = string.format('no review progress for %d consecutive rounds (%d blocking findings remain)', state.no_progress_streak, c.blocking_open)
    return { action = 'STOP', reason = state.stop_reason }
  end
  if state.round >= state.max_rounds then
    state.phase = M.PHASES.STOPPED
    state.status = 'stopped'
    state.stop_reason = string.format('reached max review rounds (%d/%d) with %d unresolved blocking finding(s)', state.round, state.max_rounds, c.blocking_open)
    return { action = 'STOP', reason = state.stop_reason }
  end

  M.mark_repairing(state)
  return { action = 'REPAIR', reason = string.format('%d blocking finding(s) require repair', c.blocking_open) }
end

--- Verify that a previous acceptance is still valid for the EXACT SAME task, request,
--- workspace, and unchanged workspace fingerprint (and never after a readonly_violation!).
---@param state table?
---@param current_fingerprint string?
---@param ctx {task_id:string?, request:string?, workspace_root:string?}?
---@return boolean valid
function M.is_acceptance_fresh(state, current_fingerprint, ctx)
  if type(state) ~= 'table' or state.status ~= 'accepted' or state.readonly_violated == true or state.repro_tampered == true then
    return false
  end
  if not state.accepted_fingerprint or not current_fingerprint then
    return false
  end
  if state.accepted_fingerprint ~= current_fingerprint then
    return false
  end
  if type(ctx) == 'table' then
    if ctx.task_id ~= nil and state.task_id ~= ctx.task_id then
      return false
    end
    if ctx.request ~= nil and norm_str(state.request, 8000) ~= norm_str(ctx.request, 8000) then
      return false
    end
    if ctx.workspace_root ~= nil and state.workspace_root ~= nil and state.workspace_root ~= ctx.workspace_root then
      return false
    end
  end
  return true
end

--- Render compact Markdown summary of findings for Critic / Builder prompts.
---@param state table
---@param opts {only_active:boolean?, include_resolved_ids:boolean?, max_bytes:integer?}?
---@return string
function M.format_for_prompt(state, opts)
  opts = opts or {}
  local lines = {}
  local c = M.counts(state)
  table.insert(lines, string.format('Review Ledger (Round %d/%d · Open: %d, Blocking: %d, Resolved: %d):',
    state.round or 0, state.max_rounds or 5, c.open_total, c.blocking_open, c.resolved))
  local resolved_ids = {}
  for _, f in ipairs(state.findings or {}) do
    if M.ACTIVE_STATUSES[f.status] or not opts.only_active then
      if M.ACTIVE_STATUSES[f.status] then
        local loc = f.path and (f.path .. (f.line and (':' .. tostring(f.line)) or '')) or '(general)'
        local line = string.format('- [%s] (%s/%s, status=%s, round=%d) %s: %s',
          f.id, f.severity, f.category, f.status, f.detected_round or 1, loc, f.description)
        table.insert(lines, line)
        if f.reproduction and f.reproduction ~= '' then
          table.insert(lines, '  Reproduction: ' .. f.reproduction)
        end
        if f.expected and f.expected ~= '' then
          table.insert(lines, '  Expected: ' .. f.expected)
        end
        if f.actual and f.actual ~= '' then
          table.insert(lines, '  Actual: ' .. f.actual)
        end
        if type(f.reproduction_test) == 'table' and f.reproduction_test.command then
          local vstatus = type(f.verification) == 'table' and f.verification.status or 'unverified'
          table.insert(lines, string.format('  Reproduction test: `%s` (verification=%s)', tostring(f.reproduction_test.command), tostring(vstatus)))
        end
        if type(f.rebuttals) == 'table' and #f.rebuttals > 0 then
          local last_r = f.rebuttals[#f.rebuttals]
          table.insert(lines, string.format('  Builder rebuttal (R%d, unverified — Critic judges): %s', last_r.round or 0, last_r.rationale or ''))
        end
      else
        table.insert(resolved_ids, string.format('%s(%s)', f.id, f.status))
      end
    else
      table.insert(resolved_ids, string.format('%s(%s)', f.id, f.status))
    end
  end
  if opts.include_resolved_ids and #resolved_ids > 0 then
    table.insert(lines, 'Closed findings (do not re-open unless newly regressed): ' .. table.concat(resolved_ids, ', '))
  end
  local txt = table.concat(lines, '\n')
  if opts.max_bytes and #txt > opts.max_bytes then
    txt = util.clip(txt, opts.max_bytes)
  end
  return txt
end

--- Produce a JSON-safe snapshot of ReviewLedger for `session.review_state` persistence.
---@param state table?
---@return table?
function M.serialize(state)
  if type(state) ~= 'table' then
    return nil
  end
  local copy = vim.deepcopy(state)
  if type(copy.last_reviewed_diff) == 'string' and #copy.last_reviewed_diff > 32768 then
    copy.last_reviewed_diff = util.clip(copy.last_reviewed_diff, 32768)
  end
  if copy.status == 'running' then
    copy.status = 'paused'
  end
  return copy
end

--- Restore a persisted `session.review_state` snapshot safely.
---@param raw table?
---@return table?
function M.deserialize(raw)
  if type(raw) ~= 'table' or type(raw.findings) ~= 'table' then
    return nil
  end
  local st = vim.deepcopy(raw)
  st.version = st.version or M.VERSION
  st.blocking_severities = st.blocking_severities or { P0 = true, P1 = true }
  st.round_history = type(st.round_history) == 'table' and st.round_history or {}
  st.usage = type(st.usage) == 'table' and st.usage or { requests = 0, tokens = 0 }
  st.readonly_violated = st.readonly_violated == true
  st.repro_tampered = st.repro_tampered == true
  return st
end

return M
