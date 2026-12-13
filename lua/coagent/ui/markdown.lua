--- Pure-Lua terminal Markdown renderer for Coagent (zero external dependencies).
---
--- Renders Markdown into plain buffer lines + extmark highlight spans + a
--- 1-based `source_map` (output line -> source line) for scroll sync:
---   - Headings (H1-H6) with colored accents & subtle underlines
---   - GFM tables with CJK-aware `strdisplaywidth` column alignment, box-drawing
---     borders (`┌─┬─┐`, `│ │ │`, `├─┼─┤`, `└─┴─┘`), `:---`/`:---:`/`---:` alignment,
---     and automatic multi-line cell wrapping when narrower than the table
---   - Fenced code blocks (` ```lang `) with language header frame (streaming-safe)
---   - GitHub Alerts (`> [!NOTE]`, `TIP`, `IMPORTANT`, `WARNING`, `CAUTION`) & blockquotes
---   - Nested bullet lists, ordered lists, and task checkboxes (`☐` / `☑`)
---   - Horizontal rules and inline formatting (`**bold**`, `*italic*`, `~~strike~~`,
---     `` `code` ``, `[label](url)`)
local M = {}

local function dwidth(s)
  return vim.fn.strdisplaywidth(s or '')
end

--- Split a UTF-8 string into individual characters.
local function utf8_chars(s)
  local chars = {}
  local i, len = 1, #s
  while i <= len do
    local b = s:byte(i)
    local step = 1
    if b >= 0xF0 then
      step = 4
    elseif b >= 0xE0 then
      step = 3
    elseif b >= 0xC0 then
      step = 2
    end
    table.insert(chars, s:sub(i, math.min(len, i + step - 1)))
    i = i + step
  end
  return chars
end

--- Wrap a UTF-8 string to fit within `max_w` display columns (CJK-aware).
---@param text string
---@param max_w integer
---@return string[]
function M.wrap_text(text, max_w)
  max_w = math.max(4, tonumber(max_w) or 80)
  text = tostring(text or '')
  if text == '' or dwidth(text) <= max_w then
    return { text }
  end
  local out = {}
  local cur, cur_w = {}, 0
  local chars = utf8_chars(text)
  for _, ch in ipairs(chars) do
    local cw = dwidth(ch)
    if cur_w + cw > max_w and #cur > 0 then
      -- Prefer breaking at the last ASCII space inside `cur` when close enough
      local break_at
      for k = #cur, math.max(1, #cur - 12), -1 do
        if cur[k] == ' ' then
          break_at = k
          break
        end
      end
      if break_at and break_at > 1 then
        local left = table.concat(cur, '', 1, break_at - 1)
        table.insert(out, left)
        local rest = {}
        local rw = 0
        for k = break_at + 1, #cur do
          table.insert(rest, cur[k])
          rw = rw + dwidth(cur[k])
        end
        cur, cur_w = rest, rw
      else
        table.insert(out, table.concat(cur))
        cur, cur_w = {}, 0
      end
      if ch == ' ' and #cur == 0 then
        goto continue
      end
    end
    table.insert(cur, ch)
    cur_w = cur_w + cw
    ::continue::
  end
  if #cur > 0 or #out == 0 then
    table.insert(out, table.concat(cur))
  end
  return out
end

--- Parse inline Markdown formatting into plain text + byte-offset highlight spans.
--- Respects inline code spans so markers inside `` `...` `` stay literal.
---@param raw string
---@param pfx string highlight prefix (default 'CoagentMd')
---@return string plain, {s:integer, e:integer, hl:string}[] spans
function M.parse_inline(raw, pfx)
  pfx = pfx or 'CoagentMd'
  raw = tostring(raw or '')
  if raw:sub(-1) == '\\' and raw:sub(-2) ~= '\\\\' then
    raw = raw:sub(1, -2)
  end
  local out = {}
  local spans = {}
  local pos = 0
  local i, len = 1, #raw

  local function emit(str, hl)
    if str == '' then
      return
    end
    table.insert(out, str)
    local s = pos
    pos = pos + #str
    if hl then
      table.insert(spans, { s = s, e = pos, hl = hl })
    end
  end

  while i <= len do
    local c = raw:sub(i, i)
    -- Escaped markdown punctuation (`\|`, `\*`, `` \` ``, etc.)
    if c == '\\' and i < len and raw:sub(i + 1, i + 1):match('[\\`*_{}%[%]%(%)#+%-%.!|~]') then
      emit(raw:sub(i + 1, i + 1))
      i = i + 2
    -- Inline code: `code` (or ``code``)
    elseif c == '`' then
      local ticks = raw:match('^(`+)', i)
      local close = raw:find(ticks, i + #ticks, true)
      if close then
        local inner = raw:sub(i + #ticks, close - 1)
        emit(inner, pfx .. 'Code')
        i = close + #ticks
      else
        emit(ticks)
        i = i + #ticks
      end
    -- Link: [label](url)
    elseif c == '[' then
      local close_b = raw:find(']', i + 1, true)
      if close_b and raw:sub(close_b + 1, close_b + 1) == '(' then
        local close_p = raw:find(')', close_b + 2, true)
        if close_p then
          local label = raw:sub(i + 1, close_b - 1)
          local url = vim.trim(raw:sub(close_b + 2, close_p - 1))
          local display_label = label ~= '' and label or url
          emit(display_label, pfx .. 'Link')
          if url ~= '' and url ~= display_label and not url:match('^file:///') then
            emit(' (' .. url .. ')', pfx .. 'LinkUrl')
          end
          i = close_p + 1
          goto next_char
        end
      end
      emit(c)
      i = i + 1
    -- Bold: **text** or __text__
    elseif raw:sub(i, i + 1) == '**' then
      local close = raw:find('**', i + 2, true)
      if close and close > i + 2 then
        emit(raw:sub(i + 2, close - 1), pfx .. 'Bold')
        i = close + 2
      else
        emit('**')
        i = i + 2
      end
    elseif raw:sub(i, i + 1) == '__' and (i == 1 or not raw:sub(i - 1, i - 1):match('[%w_]')) then
      local close = raw:find('__', i + 2, true)
      if close and close > i + 2 and (close + 2 > len or not raw:sub(close + 2, close + 2):match('[%w_]')) then
        emit(raw:sub(i + 2, close - 1), pfx .. 'Bold')
        i = close + 2
      else
        emit('__')
        i = i + 2
      end
    -- Strikethrough: ~~text~~
    elseif raw:sub(i, i + 1) == '~~' then
      local close = raw:find('~~', i + 2, true)
      if close and close > i + 2 then
        emit(raw:sub(i + 2, close - 1), pfx .. 'Strike')
        i = close + 2
      else
        emit('~~')
        i = i + 2
      end
    -- Italic: *text* (not space-padded)
    elseif c == '*' and i < len and raw:sub(i + 1, i + 1) ~= ' ' and raw:sub(i + 1, i + 1) ~= '*' then
      local close = raw:find('*', i + 1, true)
      if close and close > i + 1 and raw:sub(close - 1, close - 1) ~= ' ' then
        emit(raw:sub(i + 1, close - 1), pfx .. 'Italic')
        i = close + 1
      else
        emit('*')
        i = i + 1
      end
    else
      -- Batch plain text up to the next special character for speed
      local next_sp = raw:find('[\\`%[*_~]', i + 1)
      if next_sp then
        emit(raw:sub(i, next_sp - 1))
        i = next_sp
      else
        emit(raw:sub(i))
        break
      end
    end
    ::next_char::
  end

  return table.concat(out), spans
end

--- Split a GFM table row into trimmed cell strings, honoring `\|` and `` `|` ``.
---@param line string
---@return string[]?
local function split_table_row(line)
  local s = vim.trim(line or '')
  if not s:find('|', 1, true) then
    return nil
  end
  if s:sub(1, 1) == '|' then
    s = s:sub(2)
  end
  if s:sub(-1) == '|' and s:sub(-2) ~= '\\|' then
    s = s:sub(1, -2)
  end
  local cells = {}
  local buf = {}
  local in_code = false
  local i, len = 1, #s
  while i <= len do
    local ch = s:sub(i, i)
    if ch == '\\' and i < len and s:sub(i + 1, i + 1) == '|' then
      table.insert(buf, '|')
      i = i + 2
    elseif ch == '`' then
      in_code = not in_code
      table.insert(buf, ch)
      i = i + 1
    elseif ch == '|' and not in_code then
      table.insert(cells, vim.trim(table.concat(buf)))
      buf = {}
      i = i + 1
    else
      table.insert(buf, ch)
      i = i + 1
    end
  end
  table.insert(cells, vim.trim(table.concat(buf)))
  return #cells >= 1 and cells or nil
end

--- Parse a GFM table separator line (`| :--- | :---: | ---: |`) into alignments.
---@param line string
---@return ('left'|'center'|'right')[]?
local function parse_table_sep(line)
  local cells = split_table_row(line)
  if not cells or #cells == 0 then
    return nil
  end
  local aligns = {}
  for _, c in ipairs(cells) do
    local t = vim.trim(c)
    if not t:match('^:?%-+:?$') then
      return nil
    end
    local left = t:sub(1, 1) == ':'
    local right = t:sub(-1) == ':'
    if left and right then
      table.insert(aligns, 'center')
    elseif right then
      table.insert(aligns, 'right')
    else
      table.insert(aligns, 'left')
    end
  end
  return aligns
end

--- Pad `text` to `target_w` display columns with given alignment.
local function pad_cell(text, target_w, align)
  local w = dwidth(text)
  local gap = math.max(0, target_w - w)
  if align == 'right' then
    return string.rep(' ', gap) .. text, gap
  elseif align == 'center' then
    local left = math.floor(gap / 2)
    return string.rep(' ', left) .. text .. string.rep(' ', gap - left), left
  end
  return text .. string.rep(' ', gap), 0
end

local BOX_UNI = {
  tl = '┌', tm = '┬', tr = '┐',
  hl = '┝', hm = '┿', hr_edge = '┥', hh = '━',
  ml = '├', mm = '┼', mr = '┤',
  bl = '└', bm = '┴', br = '┘',
  h = '─', v = '│',
  code_tl = '╭', code_tr = '╮', code_bl = '╰', code_br = '╯', code_v = '│',
  quote = '┃', hr = '─',
  h1_bar = '▌', h2_bar = '▎', h3_bar = '▸', h4_bar = '•',
  h1_ul = '═', h2_ul = '─',
  bullets = { '•', '◦', '▪' },
  todo_off = '☐', todo_on = '☑',
}

local BOX_ASCII = {
  tl = '+', tm = '+', tr = '+',
  hl = '+', hm = '+', hr_edge = '+', hh = '=',
  ml = '+', mm = '+', mr = '+',
  bl = '+', bm = '+', br = '+',
  h = '-', v = '|',
  code_tl = '+', code_tr = '+', code_bl = '+', code_br = '+', code_v = '|',
  quote = '|', hr = '-',
  h1_bar = '#', h2_bar = '##', h3_bar = '>', h4_bar = '-',
  h1_ul = '=', h2_ul = '-',
  bullets = { '-', '*', '+' },
  todo_off = '[ ]', todo_on = '[x]',
}

local ALERTS = {
  NOTE = { label = 'NOTE', icon_u = 'ℹ ', icon_a = '[i] ', hl = 'AlertNote' },
  TIP = { label = 'TIP', icon_u = '✦ ', icon_a = '[*] ', hl = 'AlertTip' },
  IMPORTANT = { label = 'IMPORTANT', icon_u = '❗', icon_a = '[!] ', hl = 'AlertImportant' },
  WARNING = { label = 'WARNING', icon_u = '⚠ ', icon_a = '[!] ', hl = 'AlertWarn' },
  CAUTION = { label = 'CAUTION', icon_u = '✖ ', icon_a = '[x] ', hl = 'AlertCaution' },
}

--- Render a Markdown string into terminal lines, highlight spans, and source_map.
---@param text string
---@param opts {width:integer?, indent:string?, icons:'unicode'|'ascii'?, hl_prefix:string?}?
---@return {lines:string[], hls:{[1]:integer,[2]:integer,[3]:integer,[4]:string}[], source_map:integer[]}
function M.render(text, opts)
  opts = opts or {}
  local pfx = opts.hl_prefix or 'CoagentMd'
  local indent = opts.indent or ''
  local ascii = opts.icons == 'ascii'
  local B = ascii and BOX_ASCII or BOX_UNI
  local max_width = math.max(32, tonumber(opts.width) or 80)
  local avail_w = math.max(24, max_width - dwidth(indent))

  local raw_lines = vim.split(tostring(text or ''), '\n', { plain = true })
  local lines = {}
  local hls = {}
  local source_map = {}

  local function add_line(s, src_lnum, whole_hl)
    local row = #lines
    local full = indent .. s
    table.insert(lines, full)
    table.insert(source_map, src_lnum)
    if whole_hl and #full > 0 then
      table.insert(hls, { row, #indent, #full, whole_hl })
    end
    return row
  end

  local function add_hl(row, col_s, col_e, hl)
    if hl and col_e > col_s then
      table.insert(hls, { row, col_s, col_e, hl })
    end
  end

  local function emit_inline_line(prefix, raw_body, src_lnum, prefix_hl, base_hl)
    local plain, spans = M.parse_inline(raw_body, pfx)
    local row = add_line(prefix .. plain, src_lnum, base_hl)
    local base_off = #indent
    if prefix_hl and #prefix > 0 then
      add_hl(row, base_off, base_off + #prefix, prefix_hl)
    end
    local body_off = base_off + #prefix
    for _, sp in ipairs(spans) do
      add_hl(row, body_off + sp.s, body_off + sp.e, sp.hl)
    end
    return row
  end

  local function render_table(header_cells, aligns, body_rows, start_src, end_src)
    local ncols = math.max(#header_cells, #aligns)
    for _, row in ipairs(body_rows) do
      ncols = math.max(ncols, #row)
    end
    local function norm_row(cells)
      local out = {}
      for c = 1, ncols do
        local plain, spans = M.parse_inline(cells[c] or '', pfx)
        out[c] = { text = plain, spans = spans, w = dwidth(plain) }
      end
      return out
    end

    local hrow = norm_row(header_cells)
    local brows = {}
    for _, r in ipairs(body_rows) do
      table.insert(brows, norm_row(r))
    end

    -- Natural column widths
    local col_w = {}
    for c = 1, ncols do
      col_w[c] = math.max(3, hrow[c].w)
    end
    for _, r in ipairs(brows) do
      for c = 1, ncols do
        col_w[c] = math.max(col_w[c], r[c].w)
      end
    end

    -- Shrink widest columns proportionally when total width exceeds avail_w
    local overhead = ncols * 3 + 1 -- "│ " + cell + " " per col + trailing "│"
    local sum_w = 0
    for c = 1, ncols do
      sum_w = sum_w + col_w[c]
    end
    local budget = math.max(ncols * 4, avail_w - overhead)
    while sum_w > budget do
      local widest_c, widest_w = 1, col_w[1]
      for c = 2, ncols do
        if col_w[c] > widest_w then
          widest_c, widest_w = c, col_w[c]
        end
      end
      if widest_w <= 4 then
        break
      end
      col_w[widest_c] = widest_w - 1
      sum_w = sum_w - 1
    end

    local function border(l, m, r_ch, h_ch)
      h_ch = h_ch or B.h
      local segs = {}
      for c = 1, ncols do
        table.insert(segs, string.rep(h_ch, col_w[c] + 2))
      end
      return l .. table.concat(segs, m) .. r_ch
    end

    local wrapped_brows = {}
    local any_wrapped = false
    for _, r in ipairs(brows) do
      local wrow = {}
      for c = 1, ncols do
        wrow[c] = M.wrap_text(r[c].text, col_w[c])
        if #wrow[c] > 1 then
          any_wrapped = true
        end
      end
      table.insert(wrapped_brows, wrow)
    end
    local show_row_sep = opts.table_row_separator == true
      or (opts.table_row_separator == 'auto' and any_wrapped)

    local function emit_row(cells, src_lnum, is_header, pre_wrapped)
      local wrapped = {}
      local max_h = 1
      for c = 1, ncols do
        local wlines = pre_wrapped and pre_wrapped[c] or M.wrap_text(cells[c].text, col_w[c])
        wrapped[c] = wlines
        max_h = math.max(max_h, #wlines)
      end
      for sub = 1, max_h do
        local parts = { B.v }
        local cell_spans = {}
        local cur_byte = #indent + #B.v
        for c = 1, ncols do
          local chunk = wrapped[c][sub] or ''
          local align = aligns[c] or 'left'
          local padded, lead_pad = pad_cell(chunk, col_w[c], align)
          local seg = ' ' .. padded .. ' '
          table.insert(parts, seg)
          local text_start = cur_byte + 1 + lead_pad
          local text_end = text_start + #chunk
          if is_header and #chunk > 0 then
            table.insert(cell_spans, { s = text_start, e = text_end, hl = pfx .. 'TableHead' })
          elseif max_h == 1 and #cells[c].spans > 0 then
            for _, sp in ipairs(cells[c].spans) do
              table.insert(cell_spans, { s = text_start + sp.s, e = text_start + sp.e, hl = sp.hl })
            end
          end
          cur_byte = cur_byte + #seg
          table.insert(parts, B.v)
          -- highlight vertical separator
          table.insert(cell_spans, { s = cur_byte, e = cur_byte + #B.v, hl = pfx .. 'TableBorder' })
          cur_byte = cur_byte + #B.v
        end
        local row = add_line(table.concat(parts), src_lnum)
        -- left border highlight
        add_hl(row, #indent, #indent + #B.v, pfx .. 'TableBorder')
        for _, sp in ipairs(cell_spans) do
          add_hl(row, sp.s, sp.e, sp.hl)
        end
      end
    end

    add_line(border(B.tl, B.tm, B.tr), start_src, pfx .. 'TableBorder')
    emit_row(hrow, start_src, true)
    -- Heavy horizontal rule directly below header row (┝━┿━┥ / +===+===+)
    add_line(border(B.hl, B.hm, B.hr_edge, B.hh), start_src + 1, pfx .. 'TableBorder')
    for idx, r in ipairs(brows) do
      local rsrc = math.min(end_src, start_src + 1 + idx)
      emit_row(r, rsrc, false, wrapped_brows[idx])
      if show_row_sep and idx < #brows then
        add_line(border(B.ml, B.mm, B.mr), rsrc, pfx .. 'TableBorder')
      end
    end
    add_line(border(B.bl, B.bm, B.br), end_src, pfx .. 'TableBorder')
  end

  local i, n = 1, #raw_lines
  while i <= n do
    local line = raw_lines[i]
    local trimmed = vim.trim(line)

    -- 1. Fenced code block (``` or ~~~)
    local fence_char, fence_rest = line:match('^%s*([`~][`~][`~]+)(.*)$')
    if fence_char then
      local start_src = i
      local lang = vim.trim(fence_rest or '')
      local code_lines = {}
      i = i + 1
      while i <= n do
        local cl = raw_lines[i]
        if cl:match('^%s*' .. fence_char:sub(1, 1):rep(3) .. '+%s*$') and #(cl:match('^%s*([`~]+)') or '') >= #fence_char then
          i = i + 1
          break
        end
        table.insert(code_lines, cl)
        i = i + 1
      end
      local end_src = math.min(n, i - 1)
      local label = lang ~= '' and (' ' .. lang .. ' ') or ''
      local label_w = dwidth(label)
      local max_inner = math.max(16, avail_w - 4)
      local max_body_w = 0
      for _, cl in ipairs(code_lines) do
        max_body_w = math.max(max_body_w, dwidth(cl))
      end
      local inner_w = math.min(max_inner, math.max(24, label_w + 2, max_body_w))
      local tail_len = math.max(1, inner_w + 1 - label_w)
      local top = B.code_tl .. B.h .. label .. string.rep(B.h, tail_len) .. B.code_tr
      local top_row = add_line(top, start_src, pfx .. 'CodeBorder')
      if label ~= '' then
        local ls = #indent + #B.code_tl + #B.h
        add_hl(top_row, ls, ls + #label, pfx .. 'CodeLang')
      end
      for idx, cl in ipairs(code_lines) do
        local mapped = math.min(end_src, start_src + idx)
        local chunks = dwidth(cl) > inner_w and M.wrap_text(cl, inner_w) or { cl }
        for _, chunk in ipairs(chunks) do
          local gap = math.max(0, inner_w - dwidth(chunk))
          local padded = chunk .. string.rep(' ', gap)
          local crow = add_line(B.code_v .. ' ' .. padded .. ' ' .. B.code_v, mapped)
          local left_end = #indent + #B.code_v
          local cstart = left_end + 1
          local right_start = cstart + #padded + 1
          add_hl(crow, #indent, left_end, pfx .. 'CodeBorder')
          if #chunk > 0 then
            add_hl(crow, cstart, cstart + #chunk, pfx .. 'CodeBlock')
          end
          add_hl(crow, right_start, right_start + #B.code_v, pfx .. 'CodeBorder')
        end
      end
      add_line(B.code_bl .. string.rep(B.h, inner_w + 2) .. B.code_br, end_src, pfx .. 'CodeBorder')

    -- 2. GFM Table (header + separator row)
    elseif i < n and line:find('|', 1, true) and parse_table_sep(raw_lines[i + 1]) then
      local hcells = split_table_row(line)
      local aligns = parse_table_sep(raw_lines[i + 1])
      if hcells and aligns then
        local start_src = i
        i = i + 2
        local brows = {}
        while i <= n do
          local rline = raw_lines[i]
          if vim.trim(rline) == '' or not rline:find('|', 1, true) then
            break
          end
          local rcells = split_table_row(rline)
          if not rcells then
            break
          end
          table.insert(brows, rcells)
          i = i + 1
        end
        render_table(hcells, aligns, brows, start_src, i - 1)
      else
        emit_inline_line('', line, i)
        i = i + 1
      end

    -- 3. Headings (# .. ######)
    elseif line:match('^%s*(#+)%s+(.+)$') then
      local hashes, title_raw = line:match('^%s*(#+)%s+(.+)$')
      local level = math.min(6, #hashes)
      local title = M.parse_inline(vim.trim((title_raw:gsub('%s+#+%s*$', ''))), pfx)
      local h_hl = pfx .. 'H' .. math.min(4, level)
      if level == 1 then
        add_line(B.h1_bar .. ' ' .. title, i, h_hl)
        add_line(string.rep(B.h1_ul, math.min(avail_w, math.max(12, dwidth(title) + 2))), i, pfx .. 'Rule')
      elseif level == 2 then
        add_line(B.h2_bar .. ' ' .. title, i, h_hl)
        add_line(string.rep(B.h2_ul, math.min(avail_w, math.max(10, dwidth(title) + 2))), i, pfx .. 'Rule')
      elseif level == 3 then
        add_line(B.h3_bar .. ' ' .. title, i, h_hl)
      else
        add_line(string.rep(' ', math.max(0, level - 4)) .. B.h4_bar .. ' ' .. title, i, h_hl)
      end
      i = i + 1

    -- 4. Horizontal rule (---, ***, ___)
    elseif trimmed:match('^%-%-%-+$') or trimmed:match('^%*%*%*+$') or trimmed:match('^___+$') then
      add_line(string.rep(B.hr, math.min(avail_w, 60)), i, pfx .. 'Rule')
      i = i + 1

    -- 5. GitHub Alert (`> [!NOTE]` etc.) or Blockquote (`> ...`)
    elseif line:match('^%s*>') then
      local alert_kind = line:match('^%s*>%s*%[!([A-Z]+)%]%s*$')
      if alert_kind and ALERTS[alert_kind] then
        local a = ALERTS[alert_kind]
        local icon = ascii and a.icon_a or a.icon_u
        local head_row = add_line(B.quote .. ' ' .. icon .. a.label, i, pfx .. a.hl)
        add_hl(head_row, #indent, #indent + #B.quote, pfx .. a.hl)
        i = i + 1
        while i <= n and raw_lines[i]:match('^%s*>') do
          local qbody = raw_lines[i]:gsub('^%s*>%s?', '', 1)
          emit_inline_line(B.quote .. ' ', qbody, i, pfx .. a.hl)
          i = i + 1
        end
      else
        local qbody = line:gsub('^%s*>%s?', '', 1)
        emit_inline_line(B.quote .. ' ', qbody, i, pfx .. 'QuoteBar', pfx .. 'Quote')
        i = i + 1
      end

    -- 6. Task checklist (`- [ ]` / `- [x]`)
    elseif line:match('^(%s*)[-%*+]%s+%[([ xX])%]%s+(.*)$') then
      local sp, mark, body = line:match('^(%s*)[-%*+]%s+%[([ xX])%]%s+(.*)$')
      local done = mark:lower() == 'x'
      local box = done and B.todo_on or B.todo_off
      emit_inline_line(sp .. box .. ' ', body, i, done and (pfx .. 'CheckDone') or (pfx .. 'CheckTodo'), done and (pfx .. 'Strike') or nil)
      i = i + 1

    -- 7. Unordered list (`- ` / `* ` / `+ `)
    elseif line:match('^(%s*)[-%*+]%s+(.*)$') then
      local sp, body = line:match('^(%s*)[-%*+]%s+(.*)$')
      local depth = math.min(#B.bullets, math.floor(#sp / 2) + 1)
      local bullet = B.bullets[depth]
      emit_inline_line(sp .. bullet .. ' ', body, i, pfx .. 'Bullet')
      i = i + 1

    -- 8. Ordered list (`1. `)
    elseif line:match('^(%s*)(%d+[%.%)])%s+(.*)$') then
      local sp, num, body = line:match('^(%s*)(%d+[%.%)])%s+(.*)$')
      emit_inline_line(sp .. num .. ' ', body, i, pfx .. 'Bullet')
      i = i + 1

    -- 9. Plain paragraph / empty line
    else
      if trimmed == '' then
        add_line('', i)
      else
        emit_inline_line('', line, i)
      end
      i = i + 1
    end
  end

  return { lines = lines, hls = hls, source_map = source_map }
end

--- Open a standalone rendered Markdown preview window (split or float) for
--- arbitrary Markdown text (e.g. a Coagent assistant response).
---@param title string
---@param text string
---@param opts {layout?:'split'|'float', width?:integer, icons?:'unicode'|'ascii'}?
---@return integer win, integer buf
function M.open_preview(title, text, opts)
  opts = opts or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'coagent-markdown'

  local win
  if opts.layout == 'float' then
    local w = math.min(vim.o.columns - 6, math.max(50, opts.width or math.floor(vim.o.columns * 0.72)))
    local h = math.min(vim.o.lines - 6, math.floor(vim.o.lines * 0.8))
    win = vim.api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = math.max(1, math.floor((vim.o.lines - h) / 2)),
      col = math.max(0, math.floor((vim.o.columns - w) / 2)),
      width = w,
      height = h,
      border = 'rounded',
      title = ' ' .. tostring(title or 'Markdown Preview') .. ' (q close) ',
      title_pos = 'center',
    })
  else
    vim.cmd('botright vsplit')
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    if opts.width then
      pcall(vim.api.nvim_win_set_width, win, opts.width)
    end
  end

  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winbar = '%#CoagentBar# ' .. tostring(title or 'Markdown Preview'):gsub('%%', '%%%%') .. ' (q close) %#Normal#'

  local ns = vim.api.nvim_create_namespace('coagent_md_preview')
  local function draw()
    if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
      return
    end
    local w = math.max(36, vim.api.nvim_win_get_width(win) - 2)
    local rendered = M.render(text, { width = w, icons = opts.icons })
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, rendered.lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, h in ipairs(rendered.hls) do
      local row = h[1]
      local line = rendered.lines[row + 1] or ''
      local e = h[3] == -1 and #line or math.min(h[3], #line)
      if e > h[2] then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, h[2], { end_col = e, hl_group = h[4], priority = 200 })
      end
    end
  end
  draw()

  vim.keymap.set('n', 'q', function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set('n', '<Esc>', function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true, silent = true })

  return win, buf
end

return M
