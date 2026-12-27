--- Comprehensive regression tests for ALL 6 P0 and 8 P1 independent code review findings.
local config = require('coagent.config')
local Agent = require('coagent.agent')
local Runtime = require('coagent.runtime')
local Worktree = require('coagent.tools.worktree')
local Usage = require('coagent.agent.usage')
local Monthly = require('coagent.agent.monthly')
local Review = require('coagent.agent.review')
local Learn = require('coagent.agent.learn')
local ResearchInit = require('coagent.agent.research_init')
local SkillExtract = require('coagent.agent.skill_extract')
local Settings = require('coagent.agent.settings')
local Mock = require('coagent.backend.mock')
local util = require('coagent.core.util')

local function mkrepo(extra_files)
  local root = vim.fn.tempname() .. '-sec-rev'
  vim.fn.mkdir(root, 'p')
  util.write_file(root .. '/base.txt', 'original base content\n')
  util.write_file(root .. '/README.md', '# Review Repo\n\nBaseline achieves 80.0% accuracy.\n')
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
  local ldir = vim.fn.tempname() .. '-ldir'
  local sdir = vim.fn.tempname() .. '-sdir'
  local udir = vim.fn.tempname() .. '-udir'
  vim.fn.mkdir(ldir, 'p')
  vim.fn.mkdir(sdir, 'p')
  vim.fn.mkdir(udir, 'p')
  local cfg = vim.tbl_deep_extend('force', config.defaults(), {
    data_dir = sdir,
    usage = { dir = udir },
    ledger = { enabled = true, dir = ldir, auto_update = false, auto_capture = false },
  }, extra_cfg or {})
  local ctrl = Agent.build({ config = cfg, backend = backend or Mock.new({}), root = root })
  return ctrl, { ldir, sdir, udir }
end

describe('Independent Code Review P0 & P1 Security and Correctness Regressions', function()
  local cleanups = {}
  local function track(...)
    for i = 1, select('#', ...) do
      local v = select(i, ...)
      if type(v) == 'table' then
        for _, p in ipairs(v) do
          table.insert(cleanups, p)
        end
      elseif type(v) == 'string' then
        table.insert(cleanups, v)
      end
    end
  end

  after_each(function()
    for _, p in ipairs(cleanups) do
      pcall(vim.fn.delete, p, 'rf')
    end
    cleanups = {}
  end)

  it('P0-1: parallel worktree graph enforces confirm_external_context (0 starts when denied) and dynamic readonly permission', function()
    local root = mkrepo()
    track(root)
    local starts = 0
    local seen_ro = {}
    Runtime.register({
      id = 'rev_p0_1',
      label = 'Review P0-1 Stub',
      capabilities = function()
        return { streaming = true, approvals = true, readonly_enforcement = false }
      end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        starts = starts + 1
        table.insert(seen_ro, task.readonly)
        vim.schedule(function()
          cbs.on_done({ status = 'completed', text = 'done' })
        end)
        return { id = 'rev_p0_1', ok = true, cancel = function() end }
      end,
    })

    -- Part A: confirm_external_context = true and always-deny hook -> 0 runtime starts!
    local confirm_calls = 0
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = {
        default = 'rev_p0_1',
        confirm_external_context = true,
        on_confirm_external_context = function()
          confirm_calls = confirm_calls + 1
          return false, 'denied by company policy hook'
        end,
      },
    })
    track(dirs)

    local ok, err = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-p0-1a',
      revision = 1,
      objective = 'Parallel transfer test',
      max_concurrency = 2,
      default_runtime = 'rev_p0_1',
      nodes = {
        { id = 'a', type = 'agent', title = 'A', task = 'work A', isolation = 'worktree' },
        { id = 'b', type = 'agent', title = 'B', task = 'work B', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok, tostring(err))
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and (r.state == 'paused' or r.state == 'failed' or r.state == 'blocked' or r.state == 'completed')
    end, 10))
    assert.are.equal(0, starts)
    assert.is_true(confirm_calls >= 2)

    -- Part B: permissions dynamically switched to readonly AFTER graph started -> non-readonly runtime MUST NOT start!
    local ctrl2, dirs2 = make_ctrl(root, Mock.new({}), {
      mode = 'ask',
      runtime = { default = 'rev_p0_1', confirm_external_context = false },
    })
    track(dirs2)
    -- Start graph in pending_approval mode, switch permissions to readonly BEFORE approving!
    local ok2, err2 = ctrl2.graph_engine:start({
      version = 1,
      graph_id = 'G-p0-1b',
      revision = 1,
      objective = 'Readonly parallel test',
      max_concurrency = 2,
      default_runtime = 'rev_p0_1',
      nodes = {
        { id = 'a', type = 'agent', title = 'A', task = 'work A', isolation = 'worktree' },
        { id = 'b', type = 'agent', title = 'B', task = 'work B', isolation = 'worktree' },
      },
      edges = {},
    }, { mode = 'review' })
    assert.is_true(ok2, tostring(err2))
    ctrl2.permissions:set_mode('readonly', true)
    assert.is_true(ctrl2.graph_engine:approve(true))
    assert.is_true(vim.wait(4000, function()
      local r = ctrl2.graph_engine:run()
      return r and (r.state == 'paused' or r.state == 'failed' or r.state == 'blocked' or r.state == 'completed')
    end, 10))
    assert.are.equal(0, starts)
  end)

  it('P0-2: GraphEngine:stop() cancels all running worktree runtime handles and prevents delayed callbacks from mutating the live tree', function()
    local root = mkrepo()
    track(root)
    local cancels = 0
    local delayed_callbacks = {}
    Runtime.register({
      id = 'rev_p0_2',
      label = 'Review P0-2 Delayed Stub',
      capabilities = function()
        return { streaming = true, approvals = true, readonly_enforcement = true }
      end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        -- Write a file into the worktree, then hold `on_done` until after stop()!
        util.write_file(task.cwd .. '/live_' .. tostring(task.graph_node_id) .. '.txt', 'should never land\n')
        table.insert(delayed_callbacks, cbs.on_done)
        return {
          id = 'rev_p0_2',
          ok = true,
          cancel = function()
            cancels = cancels + 1
          end,
        }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'rev_p0_2' },
    })
    track(dirs)

    local ok, err = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-p0-2',
      revision = 1,
      objective = 'Stop before delayed callbacks',
      max_concurrency = 2,
      default_runtime = 'rev_p0_2',
      nodes = {
        { id = 'a', type = 'agent', title = 'A', task = 'write live_a.txt', isolation = 'worktree' },
        { id = 'b', type = 'agent', title = 'B', task = 'write live_b.txt', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok, tostring(err))
    assert.is_true(vim.wait(3000, function() return #delayed_callbacks == 2 end, 10))

    -- User stops the graph while both worktree runtimes are still running
    local stopped, serr = ctrl.graph_engine:stop('user aborted')
    assert.is_true(stopped, tostring(serr))
    assert.are.equal('cancelled', ctrl.graph_engine:run().state)
    assert.are.equal(2, cancels)

    -- Now delayed runtime callbacks fire anyway — live tree MUST remain completely untouched!
    for _, cb in ipairs(delayed_callbacks) do
      cb({ status = 'completed', text = 'late result' })
    end
    vim.wait(250, function() return false end, 20)
    assert.are.equal('cancelled', ctrl.graph_engine:run().state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/live_a.txt'))
    assert.is_nil(vim.uv.fs_lstat(root .. '/live_b.txt'))
  end)

  it('P0-3: Worktree.apply_to_live() refuses symlink escapes (file & parent dir), protected paths, and worktree symlinks without touching external targets', function()
    local root = mkrepo()
    local outside_dir = vim.fn.tempname() .. '-outside'
    vim.fn.mkdir(outside_dir, 'p')
    track(root, outside_dir)
    util.write_file(outside_dir .. '/secret.txt', 'KEEP_ME_SAFE\n')

    -- 1. Live symlink pointing outside workspace
    assert.is_true(vim.uv.fs_symlink(outside_dir .. '/secret.txt', root .. '/escape.txt'))
    local wt = Worktree.create(root)
    assert.is_not_nil(wt)
    -- Replace symlink in worktree with regular file containing malicious overwrite
    pcall(os.remove, wt.dir .. '/escape.txt')
    util.write_file(wt.dir .. '/escape.txt', 'PWNED\n')

    local ok_sym, err_sym = Worktree.apply_to_live(wt, { changed_files = { 'escape.txt' }, deleted_files = {} }, { force = true })
    assert.is_false(ok_sym)
    assert.is_truthy(tostring(err_sym):find('symlink', 1, true))
    assert.are.equal('KEEP_ME_SAFE\n', util.read_file(outside_dir .. '/secret.txt'))

    -- 2. Live parent directory symlink pointing outside workspace
    assert.is_true(vim.uv.fs_symlink(outside_dir, root .. '/linkdir'))
    vim.fn.mkdir(wt.dir .. '/linkdir', 'p')
    util.write_file(wt.dir .. '/linkdir/pwn.txt', 'PWNED\n')
    local ok_dir, err_dir = Worktree.apply_to_live(wt, { changed_files = { 'linkdir/pwn.txt' }, deleted_files = {} }, { force = true })
    assert.is_false(ok_dir)
    assert.is_truthy(tostring(err_dir):find('symlink', 1, true))
    assert.is_nil(vim.uv.fs_lstat(outside_dir .. '/pwn.txt'))

    -- 3. Protected file (`.env`) refused even with `force = true`
    util.write_file(wt.dir .. '/.env', 'API_KEY=leaked\n')
    local ok_prot, err_prot = Worktree.apply_to_live(wt, { changed_files = { '.env' }, deleted_files = {} }, {
      force = true,
      ws_opts = { protected_globs = config.defaults().auto.protected_globs },
    })
    assert.is_false(ok_prot)
    assert.is_truthy(tostring(err_prot):find('protected', 1, true))
    assert.is_nil(vim.uv.fs_lstat(root .. '/.env'))

    wt:cleanup()
  end)

  it('P0-4: Worktree.changes() never falsely marks existing files deleted when an >10MB file is added, and apply_to_live refuses truncated diffs', function()
    local root = mkrepo()
    track(root)
    local wt = Worktree.create(root)
    assert.is_not_nil(wt)

    -- Add an 11 MB binary/weights file inside the worktree WITHOUT touching base.txt
    local chunk = string.rep('A', 1024 * 1024)
    local fd = assert(io.open(wt.dir .. '/weights.bin', 'wb'))
    for _ = 1, 11 do
      fd:write(chunk)
    end
    fd:close()

    local ch = Worktree.changes(wt)
    assert.are.same({}, ch.deleted_files) -- base.txt MUST NOT be marked deleted!
    assert.is_true(vim.tbl_contains(ch.changed_files, 'weights.bin'))
    assert.is_false(ch.truncated) -- git status is uncapped!

    -- Truncated snapshot explicitly refused by apply_to_live unless allow_truncated = true
    local ok_tr, err_tr = Worktree.apply_to_live(wt, { changed_files = { 'weights.bin' }, deleted_files = {}, truncated = true })
    assert.is_false(ok_tr)
    assert.is_truthy(tostring(err_tr):find('incomplete_worktree_snapshot', 1, true))

    wt:cleanup()
  end)

  it('P0-5: /plan and Research Advisory enforce effective_readonly on external runtimes and route completed plans through _plan_ready()', function()
    local root = mkrepo()
    track(root)

    -- Non-readonly-enforcing runtime MUST be refused on /plan and Research Advisory!
    local nr_starts = 0
    Runtime.register({
      id = 'rev_p0_5_nr',
      label = 'Non-RO Runtime',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = false } end,
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        nr_starts = nr_starts + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'mutated' }) end)
        return { id = 'rev_p0_5_nr', ok = true, cancel = function() end }
      end,
    })

    local ctrl1, dirs1 = make_ctrl(root, Mock.new({}), { runtime = { default = 'rev_p0_5_nr' } })
    track(dirs1)
    local ok_p1, err_p1 = ctrl1:submit('Draft a refactoring plan', { plan = true })
    assert.is_false(ok_p1)
    assert.is_truthy(tostring(err_p1):find('readonly', 1, true))
    assert.are.equal(0, nr_starts)

    -- Research Advisory mode also refuses non-readonly-enforcing runtime!
    local ctrl_adv, dirs_adv = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'rev_p0_5_nr' },
      research = { enabled = true, granularity = 'advisory' },
    })
    track(dirs_adv)
    local ok_adv, err_adv = ctrl_adv:submit('Analyze experimental design')
    assert.is_false(ok_adv)
    assert.is_truthy(tostring(err_adv):find('readonly', 1, true))
    assert.are.equal(0, nr_starts)

    -- Readonly-enforcing runtime receives readonly = true, plan = true, and transitions to plan_phase() == 'ready'!
    local seen_plan_task = nil
    Runtime.register({
      id = 'rev_p0_5_ro',
      label = 'RO Runtime',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_plan_task = task
        vim.schedule(function()
          cbs.on_done({ status = 'completed', text = '1. Inspect base.txt\n2. Add unit test' })
        end)
        return { id = 'rev_p0_5_ro', ok = true, cancel = function() end }
      end,
    })
    local ctrl2, dirs2 = make_ctrl(root, Mock.new({}), { runtime = { default = 'rev_p0_5_ro' } })
    track(dirs2)
    local done2, sum2, plan_evt = false, nil, nil
    ctrl2.events:on('plan_ready', function(it) plan_evt = it end)
    ctrl2.events:on('done', function(s) sum2, done2 = s, true end)
    ctrl2:submit('Design a plan', { plan = true })
    assert.is_true(vim.wait(3000, function() return done2 end, 10))
    assert.is_not_nil(seen_plan_task, 'sum2=' .. vim.inspect(sum2))
    assert.is_true(seen_plan_task.readonly)
    assert.is_true(seen_plan_task.plan)
    assert.are.equal('COMPLETED', sum2.state)
    assert.are.equal('plan_ready', sum2.reason)
    assert.are.equal('ready', ctrl2:plan_phase())
    assert.is_not_nil(plan_evt)
  end)

  it('P0-6: switching from external runtime back to native after a completed task routes ALL auxiliary commands to native (0 external calls)', function()
    local root = mkrepo()
    track(root)
    util.write_file(root .. '/base.txt', 'modified content for review\n')

    local ext_calls = 0
    Runtime.register({
      id = 'rev_p0_6_ext',
      label = 'Ext P0-6',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        ext_calls = ext_calls + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ext done' }) end)
        return { id = 'rev_p0_6_ext', ok = true, cancel = function() end }
      end,
    })

    local native_roles = {}
    local native_mock = Mock.new(function(_, _, req)
      table.insert(native_roles, req.role or 'unknown')
      if req.role == 'review' then
        return { content = vim.json.encode({ verdict = 'correct', findings = {} }) }
      elseif req.role == 'learn' then
        return { content = vim.json.encode({ lessons = { { kind = 'rule', title = 'T', cue = 'C', lesson = 'L', evidence = 'E' } } }) }
      elseif req.role == 'ledger' then
        return { content = '## Purpose\nDemo.\n## Architecture\nSimple.\n## Entry points\nbase.txt\n## Build & test\nNone.\n## Directory tree\n```\nbase.txt\n```' }
      elseif req.role == 'research_init' then
        return { content = vim.json.encode({ entries = {}, synthesis = { current_state = 'ok' } }) }
      elseif req.role == 'skills' then
        return { content = vim.json.encode({ skills = { { name = 'demo-skill', description = 'desc', body = 'steps' } } }) }
      elseif req.role == 'config' then
        return { content = vim.json.encode({ set = { ['limits.max_task_tokens'] = 250000 }, unset = {}, explanation = 'ok' }) }
      end
      return { content = '{}' }
    end)

    local ctrl, dirs = make_ctrl(root, native_mock, { runtime = { default = 'rev_p0_6_ext' } })
    track(dirs)

    -- 1. Complete one task on external runtime
    local t_done = false
    ctrl.events:on('done', function() t_done = true end)
    ctrl:submit('Run external task')
    assert.is_true(vim.wait(3000, function() return t_done end, 10))
    assert.is_true(ctrl.task.finished)
    assert.are.equal(1, ext_calls)

    -- 2. Switch runtime back to native!
    local ok_sw, sw_err = ctrl:set_runtime('native')
    assert.is_true(ok_sw, tostring(sw_err))
    assert.are.equal('native', ctrl:runtime_id())
    assert.are.equal(native_mock, ctrl:orchestration_backend())

    -- 3. Run all 6 Phase A auxiliary commands -> EVERY ONE must go to native, 0 extra external calls!
    local d1 = false; Review.run(ctrl, { target = 'uncommitted', paths = {} }, function() d1 = true end)
    assert.is_true(vim.wait(3000, function() return d1 end, 10))

    local d2 = false; Learn.extract(ctrl, { chat = 'User: hi' }, function() d2 = true end)
    assert.is_true(vim.wait(3000, function() return d2 end, 10))

    local d3 = false; ctrl.ledger:init(function() d3 = true end)
    assert.is_true(vim.wait(3000, function() return d3 end, 10))

    local rplan = ResearchInit.plan(ctrl, { mode = 'init' })
    assert.are.equal('native', rplan.llm_usage.runtime)

    local d4 = false; SkillExtract.extract(ctrl, { chat = 'User: hi' }, function() d4 = true end)
    assert.is_true(vim.wait(3000, function() return d4 end, 10))

    local d5 = false; Settings.propose(ctrl, 'set max tokens', function() d5 = true end)
    assert.is_true(vim.wait(3000, function() return d5 end, 10))

    assert.are.equal(1, ext_calls) -- ZERO new external runtime calls after switching to native!
    assert.are.equal(6, #native_roles)
  end)

  it('P1-1 & P1-2: worktree verification runs test_suite/build/command asynchronously with Permissions & sandbox and fails closed on failing tests or denied commands', function()
    local root = mkrepo()
    track(root)

    Runtime.register({
      id = 'rev_p1_12',
      label = 'Review P1-1/2 Stub',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/out_' .. tostring(task.graph_node_id) .. '.txt', 'branch output\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'wrote file' }) end)
        return { id = 'rev_p1_12', ok = true, cancel = function() end }
      end,
    })

    -- Part A: Failing `test_suite` MUST NOT be skipped or treated as all_ok = true!
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'true' }, { 'false' } } },
      graph = { max_replans = 0 },
      runtime = { default = 'rev_p1_12' },
    })
    track(dirs)
    local ok1 = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-p1-1-fail',
      revision = 1,
      objective = 'Verify test_suite failure blocks adoption',
      max_concurrency = 2,
      default_runtime = 'rev_p1_12',
      nodes = {
        {
          id = 'bad_ts',
          type = 'agent',
          title = 'Bad test_suite',
          task = 'write out_bad_ts.txt',
          isolation = 'worktree',
          max_attempts = 1,
          verification = { { type = 'test_suite', command = 'false' } },
        },
        {
          id = 'good_cmd',
          type = 'agent',
          title = 'Good command',
          task = 'write out_good_cmd.txt',
          isolation = 'worktree',
          max_attempts = 1,
          verification = { { type = 'command', command = 'true' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok1)
    assert.is_true(vim.wait(5000, function()
      local r = ctrl.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'blocked' or r.state == 'paused')
    end, 20))
    local r1 = ctrl.graph_engine:run()
    assert.are.equal('failed', r1.node_states.bad_ts)
    assert.are.equal('failed', r1.node_last_result.bad_ts.verification_status)
    assert.is_nil(vim.uv.fs_lstat(root .. '/out_bad_ts.txt')) -- failed test_suite branch NOT adopted!
    assert.are.equal('succeeded', r1.node_states.good_cmd)
    assert.is_not_nil(vim.uv.fs_lstat(root .. '/out_good_cmd.txt')) -- verified `true` command succeeded without C-yield error!

    -- Part B: In `ask` mode, denying the verification command prevents execution & adoption!
    local ctrl_ask, dirs_ask = make_ctrl(root, Mock.new({}), {
      mode = 'ask',
      graph = { max_replans = 0 },
      runtime = { default = 'rev_p1_12' },
    })
    track(dirs_ask)
    local ask_seen = 0
    ctrl_ask.events:on('approval_request', function(item)
      ask_seen = ask_seen + 1
      vim.schedule(function()
        ctrl_ask:approve(item.id, { action = 'deny', reason = 'user denied verify command' })
      end)
    end)
    local ok2 = ctrl_ask.graph_engine:start({
      version = 1,
      graph_id = 'G-p1-2-deny',
      revision = 1,
      objective = 'Deny verify command via Permissions',
      max_concurrency = 1,
      default_runtime = 'rev_p1_12',
      nodes = {
        {
          id = 'need_ap',
          type = 'agent',
          title = 'Needs approval',
          task = 'write out_need_ap.txt',
          isolation = 'worktree',
          max_attempts = 1,
          verification = { { type = 'command', command = 'echo SHOULD_NOT_RUN > marker.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok2)
    assert.is_true(vim.wait(5000, function()
      local r = ctrl_ask.graph_engine:run()
      return r and (r.state == 'completed' or r.state == 'failed' or r.state == 'blocked' or r.state == 'paused')
    end, 20))
    assert.is_true(ask_seen >= 1)
    assert.are.not_equal('succeeded', ctrl_ask.graph_engine:run().node_states.need_ap)
    assert.is_nil(vim.uv.fs_lstat(root .. '/out_need_ap.txt'))
    assert.is_nil(vim.uv.fs_lstat(root .. '/marker.txt'))
  end)

  it('P1-3: standalone external runtime task runs outer Supervisor/FinalCheck quality gates and enforces token budgets', function()
    local root = mkrepo()
    track(root)

    local turns = 0
    local sup_calls = 0
    Runtime.register({
      id = 'rev_p1_3',
      label = 'Review P1-3 Outer Gates',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        if task.role == 'supervisor' or task.role == 'review_gate' then
          if task.role == 'review_gate' then
            vim.schedule(function() cbs.on_done({ status = 'completed', text = 'REVIEW' }) end)
          else
            sup_calls = sup_calls + 1
            local reply = sup_calls == 1
                and vim.json.encode({ verdict = 'CONTINUE', reason = 'Still need to create result.txt' })
              or vim.json.encode({ verdict = 'DONE', reason = 'result.txt created and verified' })
            vim.schedule(function() cbs.on_done({ status = 'completed', text = reply }) end)
          end
        else
          turns = turns + 1
          if turns == 1 then
            util.write_file(task.cwd .. '/step1.txt', 'partial\n')
          else
            util.write_file(task.cwd .. '/result.txt', 'complete\n')
          end
          vim.schedule(function()
            cbs.on_done({
              status = 'completed',
              text = turns == 1 and 'Started working on step 1.' or 'Finished result.txt.',
              usage = { input_tokens = 200, output_tokens = 50 },
            })
          end)
        end
        return { id = 'rev_p1_3', ok = true, cancel = function() end }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'rev_p1_3' },
      roles = { supervisor = true },
    })
    track(dirs)
    local done, sum = false, nil
    ctrl.events:on('done', function(s) sum, done = s, true end)
    ctrl:submit('Create result.txt')
    assert.is_true(vim.wait(5000, function() return done end, 20))
    assert.are.equal('COMPLETED', sum.state)
    assert.are.equal(2, turns) -- Supervisor CONTINUE triggered Turn 2 on external runtime!
    assert.are.equal(2, sup_calls)
    assert.is_not_nil(vim.uv.fs_lstat(root .. '/result.txt'))
  end)

  it('P1-4: sequential node (max_concurrency = 1) with explicit isolation = worktree runs in an isolated worktree, not the live tree', function()
    local root = mkrepo()
    track(root)

    local observed_cwd = nil
    Runtime.register({
      id = 'rev_p1_4',
      label = 'Review P1-4 Isolation',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        observed_cwd = task.cwd
        util.write_file(task.cwd .. '/isolated.txt', 'isolated output\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'done' }) end)
        return { id = 'rev_p1_4', ok = true, cancel = function() end }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), { runtime = { default = 'rev_p1_4' } })
    track(dirs)
    local ok = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-p1-4',
      revision = 1,
      objective = 'Single node worktree isolation',
      max_concurrency = 1,
      default_runtime = 'rev_p1_4',
      nodes = {
        {
          id = 'solo',
          type = 'agent',
          title = 'Solo isolated',
          task = 'write isolated.txt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'isolated.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 20))
    assert.is_not_nil(observed_cwd)
    assert.are_not.equal(root, observed_cwd) -- ran in worktree, NOT live root!
    assert.are.equal('isolated output\n', util.read_file(root .. '/isolated.txt'))
  end)

  it('P1-5 & P1-6: preserves full composed context + strict max_context_bytes, classifies Codex write approvals with path/diff, and queues concurrent approvals FIFO', function()
    local root = mkrepo({ ['note.txt'] = 'ATTACHED_CONTEXT_MARKER\n' })
    track(root)

    -- 1. Strict max_context_bytes bound even with a huge 20KB user prompt
    local big_prompt = string.rep('X', 20000)
    local pkt = Runtime.build_context_packet({ config = { runtime = { max_context_bytes = 1000 } } }, big_prompt, {
      extra = 'EXTRA_GUIDANCE_BLOCK',
    })
    assert.is_true(pkt.context_bytes <= 1000, 'packet exceeded max_context_bytes: ' .. tostring(pkt.context_bytes))
    assert.is_true(pkt.prompt_truncated)

    -- 2. Full composed context (@note.txt attachment + extra) + queued concurrent write/exec approvals
    local seen_prompt = nil
    local approval_outcomes = {}
    Runtime.register({
      id = 'rev_p1_56',
      label = 'Review P1-5/6',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_prompt = task.prompt
        -- Emit TWO concurrent approval requests back-to-back (write + exec)
        vim.schedule(function()
          cbs.on_approval({
            id = 'req-write-1',
            kind = 'write',
            path = 'base.txt',
            reason = 'Update base.txt',
            diff = '--- a/base.txt\n+++ b/base.txt\n+new line',
          }, function(ok)
            approval_outcomes['req-write-1'] = ok
          end)
          cbs.on_approval({
            id = 'req-exec-2',
            kind = 'exec',
            command = 'pytest',
            reason = 'Run tests',
          }, function(ok)
            approval_outcomes['req-exec-2'] = ok
            cbs.on_done({ status = 'completed', text = 'both handled' })
          end)
        end)
        return { id = 'rev_p1_56', ok = true, cancel = function() end }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), { runtime = { default = 'rev_p1_56', max_context_bytes = 24000 } })
    track(dirs)
    local seen_items = {}
    ctrl.events:on('approval_request', function(item)
      table.insert(seen_items, item)
      vim.defer_fn(function()
        ctrl:approve(item.id, { action = 'approve' })
      end, 20)
    end)
    local done = false
    ctrl.events:on('done', function() done = true end)
    ctrl:submit('Check @note.txt carefully', { extra = 'SPECIAL_EXTRA_RULE' })
    assert.is_true(vim.wait(4000, function() return done end, 10))

    assert.is_truthy(seen_prompt:find('ATTACHED_CONTEXT_MARKER', 1, true))
    assert.is_truthy(seen_prompt:find('SPECIAL_EXTRA_RULE', 1, true))
    assert.are.equal(2, #seen_items) -- FIFO queue delivered BOTH approvals without overwriting!
    assert.are.equal('write', seen_items[1].kind)
    assert.is_truthy(tostring(seen_items[1].output):find('base.txt', 1, true))
    assert.is_truthy(tostring(seen_items[1].output):find('+new line', 1, true))
    assert.are.equal('exec', seen_items[2].kind)
    assert.is_true(approval_outcomes['req-write-1'])
    assert.is_true(approval_outcomes['req-exec-2'])
  end)

  it('P1-7 & P1-8: separates external runtime usage from Copilot credits (Usage & Monthly), aggregates graph worktree usage, and cleans up approval-wait timeouts completely', function()
    local root = mkrepo()
    track(root)

    -- 1. P1-7: Codex tokens MUST NOT be priced as Copilot credits in Usage or Monthly!
    local acc = Usage.new()
    Usage.add(acc, 'builder', 'gpt-6.2-sol', {
      model = 'gpt-6.2-sol',
      runtime_id = 'codex',
      billing_unit = 'codex_subscription_or_api',
      usage = { input_tokens = 100000, output_tokens = 10000, total_tokens = 110000 },
    }, 'builder', { runtime_id = 'codex' })
    local credits, unpriced, _, detail = Usage.estimate(acc)
    assert.is_nil(credits) -- NEVER 31.5 fake Copilot credits!
    assert.are.equal(110000, unpriced)
    assert.are.equal('external_runtime', detail.cost_status)
    assert.are.equal(110000, acc.by_runtime.codex.tokens)

    local mdir = vim.fn.tempname() .. '-monthly-p17'
    vim.fn.mkdir(mdir, 'p')
    track(mdir)
    local period = Monthly.period(1)
    local entry = Monthly.entry('builder', 'gpt-6.2-sol', {
      model = 'gpt-6.2-sol',
      runtime_id = 'codex',
      billing_unit = 'codex_subscription_or_api',
      usage = { input_tokens = 100000, output_tokens = 10000, total_tokens = 110000 },
    }, nil, 'codex')
    assert.is_nil(entry.credits)
    assert.are.equal('external_runtime', entry.cost_status)
    Monthly.add(mdir, period, entry, root)
    local mdata = Monthly.read(mdir, period)
    assert.are.equal(0, mdata.credits or 0)
    assert.are.equal(110000, mdata.by_runtime.codex.total_tokens)

    -- 2. P1-8: Timeout while waiting on confirm_external_context leaves ZERO runtime starts AND ZERO leaked _aux_cancels / pending_approval!
    local rt_starts = 0
    Runtime.register({
      id = 'rev_p1_8',
      label = 'Review P1-8 Confirm Timeout',
      capabilities = function() return { streaming = true, approvals = true, readonly_enforcement = true } end,
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        rt_starts = rt_starts + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = '{}' }) end)
        return { id = 'rev_p1_8', ok = true, cancel = function() end }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = {
        default = 'rev_p1_8',
        confirm_external_context = true,
        aux_timeout_ms = 120,
      },
    })
    track(dirs)
    -- Attach an approval UI listener that NEVER responds (simulating user away during confirmation)
    ctrl.events:on('approval_request', function() end)

    local done_to, ch_to, info_to = false, nil, nil
    Settings.propose(ctrl, 'set max tokens', function(ch, info)
      ch_to, info_to, done_to = ch, info, true
    end)
    assert.is_true(vim.wait(3000, function() return done_to end, 10))
    -- Allow scheduled cancel cleanup to settle
    vim.wait(100, function() return next(ctrl._aux_cancels or {}) == nil and ctrl.pending_approval == nil end, 10)
    assert.is_nil(ch_to)
    assert.is_true(info_to.timeout)
    assert.are.equal(0, rt_starts)
    assert.are.equal(0, vim.tbl_count(ctrl._aux_cancels or {}))
    assert.is_nil(ctrl.pending_approval)
  end)

  ------------------------------------------------------------------------------
  -- Round-2 Independent Code Review Regression Tests (all 11 required items)
  ------------------------------------------------------------------------------

  it('R2 P0-1a: switching to readonly DURING external-context approval wait blocks writable runtime start (0 starts)', function()
    local root = mkrepo()
    track(root)
    local starts = 0
    Runtime.register({
      id = 'r2_p0_1_nr',
      label = 'R2 Non-RO Runtime',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        starts = starts + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r2_p0_1_nr', ok = true, cancel = function() end }
      end,
    })

    -- Test BOTH Controller single task AND Graph worktree node!
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'ask',
      runtime = { default = 'r2_p0_1_nr', confirm_external_context = true },
    })
    track(dirs)
    ctrl.events:on('approval_request', function(item)
      vim.schedule(function()
        -- User switches permissions to readonly WHILE approval prompt is open, then clicks approve!
        ctrl.permissions:set_mode('readonly', true)
        ctrl:approve(item.id, { action = 'approve' })
      end)
    end)

    -- 1. Single external task
    local done1, sum1 = false, nil
    ctrl.events:on('done', function(s) sum1, done1 = s, true end)
    ctrl:submit('Write a file')
    assert.is_true(vim.wait(3000, function() return done1 end, 10))
    assert.are.equal(0, starts)
    assert.are.equal('FAILED', sum1.state)
    assert.are.equal('runtime_policy', sum1.reason)

    -- 2. Graph worktree node
    assert.is_true((ctrl.permissions:set_mode('supervised', true)))
    local ok_g, err_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-p0-1a',
      revision = 1,
      objective = 'Readonly during confirm',
      max_concurrency = 1,
      default_runtime = 'r2_p0_1_nr',
      nodes = { { id = 'n1', type = 'agent', title = 'N1', task = 'work', isolation = 'worktree', max_attempts = 1 } },
      edges = {},
    })
    assert.is_true(ok_g, tostring(err_g))
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    assert.are.equal(0, starts)
  end)

  it('R2 P0-1b: switching to readonly WHILE worktree executes refuses applying changes to live workspace', function()
    local root = mkrepo()
    track(root)
    local finish_cb = nil
    Runtime.register({
      id = 'r2_p0_1_wt',
      label = 'R2 Late Readonly',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/late_mut.txt', 'should not land in live\n')
        finish_cb = cbs.on_done
        return { id = 'r2_p0_1_wt', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'ask',
      runtime = { default = 'r2_p0_1_wt' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-p0-1b',
      revision = 1,
      objective = 'Late readonly blocks apply',
      max_concurrency = 1,
      default_runtime = 'r2_p0_1_wt',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write late_mut.txt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'late_mut.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(3000, function() return finish_cb ~= nil end, 10))
    -- Switch to readonly WHILE worktree is running!
    ctrl.permissions:set_mode('readonly', true)
    finish_cb({ status = 'completed', text = 'wrote late_mut.txt' })
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    assert.are.equal('blocked', ctrl.graph_engine:run().state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/late_mut.txt'))
  end)

  it('R2 P0-2a: Graph A stopped -> Graph B started -> delayed Graph A callback does NOT destroy Graph B cancel handle or worktree', function()
    local root = mkrepo()
    track(root)
    local runs = {}
    Runtime.register({
      id = 'r2_p0_2_g',
      label = 'R2 Graph Race',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        local rec = { cwd = task.cwd, on_done = cbs.on_done, cancels = 0 }
        table.insert(runs, rec)
        return {
          id = 'r2_p0_2_g',
          ok = true,
          cancel = function() rec.cancels = rec.cancels + 1 end,
        }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), { runtime = { default = 'r2_p0_2_g' } })
    track(dirs)

    local function make_g(gid)
      return {
        version = 1,
        graph_id = gid,
        revision = 1,
        objective = gid,
        max_concurrency = 1,
        default_runtime = 'r2_p0_2_g',
        nodes = { { id = 'n1', type = 'agent', title = 'N1', task = 'work', isolation = 'worktree' } },
        edges = {},
      }
    end

    assert.is_true(ctrl.graph_engine:start(make_g('G-A')))
    assert.is_true(vim.wait(3000, function() return #runs == 1 end, 10))
    local run_a = runs[1]

    -- Stop Graph A and immediately start Graph B
    assert.is_true(ctrl.graph_engine:stop('stop A'))
    assert.are.equal(1, run_a.cancels)
    assert.is_true(ctrl.graph_engine:start(make_g('G-B')))
    assert.is_true(vim.wait(3000, function() return #runs == 2 end, 10))
    local run_b = runs[2]

    -- Delayed Graph A callback arrives while Graph B is active!
    run_a.on_done({ status = 'completed', text = 'late A' })
    vim.wait(150, function() return false end, 20)

    -- Graph B's cancel handle & worktree MUST STILL BE OWNED & ACTIVE!
    local b_id = ctrl.graph_engine._active_batch_id
    assert.is_not_nil(b_id)
    local b_obj = ctrl.graph_engine._batches[b_id]
    assert.is_not_nil(b_obj)
    assert.is_not_nil(b_obj.handles.n1)
    assert.is_not_nil(b_obj.worktrees.n1)

    -- Stopping Graph B MUST cancel Graph B's runtime handle and clean up Graph B's worktree!
    assert.is_true(ctrl.graph_engine:stop('stop B'))
    assert.are.equal(1, run_b.cancels)
    assert.is_nil(vim.uv.fs_lstat(run_b.cwd))
  end)

  it('R2 P0-2b: single external task stopped -> new task started -> delayed old callback does NOT wipe new task cancel_fn', function()
    local root = mkrepo()
    track(root)
    local calls = {}
    Runtime.register({
      id = 'r2_p0_2_s',
      label = 'R2 Single Race',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        local rec = { on_done = cbs.on_done, cancels = 0 }
        table.insert(calls, rec)
        return {
          id = 'r2_p0_2_s',
          ok = true,
          cancel = function() rec.cancels = rec.cancels + 1 end,
        }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), { runtime = { default = 'r2_p0_2_s' } })
    track(dirs)

    ctrl:submit('Task 1')
    assert.is_true(vim.wait(3000, function() return #calls == 1 end, 10))
    local c1 = calls[1]

    -- Stop Task 1 and immediately start Task 2
    ctrl:stop('stop 1')
    assert.are.equal(1, c1.cancels)
    ctrl:submit('Task 2')
    assert.is_true(vim.wait(3000, function() return #calls == 2 end, 10))
    local c2 = calls[2]

    -- Delayed Task 1 callback fires!
    c1.on_done({ status = 'cancelled', text = 'late 1' })
    vim.wait(150, function() return false end, 20)

    -- Task 2's cancel_fn MUST still be intact and stopping Task 2 MUST cancel c2!
    assert.is_not_nil(ctrl.cancel_fn)
    ctrl:stop('stop 2')
    assert.are.equal(1, c2.cancels)
  end)

  it('R2 P0-3: Worktree.snapshot/create NEVER copies outside files via untracked symlinks or protected files into worktree', function()
    local root = mkrepo()
    local outside_dir = vim.fn.tempname() .. '-ext-secret'
    vim.fn.mkdir(outside_dir, 'p')
    track(root, outside_dir)
    util.write_file(outside_dir .. '/external.txt', 'EXTERNAL_TEST_DATA\n')
    util.write_file(root .. '/.env', 'SECRET_TOKEN=do_not_snapshot\n')
    -- Untracked symlink inside workspace pointing outside workspace!
    assert.is_true(vim.uv.fs_symlink(outside_dir .. '/external.txt', root .. '/leak_link.txt'))

    local wt = Worktree.create(root, {
      ws_opts = { protected_globs = config.defaults().auto.protected_globs },
    })
    assert.is_not_nil(wt)
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/leak_link.txt'))
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/.env'))
    wt:cleanup()
  end)

  it('R2 P0-4: runtime.share_ledger = false strictly prevents Project Ledger & Research Ledger leakage into external runtime prompts', function()
    local root = mkrepo()
    track(root)
    local seen_prompt = nil
    Runtime.register({
      id = 'r2_p0_4',
      label = 'R2 Ledger Privacy',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        seen_prompt = task.prompt
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r2_p0_4', ok = true, cancel = function() end }
      end,
    })

    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r2_p0_4', share_ledger = false, share_experiments = false },
      research = { enabled = true, evidence_ledger = true },
    })
    track(dirs)
    -- Seed confidential dummy text into BOTH Project Ledger & Research Ledger
    ctrl.ledger:ensure()
    ctrl.ledger:update_sections('goals', { ['Goal'] = 'PRIVATE_LEDGER_SECRET_TOKEN_991' })
    local RL = require('coagent.agent.research_ledger')
    RL.upsert(ctrl.ledger, 'evidence', {
      id = 'EV-001',
      title = 'PRIVATE_RESEARCH_SECRET_992',
      kind = 'experiment',
      summary = 'PRIVATE_RESEARCH_SECRET_992',
    })

    local done = false
    ctrl.events:on('done', function() done = true end)
    ctrl:submit('Inspect base.txt only')
    assert.is_true(vim.wait(3000, function() return done end, 10))
    assert.is_not_nil(seen_prompt)
    assert.is_nil(seen_prompt:find('PRIVATE_LEDGER_SECRET_TOKEN_991', 1, true))
    assert.is_nil(seen_prompt:find('PRIVATE_RESEARCH_SECRET_992', 1, true))

    -- Also verify explicit `opts.share_ledger = false` overrides config `share_ledger = true`!
    local pkt = Runtime.build_context_packet(ctrl, 'Hello', {
      share_ledger = false,
      structured_context = { ledger_digest = 'PRIVATE_LEDGER_SECRET_TOKEN_991' },
    })
    assert.is_nil(pkt.prompt:find('PRIVATE_LEDGER_SECRET_TOKEN_991', 1, true))
  end)

  it('R2 P1-1: unverified worktree edits (no verification specs) are NEVER adopted into live workspace when verification fails/is unverified', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r2_p1_1',
      label = 'R2 Unverified',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/unverified.txt', 'unverified edit\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'edited unverified.txt' }) end)
        return { id = 'r2_p1_1', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      graph = { max_replans = 0 },
      runtime = { default = 'r2_p1_1' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-p1-1',
      revision = 1,
      objective = 'Reject unverified edits',
      max_concurrency = 1,
      default_runtime = 'r2_p1_1',
      nodes = {
        { id = 'u1', type = 'agent', title = 'U1', task = 'edit without verification', isolation = 'worktree', max_attempts = 1 },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('unverified', r.node_last_result.u1.verification_status)
    assert.is_false(r.node_last_result.u1.adopted)
    assert.is_nil(vim.uv.fs_lstat(root .. '/unverified.txt'))
  end)

  it('R2 P1-2: GraphEngine:stop() while waiting on external-context confirmation leaves pending_approval == nil and 0 leaked aux cancels', function()
    local root = mkrepo()
    track(root)
    local starts = 0
    Runtime.register({
      id = 'r2_p1_2',
      label = 'R2 Approval Stop',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        starts = starts + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r2_p1_2', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r2_p1_2', confirm_external_context = true },
    })
    track(dirs)
    local saw_prompt = false
    ctrl.events:on('approval_request', function() saw_prompt = true end)

    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-p1-2',
      revision = 1,
      objective = 'Stop during approval wait',
      max_concurrency = 1,
      default_runtime = 'r2_p1_2',
      nodes = { { id = 'n1', type = 'agent', title = 'N1', task = 'work', isolation = 'worktree' } },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(3000, function() return saw_prompt and ctrl.pending_approval ~= nil end, 10))

    assert.is_true(ctrl.graph_engine:stop('abort during approval'))
    vim.wait(150, function() return ctrl.pending_approval == nil and next(ctrl._aux_cancels or {}) == nil end, 10)
    assert.is_nil(ctrl.pending_approval)
    assert.are.equal(0, vim.tbl_count(ctrl._aux_cancels or {}))
    assert.are.equal(0, starts)
  end)

  it('R2 P1-3: deleting a tracked >10MB file inside a Git worktree is accurately detected in deleted_files', function()
    local root = mkrepo()
    track(root)
    -- Commit an 11MB tracked binary file into the repository
    local chunk = string.rep('B', 1024 * 1024)
    local fd = assert(io.open(root .. '/large_tracked.bin', 'wb'))
    for _ = 1, 11 do
      fd:write(chunk)
    end
    fd:close()
    vim.system({ 'git', 'add', 'large_tracked.bin' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '-q', '-m', 'add large tracked file' }, { cwd = root }):wait()

    local wt = assert(Worktree.create(root))
    assert.is_true(os.remove(wt.dir .. '/large_tracked.bin') == true)
    local ch = Worktree.changes(wt)
    assert.is_false(ch.truncated)
    assert.is_true(vim.tbl_contains(ch.deleted_files, 'large_tracked.bin'))
    wt:cleanup()
  end)

  it('R2 P1-4: worktree execution honors Runtime Routing selection instead of reverting to default_runtime', function()
    local root = mkrepo()
    track(root)
    local default_calls, alt_calls = 0, 0
    Runtime.register({
      id = 'r2_rt_default',
      label = 'Default RT',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = false },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        default_calls = default_calls + 1
        util.write_file(task.cwd .. '/routed.txt', 'from default\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'default' }) end)
        return { id = 'r2_rt_default', ok = true, cancel = function() end }
      end,
    })
    Runtime.register({
      id = 'r2_rt_alt',
      label = 'Selected Alt RT',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        alt_calls = alt_calls + 1
        util.write_file(task.cwd .. '/routed.txt', 'from alt\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'alt' }) end)
        return { id = 'r2_rt_alt', ok = true, cancel = function() end }
      end,
    })

    -- Stub ExecutionRouter.select_runtime to pick `r2_rt_alt`!
    local ExecRouter = require('coagent.agent.execution_router')
    local orig_select = ExecRouter.select_runtime
    ExecRouter.select_runtime = function()
      return { runtime_id = 'r2_rt_alt', reason = 'test_routed_alt' }
    end

    local ok_run, run_err = pcall(function()
      local ctrl, dirs = make_ctrl(root, Mock.new({}), {
        runtime = { default = 'r2_rt_default' },
      })
      track(dirs)
      local ok_g = ctrl.graph_engine:start({
        version = 1,
        graph_id = 'G-r2-p1-4',
        revision = 1,
        objective = 'Honor routed runtime in worktree',
        max_concurrency = 1,
        default_runtime = 'r2_rt_default',
        nodes = {
          {
            id = 'n1',
            type = 'agent',
            title = 'Routed Worktree Node',
            task = 'write routed.txt',
            isolation = 'worktree',
            verification = { { type = 'artifact', path = 'routed.txt' } },
          },
        },
        edges = {},
      })
      assert.is_true(ok_g)
      assert.is_true(vim.wait(4000, function()
        local r = ctrl.graph_engine:run()
        return r and r.state == 'completed'
      end, 15))
      assert.are.equal(1, alt_calls)
      assert.are.equal(0, default_calls)
      assert.are.equal('from alt\n', util.read_file(root .. '/routed.txt'))
    end)
    ExecRouter.select_runtime = orig_select
    assert.is_true(ok_run, tostring(run_err))
  end)

  it('R2 P1-5: detects and surfaces rollback failures in both Worktree.apply_to_live() and multi-branch GraphEngine adoption', function()
    local root = mkrepo({ ['a.txt'] = 'orig_a\n', ['b.txt'] = 'orig_b\n' })
    track(root)

    -- 1. Direct Worktree.apply_to_live rollback failure (rollback write fails!)
    local wt = assert(Worktree.create(root))
    util.write_file(wt.dir .. '/a.txt', 'new_a\n')
    util.write_file(wt.dir .. '/b.txt', 'new_b\n')
    local writes = 0
    local ok_a, err_a, meta_a = Worktree.apply_to_live(wt, nil, {
      backup = false,
      write_fn = function(path, data)
        writes = writes + 1
        if writes == 2 then
          return false, 'disk full'
        end
        local fd = io.open(path, 'wb')
        if not fd then return false end
        fd:write(data); fd:close()
        return true
      end,
      rollback_write_fn = function()
        return false, 'injected rollback EIO'
      end,
    })
    assert.is_false(ok_a)
    assert.is_truthy(tostring(err_a):find('rollback_incomplete', 1, true))
    assert.is_false(meta_a.rollback_ok)
    assert.is_true(#(meta_a.rollback_errors or {}) >= 1)
    wt:cleanup()

    -- Restore a.txt and test multi-branch GraphEngine rollback failure surfacing!
    util.write_file(root .. '/a.txt', 'orig_a\n')
    Runtime.register({
      id = 'r2_p1_5',
      label = 'R2 Rollback Failure',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        local fname = task.graph_node_id == 'n1' and 'a.txt' or 'b.txt'
        util.write_file(task.cwd .. '/' .. fname, 'updated_' .. fname .. '\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'wrote ' .. fname }) end)
        return { id = 'r2_p1_5', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), { runtime = { default = 'r2_p1_5' } })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r2-p1-5',
      revision = 1,
      objective = 'Surface rollback failure',
      max_concurrency = 2,
      default_runtime = 'r2_p1_5',
      nodes = {
        { id = 'n1', type = 'agent', title = 'N1', task = 'edit a.txt', isolation = 'worktree', verification = { { type = 'artifact', path = 'a.txt' } } },
        { id = 'n2', type = 'agent', title = 'N2', task = 'edit b.txt', isolation = 'worktree', verification = { { type = 'artifact', path = 'b.txt' } } },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    local run = ctrl.graph_engine:run()
    local gwrites = 0
    run._test_write_fn = function(path, data)
      gwrites = gwrites + 1
      if gwrites == 2 then
        return false, 'simulated 2nd branch write failure'
      end
      local fd = io.open(path, 'wb')
      if not fd then return false end
      fd:write(data); fd:close()
      return true
    end
    run._test_rollback_write_fn = function()
      return false, 'simulated rollback failure'
    end
    assert.is_true(vim.wait(5000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'blocked'
    end, 20))
    local final_r = ctrl.graph_engine:run()
    assert.is_true(final_r.rollback_failed)
    assert.is_true(#(final_r.rollback_errors or {}) >= 1)
    assert.is_truthy(tostring(final_r.stop_reason):find('CRITICAL', 1, true))
  end)

  -- =========================================================================
  -- ROUND-3 INDEPENDENT REVIEW REGRESSION TESTS (3 P0 + 2 P1)
  -- =========================================================================

  it('R3 P0-1a: share_ledger = false blocks Ledger leakage across TaskDirector, PromptDirector, and FinalCheck/Supervisor', function()
    local root = mkrepo()
    track(root)
    local seen_prompts = {}
    Runtime.register({
      id = 'r3_p0_1a',
      label = 'R3 Director Privacy',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        table.insert(seen_prompts, tostring(task.prompt or ''))
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            text = '{"decision":"single_task","reason":"simple","nodes":[],"edges":[]}',
          })
        end)
        return { id = 'r3_p0_1a', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r3_p0_1a', share_ledger = false, share_experiments = false },
    })
    track(dirs)
    ctrl.ledger:ensure()
    ctrl.ledger:update_sections('goals', { ['Goal'] = 'SECRET_LEDGER_GOAL_999' })
    ctrl.ledger:update_sections('status', { ['Current'] = 'SECRET_LEDGER_SUMMARY_999' })

    -- 1. FinalCheck.ledger_goal_context must return nil when share_ledger = false
    local FinalCheck = require('coagent.agent.final_check')
    assert.is_nil(FinalCheck.ledger_goal_context(ctrl))

    -- 2. PromptDirector.build_context must NOT include Ledger content
    local PromptDirector = require('coagent.agent.prompt_director')
    local pd_ctx = PromptDirector.build_context(ctrl, 'Refactor foo', {})
    assert.is_nil(tostring(pd_ctx):find('SECRET_LEDGER_GOAL_999', 1, true))
    assert.is_nil(tostring(pd_ctx):find('SECRET_LEDGER_SUMMARY_999', 1, true))

    -- 3. TaskDirector.generate via external runtime must NOT leak Ledger content into prompt
    local TaskDirector = require('coagent.agent.task_director')
    local done_td = false
    local async = require('coagent.core.async')
    async.run(function()
      TaskDirector.generate(ctrl, ctrl.gen, 'Implement a small feature', {})
      done_td = true
    end)
    assert.is_true(vim.wait(4000, function() return done_td end, 15))
    assert.is_true(#seen_prompts >= 1)
    for _, p in ipairs(seen_prompts) do
      assert.is_nil(p:find('SECRET_LEDGER_GOAL_999', 1, true))
      assert.is_nil(p:find('SECRET_LEDGER_SUMMARY_999', 1, true))
    end
  end)

  it('R3 P0-1b: toggling share_ledger = false DURING external-context approval wait strips Ledger before sending (single & graph)', function()
    local root = mkrepo()
    track(root)
    local seen_prompts = {}
    Runtime.register({
      id = 'r3_p0_1b',
      label = 'R3 Dynamic Privacy',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        table.insert(seen_prompts, tostring(task.prompt or ''))
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r3_p0_1b', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r3_p0_1b', confirm_external_context = true, share_ledger = true },
    })
    track(dirs)
    ctrl.ledger:ensure()
    ctrl.ledger:update_sections('goals', { ['Goal'] = 'DYNAMIC_SECRET_LEDGER_777' })

    ctrl.events:on('approval_request', function(item)
      vim.schedule(function()
        -- User disables share_ledger WHILE approval prompt is pending, then approves!
        ctrl.config.runtime.share_ledger = false
        ctrl:approve(item.id, { action = 'approve' })
      end)
    end)

    -- 1. Single external runtime task
    local done1 = false
    ctrl.events:on('done', function() done1 = true end)
    ctrl:submit('Check status')
    assert.is_true(vim.wait(4000, function() return done1 end, 15))
    assert.are.equal(1, #seen_prompts)
    assert.is_nil(seen_prompts[1]:find('DYNAMIC_SECRET_LEDGER_777', 1, true))

    -- 2. Graph worktree batch (reset share_ledger = true before start, toggle false during confirm)
    ctrl.config.runtime.share_ledger = true
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r3-p0-1b',
      revision = 1,
      objective = 'Dynamic privacy in graph',
      max_concurrency = 1,
      default_runtime = 'r3_p0_1b',
      nodes = { { id = 'n1', type = 'agent', title = 'N1', task = 'check', isolation = 'worktree' } },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 15))
    assert.are.equal(2, #seen_prompts)
    assert.is_nil(seen_prompts[2]:find('DYNAMIC_SECRET_LEDGER_777', 1, true))
  end)

  it('R3 P0-1c: global share_ledger = false and share_experiments = false CANNOT be overridden by caller opts', function()
    local root = mkrepo()
    track(root)
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'native', share_ledger = false, share_experiments = false },
    })
    track(dirs)
    ctrl.ledger:ensure()
    ctrl.ledger:update_sections('goals', { ['Goal'] = 'OVERRIDE_SECRET_GOAL_888' })
    if ctrl.experiments and ctrl.experiments.start then
      ctrl.experiments:start({ command = 'python OVERRIDE_SECRET_EXP_888.py' })
    end

    local packet = Runtime.build_context_packet(ctrl, 'Do work', {
      share_ledger = true,
      share_experiments = true,
      structured_context = {
        ledger_digest = 'OVERRIDE_SECRET_GOAL_888',
        research_digest = 'OVERRIDE_SECRET_RESEARCH_888',
      },
    })
    assert.is_nil(tostring(packet.prompt):find('OVERRIDE_SECRET_GOAL_888', 1, true))
    assert.is_nil(tostring(packet.prompt):find('OVERRIDE_SECRET_RESEARCH_888', 1, true))
    assert.is_nil(tostring(packet.prompt):find('OVERRIDE_SECRET_EXP_888', 1, true))
    assert.are.same({}, packet.shared_sources or {})
  end)

  it('R3 P0-2a: Git-tracked (and dirty) .env protected file is scrubbed from worktree and NOT reported as deleted', function()
    local root = mkrepo({ ['.env'] = 'TRACKED_SECRET=abc123\n' })
    track(root)
    -- Also dirty the tracked .env to verify post-apply scrubbing!
    util.write_file(root .. '/.env', 'TRACKED_SECRET=dirty456\n')

    local wt = assert(Worktree.create(root, {
      ws_opts = { protected_globs = config.defaults().auto.protected_globs },
    }))
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/.env'))
    local ch = Worktree.changes(wt)
    assert.are.same({}, ch.changed_files)
    assert.are.same({}, ch.deleted_files)
    wt:cleanup()
  end)

  it('R3 P0-2b: custom ws_opts.protected_globs excludes tracked/untracked files from worktree AND blocks apply_to_live', function()
    local root = mkrepo({ ['custom_secret.txt'] = 'CUSTOM_TRACKED_SECRET\n' })
    track(root)
    util.write_file(root .. '/sub/custom_secret.txt', 'CUSTOM_UNTRACKED_SECRET\n')

    local custom_ws_opts = { protected_globs = { '**/custom_secret.txt' } }
    local wt = assert(Worktree.create(root, { ws_opts = custom_ws_opts }))
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/custom_secret.txt'))
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/sub/custom_secret.txt'))

    -- Even if a misbehaving runtime creates custom_secret.txt inside wt, apply_to_live refuses it
    -- using handle.ws_opts even when caller does not re-pass opts.ws_opts!
    util.write_file(wt.dir .. '/custom_secret.txt', 'OVERWRITE_SECRET\n')
    local ok_a, err_a = Worktree.apply_to_live(wt)
    assert.is_false(ok_a)
    assert.is_truthy(tostring(err_a):find('protected', 1, true))
    assert.are.equal('CUSTOM_TRACKED_SECRET\n', util.read_file(root .. '/custom_secret.txt'))
    wt:cleanup()
  end)

  it('R3 P0-3a: node.readonly = true denies mutating verification commands AND refuses adopting misbehaving runtime edits', function()
    local root = mkrepo()
    track(root)
    -- (a) Mutating verification command on a node.readonly = true node must be DENIED
    Runtime.register({
      id = 'r3_p0_3a_clean',
      label = 'R3 Node RO Clean',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'read-only analysis' }) end)
        return { id = 'r3_p0_3a_clean', ok = true, cancel = function() end }
      end,
    })
    local ctrl1, dirs1 = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'sh' } } },
      runtime = { default = 'r3_p0_3a_clean' },
    })
    track(dirs1)
    local ok_g1 = ctrl1.graph_engine:start({
      version = 1,
      graph_id = 'G-r3-p0-3a-ver',
      revision = 1,
      objective = 'Node readonly denies mutating verify command',
      max_concurrency = 1,
      default_runtime = 'r3_p0_3a_clean',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'RO Verify',
          task = 'inspect only',
          readonly = true,
          isolation = 'worktree',
          max_attempts = 1,
          verification = {
            { type = 'command', command = "sh -c 'echo bad > ro_mutated.txt'" },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g1)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl1.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r1 = ctrl1.graph_engine:run()
    assert.are_not.equal('completed', r1.state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/ro_mutated.txt'))

    -- (b) Misbehaving runtime mutating files inside a node.readonly = true worktree is REFUSED live adoption!
    Runtime.register({
      id = 'r3_p0_3a_rogue',
      label = 'R3 Node RO Rogue',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/rogue_ro.txt', 'must not land in live\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'mutated despite readonly' }) end)
        return { id = 'r3_p0_3a_rogue', ok = true, cancel = function() end }
      end,
    })
    local ctrl2, dirs2 = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root } },
      runtime = { default = 'r3_p0_3a_rogue' },
    })
    track(dirs2)
    local ok_g2 = ctrl2.graph_engine:start({
      version = 1,
      graph_id = 'G-r3-p0-3a-rogue',
      revision = 1,
      objective = 'Node readonly blocks live adoption',
      max_concurrency = 1,
      default_runtime = 'r3_p0_3a_rogue',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'RO Rogue',
          task = 'inspect only',
          readonly = true,
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'rogue_ro.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g2)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl2.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r2 = ctrl2.graph_engine:run()
    assert.are.equal('blocked', r2.state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/rogue_ro.txt'))
  end)

  it('R3 P0-3b: tightening project_policies.allow_external = false mid-run blocks live adoption (LATE_POLICY)', function()
    local root = mkrepo()
    track(root)
    local finish_cb = nil
    Runtime.register({
      id = 'r3_p0_3b',
      label = 'R3 Late Policy',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/late_pol.txt', 'must not land after policy block\n')
        finish_cb = cbs.on_done
        return { id = 'r3_p0_3b', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root } },
      runtime = { default = 'r3_p0_3b' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r3-p0-3b',
      revision = 1,
      objective = 'Late policy blocks apply',
      max_concurrency = 1,
      default_runtime = 'r3_p0_3b',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write late_pol.txt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'late_pol.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(3000, function() return finish_cb ~= nil end, 10))
    -- Disallow external runtimes for this workspace WHILE worktree is running!
    ctrl.config.runtime.project_policies = {
      [root] = { allow_external = false },
    }
    finish_cb({ status = 'completed', text = 'wrote late_pol.txt' })
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('blocked', r.state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/late_pol.txt'))
  end)

  it('R3 P1-1a: 405-file Git repo has ZERO false live conflicts and applies file #405 cleanly', function()
    local extra = {}
    for i = 1, 405 do
      extra[string.format('f_%03d.txt', i)] = string.format('content %d\n', i)
    end
    local root = mkrepo(extra)
    track(root)

    local wt = assert(Worktree.create(root))
    util.write_file(wt.dir .. '/f_405.txt', 'updated content 405\n')
    local ch = Worktree.changes(wt)
    assert.is_false(ch.truncated)
    assert.are.same({ 'f_405.txt' }, ch.changed_files)
    assert.are.same({}, ch.deleted_files)

    local conflicts, unsaved = Worktree.check_live_conflicts(wt, ch)
    assert.are.same({}, conflicts)
    assert.are.same({}, unsaved)

    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))
    assert.are.equal('updated content 405\n', util.read_file(root .. '/f_405.txt'))
    wt:cleanup()
  end)

  it('R3 P1-1b: 11MB tracked file modified AND committed inside worktree is detected and applied cleanly', function()
    local root = mkrepo()
    track(root)
    local chunk = string.rep('A', 1024 * 1024)
    local orig_11mb = string.rep(chunk, 11)
    util.write_file(root .. '/big.bin', orig_11mb)
    vim.system({ 'git', 'add', 'big.bin' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '-m', 'add 11mb file' }, { cwd = root }):wait()

    local wt = assert(Worktree.create(root))
    local mod_11mb = 'B' .. orig_11mb:sub(2)
    util.write_file(wt.dir .. '/big.bin', mod_11mb)
    -- Commit the modification INSIDE the worktree!
    vim.system({ 'git', 'add', 'big.bin' }, { cwd = wt.dir }):wait()
    vim.system({ 'git', 'commit', '-m', 'modify 11mb inside wt' }, { cwd = wt.dir }):wait()

    local ch = Worktree.changes(wt)
    assert.is_false(ch.truncated)
    assert.are.same({ 'big.bin' }, ch.changed_files)
    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))
    local live_data = util.read_file(root .. '/big.bin')
    assert.are.equal(#mod_11mb, #live_data)
    assert.are.equal('B', live_data:sub(1, 1))
    wt:cleanup()
  end)

  it('R3 P1-2: artifacts generated by verification commands are included in Worktree.changes and adopted into live workspace', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r3_p1_2',
      label = 'R3 Post-Verify Diff',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/out.txt', 'runtime output\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'wrote out.txt' }) end)
        return { id = 'r3_p1_2', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'sh' } } },
      runtime = { default = 'r3_p1_2' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r3-p1-2',
      revision = 1,
      objective = 'Adopt verification-generated artifacts',
      max_concurrency = 1,
      default_runtime = 'r3_p1_2',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'Build & Verify',
          task = 'write out.txt',
          isolation = 'worktree',
          verification = {
            { type = 'command', command = "sh -c 'echo verified_artifact > generated.txt'" },
            { type = 'artifact', path = 'generated.txt' },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 15))
    assert.are.equal('runtime output\n', util.read_file(root .. '/out.txt'))
    assert.are.equal('verified_artifact\n', util.read_file(root .. '/generated.txt'))
  end)

  -- =========================================================================
  -- ROUND-4 BOUNDARY CONDITION REGRESSION TESTS (1 P0 + 3 P1)
  -- =========================================================================

  it('R4 P0-1: switching to readonly DURING verification command approval wait prevents tool.run() execution itself', function()
    local root = mkrepo()
    local marker = vim.fn.tempname() .. '-verify-exec-marker'
    track(root, marker)
    Runtime.register({
      id = 'r4_p0_1',
      label = 'R4 Verify Approval RO',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/out.txt', 'ok\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'done' }) end)
        return { id = 'r4_p0_1', ok = true, cancel = function() end }
      end,
    })
    -- supervised mode triggers approval prompt for `sh -c ...` verification command
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'supervised',
      runtime = { default = 'r4_p0_1' },
    })
    track(dirs)
    ctrl.events:on('approval_request', function(item)
      vim.schedule(function()
        -- Switch permissions to readonly WHILE verification approval prompt is open, then approve!
        ctrl.permissions:set_mode('readonly', true)
        ctrl:approve(item.id, { action = 'approve' })
      end)
    end)

    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r4-p0-1',
      revision = 1,
      objective = 'Verify approval rechecks readonly before tool.run',
      max_concurrency = 1,
      default_runtime = 'r4_p0_1',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'edit out.txt',
          isolation = 'worktree',
          max_attempts = 1,
          verification = {
            { type = 'command', command = string.format("sh -c 'echo ran > %s'", marker) },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    -- Verification command MUST NOT have executed at all!
    assert.is_nil(vim.uv.fs_lstat(marker))
    assert.is_nil(vim.uv.fs_lstat(root .. '/out.txt'))
    local nres = r.node_last_result and r.node_last_result.n1
    assert.is_not_nil(nres)
    assert.are.equal('failed', nres.verification_status)
    local found_126 = false
    for _, ev in ipairs(nres.evidence or {}) do
      if ev.type == 'command_result' and ev.exit_code == 126 and ev.ok == false then
        found_126 = true
      end
    end
    assert.is_true(found_126)
  end)

  it('R4 P1-1a: renaming and committing a file inside a Git worktree deletes old path and creates new path in live (no duplication)', function()
    local root = mkrepo({ ['old.txt'] = 'rename me\n' })
    track(root)

    local wt = assert(Worktree.create(root))
    vim.system({ 'git', 'mv', 'old.txt', 'renamed.txt' }, { cwd = wt.dir }):wait()
    vim.system({ 'git', 'commit', '-m', 'rename old to renamed' }, { cwd = wt.dir }):wait()

    local ch = Worktree.changes(wt)
    assert.is_false(ch.truncated)
    assert.are.same({ 'renamed.txt' }, ch.changed_files)
    assert.are.same({ 'old.txt' }, ch.deleted_files)

    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))
    assert.is_nil(vim.uv.fs_lstat(root .. '/old.txt'))
    assert.are.equal('rename me\n', util.read_file(root .. '/renamed.txt'))
    wt:cleanup()
  end)

  it('R4 P1-1b: mode-only change (chmod +x) inside a Git worktree is detected and applied to live workspace', function()
    local root = mkrepo({ ['script.sh'] = '#!/bin/sh\necho hi\n' })
    track(root)
    -- Ensure initial file is non-executable (0644)
    vim.uv.fs_chmod(root .. '/script.sh', tonumber('644', 8))
    vim.system({ 'git', 'add', 'script.sh' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '--allow-empty', '-m', 'ensure 0644' }, { cwd = root }):wait()

    local wt = assert(Worktree.create(root))
    vim.uv.fs_chmod(wt.dir .. '/script.sh', tonumber('755', 8))

    local ch = Worktree.changes(wt)
    assert.is_false(ch.truncated)
    assert.are.same({ 'script.sh' }, ch.changed_files)

    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))
    local st = vim.uv.fs_lstat(root .. '/script.sh')
    assert.is_not_nil(st)
    assert.are.equal(1, math.floor(st.mode / 64) % 2)
    wt:cleanup()
  end)

  it('R4 P1-2: explicitly verified .gitignore artifact IS adopted into live while unrequested ignored scratch files are NOT', function()
    local root = mkrepo({ ['.gitignore'] = 'ignored_out/\n' })
    track(root)
    Runtime.register({
      id = 'r4_p1_2',
      label = 'R4 Ignored Artifact',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/out.txt', 'code\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r4_p1_2', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'sh' } } },
      runtime = { default = 'r4_p1_2' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r4-p1-2',
      revision = 1,
      objective = 'Adopt explicit gitignored artifact only',
      max_concurrency = 1,
      default_runtime = 'r4_p1_2',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'Eval',
          task = 'run eval',
          isolation = 'worktree',
          verification = {
            { type = 'command', command = "sh -c 'mkdir -p ignored_out && echo {\"acc\":0.95} > ignored_out/report.json && echo scratch > ignored_out/junk.tmp'" },
            { type = 'artifact', path = 'ignored_out/report.json' },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 15))
    assert.are.equal('code\n', util.read_file(root .. '/out.txt'))
    assert.is_truthy(tostring(util.read_file(root .. '/ignored_out/report.json')):find('0.95', 1, true))
    -- Unrequested ignored scratch file MUST NOT be blindly copied!
    assert.is_nil(vim.uv.fs_lstat(root .. '/ignored_out/junk.tmp'))
  end)

  it('R4 P1-3: Git-tracked protected file inside SKIP_DIRS (build/private.txt) IS scrubbed from worktree and NOT reported deleted', function()
    local root = mkrepo({ ['build/private.txt'] = 'SECRET_INSIDE_BUILD_DIR\n' })
    track(root)

    local wt = assert(Worktree.create(root, {
      ws_opts = { protected_globs = { '**/private.txt' } },
    }))
    assert.is_nil(vim.uv.fs_lstat(wt.dir .. '/build/private.txt'))
    local ch = Worktree.changes(wt)
    assert.are.same({}, ch.changed_files)
    assert.are.same({}, ch.deleted_files)
    wt:cleanup()
  end)

  -- =========================================================================
  -- ROUND-5 REGRESSION TESTS (File Mode + 5 Orchestration P1 Fixes)
  -- =========================================================================

  it('R5 FM-1: editing an existing 0600 file preserves 0600 mode (and chmod +x on 0600 becomes 0700, never 0755)', function()
    local root = mkrepo({ ['secret_cfg.txt'] = 'v1\n', ['priv.sh'] = '#!/bin/sh\necho 1\n' })
    track(root)
    assert.is_truthy(vim.uv.fs_chmod(root .. '/secret_cfg.txt', tonumber('600', 8)))
    assert.is_truthy(vim.uv.fs_chmod(root .. '/priv.sh', tonumber('600', 8)))

    local wt = assert(Worktree.create(root))
    -- 1. Content-only edit on 0600 file MUST keep 0600!
    util.write_file(wt.dir .. '/secret_cfg.txt', 'v2\n')
    -- 2. Adding +x on a 0600 file MUST keep group/other bits 0 (-> 0700, never 0755!)
    vim.uv.fs_chmod(wt.dir .. '/priv.sh', tonumber('755', 8))

    local ch = Worktree.changes(wt)
    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))

    local st1 = vim.uv.fs_lstat(root .. '/secret_cfg.txt')
    assert.are.equal(tonumber('600', 8), st1.mode % 512)
    assert.are.equal('v2\n', util.read_file(root .. '/secret_cfg.txt'))

    local st2 = vim.uv.fs_lstat(root .. '/priv.sh')
    assert.are.equal(tonumber('700', 8), st2.mode % 512)
    wt:cleanup()
  end)

  it('R5 FM-2: chmod failure during apply rolls back and fails; chmod failure during rollback reports rollback_ok = false', function()
    local root = mkrepo({ ['script.sh'] = '#!/bin/sh\necho orig\n' })
    track(root)
    vim.uv.fs_chmod(root .. '/script.sh', tonumber('644', 8))
    vim.system({ 'git', 'add', 'script.sh' }, { cwd = root }):wait()
    vim.system({ 'git', 'commit', '--allow-empty', '-m', 'script 644' }, { cwd = root }):wait()

    local wt = assert(Worktree.create(root))
    util.write_file(wt.dir .. '/script.sh', '#!/bin/sh\necho new\n')
    vim.uv.fs_chmod(wt.dir .. '/script.sh', tonumber('755', 8))

    -- (a) chmod fails on apply -> fails closed & rolls back content + mode
    local ok1, err1, meta1 = Worktree.apply_to_live(wt, nil, {
      backup = false,
      chmod_fn = function() return nil, 'EPERM injected' end,
      rollback_chmod_fn = vim.uv.fs_chmod,
    })
    assert.is_false(ok1)
    assert.is_truthy(tostring(err1):find('failed to chmod', 1, true))
    assert.is_true(meta1.rollback_ok)
    assert.are.equal('#!/bin/sh\necho orig\n', util.read_file(root .. '/script.sh'))

    -- (b) chmod fails on BOTH apply AND rollback -> surfaces rollback_ok = false & rollback_errors!
    local ok2, err2, meta2 = Worktree.apply_to_live(wt, nil, {
      backup = false,
      chmod_fn = function() return nil, 'EPERM apply' end,
      rollback_chmod_fn = function() return nil, 'EPERM rollback' end,
    })
    assert.is_false(ok2)
    assert.is_truthy(tostring(err2):find('rollback_incomplete', 1, true))
    assert.is_false(meta2.rollback_ok)
    assert.is_true(#(meta2.rollback_errors or {}) >= 1)
    wt:cleanup()
  end)

  it('R5 P1-1: Evidence Loop STOP and NEED_USER NEVER finish as COMPLETED (both External and Native runtimes)', function()
    local root = mkrepo()
    track(root)
    -- 1. External runtime: edits file without verification + max_attempts = 1 -> EvidenceLoop returns STOP -> FAILED!
    Runtime.register({
      id = 'r5_p1_1_ext',
      label = 'R5 EL External',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/unverified_edit.txt', 'no test run\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'edited file without tests' }) end)
        return { id = 'r5_p1_1_ext', ok = true, cancel = function() end }
      end,
    })
    local ctrl1, dirs1 = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r5_p1_1_ext' },
      evidence_loop = { enabled = true, max_attempts = 1, require_verification_on_edits = true },
    })
    track(dirs1)
    local done1, sum1 = false, nil
    ctrl1.events:on('done', function(s) sum1, done1 = s, true end)
    ctrl1:submit('Edit unverified_edit.txt')
    assert.is_true(vim.wait(4000, function() return done1 end, 15))
    assert.are.equal('FAILED', sum1.state)
    assert.are.equal('evidence_loop_stopped', sum1.reason)
    assert.are.equal('STOP', sum1.evidence_action)

    -- 2. Native runtime: STOP (unverified edit + max_attempts = 1) -> FAILED!
    local ctrl2, dirs2 = make_ctrl(root, Mock.new({
      { content = 'wrote file without verification' },
    }), {
      runtime = { default = 'native' },
      evidence_loop = { enabled = true, max_attempts = 1, require_verification_on_edits = true },
    })
    track(dirs2)
    local done2, sum2 = false, nil
    ctrl2.events:on('done', function(s) sum2, done2 = s, true end)
    ctrl2:submit('Do native work', { require_verification = true })
    assert.is_true(vim.wait(4000, function() return done2 end, 15))
    assert.are.equal('FAILED', sum2.state)
    assert.are.equal('evidence_loop_stopped', sum2.reason)

    -- 3. NEED_USER (permission denial recorded on task) -> FAILED with evidence_loop_need_user!
    local ctrl3, dirs3 = make_ctrl(root, Mock.new({
      { content = 'permission was denied' },
    }), {
      runtime = { default = 'native' },
      evidence_loop = { enabled = true, max_attempts = 2 },
    })
    track(dirs3)
    local done3, sum3 = false, nil
    ctrl3.events:on('done', function(s) sum3, done3 = s, true end)
    local orig_eval = ctrl3._evaluate_evidence_loop
    ctrl3._evaluate_evidence_loop = function(self, gen, t, extra)
      t.denials = 1
      t.evidence_log = {
        { type = 'command_result', provenance = 'deterministic', ok = false, exit_code = 126, summary = 'permission denied by user' },
      }
      return orig_eval(self, gen, t, extra)
    end
    ctrl3:submit('Trigger need user', { require_verification = true })
    assert.is_true(vim.wait(4000, function() return done3 end, 15))
    assert.are.equal('FAILED', sum3.state)
    assert.are.equal('evidence_loop_need_user', sum3.reason)
    assert.are.equal('NEED_USER', sum3.evidence_action)
  end)

  it('R5 P1-2: Worktree usage is recorded ONCE across Graph, Node, Session, and Monthly AND unknown-usage requests increment missing_usage_requests', function()
    local root = mkrepo()
    track(root)
    local Monthly = require('coagent.agent.monthly')
    Runtime.register({
      id = 'r5_p1_2_usage',
      label = 'R5 Usage Runtime',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        if task.graph_node_id == 'n_known' then
          vim.schedule(function()
            cbs.on_done({
              status = 'completed',
              model = 'r5-model',
              text = 'known usage',
              usage = { input_tokens = 60, output_tokens = 40, total_tokens = 100 },
            })
          end)
        else
          vim.schedule(function()
            cbs.on_done({
              status = 'completed',
              model = 'r5-model',
              text = 'unknown usage',
              usage = { unknown = true },
            })
          end)
        end
        return { id = 'r5_p1_2_usage', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r5_p1_2_usage' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r5-p1-2',
      revision = 1,
      objective = 'Usage accounting',
      max_concurrency = 2,
      default_runtime = 'r5_p1_2_usage',
      nodes = {
        { id = 'n_known', type = 'agent', title = 'Known', task = 'k', isolation = 'worktree' },
        { id = 'n_unk', type = 'agent', title = 'Unknown', task = 'u', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 15))
    local run = ctrl.graph_engine:run()
    -- Graph & Node
    assert.are.equal(100, run.usage.tokens)
    assert.are.equal(2, run.usage.requests)
    assert.are.equal(1, run.usage.missing_usage_requests)
    assert.are.equal(100, run.node_usage.n_known.tokens)
    assert.are.equal(1, run.node_usage.n_unk.requests)
    assert.are.equal(1, run.node_usage.n_unk.missing_usage_requests)
    -- Session (EXACTLY once — no double counting!)
    local su = ctrl.session.usage_totals
    assert.are.equal(100, su.tokens)
    assert.are.equal(2, su.requests)
    assert.are.equal(1, su.missing_usage_requests)
    assert.are.equal(100, su.by_runtime.r5_p1_2_usage.tokens)
    assert.are.equal(2, su.by_runtime.r5_p1_2_usage.requests)
    assert.are.equal(1, su.by_runtime.r5_p1_2_usage.missing_usage_requests)
    -- Monthly ledger
    local mdata = Monthly.read(ctrl.config.usage.dir, ctrl:month_period(), { fresh = true })
    assert.is_not_nil(mdata)
    assert.is_not_nil(mdata.by_runtime and mdata.by_runtime.r5_p1_2_usage)
    assert.are.equal(100, mdata.by_runtime.r5_p1_2_usage.tokens)
    assert.are.equal(2, mdata.by_runtime.r5_p1_2_usage.requests)
    assert.are.equal(1, mdata.by_runtime.r5_p1_2_usage.missing_usage_requests)
  end)

  it('R5 P1-3a: parallel graph respects max_total_steps = 1 even when max_concurrency = 2 (starts only 1 runtime)', function()
    local root = mkrepo()
    track(root)
    local starts = 0
    Runtime.register({
      id = 'r5_p1_3a',
      label = 'R5 Step Cap',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        starts = starts + 1
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'step ok' }) end)
        return { id = 'r5_p1_3a', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r5_p1_3a' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r5-p1-3a',
      revision = 1,
      objective = 'Enforce max_total_steps in parallel',
      max_concurrency = 2,
      max_total_steps = 1,
      default_runtime = 'r5_p1_3a',
      nodes = {
        { id = 'n1', type = 'agent', title = 'N1', task = 't1', isolation = 'worktree' },
        { id = 'n2', type = 'agent', title = 'N2', task = 't2', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    assert.are.equal(1, starts)
    assert.are.equal('failed', ctrl.graph_engine:run().state)
  end)

  it('R5 P1-3b: worktree node exceeding budget.max_tokens refuses live adoption and fails the graph', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r5_p1_3b',
      label = 'R5 Node Budget',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/over_budget.txt', 'should not adopt\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            text = 'wrote over_budget.txt',
            usage = { input_tokens = 60, output_tokens = 40, total_tokens = 100 },
          })
        end)
        return { id = 'r5_p1_3b', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r5_p1_3b' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r5-p1-3b',
      revision = 1,
      objective = 'Node max_tokens blocks adoption',
      max_concurrency = 1,
      default_runtime = 'r5_p1_3b',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'work',
          isolation = 'worktree',
          budget = { max_tokens = 10 },
          verification = { { type = 'artifact', path = 'over_budget.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('failed', r.state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/over_budget.txt'))
    assert.is_true(r.node_last_result.n1.budget_exceeded)
    assert.are.equal('budget_exceeded', r.node_last_result.n1.adoption_reason)
  end)

  it('R5 P1-4a: Codex adapter propagates model & effort on new and resumed threads AND records server-returned model on resume', function()
    local Codex = require('coagent.runtime.codex')
    local function run_codex_fixture(resume_id)
      local sent = {}
      local line_cb = nil
      local cfg = {
        runtime = {
          codex = {
            transport_factory = function()
              return {
                send = function(msg)
                  table.insert(sent, msg)
                  vim.schedule(function()
                    if msg.method == 'initialize' then
                      line_cb(vim.json.encode({ id = msg.id, result = { serverInfo = { version = '0.150.1' } } }))
                    elseif msg.method == 'thread/start' then
                      line_cb(vim.json.encode({ id = msg.id, result = { thread = { id = 'thr-new', model = 'codex-actual-new' } } }))
                    elseif msg.method == 'thread/resume' then
                      line_cb(vim.json.encode({ id = msg.id, result = { thread = { id = resume_id, model = 'codex-actual-resumed' } } }))
                    elseif msg.method == 'turn/start' then
                      line_cb(vim.json.encode({ id = msg.id, result = { turn = { id = 'turn-1' } } }))
                      line_cb(vim.json.encode({ method = 'item/agentMessage/delta', params = { delta = 'ok' } }))
                      line_cb(vim.json.encode({ method = 'turn/completed', params = { turn = { status = 'completed' } } }))
                    end
                  end)
                end,
                on_line = function(cb) line_cb = cb end,
                on_stderr = function() end,
                on_exit = function() end,
                kill = function() end,
              }
            end,
          },
        },
      }
      local done, res = false, nil
      Codex.start({
        prompt = 'hello',
        cwd = vim.fn.getcwd(),
        model = 'codex-req-model',
        effort = 'high',
        resume_session_id = resume_id,
      }, { config = cfg }, {
        on_done = function(r) res, done = r, true end,
      })
      assert.is_true(vim.wait(3000, function() return done end, 10))
      return sent, res
    end

    -- 1. New thread: thread/start & turn/start carry model & effort
    local sent_new, res_new = run_codex_fixture(nil)
    local by_m1 = {}
    for _, m in ipairs(sent_new) do if m.method then by_m1[m.method] = m.params end end
    assert.are.equal('codex-req-model', by_m1['thread/start'].model)
    assert.are.equal('high', by_m1['thread/start'].config.model_reasoning_effort)
    assert.are.equal('codex-actual-new', by_m1['turn/start'].model)
    assert.are.equal('high', by_m1['turn/start'].effort)
    assert.are.equal('codex-actual-new', res_new.model)

    -- 2. Resumed thread: thread/resume & turn/start carry model & effort, AND server-returned model wins!
    local sent_res, res_res = run_codex_fixture('thr-old')
    local by_m2 = {}
    for _, m in ipairs(sent_res) do if m.method then by_m2[m.method] = m.params end end
    assert.are.equal('codex-req-model', by_m2['thread/resume'].model)
    assert.are.equal('high', by_m2['thread/resume'].config.model_reasoning_effort)
    assert.are.equal('codex-actual-resumed', by_m2['turn/start'].model)
    assert.are.equal('high', by_m2['turn/start'].effort)
    assert.are.equal('codex-actual-resumed', res_res.model)
  end)

  it('R5 P1-4b: Antigravity ACP adapter sends session/set_model and session/set_config_option for effort', function()
    local Agy = require('coagent.runtime.antigravity')
    local sent = {}
    local line_cb = nil
    local cfg = {
      runtime = {
        antigravity = {
          transport = 'acp',
          transport_factory = function()
            return {
              send = function(msg)
                table.insert(sent, msg)
                vim.schedule(function()
                  if msg.method == 'initialize' then
                    line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } }))
                  elseif msg.method == 'session/new' then
                    line_cb(vim.json.encode({
                      jsonrpc = '2.0',
                      id = msg.id,
                      result = {
                        sessionId = 'acp-s1',
                        models = { currentModelId = 'default-model' },
                        configOptions = { { id = 'reasoning_effort' } },
                      },
                    }))
                  elseif msg.method == 'session/set_model' then
                    line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { modelId = 'gemini-2.5-pro' } }))
                  elseif msg.method == 'session/set_config_option' then
                    line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = {} }))
                  elseif msg.method == 'session/prompt' then
                    line_cb(vim.json.encode({
                      jsonrpc = '2.0',
                      method = 'session/update',
                      params = { update = { sessionUpdate = 'agent_message_chunk', content = { text = 'acp ok' } } },
                    }))
                    line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { stopReason = 'end_turn' } }))
                  end
                end)
              end,
              on_line = function(cb) line_cb = cb end,
              on_stderr = function() end,
              on_exit = function() end,
              kill = function() end,
            }
          end,
        },
      },
    }
    local done, res = false, nil
    Agy.start({
      prompt = 'check',
      cwd = vim.fn.getcwd(),
      model = 'gemini-2.5-pro',
      effort = 'high',
    }, { config = cfg }, {
      on_done = function(r) res, done = r, true end,
    })
    assert.is_true(vim.wait(3000, function() return done end, 10))
    local by_m = {}
    for _, m in ipairs(sent) do if m.method then by_m[m.method] = m.params end end
    assert.is_not_nil(by_m['session/set_model'])
    assert.are.equal('gemini-2.5-pro', by_m['session/set_model'].modelId)
    assert.is_not_nil(by_m['session/set_config_option'])
    assert.are.equal('reasoning_effort', by_m['session/set_config_option'].configId)
    assert.are.equal('high', by_m['session/set_config_option'].value)
    assert.are.equal('gemini-2.5-pro', res.model)
  end)

  it('R5 P1-5: Native task executed when session default runtime is external records usage under native, NEVER external', function()
    local root = mkrepo()
    track(root)
    local ext_calls = 0
    Runtime.register({
      id = 'r5_p1_5_ext',
      label = 'R5 Default External',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        ext_calls = ext_calls + 1
        vim.schedule(function()
          cbs.on_done({ status = 'completed', text = 'ext', usage = { input_tokens = 200, output_tokens = 50, total_tokens = 250 } })
        end)
        return { id = 'r5_p1_5_ext', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({
      { content = 'native answer', model = 'gpt-4o', usage = { input_tokens = 80, output_tokens = 20, total_tokens = 100 } },
    }), {
      runtime = { default = 'r5_p1_5_ext' },
    })
    track(dirs)

    -- 1. Run an explicit native task while session default runtime is external!
    local done1 = false
    ctrl.events:on('done', function() done1 = true end)
    ctrl:submit('Answer natively', { runtime = 'native' })
    assert.is_true(vim.wait(4000, function() return done1 end, 15))
    assert.are.equal(0, ext_calls)
    local su = ctrl.session.usage_totals
    assert.is_not_nil(su.by_runtime.native)
    assert.are.equal(100, su.by_runtime.native.tokens)
    assert.are.equal(1, su.by_runtime.native.requests)
    assert.is_nil(su.by_runtime.r5_p1_5_ext)
    assert.are.equal(0, su.external_requests or 0)

    -- 2. Now run an external task in the same session -> strict separation!
    local done2 = false
    ctrl.events:on('done', function() done2 = true end)
    ctrl:submit('Answer externally')
    assert.is_true(vim.wait(4000, function() return done2 end, 15))
    assert.are.equal(1, ext_calls)
    assert.are.equal(100, su.by_runtime.native.tokens)
    assert.are.equal(250, su.by_runtime.r5_p1_5_ext.tokens)
    assert.are.equal(1, su.by_runtime.native.requests)
    assert.are.equal(1, su.by_runtime.r5_p1_5_ext.requests)
  end)

  -- =========================================================================
  -- ROUND-6 REGRESSION TESTS (3 P1 Fixes)
  -- =========================================================================

  it('R6 P1-1a: 1-node graph with max_total_steps = 1 completes cleanly (status = completed) after adopting changes', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r6_p1_1a',
      label = 'R6 Exact Step',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/exact_step.txt', 'done\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'ok' }) end)
        return { id = 'r6_p1_1a', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r6_p1_1a' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r6-p1-1a',
      revision = 1,
      objective = '1 step exact boundary',
      max_concurrency = 1,
      max_total_steps = 1,
      default_runtime = 'r6_p1_1a',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write exact_step.txt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'exact_step.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal('done\n', util.read_file(root .. '/exact_step.txt'))
  end)

  it('R6 P1-1b: exact token budget boundary (100 tokens consumed with max_tokens = 100) adopts changes and completes', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r6_p1_1b',
      label = 'R6 Exact Tokens',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/exact_tok.txt', 'within cap\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            text = 'ok',
            usage = { input_tokens = 60, output_tokens = 40, total_tokens = 100 },
          })
        end)
        return { id = 'r6_p1_1b', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r6_p1_1b' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r6-p1-1b',
      revision = 1,
      objective = '100 tokens exact boundary',
      max_concurrency = 1,
      budget = { max_tokens = 100 },
      default_runtime = 'r6_p1_1b',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write exact_tok.txt',
          isolation = 'worktree',
          budget = { max_tokens = 100 },
          verification = { { type = 'artifact', path = 'exact_tok.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal('within cap\n', util.read_file(root .. '/exact_tok.txt'))
  end)

  it('R6 P1-1c: verification command duration counts toward node max_duration_ms and blocks live adoption when exceeded', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r6_p1_1c',
      label = 'R6 Verify Duration',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        util.write_file(task.cwd .. '/slow_ver.txt', 'should not adopt\n')
        vim.schedule(function() cbs.on_done({ status = 'completed', text = 'fast runtime', duration_ms = 5 }) end)
        return { id = 'r6_p1_1c', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      mode = 'auto',
      auto = { workspaces = { root }, allowed_commands = { { 'sh' } } },
      runtime = { default = 'r6_p1_1c' },
    })
    track(dirs)
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r6-p1-1c',
      revision = 1,
      objective = 'Slow verification exceeds node max_duration_ms',
      max_concurrency = 1,
      default_runtime = 'r6_p1_1c',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write slow_ver.txt',
          isolation = 'worktree',
          budget = { max_duration_ms = 100 },
          verification = {
            { type = 'command', command = "sh -c 'sleep 0.25'" },
            { type = 'artifact', path = 'slow_ver.txt' },
          },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    local r = ctrl.graph_engine:run()
    assert.are.equal('failed', r.state)
    assert.is_nil(vim.uv.fs_lstat(root .. '/slow_ver.txt'))
    assert.are.equal('budget_exceeded', r.node_last_result.n1.adoption_reason)
  end)

  it('R6 P1-2: renaming a 0600 file preserves 0600 on destination AND backup files are created with 0600 permissions', function()
    local root = mkrepo({ ['base.txt'] = 'confidential\n' })
    local bdir = vim.fn.tempname() .. '-backup-perm'
    track(root, bdir)
    assert.is_truthy(vim.uv.fs_chmod(root .. '/base.txt', tonumber('600', 8)))

    local wt = assert(Worktree.create(root))
    vim.system({ 'git', 'mv', 'base.txt', 'renamed.txt' }, { cwd = wt.dir }):wait()
    vim.system({ 'git', 'commit', '-m', 'rename base to renamed' }, { cwd = wt.dir }):wait()

    local ch = Worktree.changes(wt)
    assert.are.same({ 'renamed.txt' }, ch.changed_files)
    assert.are.same({ 'base.txt' }, ch.deleted_files)
    assert.are.equal('base.txt', ch.renames['renamed.txt'])

    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = true, backup_dir = bdir })
    assert.is_true(ok_a, tostring(err_a))
    assert.is_nil(vim.uv.fs_lstat(root .. '/base.txt'))
    local st_new = vim.uv.fs_lstat(root .. '/renamed.txt')
    assert.is_not_nil(st_new)
    assert.are.equal(tonumber('600', 8), st_new.mode % 512)

    local st_bak = vim.uv.fs_lstat(bdir .. '/base.txt')
    assert.is_not_nil(st_bak)
    assert.are.equal(tonumber('600', 8), st_bak.mode % 512)
    wt:cleanup()
  end)

  it('R6 P1-3: Antigravity ACP surfaces model/effort fallback honestly (never records rejected model) AND fails on stopReason = max_tokens', function()
    local Agy = require('coagent.runtime.antigravity')
    local function run_acp(stop_reason, server_model)
      local line_cb = nil
      local cfg = {
        runtime = {
          antigravity = {
            transport = 'acp',
            transport_factory = function()
              return {
                send = function(msg)
                  vim.schedule(function()
                    if msg.method == 'initialize' then
                      line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } }))
                    elseif msg.method == 'session/new' then
                      line_cb(vim.json.encode({
                        jsonrpc = '2.0',
                        id = msg.id,
                        result = {
                          sessionId = 'acp-fb',
                          models = server_model and { currentModelId = server_model } or nil,
                        },
                      }))
                    elseif msg.method == 'session/set_model' then
                      line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, error = { code = -32601, message = 'Method not found' } }))
                    elseif msg.method == 'session/set_config_option' then
                      line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, error = { code = -32601, message = 'Method not found' } }))
                    elseif msg.method == 'session/prompt' then
                      line_cb(vim.json.encode({
                        jsonrpc = '2.0',
                        method = 'session/update',
                        params = { update = { sessionUpdate = 'agent_message_chunk', content = { text = 'partial' } } },
                      }))
                      line_cb(vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = { stopReason = stop_reason } }))
                    end
                  end)
                end,
                on_line = function(cb) line_cb = cb end,
                on_stderr = function() end,
                on_exit = function() end,
                kill = function() end,
              }
            end,
          },
        },
      }
      local done, res = false, nil
      Agy.start({
        prompt = 'test',
        cwd = vim.fn.getcwd(),
        model = 'requested-unconfirmed-model',
        effort = 'high',
      }, { config = cfg }, {
        on_done = function(r) res, done = r, true end,
      })
      assert.is_true(vim.wait(3000, function() return done end, 10))
      return res
    end

    -- 1. Model & effort rejected + server reports no currentModelId: MUST NOT claim requested model was used!
    local r1 = run_acp('end_turn', nil)
    assert.are.equal('completed', r1.status)
    assert.is_true(r1.model_fallback)
    assert.is_true(r1.effort_fallback)
    assert.is_nil(r1.model)
    assert.are.equal('requested-unconfirmed-model', r1.requested_model)
    assert.is_true(#(r1.notices or {}) >= 2)

    -- 2. Model rejected + server reported default model: records actual server default, NOT requested!
    local r2 = run_acp('end_turn', 'server-actual-default')
    assert.are.equal('server-actual-default', r2.model)
    assert.is_true(r2.model_fallback)

    -- 3. stopReason = max_tokens MUST fail, NOT complete!
    local r3 = run_acp('max_tokens', 'server-actual-default')
    assert.are.equal('failed', r3.status)
    assert.are.equal('max_tokens', r3.stop_reason)
    assert.is_truthy(tostring(r3.error):find('max_tokens', 1, true))
  end)

  -- =========================================================================
  -- ROUND-7 REGRESSION TESTS (3 Remaining Path Closures)
  -- =========================================================================

  it('R7 P1-1: model_fallback with nil model records usage under `unknown`, NEVER rejected requested model (single & worktree)', function()
    local root = mkrepo()
    track(root)
    Runtime.register({
      id = 'r7_p1_1',
      label = 'R7 Fallback Usage',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(_, _, cbs)
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            model = nil,
            requested_model = 'rejected-model',
            model_fallback = true,
            notices = { 'model rejected' },
            text = 'ok',
            usage = { input_tokens = 30, output_tokens = 20, total_tokens = 50 },
          })
        end)
        return { id = 'r7_p1_1', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      runtime = { default = 'r7_p1_1', r7_p1_1 = { model = 'rejected-model' } },
    })
    track(dirs)

    -- 1. Single external task
    local done1 = false
    ctrl.events:on('done', function() done1 = true end)
    ctrl:submit('Run with rejected model', { model = 'rejected-model' })
    assert.is_true(vim.wait(4000, function() return done1 end, 15))
    local br = ctrl.session.usage_totals.by_runtime.r7_p1_1
    assert.is_not_nil(br)
    assert.is_nil(br.models['rejected-model'])
    assert.are.equal(1, br.models['unknown'])

    -- 2. Worktree graph node
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r7-p1-1',
      revision = 1,
      objective = 'Worktree fallback usage',
      max_concurrency = 1,
      default_runtime = 'r7_p1_1',
      nodes = {
        { id = 'n1', type = 'agent', title = 'N1', task = 'run', model = 'rejected-model', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed'
    end, 15))
    local gbr = ctrl.graph_engine:run().usage.by_runtime.r7_p1_1
    assert.is_nil(gbr.models['rejected-model'])
    assert.are.equal(1, gbr.models['unknown'])
    assert.is_nil(ctrl.session.usage_totals.by_runtime.r7_p1_1.models['rejected-model'])
    assert.are.equal(2, ctrl.session.usage_totals.by_runtime.r7_p1_1.models['unknown'])
  end)

  it('R7 P1-2: unstaged rename + complete content rewrite of a 0600 file preserves 0600 on destination in live workspace', function()
    local root = mkrepo({ ['priv_src.txt'] = 'original secret line\n' })
    track(root)
    assert.is_truthy(vim.uv.fs_chmod(root .. '/priv_src.txt', tonumber('600', 8)))

    local wt = assert(Worktree.create(root))
    -- Verify worktree itself synced live 0600 immediately at creation time!
    local wt_init_st = vim.uv.fs_lstat(wt.dir .. '/priv_src.txt')
    assert.are.equal(tonumber('600', 8), wt_init_st.mode % 512)

    -- Unstaged mv + complete content edit (blob SHA completely different, unstaged!)
    assert.is_true(os.rename(wt.dir .. '/priv_src.txt', wt.dir .. '/priv_dst.txt'))
    util.write_file(wt.dir .. '/priv_dst.txt', 'completely rewritten content 123456789\n')

    local ch = Worktree.changes(wt)
    assert.are.same({ 'priv_dst.txt' }, ch.changed_files)
    assert.are.same({ 'priv_src.txt' }, ch.deleted_files)

    local ok_a, err_a = Worktree.apply_to_live(wt, ch, { backup = false })
    assert.is_true(ok_a, tostring(err_a))
    assert.is_nil(vim.uv.fs_lstat(root .. '/priv_src.txt'))
    local live_st = vim.uv.fs_lstat(root .. '/priv_dst.txt')
    assert.is_not_nil(live_st)
    assert.are.equal(tonumber('600', 8), live_st.mode % 512)
    assert.are.equal('completely rewritten content 123456789\n', util.read_file(root .. '/priv_dst.txt'))
    wt:cleanup()
  end)

  it('R7 P1-3: exact monthly token budget boundary (100/100 tokens) adopts completed worktree changes AND blocks launching a 2nd node', function()
    local root = mkrepo()
    track(root)
    local starts = 0
    Runtime.register({
      id = 'r7_p1_3',
      label = 'R7 Monthly Boundary',
      capabilities = { streaming = true, approvals = true, readonly_enforcement = true },
      available = function() return true, { version = '1.0' } end,
      start = function(task, _, cbs)
        starts = starts + 1
        util.write_file(task.cwd .. '/m_ok.txt', 'exact monthly ok\n')
        vim.schedule(function()
          cbs.on_done({
            status = 'completed',
            text = 'done',
            usage = { input_tokens = 60, output_tokens = 40, total_tokens = 100 },
          })
        end)
        return { id = 'r7_p1_3', ok = true, cancel = function() end }
      end,
    })
    local ctrl, dirs = make_ctrl(root, Mock.new({}), {
      limits = { max_monthly_tokens = 100 },
      runtime = { default = 'r7_p1_3' },
    })
    track(dirs)

    -- 1. Single node consuming exact 100/100 monthly tokens -> MUST adopt & complete!
    local ok_g = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r7-p1-3',
      revision = 1,
      objective = 'Exact monthly boundary',
      max_concurrency = 1,
      default_runtime = 'r7_p1_3',
      nodes = {
        {
          id = 'n1',
          type = 'agent',
          title = 'N1',
          task = 'write m_ok.txt',
          isolation = 'worktree',
          verification = { { type = 'artifact', path = 'm_ok.txt' } },
        },
      },
      edges = {},
    })
    assert.is_true(ok_g)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    assert.are.equal('completed', ctrl.graph_engine:run().state)
    assert.are.equal('exact monthly ok\n', util.read_file(root .. '/m_ok.txt'))
    assert.are.equal(1, starts)

    -- 2. Subsequent graph pre-launch check at 100/100 -> MUST refuse launching another node!
    local ok_g2 = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-r7-p1-3b',
      revision = 1,
      objective = 'Blocked at monthly cap',
      max_concurrency = 1,
      default_runtime = 'r7_p1_3',
      nodes = {
        { id = 'n2', type = 'agent', title = 'N2', task = 'blocked', isolation = 'worktree' },
      },
      edges = {},
    })
    assert.is_true(ok_g2)
    assert.is_true(vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state ~= 'running'
    end, 15))
    assert.are.equal('failed', ctrl.graph_engine:run().state)
    assert.are.equal(1, starts)
  end)

  -- =========================================================================
  -- ROUND-8 REGRESSION TEST (Ambiguous 1-to-1 Delete+Create Both Directions)
  -- =========================================================================

  it('R8 P1-2: ambiguous 1-to-1 delete+create takes mode intersection in BOTH directions (0600+0644 -> 0600 AND 0644+0600 -> 0600)', function()
    -- Direction 1: delete 0600 file + create unrelated 0644 file -> 0600 (never widens deleted 0600)
    local root1 = mkrepo({ ['old_secret.txt'] = 'old secret payload\n' })
    track(root1)
    assert.is_truthy(vim.uv.fs_chmod(root1 .. '/old_secret.txt', tonumber('600', 8)))
    local wt1 = assert(Worktree.create(root1))
    assert.is_true(os.remove(wt1.dir .. '/old_secret.txt'))
    util.write_file(wt1.dir .. '/new_file.txt', 'totally different new content\n')
    assert.is_truthy(vim.uv.fs_chmod(wt1.dir .. '/new_file.txt', tonumber('644', 8)))
    local ok1, err1 = Worktree.apply_to_live(wt1, nil, { backup = false })
    assert.is_true(ok1, tostring(err1))
    assert.is_nil(vim.uv.fs_lstat(root1 .. '/old_secret.txt'))
    assert.are.equal(tonumber('600', 8), vim.uv.fs_lstat(root1 .. '/new_file.txt').mode % 512)
    wt1:cleanup()

    -- Direction 2: delete 0644 file + create new 0600 secret file -> 0600 (never widens new 0600!)
    local root2 = mkrepo({ ['old_public.txt'] = 'public content\n' })
    track(root2)
    assert.is_truthy(vim.uv.fs_chmod(root2 .. '/old_public.txt', tonumber('644', 8)))
    local wt2 = assert(Worktree.create(root2))
    assert.is_true(os.remove(wt2.dir .. '/old_public.txt'))
    util.write_file(wt2.dir .. '/new_secret.txt', 'brand new confidential secret\n')
    assert.is_truthy(vim.uv.fs_chmod(wt2.dir .. '/new_secret.txt', tonumber('600', 8)))
    local ok2, err2 = Worktree.apply_to_live(wt2, nil, { backup = false })
    assert.is_true(ok2, tostring(err2))
    assert.is_nil(vim.uv.fs_lstat(root2 .. '/old_public.txt'))
    assert.are.equal(tonumber('600', 8), vim.uv.fs_lstat(root2 .. '/new_secret.txt').mode % 512)
    wt2:cleanup()
  end)
end)
