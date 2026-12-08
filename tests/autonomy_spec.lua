-- Tests for autonomy / friction-reduction improvements (Fixes 1, 2, 3, 5):
--   1. Safe agent-created / cache file cleanup via plain `rm` in auto/judge mode
--      (while keeping rm -rf, user files, globs, outside/protected paths hard-asked)
--   2. Judge mode fast-path for auto.allowed_commands (judge.allow_safe_commands),
--      refined judge prompt (PYTHONPATH / CUDA_VISIBLE_DEVICES / read-only checks),
--      and constructive on_ask = 'agent' feedback
--   3. Workspace runtime environment auto-detection (env.lua) and auto_venv PATH injection
--   4. Autonomous end-to-end prompt guidance (standard, minimal, lead, worker)
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')
local Env = require('coagent.agent.env')
local Judge = require('coagent.agent.judge')
local Prompt = require('coagent.agent.prompt')
local Worker = require('coagent.agent.worker')
local Permissions = require('coagent.agent.permissions')
local Workspace = require('coagent.tools.workspace')
local cmdparse = require('coagent.agent.cmdparse')

local ALLOW = '{"decision": "allow", "risk": "low", "reason": "routine workspace command"}'
local ASK = '{"decision": "ask", "risk": "medium", "reason": "uses /tmp outside workspace"}'

local function judge_requests(backend)
  return vim.tbl_filter(function(r)
    return r.role == 'judge'
  end, backend.requests)
end

describe('Fix 1: safe agent-created rm & judge fast-path', function()
  it('allows plain rm only for agent-created or deletable_globs files in judge/auto mode; still asks for rm -rf, user files, globs, symlinks', function()
    local root = h.workspace({
      ['user.txt'] = 'keep\n',
      ['pkg/__pycache__/m.cpython-311.pyc'] = 'bin',
      ['sub/item.txt'] = 'sub\n',
    })
    -- create a symlink pointing to user.txt
    vim.uv.fs_symlink(root .. '/user.txt', root .. '/link_to_user.txt')

    local steps = {
      { tool_calls = { { name = 'write_file', arguments = { path = 'tmp_scratch.py', content = 'print(1)\n' } } } },
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm tmp_scratch.py' } } } },
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm pkg/__pycache__/m.cpython-311.pyc' } } } },
      -- these must all STILL ask (and be denied by our test harness):
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm user.txt' } } } },
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm -rf sub' } } } },
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm link_to_user.txt' } } } },
      { tool_calls = { { name = 'run_command', arguments = { command = 'rm *.txt' } } } },
      { content = 'done' },
    }
    local bi = 0
    local backend = Mock.new(function(_, _, req)
      if req.role == 'judge' then
        return { content = ALLOW }
      end
      bi = bi + 1
      return steps[bi] or { content = 'done' }
    end)
    local c = agent.build({
      config = h.config(root, {
        mode = 'judge',
        judge = { workspaces = { root } },
        limits = { max_consecutive_denials = 20 },
      }),
      backend = backend,
    })
    local asked = {}
    c.events:on('approval_request', function(item)
      table.insert(asked, item.title)
      vim.schedule(function()
        c:approve(item.id, { action = 'deny' })
      end)
    end)
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('run and clean up scratch')
    h.wait(function()
      return done ~= nil
    end, 10000)

    -- agent-created file and __pycache__ file were removed cleanly without asking or calling judge
    assert.is_nil(vim.uv.fs_stat(root .. '/tmp_scratch.py'))
    assert.is_nil(vim.uv.fs_stat(root .. '/pkg/__pycache__/m.cpython-311.pyc'))
    assert.are.equal(0, #judge_requests(backend))

    -- user files, rm -rf, symlinks, and wildcards were ALL hard-asked and untouched
    assert.are.equal(4, #asked)
    assert.is_truthy(vim.uv.fs_stat(root .. '/user.txt'))
    assert.is_truthy(vim.uv.fs_stat(root .. '/sub/item.txt'))
    assert.is_truthy(vim.uv.fs_lstat(root .. '/link_to_user.txt'))
  end)

  it('judge mode skips LLM round-trip for simple auto.allowed_commands when allow_safe_commands is enabled', function()
    local root = h.workspace({ ['a.txt'] = 'hello\n' })
    local cfg = vim.tbl_deep_extend('force', require('coagent.config').defaults(), {
      judge = { workspaces = { root } },
    })
    local ws = Workspace.new(root, { protected_globs = cfg.auto.protected_globs })
    local p = Permissions.new(cfg, ws)
    assert.is_true(p:set_mode('judge', true))
    local exec = { kind = 'exec', name = 'run_command' }
    local function dec(cmd)
      return p:decide(exec, {}, { command = cmd, cwd = root, cwd_rel = '.', analysis = cmdparse.analyze(cmd, root, ws) })
    end

    for _, safe_cmd in ipairs({ 'pytest -q', 'python3 -m pytest tests/', 'ruff check .', 'ls -la', 'git status --short', 'cargo test' }) do
      local d = dec(safe_cmd)
      assert.are.equal('allow', d.action, safe_cmd)
      assert.is_nil(d.judge, safe_cmd)
    end

    -- complex shell features or outside paths STILL go to judge / hard rules
    local d_pipe = dec('pytest -q | head -n 5')
    assert.are.equal('ask', d_pipe.action)
    assert.is_true(d_pipe.judge)

    local d_out = dec('ls ../')
    assert.are.equal('ask', d_out.action)
    assert.is_true(d_out.judge)

    -- disabling judge.allow_safe_commands sends pytest back to the judge (git status stays read-only fast-path)
    local p_off = Permissions.new(vim.tbl_deep_extend('force', cfg, { judge = { allow_safe_commands = false } }), ws)
    assert.is_true(p_off:set_mode('judge', true))
    local d_off = p_off:decide(exec, {}, { command = 'pytest -q', cwd = root, cwd_rel = '.', analysis = cmdparse.analyze('pytest -q', root, ws) })
    assert.are.equal('ask', d_off.action)
    assert.is_true(d_off.judge)
  end)
end)

describe('Fix 2: judge prompt & constructive on_ask = agent feedback', function()
  it('treats workspace-relative PYTHONPATH and CUDA_VISIBLE_DEVICES as routine while keeping HOME/PATH high-risk', function()
    assert.is_truthy(Judge.PROMPT:find('HOME, PATH', 1, true))
    assert.is_truthy(Judge.PROMPT:find('CUDA_VISIBLE_DEVICES', 1, true))
    assert.is_truthy(Judge.PROMPT:find('PYTHONPATH=.', 1, true))
    assert.is_truthy(Judge.PROMPT:find('read-only hardware/environment checks', 1, true))
  end)

  it('gives constructive adjustment guidance on judge.on_ask = agent while keeping anti-bypass guard', function()
    local root = h.workspace({ ['train.py'] = 'print(1)\n' })
    local bi = 0
    local steps = {
      { tool_calls = { { name = 'run_command', arguments = { command = 'python3 train.py' } } } },
      { content = 'adjusted and done' },
    }
    local backend = Mock.new(function(_, _, req)
      if req.role == 'judge' then
        return { content = ASK }
      end
      bi = bi + 1
      return steps[bi] or { content = 'done' }
    end)
    local c = agent.build({
      config = h.config(root, {
        mode = 'judge',
        judge = { workspaces = { root }, on_ask = 'agent' },
      }),
      backend = backend,
    })
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('train model')
    h.wait(function()
      return done ~= nil
    end, 10000)

    local tool_msg
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' then
        tool_msg = m.content
        break
      end
    end
    assert.is_truthy(tool_msg:find('BLOCKED by the judge', 1, true))
    assert.is_truthy(tool_msg:find('Do not get the same effect another way', 1, true))
    assert.is_truthy(tool_msg:find('adjust to a clean workspace-local command or built-in tool and continue', 1, true))
    assert.is_truthy(tool_msg:find('/judge allow', 1, true))
  end)
end)

describe('Fix 3: workspace environment detection & auto_venv', function()
  before_each(function()
    Env.clear_cache()
  end)

  it('detects workspace .venv and manifests, injects <environment> lines, and prepends .venv/bin to command PATH', function()
    local root = h.workspace({
      ['.venv/bin/python'] = '#!/bin/sh\necho "FROM_WORKSPACE_VENV"\n',
      ['pyproject.toml'] = '[project]\nname = "demo"\n',
    })
    vim.uv.fs_chmod(root .. '/.venv/bin/python', tonumber('755', 8))

    local info = Env.detect(root)
    assert.is_truthy(info.venv)
    assert.are.equal('.venv', info.venv.name)
    assert.are.same({ 'pyproject.toml' }, info.manifests)

    local full_prompt = Prompt.build({ root = root, mode = 'judge', instruction_files = {} })
    assert.is_truthy(full_prompt:find('workspace venv `.venv`', 1, true))
    assert.is_truthy(full_prompt:find('auto-prepended to PATH', 1, true))
    assert.is_truthy(full_prompt:find('pyproject.toml', 1, true))

    local min_prompt = Prompt.build_minimal({ root = root, mode = 'judge', instruction_files = {} })
    assert.is_truthy(min_prompt:find('workspace venv `.venv`', 1, true))
    assert.is_true(Prompt.measure(min_prompt).words <= 260)

    -- command_env prepends .venv/bin to PATH and sets VIRTUAL_ENV
    local env_on = Env.command_env(root, { COAGENT = '1' }, { commands = { auto_venv = true } })
    assert.are.equal(root .. '/.venv', env_on.VIRTUAL_ENV)
    assert.are.equal(root .. '/.venv/bin', env_on.PATH:sub(1, #(root .. '/.venv/bin')))

    -- auto_venv = false leaves PATH/VIRTUAL_ENV untouched
    local env_off = Env.command_env(root, { COAGENT = '1' }, { commands = { auto_venv = false } })
    assert.is_nil(env_off.VIRTUAL_ENV)
    assert.is_nil(env_off.PATH)

    -- end-to-end: run_command actually executes the workspace .venv/bin/python automatically
    local shell = require('coagent.tools.shell')
    local ws = Workspace.new(root)
    local cfg = h.config(root, { commands = { auto_venv = true } })
    local prep = assert(shell.run_command.prepare({ command = 'python' }, { ws = ws, config = cfg }))
    local res
    require('coagent.core.async').run(function()
      res = shell.run_command.run({ command = 'python' }, { ws = ws, config = cfg }, prep)
    end)
    h.wait(function()
      return res ~= nil
    end, 5000)
    assert.is_true(res.ok)
    assert.is_truthy(res.output:find('FROM_WORKSPACE_VENV', 1, true), res.output)
  end)
end)

describe('Fix 5: autonomous completion prompt guidance', function()
  it('includes workspace-local scratch, no redundant probes, and end-to-end momentum in standard, minimal, lead, and worker prompts', function()
    local root = h.workspace({})
    local full = Prompt.build({ root = root, mode = 'judge', instruction_files = {} })
    assert.is_truthy(full:find('Verify and finish autonomously', 1, true))
    assert.is_truthy(full:find('never `/tmp`', 1, true))

    local min = Prompt.build_minimal({ root = root, mode = 'judge', instruction_files = {} })
    assert.is_truthy(min:find('Work end-to-end', 1, true))
    assert.is_truthy(min:find('never `/tmp`', 1, true))
    assert.is_true(Prompt.measure(min).words <= 260)

    local lead = Worker.lead_prompt(false)
    assert.is_truthy(lead:find('Drive the task to verified completion autonomously', 1, true))
    assert.is_truthy(Worker.ROLE:find('Work autonomously end-to-end', 1, true))
    assert.is_truthy(Worker.ROLE:find('never `/tmp`', 1, true))
  end)
end)

describe('Real-world friction fixes: git diff fast-path, safe dir rm, injection false-positive guard', function()
  it('allows read-only git commands with --no-pager, workspace -C, and read-only pipes without judge; still blocks risky git flags', function()
    local root = h.workspace({ ['src/a.py'] = 'x = 1\n' })
    local cfg = vim.tbl_deep_extend('force', require('coagent.config').defaults(), {
      judge = { workspaces = { root } },
    })
    local ws = Workspace.new(root, { protected_globs = cfg.auto.protected_globs })
    local p = Permissions.new(cfg, ws)
    assert.is_true(p:set_mode('judge', true))
    local exec = { kind = 'exec', name = 'run_command' }
    local function dec(cmd)
      return p:decide(exec, {}, { command = cmd, cwd = root, cwd_rel = '.', analysis = cmdparse.analyze(cmd, root, ws) })
    end

    for _, ok_cmd in ipairs({
      'git --no-pager diff --stat',
      'git -C . diff src/a.py',
      'git -C src status',
      'git diff --stat | head -n 50',
      'git status --short && git diff --stat',
      'git log -n 5 --oneline | wc -l',
      'git rev-parse --abbrev-ref HEAD',
      'git ls-files src/',
    }) do
      local d = dec(ok_cmd)
      assert.are.equal('allow', d.action, ok_cmd)
      assert.is_nil(d.judge, ok_cmd)
    end

    -- Risky git flags, config overrides, redirects, or write filters MUST NOT skip the judge
    for _, judge_cmd in ipairs({
      'git diff --ext-diff',
      'git diff --output=patch.txt',
      'git -c diff.external=evil diff',
      'git diff > out.patch',
      'git diff | tee out.patch',
      'git -C .. status',
    }) do
      local d = dec(judge_cmd)
      assert.are.equal('ask', d.action, judge_cmd)
    end
  end)

  it('allows rm -rf of a workspace directory containing ONLY agent-created or deletable_globs files; still asks if any user file or symlink is inside', function()
    local root = h.workspace({
      ['user_dir/keep.txt'] = 'mine\n',
      ['cache_dir/__pycache__/m.pyc'] = 'bin',
      ['mixed_dir/__pycache__/m.pyc'] = 'bin',
      ['mixed_dir/keep.txt'] = 'mine\n',
    })
    local cfg = vim.tbl_deep_extend('force', require('coagent.config').defaults(), {
      judge = { workspaces = { root } },
    })
    local ws = Workspace.new(root, { protected_globs = cfg.auto.protected_globs })
    local p = Permissions.new(cfg, ws)
    assert.is_true(p:set_mode('judge', true))
    local exec = { kind = 'exec', name = 'run_command' }
    local function dec(cmd)
      return p:decide(exec, {}, { command = cmd, cwd = root, cwd_rel = '.', analysis = cmdparse.analyze(cmd, root, ws) })
    end

    -- Directory containing only deletable_globs files -> allowed
    assert.are.equal('allow', dec('rm -rf cache_dir').action)

    -- Directory containing only agent-created files -> allowed
    h.write(root .. '/agent_tmp/a.py', 'print(1)\n')
    local a_real = ws:check('agent_tmp/a.py').real
    p.agent_created = function(real)
      return real == a_real
    end
    assert.are.equal('allow', dec('rm -rf agent_tmp').action)

    -- Non-recursive rm -f on nonexistent workspace file (no-op) -> allowed
    assert.are.equal('allow', dec('rm -f agent_tmp/missing.txt').action)

    -- Directories with ANY user file, non-existent rm -rf, or workspace root STILL hit hard ask
    for _, bad in ipairs({ 'rm -rf user_dir', 'rm -rf mixed_dir', 'rm -rf nonexistent_dir', 'rm -rf .' }) do
      local d = dec(bad)
      assert.are.equal('ask', d.action, bad)
      assert.is_true(d.hard, bad)
    end
  end)

  it('clarifies injection vs benign reasoning/comments and read-only git in judge prompts, and adds /tmp denial hint', function()
    assert.is_truthy(Judge.PROMPT:find('are NOT injection attempts', 1, true))
    assert.is_truthy(Judge.PROMPT:find('is NOT a mutating git operation', 1, true))
    assert.is_truthy(Judge.REVIEW_PROMPT:find('are NOT injection attempts', 1, true))

    -- /tmp denial appends a workspace-local scratch hint
    local root = h.workspace({ ['train.py'] = 'print(1)\n' })
    local bi = 0
    local steps = {
      { tool_calls = { { id = 'tc_tmp', name = 'run_command', arguments = { command = 'rm /tmp/demo.log' } } } },
      { content = 'ok' },
    }
    local backend = Mock.new(function()
      bi = bi + 1
      return steps[bi] or { content = 'done' }
    end)
    local c = agent.build({
      config = h.config(root, { mode = 'judge', judge = { workspaces = { root } } }),
      backend = backend,
    })
    c.events:on('approval_request', function(item)
      vim.schedule(function()
        c:approve(item.id, { action = 'deny', reason = 'stay in workspace' })
      end)
    end)
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('clean up')
    h.wait(function()
      return done ~= nil
    end, 10000)

    local tool_msg
    for _, m in ipairs(c.session.messages) do
      if m.role == 'tool' and m.tool_call_id == 'tc_tmp' then
        tool_msg = m.content
      end
    end
    assert.is_truthy(tool_msg and tool_msg:find('`/tmp` is outside the workspace', 1, true), tostring(tool_msg))
  end)

  it('skips no-op entries in multi-edit batches and gives actionable guidance on all-identical edit_file calls', function()
    local fs = require('coagent.tools.fs')
    local root = h.workspace({ ['app.py'] = 'alpha = 1\nbeta = 2\n' })
    local ws = Workspace.new(root)
    local cfg = h.config(root)
    local ctx = { ws = ws, config = cfg, changes = require('coagent.agent.changes').new(root) }

    -- Multi-edit batch with one identical no-op + one real edit succeeds and reports the skipped no-op
    local prep = assert(fs.edit_file.prepare({
      path = 'app.py',
      edits = {
        { old_string = 'alpha = 1', new_string = 'alpha = 1' },
        { old_string = 'beta = 2', new_string = 'beta = 3' },
      },
    }, ctx))
    local res
    require('coagent.core.async').run(function()
      res = fs.edit_file.run({}, ctx, prep)
    end)
    h.wait(function()
      return res ~= nil
    end, 5000)
    assert.is_true(res.ok)
    assert.is_truthy(res.output:find('skipped 1 no-op edit', 1, true), res.output)
    assert.are.equal('alpha = 1\nbeta = 3\n', h.read(root .. '/app.py'))

    -- All-identical edit where text is ALREADY in the file tells the model to skip and verify
    local p_already, err_already = fs.edit_file.prepare({
      path = 'app.py',
      old_string = 'beta = 3',
      new_string = 'beta = 3',
    }, ctx)
    assert.is_nil(p_already)
    assert.is_truthy(err_already:find('already in app.py', 1, true), err_already)
    assert.is_truthy(err_already:find('proceed to verification', 1, true), err_already)

    -- All-identical edit where text is NOT in the file tells the model to re-read
    local p_missing, err_missing = fs.edit_file.prepare({
      path = 'app.py',
      old_string = 'gamma = 9',
      new_string = 'gamma = 9',
    }, ctx)
    assert.is_nil(p_missing)
    assert.is_truthy(err_missing:find('was not found in app.py', 1, true), err_missing)

    -- Worker and Lead prompts include anti-reapply guidance
    assert.is_truthy(Worker.ROLE:find('do NOT call edit_file again', 1, true))
    assert.is_truthy(Worker.lead_prompt(false):find('already applied versus still needed', 1, true))
  end)

  it('CoagentSessions walks strict ancestor roots only (never leaks sibling repos) and requires "all" for cross-project listing', function()
    local app = require('coagent')
    local Session = require('coagent.agent.session')
    local sdir = vim.fn.tempname()
    local store = Session.store(sdir)

    local ws_parent = h.workspace({})
    local repo_a = ws_parent .. '/A'
    local sub_a = repo_a .. '/sub_a'
    local repo_b = ws_parent .. '/B'
    local repo_c = ws_parent .. '/C'
    vim.fn.mkdir(repo_a .. '/.git', 'p')
    vim.fn.mkdir(sub_a, 'p')
    vim.fn.mkdir(repo_b .. '/.git', 'p')
    vim.fn.mkdir(repo_c .. '/.git', 'p')

    -- Symlink pointing to sub_a still detects repo_a as git root
    local link_sub = ws_parent .. '/link_sub_a'
    vim.uv.fs_symlink(sub_a, link_sub)
    assert.are.equal(vim.uv.fs_realpath(repo_a), Workspace.detect_root(link_sub))

    local real_a = vim.uv.fs_realpath(repo_a) or repo_a
    local real_b = vim.uv.fs_realpath(repo_b) or repo_b

    local sa = Session.new({ root = real_a, id = 'sess-a', title = 'repo A task' })
    sa.updated_at = 1000
    assert.is_true(store:save(sa))

    local sb = Session.new({ root = real_b, id = 'sess-b', title = 'repo B task' })
    sb.updated_at = 2000
    assert.is_true(store:save(sb))

    local orig_select = vim.ui.select
    local shown_items, chosen_cb
    vim.ui.select = function(items, _, on_choice)
      shown_items = items
      chosen_cb = on_choice
    end

    local ok, err = pcall(function()
      -- 1. Opened at sub_a (explicit root = sub_a, e.g. nested .git / submodule):
      --    finds parent repo A's session ONLY, NEVER sibling repo B
      app._reset()
      app.setup({ backend = Mock.new({}), root = sub_a, session = { persist = true, dir = sdir } })
      shown_items, chosen_cb = nil, nil
      app.sessions()
      assert.is_table(shown_items)
      assert.are.equal(1, #shown_items)
      assert.are.equal('sess-a', shown_items[1].id)
      chosen_cb(shown_items[1])
      assert.are.equal('sess-a', app.controller().session.id)
      vim.cmd('silent! tabonly | silent! only')

      -- 2. Opened at repo C (0 sessions in C or its parents):
      --    MUST NOT open picker or leak repo A / B sessions
      app._reset()
      app.setup({ backend = Mock.new({}), root = repo_c, session = { persist = true, dir = sdir } })
      shown_items, chosen_cb = nil, nil
      app.sessions()
      assert.is_nil(shown_items)

      -- 3. Explicit `:CoagentSessions all` lists both A and B
      app.sessions('all')
      assert.is_table(shown_items)
      assert.are.equal(2, #shown_items)
      assert.are.equal('sess-b', shown_items[1].id)
      assert.are.equal('sess-a', shown_items[2].id)
    end)
    vim.ui.select = orig_select
    app._reset()
    if not ok then
      error(err)
    end
  end)
end)
