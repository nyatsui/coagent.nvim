-- Tests for /learn (:CoagentLearn): extraction, validation, security guards,
-- 4-target applier (AGENTS.override.md/AGENTS.md, SKILL.md, ledger, policy),
-- and interactive review UI.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')
local Learn = require('coagent.agent.learn')
local LearnUI = require('coagent.ui.learn')
local Slash = require('coagent.ui.slash')

describe('learn: validation and security guards', function()
  it('validates lessons across all 4 kinds, defaults policy to unchecked, and drops unsafe policies', function()
    local root = h.workspace({ ['AGENTS.md'] = '# Rules\n- Existing rule\n' })
    local c = agent.build({
      config = h.config(root, { ledger = { enabled = true, dir = vim.fn.tempname() } }),
      backend = Mock.new({}),
    })

    local lessons = Learn.validate_lessons(c, {
      {
        kind = 'rule',
        scope = 'override',
        title = 'Keep scratch inside workspace',
        summary = 'Avoid /tmp for logs.',
        evidence = 'User corrected /tmp usage.',
        content = '- Keep temporary logs inside tmp_scratch/ instead of /tmp.',
      },
      {
        -- duplicate of existing AGENTS.md rule (when scoped to repo) -> dropped
        kind = 'rule',
        scope = 'repo',
        title = 'Duplicate',
        content = '- Existing rule',
      },
      {
        kind = 'skill',
        scope = 'user',
        skill_name = 'run-eval',
        skill_description = 'Run model evaluation and print metrics table.',
        title = 'Eval procedure',
        content = '# Eval\n1. Run `python eval.py --split val`',
      },
      {
        kind = 'ledger',
        scope = 'finding',
        title = 'CIFS requires relative paths',
        content = 'Use workspace-relative paths on CIFS mounts.',
        evidence = 'Absolute paths mismatched remote mount.',
      },
      {
        kind = 'policy',
        scope = 'command_rule',
        title = 'Allow python eval.py',
        command_prefix = { 'python', 'eval.py' },
      },
      {
        -- bare interpreter MUST be rejected by Rules.invalid
        kind = 'policy',
        scope = 'command_rule',
        title = 'Unsafe bare python',
        command_prefix = { 'python' },
      },
      {
        kind = 'policy',
        scope = 'judge_instruction',
        title = 'Allow workspace eval scripts',
        content = 'Running scripts/eval.py inside the workspace is fine.',
      },
      {
        kind = 'policy',
        scope = 'deletable_glob',
        title = 'Allow tmp_scratch cleanup',
        content = 'tmp_scratch/**',
      },
      {
        -- overly broad glob MUST be rejected
        kind = 'policy',
        scope = 'deletable_glob',
        title = 'Unsafe wildcard',
        content = '**/*',
      },
      {
        -- secret glob MUST be rejected
        kind = 'policy',
        scope = 'deletable_glob',
        title = 'Unsafe secret glob',
        content = '**/.env*',
      },
    })

    assert.are.equal(6, #lessons)
    -- rule, skill, ledger default to selected = true
    assert.are.equal('rule', lessons[1].kind)
    assert.is_true(lessons[1].selected)
    assert.are.equal('AGENTS.override.md', lessons[1].target_path)

    assert.are.equal('skill', lessons[2].kind)
    assert.is_true(lessons[2].selected)

    assert.are.equal('ledger', lessons[3].kind)
    assert.is_true(lessons[3].selected)

    -- all 3 safe policy items default to selected = false (explicit opt-in)
    assert.are.equal('policy', lessons[4].kind)
    assert.are.equal('command_rule', lessons[4].scope)
    assert.is_false(lessons[4].selected)

    assert.are.equal('policy', lessons[5].kind)
    assert.are.equal('judge_instruction', lessons[5].scope)
    assert.is_false(lessons[5].selected)

    assert.are.equal('policy', lessons[6].kind)
    assert.are.equal('deletable_glob', lessons[6].scope)
    assert.is_false(lessons[6].selected)
  end)
end)

describe('learn: 4-target applier', function()
  it('applies rule (seeding AGENTS.override.md from AGENTS.md), skill, ledger, and policy cleanly', function()
    local root = h.workspace({ ['AGENTS.md'] = '# Repo Rules\n- Keep functions small.\n' })
    local user_skills_dir = vim.fn.tempname()
    local ledger_dir = vim.fn.tempname()
    local rules_file = vim.fn.tempname() .. '.json'
    local settings_file = vim.fn.tempname() .. '.json'

    local app = require('coagent')
    app._reset()
    app.setup({
      backend = Mock.new({}),
      root = root,
      session = { persist = false },
      skills = { paths = { user_skills_dir } },
      ledger = { enabled = true, dir = ledger_dir },
      commands = { rules_file = rules_file },
      settings_file = settings_file,
    })
    local c = app.controller()

    -- 1. Rule -> AGENTS.override.md seeds from AGENTS.md so existing repo rules stay active
    local rule_lesson = {
      kind = 'rule',
      scope = 'override',
      target_path = 'AGENTS.override.md',
      title = 'Use tmp_scratch/',
      content = '- Put temporary files in tmp_scratch/.',
    }
    local ok1, msg1 = Learn.apply(c, rule_lesson)
    assert.is_true(ok1, msg1)
    local ov = h.read(root .. '/AGENTS.override.md')
    assert.is_truthy(ov:find('Keep functions small.', 1, true), ov)
    assert.is_truthy(ov:find('Put temporary files in tmp_scratch/.', 1, true), ov)
    -- Re-applying the same rule is idempotent
    local ok1b, msg1b = Learn.apply(c, rule_lesson)
    assert.is_true(ok1b)
    assert.is_truthy(msg1b:find('already up to date', 1, true))

    -- Scope toggle switches AGENTS.override.md <-> AGENTS.md
    assert.is_true(Learn.toggle_scope(c, rule_lesson))
    assert.are.equal('repo', rule_lesson.scope)
    assert.are.equal('AGENTS.md', rule_lesson.target_path)

    -- 2. Skill -> writes SKILL.md and refreshes ctrl.skills immediately
    local skill_lesson = {
      kind = 'skill',
      scope = 'user',
      skill_name = 'eval-check',
      skill_description = 'Run validation suite and summarize metrics.',
      title = 'Validation suite',
      content = '# Validation\n1. Run `python eval.py`',
    }
    local ok2, msg2 = Learn.apply(c, skill_lesson)
    assert.is_true(ok2, msg2)
    assert.is_truthy(h.read(user_skills_dir .. '/eval-check/SKILL.md'):find('name: eval-check', 1, true))
    assert.is_truthy(c.skills:get('eval-check', true))

    -- 3. Ledger -> adds decision and finding
    local ok3a, msg3a = Learn.apply(c, {
      kind = 'ledger',
      scope = 'decision',
      title = 'Use AdamW with cosine LR',
      content = 'Switch optimizer to AdamW with cosine decay.',
      reason = 'Lower validation loss.',
      alternatives = 'SGD diverged.',
    })
    assert.is_true(ok3a, msg3a)
    assert.is_truthy(msg3a:find('D-1', 1, true))

    local ok3b, msg3b = Learn.apply(c, {
      kind = 'ledger',
      scope = 'finding',
      title = 'Batch size 64 OOMs on 16GB GPU',
      content = 'Keep batch size <= 32.',
      evidence = 'CUDA OOM observed.',
    })
    assert.is_true(ok3b, msg3b)
    assert.is_truthy(msg3b:find('F-1', 1, true))

    -- 4. Policy -> command_rule, judge_instruction, deletable_glob
    local ok4a, msg4a = Learn.apply(c, {
      kind = 'policy',
      scope = 'command_rule',
      title = 'Allow python eval.py',
      command_prefix = { 'python', 'eval.py' },
    })
    assert.is_true(ok4a, msg4a)
    assert.is_truthy(c.permissions.rules:match('python eval.py --split val', root, c.ws, {}))

    c.judge_cache = { stale = true }
    local ok4b, msg4b = Learn.apply(c, {
      kind = 'policy',
      scope = 'judge_instruction',
      title = 'Allow eval scripts',
      content = 'Running scripts/eval.py is safe.',
    })
    assert.is_true(ok4b, msg4b)
    assert.are.same({}, c.judge_cache)
    assert.is_true(vim.tbl_contains(c.config.judge.instructions, 'Running scripts/eval.py is safe.'))

    local ok4c, msg4c = Learn.apply(c, {
      kind = 'policy',
      scope = 'deletable_glob',
      title = 'Allow tmp_scratch cleanup',
      content = 'tmp_scratch/**',
    })
    assert.is_true(ok4c, msg4c)
    assert.is_true(vim.tbl_contains(c.config.auto.deletable_globs, 'tmp_scratch/**'))

    app._reset()
  end)
end)

describe('learn: extraction and interactive UI', function()
  it('extracts lessons in one headless request, renders preview UI, and registers /learn slash command', function()
    local root = h.workspace({ ['train.py'] = 'print(1)\n' })
    local reply_json = vim.json.encode({
      lessons = {
        {
          kind = 'rule',
          scope = 'override',
          title = 'Prefer pytest -q',
          summary = 'User asked for concise pytest output.',
          evidence = 'User: "always run pytest -q"',
          content = '- Run tests with `pytest -q` for concise output.',
        },
      },
    })
    local backend = Mock.new(function(_, _, req)
      if req.role == 'learn' then
        return { content = reply_json }
      end
      return { content = 'ok' }
    end)
    local c = agent.build({
      config = h.config(root, { ledger = { enabled = true, dir = vim.fn.tempname() } }),
      backend = backend,
    })

    local got, err
    Learn.extract(c, { chat = 'User: always run pytest -q\nAssistant: Got it.' }, function(l, e)
      got, err = l, e
    end)
    h.wait(function()
      return got ~= nil or err ~= nil
    end, 5000)
    assert.is_nil(err)
    assert.are.equal(1, #got)
    assert.are.equal('rule', got[1].kind)

    -- Pure UI render & floating window lifecycle
    local rendered = LearnUI.render(c, got, 1)
    local text = table.concat(rendered.lines, '\n')
    assert.is_truthy(text:find('RULE', 1, true))
    assert.is_truthy(text:find('AGENTS.override.md', 1, true))
    assert.is_truthy(text:find('pytest -q', 1, true))

    local win, buf = LearnUI.open(c, got)
    assert.is_true(vim.api.nvim_win_is_valid(win))
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    pcall(vim.api.nvim_win_close, win, true)

    -- Slash command /learn is registered
    local found = false
    for _, cmd in ipairs(Slash.COMMANDS) do
      if cmd.name == 'learn' then
        found = true
      end
    end
    assert.is_true(found)
  end)
end)
