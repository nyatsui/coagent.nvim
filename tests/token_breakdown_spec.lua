-- Tests for context window & token breakdown computation and visual UI
-- (:CoagentContext / :CoagentTokens / /context / /tokens / :CoagentUsage context).
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local agent = require('coagent.agent')
local Breakdown = require('coagent.agent.token_breakdown')
local TokensUI = require('coagent.ui.tokens')
local Slash = require('coagent.ui.slash')

describe('token_breakdown: computation', function()
  it('breaks down user prompts, model output, tool outputs, harness (prompt/tools/mcp/memory), reserve, and cache', function()
    local root = h.workspace({
      ['AGENTS.md'] = 'Project convention: always run pytest.\n' .. string.rep('rule line\n', 20),
      ['a.py'] = 'x = 1\n',
    })
    local step = 0
    local backend = Mock.new(function()
      step = step + 1
      if step == 1 then
        return {
          content = 'Let me read a.py first.',
          tool_calls = { { id = 'tc1', name = 'read_file', arguments = '{"path":"a.py"}' } },
          input_tokens = 12000,
          cached_tokens = 8000,
          cache_write_tokens = 1000,
          output_tokens = 350,
          reasoning_tokens = 120,
          tokens = 12350,
          max_tokens = 128000,
        }
      end
      return {
        content = 'Finished inspecting a.py — everything looks clean.',
        input_tokens = 15000,
        cached_tokens = 11250,
        cache_write_tokens = 500,
        output_tokens = 420,
        reasoning_tokens = 150,
        tokens = 15420,
        max_tokens = 128000,
      }
    end)

    local c = agent.build({
      config = h.config(root, { harness = { profile = 'compact' } }),
      backend = backend,
    })
    -- Register a fake MCP tool to verify MCP tool schema accounting
    c.registry:register({
      name = 'mcp_demo_tool',
      kind = 'read',
      mcp = true,
      description = 'A demo MCP tool for testing token breakdown.',
      schema = { type = 'object', properties = { q = { type = 'string' } } },
      run = function()
        return { ok = true, output = 'ok' }
      end,
    })

    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('Inspect a.py and summarize it')
    h.wait(function()
      return done ~= nil
    end, 10000)

    local bd = Breakdown.compute(c)
    assert.are.equal('compact', bd.harness_profile)
    assert.are.equal(128000, bd.window)
    assert.is_true(bd.calibrated)
    -- All context buckets are positive and sum cleanly to window with reserve
    assert.is_true(bd.segments.user_prompts > 0)
    assert.is_true(bd.segments.assistant_output > 0)
    assert.is_true(bd.segments.tool_outputs > 0)
    assert.is_true(bd.segments.system_prompt > 0)
    assert.is_true(bd.segments.builtin_tools > 0)
    assert.is_true(bd.segments.mcp_tools > 0)
    assert.is_true(bd.segments.memory_files > 0)
    assert.are.equal(1, bd.counts.mcp_tools)
    assert.is_true(bd.counts.builtin_tools > 0)
    assert.are.equal(bd.window, bd.used + bd.buffer + bd.free)
    -- Calibrated used total matches API-reported last input_tokens (within rounding of bucket count)
    assert.is_true(math.abs(bd.used - 15000) <= 10, string.format('used=%d expected ~15000', bd.used))

    -- Prompt cache metrics reflect API-reported numbers accurately
    assert.is_true(bd.cache.last.available)
    assert.are.equal(15000, bd.cache.last.input_tokens)
    assert.are.equal(11250, bd.cache.last.cached_tokens)
    assert.are.equal(500, bd.cache.last.cache_write_tokens)
    assert.are.equal(3250, bd.cache.last.uncached_input)
    assert.are.equal(420, bd.cache.last.output_tokens)
    assert.are.equal(150, bd.cache.last.reasoning_tokens)
    assert.is_true(math.abs(bd.cache.last.hit_pct - 75.0) < 0.01)

    assert.is_true(bd.cache.session.available)
    assert.are.equal(2, bd.cache.session.requests)
    assert.are.equal(27000, bd.cache.session.input_tokens)
    assert.are.equal(19250, bd.cache.session.cached_tokens)
  end)

  it('works cleanly before any request has run (estimated mode) and handles compact summary', function()
    local root = h.workspace({ ['x.py'] = 'print(1)\n' })
    local c = agent.build({
      config = h.config(root, { harness = { profile = 'standard' } }),
      backend = Mock.new({}),
    })
    c.session.compact_summary = { upto = 2, content = 'Conversation summary: earlier discussion about architecture.' }
    c.session.messages = {
      { role = 'user', content = 'old q' },
      { role = 'assistant', content = 'old a' },
      { role = 'user', content = 'new question here' },
    }
    local bd = Breakdown.compute(c)
    assert.is_false(bd.calibrated)
    assert.is_false(bd.cache.last.available)
    assert.is_true(bd.segments.compact_summary > 0)
    assert.is_true(bd.segments.user_prompts > 0)
    assert.is_true(bd.segments.system_prompt > 0)
    assert.is_true(bd.segments.builtin_tools > 0)
    assert.are.equal(bd.window, bd.used + bd.buffer + bd.free)
  end)
end)

describe('token_breakdown: visual UI and commands', function()
  it('renders color-coded stacked bars, category counts/percentages, and opens/closes the floating window', function()
    local root = h.workspace({ ['AGENTS.md'] = 'Keep tests green.\n' })
    local app = require('coagent')
    app._reset()
    app.setup({
      backend = Mock.new({
        {
          content = 'Hello!',
          input_tokens = 20000,
          cached_tokens = 15000,
          cache_write_tokens = 1000,
          output_tokens = 500,
          tokens = 20500,
          max_tokens = 100000,
        },
      }),
      root = root,
      session = { persist = false },
    })
    local c = app.controller()
    local done
    c.events:on('done', function(s)
      done = s
    end)
    c:submit('hi')
    h.wait(function()
      return done ~= nil
    end, 5000)

    local bd = Breakdown.compute(c)
    local rendered = TokensUI.render(bd)
    local text = table.concat(rendered.lines, '\n')
    assert.is_truthy(text:find('Context Window', 1, true))
    assert.is_truthy(text:find('User prompts', 1, true))
    assert.is_truthy(text:find('Assistant output', 1, true))
    assert.is_truthy(text:find('Tool outputs', 1, true))
    assert.is_truthy(text:find('Harness', 1, true))
    assert.is_truthy(text:find('System prompt', 1, true))
    assert.is_truthy(text:find('Built-in tools', 1, true))
    assert.is_truthy(text:find('Autocompact buffer', 1, true))
    assert.is_truthy(text:find('Free space', 1, true))
    assert.is_truthy(text:find('Prompt Cache', 1, true))
    assert.is_truthy(text:find('Cached input (read)', 1, true))
    assert.is_truthy(text:find('75.0% hit', 1, true))
    assert.is_true(#rendered.highlights > 10)

    -- Stacked bar allocates exact display width
    local bar_text, spans = TokensUI.build_bar({
      { value = 30, hl = 'CoagentTokUser' },
      { value = 20, hl = 'CoagentTokHarness' },
      { value = 50, hl = 'CoagentTokFree', char = '─' },
    }, 100, 50)
    assert.are.equal(50, vim.fn.strdisplaywidth(bar_text))
    assert.are.equal(3, #spans)

    -- Opening via public API (`coagent.context_breakdown` / `:CoagentUsage context`) works cleanly
    local win, buf = app.context_breakdown()
    assert.is_true(vim.api.nvim_win_is_valid(win))
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    pcall(vim.api.nvim_win_close, win, true)

    -- Slash commands `/context` and `/tokens` are registered
    local found_ctx, found_tok = false, false
    for _, cmd in ipairs(Slash.COMMANDS) do
      if cmd.name == 'context' then
        found_ctx = true
      elseif cmd.name == 'tokens' then
        found_tok = true
      end
    end
    assert.is_true(found_ctx)
    assert.is_true(found_tok)

    app._reset()
  end)
end)
