--- Visual token & context window breakdown float (:CoagentContext / /context).
--- Displays color-coded stacked horizontal bars and per-category counts/percentages
--- for Messages (user prompts, model output, tool outputs), Harness (system prompt,
--- built-in/MCP tool schemas, skills, memory/ledger), Window reserve (autocompact
--- buffer, free space), and Prompt Cache (cached read, cache write, uncached input,
--- model output, cache hit rate).
local Breakdown = require('coagent.agent.token_breakdown')
local Usage = require('coagent.agent.usage')

local M = {}

local NS = vim.api.nvim_create_namespace('coagent_tokens_ui')
local BAR_WIDTH = 56
local LABEL_WIDTH = 34

--- Format a token count cleanly (e.g. 957, 9.1k, 194k, 1.2M).
---@param n integer?
---@return string
function M.fmt_tok(n)
  n = math.max(0, math.floor(tonumber(n) or 0))
  if n < 1000 then
    return tostring(n)
  elseif n < 100000 then
    return string.format('%.1fk', n / 1000)
  elseif n < 1000000 then
    return string.format('%dk', math.floor(n / 1000 + 0.5))
  end
  return string.format('%.1fM', n / 1000000)
end

---@param pct number?
---@return string
local function fmt_pct(pct)
  if pct == nil then
    return '—'
  end
  return string.format('%.1f%%', pct)
end

--- Build a stacked color-coded horizontal bar of `width` display cells.
---@param items {value:integer, hl:string, char:string?}[]
---@param total integer
---@param width integer
---@return string text, {col_start:integer, col_end:integer, hl:string}[] spans
function M.build_bar(items, total, width)
  width = math.max(10, width or BAR_WIDTH)
  if total <= 0 then
    local s = string.rep('─', width)
    return s, { { col_start = 0, col_end = #s, hl = 'CoagentTokFree' } }
  end
  -- Allocate integer cell widths so every positive item gets >= 1 cell when room permits
  local cells = {}
  local used_cells = 0
  local positive_indices = {}
  for idx, it in ipairs(items) do
    local v = math.max(0, tonumber(it.value) or 0)
    if v > 0 then
      local c = math.floor(v / total * width + 0.5)
      if c == 0 then
        c = 1
      end
      cells[idx] = c
      used_cells = used_cells + c
      table.insert(positive_indices, idx)
    else
      cells[idx] = 0
    end
  end
  -- Reconcile rounding drift against `width` by adjusting the largest segment(s)
  while used_cells > width do
    local best_i, best_c = nil, 0
    for _, idx in ipairs(positive_indices) do
      if cells[idx] > best_c and cells[idx] > 1 then
        best_i, best_c = idx, cells[idx]
      end
    end
    if not best_i then
      -- Fallback: trim from the last positive item
      best_i = positive_indices[#positive_indices]
    end
    if not best_i or cells[best_i] <= 0 then
      break
    end
    cells[best_i] = cells[best_i] - 1
    used_cells = used_cells - 1
  end
  while used_cells < width do
    local target = positive_indices[#positive_indices] or #items
    if target and target >= 1 then
      cells[target] = (cells[target] or 0) + 1
      used_cells = used_cells + 1
    else
      break
    end
  end

  local parts = {}
  local spans = {}
  local byte_pos = 0
  for idx, it in ipairs(items) do
    local c = cells[idx] or 0
    if c > 0 then
      local ch = it.char or '━'
      local chunk = string.rep(ch, c)
      table.insert(parts, chunk)
      table.insert(spans, { col_start = byte_pos, col_end = byte_pos + #chunk, hl = it.hl })
      byte_pos = byte_pos + #chunk
    end
  end
  return table.concat(parts), spans
end

--- Pure renderer: convert a `token_breakdown.compute` table into buffer lines
--- and highlight specs `{row, col_start, col_end, hl}` (0-indexed rows, byte cols).
---@param data table
---@param opts {icons:string?}?
---@return {lines:string[], highlights:{row:integer, col_start:integer, col_end:integer, hl:string}[]}
function M.render(data, opts)
  opts = opts or {}
  local ascii = opts.icons == 'ascii'
  local dot = ascii and '*' or '●'
  local fill_ch = ascii and '#' or '━'
  local free_ch = ascii and '-' or '─'
  local rule_ch = ascii and '-' or '─'

  local lines = {}
  local hls = {}

  local function add_line(text, line_hl)
    local row = #lines
    table.insert(lines, text)
    if line_hl then
      table.insert(hls, { row = row, col_start = 0, col_end = #text, hl = line_hl })
    end
    return row
  end

  local function add_hl(row, col_start, col_end, hl)
    if hl and col_end > col_start then
      table.insert(hls, { row = row, col_start = col_start, col_end = col_end, hl = hl })
    end
  end

  local function pad_right(s, target_w)
    local w = vim.fn.strdisplaywidth(s)
    if w >= target_w then
      return s
    end
    return s .. string.rep(' ', target_w - w)
  end

  local function pad_left(s, target_w)
    local w = vim.fn.strdisplaywidth(s)
    if w >= target_w then
      return s
    end
    return string.rep(' ', target_w - w) .. s
  end

  local function add_header_row(left, right, left_hl, right_hl)
    local gap = math.max(2, BAR_WIDTH - vim.fn.strdisplaywidth(left) - vim.fn.strdisplaywidth(right))
    local line = '  ' .. left .. string.rep(' ', gap) .. right
    local row = add_line(line)
    if left_hl then
      add_hl(row, 2, 2 + #left, left_hl)
    end
    if right_hl then
      local rstart = 2 + #left + gap
      add_hl(row, rstart, rstart + #right, right_hl)
    end
    return row
  end

  local function add_section_row(title, tok, pct)
    local left = pad_right(title, LABEL_WIDTH + 2)
    local mid = pad_left(M.fmt_tok(tok), 10)
    local right = pad_left(fmt_pct(pct), 10)
    local line = '  ' .. left .. mid .. right
    local row = add_line(line)
    add_hl(row, 2, 2 + #title, 'CoagentUser')
    add_hl(row, 2 + #left, #line, 'CoagentKey')
    return row
  end

  local function add_item_row(label, tok, pct, dot_hl)
    local prefix = '    ' .. dot .. ' '
    local padded = pad_right(label, LABEL_WIDTH - 2)
    local mid = pad_left(M.fmt_tok(tok), 10)
    local right = pad_left(fmt_pct(pct), 10)
    local line = prefix .. padded .. mid .. right
    local row = add_line(line)
    add_hl(row, 4, 4 + #dot, dot_hl)
    add_hl(row, #prefix + #padded + #mid, #line, 'CoagentDim')
    return row
  end

  local function add_bar_row(bar_items, total)
    local bar_text, spans = M.build_bar(bar_items, total, BAR_WIDTH)
    local row = add_line('  ' .. bar_text)
    for _, sp in ipairs(spans) do
      add_hl(row, 2 + sp.col_start, 2 + sp.col_end, sp.hl)
    end
    return row
  end

  local seg = data.segments
  local cnt = data.counts
  local window = math.max(1, data.window or 1)
  local pct_of = function(v)
    return v / window * 100
  end

  add_line('')
  local title_left = string.format('Context Window  (%s · %s)', tostring(data.model or '?'), tostring(data.harness_profile or 'standard'))
  local title_right = string.format('%.1f%% used', data.used_pct or 0)
  local pct_hl = (data.used_pct or 0) >= 85 and 'CoagentError' or ((data.used_pct or 0) >= 65 and 'CoagentWarn' or 'CoagentOk')
  add_header_row(title_left, title_right, 'CoagentUser', pct_hl)

  -- Stacked context window bar
  add_bar_row({
    { value = seg.user_prompts, hl = 'CoagentTokUser', char = fill_ch },
    { value = seg.assistant_output, hl = 'CoagentTokAssistant', char = fill_ch },
    { value = seg.tool_outputs, hl = 'CoagentTokTool', char = fill_ch },
    { value = seg.compact_summary, hl = 'CoagentTokSummary', char = fill_ch },
    { value = seg.system_prompt, hl = 'CoagentTokHarness', char = fill_ch },
    { value = seg.builtin_tools, hl = 'CoagentTokToolsSchema', char = fill_ch },
    { value = seg.mcp_tools, hl = 'CoagentTokMcp', char = fill_ch },
    { value = seg.skills + seg.memory_files, hl = 'CoagentTokMemory', char = fill_ch },
    { value = data.buffer, hl = 'CoagentTokBuffer', char = fill_ch },
    { value = data.free, hl = 'CoagentTokFree', char = free_ch },
  }, window)

  local sub_note = data.calibrated and 'API-calibrated' or 'estimated'
  local sub_line = string.format('  %s / %s tokens  (%s · compact > %s)', M.fmt_tok(data.used), M.fmt_tok(data.window), sub_note, M.fmt_tok(data.budget))
  add_line(sub_line, 'CoagentDim')

  add_line('')
  -- Messages breakdown
  add_section_row('Messages', data.messages_total, data.messages_pct)
  add_item_row(string.format('User prompts (%d)', cnt.user or 0), seg.user_prompts, pct_of(seg.user_prompts), 'CoagentTokUser')
  add_item_row(string.format('Assistant output (%d)', cnt.assistant or 0), seg.assistant_output, pct_of(seg.assistant_output), 'CoagentTokAssistant')
  add_item_row(string.format('Tool outputs (%d)', cnt.tool or 0), seg.tool_outputs, pct_of(seg.tool_outputs), 'CoagentTokTool')
  if (seg.compact_summary or 0) > 0 then
    add_item_row('Compact summary', seg.compact_summary, pct_of(seg.compact_summary), 'CoagentTokSummary')
  end

  add_line('')
  -- Harness breakdown
  add_section_row(string.format('Harness [%s]', tostring(data.harness_profile or 'standard')), data.harness_total, data.harness_pct)
  add_item_row(string.format('System prompt (%s)', tostring(data.prompt_style or 'full')), seg.system_prompt, pct_of(seg.system_prompt), 'CoagentTokHarness')
  add_item_row(string.format('Built-in tools (%d)', cnt.builtin_tools or 0), seg.builtin_tools, pct_of(seg.builtin_tools), 'CoagentTokToolsSchema')
  if (cnt.mcp_tools or 0) > 0 or (seg.mcp_tools or 0) > 0 then
    add_item_row(string.format('MCP tools (%d)', cnt.mcp_tools or 0), seg.mcp_tools, pct_of(seg.mcp_tools), 'CoagentTokMcp')
  end
  if (seg.skills or 0) > 0 then
    add_item_row('Skills', seg.skills, pct_of(seg.skills), 'CoagentTokMemory')
  end
  if (seg.memory_files or 0) > 0 then
    add_item_row('Memory / Ledger (AGENTS.md)', seg.memory_files, pct_of(seg.memory_files), 'CoagentTokMemory')
  end

  add_line('')
  -- Window reserve
  add_section_row('Window Reserve', (data.buffer or 0) + (data.free or 0), pct_of((data.buffer or 0) + (data.free or 0)))
  add_item_row('Autocompact buffer', data.buffer or 0, data.buffer_pct or 0, 'CoagentTokBuffer')
  add_item_row('Free space', data.free or 0, data.free_pct or 0, 'CoagentTokFree')

  if (data.elided or 0) + (data.dropped or 0) > 0 then
    add_line(
      string.format('    history: %s full · %d outputs shortened · %d msgs summarized', M.fmt_tok(data.full_session_estimate), data.elided, data.dropped),
      'CoagentDim'
    )
  end

  add_line('')
  add_line('  ' .. string.rep(rule_ch, BAR_WIDTH), 'CoagentDim')

  -- Prompt Cache breakdown
  local last = data.cache and data.cache.last or { available = false }
  local sess = data.cache and data.cache.session or { available = false }
  if last.available then
    add_header_row('Prompt Cache  (last request)', string.format('%.1f%% hit', last.hit_pct or 0), 'CoagentUser', 'CoagentTokCache')
    local cache_total = math.max(1, (last.input_tokens or 0) + (last.output_tokens or 0))
    add_bar_row({
      { value = last.cached_tokens or 0, hl = 'CoagentTokCache', char = fill_ch },
      { value = last.cache_write_tokens or 0, hl = 'CoagentTokCacheWrite', char = fill_ch },
      { value = last.uncached_input or 0, hl = 'CoagentTokUncached', char = fill_ch },
      { value = last.output_tokens or 0, hl = 'CoagentTokAssistant', char = fill_ch },
    }, cache_total)
    local inp = math.max(1, last.input_tokens or 0)
    add_item_row('Cached input (read)', last.cached_tokens or 0, (last.cached_tokens or 0) / inp * 100, 'CoagentTokCache')
    if (last.cache_write_tokens or 0) > 0 then
      add_item_row('Cache write', last.cache_write_tokens or 0, (last.cache_write_tokens or 0) / inp * 100, 'CoagentTokCacheWrite')
    end
    add_item_row('Uncached input', last.uncached_input or 0, (last.uncached_input or 0) / inp * 100, 'CoagentTokUncached')
    local out_label = (last.reasoning_tokens or 0) > 0
      and string.format('Model output (%s reasoning)', M.fmt_tok(last.reasoning_tokens))
      or 'Model output'
    add_item_row(out_label, last.output_tokens or 0, nil, 'CoagentTokAssistant')
  else
    add_header_row('Prompt Cache', 'no API breakdown yet', 'CoagentUser', 'CoagentDim')
    add_line('    Send a request to see API-reported cache read / write / output.', 'CoagentDim')
  end

  if sess.available then
    add_line(
      string.format(
        '  Session total (%d reqs): %.1f%% cache hit · %s cached · %s out · %s billed eq.',
        sess.requests or 0,
        sess.hit_pct or 0,
        M.fmt_tok(sess.cached_tokens),
        M.fmt_tok(sess.output_tokens),
        M.fmt_tok(sess.billed_equivalent)
      ),
      'CoagentDim'
    )
  elseif (sess.requests or 0) > 0 then
    add_line(
      string.format('  Session total (%d reqs): %s tokens', sess.requests or 0, Usage.k(sess.total_tokens or 0)),
      'CoagentDim'
    )
  end

  add_line('')
  add_line('  r refresh · c compact · u full usage · q close', 'CoagentDim')

  return { lines = lines, highlights = hls }
end

--- Open the interactive floating window showing token & context breakdown.
---@param ctrl Coagent.Controller
---@param opts {on_usage:fun()?, icons:string?}?
---@return integer win, integer buf
function M.open(ctrl, opts)
  opts = opts or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false

  local win
  local function redraw()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local data = Breakdown.compute(ctrl)
    local out = M.render(data, { icons = opts.icons or (ctrl.config.ui or {}).icons })
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, out.lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    for _, hl in ipairs(out.highlights) do
      pcall(vim.api.nvim_buf_set_extmark, buf, NS, hl.row, hl.col_start, {
        end_row = hl.row,
        end_col = hl.col_end,
        hl_group = hl.hl,
      })
    end
    if win and vim.api.nvim_win_is_valid(win) then
      local w = 0
      for _, l in ipairs(out.lines) do
        w = math.max(w, vim.fn.strdisplaywidth(l))
      end
      local width = math.min(vim.o.columns - 4, math.max(BAR_WIDTH + 6, w + 2))
      local height = math.min(vim.o.lines - 4, #out.lines)
      pcall(vim.api.nvim_win_set_config, win, {
        relative = 'editor',
        row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(0, math.floor((vim.o.columns - width) / 2)),
        width = width,
        height = height,
      })
    end
  end

  local initial = M.render(Breakdown.compute(ctrl), { icons = opts.icons or (ctrl.config.ui or {}).icons })
  local w = 0
  for _, l in ipairs(initial.lines) do
    w = math.max(w, vim.fn.strdisplaywidth(l))
  end
  local width = math.min(vim.o.columns - 4, math.max(BAR_WIDTH + 6, w + 2))
  local height = math.min(vim.o.lines - 4, #initial.lines)
  win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = 'rounded',
    style = 'minimal',
    title = ' Context & Token Breakdown ',
    title_pos = 'center',
  })
  redraw()

  local function close()
    pcall(vim.api.nvim_win_close, win, true)
  end
  for _, k in ipairs({ 'q', '<Esc>' }) do
    vim.keymap.set('n', k, close, { buffer = buf, nowait = true })
  end
  vim.keymap.set('n', 'r', redraw, { buffer = buf, nowait = true, desc = 'Refresh token breakdown' })
  vim.keymap.set('n', 'c', function()
    local ok, err = ctrl:compact({ summary = false })
    if not ok and err then
      vim.notify('[coagent] /compact: ' .. tostring(err), vim.log.levels.WARN)
    end
    redraw()
  end, { buffer = buf, nowait = true, desc = 'Compact old tool outputs' })
  vim.keymap.set('n', 'u', function()
    close()
    if opts.on_usage then
      opts.on_usage()
    end
  end, { buffer = buf, nowait = true, desc = 'Open full Copilot usage' })

  return win, buf
end

return M
