--- Isolated independent verification sandbox for the Independent Critic
--- (`roles.final_check = 'critic_loop'`, `roles.critic.independent_verification = true`).
---
--- Security invariants:
---   1. Critic NEVER modifies, creates, or deletes files inside the live workspace
---      (`ctrl.ws.root`). Every write attempt targeting live workspace or escaping
---      the dedicated scratch directory is hard-rejected before touching disk.
---   2. Temporary reproduction scripts live strictly under a `0700` scratch dir
---      (`<state>/coagent/critic_verify/<session>/<run>/`) and are cleaned up on finish.
---      Their content, SHA-256 hash, command, and expected verification criteria are
---      persisted on `ReviewLedger` so `/finalcheck resume` reconstructs them safely.
---   3. Verification commands run through the existing `run_command` tool under
---      existing `Permissions` + OS-level **read-only workspace** `Sandbox`
---      (`sandbox.wrap_readonly_workspace`: live workspace strictly read-only;
---      writes allowed ONLY inside the Critic scratch dir).
---      When OS sandboxing is unavailable on the host, any command not proven
---      pure read-only is REFUSED before execution unless `allow_unsandboxed_verify = true`.
---   4. As defense-in-depth, the live workspace (content + permission bits) is
---      snapshotted before & after execution: any live-tree mutation triggers an
---      immediate, unrecoverable `readonly_violation` failure (fail-closed).
---   5. Saved reproduction tests are deterministically re-run on later rounds
---      with explicit expected criteria (`expect_exit`, `expect_stdout_contains`,
---      `expect_stdout_not_contains`) and bound directly to each Finding's
---      `verification` status + workspace fingerprint.
local util = require('coagent.core.util')
local async = require('coagent.core.async')

local M = {}

local uv = vim.uv or vim.loop
local MAX_REPRO_BYTES = 128 * 1024

---@class Coagent.CriticVerifier
---@field ctrl Coagent.Controller
---@field scratch_dir string
---@field repros table<string, table>
---@field verified_runs table[]
---@field cleaned boolean
local Verifier = {}
Verifier.__index = Verifier

--- Evaluate a command's actual output & exit code against structured expected criteria.
---@param exit_code integer
---@param output string
---@param spec {expect_exit:integer?, expect_stdout_contains:string?, expect_stdout_not_contains:string?}?
---@return boolean matched, string detail
function M.evaluate_expectation(exit_code, output, spec)
  spec = type(spec) == 'table' and spec or {}
  local want_exit = tonumber(spec.expect_exit)
  if want_exit == nil then
    want_exit = 0
  end
  if exit_code ~= want_exit then
    return false, string.format('expected exit_code=%d, got %d', want_exit, tonumber(exit_code) or -1)
  end
  local text = tostring(output or '')
  if type(spec.expect_stdout_contains) == 'string' and spec.expect_stdout_contains ~= '' then
    if not text:find(spec.expect_stdout_contains, 1, true) then
      return false, string.format('output missing expected substring %q', spec.expect_stdout_contains)
    end
  end
  if type(spec.expect_stdout_not_contains) == 'string' and spec.expect_stdout_not_contains ~= '' then
    if text:find(spec.expect_stdout_not_contains, 1, true) then
      return false, string.format('output contained forbidden substring %q', spec.expect_stdout_not_contains)
    end
  end
  return true, string.format('matched exit_code=%d', want_exit)
end

--- Create a new isolated verification sandbox for a review loop session.
--- Separates immutable read-only reproduction scripts (`scripts/`, `0500` dir / `0400` files)
--- from the writable scratch work directory (`work/`, `0700`).
---@param ctrl Coagent.Controller
---@param run_id string?
---@return Coagent.CriticVerifier
function M.new(ctrl, run_id)
  local sid = (ctrl and ctrl.session and ctrl.session.id) or 'session'
  local rid = tostring(run_id or uv.hrtime())
  local base = string.format('%s/coagent/critic_verify/%s/%s', vim.fn.stdpath('state'), sid:gsub('[^%w_%-]', '_'), rid:gsub('[^%w_%-]', '_'))
  vim.fn.mkdir(base, 'p')
  pcall(uv.fs_chmod, base, tonumber('700', 8))
  local real = uv.fs_realpath(base) or vim.fs.normalize(base)
  local scripts_dir = real .. '/scripts'
  local work_dir = real .. '/work'
  vim.fn.mkdir(scripts_dir, 'p')
  vim.fn.mkdir(work_dir, 'p')
  pcall(uv.fs_chmod, work_dir, tonumber('700', 8))
  pcall(uv.fs_chmod, scripts_dir, tonumber('500', 8))
  return setmetatable({
    ctrl = ctrl,
    root_dir = real,
    scripts_dir = scripts_dir,
    work_dir = work_dir,
    scratch_dir = scripts_dir, -- `$CRITIC_SCRATCH_DIR` points to immutable scripts dir
    repros = {},
    verified_runs = {},
    cleaned = false,
  }, Verifier)
end

local function chmod_tree_writable(dir)
  if not (dir and uv.fs_stat(dir)) then
    return
  end
  pcall(uv.fs_chmod, dir, tonumber('700', 8))
  local sc = uv.fs_scandir(dir)
  if not sc then
    return
  end
  while true do
    local name, typ = uv.fs_scandir_next(sc)
    if not name then
      break
    end
    local child = dir .. '/' .. name
    if typ == 'directory' then
      chmod_tree_writable(child)
    else
      pcall(uv.fs_chmod, child, tonumber('600', 8))
    end
  end
end

local function chmod_tree_readonly(dir)
  if not (dir and uv.fs_stat(dir)) then
    return
  end
  local sc = uv.fs_scandir(dir)
  if sc then
    while true do
      local name, typ = uv.fs_scandir_next(sc)
      if not name then
        break
      end
      local child = dir .. '/' .. name
      if typ == 'directory' then
        chmod_tree_readonly(child)
      elseif typ == 'file' then
        pcall(uv.fs_chmod, child, tonumber('400', 8))
      end
    end
  end
  pcall(uv.fs_chmod, dir, tonumber('500', 8))
end

--- Compute ACTUAL on-disk SHA-256 hashes for all registered reproduction scripts,
--- reporting any missing or tampered script whose disk hash mismatches `rrec.sha256`.
---@return table<string,string> disk_shas, string[] mismatches
function Verifier:_read_disk_script_shas()
  local shas, mismatches = {}, {}
  for rname, rrec in pairs(self.repros or {}) do
    local body = rrec and rrec.path and util.read_file(rrec.path) or nil
    if body == nil then
      table.insert(mismatches, string.format('%s: script missing or unreadable on disk', tostring(rname)))
    else
      local actual = vim.fn.sha256(body)
      shas[rname] = actual
      if rrec.sha256 and actual ~= rrec.sha256 then
        table.insert(mismatches, string.format('%s: on-disk sha256 %s != recorded %s', tostring(rname), actual:sub(1, 12), rrec.sha256:sub(1, 12)))
      end
    end
  end
  return shas, mismatches
end

--- Validate that a relative filename stays strictly inside `self.scratch_dir`
--- (never absolute, never `..`, never symlink, never inside live workspace).
---@param rel string
---@return string? abs_path, string? err
function Verifier:_safe_scratch_path(rel)
  if type(rel) ~= 'string' or vim.trim(rel) == '' then
    return nil, 'invalid filename: empty'
  end
  local clean = vim.trim(rel):gsub('^%./', '')
  if clean:sub(1, 1) == '/' or clean:match('^%a:[/\\]') or clean:find('\\', 1, true) then
    return nil, 'forbidden path: only relative filenames inside critic scratch directory are allowed (live workspace writes are prohibited)'
  end
  local segs = vim.split(clean, '/', { plain = true })
  local cur = self.scratch_dir
  for idx, seg in ipairs(segs) do
    if seg == '' or seg == '.' or seg == '..' then
      return nil, 'forbidden path traversal: ' .. tostring(rel)
    end
    cur = cur .. '/' .. seg
    local lst = uv.fs_lstat(cur)
    if lst and lst.type == 'link' then
      return nil, 'forbidden symlink in critic scratch path: ' .. tostring(rel)
    end
    if idx < #segs and lst and lst.type ~= 'directory' then
      return nil, 'invalid parent path: ' .. tostring(rel)
    end
  end
  local norm = vim.fs.normalize(cur)
  if not (norm == self.scratch_dir or vim.startswith(norm, self.scratch_dir .. '/')) then
    return nil, 'path escapes critic scratch directory'
  end
  local live_root = self.ctrl and self.ctrl.ws and self.ctrl.ws.root or nil
  if live_root and (norm == live_root or vim.startswith(norm, live_root .. '/')) then
    return nil, 'forbidden: critic cannot write inside live workspace'
  end
  return norm, nil
end

--- Write a temporary reproduction test file STRICTLY inside the isolated scratch dir.
---@param name string relative filename inside scratch dir
---@param content string
---@param command string? optional command to run this repro
---@param extra {cwd_mode:string?, expect_exit:integer?, expect_stdout_contains:string?, expect_stdout_not_contains:string?}?
---@return boolean ok, string output, table? meta
function Verifier:write_repro(name, content, command, extra)
  if self.cleaned then
    return false, 'Error: critic verification sandbox already cleaned up'
  end
  local abs, err = self:_safe_scratch_path(name)
  if not abs then
    return false, 'DENIED: ' .. tostring(err)
  end
  local body = tostring(content or '')
  if #body > MAX_REPRO_BYTES then
    return false, string.format('DENIED: reproduction script exceeds %d bytes limit', MAX_REPRO_BYTES)
  end
  local parent = vim.fs.dirname(abs)
  chmod_tree_writable(self.scripts_dir)
  if parent and parent ~= '' and not uv.fs_stat(parent) then
    vim.fn.mkdir(parent, 'p')
    pcall(uv.fs_chmod, parent, tonumber('700', 8))
  end
  if uv.fs_stat(abs) then
    pcall(uv.fs_chmod, abs, tonumber('600', 8))
  end
  local fd = uv.fs_open(abs, 'w', tonumber('600', 8))
  if not fd then
    chmod_tree_readonly(self.scripts_dir)
    return false, 'Error: failed to create reproduction script: ' .. abs
  end
  pcall(uv.fs_write, fd, body, 0)
  pcall(uv.fs_close, fd)
  -- Lock script file (`0400`) and scripts directory (`0500`) read-only so verification
  -- commands cannot silently rewrite reproduction scripts on disk!
  chmod_tree_readonly(self.scripts_dir)
  extra = type(extra) == 'table' and extra or {}
  local rec = {
    name = name,
    path = abs,
    command = type(command) == 'string' and vim.trim(command) ~= '' and vim.trim(command) or nil,
    content = body,
    sha256 = vim.fn.sha256(body),
    cwd_mode = extra.cwd_mode == 'scratch' and 'scratch' or nil,
    expect_exit = tonumber(extra.expect_exit),
    expect_stdout_contains = type(extra.expect_stdout_contains) == 'string' and extra.expect_stdout_contains or nil,
    expect_stdout_not_contains = type(extra.expect_stdout_not_contains) == 'string' and extra.expect_stdout_not_contains or nil,
  }
  self.repros[name] = rec
  return true, string.format('Wrote isolated reproduction script `%s` (%d bytes, sha256=%s) at %s (live workspace untouched).', name, #body, rec.sha256:sub(1, 12), abs), rec
end

--- Single verified restoration/materialization path for a finding's reproduction script.
--- ALWAYS checks SHA-256 integrity of both persisted content and any on-disk file;
--- NEVER writes or executes a script with a hash mismatch!
---@param f table finding
---@return boolean ok, string? err, table? rec
function Verifier:ensure_repro_file(f)
  local rt = type(f) == 'table' and type(f.reproduction_test) == 'table' and f.reproduction_test or nil
  if not rt or type(rt.name) ~= 'string' or vim.trim(rt.name) == '' then
    return true, nil, nil
  end
  -- If persisted content exists, validate SHA-256 strictly before touching disk!
  if type(rt.content) == 'string' then
    local actual_hash = vim.fn.sha256(rt.content)
    if type(rt.sha256) ~= 'string' or rt.sha256 == '' or rt.sha256 ~= actual_hash then
      return false, string.format('repro_hash_mismatch for %s (%s): expected %s, got %s', tostring(f.id), tostring(rt.name), tostring(rt.sha256 or 'nil'), actual_hash), nil
    end
  end
  local existing = self.repros[rt.name]
  if existing and existing.path and uv.fs_stat(existing.path) then
    local disk_body = util.read_file(existing.path)
    local disk_hash = disk_body and vim.fn.sha256(disk_body) or nil
    if rt.sha256 and disk_hash ~= rt.sha256 then
      return false, string.format('repro_hash_mismatch on disk for %s (%s): expected %s, got %s', tostring(f.id), tostring(rt.name), tostring(rt.sha256), tostring(disk_hash or 'unreadable')), nil
    end
    rt.path = existing.path
    return true, nil, existing
  end
  if type(rt.content) == 'string' then
    local ok, msg, rec = self:write_repro(rt.name, rt.content, rt.command, rt)
    if not ok or not rec then
      return false, string.format('repro restore failed for %s (%s): %s', tostring(f.id), tostring(rt.name), tostring(msg)), nil
    end
    rt.path = rec.path
    rt.sha256 = rec.sha256
    return true, nil, rec
  end
  return true, nil, nil
end

--- Restore persisted reproduction scripts from a resumed `ReviewLedger` state
--- into this verifier's fresh `0700` scratch directory, verifying SHA-256 integrity
--- through the single `ensure_repro_file()` path.
---@param state table ReviewLedger state
---@return integer restored_count, string[] errors
function Verifier:restore_from_state(state)
  local restored, errs = 0, {}
  for _, f in ipairs((state and state.findings) or {}) do
    local rt = type(f.reproduction_test) == 'table' and f.reproduction_test or nil
    if rt and type(rt.name) == 'string' and rt.name ~= '' and type(rt.content) == 'string' then
      local ok, err = self:ensure_repro_file(f)
      if ok then
        restored = restored + 1
      else
        table.insert(errs, tostring(err))
      end
    end
  end
  return restored, errs
end

--- Snapshot live workspace (all files, content + permission bits, excluding .git/.coagent).
---@param ws Coagent.Workspace?
---@return table<string, string>?
local function snap_with_modes(ws)
  if not (ws and ws.root and vim.fn.isdirectory(ws.root) == 1) then
    return nil
  end
  local ReviewLedger = require('coagent.agent.review_ledger')
  local base = ReviewLedger.capture_workspace_files(ws.root)
  local s = {}
  for rel, info in pairs(base or {}) do
    s[rel] = string.format('%s:mode=%04o:type=%s', tostring(info.sha256 or ''), tonumber(info.mode) or 0, tostring(info.type or 'file'))
  end
  return s
end

--- Run a verification command (existing test suite or scratch reproduction script)
--- through `run_command` with existing `Permissions` + OS-level **read-only workspace**
--- `Sandbox`, verifying that the live workspace was NOT mutated during execution!
---@param command string
---@param opts {cwd_mode:'workspace'|'scratch'?, gen:integer?, max_bytes:integer?, allow_unsandboxed:boolean?, expect_exit:integer?, expect_stdout_contains:string?, expect_stdout_not_contains:string?}?
---@return boolean ok, string output, table meta
function Verifier:run_verify(command, opts)
  opts = opts or {}
  local ctrl = self.ctrl
  if type(command) ~= 'string' or vim.trim(command) == '' then
    return false, 'Error: empty verification command', { exit_code = 1 }
  end
  local tool = ctrl.registry and ctrl.registry:get('run_command')
  if not tool then
    return false, 'Error: run_command tool unavailable', { exit_code = 1 }
  end

  local Workspace = require('coagent.tools.workspace')
  local Runtime = require('coagent.runtime')
  local Permissions = require('coagent.agent.permissions')
  local sandbox = require('coagent.tools.sandbox')

  local use_scratch_cwd = (opts.cwd_mode == 'scratch')
  local run_ws = use_scratch_cwd and Workspace.new(self.root_dir) or ctrl.ws
  local ctx = {
    ws = run_ws,
    config = ctrl.config,
    ctrl = ctrl,
  }
  local run_args = use_scratch_cwd and { command = command, cwd = 'work' } or { command = command }
  local prepared, perr = tool.prepare(run_args, ctx)
  if not prepared then
    return false, 'Error: ' .. tostring(perr), { exit_code = 1 }
  end

  -- Enforce existing Permissions; in scratch cwd, allow root_dir as workspace
  -- (while cwd is `work/`, `sandbox_writable` is ONLY `work/`, and `scripts/` is `0500` read-only!)
  local perm_obj = ctrl.permissions
  if perm_obj then
    local pcfg = ctrl.config
    if use_scratch_cwd and perm_obj.mode == 'auto' then
      pcfg = vim.deepcopy(ctrl.config)
      pcfg.auto = pcfg.auto or {}
      pcfg.auto.workspaces = vim.deepcopy(pcfg.auto.workspaces or {})
      table.insert(pcfg.auto.workspaces, self.root_dir)
    end
    if use_scratch_cwd then
      perm_obj = Permissions.new(pcfg, run_ws)
      perm_obj:set_mode(ctrl.permissions.mode, true)
      perm_obj.grants = ctrl.permissions.grants
      perm_obj.rules = ctrl.permissions.rules
      perm_obj.skills = ctrl.permissions.skills
      if ctrl.permissions.effective_mode and ctrl.permissions:effective_mode() == 'readonly' then
        perm_obj:set_task_readonly(true)
      end
    end
  end

  local decision = perm_obj and perm_obj:decide(tool, run_args, prepared) or { action = 'allow' }
  if decision.action == 'deny' then
    return false, 'DENIED by permissions: ' .. tostring(decision.reason or 'denied'), { exit_code = 126, denied = true }
  end
  if decision.action == 'ask' then
    return false, 'DENIED: verification command requires explicit user approval or allowlist (' .. tostring(decision.reason or 'supervised mode') .. ')', { exit_code = 126, denied = true }
  end

  -- P0-2: Verify ACTUAL on-disk SHA-256 of every registered reproduction script BEFORE execution!
  local before_script_shas, before_mismatch = self:_read_disk_script_shas()
  if #before_mismatch > 0 then
    return false,
      'DENIED: reproduction script integrity check failed before execution (' .. table.concat(before_mismatch, '; ') .. ')',
      { exit_code = 126, denied = true, repro_tampered = true }
  end

  -- Enforce OS-level read-only live workspace sandbox (writable ONLY inside `work_dir` —
  -- NEVER `ctrl.ws.root` and NEVER immutable `scripts_dir`!).
  local has_os_sandbox = sandbox.backend() ~= nil
  local roles_cfg = ctrl.roles and ctrl:roles() or {}
  local allow_unsandboxed = opts.allow_unsandboxed == true
    or (roles_cfg.critic_opts and roles_cfg.critic_opts.allow_unsandboxed_verify == true)
  local is_proven_ro = prepared.analysis and prepared.analysis.read_only == true
  if not has_os_sandbox and not is_proven_ro and not allow_unsandboxed then
    return false,
      'DENIED: OS-level read-only workspace sandbox is unavailable ('
        .. tostring(sandbox.unavailable_reason())
        .. '); refusing potentially mutating Critic verification command without OS isolation.',
      { exit_code = 126, denied = true, sandbox_unavailable = true }
  end

  local before_snap = snap_with_modes(ctrl.ws)
  ctx.sandbox = true
  ctx.sandbox_mode = 'readonly_workspace'
  ctx.readonly_workspace_root = ctrl.ws and ctrl.ws.root or nil
  ctx.sandbox_writable = { self.work_dir }
  ctx.sandbox_required = has_os_sandbox
  ctx.set_cancel = function(fn)
    if ctrl and ctrl._set_cancel then
      ctrl:_set_cancel(fn)
    end
  end

  local okr, res
  if async.in_async() then
    okr, res = pcall(tool.run, { command = command }, ctx, prepared)
    async.main()
  else
    local done_run = false
    async.run(function()
      okr, res = pcall(tool.run, { command = command }, ctx, prepared)
      async.main()
      done_run = true
    end)
    local timeout_wait = tonumber(prepared.timeout_ms) or 15000
    if not vim.wait(timeout_wait + 1000, function()
      return done_run
    end, 15) then
      okr, res = false, 'verification command timed out'
    end
  end
  if opts.gen and ctrl.gen ~= opts.gen then
    return false, 'Cancelled', { exit_code = 130, cancelled = true }
  end

  -- Defense-in-depth post-run integrity verification (content + permission bits)
  local after_snap = snap_with_modes(ctrl.ws)
  if before_snap and after_snap then
    local diff = Runtime.diff_workspace_snapshots(before_snap, after_snap)
    if #(diff.all or {}) > 0 then
      return false,
        string.format('READONLY_VIOLATION: Critic verification command mutated live workspace file(s): %s', table.concat(diff.all, ', ')),
        { exit_code = 126, readonly_violation = true, mutated_files = diff.all }
    end
  end

  -- P0-2: Re-verify ACTUAL on-disk SHA-256 of every registered reproduction script AFTER execution!
  local after_script_shas, after_mismatch = self:_read_disk_script_shas()
  if #after_mismatch > 0 then
    return false,
      'REPRO_TAMPERED: verification command modified reproduction script on disk (' .. table.concat(after_mismatch, '; ') .. ')',
      { exit_code = 126, repro_tampered = true }
  end
  for rname, bsha in pairs(before_script_shas) do
    if after_script_shas[rname] ~= bsha then
      return false,
        string.format('REPRO_TAMPERED: reproduction script `%s` changed on disk during verification', tostring(rname)),
        { exit_code = 126, repro_tampered = true }
    end
  end

  res = okr and res or { ok = false, output = 'Error: ' .. tostring(res), meta = { exit_code = 1 } }
  if res.meta and res.meta.sandbox_unavailable then
    return false, tostring(res.output), { exit_code = 126, denied = true, sandbox_unavailable = true }
  end
  local exit_code = res.meta and tonumber(res.meta.exit_code or res.meta.code)
  if exit_code == nil then
    exit_code = res.ok and 0 or 1
  end
  local raw_out = tostring(res.display or res.output or '')
  local matched, match_detail = M.evaluate_expectation(exit_code, raw_out, opts)
  local max_b = tonumber(opts.max_bytes) or 4000
  local out = util.truncate_middle(util.redact(res.output or ''), max_b)
  local run_rec = {
    command = command,
    cwd_mode = use_scratch_cwd and 'scratch' or 'workspace',
    exit_code = exit_code,
    matched = matched,
    match_detail = match_detail,
    raw_output = util.clip(util.redact(raw_out), 2000),
    script_shas = after_script_shas, -- ACTUAL on-disk SHA-256 verified before & after execution!
  }
  table.insert(self.verified_runs, run_rec)
  return matched, string.format('exit_code=%d (%s)\n%s', exit_code, match_detail, out), {
    exit_code = exit_code,
    command = command,
    ok = matched,
    matched = matched,
    match_detail = match_detail,
    summary = res.summary,
    sandbox = res.meta and res.meta.sandbox or nil,
  }
end

--- OpenAI-compatible tool schemas for Critic's isolated verification tools.
---@return table[]
function Verifier:tool_schemas()
  return {
    {
      type = 'function',
      ['function'] = {
        name = 'critic_write_repro',
        description = 'Write a temporary reproduction test script STRICTLY inside the Critic isolated scratch directory (never touches production workspace files). Use this to build independent repro tests or temporary git repo edge-case scripts.',
        parameters = {
          type = 'object',
          properties = {
            name = { type = 'string', description = 'Relative filename inside scratch directory (e.g. repro_F001.lua or repro.sh).' },
            content = { type = 'string', description = 'Full source code of the temporary reproduction script.' },
            command = { type = 'string', description = 'Optional command to execute this reproduction script on future rounds.' },
            cwd_mode = { type = 'string', enum = { 'workspace', 'scratch' }, description = 'Working directory mode when re-running this repro.' },
            expect_exit = { type = 'integer', description = 'Expected exit code when the defect is FIXED (default 0).' },
            expect_stdout_contains = { type = 'string', description = 'Optional required substring in stdout/stderr when fixed.' },
            expect_stdout_not_contains = { type = 'string', description = 'Optional forbidden substring in stdout/stderr when fixed.' },
          },
          required = { 'name', 'content' },
        },
      },
    },
    {
      type = 'function',
      ['function'] = {
        name = 'critic_run_verify',
        description = 'Run an existing repository test command or an isolated scratch reproduction script under coagent Permissions & OS-level read-only workspace Sandbox. Production workspace files MUST remain unmodified (any live mutation triggers a fatal readonly_violation).',
        parameters = {
          type = 'object',
          properties = {
            command = { type = 'string', description = 'Shell command to run (can reference $CRITIC_SCRATCH_DIR or the absolute path returned by critic_write_repro).' },
            cwd_mode = { type = 'string', enum = { 'workspace', 'scratch' }, description = 'Run with cwd=workspace (default, OS read-only) or cwd=scratch.' },
            expect_exit = { type = 'integer', description = 'Expected exit code (default 0).' },
            expect_stdout_contains = { type = 'string', description = 'Optional required substring in command output.' },
            expect_stdout_not_contains = { type = 'string', description = 'Optional forbidden substring in command output.' },
          },
          required = { 'command' },
        },
      },
    },
  }
end

--- Execute one Critic isolated-verification tool call (`critic_write_repro` or `critic_run_verify`),
--- and hard-reject any mutating production tool (`write_file`, `edit_file`, `delete_file`).
---@param gen integer
---@param item table timeline item
---@param tc table tool call `{id, name, arguments}`
---@param max_bytes integer
---@return string? content, table? meta
function Verifier:run_tool(gen, item, tc, max_bytes)
  local name = tc and tc.name or ''
  local args = util.json_decode(tc and tc.arguments or '')
  local entry = { title = name, status = 'running' }
  item.children = item.children or {}
  table.insert(item.children, entry)
  self.ctrl:_update(item)

  if name == 'write_file' or name == 'edit_file' or name == 'delete_file' then
    entry.status = 'denied'
    entry.title = name .. ' (blocked: critic read-only)'
    self.ctrl:_update(item)
    return 'DENIED: Independent Critic cannot modify production workspace files (`' .. name .. '` is forbidden). Use `critic_write_repro` for isolated scratch tests only.', { denied = true, production_write_blocked = true }
  end

  if name == 'critic_write_repro' then
    if type(args) ~= 'table' then
      entry.status = 'failed'
      self.ctrl:_update(item)
      return 'Error: invalid JSON arguments for critic_write_repro', { ok = false }
    end
    entry.title = 'repro: ' .. tostring(args.name or '')
    local ok, msg, meta = self:write_repro(args.name, args.content, args.command, args)
    entry.status = ok and 'done' or 'denied'
    self.ctrl:_update(item)
    return msg, meta
  end

  if name == 'critic_run_verify' then
    if type(args) ~= 'table' or type(args.command) ~= 'string' then
      entry.status = 'failed'
      self.ctrl:_update(item)
      return 'Error: invalid JSON arguments for critic_run_verify', { ok = false }
    end
    local cmd = args.command:gsub('%$CRITIC_SCRATCH_DIR', self.scripts_dir):gsub('%$CRITIC_WORK_DIR', self.work_dir)
    entry.title = 'verify: ' .. util.clip(cmd, 80)
    self.ctrl:_update(item)
    local ok, out, meta = self:run_verify(cmd, {
      cwd_mode = args.cwd_mode == 'scratch' and 'scratch' or 'workspace',
      gen = gen,
      max_bytes = max_bytes,
      expect_exit = args.expect_exit,
      expect_stdout_contains = args.expect_stdout_contains,
      expect_stdout_not_contains = args.expect_stdout_not_contains,
    })
    if meta and meta.cancelled then
      entry.status = 'failed'
      self.ctrl:_update(item)
      return nil, meta
    end
    entry.status = (meta and (meta.denied or meta.readonly_violation or meta.repro_tampered)) and 'denied' or (ok and 'done' or 'failed')
    entry.summary = 'exit ' .. tostring(meta and meta.exit_code or '?')
    self.ctrl:_update(item)
    return out, meta
  end

  entry.status = 'failed'
  self.ctrl:_update(item)
  return 'Error: unknown verifier tool: ' .. tostring(name), { ok = false }
end

--- Re-run saved reproduction tests attached to active/pending_verification findings
--- at the start of a new review round, verifying script SHA-256 integrity through
--- the single `ensure_repro_file()` path and binding full cryptographic verification
--- metadata directly onto each Finding.
---@param gen integer
---@param state table ReviewLedger state
---@param cur_fp string? current workspace fingerprint
---@return table[] results, boolean any_violation, string? integrity_err
function Verifier:rerun_pending_repros(gen, state, cur_fp)
  local ReviewLedger = require('coagent.agent.review_ledger')
  local results = {}
  local any_violation = false
  local cmd_cache = {}
  for _, f in ipairs((state and state.findings) or {}) do
    local rt = type(f.reproduction_test) == 'table' and f.reproduction_test or nil
    if rt and type(rt.command) == 'string' and rt.command ~= '' then
      if f.status == 'pending_verification' or f.status == 'open' or f.status == 'reopened' then
        -- P1-3: Single verified restoration path — NEVER execute tampered/mismatched scripts!
        local ok_ens, ens_err, ensured_rec = self:ensure_repro_file(f)
        if not ok_ens then
          return results, false, tostring(ens_err)
        end
        local cmd = rt.command:gsub('%$CRITIC_SCRATCH_DIR', self.scratch_dir)
        local eff_cwd = rt.cwd_mode or 'workspace'
        local exp_hash = ReviewLedger.expectations_hash(rt)
        local script_sha = (ensured_rec and ensured_rec.sha256) or rt.sha256
        local cache_key = table.concat({
          cmd,
          tostring(eff_cwd),
          tostring(exp_hash),
          tostring(script_sha or ''),
        }, '\0')
        local cached = cmd_cache[cache_key]
        local ok, out, meta
        if cached then
          ok, out, meta = cached.ok, cached.out, cached.meta
        else
          ok, out, meta = self:run_verify(cmd, {
            cwd_mode = eff_cwd,
            gen = gen,
            max_bytes = 2000,
            expect_exit = rt.expect_exit,
            expect_stdout_contains = rt.expect_stdout_contains,
            expect_stdout_not_contains = rt.expect_stdout_not_contains,
          })
          cmd_cache[cache_key] = { ok = ok, out = out, meta = meta }
        end
        if meta and meta.readonly_violation then
          any_violation = true
          return results, true, nil, false
        end
        if meta and meta.repro_tampered then
          -- P0-2: Immediately halt all remaining repro reruns and invalidate existing verifications!
          for _, rf in ipairs((state and state.findings) or {}) do
            if type(rf.verification) == 'table' then
              rf.verification.status = 'stale'
            end
          end
          return results, false, nil, true, tostring(out or 'repro_tampered: reproduction script modified during automatic rerun')
        end
        local rec = {
          finding_id = f.id,
          command = cmd,
          ok = ok,
          exit_code = meta and meta.exit_code or (ok and 0 or 1),
          detail = meta and meta.match_detail or '',
          output = util.clip(out or '', 1200),
          readonly_violation = meta and meta.readonly_violation == true or false,
          repro_tampered = meta and meta.repro_tampered == true or false,
          denied = meta and meta.denied == true or false,
        }
        table.insert(results, rec)
        -- Bind full cryptographic verification contract directly onto the Finding!
        f.verification = {
          finding_id = f.id,
          workspace_fingerprint = cur_fp,
          fingerprint = cur_fp,
          repro_sha256 = script_sha,
          command = ReviewLedger.normalize_repro_command(rt.command, self.scratch_dir),
          cwd_mode = eff_cwd,
          expectations_hash = exp_hash,
          status = ok and 'passed' or 'failed',
          round = state.round,
          exit_code = rec.exit_code,
          detail = rec.detail,
          output = util.clip(out or '', 400),
          checked_at = os.time(),
        }
        f.evidence = f.evidence or {}
        table.insert(f.evidence, {
          round = state.round,
          type = 'repro_rerun',
          ok = ok,
          exit_code = rec.exit_code,
          detail = rec.detail,
          fingerprint = cur_fp,
          repro_sha256 = script_sha,
          summary = util.clip(out or '', 300),
        })
      end
    end
  end
  return results, any_violation, nil, false, nil
end

--- Clean up the isolated scratch directory safely (unlocking read-only scripts first).
function Verifier:cleanup()
  if self.cleaned then
    return
  end
  self.cleaned = true
  chmod_tree_writable(self.scripts_dir)
  local target = self.root_dir or self.scratch_dir
  if target and uv.fs_stat(target) then
    pcall(vim.fn.delete, target, 'rf')
  end
end

return M
