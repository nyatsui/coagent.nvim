-- Terminal Markdown renderer (coagent.ui.markdown) & /preview integration.
local h = require('tests.helpers')
local Mock = require('coagent.backend.mock')
local Md = require('coagent.ui.markdown')

describe('coagent.ui.markdown renderer', function()
  it('renders CJK + ASCII GFM tables with equal display width on every row and alignment', function()
    local src = table.concat({
      '| 項目 | モデル | 値 |',
      '| :--- | :---: | ---: |',
      '| 精度 | `opus-5.5` | **92.4%** |',
      '| 速度 | GPT 6 luna | 120ms |',
    }, '\n')

    local out = Md.render(src, { width = 80 })
    assert.are.equal(6, #out.lines)
    -- Box drawing borders present (heavy header rule ┝━┿━┥)
    assert.is_truthy(out.lines[1]:find('┌', 1, true))
    assert.is_truthy(out.lines[3]:find('┝', 1, true))
    assert.is_truthy(out.lines[6]:find('└', 1, true))
    -- Optional row separator between data rows (thin ├─┼─┤)
    local with_sep = Md.render(src, { width = 80, table_row_separator = true })
    assert.are.equal(7, #with_sep.lines)
    assert.is_truthy(with_sep.lines[3]:find('┝', 1, true))
    assert.is_truthy(with_sep.lines[5]:find('├', 1, true))
    -- Every single row of the table has the exact same terminal display width!
    local w1 = vim.fn.strdisplaywidth(out.lines[1])
    for i = 2, #out.lines do
      assert.are.equal(w1, vim.fn.strdisplaywidth(out.lines[i]), 'row ' .. i .. ': ' .. out.lines[i])
    end
    -- Inline markdown markers stripped cleanly inside cells
    local body = table.concat(out.lines, '\n')
    assert.is_truthy(body:find('opus-5.5', 1, true))
    assert.is_truthy(body:find('92.4%', 1, true))
    assert.is_nil(body:find('**92.4%**', 1, true))
    assert.is_nil(body:find('`opus-5.5`', 1, true))
  end)

  it('wraps wide table cells cleanly to fit narrow terminal widths', function()
    local src = table.concat({
      '| Column A | Column B |',
      '| --- | --- |',
      '| This is a very long description cell that must wrap cleanly | 日本語の長い説明文もしっかり折り返されること |',
    }, '\n')
    local out = Md.render(src, { width = 44 })
    assert.is_true(#out.lines > 5) -- wrapped into multi-line row
    local w1 = vim.fn.strdisplaywidth(out.lines[1])
    assert.is_true(w1 <= 44, 'table width ' .. w1 .. ' exceeded 44')
    for i = 2, #out.lines do
      assert.are.equal(w1, vim.fn.strdisplaywidth(out.lines[i]), 'row ' .. i .. ': ' .. out.lines[i])
    end
  end)

  it('renders headings, code blocks (including unclosed streaming fences), alerts, lists, tasks, and inline spans', function()
    local src = table.concat({
      '# タイトル',
      '## セクション',
      '### サブ',
      '',
      '> [!WARNING]',
      '> 注意事項: `foo_bar` と **重要** と [Docs](https://example.com)',
      '',
      '- [x] 完了タスク',
      '- [ ] 未完了タスク',
      '  - ネスト項目',
      '',
      '---',
      '',
      '```python',
      'def train():',
      '    return 1',
    }, '\n') -- intentionally unclosed fence to test streaming safety!

    local out = Md.render(src, { width = 76 })
    local text = table.concat(out.lines, '\n')
    assert.is_truthy(text:find('▌ タイトル', 1, true))
    assert.is_truthy(text:find('▎ セクション', 1, true))
    assert.is_truthy(text:find('▸ サブ', 1, true))
    assert.is_truthy(text:find('WARNING', 1, true))
    assert.is_truthy(text:find('foo_bar', 1, true))
    assert.is_truthy(text:find('Docs (https://example.com)', 1, true))
    assert.is_truthy(text:find('☑ 完了タスク', 1, true))
    assert.is_truthy(text:find('☐ 未完了タスク', 1, true))
    assert.is_truthy(text:find('╭─ python ', 1, true))
    assert.is_truthy(text:find('│ def train():', 1, true))
    assert.is_truthy(text:find('╰', 1, true))
    assert.are.equal(#out.lines, #out.source_map)
  end)
end)

describe('coagent panel rich Markdown & /preview', function()
  local agent, root

  after_each(function()
    if agent then
      agent._reset()
    end
    vim.cmd('silent! tabonly | silent! only')
  end)

  it('renders rich tables inline when ui.markdown = rich and toggles live with /preview', function()
    root = h.workspace({ ['a.txt'] = 'hello\n' })
    agent = require('coagent')
    agent._reset()
    local reply = '## 結果\n\n| 項目 | 値 |\n| --- | --- |\n| スコア | **98** |\n'
    agent.setup({
      backend = Mock.new({ { content = reply } }),
      root = root,
      session = { persist = false },
      ui = { render_throttle_ms = 0, icons = 'unicode', markdown = 'rich' },
    })
    vim.o.columns, vim.o.lines = 160, 48
    agent.open()
    local c = agent.controller()
    local view = agent.view()
    assert(c:submit('show table'))
    h.wait(function()
      return c:state() == 'COMPLETED'
    end, 10000)

    local rich_text = table.concat(vim.api.nvim_buf_get_lines(view.panel.buf, 0, -1, false), '\n')
    assert.is_truthy(rich_text:find('▎ 結果', 1, true), rich_text)
    assert.is_truthy(rich_text:find('┌', 1, true), rich_text)
    assert.is_truthy(rich_text:find('スコア', 1, true), rich_text)

    -- Toggle off -> raw Markdown returns immediately
    assert.is_true(agent.preview('off'))
    local raw_text = table.concat(vim.api.nvim_buf_get_lines(view.panel.buf, 0, -1, false), '\n')
    assert.is_truthy(raw_text:find('## 結果', 1, true), raw_text)
    assert.is_truthy(raw_text:find('| 項目 | 値 |', 1, true), raw_text)

    -- Toggle back on -> rich Markdown returns
    assert.is_true(agent.preview('on'))
    local rich_again = table.concat(vim.api.nvim_buf_get_lines(view.panel.buf, 0, -1, false), '\n')
    assert.is_truthy(rich_again:find('┌', 1, true), rich_again)

    -- Split preview opens a standalone rendered window
    local wins_before = #vim.api.nvim_list_wins()
    assert.is_true(agent.preview('split'))
    assert.are.equal(wins_before + 1, #vim.api.nvim_list_wins())
  end)
end)
