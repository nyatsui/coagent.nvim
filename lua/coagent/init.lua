--- coagent.nvim: autonomous coding agent on top of CopilotChat.nvim.
local config = require('coagent.config')
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')
local Monthly = require('coagent.agent.monthly')

local M = {}

local state = {
  setup_done = false,
  controller = nil,
  view = nil,
  backend = nil,
  store = nil,
  editor_win = nil,
  selection = nil,
  extra_tools = {},
}
M._state = state

local function notify(msg, level)
  vim.notify('[coagent] ' .. msg, level or vim.log.levels.INFO)
end

local function is_editor_win(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return false
  end
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].buftype == '' and not vim.api.nvim_buf_get_name(buf):match('^copilot%-agent://')
end

local function track_editor()
  local win = vim.api.nvim_get_current_win()
  if is_editor_win(win) then
    state.editor_win = win
  end
end

local function source()
  local win = state.editor_win
  if not is_editor_win(win) then
    track_editor()
    win = state.editor_win
  end
  if win and vim.api.nvim_win_is_valid(win) then
    return { winnr = win, bufnr = vim.api.nvim_win_get_buf(win) }
  end
  return {}
end

------------------------------------------------------------------------------
-- Setup
------------------------------------------------------------------------------

local root

---@param opts table?
function M.setup(opts)
  config.setup(opts)
  state.setup_done = true
  state.backend = nil
  state.store = nil
  require('coagent.ui.highlights').setup()

  local group = vim.api.nvim_create_augroup('coagent', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = group,
    callback = function()
      require('coagent.ui.highlights').setup()
    end,
  })
  vim.api.nvim_create_autocmd('WinEnter', { group = group, callback = track_editor })
  require('coagent.ui.notify').track_focus(group)
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      require('coagent.tools.process').kill_all()
      local c = state.controller
      if c then
        c.session:repair()
        pcall(c.save, c)
      end
    end,
  })

  -- saved tool outputs of old sessions
  vim.schedule(function()
    local c = config.options.context or {}
    if c.archive_outputs ~= false and (c.archive_days or 30) > 0 then
      pcall(require('coagent.agent.archive').prune, config.options, c.archive_days or 30)
    end
    -- copies of attached images
    local days = (config.options.images or {}).keep_days or 30
    if days > 0 then
      pcall(require('coagent.agent.images').prune, days)
    end
    -- converted documents (documents.cache)
    local docs = config.options.documents or {}
    if docs.enabled and (docs.cache or {}).enabled ~= false then
      pcall(require('coagent.agent.documents').prune, docs)
    end
  end)

  local toggle = config.options.keymaps.global.toggle
  if toggle then
    vim.keymap.set({ 'n', 'v' }, toggle, function()
      M.toggle()
    end, { desc = 'Coagent: toggle' })
  end
  local inline = config.options.keymaps.global.inline
  if inline then
    vim.keymap.set('x', inline, ':CoagentInline<CR>', { desc = 'Coagent: inline edit of the selection' })
    vim.keymap.set('n', inline, '<cmd>CoagentInline<CR>', { desc = 'Coagent: inline edit of the current line' })
  end

  -- Automatically unload any workspace-scoped L3 configuration overlay when
  -- switching to a different project directory (`:cd`, `:tcd`).
  -- Ignores window-local `:lcd` when a controller owns its workspace and never
  -- mutates `config.options` mid-flight while a task/loop/approval is active.
  local ov_grp = vim.api.nvim_create_augroup('coagent_config_overlay_ws', { clear = true })
  vim.api.nvim_create_autocmd('DirChanged', {
    group = ov_grp,
    callback = function()
      local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
      if not (ok_ov and Overlay.is_active()) then
        return
      end
      local scope = vim.v.event and vim.v.event.scope
      if scope == 'window' and state.controller and state.controller.ws and state.controller.ws.root then
        return
      end
      local ev_cwd = vim.v.event and type(vim.v.event.cwd) == 'string' and vim.v.event.cwd ~= '' and vim.v.event.cwd or nil
      local new_root = root(ev_cwd)
      local unloaded, prev, blocked_err = Overlay.ensure_workspace(new_root, state.controller)
      if unloaded and prev then
        if state.controller then
          state.controller:notice('info', string.format('Configuration overlay (%s) unloaded after switching workspace.', tostring(prev.display_path)))
        end
        if state.view then
          state.view:refresh_bar()
        end
      elseif blocked_err and state.controller then
        local ov = Overlay.get()
        state.controller:notice(
          'warn',
          string.format('Workspace directory changed while busy; configuration overlay (%s) remains active until the current run finishes.', tostring(ov and ov.display_path or '?'))
        )
      end
    end,
  })
end

local function ensure_setup()
  if not state.setup_done then
    M.setup({})
  end
end

------------------------------------------------------------------------------
-- Construction
------------------------------------------------------------------------------

function M.backend()
  ensure_setup()
  if not state.backend then
    local b = config.options.backend
    if type(b) == 'table' then
      state.backend = b
    else
      local Backend = require('coagent.backend.copilotchat')
      local ok, err = Backend.available()
      local default_rt = config.options.runtime and config.options.runtime.default or 'native'
      if not ok and default_rt ~= 'native' then
        -- Allow booting & orchestrating 100% without CopilotChat installed/authenticated
        state.backend = {
          unavailable_native = true,
          default_model = function()
            return default_rt
          end,
          models = function()
            return {}
          end,
          cancel = function() end,
          ask = function()
            return nil, 'GitHub CopilotChat is unavailable (' .. tostring(err) .. '). Active runtime is `' .. tostring(default_rt) .. '`.'
          end,
        }
      else
        if not ok then
          notify(err, vim.log.levels.ERROR)
        end
        state.backend = Backend.new({ hide_ui = config.options.hide_copilotchat_ui })
      end
    end
  end
  return state.backend
end

function M.store()
  ensure_setup()
  if not state.store then
    state.store = require('coagent.agent.session').store(config.options.session.dir)
  end
  return state.store
end

root = function(dir)
  local Workspace = require('coagent.tools.workspace')
  return config.options.root and (vim.uv.fs_realpath(vim.fs.normalize(config.options.root)) or config.options.root) or Workspace.detect_root(dir or vim.fn.getcwd())
end

local function active_root()
  if state.controller and state.controller.ws and state.controller.ws.root then
    return state.controller.ws.root
  end
  return root()
end

local function build(session, opts)
  opts = opts or {}
  local target_root = session and session.root or root()
  -- Enforce workspace boundary BEFORE constructing the new Controller so
  -- config-initialized components (builtin skills, permissions, ledger) never
  -- see a previous workspace's L3 overlay. If unloading the existing overlay
  -- fails (e.g. active task/graph/loop or corrupted/unreadable L2 settings),
  -- abort the workspace switch cleanly and keep the original state intact.
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  local unloaded_prev = nil
  if ok_ov and Overlay.is_active() and target_root then
    local unloaded, prev, uerr = Overlay.ensure_workspace(target_root, state.controller, { session_switch = true })
    if uerr then
      return nil, 'cannot switch workspace because configuration overlay could not be unloaded: ' .. tostring(uerr)
    end
    if unloaded and prev then
      unloaded_prev = prev
    end
  end
  local registry = require('coagent.tools').new()
  for _, t in ipairs(state.extra_tools) do
    registry:register(t)
  end
  local c = require('coagent.agent').build({
    config = config.options,
    backend = M.backend(),
    root = target_root,
    session = session,
    carry = opts.carry,
    store = M.store(),
    registry = registry,
  })
  c.source = source()
  if unloaded_prev then
    c:notice('info', string.format('Configuration overlay (%s) unloaded after switching workspace.', tostring(unloaded_prev.display_path)))
  end
  return c, nil
end

--- Compact the conversation now (see Controller:compact).
---@param opts {summary:boolean?}?
function M.compact(opts)
  local ok, err = M.controller():compact(opts)
  if not ok then
    notify(err, vim.log.levels.WARN)
  end
  return ok
end

--- Fetch Copilot usage/quota in the background (CopilotChat's info call).
---@param cb fun(usage:table?, err:string?)?
function M.refresh_usage(cb)
  local backend = M.backend()
  if not backend.usage then
    return cb and cb(nil, 'backend has no usage information')
  end
  require('plenary.async').run(function()
    local ok, usage, err = pcall(backend.usage, backend)
    vim.schedule(function()
      if not ok then
        usage, err = nil, tostring(usage)
      end
      if usage then
        state.usage = usage
        if state.view then
          state.view.usage = usage
          state.view:refresh_bar()
        end
      end
      if cb then
        cb(usage, err)
      end
    end)
  end)
end

local function set_controller(c)
  if not c then
    return nil, 'no controller'
  end
  local old = state.controller
  local ok_ov, Overlay = pcall(require, 'coagent.agent.config_overlay')
  if ok_ov and Overlay.is_active() and c.ws and c.ws.root then
    local unloaded, prev, uerr = Overlay.ensure_workspace(c.ws.root, old or c, { session_switch = true })
    if uerr then
      if old and old ~= c then
        old:notice('error', 'Cannot switch workspace: ' .. tostring(uerr))
      end
      if c ~= old then
        pcall(c.dispose, c)
      end
      return nil, uerr
    end
    if unloaded and prev then
      c:notice('info', string.format('Configuration overlay (%s) unloaded after switching workspace.', tostring(prev.display_path)))
    end
  end
  state.controller = c
  if state.unnotify then
    state.unnotify()
  end
  state.unnotify = require('coagent.ui.notify').attach(c, function()
    return config.options.notify
  end)
  if config.options.usage.refresh_after_task then
    c.events:on('done', function()
      if not c.runtime_id or c:runtime_id() == 'native' then
        M.refresh_usage()
      end
    end)
  end
  if old and old ~= c then
    old:dispose()
  end
  if state.view then
    state.view:attach(c)
  end
  return c, nil
end

--- Return the currently active controller without lazily constructing one.
---@return Coagent.Controller?
function M.active_controller()
  return state.controller
end

--- Current controller (created on demand for the current workspace).
---@return Coagent.Controller?
function M.controller()
  ensure_setup()
  if not state.controller then
    local built, berr = build()
    if not built then
      notify(berr or 'could not initialize controller', vim.log.levels.ERROR)
      return nil, berr
    end
    local sc, serr = set_controller(built)
    if not sc then
      notify(serr or 'could not attach controller', vim.log.levels.ERROR)
      return nil, serr
    end
  end
  return state.controller
end

--- Remember lines `range` = {line1, line2} of the current buffer as the
--- selection for the next submit.
---@param range integer[]?
local function capture_selection(range)
  if not range then
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  local l1, l2 = range[1], range[2]
  local name = vim.api.nvim_buf_get_name(buf)
  state.selection = {
    bufnr = buf,
    path = name ~= '' and vim.fn.fnamemodify(name, ':~:.') or nil,
    start_line = l1,
    end_line = l2,
    filetype = vim.bo[buf].filetype,
    text = table.concat(vim.api.nvim_buf_get_lines(buf, l1 - 1, l2, false), '\n'),
  }
end

local actions = {}

--- Current view (created on demand).
---@return Coagent.View
function M.view()
  ensure_setup()
  if not state.view then
    state.view = require('coagent.ui.view').new(config.options, actions)
    state.view.usage = state.usage
    state.view:attach(M.controller())
  end
  return state.view
end

------------------------------------------------------------------------------
-- Actions
------------------------------------------------------------------------------

--- Returns false to keep the text in the input; slash commands may also
--- return `{history = false}` to stay out of the input history.
function actions.submit(text)
  local slash = require('coagent.ui.slash')
  local orig = text
  local p = slash.parse(text)
  if p.kind == 'text' then
    p = slash.parse_template_after_refs(text) or p
  end
  if p.kind == 'command' then
    return slash.run(p)
  end
  text = p.text
  local c = M.controller()
  c.source = source()
  local sel = state.selection
  state.selection = nil
  local ok, err = c:submit(text, { source = c.source, selection = sel, input = orig })
  if not ok then
    notify(err, vim.log.levels.WARN)
  end
  return ok
end

--- Run a prompt template (/explain, :CoagentPrompt Name ...). Its text is
--- prepended to `text`; #selection (when started from visual mode) or
--- #buffer is attached unless `text` names a source. Unknown names are
--- reported and nothing is sent.
---@param name string
---@param text string?
---@return boolean ok
function M.run_template(name, text)
  local Templates = require('coagent.agent.templates')
  local tpl = Templates.get(name)
  local c = M.controller()
  if not tpl then
    c:notice('error', 'Unknown prompt template "' .. tostring(name) .. '" (not sent to the model). /help lists templates.')
    return false
  end
  c.source = source()
  local sel = state.selection
  state.selection = nil
  local prompt = Templates.expand(tpl, text, { selection = sel ~= nil })
  local input = '/' .. tpl.key .. ((text and vim.trim(text) ~= '') and (' ' .. vim.trim(text)) or '')
  local ok, err = c:submit(prompt, { source = c.source, selection = sel, readonly = tpl.mode == 'readonly', template = '/' .. tpl.key, input = input })
  if not ok then
    notify(err, vim.log.levels.WARN)
  end
  return ok
end

--- `:CoagentPrompt Name [text]` (range = selection).
---@param args string
---@param opts {range:integer[]?}?
function M.prompt(args, opts)
  local name, rest = vim.trim(args or ''):match('^/?(%S+)%s*(.*)$')
  if not name then
    local list = require('coagent.agent.templates').list()
    vim.ui.select(list, {
      prompt = 'Prompt template',
      format_item = function(t)
        return string.format('%-12s %s', t.key, t.description)
      end,
    }, function(t)
      if t then
        M.prompt(t.key, opts)
      end
    end)
    return
  end
  track_editor()
  capture_selection(opts and opts.range)
  M.view():open({ focus = nil })
  return M.run_template(name, rest)
end

--- <C-c>: with queued follow-ups, first take them back into the input;
--- otherwise stop the agent.
function actions.stop()
  if M.clear_queue({ restore = true }) > 0 then
    return
  end
  M.stop()
end

function actions.approve(action, ask_reason)
  local c = M.controller()
  local p = c:pending()
  if not p then
    if c:director_pending() and not c:busy() then
      return M.director((action == 'approve' or action == 'approve_always') and 'approve' or 'discard')
    end
    if c:plan_phase() == 'ready' and not c:busy() then
      -- approve / deny keys act on the plan waiting for approval
      return M.plan((action == 'approve' or action == 'approve_always') and 'approve' or 'discard')
    end
    notify('nothing is waiting for approval')
    return
  end
  local rule = action == 'approve_always' and p.item.decision and p.item.decision.rule
  if rule then
    -- "always": this exact command for the session, or a prefix rule for the project
    local words = table.concat(rule, ' ')
    local choices = {
      'Commands starting with `' .. words .. '` (saved for this project; /rules removes it)',
      'Only this exact command (this session)',
    }
    vim.ui.select(choices, { prompt = 'Always allow' }, function(_, idx)
      if idx and c:pending() and c:pending().item.id == p.item.id then
        c:approve(p.item.id, { action = 'approve_always', rule = idx == 1 })
      end
    end)
    return
  end
  if ask_reason and state.view and state.view:visible() then
    -- the reason is written in the input (several lines are fine)
    state.view:ask_deny_reason(p.item.id, action)
  elseif ask_reason then
    vim.ui.input({ prompt = 'Reason for the agent (optional): ' }, function(reason)
      if reason == nil then
        return -- <Esc> aborts the denial
      end
      c:approve(p.item.id, { action = action, reason = reason })
    end)
  else
    c:approve(p.item.id, { action = action })
  end
end

--- Revise the plan waiting for approval: asks for the feedback (empty =
--- focus the input to type it there).
function actions.plan_revise()
  local c = M.controller()
  if c:director_pending() and not c:busy() then
    return M.director('edit')
  end
  if c:plan_phase() ~= 'ready' or c:busy() then
    notify('no plan is waiting for approval')
    return
  end
  vim.ui.input({ prompt = 'Revise the plan (feedback): ' }, function(text)
    if text == nil then
      return
    end
    if vim.trim(text) == '' then
      M.view():focus_input()
      return
    end
    local ok, err = c:plan_revise(text, { input = text })
    if not ok then
      notify(err, vim.log.levels.WARN)
    end
  end)
end

------------------------------------------------------------------------------
-- Public API
------------------------------------------------------------------------------

--- Refresh usage when the panel opens, but only once it has been fetched
--- before (never start a GitHub login just because the panel opened).
local function refresh_usage_if_known()
  if state.usage and config.options.usage.show_in_bar then
    M.refresh_usage()
  end
end

function M.open(opts)
  M.view():open(vim.tbl_extend('force', { focus = 'input' }, opts or {}))
  refresh_usage_if_known()
end

function M.close()
  if state.view then
    state.view:close()
  end
end

function M.toggle()
  track_editor()
  M.view():toggle({ focus = 'input' })
  if M.view():visible() then
    refresh_usage_if_known()
  end
end

--- Send a task. `opts.range` = {line1, line2} captures a selection from the current buffer.
---@param prompt string?
---@param opts {range:integer[]?}?
function M.ask(prompt, opts)
  opts = opts or {}
  track_editor()
  capture_selection(opts.range)
  local view = M.view()
  if prompt and vim.trim(prompt) ~= '' then
    local p = require('coagent.ui.slash').parse(vim.trim(prompt))
    if p.kind == 'command' then
      -- `:Coagent /explain ...`: templates pick #selection themselves
      local cmd = require('coagent.ui.slash').get(p.name)
      if not (cmd and cmd.template) then
        state.selection = nil
      end
      view:open({ focus = nil })
      return actions.submit(vim.trim(prompt))
    end
    if state.selection and not prompt:find('#selection', 1, true) then
      prompt = prompt .. ' #selection'
    end
    view:open({ focus = nil })
    actions.submit(prompt)
  else
    view:open({ focus = 'input' })
    if state.selection then
      view.input:append('#selection ')
    end
  end
end

--- Inline edit of lines `range` (default: the current line) of the current
--- buffer: one request, previewed in place (accept / reject / follow-up).
--- Without an instruction it is asked for with vim.ui.input.
---@param instruction string?
---@param opts {range:integer[]?, buf:integer?}?
---@return Coagent.InlineJob? job, string? err
function M.inline(instruction, opts)
  opts = opts or {}
  ensure_setup()
  local buf = opts.buf or vim.api.nvim_get_current_buf()
  local range = opts.range
  if not range then
    local l = vim.api.nvim_win_get_cursor(0)[1]
    range = { l, l }
  end
  local function start(text)
    local job, err = require('coagent.ui.inline').start(M.controller(), buf, range[1], range[2], text, config.options.inline)
    if not job and err and err ~= 'inline: cancelled' then
      notify(err, vim.log.levels.WARN)
    end
    return job, err
  end
  if instruction and vim.trim(instruction) ~= '' then
    return start(instruction)
  end
  vim.ui.input({ prompt = string.format('Coagent inline (lines %d-%d): ', range[1], range[2]) }, function(text)
    if text and vim.trim(text) ~= '' then
      start(text)
    end
  end)
end

function M.stop()
  local looped = state.controller and state.controller.loop and state.controller.loop:stop('/stop')
  if state.controller and state.controller:stop() then
    return true
  end
  return looped or false
end

------------------------------------------------------------------------------
-- Settings (/config, /update-config)
------------------------------------------------------------------------------

M.CONFIG_USAGE = '/config [load <path> | unload | reload | status | get <path> | set <path> <value> | unset <path> | edit | path]'

local function open_settings_file(c)
  local Settings = require('coagent.agent.settings')
  local Overlay = require('coagent.agent.config_overlay')
  local ok_idle, ierr = Overlay.check_idle(c)
  if not ok_idle then
    c:notice('warn', '/config edit: ' .. tostring(ierr))
    return false
  end
  local path = Settings.path(config.options)
  if not path then
    c:notice('warn', 'settings_file = false: there is no settings file.')
    return false
  end
  local st, stat_err, stat_code = vim.uv.fs_stat(path)
  if not st then
    local is_enoent = (stat_code == 'ENOENT')
      or (type(stat_err) == 'string' and stat_err:match('^ENOENT') ~= nil)
    if not is_enoent then
      c:notice(
        'error',
        string.format(
          '/config edit: could not stat %s: %s (existing settings not modified)',
          vim.fn.fnamemodify(path, ':~'),
          tostring(stat_err or stat_code or 'unknown error')
        )
      )
      return false
    end
    local ok_w, werr = Settings.write(config.options, {})
    if not ok_w then
      c:notice('error', '/config edit: ' .. tostring(werr))
      return false
    end
  elseif st.type ~= 'file' then
    c:notice('error', '/config edit: settings path is not a regular file: ' .. vim.fn.fnamemodify(path, ':~'))
    return false
  end
  vim.cmd('botright split ' .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].swapfile = false
  if not vim.b[buf].coagent_settings then
    vim.b[buf].coagent_settings = true
    vim.api.nvim_create_autocmd('BufWritePre', {
      buffer = buf,
      callback = function()
        local Overlay = require('coagent.agent.config_overlay')
        local cur = state.controller or c
        if Overlay.is_active() then
          local ov = Overlay.get()
          local msg = string.format(
            'Cannot write persistent settings while configuration overlay (%s) is active. Run /config unload first.',
            tostring(ov and ov.display_path or '?')
          )
          cur:notice('warn', msg)
          error(msg, 0)
        end
        local ok_idle, ierr = Overlay.check_idle(cur)
        if not ok_idle then
          local msg = 'Cannot write persistent settings while busy: ' .. tostring(ierr)
          cur:notice('warn', msg)
          error(msg, 0)
        end
      end,
    })
    vim.api.nvim_create_autocmd('BufWritePost', {
      buffer = buf,
      callback = function()
        local Overlay = require('coagent.agent.config_overlay')
        local cur = state.controller or c
        if Overlay.is_active() then
          local ov = Overlay.get()
          cur:notice(
            'warn',
            string.format(
              'Settings reload blocked while configuration overlay (%s) is active; run /config unload first.',
              tostring(ov and ov.display_path or '?')
            )
          )
          return
        end
        local ok_idle, ierr = Overlay.check_idle(cur)
        if not ok_idle then
          cur:notice('warn', 'Settings reload deferred while busy: ' .. tostring(ierr))
          return
        end
        local raw = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
        local ok, data = pcall(vim.json.decode, raw)
        local empty_mt = getmetatable(vim.empty_dict())
        local is_obj = type(data) == 'table'
          and ((next(data) == nil and empty_mt ~= nil and getmetatable(data) == empty_mt)
            or (next(data) ~= nil and not (vim.islist or vim.tbl_islist)(data)))
        if not ok or not is_obj then
          cur:notice('error', 'Settings: ' .. vim.fn.fnamemodify(path, ':~') .. ' is not a JSON object; not applied.')
          return
        end
        pcall(vim.uv.fs_chmod, path, tonumber('600', 8))
        local _, rerr = config.reload({ ctrl = cur })
        if rerr then
          cur:notice('error', 'Settings reload failed: ' .. tostring(rerr))
          return
        end
        cur:notice('info', 'Settings reloaded from ' .. vim.fn.fnamemodify(path, ':~') .. ' (keymaps and the backend after a restart).')
      end,
    })
  end
  return true, buf
end

--- `/config ...` (see M.CONFIG_USAGE): show and change settings. Changes are
--- saved in config.settings_file and applied at once.
---@param arg string?
---@return boolean ok
function M.config_cmd(arg)
  local c = M.controller()
  local Settings = require('coagent.agent.settings')
  local Overlay = require('coagent.agent.config_overlay')
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S+)%s*(.-)$')
  local path = Settings.path(config.options)
  if verb == 'status' then
    c:notice('info', Overlay.format_status(c))
    return true
  elseif verb == 'load' then
    local ok, res = Overlay.load(rest, { workspace_root = c.ws and c.ws.root or active_root(), ctrl = c })
    if not ok then
      c:notice('error', '/config load: ' .. tostring(res))
      return false
    end
    local ov = res.overlay
    local lines = {
      string.format('Configuration overlay loaded: %s (sha256: %s...)', tostring(ov.display_path), tostring(ov.sha256):sub(1, 16)),
    }
    if #(res.changes or {}) > 0 then
      table.insert(lines, 'Applied changes:')
      vim.list_extend(lines, Settings.describe(res.changes))
    else
      table.insert(lines, 'No effective values changed (overlay matches current base configuration).')
    end
    table.insert(lines, 'Persistent settings have not been modified.')
    c:notice('info', table.concat(lines, '\n'))
    if state.view then
      state.view:refresh_bar()
    end
    return true, res
  elseif verb == 'reload' then
    local ok, res = Overlay.reload({ ctrl = c })
    if not ok then
      c:notice('error', '/config reload: ' .. tostring(res))
      return false
    end
    local ov = res.overlay
    local lines = {
      string.format('Configuration overlay reloaded: %s (sha256: %s...)', tostring(ov.display_path), tostring(ov.sha256):sub(1, 16)),
    }
    if #(res.changes or {}) > 0 then
      table.insert(lines, 'Updated values:')
      vim.list_extend(lines, Settings.describe(res.changes))
    else
      table.insert(lines, 'No effective values changed.')
    end
    c:notice('info', table.concat(lines, '\n'))
    if state.view then
      state.view:refresh_bar()
    end
    return true, res
  elseif verb == 'unload' then
    local ok, res = Overlay.unload({ ctrl = c })
    if not ok then
      c:notice('warn', '/config unload: ' .. tostring(res))
      return false
    end
    c:notice('info', string.format('Configuration overlay unloaded (%s). Restored base configuration (L0–L2); persistent settings were not modified.', tostring(res.unloaded and res.unloaded.display_path or '?')))
    if state.view then
      state.view:refresh_bar()
    end
    return true, res
  elseif arg == '' or verb == 'path' then
    local lines = { 'Settings file: ' .. (path and vim.fn.fnamemodify(path, ':~') or '(off: settings_file = false)') }
    local ov = Overlay.get()
    if ov and verb ~= 'path' then
      table.insert(lines, string.format('Configuration overlay: %s (active; sha256: %s...)', ov.display_path, tostring(ov.sha256):sub(1, 16)))
    end
    local flat = Settings.flatten(Settings.read(config.options))
    if verb ~= 'path' then
      if #flat == 0 then
        table.insert(lines, 'No settings changed here yet (your setup() opts apply).')
      else
        table.insert(lines, 'Changed here (on top of setup() opts):')
        for _, l in ipairs(flat) do
          table.insert(lines, '  ' .. l)
        end
      end
      table.insert(lines, 'Usage: ' .. M.CONFIG_USAGE .. '; /update-config <what to change, in plain words>.')
    end
    c:notice('info', table.concat(lines, '\n'))
    return true
  elseif verb == 'get' then
    local parts, err = Settings.split(rest)
    if not parts then
      c:notice('error', '/config get: ' .. err)
      return false
    end
    local v = Settings.get(config.options, parts)
    c:notice('info', rest .. ' = ' .. (type(v) == 'table' and vim.inspect(v) or Settings.show(v)))
    return true, v
  elseif verb == 'set' or verb == 'unset' then
    if Overlay.is_active() then
      local ov = Overlay.get()
      c:notice('warn', string.format('/config %s: a configuration overlay (%s) is active. Run /config unload first before modifying persistent settings.', verb, tostring(ov and ov.display_path or '?')))
      return false
    end
    local key, value = rest:match('^(%S+)%s*(.-)$')
    if not key or (verb == 'set' and value == '') then
      c:notice('error', '/config ' .. verb .. ': ' .. (verb == 'set' and '/config set <path> <value>' or '/config unset <path>'))
      return false
    end
    local ch, err = Settings.change(key, verb == 'set' and Settings.parse_value(value) or nil)
    if not ch then
      c:notice('error', '/config ' .. verb .. ': ' .. err)
      return false
    end
    local ok, cerr = Settings.commit({ ch })
    if not ok then
      c:notice('error', '/config ' .. verb .. ': ' .. tostring(cerr))
      return false
    end
    Overlay.sync_controller(c)
    c:notice('info', 'Setting saved:\n' .. table.concat(Settings.describe({ ch }), '\n'))
    if state.view then
      state.view:refresh_bar()
    end
    return true
  elseif verb == 'edit' then
    if Overlay.is_active() then
      local ov = Overlay.get()
      c:notice('warn', string.format('/config edit: a configuration overlay (%s) is active. Run /config unload first before editing persistent settings.', tostring(ov and ov.display_path or '?')))
      return false
    end
    return open_settings_file(c)
  end
  c:notice('error', '/config: unknown argument "' .. arg .. '". Usage: ' .. M.CONFIG_USAGE)
  return false
end

--- `/update-config <request>`: ONE request turns the request (plain words)
--- into setting changes; you see them and apply or cancel.
---@param request string?
---@param cb fun(applied:boolean)? (tests)
---@return boolean started
function M.update_config(request, cb)
  local c = M.controller()
  local Overlay = require('coagent.agent.config_overlay')
  if Overlay.is_active() then
    local ov = Overlay.get()
    c:notice('warn', string.format('/update-config: a configuration overlay (%s) is active. Run /config unload first before modifying persistent settings.', tostring(ov and ov.display_path or '?')))
    if cb then cb(false) end
    return false
  end
  request = vim.trim(request or '')
  if request == '' then
    c:notice('error', '/update-config <what to change, in plain words> (e.g. /update-config 1タスクのトークン上限を30万にして)')
    return false
  end
  local Settings = require('coagent.agent.settings')
  local gen_before = Overlay.generation()
  c:notice('info', 'Settings: asking the model for the change (1 request)...')
  Settings.propose(c, request, function(changes, info)
    local function done(applied)
      if cb then
        cb(applied)
      end
    end
    if Overlay.is_active() or Overlay.generation() ~= gen_before then
      c:notice('warn', '/update-config: configuration overlay changed while proposal was pending; proposal cancelled. Run /config unload and retry.')
      return done(false)
    end
    if not changes then
      if info.question then
        c:notice('warn', 'Settings: ' .. info.question)
      else
        c:notice('error', '/update-config: ' .. tostring(info.err))
      end
      return done(false)
    end
    local lines = {}
    if info.explanation then
      table.insert(lines, info.explanation)
    end
    for _, r in ipairs(info.rejected or {}) do
      table.insert(lines, '  (dropped: ' .. r .. ')')
    end
    if #changes == 0 then
      table.insert(lines, 'No setting to change.')
      c:notice('warn', 'Settings: ' .. table.concat(lines, '\n'))
      return done(false)
    end
    table.insert(lines, 'Proposed change' .. (#changes > 1 and 's' or '') .. ' (saved in ' .. vim.fn.fnamemodify(Settings.path(config.options) or '?', ':~') .. '):')
    vim.list_extend(lines, Settings.describe(changes))
    c:notice('info', table.concat(lines, '\n'))
    local choices = { 'Apply', 'Cancel' }
    vim.ui.select(choices, { prompt = 'Apply these setting changes?' }, function(choice)
      if choice ~= 'Apply' then
        c:notice('info', 'Settings unchanged.')
        return done(false)
      end
      if Overlay.is_active() or Overlay.generation() ~= gen_before then
        c:notice('warn', '/update-config: configuration overlay changed before Apply; persistent settings were not modified.')
        return done(false)
      end
      local ok_idle, ierr = Overlay.check_idle(state.controller or c)
      if not ok_idle then
        c:notice('warn', '/update-config: cannot apply persistent settings while busy: ' .. tostring(ierr))
        return done(false)
      end
      local ok, err = Settings.commit(changes)
      if not ok then
        c:notice('error', '/update-config: ' .. tostring(err))
        return done(false)
      end
      Overlay.sync_controller(state.controller or c)
      c:notice('info', 'Settings applied (/config shows them; /config unset <path> reverts one).')
      if state.view then
        state.view:refresh_bar()
      end
      done(true)
    end)
  end)
  return true
end

--- `/loop [interval] [xN] <prompt or /command> | stop | now` (no argument:
--- status). See coagent.agent.loop.
---@param arg string?
---@return boolean ok
function M.loop(arg)
  local c = M.controller()
  arg = vim.trim(arg or '')
  if arg == '' or arg == 'status' then
    c:notice('info', c.loop:status_text())
    return true
  elseif arg == 'stop' then
    if not c.loop:stop('/loop stop') then
      c:notice('info', 'No loop is running.')
    end
    return true
  elseif arg == 'now' then
    local ok, err = c.loop:now()
    if not ok then
      c:notice('warn', '/loop now: ' .. tostring(err))
    end
    return ok
  end
  local spec, err = require('coagent.agent.loop').parse(arg)
  if not spec then
    c:notice('error', '/loop: ' .. err)
    return false
  end
  local slash = require('coagent.ui.slash')
  local p = slash.parse(spec.prompt)
  if p.kind == 'command' then
    if p.name == 'loop' then
      c:notice('error', '/loop: a loop cannot start another loop')
      return false
    end
    if not slash.get(p.name) then
      c:notice('error', '/loop: unknown command /' .. p.name)
      return false
    end
    spec.run = function()
      slash.run(p)
    end
  end
  local ok, serr = c.loop:start(spec)
  if not ok then
    c:notice('error', '/loop: ' .. tostring(serr))
  end
  return ok
end

--- Drop the messages queued while the agent is busy.
---@param opts {restore:boolean?}? restore: put them back into the input
---@return integer count
function M.clear_queue(opts)
  local c = state.controller
  if not c then
    return 0
  end
  local n = #c:clear_queue(opts)
  if n > 0 then
    local key = config.options.keymaps.input.stop
    key = type(key) == 'string' and key or nil
    local restore = opts and opts.restore
    local what = restore and 'moved back to the input' or 'discarded'
    local hint = (restore and key) and (' ' .. key .. ' again stops the agent.') or ''
    c:notice('info', string.format('%d queued message%s %s.%s', n, n > 1 and 's' or '', what, hint))
  end
  return n
end

function M.pause()
  return state.controller and state.controller:pause()
end

function M.resume()
  local ok, err = M.controller():resume()
  if not ok then
    notify(err, vim.log.levels.WARN)
  end
end

function M.approve(action)
  actions.approve(action or 'approve')
end

function M.deny(reason, stop)
  local c = M.controller()
  local p = c:pending()
  if not p then
    if c:plan_phase() == 'ready' and not c:busy() then
      return M.plan('discard')
    end
    notify('nothing is waiting for approval')
    return
  end
  c:approve(p.item.id, { action = stop and 'deny_stop' or 'deny', reason = reason })
end

function M.review()
  return M.view():review()
end

--- `/plan [task|approve|discard]`, `:CoagentPlan [...]` (range = selection).
--- A task starts in the plan phase; no argument: the next message does.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.plan(arg, opts)
  opts = opts or {}
  arg = vim.trim(arg or '')
  local c = M.controller()
  if opts.open then
    track_editor()
    capture_selection(opts.range)
    M.view():open({ focus = arg == '' and 'input' or nil })
  end
  local ok, err
  if arg == 'approve' then
    ok, err = c:plan_approve()
  elseif arg == 'discard' then
    ok, err = c:plan_discard()
  elseif arg == '' then
    ok, err = c:plan('')
  else
    c.source = source()
    local sel = state.selection
    state.selection = nil
    local text = arg
    if sel and opts.range and not text:find('#selection', 1, true) then
      text = text .. ' #selection'
    end
    ok, err = c:plan(text, { source = c.source, selection = sel, input = '/plan ' .. arg })
  end
  if not ok then
    c:notice('warn', '/plan: ' .. tostring(err))
  end
  return ok
end

--- `/go <task>`: run a task without the plan phase (plan.default = true).
---@param arg string?
---@return boolean ok
function M.go(arg)
  arg = vim.trim(arg or '')
  local c = M.controller()
  if arg == '' then
    c:notice('error', '/go: give the task to run without a plan, e.g. /go fix the typo in README.md')
    return false
  end
  c.source = source()
  local sel = state.selection
  state.selection = nil
  local ok, err = c:submit(arg, { source = c.source, selection = sel, skip_plan = true, input = '/go ' .. arg })
  if not ok then
    c:notice('warn', '/go: ' .. tostring(err))
  end
  return ok
end

--- `/strong <task>`, `:CoagentStrong <task>` (range = selection): run one
--- task with the strong model (roles.strong_model, else the advisor model)
--- as the builder; the next task is back on the selected model.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.strong(arg, opts)
  opts = opts or {}
  arg = vim.trim(arg or '')
  local c = M.controller()
  if opts.open then
    track_editor()
    capture_selection(opts.range)
    M.view():open({ focus = arg == '' and 'input' or nil })
  end
  if arg == '' then
    c:notice('error', '/strong: give the task for the strong model, e.g. /strong find why val_loss diverges after epoch 3')
    return false
  end
  c.source = source()
  local sel = state.selection
  state.selection = nil
  local text = arg
  if sel and opts.range and not text:find('#selection', 1, true) then
    text = text .. ' #selection'
  end
  local ok, err = c:strong(text, { source = c.source, selection = sel, input = '/strong ' .. arg })
  if not ok then
    c:notice('warn', '/strong: ' .. tostring(err))
  end
  return ok
end

--- `/supervision [light|standard|strict|default]`: how closely the advisor
--- supervises the builder (this session). No argument: show / pick.
---@param arg string?
---@return boolean ok
function M.supervision(arg)
  local c = M.controller()
  local Roles = require('coagent.agent.roles')
  arg = vim.trim(arg or '')
  local function apply(level)
    local ok, err = c:set_supervision(level ~= 'default' and level or nil)
    if not ok then
      c:notice('error', '/supervision: ' .. tostring(err))
      return false
    end
    local r = c:roles()
    if not r.advisor then
      c:notice('info', string.format('Supervision: %s (applies once an advisor is on: /roles advisor or /roles full).', level))
    else
      c:notice('info', M._supervision_text(r))
    end
    return true
  end
  if arg ~= '' then
    return apply(arg)
  end
  vim.ui.select(vim.list_extend(vim.deepcopy(Roles.SUPERVISION), { 'default' }), {
    prompt = 'Supervision (current: ' .. tostring(c:roles().supervision or 'off: no advisor') .. ')',
    format_item = function(l)
      return string.format('%-9s %s', l, Roles.SUPERVISION_DESCRIPTION[l] or 'back to the config')
    end,
  }, function(l)
    if l then
      apply(l)
    end
  end)
  return true
end

--- One line describing the effective final check.
---@param c Coagent.Controller
---@return string
function M._finalcheck_text(c)
  local r = c:roles()
  local FinalCheck = require('coagent.agent.final_check')
  local Roles = require('coagent.agent.roles')
  local why = FinalCheck.problem(r, r.final_check, c)
  local author = r.lead_model or r.builder_model
  local adv = r.advisor and ' It replaces the advisor\'s final review; the other checkpoints stay.' or ''
  if why then
    return string.format('Final check: %s, NOT RUNNING: %s.', r.final_check, why)
  elseif r.final_check == 'gate' then
    local fix = (r.lead or not r.strong_model) and (author .. ' repairs the draft itself') or (r.strong_model .. ' takes over')
    return string.format('Final check: gate. %s checks the draft of %s (1 request, about 3-8k input tokens); when it fails, %s.', r.gate_model, author, fix) .. adv
  elseif r.final_check == 'critic' then
    local critic, critic_rt = FinalCheck.resolve_critic_model(c, r, 'critic', author)
    local rt_tag = (critic_rt and critic_rt ~= 'native') and (' (' .. critic_rt .. ')') or ''
    local own = (critic_rt == 'native' and critic == author) and ' (its own model, in a fresh context without its history)' or ''
    return string.format('Final check: critic. %s%s reviews the draft of %s%s (read-only, 1-5 requests of about 3-8k input tokens); the author revises once.', tostring(critic), rt_tag, author, own) .. adv
  elseif r.final_check == 'critic_loop' then
    local critic, critic_rt = FinalCheck.resolve_critic_model(c, r, 'critic_loop', author)
    local co = r.critic_opts or {}
    return string.format(
      'Final check: critic_loop. %s (%s) iteratively reviews up to %d rounds (independent_verification=%s, final_full_review=%s).',
      tostring(critic),
      tostring(critic_rt),
      tonumber(co.max_rounds) or 5,
      tostring(co.independent_verification ~= false),
      tostring(co.final_full_review ~= false)
    ) .. adv
  end
  return 'Final check: off. ' .. require('coagent.agent.roles').FINAL_CHECK_DESCRIPTION.off .. '.'
end

--- One line describing the effective autonomous supervisor state.
---@param c Coagent.Controller
---@return string
function M._supervisor_text(c)
  local r = c:roles()
  local Supervisor = require('coagent.agent.supervisor')
  local why = Supervisor.problem(r)
  if not r.supervisor then
    return 'Supervisor: off. /supervise on (or /supervise <task>) enables goal-driven supervision.'
  end
  if why then
    return string.format('Supervisor: on, NOT RUNNING: %s.', why)
  end
  local opts = r.supervisor_opts or {}
  local caps = {}
  table.insert(caps, string.format('up to %d continuation rounds', tonumber(opts.max_rounds) or 5))
  if opts.allow_judge_override ~= false then
    table.insert(caps, string.format('judge re-review (max %d overrides; never hard rules)', tonumber(opts.max_judge_overrides) or 3))
  end
  if opts.auto_resume ~= false then
    table.insert(caps, string.format('limit auto-resume (max %d extensions; never budgets or /stop)', tonumber(opts.max_extensions) or 5))
  end
  return string.format('Supervisor: on (%s). %s.', tostring(r.supervisor_model), table.concat(caps, '; '))
end

--- `/supervise [on|off|default|<task>]`: enable/disable autonomous goal
--- supervision for this session, or run one task supervised. No argument: pick.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.supervise(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local function apply(choice)
    local val = choice == 'on' and true or (choice == 'off' and false or nil)
    local ok, err = c:set_supervisor(val)
    if not ok then
      c:notice('error', '/supervise: ' .. tostring(err))
      return false
    end
    c:notice('info', M._supervisor_text(c))
    return true
  end
  local trimmed = vim.trim(arg or '')
  if trimmed == 'on' or trimmed == 'off' or trimmed == 'default' then
    return apply(trimmed)
  end
  if trimmed ~= '' then
    if opts.open then
      track_editor()
      capture_selection(opts.range)
      M.view():open()
    end
    c.source = source()
    local sel = state.selection
    state.selection = nil
    local text = trimmed
    if sel and opts.range and not text:find('#selection', 1, true) then
      text = text .. ' #selection'
    end
    local ok, err = c:submit(text, { supervisor = true, skip_plan = true, source = c.source, selection = sel, input = '/supervise ' .. trimmed })
    if not ok then
      c:notice('warn', '/supervise: ' .. tostring(err))
    end
    return ok
  end
  local cur = c:roles().supervisor and 'on' or 'off'
  vim.ui.select({ 'on', 'off', 'default' }, {
    prompt = 'Autonomous supervisor (current: ' .. cur .. ')',
    format_item = function(choice)
      local desc = ({
        on = 'supervise toward the overall goal, re-review judge blocks, guide limit auto-resumes',
        off = 'disable autonomous supervisor for this session',
        default = 'back to the config',
      })[choice]
      return string.format('%-8s %s', choice, desc)
    end,
  }, function(choice)
    if choice then
      apply(choice)
    end
  end)
  return true
end

--- One line describing the effective Prompt Director state.
---@param c Coagent.Controller
---@return string
function M._director_text(c)
  local r = c:roles()
  local pd = r.prompt_director or {}
  local PromptDirector = require('coagent.agent.prompt_director')
  local why = PromptDirector.problem(r)
  if not pd.enabled then
    return string.format(
      'Prompt Director: off (mode: %s, model: %s). /director on, /director review, or /director <task> enables it.',
      tostring(pd.mode or 'auto'),
      tostring(pd.model or '?')
    )
  end
  if why then
    return string.format('Prompt Director: on, NOT RUNNING: %s.', why)
  end
  return string.format(
    'Prompt Director: on (%s, mode: %s, effort: %s, max_tool_calls: %d, on_error: %s).',
    tostring(pd.model or '?'),
    tostring(pd.mode or 'auto'),
    tostring(pd.effort or 'off'),
    tonumber(pd.max_tool_calls) or 5,
    tostring(pd.on_error or 'passthrough')
  )
end

--- `/director [on|off|auto|review|default|approve|edit [text]|skip|discard|<task>]`:
--- control Prompt Director for this session, act on a pending review, or run
--- one task with Prompt Director enabled.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.director(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local trimmed = vim.trim(arg or '')
  if trimmed == 'on' or trimmed == 'off' or trimmed == 'default' then
    local ok, err = c:set_director(trimmed == 'default' and { reset = true } or { enabled = trimmed == 'on' })
    if not ok then
      c:notice('error', '/director: ' .. tostring(err))
      return false
    end
    c:notice('info', M._director_text(c))
    return true
  end
  if trimmed == 'auto' or trimmed == 'review' then
    local ok, err = c:set_director({ mode = trimmed })
    if not ok then
      c:notice('error', '/director: ' .. tostring(err))
      return false
    end
    c:notice('info', M._director_text(c))
    return true
  end
  if trimmed == 'approve' then
    local ok, err = c:director_approve()
    if not ok then
      c:notice('warn', '/director approve: ' .. tostring(err))
    end
    return ok
  end
  if trimmed == 'skip' then
    local ok, err = c:director_skip()
    if not ok then
      c:notice('warn', '/director skip: ' .. tostring(err))
    end
    return ok
  end
  if trimmed == 'discard' then
    local ok, err = c:director_discard()
    if not ok then
      c:notice('warn', '/director discard: ' .. tostring(err))
    end
    return ok
  end
  if trimmed == 'edit' or trimmed:match('^edit%s+') then
    local body = vim.trim(trimmed:gsub('^edit%s*', '', 1))
    local pending = c:director_pending()
    if not pending then
      c:notice('warn', '/director edit: no Prompt Director review is waiting')
      return false
    end
    if body ~= '' then
      local ok, err = c:director_edit(body)
      if not ok then
        c:notice('warn', '/director edit: ' .. tostring(err))
      end
      return ok
    end
    local TaskSpec = require('coagent.agent.task_spec')
    vim.ui.input({
      prompt = 'Edit Prompt Director guidance: ',
      default = TaskSpec.to_editable_text(pending.spec),
    }, function(text)
      if text == nil then
        return
      end
      local ok, err = c:director_edit(text)
      if not ok then
        notify(err, vim.log.levels.WARN)
      end
    end)
    return true
  end
  if trimmed ~= '' then
    if opts.open then
      track_editor()
      capture_selection(opts.range)
      M.view():open()
    end
    c.source = source()
    local sel = state.selection
    state.selection = nil
    local text = trimmed
    if sel and opts.range and not text:find('#selection', 1, true) then
      text = text .. ' #selection'
    end
    local ok, err = c:submit(text, { director = true, source = c.source, selection = sel, input = '/director ' .. trimmed })
    if not ok then
      c:notice('warn', '/director: ' .. tostring(err))
    end
    return ok
  end
  local pd = c:roles().prompt_director or {}
  local cur = (pd.enabled and 'on' or 'off') .. ', ' .. tostring(pd.mode or 'auto')
  local choices = c:director_pending() and { 'approve', 'edit', 'skip', 'discard', 'on', 'off', 'auto', 'review', 'default' }
    or { 'on', 'off', 'auto', 'review', 'default' }
  vim.ui.select(choices, {
    prompt = 'Prompt Director (current: ' .. cur .. ')',
    format_item = function(choice)
      local desc = ({
        approve = 'approve pending Prompt Director guidance and execute',
        edit = 'edit pending Prompt Director guidance before executing',
        skip = 'skip Prompt Director guidance and execute original prompt',
        discard = 'discard pending Prompt Director review',
        on = 'enable Prompt Director for this session',
        off = 'disable Prompt Director for this session',
        auto = 'inject generated Task Spec automatically before execution',
        review = 'pause for approve / edit / skip before execution',
        default = 'back to the config',
      })[choice]
      return string.format('%-8s %s', choice, desc or '')
    end,
  }, function(choice)
    if choice then
      M.director(choice)
    end
  end)
  return true
end

--- One line describing effective Research Mode state.
---@param c Coagent.Controller
---@return string
function M._research_text(c)
  local r = c:research()
  if not r.enabled then
    return string.format('Research Mode: off (granularity: %s). /research on enables research skills, Evidence Ledger, and scientific review.', tostring(r.granularity))
  end
  local lstat = c.research_loop and c.research_loop:active()
      and string.format('; loop active (%d/%d)', c.research_loop.iteration, c.research_loop.max_iterations)
    or ''
  return string.format(
    'Research Mode: on (granularity: %s, builtin_skills: %s, scientific_review: %s%s%s).',
    tostring(r.granularity),
    r.builtin_skills ~= false and 'on' or 'off',
    r.scientific_review ~= false and 'on' or 'off',
    r.multi_perspective_review and ', multi_review: on' or '',
    lstat
  )
end

--- `/research [on|off|default|status|next|mode <g>|rq <text>|plan [topic]|analyze [exp]|review [--multi] [target]|report [topic]|loop [start <goal>|stop|status]]`
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.research(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local Research = require('coagent.agent.research')
  local ResearchLedger = require('coagent.agent.research_ledger')
  local trimmed = vim.trim(arg or '')
  local sub, rest = trimmed:match('^(%S+)%s*(.-)$')
  sub = (sub or ''):lower()
  rest = vim.trim(rest or '')

  if sub == '' then
    local r = c:research()
    local cur = (r.enabled and ('on (' .. r.granularity .. ')') or 'off')
    vim.ui.select({ 'on', 'off', 'status', 'next', 'mode advisory', 'mode planning', 'mode execution', 'mode iterative', 'default' }, {
      prompt = 'Research Mode (current: ' .. cur .. ')',
    }, function(choice)
      if choice then
        M.research(choice)
      end
    end)
    return true
  end

  if sub == 'on' or sub == 'off' or sub == 'default' then
    local ok, err = c:set_research(sub == 'default' and { reset = true } or { enabled = sub == 'on' })
    if not ok then
      c:notice('error', '/research: ' .. tostring(err))
      return false
    end
    c:notice('info', M._research_text(c))
    return true
  end

  if sub == 'mode' then
    if rest == '' then
      c:notice('info', 'Research granularity: ' .. tostring(c:research().granularity) .. ' (' .. table.concat(Research.GRANULARITIES, ' | ') .. ')')
      return true
    end
    local ok, err = c:set_research({ enabled = true, granularity = rest:lower() })
    if not ok then
      c:notice('error', '/research mode: ' .. tostring(err))
      return false
    end
    c:notice('info', M._research_text(c))
    return true
  end

  if sub == 'status' or sub == 'next' then
    c:notice('info', M._research_text(c) .. '\n' .. ResearchLedger.status_report(c.ledger, c.experiments, { only_next = sub == 'next' }))
    return true
  end

  if sub == 'audit' then
    local res = ResearchLedger.full_audit_report(c.ledger, c.experiments)
    local report = res.text
    if rest:find('%-%-normalize', 1, false) then
      local norm = ResearchLedger.normalize_knowledge(c.ledger)
      report = report .. string.format('\n\nNormalized duplicate claims: %d superseded across %d canonical group(s) (all CLM-*/EV-* IDs preserved).', norm.superseded_count or 0, norm.canonical_count or 0)
    end
    c:notice('info', report)
    return true, res
  end

  if sub == 'normalize' then
    local dry = rest:find('%-%-dry%-run', 1, false) ~= nil
    local res = ResearchLedger.normalize_knowledge(c.ledger, { dry_run = dry })
    if (res.superseded_count or 0) == 0 then
      c:notice('info', 'Research Ledger knowledge normalization: no duplicate claims detected.')
    else
      local lines = {
        string.format('Research Ledger knowledge normalization (%s): %d duplicate claim(s) linked under %d canonical entry/entries (all CLM-*/EV-* IDs preserved):', dry and 'dry-run' or 'applied', res.superseded_count, res.canonical_count),
      }
      for _, grp in ipairs(res.normalized or {}) do
        table.insert(lines, string.format('  - %s -> canonical %s', table.concat(grp.superseded or {}, ', '), tostring(grp.canonical)))
      end
      c:notice('info', table.concat(lines, '\n'))
    end
    return true, res
  end

  if sub == 'init' or sub == 'refresh' then
    local ResearchInit = require('coagent.agent.research_init')
    local words = vim.split(rest, '%s+', { trimempty = true })
    local first = words[1] and words[1]:lower() or ''
    if sub == 'init' and first == 'status' then
      c:notice('info', ResearchInit.status_report(c))
      return true
    elseif sub == 'init' and first == 'discard' then
      if not c.pending_research_init then
        c:notice('info', 'No pending /research init proposal to discard.')
      else
        c.pending_research_init = nil
        c:notice('info', 'Discarded pending /research init proposal.')
      end
      return true
    elseif sub == 'init' and first == 'apply' then
      if not c.pending_research_init then
        c:notice('warn', 'No pending /research init proposal. Run `/research init` first.')
        return false
      end
      local plan = c.pending_research_init
      c.pending_research_init = nil
      local res = ResearchInit.apply(c, plan)
      if not res.ok then
        c:notice(res.drifted and 'warn' or 'error', '/research init apply: ' .. tostring(res.err))
        return false
      end
      c:notice('info', res.report_markdown)
      return true
    end

    local dry_run, local_only, direct_apply, target_path = false, false, false, nil
    local i = 1
    while i <= #words do
      local w = words[i]
      if w == '--dry-run' then
        dry_run = true
      elseif w == '--local' then
        local_only = true
      elseif w == '--apply' then
        direct_apply = true
      elseif w == '--path' and words[i + 1] then
        target_path = words[i + 1]
        i = i + 1
      elseif not vim.startswith(w, '--') and not target_path then
        target_path = w
      end
      i = i + 1
    end

    local cfg = ResearchInit.resolve_config(c.config)
    local should_apply = (not dry_run) and (direct_apply or cfg.auto_apply == true)
    local run_opts = {
      refresh = sub == 'refresh',
      local_only = local_only,
      dry_run = dry_run,
      path = target_path,
    }

    local function finish_plan(plan)
      if not plan then
        return
      end
      if plan.up_to_date then
        c.pending_research_init = nil
        c:notice('info', plan.report_markdown)
        return
      end
      if dry_run then
        -- Cache the dry-run proposal in memory (0 disk writes!) so `/research init apply`
        -- or a subsequent `/research init --apply` can reuse it with 0 extra LLM calls.
        c.pending_research_init = plan
        c:notice('info', plan.report_markdown)
        return
      end
      if should_apply then
        c.pending_research_init = nil
        local res = ResearchInit.apply(c, plan)
        c:notice(res.ok and 'info' or (res.drifted and 'warn' or 'error'), res.ok and res.report_markdown or ('/research ' .. sub .. ': ' .. tostring(res.err)))
      else
        c.pending_research_init = plan
        c:notice('info', plan.report_markdown)
      end
    end

    -- Reuse an undrifted cached proposal (e.g. from `--dry-run`) with 0 additional LLM calls
    if c.pending_research_init and ResearchInit.can_reuse_plan(c, c.pending_research_init, run_opts) then
      finish_plan(c.pending_research_init)
      return true
    end

    if local_only or cfg.use_llm == false then
      finish_plan(ResearchInit.plan(c, run_opts))
      return true
    end

    c:notice('info', string.format('Research %s: scanning repository sources...', sub))
    require('coagent.core.async').run(function()
      local ok, plan_or_err = xpcall(function()
        return ResearchInit.plan(c, run_opts)
      end, debug.traceback)
      vim.schedule(function()
        if not ok then
          c:notice('error', '/research ' .. sub .. ': ' .. tostring(plan_or_err))
          return
        end
        finish_plan(plan_or_err)
      end)
    end)
    return true
  end

  if sub == 'rq' then
    if rest == '' then
      local rqs = ResearchLedger.list(c.ledger, 'rq')
      if #rqs == 0 then
        c:notice('info', 'No Research Questions recorded yet. Set one with /research rq <question>.')
      else
        local lines = { 'Research Questions:' }
        for _, it in ipairs(rqs) do
          table.insert(lines, string.format('  %s [%s]: %s', it.id, it.fields.status or 'active', it.fields.question or it.title))
        end
        c:notice('info', table.concat(lines, '\n'))
      end
      return true
    end
    if not c:research().enabled then
      c:set_research({ enabled = true })
    end
    local res, err = ResearchLedger.upsert(c.ledger, 'rq', { title = util.ellipsize(rest, 80), fields = { question = rest, status = 'active' } })
    if not res then
      c:notice('error', '/research rq: ' .. tostring(err))
      return false
    end
    c:notice('info', string.format('Recorded %s in research.md: %s', res.id, rest))
    return true
  end

  if sub == 'loop' then
    local lsub, lrest = rest:match('^(%S+)%s*(.-)$')
    lsub = (lsub or ''):lower()
    lrest = vim.trim(lrest or '')
    if lsub == '' or lsub == 'status' then
      local st = c.research_loop and c.research_loop:status() or { active = false }
      if st.active then
        c:notice('info', string.format('Research loop: active (cycle %d/%d, no_insight %d/%d) — %s', st.iteration, st.max_iterations, st.no_insight_streak, st.max_no_insight, tostring(st.goal or '')))
      else
        c:notice('info', 'Research loop: idle.' .. (st.stop_reason and (' Last stop: ' .. st.stop_reason) or ' Start with /research loop start <goal>.'))
      end
      return true
    elseif lsub == 'stop' then
      if c.research_loop and c.research_loop:stop('stopped by user') then
        return true
      end
      c:notice('info', 'Research loop is not running.')
      return true
    elseif lsub == 'start' then
      local cur_r = c:research()
      if not cur_r.enabled or cur_r.granularity ~= 'iterative' then
        c:set_research({ enabled = true, granularity = 'iterative' })
      end
      local ok, err = c.research_loop:start({ goal = lrest })
      if not ok then
        c:notice('warn', '/research loop: ' .. tostring(err))
      end
      return ok
    end
    -- Shorthand: `/research loop <goal>` starts the loop
    local cur_r = c:research()
    if not cur_r.enabled or cur_r.granularity ~= 'iterative' then
      c:set_research({ enabled = true, granularity = 'iterative' })
    end
    local ok, err = c.research_loop:start({ goal = rest })
    if not ok then
      c:notice('warn', '/research loop: ' .. tostring(err))
    end
    return ok
  end

  if opts.open then
    track_editor()
    capture_selection(opts.range)
    M.view():open()
  end
  if not c:research().enabled then
    c:set_research({ enabled = true })
  end

  if sub == 'plan' then
    local ok, err = c:submit(Research.plan_prompt(c, rest), {
      plan = true,
      skip_director = true,
      source = source(),
      input = '/research ' .. trimmed,
    })
    if not ok then
      c:notice('warn', '/research plan: ' .. tostring(err))
    end
    return ok
  elseif sub == 'analyze' then
    local ok, err = c:submit(Research.analyze_prompt(c, rest), {
      readonly = true,
      skip_plan = true,
      skip_director = true,
      source = source(),
      input = '/research ' .. trimmed,
    })
    if not ok then
      c:notice('warn', '/research analyze: ' .. tostring(err))
    end
    return ok
  elseif sub == 'review' then
    local multi = false
    if rest:match('^%-%-multi%f[%s%z]') then
      multi = true
      rest = vim.trim(rest:gsub('^%-%-multi%s*', '', 1))
    end
    local ok, err = c:submit(Research.review_prompt(c, rest), {
      readonly = true,
      skip_plan = true,
      skip_director = true,
      multi_perspective_review = multi or nil,
      source = source(),
      input = '/research ' .. trimmed,
    })
    if not ok then
      c:notice('warn', '/research review: ' .. tostring(err))
    end
    return ok
  elseif sub == 'report' then
    local ok, err = c:submit(Research.report_prompt(c, rest), {
      skip_plan = true,
      skip_director = true,
      source = source(),
      input = '/research ' .. trimmed,
    })
    if not ok then
      c:notice('warn', '/research report: ' .. tostring(err))
    end
    return ok
  end

  c:notice('error', '/research: unknown subcommand "' .. sub .. '" (on | off | default | init | refresh | audit | normalize | mode | rq | plan | analyze | review | status | next | report | loop)')
  return false
end

--- `/finalcheck [name|default] [task]`: how a result is checked before a task
--- finishes. With a task: for that task only. No argument: show / pick.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean ok
function M.finalcheck(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local Roles = require('coagent.agent.roles')
  local FinalCheck = require('coagent.agent.final_check')
  local function apply(name)
    local target = name ~= 'default' and name or nil
    local ok, err = c:set_final_check(target)
    if not ok then
      if target == 'critic' and not FinalCheck.resolve_critic_model(c, c:roles(), 'critic') then
        c:notice('info', 'Critic has no model yet — pick a critic model (or select the current model for a fresh-context review).')
        M.select_model('critic', {
          allow_current_shortcut = true,
          on_select = function()
            local ok2, err2 = c:set_final_check('critic')
            if not ok2 then
              c:notice('error', '/finalcheck: ' .. tostring(err2))
              return
            end
            c:notice('info', M._finalcheck_text(c))
          end,
        })
        return true
      end
      c:notice('error', '/finalcheck: ' .. tostring(err))
      return false
    end
    c:notice('info', M._finalcheck_text(c))
    return true
  end
  local name, task = vim.trim(arg or ''):match('^(%S+)%s*(.-)$')
  if name == 'status' and task == '' then
    local st = c.session and c.session.review_state
    if type(st) ~= 'table' then
      c:notice('info', M._finalcheck_text(c) .. '\nNo review loop state recorded in this session.')
    else
      local ReviewLedger = require('coagent.agent.review_ledger')
      c:notice('info', M._finalcheck_text(c) .. '\n' .. ReviewLedger.format_for_prompt(st, { only_active = false, max_bytes = 3000 }) .. (st.stop_reason and ('\nStop reason: ' .. st.stop_reason) or ''))
    end
    return true
  end
  if name == 'resume' and task == '' then
    local ok, err = c:resume_review_loop()
    if not ok then
      c:notice('warn', '/finalcheck resume: ' .. tostring(err))
    end
    return ok
  end
  if name and task ~= '' then
    if not vim.tbl_contains(Roles.FINAL_CHECKS, name) then
      c:notice('error', '/finalcheck: unknown final check: ' .. name .. ' (' .. table.concat(Roles.FINAL_CHECKS, ' | ') .. ')')
      return false
    end
    local function submit_task()
      if opts.open then
        track_editor()
        capture_selection(opts.range)
        M.view():open()
      end
      c.source = source()
      local sel = state.selection
      state.selection = nil
      local text = task
      if sel and opts.range and not text:find('#selection', 1, true) then
        text = text .. ' #selection'
      end
      -- like /go: the check belongs to this task, so it runs without a plan phase
      local ok, err = c:submit(text, { final_check = name, skip_plan = true, source = c.source, selection = sel, input = '/finalcheck ' .. arg })
      if not ok then
        c:notice('warn', '/finalcheck: ' .. tostring(err))
      end
      return ok
    end
    if name == 'critic' and not FinalCheck.resolve_critic_model(c, c:roles(), 'critic') then
      c:notice('info', 'Critic has no model yet — pick a critic model (or select the current model for a fresh-context review).')
      M.select_model('critic', {
        allow_current_shortcut = true,
        on_select = function()
          submit_task()
        end,
      })
      return true
    end
    return submit_task()
  end
  if name then
    return apply(name)
  end
  vim.ui.select(vim.list_extend(vim.deepcopy(Roles.FINAL_CHECKS), { 'default' }), {
    prompt = 'Final check (current: ' .. c:roles().final_check .. ')',
    format_item = function(l)
      return string.format('%-8s %s', l, Roles.FINAL_CHECK_DESCRIPTION[l] or 'back to the config')
    end,
  }, function(l)
    if l then
      apply(l)
    end
  end)
  return true
end

--- :CoagentUsage: advisor requests / tokens and checkpoint results (task,
--- session). Empty without an advisor.
---@param c Coagent.Controller?
---@return string[]
function M._advisor_lines(c)
  if not c then
    return {}
  end
  local r = c:roles()
  local function roles_of(acc)
    return acc and acc.roles and acc.roles.advisor or nil
  end
  local task, sess = roles_of(c.task and c.task.usage), roles_of(c.session.usage_totals)
  if not r.advisor and not sess then
    return {}
  end
  local Usage = require('coagent.agent.usage')
  local lines = { '' }
  if r.advisor then
    table.insert(lines, string.format('  Advisor supervision  %s (advisor %s, tools %s)', r.supervision, r.advisor_model, r.advisor_opts.tools))
  else
    table.insert(lines, '  Advisor (off now)')
  end
  local function row(label, acc, sup)
    local text = string.format('    %-10s %d requests, %s tokens', label, acc and acc.requests or 0, Usage.k(acc and acc.tokens or 0))
    if sup and sup.lgtm + sup.points + sup.block > 0 then
      text = text .. string.format('; checkpoints %d LGTM, %d with points, %d BLOCK', sup.lgtm, sup.points, sup.block)
    end
    table.insert(lines, text)
  end
  if task or (c.task and c.task.sup and #c.task.sup.list > 0) then
    row(c:busy() and 'this task' or 'last task', task, c.task and c.task.sup)
  end
  row('session', sess, c.sup_totals)
  table.insert(lines, '    advisor tokens count toward the task, session and monthly budgets')
  return lines
end

--- One line describing the effective supervision.
---@param r CopilotAgent.Roles
---@return string
function M._supervision_text(r)
  if not r.advisor then
    return 'Supervision: off (no advisor; /roles advisor or /roles full)'
  end
  local on = {}
  for _, k in ipairs(require('coagent.agent.roles').CHECKPOINTS) do
    if r.checkpoints[k] then
      table.insert(on, k)
    end
  end
  return string.format('Supervision: %s, advisor %s (tools: %s). Checkpoints: %s.', r.supervision, r.advisor_model, r.advisor_opts.tools, #on > 0 and table.concat(on, ', ') or 'none')
end

------------------------------------------------------------------------------
-- Skills
------------------------------------------------------------------------------

--- Text of /skills: every discovered skill with its source and state, and
--- the SKILL.md files that were skipped.
---@param skills Coagent.Skills
---@return string
function M._skills_text(skills)
  local all = skills:all()
  local lines = {}
  if skills.config.enabled == false then
    return 'Skills are disabled (skills.enabled = false).'
  end
  if #all == 0 then
    table.insert(lines, 'No skills found. Put skill folders (each with a SKILL.md) in '
      .. table.concat(skills.config.paths or {}, ', ')
      .. (skills.config.repo ~= false and ', or in .github/skills/, .claude/skills/, .agents/skills/ of the repository.' or '.'))
  else
    table.insert(lines, string.format('Skills (%d): /skills disable <name> hides one for this session; /skill <name> [task] uses one.', #all))
    for _, s in ipairs(all) do
      table.insert(lines, string.format('  %s %-24s %-4s %s%s', s.enabled and '[x]' or '[ ]', s.name, s.trusted and 'user' or 'repo',
        vim.fn.fnamemodify(s.path, ':~:.'), s.trusted and '' or '  (untrusted)'))
      table.insert(lines, '      ' .. util.ellipsize((s.description:gsub('%s+', ' ')), 110))
      if #(s.unknown_tools or {}) > 0 then
        table.insert(lines, '      allowed-tools not understood (ignored): ' .. table.concat(s.unknown_tools, ', '))
      end
    end
  end
  for _, p in ipairs(skills.problems) do
    table.insert(lines, '  skipped ' .. vim.fn.fnamemodify(p.path, ':~:.') .. ': ' .. p.error)
  end
  return table.concat(lines, '\n')
end

--- `/review [session|uncommitted|staged|base <branch>|commit <sha>] [focus] [-- paths]`:
--- a code review of a diff in one request; `/review fix [n ...]` hands the
--- last review's findings to the agent. Without arguments while a file
--- change waits for approval: review that change hunk by hunk.
---@param arg string?
---@return boolean?
function M.code_review(arg)
  local c = M.controller()
  arg = vim.trim(arg or '')
  local p = c:pending()
  if arg == '' and p and p.item.kind == 'write' then
    return M.review()
  end
  local R = require('coagent.agent.review')
  local fix = arg:match('^fix%f[%s%z]%s*(.-)$')
  if fix then
    local review = c.last_review
    if not review then
      c:notice('error', '/review fix: no review yet in this session (/review first)')
      return false
    end
    local pick = {}
    for n in fix:gmatch('%d+') do
      table.insert(pick, tonumber(n))
    end
    local prompt, err = R.fix_prompt(review, pick)
    if not prompt then
      c:notice('error', '/review fix: ' .. err)
      return false
    end
    local ok, serr = c:submit(prompt, { input = '/review fix' .. (fix ~= '' and (' ' .. fix) or ''), skip_plan = true, skip_director = true })
    if not ok then
      c:notice('error', '/review fix: ' .. tostring(serr))
    end
    return ok
  end
  local spec, perr = R.parse(arg)
  if not spec then
    c:notice('error', perr)
    return false
  end
  R.run(c, spec, function(review, err)
    if not review then
      c:notice('error', '/review: ' .. tostring(err))
      return
    end
    c.last_review = review
    R.to_quickfix(c, review)
    local n = #review.findings
    local head = string.format('Review of %s (%s): %s%s', review.label, review.model,
      n == 0 and 'no findings' or (n .. ' finding' .. (n == 1 and '' or 's')),
      review.verdict and (' · verdict: ' .. review.verdict .. (review.confidence and string.format(' (%.1f)', review.confidence) or '')) or '')
    local lines = { head }
    if review.explanation then
      table.insert(lines, review.explanation)
    end
    if n > 0 then
      table.insert(lines, '')
      table.insert(lines, R.format(review.findings, { numbered = true }))
      table.insert(lines, '')
      table.insert(lines, 'In the quickfix list (:copen, :cnext). /review fix hands them all to the agent, /review fix 1 3 only those; '
        .. 'the agent checks each one before fixing it.')
    end
    c:notice(n > 0 and review.verdict == 'incorrect' and 'warn' or 'info', table.concat(lines, '\n'))
    if n > 0 and (c.config.review or {}).open_quickfix then
      pcall(vim.cmd, 'botright copen')
    end
  end)
  return true
end

--- `/rules [add <words...> | remove <n>]`: command prefix rules of this
--- project (and the config's commands.allow_prefixes).
---@param arg string?
---@return boolean?
function M.rules(arg)
  local c = M.controller()
  local rules = c.permissions.rules
  if not rules then
    c:notice('warn', 'Prefix rules are not available.')
    return false
  end
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S+)%s*(.-)$')
  if verb == 'add' then
    local words = {}
    for w in rest:gmatch('%S+') do
      table.insert(words, w)
    end
    local ok, err = rules:add(words)
    if not ok then
      c:notice('error', '/rules add: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Rule saved for this project: commands starting with `' .. table.concat(words, ' ') .. '` run without asking.')
    return true
  elseif verb == 'remove' or verb == 'rm' then
    local n = tonumber(rest)
    local all = rules:all()
    local r = n and all[n]
    if not r then
      c:notice('error', '/rules remove: give the number of a rule (/rules lists them)')
      return false
    end
    if r.source ~= 'saved' then
      c:notice('error', '/rules remove: rule ' .. n .. ' comes from commands.allow_prefixes in your config; change it there')
      return false
    end
    local ok, err = rules:remove(r.prefix)
    if not ok then
      c:notice('error', '/rules remove: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Rule removed: `' .. table.concat(r.prefix, ' ') .. '`.')
    return true
  elseif arg ~= '' then
    c:notice('error', '/rules: unknown argument "' .. arg .. '" (add <words...> | remove <n>)')
    return false
  end
  local all = rules:all()
  local lines = {}
  if not rules:enabled() then
    table.insert(lines, 'Prefix rules are off (commands.prefix_rules = false).')
  end
  if #all == 0 then
    table.insert(lines, 'No prefix rules for this project. Press "always" on a command waiting for approval to save one, or /rules add <words...>.')
  else
    table.insert(lines, 'Commands starting with these run without asking (dangerous patterns, deletes, network transfer, installs, '
      .. 'outside or protected paths still ask):')
    for i, r in ipairs(all) do
      table.insert(lines, string.format('  %d. %s  (%s)', i, table.concat(r.prefix, ' '), r.source == 'config' and 'config: commands.allow_prefixes' or ('saved ' .. (r.added or ''))))
    end
    table.insert(lines, '/rules remove <n> removes a saved rule.')
  end
  c:notice('info', table.concat(lines, '\n'))
end

--- `/learn [sessions] [focus]`: distill durable lessons from the conversation
--- and review/apply them to AGENTS.override.md / AGENTS.md, SKILL.md, ledger,
--- or /rules / judge.instructions / auto.deletable_globs.
---@param arg string?
---@return boolean?
function M.learn(arg)
  local c = M.controller()
  if c:busy() then
    c:notice('warn', '/learn: wait for the running task to finish first.')
    return false
  end
  arg = vim.trim(tostring(arg or ''))
  local include_sessions = false
  local focus = arg
  local first, rest = arg:match('^(%S+)%s*(.-)$')
  if first == 'sessions' or first == '--sessions' then
    include_sessions = true
    focus = rest
  end
  local chat, earlier = M._capture_transcripts(c)
  local sessions_text = (include_sessions or not chat or vim.trim(chat) == '') and earlier or nil
  local Learn = require('coagent.agent.learn')
  local LearnUI = require('coagent.ui.learn')
  local SkillExtract = require('coagent.agent.skill_extract')
  Learn.extract(c, { chat = chat, sessions = sessions_text, focus = focus, include_sessions = include_sessions }, function(lessons, err, reply, meta)
    if not lessons then
      if err == 'cancelled' then
        return
      end
      if reply then
        SkillExtract.show_reply(reply)
        err = tostring(err) .. ' -- the reply is open in a new tab'
      end
      c:notice('error', '/learn: ' .. tostring(err))
      return
    end
    if #lessons == 0 then
      c:notice('info', '/learn: no durable lessons found to save yet.')
      return
    end
    if c:busy() then
      c:notice('info', string.format('/learn: distilled %d lesson%s while another task is running; run /learn again when idle.', #lessons, #lessons == 1 and '' or 's'))
      return
    end
    LearnUI.open(c, lessons, { friction = meta and meta.friction or nil })
  end)
  return true
end

--- `/skills [enable|disable <name>|reload]`. Without arguments: list them
--- and pick one to enable/disable for this session. Changes apply from the
--- next task (the skills list in the system prompt is fixed per task).
---@param arg string?
---@return boolean?
function M.skills(arg)
  local c = M.controller()
  local skills = c.skills
  if not skills then
    c:notice('warn', 'Skills are not available.')
    return false
  end
  arg = vim.trim(arg or '')
  local verb, name = arg:match('^(%S+)%s*(.-)$')
  if verb == 'extract' then
    local target, hint = name:match('^(%S+)%s*(.-)$')
    if target ~= 'user' and target ~= 'repo' then
      target, hint = 'user', name
    end
    local chat, earlier = M._capture_transcripts(c)
    local X = require('coagent.agent.skill_extract')
    X.extract(c, { chat = chat, sessions = earlier, hint = hint, target = target }, function(drafts, err, reply)
      if not drafts then
        if reply then
          X.show_reply(reply)
          err = tostring(err) .. ' -- the reply is open in a new tab'
        end
        c:notice('error', '/skills extract: ' .. tostring(err))
        return
      end
      if #drafts == 0 then
        c:notice('info', 'Skills: no recurring procedure found that is worth a skill yet.')
        return
      end
      X.open(c, drafts)
      local lines = { string.format('Skill drafts (%d), opened unsaved in a new tab. :w saves one (the folder is created), :q! drops it:', #drafts) }
      for _, d in ipairs(drafts) do
        table.insert(lines, string.format('  %s %s -> %s%s', d.update and 'UPDATE' or 'new', d.name, vim.fn.fnamemodify(d.path, ':~'), d.why and ('\n      ' .. d.why) or ''))
      end
      c:notice('info', table.concat(lines, '\n'))
    end)
    return true
  elseif verb == 'reload' then
    skills:refresh()
    c:notice('info', M._skills_text(skills))
    return
  elseif verb == 'enable' or verb == 'disable' then
    if name == '' then
      c:notice('error', '/skills ' .. verb .. ': give a skill name')
      return false
    end
    local ok, err = skills:set_enabled(name, verb == 'enable')
    if not ok then
      c:notice('error', '/skills: ' .. err)
      return false
    end
    c:save(true)
    c:notice('info', string.format('Skill %s %sd for this session (from the next task).', name, verb))
    return
  elseif arg ~= '' then
    c:notice('error', '/skills: unknown argument "' .. arg .. '" (enable <name> | disable <name> | reload | extract [user|repo] [focus])')
    return false
  end
  c:notice('info', M._skills_text(skills))
  local all = skills:all()
  if #all == 0 then
    return
  end
  vim.ui.select(all, {
    prompt = 'Enable / disable a skill for this session',
    format_item = function(s)
      return string.format('%s %s  [%s]  %s', s.enabled and '[x]' or '[ ]', s.name, s.trusted and 'user' or 'repo', vim.fn.fnamemodify(s.path, ':~:.'))
    end,
  }, function(s)
    if s then
      M.skills((s.enabled and 'disable ' or 'enable ') .. s.name)
    end
  end)
end

--- `/skill <name> [task]`: run a task with a skill loaded up front.
---@param arg string?
---@return boolean ok
function M.use_skill(arg)
  local c = M.controller()
  local name, task = vim.trim(arg or ''):match('^(%S+)%s*(.-)$')
  if not name then
    local names = c.skills and c.skills:names() or {}
    c:notice('error', '/skill: give a skill name' .. (#names > 0 and (' (' .. table.concat(names, ', ') .. ')') or ' (no skills found; see /skills)'))
    return false
  end
  c.source = source()
  local sel = state.selection
  state.selection = nil
  local text = task ~= '' and task or string.format('Use the "%s" skill.', name)
  local ok, err = c:submit(text, { source = c.source, selection = sel, skill = name, input = '/skill ' .. vim.trim(arg) })
  if not ok then
    c:notice('warn', '/skill: ' .. tostring(err))
  end
  return ok
end

------------------------------------------------------------------------------
-- Experiment log (/exp)
------------------------------------------------------------------------------

M.EXP_USAGE = '/exp [show <id> | diff <a> [b] | note <id> <text> | compare [ids] | manifest <id> | reproduce <id> [--confirm] | archive [keep_n] | run <command> | watch [id] | unwatch [id]]'

--- Put text into the + register (the unnamed one too, when no clipboard).
---@param text string
---@return boolean clipboard
local function to_clipboard(text)
  local ok = pcall(vim.fn.setreg, '+', text)
  if not ok or vim.fn.getreg('+') ~= text then
    vim.fn.setreg('"', text)
    return false
  end
  return true
end

--- `/exp run <command>`: run a command in the background and record it as an
--- experiment. The normal approval rules of start_process apply (deny /
--- allow / ask; asking uses vim.ui.select).
---@param c Coagent.Controller
---@param command string
---@return boolean
local function exp_run(c, command)
  local tool = c.registry:get('start_process')
  local args = { command = command, wait_ms = 1000 }
  local probe = { ws = c.ws, config = c.config, processes = c.processes, terminal = function()
    return c:attached_terminal()
  end }
  local prepared, err = tool.prepare(args, probe)
  if not prepared then
    c:notice('error', '/exp run: ' .. tostring(err))
    return false
  end
  local decision = c.permissions:decide(tool, args, prepared)
  if decision.action == 'deny' then
    c:notice('error', '/exp run: denied by policy: ' .. tostring(decision.reason))
    return false
  end
  local function go(sandboxed)
    local item = c:_add({
      type = 'tool',
      tool = 'start_process',
      kind = 'exec',
      title = 'exp run: ' .. command,
      status = 'running',
      preview = { command = prepared.command, cwd = prepared.cwd_rel, terminal = prepared.terminal and prepared.terminal.label or nil },
      meta = {},
    })
    local ctx = c:_tool_ctx(item, c.gen)
    ctx.sandbox = sandboxed
    ctx.experiment = { source = 'user', force = true }
    require('coagent.core.async').run(function()
      local ok, res = pcall(tool.run, args, ctx, prepared)
      require('coagent.core.async').main()
      if not ok then
        res = { ok = false, output = 'Error: ' .. tostring(res) }
      end
      item.status = res.ok and 'done' or 'failed'
      item.summary = res.summary
      item.output = util.redact(res.output or '')
      item.meta = vim.tbl_extend('force', item.meta or {}, res.meta or {})
      if item.meta.bg_id then
        local p = c.processes:get(item.meta.bg_id)
        item.meta.bg_running = p ~= nil and p.status == 'running'
      end
      c:_update(item)
    end)
  end
  if decision.action == 'allow' then
    go(decision.sandbox)
    return true
  end
  local choices = { 'Run' }
  if decision.rule then
    table.insert(choices, 'Run, and always allow commands starting with `' .. table.concat(decision.rule, ' ') .. '` (this project)')
  end
  if decision.can_always then
    table.insert(choices, 'Run, and always allow this command')
  end
  table.insert(choices, 'Cancel')
  local why = tostring(decision.reason) .. (#(decision.warnings or {}) > 0 and ('; ' .. table.concat(decision.warnings, '; ')) or '')
  vim.ui.select(choices, { prompt = string.format('Run experiment `%s`? (%s)', command, why) }, function(choice)
    if choice == 'Run' then
      go(decision.sandbox)
    elseif choice and choice:match('^Run, and always allow commands starting') then
      local ok, err = c.permissions.rules:add(decision.rule)
      if not ok then
        c:notice('warn', 'The rule was not saved: ' .. tostring(err))
        c.permissions:grant(decision.grant_key)
      end
      go(decision.sandbox)
    elseif choice and choice:match('^Run, and always') then
      c.permissions:grant(decision.grant_key)
      go(decision.sandbox)
    else
      c:notice('info', '/exp run: cancelled.')
    end
  end)
  return true
end

--- Running background processes of experiment runs matching `ref`: an
--- experiment id ("3", "#3"), a process id ("bg2"), or "" (all).
---@param c Coagent.Controller
---@param ref string
---@param pred fun(p:Coagent.BgProcess):boolean
---@return Coagent.BgProcess[]
local function exp_processes(c, ref, pred)
  ref = vim.trim(ref or '')
  local id = tonumber(ref:match('^[#e]?(%d+)$') or '')
  local out = {}
  for _, p in ipairs(c.processes:list()) do
    if p.status == 'running' and pred(p) and (ref == '' or p.id == ref or (id and p.exp_id == id)) then
      table.insert(out, p)
    end
  end
  return out
end

--- `/exp watch [id]`: hand a running `/exp run` process to the agent, which
--- monitors it like its own runs (checkpoints, stop with a reason). A task.
---@param c Coagent.Controller
---@param ref string
---@return boolean
local function exp_watch(c, ref)
  local Monitor = require('coagent.agent.monitor')
  if not Monitor.enabled(c.config) then
    c:notice('warn', '/exp watch: monitoring is off (experiments.monitor.enabled = false).')
    return false
  end
  local list = exp_processes(c, ref, function(p)
    return p.exp_id ~= nil
  end)
  if #list == 0 then
    c:notice('error', '/exp watch: no running experiment run' .. (vim.trim(ref) ~= '' and (' matches "' .. vim.trim(ref) .. '"') or '') .. ' (start one with /exp run <command>).')
    return false
  elseif #list > 1 then
    c:notice('error', '/exp watch: several runs are going (' .. table.concat(vim.tbl_map(function(p)
      return '#' .. p.exp_id .. ' ' .. p.id
    end, list), ', ') .. '); give an id.')
    return false
  end
  local p = list[1]
  if c:busy() or c:state() == 'PAUSED' then
    c:notice('warn', '/exp watch: the agent is working on a task; let it finish (or end it) first. Stopping the agent would also stop background runs.')
    return false
  end
  p.watched, p.released = true, nil
  c.processes:ensure_series(p, c.config)
  local text = string.format('Monitor the training run experiment #%d (background process %s), which the user started with /exp run: `%s`. '
    .. 'Call wait_process with id "%s" and decide at every checkpoint whether it continues or stops, following the rules for '
    .. 'experiment runs (stop_process with a reason when it should stop). Do not start other runs or change files. '
    .. 'When it exits or you stop it, report the result in a few lines.', p.exp_id, p.id, util.ellipsize(p.command, 300), p.id)
  local ok, err = c:submit(text, { source = c.source, skip_plan = true, skip_director = true, input = '/exp watch ' .. vim.trim(ref) })
  if not ok then
    p.watched = nil
    c:notice('warn', '/exp watch: ' .. tostring(err))
    return false
  end
  c:notice('info', string.format('Experiment #%d (%s) is now monitored by the agent; /exp unwatch ends that without stopping the run.', p.exp_id, p.id))
  return true
end

--- `/exp unwatch [id]`: end the agent's monitoring of runs (a waiting
--- wait_process returns; the agent may no longer wait for or stop them). The
--- processes keep running.
---@param c Coagent.Controller
---@param ref string
---@return boolean
local function exp_unwatch(c, ref)
  local list = exp_processes(c, ref, function(p)
    return not p.released and (p.watched or p.series ~= nil)
  end)
  if #list == 0 then
    c:notice('warn', '/exp unwatch: no monitored run' .. (vim.trim(ref) ~= '' and (' matches "' .. vim.trim(ref) .. '"') or '') .. '.')
    return false
  end
  for _, p in ipairs(list) do
    p.watched, p.released = nil, true
  end
  c:notice('info', 'Monitoring ended (the run' .. (#list > 1 and 's keep' or ' keeps') .. ' going): ' .. table.concat(vim.tbl_map(function(p)
    return (p.exp_id and ('#' .. p.exp_id .. ' ') or '') .. p.id
  end, list), ', '))
  return true
end

--- `/exp ...`: the experiment log of this project (local file, no model request).
---@param arg string?
---@return boolean? ok, any result buffer number or comparison text
function M.exp(arg)
  local c = M.controller()
  local log = c.experiments
  if not log or not log:enabled() then
    c:notice('warn', 'The experiment log is disabled (experiments.enabled = false).')
    return false
  end
  local Exp = require('coagent.agent.experiments')
  local ui = require('coagent.ui.experiments')
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S+)%s*(.-)$')
  local handlers = {}
  local function missing(id)
    c:notice('error', '/exp: unknown experiment ' .. tostring(id))
    return false
  end
  function handlers.show(id)
    local e = log:get(id)
    if not e then
      return missing(id)
    end
    return true, ui.open('experiment-' .. e.id, Exp.show_text(log, e), { ft = 'markdown' })
  end
  function handlers.diff(a, b)
    local ea = log:get(a)
    if not ea then
      return missing(a)
    end
    local eb
    if b then
      eb = log:get(b)
      if not eb then
        return missing(b)
      end
    else
      -- the run before `a`
      for _, e in ipairs(log:list()) do
        if e.id < ea.id then
          eb = e
        end
      end
      if not eb then
        c:notice('warn', '/exp diff: #' .. ea.id .. ' is the first run; give two ids')
        return false
      end
      ea, eb = eb, ea
    end
    return true, ui.open('experiment-diff', Exp.diff_text(log, ea, eb), { ft = 'diff' })
  end
  function handlers.compare(ids)
    local text, err = Exp.compare_markdown(log, ids)
    if not text then
      c:notice('warn', '/exp compare: ' .. tostring(err))
      return false
    end
    local clip = to_clipboard(text)
    local n = select(2, text:gsub('\n', '\n'))
    c:notice('info', string.format('Experiment comparison (%d lines of Markdown) copied to the %s register.', n, clip and '+' or 'unnamed'))
    return true, text
  end

  if arg == '' then
    return true, ui.table(log, handlers)
  elseif verb == 'show' then
    return handlers.show(rest)
  elseif verb == 'diff' then
    local a, b = rest:match('^(%S+)%s*(%S*)$')
    if not a then
      c:notice('error', '/exp diff <a> [b]')
      return false
    end
    return handlers.diff(a, b ~= '' and b or nil)
  elseif verb == 'note' then
    local id, text = rest:match('^(%S+)%s+(.+)$')
    if not id then
      c:notice('error', '/exp note <id> <text>')
      return false
    end
    local ok, err = log:note(id, text)
    if not ok then
      c:notice('error', '/exp note: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Note added to experiment #' .. log:get(id).id .. '.')
    return true
  elseif verb == 'compare' then
    local ids = {}
    for w in rest:gmatch('%S+') do
      table.insert(ids, w)
    end
    return handlers.compare(ids)
  elseif verb == 'run' then
    if rest == '' then
      c:notice('error', '/exp run <command>')
      return false
    end
    return exp_run(c, rest)
  elseif verb == 'watch' then
    return exp_watch(c, rest)
  elseif verb == 'unwatch' then
    return exp_unwatch(c, rest)
  elseif verb == 'manifest' then
    if rest == '' then
      c:notice('error', '/exp manifest <id>')
      return false
    end
    local lines, err = Exp.manifest_text(log, rest)
    if not lines then
      c:notice('error', '/exp manifest: ' .. tostring(err))
      return false
    end
    return true, ui.open('experiment-manifest-' .. tostring(rest):gsub('[^%w%-_]', ''), lines, { ft = 'markdown' })
  elseif verb == 'archive' then
    local keep_n = tonumber(rest)
    local res = log:archive({ keep_n = keep_n })
    c:notice('info', string.format('Archived %d older experiment(s) (%d active kept). Archive: %s (IDs preserved; `/exp show <id>` still works).', res.archived_count, res.kept_count, res.archive_path))
    return true, res
  elseif verb == 'reproduce' then
    local id_tok, flag = rest:match('^(%S+)%s*(.-)$')
    if not id_tok then
      c:notice('error', '/exp reproduce <id> [--confirm]')
      return false
    end
    local plan = log:reproduce_plan(id_tok)
    if not plan.ok then
      c:notice('warn', '/exp reproduce: ' .. tostring(plan.err or ('unavailable: ' .. table.concat(plan.missing or {}, ', '))))
      return false
    end
    if flag ~= '--confirm' then
      local ext_warn = #(plan.unsafe_external_paths or {}) > 0
          and ('\nWARNING: command references external/live paths (' .. table.concat(plan.unsafe_external_paths, ', ') .. ') and will be blocked unless rewritten.')
        or ''
      c:notice(
        'info',
        string.format(
          'Reproduction check for EXP-#%d: status=`%s`%s\nCommand: `%s`\nIsolation: `%s` — %s%s\nRe-run `/exp reproduce %d --confirm` to approve and execute.',
          plan.entry.id,
          tostring(plan.status),
          #(plan.missing or {}) > 0 and (' · missing: ' .. table.concat(plan.missing, ', ')) or '',
          tostring(plan.command),
          tostring(plan.isolation_level or 'workspace_only'),
          tostring(plan.isolation_limitation or ''),
          ext_warn,
          plan.entry.id
        )
      )
      return true, plan
    end
    -- Respect existing permission policy & budgets (never bypass!)
    if c.permissions and c.permissions.mode == 'readonly' then
      c:notice('error', '/exp reproduce: refused in readonly mode (switch to supervised/auto/judge mode to execute).')
      return false
    end
    if c.permissions and c.registry then
      local tool = c.registry:get('start_process')
      if tool and tool.prepare then
        local prep, perr = tool.prepare({ command = plan.command }, { ws = c.ws, config = c.config, processes = c.processes })
        if not prep then
          c:notice('error', '/exp reproduce: command rejected: ' .. tostring(perr))
          return false
        end
        local dec = c.permissions:decide(tool, { command = plan.command }, prep)
        if dec and dec.action == 'deny' then
          c:notice('error', '/exp reproduce: denied by permission policy: ' .. tostring(dec.reason))
          return false
        end
      end
    end
    if c.monthly and c.monthly.exceeded and c.monthly:exceeded() then
      c:notice('warn', '/exp reproduce: monthly budget limit reached; adjust /budget before running reproduction.')
      return false
    end
    c:notice('info', string.format('Running isolated reproduction of EXP-#%d...', plan.entry.id))
    require('coagent.core.async').run(function()
      local res = log:reproduce(plan.entry.id, { approved = true })
      vim.schedule(function()
        if not res.ok then
          c:notice('warn', string.format('Reproduction of EXP-#%d failed: %s', plan.entry.id, tostring(res.err or ('exit=' .. tostring(res.record and res.record.exit_code)))))
        else
          c:notice(
            'info',
            string.format(
              'Reproduction of EXP-#%d complete: code_reproduced=%s · result_reproduced=%s · status=`%s`',
              plan.entry.id,
              tostring(res.code_reproduced),
              tostring(res.result_reproduced),
              tostring(res.status)
            )
          )
        end
      end)
    end)
    return true
  end
  c:notice('error', '/exp: unknown argument "' .. arg .. '". Usage: ' .. M.EXP_USAGE)
  return false
end

------------------------------------------------------------------------------
-- Project ledger (/ledger)
------------------------------------------------------------------------------

M.LEDGER_USAGE = '/ledger [init [--audit [path]] | audit [--local|--deep] [--exclude <dirs>] [path] | exclude [add|rm|clear] [dirs...] | search <query> | consolidate [list|show <CON-NNN>|--freeze|--verify|--accept|--reject|<CON-NNN>|path] | check [--exclude <dirs>] [path] | refresh[!] | capture [chat|sessions|code|docs|all] [paths] | note <text> | decision <title> [-- reason [-- alternatives]] | finding <title> [-- evidence] | update | review | undo | log [decisions|findings|subtasks] | open <file> | bundle | info]'
M.LEDGER_ARGS = { 'init', 'audit', 'exclude', 'search', 'consolidate', 'check', 'refresh', 'capture', 'note', 'decision', 'finding', 'update', 'review', 'undo', 'log', 'open', 'bundle', 'info' }

--- Conversations for /ledger capture: this session, and the newest saved
--- sessions of the project (ledger.capture_sessions of them).
---@param c Coagent.Controller
---@return string chat, string earlier
local function capture_transcripts(c)
  local Ledger = require('coagent.agent.ledger')
  local cfg = c.config.ledger or {}
  local chat = Ledger.transcript(c.session.items, cfg.capture_chat_bytes or 60 * 1024)
  local parts, left = {}, cfg.capture_sessions_bytes or 40 * 1024
  local n = cfg.capture_sessions or 5
  local ok, list = pcall(function()
    return c.store and c.store:list(c.ws.root) or {}
  end)
  for _, entry in ipairs(ok and list or {}) do
    if #parts >= n or left < 2048 then
      break
    end
    if entry.id ~= c.session.id then
      local s = c.store:load(c.ws.root, entry.id)
      if s and s.items and #s.items > 0 then
        local per = math.max(2048, math.floor(left / math.max(1, n - #parts)))
        local text = Ledger.transcript(s.items, per)
        if vim.trim(text) ~= '' then
          table.insert(parts, string.format('<session title="%s" updated="%s">\n%s\n</session>', util.ellipsize((tostring(entry.title or ''):gsub('"', "'")), 80), os.date('%Y-%m-%d', entry.updated_at or 0), text))
          left = left - #text
        end
      end
    end
  end
  return chat, table.concat(parts, '\n\n')
end
M._capture_transcripts = capture_transcripts

--- `/ledger ...` (see M.LEDGER_USAGE). Only init, refresh and update send a
--- request (one each); everything else is local.
---@param arg string?
---@return boolean? ok, any result
local function ledger_cmd(arg)
  local c = M.controller()
  local l = c.ledger
  if not l or not l:enabled() then
    c:notice('warn', 'The project ledger is disabled (ledger.enabled = false).')
    return false
  end
  local ui = require('coagent.ui.ledger')
  local Ledger = require('coagent.agent.ledger')
  local function notice(level, text)
    c:notice(level, text)
  end
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S+)%s*(.-)$')
  local function parse_audit_check_args(text, allow_local)
    local local_only = false
    local deep = false
    local excludes, path_tokens = {}, {}
    local raw = {}
    for tok in tostring(text or ''):gmatch('%S+') do
      table.insert(raw, tok)
    end
    local function push_csv(s)
      for part in tostring(s or ''):gmatch('[^,]+') do
        local d = vim.trim(part)
        if d ~= '' then
          table.insert(excludes, d)
        end
      end
    end
    local i = 1
    while i <= #raw do
      local tok = raw[i]
      if allow_local and tok == '--local' then
        local_only = true
        i = i + 1
      elseif allow_local and tok == '--deep' then
        deep = true
        i = i + 1
      elseif tok == '--exclude' or tok == '-x' then
        if raw[i + 1] then
          push_csv(raw[i + 1])
          i = i + 2
        else
          i = i + 1
        end
      elseif vim.startswith(tok, '--exclude=') then
        push_csv(tok:sub(#'--exclude=' + 1))
        i = i + 1
      else
        table.insert(path_tokens, tok)
        i = i + 1
      end
    end
    return {
      local_only = local_only,
      deep = deep,
      exclude_dirs = #excludes > 0 and excludes or nil,
      path = #path_tokens > 0 and table.concat(path_tokens, ' ') or nil,
    }
  end
  if arg == '' then
    local bufs = ui.open(l)
    notice('info', table.concat(l:info_lines(), '\n') .. '\nOther files: /ledger open overview|decisions|subtasks; /ledger log shows the recent entries.')
    return true, bufs
  elseif verb == 'open' then
    local name = rest ~= '' and rest:gsub('%.md$', '') or 'status'
    if not vim.tbl_contains(Ledger.FILES, name) then
      notice('error', '/ledger open: unknown file "' .. rest .. '" (' .. table.concat(Ledger.FILES, ', ') .. ')')
      return false
    end
    return true, ui.open(l, name)
  elseif verb == 'init' then
    local with_audit, audit_path = false, nil
    if rest ~= '' then
      local flag, after = rest:match('^(%S+)%s*(.-)$')
      if flag == '--audit' or flag == 'audit' then
        with_audit = true
        audit_path = after ~= '' and after or nil
      end
    end
    local ok, err = l:init({ audit = with_audit, path = audit_path })
    if not ok then
      notice('error', '/ledger init: ' .. tostring(err))
    end
    return ok
  elseif verb == 'audit' then
    local parsed = parse_audit_check_args(rest, true)
    parsed.experiments = c.experiments
    local ok, res_or_err = l:audit(parsed)
    if not ok then
      notice('error', '/ledger audit: ' .. tostring(res_or_err))
    end
    return ok, res_or_err
  elseif verb == 'exclude' then
    local tokens = {}
    for tok in rest:gmatch('%S+') do
      table.insert(tokens, tok)
    end
    local sub = tokens[1]
    local function collect_dirs(start_i)
      local out = {}
      for i = start_i, #tokens do
        for part in tokens[i]:gmatch('[^,]+') do
          local d = vim.trim(part)
          if d ~= '' then
            table.insert(out, d)
          end
        end
      end
      return out
    end
    if not sub or sub == 'list' then
      local proj = l:project_exclude_dirs()
      local global_cfg = type(l.config and l.config.exclude_dirs) == 'table' and l.config.exclude_dirs or {}
      local venvs = Ledger.detect_venv_dirs(l.ws.root)
      local lines = {
        'Ledger excluded directories:',
        '- Project (/ledger exclude add|rm|clear): ' .. (#proj > 0 and table.concat(proj, ', ') or '(none)'),
        '- Global config (ledger.exclude_dirs): ' .. (#global_cfg > 0 and table.concat(global_cfg, ', ') or '(none)'),
        '- Auto-detected venvs: ' .. (#venvs > 0 and table.concat(venvs, ', ') or '(none)'),
        'Usage: /ledger exclude add <dir> [dir2 ...] | /ledger exclude rm <dir> | /ledger exclude clear',
      }
      notice('info', table.concat(lines, '\n'))
      return true, { project = proj, global = global_cfg, venvs = venvs, effective = l:exclude_dirs() }
    elseif sub == 'clear' then
      local n = l:clear_exclude_dirs()
      notice('info', string.format('Ledger exclude: cleared %d project exclusion(s).', n))
      return true, {}
    elseif sub == 'rm' or sub == 'remove' or sub == 'del' then
      local dirs = collect_dirs(2)
      if #dirs == 0 then
        notice('error', 'Usage: /ledger exclude rm <dir> [dir2 ...]')
        return false
      end
      local removed, cur = l:remove_exclude_dirs(dirs)
      notice('info', string.format(
        'Ledger exclude: removed %s. Project exclusions: %s',
        #removed > 0 and table.concat(removed, ', ') or '(none matched)',
        #cur > 0 and table.concat(cur, ', ') or '(none)'
      ))
      return true, cur
    else
      local start_i = sub == 'add' and 2 or 1
      local dirs = collect_dirs(start_i)
      if #dirs == 0 then
        notice('error', 'Usage: /ledger exclude add <dir> [dir2 ...]')
        return false
      end
      local added, cur = l:add_exclude_dirs(dirs)
      notice('info', string.format(
        'Ledger exclude: added %s. Project exclusions: %s',
        #added > 0 and table.concat(added, ', ') or '(already excluded)',
        #cur > 0 and table.concat(cur, ', ') or '(none)'
      ))
      return true, cur
    end
  elseif verb == 'search' then
    local ri = require('coagent.agent.repo_intel')
    if not ri.enabled(l) then
      notice('warn', '/ledger search: repository intelligence is disabled (ledger.repo_intelligence.enabled = false).')
      return false
    end
    if rest == '' then
      notice('error', '/ledger search: query is required (/ledger search <query>)')
      return false
    end
    if not l:exists() then
      notice('warn', '/ledger search: no ledger for this project yet (/ledger init or /ledger audit).')
      return true, {}
    end
    local hits = l:search(rest, { limit = 15 })
    notice('info', ri.format_search(rest, hits))
    return true, hits
  elseif verb == 'consolidate' then
    local ri = require('coagent.agent.repo_intel')
    local ok, err = ri.consolidate(c, rest ~= '' and rest or nil)
    if not ok then
      notice('error', '/ledger consolidate: ' .. tostring(err))
    end
    return ok
  elseif verb == 'check' then
    local parsed = parse_audit_check_args(rest, false)
    local report, err = l:check({ path = parsed.path, exclude_dirs = parsed.exclude_dirs })
    if not report then
      notice('error', '/ledger check: ' .. tostring(err))
      return false
    end
    notice(report.ok and 'info' or 'warn', table.concat(report.summary_lines, '\n'))
    return true, report
  elseif verb == 'refresh' or verb == 'refresh!' then
    local ok, err = l:refresh({ force = verb == 'refresh!' or rest == 'force' or rest == '!' })
    if not ok then
      notice('warn', '/ledger refresh: ' .. tostring(err))
    end
    return ok
  elseif verb == 'note' or verb == 'decision' or verb == 'finding' then
    if not l:exists() then
      l:ensure()
    end
    local id, err = l[verb](l, rest)
    local usage = { note = '/ledger note <text>', decision = '/ledger decision <title> [-- reason [-- alternatives]]', finding = '/ledger finding <title> [-- evidence]' }
    if not id then
      notice('error', '/ledger ' .. verb .. ': ' .. tostring(err) .. ' (' .. usage[verb] .. ')')
      return false
    end
    local file = ({ note = 'subtasks', decision = 'decisions', finding = 'findings' })[verb]
    notice('info', string.format('Ledger: %s-%d added to %s.md.', Ledger.LOGS[file], id, file))
    return true, id
  elseif verb == 'capture' then
    local a = Ledger.capture_args(rest)
    local chat, earlier = '', ''
    if vim.tbl_contains(a.sources, 'chat') or vim.tbl_contains(a.sources, 'sessions') then
      chat, earlier = capture_transcripts(c)
    end
    local ok, err = l:capture({
      sources = a.sources,
      paths = a.paths,
      chat = vim.tbl_contains(a.sources, 'chat') and chat or nil,
      sessions = vim.tbl_contains(a.sources, 'sessions') and earlier or nil,
    })
    if not ok then
      notice('error', '/ledger capture: ' .. tostring(err))
    end
    return ok
  elseif verb == 'undo' then
    local snap, err = l:undo()
    if not snap then
      notice('warn', '/ledger undo: ' .. tostring(err))
      return false
    end
    notice('info', string.format('Ledger restored to before "%s"%s.', snap.label or '?', snap.time and (' (' .. os.date('%Y-%m-%d %H:%M', snap.time) .. ')') or ''))
    return true, snap
  elseif verb == 'update' then
    local ev = c.last_ledger_event
    if not ev then
      notice('warn', '/ledger update: no finished task to record in this session yet.')
      return false
    end
    local ok, err = l:record(ev, { manual = true })
    if not ok then
      notice('error', '/ledger update: ' .. tostring(err))
    end
    return ok
  elseif verb == 'review' then
    return ui.review(l, notice)
  elseif verb == 'log' then
    if rest ~= '' and not Ledger.LOGS[rest] then
      notice('error', '/ledger log [decisions|findings|subtasks]')
      return false
    end
    return true, ui.log(l, rest ~= '' and rest or nil)
  elseif verb == 'bundle' then
    local text = l:bundle()
    local clip = to_clipboard(text)
    notice('info', string.format('Ledger bundle (%d bytes of Markdown) copied to the %s register.', #text, clip and '+' or 'unnamed'))
    return true, text
  elseif verb == 'info' then
    notice('info', table.concat(l:info_lines(), '\n'))
    return true
  end
  notice('error', '/ledger: unknown argument "' .. arg .. '". Usage: ' .. M.LEDGER_USAGE)
  return false
end

--- `require('coagent').ledger(arg)` runs `/ledger arg`; the fields are the
--- API for other features (delegating subtasks to other chats):
---   ledger.bundle(opts)  the full ledger as Markdown (Coagent.Ledger:bundle)
---   ledger.digest()      the digest block local tasks get
---   ledger.record(ev)    record an event (e.g. an imported external result:
---                        { kind = 'delegated', request, result, files, outcome })
---   ledger.get()         the Coagent.Ledger of the current project
M.ledger = setmetatable({
  get = function()
    return M.controller().ledger
  end,
  bundle = function(opts)
    return M.controller().ledger:bundle(opts)
  end,
  digest = function()
    return M.controller().ledger:digest()
  end,
  record = function(ev, cb)
    return M.controller().ledger:record(ev, nil, cb)
  end,
}, {
  __call = function(_, arg)
    return ledger_cmd(arg)
  end,
})

------------------------------------------------------------------------------
-- External subtasks (/delegate, /receive)
------------------------------------------------------------------------------

M.DELEGATE_USAGE = '/delegate <kind> [all] [instruction, @files] | list | open <id> | cancel <id> | detach'
M.RECEIVE_USAGE = '/receive [id] [paste|clipboard|files]'

--- Subcommands and kinds (completion).
---@return string[]
function M.delegate_args()
  local Delegate = require('coagent.agent.delegate')
  local out = { 'list', 'open', 'cancel', 'detach' }
  vim.list_extend(out, Delegate.kind_names(config.options.delegate or {}))
  return out
end

--- `/delegate ...` (see M.DELEGATE_USAGE). Writes a bundle for another chat;
--- nothing is sent anywhere by coagent.
---@param arg string?
---@return boolean? ok, any result
function M.delegate(arg)
  local c = M.controller()
  local Delegate = require('coagent.agent.delegate')
  local ui = require('coagent.ui.delegate')
  local store = c:delegations()
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S+)%s*(.-)$')
  if arg == '' or verb == 'list' then
    c:notice('info', ui.list_text(store:list(), c.session.waiting))
    return true, store:list()
  elseif verb == 'help' then
    c:notice('info', 'Usage: ' .. M.DELEGATE_USAGE .. '\nKinds: ' .. table.concat(Delegate.kind_names(config.options.delegate or {}), ', '))
    return true
  elseif verb == 'open' then
    local sub, err = store:get(rest ~= '' and rest or (c.session.waiting and c.session.waiting.id) or (store:latest_open() or {}).id)
    if not sub then
      c:notice('error', '/delegate open: ' .. tostring(err or 'no subtask'))
      return false
    end
    local opened = Delegate.reveal(sub.dir)
    local clip = Delegate.to_clipboard(sub.dir)
    c:notice('info', string.format('Subtask #%d (%s, %s): %s%s\nFolder path copied to the %s register: paste it %s.%s', sub.id, sub.kind, sub.state,
      Delegate.display_dir(sub.dir, c.ws.root), opened and ' (opened)' or '', clip and '+' or 'unnamed', Delegate.PICKER_HINT,
      opened and '' or ('\nFull path: ' .. sub.dir)))
    if (config.options.delegate or {}).offer ~= false then
      vim.schedule(function()
        Delegate.offer(sub, c.ws.root, function(level, text)
          c:notice(level, text)
        end)
      end)
    end
    return true, sub
  elseif verb == 'cancel' then
    local ok, err = c:cancel_subtask(rest ~= '' and rest or (c.session.waiting and c.session.waiting.id) or nil)
    if not ok then
      c:notice('error', '/delegate cancel: ' .. tostring(err))
    end
    return ok
  elseif verb == 'detach' then
    local ok, err = c:detach()
    if not ok then
      c:notice('warn', '/delegate detach: ' .. tostring(err))
    end
    return ok
  end
  local kinds = Delegate.kinds(config.options.delegate or {})
  if not kinds[verb] then
    c:notice('error', string.format('/delegate: unknown kind or command "%s". Usage: %s\nKinds: %s', verb, M.DELEGATE_USAGE, table.concat(Delegate.kind_names(config.options.delegate or {}), ', ')))
    return false
  end
  local all = false
  local first, after = rest:match('^(%S+)%s*(.-)$')
  if first == 'all' then
    all, rest = true, after
  elseif first == '--' then
    rest = after
  end
  -- @mentions: source files (sent in full) or data files (attached as-is)
  local files, attachments, shown = {}, {}, {}
  local mentions = require('coagent.agent.context').mentions(rest, c.ws)
  for _, m in ipairs(mentions) do
    if m.info then
      local data = Delegate.DATA_EXT[(m.info.rel:match('%.([%w]+)$') or ''):lower()]
      if not m.info.inside or (data and not m.info.is_dir) then
        table.insert(attachments, m.info.real)
      else
        table.insert(files, m.info.rel)
      end
      shown[m.s] = { len = #m.path + 1, text = '`' .. (m.info.inside and m.info.rel or vim.fs.basename(m.info.real)) .. '`' }
    end
  end
  -- "@path" -> "`path`" in the instruction (the bundle has no @ syntax)
  local parts, pos = {}, 1
  for _, m in ipairs(mentions) do
    local r = shown[m.s]
    if r then
      table.insert(parts, rest:sub(pos, m.s - 1))
      table.insert(parts, r.text)
      pos = m.s + r.len
    end
  end
  table.insert(parts, rest:sub(pos))
  local instruction = table.concat(parts)
  local ok, res = c:delegate({ kind = verb, instruction = instruction, files = files, attachments = attachments, all = all, outside_attachments = true })
  if not ok then
    c:notice('error', '/delegate: ' .. tostring(res))
    return false
  end
  return true, res
end

--- `/receive [id] [paste|clipboard|files]`: import the result of a delegated
--- subtask. Text comes from a paste buffer (default, prefilled with the +
--- register), the + register (clipboard) or opts.text; files from the
--- download folder (newer than the bundle) and from the pasted text.
---@param arg string?
---@param opts {text:string?, choose:table?, drift:table?, followup:(boolean|fun(list:table))?, auto_followup:(false|string)?}? (API / tests)
---@return boolean ok
function M.receive(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local Delegate = require('coagent.agent.delegate')
  local ui = require('coagent.ui.delegate')
  local id, mode
  for w in vim.trim(arg or ''):gmatch('%S+') do
    if w:match('^#?%d+$') then
      id = w
    elseif w == 'paste' or w == 'clipboard' or w == 'files' then
      mode = w
    else
      c:notice('error', '/receive: unknown argument "' .. w .. '". Usage: ' .. M.RECEIVE_USAGE)
      return false
    end
  end
  local store = c:delegations()
  local sub, err
  if id then
    sub, err = store:get(id)
  else
    local w = c.session.waiting
    sub = w and store:get(w.id) or store:latest_open()
    err = 'no subtask is waiting for a result (/delegate list)'
  end
  if not sub then
    c:notice('error', '/receive: ' .. tostring(err))
    return false
  end
  -- an agent subtask whose task waits in another (saved) session
  if sub.state == 'waiting' and sub.session and sub.session ~= c.session.id then
    if c:busy() then
      c:notice('warn', '/receive: the agent is busy; stop it first')
      return false
    end
    local s = M.store():load(c.session.root, sub.session)
    if s and s.waiting and s.waiting.id == sub.id then
      local built, berr = build(s)
      if not built then
        c:notice('error', '/receive: ' .. tostring(berr))
        return false
      end
      local sc, serr = set_controller(built)
      if not sc then
        c:notice('error', '/receive: ' .. tostring(serr))
        return false
      end
      c = sc
      c:notice('info', string.format('Loaded the session "%s", whose task waits for subtask #%d.', s.title, sub.id))
    end
  end
  if c.session.waiting and c.session.waiting.id ~= sub.id then
    c:notice('warn', '/receive: ' .. c:_waiting_error())
    return false
  end
  if c:busy() then
    c:notice('warn', '/receive: the agent is busy; wait for it or stop it first (<C-c>)')
    return false
  end
  if sub.state == 'cancelled' or sub.state == 'received' then
    c:notice('warn', string.format('Subtask #%d is %s; importing anyway.', sub.id, sub.state))
  end
  local resuming = c.session.waiting ~= nil
  local cfg = config.options.delegate or {}

  local function followup(info)
    if resuming or opts.followup == false then
      return
    end
    local list = Delegate.followups(sub, info.R)
    if #list == 0 then
      return
    end
    -- delegate.auto_followup: start the matching follow-up after a clean
    -- import (approvals follow the current mode); otherwise offer the list
    local mode = opts.auto_followup
    if mode == nil then
      mode = cfg.auto_followup
    end
    local auto = Delegate.auto_followup(list, mode)
    if auto and Delegate.import_ok(info) then
      c:notice('info', string.format('Starting the follow-up of subtask #%d (delegate.auto_followup = %s): %s', sub.id, tostring(mode), auto.label))
      local ok, ferr = c:submit(auto.prompt, { input = auto.prompt, skip_director = true })
      if ok then
        return
      end
      c:notice('warn', 'Follow-up not started: ' .. tostring(ferr))
    end
    if type(opts.followup) == 'function' then
      return opts.followup(list)
    end
    ui.followups(list, function(choice)
      local ok, ferr = c:submit(choice.prompt, { input = choice.prompt, skip_director = true })
      if not ok then
        c:notice('warn', 'Follow-up not started: ' .. tostring(ferr))
      end
    end)
  end

  local function apply(R)
    local drifted = vim.tbl_filter(function(f)
      return f.drift ~= nil
    end, R.files)
    for _, f in ipairs(drifted) do
      if f.drift.local_diff and f.drift.local_diff ~= '' then
        c:notice('warn', string.format('%s changed locally since subtask #%d was sent (base drift). Local changes:\n%s', f.rel, sub.id, util.truncate_middle(f.drift.local_diff, 4000)))
      elseif f.drift.unseen then
        c:notice('warn', string.format('%s exists locally but was not in the bundle of subtask #%d.', f.rel, sub.id))
      end
    end
    ui.ask_drift(drifted, opts.drift, function(drift)
      local ok, rerr = c:receive(sub, R, { drift = drift, on_done = followup })
      if not ok then
        c:notice('error', '/receive: ' .. tostring(rerr))
      end
    end)
  end

  local function import(text)
    text = text or ''
    local parsed = Delegate.parse_reply(text)
    local function finish(mapped, notes)
      local R = Delegate.assemble(sub, c.ws, { text = text, mapped = mapped, notes = notes })
      if #R.files == 0 and #R.deletes == 0 and #R.snippets == 0 and vim.trim(text) == '' then
        c:notice('warn', string.format('/receive %d: nothing to import: no reply text, and no new files in %s since %s.', sub.id, vim.fn.fnamemodify(Delegate.download_dir(cfg), ':~'), os.date('%H:%M', sub.created)))
        return
      end
      if sub.output == 'files' and #R.files == 0 and #R.deletes == 0 and #R.snippets == 0 then
        c:notice('warn', string.format('/receive %d: no files found (downloads or full-file blocks); the reply is imported as a report.', sub.id))
      end
      apply(R)
    end
    if sub.output ~= 'files' and mode ~= 'files' then
      return finish({}, {})
    end
    local dir = Delegate.download_dir(cfg)
    local downloads = Delegate.scan_downloads(dir, sub.created)
    local ctx = {
      reply = vim.tbl_map(function(m)
        return m.path
      end, parsed.manifest),
      sent = vim.tbl_map(function(s)
        return s.path
      end, sub.sources),
      workspace = require('coagent.agent.ledger').list_files(c.ws.root),
      choose = opts.choose,
    }
    local mapped, unknown, notes = Delegate.map_downloads(downloads, ctx)
    if #unknown == 0 then
      return finish(mapped, notes)
    end
    ui.ask_unknown(unknown, function(choose)
      ctx.choose = vim.tbl_extend('force', opts.choose or {}, choose)
      local m2, _, n2 = Delegate.map_downloads(downloads, ctx)
      finish(m2, n2)
    end)
  end

  if opts.text ~= nil then
    import(opts.text)
  elseif mode == 'clipboard' then
    import(vim.fn.getreg('+'))
  elseif mode == 'files' then
    import('')
  else
    local initial = vim.fn.getreg('+')
    if initial == Delegate.prompt_of(sub) then
      initial = ''
    end
    ui.paste(sub, initial, import)
  end
  return true
end

--- What a new session takes over from the current one: the model, the roles
--- the session changed (preset, role models, supervision, final check,
--- reasoning effort) and the permission mode. Never the conversation, plan,
--- usage or task state.
---@param c Coagent.Controller
---@return {model:string?, roles:table?, mode:string?, root:string, auto_enabled:boolean, judge_enabled:boolean}
function M._carry(c)
  local roles = c.session.roles
  local hfeat = c.session.harness_features
  return {
    model = c.session.model,
    model_runtime = c.session.model_runtime,
    roles = roles and next(roles) and vim.deepcopy(roles) or nil,
    mode = c.permissions.mode,
    mode_explicit = c.session.mode_explicit == true,
    harness_profile = c.session.harness_profile,
    harness_features = hfeat and next(hfeat) and vim.deepcopy(hfeat) or nil,
    research = c.session.research and next(c.session.research) and vim.deepcopy(c.session.research) or nil,
    plotscope_enabled = c.session.plotscope_enabled,
    evidence_loop_enabled = c.session.evidence_loop_enabled,
    graph_cfg = c.session.graph_cfg and next(c.session.graph_cfg) and vim.deepcopy(c.session.graph_cfg) or nil,
    routing = c.session.routing and next(c.session.routing) and vim.deepcopy(c.session.routing) or nil,
    runtime = c.session.runtime,
    root = c.ws.root,
    auto_enabled = c.permissions.auto_enabled,
    judge_enabled = c.permissions.judge_enabled,
  }
end

local ROLE_LABELS = { preset = 'roles', final_check = 'final check', supervisor = 'supervisor', supervision = 'supervision', reasoning_effort = 'effort' }

--- Apply what M._carry kept to a fresh controller; one line naming what
--- differs from the config (nil when nothing does).
---@param n Coagent.Controller
---@param keep table
---@return string? line
function M._apply_carry(n, keep)
  local kept = {}
  local cfg = n.config
  if keep.runtime and keep.runtime ~= ((cfg.runtime or {}).default or 'native') then
    local ok_pol = require('coagent.runtime').check_policy(keep.runtime, cfg, {
      workspace_root = n.ws and n.ws.root or nil,
    })
    if ok_pol then
      n.session.runtime = keep.runtime
      n.events:emit('runtime', keep.runtime)
      table.insert(kept, 'runtime ' .. keep.runtime)
    end
  end
  if keep.model and keep.model ~= cfg.model then
    n.session.model = keep.model
    n.session.model_runtime = keep.model_runtime or keep.runtime or ((cfg.runtime or {}).default or 'native')
    n.events:emit('model', keep.model)
    table.insert(kept, 'model ' .. keep.model)
  end
  if keep.roles then
    n.session.roles = keep.roles
    local croles = cfg.roles or {}
    local keys = vim.tbl_keys(keep.roles)
    table.sort(keys, function(a, b)
      local order = { preset = 1, final_check = 2, supervisor = 3, supervision = 4, reasoning_effort = 5 }
      local oa, ob = order[a] or 9, order[b] or 9
      if oa ~= ob then
        return oa < ob
      end
      return a < b
    end)
    for _, k in ipairs(keys) do
      local v = keep.roles[k]
      if k == 'prompt_director' and type(v) == 'table' then
        local cpd = type(croles.prompt_director) == 'table' and croles.prompt_director or {}
        if v.enabled ~= nil and v.enabled ~= (cpd.enabled == true) then
          table.insert(kept, 'director ' .. (v.enabled and 'on' or 'off'))
        end
        if v.mode ~= nil and v.mode ~= (cpd.mode or 'auto') then
          table.insert(kept, 'director mode ' .. tostring(v.mode))
        end
      elseif type(v) ~= 'table' and v ~= croles[k] and not (k == 'preset' and v == 'single' and croles.preset == nil) then
        table.insert(kept, (ROLE_LABELS[k] or k:gsub('_', ' ')) .. ' ' .. tostring(v))
      end
    end
    n.events:emit('roles', n:roles())
  end
  local perms = n.permissions
  if keep.mode and keep.mode ~= perms.mode then
    -- auto / judge enabled by hand count for the same workspace only
    if keep.root == n.ws.root then
      perms.auto_enabled = perms.auto_enabled or keep.auto_enabled
      perms.judge_enabled = perms.judge_enabled or keep.judge_enabled
    end
    local ok = perms:set_mode(keep.mode)
    if ok then
      table.insert(kept, 'mode ' .. perms.mode)
      if keep.mode_explicit then
        n.session.mode_explicit = true
      end
    else
      n:notice('warn', string.format('Permission mode %s is not enabled for %s; this session uses %s (:CoagentMode).', keep.mode, n.ws.root, perms.mode))
    end
    n.session.mode = perms.mode
  elseif keep.root == n.ws.root then
    perms.auto_enabled = perms.auto_enabled or keep.auto_enabled
    perms.judge_enabled = perms.judge_enabled or keep.judge_enabled
    if keep.mode_explicit then
      n.session.mode_explicit = true
    end
  end
  if keep.harness_profile and keep.harness_profile ~= ((cfg.harness or {}).profile or 'standard') then
    n:set_harness(keep.harness_profile)
    table.insert(kept, 'harness ' .. keep.harness_profile)
  end
  if keep.harness_features and next(keep.harness_features) then
    n.session.harness_features = vim.deepcopy(keep.harness_features)
    n.events:emit('harness', n:harness_profile())
    local keys = vim.tbl_keys(keep.harness_features)
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
      local v = keep.harness_features[k]
      table.insert(parts, type(v) == 'boolean' and ((v and '+' or '-') .. k) or (k .. '=' .. tostring(v)))
    end
    table.insert(kept, 'harness features ' .. table.concat(parts, ' '))
  end
  if keep.research and next(keep.research) then
    n:set_research(keep.research)
    local r = n:research()
    table.insert(kept, 'research ' .. (r.enabled and ('on (' .. r.granularity .. ')') or 'off'))
  end
  if type(keep.plotscope_enabled) == 'boolean' then
    n.session.plotscope_enabled = keep.plotscope_enabled
    table.insert(kept, 'plotscope ' .. (keep.plotscope_enabled and 'on' or 'off'))
  end
  if type(keep.evidence_loop_enabled) == 'boolean' then
    n.session.evidence_loop_enabled = keep.evidence_loop_enabled
    table.insert(kept, 'evidence_loop ' .. (keep.evidence_loop_enabled and 'on' or 'off'))
  end
  if type(keep.graph_cfg) == 'table' and next(keep.graph_cfg) then
    n.session.graph_cfg = vim.deepcopy(keep.graph_cfg)
    local gc = require('coagent.agent.task_director').graph_config(n)
    table.insert(kept, 'graph ' .. (gc.enabled and ('on (' .. tostring(gc.mode) .. ')') or 'off'))
  end
  if keep.routing and next(keep.routing) then
    n:set_routing(keep.routing)
    local rt = n:routing()
    table.insert(kept, 'routing ' .. tostring(rt.mode))
  end
  if #kept == 0 then
    return nil
  end
  return 'Kept from the previous session: ' .. table.concat(kept, ', ') .. ' (/new default starts from the config).'
end

--- `/new [default] [task]`: a new session. It keeps the model, roles, final
--- check, supervision, effort and permission mode of the current one;
--- `default` starts from the config. A task after them is sent in the new
--- session right away (as if typed there: #references, /plan, ... work).
---@param arg string?
---@return boolean? ok false: nothing done (the input keeps the text)
function M.new_session(arg)
  local c = state.controller
  local Overlay = require('coagent.agent.config_overlay')
  if c then
    if c:busy() then
      notify('stop the running task first', vim.log.levels.WARN)
      return false
    end
    local ok_act, aerr = Overlay.check_active_execution(c)
    if not ok_act then
      notify(tostring(aerr), vim.log.levels.WARN)
      c:notice('warn', '/new: ' .. tostring(aerr))
      return false
    end
  end
  arg = vim.trim(arg or '')
  local reset, task = false, arg
  if arg == 'default' then
    reset, task = true, ''
  elseif arg:match('^default%s') then
    reset, task = true, vim.trim(arg:sub(8))
  end
  local keep = c and not reset and M._carry(c) or nil
  local built, berr = build(nil, { carry = keep })
  if not built then
    notify(tostring(berr), vim.log.levels.ERROR)
    if c then
      c:notice('error', '/new: ' .. tostring(berr))
    end
    return false
  end
  local n, serr = set_controller(built)
  if not n then
    notify(tostring(serr), vim.log.levels.ERROR)
    if c then
      c:notice('error', '/new: ' .. tostring(serr))
    end
    return false
  end
  local line = keep and M._apply_carry(n, keep)
  if line then
    n:notice('info', line)
  end
  if state.view then
    state.view:refresh_bar()
  end
  M.open()
  if task ~= '' then
    -- the session exists now: a refused task is reported, not retried with another /new
    actions.submit(task)
  end
  return true
end

function M.load_session(id, opts)
  opts = opts or {}
  local c = state.controller
  local Overlay = require('coagent.agent.config_overlay')
  if c then
    if c:busy() then
      notify('stop the running task first', vim.log.levels.WARN)
      return false
    end
    local ok_act, aerr = Overlay.check_active_execution(c)
    if not ok_act then
      notify(tostring(aerr), vim.log.levels.WARN)
      c:notice('warn', 'Cannot switch session while active: ' .. tostring(aerr))
      return false
    end
  end
  local cur_root = active_root()
  local s, err
  if opts.path then
    s, err = M.store():load_path(opts.path)
  else
    s, err = M.store():load(cur_root, id)
  end
  if not s then
    notify(err, vim.log.levels.ERROR)
    return false
  end
  if not s.root or vim.fn.isdirectory(s.root) == 0 then
    -- e.g. CIFS/NFS remounted under a new path: adopt the current workspace root
    s.root = cur_root
  end
  local prev_keep = c and M._carry(c) or nil
  local built, berr = build(s, { carry = prev_keep })
  if not built then
    notify(tostring(berr), vim.log.levels.ERROR)
    if c then
      c:notice('error', tostring(berr))
    end
    return false
  end
  local next_c, serr = set_controller(built)
  if not next_c then
    notify(tostring(serr), vim.log.levels.ERROR)
    if c then
      c:notice('error', tostring(serr))
    end
    return false
  end
  c = next_c
  if prev_keep and prev_keep.root == c.ws.root then
    c.permissions.auto_enabled = c.permissions.auto_enabled or prev_keep.auto_enabled
    c.permissions.judge_enabled = c.permissions.judge_enabled or prev_keep.judge_enabled
    if prev_keep.mode_explicit and prev_keep.mode and prev_keep.mode ~= c.permissions.mode then
      if c.permissions:set_mode(prev_keep.mode) then
        c.session.mode = c.permissions.mode
        c.session.mode_explicit = true
        c:save()
      end
    end
  end
  if state.view then
    state.view:refresh_bar()
  end
  M.open()
  if c.session.waiting then
    local w = c.session.waiting
    c:notice('info', string.format('This task waits for delegated subtask #%d (%s): /receive %d imports its result; /delegate detach keeps it for later.', w.id, w.kind or '?', w.id))
  elseif c:plan_phase() == 'ready' then
    c:notice('info', 'A plan is waiting for approval: /plan approve, /plan discard, or type feedback to revise it.')
  elseif c:state() == 'PAUSED' then
    if c.session.pause_reason == 'limit' then
      c:notice('info', 'This task was paused at a per-task limit. :CoagentResume or /resume continues it with fresh counters; /stop ends it.')
    else
      c:notice('info', 'This session was interrupted. :CoagentResume continues it (unfinished tool calls are NOT re-run).')
    end
  end
end

--- Walk strict parent directories of `dir` (stopping before $HOME and /) to
--- find saved sessions belonging to an enclosing workspace (e.g. opened in a
--- subfolder or submodule `A/sub_a` when sessions were saved at `A`).
--- Never returns sibling or unrelated repositories.
---@param store table
---@param dir string
---@return table[] list, string? found_root
local function find_ancestor_sessions(store, dir)
  local home = vim.env.HOME and (vim.uv.fs_realpath(vim.env.HOME) or vim.fs.normalize(vim.env.HOME)):gsub('/+$', '') or nil
  local cur = (vim.fs.normalize(dir):gsub('/+$', ''))
  for _ = 1, 16 do
    local parent = vim.fs.dirname(cur)
    if not parent or parent == '' or parent == cur or parent == '/' or (home and parent == home) then
      break
    end
    local list = store:list(parent)
    if #list > 0 then
      return list, parent
    end
    cur = parent
  end
  return {}, nil
end

---@param arg string? 'all' lists saved sessions across every project
function M.sessions(arg)
  local show_all = type(arg) == 'string' and vim.trim(arg):lower() == 'all'
  local cur_root = active_root()
  local store = M.store()
  local list = show_all and store:list_all() or store:list(cur_root)
  local cross_project = show_all
  local found_root = cur_root
  if #list == 0 and not show_all then
    local ancestor_list, ancestor_root = find_ancestor_sessions(store, cur_root)
    if #ancestor_list > 0 then
      list = ancestor_list
      found_root = ancestor_root
      notify(string.format('no saved sessions for %s; showing %d from parent root %s', cur_root, #list, ancestor_root))
    else
      local total = #store:list_all()
      if total > 0 then
        notify(string.format('no saved sessions for %s (%d saved in other projects; run :CoagentSessions all to browse)', cur_root, total))
      else
        notify('no saved sessions for ' .. cur_root .. ' (0 saved in ' .. store.dir .. ')')
      end
      return
    end
  elseif #list == 0 then
    notify('no saved sessions in ' .. store.dir)
    return
  end
  local prompt
  if cross_project then
    prompt = 'Coagent sessions (all projects)'
  elseif found_root ~= cur_root then
    prompt = 'Coagent sessions (' .. vim.fs.basename(found_root) .. ')'
  else
    prompt = 'Coagent sessions'
  end
  vim.ui.select(list, {
    prompt = prompt,
    format_item = function(s)
      local where = cross_project and s.root and ('  (' .. vim.fs.basename(s.root) .. ' · ' .. s.root .. ')') or ''
      return string.format('%s  %s  [%s]%s', os.date('%Y-%m-%d %H:%M', s.updated_at), s.title or s.id, (s.status or ''):lower(), where)
    end,
  }, function(choice)
    if choice then
      M.load_session(choice.id, { path = choice.path })
    end
  end)
end

---@param mode string?
function M.set_mode(mode, opts)
  opts = opts or {}
  local c = M.controller()
  local perms = c.permissions
  local function apply(m, explicit)
    local ok, err = perms:set_mode(m, explicit)
    if not ok then
      notify(err, vim.log.levels.WARN)
      return
    end
    c.session.mode = perms.mode
    c.session.mode_explicit = true
    c:save()
    c:notice('info', 'Permission mode: ' .. perms.mode)
    if state.view then
      state.view:refresh_bar()
    end
    if type(opts.on_select) == 'function' then
      opts.on_select(perms.mode)
    end
  end
  local function choose(m)
    if m == 'judge' and not (perms.judge_enabled or perms:judge_configured()) then
      local jmodel = (c.config.judge and c.config.judge.model) or c:model()
      local msg = 'Enable JUDGE mode for ' .. c.ws.root .. '?\n'
        .. 'Edits inside the workspace run without approval, and a judge model (' .. tostring(jmodel) .. ') decides whether\n'
        .. 'other commands run without asking. Commands are NOT sandboxed (full user permissions, GPUs work).\n'
        .. 'Dangerous commands, deletes, outside paths, network transfer and installs always ask.'
      if vim.fn.confirm(msg, '&Enable\n&Cancel', 2) ~= 1 then
        return
      end
      apply('judge', true)
    elseif m == 'auto' and not (perms.auto_enabled or perms:auto_configured()) then
      local msg = 'Enable WORKSPACE AUTO mode for ' .. c.ws.root .. '?\n'
        .. 'Allowlisted commands and edits inside the workspace will run without approval'
        .. (require('coagent.tools.sandbox').backend() and ' (commands sandboxed).' or ' (no OS sandbox available!).')
      if vim.fn.confirm(msg, '&Enable\n&Cancel', 2) ~= 1 then
        return
      end
      apply('auto', true)
    else
      apply(m)
    end
  end
  if mode and mode ~= '' then
    return choose(mode)
  end
  vim.ui.select({ 'supervised', 'readonly', 'auto', 'judge' }, { prompt = 'Permission mode (current: ' .. perms.mode .. ')' }, function(m)
    if m then
      choose(m)
    end
  end)
end

--- Open the interactive single-screen settings & feature toggle dashboard
--- (`:CoagentSettings`, `/settings`).
---@param opts table?
---@return table handle
function M.settings(opts)
  opts = opts or {}
  local c = M.controller()
  return require('coagent.ui.settings').open(c, vim.tbl_extend('force', {
    get_controller = function()
      return M.controller()
    end,
    on_change = function()
      if state.view then
        state.view:refresh_bar()
      end
    end,
    open_model = function(role, on_done)
      M.select_model(role, {
        on_select = function()
          if type(on_done) == 'function' then
            on_done()
          end
        end,
      })
    end,
    open_mode = function(on_done)
      M.set_mode(nil, { on_select = on_done })
    end,
  }, opts))
end

--- `/judge [log [n]|clear|blocked|allow [n]|resume]`: the judge's decisions
--- in this session, forget the cached verdicts, the commands it sent back to
--- the agent and approving one of them, or turn sending back on again.
---@param arg string?
---@return boolean? ok
function M.judge(arg)
  local c = M.controller()
  arg = vim.trim(arg or '')
  local verb, rest = arg:match('^(%S*)%s*(.-)$')
  if verb == 'clear' then
    local n = vim.tbl_count(c.judge_cache or {})
    c.judge_cache = {}
    c:notice('info', string.format('Judge: forgot %d cached verdict%s.', n, n == 1 and '' or 's'))
    return true
  elseif verb == '' or verb == 'log' then
    local n = tonumber(rest)
    if rest ~= '' and not n then
      c:notice('error', '/judge log: expected a number, got "' .. rest .. '"')
      return false
    end
    local text = require('coagent.agent.judge').log_text(c.session.judge_log, n)
    if c.permissions.mode ~= 'judge' then
      text = text .. '\n(judge mode is off: ' .. c.permissions.mode .. '; enable it with /mode judge)'
    end
    c:notice('info', text)
    return true
  elseif verb == 'blocked' then
    local list = c:judge_blocked()
    if #list == 0 then
      c:notice('info', 'Judge: nothing was sent back to the agent in this session.')
      return true
    end
    local lines = { 'Commands the judge sent back to the agent (/judge allow <n> approves one for a retry):' }
    for _, b in ipairs(list) do
      local e = b.entry
      table.insert(lines, string.format('  %d. %s%s  $ %s', b.n, e.approved and '[approved] ' or '', e.cwd and e.cwd ~= '.' and ('[' .. e.cwd .. '] ') or '', tostring(e.command)))
      table.insert(lines, '     ' .. tostring(e.reason or ''))
    end
    c:notice('info', table.concat(lines, '\n'))
    return true
  elseif verb == 'allow' then
    local n = rest ~= '' and tonumber(rest) or nil
    if rest ~= '' and not n then
      c:notice('error', '/judge allow: expected a number from /judge blocked, got "' .. rest .. '"')
      return false
    end
    local ok, err = c:judge_allow(n)
    if not ok then
      c:notice('warn', '/judge allow: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Judge: approved; the agent may run it again (that exact command runs without asking in this session).')
    return true
  elseif verb == 'resume' then
    c.session.judge_agent_paused = nil
    c.session.judge_sent_back_total = 0
    if c.task then
      c.task.judge_agent_paused = nil
      c.task.judge_sent_back = 0
    end
    c:notice('info', 'Judge: its asks go back to the agent again (judge.on_ask = "agent").')
    return true
  end
  c:notice('error', '/judge: unknown argument "' .. arg .. '" (log [n] | clear | blocked | allow [n] | resume)')
  return false
end

local ROLE_PICKER_TITLES = {
  builder = 'Builder',
  lead = 'Lead',
  worker_strong = 'Strong Worker',
  explorer = 'Explorer',
  advisor = 'Advisor',
  strong = 'Strong Model',
  critic = 'Final Check — Critic',
  gate = 'Final Check — Gate',
  supervisor = 'Supervisor',
  director = 'Prompt Director',
  prompt_director = 'Prompt Director',
  task_director = 'Task Director',
}

local function collect_configured_models_by_runtime(c, role)
  local Roles = require('coagent.agent.roles')
  local out = {}
  local function add(rt_id, mid)
    if type(rt_id) ~= 'string' or rt_id == '' or rt_id == 'unknown' or type(mid) ~= 'string' or mid == '' or mid == rt_id then
      return
    end
    out[rt_id] = out[rt_id] or {}
    if not vim.tbl_contains(out[rt_id], mid) then
      table.insert(out[rt_id], mid)
    end
  end
  local tgt = c:role_target(role)
  if tgt and tgt.model then
    add(tgt.runtime, tgt.model)
  end
  local rcfg = c.config and c.config.runtime or {}
  for _, rid in ipairs({ 'codex', 'antigravity' }) do
    if type(rcfg[rid]) == 'table' and type(rcfg[rid].model) == 'string' and rcfg[rid].model ~= '' then
      add(rid, rcfg[rid].model)
    end
  end
  -- Attach role-configured models ONLY to their verified owning runtime via
  -- `Roles.session_model_owner()` / `Roles.config_model_owner()`, never attaching
  -- unknown-owner legacy models or models owned by a different runtime (R2-06).
  local cr = c.config and c.config.roles or {}
  local sr = c.session and c.session.roles or {}
  local canon = Roles.canonical_role(role)
  local ses_owner = Roles.session_model_owner(c.session, canon)
  local cfg_owner = Roles.config_model_owner(c.config, canon)
  if canon == 'builder' then
    add(ses_owner, sr.builder_model or (c.session and c.session.model))
  elseif canon == 'critic' or canon == 'supervisor' or canon == 'gate' then
    add(ses_owner, sr[canon .. '_model'])
    add(cfg_owner, cr[canon .. '_model'])
  elseif canon == 'prompt_director' then
    add(ses_owner, sr.prompt_director_model or (type(sr.prompt_director) == 'table' and sr.prompt_director.model))
    add(cfg_owner, type(cr.prompt_director) == 'table' and cr.prompt_director.model)
  elseif canon == 'task_director' then
    add(ses_owner, sr.task_director_model or (type(sr.task_director) == 'table' and sr.task_director.model))
    add(cfg_owner, type(cr.task_director) == 'table' and cr.task_director.model)
  end
  return out
end

--- Unified Runtime-Aware Model Picker (`:CoagentModel [role]`, `/model [role]`).
--- - Without `role`: displays the role selection screen showing effective
---   `model (Runtime)` and `On`/`Off` status for every role (including disabled
---   roles so they can be pre-configured without activating them).
--- - With `role`: fetches model catalogs in parallel across all permitted
---   runtimes for that role, preserving `(runtime, id)` identity, Copilot
---   pricing/multipliers (Copilot-only), `Reset to configuration default`, and
---   `Refresh model catalog`.
---@param role string?
---@param opts {allow_current_shortcut:boolean?, on_select:fun(model_id:string, runtime_id:string?)?, refresh:boolean?, timeout_ms:integer?}?
function M.select_model(role, opts)
  opts = opts or {}
  local c = M.controller()
  if not c then
    return false
  end
  local Roles = require('coagent.agent.roles')
  local Runtime = require('coagent.runtime')
  local Overlay = require('coagent.agent.config_overlay')

  if type(role) == 'string' then
    role = vim.trim(role)
    if role == '' then
      role = nil
    elseif role:lower() == 'refresh' then
      Runtime.clear_model_cache()
      c:notice('info', 'Runtime model catalog cache cleared.')
      return true
    end
  end

  if role and not vim.tbl_contains(Roles.PICKER_ROLES, role) and role ~= 'prompt_director' and role ~= 'worker' then
    c:notice('error', '/model: unknown role "' .. tostring(role) .. '" (' .. table.concat(Roles.PICKER_ROLES, ' | ') .. ')')
    return false
  end

  local ok_idle, ierr = Overlay.check_idle(c)
  if not ok_idle then
    notify(tostring(ierr), vim.log.levels.WARN)
    c:notice('warn', '/model: ' .. tostring(ierr))
    return false
  end

  -- Snapshot session/workspace/overlay identity to reject stale async selections (T18)
  local snap = {
    ctrl = c,
    session_id = c.session and c.session.id or nil,
    ws_root = c.ws and c.ws.root or nil,
    ov_gen = Overlay.generation(),
  }
  local function is_stale_context()
    if state.controller ~= snap.ctrl then
      return true, 'active session changed while model picker was open; selection ignored'
    end
    if (c.session and c.session.id) ~= snap.session_id then
      return true, 'session changed while model picker was open; selection ignored'
    end
    if (c.ws and c.ws.root) ~= snap.ws_root then
      return true, 'workspace changed while model picker was open; selection ignored'
    end
    if Overlay.generation() ~= snap.ov_gen then
      return true, 'configuration overlay changed while model picker was open; selection ignored'
    end
    local ok_now, err_now = Overlay.check_idle(c)
    if not ok_now then
      return true, tostring(err_now)
    end
    return false, nil
  end

  local roles = c:roles()
  if not role then
    local choices = {
      'builder',
      'lead',
      'critic',
      'gate',
      'supervisor',
      'director',
      'task_director',
    }
    if roles.lead_wanted then
      table.insert(choices, 'worker_strong')
    end
    if roles.explorer or (c.config.roles and c.config.roles.explorer_model) or (c.session.roles and c.session.roles.explorer_model) then
      table.insert(choices, 'explorer')
    end
    if roles.advisor or (c.config.roles and c.config.roles.advisor_model) or (c.session.roles and c.session.roles.advisor_model) then
      table.insert(choices, 'advisor')
    end
    if roles.final_check == 'gate' or roles.escalate or roles.strong_model then
      table.insert(choices, 'strong')
    end

    vim.ui.select(choices, {
      prompt = 'Model for which role?',
      format_item = function(r)
        local tgt = c:role_target(r)
        local title = (r == 'builder' and roles.lead_wanted) and 'Worker' or (ROLE_PICKER_TITLES[r] or r)
        local rt_label = Runtime.display_name(tgt.runtime)
        local model_disp
        if tgt.model and tgt.model ~= '' then
          model_disp = string.format('%s (%s)', tgt.model, rt_label)
        elseif tgt.runtime ~= 'native' then
          model_disp = string.format('Default (%s)', rt_label)
        else
          model_disp = 'Default'
        end
        local status_str = tgt.enabled and 'On' or 'Off'
        return string.format('%-22s %-38s %s', title, model_disp, status_str)
      end,
    }, function(picked)
      if not picked then
        return
      end
      local stale, serr = is_stale_context()
      if stale then
        notify(serr, vim.log.levels.WARN)
        return
      end
      M.select_model(picked, opts)
    end)
    return true
  end

  local canon = Roles.canonical_role(role)
  local supports_ext = Roles.supports_external_runtime(canon)
  local for_orch = Roles.ORCHESTRATION_ROLES[canon] == true
  local target_runtimes = nil
  if not supports_ext then
    target_runtimes = { 'native' }
  end
  local configured_by_rt = collect_configured_models_by_runtime(c, canon)

  Runtime.list_models_all(c.config, {
    runtimes = target_runtimes,
    workspace_root = c.ws and c.ws.root or nil,
    backend = c.backend,
    refresh = opts.refresh == true,
    timeout_ms = opts.timeout_ms,
    role = canon,
    for_orchestration = for_orch,
    readonly = c:effective_readonly(),
    configured_by_runtime = configured_by_rt,
  }, function(cat)
    local stale_pre, serr_pre = is_stale_context()
    if stale_pre then
      notify(serr_pre, vim.log.levels.WARN)
      return
    end

    -- Report non-policy catalog errors (timeout, auth, unsupported, error) without blocking other runtimes
    local warn_lines = {}
    for _, rid in ipairs(cat.order or {}) do
      local rinfo = cat.by_runtime[rid]
      if rinfo and not rinfo.ok and rinfo.status ~= 'policy_blocked' and rinfo.status ~= 'disabled' then
        -- Avoid noisy warnings for external CLIs that aren't installed unless explicitly configured
        local explicitly_used = (configured_by_rt[rid] and #configured_by_rt[rid] > 0) or (c:role_target(canon).runtime == rid)
        if rinfo.status ~= 'not_installed' or explicitly_used or rid == 'native' then
          table.insert(warn_lines, string.format('%s [%s]: %s', rinfo.runtime_label or rid, tostring(rinfo.status), tostring(rinfo.reason or 'unavailable')))
        end
      end
    end
    if #warn_lines > 0 then
      c:notice('warn', 'Model catalog notices:\n  ' .. table.concat(warn_lines, '\n  '))
    end

    local items = {}
    local builder_tgt = c:role_target('builder')
    local shortcut_rt, shortcut_id
    if opts.allow_current_shortcut and builder_tgt and builder_tgt.model and builder_tgt.model ~= '' then
      shortcut_rt = builder_tgt.runtime
      shortcut_id = builder_tgt.model
      table.insert(items, {
        kind = 'model',
        runtime = shortcut_rt,
        runtime_label = Runtime.display_name(shortcut_rt),
        id = shortcut_id,
        name = string.format('Use current model (%s, fresh context)', shortcut_id),
        source = 'shortcut',
        availability = 'reported',
      })
    end

    for _, rid in ipairs(cat.order or {}) do
      local rinfo = cat.by_runtime[rid]
      if rinfo and type(rinfo.models) == 'table' then
        for _, m in ipairs(rinfo.models) do
          if not (shortcut_id and m.runtime == shortcut_rt and m.id == shortcut_id) then
            table.insert(items, vim.tbl_extend('force', {}, m, { kind = 'model' }))
          end
        end
      end
    end

    table.insert(items, { kind = 'reset', id = '__reset__', name = 'Reset to configuration default' })
    table.insert(items, { kind = 'refresh', id = '__refresh__', name = 'Refresh model catalog' })

    local has_model = false
    for _, it in ipairs(items) do
      if it.kind == 'model' then
        has_model = true
        break
      end
    end
    if not has_model and #warn_lines == 0 then
      notify('no selectable models available', vim.log.levels.WARN)
      return
    end

    local current_tgt = c:role_target(canon)
    local fmt = c.backend and (c.backend.format_multiplier or require('coagent.backend.copilotchat').format_multiplier) or nil
    local label_opts = {
      multiplier = (config.options.ui and config.options.ui.show_multiplier) and fmt or nil,
      rates = config.options.usage and config.options.usage.rates or nil,
    }
    local role_title = ROLE_PICKER_TITLES[canon] or ROLE_PICKER_TITLES[role] or role

    vim.ui.select(items, {
      prompt = 'Model for ' .. role_title,
      format_item = function(item)
        if item.kind == 'reset' or item.kind == 'refresh' then
          return '  ' .. item.name
        end
        return M._model_label(item, current_tgt, label_opts)
      end,
    }, function(picked)
      if not picked then
        return
      end
      local stale_post, serr_post = is_stale_context()
      if stale_post then
        notify(serr_post, vim.log.levels.WARN)
        return
      end
      if picked.kind == 'refresh' then
        Runtime.clear_model_cache()
        M.select_model(role, vim.tbl_extend('force', opts, { refresh = true }))
        return
      end
      if picked.kind == 'reset' then
        local ok_r, rerr = c:reset_role_target(canon)
        if not ok_r then
          notify(tostring(rerr), vim.log.levels.WARN)
          c:notice('error', '/model: ' .. tostring(rerr))
          return
        end
        local eff = c:role_target(canon)
        c:notice('info', string.format('%s reset to configuration default: %s (%s).', role_title, tostring(eff.model or 'Default'), Runtime.display_name(eff.runtime)))
        if state.view then
          state.view:refresh_bar()
        end
        return
      end

      local ok_set, set_err = c:set_role_target(canon, picked.runtime, picked.id)
      if not ok_set then
        notify(tostring(set_err), vim.log.levels.ERROR)
        c:notice('error', '/model: ' .. tostring(set_err))
        return
      end
      local eff = c:role_target(canon)
      local unv = picked.availability == 'unverified' and ' [unverified]' or ''
      local off_note = (not eff.enabled and canon ~= 'builder') and ' (role is currently Off; not auto-enabled)' or ''
      c:notice('info', string.format('%s: %s (%s)%s — session override%s.', role_title, tostring(picked.id), Runtime.display_name(picked.runtime), unv, off_note))
      if state.view then
        state.view:refresh_bar()
      end
      if opts.on_select then
        opts.on_select(picked.id, picked.runtime)
      end
    end)
  end)
  return true
end

--- One line of the model picker: current marker, runtime tag, name, id, and
--- (for Copilot / native models ONLY) optional price from `usage.rates` and
--- legacy premium-request multiplier.
---@param m table
---@param current string|{runtime:string?, model:string?}?
---@param opts {multiplier:(fun(n:number?):string?)?, rates:table?}?
---@return string
function M._model_label(m, current, opts)
  opts = opts or {}
  local has_explicit_rt = type(m.runtime) == 'string' and m.runtime ~= ''
  local rt_id = has_explicit_rt and m.runtime or 'native'
  local rt_label = m.runtime_label or require('coagent.runtime').display_name(rt_id)
  local cur_id, cur_rt
  if type(current) == 'table' then
    cur_id = current.model
    cur_rt = current.runtime or 'native'
  else
    cur_id = current
    cur_rt = 'native'
  end
  local is_cur = (cur_id ~= nil and m.id == cur_id and rt_id == cur_rt)
  local disp_name = tostring(m.name or m.id)
  local show_rt = has_explicit_rt or opts.show_runtime == true
  local rt_tag = ''
  if show_rt and not vim.endswith(disp_name, '(' .. rt_label .. ')') then
    rt_tag = ' (' .. rt_label .. ')'
  end
  local label = (is_cur and '* ' or '  ') .. disp_name .. rt_tag
  if m.name ~= m.id and m.source ~= 'shortcut' then
    label = label .. ' [' .. tostring(m.id) .. ']'
  end
  if m.availability == 'unverified' then
    label = label .. '  [configured / unverified]'
  end
  -- Copilot pricing & multiplier apply ONLY to native (GitHub Copilot) models!
  if rt_id == 'native' then
    local Usage = require('coagent.agent.usage')
    local rate = opts.rates and opts.rates[m.id]
    local price = Usage.price_label(rate)
    if price then
      label = label .. '  ' .. price
    end
    local mult = opts.multiplier and opts.multiplier(m.multiplier)
    if mult then
      label = label .. '  (legacy ' .. mult .. ')'
    end
  end
  return label
end

--- `/harness [standard|compact|minimal|default|+feat|-feat|feat on|off|default]`:
--- view or switch the harness profile and individual feature blocks for this session.
---@param arg string?
---@return boolean ok
function M.set_harness(arg)
  local c = M.controller()
  local Harness = require('coagent.agent.harness')
  local Prompt = require('coagent.agent.prompt')
  arg = vim.trim(tostring(arg or ''))

  local function measure_profile(prof, feat_override)
    local fake_cfg = vim.tbl_deep_extend('force', {}, c.config, {
      harness = { profile = prof, features = feat_override or {} },
    })
    local fake_session = { harness_profile = prof, harness_features = feat_override }
    local f = Harness.features(fake_cfg, fake_session)
    local mode = c.permissions:effective_mode()
    local popts = {
      root = c.ws.root,
      mode = mode,
      instruction_files = {},
      todo = f.todo and require('coagent.agent.todo').enabled(fake_cfg),
      monitor = f.experiments and require('coagent.agent.monitor').enabled(fake_cfg) and require('coagent.agent.monitor').cfg(fake_cfg) or nil,
      features = f,
      config = fake_cfg,
    }
    local ptext = f.prompt_style == 'compact' and Prompt.build_minimal(popts) or Prompt.build(popts)
    local pm = Prompt.measure(ptext)
    local schemas = c.registry:schemas(function(kind)
      return c.permissions:offers(kind)
    end, fake_cfg, { session = fake_session })
    local tool_chars, tool_n = 0, 0
    for _, s in ipairs(schemas) do
      local tool = c.registry:get(s.name)
      if tool and Harness.allows_tool(s.name, tool.kind, mode, fake_cfg, { session = fake_session }) then
        tool_chars = tool_chars + #vim.json.encode(s)
        tool_n = tool_n + 1
      end
    end
    local tool_tok = math.ceil(tool_chars / 3.5)
    return { prompt_tok = pm.est_tokens, prompt_words = pm.words, tool_n = tool_n, tool_tok = tool_tok, total_tok = pm.est_tokens + tool_tok }
  end

  if arg == '' then
    local cur = c:harness_profile()
    local def = (c.config.harness or {}).profile or 'standard'
    local f = c:harness_features()
    local on_list, off_list = {}, {}
    for _, k in ipairs(Harness.BOOL_FEATURES) do
      table.insert(f[k] and on_list or off_list, k)
    end
    local cur_m = measure_profile(cur, c.session.harness_features)
    local std_m = measure_profile('standard', {})
    local cmp_m = measure_profile('compact', {})
    local min_m = measure_profile('minimal', {})
    local diffs = Harness.diff_from_preset(c.config, c.session)
    local lines = {
      string.format('Harness: %s%s (config default: %s) · prompt_style=%s',
        cur, #diffs > 0 and (' [' .. table.concat(diffs, ' ') .. ']') or '', def, tostring(f.prompt_style)),
      '  ON : ' .. (#on_list > 0 and table.concat(on_list, ', ') or '(none)'),
      '  OFF: ' .. (#off_list > 0 and table.concat(off_list, ', ') or '(none)'),
      string.format('  Current overhead (est): prompt ~%d tok (%d words) + %d tools ~%d tok = ~%d tok/req',
        cur_m.prompt_tok, cur_m.prompt_words, cur_m.tool_n, cur_m.tool_tok, cur_m.total_tok),
      string.format('  Presets (est total/req): standard ~%d tok (%d tools) | compact ~%d tok (%d tools) | minimal ~%d tok (%d tools)',
        std_m.total_tok, std_m.tool_n, cmp_m.total_tok, cmp_m.tool_n, min_m.total_tok, min_m.tool_n),
      'Usage: /harness standard|compact|minimal|default | +<feature> | -<feature> | prompt_style full|compact',
    }
    c:notice('info', table.concat(lines, '\n'))
    return true
  end

  local low = arg:lower()
  if low == 'default' then
    c:set_harness(nil, { reset_features = true })
    c:notice('info', 'Harness reset to config default (' .. c:harness_profile() .. ').')
    return true
  end
  if Harness.valid(low) then
    local ok, err = c:set_harness(low, { reset_features = true })
    if not ok then
      c:notice('error', '/harness: ' .. tostring(err))
      return false
    end
    local diffs = Harness.diff_from_preset(c.config, c.session)
    c:notice('info', string.format('Harness profile set to %s%s for this session.',
      c:harness_profile(), #diffs > 0 and (' (config overrides: ' .. table.concat(diffs, ' ') .. ')') or ''))
    return true
  end

  -- Support one or more tokens: `+lsp -todo` or `lsp on` / `prompt_style compact`
  local tokens = vim.split(low, '%s+', { trimempty = true })
  local changed = {}
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    local sign, fname = tok:match('^([%+%-])([%w_]+)$')
    if sign and fname then
      if fname == 'prompt_style' then
        c:notice('error', '/harness: use `prompt_style full|compact|default` (not +/-)')
        return false
      end
      local ok, err = c:set_harness_feature(fname, sign == '+')
      if not ok then
        c:notice('error', '/harness: ' .. tostring(err))
        return false
      end
      table.insert(changed, tok)
      i = i + 1
    elseif Harness.valid_feature(tok) and tokens[i + 1] then
      local val_s = tokens[i + 1]
      local val
      if val_s == 'default' then
        val = nil
      elseif tok == 'prompt_style' then
        val = val_s
      elseif val_s == 'on' or val_s == 'true' or val_s == '1' then
        val = true
      elseif val_s == 'off' or val_s == 'false' or val_s == '0' then
        val = false
      else
        c:notice('error', '/harness: expected on | off | default for ' .. tok)
        return false
      end
      local ok, err = c:set_harness_feature(tok, val)
      if not ok then
        c:notice('error', '/harness: ' .. tostring(err))
        return false
      end
      table.insert(changed, tok .. '=' .. val_s)
      i = i + 2
    else
      c:notice('error', '/harness: unknown argument "' .. tok .. '". Usage: /harness standard|compact|minimal|default | +<feature> | -<feature>')
      return false
    end
  end
  local msg = string.format('Harness (%s) updated: %s.', c:harness_profile(), table.concat(changed, ', '))
  local f = c:harness_features()
  if f.background and not f.experiments then
    msg = msg .. '\nTip: for monitored training runs (checkpoints & no fixed timeout), also enable `/harness +experiments`.'
  end
  c:notice('info', msg)
  return true
end

--- Choose the model roles preset for this session.
---@param preset string?
function M.set_roles(preset)
  local c = M.controller()
  local Roles = require('coagent.agent.roles')
  local function apply(p)
    local ok, err = c:set_roles(p)
    if not ok then
      notify(err, vim.log.levels.WARN)
      return
    end
    local r = c:roles()
    local parts = { (r.lead and 'worker ' or 'builder ') .. r.builder_model }
    if r.lead then
      table.insert(parts, 1, 'lead ' .. r.lead_model)
    elseif r.lead_wanted then
      table.insert(parts, 'NO LEAD: set roles.lead_model (a model other than the selected one)')
    end
    if r.explorer then
      table.insert(parts, 'explorer ' .. r.explorer_model)
    end
    if r.advisor then
      table.insert(parts, 'advisor ' .. r.advisor_model)
    end
    c:notice('info', 'Model roles: ' .. p .. ' (' .. table.concat(parts, ', ') .. '). Change a role\'s model with :CoagentModel.'
      .. (r.advisor and ('\n' .. M._supervision_text(r) .. ' /supervision changes the level.') or '')
      .. (r.final_check ~= 'off' and ('\n' .. M._finalcheck_text(c)) or '')
      .. (r.supervisor and ('\n' .. M._supervisor_text(c)) or ''))
  end
  if preset and preset ~= '' then
    return apply(preset)
  end
  vim.ui.select(Roles.ORDER, {
    prompt = 'Model roles (current: ' .. c:roles().preset .. ')',
    format_item = function(p)
      return string.format('%-10s %s', p, Roles.PRESETS[p].description)
    end,
  }, function(p)
    if p then
      apply(p)
    end
  end)
end

--- Reasoning effort words accepted by :CoagentEffort and /effort.
M.EFFORT_ARGS = { 'minimal', 'low', 'medium', 'high', 'off', 'default' }

local function effort_summary(r)
  local parts = {}
  for _, role in ipairs({ 'builder', 'explorer', 'advisor' }) do
    if role == 'builder' or r[role] then
      table.insert(parts, role .. ' ' .. (r[role .. '_effort'] or 'not sent'))
    end
  end
  return table.concat(parts, ', ')
end

--- Set the reasoning effort for this session: `<level|off|default> [role]`.
--- `off` never sends it, `default` goes back to the config. No argument: pick.
---@param arg string?
function M.set_effort(arg)
  local c = M.controller()
  local Roles = require('coagent.agent.roles')
  local words = vim.split(vim.trim(arg or ''), '%s+', { trimempty = true })
  local function apply(level, role)
    local ok, err = c:set_effort(level ~= 'default' and level or nil, role)
    if not ok then
      c:notice('error', 'effort: ' .. tostring(err))
      return false
    end
    local r = c:roles()
    local text = 'Reasoning effort: ' .. effort_summary(r) .. '.'
    if c:active_model() == 'auto' then
      text = text .. ' The "auto" model ignores it.'
    elseif level and level ~= 'off' and level ~= 'default' then
      text = text .. ' Higher effort uses more reasoning tokens (cost / quota).'
    end
    c:notice('info', text)
    return true
  end
  if #words == 0 then
    vim.ui.select(M.EFFORT_ARGS, {
      prompt = 'Reasoning effort (current: ' .. effort_summary(c:roles()) .. ')',
    }, function(level)
      if level then
        apply(level)
      end
    end)
    return true
  end
  local level, role = words[1], words[2]
  if vim.tbl_contains(Roles.ROLES, level) and role then
    level, role = role, level
  end
  if not vim.tbl_contains(M.EFFORT_ARGS, level) then
    c:notice('error', 'effort: unknown level "' .. level .. '" (' .. table.concat(M.EFFORT_ARGS, ' | ') .. ')')
    return false
  end
  return apply(level, role)
end

function M.changes()
  M.view():changes()
end

function M.diff()
  M.view():diff(false)
end

---@param path string? 'all' or a path; nil = file of the current buffer
function M.revert(path)
  local c = M.controller()
  if path == 'all' then
    local errors = c.session.changes:revert_all()
    for abs, err in pairs(errors) do
      notify(abs .. ': ' .. err, vim.log.levels.WARN)
    end
    return
  end
  path = (path and path ~= '') and path or vim.api.nvim_buf_get_name(0)
  local info = c.ws:check(path)
  local ok, err = c.session.changes:revert(info.real)
  if not ok then
    notify(err, vim.log.levels.WARN)
  else
    notify('reverted ' .. info.rel)
  end
end

--- `/format`, `:CoagentFormat`: format the files the agent changed in this
--- session. mode: 'changed' (default, only the agent's lines) | 'file'.
---@param mode string?
---@return boolean ok
function M.format(mode)
  local c = M.controller()
  mode = (mode == nil or mode == '') and 'changed' or mode
  local Format = require('coagent.tools.format')
  if not vim.tbl_contains(Format.MODES, mode) then
    c:notice('error', 'format: unknown mode "' .. mode .. '" (changed | file)')
    return false
  end
  if c:busy() then
    c:notice('warn', 'format: the agent is busy; wait for it or stop it first (<C-c>)')
    notify('format: the agent is busy; stop it first', vim.log.levels.WARN)
    return false
  end
  if #c.session.changes.order == 0 then
    c:notice('info', 'format: the agent has not changed any files in this session')
    return true
  end
  local results = Format.run_session(c, mode)
  local text, level = Format.summary(results, mode)
  c:notice(level, text)
  notify((text:gsub('\n.*', '')), level == 'warn' and vim.log.levels.WARN or nil)
  for _, r in ipairs(results) do
    if r.result.status == 'formatted' then
      c.events:emit('file_changed', { path = r.abs, rel = r.rel })
    end
  end
  return true
end

--- Rewind checkpoint `id` with `mode` ('all' | 'conversation' | 'code').
--- Files edited outside the agent since its last write are a conflict: ask
--- whether to keep those edits (skip the files) or discard them.
---@param id integer
---@param mode string
---@return boolean ok
function M.rewind_to(id, mode)
  local c = M.controller()
  local ok, err, info = c:rewind(id, mode)
  if not ok and info and info.conflicts then
    local msg = 'Changed outside the agent since its last write:\n  ' .. table.concat(info.conflicts, '\n  ') .. '\nRewind those files too (discarding the edits)?'
    local choice = vim.fn.confirm(msg, '&Keep my edits (skip these files)\n&Discard my edits\n&Cancel', 1)
    if choice == 1 then
      ok, err = c:rewind(id, mode, { keep_edits = true })
    elseif choice == 2 then
      ok, err = c:rewind(id, mode, { force = true })
    else
      return false
    end
  end
  if not ok then
    notify('rewind: ' .. tostring(err), vim.log.levels.WARN)
  end
  return ok
end

--- `/rewind`, `:CoagentRewind`: pick a past prompt, then what to rewind.
function M.rewind()
  local c = M.controller()
  if c:busy() then
    notify('rewind: the agent is busy; stop it first (<C-c>)', vim.log.levels.WARN)
    return false
  end
  local list = c:checkpoints()
  if #list == 0 then
    notify('rewind: no prompts in this session yet')
    return false
  end
  vim.ui.select(list, {
    prompt = 'Rewind to before which prompt?',
    format_item = function(cp)
      return string.format('#%d  %s  %s', cp.id, os.date('%m-%d %H:%M', cp.created_at), util.ellipsize((cp.text:gsub('\n.*', '')), 70))
    end,
  }, function(cp)
    if not cp then
      return
    end
    local files = #c.session.changes:rewind_plan(cp.changes)
    local nfiles = string.format('%d file%s changed after it', files, files == 1 and '' or 's')
    local modes = {
      { mode = 'all', label = 'Code and conversation (' .. nfiles .. ')' },
      { mode = 'conversation', label = 'Conversation only (files stay as they are)' },
      { mode = 'code', label = 'Code only (keep the conversation; ' .. nfiles .. ')' },
    }
    vim.ui.select(modes, {
      prompt = 'Rewind #' .. cp.id,
      format_item = function(m)
        return m.label
      end,
    }, function(m)
      if m then
        M.rewind_to(cp.id, m.mode)
      end
    end)
  end)
  return true
end

function M.output()
  local c = M.controller()
  for i = #c.session.items, 1, -1 do
    local it = c.session.items[i]
    if it.type == 'tool' and it.kind == 'exec' then
      return require('coagent.ui.output').show(it, config.options.ui.output_height)
    end
  end
  notify('no command has run yet')
end

--- Log path of a background process for messages (workspace-relative).
local function log_label(c, p)
  return p.log and c.ws:display(p.log) or nil
end

--- Open a process's log file in a split at its end; `autoread` reloads it
--- as the process writes (on focus / :checktime).
---@param path string
function M.open_log(path)
  if not (path and vim.uv.fs_stat(path)) then
    notify('the log file is gone: ' .. tostring(path), vim.log.levels.WARN)
    return
  end
  vim.cmd('split +$ ' .. vim.fn.fnameescape(path))
  vim.bo.autoread = true
  vim.bo.swapfile = false
end

--- Show the output of the background process with this id (terminal view of
--- its log when possible). Returns false when there is no such process.
---@param id string
---@return boolean
function M._show_bg(id)
  local c = state.controller
  local p = c and c.processes and c.processes:get(id)
  if not p then
    return false
  end
  M._show_process(c, p)
  return true
end

--- Show the output panel of a background process.
local function show_process(c, p)
  local output = require('coagent.ui.output')
  if (config.options.background or {}).view ~= 'text' and output.can_view_terminal(p.log) then
    output.show_terminal(p.log, string.format('%s · %s · %s', p.id, p.status or '', util.ellipsize(p.command or '', 60)), config.options.ui.output_height)
    return
  end
  if p.item then
    output.show(p.item, config.options.ui.output_height)
  elseif p.log then
    M.open_log(p.log)
  else
    notify('no output to show for ' .. p.id)
  end
end

M._show_process = show_process

--- Pick a background process: show its output, open its log or stop it.
function M.processes()
  local c = M.controller()
  local list = c.processes:list()
  if #list == 0 then
    notify('no background processes')
    return
  end
  vim.ui.select(list, {
    prompt = 'Background processes',
    format_item = function(p)
      local log = log_label(c, p)
      return c.processes:status_line(p) .. (log and ('  log: ' .. log) or '')
    end,
  }, function(p)
    if not p then
      return
    end
    local choices = { 'Show output' }
    local log = log_label(c, p)
    if log then
      vim.list_extend(choices, { 'Open log in a split', 'Copy tail -f command' })
    end
    if p.status == 'running' then
      table.insert(choices, 'Stop')
    end
    local prompt = p.id .. (log and ('  log: ' .. log .. ' — tail -f it in another tmux pane') or '')
    vim.ui.select(choices, { prompt = prompt }, function(action)
      if action == 'Stop' then
        c.processes:stop(p.id)
      elseif action == 'Show output' then
        show_process(c, p)
      elseif action == 'Open log in a split' then
        M.open_log(p.log)
      elseif action == 'Copy tail -f command' then
        local cmd = 'tail -f ' .. vim.fn.shellescape(p.log)
        vim.fn.setreg('"', cmd)
        pcall(vim.fn.setreg, '+', cmd)
        notify('copied: ' .. cmd)
      end
    end)
  end)
end

--- Watch a background process (panel / input key gp): the running one, a
--- picker when several run, else the most recent one that ended.
function M.process_output()
  local c = M.controller()
  local list = c.processes:list()
  if #list == 0 then
    notify('no background processes')
    return
  end
  local running = vim.tbl_filter(function(p)
    return p.status == 'running'
  end, list)
  if #running == 1 then
    return show_process(c, running[1])
  elseif #running > 1 then
    return vim.ui.select(running, {
      prompt = 'Watch which process?',
      format_item = function(p)
        return c.processes:status_line(p)
      end,
    }, function(p)
      if p then
        show_process(c, p)
      end
    end)
  end
  local last = list[1]
  for _, p in ipairs(list) do
    if (p.ended or 0) >= (last.ended or 0) then
      last = p
    end
  end
  show_process(c, last)
end

------------------------------------------------------------------------------
-- :CoagentTerminal (run the agent's commands in your own terminal)
------------------------------------------------------------------------------

--- Status of the attached terminal, as lines.
---@param c Coagent.Controller
---@return string
function M._terminal_status(c)
  local t = c:attached_terminal()
  if not t then
    return 'No terminal attached: commands run on this machine. Open a :terminal, ssh to your server, activate the environment, '
      .. 'cd to the project directory (shared with this machine), then :CoagentTerminal attach (or /terminal attach).'
  end
  local cfg = config.options
  return table.concat({
    string.format('Attached terminal: buffer %d, host %s, cwd %s', t.buf, t:host_label(), t:dir() or '?'),
    'Python: ' .. (t.python or '(not found)'),
    'Workspace shared with the terminal: ' .. (t.shared and 'yes (background runs write .coagent/logs/, read here)'
      or 'NO (relative paths may not match; background runs use the terminal foreground)'),
    string.format('Commands run %s; these stay local: %s (or on = "local")',
      (cfg.commands.target or 'terminal') == 'local' and 'LOCALLY (commands.target = "local")' or 'in the terminal',
      table.concat((cfg.terminal or {}).local_commands or {}, ', ')),
  }, '\n')
end

--- Attach terminal buffer `buf`: probe it (pwd, hostname, python, shared
--- workspace), offer to cd when its directory is not this workspace.
---@param c Coagent.Controller
---@param buf integer
function M._terminal_attach_buf(c, buf)
  local T = require('coagent.tools.terminal')
  local term, err = T.new(c.config, c.ws, buf)
  if not term then
    notify('CoagentTerminal: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  notify('probing the terminal (pwd, hostname, python, shared workspace)...')
  local function done(info)
    term:apply_probe(info)
    c:attach_terminal(term)
    local msg = string.format('Commands now run in %s%s.', term:describe(), term.python and (' · ' .. term.python) or '')
    if term.shared then
      c:notice('info', msg)
      notify(msg)
    else
      local warn = msg .. ' WARNING: the terminal\'s directory is not this workspace (' .. c.ws.root .. ' is not visible there): '
        .. 'relative paths may not match, and long runs use the terminal\'s foreground instead of .coagent/logs.'
      c:notice('warn', warn)
      notify(warn, vim.log.levels.WARN)
    end
  end
  local function probe(retried)
    term:probe(function(info)
      if info.error then
        notify('CoagentTerminal: probe failed: ' .. info.error, vim.log.levels.ERROR)
        return
      end
      if info.shared or retried then
        return done(info)
      end
      vim.ui.input({
        prompt = string.format('The terminal is in %s, which is not this workspace. Its path there (empty: keep): ', info.pwd or '?'),
      }, function(path)
        path = path and vim.trim(path) or ''
        if path == '' then
          return done(info)
        end
        -- the user typed this path: cd in the user's shell (not a subshell)
        term:exec({ body = 'cd ' .. T.quote(path), timeout_ms = 10000, input_wait_ms = false, label = 'cd ' .. path }, function()
          probe(true)
        end)
      end)
    end)
  end
  probe(false)
end

--- :CoagentTerminal [attach [buf]|detach|status]
---@param arg string?
function M.terminal(arg)
  local c = M.controller()
  local words = vim.split(vim.trim(arg or ''), '%s+', { trimempty = true })
  local sub = words[1] or 'status'
  if sub == 'status' then
    notify(M._terminal_status(c))
    return true
  elseif sub == 'detach' then
    if c:detach_terminal() then
      notify('terminal detached: commands run on this machine again')
      c:notice('info', 'Terminal detached: commands run on this machine again.')
    else
      notify('no terminal attached')
    end
    return true
  elseif sub ~= 'attach' then
    notify('CoagentTerminal: expected attach | detach | status', vim.log.levels.WARN)
    return false
  end
  local T = require('coagent.tools.terminal')
  local want = tonumber(words[2] or '')
  if want then
    M._terminal_attach_buf(c, want)
    return true
  end
  local cur = vim.api.nvim_get_current_buf()
  if vim.bo[cur].buftype == 'terminal' then
    M._terminal_attach_buf(c, cur)
    return true
  end
  local bufs = T.list_buffers()
  if #bufs == 0 then
    notify('CoagentTerminal: no terminal is open. Open one with :terminal (ssh, activate the environment, cd), then attach.', vim.log.levels.WARN)
    return false
  elseif #bufs == 1 then
    M._terminal_attach_buf(c, bufs[1])
    return true
  end
  vim.ui.select(bufs, {
    prompt = 'Attach which terminal?',
    format_item = function(b)
      local title = vim.b[b].term_title or vim.api.nvim_buf_get_name(b)
      return string.format('buffer %d: %s', b, title)
    end,
  }, function(b)
    if b then
      M._terminal_attach_buf(c, b)
    end
  end)
  return true
end

--- Open GitHub's billing page (exact premium request / credit usage). Only a
--- browser link: coagent never calls a billing API and needs no extra token.
function M.open_billing()
  local ok, res, err = pcall(vim.ui.open, Usage.BILLING_URL)
  if not ok or (res == nil and err) then
    notify('cannot open ' .. Usage.BILLING_URL .. ': ' .. tostring(ok and err or res), vim.log.levels.WARN)
    return false
  end
  return true
end

--- This month's estimated usage (all sessions, projects and instances).
---@return string[]
local function month_lines()
  local c = state.controller
  if not c then
    return {}
  end
  local ok, m = pcall(c.monthly, c)
  if not ok then
    return {}
  end
  local d, b = m.data, m.budget
  local lines = { '' }
  if m.credits then
    local est_tag = m.credits_complete and 'estimate' or 'partial estimate'
    local text = string.format('  this month (%s): %s, since %s', est_tag, Monthly.credits_text(m.credits, b.credits), m.period.since)
    if b.credits and b.credits > 0 then
      text = text .. string.format(' (%d%%)', math.floor(m.credits / b.credits * 100 + 0.5))
    end
    table.insert(lines, text)
    if (d.unpriced_tokens or 0) > 0 then
      table.insert(lines, string.format('    %s tokens had no rate (not in the estimate)', Usage.k(d.unpriced_tokens)))
    end
    if (d.partial_requests or 0) > 0 or (d.missing_usage_requests or 0) > 0 then
      table.insert(lines, string.format('    incomplete telemetry: %d partial-breakdown, %d missing-usage request(s)', d.partial_requests or 0, d.missing_usage_requests or 0))
    end
  else
    table.insert(lines, string.format('  this month: no credit estimate (set usage.rates), since %s', m.period.since))
  end
  local tokens = string.format('    %d requests, %s tokens (%s)', d.requests or 0, Usage.k(math.floor(m.tokens + 0.5)), config.options.limits.budget_counts or 'billed_equivalent')
  if b.tokens then
    tokens = tokens .. ' / ' .. Usage.k(b.tokens) .. ' budget'
  end
  table.insert(lines, tokens)
  if b.override == false then
    table.insert(lines, '    budget: off this month (/budget month default to restore)')
  elseif b.override then
    table.insert(lines, '    budget: ' .. Usage.format_credits(b.override) .. ' credits this month (/budget month)')
  elseif b.credits and not m.credits then
    table.insert(lines, '    the credit budget needs usage.rates' .. (b.tokens and '; max_monthly_tokens applies' or '; set limits.max_monthly_tokens for a token budget'))
  end
  local function breakdown(label, t, name_of)
    local names = vim.tbl_keys(t or {})
    if #names < 2 then
      return
    end
    table.sort(names, function(x, y)
      return (t[x].tokens or 0) > (t[y].tokens or 0)
    end)
    local parts = {}
    for i, name in ipairs(names) do
      if i > 5 then
        table.insert(parts, '+' .. (#names - 5) .. ' more')
        break
      end
      local e = t[name]
      table.insert(parts, string.format('%s %s', name_of(name), m.credits and (Usage.format_credits(e.credits or 0) .. 'cr') or Usage.k(math.floor((e.tokens or 0) + 0.5))))
    end
    table.insert(lines, '    ' .. label .. ': ' .. table.concat(parts, ', '))
  end
  breakdown('by model', d.models, function(n)
    return n
  end)
  breakdown('by project', d.projects, function(n)
    return vim.fs.basename(n)
  end)
  table.insert(lines, "    coagent's own requests only (not VS Code, CopilotChat chats or other tools)")
  table.insert(lines, '    exact numbers: :CoagentUsage billing')
  return lines
end

--- Requests/tokens of the current (or last) task and of the session.
---@return string[]
local function token_lines()
  local c = state.controller
  if not c then
    return {}
  end
  local rates = config.options.usage.rates
  local lines = {}
  local any_credits = false
  local function row(label, acc)
    local credits, unpriced = Usage.estimate(acc, rates)
    local long = Usage.long(Usage.summary(acc, rates), ', ')
    local text = string.format('    %-9s %s', label, long)
    if credits and unpriced > 0 then
      text = text .. string.format(' (%s tokens without a rate)', Usage.k(unpriced))
    end
    any_credits = any_credits or credits ~= nil
    table.insert(lines, text)
  end
  local task = c.task and c.task.usage
  local totals = c.session.usage_totals
  if (task and task.requests > 0) or (totals and totals.requests > 0) then
    table.insert(lines, '')
    table.insert(lines, '  Tokens (in = input incl. cached, cN% = prompt-cache hits)')
    if task and task.requests > 0 then
      row(c:busy() and 'this task' or 'last task', task)
    end
    if totals and totals.requests > 0 then
      row('session', totals)
      local names = vim.tbl_keys(totals.models or {})
      table.sort(names)
      if #names > 1 then
        for _, name in ipairs(names) do
          local m = totals.models[name]
          local b = Usage.breakdown(m, ', ')
          table.insert(lines, string.format('      %s: %d requests, %s tokens%s%s', name, m.requests, Usage.k(m.tokens), b and (' (' .. b .. ')') or '', Usage.efforts_text(m.efforts, '; effort ')))
        end
      end
    end
    if any_credits then
      local has_user_rates = type(rates) == 'table' and next(rates) ~= nil
      if has_user_rates then
        table.insert(lines, '    credits are an ESTIMATE from usage.rates (1 credit = $0.01), not billing data')
      else
        table.insert(lines, '    credits are an ESTIMATE from official Copilot pricing table (1 credit = $0.01), not billing data')
      end
    end
    local rb = c.session.read_bytes
    if rb and next(rb) then
      local function kb(n)
        return string.format('%d KB', math.floor((n or 0) / 1024 + 0.5))
      end
      table.insert(lines, '')
      table.insert(lines, '  Read into the context this session (read_file / recall_output)')
      for _, role in ipairs({ 'lead', 'builder', 'worker', 'explorer' }) do
        if rb[role] then
          local extra = ''
          if role == 'lead' and c.task then
            extra = string.format('  (this task %s of the %s budget)', kb(c.task.lead_read_bytes), kb(c:roles().lead_reads.budget_bytes))
          end
          table.insert(lines, string.format('    %-9s %s%s', role, kb(rb[role]), extra))
        end
      end
    end
    local b, bu = c:budgets(), c:budget_usage()
    if b.tokens or b.credits or b.session_tokens then
      table.insert(lines, '')
      table.insert(lines, '  Budgets (' .. (config.options.limits.budget_counts or 'billed_equivalent') .. '; /budget to change)')
      if b.tokens then
        table.insert(lines, string.format('    task      %s / %s tokens', Usage.k(math.floor(bu.tokens + 0.5)), Usage.k(b.tokens)))
      end
      if b.credits then
        table.insert(lines, string.format('    task      %s / %s credits (estimate)%s', bu.credits and Usage.format_credits(bu.credits) or '?', Usage.format_credits(b.credits), bu.credits and '' or ' (needs usage.rates)'))
      end
      if b.session_tokens then
        table.insert(lines, string.format('    session   %s / %s tokens', Usage.k(math.floor(bu.session_tokens + 0.5)), Usage.k(b.session_tokens)))
      end
    end
  end
  return lines
end

--- Open the visual context window & token breakdown float (:CoagentContext / /context).
function M.context_breakdown()
  local c = M.controller()
  return require('coagent.ui.tokens').open(c, {
    on_usage = function()
      M.usage('')
    end,
    icons = (config.options.ui or {}).icons,
  })
end
M.tokens = M.context_breakdown

--- `/preview [on|off|split|float]` (`:CoagentPreview`): toggle rich Markdown
--- rendering (tables, headings, code frames, alerts) inside the panel, or open
--- the selected / latest assistant message in a dedicated preview window.
---@param arg string?
---@return boolean ok
function M.preview(arg)
  local c = M.controller()
  local v = M.view()
  local mode = vim.trim(tostring(arg or '')):lower()
  if mode == 'split' or mode == 'float' then
    local item = v:item_under_cursor()
    if not (item and (item.type == 'assistant' or item.type == 'plan' or item.type == 'advisor') and vim.trim(item.text or '') ~= '') then
      local items = c.session.items or {}
      for i = #items, 1, -1 do
        local it = items[i]
        if (it.type == 'assistant' or it.type == 'plan') and vim.trim(it.text or '') ~= '' then
          item = it
          break
        end
      end
    end
    if not item then
      c:notice('info', '/preview: no assistant response or plan to preview yet.')
      return false
    end
    local title = item.type == 'plan' and 'Coagent Plan Preview' or 'Coagent Response Preview'
    require('coagent.ui.markdown').open_preview(title, item.text, {
      layout = mode,
      icons = (config.options.ui or {}).icons == 'ascii' and 'ascii' or 'unicode',
    })
    return true
  end
  local next_mode
  if mode == '' or mode == 'toggle' then
    next_mode = v.panel:markdown_mode() == 'rich' and 'auto' or 'rich'
  elseif mode == 'on' or mode == 'rich' then
    next_mode = 'rich'
  elseif mode == 'off' or mode == 'raw' or mode == 'auto' then
    next_mode = 'auto'
  else
    c:notice('error', '/preview: unknown argument "' .. tostring(arg) .. '" (use on | off | split | float)')
    return false
  end
  v.panel:set_markdown(next_mode)
  v.panel:reset(c.session.items or {})
  c:notice('info', next_mode == 'rich'
    and 'Markdown preview: rich inline rendering enabled (tables, headings, code frames). Press gv or /preview off for raw Markdown.'
    or 'Markdown preview: raw Markdown mode (press gv or /preview on for rich rendering).')
  return true
end

--- Show Copilot usage / remaining quota in a float.
--- `:CoagentUsage billing` opens GitHub's billing page instead.
--- `:CoagentUsage context` (or `tokens`) opens the color-coded token breakdown.
---@param arg string?
function M.usage(arg)
  arg = vim.trim(arg or '')
  if arg == 'billing' then
    return M.open_billing()
  elseif arg == 'context' or arg == 'tokens' then
    return M.context_breakdown()
  elseif arg ~= '' then
    notify('unknown argument: ' .. arg .. ' (expected: context, tokens, billing)', vim.log.levels.WARN)
    return
  end
  M.refresh_usage(function(usage, err)
    local tokens = token_lines()
    vim.list_extend(tokens, month_lines())
    if not usage and #tokens == 0 then
      notify('cannot get usage: ' .. tostring(err), vim.log.levels.WARN)
      return
    end
    local lines = { '' }
    if not usage then
      table.insert(lines, '  Quota unavailable: ' .. util.clip(tostring(err), 80))
    end
    for _, q in ipairs(usage and Usage.visible_quotas(usage.quotas, config.options.usage.hide_quotas) or {}) do
      if q.unlimited then
        table.insert(lines, string.format('  %-18s unlimited', q.name))
      elseif q.total == 0 then
        table.insert(lines, string.format('  %-18s not included in this plan', q.name))
      elseif q.total then
        local pct = q.total > 0 and (q.used / q.total * 100) or 0
        table.insert(lines, string.format('  %-18s %d / %d used (%.0f%%), %d left', q.name, q.used, q.total, pct, q.remaining or (q.total - q.used)))
      end
    end
    if usage and usage.reset then
      table.insert(lines, '')
      table.insert(lines, '  resets on ' .. usage.reset)
    end
    vim.list_extend(lines, tokens)
    local stats = state.controller and state.controller.session.role_stats
    if stats and next(stats) then
      table.insert(lines, '')
      table.insert(lines, '  Requests by role (this session)')
      -- known roles in this order, then any other (summary, skills, ...)
      local order = { 'director', 'builder', 'worker', 'consultation', 'explorer', 'advisor', 'gate', 'critic', 'supervisor', 'review_gate', 'judge', 'judge_review', 'progress', 'keepalive', 'ledger', 'routing_eval' }
      local listed = {}
      for _, r in ipairs(order) do
        listed[r] = true
      end
      local extra = vim.tbl_filter(function(r)
        return not listed[r]
      end, vim.tbl_keys(stats))
      table.sort(extra)
      vim.list_extend(order, extra)
      local lead = state.controller:roles().lead
      for _, role in ipairs(order) do
        local s = stats[role]
        if s then
          local models = {}
          for m, n in pairs(s.models or {}) do
            table.insert(models, m .. ' x' .. n)
          end
          table.sort(models)
          table.insert(lines, string.format('    %-9s %3d requests, %dk tokens  (%s%s)', (role == 'builder' and lead) and 'lead' or role, s.requests, math.floor((s.tokens or 0) / 1000), table.concat(models, ', '), Usage.efforts_text(s.efforts, '; effort ')))
        end
      end
    end
    vim.list_extend(lines, M._advisor_lines(state.controller))
    if state.controller then
      table.insert(lines, '')
      table.insert(lines, '  Reasoning effort   ' .. effort_summary(state.controller:roles()))
      table.insert(lines, '    higher effort uses more reasoning tokens; ignored with the "auto" model (/effort)')
    end
    local ctx = state.controller and state.controller.session.context
    if state.controller then
      local bd = require('coagent.agent.token_breakdown').compute(state.controller)
      local fmt = require('coagent.ui.tokens').fmt_tok
      table.insert(lines, '')
      table.insert(lines, string.format('  Context breakdown (%s · %s)', tostring(bd.model), tostring(bd.harness_profile)))
      table.insert(lines, string.format('    window   %s / %s tokens (%.1f%% used%s)', fmt(bd.used), fmt(bd.window), bd.used_pct, bd.calibrated and ', API-calibrated' or ', estimated'))
      table.insert(lines, string.format('    messages %s (user %s · model %s · tools %s)', fmt(bd.messages_total), fmt(bd.segments.user_prompts), fmt(bd.segments.assistant_output), fmt(bd.segments.tool_outputs)))
      table.insert(lines, string.format('    harness  %s (prompt %s · tools %s · skills/mem %s)', fmt(bd.harness_total), fmt(bd.segments.system_prompt), fmt(bd.segments.builtin_tools + bd.segments.mcp_tools), fmt(bd.segments.skills + bd.segments.memory_files)))
      table.insert(lines, string.format('    reserve  %s compact buffer · %s free  (compact > %s)', fmt(bd.buffer), fmt(bd.free), fmt(bd.budget)))
      if bd.cache.last.available then
        table.insert(lines, string.format('    cache    %.1f%% hit (cached %s · write %s · uncached %s · out %s)', bd.cache.last.hit_pct, fmt(bd.cache.last.cached_tokens), fmt(bd.cache.last.cache_write_tokens), fmt(bd.cache.last.uncached_input), fmt(bd.cache.last.output_tokens)))
      end
      if ctx and ((ctx.elided or 0) + (ctx.dropped or 0) > 0) then
        table.insert(lines, string.format('    history  %d tokens in session; %d outputs shortened, %d old messages summarized', ctx.full or 0, ctx.elided or 0, ctx.dropped or 0))
      end
    end
    table.insert(lines, '')
    table.insert(lines, '  Exact billing: :CoagentUsage billing (' .. Usage.BILLING_URL .. ')')
    table.insert(lines, '  (cached up to 5 minutes; t visual breakdown · q to close)')
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].modifiable = false
    local width = 0
    for _, l in ipairs(lines) do
      width = math.max(width, vim.fn.strdisplaywidth(l))
    end
    local win = vim.api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = 2,
      col = math.max(0, math.floor((vim.o.columns - width - 4) / 2)),
      width = math.min(vim.o.columns - 4, width + 2),
      height = #lines,
      border = 'rounded',
      style = 'minimal',
      title = ' Copilot usage ',
      title_pos = 'center',
    })
    for _, k in ipairs({ 'q', '<Esc>' }) do
      vim.keymap.set('n', k, function()
        pcall(vim.api.nvim_win_close, win, true)
      end, { buffer = buf, nowait = true })
    end
    vim.keymap.set('n', 't', function()
      pcall(vim.api.nvim_win_close, win, true)
      M.context_breakdown()
    end, { buffer = buf, nowait = true, desc = 'Open visual token breakdown' })
  end)
end

function M.set_layout(name)
  M.view():set_layout(name)
end

--- Monthly budget lines for `/budget`.
---@return string[]
function M.month_budget_lines(c)
  local m = c:monthly()
  local b = m.budget
  local scope = '(' .. Monthly.SCOPE_NOTE .. ')'
  local out = {}
  local credits = 'month credits: '
  if b.override == false then
    credits = credits .. 'off this month'
  elseif not m.credits then
    credits = credits .. (b.credits and (Usage.format_credits(b.credits) .. ' set, but ') or '') .. 'no estimate without usage.rates'
  else
    credits = credits .. Monthly.credits_text(m.credits, b.credits) .. ' (estimate)' .. (b.override and ' [/budget month]' or '')
  end
  table.insert(out, credits .. ', since ' .. m.period.since)
  if b.tokens then
    table.insert(out, string.format('month tokens: %s / %s tokens', Usage.k(math.floor(m.tokens + 0.5)), Usage.k(b.tokens)))
  end
  table.insert(out, scope)
  return out
end

--- `/budget month <n|off|default>`: the monthly credit budget for every
--- instance and project until the month ends (stored in the month file).
function M.month_budget(c, word)
  local value
  if word == 'off' then
    value = false
  elseif word == 'default' then
    value = nil
  else
    local n, suffix = (word or ''):lower():match('^([%d%.]+)(k?)$')
    n = tonumber(n)
    if not n then
      notify('/budget month: expected credits (e.g. 1900, 1.9k), off or default', vim.log.levels.WARN)
      return
    end
    value = n * (suffix == 'k' and 1000 or 1)
  end
  local ok, err = c:set_month_budget(value)
  if not ok then
    notify('/budget month: cannot write the month file: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  local out = M.month_budget_lines(c)
  local m = c:monthly()
  if type(value) == 'number' and not m.credits then
    table.insert(out, 'No credit estimate without usage.rates: this budget applies once rates are set' .. (m.budget.tokens and '; limits.max_monthly_tokens applies meanwhile.' or '.'))
  end
  notify(table.concat(out, '\n'), type(value) == 'number' and not m.credits and vim.log.levels.WARN or nil)
end

--- `/budget [tokens|credits|session|month] <n|off|default>`: token budgets.
--- Without arguments, shows the budgets and their usage.
---@param arg string?
function M.budget(arg)
  local c = M.controller()
  local words = vim.split(vim.trim(arg or ''), '%s+', { trimempty = true })
  if #words == 0 then
    local b, u = c:budgets(), c:budget_usage()
    local function line(label, max, used, unit)
      return string.format('%s: %s', label, max and string.format('%s / %s %s', used and Usage.k(math.floor(used + 0.5)) or '?', Usage.k(max), unit) or 'none')
    end
    local out = {
      line('task tokens', b.tokens, u.tokens, 'tokens'),
      'task credits: ' .. (b.credits and string.format('%s / %s (estimate)', u.credits and Usage.format_credits(u.credits) or '?', Usage.format_credits(b.credits)) or 'none'),
      line('session tokens', b.session_tokens, u.session_tokens, 'tokens'),
    }
    vim.list_extend(out, M.month_budget_lines(c))
    table.insert(out, 'usage: /budget [tokens|credits|session|month] <n|200k|off|default>')
    notify(table.concat(out, '\n'))
    return
  end
  if words[1] == 'month' then
    return M.month_budget(c, words[2])
  end
  local kind = ({ tokens = 'tokens', credits = 'credits', session = 'session_tokens' })[words[1]]
  local value_word = kind and words[2] or words[1]
  kind = kind or 'tokens'
  local value
  if value_word == 'off' then
    value = false
  elseif value_word == 'default' then
    value = nil
  else
    local n, suffix = (value_word or ''):lower():match('^([%d%.]+)([km]?)$')
    n = tonumber(n)
    if not n then
      notify('/budget: expected a number (e.g. 200000, 200k, 1.5m), off or default', vim.log.levels.WARN)
      return
    end
    value = n * (suffix == 'k' and 1000 or suffix == 'm' and 1000000 or 1)
  end
  c:set_budget(kind, value)
  local b = c:budgets()
  notify(string.format('%s budget: %s', kind:gsub('_', ' '), b[kind] and (kind == 'credits' and Usage.format_credits(b[kind]) .. ' credits' or Usage.k(b[kind]) .. ' tokens') or 'none'))
end

--- `/route [status|mode <m>|models|recommend|eval ...|budget ...|policy|rollback|reset|apply|discard]`
--- and `:CoagentRoute`: Budget-Aware Counterfactual Model Routing control.
---@param arg string?
---@return boolean?
function M.route(arg)
  local c = M.controller()
  local ModelRouter = require('coagent.agent.model_router')
  local ModelCritic = require('coagent.agent.model_critic')
  local words = vim.split(vim.trim(arg or ''), '%s+', { trimempty = true })
  local sub = words[1] and words[1]:lower() or 'status'

  -- Shorthand mode toggles: /route off | observe | recommend | evaluate | adaptive | default
  if sub == 'off' then
    sub = 'mode'
    words = { 'mode', 'disabled' }
  elseif sub == 'default' then
    c:set_routing({ reset = true })
    c:notice('info', 'Routing reset to config default (' .. tostring(c:routing().mode) .. ').')
    return true
  elseif ModelRouter.valid_mode(sub) then
    words = { 'mode', sub }
    sub = 'mode'
  end

  if sub == 'status' then
    c:notice('info', ModelRouter.status_report(c))
    return true
  elseif sub == 'mode' then
    local mode = words[2] and words[2]:lower() or ''
    if mode == 'default' then
      c:set_routing({ reset = true })
      c:notice('info', 'Routing mode reset to config default: ' .. tostring(c:routing().mode))
      return true
    end
    local ok, err = c:set_routing({ mode = mode })
    if not ok then
      c:notice('warn', '/route mode: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Counterfactual model routing mode set to `' .. mode .. '`.')
    return true
  elseif sub == 'models' or sub == 'stats' or sub == 'profiles' then
    c:notice('info', c:get_routing_ledger():format_models_report())
    return true
  elseif sub == 'exec' or sub == 'execution' then
    local ExecRouter = require('coagent.agent.execution_router')
    local tok = words[2] and words[2]:lower() or 'status'
    if tok == 'status' then
      c:notice('info', ExecRouter.format_execution_report(c))
      return true
    elseif tok == 'on' or tok == 'off' then
      c:set_routing({ execution = { enabled = tok == 'on' } })
      c:notice('info', 'Execution routing ' .. (tok == 'on' and 'enabled' or 'disabled') .. '.')
      return true
    elseif ExecRouter.valid_objective(tok) then
      c:set_routing({ execution = { enabled = true, objective = tok } })
      c:notice('info', 'Execution routing objective set to `' .. tok .. '` (enabled).')
      return true
    end
    c:notice('warn', '/route exec: expected status | on | off | economy | balanced | quality')
    return false
  elseif sub == 'recommend' then
    c:notice('info', ModelCritic.summarize_recommendations(c:get_routing_ledger()))
    return true
  elseif sub == 'policy' then
    c:notice('info', ModelRouter.policy_report(c))
    return true
  elseif sub == 'rollback' then
    local p, err = c:get_routing_ledger():rollback_policy()
    if not p then
      c:notice('warn', '/route rollback: ' .. tostring(err))
      return false
    end
    c:notice('info', string.format('Routing policy rolled back to v%d.', p.version or 1))
    return true
  elseif sub == 'reset' then
    local p, err = c:get_routing_ledger():reset_policy()
    if not p then
      c:notice('warn', '/route reset: ' .. tostring(err))
      return false
    end
    c:notice('info', string.format('Routing policy reset (v%d; previous policy saved for /route rollback).', p.version or 1))
    return true
  elseif sub == 'budget' then
    local k = words[2] and words[2]:lower() or 'status'
    local v = words[3]
    if k == 'status' or not v then
      local bs = c:get_eval_scheduler():budget_status(c:routing(), c.session and c.session.usage_totals and c.session.usage_totals.tokens or 0)
      c:notice(
        'info',
        string.format(
          'Routing eval budget: calls %d/%s · share cap %.0f%% · tokens %d/%s · credits %.2f/%s · cooldown %d tasks',
          bs.eval_calls or 0,
          tostring(bs.max_calls or '∞'),
          (bs.share or 0.15) * 100,
          math.floor(bs.eval_tokens or 0),
          bs.max_tokens and tostring(bs.max_tokens) or '∞',
          bs.eval_credits or 0,
          bs.max_credits and tostring(bs.max_credits) or '∞',
          bs.cooldown or 2
        )
      )
      return true
    end
    local num = tonumber(v)
    if not num or num < 0 then
      c:notice('warn', '/route budget: expected a non-negative number')
      return false
    end
    local eb = {}
    if k == 'share' then
      eb.max_share = math.min(1, num)
    elseif k == 'calls' then
      eb.max_calls_per_session = math.floor(num)
    elseif k == 'tokens' then
      eb.max_tokens_per_session = math.floor(num)
    elseif k == 'credits' then
      eb.max_credits_per_session = num
    elseif k == 'cooldown' then
      eb.cooldown_tasks = math.floor(num)
    else
      c:notice('warn', '/route budget: unknown field (share | calls | tokens | credits | cooldown)')
      return false
    end
    c:set_routing({ eval_budget = eb })
    c:notice('info', string.format('Updated routing eval budget (%s = %s).', k, tostring(num)))
    return true
  elseif sub == 'apply' then
    local pr = c.pending_rescue
    if not pr or not pr.apply then
      c:notice('warn', 'No pending counterfactual rescue branch to apply.')
      return false
    end
    c.pending_rescue = nil
    local ok, err = pr.apply()
    if not ok then
      c:notice('error', 'Failed to apply rescue branch: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Applied verified rescue branch changes to live workspace.')
    return true
  elseif sub == 'discard' then
    local pr = c.pending_rescue
    if not pr then
      c:notice('warn', 'No pending counterfactual rescue branch to discard.')
      return false
    end
    c.pending_rescue = nil
    if pr.discard then
      pr.discard()
    end
    c:notice('info', 'Discarded pending counterfactual rescue branch and cleaned up worktree.')
    return true
  elseif sub == 'eval' then
    local task_id = words[2] or 'last'
    local alt_model = words[3]
    local mode_tok = words[4] and words[4]:lower() or nil
    if alt_model == 'partial' or alt_model == 'branch' or alt_model == 'rescue' or alt_model == 'control' then
      mode_tok, alt_model = alt_model, nil
    end
    local method = (mode_tok == 'partial') and 'partial' or ((mode_tok == 'branch' or mode_tok == 'rescue' or mode_tok == 'control') and 'branch' or nil)
    local purpose = mode_tok == 'rescue' and 'rescue_and_eval' or 'eval_only'
    local is_control = mode_tok == 'control'
    c:notice('info', string.format('Running counterfactual evaluation (%s, task=%s, alt=%s)...', tostring(method or 'auto'), tostring(task_id), tostring(alt_model or 'auto')))
    require('coagent.core.async').run(function()
      local res, err = c:run_counterfactual_eval({
        task_id = task_id,
        alt_model = alt_model,
        method = method,
        purpose = purpose,
        is_control = is_control,
      })
      vim.schedule(function()
        if err and not (res and res.record) then
          c:notice('warn', '/route eval: ' .. tostring(err))
          return
        end
        local rec = res and res.record
        if rec then
          c:notice(
            'info',
            string.format(
              'Counterfactual %s complete (%s): model=%s, outcome=%s, Q=%.2f, comparability=%s — %s%s',
              tostring(rec.kind),
              tostring(rec.boundary),
              tostring(rec.model_id),
              tostring(rec.outcome),
              tonumber(rec.quality) or 0,
              tostring(rec.comparability or 'exact'),
              tostring(rec.reason or ''),
              (res and res.rescue_ready) and '\nRescue candidate ready! Run `/route apply` to adopt verified changes or `/route discard` to drop.' or ''
            )
          )
        end
      end)
    end)
    return true
  end

  c:notice('warn', 'usage: /route [status | mode <disabled|observe|recommend|evaluate|adaptive> | models | recommend | eval [last|<id>] [model] [partial|branch|rescue|control] | budget | policy | rollback | reset | apply | discard]')
  return false
end

--- `/runtime [status|native|codex|antigravity|default|<id> <task>]`:
--- Inspect, switch, or run a one-off task on an official Execution Runtime.
---@param arg string?
---@param opts {range:integer[]?, open:boolean?}?
---@return boolean?
function M.runtime(arg, opts)
  opts = opts or {}
  local c = M.controller()
  local Runtime = require('coagent.runtime')
  local raw = vim.trim(arg or '')
  if raw == 'status' then
    local lines = { 'Execution Runtimes (active: ' .. tostring(c:runtime_id()) .. '):' }
    for _, st in ipairs(c:runtime_status()) do
      local flag = st.active and '* ' or '  '
      local avail = st.held and 'HELD' or (st.available and 'available' or 'unavailable')
      local ver = st.version and (' ' .. st.version) or ''
      local caps = st.capabilities or {}
      local cap_note = string.format(
        'streaming=%s approvals=%s readonly=%s billing=%s',
        tostring(caps.streaming == true),
        tostring(caps.approval_events == true),
        tostring(caps.readonly_enforcement == true),
        tostring(st.billing_unit or 'unknown')
      )
      local extra = st.session_id and (' session=' .. tostring(st.session_id):sub(1, 14)) or ''
      local reason = st.reason and (' — ' .. tostring(st.reason)) or ''
      table.insert(lines, string.format('%s%-12s [%s%s] (%s)%s%s', flag, st.id, avail, ver, cap_note, extra, reason))
    end
    c:notice('info', table.concat(lines, '\n'))
    return true
  end

  if raw == '' then
    local statuses = c:runtime_status()
    local items = {}
    for _, st in ipairs(statuses) do
      table.insert(items, st)
    end
    vim.ui.select(items, {
      prompt = 'Execution Runtime (active: ' .. tostring(c:runtime_id()) .. ')',
      format_item = function(st)
        local group = st.id == 'native' and 'Native' or 'External'
        local state_str = st.held and 'HELD' or (st.available and ('available' .. (st.version and (' ' .. st.version) or '')) or 'unavailable')
        local mark = st.active and '* ' or '  '
        return string.format('%s[%-8s] %-12s (%s) — %s', mark, group, st.id, state_str, tostring(st.label or st.id))
      end,
    }, function(choice)
      if not choice then
        return
      end
      local ok, err = c:set_runtime(choice.id)
      if not ok then
        c:notice('warn', '/runtime: ' .. tostring(err))
      else
        c:notice('info', choice.id == 'native'
          and 'Execution runtime set to: native (coagent native harness / CopilotChat).'
          or string.format(
            'Execution runtime set to: %s (%s). Note: prompts, bounded Ledger digest, and direct read access to workspace `%s` are sent to/accessible by this official external runtime.',
            choice.id,
            tostring(choice.label or choice.id),
            tostring(c.ws and c.ws.root or vim.fn.getcwd())
          ))
      end
    end)
    return true
  end

  local first, rest = raw:match('^(%S+)%s*(.*)$')
  first = (first or ''):lower()
  rest = vim.trim(rest or '')

  if first == 'default' then
    local ok, err = c:set_runtime(nil)
    if not ok then
      c:notice('warn', '/runtime: ' .. tostring(err))
      return false
    end
    c:notice('info', 'Execution runtime reset to config default: ' .. tostring(c:runtime_id()))
    return true
  end

  if Runtime.get(first) then
    if rest == '' then
      local ok, err = c:set_runtime(first)
      if not ok then
        c:notice('warn', '/runtime: ' .. tostring(err))
        return false
      end
      local st = Runtime.probe(first, c.config)
      c:notice('info', first == 'native'
        and 'Execution runtime set to: native (coagent native harness / CopilotChat).'
        or string.format(
          'Execution runtime set to: %s (%s). Note: prompts, bounded Ledger digest, and direct workspace access to `%s` are handled by this official external runtime.',
          first,
          tostring(st.label or first),
          tostring(c.ws and c.ws.root or vim.fn.getcwd())
        ))
      return true
    end
    -- One-off execution on `<runtime> <task>` without changing session default
    if opts.open then
      track_editor()
      capture_selection(opts.range)
      M.view():open()
    end
    c.source = source()
    local sel = state.selection
    state.selection = nil
    local text = rest
    if sel and opts.range and not text:find('#selection', 1, true) then
      text = text .. ' #selection'
    end
    local ok, err = c:submit(text, {
      runtime = first,
      source = c.source,
      selection = sel,
      input = '/runtime ' .. raw,
    })
    if not ok then
      c:notice('warn', '/runtime ' .. first .. ': ' .. tostring(err))
      return false
    end
    return true
  end

  c:notice('warn', 'usage: /runtime [status | native | codex | antigravity | default | <id> <task>]')
  return false
end

--- `/graph` and `:CoagentGraph`: Task Graph Engine & Task Director controls.
---@param arg string?
---@return boolean?
function M.graph(arg)
  local c = M.controller()
  local TaskDirector = require('coagent.agent.task_director')
  local TaskGraph = require('coagent.agent.task_graph')
  local raw = vim.trim(arg or '')
  local words = vim.split(raw, '%s+', { trimempty = true })
  local sub = words[1] and words[1]:lower() or 'status'

  local function set_graph_cfg(patch)
    c.session.graph_cfg = c.session.graph_cfg or {}
    for k, v in pairs(patch) do
      c.session.graph_cfg[k] = v
    end
    c.events:emit('graph', c.graph_engine and c.graph_engine:status() or nil)
    c:save()
  end

  if sub == 'status' then
    local gcfg = TaskDirector.graph_config(c)
    local st = c.graph_engine and c.graph_engine:status() or nil
    if st and st.text then
      c:notice('info', st.text .. string.format('\nConfig: enabled=%s · mode=%s · max_nodes=%d · max_replans=%d', tostring(gcfg.enabled), tostring(gcfg.mode), gcfg.max_nodes, gcfg.max_replans))
    else
      c:notice('info', string.format('No active Task Graph. Config: enabled=%s · mode=%s · max_nodes=%d · max_node_attempts=%d · max_replans=%d\nUse `/graph on`, `/graph mode review`, `/graph <task>`, or `/graph research <goal>`.', tostring(gcfg.enabled), tostring(gcfg.mode), gcfg.max_nodes, gcfg.max_node_attempts, gcfg.max_replans))
    end
    return true
  elseif sub == 'on' then
    set_graph_cfg({ enabled = true })
    c:notice('info', 'Task Graph enabled for this session (mode: ' .. tostring(TaskDirector.graph_config(c).mode) .. ').')
    return true
  elseif sub == 'off' then
    set_graph_cfg({ enabled = false })
    c:notice('info', 'Task Graph disabled for this session (back to standard Agent Loop).')
    return true
  elseif sub == 'default' then
    c.session.graph_cfg = nil
    c.events:emit('graph', c.graph_engine and c.graph_engine:status() or nil)
    c:save()
    local gcfg = TaskDirector.graph_config(c)
    c:notice('info', string.format('Task Graph reset to config default (enabled=%s, mode=%s).', tostring(gcfg.enabled), tostring(gcfg.mode)))
    return true
  elseif sub == 'mode' then
    local m = words[2] and words[2]:lower() or ''
    if not TaskDirector.valid_mode(m) or m == '' then
      c:notice('warn', '/graph mode: expected auto | review | off')
      return false
    end
    set_graph_cfg({ mode = m, enabled = m ~= 'off' })
    c:notice('info', 'Task Graph mode set to `' .. m .. '`.')
    return true
  elseif sub == 'approve' then
    local ok, err = c.graph_engine:approve(true)
    if not ok then
      c:notice('warn', '/graph approve: ' .. tostring(err))
      return false
    end
    return true
  elseif sub == 'reject' then
    local ok, err = c.graph_engine:approve(false)
    if not ok then
      c:notice('warn', '/graph reject: ' .. tostring(err))
      return false
    end
    return true
  elseif sub == 'stop' then
    local ok, err = c.graph_engine:stop('stopped by user')
    if not ok then
      c:notice('warn', '/graph stop: ' .. tostring(err))
      return false
    end
    return true
  elseif sub == 'resume' then
    local act = words[2] and words[2]:lower() or nil
    if act and act ~= 'retry' and act ~= 'skip' then
      c:notice('warn', '/graph resume: optional argument must be retry | skip')
      return false
    end
    local ok, err = c.graph_engine:resume({ action = act })
    if not ok then
      c:notice('warn', '/graph resume: ' .. tostring(err))
      return false
    end
    return true
  elseif sub == 'replan' then
    local note = raw:match('^%S+%s+(.+)$')
    local ok, err = c.graph_engine:replan(note)
    if not ok then
      c:notice('warn', '/graph replan: ' .. tostring(err))
      return false
    end
    return true
  elseif sub == 'edit' then
    local r = c.graph_engine and c.graph_engine:run()
    if not (r and r.graph) then
      c:notice('warn', '/graph edit: no active Task Graph to edit')
      return false
    end
    local inline = raw:match('^%S+%s+(.+)$')
    if inline and vim.trim(inline) ~= '' then
      local ok, err = c.graph_engine:apply_edited_graph(inline)
      if not ok then
        c:notice('warn', '/graph edit: ' .. tostring(err))
        return false
      end
      c:notice('info', 'Task Graph updated to revision ' .. tostring(r.graph.revision) .. '.')
      return true
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = 'acwrite'
    vim.bo[buf].filetype = 'json'
    vim.api.nvim_buf_set_name(buf, 'coagent://graph/' .. tostring(r.graph.graph_id))
    local encoded = vim.json.encode(r.graph)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(encoded, '\n', { plain = true }))
    vim.api.nvim_create_autocmd('BufWriteCmd', {
      buffer = buf,
      callback = function()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
        local ok, err = c.graph_engine:apply_edited_graph(text)
        if ok then
          vim.bo[buf].modified = false
          c:notice('info', 'Task Graph updated (saved). Run `/graph approve` to execute.')
        else
          c:notice('warn', '/graph edit: ' .. tostring(err))
        end
      end,
    })
    vim.cmd('split')
    vim.api.nvim_win_set_buf(0, buf)
    c:notice('info', 'Editing Task Graph JSON in scratch buffer. Save (`:w`) to validate & apply.')
    return true
  elseif sub == 'research' then
    local goal = raw:match('^%S+%s+(.+)$')
    if not goal or vim.trim(goal) == '' then
      c:notice('warn', '/graph research <goal>: provide a research goal')
      return false
    end
    local g = TaskGraph.research_template(vim.trim(goal), {
      require_approval = TaskDirector.mode(c) == 'review',
    })
    local ok, err = c.graph_engine:start(g, {
      mode = TaskDirector.mode(c),
      original_request = vim.trim(goal),
    })
    if not ok then
      c:notice('warn', '/graph research: ' .. tostring(err))
      return false
    end
    return true
  end

  -- Otherwise treat `/graph <task>` as a one-shot Task Graph run
  c:submit(raw, { force_graph = true })
  return true
end

--- Panel width: "60" (columns), "50%", "+10", "-10" or "reset" (back to
--- `ui.width`). Without an argument, shows the current width.
---@param spec string?
function M.set_width(spec)
  local v = M.view()
  spec = vim.trim(spec or '')
  if spec == '' then
    local w = v:visible() and v.wins.layout ~= 'float' and vim.api.nvim_win_get_width(v.wins.panel) or require('coagent.ui.layout').panel_width(config.options.ui)
    notify(string.format('panel width %d of %d columns (%d%%). :CoagentWidth N | N%% | +N | -N | reset', w, vim.o.columns, math.floor(w / vim.o.columns * 100 + 0.5)))
    return
  end
  local ok, err = v:set_width(spec)
  if not ok then
    notify('CoagentWidth: ' .. tostring(err), vim.log.levels.WARN)
  end
end

--- winbar expression entry point
function M.winbar()
  return state.view and state.view:bar() or ''
end

--- `/viz [status|on|off|default|start|stop|open [path]|list|selection [plot_id]]`:
--- PlotScope interactive visualization server controls (zero LLM requests).
---@param arg string?
---@return boolean ok
function M.viz(arg)
  return require('coagent.agent.plotscope').command(M.controller(), arg)
end

--- Register an extra tool (see lua/coagent/tools/init.lua for the shape).
function M.register_tool(tool)
  table.insert(state.extra_tools, tool)
  if state.controller then
    state.controller.registry:register(tool)
  end
end

--- Reset all state (tests).
function M._reset()
  pcall(function() require('coagent.agent.config_overlay').reset() end)
  require('coagent.ui.layout').size = nil
  pcall(vim.fn.delete, vim.fn.stdpath('state') .. '/coagent/ui_size.json')
  local inline = package.loaded['coagent.ui.inline']
  if inline and inline.active then
    inline.active:close()
  end
  if state.view then
    state.view:destroy()
  end
  if state.controller then
    state.controller:dispose()
  end
  if state.unnotify then
    state.unnotify()
    state.unnotify = nil
  end
  require('coagent.agent.ledger')._reset()
  require('coagent.agent.archive')._reset()
  require('coagent.agent.plotscope')._reset()
  state.view, state.controller, state.backend, state.store = nil, nil, nil, nil
  state.selection, state.extra_tools = nil, {}
end

return M
