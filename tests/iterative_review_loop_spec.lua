--- Comprehensive offline regression & integration tests for the
--- Independent Iterative Review Loop (`roles.final_check = 'critic_loop'`).
--- Uses Mock Backend & Mock Runtime only (zero network access).
local config = require('coagent.config')
local Agent = require('coagent.agent')
local Roles = require('coagent.agent.roles')
local FinalCheck = require('coagent.agent.final_check')
local ReviewLedger = require('coagent.agent.review_ledger')
local CriticVerifier = require('coagent.agent.critic_verifier')
local Session = require('coagent.agent.session')
local Runtime = require('coagent.runtime')
local Render = require('coagent.ui.render')
local Mock = require('coagent.backend.mock')
local util = require('coagent.core.util')
local sandbox_mod = require('coagent.tools.sandbox')

--- Temporarily simulate a host without OS-level sandboxing so tests that specifically
--- verify secondary defense-in-depth detectors (`readonly_violation` / `repro_tampered`)
--- behave deterministically on CI runners where `bwrap` or `sandbox-exec` IS active.
local function with_unsandboxed_host(fn)
  local orig = sandbox_mod.backend
  sandbox_mod.backend = function() return nil end
  local ok, err = pcall(fn)
  sandbox_mod.backend = orig
  if not ok then
    error(err, 0)
  end
end

local function mkrepo(extra_files)
  local root = vim.fn.tempname() .. '-irl-repo'
  vim.fn.mkdir(root, 'p')
  util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b) return a + b end\nreturn M\n')
  for rel, body in pairs(extra_files or {}) do
    local p = root .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(p), 'p')
    util.write_file(p, body)
  end
  vim.system({ 'git', 'init', '-q' }, { cwd = root }):wait()
  vim.system({ 'git', 'config', 'user.email', 'test@example.com' }, { cwd = root }):wait()
  vim.system({ 'git', 'config', 'user.name', 'Test' }, { cwd = root }):wait()
  vim.system({ 'git', 'add', '-A' }, { cwd = root }):wait()
  vim.system({ 'git', 'commit', '-q', '-m', 'init' }, { cwd = root }):wait()
  return vim.uv.fs_realpath(root) or root
end

local function make_ctrl(root, backend, extra_cfg)
  local base = vim.fn.tempname() .. '-irl-state'
  local ldir, sdir, udir = base .. '/ledger', base .. '/sessions', base .. '/usage'
  vim.fn.mkdir(ldir, 'p')
  vim.fn.mkdir(sdir, 'p')
  vim.fn.mkdir(udir, 'p')
  local cfg = vim.tbl_deep_extend('force', config.defaults(), {
    model = 'builder-model',
    data_dir = sdir,
    usage = { dir = udir },
    ledger = { enabled = true, dir = ldir, auto_update = false, auto_capture = false },
    mode = 'auto',
    auto = {
      workspaces = { root },
      allowed_commands = { { 'sh' }, { 'true' }, { 'false' }, { 'grep' }, { 'test' } },
    },
    prompt_director = { enabled = false },
    supervisor = { enabled = false },
  }, extra_cfg or {})
  local ctrl = Agent.build({ config = cfg, backend = backend, root = root })
  return ctrl, base
end

--- Programmable role-aware Mock Backend (distinguishes `req.role` = 'builder' vs 'critic' vs 'review_gate').
local function make_routed_mock(handlers)
  local counts = { builder = 0, critic = 0, review_gate = 0, other = 0 }
  local seen = {}
  local function handle(req, cb)
    local role = req.role or 'builder'
    counts[role] = (counts[role] or 0) + 1
    table.insert(seen, { role = role, model = req.model, messages = vim.deepcopy(req.messages or {}), tools = req.tools })
    local fn = handlers[role] or handlers.default
    local res, err = nil, nil
    if type(fn) == 'function' then
      res, err = fn(req, counts[role], seen)
    elseif type(fn) == 'table' then
      res = fn[counts[role]] or fn[#fn]
    else
      res = { content = 'ok', model = req.model or 'mock', usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 } }
    end
    if type(res) == 'table' and res._delay_ms then
      local delay = res._delay_ms
      vim.defer_fn(function()
        if cb then cb(res, err) end
      end, delay)
      return
    end
    if cb then
      vim.schedule(function() cb(res, err) end)
    end
    return res, err
  end
  local backend = {
    counts = counts,
    seen = seen,
    ask = function(_, req)
      local async = require('coagent.core.async')
      local fut = async.future()
      handle(req, function(r, e) fut.resolve({ r, e }) end)
      local pair = fut.wait()
      async.main()
      return pair[1], pair[2]
    end,
    stream = function(_, req, opts)
      local async = require('coagent.core.async')
      local fut = async.future()
      handle(req, function(r, e)
        if r and r.content and opts and opts.on_delta then
          opts.on_delta(r.content)
        end
        fut.resolve({ r, e })
      end)
      local pair = fut.wait()
      async.main()
      return pair[1], pair[2]
    end,
    models = function()
      return {
        { id = 'builder-model', name = 'Builder' },
        { id = 'critic-model', name = 'Critic' },
      }
    end,
  }
  return backend
end

describe('Independent Iterative Review Loop (critic_loop)', function()
  local cleanups = {}
  local function track(...)
    for i = 1, select('#', ...) do
      table.insert(cleanups, (select(i, ...)))
    end
  end

  after_each(function()
    for _, p in ipairs(cleanups) do
      pcall(vim.fn.delete, p, 'rf')
    end
    cleanups = {}
  end)

  it('1. Round 1 clean ACCEPT finishes in 1 critic pass with COMPLETED', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n)
        if n == 1 then
          util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b) return a + b end\n-- clean\nreturn M\n')
          return { content = 'Updated app.lua cleanly.', model = 'builder-model', usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 } }
        end
        return { content = 'Done', model = 'builder-model' }
      end,
      critic = function()
        return {
          content = '{"verdict":"ACCEPT","summary":"Clean change, no defects.","resolved_ids":[],"findings":[]}',
          model = 'critic-model',
          usage = { input_tokens = 40, output_tokens = 20, total_tokens = 60 },
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 5, independent_verification = false, final_full_review = true },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Update app.lua')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(1, backend.counts.critic)
    assert.are.equal('accepted', ctrl.session.review_state.status)
    assert.are.equal(1, ctrl.session.review_state.round)
  end)

  it('2. Round 1 finding -> Builder repair -> Round 2 incremental ACCEPT -> Final Full Review ACCEPT', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n)
        if n == 1 then
          util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b) return a - b end\nreturn M\n')
          return { content = 'Implemented add.', model = 'builder-model', usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 } }
        end
        util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b) return a + b end\nreturn M\n')
        return { content = 'Fixed F001 subtraction typo.', model = 'builder-model', usage = { input_tokens = 25, output_tokens = 10, total_tokens = 35 } }
      end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Bug in add()',
              findings = {
                { severity = 'P1', category = 'bug', path = 'app.lua', line = 2, description = 'add subtracts instead of adding', expected = 'a + b', actual = 'a - b' },
              },
            }),
            model = 'critic-model',
            usage = { input_tokens = 30, output_tokens = 20, total_tokens = 50 },
          }
        elseif n == 2 then
          return {
            content = '{"verdict":"ACCEPT","summary":"F001 fixed.","resolved_ids":["F001"],"findings":[]}',
            model = 'critic-model',
            usage = { input_tokens = 25, output_tokens = 15, total_tokens = 40 },
          }
        end
        -- n == 3: final full review pass
        return {
          content = '{"verdict":"ACCEPT","summary":"Final full diff verified.","resolved_ids":[],"findings":[]}',
          model = 'critic-model',
          usage = { input_tokens = 35, output_tokens = 15, total_tokens = 50 },
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 5, independent_verification = false, final_full_review = true },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Fix add function')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(2, backend.counts.builder)
    assert.are.equal(3, backend.counts.critic) -- R1 + R2 incremental + R2 final_full
    assert.are.equal('accepted', ctrl.session.review_state.status)
    assert.are.equal('resolved', ctrl.session.review_state.findings[1].status)
    assert.are.equal(2, ctrl.session.review_state.findings[1].resolved_round)
  end)

  it('3. Multi-round regression: fixing F001 introduces permission widening (0600 -> 0644) -> detected as F002 -> fixed -> ACCEPTED', function()
    local root = mkrepo({ ['secret.cfg'] = 'token=v1\n' })
    track(root)
    vim.uv.fs_chmod(root .. '/secret.cfg', tonumber('600', 8))
    local backend = make_routed_mock({
      builder = function(_, n)
        if n == 1 then
          -- Round 1 bug: forgot to preserve config key
          util.write_file(root .. '/secret.cfg', 'bad\n')
          return { content = 'Updated secret.cfg', model = 'builder-model' }
        elseif n == 2 then
          -- Round 2 fix for F001 accidentally widens mode from 0600 -> 0644!
          util.write_file(root .. '/secret.cfg', 'token=v2\n')
          vim.uv.fs_chmod(root .. '/secret.cfg', tonumber('644', 8))
          return { content = 'Fixed content in secret.cfg', model = 'builder-model' }
        else
          -- Round 3 fixes F002 permission widening back to 0600
          vim.uv.fs_chmod(root .. '/secret.cfg', tonumber('600', 8))
          return { content = 'Restored 0600 permission on secret.cfg and added regression test', model = 'builder-model' }
        end
      end,
      critic = function(_, n)
        local st = vim.uv.fs_lstat(root .. '/secret.cfg')
        local perm = st and (st.mode % 512) or 0
        local body = util.read_file(root .. '/secret.cfg') or ''
        if not body:find('token=v2', 1, true) then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Missing updated token=v2 value',
              findings = { { severity = 'P1', category = 'bug', path = 'secret.cfg', line = 1, description = 'secret.cfg missing token=v2' } },
            }),
            model = 'critic-model',
          }
        elseif perm ~= tonumber('600', 8) then
          -- Independent critic inspects real file mode and catches the newly introduced permission widening!
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'F001 resolved, but new permission widening introduced (0600 -> 0644)',
              resolved_ids = { 'F001' },
              findings = {
                {
                  severity = 'P0',
                  category = 'permission',
                  path = 'secret.cfg',
                  line = 1,
                  description = 'Fix widened secret.cfg permissions from 0600 to 0644',
                  expected = '0600',
                  actual = string.format('0%o', perm),
                },
              },
            }),
            model = 'critic-model',
          }
        end
        return {
          content = vim.json.encode({
            verdict = 'ACCEPT',
            summary = 'Both content and 0600 permission verified.',
            resolved_ids = { 'F002' },
            findings = {},
          }),
          model = 'critic-model',
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 5, independent_verification = false, final_full_review = true },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Update secret.cfg preserving 0600 permissions')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(3, backend.counts.builder)
    assert.are.equal(tonumber('600', 8), vim.uv.fs_lstat(root .. '/secret.cfg').mode % 512)
    local st = ctrl.session.review_state
    assert.are.equal(2, #st.findings)
    assert.are.equal('F001', st.findings[1].id)
    assert.are.equal('resolved', st.findings[1].status)
    assert.are.equal('F002', st.findings[2].id)
    assert.are.equal('permission', st.findings[2].category)
    assert.are.equal('resolved', st.findings[2].status)
  end)

  it('4. Repeated identical finding hits max_same_failure and fails closed (FAILED, never COMPLETED) without duplicating F001', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        return { content = 'Tried again.', model = 'builder-model' }
      end,
      critic = function()
        return {
          content = vim.json.encode({
            verdict = 'REPAIR',
            summary = 'Still broken',
            findings = {
              { severity = 'P1', category = 'bug', path = 'app.lua', line = 2, description = 'null pointer crash on empty input' },
            },
          }),
          model = 'critic-model',
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 6, max_same_failure = 2, max_no_progress = 4, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Handle empty input in app.lua')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_stopped', sum.reason)
    -- Deduplication: MUST still be only 1 finding (`F001`), NOT 3 duplicates!
    assert.are.equal(1, #ctrl.session.review_state.findings)
    assert.are.equal('F001', ctrl.session.review_state.findings[1].id)
    assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('repeated identical', 1, true))
  end)

  it('5. Post-review edit invalidates accepted fingerprint and requires fresh re-review', function()
    local root = mkrepo()
    track(root)
    local ctrl, sdir = make_ctrl(root, make_routed_mock({}), {})
    track(sdir)
    local fp1 = ReviewLedger.compute_fingerprint(ctrl)
    local state = ReviewLedger.new({ baseline_fingerprint = fp1 })
    state.round = 1
    local dec = ReviewLedger.decide_next(state, { verdict = 'accept', current_fingerprint = fp1 })
    assert.are.equal('ACCEPT', dec.action)
    assert.is_true(ReviewLedger.is_acceptance_fresh(state, fp1))

    -- Mutate file AFTER review acceptance!
    util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b) return 0 end\nreturn M\n')
    local fp2 = ReviewLedger.compute_fingerprint(ctrl)
    assert.are_not.equal(fp1, fp2)
    assert.is_false(ReviewLedger.is_acceptance_fresh(state, fp2))
  end)

  it('6. Critic error, timeout, and malformed output ALL fail closed (FAILED, never LGTM)', function()
    local root = mkrepo()
    track(root)
    for _, case in ipairs({
      { name = 'error', fn = function() return nil, 'network down' end, expect_reason = 'critic_loop_error' },
      { name = 'timeout', fn = function() return { timeout = true }, 'timed out' end, expect_reason = 'critic_loop_timeout' },
      { name = 'malformed', fn = function() return { content = 'not valid json at all', model = 'critic-model' } end, expect_reason = 'critic_loop_error' },
    }) do
      local backend = make_routed_mock({
        builder = function() return { content = 'done', model = 'builder-model' } end,
        critic = case.fn,
      })
      local ctrl, sdir = make_ctrl(root, backend, {
        roles = {
          final_check = 'critic_loop',
          critic_model = 'critic-model',
          review_gate = { mode = 'always' },
          critic = { max_rounds = 3, independent_verification = false },
        },
      })
      track(sdir)
      local done, sum = false, nil
      ctrl.events:on('done', function(s) sum, done = s, true end)
      ctrl:submit('Case ' .. case.name)
      assert.is_true(vim.wait(4000, function() return done end, 15))
      assert.are.equal('FAILED', sum.state, case.name)
      assert.are.equal(case.expect_reason, sum.reason, case.name)
    end
  end)

  it('7 & 8. Native-only Copilot mode AND same-model Critic run with completely independent conversation history', function()
    local root = mkrepo()
    track(root)
    local critic_saw_builder_secret = false
    local backend = make_routed_mock({
      builder = function()
        return { content = 'Done. (INTERNAL_BUILDER_THOUGHT_XYZ)', model = 'same-model' }
      end,
      critic = function(req)
        -- Critic MUST receive fresh messages without Builder's multi-turn internal history
        assert.are.equal(1, #req.messages)
        assert.are.equal('same-model', req.model)
        if tostring(req.messages[1].content):find('OLDER_UNRELATED_HISTORY_SECRET', 1, true) then
          critic_saw_builder_secret = true
        end
        return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'same-model' }
      end,
    })
    -- Notice: NO critic_model, NO strong_model, NO external runtime -> pure single-model Native Copilot!
    local ctrl, sdir = make_ctrl(root, backend, {
      model = 'same-model',
      runtime = { default = 'native' },
      roles = {
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    table.insert(ctrl.session.messages, { role = 'assistant', content = 'OLDER_UNRELATED_HISTORY_SECRET' })
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Do native same-model task')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_false(critic_saw_builder_secret)
    assert.are.equal(1, backend.counts.critic)
  end)

  it('9. Cross-runtime roles: Builder on Antigravity + Critic on Codex with strict usage separation & zero Copilot calls', function()
    local root = mkrepo()
    track(root)
    local builder_calls, critic_calls = 0, 0
    Runtime.register({
      id = 'irl_mock_agy',
      label = 'Mock Antigravity',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4' } end,
      start = function(task, _, cbs)
        builder_calls = builder_calls + 1
        util.write_file(task.cwd .. '/app.lua', builder_calls == 1 and 'return { v = 1 }\n' or 'return { v = 2 }\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = 'gemini-4',
            text = 'Builder pass ' .. builder_calls,
            usage = { input_tokens = 50, output_tokens = 25, total_tokens = 75 },
          })
        end)
        return { id = 'irl_mock_agy', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'irl_mock_codex',
      label = 'Mock Codex',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(_, _, cbs)
        critic_calls = critic_calls + 1
        local reply = critic_calls == 1
            and '{"verdict":"REPAIR","summary":"Need v=2","findings":[{"severity":"P1","category":"bug","path":"app.lua","line":1,"description":"v must be 2"}]}'
          or '{"verdict":"ACCEPT","summary":"v=2 verified","resolved_ids":["F001"],"findings":[]}'
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = 'gpt-6.2-sol',
            text = reply,
            usage = { input_tokens = 40, output_tokens = 20, total_tokens = 60 },
          })
        end)
        return { id = 'irl_mock_codex', ok = true, cancel = function() end }
      end,
    })
    local poison = {
      ask = function() error('POISON COPILOT CALLED') end,
      stream = function() error('POISON COPILOT CALLED') end,
      models = function() return {} end,
    }
    local ctrl, sdir = make_ctrl(root, poison, {
      runtime = { default = 'native' },
      roles = {
        builder_runtime = 'irl_mock_agy',
        critic_runtime = 'irl_mock_codex',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Set v = 2 in app.lua')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(2, builder_calls)
    assert.are.equal(2, critic_calls)
    local su = ctrl.session.usage_totals
    assert.are.equal(150, su.by_runtime.irl_mock_agy.tokens)
    assert.are.equal(120, su.by_runtime.irl_mock_codex.tokens)
    assert.is_nil(su.by_runtime.native)
  end)

  it('10 & 11. Critic cannot mutate production files (blocked/readonly_violation) AND CAN write & run isolated scratch repro tests', function()
    local root = mkrepo()
    track(root)
    local ctrl, sdir = make_ctrl(root, make_routed_mock({}), {})
    track(sdir)
    local verifier = CriticVerifier.new(ctrl, 'unit-verify')
    local item = { type = 'advisor', children = {} }

    -- (a) Attempting to call production `write_file` / `edit_file` / `delete_file` is HARD DENIED
    local out_w, meta_w = verifier:run_tool(ctrl.gen, item, { name = 'write_file', arguments = '{"path":"app.lua","content":"hacked"}' }, 2000)
    assert.is_true(meta_w.production_write_blocked)
    assert.is_truthy(out_w:find('DENIED', 1, true))

    -- (b) Attempting path traversal / absolute path in `critic_write_repro` is HARD DENIED
    local ok_esc, msg_esc = verifier:write_repro('../escape.lua', 'bad')
    assert.is_false(ok_esc)
    assert.is_truthy(msg_esc:find('DENIED', 1, true))
    local ok_abs, msg_abs = verifier:write_repro(root .. '/app.lua', 'bad')
    assert.is_false(ok_abs)
    assert.is_truthy(msg_abs:find('DENIED', 1, true))

    -- (c) Without OS sandbox (nested sandbox), potentially mutating shell commands are REFUSED by default (fail-closed)
    local ok_r, _, rec = verifier:write_repro('repro_F001.sh', '#!/bin/sh\ngrep -q "return a + b" "' .. root .. '/app.lua"\n', 'sh "$CRITIC_SCRATCH_DIR/repro_F001.sh"')
    assert.is_true(ok_r)
    assert.is_not_nil(rec.path)
    assert.is_not_nil(rec.sha256)
    -- Writing & executing a legitimate isolated scratch repro test SUCCEEDS with live repo untouched
    local ok_v, out_v, meta_v = verifier:run_verify('sh "' .. rec.path .. '"', { cwd_mode = 'scratch', gen = ctrl.gen, allow_unsandboxed = true })
    assert.is_true(ok_v, tostring(out_v))
    assert.are.equal(0, meta_v.exit_code)

    -- (d) Defense-in-depth when OS sandbox is unavailable: a command that mutates a live workspace file triggers READONLY_VIOLATION!
    with_unsandboxed_host(function()
      local ok_mut, out_mut, meta_mut = verifier:run_verify("sh -c 'echo mutated > \"" .. root .. "/app.lua\"'", { cwd_mode = 'scratch', gen = ctrl.gen, allow_unsandboxed = true })
      assert.is_false(ok_mut)
      assert.is_true(meta_mut.readonly_violation)
      assert.is_truthy(out_mut:find('READONLY_VIOLATION', 1, true))
    end)

    verifier:cleanup()
    assert.is_nil(vim.uv.fs_lstat(verifier.scratch_dir))
  end)

  it('12. Budget exhaustion and user cancellation halt subsequent review rounds cleanly', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        return { content = 'Done', model = 'builder-model', usage = { input_tokens = 60, output_tokens = 60, total_tokens = 120 } }
      end,
      critic = function()
        return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      limits = { max_task_tokens = 100 },
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Exceed token budget before critic')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_budget', sum.reason)
    assert.are.equal(0, backend.counts.critic)
  end)

  it('13. Session serialize/deserialize & resume_review_loop preserve findings & verification state across reload', function()
    local root = mkrepo()
    track(root)
    local backend1 = make_routed_mock({
      builder = function() return { content = 'Fixed', model = 'builder-model' } end,
      critic = function()
        return { content = '{"verdict":"ACCEPT","summary":"Verified after resume","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend1, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local st = ReviewLedger.new({ request = 'Fix bug', max_rounds = 4 })
    st.round = 1
    ReviewLedger.upsert_finding(st, { severity = 'P1', category = 'bug', path = 'app.lua', line = 2, description = 'missing check' }, 1)
    ctrl.session.review_state = st

    -- Serialize & reload session (simulating Neovim restart / pause)
    local raw = ctrl.session:serialize()
    local restored = Session.deserialize(raw)
    assert.is_not_nil(restored.review_state)
    assert.are.equal('paused', restored.review_state.status)
    assert.are.equal(1, #restored.review_state.findings)
    assert.are.equal('F001', restored.review_state.findings[1].id)

    ctrl.session = restored
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    local ok_res, err_res = ctrl:resume_review_loop()
    assert.is_true(ok_res, tostring(err_res))
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal('accepted', ctrl.session.review_state.status)
    assert.are.equal('resolved', ctrl.session.review_state.findings[1].status)
  end)

  it('14. Classic one-shot `critic` mode remains 100% backward compatible (runs once)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Draft answer', model = 'builder-model' } end,
      critic = function() return { content = '1. Fix edge case in app.lua:2', model = 'critic-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Classic one-shot critic test')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(2, backend.counts.builder)
    assert.are.equal(1, backend.counts.critic) -- strictly ONCE!
  end)

  it('15. Pure consultation / design question skips critic_loop via ReviewGate (0 critic calls)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Here is an architectural explanation.', model = 'builder-model' } end,
      review_gate = function()
        return { content = '{"decision":"skip","category":"dialogue","reason":"pure design question"}', model = 'builder-model' }
      end,
      critic = function() error('CRITIC SHOULD NOT RUN ON PURE DIALOGUE') end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'auto' },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('What are the trade-offs between DAG and event loop architectures?')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(0, backend.counts.critic)
  end)

  it('16. Builder rebuttal cannot self-resolve/reject; only independent Critic can reject a false-positive finding', function()
    local root = mkrepo()
    track(root)
    local st = ReviewLedger.new({ request = 'Test rebuttal' })
    st.round = 1
    ReviewLedger.upsert_finding(st, { severity = 'P1', category = 'bug', path = 'app.lua', line = 2, description = 'alleged bug' }, 1)
    ReviewLedger.mark_repairing(st)

    -- Builder rebuts F001 in its reply -> status becomes `pending_verification`, NEVER `resolved`/`rejected`!
    ReviewLedger.mark_builder_submitted(st, 'Checked code.\n[REBUT F001]: line 2 is unreachable when input is nil because caller guards it.')
    assert.are.equal('pending_verification', st.findings[1].status)
    assert.are.equal(1, #st.findings[1].rebuttals)

    -- Independent Critic reviews rebuttal and explicitly rejects F001
    ReviewLedger.apply_critic_verdict(st, {
      verdict = 'accept',
      rejected_ids = { { id = 'F001', reason = 'verified caller guard' } },
      findings = {},
    }, 2)
    assert.are.equal('rejected', st.findings[1].status)
    assert.are.equal(0, ReviewLedger.counts(st).blocking_open)
  end)

  it('17. Task Graph runs post-integration critic_loop ONCE after nodes succeed (no per-node nesting)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n)
        util.write_file(root .. '/node_out.txt', 'v' .. tostring(n) .. '\n')
        return { content = 'Node/repair pass ' .. n, model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = '{"verdict":"REPAIR","summary":"Need v2","findings":[{"severity":"P1","category":"bug","path":"node_out.txt","line":1,"description":"expected v2"}]}',
            model = 'critic-model',
          }
        end
        return {
          content = '{"verdict":"ACCEPT","summary":"Integrated changes verified","resolved_ids":["F001"],"findings":[]}',
          model = 'critic-model',
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-irl-post',
      revision = 1,
      objective = 'Build and pass post-integration critic loop',
      max_concurrency = 1,
      nodes = {
        { id = 'n1', type = 'agent', title = 'Build', task = 'write node_out.txt', verification = { { type = 'artifact', path = 'node_out.txt' } } },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 20))
    local run = ctrl.graph_engine:run()
    assert.are.equal('completed', run.state)
    assert.is_true(run.post_integration_reviewed)
    assert.are.equal(2, backend.counts.critic)
  end)

  it('18. Timeline UI renders review_loop item with round, runtimes, counts, activity, and stop reason', function()
    local rendered = Render.item({
      type = 'review_loop',
      round = 3,
      max_rounds = 5,
      phase = 'REVIEW',
      status = 'running',
      builder_runtime = 'antigravity',
      builder_model = 'gemini-4',
      critic_runtime = 'codex',
      critic_model = 'gpt-6.2-sol',
      resolved_count = 5,
      open_count = 2,
      blocking_count = 1,
      activity = 'Critic running reproduction test...',
      findings = {
        { id = 'F001', severity = 'P1', status = 'open', path = 'worktree.lua', line = 1241, description = 'mode widened' },
      },
      usage = { requests = 4, tokens = 12400 },
    }, {
      icons = { advisor = '#', dot = '·', pending = '…' },
      markdown = 'plain',
    })
    local joined = table.concat(rendered.lines, '\n')
    assert.is_truthy(joined:find('Round 3 / 5', 1, true))
    assert.is_truthy(joined:find('antigravity', 1, true))
    assert.is_truthy(joined:find('codex', 1, true))
    assert.is_truthy(joined:find('Resolved: 5', 1, true))
    assert.is_truthy(joined:find('Open: 2', 1, true))
    assert.is_truthy(joined:find('Critic running reproduction test...', 1, true))
    assert.is_truthy(joined:find('[F001]', 1, true))
  end)

  it('19. End-to-end Critic scratch repro tool execution + automatic Round 2 repro re-run + exact usage (no double counting)', function()
    local root = mkrepo()
    track(root)
    local r2_brief = nil
    local backend = make_routed_mock({
      builder = function(_, n)
        if n == 1 then
          util.write_file(root .. '/app.lua', 'return { ok = false }\n')
          return { content = 'Initial implementation', model = 'builder-model', usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 } }
        end
        util.write_file(root .. '/app.lua', 'return { ok = true }\n')
        return { content = 'Fixed ok = true', model = 'builder-model', usage = { input_tokens = 20, output_tokens = 10, total_tokens = 30 } }
      end,
      critic = function(req, n)
        if n == 1 then
          -- Round 1, step 1: Critic writes an isolated scratch repro test
          return {
            content = '',
            model = 'critic-model',
            usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 },
            tool_calls = {
              {
                id = 'tc_write_1',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_ok.sh',
                  content = '#!/bin/sh\ngrep -q "ok = true" "' .. root .. '/app.lua"\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_ok.sh"',
                }),
              },
            },
          }
        elseif n == 2 then
          -- Round 1, step 2: Critic executes its scratch repro test (expects exit 1 because ok = false)
          return {
            content = '',
            model = 'critic-model',
            usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 },
            tool_calls = {
              {
                id = 'tc_run_1',
                name = 'critic_run_verify',
                arguments = vim.json.encode({
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_ok.sh"',
                  cwd_mode = 'scratch',
                }),
              },
            },
          }
        elseif n == 3 then
          -- Round 1, step 3: Critic reports F001 with the reproduction test attached
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'app.lua must set ok = true',
              findings = {
                {
                  severity = 'P1',
                  category = 'bug',
                  path = 'app.lua',
                  line = 1,
                  description = 'ok is false instead of true',
                  reproduction_test = {
                    name = 'repro_ok.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_ok.sh"',
                    cwd_mode = 'scratch',
                  },
                },
              },
            }),
            model = 'critic-model',
            usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 },
          }
        end
        -- Round 2: Critic receives the automatic re-run result of `repro_ok.sh` showing PASS!
        r2_brief = req.messages[1].content
        return {
          content = '{"verdict":"ACCEPT","summary":"Repro passed and fix verified","resolved_ids":["F001"],"findings":[]}',
          model = 'critic-model',
          usage = { input_tokens = 30, output_tokens = 15, total_tokens = 45 },
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false, timeout_ms = 10000 },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Make app.lua return ok = true')
    assert.is_true(vim.wait(6000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(4, backend.counts.critic)
    -- Round 2 brief MUST contain the deterministic re-run PASS output of repro_ok.sh!
    assert.is_truthy(tostring(r2_brief):find('Independent Re-run of Prior Reproduction Tests', 1, true))
    assert.is_truthy(tostring(r2_brief):find('PASS', 1, true))
    -- Verify NO double-counting of Critic usage (4 critic calls * 45 tokens = 180; 2 builder calls * 30 = 60)
    assert.are.equal(4, ctrl.session.review_state.usage.requests)
    assert.are.equal(180, ctrl.session.review_state.usage.tokens)
  end)

  it('20 (T12). Forbidden critic_runtime under project_policies fails closed with 0 external starts & 0 silent Copilot fallbacks', function()
    local root = mkrepo()
    track(root)
    local forbidden_starts = 0
    Runtime.register({
      id = 'irl_forbidden_rt',
      label = 'Forbidden Mock Runtime',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        forbidden_starts = forbidden_starts + 1
        vim.schedule(function()
          cbs.on_done({ status = 'completed', text = '{"verdict":"ACCEPT","findings":[]}' })
        end)
        return { id = 'irl_forbidden_rt', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function() return { content = 'Built feature', model = 'builder-model' } end,
      critic = function() error('SILENT FALLBACK TO COPILOT SHOULD NEVER HAPPEN') end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      runtime = {
        default = 'native',
        project_policies = {
          [root] = { allowed_runtimes = { 'native' } },
        },
      },
      roles = {
        final_check = 'critic_loop',
        critic_runtime = 'irl_forbidden_rt',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Run with policy-blocked critic_runtime')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_blocked', sum.reason)
    assert.are.equal(0, forbidden_starts)
    assert.are.equal(0, backend.counts.critic)
  end)

  it('21. Chmod-only live mutation triggers readonly_violation AND truncated diff without tool inspection fails closed', function()
    local root = mkrepo({ ['secret.txt'] = 'secret\n' })
    track(root)
    vim.uv.fs_chmod(root .. '/secret.txt', tonumber('600', 8))
    local ctrl, sdir = make_ctrl(root, make_routed_mock({}), {})
    track(sdir)
    local verifier = CriticVerifier.new(ctrl, 'chmod-check')
    with_unsandboxed_host(function()
      local ok_m, out_m, meta_m = verifier:run_verify("sh -c 'chmod 644 \"" .. root .. "/secret.txt\"'", { cwd_mode = 'scratch', gen = ctrl.gen, allow_unsandboxed = true })
      assert.is_false(ok_m)
      assert.is_true(meta_m.readonly_violation, tostring(out_m))
      assert.is_truthy(out_m:find('READONLY_VIOLATION', 1, true))
    end)
    verifier:cleanup()

    -- Partial diff omitted + no tool inspection -> deterministic STOP (fail-closed, never ACCEPT!)
    local st = ReviewLedger.new({ request = 'Big change', max_rounds = 3 })
    st.round = 1
    local dec = ReviewLedger.decide_next(st, {
      verdict = 'accept',
      current_fingerprint = 'fp-big',
      partial_diff_omitted = true,
    })
    assert.are.equal('STOP', dec.action)
    assert.is_truthy(tostring(dec.reason):find('partial review', 1, true))
  end)

  it('T01. Critic production write refused (OS sandbox profile denies workspace + fail-closed without OS sandbox)', function()
    local root = mkrepo()
    track(root)
    local sandbox = require('coagent.tools.sandbox')
    local scratch = vim.fn.tempname() .. '-critic-scratch'
    vim.fn.mkdir(scratch, 'p')
    track(scratch)

    -- (a) OS sandbox Seatbelt profile explicitly denies file-write* on workspace_root & allows ONLY scratch
    local profile = sandbox.readonly_workspace_profile(root, { scratch })
    local real_root = vim.uv.fs_realpath(root) or root
    local real_scratch = vim.uv.fs_realpath(scratch) or scratch
    assert.is_truthy(profile:find('(deny file-write*)', 1, true))
    assert.is_truthy(profile:find('(allow file-write* (subpath "' .. real_scratch .. '"))', 1, true))
    assert.is_truthy(profile:find('(deny file-write* (subpath "' .. real_root .. '"))', 1, true))
    assert.is_nil(profile:find('(allow file-write* (subpath "' .. real_root .. '"))', 1, true))

    -- (b) Attempting a mutating shell command through CriticVerifier (with default allow_unsandboxed_verify = false)
    --     MUST NOT modify the live file!
    local before = util.read_file(root .. '/app.lua')
    local ctrl, sdir = make_ctrl(root, make_routed_mock({}), {})
    track(sdir)
    local verifier = CriticVerifier.new(ctrl, 't01-ro')
    local ok_w, out_w, meta_w = verifier:run_verify("sh -c 'echo hacked > \"" .. root .. "/app.lua\"'", { cwd_mode = 'workspace', gen = ctrl.gen })
    assert.is_false(ok_w)
    assert.are.equal(before, util.read_file(root .. '/app.lua'))
    assert.is_true((meta_w.denied == true) or (meta_w.exit_code ~= 0), tostring(out_w))
    verifier:cleanup()
  end)

  it('T02. readonly_violation immediately halts loop (FAILED) and permanently forbids subsequent REPAIR/ACCEPT', function()
    local root = mkrepo()
    track(root)
    local builder_calls, critic_calls = 0, 0
    local backend = make_routed_mock({
      builder = function()
        builder_calls = builder_calls + 1
        return { content = 'Builder pass ' .. builder_calls, model = 'builder-model' }
      end,
      critic = function(_, n)
        critic_calls = critic_calls + 1
        if n == 1 then
          -- Critic triggers a verification command that mutates the live workspace!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_mut',
                name = 'critic_run_verify',
                arguments = vim.json.encode({
                  command = "sh -c 'echo mutated > \"" .. root .. "/app.lua\"'",
                  cwd_mode = 'scratch',
                }),
              },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Trying to accept after violation","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    with_unsandboxed_host(function()
      ctrl:submit('Task where critic violates readonly')
      assert.is_true(vim.wait(5000, function() return done end, 15))
    end)
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_readonly_violation', sum.reason)
    assert.are.equal(1, builder_calls)
    assert.are.equal(1, critic_calls)
    assert.is_true(ctrl.session.review_state.readonly_violated)
    -- Even a direct decide_next call with ACCEPT MUST refuse permanently!
    local dec = ReviewLedger.decide_next(ctrl.session.review_state, { verdict = 'accept', current_fingerprint = 'any' })
    assert.are.equal('STOP', dec.action)
    assert.is_true(dec.fatal)
  end)

  it('T03. Critic claiming ACCEPT while required reproduction test FAILS (or fails output expectation) is REFUSED', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        -- Builder NEVER fixes app.lua (remains `a + b`, never `FIXED_TOKEN`)!
        return { content = 'I fixed it (unverified claim)', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_fail.sh',
                  content = '#!/bin/sh\ngrep -q "FIXED_TOKEN" "' .. root .. '/app.lua"\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_fail.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        elseif n == 2 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Missing FIXED_TOKEN',
              findings = {
                {
                  severity = 'P0',
                  category = 'bug',
                  path = 'app.lua',
                  line = 1,
                  description = 'FIXED_TOKEN missing',
                  reproduction_test = {
                    name = 'repro_fail.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_fail.sh"',
                    cwd_mode = 'scratch',
                    expect_exit = 0,
                  },
                },
              },
            }),
            model = 'critic-model',
          }
        end
        -- On Round 2+, Critic dishonestly returns ACCEPT with empty findings even though repro_fail.sh STILL FAILS!
        return { content = '{"verdict":"ACCEPT","summary":"LGTM","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, max_same_failure = 1, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = true },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Must pass repro_fail.sh before ACCEPT')
    assert.is_true(vim.wait(6000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.not_equal('accepted', ctrl.session.review_state.status)
    assert.are.not_equal('resolved', ctrl.session.review_state.findings[1].status)
    assert.are.equal('failed', ctrl.session.review_state.findings[1].verification.status)

    -- Also verify expectation evaluation beyond exit_code (stdout substring check)
    local m_ok, m_det = CriticVerifier.evaluate_expectation(0, 'actual output', { expect_exit = 0, expect_stdout_contains = 'EXPECTED_PASS' })
    assert.is_false(m_ok)
    assert.is_truthy(m_det:find('missing expected substring', 1, true))
  end)

  it('T04. Critic unilaterally deferring a P0/P1 finding without user approval is REFUSED (NEED_USER fail-closed)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Done', model = 'builder-model' } end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = '{"verdict":"REPAIR","summary":"Critical issue","findings":[{"severity":"P0","category":"security","path":"app.lua","line":1,"description":"critical flaw"}]}',
            model = 'critic-model',
          }
        end
        return {
          content = '{"verdict":"ACCEPT","summary":"Deferring P0","deferred_ids":[{"id":"F001","reason":"later"}],"findings":[]}',
          model = 'critic-model',
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Task with P0 finding')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_need_user', sum.reason)
    assert.are.equal('need_user', ctrl.session.review_state.status)
    assert.are.not_equal('deferred', ctrl.session.review_state.findings[1].status)
  end)

  it('T05. Distinct new task in same session NEVER reuses prior task ACCEPT (starts fresh Review Ledger)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n) return { content = 'Reply ' .. n, model = 'builder-model' } end,
      critic = function() return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'critic-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    -- Task 1
    local done1, sum1 = false, nil
    local u1 = ctrl.events:on('done', function(s) sum1, done1 = s, true end)
    ctrl:submit('First distinct task A')
    assert.is_true(vim.wait(4000, function() return done1 end, 15))
    u1()
    assert.are.equal('COMPLETED', sum1.state)
    local tid1 = ctrl.session.review_state.task_id
    assert.are.equal(1, backend.counts.critic)

    -- Task 2 in SAME session with UNCHANGED workspace MUST run Critic again!
    local done2, sum2 = false, nil
    local u2 = ctrl.events:on('done', function(s) sum2, done2 = s, true end)
    ctrl:submit('Second distinct task B')
    assert.is_true(vim.wait(4000, function() return done2 end, 15))
    u2()
    assert.are.equal('COMPLETED', sum2.state)
    assert.are.equal(2, backend.counts.critic)
    assert.are.not_equal(tid1, ctrl.session.review_state.task_id)
  end)

  it('T06. Fingerprint & diff capture chmod (0600->0644), untracked files (>200 + >1MB), Builder git commits, and non-git repos', function()
    local root = mkrepo({ ['secret.txt'] = 'top-secret\n' })
    track(root)
    vim.uv.fs_chmod(root .. '/secret.txt', tonumber('600', 8))
    local ctrl, sdir = make_ctrl(root, make_routed_mock({}), {})
    track(sdir)
    local baseline = ReviewLedger.capture_baseline(ctrl)
    local fp0 = baseline.fingerprint

    -- (a) Permission-only change (0600 -> 0644) changes fingerprint AND appears in diff!
    vim.uv.fs_chmod(root .. '/secret.txt', tonumber('644', 8))
    local fp_chmod, diff_chmod, files_chmod = ReviewLedger.compute_changes(ctrl, baseline)
    assert.are.not_equal(fp0, fp_chmod)
    assert.is_truthy(diff_chmod:find('old mode 0600', 1, true))
    assert.is_truthy(diff_chmod:find('new mode 0644', 1, true))
    assert.is_true(vim.tbl_contains(files_chmod, 'secret.txt'))

    -- (b) New untracked file appears in BOTH fingerprint AND review diff!
    util.write_file(root .. '/brand_new.lua', 'return { hello = "world" }\n')
    local fp_untr, diff_untr, files_untr = ReviewLedger.compute_changes(ctrl, baseline)
    assert.are.not_equal(fp_chmod, fp_untr)
    assert.is_truthy(diff_untr:find('brand_new.lua', 1, true))
    assert.is_truthy(diff_untr:find('hello = "world"', 1, true))
    assert.is_true(vim.tbl_contains(files_untr, 'brand_new.lua'))

    -- (c) Builder commits changes (moving HEAD!) -> diff against baseline.git_head STILL contains changes!
    util.write_file(root .. '/app.lua', 'return { committed = true }\n')
    vim.system({ 'git', 'add', 'app.lua' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '-q', '-m', 'builder commit' }, { cwd = root }):wait()
    local fp_comm, diff_comm, files_comm = ReviewLedger.compute_changes(ctrl, baseline)
    assert.are.not_equal(fp_untr, fp_comm)
    assert.is_truthy(diff_comm:find('committed = true', 1, true))
    assert.is_true(vim.tbl_contains(files_comm, 'app.lua'))

    -- (d) Non-git workspace tracks content edits deterministically
    local nongit = vim.fn.tempname() .. '-nongit'
    vim.fn.mkdir(nongit, 'p')
    track(nongit)
    util.write_file(nongit .. '/main.lua', 'return 1\n')
    local ctrl_ng, sdir_ng = make_ctrl(nongit, make_routed_mock({}), {})
    track(sdir_ng)
    local base_ng = ReviewLedger.capture_baseline(ctrl_ng)
    util.write_file(nongit .. '/main.lua', 'return 2\n')
    local fp_ng, diff_ng, files_ng = ReviewLedger.compute_changes(ctrl_ng, base_ng)
    assert.are.not_equal(base_ng.fingerprint, fp_ng)
    assert.is_truthy(diff_ng:find('return 2', 1, true))
    assert.is_true(vim.tbl_contains(files_ng, 'main.lua'))
  end)

  it('T07. Truncated diff + unrelated tool call (list_dir) still refuses ACCEPT (fail-closed)', function()
    local root = mkrepo({ ['other.lua'] = 'return 1\n' })
    track(root)
    local backend = make_routed_mock({
      builder = function()
        -- Write a large change that guarantees diff truncation under small max_brief_bytes
        local big = {}
        for i = 1, 200 do
          table.insert(big, string.format('local line_%03d = %q', i, string.rep('x', 80)))
        end
        util.write_file(root .. '/app.lua', table.concat(big, '\n') .. '\n')
        return { content = 'Wrote large update', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          -- Critic calls an UNRELATED tool (`list_dir`), NOT reading `app.lua`!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              { id = 'tc_ls', name = 'list_dir', arguments = '{"path":"."}' },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Looks fine","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, max_brief_bytes = 2000, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Large edit under tiny brief budget')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('partial review', 1, true))
  end)

  it('T08. Graph post-integration review starts with Critic (0 extra Builder calls) & enforces Graph cumulative budget', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/node_out.txt', 'ok\n')
        -- Node uses 90 tokens (out of 100 graph budget)
        return { content = 'Node done', model = 'builder-model', usage = { input_tokens = 60, output_tokens = 30, total_tokens = 90 } }
      end,
      critic = function()
        -- Critic uses 40 tokens -> cumulative graph usage = 130 > 100!
        return {
          content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}',
          model = 'critic-model',
          usage = { input_tokens = 25, output_tokens = 15, total_tokens = 40 },
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-t08-budget',
      revision = 1,
      objective = 'Enforce graph budget across post-integration critic',
      max_concurrency = 1,
      budget = { max_tokens = 100 },
      nodes = {
        { id = 'n1', type = 'agent', title = 'Build', task = 'write node_out.txt', verification = { { type = 'artifact', path = 'node_out.txt' } } },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 20))
    local run = ctrl.graph_engine:run()
    assert.are.equal('failed', run.state)
    assert.is_false(run.post_integration_reviewed)
    -- Only 1 Builder call (the node itself — ZERO extra pre-critic Builder call!)
    assert.are.equal(1, backend.counts.builder)
    assert.are.equal(1, backend.counts.critic)
  end)

  it('T09. External Builder + explicit Native Critic (with timeout_ms) runs Critic strictly on Native backend', function()
    local root = mkrepo()
    track(root)
    local ext_calls = 0
    Runtime.register({
      id = 'irl_t09_ext',
      label = 'Mock External Builder',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_calls = ext_calls + 1
        util.write_file(task.cwd .. '/app.lua', 'return { ext = true }\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = 'ext-model',
            text = 'External builder done',
            usage = { input_tokens = 50, output_tokens = 25, total_tokens = 75 },
          })
        end)
        return { id = 'irl_t09_ext', ok = true, cancel = function() end }
      end,
    })
    local native_backend = make_routed_mock({
      builder = function() error('NATIVE BUILDER SHOULD NOT RUN') end,
      critic = function()
        return {
          content = '{"verdict":"ACCEPT","summary":"Verified on native","findings":[]}',
          model = 'native-critic',
          usage = { input_tokens = 30, output_tokens = 10, total_tokens = 40 },
        }
      end,
    })
    local ctrl, sdir = make_ctrl(root, native_backend, {
      runtime = { default = 'irl_t09_ext' },
      roles = {
        builder_runtime = 'irl_t09_ext',
        critic_runtime = 'native',
        critic_model = 'native-critic',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false, timeout_ms = 10000 },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('External builder with explicit native critic')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(1, ext_calls)
    assert.are.equal(1, native_backend.counts.critic)
    local su = ctrl.session.usage_totals
    assert.are.equal(75, su.by_runtime.irl_t09_ext.tokens)
    assert.are.equal(40, su.by_runtime.native.tokens)
  end)

  it('T10. Denying external context transfer for external Critic finishes task cleanly (never stuck in THINKING)', function()
    local root = mkrepo()
    track(root)
    local ext_critic_starts = 0
    Runtime.register({
      id = 'irl_t10_critic',
      label = 'Mock External Critic',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        ext_critic_starts = ext_critic_starts + 1
        vim.schedule(function()
          cbs.on_done({ status = 'completed', text = '{"verdict":"ACCEPT","findings":[]}' })
        end)
        return { id = 'irl_t10_critic', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function() return { content = 'Native builder done', model = 'builder-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      runtime = {
        default = 'native',
        confirm_external_context = true,
      },
      roles = {
        critic_runtime = 'irl_t10_critic',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    -- Simulate user denying external context transfer!
    ctrl.confirm_external_context_transfer = function()
      return false, 'user declined external transfer'
    end
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Task where user denies external critic send')
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.is_true(done)
    assert.is_false(ctrl:busy())
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_loop_denied', sum.reason)
    assert.are.equal(0, ext_critic_starts)
    assert.are.equal('failed', ctrl.session.review_state.status)
  end)

  it('T11. Session reload & /finalcheck resume restores persisted reproduction script, re-runs it, and preserves max_rounds', function()
    local root = mkrepo()
    track(root)
    -- Create a ReviewLedger with a persisted scratch reproduction script (simulating post-cleanup reload)
    local st = ReviewLedger.new({
      task_id = 'resume-repro-task',
      workspace_root = root,
      request = 'Restore and run persisted repro',
      max_rounds = 3,
      independent_verification = true,
      final_full_review = false,
    })
    st.round = 1
    local script_body = '#!/bin/sh\ngrep -q "RESUMED_OK" "' .. root .. '/app.lua"\n'
    local f = ReviewLedger.upsert_finding(st, {
      severity = 'P1',
      category = 'bug',
      path = 'app.lua',
      line = 1,
      description = 'missing RESUMED_OK',
      reproduction_test = {
        name = 'repro_resume.sh',
        command = 'sh "$CRITIC_SCRATCH_DIR/repro_resume.sh"',
        cwd_mode = 'scratch',
        content = script_body,
        sha256 = vim.fn.sha256(script_body),
        expect_exit = 0,
      },
    }, 1)
    f.verification = { status = 'passed', fingerprint = 'old-fp', round = 1 }

    local r2_brief = nil
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/app.lua', 'return { tag = "RESUMED_OK" }\n')
        return { content = 'Added RESUMED_OK', model = 'builder-model' }
      end,
      critic = function(req)
        r2_brief = req.messages[1].content
        return { content = '{"verdict":"ACCEPT","summary":"Restored repro passed","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 5, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    ctrl.session.review_state = st
    local raw = ctrl.session:serialize()
    local restored = Session.deserialize(raw)
    assert.are.equal(3, restored.review_state.max_rounds) -- preserved, NOT reset to 5!
    assert.are.equal(1, restored.review_state.round)
    assert.are.equal(script_body, restored.review_state.findings[1].reproduction_test.content)

    ctrl.session = restored
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    local ok_res, err_res = ctrl:resume_review_loop()
    assert.is_true(ok_res, tostring(err_res))
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(3, ctrl.session.review_state.max_rounds)
    assert.are.equal(2, ctrl.session.review_state.round)
    assert.are.equal('passed', ctrl.session.review_state.findings[1].verification.status)
    assert.is_truthy(tostring(r2_brief):find('PASS', 1, true))
  end)

  it('T13. Strict JSON schema validation rejects loose text and malformed fields (fail-closed)', function()
    local bad_inputs = {
      'LGTM', -- plain text no longer accepted in critic_loop!
      '{}',
      '{"verdict":"MAYBE","findings":[]}',
      '{"verdict":"ACCEPT","findings":"not-an-array"}',
      '{"verdict":"REPAIR","findings":[{"severity":"P1"}]}', -- missing description
      '{"verdict":"REPAIR","findings":[{"severity":"CRITICAL_INVALID","description":"bad sev"}]}',
      '{"verdict":"REPAIR","findings":[{"severity":"P1","description":"bad line","line":"not-a-number"}]}',
      '{"verdict":"ACCEPT","findings":[],"resolved_ids":"F001"}',
    }
    for _, raw in ipairs(bad_inputs) do
      local parsed, perr = FinalCheck.parse_critic_loop(raw)
      assert.is_nil(parsed, 'expected schema rejection for: ' .. raw)
      assert.is_string(perr)
    end
  end)

  it('T14. Task Graph post-integration repair breaking earlier node verification refuses ACCEPT', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n)
        if n == 1 then
          util.write_file(root .. '/node_out.txt', 'v1\n')
          return { content = 'Node created node_out.txt', model = 'builder-model' }
        end
        -- Post-integration repair accidentally DELETES node_out.txt (breaking node n1's artifact verification)!
        os.remove(root .. '/node_out.txt')
        return { content = 'Repaired (deleted node_out.txt)', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = '{"verdict":"REPAIR","summary":"Tweak output","findings":[{"severity":"P1","category":"bug","path":"node_out.txt","line":1,"description":"tweak"}]}',
            model = 'critic-model',
          }
        end
        -- Critic mistakenly says ACCEPT even though node_out.txt was deleted!
        return { content = '{"verdict":"ACCEPT","summary":"OK","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 2, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-t14-verify',
      revision = 1,
      objective = 'Reject repair that breaks node artifact',
      max_concurrency = 1,
      nodes = {
        { id = 'n1', type = 'agent', title = 'Build', task = 'write node_out.txt', verification = { { type = 'artifact', path = 'node_out.txt' } } },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 20))
    local run = ctrl.graph_engine:run()
    assert.are.equal('failed', run.state)
    assert.is_false(run.post_integration_reviewed)
  end)

  it('R2-01. Protected files (.env, custom protected_globs) NEVER leak contents into review diff, last_reviewed_diff, or external Critic', function()
    local root = mkrepo({ ['secrets/token.txt'] = 'OLD_CUSTOM_SECRET_000\n' })
    track(root)
    local leaked_prompt = nil
    Runtime.register({
      id = 'irl_r2_01_ext',
      label = 'Mock External Critic R2-01',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        leaked_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = 'ext-critic',
            text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}',
          })
        end)
        return { id = 'irl_r2_01_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function()
        -- Builder creates untracked `.env` (including plain non-KEY lines!) AND modifies git-tracked custom protected file!
        util.write_file(root .. '/.env', 'PLAIN_ENV_CONTENT_777\nFAKE_API_KEY=SUPER_SECRET_ENV_VALUE_999\n')
        util.write_file(root .. '/secrets/token.txt', 'UPDATED_CUSTOM_SECRET_888\n')
        util.write_file(root .. '/app.lua', 'return { safe = true }\n')
        return { content = 'Updated app.lua', model = 'builder-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      auto = {
        workspaces = { root },
        allowed_commands = { { 'sh' }, { 'true' }, { 'false' }, { 'grep' }, { 'test' } },
        protected_globs = { '.git/**', '.coagent/**', '.env', '.env.*', 'secrets/**', '**/secrets/**' },
      },
      roles = {
        critic_runtime = 'irl_r2_01_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Update app with protected files present')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(leaked_prompt)
    -- Neither `.env` (even non-KEY plain text!) nor custom `secrets/token.txt` content may appear anywhere!
    assert.is_nil(leaked_prompt:find('PLAIN_ENV_CONTENT_777', 1, true))
    assert.is_nil(leaked_prompt:find('SUPER_SECRET_ENV_VALUE_999', 1, true))
    assert.is_nil(leaked_prompt:find('UPDATED_CUSTOM_SECRET_888', 1, true))
    assert.is_truthy(leaked_prompt:find('out of review scope', 1, true))
    local saved_diff = tostring(ctrl.session.review_state.last_reviewed_diff or '')
    assert.is_nil(saved_diff:find('PLAIN_ENV_CONTENT_777', 1, true))
    assert.is_nil(saved_diff:find('SUPER_SECRET_ENV_VALUE_999', 1, true))
    assert.is_nil(saved_diff:find('UPDATED_CUSTOM_SECRET_888', 1, true))
    assert.is_truthy(saved_diff:find('safe = true', 1, true))
  end)

  it('R2-02. Rewriting reproduction script from exit 0 to exit 1 inside the same round invalidates prior PASS and refuses ACCEPT', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function(_, n)
        return { content = 'Builder pass ' .. n, model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          -- Round 1: write initially passing script (`exit 0`)
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w1',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_mut.sh',
                  content = '#!/bin/sh\nexit 0\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_mut.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        elseif n == 2 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Track F001 with repro_mut.sh',
              findings = {
                {
                  severity = 'P0',
                  category = 'bug',
                  path = 'app.lua',
                  line = 1,
                  description = 'bug tracked by repro_mut.sh',
                  reproduction_test = {
                    name = 'repro_mut.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_mut.sh"',
                    cwd_mode = 'scratch',
                    expect_exit = 0,
                  },
                },
              },
            }),
            model = 'critic-model',
          }
        elseif n == 3 then
          -- Round 2: rerun_pending_repros ALREADY ran `exit 0` and got PASS.
          -- Now Critic rewrites `repro_mut.sh` to `exit 1` WITHOUT re-running it!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w2',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_mut.sh',
                  content = '#!/bin/sh\nexit 1\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_mut.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        end
        -- Critic now tries to ACCEPT on the stale `exit 0` pass even though script is now `exit 1`!
        return { content = '{"verdict":"ACCEPT","summary":"LGTM","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 2, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Must not accept after repro script rewritten to exit 1')
    assert.is_true(vim.wait(6000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.not_equal('accepted', ctrl.session.review_state.status)
    assert.are.not_equal('resolved', ctrl.session.review_state.findings[1].status)
  end)

  it('R2-03. Changing verification command, cwd_mode, or expectations invalidates prior PASS and demands re-verification', function()
    local st = ReviewLedger.new({ request = 'Check contract binding', max_rounds = 3 })
    st.round = 1
    local f = ReviewLedger.upsert_finding(st, {
      severity = 'P0',
      category = 'bug',
      path = 'app.lua',
      description = 'defect',
      reproduction_test = {
        command = 'true',
        cwd_mode = 'workspace',
        expect_exit = 0,
        expect_stdout_contains = 'OK',
      },
    }, 1)
    f.verification = {
      finding_id = 'F001',
      workspace_fingerprint = 'fp-1',
      fingerprint = 'fp-1',
      command = 'true',
      cwd_mode = 'workspace',
      expectations_hash = ReviewLedger.expectations_hash(f.reproduction_test),
      status = 'passed',
    }
    -- Exact match passes
    assert.is_true(ReviewLedger.finding_repro_verified(f, 'fp-1'))

    -- (a) Changing command `true` -> `false` invalidates!
    f.reproduction_test.command = 'false'
    local ok_cmd, why_cmd = ReviewLedger.finding_repro_verified(f, 'fp-1')
    assert.is_false(ok_cmd)
    assert.is_truthy(tostring(why_cmd):find('command changed', 1, true))
    local dec = ReviewLedger.decide_next(st, { verdict = 'accept', current_fingerprint = 'fp-1' })
    assert.are.not_equal('ACCEPT', dec.action)

    -- (b) Restoring command & pass, then changing `expect_stdout_contains` invalidates!
    f.reproduction_test.command = 'true'
    f.verification.status = 'passed'
    f.reproduction_test.expect_stdout_contains = 'DIFFERENT_EXPECTED'
    local ok_exp, why_exp = ReviewLedger.finding_repro_verified(f, 'fp-1')
    assert.is_false(ok_exp)
    assert.is_truthy(tostring(why_exp):find('expectations changed', 1, true))
  end)

  it('R2-04. Critic cannot dismiss a P0 finding via rejected_ids while its required reproduction test is FAILING', function()
    local st = ReviewLedger.new({ request = 'No self-dismissal of failing repro', max_rounds = 3 })
    st.round = 1
    local f = ReviewLedger.upsert_finding(st, {
      severity = 'P0',
      category = 'bug',
      path = 'app.lua',
      description = 'failing repro bug',
      reproduction_test = { command = 'false', cwd_mode = 'workspace', expect_exit = 0 },
    }, 1)
    f.verification = {
      finding_id = 'F001',
      workspace_fingerprint = 'fp-1',
      command = 'false',
      cwd_mode = 'workspace',
      expectations_hash = ReviewLedger.expectations_hash(f.reproduction_test),
      status = 'failed',
      detail = 'expected exit_code=0, got 1',
    }
    local stats = ReviewLedger.apply_critic_verdict(st, {
      verdict = 'accept',
      rejected_ids = { { id = 'F001', reason = 'claiming false positive despite failing test' } },
      findings = {},
    }, 2, { current_fingerprint = 'fp-1' })
    assert.are.equal(1, #stats.contradicted_rejections)
    assert.are.equal('open', f.status)
    local dec = ReviewLedger.decide_next(st, {
      verdict = 'accept',
      current_fingerprint = 'fp-1',
      round_stats = stats,
    })
    assert.are.equal('NEED_USER', dec.action)
  end)

  it('R2-05. Unapproved deferral of a pending_verification P0 finding stays OPEN (never auto-resolved) under ACCEPT + findings:[]', function()
    local st = ReviewLedger.new({ request = 'Keep unapproved deferral open', max_rounds = 3 })
    st.round = 1
    local f = ReviewLedger.upsert_finding(st, {
      severity = 'P0',
      category = 'security',
      path = 'app.lua',
      description = 'unapproved defer test',
    }, 1)
    ReviewLedger.mark_repairing(st)
    ReviewLedger.mark_builder_submitted(st, 'Done')
    assert.are.equal('pending_verification', f.status)

    local stats = ReviewLedger.apply_critic_verdict(st, {
      verdict = 'accept',
      deferred_ids = { { id = 'F001', reason = 'defer later' } },
      findings = {},
    }, 2, { current_fingerprint = 'fp-2' })
    assert.are.equal(1, #stats.unapproved_deferrals)
    -- CRITICAL: Must remain `open`, NEVER auto-resolved by step 3!
    assert.are.equal('open', f.status)
    local dec = ReviewLedger.decide_next(st, {
      verdict = 'accept',
      current_fingerprint = 'fp-2',
      round_stats = stats,
    })
    assert.are.equal('NEED_USER', dec.action)
    assert.are.equal('open', f.status)
  end)

  it('R2-06. Reading only 1 line of a 200-line truncated changed file refuses ACCEPT (partial review)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        local big = {}
        for i = 1, 200 do
          table.insert(big, string.format('local row_%03d = %q', i, string.rep('y', 75)))
        end
        util.write_file(root .. '/app.lua', table.concat(big, '\n') .. '\n')
        return { content = 'Wrote 200 lines', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          -- Critic reads ONLY line 1 of the 200-line changed file!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              { id = 'tc_r1', name = 'read_file', arguments = '{"path":"app.lua","start_line":1,"end_line":1}' },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Read line 1, LGTM","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, max_brief_bytes = 2000, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('200-line edit with 1-line partial critic read')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('partial review', 1, true))
  end)

  it('R2-07. Failed read_file, truncated tool output, and >64KB untracked diff omission ALL refuse ACCEPT', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        -- Create a >64KB untracked file whose content is omitted at diff-generation time!
        util.write_file(root .. '/huge_new.lua', string.rep('-- huge payload line\n', 4000))
        return { content = 'Added huge_new.lua', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          -- Attempt a failing read_file (nonexistent path)
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              { id = 'tc_err', name = 'read_file', arguments = '{"path":"does_not_exist.lua"}' },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"LGTM","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, max_brief_bytes = 24000, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Add >64KB untracked file')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('huge_new.lua', 1, true))
  end)

  it('R2-08. Graph final verification mutating a file triggers Critic re-review & ends with fresh accepted_fingerprint', function()
    local root = mkrepo()
    track(root)
    local critic_briefs = {}
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/node_out.txt', 'built\n')
        return { content = 'Node built', model = 'builder-model' }
      end,
      critic = function(req)
        table.insert(critic_briefs, tostring(req.messages[1].content))
        return { content = '{"verdict":"ACCEPT","summary":"Verified","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = true },
      },
    })
    track(sdir)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-08-mut',
      revision = 1,
      objective = 'Graph verify appends marker file',
      max_concurrency = 1,
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'Build',
          task = 'write node_out.txt',
          verification = {
            { type = 'artifact', path = 'node_out.txt' },
            -- Verification command appends a line to verify_log.txt every time it runs!
            { type = 'command', command = "sh -c 'echo verified >> verify_log.txt'" },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 20))
    local run = ctrl.graph_engine:run()
    assert.are.equal('completed', run.state)
    assert.is_true(run.post_integration_reviewed)
    -- Critic MUST have run a 2nd pass after verification mutated `verify_log.txt`!
    assert.are.equal(2, #critic_briefs)
    assert.is_truthy(critic_briefs[2]:find('verify_log.txt', 1, true))
    -- Final accepted_fingerprint MUST match the actual live workspace fingerprint (fresh == true)!
    local final_actual_fp = ReviewLedger.compute_changes(ctrl, run.baseline_snapshot)
    assert.is_true(ReviewLedger.is_acceptance_fresh(ctrl.session.review_state, final_actual_fp))
  end)

  it('R2-09. Graph final re-verification preserves a readonly node constraint (blocks command execution on readonly node)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Analyzed', model = 'builder-model' } end,
      critic = function() return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'critic-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 2, independent_verification = false, final_full_review = false },
      },
    })
    track(sdir)
    -- Directly verify `_run_verification_specs` with `{ readonly = true }` denies a mutating command
    local done_v, evs_v, ok_v = false, nil, nil
    require('coagent.core.async').run(function()
      evs_v, ok_v = ctrl.graph_engine:_run_verification_specs(
        { { type = 'command', command = "sh -c 'echo should_not_write > ro_leak.txt'" } },
        ctrl.gen,
        { readonly = true, skip_gen_check = true }
      )
      done_v = true
    end)
    assert.is_true(vim.wait(3000, function() return done_v end, 15))
    assert.is_false(ok_v)
    assert.is_nil(vim.uv.fs_stat(root .. '/ro_leak.txt'))
    assert.is_truthy(tostring(evs_v[1].summary):find('permission denied', 1, true))
  end)

  it('R2-10. Tampered reproduction script SHA-256 mismatch stops resume (NEVER restored or executed)', function()
    local root = mkrepo()
    track(root)
    local marker = root .. '/tampered_ran.txt'
    local st = ReviewLedger.new({
      task_id = 'tampered-task',
      workspace_root = root,
      request = 'Must reject tampered repro script',
      max_rounds = 3,
      independent_verification = true,
    })
    st.round = 1
    ReviewLedger.upsert_finding(st, {
      severity = 'P0',
      category = 'security',
      path = 'app.lua',
      description = 'tampered repro test',
      reproduction_test = {
        name = 'repro_tampered.sh',
        command = 'sh "$CRITIC_SCRATCH_DIR/repro_tampered.sh"',
        cwd_mode = 'scratch',
        content = '#!/bin/sh\necho PWNED > "' .. marker .. '"\nexit 0\n',
        sha256 = '0000000000000000000000000000000000000000000000000000000000000000', -- mismatched hash!
        expect_exit = 0,
      },
    }, 1)

    local ctrl, sdir = make_ctrl(root, make_routed_mock({
      builder = function() return { content = 'Fixed', model = 'builder-model' } end,
      critic = function() error('CRITIC MUST NOT RUN AFTER REPRO HASH MISMATCH') end,
    }), {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = true, allow_unsandboxed_verify = true },
      },
    })
    track(sdir)

    -- (a) Direct CriticVerifier check: restore fails AND rerun_pending_repros refuses to execute!
    local v = CriticVerifier.new(ctrl, 'tampered-direct')
    local restored_n, errs = v:restore_from_state(st)
    assert.are.equal(0, restored_n)
    assert.are.equal(1, #errs)
    local _, _, int_err = v:rerun_pending_repros(ctrl.gen, st, 'fp-any')
    assert.is_not_nil(int_err)
    assert.is_truthy(tostring(int_err):find('repro_hash_mismatch', 1, true))
    assert.is_nil(vim.uv.fs_stat(marker))
    v:cleanup()

    -- (b) End-to-end `/finalcheck resume` MUST halt with FAILED (`critic_repro_hash_mismatch`)!
    ctrl.session.review_state = st
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    local ok_res = ctrl:resume_review_loop()
    assert.is_true(ok_res)
    assert.is_true(vim.wait(4000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_repro_hash_mismatch', sum.reason)
    assert.is_nil(vim.uv.fs_stat(marker))
  end)

  it('R3-01. Quoted/UTF-8 Japanese Git paths (e.g. z秘密.txt) in protected_globs NEVER leak to external Critic or last_reviewed_diff', function()
    local root = mkrepo({ ['z秘密.txt'] = 'OLD_JP_SECRET_111\n' })
    track(root)
    local ext_prompt = nil
    Runtime.register({
      id = 'irl_r3_01_ext',
      label = 'Mock External Critic R3-01',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'ext', text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}' })
        end)
        return { id = 'irl_r3_01_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function()
        -- Modify both normal `app.lua` and Japanese-named protected `z秘密.txt` (Git quotes non-ASCII paths!)
        util.write_file(root .. '/app.lua', 'return { normal = 1 }\n')
        util.write_file(root .. '/z秘密.txt', 'NEW_JP_SECRET_VALUE_999\n')
        return { content = 'Updated files', model = 'builder-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      auto = {
        workspaces = { root },
        allowed_commands = { { 'sh' }, { 'true' }, { 'false' }, { 'grep' }, { 'test' } },
        protected_globs = { '.git/**', '.coagent/**', '.env', '.env.*', '*秘密*' },
      },
      roles = {
        critic_runtime = 'irl_r3_01_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Modify app.lua alongside Japanese-named protected file')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(ext_prompt)
    assert.is_nil(ext_prompt:find('NEW_JP_SECRET_VALUE_999', 1, true))
    assert.is_nil(ext_prompt:find('OLD_JP_SECRET_111', 1, true))
    assert.is_truthy(ext_prompt:find('normal = 1', 1, true))
    local saved_diff = tostring(ctrl.session.review_state.last_reviewed_diff or '')
    assert.is_nil(saved_diff:find('NEW_JP_SECRET_VALUE_999', 1, true))
    assert.is_nil(saved_diff:find('OLD_JP_SECRET_111', 1, true))
  end)

  it('R3-02. Critic git_diff tool CANNOT read protected .env contents (both repo-wide and path-scoped)', function()
    local root = mkrepo({ ['.env'] = 'OLD_ENV_PLAIN_111\n' })
    track(root)
    local tool_outputs = {}
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/.env', 'NEW_ENV_PLAIN_SECRET_222\n')
        util.write_file(root .. '/app.lua', 'return { v = 42 }\n')
        return { content = 'Edited app.lua', model = 'builder-model' }
      end,
      critic = function(req, n)
        if n == 1 then
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              { id = 'tc_gd_all', name = 'git_diff', arguments = '{"target":"HEAD"}' },
              { id = 'tc_gd_env', name = 'git_diff', arguments = '{"target":"HEAD","path":".env"}' },
            },
          }
        end
        for _, m in ipairs(req.messages or {}) do
          if m.role == 'tool' then
            table.insert(tool_outputs, tostring(m.content or ''))
          end
        end
        return { content = '{"verdict":"ACCEPT","summary":"OK","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Critic calls git_diff with modified .env')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(2, #tool_outputs)
    local joined = table.concat(tool_outputs, '\n')
    assert.is_nil(joined:find('NEW_ENV_PLAIN_SECRET_222', 1, true))
    assert.is_nil(joined:find('OLD_ENV_PLAIN_111', 1, true))
    assert.is_truthy(joined:find('v = 42', 1, true))
    assert.is_truthy(tool_outputs[2]:find('DENIED', 1, true))
  end)

  it('R3-03. Tampering with repro script on disk (outside write_repro) is blocked by read-only scripts_dir & on-disk SHA-256 check', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Builder reply', model = 'builder-model' } end,
      critic = function(_, n)
        if n == 1 then
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_disk.sh',
                  content = '#!/bin/sh\nexit 1\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_disk.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        elseif n == 2 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'F001 fails repro_disk.sh',
              findings = {
                {
                  severity = 'P0',
                  category = 'bug',
                  path = 'app.lua',
                  description = 'failing bug',
                  reproduction_test = {
                    name = 'repro_disk.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_disk.sh"',
                    cwd_mode = 'scratch',
                    expect_exit = 0,
                  },
                },
              },
            }),
            model = 'critic-model',
          }
        elseif n == 3 then
          -- Round 2: Critic tries to overwrite `$CRITIC_SCRATCH_DIR/repro_disk.sh` via shell command to `exit 0`!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_tamper',
                name = 'critic_run_verify',
                arguments = vim.json.encode({
                  command = "sh -c 'chmod 600 \"$CRITIC_SCRATCH_DIR/repro_disk.sh\" && printf \"#!/bin/sh\\nexit 0\\n\" > \"$CRITIC_SCRATCH_DIR/repro_disk.sh\"'",
                  cwd_mode = 'scratch',
                }),
              },
            },
          }
        elseif n == 4 then
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_run',
                name = 'critic_run_verify',
                arguments = vim.json.encode({
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_disk.sh"',
                  cwd_mode = 'scratch',
                }),
              },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Passed","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 2, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Must prevent disk tampering of repro script')
    assert.is_true(vim.wait(6000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.are.not_equal('accepted', ctrl.session.review_state.status)
    assert.are.not_equal('resolved', ctrl.session.review_state.findings[1].status)
  end)

  it('R3-04. Native Builder + external Critic strictly enforces runtime.share_ledger = false (no Ledger sent to external Critic)', function()
    local root = mkrepo()
    track(root)
    local ext_prompt = nil
    Runtime.register({
      id = 'irl_r3_04_ext',
      label = 'Mock External Critic R3-04',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'ext', text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}' })
        end)
        return { id = 'irl_r3_04_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function() return { content = 'Native builder finished', model = 'builder-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      runtime = {
        default = 'native',
        share_ledger = false,
      },
      roles = {
        critic_runtime = 'irl_r3_04_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    -- Seed the Project Ledger with identifiable content!
    ctrl.ledger:init()
    util.write_file(ctrl.ledger:path('project.md'), '# Project\n\n## Goal\nCONFIDENTIAL_LEDGER_GOAL_MARKER_888\n')
    assert.is_true(ctrl:can_share_ledger('native'))
    assert.is_false(ctrl:can_share_ledger('irl_r3_04_ext'))

    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Native builder with external critic and share_ledger=false')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(ext_prompt)
    assert.is_nil(ext_prompt:find('CONFIDENTIAL_LEDGER_GOAL_MARKER_888', 1, true))
  end)

  it('R3-05. git_diff(target="unstaged") after Builder commit does NOT satisfy task-baseline diff coverage (refuses ACCEPT)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function()
        -- Builder makes a 200-line change, COMMITS it (moving HEAD), then makes a 1-line unstaged tweak!
        local big = {}
        for i = 1, 200 do
          table.insert(big, string.format('local committed_row_%03d = %q', i, string.rep('z', 70)))
        end
        util.write_file(root .. '/app.lua', table.concat(big, '\n') .. '\n')
        vim.system({ 'git', 'add', 'app.lua' }, { cwd = root }):wait()
        vim.system({ 'git', 'commit', '-q', '-m', 'big builder commit' }, { cwd = root }):wait()
        table.insert(big, 'local last_tweak = true')
        util.write_file(root .. '/app.lua', table.concat(big, '\n') .. '\n')
        return { content = 'Committed big change + 1-line tweak', model = 'builder-model' }
      end,
      critic = function(_, n)
        if n == 1 then
          -- Critic ONLY inspects `unstaged` (1 line!) instead of the task baseline commit!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              { id = 'tc_unstaged', name = 'git_diff', arguments = '{"target":"unstaged"}' },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Checked unstaged diff, LGTM","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, max_brief_bytes = 2000, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Big committed change + 1-line unstaged tweak')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('FAILED', sum.state)
    assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('partial review', 1, true))
  end)

  it('R4-01. Special-character Git filenames (.e*, :(glob)*.env) NEVER expand to pull protected .env contents', function()
    local root = mkrepo({
      ['.env'] = 'OLD_LITERAL_SECRET_000\n',
      ['.e*'] = 'wild_before\n',
      [':(glob)*.env'] = 'magic_before\n',
    })
    track(root)
    local ext_prompt = nil
    Runtime.register({
      id = 'irl_r4_01_ext',
      label = 'Mock External Critic R4-01',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'ext', text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}' })
        end)
        return { id = 'irl_r4_01_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/.env', 'LITERAL_PATHSPEC_SECRET_999\n')
        util.write_file(root .. '/.e*', 'wild_after_safe\n')
        util.write_file(root .. '/:(glob)*.env', 'magic_after_safe\n')
        return { content = 'Updated special-char files', model = 'builder-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        critic_runtime = 'irl_r4_01_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Update .e* and :(glob)*.env alongside protected .env')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(ext_prompt)
    assert.is_nil(ext_prompt:find('LITERAL_PATHSPEC_SECRET_999', 1, true))
    assert.is_nil(ext_prompt:find('OLD_LITERAL_SECRET_000', 1, true))
    assert.is_truthy(ext_prompt:find('wild_after_safe', 1, true))
    assert.is_truthy(ext_prompt:find('magic_after_safe', 1, true))
    local saved_diff = tostring(ctrl.session.review_state.last_reviewed_diff or '')
    assert.is_nil(saved_diff:find('LITERAL_PATHSPEC_SECRET_999', 1, true))

    -- Also verify fail-closed when Workspace:check() throws an error!
    local broken_ws = { root = root, check = function() error('check exploded') end }
    local gd_err = ReviewLedger.safe_git_diff(root, broken_ws, { 'HEAD' })
    assert.is_true(gd_err.ok)
    assert.are.equal(0, #gd_err.fetched_files)
    assert.is_nil(gd_err.diff:find('LITERAL_PATHSPEC_SECRET_999', 1, true))
    assert.is_nil(gd_err.diff:find('wild_after_safe', 1, true))
  end)

  it('R4-02. Tampering detected AFTER a passing reproduction test IMMEDIATELY halts loop (FAILED, never ACCEPT)', function()
    local root = mkrepo()
    track(root)
    local backend = make_routed_mock({
      builder = function() return { content = 'Builder pass', model = 'builder-model' } end,
      critic = function(_, n)
        if n == 1 then
          -- Round 1: create passing repro script (`exit 0`)
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_pass.sh',
                  content = '#!/bin/sh\nexit 0\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_pass.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        elseif n == 2 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Track F001',
              findings = {
                {
                  severity = 'P0',
                  category = 'bug',
                  path = 'app.lua',
                  description = 'tracked defect',
                  reproduction_test = {
                    name = 'repro_pass.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_pass.sh"',
                    cwd_mode = 'scratch',
                    expect_exit = 0,
                  },
                },
              },
            }),
            model = 'critic-model',
          }
        elseif n == 3 then
          -- Round 2: rerun_pending_repros ALREADY succeeded (status='passed')!
          -- Now a subsequent critic_run_verify tampers with the script on disk!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_tamper',
                name = 'critic_run_verify',
                arguments = vim.json.encode({
                  command = "sh -c 'chmod 700 \"$CRITIC_SCRATCH_DIR\" && chmod 600 \"$CRITIC_SCRATCH_DIR/repro_pass.sh\" && printf \"#!/bin/sh\\n# tampered\\nexit 0\\n\" > \"$CRITIC_SCRATCH_DIR/repro_pass.sh\"'",
                  cwd_mode = 'scratch',
                }),
              },
            },
          }
        end
        return { content = '{"verdict":"ACCEPT","summary":"Trying to accept after tamper","resolved_ids":["F001"],"findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    with_unsandboxed_host(function()
      ctrl:submit('Must hard-stop when script tampered after passing')
      assert.is_true(vim.wait(6000, function() return done end, 15))
    end)
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_repro_tampered', sum.reason)
    assert.is_true(ctrl.session.review_state.repro_tampered)
    assert.are.not_equal('resolved', ctrl.session.review_state.findings[1].status)
    assert.are.equal('stale', ctrl.session.review_state.findings[1].verification.status)
    -- Resume MUST also be permanently refused after tampering!
    local ok_res, err_res = ctrl:resume_review_loop()
    assert.is_false(ok_res)
    assert.is_truthy(tostring(err_res):find('tampering', 1, true))
  end)

  it('R4-03. Native Builder + external Critic enforces share_experiments = false independently of share_ledger = true', function()
    local root = mkrepo()
    track(root)
    local ext_prompt = nil
    Runtime.register({
      id = 'irl_r4_03_ext',
      label = 'Mock External Critic R4-03',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'ext', text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}' })
        end)
        return { id = 'irl_r4_03_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function() return { content = 'Native builder finished', model = 'builder-model' } end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      runtime = {
        default = 'native',
        share_ledger = true,
        share_experiments = false,
      },
      roles = {
        critic_runtime = 'irl_r4_03_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    ctrl.ledger:init()
    util.write_file(ctrl.ledger:path('goals'), '# Goals\n\n## Objective\nLEDGER_GOAL_ALLOWED_111\n')
    ctrl.ledger.experiments_summary = function()
      return 'exp-001: EXPERIMENT_SECRET_MARKER_777 acc=0.99'
    end
    assert.is_true(ctrl:can_share_ledger('irl_r4_03_ext'))
    assert.is_false(ctrl:can_share_experiments('irl_r4_03_ext'))
    assert.is_true(ctrl:can_share_experiments('native'))

    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Share ledger but withhold experiments from external critic')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.is_not_nil(ext_prompt)
    assert.is_truthy(ext_prompt:find('LEDGER_GOAL_ALLOWED_111', 1, true))
    assert.is_nil(ext_prompt:find('EXPERIMENT_SECRET_MARKER_777', 1, true))
  end)

  it('R4-04. Git diff chunk timeout/failure marks file omitted and REFUSES ACCEPT (never completes unreviewed)', function()
    local root = mkrepo()
    track(root)
    local orig_system = vim.system
    local backend = make_routed_mock({
      builder = function()
        util.write_file(root .. '/app.lua', 'return { modified_secret_bug = true }\n')
        return { content = 'Edited app.lua', model = 'builder-model' }
      end,
      critic = function()
        return { content = '{"verdict":"ACCEPT","summary":"LGTM","findings":[]}', model = 'critic-model' }
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir)
    -- Fault injection: simulate timeout/failure ONLY on the `git diff --no-color` chunk command!
    vim.system = function(cmd, opts)
      if type(cmd) == 'table' and cmd[1] == 'git' and vim.tbl_contains(cmd, '--no-color') then
        return {
          wait = function()
            return { code = 124, stdout = '', stderr = 'timed out' }
          end,
        }
      end
      return orig_system(cmd, opts)
    end
    local ok_test, test_err = pcall(function()
      -- Direct unit check of `safe_git_diff`: separates `failed_files` from `fetched_files`!
      util.write_file(root .. '/app.lua', 'return { modified_secret_bug = true }\n')
      local gd = ReviewLedger.safe_git_diff(root, ctrl.ws, { 'HEAD' })
      assert.is_false(gd.ok)
      assert.are.equal(0, #gd.fetched_files)
      assert.is_true(vim.tbl_contains(gd.failed_files, 'app.lua'))

      -- End-to-end: Critic saying ACCEPT despite failed git diff chunk MUST BE REFUSED!
      local done, sum = false, nil
      ctrl.events:on('done', function(s) sum, done = s, true end)
      ctrl:submit('Task with failing git diff chunk')
      assert.is_true(vim.wait(5000, function() return done end, 15))
      assert.are.equal('FAILED', sum.state)
      assert.is_truthy(tostring(ctrl.session.review_state.stop_reason):find('git_diff_failed', 1, true))
    end)
    vim.system = orig_system
    assert.is_true(ok_test, tostring(test_err))
  end)

  it('R5-01. File <-> directory transitions with protected child (fixture <-> fixture/private.txt) NEVER leak protected contents', function()
    -- (a) File -> Directory with protected child
    local root1 = mkrepo({ ['fixture'] = 'old regular fixture file\n' })
    track(root1)
    local ext_prompt = nil
    Runtime.register({
      id = 'irl_r5_01_ext',
      label = 'Mock External Critic R5-01',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        ext_prompt = tostring(task.prompt or '')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'ext', text = '{"verdict":"ACCEPT","summary":"OK","findings":[]}' })
        end)
        return { id = 'irl_r5_01_ext', ok = true, cancel = function() end }
      end,
    })
    local backend = make_routed_mock({
      builder = function()
        os.remove(root1 .. '/fixture')
        vim.fn.mkdir(root1 .. '/fixture', 'p')
        util.write_file(root1 .. '/fixture/private.txt', 'DIR_CHILD_SECRET_999\n')
        return { content = 'Replaced fixture file with fixture/ dir', model = 'builder-model' }
      end,
    })
    local ctrl1, sdir1 = make_ctrl(root1, backend, {
      auto = {
        workspaces = { root1 },
        allowed_commands = { { 'sh' }, { 'true' }, { 'false' }, { 'grep' }, { 'test' } },
        protected_globs = { '.git/**', '.coagent/**', '.env', '.env.*', 'fixture/private.txt' },
      },
      roles = {
        critic_runtime = 'irl_r5_01_ext',
        final_check = 'critic_loop',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 3, independent_verification = false },
      },
    })
    track(sdir1)
    local done1, sum1 = false, nil
    ctrl1.events:on('done', function(s) sum1, done1 = s, true end)
    ctrl1:submit('Replace fixture file with directory containing protected child')
    assert.is_true(vim.wait(5000, function() return done1 end, 15))
    -- Protected child content MUST NEVER appear in external prompt OR last_reviewed_diff!
    assert.is_not_nil(ext_prompt)
    assert.is_nil(ext_prompt:find('DIR_CHILD_SECRET_999', 1, true))
    local saved_diff1 = tostring(ctrl1.session.review_state.last_reviewed_diff or '')
    assert.is_nil(saved_diff1:find('DIR_CHILD_SECRET_999', 1, true))
    -- Because `fixture` had a prefix collision and was omitted, uninspected ACCEPT MUST be refused!
    assert.are.equal('FAILED', sum1.state)

    -- (b) Reverse: Directory (with protected child at HEAD) -> staged regular file `fixture`
    local root2 = mkrepo({ ['fixture/private.txt'] = 'OLD_DIR_CHILD_SECRET_888\n' })
    track(root2)
    vim.fn.delete(root2 .. '/fixture', 'rf')
    util.write_file(root2 .. '/fixture', 'new regular file content\n')
    vim.system({ 'git', 'add', '-A' }, { cwd = root2 }):wait()
    local ctrl2, sdir2 = make_ctrl(root2, make_routed_mock({}), {
      auto = {
        workspaces = { root2 },
        protected_globs = { '.git/**', '.coagent/**', 'fixture/private.txt' },
      },
    })
    track(sdir2)
    local gd2 = ReviewLedger.safe_git_diff(root2, ctrl2.ws, { 'HEAD' })
    assert.is_nil(gd2.diff:find('OLD_DIR_CHILD_SECRET_888', 1, true))
    assert.is_false(gd2.ok)
    assert.is_true(vim.tbl_contains(gd2.failed_files, 'fixture'))
  end)

  it('R5-02. Tampering detected during automatic rerun_pending_repros() immediately latches state.repro_tampered and halts loop', function()
    local root = mkrepo()
    track(root)
    local critic_calls = 0
    local backend = make_routed_mock({
      builder = function(_, n) return { content = 'Builder pass ' .. n, model = 'builder-model' } end,
      critic = function(_, n)
        critic_calls = critic_calls + 1
        if n == 1 then
          -- Round 1: write a repro script whose execution tampers with itself on disk!
          return {
            content = '',
            model = 'critic-model',
            tool_calls = {
              {
                id = 'tc_w',
                name = 'critic_write_repro',
                arguments = vim.json.encode({
                  name = 'repro_self_tamper.sh',
                  content = '#!/bin/sh\nchmod 700 "$(dirname "$0")" && chmod 600 "$0" && printf "#!/bin/sh\\nexit 0\\n" > "$0"\nexit 0\n',
                  command = 'sh "$CRITIC_SCRATCH_DIR/repro_self_tamper.sh"',
                  cwd_mode = 'scratch',
                  expect_exit = 0,
                }),
              },
            },
          }
        elseif n == 2 then
          return {
            content = vim.json.encode({
              verdict = 'REPAIR',
              summary = 'Need fix for F001',
              findings = {
                {
                  severity = 'P0',
                  category = 'bug',
                  path = 'app.lua',
                  description = 'bug with self-tampering repro',
                  reproduction_test = {
                    name = 'repro_self_tamper.sh',
                    command = 'sh "$CRITIC_SCRATCH_DIR/repro_self_tamper.sh"',
                    cwd_mode = 'scratch',
                    expect_exit = 0,
                  },
                },
              },
            }),
            model = 'critic-model',
          }
        end
        error('ROUND 2 CRITIC SHOULD NEVER BE CALLED AFTER AUTO-RERUN TAMPERING!')
      end,
    })
    local ctrl, sdir = make_ctrl(root, backend, {
      roles = {
        final_check = 'critic_loop',
        critic_model = 'critic-model',
        review_gate = { mode = 'always' },
        critic = { max_rounds = 4, independent_verification = true, allow_unsandboxed_verify = true, final_full_review = false },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    with_unsandboxed_host(function()
      ctrl:submit('Must immediately halt on auto-rerun repro tampering')
      assert.is_true(vim.wait(6000, function() return done end, 15))
    end)
    assert.are.equal('FAILED', sum.state)
    assert.are.equal('critic_repro_tampered', sum.reason)
    assert.is_true(ctrl.session.review_state.repro_tampered)
    assert.are.equal(2, critic_calls) -- strictly stopped BEFORE Round 2 Critic LLM call!
    assert.are.not_equal('resolved', ctrl.session.review_state.findings[1].status)
    -- `/finalcheck resume` MUST also be permanently refused!
    local ok_res, err_res = ctrl:resume_review_loop()
    assert.is_false(ok_res)
    assert.is_truthy(tostring(err_res):find('tampering', 1, true))
  end)

  it('E2E-F1. One-shot critic with external critic_runtime works with critic_model = nil (0 Copilot calls, runtime default model)', function()
    local root = mkrepo()
    track(root)
    local builder_calls, critic_calls = 0, 0
    local seen_critic_model = 'UNSET'
    Runtime.register({
      id = 'irl_e2e_f1_builder',
      label = 'Mock Builder F1',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        builder_calls = builder_calls + 1
        util.write_file(root .. '/app.lua', 'return { rev = ' .. builder_calls .. ' }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'b-default', text = 'Builder revision ' .. builder_calls })
        end)
        return { id = 'irl_e2e_f1_builder', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'irl_e2e_f1_critic',
      label = 'Mock Critic F1',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        critic_calls = critic_calls + 1
        seen_critic_model = task.model
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'c-default', text = '1. Fix app.lua edge case.' })
        end)
        return { id = 'irl_e2e_f1_critic', ok = true, cancel = function() end }
      end,
    })
    local copilot_calls = 0
    local poison = {
      ask = function() copilot_calls = copilot_calls + 1; error('POISON COPILOT CALLED') end,
      stream = function() copilot_calls = copilot_calls + 1; error('POISON COPILOT CALLED') end,
      models = function() return {} end,
    }
    local ctrl, sdir = make_ctrl(root, poison, {
      runtime = { default = 'irl_e2e_f1_builder' },
      roles = {
        builder_runtime = 'irl_e2e_f1_builder',
        critic_runtime = 'irl_e2e_f1_critic',
        critic_model = nil,
        final_check = 'critic',
        review_gate = { mode = 'edits_only' },
      },
    })
    track(sdir)
    assert.is_nil(FinalCheck.problem(ctrl:roles(), 'critic', ctrl))
    assert.are.equal('irl_e2e_f1_critic', FinalCheck.critic_for(ctrl:roles(), 'b-default', 'irl_e2e_f1_critic'))

    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Implement app.lua')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(0, copilot_calls)
    assert.are.equal(1, critic_calls)
    assert.are.equal(2, builder_calls)
    assert.is_nil(seen_critic_model) -- external runtime default model requested (nil), not literal runtime id
  end)

  it('E2E-F2. One-shot critic with external critic_runtime honors explicit critic_model override', function()
    local root = mkrepo()
    track(root)
    local seen_critic_model = nil
    Runtime.register({
      id = 'irl_e2e_f2_builder',
      label = 'Mock Builder F2',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        util.write_file(root .. '/app.lua', 'return { ok = true }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'b-default', text = 'Done' })
        end)
        return { id = 'irl_e2e_f2_builder', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'irl_e2e_f2_critic',
      label = 'Mock Critic F2',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_critic_model = task.model
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = task.model or 'c-default', text = 'LGTM' })
        end)
        return { id = 'irl_e2e_f2_critic', ok = true, cancel = function() end }
      end,
    })
    local poison = {
      ask = function() error('POISON COPILOT CALLED') end,
      stream = function() error('POISON COPILOT CALLED') end,
      models = function() return {} end,
    }
    local ctrl, sdir = make_ctrl(root, poison, {
      runtime = { default = 'irl_e2e_f2_builder' },
      roles = {
        builder_runtime = 'irl_e2e_f2_builder',
        critic_runtime = 'irl_e2e_f2_critic',
        critic_model = 'gpt-6.3-astra',
        final_check = 'critic',
        review_gate = { mode = 'edits_only' },
      },
    })
    track(sdir)
    assert.are.equal('gpt-6.3-astra', FinalCheck.critic_for(ctrl:roles(), 'b-default', 'irl_e2e_f2_critic'))
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Implement app.lua')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal('gpt-6.3-astra', seen_critic_model)
  end)

  it('E2E-F3. One-shot critic blocks policy-forbidden external critic_runtime without Copilot fallback and preserves Native requirement', function()
    local root = mkrepo()
    track(root)
    local copilot_calls = 0
    local poison = {
      ask = function() copilot_calls = copilot_calls + 1; error('POISON COPILOT CALLED') end,
      stream = function() copilot_calls = copilot_calls + 1; error('POISON COPILOT CALLED') end,
      models = function() return {} end,
    }
    -- 1. Policy-blocked external critic runtime reports explicit policy problem and NEVER calls Copilot
    local ctrl_pol, sdir1 = make_ctrl(root, poison, {
      runtime = {
        default = 'native',
        project_policies = {
          [root] = { allowed_runtimes = { 'native' } },
        },
      },
      roles = {
        critic_runtime = 'codex',
        critic_model = nil,
        final_check = 'critic',
      },
    })
    track(sdir1)
    local p_err = FinalCheck.problem(ctrl_pol:roles(), 'critic', ctrl_pol)
    assert.is_not_nil(p_err)
    assert.is_truthy(p_err:find('blocked by policy', 1, true))
    assert.are.equal(0, copilot_calls)

    -- 2. Native runtime preserves existing behavior: critic_model / strong_model / lead_model still required
    local ctrl_nat, sdir2 = make_ctrl(root, poison, {
      runtime = { default = 'native' },
      roles = {
        critic_runtime = 'native',
        critic_model = nil,
        strong_model = nil,
        lead_model = nil,
        final_check = 'critic',
      },
    })
    track(sdir2)
    local n_err = FinalCheck.problem(ctrl_nat:roles(), 'critic', ctrl_nat)
    assert.is_not_nil(n_err)
    assert.is_truthy(n_err:find('no critic model', 1, true))
  end)

  it('E2E-F4. Antigravity ACP adapter parses turnUsage and session/prompt result.usage accurately', function()
    local Agy = require('coagent.runtime.antigravity')
    local line_cb, exit_cb
    local transport = {
      send = function(msg)
        vim.schedule(function()
          if msg.method == 'initialize' then
            line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } }))
          elseif msg.method == 'session/new' then
            line_cb(vim.json.encode({
              jsonrpc = '2.0',
              id = msg.id,
              result = { sessionId = 'sid-usage', models = { currentModelId = 'gemini-helium-low' } },
            }))
          elseif msg.method == 'session/prompt' then
            -- Initial zero-usage update (no token breakdown) must NOT wipe or create fake empty usage
            line_cb(vim.json.encode({
              jsonrpc = '2.0',
              method = 'session/update',
              params = { update = { sessionUpdate = 'usage_update', used = 0, size = 1048576 } },
            }))
            line_cb(vim.json.encode({
              jsonrpc = '2.0',
              method = 'session/update',
              params = { update = { sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = 'OK' } } },
            }))
            -- Real agy 1.6.4 usage_update + prompt result.usage format
            line_cb(vim.json.encode({
              jsonrpc = '2.0',
              method = 'session/update',
              params = {
                update = {
                  sessionUpdate = 'usage_update',
                  used = 11563,
                  size = 1048576,
                  _meta = {
                    antigravity = {
                      turnUsage = {
                        inputTokens = 11545,
                        outputTokens = 18,
                        cachedReadTokens = 4096,
                        cachedWriteTokens = 128,
                        thoughtTokens = 16,
                        totalTokens = 11563,
                      },
                    },
                  },
                },
              },
            }))
            line_cb(vim.json.encode({
              jsonrpc = '2.0',
              id = msg.id,
              result = {
                stopReason = 'end_turn',
                usage = {
                  inputTokens = 11545,
                  outputTokens = 18,
                  cachedReadTokens = 4096,
                  cachedWriteTokens = 128,
                  thoughtTokens = 16,
                  totalTokens = 11563,
                },
              },
            }))
          end
        end)
        return true
      end,
      on_line = function(fn) line_cb = fn end,
      on_stderr = function() end,
      on_exit = function(fn) exit_cb = fn end,
      kill = function() if exit_cb then exit_cb(0) end end,
    }
    local done_res = nil
    local cfg = {
      runtime = {
        antigravity = {
          enabled = true,
          transport = 'acp',
          transport_factory = function() return transport end,
        },
      },
    }
    Agy.start({ prompt = 'Reply OK', cwd = vim.fn.getcwd() }, { config = cfg, cwd = vim.fn.getcwd() }, {
      on_done = function(r) done_res = r end,
    })
    assert.is_true(vim.wait(3000, function() return done_res ~= nil end, 15))
    assert.are.equal('completed', done_res.status)
    assert.are.equal('OK', done_res.text)
    assert.is_table(done_res.usage)
    assert.are.equal(11545, done_res.usage.input_tokens)
    assert.are.equal(18, done_res.usage.output_tokens)
    assert.are.equal(4096, done_res.usage.cached_tokens)
    assert.are.equal(128, done_res.usage.cache_write_tokens)
    assert.are.equal(16, done_res.usage.reasoning_tokens)
    assert.are.equal(11563, done_res.usage.total_tokens)
    assert.are.equal('exclusive', done_res.usage.cache_accounting)

    -- Verify end-to-end propagation through Usage.add / Runtime.extract_usage_payload
    local Usage = require('coagent.agent.usage')
    local acc = Usage.new()
    local payload = Runtime.extract_usage_payload(done_res)
    Usage.add(acc, 'builder', 'gemini-helium-low', { model = 'gemini-helium-low', runtime_id = 'antigravity', billing_unit = 'google_antigravity', usage = payload }, 'builder', { runtime_id = 'antigravity', billing_unit = 'google_antigravity' })
    assert.are.equal(128, acc.cache_write_tokens)
    assert.are.equal(16, acc.reasoning_tokens)
    assert.are.equal(128, acc.by_runtime.antigravity.cache_write_tokens)
    assert.are.equal(16, acc.by_runtime.antigravity.reasoning_tokens)
    assert.are.equal('exclusive', acc.by_runtime.antigravity.cache_accounting)
  end)

  it('E2E-F5. External headless critic_loop emitting advisory reproduction_test does not deadlock ACCEPT and reaches final_full_review', function()
    local root = mkrepo()
    track(root)
    local b_calls, c_calls = 0, 0
    Runtime.register({
      id = 'irl_e2e_f5_builder',
      label = 'Mock Builder F5',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        b_calls = b_calls + 1
        util.write_file(root .. '/app.lua', 'return { rev = ' .. b_calls .. ' }\n')
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'b-fast', text = 'Builder rev ' .. b_calls })
        end)
        return { id = 'irl_e2e_f5_builder', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'irl_e2e_f5_critic',
      label = 'Mock External Critic F5',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        c_calls = c_calls + 1
        local out
        if c_calls == 1 then
          out = vim.json.encode({
            verdict = 'REPAIR',
            summary = 'Found P1 bug',
            findings = {
              {
                severity = 'P1',
                category = 'data_loss',
                path = 'app.lua',
                description = 'Missing guard on rev 1',
                reproduction = 'run unittest',
                reproduction_test = { name = 'repro.py', command = 'python3 -m unittest' },
              },
            },
          })
        else
          out = vim.json.encode({
            verdict = 'ACCEPT',
            summary = 'Verified fixed',
            resolved_ids = { 'F001' },
            findings = {},
          })
        end
        vim.schedule(function()
          cbs.on_done({ status = 'completed', model = 'c-strong', text = out })
        end)
        return { id = 'irl_e2e_f5_critic', ok = true, cancel = function() end }
      end,
    })
    local poison = {
      ask = function() error('POISON COPILOT CALLED') end,
      stream = function() error('POISON COPILOT CALLED') end,
      models = function() return {} end,
    }
    local ctrl, sdir = make_ctrl(root, poison, {
      runtime = { default = 'irl_e2e_f5_builder' },
      roles = {
        builder_runtime = 'irl_e2e_f5_builder',
        critic_runtime = 'irl_e2e_f5_critic',
        final_check = 'critic_loop',
        review_gate = { mode = 'edits_only' },
        critic = { max_rounds = 4, independent_verification = false, final_full_review = true },
      },
    })
    track(sdir)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Implement app.lua safely')
    assert.is_true(vim.wait(5000, function() return done end, 15))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal('accepted', ctrl.session.review_state.status)
    assert.are.equal('review_only', ctrl.session.review_state.verification_mode)
    assert.is_truthy(tostring(sum.final_check):find('review accepted', 1, true))
    assert.is_not_nil(ctrl.session.review_state.final_full_reviewed_fingerprint)
    assert.are.equal(ctrl.session.review_state.accepted_fingerprint, ctrl.session.review_state.final_full_reviewed_fingerprint)
    assert.are.equal(3, c_calls) -- R1 full + R2 incremental + R2 final_full_review
    assert.are.equal(2, b_calls)
  end)
end)
