--- Workspace boundary checks.
---
--- Every path coming from the model goes through `Workspace:check()`. The real
--- path (symlinks resolved) of the target, or of its nearest existing parent for
--- files that do not exist yet, must be inside the real workspace root.
---@class Coagent.Workspace
---@field root string real path of the workspace root
local Workspace = {}
Workspace.__index = Workspace

--- coagent's own folder in the repository (/delegate bundles with
--- delegate.location = 'repo', optionally the ledger). It is never listed,
--- searched, scanned or sent, and the agent cannot write into it.
Workspace.INTERNAL = '.coagent'
--- git pathspec that leaves it out of diffs, status and file lists
--- (relative to the workspace root, the cwd of coagent's git calls).
Workspace.GIT_EXCLUDE = ':(exclude).coagent'

--- `-- <the whole repository> <minus .coagent>` for git diff / status;
--- `here` = the cwd's tree instead (ls-files, whose paths are cwd-relative).
---@param here boolean?
---@return string[]
function Workspace.git_pathspec(here)
  return { '--', here and '.' or ':/', Workspace.GIT_EXCLUDE }
end

--- Is `rel` (relative to the root) inside coagent's own folder?
---@param rel string?
---@return boolean
function Workspace.is_internal(rel)
  rel = (rel or ''):gsub('^%./', '')
  return rel == Workspace.INTERNAL or vim.startswith(rel, Workspace.INTERNAL .. '/')
end

--- Detect the workspace root: git toplevel of `dir`, or `dir` itself.
---@param dir string?
---@return string
function Workspace.detect_root(dir)
  dir = dir or vim.fn.getcwd()
  local git = vim.fs.find('.git', { path = dir, upward = true })[1]
  if not git then
    local real = vim.uv.fs_realpath(dir)
    if real and real ~= dir then
      git = vim.fs.find('.git', { path = real, upward = true })[1]
    end
  end
  local root = git and vim.fs.dirname(git) or dir
  return vim.uv.fs_realpath(root) or root
end

---@param root string
---@param opts {protected_globs:string[]?, writable_globs:string[]?, remote_roots:string[]?}?
function Workspace.new(root, opts)
  opts = opts or {}
  local real = vim.uv.fs_realpath(root) or vim.fs.normalize(root)
  local self = setmetatable({ root = real, protected = {}, writable = {}, remote_roots = {} }, Workspace)
  local ok_g, gerr = self:set_globs(opts)
  if not ok_g then
    error('invalid workspace glob configuration: ' .. tostring(gerr), 2)
  end
  if opts.remote_roots then
    self:set_remote_roots(opts.remote_roots)
  end
  return self
end

--- Validate and compile a glob list into `{ glob, lpeg }` entries without mutating state.
---@param list any
---@param label string?
---@return table[]? compiled, string? err
function Workspace.compile_globs(list, label)
  label = label or 'globs'
  if list == nil then
    return {}, nil
  end
  if type(list) ~= 'table' then
    return nil, string.format('%s must be a list of glob strings, got %s', label, type(list))
  end
  local n = 0
  for k in pairs(list) do
    if type(k) ~= 'number' or k < 1 or math.floor(k) ~= k then
      return nil, string.format('%s must be a list of glob strings (unexpected key %q)', label, tostring(k))
    end
    n = n + 1
  end
  if n ~= #list then
    return nil, string.format('%s must be a contiguous list of glob strings', label)
  end
  local out = {}
  for i, g in ipairs(list) do
    if type(g) ~= 'string' then
      return nil, string.format('%s[%d] must be a string, got %s', label, i, type(g))
    end
    local ok, lpeg = pcall(vim.glob.to_lpeg, g)
    if not ok or not lpeg then
      return nil, string.format('invalid glob pattern in %s[%d] (%q): %s', label, i, g, tostring(lpeg))
    end
    table.insert(out, { glob = g, lpeg = lpeg })
  end
  return out, nil
end

--- Atomically re-compile protected/writable glob matchers from updated config.
--- Leaves existing matchers untouched if any pattern is invalid.
---@param opts {protected_globs:string[]?, writable_globs:string[]?}?
---@return boolean ok, string? err
function Workspace:set_globs(opts)
  opts = opts or {}
  local prot, perr = Workspace.compile_globs(opts.protected_globs, 'auto.protected_globs')
  if not prot then
    return false, perr
  end
  local writ, werr = Workspace.compile_globs(opts.writable_globs, 'auto.writable_globs')
  if not writ then
    return false, werr
  end
  self.protected = prot
  self.writable = writ
  return true, nil
end

--- Register remote workspace root path(s) for an attached shared terminal
--- (e.g. CIFS / NFS / Samba where remote `/home/user/proj` is the same
--- directory as local `/Volumes/share/proj`). Pass nil or {} to clear.
---@param roots string|string[]|nil
function Workspace:set_remote_roots(roots)
  local list = {}
  local seen = {}
  local items = type(roots) == 'string' and { roots } or (type(roots) == 'table' and roots or {})
  for _, r in ipairs(items) do
    if type(r) == 'string' then
      local norm = (vim.fs.normalize(vim.trim(r)):gsub('/+$', ''))
      if norm:sub(1, 1) == '/' and norm ~= '' and norm ~= '/' and norm ~= self.root and not seen[norm] then
        seen[norm] = true
        table.insert(list, norm)
      end
    end
  end
  -- Longest prefix first so more specific roots match deterministically.
  table.sort(list, function(a, b)
    return #a > #b
  end)
  self.remote_roots = list
end

--- Translate a remote absolute path under a registered shared remote root to
--- the corresponding local workspace path. Normalizes first so `..` traversal
--- escaping the remote root is never mapped inside the workspace.
---@param path string
---@return string?
function Workspace:map_remote(path)
  if not self.remote_roots or #self.remote_roots == 0 then
    return nil
  end
  if type(path) ~= 'string' or path:sub(1, 1) ~= '/' then
    return nil
  end
  local norm = (vim.fs.normalize(path):gsub('/+$', ''))
  if norm == '' then
    norm = '/'
  end
  for _, r in ipairs(self.remote_roots) do
    if norm == r then
      return self.root
    elseif vim.startswith(norm, r .. '/') then
      return self.root .. norm:sub(#r + 1)
    end
  end
  return nil
end

local function is_within(path, root)
  return path == root or vim.startswith(path, root == '/' and '/' or (root .. '/'))
end

--- Real path of `path`, resolving symlinks of the nearest existing ancestor.
---@param path string absolute, normalized
---@return string
local function real_path(path)
  local real = vim.uv.fs_realpath(path)
  if real then
    return real
  end
  -- Walk up to the nearest existing ancestor, then re-append the rest.
  local rest = {}
  local cur = path
  while cur and cur ~= '' do
    local parent = vim.fs.dirname(cur)
    table.insert(rest, 1, vim.fs.basename(cur))
    local r = vim.uv.fs_realpath(parent)
    if r then
      return vim.fs.normalize(r .. '/' .. table.concat(rest, '/'))
    end
    if parent == cur then
      break
    end
    cur = parent
  end
  return path
end

--- Absolute normalized path (not symlink-resolved).
---@param path string
---@param base string?
---@return string
function Workspace:abspath(path, base)
  path = vim.trim(tostring(path or ''))
  if path == '' or path == '.' then
    return base or self.root
  end
  if path:sub(1, 7) == 'file://' then
    path = path:sub(8)
  end
  if path:sub(1, 1) == '~' then
    path = vim.fs.normalize(path)
  end
  if path:sub(1, 1) ~= '/' then
    path = (base or self.root) .. '/' .. path
  else
    local mapped = self:map_remote(path)
    if mapped then
      return vim.fs.normalize(mapped)
    end
  end
  return vim.fs.normalize(path)
end

---@class Coagent.PathInfo
---@field abs string
---@field real string
---@field rel string path relative to root (or absolute when outside)
---@field inside boolean
---@field exists boolean
---@field is_dir boolean
---@field protected string? matching protected glob
---@field writable boolean matches writable globs (or no writable globs configured)

--- Inspect a path.
---@param path string
---@param base string?
---@return Coagent.PathInfo
function Workspace:check(path, base)
  local abs = self:abspath(path, base)
  local real = real_path(abs)
  local inside = is_within(real, self.root)
  local rel = inside and (real == self.root and '.' or real:sub(#self.root + 2)) or real
  local stat = vim.uv.fs_stat(real)
  local info = {
    abs = abs,
    real = real,
    rel = rel,
    inside = inside,
    exists = stat ~= nil,
    is_dir = stat ~= nil and stat.type == 'directory',
    writable = #self.writable == 0,
  }
  if inside then
    for _, p in ipairs(self.protected) do
      if p.lpeg:match(rel) then
        info.protected = p.glob
        break
      end
    end
    for _, w in ipairs(self.writable) do
      if w.lpeg:match(rel) then
        info.writable = true
        break
      end
    end
  end
  -- A symlinked path that *looks* inside but resolves outside is reported as outside.
  if not inside and is_within(abs, self.root) then
    info.symlink_escape = true
  end
  return info
end

--- Relative display path.
---@param abs string
---@return string
function Workspace:display(abs)
  if is_within(abs, self.root) then
    return abs == self.root and '.' or abs:sub(#self.root + 2)
  end
  return vim.fn.fnamemodify(abs, ':~')
end

return Workspace
