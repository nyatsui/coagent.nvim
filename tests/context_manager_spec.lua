-- Self-managed Context: immutable session history vs active context overlay,
-- inspect / drop_outputs / replace / compact / restore, protected items,
-- atomic validation & rollback, budget check on restore, auto / agent / hybrid
-- modes, cache invalidation tracking, session persistence, and /rewind pruning.
local h = require('tests.helpers')
local ContextManager = require('coagent.agent.context_manager')
local Session = require('coagent.agent.session')
local Mock = require('coagent.backend.mock')

describe('self-managed context', function()
  local agent, backend, root, script

  local function setup(extra)
    script = {}
    backend = Mock.new(function(messages, n, req)
      for _, s in ipairs(script) do
        local step = s(messages, n, req)
        if step then
          return step
        end
      end
      return { content = 'done' }
    end)
    agent = require('coagent')
    agent._reset()
    root = h.workspace({
      ['big.txt'] = string.rep('line of diagnostic output 0123456789\n', 120),
      ['small.txt'] = 'hello\n',
    }, { git = true })
    agent.setup(vim.tbl_deep_extend('force', {
      backend = backend,
      root = root,
      mode = 'auto',
      auto = { workspaces = { root } },
      session = { persist = false },
      ui = { render_throttle_ms = 0 },
      experiments = { dir = vim.fn.tempname() },
      ledger = { dir = vim.fn.tempname(), auto_update = false, auto_create = false },
      context = { archive_dir = vim.fn.tempname() },
    }, extra or {}))
    return agent.controller()
  end

  local function idle(c)
    assert.is_true(h.wait(function()
      return not c:busy()
    end))
    vim.wait(20)
  end

  local function tool_names(req)
    local out = {}
    for _, t in ipairs(req.tools or {}) do
      out[t.name] = true
    end
    return out
  end

  after_each(function()
    if agent then
      agent._reset()
    end
    vim.cmd('silent! tabonly | silent! only')
  end)

  it('defaults to auto mode where the context tool is not exposed', function()
    local c = setup()
    assert.are.equal('auto', ContextManager.mode(c.config))
    assert.is_true(c:submit('read small.txt'))
    idle(c)
    local names = tool_names(backend.requests[1])
    assert.is_nil(names.context)
  end)

  it('drops outputs and replaces ranges in Active Context without mutating immutable session.messages, and restores cleanly', function()
    local c = setup({ context = { management = 'agent' } })
    local seen_dropped_stub, seen_restored_full = false, false

    table.insert(script, function(messages, n)
      if n == 1 then
        return { tool_calls = { { id = 'c1', name = 'read_file', arguments = { path = 'big.txt' } } } }
      elseif n == 2 then
        return { tool_calls = { { id = 'c2', name = 'context', arguments = { action = 'inspect' } } } }
      elseif n == 3 then
        -- Drop m3 (the tool output of c1)
        return { tool_calls = { { id = 'c3', name = 'context', arguments = { action = 'drop_outputs', ids = { 'm3' } } } } }
      elseif n == 4 then
        -- Verify the active context sent to the model now has the compact stub for c1
        for _, m in ipairs(messages) do
          if m.role == 'tool' and m.tool_call_id == 'c1' and m.content:find('dropped by context manager', 1, true) then
            seen_dropped_stub = true
          end
        end
        -- Restore m3
        return { tool_calls = { { id = 'c4', name = 'context', arguments = { action = 'restore', ids = { 'm3' } } } } }
      elseif n == 5 then
        for _, m in ipairs(messages) do
          if m.role == 'tool' and m.tool_call_id == 'c1' and m.content:find('line of diagnostic output', 1, true) then
            seen_restored_full = true
          end
        end
        -- Replace m2-m3 (assistant c1 + tool c1) with a concise summary
        return { tool_calls = { { id = 'c5', name = 'context', arguments = { action = 'replace', ids = { 'm2-m3' }, summary = 'Read big.txt: 120 lines of diagnostic output.' } } } }
      end
      return { content = 'all done' }
    end)

    assert.is_true(c:submit('inspect big.txt and manage context'))
    idle(c)

    assert.is_true(tool_names(backend.requests[1]).context)
    assert.is_true(seen_dropped_stub)
    assert.is_true(seen_restored_full)

    -- Final request (n=6) received the replacement summary instead of m2-m3
    local last_req_msgs = backend.requests[#backend.requests].messages
    local found_summary = false
    for _, m in ipairs(last_req_msgs) do
      if m.role == 'user' and (m.content or ''):find('Context summary r1', 1, true) then
        found_summary = true
      end
    end
    assert.is_true(found_summary)

    -- Immutable session history STILL contains the original full m3 content!
    assert.is_truthy(c.session.messages[3].content:find('line of diagnostic output', 1, true))
    assert.is_true(c.session.context_ops.stats.drops >= 1)
    assert.is_true(c.session.context_ops.stats.restores >= 1)
    assert.is_true(c.session.context_ops.stats.replaces >= 1)
    assert.is_true(c.session.context_ops.stats.cache_invalidations >= 1)
  end)

  it('rejects invalid edits atomically without mutating state (protected items, split tool pairs, invalid IDs, over-budget restore)', function()
    local c = setup({ context = { management = 'agent' }, limits = { context_budget = 600 } })
    c.session.messages = {
      { role = 'user', content = 'Original task prompt', from_user = true, user_text = 'Original task prompt' },
      { role = 'assistant', content = '', tool_calls = { { id = 't1', name = 'read_file', arguments = '{}' } } },
      { role = 'tool', tool_call_id = 't1', content = string.rep('A', 4000) },
      { role = 'assistant', content = 'intermediate note' },
      { role = 'assistant', content = '', tool_calls = { { id = 't_active', name = 'context', arguments = '{}' } } },
    }
    local ops = ContextManager.ensure(c.session)
    local before_ops = vim.deepcopy(ops)

    -- 1. Cannot drop protected m1 (original task)
    local r1 = ContextManager.drop_outputs(c, { 'm1' }, 't_active')
    assert.is_false(r1.ok)
    assert.is_truthy(r1.output:find('protected', 1, true))

    -- 2. Cannot replace protected m1
    local r2 = ContextManager.replace(c, { 'm1-m3' }, 'summary', 't_active')
    assert.is_false(r2.ok)
    assert.is_truthy(r2.output:find('protected', 1, true))

    -- 3. Cannot replace active in-flight tool-call group (m5)
    local r3 = ContextManager.replace(c, { 'm5' }, 'summary', 't_active')
    assert.is_false(r3.ok)
    assert.is_truthy(r3.output:find('protected', 1, true))

    -- 4. Cannot split assistant tool_calls (m2) from its tool result (m3)
    local r4 = ContextManager.replace(c, { 'm2' }, 'summary', 't_active')
    assert.is_false(r4.ok)
    assert.is_truthy(r4.output:find('tool%-call group', 1, false))

    local r5 = ContextManager.replace(c, { 'm3-m4' }, 'summary', 't_active')
    assert.is_false(r5.ok)
    assert.is_truthy(r5.output:find('orphan', 1, true))

    -- 5. Invalid out-of-range ID rejected
    local r6 = ContextManager.drop_outputs(c, { 'm99' }, 't_active')
    assert.is_false(r6.ok)

    -- Verify zero unintended mutation occurred (only rejected counter incremented)
    assert.are.same(before_ops.dropped, c.session.context_ops.dropped)
    assert.are.same(before_ops.replacements, c.session.context_ops.replacements)
    assert.are.equal(6, c.session.context_ops.stats.rejected)

    -- 6. Drop large m3 (4000 bytes -> ~1143 tok > 600 budget), then attempting to restore it is rejected by budget check!
    local rd = ContextManager.drop_outputs(c, { 'm3' }, 't_active')
    assert.is_true(rd.ok)
    local rr = ContextManager.restore(c, { 'm3' }, 't_active')
    assert.is_false(rr.ok)
    assert.is_truthy(rr.output:find('exceed the context budget', 1, true))
    -- State stayed dropped after rejected restore
    assert.is_truthy(c.session.context_ops.dropped['3'])
  end)

  it('skips proactive auto-summary in agent mode and emits a one-time advisory hint in hybrid mode', function()
    -- Agent mode: auto_compact_tokens is ignored (no proactive summary request)
    local c = setup({
      context = { management = 'agent', auto_compact_tokens = 10 },
    })
    c.session.messages = {
      { role = 'user', content = 'task 1', from_user = true, user_text = 'task 1' },
      { role = 'assistant', content = string.rep('work ', 40) },
    }
    assert.is_true(c:submit('follow up'))
    idle(c)
    assert.are.equal(1, #backend.requests) -- no extra summary request!
    assert.is_nil(c.session.compact_summary)

    -- Hybrid mode: emits at most one advisory hint when crossing agent_hint_ratio
    local c2 = setup({
      context = { management = 'hybrid', agent_hint_ratio = 0.01 },
      limits = { context_budget = 5000 },
    })
    table.insert(script, function(_, n)
      if n == 1 then
        return { tool_calls = { { id = 'h1', name = 'read_file', arguments = { path = 'small.txt' } } } }
      elseif n == 2 then
        return { tool_calls = { { id = 'h2', name = 'read_file', arguments = { path = 'small.txt' } } } }
      end
      return { content = 'done' }
    end)
    assert.is_true(c2:submit('read twice'))
    idle(c2)
    local hints = 0
    for _, m in ipairs(c2.session.messages) do
      if m.role == 'tool' and (m.content or ''):find('[context hint:', 1, true) then
        hints = hints + 1
      end
    end
    assert.are.equal(1, hints)
  end)

  it('persists context_ops across session save/restore and prunes cleanly on /rewind', function()
    local c = setup({ context = { management = 'agent' } })
    c.session:checkpoint('first')
    c.session.messages = {
      { role = 'user', content = 'first', from_user = true, user_text = 'first' },
      { role = 'assistant', content = '', tool_calls = { { id = 'a1', name = 'read_file', arguments = '{}' } } },
      { role = 'tool', tool_call_id = 'a1', content = string.rep('x', 1000) },
    }
    c.session:checkpoint('second')
    table.insert(c.session.messages, { role = 'user', content = 'second', from_user = true, user_text = 'second' })
    table.insert(c.session.messages, { role = 'assistant', content = '', tool_calls = { { id = 'a2', name = 'read_file', arguments = '{}' } } })
    table.insert(c.session.messages, { role = 'tool', tool_call_id = 'a2', content = string.rep('y', 1000) })

    assert.is_true(ContextManager.drop_outputs(c, { 'm3', 'm6' }).ok)
    local ser = c.session:serialize()
    local restored = Session.deserialize(ser)
    assert.is_truthy(restored.context_ops.dropped['3'])
    assert.is_truthy(restored.context_ops.dropped['6'])
    -- Original history preserved intact in restored session
    assert.are.equal(1000, #restored.messages[3].content)

    -- Rewind to checkpoint 2 (drops m4..m6) -> m6 is pruned from context_ops, m3 remains
    restored:truncate(restored.checkpoints[2])
    assert.is_truthy(restored.context_ops.dropped['3'])
    assert.is_nil(restored.context_ops.dropped['6'])
  end)

  it('aligns inspect, drop_outputs, replace, restore budget, and compact with compact_summary and skips replaced ranges in compact', function()
    local c = setup({ context = { management = 'hybrid' } })
    -- Huge pre-summary history (m2..m4 = ~150k chars > budget if unsummarized) + compact tail (m5..m8)
    c.session.messages = {
      { role = 'user', content = 'original task', from_user = true, user_text = 'original task' },
      { role = 'assistant', content = '', tool_calls = { { id = 'old1', name = 'read_file', arguments = '{}' } } },
      { role = 'tool', tool_call_id = 'old1', content = string.rep('A', 240000) },
      { role = 'assistant', content = 'finished old phase' },
      -- post-summary turns
      { role = 'assistant', content = '', tool_calls = { { id = 'new1', name = 'read_file', arguments = '{}' } } },
      { role = 'tool', tool_call_id = 'new1', content = string.rep('B', 2000) },
      { role = 'assistant', content = '', tool_calls = { { id = 'new2', name = 'read_file', arguments = '{}' } } },
      { role = 'tool', tool_call_id = 'new2', content = string.rep('C', 2000) },
      { role = 'assistant', content = 'recent note' },
      { role = 'user', content = 'continue', from_user = true, user_text = 'continue' },
    }
    -- compact_summary collapses m2..m4 into ~50 tokens!
    c.session.compact_summary = { upto = 4, content = 'Completed old phase cleanly.' }

    -- 1. inspect uses M.project (active_tok << full_tok) and flags m2..m4 as summarized
    local insp = ContextManager.inspect(c, {})
    assert.is_true(insp.ok)
    assert.is_truthy(insp.output:find('Compact summary: covers m2-m4', 1, true), insp.output)
    assert.is_truthy(insp.output:find('m3 (tool', 1, true) and insp.output:find('[summarized]', 1, true), insp.output)

    -- 2. Dropping or replacing inside already-summarized m2..m4 is rejected cleanly
    assert.is_false(ContextManager.drop_outputs(c, { 'm3' }).ok)
    assert.is_false(ContextManager.replace(c, { 'm2-m4' }, 'dup').ok)

    -- 3. Drop m6 and restore m6: check_budget uses projected (post-summary) tokens, so restore SUCCEEDS
    --    (previously failed because unsummarized m3 alone exceeded the 64k mock model budget!)
    assert.is_true(ContextManager.drop_outputs(c, { 'm6' }).ok)
    local rest = ContextManager.restore(c, { 'm6' })
    assert.is_true(rest.ok, rest.output)

    -- 4. Replace m5-m6, then call compact(keep_recent=2): compact MUST skip m6 (already inside replacement r1)
    --    and only drop m8, without duplicating drops or cache_invalidations for m6!
    assert.is_true(ContextManager.replace(c, { 'm5-m6' }, 'Read B.').ok)
    local drops_before = c.session.context_ops.stats.drops
    local comp = ContextManager.compact(c, { keep_recent = 2, min_bytes = 600 })
    assert.is_true(comp.ok, comp.output)
    assert.is_nil(c.session.context_ops.dropped['3']) -- summarized: skipped
    assert.is_nil(c.session.context_ops.dropped['6']) -- already replaced by r1: skipped!
    assert.is_truthy(c.session.context_ops.dropped['8']) -- unreplaced large output: dropped!
    assert.are.equal(drops_before + 1, c.session.context_ops.stats.drops)
  end)
end)
