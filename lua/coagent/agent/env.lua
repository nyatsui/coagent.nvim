--- Lightweight, cached workspace runtime environment detection.
--- Detects workspace-local virtual environments (.venv, venv, .conda, env),
--- inherited active environments (VIRTUAL_ENV / CONDA_DEFAULT_ENV), and project
--- manifests using local fs_stat calls only (no subprocesses).
---
--- Used for two things:
---   1. Injecting a 1-2 line runtime summary into <environment> so agents do
---      not waste turns probing `which python`, `--version`, or `source activate`.
---   2. Auto-prepending a workspace-local venv's bin/ to PATH (and setting
---      VIRTUAL_ENV) for local run_command / start_process when commands.auto_venv
---      is enabled (default true).
local M = {}

local VENV_DIRS = { '.venv', 'venv', '.conda', 'env' }
local MANIFESTS = {
  'pyproject.toml',
  'setup.py',
  'requirements.txt',
  'package.json',
  'Cargo.toml',
  'go.mod',
  'Makefile',
  'justfile',
  'CMakeLists.txt',
}

local cache = {}

local function is_file(path)
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == 'file'
end

local function is_dir(path)
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == 'directory'
end

local function norm_root(root)
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  return (vim.fs.normalize(root):gsub('/+$', ''))
end

--- Clear cached detection (all roots or a specific root).
---@param root string?
function M.clear_cache(root)
  if root then
    local key = norm_root(root)
    if key then
      cache[key] = nil
    end
  else
    cache = {}
  end
end

--- Detect workspace-local runtime environment facts (filesystem stat only, cached).
---@param root string?
---@return {venv:table?, node_bin:string?, manifests:string[]}
function M.detect(root)
  local key = norm_root(root)
  if not key then
    return { manifests = {} }
  end
  if cache[key] then
    return cache[key]
  end

  local venv
  for _, name in ipairs(VENV_DIRS) do
    local dir = key .. '/' .. name
    if is_dir(dir) then
      local py = dir .. '/bin/python'
      local py3 = dir .. '/bin/python3'
      local win_py = dir .. '/Scripts/python.exe'
      if is_file(py) then
        venv = { name = name, dir = dir, bin = dir .. '/bin', python = name .. '/bin/python' }
        break
      elseif is_file(py3) then
        venv = { name = name, dir = dir, bin = dir .. '/bin', python = name .. '/bin/python3' }
        break
      elseif is_file(win_py) then
        venv = { name = name, dir = dir, bin = dir .. '/Scripts', python = name .. '/Scripts/python.exe' }
        break
      end
    end
  end

  local node_bin
  if is_dir(key .. '/node_modules/.bin') then
    node_bin = key .. '/node_modules/.bin'
  end

  local manifests = {}
  for _, f in ipairs(MANIFESTS) do
    if is_file(key .. '/' .. f) then
      table.insert(manifests, f)
    end
  end

  local info = {
    venv = venv,
    node_bin = node_bin,
    manifests = manifests,
  }
  cache[key] = info
  return info
end

--- Concise lines describing detected runtime environment for <environment>.
--- Returns an empty list when nothing notable is detected.
---@param root string?
---@param config table?
---@param opts {compact:boolean?}?
---@return string[]
function M.prompt_lines(root, config, opts)
  opts = opts or {}
  local info = M.detect(root)
  local auto_venv = not config or not config.commands or config.commands.auto_venv ~= false
  local lines = {}

  if info.venv then
    if auto_venv then
      table.insert(
        lines,
        string.format(
          'Runtime env: workspace venv `%s` (`%s/bin` auto-prepended to PATH for run_command/start_process; run python/pytest directly without activate or redundant env probes)',
          info.venv.name,
          info.venv.name
        )
      )
    else
      table.insert(lines, string.format('Runtime env: workspace venv `%s` (interpreter `%s`)', info.venv.name, info.venv.python))
    end
  else
    local conda = vim.env.CONDA_DEFAULT_ENV
    local active = vim.env.VIRTUAL_ENV
    if type(conda) == 'string' and conda ~= '' and type(vim.env.CONDA_PREFIX) == 'string' and vim.env.CONDA_PREFIX ~= '' then
      table.insert(lines, string.format('Runtime env: inherited conda env `%s` (already on PATH; run tools directly without activate)', conda))
    elseif type(active) == 'string' and active ~= '' then
      table.insert(lines, string.format('Runtime env: inherited venv `%s` (already on PATH; run tools directly without activate)', vim.fs.basename(active)))
    end
  end

  if not opts.compact and #info.manifests > 0 then
    table.insert(lines, 'Project manifests: ' .. table.concat(info.manifests, ', '))
  end
  return lines
end

--- Enrich a child command's environment table with workspace-local venv PATH
--- and VIRTUAL_ENV when commands.auto_venv is enabled (default true).
--- Safe for local execution only (never applied to remote attached terminals).
---@param root string?
---@param env table<string,string>?
---@param config table?
---@return table<string,string>
function M.command_env(root, env, config)
  local out = vim.tbl_extend('force', {}, env or {})
  if config and config.commands and config.commands.auto_venv == false then
    return out
  end
  local info = M.detect(root)
  if not (info and info.venv and info.venv.bin) then
    return out
  end
  local sep = vim.fn.has('win32') == 1 and ';' or ':'
  local cur_path = out.PATH or vim.env.PATH or ''
  local bin = info.venv.bin
  local already = cur_path == bin or cur_path:sub(1, #bin + 1) == (bin .. sep)
  if not already then
    out.PATH = cur_path ~= '' and (bin .. sep .. cur_path) or bin
  end
  out.VIRTUAL_ENV = info.venv.dir
  return out
end

return M
