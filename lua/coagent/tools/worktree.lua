--- Isolated workspace snapshots (Git worktree or non-Git temp copy) for
--- closed-loop counterfactual branching rollouts (Method C) and isolated
--- Task Graph node execution.
---
--- Guarantees:
---   * Never mutates the live working tree, git index, or open Neovim buffers.
---   * Captures HEAD + staged/unstaged diff + untracked workspace files so the
---     branch starts from the same observable filesystem state.
---   * Explicitly tags comparability: 'exact' | 'approximate' | 'incomparable'.
---   * Always cleans up worktrees/temp directories via handle:cleanup().
---
--- Security Boundary (IMPORTANT):
---   * Git worktrees provide CHANGE ISOLATION (branch edits never affect live
---     files until verified and atomically adopted), NOT secret/read isolation
---     from Git object history: `git worktree` shares `.git/objects`, so secrets
---     previously committed to Git history remain readable via Git commands even
---     after protected working-tree files are scrubbed. For repositories with
---     committed secrets or strict secret isolation requirements, restrict
---     external runtimes via `runtime.project_policies`.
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

local function is_exec_mode(mode)
  return type(mode) == 'number' and (math.floor(mode / 64) % 2 == 1)
end

local function mode_tag_from_stat(st)
  return (st and is_exec_mode(st.mode)) and '100755' or '100644'
end

--- Toggle ONLY execute bits relative to an existing permission mask without ever
--- widening read/write access (e.g. `0600` + `+x` -> `0700`, `0644` + `+x` -> `0755`,
--- `0700` + `-x` -> `0600`).
---@param prev_perm integer 9-bit permission mask (0..0777)
---@param make_exec boolean
---@return integer
local function toggle_exec_bits(prev_perm, make_exec)
  local p = prev_perm % 512
  local owner_r = math.floor(p / 256) % 2 == 1
  local group_r = math.floor(p / 32) % 2 == 1
  local other_r = math.floor(p / 4) % 2 == 1
  -- Strip existing execute bits (0111 = 64 + 8 + 1)
  local owner_x = math.floor(p / 64) % 2
  local group_x = math.floor(p / 8) % 2
  local other_x = p % 2
  local base = p - (owner_x * 64) - (group_x * 8) - other_x
  if not make_exec then
    return base
  end
  local add = 64 -- owner +x
  if group_r then
    add = add + 8
  end
  if other_r then
    add = add + 1
  end
  return base + add
end

--- Compute the target live permission mode for a changed file so existing files
--- NEVER have their permissions silently loosened (e.g. `0600` -> `0644` from
--- Git worktree checkout). Only updates execute bits when the executable bit
--- actually changed relative to the worktree baseline.
---@param prev_st table?
---@param src_st table?
---@param base_hash string?
---@return integer? target_perm, boolean mode_changed
local function compute_target_mode(prev_st, src_st, base_hash)
  if not src_st or type(src_st.mode) ~= 'number' then
    return nil, false
  end
  if not prev_st or type(prev_st.mode) ~= 'number' then
    -- Brand new file in live workspace: adopt worktree file mode
    return src_st.mode % 512, true
  end
  local prev_perm = prev_st.mode % 512
  local src_exec = is_exec_mode(src_st.mode)
  if type(base_hash) == 'string' then
    local base_exec = vim.endswith(base_hash, ':100755')
    if src_exec == base_exec then
      -- No executable-bit change requested: preserve existing live mode strictly!
      return prev_perm, false
    end
    local next_perm = toggle_exec_bits(prev_perm, src_exec)
    return next_perm, next_perm ~= prev_perm
  end
  local prev_exec = is_exec_mode(prev_perm)
  if src_exec == prev_exec then
    return prev_perm, false
  end
  local next_perm = toggle_exec_bits(prev_perm, src_exec)
  return next_perm, next_perm ~= prev_perm
end

---@param path string
---@param mode number?
---@param chmod_fn function?
---@return boolean ok, string? err
local function apply_file_mode(path, mode, chmod_fn)
  if type(mode) ~= 'number' then
    return true, nil
  end
  if uv.fs_lstat(path) == nil then
    return true, nil
  end
  local fn = chmod_fn or uv.fs_chmod
  local ok_call, res, err = pcall(fn, path, mode % 512)
  if not ok_call then
    return false, tostring(res)
  end
  if res == nil or res == false then
    return false, tostring(err or 'chmod failed')
  end
  return true, nil
end

local function write_bytes(path, data, mode)
  local parent = vim.fs.dirname(path)
  if parent and parent ~= '' and not uv.fs_stat(parent) then
    vim.fn.mkdir(parent, 'p')
  end
  local fd, oerr = io.open(path, 'wb')
  if not fd then
    return false, oerr or 'open failed'
  end
  local ok_w, werr = fd:write(data)
  local ok_c, cerr = fd:close()
  if not ok_w or not ok_c then
    return false, werr or cerr or 'write/close failed'
  end
  if mode ~= nil then
    local ok_m, merr = apply_file_mode(path, mode)
    if not ok_m then
      return false, merr
    end
  end
  return true, nil
end

local function effective_ws_opts(ws_opts)
  if ws_opts then
    return ws_opts
  end
  local ok_cfg, cfg_mod = pcall(require, 'coagent.config')
  local auto_cfg = ok_cfg and cfg_mod.options and cfg_mod.options.auto or nil
  if auto_cfg then
    return {
      protected_globs = auto_cfg.protected_globs,
      writable_globs = auto_cfg.writable_globs,
    }
  end
  return nil
end

--- Validate a relative path inside `ws_root` BEFORE reading it into a worktree
--- snapshot (P0-3): uses `uv.fs_lstat` across EVERY path segment to reject
--- symlinks (parent dir or target), non-regular files, workspace escapes, and
--- protected paths symmetrically with `validate_apply_path()`.
---@param ws_root string
---@param rel string
---@param ws_opts table?
---@param live_ws Coagent.Workspace?
---@return boolean ok, string? err, table? lstat_info
local function validate_source_file(ws_root, rel, ws_opts, live_ws)
  if type(rel) ~= 'string' or rel == '' then
    return false, 'invalid_path: empty path'
  end
  if rel:sub(1, 1) == '/' or rel:match('^%a:[/\\]') then
    return false, 'invalid_path: absolute path refused (' .. rel .. ')'
  end
  local segs = vim.split(rel, '/', { plain = true })
  if #segs == 0 or segs[1] == '.coagent' or segs[1] == '.git' then
    return false, 'protected_path: internal directory (' .. rel .. ')'
  end
  local cur = ws_root
  local last_st = nil
  for idx, seg in ipairs(segs) do
    if seg == '' or seg == '.' or seg == '..' or seg:find('\\', 1, true) then
      return false, 'invalid_path: unsafe segment (' .. rel .. ')'
    end
    cur = cur .. '/' .. seg
    local lst = uv.fs_lstat(cur)
    if not lst then
      return false, 'missing: ' .. rel
    end
    if lst.type == 'link' then
      return false, 'symlink_escape: refusing to snapshot symlink (' .. rel .. ')'
    end
    if idx < #segs and lst.type ~= 'directory' then
      return false, 'invalid_path: non-directory parent (' .. rel .. ')'
    end
    if idx == #segs and lst.type ~= 'file' then
      return false, 'invalid_path: non-regular file (' .. rel .. ': ' .. tostring(lst.type) .. ')'
    end
    last_st = lst
  end
  if not live_ws then
    local Workspace = require('coagent.tools.workspace')
    live_ws = Workspace.new(ws_root, effective_ws_opts(ws_opts))
  end
  local info = live_ws:check(rel)
  if not info or not info.inside then
    return false, 'workspace_escape: source outside workspace (' .. rel .. ')'
  end
  if info.symlink_escape then
    return false, 'symlink_escape: source resolves outside workspace (' .. rel .. ')'
  end
  if info.protected then
    return false, 'protected_path: refusing to snapshot protected file (' .. rel .. ')'
  end
  return true, nil, last_st
end

local function walk_files(root, rel_prefix, acc, state, live_ws)
  local dir = rel_prefix == '' and root or (root .. '/' .. rel_prefix)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if not SKIP_DIRS[name] then
      local rel = rel_prefix == '' and name or (rel_prefix .. '/' .. name)
      local abs = root .. '/' .. rel
      -- Always lstat so symlinks to directories or external files are NEVER traversed/copied!
      local st = uv.fs_lstat(abs)
      if st and st.type == 'directory' then
        walk_files(root, rel, acc, state, live_ws)
      elseif st and st.type == 'file' then
        if not live_ws or (validate_source_file(root, rel, nil, live_ws)) then
          local sz = st.size or 0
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
      local Workspace = require('coagent.tools.workspace')
      local live_ws = Workspace.new(norm, effective_ws_opts(opts.ws_opts))
      local untracked = {}
      local untracked_modes = {}
      local bytes, count, truncated = 0, 0, false
      for _, rel in ipairs(vim.split(unt, '\n', { plain = true, trimempty = true })) do
        local first = rel:match('^([^/]+)')
        if not SKIP_DIRS[first] then
          -- P0-3: Validate with lstat + Workspace:check() BEFORE reading untracked files
          -- so outside symlinks & protected files are NEVER copied into the worktree!
          local ok_src, _, st = validate_source_file(norm, rel, opts.ws_opts, live_ws)
          if ok_src and st and st.type == 'file' then
            local abs = norm .. '/' .. rel
            if count < MAX_COPY_FILES and (bytes + st.size) <= MAX_COPY_BYTES then
              local data = read_bytes(abs)
              if data then
                untracked[rel] = data
                untracked_modes[rel] = st.mode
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
        untracked_modes = untracked_modes,
        comparability = comparability,
        warnings = warnings,
      }
    end
  end

  -- Non-git (or unborn git HEAD): copy workspace files into memory snapshot
  -- (strictly validating every path with lstat + protected_globs)
  local Workspace = require('coagent.tools.workspace')
  local live_ws = Workspace.new(norm, effective_ws_opts(opts.ws_opts))
  local rels, state = {}, { count = 0, bytes = 0, truncated = false }
  walk_files(norm, '', rels, state, live_ws)
  local files = {}
  local file_modes = {}
  for _, rel in ipairs(rels) do
    local abs = norm .. '/' .. rel
    local data = read_bytes(abs)
    if data then
      files[rel] = data
      local st = uv.fs_lstat(abs)
      file_modes[rel] = st and st.mode or nil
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
    file_modes = file_modes,
    comparability = comparability,
    warnings = warnings,
  }
end

local function hash_file_or_sig(abs, st)
  st = st or uv.fs_lstat(abs)
  if not st or st.type ~= 'file' then
    return nil, false
  end
  local mtag = ':' .. mode_tag_from_stat(st)
  if (st.size or 0) <= MAX_COPY_BYTES then
    local data = read_bytes(abs)
    if data ~= nil then
      return vim.fn.sha256(data) .. mtag, false
    end
  end
  -- File larger than in-memory hash cap: use deterministic git blob hash if available, else metadata signature
  local ok_g, out = run_git(vim.fs.dirname(abs), { 'hash-object', '--', abs })
  if ok_g and vim.trim(out) ~= '' then
    return 'git:' .. vim.trim(out) .. mtag, false
  end
  local mt = st.mtime or {}
  return string.format('meta:%d:%d.%d%s', st.size or 0, mt.sec or 0, mt.nsec or 0, mtag), true
end

--- Enumerate ALL git tracked files in HEAD with their exact blob SHA-1 and
--- executable mode (`'git:<sha>:100644|100755'`) in one uncapped call
--- (`git ls-tree -r -z HEAD`) — handles arbitrarily large files (>10MB) with
--- zero file-content I/O! Also returns tracked symlink paths so `M.create()`
--- can scrub symlinks out of the isolated worktree.
---@param dir string
---@return boolean ok, table<string, string> blobs, string[] symlinks
local function git_head_blobs(dir)
  local ok, out = run_git(dir, { 'ls-tree', '-r', '-z', 'HEAD' })
  if not ok then
    return false, {}, {}
  end
  local blobs = {}
  local symlinks = {}
  local i, len = 1, #out
  while i <= len do
    local nul = out:find('\0', i, true)
    if not nul then
      break
    end
    local entry = out:sub(i, nul - 1)
    i = nul + 1
    local tab = entry:find('\t', 1, true)
    if tab then
      local meta = entry:sub(1, tab - 1)
      local rel = entry:sub(tab + 1)
      local mode, typ, sha = meta:match('^(%S+)%s+(%S+)%s+(%S+)$')
      if typ == 'blob' and rel ~= '' then
        if mode == '120000' then
          table.insert(symlinks, rel)
        else
          local mtag = (mode == '100755') and '100755' or '100644'
          blobs[rel] = 'git:' .. sha .. ':' .. mtag
        end
      end
    end
  end
  return true, blobs, symlinks
end

local function git_blob_hash(abs, dir_hint, st)
  local cwd = dir_hint or vim.fs.dirname(abs)
  local ok_g, out = run_git(cwd, { 'hash-object', '--', abs })
  if ok_g and vim.trim(out) ~= '' then
    st = st or uv.fs_lstat(abs)
    return 'git:' .. vim.trim(out) .. ':' .. mode_tag_from_stat(st)
  end
  return nil
end

--- Collect ALL paths differing from `orig_head` (including renames via
--- `--no-renames`, executable mode changes via `-c core.fileMode=true`, and
--- changes committed inside the worktree after creation!) PLUS untracked files.
---@param dir string
---@param orig_head string
---@return boolean ok, string[] paths
local function git_changed_and_untracked_since(dir, orig_head)
  local paths, seen = {}, {}
  local function add_z(out)
    local i, len = 1, #out
    while i <= len do
      local nul = out:find('\0', i, true)
      if not nul then
        break
      end
      local p = out:sub(i, nul - 1)
      i = nul + 1
      if p ~= '' and not seen[p] then
        seen[p] = true
        table.insert(paths, p)
      end
    end
  end
  local ok_d, out_d = run_git(dir, {
    '-c', 'core.fileMode=true',
    'diff', '--no-renames', '--name-only', '-z', orig_head, '--', '.', ':(exclude).coagent',
  })
  if not ok_d then
    return false, {}
  end
  add_z(out_d)
  local ok_u, out_u = run_git(dir, { 'ls-files', '--others', '--exclude-standard', '-z', '--', '.', ':(exclude).coagent' })
  if not ok_u then
    return false, {}
  end
  add_z(out_u)
  return true, paths
end

--- Parse `git status --porcelain=v1 -z --untracked-files=all` into unique relative paths.
---@param dir string
---@return boolean ok, string[] paths
local function git_status_paths(dir)
  local ok, out = run_git(dir, { 'status', '--porcelain=v1', '-z', '--untracked-files=all', '--', '.', ':(exclude).coagent' })
  if not ok then
    return false, {}
  end
  local paths, seen = {}, {}
  local i, len = 1, #out
  while i <= len do
    local nul = out:find('\0', i, true)
    if not nul then
      break
    end
    local entry = out:sub(i, nul - 1)
    i = nul + 1
    if #entry >= 4 then
      local xy = entry:sub(1, 2)
      local p = entry:sub(4)
      if p ~= '' and not seen[p] then
        seen[p] = true
        table.insert(paths, p)
      end
      -- Rename / copy entries emit a second NUL-terminated original path
      if xy:find('R', 1, true) or xy:find('C', 1, true) then
        local nul2 = out:find('\0', i, true)
        if nul2 then
          local orig = out:sub(i, nul2 - 1)
          i = nul2 + 1
          if orig ~= '' and not seen[orig] then
            seen[orig] = true
            table.insert(paths, orig)
          end
        end
      end
    end
  end
  return true, paths
end

--- Strictly validate a relative path before reading from worktree or writing/deleting
--- in the live workspace:
---   * Rejects absolute paths, `..` traversal, `.coagent/`, `.git/`
---   * Rejects ANY symlink in parent directories or final target (both src and dst)
---   * Enforces `Workspace:check()` (`inside`, `not symlink_escape`, `not protected`)
---   * Rejects non-regular file types (symlinks, directories, devices, fifos)
---@param live_root string
---@param wt_dir string
---@param rel string
---@param is_delete boolean
---@param ws_opts table?
---@return boolean ok, string? err
local function validate_apply_path(live_root, wt_dir, rel, is_delete, ws_opts)
  if type(rel) ~= 'string' or rel == '' then
    return false, 'invalid_path: empty path'
  end
  if rel:sub(1, 1) == '/' or rel:match('^%a:[/\\]') then
    return false, 'invalid_path: absolute path refused (' .. rel .. ')'
  end
  local segs = vim.split(rel, '/', { plain = true })
  if #segs == 0 then
    return false, 'invalid_path: empty segments (' .. rel .. ')'
  end
  if segs[1] == '.coagent' or segs[1] == '.git' then
    return false, 'protected_path: refusing to mutate internal directory (' .. rel .. ')'
  end
  for _, seg in ipairs(segs) do
    if seg == '' or seg == '.' or seg == '..' or seg:find('\\', 1, true) then
      return false, 'invalid_path: unsafe path segment (' .. rel .. ')'
    end
  end

  -- Check every component in live_root (and wt_dir for non-delete) via lstat to block symlinks!
  local cur_live = live_root
  local cur_wt = wt_dir
  for idx, seg in ipairs(segs) do
    cur_live = cur_live .. '/' .. seg
    local lst = uv.fs_lstat(cur_live)
    if lst then
      if lst.type == 'link' then
        return false, 'symlink_escape: refusing to apply through live symlink (' .. rel .. ')'
      end
      if idx < #segs and lst.type ~= 'directory' then
        return false, 'invalid_path: non-directory parent in live workspace (' .. rel .. ')'
      end
      if idx == #segs and lst.type ~= 'file' then
        return false, 'invalid_path: live target is not a regular file (' .. rel .. ': ' .. tostring(lst.type) .. ')'
      end
    end
    if not is_delete then
      cur_wt = cur_wt .. '/' .. seg
      local wst = uv.fs_lstat(cur_wt)
      if not wst then
        return false, 'invalid_path: worktree source missing (' .. rel .. ')'
      end
      if wst.type == 'link' then
        return false, 'symlink_escape: refusing to copy symlink from worktree (' .. rel .. ')'
      end
      if idx < #segs and wst.type ~= 'directory' then
        return false, 'invalid_path: non-directory parent in worktree (' .. rel .. ')'
      end
      if idx == #segs and wst.type ~= 'file' then
        return false, 'invalid_path: worktree source is not a regular file (' .. rel .. ': ' .. tostring(wst.type) .. ')'
      end
    end
  end

  -- Enforce coagent Workspace boundary + protected_globs + realpath containment
  local Workspace = require('coagent.tools.workspace')
  local eff_opts = ws_opts
  if not eff_opts then
    local ok_cfg, cfg_mod = pcall(require, 'coagent.config')
    local auto_cfg = ok_cfg and cfg_mod.options and cfg_mod.options.auto or nil
    if auto_cfg then
      eff_opts = {
        protected_globs = auto_cfg.protected_globs,
        writable_globs = auto_cfg.writable_globs,
      }
    end
  end
  local live_ws = Workspace.new(live_root, eff_opts)
  local info = live_ws:check(rel)
  if not info or not info.inside then
    return false, 'workspace_escape: target path outside live workspace (' .. rel .. ')'
  end
  if info.symlink_escape then
    return false, 'symlink_escape: target resolves outside live workspace (' .. rel .. ')'
  end
  if info.protected then
    return false, 'protected_path: refusing to mutate protected file (' .. rel .. ')'
  end
  return true, nil
end

local function hash_workspace(dir)
  local rels, state = {}, { count = 0, bytes = 0, truncated = false }
  walk_files(dir, '', rels, state)
  local hashes = {}
  for _, rel in ipairs(rels) do
    local abs = dir .. '/' .. rel
    local data = read_bytes(abs)
    if data ~= nil then
      local st = uv.fs_lstat(abs)
      hashes[rel] = vim.fn.sha256(data) .. ':' .. mode_tag_from_stat(st)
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
  local eff_ws_opts = effective_ws_opts(opts.ws_opts)
  local snap = opts.snapshot or M.snapshot(norm, { ws_opts = eff_ws_opts })
  if snap.comparability == 'incomparable' then
    return nil, snap.reason or 'incomparable_environment'
  end

  local base = opts.base_dir or (vim.fn.stdpath('state') .. '/coagent/worktrees')
  vim.fn.mkdir(base, 'p')
  local wt_dir = string.format('%s/branch-%d', base, uv.hrtime())
  local comparability = snap.comparability or 'exact'
  local warnings = vim.deepcopy(snap.warnings or {})
  local Workspace = require('coagent.tools.workspace')
  local live_ws = Workspace.new(norm, eff_ws_opts)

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
        write_bytes(wt_dir .. '/' .. rel, data, snap.untracked_modes and snap.untracked_modes[rel] or nil)
      end

      -- P0-2 & Round-4 P1-3: Scrub ANY protected files (even git-tracked `.env`,
      -- custom `protected_globs` inside `SKIP_DIRS` such as `build/private.txt`,
      -- and escaping/tracked symlinks!) from `wt_dir` BEFORE exposing the worktree
      -- to any runtime, verify removal succeeded (fail closed if not!), and record
      -- scrubbed paths in `excluded_protected` so `M.changes()` never reports them deleted!
      local ok_ht, head_blobs, head_symlinks = git_head_blobs(wt_dir)
      local ok_gs, base_git_paths = git_status_paths(wt_dir)
      local excluded_protected = {}
      local candidate_all = {}
      for rel in pairs(head_blobs or {}) do
        candidate_all[rel] = true
      end
      for _, rel in ipairs(head_symlinks or {}) do
        candidate_all[rel] = true
      end
      for _, rel in ipairs(base_git_paths or {}) do
        candidate_all[rel] = true
      end
      for rel in pairs(snap.untracked or {}) do
        candidate_all[rel] = true
      end
      for rel in pairs(candidate_all) do
        local first = rel:match('^([^/]+)')
        -- Never skip `SKIP_DIRS` here! Only internal `.git`/`.coagent` are excluded from scrubbing.
        if first ~= '.git' and first ~= '.coagent' then
          local info = live_ws:check(rel)
          local wst = uv.fs_lstat(wt_dir .. '/' .. rel)
          -- Note: `info.protected` is the matching glob STRING (truthy), NOT boolean `true`!
          local is_unsafe = (not info) or (not info.inside) or (info.protected ~= nil) or (info.symlink_escape == true) or (wst and wst.type == 'link')
          if is_unsafe and wst ~= nil then
            local ok_rm, rm_err = os.remove(wt_dir .. '/' .. rel)
            if not ok_rm or uv.fs_lstat(wt_dir .. '/' .. rel) ~= nil then
              pcall(M.cleanup, { dir = wt_dir, root = norm, is_git = true })
              return nil, 'failed_to_scrub_protected_file: ' .. rel .. ' (' .. tostring(rm_err or 'file still exists') .. ')'
            end
            excluded_protected[rel] = true
          end
        end
      end

      -- P1-1 & Round-7 P1-2: Unified Git blob SHA-1 + mode baseline (`'git:<sha1>:<mode>'`)
      -- for ALL files (1..N, >400, >10MB), AND sync live workspace POSIX permissions
      -- (e.g. `0600`) onto checked-out worktree files at creation time so in-worktree
      -- renames + edits (`mv` + edit) naturally preserve restricted permissions!
      local base_hashes = {}
      local baseline_dirty = {}
      local function sync_live_mode(rel, wt_st)
        local live_st = uv.fs_lstat(norm .. '/' .. rel)
        if live_st and live_st.type == 'file' and wt_st and wt_st.type == 'file' then
          local lperm = type(live_st.mode) == 'number' and (live_st.mode % 512) or nil
          local wperm = type(wt_st.mode) == 'number' and (wt_st.mode % 512) or nil
          if lperm and wperm and lperm ~= wperm then
            pcall(uv.fs_chmod, wt_dir .. '/' .. rel, lperm)
          end
        end
      end
      if ok_ht then
        for rel, bsha in pairs(head_blobs) do
          local first = rel:match('^([^/]+)')
          if not SKIP_DIRS[first] and not excluded_protected[rel] then
            local st = uv.fs_lstat(wt_dir .. '/' .. rel)
            if st and st.type == 'file' then
              sync_live_mode(rel, st)
              base_hashes[rel] = bsha
            end
          end
        end
      end
      if ok_gs then
        for _, rel in ipairs(base_git_paths) do
          local first = rel:match('^([^/]+)')
          if not SKIP_DIRS[first] and not excluded_protected[rel] then
            baseline_dirty[rel] = true
            local st = uv.fs_lstat(wt_dir .. '/' .. rel)
            if st and st.type == 'file' then
              sync_live_mode(rel, st)
              local h = git_blob_hash(wt_dir .. '/' .. rel, wt_dir, st)
              if h then
                base_hashes[rel] = h
              end
            elseif not st then
              base_hashes[rel] = nil
            end
          end
        end
      end
      return {
        dir = wt_dir,
        root = norm,
        is_git = true,
        snapshot = snap,
        ws_opts = eff_ws_opts,
        excluded_protected = excluded_protected,
        baseline_hashes = base_hashes,
        baseline_dirty = baseline_dirty,
        baseline_truncated = (not ok_ht or not ok_gs) or false,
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
    walk_files(norm, '', rels, state, live_ws)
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
    local info = live_ws:check(rel)
    if info and info.inside and not info.protected and not info.symlink_escape then
      write_bytes(wt_dir .. '/' .. rel, data, snap.file_modes and snap.file_modes[rel] or nil)
    end
  end
  local base_hashes, base_trunc = hash_workspace(wt_dir)
  return {
    dir = wt_dir,
    root = norm,
    is_git = false,
    snapshot = snap,
    ws_opts = eff_ws_opts,
    excluded_protected = {},
    baseline_hashes = base_hashes,
    baseline_truncated = base_trunc == true,
    comparability = comparability,
    warnings = warnings,
    cleanup = function(self)
      M.cleanup(self)
    end,
  }
end

--- Compute ONLY files actually modified, created, or deleted by the branch model
--- relative to the post-snapshot baseline (never pre-existing dirty files!).
--- For Git worktrees, diffs directly against the original snapshot commit `snap.head`
--- using `--no-renames` and `core.fileMode=true` (capturing edits, renames,
--- executable mode changes, deletions, >400 files, >10MB files, AND commits made
--- inside the worktree!) using the SINGLE unified Git blob SHA-1 + mode hash!
--- Optional `opts.explicit_paths` allows explicitly requested & verified artifact
--- paths (including `.gitignore`'d outputs) to be considered for adoption without
--- blindly adopting arbitrary Git-ignored files.
---@param handle table
---@param opts {explicit_paths:string[]?}?
---@return {changed_files:string[], deleted_files:string[], diff:string, truncated:boolean}
function M.changes(handle, opts)
  opts = opts or {}
  if not handle or not handle.dir then
    return { changed_files = {}, deleted_files = {}, diff = '', truncated = false }
  end
  local base = handle.baseline_hashes or {}
  local excluded = handle.excluded_protected or {}
  local changed, deleted = {}, {}
  local changed_seen, deleted_seen = {}, {}
  local truncated = false

  local explicit_set = {}
  local explicit_list = {}
  for _, raw_p in ipairs(opts.explicit_paths or {}) do
    if type(raw_p) == 'string' and raw_p ~= '' then
      local norm_p = vim.fs.normalize(raw_p):gsub('^%./', '')
      if norm_p ~= '' and norm_p:sub(1, 1) ~= '/' and not norm_p:find('%.%.', 1, false) then
        local first = norm_p:match('^([^/]+)')
        if first ~= '.git' and first ~= '.coagent' and not explicit_set[norm_p] then
          explicit_set[norm_p] = true
          table.insert(explicit_list, norm_p)
        end
      end
    end
  end

  local function mark_changed(rel)
    if not changed_seen[rel] then
      changed_seen[rel] = true
      table.insert(changed, rel)
    end
  end
  local function mark_deleted(rel)
    if not deleted_seen[rel] then
      deleted_seen[rel] = true
      table.insert(deleted, rel)
    end
  end

  if handle.is_git and handle.snapshot and handle.snapshot.head then
    -- Authoritative uncapped diff against ORIGINAL `snap.head` + untracked + pre-existing dirty
    -- + explicitly verified artifacts (Round-4 P1-2)!
    local ok_du, cpaths = git_changed_and_untracked_since(handle.dir, handle.snapshot.head)
    if ok_du then
      truncated = handle.baseline_truncated == true
      local cand_set = {}
      local cand_list = {}
      local function add_cand(rel)
        if not cand_set[rel] then
          cand_set[rel] = true
          table.insert(cand_list, rel)
        end
      end
      for _, rel in ipairs(cpaths) do
        add_cand(rel)
      end
      for rel in pairs(handle.baseline_dirty or {}) do
        add_cand(rel)
      end
      for _, rel in ipairs(explicit_list) do
        add_cand(rel)
      end

      for _, rel in ipairs(cand_list) do
        local first = rel:match('^([^/]+)')
        local is_explicit = explicit_set[rel] == true
        if first ~= '.git' and first ~= '.coagent' and (is_explicit or not SKIP_DIRS[first]) then
          local abs = handle.dir .. '/' .. rel
          local st = uv.fs_lstat(abs)
          if excluded[rel] and not st then
            -- Intentionally scrubbed protected file: never report as deleted!
          elseif not st then
            if base[rel] ~= nil then
              mark_deleted(rel)
            end
          elseif st.type == 'file' then
            local h = git_blob_hash(abs, handle.dir, st)
            if not h then
              truncated = true
            elseif base[rel] ~= h then
              mark_changed(rel)
            end
          elseif st.type == 'link' then
            mark_changed(rel)
          end
        end
      end
    else
      truncated = true
    end
  else
    -- Non-git workspace: walk + direct lstat verification so truncation NEVER causes false deletes!
    local cur_hashes, cur_trunc = hash_workspace(handle.dir)
    truncated = cur_trunc == true or handle.baseline_truncated == true
    for rel, h in pairs(cur_hashes) do
      if base[rel] ~= h then
        mark_changed(rel)
      end
    end
    for _, rel in ipairs(explicit_list) do
      if cur_hashes[rel] == nil then
        local abs = handle.dir .. '/' .. rel
        local st = uv.fs_lstat(abs)
        if st and st.type == 'file' then
          local h, sig_approx = hash_file_or_sig(abs, st)
          if sig_approx then
            truncated = true
          end
          if base[rel] ~= h then
            mark_changed(rel)
          end
        end
      end
    end
    for rel, bh in pairs(base) do
      if cur_hashes[rel] == nil then
        local abs = handle.dir .. '/' .. rel
        local st = uv.fs_lstat(abs)
        if not st then
          mark_deleted(rel)
        elseif st.type == 'file' then
          local h, sig_approx = hash_file_or_sig(abs, st)
          if sig_approx then
            truncated = true
          end
          if h ~= bh then
            mark_changed(rel)
          end
        end
      end
    end
  end

  table.sort(changed)
  table.sort(deleted)

  local function add_z_renames(out, map)
    local i, len = 1, #out
    while i <= len do
      local nul1 = out:find('\0', i, true)
      if not nul1 then
        break
      end
      local st_code = out:sub(i, nul1 - 1)
      i = nul1 + 1
      local nul2 = out:find('\0', i, true)
      if not nul2 then
        break
      end
      local p1 = out:sub(i, nul2 - 1)
      i = nul2 + 1
      if st_code:sub(1, 1) == 'R' or st_code:sub(1, 1) == 'C' then
        local nul3 = out:find('\0', i, true)
        if not nul3 then
          break
        end
        local p2 = out:sub(i, nul3 - 1)
        i = nul3 + 1
        if p1 ~= '' and p2 ~= '' then
          map[p2] = p1
        end
      end
    end
  end
  local renames = {}
  if handle.is_git and handle.snapshot and handle.snapshot.head and #changed > 0 and #deleted > 0 then
    local ok_rn, out_rn = run_git(handle.dir, {
      'diff', '--find-renames', '--name-status', '-z', handle.snapshot.head, '--', '.', ':(exclude).coagent',
    })
    if ok_rn and out_rn ~= '' then
      add_z_renames(out_rn, renames)
    end
    -- Also detect unstaged/untracked renames (`mv old new`) by matching deleted
    -- baseline blob SHA against newly added file blob SHA!
    local del_by_blob = {}
    for _, drel in ipairs(deleted) do
      local bh = base[drel]
      if type(bh) == 'string' then
        local bsha = bh:match('^git:([^:]+)')
        if bsha and not del_by_blob[bsha] then
          del_by_blob[bsha] = drel
        end
      end
    end
    for _, crel in ipairs(changed) do
      if not renames[crel] and base[crel] == nil then
        local abs = handle.dir .. '/' .. crel
        local st = uv.fs_lstat(abs)
        if st and st.type == 'file' then
          local chash = git_blob_hash(abs, handle.dir, st)
          local csha = type(chash) == 'string' and chash:match('^git:([^:]+)') or nil
          if csha and del_by_blob[csha] then
            renames[crel] = del_by_blob[csha]
          end
        end
      end
    end
  end

  local diff_text = ''
  if handle.is_git and handle.snapshot and handle.snapshot.head and #changed > 0 then
    local args = { 'diff', handle.snapshot.head, '--' }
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
    renames = renames,
    diff = diff_text,
    truncated = truncated,
  }
end

--- Inspect live workspace conflicts (both on-disk drift since snapshot baseline
--- AND unsaved modified Neovim buffers) BEFORE mutating any live file.
--- Uses the EXACT SAME hash algorithm as `handle.baseline_hashes` (`git_blob_hash`
--- for Git worktrees, `hash_file_or_sig` for non-Git) so >400 or >10MB files
--- NEVER suffer false hash-format conflicts!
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
      local lst = uv.fs_lstat(abs)
      local live_hash = nil
      if lst and lst.type == 'file' then
        if handle.is_git then
          live_hash = git_blob_hash(abs, handle.root, lst)
        else
          live_hash = hash_file_or_sig(abs, lst)
        end
      end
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
--- Transactional, path-safe & conflict-safe:
---   1. Refuses incomplete/truncated diffs unless `opts.allow_truncated == true`.
---   2. Validates EVERY path before touching disk: rejects symlink escapes (parent
---      or target), workspace escapes, protected paths, and non-regular files.
---   3. Refuses if any target file in `handle.root` diverged on disk since the
---      snapshot baseline OR has unsaved edits in a Neovim buffer (unless `opts.force == true`).
---   4. Records pre-apply snapshots of every touched file and AUTOMATICALLY ROLLS
---      BACK every already-written/deleted file if an I/O error occurs mid-apply,
---      checking actual return values of both `write_bytes` and `os.remove`.
---   5. Returns a `rollback()` closure in `meta` so multi-branch callers can roll
---      back earlier branches atomically if a subsequent branch fails.
---@param handle table
---@param change_info {changed_files:string[], deleted_files:string[], truncated:boolean?}?
---@param opts {force:boolean?, allow_truncated:boolean?, backup:boolean?, backup_dir:string?, ws_opts:table?, write_fn:fun(path:string, data:string):boolean?}?
---@return boolean ok, string? err, table? meta
function M.apply_to_live(handle, change_info, opts)
  opts = opts or {}
  if not handle or not handle.dir or not handle.root then
    return false, 'invalid worktree handle'
  end
  change_info = change_info or M.changes(handle)

  if change_info.truncated == true and not opts.allow_truncated then
    return false, 'incomplete_worktree_snapshot: refusing to auto-apply truncated worktree diff'
  end

  -- Pre-flight strict path & security validation across ALL targets BEFORE mutating anything!
  local ws_opts = opts.ws_opts or handle.ws_opts
  for _, rel in ipairs(change_info.changed_files or {}) do
    local ok_p, perr = validate_apply_path(handle.root, handle.dir, rel, false, ws_opts)
    if not ok_p then
      return false, perr
    end
  end
  for _, rel in ipairs(change_info.deleted_files or {}) do
    local ok_p, perr = validate_apply_path(handle.root, handle.dir, rel, true, ws_opts)
    if not ok_p then
      return false, perr
    end
  end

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
  local rb_writer = opts.rollback_write_fn or write_bytes
  local remover = opts.remove_fn or os.remove
  local chmodder = opts.chmod_fn or uv.fs_chmod
  local rb_chmodder = opts.rollback_chmod_fn or opts.chmod_fn or uv.fs_chmod
  local backup_dir = nil
  local function backup_live(rel, live_data)
    if opts.backup == false or live_data == nil then
      return
    end
    if not backup_dir then
      backup_dir = opts.backup_dir or string.format('%s/coagent/rescue_backups/%d', vim.fn.stdpath('state'), uv.hrtime())
      vim.fn.mkdir(backup_dir, 'p')
      pcall(uv.fs_chmod, backup_dir, tonumber('700', 8))
    end
    -- Round-6 P1-2: Always write backup files with restricted 0600 permissions!
    local bpath = backup_dir .. '/' .. rel
    local parent = vim.fs.dirname(bpath)
    if parent and parent ~= '' and not uv.fs_stat(parent) then
      vim.fn.mkdir(parent, 'p')
      pcall(uv.fs_chmod, parent, tonumber('700', 8))
    end
    local fd = uv.fs_open(bpath, 'w', tonumber('600', 8))
    if fd then
      pcall(uv.fs_write, fd, live_data, 0)
      pcall(uv.fs_close, fd)
      pcall(uv.fs_chmod, bpath, tonumber('600', 8))
    else
      write_bytes(bpath, live_data, tonumber('600', 8))
    end
  end

  local undo_log = {} -- { { path, existed, data, mode, mode_changed } }
  local function rollback()
    local rb_errors = {}
    for i = #undo_log, 1, -1 do
      local rec = undo_log[i]
      if rec.existed then
        local ok_w, werr = rb_writer(rec.path, rec.data)
        if not ok_w then
          table.insert(rb_errors, 'restore failed: ' .. tostring(rec.path) .. (werr and (' (' .. tostring(werr) .. ')') or ''))
        elseif rec.mode ~= nil then
          local cur_st = uv.fs_lstat(rec.path)
          local cur_perm = cur_st and type(cur_st.mode) == 'number' and (cur_st.mode % 512) or nil
          if rec.mode_changed or cur_perm ~= (rec.mode % 512) or opts.rollback_chmod_fn ~= nil then
            local ok_m, merr = apply_file_mode(rec.path, rec.mode, rb_chmodder)
            if not ok_m then
              table.insert(rb_errors, 'restore chmod failed: ' .. tostring(rec.path) .. (merr and (' (' .. tostring(merr) .. ')') or ''))
            end
          end
        end
      else
        if uv.fs_lstat(rec.path) ~= nil then
          local ok_rm, rm_err = remover(rec.path)
          if not ok_rm then
            table.insert(rb_errors, 'remove failed: ' .. tostring(rec.path) .. ' (' .. tostring(rm_err) .. ')')
          end
        end
      end
    end
    return #rb_errors == 0, rb_errors
  end

  local base_hashes = handle.baseline_hashes or {}
  -- Compute unmatched deleted files once for safe-side permission fallback on ambiguous delete+create
  local matched_deleted = {}
  for _, old_rel in pairs(type(change_info.renames) == 'table' and change_info.renames or {}) do
    matched_deleted[old_rel] = true
  end
  local unmatched_deleted = {}
  for _, drel in ipairs(change_info.deleted_files or {}) do
    if not matched_deleted[drel] then
      table.insert(unmatched_deleted, drel)
    end
  end
  local unmatched_new_count = 0
  for _, crel in ipairs(change_info.changed_files or {}) do
    if base_hashes[crel] == nil and not (type(change_info.renames) == 'table' and change_info.renames[crel]) then
      unmatched_new_count = unmatched_new_count + 1
    end
  end
  local fallback_del_rel = (#unmatched_deleted == 1 and unmatched_new_count == 1) and unmatched_deleted[1] or nil

  for _, rel in ipairs(change_info.changed_files or {}) do
    local src = handle.dir .. '/' .. rel
    local data = read_bytes(src)
    if data == nil then
      local rb_ok, rb_errs = rollback()
      return false,
        (rb_ok and 'apply_failed_rolled_back' or 'apply_failed_rollback_incomplete') .. ': could not read ' .. rel,
        { rolled_back = rb_ok, rollback_ok = rb_ok, rollback_errors = rb_errs, backup_dir = backup_dir }
    end
    local src_st = uv.fs_lstat(src)
    local dst = handle.root .. '/' .. rel
    local prev_st = uv.fs_lstat(dst)
    local prev = read_bytes(dst)
    -- Round-6, Round-7, & Round-8 P1-2: Inherit original file permissions across
    -- confirmed Git/FS renames; on an ambiguous 1-to-1 unmatched delete+create,
    -- take the bitwise intersection of the deleted file's target mode and the new
    -- file's mode so permissions are NEVER widened in EITHER direction
    -- (0600 del + 0644 new -> 0600, AND 0644 del + 0600 new -> 0600)!
    local explicit_rename = type(change_info.renames) == 'table' and change_info.renames[rel] or nil
    local target_mode, mode_changed
    if not prev_st and type(explicit_rename) == 'string' and explicit_rename ~= '' then
      local ren_st = uv.fs_lstat(handle.root .. '/' .. explicit_rename)
      target_mode, mode_changed = compute_target_mode(ren_st, src_st, base_hashes[explicit_rename])
      mode_changed = true
    elseif not prev_st and base_hashes[rel] == nil and fallback_del_rel then
      local del_st = uv.fs_lstat(handle.root .. '/' .. fallback_del_rel)
      local del_target = compute_target_mode(del_st, src_st, base_hashes[fallback_del_rel])
      local new_perm = src_st and type(src_st.mode) == 'number' and (src_st.mode % 512) or nil
      if del_target and new_perm then
        -- 9-bit bitwise AND (never looser than either file)
        local inter, bit_v, a, b = 0, 1, del_target % 512, new_perm % 512
        for _ = 1, 9 do
          if (a % 2 == 1) and (b % 2 == 1) then
            inter = inter + bit_v
          end
          a = math.floor(a / 2)
          b = math.floor(b / 2)
          bit_v = bit_v * 2
        end
        target_mode, mode_changed = inter, true
      else
        target_mode, mode_changed = del_target or new_perm, true
      end
    else
      target_mode, mode_changed = compute_target_mode(prev_st, src_st, base_hashes[rel])
    end
    backup_live(rel, prev)
    table.insert(undo_log, {
      path = dst,
      existed = prev ~= nil,
      data = prev,
      mode = prev_st and prev_st.mode or nil,
      mode_changed = mode_changed,
    })
    local ok_w, werr = writer(dst, data)
    if not ok_w then
      local rb_ok, rb_errs = rollback()
      return false,
        (rb_ok and 'apply_failed_rolled_back' or 'apply_failed_rollback_incomplete') .. ': failed to write ' .. rel .. (werr and (' (' .. tostring(werr) .. ')') or ''),
        { rolled_back = rb_ok, rollback_ok = rb_ok, rollback_errors = rb_errs, backup_dir = backup_dir }
    end
    if target_mode ~= nil then
      local after_st = uv.fs_lstat(dst)
      local after_perm = after_st and type(after_st.mode) == 'number' and (after_st.mode % 512) or nil
      if mode_changed or after_perm ~= target_mode then
        local ok_m, merr = apply_file_mode(dst, target_mode, chmodder)
        if not ok_m then
          local rb_ok, rb_errs = rollback()
          return false,
            (rb_ok and 'apply_failed_rolled_back' or 'apply_failed_rollback_incomplete') .. ': failed to chmod ' .. rel .. (merr and (' (' .. tostring(merr) .. ')') or ''),
            { rolled_back = rb_ok, rollback_ok = rb_ok, rollback_errors = rb_errs, backup_dir = backup_dir }
        end
      end
    end
  end
  for _, rel in ipairs(change_info.deleted_files or {}) do
    local dst = handle.root .. '/' .. rel
    local prev_st = uv.fs_lstat(dst)
    local prev = read_bytes(dst)
    if prev ~= nil or prev_st ~= nil then
      backup_live(rel, prev)
      table.insert(undo_log, { path = dst, existed = prev ~= nil, data = prev, mode = prev_st and prev_st.mode or nil, mode_changed = true })
      local ok_rm, rm_err = remover(dst)
      if not ok_rm then
        local rb_ok, rb_errs = rollback()
        return false,
          (rb_ok and 'apply_failed_rolled_back' or 'apply_failed_rollback_incomplete') .. ': failed to remove ' .. rel .. ' (' .. tostring(rm_err) .. ')',
          { rolled_back = rb_ok, rollback_ok = rb_ok, rollback_errors = rb_errs, backup_dir = backup_dir }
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
