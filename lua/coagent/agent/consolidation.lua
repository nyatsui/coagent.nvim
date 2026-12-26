--- Verified Consolidation (nanolize-inspired 7-stage lifecycle) for coagent.nvim.
---
--- Orchestrates structured Consolidation Candidates (`CON-NNN`), Behavior Specs,
--- Baseline & Test Freezing (SHA-256 tamper detection), independent verification,
--- acceptance gating, and Ledger updates on top of existing `CodeAnalysis`,
--- `RepoIntel`, `Experiments`, `EvidenceLoop`, `Permissions`, and `Worktree`.
---
--- Invariants:
---   - Automatic consolidation is strictly OFF by default (`consolidation.auto = false`).
---   - Audit NEVER modifies source code.
---   - Implementer can NEVER weaken or tamper with frozen verification files/tolerances.
---   - Acceptance requires objective deterministic verification AND measurable reduction/simplification.
local util = require('coagent.core.util')
local CA = require('coagent.agent.code_analysis')
local EvidenceLoop = require('coagent.agent.evidence_loop')

local M = {}

M.STRATEGIES = { 'refactor', 'rebuild', 'archive' }
local VALID_STRATEGY = { refactor = true, rebuild = true, archive = true }

M.RESEARCH_CHECKS = {
  'preprocessing_parity',
  'forward_output',
  'loss_and_gradients',
  'evaluation_metrics',
  'inference_latency',
  'memory_usage',
  'fixed_seed_short_train',
}

---@param ledger Coagent.Ledger
---@return string
function M.candidates_path(ledger)
  return ledger:dir() .. '/candidates.json'
end

---@param ledger Coagent.Ledger
---@param con_id string
---@return string
function M.baseline_path(ledger, con_id)
  return ledger:dir() .. '/consolidation/' .. tostring(con_id):gsub('[^%w%-_]', '') .. '-baseline.json'
end

---@param ledger Coagent.Ledger
---@return table[], integer next_id_num
function M.load_candidates(ledger)
  local raw = util.read_file(M.candidates_path(ledger))
  local data = raw and util.json_decode(raw) or nil
  if type(data) == 'table' and type(data.candidates) == 'table' then
    local max_n = tonumber(data.next_id_num) or 0
    for _, c in ipairs(data.candidates) do
      local n = tonumber(tostring(c.id or ''):match('CON%-(%d+)')) or 0
      if n > max_n then max_n = n end
    end
    return data.candidates, max_n
  end
  return {}, 0
end

---@param ledger Coagent.Ledger
---@param candidates table[]
---@param next_id_num integer?
---@return boolean
function M.save_candidates(ledger, candidates, next_id_num)
  ledger:ensure()
  local max_n = tonumber(next_id_num) or 0
  for _, c in ipairs(candidates or {}) do
    local n = tonumber(tostring(c.id or ''):match('CON%-(%d+)')) or 0
    if n > max_n then max_n = n end
  end
  local path = M.candidates_path(ledger)
  local tmp = path .. '.tmp'
  util.write_file(tmp, vim.json.encode({
    version = 1,
    updated_at = os.time(),
    next_id_num = max_n,
    candidates = candidates or {},
  }))
  vim.uv.fs_rename(tmp, path)
  return true
end

--- Compute a deterministic SHA-256 fingerprint over a set of workspace-relative paths.
---@param ws Coagent.Workspace
---@param rel_paths string[]
---@return string sha256
function M.code_fingerprint(ws, rel_paths)
  local sorted = vim.deepcopy(rel_paths or {})
  table.sort(sorted)
  local parts = {}
  local seen = {}
  for _, rel in ipairs(sorted) do
    if type(rel) == 'string' and rel ~= '' and not seen[rel] then
      seen[rel] = true
      local info = ws:check(rel)
      if info and info.inside and not info.symlink_escape and info.exists and not info.is_dir then
        local body = util.read_file(info.real or info.abs) or ''
        table.insert(parts, rel .. ':' .. tostring(#body) .. ':' .. vim.fn.sha256(body))
      else
        table.insert(parts, rel .. ':MISSING')
      end
    end
  end
  return vim.fn.sha256(table.concat(parts, '\n'))
end

--- Deterministic hash of the locked Behavior Specification (commands, frozen files, tolerances).
---@param spec table
---@return string
local function spec_fingerprint(spec)
  spec = spec or {}
  local tol = spec.numerical_tolerances or {}
  local tol_keys = vim.tbl_keys(tol)
  table.sort(tol_keys)
  local tol_parts = {}
  for _, k in ipairs(tol_keys) do
    table.insert(tol_parts, tostring(k) .. '=' .. tostring(tol[k]))
  end
  local function sorted_join(list)
    local cp = vim.deepcopy(list or {})
    table.sort(cp)
    return table.concat(cp, '\0')
  end
  return vim.fn.sha256(table.concat({
    tostring(spec.candidate_id or ''),
    tostring(spec.strategy or ''),
    sorted_join(spec.targets),
    table.concat(spec.verification_commands or {}, '\0'),
    sorted_join(spec.frozen_test_files),
    sorted_join(spec.frozen_config_files),
    sorted_join(spec.frozen_expected_files),
    sorted_join(spec.research_checks),
    table.concat(tol_parts, ';'),
  }, '\n'))
end

--- Deterministic hash sealing baseline.json against out-of-band tampering.
---@param baseline table
---@return string
local function baseline_seal(baseline)
  local function hash_map_str(tbl)
    local keys = vim.tbl_keys(tbl or {})
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
      table.insert(parts, k .. '=' .. tostring(tbl[k]))
    end
    return table.concat(parts, '\n')
  end
  return vim.fn.sha256(table.concat({
    tostring(baseline.candidate_id or ''),
    tostring(baseline.spec_hash or ''),
    tostring(baseline.pre_code_fingerprint or ''),
    tostring(baseline.pre_repo_fingerprint or ''),
    hash_map_str(baseline.frozen_test_hashes),
    hash_map_str(baseline.frozen_config_hashes),
    hash_map_str(baseline.frozen_expected_hashes),
  }, '\n---\n'))
end

--- Merge newly discovered candidates into existing `candidates.json`:
---   - Preserves existing CON-NNN IDs (never reassigning an ID to a different target).
---   - Uses monotonic `prev_max_id` so retired IDs are never reused.
---   - Invalidates `verified`/`planned` status -> `stale` if `target_fingerprint` or scope changed.
---   - Marks vanished active candidates `obsolete` on full-repo audits (preserving accepted/rejected).
---@param existing table[]
---@param incoming table[]
---@param opts {prev_max_id:integer?, full_scope:boolean?}?
---@return table[] merged, integer max_n
function M.merge_candidates(existing, incoming, opts)
  opts = opts or {}
  local function sig(c)
    local t = vim.deepcopy(c.targets or {})
    table.sort(t)
    return tostring(c.kind or '') .. '|' .. tostring(c.symbol or '') .. '|' .. table.concat(t, ',')
  end
  local by_sig = {}
  local max_n = tonumber(opts.prev_max_id) or 0
  local out = {}
  for _, c in ipairs(existing or {}) do
    local n = tonumber(tostring(c.id or ''):match('CON%-(%d+)')) or 0
    if n > max_n then max_n = n end
    by_sig[sig(c)] = c
    table.insert(out, c)
  end
  local seen_sigs = {}
  for _, inc in ipairs(incoming or {}) do
    local s = sig(inc)
    seen_sigs[s] = true
    local cur = by_sig[s]
    if cur then
      local fp_changed = (inc.target_fingerprint ~= nil and cur.target_fingerprint ~= nil and inc.target_fingerprint ~= cur.target_fingerprint)
      -- Refresh static evidence & estimates while preserving ID
      cur.evidence = inc.evidence or cur.evidence
      cur.affected_experiments = inc.affected_experiments or cur.affected_experiments
      cur.estimated_reduction = inc.estimated_reduction or cur.estimated_reduction
      cur.reason = inc.reason or cur.reason
      cur.target_fingerprint = inc.target_fingerprint or cur.target_fingerprint
      cur.updated_at = os.time()
      if fp_changed and (cur.status == 'verified' or cur.status == 'planned') then
        cur.status = 'stale'
        cur.stale_reason = 'target code changed since previous audit/verification; re-freeze and re-verify required'
        cur.last_verification = nil
      elseif cur.status == 'obsolete' then
        cur.status = 'proposed'
      end
    else
      max_n = max_n + 1
      local copy = vim.deepcopy(inc)
      copy.id = string.format('CON-%03d', max_n)
      copy.updated_at = os.time()
      by_sig[s] = copy
      table.insert(out, copy)
    end
  end
  if opts.full_scope then
    for _, cur in ipairs(out) do
      local s = sig(cur)
      if not seen_sigs[s] and (cur.status == 'proposed' or cur.status == 'planned' or cur.status == 'verified' or cur.status == 'stale') then
        cur.status = 'obsolete'
        cur.stale_reason = 'candidate no longer detected in latest full audit'
        cur.last_verification = nil
        cur.updated_at = os.time()
      end
    end
  end
  return out, max_n
end

---@param ledger Coagent.Ledger
---@param id string
---@return table? candidate, integer? index, table[] all
function M.get_candidate(ledger, id)
  local all = M.load_candidates(ledger)
  local want = vim.trim(tostring(id or '')):upper()
  for i, c in ipairs(all) do
    if tostring(c.id or ''):upper() == want then
      return c, i, all
    end
  end
  return nil, nil, all
end

--- Format candidates table concisely for `/ledger consolidate list`.
---@param candidates table[]
---@return string
function M.format_candidates(candidates)
  if not candidates or #candidates == 0 then
    return 'No consolidation candidates found. Run `/ledger audit --local` first.'
  end
  local lines = {
    string.format('# Consolidation Candidates (%d)', #candidates),
    '',
    '| ID | Kind | Strategy | Risk | Status | Provenance | Est. Token Δ | Targets |',
    '|---|---|---|---|---|---|---:|---|',
  }
  for _, c in ipairs(candidates) do
    local red = c.estimated_reduction and c.estimated_reduction.code_tokens_est
    table.insert(lines, string.format(
      '| %s | %s | %s | %s | %s | %s | %s | %s |',
      tostring(c.id),
      tostring(c.kind or 'code'),
      tostring(c.strategy or 'refactor'),
      tostring(c.risk or 'medium'),
      tostring(c.status or 'proposed'),
      tostring(c.provenance or 'static_analysis'),
      red and ('-' .. tostring(red)) or '—',
      util.clip(table.concat(c.targets or {}, ', '), 60)
    ))
  end
  return table.concat(lines, '\n')
end

--- Stage 2: Build explicit Behavior Specification before modifying any code.
---@param candidate table
---@param opts {strategy:string?, tolerances:table?, research_checks:string[]?, frozen_tests:string[]?, frozen_configs:string[]?, frozen_expected:string[]?, commands:string[]?}?
---@return table spec
function M.build_behavior_spec(candidate, opts)
  opts = opts or {}
  local strategy = VALID_STRATEGY[opts.strategy] and opts.strategy or (candidate.strategy or 'refactor')
  return {
    version = 1,
    candidate_id = candidate.id,
    strategy = strategy,
    targets = vim.deepcopy(candidate.targets or {}),
    preserve = vim.deepcopy(candidate.preserve or {}),
    verification_commands = vim.deepcopy(opts.commands or {}),
    frozen_test_files = vim.deepcopy(opts.frozen_tests or {}),
    frozen_config_files = vim.deepcopy(opts.frozen_configs or {}),
    frozen_expected_files = vim.deepcopy(opts.frozen_expected or {}),
    research_checks = vim.deepcopy(opts.research_checks or {}),
    numerical_tolerances = vim.deepcopy(opts.tolerances or { rtol = 1e-4, atol = 1e-6 }),
    tolerance_locked = true,
    created_at = os.time(),
  }
end

--- Hash a list of workspace-relative test/verification files for tamper detection.
---@param ws Coagent.Workspace
---@param rel_files string[]
---@return table<string,string> hashes, string[] missing
local function hash_files(ws, rel_files)
  local hashes, missing = {}, {}
  for _, rel in ipairs(rel_files or {}) do
    local info = ws:check(rel)
    if info and info.inside and not info.symlink_escape and info.exists and not info.is_dir then
      local body = util.read_file(info.real or info.abs)
      if body ~= nil then
        hashes[rel] = vim.fn.sha256(body)
      else
        table.insert(missing, rel)
      end
    else
      table.insert(missing, rel)
    end
  end
  return hashes, missing
end

--- Run verification commands through coagent's existing command preparation,
--- permission policy (`Permissions`), and OS write sandbox (`Sandbox`) —
--- or an injected `run_fn` (tests). Never bypasses `readonly`, deny rules, or
--- unapproved commands.
---@param ctrl table?
---@param ws Coagent.Workspace
---@param commands string[]
---@param opts {run_fn:fun(cmd:string, cwd:string):table?, approved:boolean?}?
---@return table[] results, boolean all_passed, string? perm_err
local function run_frozen_commands(ctrl, ws, commands, opts)
  opts = opts or {}
  local results = {}
  local all_passed = true
  local perm_err = nil
  local Shell = require('coagent.tools.shell')
  local Sandbox = require('coagent.tools.sandbox')
  local process = require('coagent.tools.process')

  for _, cmd in ipairs(commands or {}) do
    local res
    if type(opts.run_fn) == 'function' then
      res = opts.run_fn(cmd, ws.root)
    else
      local cfg = (ctrl and ctrl.config) or require('coagent.config').defaults
      local cmd_cfg = cfg.commands or {}
      local probe = { ws = ws, config = cfg }
      local prepared, perr = Shell.run_command.prepare({ command = cmd }, probe)
      if not prepared then
        all_passed = false
        perm_err = 'verification command rejected: ' .. tostring(perr)
        table.insert(results, {
          command = cmd,
          exit_code = 1,
          ok = false,
          denied = true,
          summary = perm_err,
        })
      else
        local decision = { action = 'allow', sandbox = (cmd_cfg.sandbox == 'on') }
        if ctrl and ctrl.permissions then
          decision = ctrl.permissions:decide(Shell.run_command, { command = cmd }, prepared)
        end
        if decision.action == 'deny' then
          all_passed = false
          perm_err = 'verification command denied by permission policy: ' .. tostring(decision.reason)
          table.insert(results, {
            command = cmd,
            exit_code = 1,
            ok = false,
            denied = true,
            summary = perm_err,
          })
        elseif decision.action == 'ask' and opts.approved ~= true then
          all_passed = false
          perm_err = 'verification command requires approval (switch mode or pass approved=true): ' .. tostring(decision.reason)
          table.insert(results, {
            command = cmd,
            exit_code = 1,
            ok = false,
            needs_approval = true,
            summary = perm_err,
          })
        else
          local shell_bin = process.shell(cmd_cfg.shell)
          local argv = { shell_bin, '-c', prepared.command }
          local sandbox_used = nil
          if decision.sandbox then
            local wrapped, backend = Sandbox.wrap(argv, ws.root, cmd_cfg.sandbox_writable)
            if wrapped then
              argv, sandbox_used = wrapped, backend
            end
          end
          local sp = vim.system(argv, { cwd = prepared.cwd or ws.root, text = true }):wait(prepared.timeout_ms or 60000)
          res = {
            ok = sp and sp.code == 0,
            code = sp and sp.code or 1,
            output = (sp and ((sp.stdout or '') .. (sp.stderr or ''))) or '',
            sandbox = sandbox_used,
          }
        end
      end
    end
    if res then
      local exit_code = tonumber(res.code) or (res.ok and 0 or 1)
      local parsed = EvidenceLoop.parse_command_output(cmd, res.output or '', exit_code)
      local passed = (exit_code == 0) and (parsed.failed == nil or parsed.failed == 0)
      if not passed then
        all_passed = false
      end
      table.insert(results, {
        command = cmd,
        exit_code = exit_code,
        ok = passed,
        passed = parsed.passed,
        failed = parsed.failed,
        sandbox = res.sandbox,
        output_hash = vim.fn.sha256(tostring(res.output or '')):sub(1, 16),
        summary = util.clip(util.redact(tostring(res.output or '')), 300),
      })
    end
  end
  return results, all_passed, perm_err
end

--- Stage 3: Baseline & Test Freeze.
--- Runs fixed verification commands on the UNMODIFIED code, hashes all frozen
--- test/config/expected files + pre-consolidation code fingerprints, captures
--- baseline code metrics, and writes a sealed baseline file.
---@param ctrl table
---@param candidate table
---@param opts {commands:string[]?, frozen_tests:string[]?, frozen_configs:string[]?, frozen_expected:string[]?, strategy:string?, tolerances:table?, research_checks:string[]?, run_fn:fun(cmd:string, cwd:string):table?}?
---@return {ok:boolean, baseline:table?, err:string?}
function M.freeze_baseline(ctrl, candidate, opts)
  opts = opts or {}
  local ledger = ctrl.ledger
  local ws = ctrl.ws
  local spec = M.build_behavior_spec(candidate, opts)
  local test_hashes, missing_tests = hash_files(ws, spec.frozen_test_files)
  if #missing_tests > 0 then
    return { ok = false, err = 'frozen test file(s) missing: ' .. table.concat(missing_tests, ', ') }
  end
  local config_hashes, missing_configs = hash_files(ws, spec.frozen_config_files)
  if #missing_configs > 0 then
    return { ok = false, err = 'frozen config file(s) missing: ' .. table.concat(missing_configs, ', ') }
  end
  local expected_hashes, missing_expected = hash_files(ws, spec.frozen_expected_files)
  if #missing_expected > 0 then
    return { ok = false, err = 'frozen expected-output file(s) missing: ' .. table.concat(missing_expected, ', ') }
  end

  -- Measure baseline code metrics & pre-consolidation code fingerprints
  local all_paths = ledger:list_files()
  local code_metrics = CA.measure_workspace(ws, all_paths, { max_files = 1000 })
  local pre_code_fp = M.code_fingerprint(ws, candidate.targets or {})
  local pre_repo_fp = M.code_fingerprint(ws, all_paths)
  local target_bytes, target_lines = 0, 0
  for _, rel in ipairs(candidate.targets or {}) do
    local info = ws:check(rel)
    if info and info.inside and info.exists and not info.is_dir then
      local body = util.read_file(info.real or info.abs) or ''
      target_bytes = target_bytes + #body
      target_lines = target_lines + select(2, body:gsub('\n', '\n')) + 1
    end
  end

  local cmd_results, all_passed, perm_err = run_frozen_commands(ctrl, ws, spec.verification_commands, opts)
  if perm_err then
    return { ok = false, err = perm_err, command_results = cmd_results }
  end
  if #spec.verification_commands > 0 and not all_passed then
    return { ok = false, err = 'baseline verification failed on original code before consolidation; fix baseline tests first' }
  end

  local baseline = {
    version = 1,
    candidate_id = candidate.id,
    created_at = os.time(),
    spec = spec,
    spec_hash = spec_fingerprint(spec),
    pre_code_fingerprint = pre_code_fp,
    pre_repo_fingerprint = pre_repo_fp,
    isolation_note = 'frozen tests, configs, expected outputs, tolerances, and code states protected by SHA-256 verification',
    frozen_test_hashes = test_hashes,
    frozen_config_hashes = config_hashes,
    frozen_expected_hashes = expected_hashes,
    baseline_command_results = cmd_results,
    baseline_commands_executed = #cmd_results,
    baseline_passed = all_passed,
    baseline_metrics = {
      repo = code_metrics,
      target_files = #(candidate.targets or {}),
      target_lines = target_lines,
      target_bytes = target_bytes,
      target_code_tokens_est = math.ceil(target_bytes / 4),
      exact_tokenizer = false,
    },
  }
  baseline.baseline_hash = baseline_seal(baseline)

  local bpath = M.baseline_path(ledger, candidate.id)
  vim.fn.mkdir(vim.fs.dirname(bpath), 'p')
  util.write_file(bpath, vim.json.encode(baseline))

  -- Mark candidate as planned/frozen
  local _, idx, all = M.get_candidate(ledger, candidate.id)
  if idx then
    all[idx].status = 'planned'
    all[idx].strategy = spec.strategy
    all[idx].baseline_path = bpath
    all[idx].last_verification = nil
    M.save_candidates(ledger, all)
  end
  return { ok = true, baseline = baseline }
end

--- Stage 4 prompt builder for Verified Consolidation (`/ledger consolidate CON-NNN`).
---@param ledger Coagent.Ledger
---@param candidate table
---@param baseline table?
---@param opts {strategy:string?}?
---@return string
function M.build_consolidation_prompt(ledger, candidate, baseline, opts)
  opts = opts or {}
  local strategy = VALID_STRATEGY[opts.strategy] and opts.strategy or (candidate.strategy or 'refactor')
  local lines = {
    string.format('Execute Verified Consolidation for candidate **%s** (strategy: `%s`).', candidate.id, strategy),
    'Reason: ' .. tostring(candidate.reason or ''),
    'Targets: `' .. table.concat(candidate.targets or {}, '`, `') .. '`',
  }
  if #(candidate.preserve or {}) > 0 then
    table.insert(lines, 'Must preserve:\n- ' .. table.concat(candidate.preserve, '\n- '))
  end
  if #(candidate.affected_experiments or {}) > 0 then
    table.insert(lines, 'Affected historical experiments (preserve reproducibility & manifest linkage): ' .. table.concat(candidate.affected_experiments, ', '))
  end
  table.insert(lines, '')
  table.insert(lines, 'Strict Verified Consolidation Rules:')
  table.insert(lines, '- Follow strategy `' .. strategy .. '` (`refactor`: extract shared code preserving structure; `rebuild`: clean spec-driven reimplementation; `archive`: separate rejected method while keeping it reproducible).')
  table.insert(lines, '- Do NOT modify, delete, or weaken frozen test files or relax numerical tolerances.')
  table.insert(lines, '- Keep intentionally different research methods separate; consolidate only genuinely equivalent duplicated logic.')
  table.insert(lines, '- After edits, run `/ledger consolidate --verify ' .. candidate.id .. '` for independent verification before accepting.')
  if baseline and baseline.spec and #(baseline.spec.frozen_test_files or {}) > 0 then
    table.insert(lines, 'Frozen test files (DO NOT MODIFY): `' .. table.concat(baseline.spec.frozen_test_files, '`, `') .. '`')
  end
  return table.concat(lines, '\n')
end

--- Check all frozen files (tests, configs, expected outputs) and baseline seal/tolerances.
---@param ws Coagent.Workspace
---@param baseline table
---@return boolean intact, string[] tampered_files, string? err
local function check_frozen_integrity(ws, baseline)
  if type(baseline) ~= 'table' then
    return false, {}, 'baseline metadata missing or corrupted'
  end
  if baseline.spec_hash and spec_fingerprint(baseline.spec) ~= baseline.spec_hash then
    return false, {}, 'frozen Behavior Spec (commands, tolerances, or file list) was modified after freeze'
  end
  if baseline.baseline_hash and baseline_seal(baseline) ~= baseline.baseline_hash then
    return false, {}, 'frozen baseline metadata seal mismatch (tampering detected)'
  end
  local tampered = {}
  local function verify_map(tbl)
    for rel, old_hash in pairs(tbl or {}) do
      local info = ws:check(rel)
      local body = (info and info.inside and not info.symlink_escape and info.exists and not info.is_dir) and util.read_file(info.real or info.abs) or nil
      if not body or vim.fn.sha256(body) ~= old_hash then
        table.insert(tampered, rel)
      end
    end
  end
  verify_map(baseline.frozen_test_hashes)
  verify_map(baseline.frozen_config_hashes)
  verify_map(baseline.frozen_expected_hashes)
  table.sort(tampered)
  if #tampered > 0 then
    return false, tampered, 'frozen verification file(s) (test/config/expected) were modified: ' .. table.concat(tampered, ', ')
  end
  return true, {}, nil
end

--- Stage 5: Independent Verification against the frozen baseline.
--- Verifies:
---   1. Zero tampering with frozen test/config/expected files, tolerances, or baseline seal.
---   2. At least one frozen verification command was actually executed and ALL passed
---      (code reduction can NEVER offset missing or failing tests).
---   3. Quantitative before/after reduction metrics & post-consolidation code fingerprints.
---   4. Affected experiment reproducibility manifests remain non-unavailable.
---@param ctrl table
---@param con_id string
---@param opts {run_fn:fun(cmd:string, cwd:string):table?, isolation_mode:string?}?
---@return table verification
function M.verify_independent(ctrl, con_id, opts)
  opts = opts or {}
  local ledger = ctrl.ledger
  local ws = ctrl.ws
  local cand, idx, all = M.get_candidate(ledger, con_id)
  if not cand then
    return { ok = false, err = 'unknown consolidation candidate: ' .. tostring(con_id) }
  end
  local bpath = M.baseline_path(ledger, cand.id)
  local baseline = util.json_decode(util.read_file(bpath) or '')
  if type(baseline) ~= 'table' then
    return { ok = false, err = 'no frozen baseline found for ' .. cand.id .. ' (run freeze_baseline first)' }
  end

  -- 1. Check frozen test/config/expected/tolerance/seal integrity (tamper detection!)
  local intact, tampered, tamper_err = check_frozen_integrity(ws, baseline)
  if not intact then
    local fail_res = {
      ok = false,
      candidate_id = cand.id,
      verified_at = os.time(),
      tampered_tests = tampered,
      frozen_tests_intact = false,
      commands_passed = false,
      commands_executed = 0,
      isolation_mode = opts.isolation_mode or 'hash_verified_in_workspace',
      err = tamper_err,
    }
    if idx then
      all[idx].last_verification = fail_res
      all[idx].status = 'planned'
      M.save_candidates(ledger, all)
    end
    return fail_res
  end

  -- 2. Execute frozen verification commands through permission/sandbox policy (MUST execute >= 1 command!)
  local frozen_cmds = (baseline.spec and baseline.spec.verification_commands) or {}
  local cmd_results, all_passed, perm_err = run_frozen_commands(ctrl, ws, frozen_cmds, opts)
  local commands_executed = #cmd_results
  local tests_ok = (perm_err == nil) and (commands_executed > 0) and all_passed

  -- 3. Measure post-consolidation code metrics, deltas & fingerprints
  local all_paths = ledger:list_files()
  local after_repo = CA.measure_workspace(ws, all_paths, { max_files = 1000 })
  local post_code_fp = M.code_fingerprint(ws, cand.targets or {})
  local post_repo_fp = M.code_fingerprint(ws, all_paths)
  local target_bytes, target_lines, existing_targets = 0, 0, 0
  for _, rel in ipairs(cand.targets or {}) do
    local info = ws:check(rel)
    if info and info.inside and info.exists and not info.is_dir then
      existing_targets = existing_targets + 1
      local body = util.read_file(info.real or info.abs) or ''
      target_bytes = target_bytes + #body
      target_lines = target_lines + select(2, body:gsub('\n', '\n')) + 1
    end
  end
  local bm = baseline.baseline_metrics or {}
  local before_tok = bm.target_code_tokens_est or 0
  local after_tok = math.ceil(target_bytes / 4)
  local before_repo = bm.repo or {}

  local reduction = {
    target_files_delta = existing_targets - (bm.target_files or 0),
    target_lines_delta = target_lines - (bm.target_lines or 0),
    target_tokens_delta = after_tok - before_tok,
    repo_tokens_delta = (after_repo.code_tokens_est or 0) - (before_repo.code_tokens_est or 0),
    repo_clusters_delta = (after_repo.cluster_count or 0) - (before_repo.cluster_count or 0),
    repo_dep_edges_delta = (after_repo.dependency_edges or 0) - (before_repo.dependency_edges or 0),
    exact_tokenizer = false,
  }

  -- 4. Verify affected experiments still have non-unavailable manifests
  local broken_exps = {}
  if ctrl.experiments and ctrl.experiments:enabled() then
    for _, eid in ipairs(cand.affected_experiments or {}) do
      local m = ctrl.experiments:manifest(eid)
      if not m or (m.reproducibility and m.reproducibility.status == 'unavailable') then
        table.insert(broken_exps, eid)
      end
    end
  end

  local measurable_improvement = (reduction.target_tokens_delta < 0)
    or (reduction.repo_tokens_delta < 0)
    or (reduction.repo_clusters_delta < 0)
    or (cand.strategy == 'archive')

  -- Strict gate: missing or failing frozen tests can NEVER be offset by code reduction!
  local ok = tests_ok and (#broken_exps == 0) and measurable_improvement
  local result = {
    ok = ok,
    candidate_id = cand.id,
    verified_at = os.time(),
    isolation_mode = opts.isolation_mode or 'hash_verified_in_workspace',
    frozen_tests_intact = true,
    commands_passed = tests_ok,
    commands_executed = commands_executed,
    command_results = cmd_results,
    broken_experiments = broken_exps,
    measurable_improvement = measurable_improvement,
    reduction = reduction,
    -- Binding fingerprints tying pre-code, frozen tests/spec, post-code, and acceptance state
    spec_hash = baseline.spec_hash,
    baseline_hash = baseline.baseline_hash,
    pre_code_fingerprint = baseline.pre_code_fingerprint,
    post_code_fingerprint = post_code_fp,
    post_repo_fingerprint = post_repo_fp,
    err = perm_err
      or (commands_executed == 0 and 'no frozen verification commands executed (code reduction cannot offset missing tests)')
      or (not all_passed and 'frozen verification command(s) failed (code reduction cannot offset test failures)')
      or (#broken_exps > 0 and ('affected experiment(s) lost reproducibility: ' .. table.concat(broken_exps, ', ')))
      or (not measurable_improvement and 'no measurable token/duplication reduction achieved')
      or nil,
  }

  if idx then
    all[idx].provenance = 'verified'
    all[idx].last_verification = result
    if ok then
      all[idx].status = 'verified'
    else
      all[idx].status = 'planned'
    end
    M.save_candidates(ledger, all)
  end
  return result
end

--- Stage 6 & 7: Acceptance gate & Ledger update.
--- Refuses acceptance unless:
---   1. Independent verification succeeded with >= 1 executed frozen command.
---   2. Live workspace target & repo code fingerprints STILL match the exact verified state.
---   3. Frozen test/config/expected files, tolerances, and baseline seal are STILL intact.
---@param ledger Coagent.Ledger
---@param con_id string
---@return boolean ok, string? err
function M.accept_candidate(ledger, con_id)
  local cand, idx, all = M.get_candidate(ledger, con_id)
  if not cand then
    return false, 'unknown candidate: ' .. tostring(con_id)
  end
  local v = cand.last_verification
  if not (v and v.ok == true and v.commands_passed == true and (v.commands_executed or 0) > 0 and v.frozen_tests_intact == true) then
    return false, 'candidate ' .. cand.id .. ' has not passed independent verification; run `--verify ' .. cand.id .. '` first'
  end

  -- Re-verify frozen files, tolerances, baseline seal, and exact post-verification code state!
  local bpath = M.baseline_path(ledger, cand.id)
  local baseline = util.json_decode(util.read_file(bpath) or '')
  local intact, _, tamper_err = check_frozen_integrity(ledger.ws, baseline)
  if not intact or (v.baseline_hash and baseline and baseline.baseline_hash ~= v.baseline_hash) then
    all[idx].status = 'stale_verification'
    all[idx].last_verification.ok = false
    all[idx].last_verification.invalidated_reason = tamper_err or 'baseline changed after verification'
    M.save_candidates(ledger, all)
    return false, 'verification invalidated before accept: ' .. tostring(tamper_err or 'baseline changed after --verify')
  end

  local cur_target_fp = M.code_fingerprint(ledger.ws, cand.targets or {})
  local cur_repo_fp = M.code_fingerprint(ledger.ws, ledger:list_files())
  if (v.post_code_fingerprint and cur_target_fp ~= v.post_code_fingerprint)
    or (v.post_repo_fingerprint and cur_repo_fp ~= v.post_repo_fingerprint) then
    all[idx].status = 'stale_verification'
    all[idx].last_verification.ok = false
    all[idx].last_verification.invalidated_reason = 'workspace code modified after --verify'
    M.save_candidates(ledger, all)
    return false, 'verification invalidated: workspace code changed after --verify; re-run `--verify ' .. cand.id .. '` before accepting'
  end

  all[idx].status = 'accepted'
  all[idx].accepted_at = os.time()
  all[idx].accepted_code_fingerprint = cur_target_fp
  all[idx].accepted_repo_fingerprint = cur_repo_fp
  M.save_candidates(ledger, all)
  ledger:add_subtask({
    kind = 'decision',
    title = 'Accepted consolidation ' .. cand.id,
    note = string.format(
      'Consolidated %s (%s): target_tokens_delta=%d, repo_clusters_delta=%d (verified independently; code_fp=%s).',
      table.concat(cand.targets or {}, ', '),
      tostring(cand.strategy or 'refactor'),
      tonumber(v.reduction and v.reduction.target_tokens_delta) or 0,
      tonumber(v.reduction and v.reduction.repo_clusters_delta) or 0,
      tostring(cur_target_fp):sub(1, 12)
    ),
  })
  return true
end

---@param ledger Coagent.Ledger
---@param con_id string
---@param reason string?
---@return boolean ok, string? err
function M.reject_candidate(ledger, con_id, reason)
  local cand, idx, all = M.get_candidate(ledger, con_id)
  if not cand then
    return false, 'unknown candidate: ' .. tostring(con_id)
  end
  all[idx].status = 'rejected'
  all[idx].rejected_reason = reason or 'rejected by user'
  all[idx].rejected_at = os.time()
  M.save_candidates(ledger, all)
  return true
end

--- Transparent ROI / break-even calculation for consolidation investment (Phase 6).
---@param upfront_credits number
---@param baseline_task_credits number
---@param reduction_ratio number (0..1)
---@return {upfront_credits:number, baseline_task_credits:number, optimized_task_credits:number, savings_per_task:number, break_even_tasks:integer?}
function M.break_even(upfront_credits, baseline_task_credits, reduction_ratio)
  local up = tonumber(upfront_credits) or 0
  local base = tonumber(baseline_task_credits) or 0
  local r = math.max(0, math.min(0.99, tonumber(reduction_ratio) or 0))
  local opt = base * (1 - r)
  local sav = base - opt
  local be = (sav > 1e-9 and up > 0) and math.ceil(up / sav) or (up <= 0 and 0 or nil)
  return {
    upfront_credits = up,
    baseline_task_credits = base,
    optimized_task_credits = opt,
    savings_per_task = sav,
    break_even_tasks = be,
  }
end

return M
