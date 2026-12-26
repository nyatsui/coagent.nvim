--- Agent UI: panel + input + status bar, bound to one controller at a time.
local Panel = require('coagent.ui.panel')
local Input = require('coagent.ui.input')
local layout = require('coagent.ui.layout')
local icons = require('coagent.ui.icons')
local output = require('coagent.ui.output')
local diffview = require('coagent.ui.diffview')
local changes_ui = require('coagent.ui.changes')
local util = require('coagent.core.util')
local State = require('coagent.agent.state')
local Usage = require('coagent.agent.usage')

---@class Coagent.View
local View = {}
View.__index = View

---@param config table
---@param actions table callbacks into the app: submit, stop, approve
function View.new(config, actions)
  local self = setmetatable({ config = config, actions = actions, subs = {}, wins = nil, frame = 1 }, View)
  self.panel = Panel.new(config)
  self.input = Input.new(config, function(text)
    if self.deny_pending then
      return self:_submit_deny(text)
    end
    local res, opts = actions.submit(text)
    if res ~= false and self.config.ui.auto_scroll then
      -- a new prompt: show its answer even if the panel was scrolled up
      self.panel:follow_end()
    end
    return res, opts
  end)
  self.layout = config.ui.layout
  self:_keymaps()
  self.augroup = vim.api.nvim_create_augroup('coagent_view_' .. self.panel.buf, { clear = true })
  vim.api.nvim_create_autocmd('VimResized', {
    group = self.augroup,
    callback = function()
      if self:visible() then
        layout.resize(self.config.ui, self.wins)
        self:refresh_bar()
      end
    end,
  })
  -- remember a width / input height the user set by hand
  vim.api.nvim_create_autocmd('WinResized', {
    group = self.augroup,
    callback = function()
      if self:visible() then
        layout.record(self.config.ui, self.wins, vim.v.event.windows)
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = self.augroup,
    callback = function(ev)
      local w = tonumber(ev.match)
      if self.wins and w == self.wins.panel then
        vim.schedule(function()
          if self.wins and vim.api.nvim_win_is_valid(self.wins.input) then
            pcall(vim.api.nvim_win_close, self.wins.input, true)
          end
          self.wins = nil
        end)
      end
    end,
  })
  return self
end

------------------------------------------------------------------------------
-- Controller binding
------------------------------------------------------------------------------

---@param c Coagent.Controller
function View:attach(c)
  self:detach()
  self.c = c
  local ev = c.events
  local function on(name, fn)
    table.insert(self.subs, ev:on(name, fn))
  end
  local function upd(item)
    self.panel:update(item)
  end
  on('item_added', upd)
  on('item_updated', function(item)
    upd(item)
    output.on_update(item)
  end)
  on('assistant_delta', function(e)
    upd(e.item)
  end)
  on('tool_output', function(e)
    upd(e.item)
    output.on_update(e.item)
  end)
  on('state', function(e)
    self:refresh_bar()
    self:_spinner()
    -- the user unblocked the agent (approved / denied, resumed, answered a plan
    -- or an external subtask): its next output should be visible even if the
    -- cursor was left on the item being decided
    local unblocked = { WAITING_APPROVAL = true, PAUSED = true, WAITING_EXTERNAL = true }
    if unblocked[e.prev] and (e.state == 'THINKING' or e.state == 'EXECUTING_TOOL' or e.state == 'STREAMING') and self.config.ui.auto_scroll then
      vim.schedule(function()
        if self:visible() then
          self.panel:follow_end()
        end
      end)
    end
    local busy = c:busy()
    local hint = nil
    if self.deny_pending and e.state ~= 'WAITING_APPROVAL' then
      self:cancel_deny() -- decided another way, or the task stopped
    end
    if e.state == 'WAITING_APPROVAL' then
      local ik = self.config.keymaps.input
      hint = string.format('Approval needed: %s approve %s %s deny (then type the reason here) %s %s hunks (Normal mode)', ik.approve or '', icons.get(self.config.ui.icons).dot, ik.deny or '', icons.get(self.config.ui.icons).dot, ik.review or '')
      self._approval_hint = hint
      if self.deny_pending then
        hint = self:_deny_hint()
      end
    elseif busy then
      local ic = icons.get(self.config.ui.icons)
      hint = 'Agent is working' .. ic.ellipsis .. ' (messages are queued ' .. ic.dot .. ' <C-c> stop)'
    end
    self.input:set_busy_hint(hint)
    self:input_statusline()
  end)
  on('model', function()
    self:refresh_bar()
  end)
  on('processes', function()
    self:refresh_bar()
  end)
  on('loop', function()
    self:refresh_bar()
  end)
  on('roles', function()
    self:refresh_bar()
  end)
  on('harness', function()
    self:refresh_bar()
  end)
  on('plan', function()
    self:refresh_bar()
    self:input_statusline()
  end)
  on('director', function()
    self:refresh_bar()
    self:input_statusline()
  end)
  on('research', function()
    self:refresh_bar()
  end)
  on('routing', function()
    self:refresh_bar()
  end)
  on('runtime', function()
    self:refresh_bar()
  end)
  on('graph', function()
    self:refresh_bar()
    self:input_statusline()
  end)
  on('plan_ready', function()
    if not self:visible() then
      vim.notify('[coagent] plan ready for approval (:CoagentPlan approve / discard)', vim.log.levels.WARN)
    end
  end)
  on('usage', function()
    self:refresh_bar()
  end)
  on('context', function()
    self:refresh_bar()
  end)
  on('rewound', function(e)
    self.panel:reset(e.items)
    self:refresh_bar()
    if e.text then
      -- after the input has cleared a submitted "/rewind"
      vim.schedule(function()
        self.input:set_text(e.text)
      end)
    end
  end)
  on('queue', function(e)
    self:_render_queue(e.items)
    if e.restore and e.dropped and #e.dropped > 0 then
      -- put cancelled follow-ups back into the input (after a submit clears it)
      vim.schedule(function()
        local cur = vim.trim(self.input:text())
        local text = table.concat(e.dropped, '\n\n')
        self.input:set_text(cur == '' and text or (cur .. '\n\n' .. text))
      end)
    end
  end)
  on('approval_request', function(item)
    upd(item)
    if not self:visible() then
      vim.notify('[coagent] approval needed: ' .. tostring(item.title) .. ' (:CoagentApprove / :CoagentDeny)', vim.log.levels.WARN)
    end
  end)
  on('done', function(s)
    if not self:visible() and not s.plan then
      vim.notify(string.format('[coagent] %s (%s)', s.state:lower(), s.message or (s.verification and s.verification.status) or ''), s.state == 'COMPLETED' and vim.log.levels.INFO or vim.log.levels.WARN)
    end
  end)
  self.panel:reset(c.session.items)
  self:_render_queue(c:queued())
  self:refresh_bar()
end

---@param items table[]
function View:_render_queue(items)
  local render = require('coagent.ui.render')
  local o = self.panel:opts()
  local k = self.config.keymaps.input.stop
  o.stop_key = type(k) == 'table' and k[1] or k or nil
  self.panel:set_footer(#items > 0 and render.queue(items, o) or nil)
end

function View:detach()
  for _, u in ipairs(self.subs) do
    pcall(u)
  end
  self.subs = {}
end

------------------------------------------------------------------------------
-- Windows
------------------------------------------------------------------------------

function View:visible()
  return self.wins ~= nil and vim.api.nvim_win_is_valid(self.wins.panel)
end

---@param opts {focus:'input'|'panel'|nil, layout:string?}?
function View:open(opts)
  opts = opts or {}
  if opts.layout then
    self.layout = opts.layout
  end
  if not self:visible() then
    self.wins = layout.open(self.config.ui, self.layout, self.panel.buf, self.input.buf)
    vim.wo[self.wins.panel][0].winbar = "%!v:lua.require'coagent'.winbar()"
    local pk, ik = self.config.keymaps.panel, self.config.keymaps.input
    local function k(v)
      return type(v) == 'table' and (v[1] or v.n) or v or ''
    end
    local d = ' ' .. icons.get(self.config.ui.icons).dot .. ' '
    vim.wo[self.wins.panel][0].statusline = '%#CoagentDim# ' .. k(pk.help) .. ' help' .. d .. k(pk.changes) .. ' changes%=%l/%L '
    self:input_statusline()

    self:refresh_bar()
    self.panel:follow_end()
  end
  if opts.focus == 'input' then
    self:focus_input()
  elseif opts.focus == 'panel' then
    self:focus_panel()
  end
end

function View:close()
  if self.wins then
    for _, w in ipairs({ self.wins.input, self.wins.panel }) do
      if vim.api.nvim_win_is_valid(w) then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
  end
  self.wins = nil
end

function View:toggle(opts)
  if self:visible() then
    self:close()
  else
    self:open(opts)
  end
end

--- Set the panel width ("60", "50%", "+10", "-10", "reset"); remembered.
---@param spec string
---@return boolean ok, string? err
function View:set_width(spec)
  local ok, err = layout.set_width(self.config.ui, self:visible() and self.wins or nil, spec)
  if ok and self:visible() then
    self:refresh_bar()
  end
  return ok, err
end

--- Switch between split and float.
function View:set_layout(name)
  local was = self:visible()
  self:close()
  self.layout = name
  if was then
    self:open({ focus = 'input' })
  end
end

--- Deny the pending approval with a reason written in the input (several
--- lines are fine): the next submit denies with that text, an empty submit
--- denies without one, the stop key cancels.
---@param id string approval item id
---@param action string 'deny' | 'deny_stop'
function View:ask_deny_reason(id, action)
  self.deny_pending = { id = id, action = action }
  self.input.empty_ok = true
  self:focus_input()
  self.input:set_busy_hint(self:_deny_hint())
  self:input_statusline()
end

function View:_deny_hint()
  local ik = self.config.keymaps.input
  local sk = type(ik.submit) == 'table' and (ik.submit.n .. ' / ' .. ik.submit.i) or tostring(ik.submit)
  return string.format('Reason for denying, for the agent (several lines are fine; %s denies, empty = no reason, %s cancels)', sk, tostring(ik.stop))
end

--- Leave the deny-reason input (the approval is still waiting, or was decided elsewhere).
function View:cancel_deny()
  if not self.deny_pending then
    return false
  end
  self.deny_pending = nil
  self.input.empty_ok = false
  self.input:set_busy_hint(self.c and self.c:state() == 'WAITING_APPROVAL' and self._approval_hint or nil)
  self:input_statusline()
  return true
end

function View:_submit_deny(text)
  local d = self.deny_pending
  local c = self.c
  local p = c and c:pending()
  self:cancel_deny()
  if not (p and p.item.id == d.id) then
    vim.notify('[coagent] the action is no longer waiting for approval; your text stays in the input', vim.log.levels.WARN)
    return false
  end
  c:approve(d.id, { action = d.action, reason = vim.trim(text) ~= '' and text or nil })
  return true, { history = false }
end

--- Save the clipboard image now and put "#image:clip:<id>" in the input at
--- the cursor (the message sends that image, whatever the clipboard holds by
--- then).
function View:paste_image()
  local Images = require('coagent.agent.images')
  local img, err = Images.from_clipboard()
  if not img then
    vim.notify('[coagent] ' .. tostring(err), vim.log.levels.WARN)
    return
  end
  local token = '#image:clip:' .. img.id
  local win = self.wins and self.wins.input
  if not (win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == self.input.buf) then
    self.input:append(token)
  else
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    local line = vim.api.nvim_buf_get_lines(self.input.buf, row - 1, row, false)[1] or ''
    local insert = vim.fn.mode():sub(1, 1) == 'i'
    -- Normal mode: after the cursor character; Insert mode: at the cursor
    local at = insert and col or math.min(#line, col + 1)
    local before, after = line:sub(1, at), line:sub(at + 1)
    local text = (before ~= '' and not before:match('%s$') and ' ' or '') .. token .. (after:match('^%s') and '' or ' ')
    vim.api.nvim_buf_set_text(self.input.buf, row - 1, at, row - 1, at, { text })
    vim.api.nvim_win_set_cursor(win, { row, at + #text })
    self.input:placeholder()
  end
  vim.notify('[coagent] image pasted: ' .. Images.describe(img), vim.log.levels.INFO)
end

function View:focus_input()
  if not self:visible() then
    self:open()
  end
  if vim.api.nvim_win_is_valid(self.wins.input) then
    vim.api.nvim_set_current_win(self.wins.input)
  end
end

function View:focus_panel()
  if not self:visible() then
    self:open()
  end
  vim.api.nvim_set_current_win(self.wins.panel)
end

------------------------------------------------------------------------------
-- Status bar (winbar)
------------------------------------------------------------------------------

local STATE_LABEL = {
  IDLE = 'idle',
  THINKING = 'thinking',
  STREAMING = 'responding',
  EXECUTING_TOOL = 'running tool',
  WAITING_APPROVAL = 'APPROVAL NEEDED',
  WAITING_EXTERNAL = 'waiting',
  PAUSED = 'paused',
  COMPLETED = 'done',
  FAILED = 'failed',
  CANCELLED = 'cancelled',
}

---@return string
function View:bar()
  local c = self.c
  if not c then
    return ''
  end
  local ic = icons.get(self.config.ui.icons)
  local width = self.wins and vim.api.nvim_win_is_valid(self.wins.panel) and vim.api.nvim_win_get_width(self.wins.panel) or 80
  local st = c:state()
  local state_group = 'CoagentBarState'
  local label = STATE_LABEL[st] or st
  if st == 'PAUSED' and c.session and c.session.pause_reason == 'limit' then
    label = 'paused (limit)'
  elseif st == 'PAUSED' and c.session and c.session.pause_reason == 'advisor_block' then
    label, state_group = 'paused (advisor BLOCK)', 'CoagentBarAlert'
  end
  if st == 'WAITING_EXTERNAL' then
    local w = c.session and c.session.waiting
    label = string.format('waiting: %s #%s', w and w.kind or '?', w and w.id or '?')
    state_group = 'CoagentBarAlert'
  end
  if State.is_busy(st) then
    local last_item = c.session and c.session.items and c.session.items[#c.session.items]
    if last_item and last_item.type == 'director' and last_item.status == 'running' then
      label = 'director'
    end
    state_group = st == 'WAITING_APPROVAL' and 'CoagentBarAlert' or 'CoagentBarBusy'
    if st ~= 'WAITING_APPROVAL' then
      label = ic.spinner[self.frame] .. ' ' .. label
    end
  elseif st == 'FAILED' then
    state_group = 'CoagentError'
  end
  local esc = function(s)
    return (tostring(s or ''):gsub('%%', '%%%%'))
  end
  local mode = c.permissions.mode
  local mode_short = ({ supervised = 'supervised', readonly = 'read-only', auto = 'AUTO', judge = 'JUDGE' })[mode] or mode
  local plan = c:plan_phase()
  if plan == 'planning' then
    mode_short = 'plan'
  elseif c.permissions.task_readonly and mode ~= 'readonly' then
    mode_short = 'read-only (task)'
  end
  if plan == 'ready' and not State.is_busy(st) then
    label, state_group = 'plan ready', 'CoagentBarAlert'
  elseif c.director_pending and c:director_pending() and not State.is_busy(st) then
    label, state_group = 'director review', 'CoagentBarAlert'
  end
  -- Optional segments: {display order, priority (lower = more important), text}
  local segs = {}
  if c.task and State.is_busy(st) then
    table.insert(segs, { 1, 2, 'step ' .. c.task.steps })
    local td = c.session and require('coagent.agent.todo').of_prompt(c.session)
    if td then
      table.insert(segs, { 1.2, 2.5, 'todo ' .. require('coagent.agent.todo').progress(td.items) })
    end
    local u = c.task.usage
    if self.config.usage.show_tokens ~= false and u and u.requests > 0 then
      local text = Usage.short(u, self.config.usage.rates, ic.approx)
      local b = c:budgets()
      if b.tokens or b.credits then
        local used = c:budget_usage()
        if b.tokens then
          text = text .. ' ' .. Usage.k(math.floor(used.tokens + 0.5)) .. '/' .. Usage.k(b.tokens)
        elseif used.credits then
          text = text .. ' ' .. Usage.format_credits(used.credits) .. '/' .. Usage.format_credits(b.credits) .. 'cr'
        end
      end
      table.insert(segs, { 1.5, 3.5, text })
    end
  end
  table.insert(segs, { 2, 1, mode_short })
  if c.harness_profile then
    local Harness = require('coagent.agent.harness')
    local hp = c:harness_profile()
    local diffs = Harness.diff_from_preset(c.config, c.session)
    if hp ~= 'standard' then
      table.insert(segs, { 2.5, 2, hp .. (#diffs > 0 and '*' or '') })
    elseif #diffs > 0 then
      table.insert(segs, { 2.5, 2, 'standard*' })
    end
  end
  local model_text = tostring(c:active_model())
  local active_rt = c.runtime_id and c:runtime_id() or 'native'
  if active_rt ~= 'native' then
    table.insert(segs, { 2.8, 1.8, 'rt:' .. active_rt })
  end
  local resolved = c.session.resolved_model
  if resolved and resolved ~= '' and resolved ~= model_text then
    model_text = model_text .. ic.arrow .. resolved
  end
  local roles = c:roles()
  if roles.builder_effort and c:active_model() ~= 'auto' then
    model_text = model_text .. ' effort:' .. roles.builder_effort
  end
  table.insert(segs, { 3, 3, model_text })
  if roles.preset ~= 'single' then
    table.insert(segs, { 3, 2, 'roles:' .. roles.preset })
  end
  if roles.supervisor or (c.task and c.task.supervisor == true) then
    table.insert(segs, { 3.2, 2.2, 'sup' })
  end
  if roles.prompt_director and roles.prompt_director.enabled then
    table.insert(segs, { 3.1, 2.3, roles.prompt_director.mode == 'review' and 'dir:review' or 'dir' })
  end
  if c.research then
    local rcfg = c:research()
    if rcfg and rcfg.enabled then
      local short = ({ advisory = 'research', planning = 'res:plan', execution = 'res:exec', iterative = 'res:iter' })[rcfg.granularity] or 'research'
      if c.research_loop and c.research_loop:active() then
        short = string.format('res-loop %d/%d', c.research_loop.iteration, c.research_loop.max_iterations)
      end
      table.insert(segs, { 3.05, 2.1, short })
    end
  end
  if c.routing then
    local rt = c:routing()
    if rt and rt.mode and rt.mode ~= 'disabled' then
      table.insert(segs, { 3.08, 2.4, 'route:' .. rt.mode })
    end
  end
  if c.graph_engine then
    local gs = c.graph_engine:status()
    if gs and gs.active then
      local glabel = gs.state == 'pending_approval' and 'graph:review'
        or (gs.state == 'waiting_approval' and 'graph:approval'
        or string.format('graph %d/%d', gs.done or 0, gs.total or 0))
      table.insert(segs, { 3.09, 2.2, glabel })
    end
  end
  -- advisor checkpoints of the current / last task: "adv 3✓ 1!" or "adv BLOCK"
  local sup = c.task and c.task.sup
  if sup and sup.lgtm + sup.points + sup.block > 0 then
    if sup.block > 0 then
      table.insert(segs, { 3.5, 1, 'adv BLOCK' })
    else
      table.insert(segs, { 3.5, 2.5, string.format('adv %d%s%s', sup.lgtm, ic.done, sup.points > 0 and (' ' .. sup.points .. '!') or '') })
    end
  end
  local n = c.session.changes:count()
  if n > 0 then
    local open_n = c.session.changes:unreviewed_count()
    table.insert(segs, { 4, 4, n .. ' changed' .. ((open_n > 0 and open_n < n) and (' (' .. open_n .. ' to review)') or (open_n == 0 and ' ✓' or '')) })
  end
  if self.config.usage.show_in_bar and self.usage then
    -- the first limited quota the plan includes (usage.hide_quotas filtered out)
    for _, q in ipairs(Usage.visible_quotas(self.usage.quotas, self.config.usage.hide_quotas)) do
      if not q.unlimited and q.total and q.total > 0 then
        local short = ({ Chat = 'chat' })[q.name] or q.name
        table.insert(segs, { 6, 3, string.format('%s %d/%d left', short, q.remaining or (q.total - (q.used or 0)), q.total) })
        break
      end
    end
  end
  -- monthly budget (all instances and projects), only when one is set
  local mok, mo = pcall(c.monthly, c)
  if mok and mo then
    if mo.budget.credits and mo.credits then
      table.insert(segs, { 6.5, 5, 'mo ' .. Usage.format_credits(mo.credits) .. '/' .. Usage.format_credits(mo.budget.credits) .. 'cr' })
    elseif mo.budget.tokens then
      table.insert(segs, { 6.5, 5, 'mo ' .. Usage.k(math.floor(mo.tokens + 0.5)) .. '/' .. Usage.k(mo.budget.tokens) })
    end
  end
  local term = c.attached_terminal and c:attached_terminal()
  if term then
    table.insert(segs, { 2.5, 1.5, 'term:' .. (term.short_label and term:short_label() or term:host_label()) })
  end
  local lp = c.loop and c.loop:bar()
  if lp then
    table.insert(segs, { 4.5, 2, lp })
  end
  local bg = c.processes and c.processes:running_count() or 0
  if bg > 0 then
    table.insert(segs, { 4, 2, bg .. ' bg' })
  end
  local ctx = c.session.context
  if self.config.ui.show_context ~= false and ctx and ctx.max then
    local k = Usage.k
    local used = ctx.reported or ctx.estimate or 0
    local text = 'ctx ' .. k(used) .. '/' .. k(ctx.max)
    if width >= 70 then
      text = text .. string.format(' %d%%', math.floor(used / ctx.max * 100 + 0.5))
    end
    if (ctx.elided or 0) + (ctx.dropped or 0) > 0 then
      text = text .. (width >= 70 and ' compacted' or '*')
    end
    table.insert(segs, { 5, 2, text })
  end
  local sep = ' ' .. ic.dot .. ' '
  local used = vim.fn.strdisplaywidth(' ' .. ic.task .. ' ' .. label)
  table.sort(segs, function(x, y)
    return x[2] < y[2]
  end)
  local chosen = {}
  for _, sg in ipairs(segs) do
    local w = vim.fn.strdisplaywidth(sep .. sg[3])
    if used + w <= width - 1 then
      used = used + w
      table.insert(chosen, sg)
    end
  end
  table.sort(chosen, function(x, y)
    return x[1] < y[1]
  end)
  local parts = {
    '%#CoagentBar# ' .. ic.task .. ' ',
    '%#' .. state_group .. '#' .. esc(label) .. '%#CoagentBar#',
  }
  for _, sg in ipairs(chosen) do
    table.insert(parts, sep .. esc(sg[3]))
  end
  return table.concat(parts)
end

function View:refresh_bar()
  if self:visible() then
    local ok = pcall(vim.api.nvim__redraw, { win = self.wins.panel, winbar = true })
    if not ok then
      pcall(vim.cmd, 'redrawstatus!')
    end
  end
end

function View:_spinner()
  local busy = self.c and self.c:busy()
  if busy and not self.timer then
    self.timer = vim.uv.new_timer()
    self.timer:start(
      120,
      120,
      vim.schedule_wrap(function()
        if not (self.c and self.c:busy()) then
          if self.timer then
            self.timer:stop()
            self.timer:close()
            self.timer = nil
          end
          self:refresh_bar()
          return
        end
        local n = #icons.get(self.config.ui.icons).spinner
        self.frame = (self.frame % n) + 1
        if self:visible() then
          self.panel:_spinner_tick()
          self:refresh_bar()
        end
      end)
    )
  end
end

------------------------------------------------------------------------------
-- Actions on items
------------------------------------------------------------------------------

function View:item_under_cursor()
  if not self:visible() then
    return nil
  end
  local lnum = vim.api.nvim_win_get_cursor(self.wins.panel)[1]
  return (self.panel:item_at(lnum))
end

function View:toggle_details(item)
  item = item or self:item_under_cursor()
  if not item or (item.type ~= 'tool' and item.type ~= 'director') then
    return
  end
  local awaiting = item.status == 'awaiting_approval' or (item.type == 'director' and (item.status == 'review' or item.status == 'clarify'))
  local expanded = item.expanded or (awaiting and item.expanded ~= false)
  item.expanded = not expanded
  self.panel:update(item)
  self.panel:flush()
end

function View:open_details(item)
  item = item or self:item_under_cursor()
  if not item then
    return
  end
  if item.type == 'tool' and item.kind == 'exec' then
    if item.meta and item.meta.bg_id and require('coagent')._show_bg(item.meta.bg_id) then
      return
    end
    output.show(item, self.config.ui.output_height)
  elseif item.type == 'tool' and item.kind == 'write' then
    self:diff(item)
  elseif item.type == 'tool' or item.type == 'director' then
    self:toggle_details(item)
  elseif item.type == 'summary' then
    self:changes()
  end
end

--- Diff for a tool item (pending preview or applied change) or the whole session.
---@param item table|false|nil nil = item under cursor, false = whole session
function View:diff(item)
  if item == nil then
    item = self:item_under_cursor()
  end
  local c = self.c
  if item and item.type == 'tool' and item.preview and item.preview.diff then
    local p = c:pending()
    if p and p.item == item and not p.prepared.files then
      diffview.side_by_side(item.preview.path, p.prepared.old, { text = p.prepared.new })
      return
    end
    local abs = item.preview.abs
    if abs and c.session.changes:get(abs) then
      diffview.unified(item.preview.path, c.session.changes:diff(abs), abs, c.source and c.source.winnr)
    else
      diffview.unified(item.preview.path, item.preview.diff, abs, c.source and c.source.winnr)
    end
    return
  end
  local all = {}
  for _, ch in ipairs(c.session.changes:list()) do
    local d = c.session.changes:diff(ch.abs)
    if d ~= '' then
      table.insert(all, d)
    end
  end
  diffview.unified('all changes', table.concat(all, '\n'), nil)
end

function View:jump(item)
  item = item or self:item_under_cursor()
  if not item or item.type ~= 'tool' then
    return
  end
  local c = self.c
  local path = (item.preview and item.preview.abs) or (item.args and item.args.path)
  if not path then
    return
  end
  local info = c.ws:check(path)
  if not info.exists then
    return
  end
  local line = item.args and tonumber(item.args.start_line)
  if item.preview and item.preview.diff then
    local s = item.preview.diff:match('@@ %-%d+,?%d* %+(%d+)')
    line = s and tonumber(s) or line
  end
  diffview.jump(info.real, line, c.source and c.source.winnr)
end

function View:changes()
  local c = self.c
  changes_ui.open(c.session.changes, {
    editor_win = c.source and c.source.winnr,
    on_change = function()
      self:refresh_bar()
    end,
  })
end

function View:review()
  local c = self.c
  local p = c:pending()
  if not p or p.item.kind ~= 'write' then
    vim.notify('[coagent] no pending file change to review', vim.log.levels.INFO)
    return
  end
  if p.prepared.files then
    -- one change across files (LSP rename / code action): approved as a whole
    diffview.unified(p.item.preview.path, p.prepared.diff, nil, c.source and c.source.winnr)
    vim.notify('[coagent] a change across ' .. #p.prepared.files .. ' file(s): approve or deny it as a whole in the panel', vim.log.levels.INFO)
    return
  end
  return diffview.review(p.prepared, function(decision)
    c:approve(p.item.id, decision)
  end)
end

function View:goto_anchor(dir)
  if not self:visible() then
    return
  end
  local lnum = vim.api.nvim_win_get_cursor(self.wins.panel)[1]
  local anchors = self.panel:anchors()
  if dir > 0 then
    for _, a in ipairs(anchors) do
      if a.line > lnum then
        return vim.api.nvim_win_set_cursor(self.wins.panel, { a.line, 0 })
      end
    end
  else
    for i = #anchors, 1, -1 do
      if anchors[i].line < lnum then
        return vim.api.nvim_win_set_cursor(self.wins.panel, { anchors[i].line, 0 })
      end
    end
  end
end

function View:help()
  local lines = { 'Coagent keys', '' }
  local function add(scope, maps)
    for name, lhs in pairs(maps) do
      if lhs then
        if type(lhs) == 'table' then
          local parts = {}
          for k, v in pairs(lhs) do
            table.insert(parts, type(k) == 'number' and v or (k .. ':' .. v))
          end
          lhs = table.concat(parts, ' ')
        end
        table.insert(lines, string.format('  %-6s %-14s %s', scope, lhs, name:gsub('_', ' ')))
      end
    end
  end
  add('panel', self.config.keymaps.panel)
  add('input', self.config.keymaps.input)
  table.sort(lines, function(a, b)
    if a:match('^  ') and b:match('^  ') then
      return a < b
    end
    return not a:match('^  ') and b:match('^  ') ~= nil
  end)
  table.insert(lines, '')
  vim.list_extend(lines, vim.split(require('coagent.ui.slash').help_text(), '\n', { plain = true }))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = 'wipe'
  local width = math.min(vim.o.columns - 4, 80)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = 2,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = math.min(#lines, vim.o.lines - 6),
    border = 'rounded',
    style = 'minimal',
  })
  for _, k in ipairs({ 'q', '<Esc>', 'g?' }) do
    vim.keymap.set('n', k, function()
      pcall(vim.api.nvim_win_close, win, true)
    end, { buffer = buf, nowait = true })
  end
end

------------------------------------------------------------------------------
-- Keymaps
------------------------------------------------------------------------------

local function each_lhs(lhs, fn)
  if not lhs then
    return
  end
  if type(lhs) == 'table' then
    for _, l in ipairs(lhs) do
      fn(l)
    end
  else
    fn(lhs)
  end
end

function View:_keymaps()
  local a = self.actions
  local pk = self.config.keymaps.panel
  local pb = self.panel.buf
  local function pmap(name, fn)
    each_lhs(pk[name], function(lhs)
      vim.keymap.set('n', lhs, fn, { buffer = pb, nowait = true, desc = 'Coagent: ' .. name:gsub('_', ' ') })
    end)
  end
  pmap('close', function()
    self:close()
  end)
  pmap('widen', function()
    self:set_width('+' .. 5 * vim.v.count1)
  end)
  pmap('narrow', function()
    self:set_width('-' .. 5 * vim.v.count1)
  end)
  pmap('focus_input', function()
    self:focus_input()
  end)
  pmap('stop', a.stop)
  pmap('toggle_details', function()
    self:toggle_details()
  end)
  pmap('open_details', function()
    self:open_details()
  end)
  pmap('approve', function()
    a.approve('approve')
  end)
  pmap('approve_always', function()
    a.approve('approve_always')
  end)
  pmap('deny', function()
    a.approve('deny', true)
  end)
  pmap('deny_stop', function()
    a.approve('deny_stop')
  end)
  pmap('review', function()
    self:review()
  end)
  pmap('diff', function()
    self:diff()
  end)
  pmap('jump', function()
    self:jump()
  end)
  pmap('changes', function()
    self:changes()
  end)
  pmap('next_item', function()
    self:goto_anchor(1)
  end)
  pmap('prev_item', function()
    self:goto_anchor(-1)
  end)
  pmap('help', function()
    self:help()
  end)
  pmap('pause', function()
    require('coagent').pause()
  end)
  pmap('resume', function()
    require('coagent').resume()
  end)
  pmap('sessions', function()
    require('coagent').sessions()
  end)
  pmap('new_session', function()
    require('coagent').new_session()
  end)
  pmap('mode', function()
    require('coagent').set_mode()
  end)
  pmap('preview', function()
    require('coagent').preview()
  end)
  pmap('usage', function()
    require('coagent').usage()
  end)
  pmap('processes', function()
    require('coagent').process_output()
  end)
  pmap('plan_revise', a.plan_revise)

  local ik = self.config.keymaps.input
  local ib = self.input.buf
  local function imap(modes, lhs, fn, desc)
    if lhs then
      vim.keymap.set(modes, lhs, fn, { buffer = ib, desc = 'Coagent: ' .. desc })
    end
  end
  local submit = ik.submit
  if type(submit) == 'table' then
    imap('n', submit.n, function()
      self.input:submit()
    end, 'submit')
    imap('i', submit.i, function()
      vim.cmd('stopinsert')
      self.input:submit()
    end, 'submit')
  else
    imap('n', submit, function()
      self.input:submit()
    end, 'submit')
  end
  imap({ 'n', 'i' }, ik.stop, function()
    if not self:cancel_deny() then
      a.stop()
    end
  end, 'stop (cancels a deny reason first)')
  imap({ 'n', 'i' }, ik.focus_panel, function()
    vim.cmd('stopinsert')
    self:focus_panel()
  end, 'focus panel')
  imap('n', ik.close, function()
    self:close()
  end, 'close')
  imap('n', ik.history_prev, function()
    self.input:history_move(-1)
  end, 'previous prompt')
  imap('n', ik.history_next, function()
    self.input:history_move(1)
  end, 'next prompt')
  imap({ 'n', 'i' }, ik.paste_image, function()
    self:paste_image()
  end, 'paste the clipboard image')

  -- Panel actions reachable from the input's Normal mode (g-prefixed).
  local function nmap_nowait(lhs, fn, desc)
    if lhs then
      vim.keymap.set('n', lhs, fn, { buffer = ib, nowait = true, desc = 'Coagent: ' .. desc })
    end
  end
  nmap_nowait(ik.approve, function()
    a.approve('approve')
  end, 'approve')
  nmap_nowait(ik.approve_always, function()
    a.approve('approve_always')
  end, 'approve always')
  nmap_nowait(ik.deny, function()
    a.approve('deny', true)
  end, 'deny')
  nmap_nowait(ik.deny_stop, function()
    a.approve('deny_stop')
  end, 'deny and stop')
  nmap_nowait(ik.review, function()
    self:review()
  end, 'review hunks')
  nmap_nowait(ik.diff, function()
    -- pending edit if any, otherwise the whole session
    local p = self.c and self.c:pending()
    self:diff(p and p.item or false)
  end, 'diff')
  nmap_nowait(ik.changes, function()
    self:changes()
  end, 'changes')
  nmap_nowait(ik.usage, function()
    require('coagent').usage()
  end, 'usage')
  nmap_nowait(ik.processes, function()
    require('coagent').process_output()
  end, 'watch process output')
  nmap_nowait(ik.sessions, function()
    require('coagent').sessions()
  end, 'sessions')
  nmap_nowait(ik.new_session, function()
    require('coagent').new_session()
  end, 'new session')
  nmap_nowait(ik.mode, function()
    require('coagent').set_mode()
  end, 'mode')
  nmap_nowait(ik.help, function()
    self:help()
  end, 'help')
end

--- Input statusline: normal hints, or the approval keys while waiting.
function View:input_statusline()
  if not self:visible() or not vim.api.nvim_win_is_valid(self.wins.input) then
    return
  end
  local ik = self.config.keymaps.input
  local function k(v)
    return type(v) == 'table' and (v[1] or v.n) or v or ''
  end
  local d = ' ' .. icons.get(self.config.ui.icons).dot .. ' '
  local line
  if self.deny_pending then
    line = '%#CoagentApproval# deny: type the reason (several lines)' .. d .. k(ik.submit) .. ' deny' .. d .. k(ik.stop) .. ' cancel'
  elseif self.c and not self.c:busy() and self.c.director_pending and self.c:director_pending() then
    line = '%#CoagentApproval# director: ' .. k(ik.approve) .. ' approve' .. d .. '/director edit' .. d .. '/director skip' .. d .. k(ik.deny) .. ' discard'
  elseif self.c and not self.c:busy() and self.c:plan_phase() == 'ready' then
    line = '%#CoagentApproval# plan: ' .. k(ik.approve) .. ' approve' .. d .. k(ik.deny) .. ' discard' .. d .. 'type feedback to revise'
  elseif self.c and self.c:state() == 'WAITING_APPROVAL' then
    line = '%#CoagentApproval# ' .. k(ik.approve) .. ' approve' .. d .. k(ik.approve_always) .. ' always' .. d .. k(ik.deny) .. ' deny' .. d
      .. k(ik.deny_stop) .. ' stop' .. d .. k(ik.review) .. ' hunks' .. d .. k(ik.diff) .. ' diff'
  else
    line = '%#CoagentDim# ' .. k(ik.submit) .. ' send' .. d .. k(ik.stop) .. ' stop' .. d .. k(ik.focus_panel) .. ' panel' .. d .. k(ik.help) .. ' help'
  end
  vim.wo[self.wins.input][0].statusline = line
end

function View:destroy()
  self:detach()
  self:close()
  if self.timer then
    self.timer:stop()
    self.timer:close()
    self.timer = nil
  end
  pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
  self.panel:destroy()
  self.input:destroy()
end

return View
