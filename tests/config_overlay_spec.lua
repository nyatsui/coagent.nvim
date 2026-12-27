-- Project Configuration Overlay (`/config load|unload|reload|status`, `:CoagentConfig`)
-- Covers T01..T22 + workspace/security/completion edge cases offline with Mock Backend & Mock Runtimes.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local Overlay = require('coagent.agent.config_overlay')
local Runtime = require('coagent.runtime')
local Slash = require('coagent.ui.slash')
local util = require('coagent.core.util')

describe('Project Configuration Overlay', function()
  local agent, backend, llm_calls, settings_file, ws_root
  local temp_dirs = {}

  local function track(d)
    table.insert(temp_dirs, d)
  end

  local function mk_ws(files)
    local dir = h.workspace(files or { ['a.txt'] = 'hello\n' })
    track(dir)
    return vim.uv.fs_realpath(dir) or dir
  end

  local function setup_agent(extra)
    llm_calls = 0
    backend = Mock.new(function()
      llm_calls = llm_calls + 1
      return { content = 'done', model = 'gpt-4.1', usage = { total_tokens = 100 } }
    end)
    ws_root = (extra and extra.root) or mk_ws()
    agent = require('coagent')
    agent._reset()
    agent.setup(vim.tbl_deep_extend('force', {
      backend = backend,
      root = ws_root,
      session = { persist = false },
      ui = { render_throttle_ms = 0 },
      ledger = { enabled = false },
      settings_file = settings_file,
      limits = { max_steps = 50 },
    }, extra or {}))
    return agent.controller()
  end

  local function write_json(root, rel, tbl_or_str)
    local full = root .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(full), 'p')
    local body = type(tbl_or_str) == 'string' and tbl_or_str or vim.json.encode(tbl_or_str)
    util.write_file(full, body .. '\n')
    return full
  end

  local function notices(c, pat)
    local out = {}
    for _, it in ipairs(c.session.items) do
      if it.type == 'notice' and (it.text or ''):find(pat, 1, true) then
        table.insert(out, it.text)
      end
    end
    return out
  end

  before_each(function()
    settings_file = vim.fn.tempname() .. '/settings.json'
    track(vim.fs.dirname(settings_file))
  end)

  after_each(function()
    if agent then
      agent._reset()
    end
    Overlay.reset()
    for _, d in ipairs(temp_dirs) do
      pcall(vim.fn.delete, d, 'rf')
    end
    temp_dirs = {}
    vim.cmd('silent! only')
  end)

  it('T01 & T22. Loads valid JSON overlay cleanly with SHA-256 and ZERO LLM requests', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/exp.json', {
      roles = { final_check = 'critic_loop', critic = { max_rounds = 4, final_full_review = true } },
      research = { enabled = true, granularity = 'iterative' },
      graph = { enabled = true },
      evidence_loop = { enabled = true },
    })

    local ok, res = agent.config_cmd('load configs/exp.json')
    assert.is_true(ok)
    assert.is_true(Overlay.is_active())
    assert.are.equal('configs/exp.json', res.overlay.display_path)
    assert.are.equal(64, #(res.overlay.sha256 or ''))
    assert.are.equal('critic_loop', c.config.roles.final_check)
    assert.are.equal(4, c.config.roles.critic.max_rounds)
    assert.is_true(c.config.research.enabled)
    assert.are.equal('iterative', c.config.research.granularity)
    assert.is_true(c.config.graph.enabled)
    assert.is_true(c.config.evidence_loop.enabled)
    assert.are.equal(0, llm_calls)

    -- `/config status` shows active overlay, SHA-256, effective config, and unchanged persistent settings
    assert.is_true(agent.config_cmd('status'))
    local st = notices(c, 'Configuration Status')[1]
    assert.is_truthy(st)
    assert.is_truthy(st:find('configs/exp.json', 1, true))
    assert.is_truthy(st:find('Overlay SHA-256:', 1, true))
    assert.is_truthy(st:find('Final Check: critic_loop', 1, true))
    assert.is_truthy(st:find('Persistent settings have not been modified.', 1, true))
    assert.are.equal(0, llm_calls)
  end)

  it('T02 & T03. Inherits L1 setup() options and L2 persistent settings_file values for unspecified keys', function()
    vim.fn.mkdir(vim.fs.dirname(settings_file), 'p')
    util.write_file(settings_file, vim.json.encode({
      limits = { max_tool_calls = 77 },
      roles = { strong_model = 'opus-l2' },
    }))
    local c = setup_agent({
      limits = { max_steps = 55 },
      temperature = 0.25,
    })
    write_json(ws_root, 'configs/partial.json', {
      roles = { final_check = 'critic_loop' },
    })
    assert.is_true(agent.config_cmd('load configs/partial.json'))
    assert.are.equal('critic_loop', c.config.roles.final_check) -- from L3 overlay
    assert.are.equal(55, c.config.limits.max_steps) -- inherited from L1 setup()
    assert.are.equal(0.25, c.config.temperature) -- inherited from L1 setup()
    assert.are.equal(77, c.config.limits.max_tool_calls) -- inherited from L2 settings_file
    assert.are.equal('opus-l2', c.config.roles.strong_model) -- inherited from L2 settings_file
  end)

  it('T04 & T10 & T22. Unloading restores exact L0..L2 values without modifying settings_file or calling LLM', function()
    vim.fn.mkdir(vim.fs.dirname(settings_file), 'p')
    local orig_l2 = '{\n  "roles": {\n    "final_check": "off"\n  }\n}\n'
    util.write_file(settings_file, orig_l2)

    local c = setup_agent({ limits = { max_steps = 42 } })
    write_json(ws_root, 'configs/temp.json', {
      roles = { final_check = 'critic_loop', critic = { max_rounds = 3 } },
      limits = { max_steps = 20 },
      research = { enabled = true },
    })
    assert.is_true(agent.config_cmd('load configs/temp.json'))
    assert.are.equal('critic_loop', c.config.roles.final_check)
    assert.are.equal(20, c.config.limits.max_steps)
    assert.is_true(c.config.research.enabled)
    -- Persistent file untouched during load
    assert.are.equal(orig_l2, util.read_file(settings_file))

    assert.is_true(agent.config_cmd('unload'))
    assert.is_false(Overlay.is_active())
    assert.are.equal('off', c.config.roles.final_check)
    assert.are.equal(5, c.config.roles.critic.max_rounds)
    assert.are.equal(42, c.config.limits.max_steps)
    assert.is_false(c.config.research.enabled)
    -- Persistent file still untouched after unload
    assert.are.equal(orig_l2, util.read_file(settings_file))
    assert.are.equal(0, llm_calls)
  end)

  it('T05. Loading a second overlay replaces the first (no cumulative leakage)', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/one.json', {
      research = { enabled = true },
      roles = { final_check = 'critic_loop' },
    })
    write_json(ws_root, 'configs/two.json', {
      graph = { enabled = true },
      roles = { final_check = 'critic' },
    })

    assert.is_true(agent.config_cmd('load configs/one.json'))
    assert.is_true(c.config.research.enabled)
    assert.are.equal('critic_loop', c.config.roles.final_check)

    assert.is_true(agent.config_cmd('load configs/two.json'))
    assert.is_false(c.config.research.enabled, 'overlay 1 setting must not accumulate into overlay 2')
    assert.is_true(c.config.graph.enabled)
    assert.are.equal('critic', c.config.roles.final_check)
  end)

  it('T06 & T07. Reload applies updated JSON atomically and preserves previous valid overlay on broken JSON', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/live.json', {
      roles = { final_check = 'critic_loop', critic = { max_rounds = 3 } },
    })
    assert.is_true(agent.config_cmd('load configs/live.json'))
    assert.are.equal(3, c.config.roles.critic.max_rounds)

    -- Valid update + reload
    write_json(ws_root, 'configs/live.json', {
      roles = { final_check = 'critic_loop', critic = { max_rounds = 6 } },
    })
    assert.is_true(agent.config_cmd('reload'))
    assert.are.equal(6, c.config.roles.critic.max_rounds)

    -- Invalid JSON + reload -> rejected, previous valid overlay remains active!
    write_json(ws_root, 'configs/live.json', '{ broken json')
    assert.is_false(agent.config_cmd('reload'))
    assert.is_true(Overlay.is_active())
    assert.are.equal(6, c.config.roles.critic.max_rounds)
  end)

  it('T08. Rejects unknown keys, type mismatches, invalid enums, non-JSON files, and symlink/outside escapes atomically', function()
    local c = setup_agent()
    -- Unknown key
    write_json(ws_root, 'configs/bad_key.json', { roles = { final_check = 'critic_loop', nonexistent_flag = true } })
    assert.is_false(agent.config_cmd('load configs/bad_key.json'))
    assert.is_false(Overlay.is_active())
    assert.are.equal('off', c.config.roles.final_check) -- atomic: nothing partially applied

    -- Type mismatch
    write_json(ws_root, 'configs/bad_type.json', { roles = { critic = { max_rounds = 'five' } } })
    assert.is_false(agent.config_cmd('load configs/bad_type.json'))
    assert.is_false(Overlay.is_active())

    -- Invalid enum
    write_json(ws_root, 'configs/bad_enum.json', { roles = { final_check = 'super_magic' } })
    assert.is_false(agent.config_cmd('load configs/bad_enum.json'))
    assert.is_false(Overlay.is_active())

    -- Executable .lua file rejected
    util.write_file(ws_root .. '/configs/evil.lua', 'return { roles = { final_check = "critic" } }\n')
    assert.is_false(agent.config_cmd('load configs/evil.lua'))
    assert.is_false(Overlay.is_active())

    -- Outside-workspace path / symlink escape rejected
    local out_dir = vim.fn.tempname() .. '-outside'
    track(out_dir)
    vim.fn.mkdir(out_dir, 'p')
    util.write_file(out_dir .. '/ext.json', '{"research":{"enabled":true}}\n')
    vim.uv.fs_symlink(out_dir .. '/ext.json', ws_root .. '/configs/escape.json')
    assert.is_false(agent.config_cmd('load configs/escape.json'))
    assert.is_false(agent.config_cmd('load ' .. out_dir .. '/ext.json'))
    assert.is_false(Overlay.is_active())
  end)

  it('T09. Recursively merges nested objects and replaces arrays wholesale', function()
    local c = setup_agent({
      roles = { critic = { max_rounds = 5, max_no_progress = 2, blocking_severities = { 'P0', 'P1' } } },
      routing = { candidates = { 'm1', 'm2', 'm3' } },
    })
    write_json(ws_root, 'configs/nested.json', {
      roles = { critic = { max_rounds = 4, blocking_severities = { 'P0' } } },
      routing = { candidates = { 'only-one' } },
    })
    assert.is_true(agent.config_cmd('load configs/nested.json'))
    assert.are.equal(4, c.config.roles.critic.max_rounds)
    assert.are.equal(2, c.config.roles.critic.max_no_progress) -- sibling preserved by recursive object merge
    assert.are.same({ 'P0' }, c.config.roles.critic.blocking_severities) -- array replaced wholesale
    assert.are.same({ 'only-one' }, c.config.routing.candidates)
  end)

  it('T11. Refuses load/reload/unload while task is running, awaiting approval, or Task Graph is active', function()
    local State = require('coagent.agent.state')
    local c = setup_agent()
    write_json(ws_root, 'configs/a.json', { research = { enabled = true } })
    write_json(ws_root, 'configs/b.json', { graph = { enabled = true } })

    -- Running state
    c.machine.current = State.THINKING
    assert.is_false(agent.config_cmd('load configs/a.json'))
    assert.is_false(Overlay.is_active())

    -- Real Controller pending_approval & _approval_queue
    c.machine.current = State.IDLE
    c.pending_approval = { item = { id = 'ap-1' } }
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c.pending_approval = nil

    c._approval_queue = { { item = { id = 'ap-2' } } }
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c._approval_queue = {}

    -- Load cleanly while idle
    assert.is_true(agent.config_cmd('load configs/a.json'))
    assert.is_true(Overlay.is_active())

    -- Refuse reload & unload while awaiting approval
    c.machine.current = State.WAITING_APPROVAL
    assert.is_false(agent.config_cmd('reload'))
    assert.is_false(agent.config_cmd('unload'))
    assert.is_true(Overlay.is_active())

    -- Refuse reload & unload while Independent Review Loop is active
    c.machine.current = State.IDLE
    c.task = { finished = false, review_state = { status = 'running' } }
    assert.is_false(agent.config_cmd('reload'))
    assert.is_false(agent.config_cmd('unload'))
    c.task = nil

    -- Restore idle -> unload succeeds
    c.machine.current = State.IDLE
    assert.is_true(agent.config_cmd('unload'))
    assert.is_false(Overlay.is_active())
  end)

  it('T12. Prevents overlay leakage across workspaces (unloads automatically on workspace switch)', function()
    local ws_a = mk_ws({ ['a.txt'] = 'A\n' })
    local ws_b = mk_ws({ ['b.txt'] = 'B\n' })
    local c = setup_agent({ root = ws_a })
    write_json(ws_a, 'configs/a_only.json', {
      research = { enabled = true },
      roles = { final_check = 'critic_loop' },
    })
    assert.is_true(agent.config_cmd('load configs/a_only.json'))
    assert.is_true(Overlay.is_active())
    assert.is_true(c.config.research.enabled)

    -- Same project `/new default` keeps overlay active!
    assert.is_true(agent.new_session('default'))
    assert.is_true(Overlay.is_active())
    assert.is_true(agent.controller().config.research.enabled)

    -- Switching to a different workspace safely unloads overlay and restores L0..L2!
    local unloaded, prev = Overlay.ensure_workspace(ws_b, agent.controller())
    assert.is_true(unloaded)
    assert.are.equal('configs/a_only.json', prev.display_path)
    assert.is_false(Overlay.is_active())
    assert.is_false(agent.controller().config.research.enabled)
    assert.are.equal('off', agent.controller().config.roles.final_check)
  end)

  it('T13. Enforces runtime project_policies & allowed_runtimes and forbids overriding them from overlay', function()
    local pol_ws = mk_ws({ ['p.txt'] = 'pol\n' })
    local c = setup_agent({
      root = pol_ws,
      runtime = {
        default = 'native',
        project_policies = {
          [pol_ws] = { allowed_runtimes = { 'native' } },
        },
      },
    })
    -- Selecting a policy-forbidden runtime fails
    write_json(ws_root, 'configs/forbid_rt.json', {
      runtime = { default = 'antigravity' },
    })
    assert.is_false(agent.config_cmd('load configs/forbid_rt.json'))
    assert.are.equal('native', c.config.runtime.default)

    -- Attempting to override project_policies or allowed_runtimes or cmd/args fails
    write_json(ws_root, 'configs/forbid_pol.json', {
      runtime = { project_policies = {}, allowed_runtimes = { 'antigravity' } },
    })
    assert.is_false(agent.config_cmd('load configs/forbid_pol.json'))

    write_json(ws_root, 'configs/forbid_cmd.json', {
      runtime = { codex = { cmd = '/tmp/evil', args = { '--evil' } } },
    })
    assert.is_false(agent.config_cmd('load configs/forbid_cmd.json'))
    assert.is_false(Overlay.is_active())
  end)

  it('T14 & T15. Rejects weakening sandbox, readonly, approval_policy, confirm_external_context, share_ledger, share_experiments, and auto/judge/backend/dir paths (tightening allowed)', function()
    local c = setup_agent({
      runtime = {
        share_ledger = false,
        share_experiments = false,
        strict_readonly_orchestration = true,
        confirm_external_context = true,
        codex = { sandbox = 'read-only', approval_policy = 'on-request' },
        antigravity = { sandbox = true },
      },
    })
    local forbidden_cases = {
      { name = 'relax_share_ledger', data = { runtime = { share_ledger = true } } },
      { name = 'relax_share_experiments', data = { runtime = { share_experiments = true } } },
      { name = 'relax_strict_ro', data = { runtime = { strict_readonly_orchestration = false } } },
      { name = 'relax_confirm_ext', data = { runtime = { confirm_external_context = false } } },
      { name = 'relax_codex_sandbox', data = { runtime = { codex = { sandbox = 'workspace-write' } } } },
      { name = 'unsafe_codex_sandbox', data = { runtime = { codex = { sandbox = 'danger-full-access' } } } },
      { name = 'relax_codex_approval', data = { runtime = { codex = { approval_policy = 'on-failure' } } } },
      { name = 'unsafe_codex_approval', data = { runtime = { codex = { approval_policy = 'never' } } } },
      { name = 'relax_agy_sandbox', data = { runtime = { antigravity = { sandbox = false } } } },
      { name = 'unsafe_agy_mode', data = { runtime = { antigravity = { mode = 'accept-edits' } } } },
      { name = 'forbid_auto', data = { auto = { workspaces = { ws_root } } } },
      { name = 'forbid_judge', data = { judge = { enabled = true } } },
      { name = 'forbid_mode', data = { mode = 'auto' } },
      { name = 'forbid_backend', data = { backend = {} } },
      { name = 'forbid_settings_file', data = { settings_file = '/tmp/x.json' } },
      { name = 'forbid_usage_dir', data = { usage = { dir = '/tmp/u' } } },
      { name = 'forbid_session_dir', data = { session = { dir = '/tmp/s' } } },
      { name = 'forbid_unsandboxed_verify', data = { roles = { critic = { allow_unsandboxed_verify = true } } } },
    }
    for _, tc in ipairs(forbidden_cases) do
      write_json(ws_root, 'configs/' .. tc.name .. '.json', tc.data)
      assert.is_false(agent.config_cmd('load configs/' .. tc.name .. '.json'), 'expected rejection for ' .. tc.name)
      assert.is_false(Overlay.is_active(), 'overlay must stay inactive after rejecting ' .. tc.name)
    end

    -- Tightening IS allowed (e.g. codex approval_policy on-request -> untrusted)
    write_json(ws_root, 'configs/tighten.json', {
      runtime = {
        share_ledger = false,
        share_experiments = false,
        strict_readonly_orchestration = true,
        confirm_external_context = true,
        codex = { sandbox = 'read-only', approval_policy = 'untrusted' },
      },
    })
    assert.is_true(agent.config_cmd('load configs/tighten.json'))
    assert.are.equal('untrusted', c.config.runtime.codex.approval_policy)
  end)

  it('T16. Preserves hard token/credit/monthly/step budget caps (rejects raising, zeroing, or nulling; allows tightening)', function()
    local c = setup_agent({
      limits = {
        max_task_tokens = 200000,
        max_task_credits = 5.0,
        max_monthly_credits = 50.0,
        max_steps = 30,
      },
    })
    -- Raising rejected
    write_json(ws_root, 'configs/raise_tok.json', { limits = { max_task_tokens = 500000 } })
    assert.is_false(agent.config_cmd('load configs/raise_tok.json'))
    write_json(ws_root, 'configs/raise_mon.json', { limits = { max_monthly_credits = 100.0 } })
    assert.is_false(agent.config_cmd('load configs/raise_mon.json'))
    -- Zeroing rejected
    write_json(ws_root, 'configs/zero_tok.json', { limits = { max_task_tokens = 0 } })
    assert.is_false(agent.config_cmd('load configs/zero_tok.json'))
    -- Explicit JSON null trying to clear cap rejected
    write_json(ws_root, 'configs/null_tok.json', '{"limits":{"max_task_tokens":null}}')
    assert.is_false(agent.config_cmd('load configs/null_tok.json'))
    assert.are.equal(200000, c.config.limits.max_task_tokens)

    -- Tightening IS allowed
    write_json(ws_root, 'configs/tight_tok.json', { limits = { max_task_tokens = 100000, max_steps = 20 } })
    assert.is_true(agent.config_cmd('load configs/tight_tok.json'))
    assert.are.equal(100000, c.config.limits.max_task_tokens)
    assert.are.equal(20, c.config.limits.max_steps)
  end)

  it('T17. Preserves L4 session overrides over L3 overlay, explains shadow in /config status, and /new default resets session overrides while keeping overlay', function()
    local c = setup_agent()
    -- Explicit session override (L4): `/finalcheck off`
    assert.is_true(c:set_final_check('off'))
    write_json(ws_root, 'configs/loop.json', {
      roles = { final_check = 'critic_loop', critic = { max_rounds = 4 } },
    })
    assert.is_true(agent.config_cmd('load configs/loop.json'))
    -- L4 session override (`off`) still wins over L3 overlay (`critic_loop`)!
    assert.are.equal('off', c:roles().final_check)

    -- `/config status` explicitly explains why effective value differs from overlay
    assert.is_true(agent.config_cmd('status'))
    local st = notices(c, 'Session overrides taking precedence over overlay')[1]
    assert.is_truthy(st)
    assert.is_truthy(st:find('roles.final_check', 1, true))

    -- `/new default` resets L4 session overrides while keeping L3 overlay active!
    assert.is_true(agent.new_session('default'))
    assert.is_true(Overlay.is_active())
    assert.are.equal('critic_loop', agent.controller():roles().final_check)
  end)

  it('T18. Preserves config.options and nested table identity across load, reload, config.reload(), and unload', function()
    local c = setup_agent()
    local config = require('coagent.config')
    local ref_opts = config.options
    local ref_roles = config.options.roles
    local ref_runtime = config.options.runtime
    local ref_limits = config.options.limits

    write_json(ws_root, 'configs/ref.json', {
      roles = { final_check = 'critic_loop' },
      limits = { max_steps = 25 },
    })
    assert.is_true(agent.config_cmd('load configs/ref.json'))
    assert.are.equal(ref_opts, config.options)
    assert.are.equal(ref_roles, config.options.roles)
    assert.are.equal(ref_runtime, config.options.runtime)
    assert.are.equal(ref_limits, config.options.limits)
    assert.are.equal(ref_opts, c.config)

    -- `config.reload()` preserves & re-validates active overlay without breaking references
    config.reload()
    assert.are.equal(ref_opts, config.options)
    assert.are.equal(ref_roles, config.options.roles)
    assert.is_true(Overlay.is_active())
    assert.are.equal('critic_loop', config.options.roles.final_check)

    assert.is_true(agent.config_cmd('unload'))
    assert.are.equal(ref_opts, config.options)
    assert.are.equal(ref_roles, config.options.roles)
    assert.are.equal('off', config.options.roles.final_check)
  end)

  it('T19. Works cleanly for GitHub Copilot-only (native) single/same-model configuration', function()
    local c = setup_agent({ model = 'gpt-5-mini' })
    write_json(ws_root, 'configs/copilot_only.json', {
      runtime = { default = 'native' },
      roles = {
        preset = 'single',
        final_check = 'critic_loop',
        critic_model = 'gpt-5-mini',
        critic = { max_rounds = 3 },
      },
    })
    assert.is_true(agent.config_cmd('load configs/copilot_only.json'))
    assert.are.equal('native', c:runtime_id())
    assert.are.equal('critic_loop', c:roles().final_check)
    assert.are.equal('gpt-5-mini', c:roles().critic_model)
  end)

  it('T20. Applies Antigravity Builder x Codex Critic configuration cleanly (with mock external runtimes)', function()
    local orig_agy_av = Runtime.get('antigravity').available
    local orig_cdx_av = Runtime.get('codex').available
    Runtime.get('antigravity').available = function() return true, { version = '1.6.4' } end
    Runtime.get('codex').available = function() return true, { version = '0.180.0' } end
    local ok_run, err = pcall(function()
      local c = setup_agent()
      write_json(ws_root, 'configs/antigravity_codex.json', {
        roles = {
          preset = 'single',
          builder_runtime = 'antigravity',
          critic_runtime = 'codex',
          critic_model = 'gpt-6.1-sol',
          final_check = 'critic_loop',
          supervisor = false,
          critic = { max_rounds = 5, max_no_progress = 2, final_full_review = true },
        },
        runtime = {
          default = 'antigravity',
          strict_readonly_orchestration = true,
          confirm_external_context = true,
          share_ledger = false,
          share_experiments = false,
          antigravity = { model = 'gemini-helium-low' },
          codex = { sandbox = 'read-only' },
        },
        research = { enabled = false },
        graph = { enabled = false },
        evidence_loop = { enabled = false },
        routing = { mode = 'disabled' },
      })
      assert.is_true(agent.config_cmd('load configs/antigravity_codex.json'))
      local Roles = require('coagent.agent.roles')
      assert.are.equal('antigravity', Roles.runtime_for(c.config, c.session, 'builder'))
      assert.are.equal('codex', Roles.runtime_for(c.config, c.session, 'critic'))
      assert.are.equal('gemini-helium-low', c.config.runtime.antigravity.model)
      assert.are.equal('gpt-6.1-sol', c:roles().critic_model)
      assert.are.equal('critic_loop', c:roles().final_check)
      assert.are.equal('read-only', c.config.runtime.codex.sandbox)
      assert.is_false(c.config.runtime.share_ledger)
      assert.is_false(c.config.runtime.share_experiments)
      assert.is_true(c.config.runtime.strict_readonly_orchestration)
      assert.is_true(c.config.runtime.confirm_external_context)
    end)
    Runtime.get('antigravity').available = orig_agy_av
    Runtime.get('codex').available = orig_cdx_av
    assert.is_true(ok_run, tostring(err))
  end)

  it('T21. Blocks persistent edits (/config set|unset|edit, /update-config) while overlay is active, and restores full backward compatibility after unload + completions work', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/exp_a.json', { roles = { final_check = 'critic_loop' } })

    -- Slash completion offers load/unload/reload/status AND workspace .json files for `/config load `
    local _, subs = Slash.complete('/config l')
    local words = vim.tbl_map(function(x) return x.word end, subs)
    assert.is_true(vim.tbl_contains(words, 'load'))
    local _, files = Slash.complete('/config load configs/')
    local fwords = vim.tbl_map(function(x) return x.word end, files)
    assert.is_true(vim.tbl_contains(fwords, 'configs/exp_a.json'))

    -- While overlay is active: get/path/status work, set/unset/edit/update-config are blocked!
    assert.is_true(agent.config_cmd('load configs/exp_a.json'))
    local ok_get, val = agent.config_cmd('get roles.final_check')
    assert.is_true(ok_get)
    assert.are.equal('critic_loop', val)
    assert.is_true(agent.config_cmd('path'))
    assert.is_false(agent.config_cmd('set limits.max_steps 10'))
    assert.is_false(agent.config_cmd('unset limits.max_steps'))
    assert.is_false(agent.config_cmd('edit'))
    local update_applied = nil
    assert.is_false(agent.update_config('set max steps to 10', function(applied) update_applied = applied end))
    assert.is_false(update_applied)
    assert.are.equal(0, llm_calls)

    -- After unload: normal `/config set` works identically to before
    assert.is_true(agent.config_cmd('unload'))
    assert.is_true(agent.config_cmd('set limits.max_steps 33'))
    assert.are.equal(33, c.config.limits.max_steps)
  end)

  it('R1. Enforces auto.protected_globs on overlay files (read & completion), preserves nested objects on empty JSON {}, resets runtime_sessions on load/reload, and guards DirChanged while busy', function()
    local State = require('coagent.agent.state')
    local config = require('coagent.config')
    local orig_cwd = vim.fn.getcwd()
    local c = setup_agent({
      auto = {
        protected_globs = { '*secret*.json', 'secrets/**' },
      },
      roles = {
        preset = 'lead',
        final_check = 'critic',
        critic = { max_rounds = 4 },
      },
      routing = {
        candidates = { 'gpt-6.2-sol', 'gpt-6-luna' },
      },
    })

    -- 1. Protected JSON files matching auto.protected_globs are rejected AND excluded from completion
    write_json(ws_root, 'my-secret-cfg.json', { model = 'gpt-6.2-sol' })
    write_json(ws_root, 'secrets/exp.json', { model = 'gpt-6.2-sol' })
    write_json(ws_root, 'configs/normal.json', { model = 'gpt-6.2-sol' })

    local ok_sec1, err_sec1 = Overlay.load('my-secret-cfg.json', { workspace_root = ws_root, ctrl = c })
    assert.is_false(ok_sec1)
    assert.is_truthy(tostring(err_sec1):match('protected'))

    local ok_sec2, err_sec2 = Overlay.load('secrets/exp.json', { workspace_root = ws_root, ctrl = c })
    assert.is_false(ok_sec2)
    assert.is_truthy(tostring(err_sec2):match('protected'))

    local completions = Overlay.complete_paths(ws_root, '')
    assert.is_true(vim.tbl_contains(completions, 'configs/normal.json'))
    assert.is_false(vim.tbl_contains(completions, 'my-secret-cfg.json'))
    assert.is_false(vim.tbl_contains(completions, 'secrets/exp.json'))

    -- 2. Empty JSON object `{}` in overlay is a no-op merge (never wipes existing nested defaults),
    --    while empty JSON array `[]` replaces an array wholesale.
    write_json(ws_root, 'configs/empty_obj.json', '{"roles": {}, "routing": {"candidates": []}}')
    local ok_empty = Overlay.load('configs/empty_obj.json', { workspace_root = ws_root, ctrl = c })
    assert.is_true(ok_empty)
    assert.are.equal('lead', config.options.roles.preset)
    assert.are.equal('critic', config.options.roles.final_check)
    assert.are.equal(4, config.options.roles.critic.max_rounds)
    assert.are.same({}, config.options.routing.candidates)

    -- 3. Loading or reloading an overlay clears stale external runtime_sessions handles
    c.session.runtime_sessions = { codex = 'stale-thread-123', antigravity = 'stale-sess-456' }
    assert.is_true(agent.config_cmd('load configs/normal.json'))
    assert.are.same({}, c.session.runtime_sessions)

    c.session.runtime_sessions = { codex = 'stale-thread-789' }
    assert.is_true(agent.config_cmd('reload'))
    assert.are.same({}, c.session.runtime_sessions)

    -- 4. ensure_workspace without force does NOT unload while busy, and window-local :lcd is ignored;
    --    global :cd to another workspace while idle unloads the overlay cleanly.
    local ws2 = mk_ws()
    local ok_dir, dir_err = pcall(function()
      -- Switch to dynamic cwd-based root so DirChanged reflects :cd / :lcd accurately
      config.user_opts.root = nil
      config.options.root = nil
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_root))
      assert.is_true(agent.config_cmd('load configs/normal.json'))

      c.machine.current = State.THINKING
      local unloaded_busy, _, busy_err = Overlay.ensure_workspace(ws2, c)
      assert.is_false(unloaded_busy)
      assert.is_truthy(busy_err)
      assert.is_true(Overlay.is_active())

      -- Global :cd while busy does NOT mutate config mid-flight
      vim.cmd('cd ' .. vim.fn.fnameescape(ws2))
      assert.is_true(Overlay.is_active())
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_root))

      -- Window-local :lcd in a split does not unload the active controller's overlay
      c.machine.current = State.IDLE
      vim.cmd('lcd ' .. vim.fn.fnameescape(ws2))
      assert.is_true(Overlay.is_active())
      vim.cmd('lcd ' .. vim.fn.fnameescape(ws_root))

      -- Global :cd to another workspace while idle unloads the overlay cleanly
      vim.cmd('cd ' .. vim.fn.fnameescape(ws2))
      assert.is_false(Overlay.is_active())
    end)
    vim.cmd('cd ' .. vim.fn.fnameescape(orig_cwd))
    assert.is_true(ok_dir, tostring(dir_err))
  end)

  it('R2-01. Refuses overlay load/reload/unload when real pending_approval, _approval_queue, director_pending, or plan approval exists', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/a.json', { research = { enabled = true } })

    c.pending_approval = { item = { id = 'real-ap-1' } }
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c.pending_approval = nil

    c._approval_queue = { { item = { id = 'real-q-1' } } }
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c._approval_queue = {}

    c:_set_director_pending({ prompt = 'test', spec = { action = 'enhance' } })
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c:_set_director_pending(nil)

    c.session.plan = { phase = 'ready', text = 'Plan body' }
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c.session.plan = nil

    assert.is_true(Overlay.check_idle(c))
    assert.is_true(agent.config_cmd('load configs/a.json'))
  end)

  it('R2-02. Refuses overlay mutation when real GraphEngine is running, waiting_approval, or pending_approval', function()
    local c = setup_agent()
    write_json(ws_root, 'configs/g.json', { graph = { enabled = true } })

    for _, gstate in ipairs({ 'running', 'waiting_approval', 'pending_approval' }) do
      c.session.graph_state = { id = 'g-1', state = gstate, nodes = {} }
      assert.is_true(c.graph_engine:active(), 'expected GraphEngine:active() == true for state ' .. gstate)
      assert.is_false(Overlay.check_idle(c), 'expected Overlay.check_idle() == false for Graph state ' .. gstate)
      assert.is_false(agent.config_cmd('load configs/g.json'))
    end

    c.session.graph_state = { id = 'g-1', state = 'completed', nodes = {} }
    assert.is_false(c.graph_engine:active())
    assert.is_true(Overlay.check_idle(c))
    assert.is_true(agent.config_cmd('load configs/g.json'))
  end)

  it('R2-03. Refuses overlay mutation when auxiliary runtime requests, autonomous /loop, or PAUSED task are active', function()
    local State = require('coagent.agent.state')
    local c = setup_agent()
    write_json(ws_root, 'configs/a.json', { research = { enabled = true } })

    -- Auxiliary runtime request in flight (`_aux_cancels`)
    c._aux_cancels = { aux_1 = function() end }
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c._aux_cancels = {}

    -- Autonomous /loop active (`ctrl.loop:active()`)
    local orig_active = c.loop.active
    c.loop.active = function() return true end
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c.loop.active = orig_active

    -- Resumable PAUSED task
    c.machine.current = State.PAUSED
    assert.is_false(Overlay.check_idle(c))
    assert.is_false(agent.config_cmd('load configs/a.json'))
    c.machine.current = State.IDLE

    assert.is_true(Overlay.check_idle(c))
    assert.is_true(agent.config_cmd('load configs/a.json'))
  end)

  it('R2-04. Forbids changing limits.budget_counts and relaxing limits.on_limit from pause to review', function()
    local c = setup_agent({
      limits = {
        budget_counts = 'total',
        on_limit = 'pause',
        max_task_tokens = 200000,
      },
    })

    write_json(ws_root, 'configs/bad_bc.json', {
      limits = { budget_counts = 'billed_equivalent' },
    })
    assert.is_false(agent.config_cmd('load configs/bad_bc.json'))
    assert.are.equal('total', c.config.limits.budget_counts)

    write_json(ws_root, 'configs/bad_on_limit.json', {
      limits = { on_limit = 'review' },
    })
    assert.is_false(agent.config_cmd('load configs/bad_on_limit.json'))
    assert.are.equal('pause', c.config.limits.on_limit)

    -- Keeping/tightening on_limit = 'pause' with tighter token cap succeeds
    write_json(ws_root, 'configs/ok_strict.json', {
      limits = { on_limit = 'pause', max_task_tokens = 100000 },
    })
    assert.is_true(agent.config_cmd('load configs/ok_strict.json'))
    assert.are.equal(100000, c.config.limits.max_task_tokens)
    assert.are.equal('total', c.config.limits.budget_counts)
  end)

  it('R2-05. Enforces zero-means-forbid semantics for max_extensions, eval_budget, and supervisor limits', function()
    local c = setup_agent({
      limits = { max_extensions = 0, max_request_retries = 0 },
      roles = { supervisor_opts = { max_extensions = 0, max_judge_overrides = 0 } },
      routing = {
        eval_budget = {
          max_share = 0,
          max_calls_per_session = 0,
          max_tokens_per_session = 0,
          max_credits_per_session = 0,
          max_branches_per_task = 0,
        },
      },
    })

    -- Raising any 0 (= forbidden) cap to >0 MUST be rejected
    local relaxations = {
      { limits = { max_extensions = 1 } },
      { limits = { max_request_retries = 2 } },
      { roles = { supervisor_opts = { max_extensions = 1 } } },
      { roles = { supervisor_opts = { max_judge_overrides = 1 } } },
      { routing = { eval_budget = { max_share = 0.05 } } },
      { routing = { eval_budget = { max_calls_per_session = 1 } } },
      { routing = { eval_budget = { max_tokens_per_session = 1000 } } },
      { routing = { eval_budget = { max_credits_per_session = 1 } } },
      { routing = { eval_budget = { max_branches_per_task = 1 } } },
    }
    for i, body in ipairs(relaxations) do
      write_json(ws_root, 'configs/relax_' .. i .. '.json', body)
      assert.is_false(agent.config_cmd('load configs/relax_' .. i .. '.json'), 'expected rejection for relaxation #' .. i)
    end
    assert.is_false(Overlay.is_active())

    -- Conversely, tightening a positive cap down to 0 (= forbid) MUST be allowed
    local c2 = setup_agent({
      limits = { max_extensions = 3 },
      routing = { eval_budget = { max_share = 0.15, max_calls_per_session = 6, max_branches_per_task = 2 } },
    })
    write_json(ws_root, 'configs/tighten_zero.json', {
      limits = { max_extensions = 0 },
      routing = { eval_budget = { max_share = 0, max_calls_per_session = 0, max_branches_per_task = 0 } },
    })
    assert.is_true(agent.config_cmd('load configs/tighten_zero.json'))
    assert.are.equal(0, c2.config.limits.max_extensions)
    assert.are.equal(0, c2.config.routing.eval_budget.max_share)
    assert.are.equal(0, c2.config.routing.eval_budget.max_calls_per_session)
  end)

  it('R2-06. Preserves active restrictions and fails cleanly when L2 settings_file is corrupted or unreadable', function()
    local c = setup_agent({
      limits = { max_task_tokens = 500000 },
    })
    -- Write valid L2 restriction: tighten max_task_tokens to 100000
    assert.is_true(agent.config_cmd('set limits.max_task_tokens 100000'))
    assert.are.equal(100000, c.config.limits.max_task_tokens)

    -- Load a valid overlay tightening further to 80000
    write_json(ws_root, 'configs/tight.json', { limits = { max_task_tokens = 80000 } })
    assert.is_true(agent.config_cmd('load configs/tight.json'))
    assert.are.equal(80000, c.config.limits.max_task_tokens)

    -- Corrupt L2 settings_file on disk
    util.write_file(settings_file, '{ corrupted json !!!\n')

    -- Attempting load of an overlay that would violate L2 (300000 > L2's 100000) MUST fail instead of dropping L2!
    write_json(ws_root, 'configs/wide.json', { limits = { max_task_tokens = 300000 } })
    assert.is_false(agent.config_cmd('load configs/wide.json'))
    assert.are.equal(80000, c.config.limits.max_task_tokens)

    -- Attempting unload while L2 is corrupted MUST fail cleanly and keep current safe config
    assert.is_false(agent.config_cmd('unload'))
    assert.is_true(Overlay.is_active())
    assert.are.equal(80000, c.config.limits.max_task_tokens)

    -- config.reload() while L2 is corrupted MUST keep previous live options intact
    local _, rerr = require('coagent.config').reload()
    assert.is_truthy(rerr)
    assert.are.equal(80000, c.config.limits.max_task_tokens)

    -- Repair L2 -> unload restores exact L2 (100000)
    util.write_file(settings_file, '{"limits":{"max_task_tokens":100000}}\n')
    assert.is_true(agent.config_cmd('unload'))
    assert.is_false(Overlay.is_active())
    assert.are.equal(100000, c.config.limits.max_task_tokens)
  end)

  it('R2-07. Strictly distinguishes empty JSON Object {} from empty JSON Array []', function()
    local c = setup_agent({
      roles = { preset = 'lead', final_check = 'critic' },
      routing = { candidates = { 'm1', 'm2' } },
    })

    -- Root `[]` rejected
    write_json(ws_root, 'configs/root_arr.json', '[]')
    assert.is_false(agent.config_cmd('load configs/root_arr.json'))

    -- Object field given empty JSON array `[]` MUST be rejected
    write_json(ws_root, 'configs/roles_arr.json', '{"roles": []}')
    assert.is_false(agent.config_cmd('load configs/roles_arr.json'))

    -- Array field given empty JSON object `{}` MUST be rejected
    write_json(ws_root, 'configs/cands_obj.json', '{"routing": {"candidates": {}}}')
    assert.is_false(agent.config_cmd('load configs/cands_obj.json'))

    -- Valid empty object `{}` on object field (no-op) + valid empty array `[]` on array field (replaces)
    write_json(ws_root, 'configs/valid_mixed.json', '{"roles": {}, "routing": {"candidates": []}}')
    assert.is_true(agent.config_cmd('load configs/valid_mixed.json'))
    assert.are.equal('lead', c.config.roles.preset)
    assert.are.equal('critic', c.config.roles.final_check)
    assert.are.same({}, c.config.routing.candidates)
  end)

  it('R2-08. Enforces non-weakening on routing.allowed_models including rejecting empty []', function()
    local c = setup_agent({
      routing = {
        allowed_models = { 'gpt-6.2-sol', 'gpt-6-luna' },
      },
    })

    -- Empty array `[]` (which ModelRouter treats as unrestricted!) MUST be rejected
    write_json(ws_root, 'configs/allow_empty.json', '{"routing": {"allowed_models": []}}')
    assert.is_false(agent.config_cmd('load configs/allow_empty.json'))

    -- `null` MUST be rejected
    write_json(ws_root, 'configs/allow_null.json', '{"routing": {"allowed_models": null}}')
    assert.is_false(agent.config_cmd('load configs/allow_null.json'))

    -- Adding model outside base allowlist MUST be rejected
    write_json(ws_root, 'configs/allow_extra.json', '{"routing": {"allowed_models": ["gpt-6.2-sol", "gpt-6.3-astra"]}}')
    assert.is_false(agent.config_cmd('load configs/allow_extra.json'))

    -- Narrowing to a strict non-empty subset MUST succeed
    write_json(ws_root, 'configs/allow_sub.json', '{"routing": {"allowed_models": ["gpt-6-luna"]}}')
    assert.is_true(agent.config_cmd('load configs/allow_sub.json'))
    assert.are.same({ 'gpt-6-luna' }, c.config.routing.allowed_models)
  end)

  it('R2-09. Unloads overlay BEFORE constructing new Controller on cross-workspace saved session load (preventing builtin skill contamination)', function()
    local ws_a = mk_ws({ ['a.txt'] = 'A\n' })
    local ws_b = mk_ws({ ['b.txt'] = 'B\n' })
    local sdir = vim.fn.tempname() .. '-sessions'
    track(sdir)
    vim.fn.mkdir(sdir, 'p')

    -- Create and save a session for workspace B (without research mode)
    local cb = setup_agent({
      root = ws_b,
      session = { persist = true, dir = sdir },
      research = { enabled = false },
    })
    table.insert(cb.session.messages, { role = 'user', content = 'hello from B' })
    cb:save(true)
    local b_path = agent.store():project_dir(ws_b) .. '/' .. cb.session.id .. '.json'
    assert.is_truthy(vim.uv.fs_stat(b_path))

    -- Now switch to workspace A and load an overlay enabling Research Mode (builtin research skills)
    local ca = setup_agent({
      root = ws_a,
      session = { persist = true, dir = sdir },
      research = { enabled = false },
    })
    write_json(ws_a, 'configs/res_on.json', { research = { enabled = true, builtin_skills = true } })
    assert.is_true(agent.config_cmd('load configs/res_on.json'))
    assert.is_true(Overlay.is_active())
    assert.is_true(#ca.skills.builtin_paths > 0)

    -- Same-workspace `/new default` keeps overlay AND keeps research builtin skills
    assert.is_true(agent.new_session('default'))
    assert.is_true(Overlay.is_active())
    assert.is_true(#agent.controller().skills.builtin_paths > 0)

    -- Load saved session from workspace B -> overlay MUST unload BEFORE building Controller B,
    -- so Controller B is initialized with ZERO research builtin skills!
    agent.load_session(cb.session.id, { path = b_path })
    local c_loaded = agent.controller()
    assert.are.equal(ws_b, c_loaded.ws.root)
    assert.is_false(Overlay.is_active())
    assert.is_false(c_loaded.config.research.enabled)
    assert.are.same({}, c_loaded.skills.builtin_paths)
  end)

  it('R2-10. Blocks delayed /update-config Apply callback and Settings.commit() when overlay is loaded mid-flight', function()
    local Settings = require('coagent.agent.settings')
    local c = setup_agent()
    write_json(ws_root, 'configs/exp.json', { research = { enabled = true } })

    -- Stub Settings.propose to capture callback, and vim.ui.select to delay user Apply choice
    local orig_propose = Settings.propose
    local orig_select = vim.ui.select
    local select_cb = nil
    local applied_result = nil

    Settings.propose = function(_, _, cb)
      cb({ { path = 'limits.max_steps', old = 50, value = 25 } }, { explanation = 'lower steps' })
    end
    vim.ui.select = function(_, _, cb)
      select_cb = cb
    end

    local ok_test, test_err = pcall(function()
      -- Start /update-config while NO overlay is active -> reaches vim.ui.select prompt
      assert.is_true(agent.update_config('lower steps', function(applied)
        applied_result = applied
      end))
      assert.is_function(select_cb)

      -- User loads an overlay BEFORE clicking Apply on the pending /update-config prompt
      assert.is_true(agent.config_cmd('load configs/exp.json'))
      assert.is_true(Overlay.is_active())

      -- Direct Settings.commit() MUST ALSO fail while overlay is active
      local ok_direct, derr = Settings.commit({ { path = 'limits.max_steps', old = 50, value = 25 } })
      assert.is_false(ok_direct)
      assert.is_truthy(tostring(derr):match('overlay'))

      -- Even if user unloads and clicks Apply on the STALE prompt (generation changed), it MUST be rejected!
      assert.is_true(agent.config_cmd('unload'))
      select_cb('Apply')
      assert.is_false(applied_result)
      assert.are.equal(50, c.config.limits.max_steps)
      assert.is_nil(vim.uv.fs_stat(settings_file))
    end)

    Settings.propose = orig_propose
    vim.ui.select = orig_select
    assert.is_true(ok_test, tostring(test_err))
  end)

  it('R2-11. Re-synchronizes Research Mode and Consolidation builtin skills on overlay load, replacement, and unload without overwriting session overrides', function()
    local c = setup_agent({
      research = { enabled = false, builtin_skills = true },
      consolidation = { builtin_skills = false },
    })
    assert.are.same({}, c.skills.builtin_paths)

    local research_events = {}
    c.events:on('research', function(eff)
      table.insert(research_events, eff.enabled)
    end)

    -- Load overlay enabling Research Mode -> builtin research skills immediately available
    write_json(ws_root, 'configs/res.json', {
      research = { enabled = true, builtin_skills = true },
      consolidation = { builtin_skills = true },
    })
    assert.is_true(agent.config_cmd('load configs/res.json'))
    assert.is_true(#c.skills.builtin_paths >= 1)
    assert.is_true(research_events[#research_events] == true)

    -- Unload overlay -> builtin skills immediately removed
    assert.is_true(agent.config_cmd('unload'))
    assert.are.same({}, c.skills.builtin_paths)
    assert.is_true(research_events[#research_events] == false)

    -- L4 session override (`research.enabled = true`) is NOT overwritten by unloading an overlay
    c:set_research({ enabled = true })
    assert.is_true(#c.skills.builtin_paths >= 1)
    write_json(ws_root, 'configs/res_off.json', { research = { enabled = false } })
    assert.is_true(agent.config_cmd('load configs/res_off.json'))
    assert.is_true(c.session.research.enabled)
    assert.is_true(#c.skills.builtin_paths >= 1)
  end)

  it('R2-12. Reports keys restored to base when replacing Overlay A with Overlay B, and exposes full 64-char SHA-256 and non-conflated external models in /config status', function()
    local c = setup_agent({
      model = 'gpt-4.1',
      research = { enabled = false },
      roles = { final_check = 'off' },
      runtime = {
        allowed_runtimes = { 'native', 'antigravity', 'codex' },
      },
    })
    write_json(ws_root, 'configs/ov_a.json', {
      research = { enabled = true },
      roles = { final_check = 'critic_loop' },
    })
    write_json(ws_root, 'configs/ov_b.json', {
      roles = { final_check = 'critic' },
    })

    assert.is_true(agent.config_cmd('load configs/ov_a.json'))
    local ok_b, res_b = agent.config_cmd('load configs/ov_b.json')
    assert.is_true(ok_b)

    -- Both the newly applied change (`roles.final_check`) AND the restored key (`research.enabled: true -> false`)
    -- MUST appear in the reported diff!
    local paths = {}
    for _, ch in ipairs(res_b.changes or {}) do
      paths[ch.path] = ch
    end
    assert.is_truthy(paths['roles.final_check'])
    assert.are.equal('critic_loop', paths['roles.final_check'].old)
    assert.are.equal('critic', paths['roles.final_check'].value)
    assert.is_truthy(paths['research.enabled'])
    assert.is_true(paths['research.enabled'].old)
    assert.is_false(paths['research.enabled'].value)

    -- External runtime without runtime.antigravity.model MUST show `(runtime default)`, NOT native `gpt-4.1`,
    -- and `/config status` MUST include full 64-hex SHA-256.
    local orig_agy_av = Runtime.get('antigravity').available
    local orig_cdx_av = Runtime.get('codex').available
    Runtime.get('antigravity').available = function() return true, { version = '1.6.4' } end
    Runtime.get('codex').available = function() return true, { version = '0.180.0' } end
    local ok_st, st_err = pcall(function()
      write_json(ws_root, 'configs/ext_default.json', {
        runtime = { default = 'antigravity' },
        roles = { builder_runtime = 'antigravity', critic_runtime = 'codex', final_check = 'critic_loop' },
      })
      local ok_e, res_e = agent.config_cmd('load configs/ext_default.json')
      assert.is_true(ok_e)
      local st = Overlay.format_status(c)
      assert.is_truthy(st:find(res_e.overlay.sha256, 1, true))
      assert.is_truthy(st:find('Builder Model: (runtime default)', 1, true))
      assert.is_nil(st:find('Builder Model: gpt-4.1', 1, true))
    end)
    Runtime.get('antigravity').available = orig_agy_av
    Runtime.get('codex').available = orig_cdx_av
    assert.is_true(ok_st, tostring(st_err))
  end)

  it('R2-13. Executes real Mock Builder (Antigravity) + Mock Critic (Codex) critic_loop end-to-end after loading Overlay with ZERO Copilot calls', function()
    -- Initialize a real git repo workspace so Critic diff observation runs end-to-end
    local git_ws = h.workspace({ ['app.lua'] = 'return { v = 0 }\n' })
    track(git_ws)
    git_ws = vim.uv.fs_realpath(git_ws) or git_ws
    vim.system({ 'git', 'init' }, { cwd = git_ws }):wait()
    vim.system({ 'git', 'config', 'user.email', 'test@example.com' }, { cwd = git_ws }):wait()
    vim.system({ 'git', 'config', 'user.name', 'Test' }, { cwd = git_ws }):wait()
    vim.system({ 'git', 'add', '.' }, { cwd = git_ws }):wait()
    vim.system({ 'git', 'commit', '-m', 'init' }, { cwd = git_ws }):wait()

    local orig_agy = Runtime.get('antigravity')
    local orig_codex = Runtime.get('codex')
    local builder_starts = {}
    local critic_starts = {}

    Runtime.register({
      id = 'antigravity',
      label = 'Mock Antigravity (R2-13)',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.6.4' } end,
      start = function(task, _, cbs)
        table.insert(builder_starts, { model = task.model, cwd = task.cwd, readonly = task.readonly })
        local n = #builder_starts
        util.write_file(task.cwd .. '/app.lua', n == 1 and 'return { v = 1 }\n' or 'return { v = 2 }\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = task.model or 'agy-default',
            text = 'Builder updated app.lua (pass ' .. n .. ')',
            usage = { input_tokens = 40, output_tokens = 20, total_tokens = 60 },
          })
        end)
        return { id = 'antigravity', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'codex',
      label = 'Mock Codex (R2-13)',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '0.180.0' } end,
      start = function(task, _, cbs)
        table.insert(critic_starts, { model = task.model, cwd = task.cwd, readonly = task.readonly })
        local n = #critic_starts
        local reply = n == 1
          and '{"verdict":"REPAIR","summary":"v must be 2","findings":[{"severity":"P1","category":"bug","path":"app.lua","line":1,"description":"expected v = 2"}]}'
          or '{"verdict":"ACCEPT","summary":"v = 2 verified","resolved_ids":["F001"],"findings":[]}'
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = task.model or 'codex-default',
            text = reply,
            usage = { input_tokens = 50, output_tokens = 25, total_tokens = 75 },
          })
        end)
        return { id = 'codex', ok = true, cancel = function() end }
      end,
    })

    local ok_e2e, e2e_err = pcall(function()
      local c = setup_agent({
        root = git_ws,
        runtime = {
          default = 'native',
          confirm_external_context = false,
          allowed_runtimes = { 'native', 'antigravity', 'codex' },
        },
        roles = {
          final_check = 'off',
        },
      })

      write_json(git_ws, 'configs/e2e_agy_codex.json', {
        runtime = {
          default = 'antigravity',
          antigravity = { model = 'agy-exp-model' },
          codex = { model = 'codex-exp-model' },
        },
        roles = {
          builder_runtime = 'antigravity',
          critic_runtime = 'codex',
          critic_model = 'codex-critic-override',
          final_check = 'critic_loop',
          critic = {
            max_rounds = 4,
            independent_verification = false,
            final_full_review = true,
          },
        },
      })
      assert.is_true(agent.config_cmd('load configs/e2e_agy_codex.json'))
      assert.are.equal(0, llm_calls)

      c:submit('Update app.lua so v = 2')
      local done = vim.wait(8000, function()
        return not c:busy() and c:state() == 'COMPLETED'
      end, 20)
      assert.is_true(done, 'expected task to complete; state=' .. tostring(c:state()))

      -- ZERO Copilot backend calls; Builder ran on Antigravity (2 passes), Critic ran on Codex (2 passes: REPAIR -> ACCEPT)
      assert.are.equal(0, llm_calls)
      assert.are.equal(2, #builder_starts)
      assert.are.equal('agy-exp-model', builder_starts[1].model)
      assert.is_true(#critic_starts >= 2)
      assert.are.equal('codex-critic-override', critic_starts[1].model)
      assert.are.equal('return { v = 2 }\n', util.read_file(git_ws .. '/app.lua'))
      assert.is_truthy(c.task and c.task.review_state and c.task.review_state.status == 'accepted')
    end)

    if orig_agy then Runtime.register(orig_agy) end
    if orig_codex then Runtime.register(orig_codex) end
    assert.is_true(ok_e2e, tostring(e2e_err))
  end)

  it('R3-01. Aborts workspace switch cleanly and keeps original Controller, config, and Overlay when L2 settings_file is corrupted', function()
    local ws_a = mk_ws({ ['a.txt'] = 'A\n' })
    local ws_b = mk_ws({ ['b.txt'] = 'B\n' })
    local sdir = vim.fn.tempname() .. '-sessions-r301'
    track(sdir)
    vim.fn.mkdir(sdir, 'p')

    -- Prepare saved session for workspace B
    local cb = setup_agent({
      root = ws_b,
      session = { persist = true, dir = sdir },
      limits = { max_task_tokens = 400000 },
    })
    table.insert(cb.session.messages, { role = 'user', content = 'session B' })
    cb:save(true)
    local b_path = agent.store():project_dir(ws_b) .. '/' .. cb.session.id .. '.json'

    -- Active workspace A with L2 restriction + L3 Overlay
    local ca = setup_agent({
      root = ws_a,
      session = { persist = true, dir = sdir },
      limits = { max_task_tokens = 400000 },
    })
    assert.is_true(agent.config_cmd('set limits.max_task_tokens 150000'))
    write_json(ws_a, 'configs/ov_a.json', {
      research = { enabled = true },
      limits = { max_task_tokens = 100000 },
    })
    assert.is_true(agent.config_cmd('load configs/ov_a.json'))
    assert.is_true(Overlay.is_active())
    assert.are.equal(100000, ca.config.limits.max_task_tokens)

    -- Corrupt L2 settings_file so Overlay cannot be safely unloaded
    util.write_file(settings_file, '{ corrupted-l2 !!!\n')

    -- Attempting to switch to workspace B via load_session MUST be refused;
    -- original Controller A, config, and Overlay stay intact (zero leakage into B).
    local ok_sw = agent.load_session(cb.session.id, { path = b_path })
    assert.is_false(ok_sw)
    assert.are.equal(ca, agent.controller())
    assert.are.equal(ws_a, agent.controller().ws.root)
    assert.is_true(Overlay.is_active())
    assert.are.equal(100000, ca.config.limits.max_task_tokens)
    assert.is_true(ca.config.research.enabled)
  end)

  it('R3-02. Preserves restrictions and refuses L2 rebuild on fs_stat non-ENOENT I/O error or 0-byte truncated settings_file', function()
    local config = require('coagent.config')
    local c = setup_agent({
      limits = { max_task_tokens = 500000 },
    })
    assert.is_true(agent.config_cmd('set limits.max_task_tokens 120000'))
    write_json(ws_root, 'configs/tight.json', { limits = { max_task_tokens = 90000 } })
    assert.is_true(agent.config_cmd('load configs/tight.json'))
    assert.are.equal(90000, c.config.limits.max_task_tokens)

    -- Inject EACCES error from vim.uv.fs_stat on settings_file
    local orig_stat = vim.uv.fs_stat
    vim.uv.fs_stat = function(p, ...)
      if p == settings_file then
        return nil, 'EACCES: permission denied', 'EACCES'
      end
      return orig_stat(p, ...)
    end
    local ok_stat, stat_err = pcall(function()
      -- Must NOT silently treat EACCES as "no L2 settings"!
      write_json(ws_root, 'configs/wider.json', { limits = { max_task_tokens = 300000 } })
      assert.is_false(agent.config_cmd('load configs/wider.json'))
      assert.is_false(agent.config_cmd('unload'))
      local _, rerr = config.reload()
      assert.is_truthy(rerr)
      assert.is_true(Overlay.is_active())
      assert.are.equal(90000, c.config.limits.max_task_tokens)
    end)
    vim.uv.fs_stat = orig_stat
    assert.is_true(ok_stat, tostring(stat_err))

    -- 0-byte truncated existing settings_file must also fail cleanly instead of dropping L2
    util.write_file(settings_file, '')
    assert.is_false(agent.config_cmd('unload'))
    local _, empty_err = config.reload()
    assert.is_truthy(empty_err)
    assert.are.equal(90000, c.config.limits.max_task_tokens)
  end)

  it('R3-03. Blocks writing to disk from an already-open /config edit buffer via BufWritePre while Overlay is active', function()
    local c = setup_agent()
    assert.is_true(agent.config_cmd('set limits.max_steps 40'))
    local disk_before = util.read_file(settings_file)
    assert.is_truthy(disk_before)

    -- Open `/config edit` BEFORE loading any overlay
    local ok_edit, buf = agent.config_cmd('edit')
    assert.is_true(ok_edit)
    assert.is_number(buf)

    -- Now load an overlay while the settings edit buffer stays open
    write_json(ws_root, 'configs/exp.json', { research = { enabled = true } })
    assert.is_true(agent.config_cmd('load configs/exp.json'))
    assert.is_true(Overlay.is_active())

    -- Modify the open edit buffer and attempt `:write` and `:write!`
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '{"limits": {"max_steps": 999}}' })
    local ok_w1 = pcall(vim.cmd, 'write')
    assert.is_false(ok_w1)
    local ok_w2 = pcall(vim.cmd, 'write!')
    assert.is_false(ok_w2)

    -- Disk contents MUST remain byte-for-byte identical!
    assert.are.equal(disk_before, util.read_file(settings_file))
    assert.are.equal(40, c.config.limits.max_steps)

    -- Cleanup buffer
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  it('R3-04. Forbids changing runtime.antigravity.transport from a project overlay (L1/L2-only security boundary)', function()
    local c = setup_agent({
      runtime = {
        antigravity = { transport = 'stream-json', sandbox = true },
      },
    })
    for _, tr in ipairs({ 'acp', 'auto', 'stream-json' }) do
      write_json(ws_root, 'configs/tr_' .. tr .. '.json', {
        runtime = { antigravity = { transport = tr } },
      })
      local ok, err = Overlay.load('configs/tr_' .. tr .. '.json', { workspace_root = ws_root, ctrl = c })
      assert.is_false(ok)
      assert.is_truthy(tostring(err):match('transport'))
    end
    assert.is_false(Overlay.is_active())
    assert.are.equal('stream-json', c.config.runtime.antigravity.transport)
  end)

  it('R3-05. Synchronizes derived Controller state (builtin skills, model_cache, runtime_sessions) when config.reload() reloads or unloads an Overlay', function()
    local config = require('coagent.config')
    local c = setup_agent({
      research = { enabled = false, builtin_skills = true },
      limits = { max_task_tokens = 500000 },
    })

    write_json(ws_root, 'configs/res_tok.json', {
      research = { enabled = true, builtin_skills = true },
      limits = { max_task_tokens = 200000 },
    })
    assert.is_true(agent.config_cmd('load configs/res_tok.json'))
    assert.is_true(#c.skills.builtin_paths > 0)

    -- Populate stale caches/session handles
    c.model_cache = { ['gpt-4.1'] = { stale = true } }
    c.session.runtime_sessions = { antigravity = 'stale-agy-1' }

    -- Tighten L2 settings_file on disk so active overlay (200000 > L2's 100000) becomes invalid on config.reload()
    util.write_file(settings_file, '{"limits":{"max_task_tokens":100000}}\n')
    local _, rerr = config.reload()
    assert.is_nil(rerr)

    -- Overlay was safely unloaded AND derived Controller state was synchronized!
    assert.is_false(Overlay.is_active())
    assert.are.equal(100000, c.config.limits.max_task_tokens)
    assert.is_false(c.config.research.enabled)
    assert.are.same({}, c.skills.builtin_paths)
    assert.are.same({}, c.model_cache)
    assert.are.same({}, c.session.runtime_sessions)
  end)

  it('R3-06. Blocks config.reload(), Settings.commit(), workspace load_session, and DirChanged while Task Graph or Research Loop is active', function()
    local config = require('coagent.config')
    local Settings = require('coagent.agent.settings')
    local ws_a = mk_ws({ ['a.txt'] = 'A\n' })
    local ws_b = mk_ws({ ['b.txt'] = 'B\n' })
    local sdir = vim.fn.tempname() .. '-sessions-r306'
    track(sdir)
    vim.fn.mkdir(sdir, 'p')

    local cb = setup_agent({ root = ws_b, session = { persist = true, dir = sdir } })
    table.insert(cb.session.messages, { role = 'user', content = 'B' })
    cb:save(true)
    local b_path = agent.store():project_dir(ws_b) .. '/' .. cb.session.id .. '.json'

    local ca = setup_agent({
      root = ws_a,
      session = { persist = true, dir = sdir },
      limits = { max_steps = 45 },
    })
    write_json(ws_a, 'configs/ov.json', { limits = { max_steps = 30 } })
    assert.is_true(agent.config_cmd('load configs/ov.json'))
    assert.are.equal(30, ca.config.limits.max_steps)

    -- 1. Active Task Graph (waiting_approval): config.reload(), load_session(), AND real DirChanged all preserve config
    local orig_cwd = vim.fn.getcwd()
    local ok_r306, r306_err = pcall(function()
      config.user_opts.root = nil
      config.options.root = nil
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_a))

      ca.session.graph_state = { id = 'g-active', state = 'waiting_approval', nodes = {} }
      local _, rel_err1 = config.reload()
      assert.is_truthy(rel_err1)
      assert.are.equal(30, ca.config.limits.max_steps)
      assert.is_true(Overlay.is_active())

      local ok_sw1 = agent.load_session(cb.session.id, { path = b_path })
      assert.is_false(ok_sw1)
      assert.are.equal(ca, agent.controller())
      assert.is_true(Overlay.is_active())

      -- Real DirChanged event (:cd to ws_b) while Task Graph is active MUST keep overlay active
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_b))
      assert.is_true(Overlay.is_active())
      assert.are.equal(30, ca.config.limits.max_steps)
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_a))

      ca.session.graph_state = nil

      -- 2. Active Research Loop: config.reload(), load_session(), Settings.commit(), AND real DirChanged all preserve config
      local orig_rl_active = ca.research_loop.active
      ca.research_loop.active = function() return true end

      local _, rel_err2 = config.reload()
      assert.is_truthy(rel_err2)
      assert.is_true(Overlay.is_active())
      assert.are.equal(30, ca.config.limits.max_steps)

      local ok_sw2 = agent.load_session(cb.session.id, { path = b_path })
      assert.is_false(ok_sw2)
      assert.are.equal(ca, agent.controller())

      -- Real DirChanged event (:cd to ws_b) while Research Loop is active MUST keep overlay active
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_b))
      assert.is_true(Overlay.is_active())
      assert.are.equal(30, ca.config.limits.max_steps)
      vim.cmd('cd ' .. vim.fn.fnameescape(ws_a))

      -- Unload overlay only after stopping Research Loop, then check Settings.commit() while Research Loop is active
      ca.research_loop.active = orig_rl_active
      assert.is_true(agent.config_cmd('unload'))
      ca.research_loop.active = function() return true end
      local ok_cm, cm_err = Settings.commit({ { path = 'limits.max_steps', old = 45, value = 20 } })
      assert.is_false(ok_cm)
      assert.is_truthy(cm_err)
      assert.are.equal(45, ca.config.limits.max_steps)
      ca.research_loop.active = orig_rl_active
    end)
    vim.cmd('cd ' .. vim.fn.fnameescape(orig_cwd))
    assert.is_true(ok_r306, tostring(r306_err))
  end)

  it('R4-01. Re-synchronizes effective Permissions mode and Workspace protected/writable globs after persistent setting changes', function()
    local c = setup_agent({
      mode = 'supervised',
      auto = { protected_globs = { '.env' }, writable_globs = {} },
    })
    assert.are.equal('supervised', c.permissions.mode)
    assert.is_false(c:effective_readonly())
    assert.is_falsy(c.ws:check('custom_secret.txt').protected)

    -- Persistent `/config set mode readonly` immediately updates Permissions & effective_readonly()
    assert.is_true(agent.config_cmd('set mode readonly'))
    assert.are.equal('readonly', c.config.mode)
    assert.are.equal('readonly', c.permissions.mode)
    assert.is_true(c:effective_readonly())

    -- Persistent `/config set auto.protected_globs` immediately updates Workspace globs
    assert.is_true(agent.config_cmd('set auto.protected_globs ["custom_secret.txt"]'))
    assert.is_truthy(c.ws:check('custom_secret.txt').protected)

    -- Unsetting mode restores supervised immediately
    assert.is_true(agent.config_cmd('unset mode'))
    assert.are.equal('supervised', c.permissions.mode)
    assert.is_false(c:effective_readonly())
  end)

  it('R4-02. Preserves explicit L4 session mode override (`session.mode_explicit = true`) across persistent config changes and reloads', function()
    local c = setup_agent({ mode = 'supervised' })

    -- Simulate explicit user `:CoagentMode readonly` (L4 session override)
    assert.is_true(c.permissions:set_mode('readonly', true))
    c.session.mode = 'readonly'
    c.session.mode_explicit = true
    assert.is_true(c:effective_readonly())

    -- Changing persistent L2 `mode` to `supervised` MUST NOT overwrite explicit L4 `readonly`
    assert.is_true(agent.config_cmd('set mode supervised'))
    assert.are.equal('readonly', c.permissions.mode)
    assert.are.equal('readonly', c.session.mode)
    assert.is_true(c:effective_readonly())

    -- Loading & unloading an overlay also preserves explicit L4 session mode
    write_json(ws_root, 'configs/res.json', { research = { enabled = true } })
    assert.is_true(agent.config_cmd('load configs/res.json'))
    assert.are.equal('readonly', c.permissions.mode)
    assert.is_true(agent.config_cmd('unload'))
    assert.are.equal('readonly', c.permissions.mode)
    assert.is_true(c:effective_readonly())
  end)

  it('R4-03. Guarantees Settings.commit() atomicity: disk and in-memory state never diverge on failure or post-write stat faults', function()
    local Settings = require('coagent.agent.settings')
    local c = setup_agent({ limits = { max_steps = 50 } })
    assert.is_true(agent.config_cmd('set limits.max_steps 45'))
    assert.are.equal(45, c.config.limits.max_steps)
    local disk_before = util.read_file(settings_file)

    -- 1. If Settings.write() fails, neither disk nor live memory changes
    local orig_write = Settings.write
    Settings.write = function() return false, 'simulated disk full' end
    local ok_fail, fail_err = Settings.commit({ { path = 'limits.max_steps', old = 45, value = 30 } })
    Settings.write = orig_write
    assert.is_false(ok_fail)
    assert.is_truthy(tostring(fail_err):match('simulated disk full'))
    assert.are.equal(45, c.config.limits.max_steps)
    assert.are.equal(disk_before, util.read_file(settings_file))

    -- 2. Once Settings.write() succeeds, commit_prepared() applies the pre-validated candidate
    --    directly without a second disk read, so even if subsequent fs_stat fails, disk and memory match!
    local orig_stat = vim.uv.fs_stat
    local written_once = false
    Settings.write = function(opts, data)
      local ok_w, werr = orig_write(opts, data)
      written_once = ok_w == true
      return ok_w, werr
    end
    vim.uv.fs_stat = function(p, ...)
      if written_once and p == settings_file then
        return nil, 'EIO: simulated post-write stat error', 'EIO'
      end
      return orig_stat(p, ...)
    end
    local ok_run, run_err = pcall(function()
      local ok_c, cerr = Settings.commit({ { path = 'limits.max_steps', old = 45, value = 30 } })
      assert.is_true(ok_c, tostring(cerr))
      assert.are.equal(30, c.config.limits.max_steps)
      local disk_after = vim.json.decode(util.read_file(settings_file))
      assert.are.equal(30, disk_after.limits.max_steps)
    end)
    Settings.write = orig_write
    vim.uv.fs_stat = orig_stat
    assert.is_true(ok_run, tostring(run_err))
  end)

  it('R4-04. Refuses /config edit without overwriting existing settings_file on fs_stat I/O error or while busy', function()
    local c = setup_agent()
    assert.is_true(agent.config_cmd('set limits.max_steps 35'))
    local disk_before = util.read_file(settings_file)

    -- 1. Busy (Task Graph active) refuses `/config edit` before touching or creating files
    c.session.graph_state = { id = 'g-edit', state = 'running', nodes = {} }
    assert.is_false(agent.config_cmd('edit'))
    assert.are.equal(disk_before, util.read_file(settings_file))
    c.session.graph_state = nil

    -- 2. Non-ENOENT fs_stat error (EACCES) refuses `/config edit` and NEVER overwrites existing settings_file with `{}`
    local orig_stat = vim.uv.fs_stat
    vim.uv.fs_stat = function(p, ...)
      if p == settings_file then
        return nil, 'EACCES: permission denied', 'EACCES'
      end
      return orig_stat(p, ...)
    end
    local ok_e, e_err = pcall(function()
      assert.is_false(agent.config_cmd('edit'))
    end)
    vim.uv.fs_stat = orig_stat
    assert.is_true(ok_e, tostring(e_err))
    assert.are.equal(disk_before, util.read_file(settings_file))
  end)

  it('R5-01. Pre-validates Workspace glob compilation before disk write and keeps existing globs, memory, and disk intact on invalid glob types', function()
    local Settings = require('coagent.agent.settings')
    local c = setup_agent({
      auto = { protected_globs = { '.env', 'keep_secret.txt' }, writable_globs = {} },
    })
    assert.is_true(agent.config_cmd('set limits.max_steps 42'))
    local disk_before = util.read_file(settings_file)
    assert.is_truthy(c.ws:check('keep_secret.txt').protected)

    -- Invalid glob element type (number inside list) MUST fail before writing to disk
    local ok_bad, bad_err = Settings.commit({
      { path = 'auto.protected_globs', old = { '.env', 'keep_secret.txt' }, value = { 123 } },
    })
    assert.is_false(ok_bad)
    assert.is_truthy(tostring(bad_err):match('string'))
    assert.are.equal(disk_before, util.read_file(settings_file))
    assert.is_truthy(c.ws:check('keep_secret.txt').protected)

    -- Direct Workspace:set_globs() with an invalid entry MUST leave existing matchers intact
    local ok_ws, ws_err = c.ws:set_globs({ protected_globs = { 'ok.txt', 456 } })
    assert.is_false(ok_ws)
    assert.is_truthy(ws_err)
    assert.is_truthy(c.ws:check('keep_secret.txt').protected)
    assert.is_falsy(c.ws:check('ok.txt').protected)
  end)

  it('R5-02. Detects low-level fd:write(), fd:close(), and fs_chmod() failures in util.write_file() without corrupting existing settings_file or mutating memory', function()
    local Settings = require('coagent.agent.settings')
    local c = setup_agent({ limits = { max_steps = 50 } })
    assert.is_true(agent.config_cmd('set limits.max_steps 40'))
    local disk_before = util.read_file(settings_file)
    assert.is_truthy(disk_before)

    local settings_dir = vim.fs.dirname(settings_file)
    local function tmp_files()
      local out = {}
      local sc = vim.uv.fs_scandir(settings_dir)
      if sc then
        while true do
          local name = vim.uv.fs_scandir_next(sc)
          if not name then break end
          if name:match('%.tmp$') then table.insert(out, name) end
        end
      end
      return out
    end

    -- 1. Simulated fd:write() failure (e.g. ENOSPC)
    local orig_io_open = io.open
    io.open = function(p, mode)
      local real_fd, err = orig_io_open(p, mode)
      if real_fd and mode == 'wb' and tostring(p):find(settings_file, 1, true) then
        return {
          write = function() return nil, 'ENOSPC: no space left on device' end,
          close = function() return real_fd:close() end,
        }
      end
      return real_fd, err
    end
    local ok1, err1 = pcall(function()
      local ok_c, cerr = Settings.commit({ { path = 'limits.max_steps', old = 40, value = 25 } })
      assert.is_false(ok_c)
      assert.is_truthy(tostring(cerr):match('ENOSPC'))
    end)
    io.open = orig_io_open
    assert.is_true(ok1, tostring(err1))
    assert.are.equal(40, c.config.limits.max_steps)
    assert.are.equal(disk_before, util.read_file(settings_file))
    assert.are.same({}, tmp_files())

    -- 2. Simulated fd:close() flush failure (e.g. EIO)
    io.open = function(p, mode)
      local real_fd, err = orig_io_open(p, mode)
      if real_fd and mode == 'wb' and tostring(p):find(settings_file, 1, true) then
        return {
          write = function(_, d) return real_fd:write(d) end,
          close = function()
            real_fd:close()
            return nil, 'EIO: flush failed on close'
          end,
        }
      end
      return real_fd, err
    end
    local ok2, err2 = pcall(function()
      local ok_c, cerr = Settings.commit({ { path = 'limits.max_steps', old = 40, value = 25 } })
      assert.is_false(ok_c)
      assert.is_truthy(tostring(cerr):match('EIO'))
    end)
    io.open = orig_io_open
    assert.is_true(ok2, tostring(err2))
    assert.are.equal(40, c.config.limits.max_steps)
    assert.are.equal(disk_before, util.read_file(settings_file))
    assert.are.same({}, tmp_files())

    -- 3. Simulated fs_chmod() failure on temp file
    local orig_chmod = vim.uv.fs_chmod
    vim.uv.fs_chmod = function(p, m)
      if tostring(p):find('%.tmp$') then
        return nil, 'EPERM: chmod denied'
      end
      return orig_chmod(p, m)
    end
    local ok3, err3 = pcall(function()
      local ok_c, cerr = Settings.commit({ { path = 'limits.max_steps', old = 40, value = 25 } })
      assert.is_false(ok_c)
      assert.is_truthy(tostring(cerr):match('EPERM'))
    end)
    vim.uv.fs_chmod = orig_chmod
    assert.is_true(ok3, tostring(err3))
    assert.are.equal(40, c.config.limits.max_steps)
    assert.are.equal(disk_before, util.read_file(settings_file))
    assert.are.same({}, tmp_files())
  end)

  it('R6-01. Workspace.new() raises an explicit error on invalid glob configuration and never returns an unprotected Workspace', function()
    local Workspace = require('coagent.tools.workspace')
    local ok1, err1 = pcall(Workspace.new, ws_root, { protected_globs = { '.env', 123 } })
    assert.is_false(ok1)
    assert.is_truthy(tostring(err1):match('auto%.protected_globs'))

    local ok2, err2 = pcall(Workspace.new, ws_root, { writable_globs = 'not-a-list' })
    assert.is_false(ok2)
    assert.is_truthy(tostring(err2):match('auto%.writable_globs'))

    -- Valid globs continue to construct cleanly and enforce protection
    local ok3, ws_ok = pcall(Workspace.new, ws_root, { protected_globs = { '.env', 'secret*.json' } })
    assert.is_true(ok3)
    assert.is_truthy(ws_ok:check('.env').protected)
    assert.is_truthy(ws_ok:check('secret_cfg.json').protected)
  end)

  it('R6-02. Unifies derived config validation in config.build_base() so Overlay load/unload fail cleanly on invalid L2 globs or mode', function()
    local config = require('coagent.config')
    local c = setup_agent({
      auto = { protected_globs = { '.env', 'keep_secret.txt' } },
      limits = { max_steps = 50 },
    })
    write_json(ws_root, 'configs/ok.json', { limits = { max_steps = 30 } })
    assert.is_true(agent.config_cmd('load configs/ok.json'))
    assert.are.equal(30, c.config.limits.max_steps)

    -- External edit puts invalid protected_globs into L2 settings_file
    util.write_file(settings_file, '{"auto":{"protected_globs":[".env", 123]}}\n')

    -- config.build_base(), Overlay.load(), and Overlay.unload() MUST all fail cleanly
    -- without dropping active protections or mutating live config
    local b, _, berr = config.build_base()
    assert.is_nil(b)
    assert.is_truthy(tostring(berr):match('auto%.protected_globs'))

    write_json(ws_root, 'configs/other.json', { limits = { max_steps = 25 } })
    assert.is_false(agent.config_cmd('load configs/other.json'))
    assert.is_false(agent.config_cmd('unload'))
    assert.is_true(Overlay.is_active())
    assert.are.equal(30, c.config.limits.max_steps)
    assert.is_truthy(c.ws:check('keep_secret.txt').protected)

    -- Invalid mode in L2 settings_file is also rejected cleanly
    util.write_file(settings_file, '{"mode":"invalid_mode"}\n')
    assert.is_false(agent.config_cmd('unload'))
    assert.is_true(Overlay.is_active())

    -- Repair L2 -> unload succeeds and restores clean base
    util.write_file(settings_file, '{}\n')
    assert.is_true(agent.config_cmd('unload'))
    assert.is_false(Overlay.is_active())
    assert.are.equal(50, c.config.limits.max_steps)
    assert.is_truthy(c.ws:check('keep_secret.txt').protected)
  end)
end)
