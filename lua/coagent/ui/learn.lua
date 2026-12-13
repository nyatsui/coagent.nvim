--- Interactive review & apply floating window for /learn (:CoagentLearn).
--- Shows distilled lessons with checkboxes, destination badges, and a live
--- preview of the exact change. Nothing is written until the user presses
--- `a` / `<CR>` to apply the selected items.
local Learn = require('coagent.agent.learn')

local M = {}

local NS = vim.api.nvim_create_namespace('coagent_learn_ui')

local KIND_META = {
  rule = { label = 'RULE  ', hl = 'CoagentTokUser' },
  skill = { label = 'SKILL ', hl = 'CoagentTokAssistant' },
  ledger = { label = 'LEDGER', hl = 'CoagentTokMemory' },
  policy = { label = 'POLICY', hl = 'CoagentTokHarness' },
}

--- Pure renderer for the /learn review window.
---@param ctrl Coagent.Controller
---@param lessons table[]
---@param idx integer 1-based selected index
---@param opts {friction:table?}?
---@return {lines:string[], highlights:{row:integer, col_start:integer, col_end:integer, hl:string}[]}
function M.render(ctrl, lessons, idx, opts)
  opts = opts or {}
  idx = math.max(1, math.min(idx or 1, math.max(1, #lessons)))
  local lines = {}
  local hls = {}

  local function add(text, hl)
    local row = #lines
    table.insert(lines, text)
    if hl and #text > 0 then
      table.insert(hls, { row = row, col_start = 0, col_end = #text, hl = hl })
    end
    return row
  end

  local function span(row, s, e, hl)
    if hl and e > s then
      table.insert(hls, { row = row, col_start = s, col_end = e, hl = hl })
    end
  end

  local selected_count = 0
  for _, l in ipairs(lessons) do
    if l.selected then
      selected_count = selected_count + 1
    end
  end

  add('')
  local trace_suffix = opts.friction and opts.friction.summary and (' · traces: ' .. opts.friction.summary) or ''
  add(string.format('  Lessons distilled (%d/%d selected — policy items require explicit opt-in%s)', selected_count, #lessons, trace_suffix), 'CoagentUser')
  add('')

  for i, l in ipairs(lessons) do
    local cursor = i == idx and '>' or ' '
    local box = l.selected and '[x]' or '[ ]'
    local km = KIND_META[l.kind] or { label = 'ITEM  ', hl = 'CoagentInfo' }
    local dest = Learn.destination(ctrl, l)
    local line = string.format(' %s %s %d. [%s] %s  -> %s', cursor, box, i, km.label, l.title, dest)
    local row = add(line)
    if i == idx then
      span(row, 0, 3, 'CoagentKey')
    end
    span(row, 3, 6, l.selected and 'CoagentOk' or 'CoagentDim')
    local badge_s = line:find('[' .. km.label .. ']', 1, true)
    if badge_s then
      span(row, badge_s - 1, badge_s - 1 + #km.label + 2, km.hl)
    end
    local arrow = line:find('  -> ', 1, true)
    if arrow then
      span(row, arrow - 1, #line, 'CoagentDim')
    end
  end

  local cur = lessons[idx]
  if cur then
    add('')
    add('  ' .. string.rep('─', 70), 'CoagentDim')
    add('  Preview #' .. idx .. ': ' .. Learn.destination(ctrl, cur), 'CoagentUser')
    if cur.cue and cur.cue ~= '' then
      add('  Cue     : ' .. cur.cue, 'CoagentKey')
    end
    if cur.summary and cur.summary ~= '' then
      add('  Lesson  : ' .. cur.summary, 'CoagentInfo')
    end
    if cur.evidence and cur.evidence ~= '' then
      add('  Evidence: ' .. cur.evidence, 'CoagentDim')
    end
    add('')
    local p_lines = Learn.preview_lines(ctrl, cur)
    local max_preview = 18
    for pi = 1, math.min(#p_lines, max_preview) do
      local pl = p_lines[pi]
      local hl = vim.startswith(pl, '+ ') and 'CoagentDiffAdd' or (vim.startswith(pl, '(') and 'CoagentDim' or nil)
      add('    ' .. pl, hl)
    end
    if #p_lines > max_preview then
      add(string.format('    ... (%d more lines; press e to inspect/edit)', #p_lines - max_preview), 'CoagentDim')
    end
  end

  add('')
  add('  j/k move · <Space> toggle · s scope · e edit · A all non-policy · a/<CR> apply · q cancel', 'CoagentDim')

  return { lines = lines, highlights = hls }
end

--- Open a small editor float to customize a lesson's content before applying.
---@param lesson table
---@param on_save fun(new_content:string)
local function edit_lesson_content(lesson, on_save)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].filetype = 'markdown'
  pcall(vim.api.nvim_buf_set_name, buf, 'coagent://learn-edit-' .. buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(lesson.content or '', '\n', { plain = true }))
  vim.bo[buf].modified = false

  local width = math.min(vim.o.columns - 8, 78)
  local height = math.min(vim.o.lines - 8, math.max(10, #vim.split(lesson.content or '', '\n', { plain = true }) + 4))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.max(1, math.floor((vim.o.lines - height) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = 'rounded',
    title = ' Edit lesson (:w to save, q to close) ',
    title_pos = 'center',
  })

  local function save_and_close()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    vim.bo[buf].modified = false
    pcall(vim.api.nvim_win_close, win, true)
    if text ~= '' then
      on_save(text)
    end
  end

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = buf,
    callback = save_and_close,
  })
  vim.keymap.set('n', 'q', function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true })
end

--- Open the interactive /learn review float.
---@param ctrl Coagent.Controller
---@param lessons table[]
---@param opts {on_done:fun(applied:string[], errors:string[])?}?
---@return integer win, integer buf
function M.open(ctrl, lessons, opts)
  opts = opts or {}
  local idx = 1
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
    local out = M.render(ctrl, lessons, idx, opts)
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
      local w = 74
      for _, l in ipairs(out.lines) do
        w = math.max(w, vim.fn.strdisplaywidth(l))
      end
      local width = math.min(vim.o.columns - 4, math.min(100, w + 2))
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

  local initial = M.render(ctrl, lessons, idx, opts)
  local w = 74
  for _, l in ipairs(initial.lines) do
    w = math.max(w, vim.fn.strdisplaywidth(l))
  end
  local width = math.min(vim.o.columns - 4, math.min(100, w + 2))
  local height = math.min(vim.o.lines - 4, #initial.lines)
  win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = 'rounded',
    style = 'minimal',
    title = ' /learn — Review & Apply ',
    title_pos = 'center',
  })
  redraw()

  local function close()
    pcall(vim.api.nvim_win_close, win, true)
  end

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true })
  end

  for _, k in ipairs({ 'q', '<Esc>' }) do
    map(k, function()
      close()
      ctrl:notice('info', '/learn: cancelled (nothing saved).')
    end)
  end
  for _, k in ipairs({ 'j', '<Down>' }) do
    map(k, function()
      if idx < #lessons then
        idx = idx + 1
        redraw()
      end
    end)
  end
  for _, k in ipairs({ 'k', '<Up>' }) do
    map(k, function()
      if idx > 1 then
        idx = idx - 1
        redraw()
      end
    end)
  end
  for _, k in ipairs({ '<Space>', 'x' }) do
    map(k, function()
      local cur = lessons[idx]
      if cur then
        cur.selected = not cur.selected
        redraw()
      end
    end)
  end
  -- Toggle all non-policy lessons only so policy items always require explicit
  -- per-item opt-in via <Space> / x.
  map('A', function()
    local any_unchecked = false
    for _, l in ipairs(lessons) do
      if l.kind ~= 'policy' and not l.selected then
        any_unchecked = true
        break
      end
    end
    for _, l in ipairs(lessons) do
      if l.kind ~= 'policy' then
        l.selected = any_unchecked
      end
    end
    redraw()
  end)
  map('s', function()
    local cur = lessons[idx]
    if cur and Learn.toggle_scope(ctrl, cur) then
      redraw()
    end
  end)
  map('e', function()
    local cur = lessons[idx]
    if not cur or (cur.kind == 'policy' and cur.scope == 'command_rule') then
      return
    end
    edit_lesson_content(cur, function(text)
      cur.content = text
      redraw()
    end)
  end)
  for _, k in ipairs({ 'a', '<CR>' }) do
    map(k, function()
      local applied, errors = {}, {}
      for _, l in ipairs(lessons) do
        if l.selected then
          local ok, msg = Learn.apply(ctrl, l)
          if ok then
            table.insert(applied, msg)
          else
            table.insert(errors, l.title .. ': ' .. tostring(msg))
          end
        end
      end
      close()
      if #applied == 0 and #errors == 0 then
        ctrl:notice('info', '/learn: no items selected (nothing saved).')
      else
        local out = {}
        if #applied > 0 then
          table.insert(out, string.format('/learn: saved %d item%s:', #applied, #applied == 1 and '' or 's'))
          for _, a in ipairs(applied) do
            table.insert(out, '  + ' .. a)
          end
        end
        if #errors > 0 then
          table.insert(out, 'Errors:')
          for _, e in ipairs(errors) do
            table.insert(out, '  ! ' .. e)
          end
        end
        ctrl:notice(#errors > 0 and 'warn' or 'info', table.concat(out, '\n'))
      end
      if opts.on_done then
        opts.on_done(applied, errors)
      end
    end)
  end

  return win, buf
end

return M
