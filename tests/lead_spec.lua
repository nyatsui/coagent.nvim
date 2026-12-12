-- roles.preset = 'lead': the strong model leads and hands work to a worker on
-- the selected model; the worker's actions go through the normal pipeline.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')

local function names(tools)
  return vim.tbl_map(function(t)
    return t.name
  end, tools or {})
end

describe('lead / worker', function()
  local root
  before_each(function()
    root = h.workspace({ ['a.txt'] = 'hello\nworld\n' })
  end)

  local function build(lead_script, worker_script, cfg)
    local ln, wn = 0, 0
    local backend = Mock.new(function(messages, _, req)
      if req.model == 'strong' then
        ln = ln + 1
        return lead_script(ln, messages, req)
      end
      wn = wn + 1
      return worker_script(wn, messages, req)
    end)
    local c = agent.build({ config = h.config(root, vim.tbl_deep_extend('force', { roles = { preset = 'lead', lead_model = 'strong' } }, cfg or {})), backend = backend })
    local r = { c = c, backend = backend }
    c.events:on('done', function(s)
      r.done = s
    end)
    c.events:on('approval_request', function(item)
      r.asked = (r.asked or 0) + 1
      vim.schedule(function()
        c:approve(item.id, { action = r.deny or 'approve' })
      end)
    end)
    return r
  end

  local function wait_done(r)
    h.wait(function()
      return r.done ~= nil
    end, 10000)
    assert(r.done, 'not done: ' .. r.c:state())
    return r.done
  end

  it('the lead delegates; the worker reads, edits (with approval) and reports; the lead gets the record', function()
    local report
    local r = build(function(n, messages)
      if n == 1 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Replace "world" with "there" in a.txt.', files = { 'a.txt' }, done_when = 'a.txt line 2 is "there"' } } } }
      end
      report = messages[#messages].content
      return { content = 'Verified: a.txt now says there.' }
    end, function(n)
      if n == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } } }
      elseif n == 2 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
      end
      return { content = 'Changed a.txt line 2 to "there".' }
    end)
    r.c:submit('fix a.txt')
    local d = wait_done(r)
    assert.are.equal('COMPLETED', d.state)
    assert.are.equal('hello\nthere\n', h.read(root .. '/a.txt'))
    assert.are.equal(1, r.asked, 'the worker\'s edit asked for approval')
    -- the lead: strong model, lead prompt, worker tool
    local lead_req, worker_req
    for _, q in ipairs(r.backend.requests) do
      if q.model == 'strong' then
        lead_req = lead_req or q
      else
        worker_req = worker_req or q
      end
    end
    assert.is_truthy(lead_req.system_prompt:find('<lead_role>', 1, true))
    assert.is_true(vim.tbl_contains(names(lead_req.tools), 'worker'))
    -- the worker: selected model, worker prompt, no nesting
    assert.are.equal('mock-model', worker_req.model)
    assert.is_truthy(worker_req.system_prompt:find('<worker_role>', 1, true))
    assert.is_false(vim.tbl_contains(names(worker_req.tools), 'worker'))
    assert.is_true(vim.tbl_contains(names(worker_req.tools), 'edit_file'))
    assert.is_truthy(worker_req.messages[1].content:find('Done when: a.txt line 2 is "there"', 1, true))
    -- what the lead got back
    assert.is_truthy(report:find('Worker report (mock-model, 3 steps):\nChanged a.txt line 2', 1, true), report)
    assert.is_truthy(report:find('Actions (recorded by coagent):', 1, true))
    assert.is_truthy(report:find('✓ Edit a.txt', 1, true), report)
    assert.is_truthy(report:find('Files changed by the worker: a.txt', 1, true), report)
    assert.is_truthy(report:find('+there', 1, true))
    -- the worker's file contents stay out of the lead's history
    for _, m in ipairs(r.c.session.messages) do
      assert.is_nil((m.content or ''):find('1\thello', 1, true))
    end
    -- the timeline marks the worker's actions; usage is per role
    local marked = 0
    for _, it in ipairs(r.c.session.items) do
      if it.type == 'tool' and it.worker then
        marked = marked + 1
      end
    end
    assert.are.equal(2, marked)
    assert.is_truthy(r.c.session.usage_totals.roles.worker, vim.inspect(r.c.session.usage_totals))
  end)

  it('the lead edits and runs nothing itself by default; roles.lead_hands = true gives it the tools', function()
    local denied
    local r = build(function(n, messages)
      if n == 1 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
      end
      denied = messages[#messages].content
      return { content = 'ok' }
    end, function()
      return { content = 'unused' }
    end)
    r.c:submit('fix a.txt')
    assert.are.equal('COMPLETED', wait_done(r).state)
    assert.are.equal('hello\nworld\n', h.read(root .. '/a.txt'))
    assert.is_nil(r.asked)
    assert.is_truthy(denied:find('as the lead you do not edit files or run commands yourself', 1, true), denied)
    local lead_req = r.backend.requests[1]
    local tools = names(lead_req.tools)
    for _, t in ipairs({ 'worker', 'read_file', 'delegate' }) do
      assert.is_true(vim.tbl_contains(tools, t), t)
    end
    for _, t in ipairs({ 'edit_file', 'write_file', 'run_command', 'start_process' }) do
      assert.is_false(vim.tbl_contains(tools, t), t)
    end
    assert.is_truthy(lead_req.system_prompt:find('You do not edit files or run commands yourself', 1, true))
    assert.is_falsy(lead_req.system_prompt:find('Do small things yourself', 1, true))

    local r2 = build(function(n)
      if n == 1 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
      end
      return { content = 'ok' }
    end, function()
      return { content = 'unused' }
    end, { roles = { lead_hands = true } })
    r2.c:submit('fix a.txt')
    assert.are.equal('COMPLETED', wait_done(r2).state)
    assert.are.equal('hello\nthere\n', h.read(root .. '/a.txt'))
    local tools2 = names(r2.backend.requests[1].tools)
    assert.is_true(vim.tbl_contains(tools2, 'edit_file'))
    assert.is_true(vim.tbl_contains(tools2, 'run_command'))
    assert.is_truthy(r2.backend.requests[1].system_prompt:find('Do small things yourself', 1, true))
  end)

  it('deny & stop inside the worker stops the whole task', function()
    local r = build(function(n)
      if n == 1 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'run it' } } } }
      end
      return { content = 'should not happen' }
    end, function()
      return { tool_calls = { { name = 'run_command', arguments = { command = 'echo hi' } } } }
    end)
    r.deny = 'deny_stop'
    r.c:submit('go')
    local d = wait_done(r)
    assert.are.equal('CANCELLED', d.state)
  end)

  it('limits what the lead reads itself; the worker reads freely; reads are counted per role', function()
    local lines = {}
    for i = 1, 500 do
      lines[i] = string.format('line %03d %s', i, string.rep('x', 200))
    end
    h.write(root .. '/big.py', table.concat(lines, '\n') .. '\n')
    local outs = {}
    local r = build(function(n, messages)
      if n > 1 then
        table.insert(outs, messages[#messages].content)
      end
      if n == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'big.py' } } } }
      elseif n == 2 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'big.py', start_line = 1, end_line = 290 } } } }
      elseif n == 3 then
        -- 290 lines of ~210 bytes is past the 40 KB budget: only short reads now
        return { tool_calls = { { name = 'read_file', arguments = { path = 'big.py', start_line = 300, end_line = 400 } } } }
      elseif n == 4 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'big.py', start_line = 300, end_line = 330 } } } }
      elseif n == 5 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'read all of big.py' } } } }
      end
      return { content = 'done' }
    end, function(n)
      if n == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'big.py', start_line = 1, end_line = 499 } } } }
      end
      return { content = 'big.py: line 120 `line 120 xxx`' }
    end, { roles = { lead_reads = { budget_bytes = 40 * 1024 } }, limits = { max_tool_output_bytes = 200 * 1024 } })
    r.c:submit('look at big.py')
    local d = wait_done(r)
    assert.are.equal('COMPLETED', d.state)
    assert.is_truthy(outs[1]:find('LEAD READ LIMIT: this would read 500 lines of big.py (500 lines in total); you read at most 300 lines per call', 1, true), outs[1])
    assert.is_truthy(outs[2]:find('1\tline 001', 1, true))
    assert.is_truthy(outs[3]:find('at most 40 lines per call now that your read budget for this task (40 KB) is used up', 1, true), outs[3])
    assert.is_truthy(outs[4]:find('300\tline 300', 1, true))
    assert.is_truthy(outs[5]:find('Worker report', 1, true))
    local rb = r.c.session.read_bytes
    assert.is_true(rb.lead > 40 * 1024 and rb.lead < 80 * 1024, tostring(rb.lead))
    assert.is_true(rb.worker > 90 * 1024, tostring(rb.worker))
    assert.are.equal(rb.lead, r.c.task.lead_read_bytes)
  end)

  it('explorer and worker reports quote the lines they point to', function()
    assert.is_truthy(require('coagent.agent.subagent').PROMPT:find('short verbatim quote', 1, true))
    assert.is_truthy(require('coagent.agent.worker').ROLE:find('short verbatim quote', 1, true))
    assert.is_truthy(require('coagent.agent.worker').LEAD:find('Your reads are limited per call and per task', 1, true))
  end)

  it('without a stronger lead model the task runs on the selected model alone, and says so', function()
    local c = agent.build({ config = h.config(root, { roles = { preset = 'lead' } }), backend = Mock.new({ { content = 'ok' } }) })
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('hi')
    h.wait(function()
      return done ~= nil
    end)
    local req = c.backend.requests[1]
    assert.are.equal('mock-model', req.model)
    assert.is_false(vim.tbl_contains(names(req.tools), 'worker'))
    local warned = false
    for _, it in ipairs(c.session.items) do
      if it.type == 'notice' and (it.text or ''):find('needs a stronger model for the lead', 1, true) then
        warned = true
      end
    end
    assert.is_true(warned)
  end)
  it('continue_previous: the previous worker goes on with its context, when the lead chooses it', function()
    local reports = {}
    local r = build(function(n, messages)
      if n > 1 then
        table.insert(reports, messages[#messages].content)
      end
      if n == 1 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Read a.txt and replace "world" with "there".' } } } }
      elseif n == 2 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Also replace "hello" with "hi".', continue_previous = true } } } }
      elseif n == 3 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Unrelated: list the files.' } } } }
      end
      return { content = 'done' }
    end, function(n)
      if n == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } } }
      elseif n == 2 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
      elseif n == 3 then
        return { content = 'replaced world', input_tokens = 2000 }
      elseif n == 4 then
        -- continued: no re-read needed, the edit goes straight on
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'hello', new_string = 'hi' } } } }
      elseif n == 5 then
        return { content = 'replaced hello', input_tokens = 2600 }
      end
      return { content = 'a.txt' }
    end)
    r.c:submit('fix a.txt')
    assert.are.equal('COMPLETED', wait_done(r).state)
    assert.are.equal('hi\nthere\n', h.read(root .. '/a.txt'))
    local worker_reqs = vim.tbl_filter(function(q)
      return q.model ~= 'strong'
    end, r.backend.requests)
    -- the second assignment's first request carries the first one's history
    local second = worker_reqs[4].messages
    assert.is_truthy(second[1].content:find('replace "world"', 1, true))
    assert.is_truthy(second[#second].content:find('Next assignment from the lead', 1, true))
    assert.is_truthy(second[#second].content:find('Also replace "hello"', 1, true))
    -- the third (no continue_previous) starts empty
    local third = worker_reqs[6].messages
    assert.are.equal(1, #third)
    assert.is_truthy(reports[1]:find('Worker context: ~2000 tokens', 1, true))
    assert.is_truthy(reports[2]:find('continued the previous worker', 1, true))
    local lead_req = r.backend.requests[1]
    assert.is_truthy(lead_req.system_prompt:find('continue_previous', 1, true))
  end)

  it('continue_previous starts a new worker when the context is too large, saying why', function()
    local report
    local r = build(function(n, messages)
      if n == 1 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Read a.txt.' } } } }
      elseif n == 2 then
        return { tool_calls = { { name = 'worker', arguments = { task = 'Now edit it.', continue_previous = true } } } }
      end
      report = messages[#messages].content
      return { content = 'done' }
    end, function(n)
      if n == 1 then
        return { content = 'read it', input_tokens = 50000 }
      end
      return { content = 'ok' }
    end)
    r.c:submit('go')
    assert.are.equal('COMPLETED', wait_done(r).state)
    local worker_reqs = vim.tbl_filter(function(q)
      return q.model ~= 'strong'
    end, r.backend.requests)
    assert.are.equal(1, #worker_reqs[2].messages)
    assert.is_truthy(report:find('a new worker: the previous worker\'s context (~50000 tokens) is over roles.worker.max_continue_tokens (30000)', 1, true), report)
  end)
  it('after critic points, the lead is told the last worker can go on with its context', function()
    local note
    local wn = 0
    local backend = Mock.new(function(messages, _, req)
      if req.role == 'critic' then
        return { content = '1. a.txt line 1 should also change.' }
      end
      if req.model == 'strong' then
        local last = messages[#messages]
        if last.role == 'user' and last.content:find('independent critic', 1, true) then
          note = last.content
          return { tool_calls = { { name = 'worker', arguments = { task = 'Fix line 1 as the critic said.', continue_previous = true } } } }
        end
        if #vim.tbl_filter(function(m)
          return m.role == 'tool'
        end, messages) == 0 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Replace "world" with "there" in a.txt.' } } } }
        end
        return { content = 'Done: a.txt updated.' }
      end
      wn = wn + 1
      if wn == 1 then
        return { tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } } }
      elseif wn == 2 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
      elseif wn == 3 then
        return { content = 'replaced', input_tokens = 3000 }
      elseif wn == 4 then
        return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'hello', new_string = 'hi' } } } }
      end
      return { content = 'fixed line 1' }
    end)
    local c = agent.build({
      config = h.config(root, { mode = 'auto', auto = { workspaces = { root } }, roles = { preset = 'lead', lead_model = 'strong', final_check = 'critic', critic_model = 'opus' } }),
      backend = backend,
    })
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('fix a.txt')
    h.wait(function()
      return done ~= nil
    end, 15000)
    assert.are.equal('COMPLETED', done and done.state)
    assert.is_truthy(note, 'the critic\'s points reached the lead')
    assert.is_truthy(note:find('continue_previous: true (context ~3000 tokens)', 1, true), note)
    assert.are.equal('hi\nthere\n', h.read(root .. '/a.txt'))
  end)
  describe('the stronger worker (roles.worker_strong_model)', function()
    local STRONG = { roles = { worker_strong_model = 'sol' } }
    local function worker_models(r)
      local out = {}
      for _, q in ipairs(r.backend.requests) do
        if q.role == 'worker' and #q.messages == 1 then
          table.insert(out, q.model) -- the first request of each assignment
        end
      end
      return out
    end

    it('two failed assignments in a row switch to it; a success goes back to the worker model', function()
      local reports = {}
      local r = build(function(n, messages)
        if n > 1 then
          table.insert(reports, messages[#messages].content)
        end
        if n <= 4 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Make the check pass (' .. n .. ').' } } } }
        end
        return { content = 'done' }
      end, function(_, messages, req)
        local first = #messages == 1
        local text = messages[1].content
        if first and (text:find('(1)', 1, true) or text:find('(2)', 1, true)) then
          return { tool_calls = { { name = 'run_command', arguments = { command = 'ls no_such_file_here' } } } }
        elseif first then
          return { tool_calls = { { name = 'run_command', arguments = { command = 'ls a.txt' } } } }
        end
        return { content = 'report from ' .. req.model }
      end, STRONG)
      r.c:submit('go')
      assert.are.equal('COMPLETED', wait_done(r).state)
      assert.are.same({ 'mock-model', 'mock-model', 'sol', 'mock-model' }, worker_models(r))
      assert.is_truthy(reports[1]:find('coagent counts this assignment as failed (its last command failed).', 1, true), reports[1])
      assert.is_truthy(reports[2]:find('the next one runs on the stronger worker sol', 1, true), reports[2])
      assert.is_truthy(reports[3]:find('Worker report (sol, 2 steps; the stronger worker, after 2 failed assignments in a row)', 1, true), reports[3])
      assert.is_nil(reports[4]:find('stronger worker', 1, true), reports[4])
      -- the lead is told how it works
      local lead_req = r.backend.requests[1]
      assert.is_truthy(lead_req.system_prompt:find('A stronger worker (sol) takes the assignments the worker (mock-model) fails', 1, true))
      assert.is_truthy(lead_req.system_prompt:find('once per task', 1, true))
    end)

    it('the lead gets it on request once per task; corrects_previous counts the previous one as failed', function()
      local reports = {}
      local r = build(function(n, messages)
        if n > 1 then
          table.insert(reports, messages[#messages].content)
        end
        local args = ({
          { task = 'hard part', strong = true, why = 'subtle locking' },
          { task = 'another hard part', strong = true },
          { task = 'fix it', corrects_previous = true },
          { task = 'fix it again', corrects_previous = true },
        })[n]
        if args then
          return { tool_calls = { { name = 'worker', arguments = args } } }
        end
        return { content = 'done' }
      end, function(_, _, req)
        return { content = 'ok from ' .. req.model }
      end, STRONG)
      r.c:submit('go')
      assert.are.equal('COMPLETED', wait_done(r).state)
      -- 1: granted; 2: refused (the one request is used); 3: one failure (2 corrected);
      -- 4: two in a row (2 and 3 corrected) -> the stronger worker
      assert.are.same({ 'sol', 'mock-model', 'mock-model', 'sol' }, worker_models(r))
      assert.is_truthy(reports[1]:find('the stronger worker, your request (subtle locking)', 1, true), reports[1])
      assert.is_truthy(reports[2]:find('strong: true not granted (your 1 request per task is used): this ran on mock-model.', 1, true), reports[2])
    end)

    it('after the critic\'s points the next assignment runs on it', function()
      local note
      local backend = Mock.new(function(messages, _, req)
        if req.role == 'critic' then
          return { content = '1. a.txt line 1 should also change.' }
        end
        if req.model == 'strong' then
          local last = messages[#messages]
          if last.role == 'user' and last.content:find('independent critic', 1, true) then
            note = last.content
            return { tool_calls = { { name = 'worker', arguments = { task = 'Fix line 1 as the critic said.', continue_previous = true } } } }
          end
          if #vim.tbl_filter(function(m)
            return m.role == 'tool'
          end, messages) == 0 then
            return { tool_calls = { { name = 'worker', arguments = { task = 'Replace "world" with "there" in a.txt.' } } } }
          end
          return { content = 'Done: a.txt updated.' }
        end
        if #messages == 1 then
          local old, new = 'world', 'there'
          if messages[1].content:find('line 1', 1, true) then
            old, new = 'hello', 'hi'
          end
          return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = old, new_string = new } } } }
        end
        return { content = 'edited by ' .. req.model }
      end)
      local c = agent.build({
        config = h.config(root, { mode = 'auto', auto = { workspaces = { root } }, roles = { preset = 'lead', lead_model = 'strong', final_check = 'critic', critic_model = 'opus', worker_strong_model = 'sol' } }),
        backend = backend,
      })
      local done
      c.events:on('done', function(s)
        done = s
      end)
      c:submit('fix a.txt')
      h.wait(function()
        return done ~= nil
      end, 15000)
      assert.are.equal('COMPLETED', done and done.state)
      assert.is_truthy(note:find('Your next worker assignment runs on the stronger worker sol', 1, true), note)
      assert.is_nil(note:find('continue_previous: true (context', 1, true), note)
      local models = {}
      for _, q in ipairs(backend.requests) do
        if q.role == 'worker' and #q.messages == 1 then
          table.insert(models, q.model)
        end
      end
      assert.are.same({ 'mock-model', 'sol' }, models)
      assert.are.equal('hi\nthere\n', h.read(root .. '/a.txt'))
    end)
  end)

  describe('lead / worker information sharing improvements', function()
    it('includes intent and rejected alternatives in the worker brief', function()
      local r = build(function(n)
        if n == 1 then
          return {
            tool_calls = {
              {
                name = 'worker',
                arguments = {
                  task = 'Update greeting in a.txt.',
                  intent = 'Keep backward compatibility with downstream line parser.',
                  rejected = { 'Do not rewrite the file as JSON', 'Do not rename a.txt' },
                  files = { 'a.txt' },
                  done_when = 'Line 2 is updated',
                },
              },
            },
          }
        end
        return { content = 'done' }
      end, function()
        return { content = 'ok' }
      end)
      r.c:submit('update greeting')
      assert.are.equal('COMPLETED', wait_done(r).state)
      local worker_req
      for _, q in ipairs(r.backend.requests) do
        if q.role == 'worker' then
          worker_req = q
          break
        end
      end
      assert.is_truthy(worker_req)
      local msg = worker_req.messages[1].content
      assert.is_truthy(msg:find('Intent (why this approach): Keep backward compatibility', 1, true), msg)
      assert.is_truthy(msg:find('Rejected alternatives / do not do:', 1, true), msg)
      assert.is_truthy(msg:find('- Do not rewrite the file as JSON', 1, true), msg)
      assert.is_truthy(msg:find('- Do not rename a.txt', 1, true), msg)
    end)

    it('shares a byte-identical AGENTS.md + ledger digest fixed prefix across workers and respects share_ledger = false', function()
      h.write(root .. '/AGENTS.md', 'Always run pytest before finishing.\n')
      local ledger_dir = vim.fn.tempname()
      local r = build(function(n)
        if n == 1 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'First assignment.' } } } }
        elseif n == 2 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Second assignment.' } } } }
        end
        return { content = 'done' }
      end, function()
        return { content = 'ok' }
      end, { ledger = { dir = ledger_dir, auto_update = false, auto_create = false } })
      r.c.ledger:ensure()
      r.c.ledger:update_sections('goals', { Objective = 'Keep signal RMSE below 0.05.' })

      r.c:submit('run two worker tasks')
      assert.are.equal('COMPLETED', wait_done(r).state)
      local wreqs = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r.backend.requests)
      assert.are.equal(2, #wreqs)
      -- Both workers share the exact same fixed system prefix (AGENTS.md + ledger digest) for prompt caching
      assert.are.equal(wreqs[1].system_prompt, wreqs[2].system_prompt)
      assert.is_truthy(wreqs[1].system_prompt:find('Always run pytest before finishing.', 1, true))
      assert.is_truthy(wreqs[1].system_prompt:find('<project_ledger', 1, true))
      assert.is_truthy(wreqs[1].system_prompt:find('Keep signal RMSE below 0.05.', 1, true))

      -- share_ledger = false omits ledger digest from worker system prompt
      local r2 = build(function(n)
        if n == 1 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Only assignment.' } } } }
        end
        return { content = 'done' }
      end, function()
        return { content = 'ok' }
      end, { ledger = { dir = ledger_dir, auto_update = false, auto_create = false }, roles = { worker = { share_ledger = false } } })
      r2.c:submit('run without shared ledger')
      assert.are.equal('COMPLETED', wait_done(r2).state)
      local w2 = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r2.backend.requests)[1]
      assert.is_nil(w2.system_prompt:find('<project_ledger rev=', 1, true))
      assert.is_nil(w2.system_prompt:find('Keep signal RMSE below 0.05.', 1, true))
    end)

    it('plan_only runs read-only, blocks write/exec calls, and hands off seamlessly via continue_previous', function()
      local plan_report
      local r = build(function(n, messages)
        if n == 1 then
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Inspect a.txt and plan how to change "world" to "there".', files = { 'a.txt' }, plan_only = true } },
            },
          }
        elseif n == 2 then
          plan_report = messages[#messages].content
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Plan approved. Apply the edit to a.txt now.', continue_previous = true } },
            },
          }
        end
        return { content = 'all done' }
      end, function(n)
        if n == 1 then
          return { tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } } }
        elseif n == 2 then
          -- Worker attempts an edit during plan_only: must be denied!
          return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'oops' } } } }
        elseif n == 3 then
          return { content = 'Plan:\n1. Edit a.txt line 2: world -> there.\n2. Verify file contents.', input_tokens = 1500 }
        elseif n == 4 then
          -- Continued execution pass: file already read in plan_only, edit succeeds immediately
          return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'there' } } } }
        end
        return { content = 'Applied the approved plan to a.txt.' }
      end)

      r.c:submit('plan then edit a.txt')
      assert.are.equal('COMPLETED', wait_done(r).state)
      assert.are.equal('hello\nthere\n', h.read(root .. '/a.txt'))
      assert.is_truthy(plan_report:find('plan only (read-only)', 1, true), plan_report)
      assert.is_truthy(plan_report:find('continue_previous: true', 1, true), plan_report)

      local wreqs = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r.backend.requests)
      -- During plan_only (request 1), no write/exec tools were offered
      local plan_tools = names(wreqs[1].tools)
      assert.is_true(vim.tbl_contains(plan_tools, 'read_file'))
      assert.is_false(vim.tbl_contains(plan_tools, 'edit_file'))
      assert.is_false(vim.tbl_contains(plan_tools, 'run_command'))
      -- During continue_previous execution pass (request 4), system_prompt stayed identical (cache hit!) and history continued
      assert.are.equal(wreqs[1].system_prompt, wreqs[4].system_prompt)
      assert.is_true(#wreqs[4].messages > 1)
      assert.is_true(vim.tbl_contains(names(wreqs[4].tools), 'edit_file'))
    end)

    it('shares task_board notes lazily: lead posts, worker sees title index only and reads full body on demand', function()
      local r = build(function(n)
        if n == 1 then
          return {
            tool_calls = {
              {
                name = 'task_board',
                arguments = {
                  action = 'post',
                  title = 'Output schema contract',
                  body = 'Every metric function must return float rounded to 4 decimals (SECRET_SPEC_42).',
                },
              },
            },
          }
        elseif n == 2 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Check the shared board and post your finding.' } } } }
        elseif n == 3 then
          return { tool_calls = { { name = 'worker', arguments = { task = 'Second worker checks board index.' } } } }
        end
        return { content = 'done' }
      end, function(n)
        if n == 1 then
          return { tool_calls = { { name = 'task_board', arguments = { action = 'read', id = 'B-1' } } } }
        elseif n == 2 then
          return { tool_calls = { { name = 'task_board', arguments = { action = 'post', title = 'Caller audit', body = 'a.txt is the only caller.' } } } }
        end
        return { content = 'checked' }
      end)

      r.c:submit('coordinate via task board')
      assert.are.equal('COMPLETED', wait_done(r).state)

      local wreqs = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r.backend.requests)
      -- First worker received ONLY the title index in its brief (body is NOT eagerly dumped)
      local w1_brief = wreqs[1].messages[1].content
      assert.is_truthy(w1_brief:find('Shared task board', 1, true), w1_brief)
      assert.is_truthy(w1_brief:find('B-1 [lead]: Output schema contract', 1, true), w1_brief)
      assert.is_nil(w1_brief:find('SECRET_SPEC_42', 1, true))

      -- After calling task_board(action="read", id="B-1"), the worker received the full body
      local w1_after_read = wreqs[2].messages[#wreqs[2].messages].content
      assert.is_truthy(w1_after_read:find('SECRET_SPEC_42', 1, true), w1_after_read)

      -- Second worker sees both B-1 [lead] and B-2 [worker] in its title index
      local w2_brief = wreqs[#wreqs].messages[1].content
      assert.is_truthy(w2_brief:find('B-1 [lead]: Output schema contract', 1, true), w2_brief)
      assert.is_truthy(w2_brief:find('B-2 [worker]: Caller audit', 1, true), w2_brief)

      -- Single-agent mode does NOT expose task_board (zero token overhead outside lead preset)
      local single_backend = Mock.new({ { content = 'ok' } })
      local cs = agent.build({ config = h.config(root, { roles = { preset = 'single' } }), backend = single_backend })
      local sdone
      cs.events:on('done', function(s)
        sdone = s
      end)
      cs:submit('hello')
      h.wait(function()
        return sdone ~= nil
      end)
      assert.is_false(vim.tbl_contains(names(single_backend.requests[1].tools), 'task_board'))
    end)

    it('plan_only preserves strong worker escalation and continue_previous without burning extra lead_requests', function()
      local exec_report
      local Worker = require('coagent.agent.worker')
      local continuable_after_plan
      local r
      r = build(function(n, messages)
        if n == 1 then
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Plan tricky fix on a.txt', plan_only = true, strong = true, why = 'subtle bug' } },
            },
          }
        elseif n == 2 then
          continuable_after_plan = Worker.continuable(r.c)
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Execute the plan on a.txt', continue_previous = true, strong = true } },
            },
          }
        elseif n == 3 then
          exec_report = messages[#messages].content
          return { content = 'done' }
        end
        return { content = 'done' }
      end, function(n)
        if n == 1 then
          return { tool_calls = { { name = 'read_file', arguments = { path = 'a.txt' } } } }
        elseif n == 2 then
          return { content = 'Plan: replace world with fixed.', input_tokens = 1200 }
        elseif n == 3 then
          return { tool_calls = { { name = 'edit_file', arguments = { path = 'a.txt', old_string = 'world', new_string = 'fixed' } } } }
        end
        return { content = 'Executed.' }
      end, {
        roles = { worker_strong_model = 'strong-worker', worker_strong = { lead_requests = 1 } },
      })

      r.c:submit('fix a.txt carefully')
      assert.are.equal('COMPLETED', wait_done(r).state)
      assert.are.equal('hello\nfixed\n', h.read(root .. '/a.txt'))
      -- continuable() recognizes worker_strong_model too
      assert.are.equal(1200, continuable_after_plan)
      -- Both plan_only and the continued execution ran on strong-worker, keeping history!
      local wreqs = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r.backend.requests)
      assert.are.equal('strong-worker', wreqs[1].model)
      assert.are.equal('strong-worker', wreqs[3].model)
      assert.is_truthy(exec_report:find('continued the previous worker', 1, true), exec_report)
      assert.is_nil(exec_report:find('strong: true not granted', 1, true), exec_report)
    end)

    it('plan_only after critic points does not clear worker_after_critic before execution', function()
      local exec_report
      local r
      r = build(function(n, messages)
        if n == 1 then
          r.c.task.worker_after_critic = true
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Plan critic fix on a.txt', plan_only = true } },
            },
          }
        elseif n == 2 then
          return {
            tool_calls = {
              { name = 'worker', arguments = { task = 'Execute critic fix on a.txt', continue_previous = true } },
            },
          }
        elseif n == 3 then
          exec_report = messages[#messages].content
          return { content = 'done' }
        end
        return { content = 'done' }
      end, function(n)
        if n == 1 then
          return { content = 'Plan ready.', input_tokens = 800 }
        end
        return { content = 'Applied.' }
      end, {
        roles = { worker_strong_model = 'strong-worker' },
      })

      r.c:submit('apply critic fixes')
      assert.are.equal('COMPLETED', wait_done(r).state)
      local wreqs = vim.tbl_filter(function(q)
        return q.role == 'worker'
      end, r.backend.requests)
      assert.are.equal('strong-worker', wreqs[1].model)
      assert.are.equal('strong-worker', wreqs[2].model)
      assert.is_truthy(exec_report:find('continued the previous worker', 1, true), exec_report)
      -- Cleared once real execution completes
      assert.is_nil(r.c.task.worker_after_critic)
    end)
  end)
end)
