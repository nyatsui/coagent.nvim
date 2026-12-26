--- Isolated workspace snapshots (Git worktree or non-Git temp copy) for
--- closed-loop counterfactual branching rollouts (Method C).
---
--- Guarantees:
---   * Never mutates the live working tree, git index, or open Neovim buffers.
---   * Captures HEAD + staged/unstaged diff + untracked workspace files so the
---     branch starts from the same observable filesystem state.
---   * Explicitly tags comparability: 'exact' | 'approximate' | 'incomparable'.
---   * Always cleans up worktrees/temp directories via handle:cleanup().
local M = {}

local uv = vim.uv or vim.loop

local SKIP_DIRS = {
  ['.git'] = true,
  ['.coagent'] = true,
  ['.dependencies'] = true,
  node_modules = true,
  ['.venv'] = true,
  venv = true,
  __pycache__ = true,
  target = true,
  build = true,
  dist = true,
}

local MAX_COPY_FILES = 400
local MAX_COPY_BYTES = 10 * 1024 * 1024 -- 10 MB cap for non-git/untracked copy

local function run_git(root, args, stdin)
  local cmd = { 'git', '-C', root, '--no-pager' }
  for _, a in ipairs(args) do
    table.insert(cmd, a)
  end
  local res = vim.system(cmd, { text = true, stdin = stdin }):wait(10000)
  return res.code == 0, res.stdout or '', res.stderr or ''
end

---@param root string
---@return boolean
function M.is_git_repo(root)
  local ok, out = run_git(root, { 'rev-parse', '--is-inside-work-tree' })
  return ok and vim.trim(out) == 'true'
end

local function read_bytes(path)
  local fd = io.open(path, 'rb')
  if not fd then
    return nil
  end
  local data = fd:read('*a')
  fd:close()
  return data
end

local function write_bytes(path, data)
  local parent = vim.fs.dirname(path)
  if parent and parent ~= '' and not uv.fs_stat(parent) then
    vim.fn.mkdir(parent, 'p')
  end
  local fd = io.open(path, 'wb')
  if not fd then
    return false
  end
  fd:write(data)
  fd:close()
  return true
end

local function walk_files(root, rel_prefix, acc, state)
  local dir = rel_prefix == '' and root or (root .. '/' .. rel_prefix)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if not SKIP_DIRS[name] then
      local rel = rel_prefix == '' and name or (rel_prefix .. '/' .. name)
      local abs = root .. '/' .. rel
      if kind == 'directory' then
        walk_files(root, rel, acc, state)
      elseif kind == 'file' then
        local st = uv.fs_stat(abs)
        local sz = st and st.size or 0
        if state.count >= MAX_COPY_FILES or (state.bytes + sz) > MAX_COPY_BYTES then
          state.truncated = true
          return
        end
        state.count = state.count + 1
        state.bytes = state.bytes + sz
        table.insert(acc, rel)
      end
    end
  end
end

--- Capture a lightweight filesystem/git snapshot at task start so a later
--- Method C branch can recreate the pre-task state even after the primary run
--- edited files in the live workspace.
---@param root string
---@param opts {remote_terminal:boolean?, irreversible:boolean?}?
---@return table snapshot
function M.snapshot(root, opts)
  opts = opts or {}
  local norm = vim.fs.normalize(root)
  if opts.irreversible then
    return {
      root = norm,
      is_git = false,
      comparability = 'incomparable',
      reason = 'irreversible_external_side_effects',
    }
  end

  local is_git = M.is_git_repo(norm)
  local comparability = opts.remote_terminal and 'approximate' or 'exact'
  local warnings = {}
  if opts.remote_terminal then
    table.insert(warnings, 'remote terminal attached; environment approximated locally')
  end

  if is_git then
    local ok_head, head = run_git(norm, { 'rev-parse', 'HEAD' })
    head = ok_head and vim.trim(head) or nil
    if head and head ~= '' then
      local _, patch = run_git(norm, { 'diff', 'HEAD', '--binary', '--', '.', ':(exclude).coagent' })
      local _, unt = run_git(norm, { 'ls-files', '--others', '--exclude-standard', '--', '.', ':(exclude).coagent' })
      local untracked = {}
      local bytes, count, truncated = 0, 0, false
      for _, rel in ipairs(vim.split(unt, '\n', { plain = true, trimempty = true })) do
        local first = rel:match('^([^/]+)')
        if not SKIP_DIRS[first] then
          local abs = norm .. '/' .. rel
          local st = uv.fs_stat(abs)
          if st and st.type == 'file' then
            if count < MAX_COPY_FILES and (bytes + st.size) <= MAX_COPY_BYTES then
              local data = read_bytes(abs)
              if data then
                untracked[rel] = data
                count = count + 1
                bytes = bytes + #data
              end
            else
              truncated = true
            end
          end
        end
      end
      if truncated then
        comparability = 'approximate'
        table.insert(warnings, 'untracked snapshot truncated by size cap')
      end
      return {
        root = norm,
        is_git = true,
        head = head,
        patch = patch,
        untracked = untracked,
        comparability = comparability,
        warnings = warnings,
      }
    end
  end

  -- Non-git (or unborn git HEAD): copy workspace files into memory snapshot
  local rels, state = {}, { count = 0, bytes = 0, truncated = false }
  walk_files(norm, '', rels, state)
  local files = {}
  for _, rel in ipairs(rels) do
    local data = read_bytes(norm .. '/' .. rel)
    if data then
      files[rel] = data
    end
  end
  if state.truncated then
    comparability = 'approximate'
    table.insert(warnings, 'workspace copy truncated by file/byte cap')
  end
  return {
    root = norm,
    is_git = false,
    files = files,
    comparability = comparability,
    warnings = warnings,
  }
end

local function hash_workspace(dir)
  local rels, state = {}, { count = 0, bytes = 0, truncated = false }
  walk_files(dir, '', rels, state)
  local hashes = {}
  for _, rel in ipairs(rels) do
    local data = read_bytes(dir .. '/' .. rel)
    if data ~= nil then
      hashes[rel] = vim.fn.sha256(data)
    end
  end
  return hashes, state.truncated
end

--- Create an isolated workspace directory from `snapshot` (or live `root`).
--- Never modifies `root`. Records `baseline_hashes` right after restoring the
--- snapshot so `M.changes()` reports ONLY edits made by the branch model and
--- `M.apply_to_live()` detects conflicts with live workspace edits.
---@param root string
---@param opts {snapshot:table?, base_dir:string?}?
---@return table? handle, string? err
function M.create(root, opts)
  opts = opts or {}
  local norm = vim.fs.normalize(root)
  local snap = opts.snapshot or M.snapshot(norm)
  if snap.comparability == 'incomparable' then
    return nil, snap.reason or 'incomparable_environment'
  end

  local base = opts.base_dir or (vim.fn.stdpath('state') .. '/coagent/worktrees')
  vim.fn.mkdir(base, 'p')
  local wt_dir = string.format('%s/branch-%d', base, uv.hrtime())
  local comparability = snap.comparability or 'exact'
  local warnings = vim.deepcopy(snap.warnings or {})

  if snap.is_git and snap.head then
    local ok_add, _, err_add = run_git(norm, { 'worktree', 'add', '--detach', wt_dir, snap.head })
    if ok_add then
      if snap.patch and snap.patch ~= '' then
        local ok_app, _, err_app = run_git(wt_dir, { 'apply', '--whitespace=nowarn', '--allow-empty' }, snap.patch)
        if not ok_app then
          comparability = 'approximate'
          table.insert(warnings, 'uncommitted patch apply warning: ' .. vim.trim(err_app))
        end
      end
      for rel, data in pairs(snap.untracked or {}) do
        write_bytes(wt_dir .. '/' .. rel, data)
      end
      local base_hashes = hash_workspace(wt_dir)
      return {
        dir = wt_dir,
        root = norm,
        is_git = true,
        snapshot = snap,
        baseline_hashes = base_hashes,
        comparability = comparability,
        warnings = warnings,
        cleanup = function(self)
          M.cleanup(self)
        end,
      }
    end
    -- Fallback to clean temp copy if git worktree add failed
    comparability = 'approximate'
    table.insert(warnings, 'git worktree fallback to temp copy: ' .. vim.trim(err_add))
  end

  -- Temp directory copy (non-git or worktree fallback)
  vim.fn.mkdir(wt_dir, 'p')
  local files = snap.files
  if not files then
    local rels, state = {}, { count = 0, bytes = 0, truncated = false }
    walk_files(norm, '', rels, state)
    files = {}
    for _, rel in ipairs(rels) do
      local data = read_bytes(norm .. '/' .. rel)
      if data then
        files[rel] = data
      end
    end
    if state.truncated then
      comparability = 'approximate'
      table.insert(warnings, 'fallback copy truncated by size cap')
    end
  end
  for rel, data in pairs(files) do
    write_bytes(wt_dir .. '/' .. rel, data)
  end
  local base_hashes = hash_workspace(wt_dir)
  return {
    dir = wt_dir,
    root = norm,
    is_git = false,
    snapshot = snap,
    baseline_hashes = base_hashes,
    comparability = comparability,
    warnings = warnings,
    cleanup = function(self)
      M.cleanup(self)
    end,
  }
end

--- Compute ONLY files actually modified, created, or deleted by the branch model
--- relative to the post-snapshot baseline (never pre-existing dirty files!).
---@param handle table
---@return {changed_files:string[], deleted_files:string[], diff:string}
function M.changes(handle)
  if not handle or not handle.dir then
    return { changed_files = {}, deleted_files = {}, diff = '' }
  end
  local base = handle.baseline_hashes or {}
  local cur_hashes = hash_workspace(handle.dir)
  local changed, deleted = {}, {}
  for rel, h in pairs(cur_hashes) do
    if base[rel] ~= h then
      table.insert(changed, rel)
    end
  end
  for rel in pairs(base) do
    if not cur_hashes[rel] then
      table.insert(deleted, rel)
    end
  end
  table.sort(changed)
  table.sort(deleted)

  local diff_text = ''
  if handle.is_git and #changed > 0 then
    local args = { 'diff', '--' }
    for _, rel in ipairs(changed) do
      table.insert(args, rel)
    end
    local _, d = run_git(handle.dir, args)
    diff_text = d or ''
  end
  if diff_text == '' then
    diff_text = string.format('Changed: %s; Deleted: %s', table.concat(changed, ', '), table.concat(deleted, ', '))
  end
  return {
    changed_files = changed,
    deleted_files = deleted,
    diff = diff_text,
  }
end

--- Inspect live workspace conflicts (both on-disk drift since snapshot baseline
--- AND unsaved modified Neovim buffers) BEFORE mutating any live file.
---@param handle table
---@param change_info {changed_files:string[], deleted_files:string[]}?
---@return string[] conflicts, string[] unsaved_buffers
function M.check_live_conflicts(handle, change_info)
  local conflicts, unsaved = {}, {}
  if not handle or not handle.root then
    return conflicts, unsaved
  end
  change_info = change_info or M.changes(handle)
  local base = handle.baseline_hashes or {}
  local util = require('coagent.core.util')
  local all_targets = {}
  for _, rel in ipairs(change_info.changed_files or {}) do
    table.insert(all_targets, rel)
  end
  for _, rel in ipairs(change_info.deleted_files or {}) do
    table.insert(all_targets, rel)
  end
  for _, rel in ipairs(all_targets) do
    if not rel:match('^%.coagent/') and not rel:find('%.%.', 1, false) then
      local abs = handle.root .. '/' .. rel
      local live_data = read_bytes(abs)
      local live_hash = live_data ~= nil and vim.fn.sha256(live_data) or nil
      if live_hash ~= base[rel] then
        table.insert(conflicts, rel)
      end
      local buf = util.find_buf(abs)
      if buf and vim.bo[buf].modified then
        table.insert(unsaved, rel)
      end
    end
  end
  return conflicts, unsaved
end

--- Apply verified changes from an isolated rescue/graph branch to the live workspace.
--- Transactional & conflict-safe:
---   1. Refuses if any target file in `handle.root` diverged on disk since the
---      snapshot baseline OR has unsaved edits in a Neovim buffer (unless `opts.force == true`).
---   2. Records pre-apply snapshots of every touched file and AUTOMATICALLY ROLLS
---      BACK every already-written/deleted file if an I/O error occurs mid-apply.
---   3. Returns a `rollback()` closure in `meta` so multi-branch callers can roll
---      back earlier branches atomically if a subsequent branch fails.
---@param handle table
---@param change_info {changed_files:string[], deleted_files:string[]}?
---@param opts {force:boolean?, backup:boolean?, backup_dir:string?, write_fn:fun(path:string, data:string):boolean?}?
---@return boolean ok, string? err, table? meta
function M.apply_to_live(handle, change_info, opts)
  opts = opts or {}
  if not handle or not handle.dir or not handle.root then
    return false, 'invalid worktree handle'
  end
  change_info = change_info or M.changes(handle)

  -- Pre-flight conflict check: refuse if live workspace diverged OR has unsaved buffers
  if not opts.force then
    local conflicts, unsaved = M.check_live_conflicts(handle, change_info)
    if #unsaved > 0 then
      return false, 'live_unsaved_buffer: unsaved buffer(s) in live workspace (' .. table.concat(unsaved, ', ') .. ')'
    end
    if #conflicts > 0 then
      return false, 'live_conflict: live workspace modified since snapshot (' .. table.concat(conflicts, ', ') .. ')'
    end
  end

  local writer = opts.write_fn or write_bytes
  local backup_dir = nil
  local function backup_live(rel, live_data)
    if opts.backup == false or live_data == nil then
      return
    end
    if not backup_dir then
      backup_dir = opts.backup_dir or string.format('%s/coagent/rescue_backups/%d', vim.fn.stdpath('state'), uv.hrtime())
    end
    write_bytes(backup_dir .. '/' .. rel, live_data)
  end

  local undo_log = {} -- { { path, existed, data } }
  local function rollback()
    for i = #undo_log, 1, -1 do
      local rec = undo_log[i]
      if rec.existed then
        write_bytes(rec.path, rec.data)
      else
        pcall(os.remove, rec.path)
      end
    end
  end

  for _, rel in ipairs(change_info.changed_files or {}) do
    if not rel:match('^%.coagent/') and not rel:find('%.%.', 1, false) then
      local data = read_bytes(handle.dir .. '/' .. rel)
      if data ~= nil then
        local dst = handle.root .. '/' .. rel
        local prev = read_bytes(dst)
        backup_live(rel, prev)
        table.insert(undo_log, { path = dst, existed = prev ~= nil, data = prev })
        if not writer(dst, data) then
          rollback()
          return false, 'apply_failed_rolled_back: failed to write ' .. rel, { rolled_back = true, backup_dir = backup_dir }
        end
      end
    end
  end
  for _, rel in ipairs(change_info.deleted_files or {}) do
    if not rel:match('^%.coagent/') and not rel:find('%.%.', 1, false) then
      local dst = handle.root .. '/' .. rel
      local prev = read_bytes(dst)
      backup_live(rel, prev)
      table.insert(undo_log, { path = dst, existed = prev ~= nil, data = prev })
      local ok_rm = pcall(os.remove, dst)
      if not ok_rm then
        rollback()
        return false, 'apply_failed_rolled_back: failed to remove ' .. rel, { rolled_back = true, backup_dir = backup_dir }
      end
    end
  end
  return true, nil, { backup_dir = backup_dir, rollback = rollback }
end

--- Remove isolated worktree / temporary directory cleanly.
---@param handle table?
function M.cleanup(handle)
  if not handle or not handle.dir or handle._cleaned then
    return
  end
  handle._cleaned = true
  if handle.is_git and handle.root then
    pcall(run_git, handle.root, { 'worktree', 'remove', '--force', handle.dir })
  end
  if uv.fs_stat(handle.dir) then
    pcall(vim.fn.delete, handle.dir, 'rf')
  end
end

return M
