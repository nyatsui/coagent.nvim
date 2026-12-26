local config = require('coagent.config')
local Agent = require('coagent.agent')
local Runtime = require('coagent.runtime')
local Review = require('coagent.agent.review')
local Learn = require('coagent.agent.learn')
local RepoIntel = require('coagent.agent.repo_intel')
local ResearchInit = require('coagent.agent.research_init')
local SkillExtract = require('coagent.agent.skill_extract')
local Settings = require('coagent.agent.settings')
local Mock = require('coagent.backend.mock')
local util = require('coagent.core.util')

local function mkrepo()
  local root = vim.fn.tempname() .. '-phase-a'
  vim.fn.mkdir(root, 'p')
  vim.system({ 'git', 'init', '-q' }, { cwd = root }):wait()
  vim.system({ 'git', 'config', 'user.email', 'test@example.com' }, { cwd = root }):wait()
  vim.system({ 'git', 'config', 'user.name', 'Test' }, { cwd = root }):wait()
  util.write_file(root .. '/README.md', '# Demo Research Repo\n\nBaseline method achieves 82.0% accuracy on MNIST.\n')
  util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b)\n  return a + b\nend\nreturn M\n')
  vim.system({ 'git', 'add', '.' }, { cwd = root }):wait()
  vim.system({ 'git', 'commit', '-q', '-m', 'initial commit' }, { cwd = root }):wait()
  return vim.uv.fs_realpath(root) or root
end

local function make_poison_copilot()
  local stats = { calls = 0, models_calls = 0, cancel_calls = 0 }
  local backend = {
    ask = function()
      stats.calls = stats.calls + 1
      error('COPILOT_FORBIDDEN: Copilot backend must NOT be called during Phase A external-runtime execution!')
    end,
    models = function()
      stats.models_calls = stats.models_calls + 1
      error('COPILOT_MODELS_FORBIDDEN: Copilot backend:models() must NOT be called on external runtime!')
    end,
    cancel = function()
      stats.cancel_calls = stats.cancel_calls + 1
    end,
    default_model = function()
      return 'gpt-4.1'
    end,
  }
  return backend, stats
end

local function register_stub_runtime(id, opts)
  opts = opts or {}
  local recorded = { calls = {}, cancels = 0 }
  Runtime.register({
    id = id,
    label = opts.label or ('Stub External (' .. id .. ')'),
    capabilities = function()
      return {
        streaming = true,
        approvals = true,
        readonly_enforcement = opts.readonly_enforcement == true,
        session_resume = false,
      }
    end,
    available = function()
      if opts.available == false then
        return false, { reason = 'stub unavailable' }
      end
      return true, { version = '1.0.0-stub' }
    end,
    start = function(task, context, callbacks)
      table.insert(recorded.calls, {
        role = task.role,
        model = task.model,
        cwd = task.cwd,
        original_workspace_root = task.original_workspace_root,
        readonly_guarantee = task.readonly_guarantee,
        strictly_enforced = task.strictly_enforced,
        prompt = task.prompt,
        timeout_ms = task.timeout_ms,
      })
      local mode = type(opts.mode) == 'function' and opts.mode(task, context) or (opts.mode or 'ok')
      local done = false
      if mode == 'hang' then
        return {
          id = id,
          ok = true,
          cancel = function()
            recorded.cancels = recorded.cancels + 1
            if not done then
              done = true
              vim.schedule(function()
                callbacks.on_done({ status = 'cancelled', error = 'cancelled by test' })
              end)
            end
          end,
        }
      end
      local text = type(opts.reply) == 'function' and opts.reply(task, context) or (opts.reply or '{}')
      local status = opts.status or 'completed'
      local err_msg = opts.error
      vim.schedule(function()
        if done then
          return
        end
        done = true
        callbacks.on_done({
          status = status,
          text = text,
          model = task.model or (id .. '-default-model'),
          error = err_msg,
          usage = { input_tokens = 120, output_tokens = 40 },
        })
      end)
      return {
        id = id,
        ok = true,
        cancel = function()
          recorded.cancels = recorded.cancels + 1
          done = true
        end,
      }
    end,
  })
  return recorded
end

local function make_ctrl(root, backend, extra_cfg)
  local ledger_dir = vim.fn.tempname() .. '-ledger'
  local session_dir = vim.fn.tempname() .. '-sessions'
  vim.fn.mkdir(ledger_dir, 'p')
  vim.fn.mkdir(session_dir, 'p')
  local cfg = vim.tbl_deep_extend('force', config.defaults(), {
    data_dir = session_dir,
    ledger = {
      enabled = true,
      dir = ledger_dir,
      auto_update = false,
      auto_capture = false,
    },
    runtime = {
      default = 'phase_a_ext',
      use_for_orchestration = true,
      aux_timeout_ms = 5000,
    },
  }, extra_cfg or {})
  local ctrl = Agent.build({
    config = cfg,
    backend = backend,
    root = root,
  })
  return ctrl, ledger_dir, session_dir
end

describe('Phase A Auxiliary Commands Runtime-Agnostic Migration', function()
  local cleanups = {}
  after_each(function()
    for _, p in ipairs(cleanups) do
      pcall(vim.fn.delete, p, 'rf')
    end
    cleanups = {}
  end)

  it('runs ALL Phase A commands (/review, /learn, /ledger init|refresh|capture|update|audit --deep, /research init, /skills extract, /update-config) with ZERO Copilot calls and explicit context even in isolated empty cwd', function()
    local root = mkrepo()
    table.insert(cleanups, root)
    -- Modify a tracked file so /review has a real uncommitted diff
    util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b)\n  return a - b -- bug\nend\nreturn M\n')

    local ext = register_stub_runtime('phase_a_ext', {
      readonly_enforcement = false, -- forces best_effort_isolated_cwd (empty temp dir!)
      reply = function(task)
        local p = task.prompt or ''
        if task.role == 'review' then
          return vim.json.encode({
            verdict = 'incorrect',
            confidence = 0.9,
            explanation = 'M.add subtracts instead of adding.',
            findings = {
              { file = 'app.lua', line = 3, severity = 'bug', title = 'Wrong operator', body = 'Uses minus instead of plus.' },
            },
          })
        elseif task.role == 'learn' then
          return vim.json.encode({
            lessons = {
              {
                kind = 'rule',
                title = 'Run unit tests after editing arithmetic',
                cue = 'When editing math helpers in app.lua',
                lesson = 'Verify expected outputs with tests before finishing.',
                evidence = 'app.lua had a sign bug.',
              },
            },
          })
        elseif task.role == 'ledger' then
          if p:find('Write overview.md', 1, true) or p:find('Files it describes have changed', 1, true) then
            return table.concat({
              '```markdown',
              '## Purpose',
              'Demo research repository with arithmetic helper.',
              '',
              '## Architecture',
              'Single Lua module `app.lua` and README.',
              '',
              '## Entry points',
              '- `app.lua`: exports `M.add`.',
              '',
              '## Build & test',
              'No build step required.',
              '',
              '## Directory tree',
              '```',
              'README.md',
              'app.lua',
              '```',
              '```',
            }, '\n')
          elseif p:find('<audit_focus>', 1, true) then
            return vim.json.encode({
              existing = 'Exports `M.add` in `app.lua`.',
              duplication = 'No significant duplication.',
              consistency = 'Consistent minimal layout.',
              recommendations = 'Add unit tests for `app.lua`.',
              capabilities = {
                { name = 'arithmetic_add', path = 'app.lua', summary = 'Adds two numbers' },
              },
            })
          elseif p:find('<event>', 1, true) then
            return vim.json.encode({
              subtask = { title = 'Fix M.add', outcome = 'completed', summary = 'Identified bug in app.lua' },
              decisions = { { title = 'Use Lua module pattern', rationale = 'Simple and portable' } },
              findings = { { title = 'Operator regression', detail = 'app.lua line 3 had minus' } },
              status = { ['Current state'] = 'Investigating arithmetic helper.' },
            })
          else
            -- capture
            return vim.json.encode({
              methods = { ['Approach'] = 'Lightweight Lua library.' },
              decisions = { { title = 'Keep zero dependencies', rationale = 'Fast load time' } },
              findings = { { title = 'Baseline accuracy 82%', detail = 'Documented in README.md' } },
              status = { ['Current state'] = 'Captured initial repository state.' },
            })
          end
        elseif task.role == 'research_init' then
          return vim.json.encode({
            entries = {
              {
                kind = 'rq',
                title = 'Can we exceed 82.0% MNIST baseline?',
                source = 'README.md',
                trust = 'llm_inferred',
                fields = { question = 'Can a stronger architecture beat 82.0%?', status = 'active' },
              },
            },
            synthesis = {
              current_state = 'Baseline documented at 82.0% on MNIST.',
              key_insights = { 'Single baseline documented in README.md' },
              suggested_next_directions = { 'Add reproducible evaluation script' },
            },
          })
        elseif task.role == 'skills' then
          return vim.json.encode({
            skills = {
              {
                name = 'verify-arithmetic',
                description = 'Verify arithmetic helpers against unit tests.',
                body = 'Run arithmetic tests whenever editing `app.lua`.',
                why = 'Prevents sign regressions.',
              },
            },
          })
        elseif task.role == 'config' then
          return vim.json.encode({
            set = { ['limits.max_task_tokens'] = 300000 },
            unset = {},
            explanation = 'Set max_task_tokens to 300,000.',
          })
        end
        return '{}'
      end,
    })

    local poison, pstats = make_poison_copilot()
    local ctrl, ldir, sdir = make_ctrl(root, poison, {
      routing = { mode = 'adaptive' }, -- verify research_init NEVER touches poison:models()!
      roles = { strong_model = 'gpt-6.2-sol' }, -- verify Copilot strong_model does NOT leak to external runtime!
    })
    table.insert(cleanups, ldir)
    table.insert(cleanups, sdir)

    -- Seed chat history for /learn, /ledger capture, /skills extract
    ctrl.session.messages = {
      { role = 'user', content = 'Fix the bug in app.lua and verify arithmetic.', from_user = true },
      { role = 'assistant', content = 'Checked app.lua line 3; minus should be plus.' },
    }

    -- 1. /review
    local rev_done, rev_res, rev_err = false, nil, nil
    Review.run(ctrl, { target = 'uncommitted', paths = {} }, function(r, e)
      rev_res, rev_err, rev_done = r, e, true
    end)
    assert.is_true(vim.wait(4000, function() return rev_done end, 10))
    assert.is_nil(rev_err)
    assert.are.equal('incorrect', rev_res.verdict)
    assert.are.equal(1, #rev_res.findings)
    assert.are.equal('phase_a_ext', rev_res.runtime)

    -- 2. /learn
    local learn_done, lessons, learn_err = false, nil, nil
    Learn.extract(ctrl, { chat = 'User: Fix app.lua\nAssistant: Found sign bug.' }, function(ls, e)
      lessons, learn_err, learn_done = ls, e, true
    end)
    assert.is_true(vim.wait(4000, function() return learn_done end, 10))
    assert.is_nil(learn_err)
    assert.is_true(#lessons >= 1)

    -- 3. /ledger init
    local init_done, init_ok, init_err = false, false, nil
    ctrl.ledger:init(function(ok, e)
      init_ok, init_err, init_done = ok, e, true
    end)
    assert.is_true(vim.wait(4000, function() return init_done end, 10))
    assert.is_true(init_ok, tostring(init_err))
    assert.is_truthy(ctrl.ledger:read('overview'):find('Demo research repository', 1, true))

    -- 4. /ledger refresh (force)
    local ref_done, ref_ok, ref_err = false, false, nil
    ctrl.ledger:refresh({ force = true }, function(ok, e)
      ref_ok, ref_err, ref_done = ok, e, true
    end)
    assert.is_true(vim.wait(4000, function() return ref_done end, 10))
    assert.is_true(ref_ok, tostring(ref_err))

    -- 5. /ledger capture
    local cap_done, cap_ok, cap_err = false, false, nil
    ctrl.ledger:capture({ chat = 'Discussed README baseline 82%.' }, function(ok, e)
      cap_ok, cap_err, cap_done = ok, e, true
    end)
    assert.is_true(vim.wait(4000, function() return cap_done end, 10))
    assert.is_true(cap_ok, tostring(cap_err))

    -- 6. /ledger update
    local upd_done, upd_ok, upd_err = false, false, nil
    ctrl.ledger:record({
      kind = 'local',
      request = 'Check app.lua',
      result = 'Found sign bug',
      outcome = 'completed',
      files = { 'app.lua' },
    }, { manual = true }, function(ok, e)
      upd_ok, upd_err, upd_done = ok, e, true
    end)
    assert.is_true(vim.wait(4000, function() return upd_done end, 10))
    assert.is_true(upd_ok, tostring(upd_err))

    -- 7. /ledger audit --deep
    local aud_done, aud_ok, aud_err = false, false, nil
    RepoIntel.audit(ctrl.ledger, { deep = true }, function(ok, e)
      aud_ok, aud_err, aud_done = ok, e, true
    end)
    assert.is_true(vim.wait(4000, function() return aud_done end, 10))
    assert.is_true(aud_ok, tostring(aud_err))
    assert.is_truthy(ctrl.ledger:read('audit'):find('Exports `M.add`', 1, true))

    -- 8. /research init (both synchronous API & zero Copilot models() calls!)
    local rplan = ResearchInit.plan(ctrl, { mode = 'init' })
    assert.is_not_nil(rplan)
    assert.are.equal('ok', rplan.llm_usage.status)
    assert.are.equal(1, rplan.llm_usage.requests)
    assert.are.equal('phase_a_ext', rplan.llm_usage.runtime)
    local has_llm_rq = false
    for _, e in ipairs(rplan.proposed_entries or {}) do
      if e.kind == 'rq' and e.title:find('82.0%%', 1, false) then
        has_llm_rq = true
      end
    end
    assert.is_true(has_llm_rq)

    -- 9. /skills extract
    local sk_done, drafts, sk_err = false, nil, nil
    SkillExtract.extract(ctrl, { chat = 'Always run unit tests on app.lua.' }, function(ds, e)
      drafts, sk_err, sk_done = ds, e, true
    end)
    assert.is_true(vim.wait(4000, function() return sk_done end, 10))
    assert.is_nil(sk_err)
    assert.are.equal(1, #drafts)
    assert.are.equal('verify-arithmetic', drafts[1].name)

    -- 10. /update-config
    local cfg_done, changes, cfg_info = false, nil, nil
    Settings.propose(ctrl, '1タスクのトークン上限を30万にして', function(ch, info)
      changes, cfg_info, cfg_done = ch, info, true
    end)
    assert.is_true(vim.wait(4000, function() return cfg_done end, 10))
    assert.is_not_nil(changes, tostring(cfg_info and cfg_info.err))
    assert.are.equal(1, #changes)
    assert.are.equal('limits.max_task_tokens', changes[1].path)
    assert.are.equal(300000, changes[1].value)

    -- CRITICAL ASSERTIONS:
    -- 1) ZERO Copilot calls (ask / models / cancel) across ALL 10 commands!
    assert.are.equal(0, pstats.calls)
    assert.are.equal(0, pstats.models_calls)
    -- 2) Every external call ran in isolated empty scratch cwd (not live root) with explicit context
    --    and WITHOUT leaking Copilot's `gpt-4.1` or `gpt-6.2-sol`!
    assert.are.equal(10, #ext.calls)
    for _, c in ipairs(ext.calls) do
      assert.are_not.equal(root, c.cwd)
      assert.are.equal(root, c.original_workspace_root)
      assert.are.equal('best_effort_isolated_cwd', c.readonly_guarantee)
      assert.is_false(c.strictly_enforced)
      assert.is_nil(c.model) -- Copilot defaults did NOT leak!
      assert.is_truthy(c.prompt:find('All required context is explicitly included below', 1, true))
    end
  end)

  it('enforces project_policies, strict_readonly, use_for_orchestration=false (no silent Copilot fallback), and confirm_external_context across auxiliary commands', function()
    local root = mkrepo()
    table.insert(cleanups, root)
    util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b)\n  return a - b\nend\nreturn M\n')

    local ext = register_stub_runtime('phase_a_pol', {
      readonly_enforcement = false,
      reply = function()
        return vim.json.encode({ verdict = 'correct', findings = {}, set = { ['limits.max_task_tokens'] = 200000 }, lessons = {}, skills = {}, entries = {} })
      end,
    })

    local poison, pstats = make_poison_copilot()

    -- A. Project policy forbids external runtime -> ALL commands refused, 0 Copilot & 0 ext calls!
    local ctrl_pol, l1, s1 = make_ctrl(root, poison, {
      runtime = {
        default = 'phase_a_pol',
        project_policies = {
          [root] = { allowed_runtimes = { 'native' } },
        },
      },
    })
    table.insert(cleanups, l1)
    table.insert(cleanups, s1)

    local d1, r1, e1 = false, nil, nil
    Review.run(ctrl_pol, { target = 'uncommitted', paths = {} }, function(r, e) r1, e1, d1 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d1 end, 10))
    assert.is_nil(r1)
    assert.is_truthy(tostring(e1):find('policy', 1, true))

    local d2, r2, e2 = false, nil, nil
    Learn.extract(ctrl_pol, { chat = 'User: hi' }, function(r, e) r2, e2, d2 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d2 end, 10))
    assert.is_nil(r2)
    assert.is_truthy(tostring(e2):find('policy', 1, true))

    local d3, ok3, e3 = false, nil, nil
    ctrl_pol.ledger:init(function(ok, e) ok3, e3, d3 = ok, e, true end)
    assert.is_true(vim.wait(3000, function() return d3 end, 10))
    assert.is_false(ok3)
    assert.is_truthy(tostring(e3):find('policy', 1, true))

    local rp_pol = ResearchInit.plan(ctrl_pol, { mode = 'init' })
    assert.are.equal('policy_blocked', rp_pol.llm_usage.status)
    assert.are.equal(0, rp_pol.llm_usage.requests)

    local d4, r4, e4 = false, nil, nil
    SkillExtract.extract(ctrl_pol, { chat = 'User: hi' }, function(r, e) r4, e4, d4 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d4 end, 10))
    assert.is_nil(r4)
    assert.is_truthy(tostring(e4):find('policy', 1, true))

    local d5, r5, info5 = false, nil, nil
    Settings.propose(ctrl_pol, 'set max tokens', function(r, info) r5, info5, d5 = r, info, true end)
    assert.is_true(vim.wait(3000, function() return d5 end, 10))
    assert.is_nil(r5)
    assert.is_true(info5.policy_blocked)

    assert.are.equal(0, pstats.calls)
    assert.are.equal(0, #ext.calls)

    -- B. use_for_orchestration = false -> MUST refuse instead of silently falling back to Copilot!
    local ctrl_no_orch, l2, s2 = make_ctrl(root, poison, {
      runtime = { default = 'phase_a_pol', use_for_orchestration = false },
    })
    table.insert(cleanups, l2)
    table.insert(cleanups, s2)
    local dn, rn, en = false, nil, nil
    Review.run(ctrl_no_orch, { target = 'uncommitted', paths = {} }, function(r, e) rn, en, dn = r, e, true end)
    assert.is_true(vim.wait(3000, function() return dn end, 10))
    assert.is_nil(rn)
    assert.is_truthy(tostring(en):find('refusing silent Copilot fallback', 1, true))
    assert.are.equal(0, pstats.calls)
    assert.are.equal(0, #ext.calls)

    -- C. strict_readonly_orchestration = true on non-readonly runtime -> refused cleanly!
    local ctrl_sro, l3, s3 = make_ctrl(root, poison, {
      runtime = { default = 'phase_a_pol', strict_readonly_orchestration = true },
    })
    table.insert(cleanups, l3)
    table.insert(cleanups, s3)
    local ds, rs, es = false, nil, nil
    Review.run(ctrl_sro, { target = 'uncommitted', paths = {} }, function(r, e) rs, es, ds = r, e, true end)
    assert.is_true(vim.wait(3000, function() return ds end, 10))
    assert.is_nil(rs)
    assert.is_truthy(tostring(es):find('read-only', 1, true) or tostring(es):find('readonly', 1, true))
    assert.are.equal(0, pstats.calls)
    assert.are.equal(0, #ext.calls)

    -- D. confirm_external_context = true: denial cancels cleanly (0 ext calls), approval proceeds!
    local confirm_decisions = { false, true }
    local seen_confirm = {}
    local ctrl_cf, l4, s4 = make_ctrl(root, poison, {
      runtime = {
        default = 'phase_a_pol',
        confirm_external_context = true,
        on_confirm_external_context = function(rid, info)
          table.insert(seen_confirm, { rt = rid, role = info.role, bytes = info.bytes })
          local allow = table.remove(confirm_decisions, 1)
          return allow, allow and nil or 'user declined external transfer'
        end,
      },
    })
    table.insert(cleanups, l4)
    table.insert(cleanups, s4)

    -- Denied attempt -> 0 ext calls
    local dc1, rc1, ec1 = false, nil, nil
    Review.run(ctrl_cf, { target = 'uncommitted', paths = {} }, function(r, e) rc1, ec1, dc1 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return dc1 end, 10))
    assert.is_nil(rc1)
    assert.is_truthy(tostring(ec1):find('declined', 1, true))
    assert.are.equal(0, #ext.calls)

    -- Approved attempt -> 1 ext call, 0 Copilot calls
    local dc2, rc2, ec2 = false, nil, nil
    Review.run(ctrl_cf, { target = 'uncommitted', paths = {} }, function(r, e) rc2, ec2, dc2 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return dc2 end, 10))
    assert.is_nil(ec2)
    assert.are.equal('correct', rc2.verdict)
    assert.are.equal(1, #ext.calls)
    assert.are.equal(2, #seen_confirm)
    assert.are.equal('review', seen_confirm[1].role)
    assert.are.equal(0, pstats.calls)
  end)

  it('handles parse failure, timeout (cancelling runtime), and mid-flight cancellation via ctrl:stop() across auxiliary commands', function()
    local root = mkrepo()
    table.insert(cleanups, root)
    util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b)\n  return a - b\nend\nreturn M\n')
    local poison, pstats = make_poison_copilot()

    -- 1. Parse failure (non-JSON / invalid overview)
    register_stub_runtime('phase_a_bad_json', {
      readonly_enforcement = true,
      reply = 'Sorry, I cannot produce structured output right now.',
    })
    local ctrl_bad, l1, s1 = make_ctrl(root, poison, {
      runtime = { default = 'phase_a_bad_json' },
    })
    table.insert(cleanups, l1)
    table.insert(cleanups, s1)

    local d1, r1, e1 = false, nil, nil
    Review.run(ctrl_bad, { target = 'uncommitted', paths = {} }, function(r, e) r1, e1, d1 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d1 end, 10))
    assert.is_nil(r1)
    assert.is_truthy(tostring(e1):find('JSON', 1, true))

    local d2, r2, e2 = false, nil, nil
    Learn.extract(ctrl_bad, { chat = 'User: hi' }, function(r, e) r2, e2, d2 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d2 end, 10))
    assert.is_nil(r2)
    assert.is_truthy(tostring(e2):find('JSON', 1, true))

    local d3, ok3, e3 = false, nil, nil
    ctrl_bad.ledger:init(function(ok, e) ok3, e3, d3 = ok, e, true end)
    assert.is_true(vim.wait(3000, function() return d3 end, 10))
    assert.is_false(ok3)
    assert.is_truthy(tostring(e3):find('overview sections', 1, true))

    local rp_bad = ResearchInit.plan(ctrl_bad, { mode = 'init' })
    assert.are.equal('parse_error', rp_bad.llm_usage.status)
    assert.are.equal('invalid_json_output', rp_bad.llm_usage.error)
    assert.is_truthy(rp_bad.report_markdown:find('invalid_json_output', 1, true))

    local d4, r4, e4 = false, nil, nil
    SkillExtract.extract(ctrl_bad, { chat = 'User: hi' }, function(r, e) r4, e4, d4 = r, e, true end)
    assert.is_true(vim.wait(3000, function() return d4 end, 10))
    assert.is_nil(r4)
    assert.is_truthy(tostring(e4):find('JSON', 1, true))

    local d5, r5, info5 = false, nil, nil
    Settings.propose(ctrl_bad, 'change tokens', function(r, info) r5, info5, d5 = r, info, true end)
    assert.is_true(vim.wait(3000, function() return d5 end, 10))
    assert.is_nil(r5)
    assert.is_truthy(tostring(info5.err):find('JSON', 1, true))

    -- 2. Timeout (runtime hangs -> timer fires -> handle.cancel() called -> explicit timeout error!)
    local hang = register_stub_runtime('phase_a_hang', {
      readonly_enforcement = true,
      mode = 'hang',
    })
    local ctrl_to, l2, s2 = make_ctrl(root, poison, {
      runtime = { default = 'phase_a_hang', aux_timeout_ms = 120 },
    })
    table.insert(cleanups, l2)
    table.insert(cleanups, s2)

    local dt1, rt1, et1 = false, nil, nil
    Review.run(ctrl_to, { target = 'uncommitted', paths = {} }, function(r, e) rt1, et1, dt1 = r, e, true end)
    assert.is_true(vim.wait(2000, function() return dt1 end, 10))
    assert.is_nil(rt1)
    assert.is_truthy(tostring(et1):find('timed out', 1, true))

    local dt2, rt2, et2 = false, nil, nil
    Learn.extract(ctrl_to, { chat = 'User: hi' }, function(r, e) rt2, et2, dt2 = r, e, true end)
    assert.is_true(vim.wait(2000, function() return dt2 end, 10))
    assert.is_nil(rt2)
    assert.is_truthy(tostring(et2):find('timed out', 1, true))

    local dt3, ok_t3, et3 = false, nil, nil
    ctrl_to.ledger:init(function(ok, e) ok_t3, et3, dt3 = ok, e, true end)
    assert.is_true(vim.wait(2000, function() return dt3 end, 10))
    assert.is_false(ok_t3)
    assert.is_truthy(tostring(et3):find('timed out', 1, true))

    local rp_to = ResearchInit.plan(ctrl_to, { mode = 'init', timeout_ms = 120 })
    assert.are.equal('timeout', rp_to.llm_usage.status)
    assert.is_true(rp_to.llm_usage.timeout)

    local dt4, rt4, et4 = false, nil, nil
    SkillExtract.extract(ctrl_to, { chat = 'User: hi' }, function(r, e) rt4, et4, dt4 = r, e, true end)
    assert.is_true(vim.wait(2000, function() return dt4 end, 10))
    assert.is_nil(rt4)
    assert.is_truthy(tostring(et4):find('timed out', 1, true))

    local dt5, rt5, info_t5 = false, nil, nil
    Settings.propose(ctrl_to, 'set tokens', function(r, info) rt5, info_t5, dt5 = r, info, true end)
    assert.is_true(vim.wait(2000, function() return dt5 end, 10))
    assert.is_nil(rt5)
    assert.is_true(info_t5.timeout)

    assert.is_true(hang.cancels >= 6)

    -- 3. Explicit mid-flight cancellation via ctrl:stop() (while main agent is IDLE!)
    local ctrl_can, l3, s3 = make_ctrl(root, poison, {
      runtime = { default = 'phase_a_hang', aux_timeout_ms = 10000 },
    })
    table.insert(cleanups, l3)
    table.insert(cleanups, s3)

    local cancels_before = hang.cancels
    local dc1, rc1, ec1 = false, nil, nil
    Review.run(ctrl_can, { target = 'uncommitted', paths = {} }, function(r, e) rc1, ec1, dc1 = r, e, true end)
    vim.defer_fn(function() ctrl_can:stop('user cancel test') end, 60)
    assert.is_true(vim.wait(2000, function() return dc1 end, 10))
    assert.is_nil(rc1)
    assert.are.equal('cancelled', ec1)

    local dc2, rc2, ec2 = false, nil, nil
    Learn.extract(ctrl_can, { chat = 'User: hi' }, function(r, e) rc2, ec2, dc2 = r, e, true end)
    vim.defer_fn(function() ctrl_can:stop('user cancel learn') end, 60)
    assert.is_true(vim.wait(2000, function() return dc2 end, 10))
    assert.is_nil(rc2)
    assert.are.equal('cancelled', ec2)

    local dc3, rc3, info_c3 = false, nil, nil
    Settings.propose(ctrl_can, 'set tokens', function(r, info) rc3, info_c3, dc3 = r, info, true end)
    vim.defer_fn(function() ctrl_can:stop('user cancel config') end, 60)
    assert.is_true(vim.wait(2000, function() return dc3 end, 10))
    assert.is_nil(rc3)
    assert.is_true(info_c3.cancelled)

    assert.is_true(hang.cancels >= cancels_before + 3)
    assert.are.equal(0, pstats.calls)
    assert.are.equal(0, pstats.cancel_calls)
  end)

  it('preserves existing model selection on Native Runtime and respects explicit command/runtime model overrides on External Runtime', function()
    local root = mkrepo()
    table.insert(cleanups, root)
    util.write_file(root .. '/app.lua', 'local M = {}\nfunction M.add(a, b)\n  return a - b\nend\nreturn M\n')

    -- Native runtime: preserves exact legacy model precedence (`review.model` -> `strong_model` -> `ctrl:model()`)
    local native_seen = {}
    local native_mock = Mock.new(function(_, _, req)
      table.insert(native_seen, { role = req.role, model = req.model })
      return { content = vim.json.encode({ verdict = 'correct', findings = {} }), usage = { input_tokens = 50, output_tokens = 10 } }
    end)
    local ctrl_nat, l1, s1 = make_ctrl(root, native_mock, {
      model = 'gpt-6-luna',
      roles = { strong_model = 'gpt-6.2-sol' },
      review = { model = 'claude-opus-4.5' },
      runtime = { default = 'native' },
    })
    table.insert(cleanups, l1)
    table.insert(cleanups, s1)
    local dn1, rn1 = false, nil
    Review.run(ctrl_nat, { target = 'uncommitted', paths = {} }, function(r) rn1, dn1 = r, true end)
    assert.is_true(vim.wait(3000, function() return dn1 end, 10))
    assert.are.equal('correct', rn1.verdict)
    assert.are.equal('claude-opus-4.5', native_seen[1].model)

    -- External runtime: uses runtime.<id>.model when configured, and explicit command override when set
    local ext = register_stub_runtime('phase_a_mod', {
      readonly_enforcement = true,
      reply = vim.json.encode({ verdict = 'correct', findings = {}, set = { ['limits.max_task_tokens'] = 250000 }, explanation = 'ok' }),
    })
    local poison, pstats = make_poison_copilot()
    local ctrl_ext, l2, s2 = make_ctrl(root, poison, {
      model = 'gpt-4.1',
      roles = { strong_model = 'gpt-6.2-sol' },
      review = { model = 'custom-review-model' },
      runtime = {
        default = 'phase_a_mod',
        phase_a_mod = { model = 'ext-default-model' },
      },
    })
    table.insert(cleanups, l2)
    table.insert(cleanups, s2)

    local de1 = false
    Review.run(ctrl_ext, { target = 'uncommitted', paths = {} }, function() de1 = true end)
    assert.is_true(vim.wait(3000, function() return de1 end, 10))
    assert.are.equal('custom-review-model', ext.calls[1].model)

    local de2 = false
    Settings.propose(ctrl_ext, 'increase token limit', function() de2 = true end)
    assert.is_true(vim.wait(3000, function() return de2 end, 10))
    assert.are.equal('ext-default-model', ext.calls[2].model)
    assert.are.equal(0, pstats.calls)
  end)
end)
