--- Slash commands typed in the input panel ("/compact", "/model", ...).
---
--- A prompt whose first word is "/name" runs a command instead of reaching the
--- model. "//text" sends "/text" literally. Text such as "/etc/hosts is wrong"
--- (first word is not a plain command name) is sent as a normal prompt.
--- Prompt templates (/explain, /fix, user `prompts`) are commands too; a
--- built-in command wins over a template of the same name.
local M = {}

local function app()
  return require('coagent')
end

local function notice(level, text)
  app().controller():notice(level, text)
end

local ROLES = { 'builder', 'critic', 'gate', 'supervisor', 'director', 'task_director', 'lead', 'worker_strong', 'explorer', 'advisor', 'strong', 'refresh' }

---@class Coagent.SlashCommand
---@field name string
---@field args string? usage hint for the argument
---@field desc string
---@field complete (string[]|fun():string[])? argument candidates
---@field template boolean? a prompt template
---@field run fun(arg:string):boolean?, table?

---@type Coagent.SlashCommand[]
M.COMMANDS = {
  {
    name = 'help',
    desc = 'List slash commands',
    run = function()
      notice('info', M.help_text())
    end,
  },
  {
    name = 'compact',
    args = '[summary]',
    desc = 'Shorten old tool outputs now (local, no request); summary = 1 request',
    complete = { 'summary' },
    run = function(arg)
      if arg ~= '' and arg ~= 'summary' then
        notice('error', '/compact: unknown argument "' .. arg .. '" (use /compact or /compact summary)')
        return false
      end
      local ok, err = app().controller():compact({ summary = arg == 'summary' })
      if not ok then
        notice('warn', '/compact: ' .. tostring(err))
      end
    end,
  },
  {
    name = 'plan',
    args = '[task|approve|discard]',
    desc = 'Plan first: investigate read-only, then approve / revise / discard the plan',
    complete = { 'approve', 'discard' },
    run = function(arg)
      return app().plan(arg)
    end,
  },
  {
    name = 'go',
    args = '<task>',
    desc = 'Run a task without the plan phase (with plan.default = true)',
    run = function(arg)
      return app().go(arg)
    end,
  },
  {
    name = 'strong',
    args = '<task>',
    desc = 'Run one task with the strong model (roles.strong_model / advisor model) as the builder',
    run = function(arg)
      return app().strong(arg)
    end,
  },
  {
    name = 'supervision',
    args = '[light|standard|strict|default]',
    desc = 'How closely the advisor supervises the builder (checkpoints)',
    complete = { 'light', 'standard', 'strict', 'default' },
    run = function(arg)
      return app().supervision(arg)
    end,
  },
  {
    name = 'finalcheck',
    args = '[off|gate|critic|critic_loop|status|resume|default] [task]',
    desc = 'How a result is checked before a task finishes: quality gate, one-shot critic, or independent iterative review loop',
    complete = { 'off', 'gate', 'critic', 'critic_loop', 'status', 'resume', 'default' },
    run = function(arg)
      return app().finalcheck(arg)
    end,
  },
  {
    name = 'supervise',
    args = '[on|off|default|task]',
    desc = 'Autonomous goal supervisor: continues premature stops, re-reviews judge blocks, guides limit auto-resumes',
    complete = { 'on', 'off', 'default' },
    run = function(arg)
      return app().supervise(arg)
    end,
  },
  {
    name = 'director',
    args = '[on|off|auto|review|default|approve|edit|skip|discard|task]',
    desc = 'Prompt Director: clarify intent & assemble a read-only Task Spec before Lead/Builder runs',
    complete = { 'on', 'off', 'auto', 'review', 'default', 'approve', 'edit', 'skip', 'discard' },
    run = function(arg)
      return app().director(arg)
    end,
  },
  {
    name = 'research',
    args = '[on|off|default|init|refresh|audit|normalize|mode|rq|plan|analyze|review|status|next|report|loop ...]',
    desc = 'Research Mode: repository onboarding (init/refresh), knowledge/experiment audit & normalization, research skills, Evidence Ledger & bounded loop',
    complete = { 'on', 'off', 'default', 'init', 'refresh', 'audit', 'normalize', 'mode', 'rq', 'plan', 'analyze', 'review', 'status', 'next', 'report', 'loop' },
    run = function(arg)
      return app().research(arg)
    end,
  },
  {
    name = 'learn',
    args = '[sessions] [focus]',
    desc = 'Distill durable lessons from this session (or recent sessions) into AGENTS.override.md/AGENTS.md, skills, ledger, or rules (1 request, reviewed before saving)',
    complete = { 'sessions' },
    run = function(arg)
      return app().learn(arg)
    end,
  },
  {
    name = 'skills',
    args = '[enable|disable <name>|reload|extract [user|repo] [focus]]',
    desc = 'List Agent Skills (user / repo); enable or disable one; extract drafts from how you work (1 request)',
    complete = { 'enable', 'disable', 'reload', 'extract' },
    run = function(arg)
      return app().skills(arg)
    end,
  },
  {
    name = 'skill',
    args = '<name> [task]',
    desc = 'Use a skill for a task (its instructions are attached)',
    complete = function()
      local ok, c = pcall(app().controller)
      return ok and c and c.skills and c.skills:names() or {}
    end,
    run = function(arg)
      return app().use_skill(arg)
    end,
  },
  {
    name = 'exp',
    args = '[show|diff|note|compare|manifest|reproduce|archive|run|watch|unwatch ...]',
    desc = 'Experiment log: table, details, diff, manifest, isolated reproduce, archive, notes, Markdown comparison (local, no request)',
    complete = { 'show', 'diff', 'note', 'compare', 'manifest', 'reproduce', 'archive', 'run', 'watch', 'unwatch' },
    run = function(arg)
      local ok = app().exp(arg)
      return ok
    end,
  },
  {
    name = 'viz',
    args = '[status|on|off|default|start|stop|open [path]|list|selection [plot_id]]',
    desc = 'PlotScope interactive visualization server (local, no request): status, toggle tools, start/stop, open file, list, inspect selection',
    complete = { 'status', 'on', 'off', 'default', 'start', 'stop', 'open', 'list', 'selection' },
    run = function(arg)
      return app().viz(arg)
    end,
  },
  {
    name = 'ledger',
    args = '[init|audit|exclude|search|consolidate|check|refresh|note|decision|update|review|log|open|bundle|info ...]',
    desc = 'Project ledger & repository intelligence: open, init [--audit], audit [--local|--deep], exclude, search, consolidate [list|CON-NNN], check, refresh',
    complete = function()
      return require('coagent').LEDGER_ARGS
    end,
    run = function(arg)
      local ok = app().ledger(arg)
      return ok
    end,
  },
  {
    name = 'delegate',
    args = '<kind> [all] [instruction] | list | open | cancel | detach',
    desc = 'Bundle a subtask for another chat you operate (analyze / implement / fix / review)',
    complete = function()
      return require('coagent').delegate_args()
    end,
    run = function(arg)
      local ok = app().delegate(arg)
      return ok
    end,
  },
  {
    name = 'receive',
    args = '[id] [paste|clipboard|files]',
    desc = 'Import the result of a delegated subtask (pasted text, downloaded files)',
    complete = { 'paste', 'clipboard', 'files' },
    run = function(arg)
      local ok = app().receive(arg)
      return ok
    end,
  },
  {
    name = 'loop',
    args = '[interval] [xN] <prompt|/command> | stop | now',
    desc = 'Run a prompt again and again: every interval (30m, 2h), or self-paced by the agent without one',
    complete = { 'stop', 'now', '10m', '30m', '1h' },
    run = function(arg)
      return app().loop(arg)
    end,
  },
  {
    name = 'new',
    args = '[default] [task]',
    desc = 'Start a new session (keeps model, roles, final check, mode; default = from the config) and send the task in it',
    complete = { 'default' },
    run = function(arg)
      return app().new_session(arg)
    end,
  },
  {
    name = 'runtime',
    args = '[status|native|codex|antigravity|default|<id> <task>]',
    desc = 'Execution runtime: switch (native/codex/antigravity), inspect status, or run a one-off task on a runtime',
    complete = { 'status', 'native', 'codex', 'antigravity', 'default' },
    run = function(arg)
      return app().runtime(arg)
    end,
  },
  {
    name = 'model',
    args = '[role|refresh]',
    desc = 'Pick runtime & model (role: builder | critic | gate | supervisor | director | task_director | lead | strong | explorer | advisor | refresh)',
    complete = ROLES,
    run = function(arg)
      if arg ~= '' and not vim.tbl_contains(ROLES, arg) then
        notice('error', '/model: unknown role "' .. arg .. '" (' .. table.concat(ROLES, ' | ') .. ')')
        return false
      end
      return app().select_model(arg ~= '' and arg or nil)
    end,
  },
  {
    name = 'settings',
    desc = 'Open interactive single-screen settings & feature toggle dashboard (Prompt Director, Supervisor, Final Check, Research, Graph, Routing, ...)',
    run = function()
      app().settings()
      return true
    end,
  },
  {
    name = 'route',
    args = '[status|mode <disabled|observe|recommend|evaluate|adaptive>|models|recommend|eval|budget|policy|rollback|reset]',
    desc = 'Budget-aware counterfactual model routing (status, mode, model stats, recommendations, eval, policy)',
    complete = { 'status', 'mode', 'disabled', 'observe', 'recommend', 'evaluate', 'adaptive', 'models', 'eval', 'budget', 'policy', 'rollback', 'reset', 'apply', 'discard' },
    run = function(arg)
      return app().route(arg)
    end,
  },
  {
    name = 'graph',
    args = '[status|on|off|default|mode <auto|review|off>|approve|reject|edit|stop|resume [retry|skip]|replan [note]|research <goal>|<task>]',
    desc = 'Evidence-driven Task Graph Engine & Task Director controls',
    complete = { 'status', 'on', 'off', 'default', 'mode', 'auto', 'review', 'approve', 'reject', 'edit', 'stop', 'resume', 'replan', 'research' },
    run = function(arg)
      return app().graph(arg)
    end,
  },
  {
    name = 'mode',
    args = '[mode]',
    desc = 'Permission mode: supervised | readonly | auto | judge',
    complete = { 'supervised', 'readonly', 'auto', 'judge' },
    run = function(arg)
      app().set_mode(arg)
    end,
  },
  {
    name = 'harness',
    args = '[standard|compact|minimal|default|+feat|-feat ...]',
    desc = 'Harness profile & feature toggles: standard | compact | minimal | default | +lsp | -todo | ...',
    complete = {
      'standard', 'compact', 'minimal', 'default',
      '+fs', '-fs', '+lsp', '-lsp', '+background', '-background',
      '+experiments', '-experiments', '+todo', '-todo', '+delegate', '-delegate',
      '+ledger', '-ledger', '+recall', '-recall', '+skills', '-skills',
      '+meter', '-meter', 'prompt_style',
    },
    run = function(arg)
      return app().set_harness(arg)
    end,
  },
  {
    name = 'judge',
    args = '[log [n]|clear|blocked|allow [n]|resume]',
    desc = 'Judge mode: decisions (log), forget verdicts (clear), commands sent back to the agent (blocked, allow n), resume sending back',
    complete = { 'log', 'clear', 'blocked', 'allow', 'resume' },
    run = function(arg)
      return app().judge(arg)
    end,
  },
  {
    name = 'terminal',
    args = '[attach|detach|status]',
    desc = 'Run commands in your own :terminal (ssh / conda env prepared there)',
    complete = { 'attach', 'detach', 'status' },
    run = function(arg)
      return app().terminal(arg)
    end,
  },
  {
    name = 'roles',
    args = '[preset]',
    desc = 'Model roles preset: single | advisor | explorers | full | lead',
    complete = { 'single', 'advisor', 'explorers', 'full', 'lead' },
    run = function(arg)
      app().set_roles(arg)
    end,
  },
  {
    name = 'effort',
    args = '<level|off|default> [role]',
    desc = 'Reasoning effort: minimal | low | medium | high (more tokens), off, default',
    complete = { 'minimal', 'low', 'medium', 'high', 'off', 'default' },
    run = function(arg)
      return app().set_effort(arg)
    end,
  },
  {
    name = 'usage',
    args = '[context|billing]',
    desc = 'Copilot quota, token usage and context (context: visual token breakdown; billing: GitHub billing page)',
    complete = { 'context', 'tokens', 'billing' },
    run = function(arg)
      app().usage(arg)
    end,
  },
  {
    name = 'context',
    desc = 'Visual context window & token breakdown (user prompts, model output, tools, harness, prompt cache)',
    run = function()
      app().context_breakdown()
    end,
  },
  {
    name = 'tokens',
    desc = 'Alias for /context: visual token & prompt cache breakdown',
    run = function()
      app().context_breakdown()
    end,
  },
  {
    name = 'preview',
    args = '[on|off|split|float]',
    desc = 'Toggle rich Markdown rendering (tables, headings, code frames) in the panel, or open the response in a split/float preview',
    complete = { 'on', 'off', 'split', 'float' },
    run = function(arg)
      return app().preview(arg)
    end,
  },
  {
    name = 'budget',
    args = '[tokens|credits|session|month] <n|200k|off|default>',
    desc = 'Token budgets for this session, and the monthly credit budget (pause when reached)',
    complete = { 'tokens', 'credits', 'session', 'month', 'off', 'default' },
    run = function(arg)
      app().budget(arg)
    end,
  },
  {
    name = 'config',
    args = '[load <path>|unload|reload|status|get|set|unset|edit|path ...]',
    desc = 'Project configuration overlay (load/unload/reload/status) and persistent settings (get/set/unset/edit/path)',
    complete = { 'load', 'unload', 'reload', 'status', 'get', 'set', 'unset', 'edit', 'path' },
    complete_arg = function(sub, argp)
      if sub == 'load' then
        local ok_c, c = pcall(app().controller)
        local ws_root = ok_c and c and c.ws and c.ws.root or vim.fn.getcwd()
        return require('coagent.agent.config_overlay').complete_paths(ws_root, argp)
      end
      return {}
    end,
    run = function(arg)
      return app().config_cmd(arg)
    end,
  },
  {
    name = 'update-config',
    args = '<request>',
    desc = 'Change settings in plain words: the model proposes, you apply or cancel (1 request)',
    run = function(arg)
      return app().update_config(arg)
    end,
  },
  {
    name = 'width',
    args = '[N|N%|+N|-N|reset]',
    desc = 'Panel width (remembered; also < / > in the panel)',
    complete = { '40%', '50%', '60%', '+10', '-10', 'reset' },
    run = function(arg)
      app().set_width(arg)
    end,
  },
  {
    name = 'changes',
    desc = 'Files changed in this session',
    run = function()
      app().changes()
    end,
  },
  {
    name = 'diff',
    desc = 'Diff of all session changes',
    run = function()
      app().diff()
    end,
  },
  {
    name = 'format',
    args = '[changed|file]',
    desc = 'Format files the agent changed (changed: only its lines, default)',
    complete = { 'changed', 'file' },
    run = function(arg)
      app().format(arg)
    end,
  },
  {
    name = 'rewind',
    desc = 'Rewind code and/or conversation to before a past prompt',
    run = function()
      app().rewind()
    end,
  },
  {
    name = 'review',
    args = '[session|uncommitted|staged|base <branch>|commit <sha>|fix [n ...]] [focus] [-- paths]',
    desc = 'Code review of a diff (1 request; findings in quickfix); no argument with an edit pending: its hunks',
    complete = { 'session', 'uncommitted', 'staged', 'base', 'commit', 'fix' },
    run = function(arg)
      return app().code_review(arg)
    end,
  },
  {
    name = 'rules',
    args = '[add <words...> | remove <n>]',
    desc = 'Command prefix rules of this project (commands starting with them run without asking)',
    complete = { 'add', 'remove' },
    run = function(arg)
      return app().rules(arg)
    end,
  },
  {
    name = 'sessions',
    desc = 'Load a saved session',
    run = function()
      app().sessions()
    end,
  },
  {
    name = 'resume',
    desc = 'Continue a paused task (after a limit: with fresh counters)',
    run = function()
      app().resume()
    end,
  },
  {
    name = 'stop',
    desc = 'Stop the running task (and background processes)',
    run = function()
      app().stop()
    end,
  },
  {
    name = 'queue',
    args = '[clear]',
    desc = 'Messages queued while the agent works (clear: discard them)',
    complete = { 'clear' },
    run = function(arg)
      if arg == 'clear' then
        if app().clear_queue() == 0 then
          notice('info', 'No queued messages.')
        end
        return
      elseif arg ~= '' then
        notice('error', '/queue: unknown argument "' .. arg .. '" (use /queue or /queue clear)')
        return false
      end
      local list = app().controller():queued()
      if #list == 0 then
        notice('info', 'No queued messages. While the agent works, messages you send wait here and reach it at the next step.')
        return
      end
      local lines = { string.format('Queued messages (%d), sent at the next step boundary:', #list) }
      for i, q in ipairs(list) do
        table.insert(lines, string.format('  %d. %s', i, (q.input:gsub('\n', ' '))))
      end
      table.insert(lines, '/queue clear discards them; <C-c> in the input moves them back into the input.')
      notice('info', table.concat(lines, '\n'))
    end,
  },
  {
    name = 'processes',
    desc = 'Watch, open the log of, or stop background processes',
    run = function()
      app().processes()
    end,
  },
  {
    name = 'clear',
    desc = 'Clear the input',
    run = function()
      return true, { history = false }
    end,
  },
}

local by_name = {}
for _, c in ipairs(M.COMMANDS) do
  by_name[c.name] = c
end

--- Prompt templates as commands (from the user config, read each time so
--- changes made by setup() apply at once).
---@return Coagent.SlashCommand[]
function M.template_commands()
  local out = {}
  for _, t in ipairs(require('coagent.agent.templates').list()) do
    if not by_name[t.key] then
      table.insert(out, {
        name = t.key,
        args = '[text]',
        desc = t.description .. ((t.mode == 'readonly' and not t.description:find('read%-only')) and ' (read-only)' or ''),
        template = true,
        run = function(arg)
          return app().run_template(t.key, arg)
        end,
      })
    end
  end
  return out
end

--- Built-in commands followed by template commands.
---@return Coagent.SlashCommand[]
function M.commands()
  return vim.list_extend(vim.list_slice(M.COMMANDS), M.template_commands())
end

---@param name string
---@return Coagent.SlashCommand?
function M.get(name)
  if by_name[name] then
    return by_name[name]
  end
  for _, c in ipairs(M.template_commands()) do
    if c.name == name then
      return c
    end
  end
end

--- `#selection /explain why` (references typed before a template command,
--- e.g. after `:'<,'>Coagent` put "#selection " in the input) runs the
--- template with the references moved after the text.
---@param text string
---@return {kind:'command', name:string, arg:string}?
function M.parse_template_after_refs(text)
  local lead, rest = {}, text
  while true do
    local tok, after = rest:match('^(#%a+[^%s]*)%s+(.*)$')
    if not tok then
      break
    end
    table.insert(lead, tok)
    rest = after
  end
  if #lead == 0 then
    return nil
  end
  local p = M.parse(rest)
  local cmd = p.kind == 'command' and M.get(p.name)
  if cmd and cmd.template then
    return { kind = 'command', name = p.name, arg = vim.trim(p.arg .. ' ' .. table.concat(lead, ' ')) }
  end
end

--- Classify an input text.
---@param text string
---@return {kind:'text', text:string}|{kind:'command', name:string, arg:string}
function M.parse(text)
  if text:sub(1, 2) == '//' then
    return { kind = 'text', text = text:sub(2) }
  end
  local name, rest = text:match('^/(%a[%w_-]*)(.*)$')
  if name and (rest == '' or rest:match('^%s')) then
    return { kind = 'command', name = name, arg = vim.trim(rest) }
  end
  return { kind = 'text', text = text }
end

--- Run a parsed command. The return value follows the input's on_submit
--- contract: false keeps the text in the input (e.g. unknown command).
---@param p {name:string, arg:string}
---@return boolean ok, table? opts {history:boolean?}
function M.run(p)
  local cmd = M.get(p.name)
  if not cmd then
    notice('error', 'Unknown command /' .. p.name .. ' (not sent to the model). /help lists commands; start with // to send a literal "/".')
    return false
  end
  local ok, res, opts = pcall(cmd.run, p.arg)
  if not ok then
    notice('error', '/' .. p.name .. ': ' .. tostring(res))
    return false
  end
  if res == false then
    return false
  end
  return true, opts
end

function M.help_text()
  local lines = { 'Slash commands (type / in the input; //text sends "/text"):' }
  for _, c in ipairs(M.COMMANDS) do
    local usage = '/' .. c.name .. (c.args and (' ' .. c.args) or '')
    table.insert(lines, string.format('  %-20s %s', usage, c.desc))
  end
  local tpls = M.template_commands()
  if #tpls > 0 then
    table.insert(lines, 'Prompt templates (prepended to your text; #selection or #buffer by default):')
    for _, c in ipairs(tpls) do
      table.insert(lines, string.format('  %-20s %s', '/' .. c.name .. ' ' .. c.args, c.desc))
    end
  end
  return table.concat(lines, '\n')
end

------------------------------------------------------------------------------
-- Completion
------------------------------------------------------------------------------

--- Completion candidates for the text before the cursor on the first line.
---@param before string
---@return integer? start 0-based byte column the candidates replace from
---@return table[] items complete-items
function M.complete(before)
  local prefix = before:match('^/([%w_-]*)$')
  if prefix then
    local items = {}
    for _, c in ipairs(M.commands()) do
      if vim.startswith(c.name, prefix) then
        table.insert(items, { word = '/' .. c.name, abbr = '/' .. c.name .. (c.args and (' ' .. c.args) or ''), menu = c.desc })
      end
    end
    return 0, items
  end
  local name, argp = before:match('^/(%a[%w_-]*)%s+(%S*)$')
  local cmd = name and M.get(name)
  if cmd and cmd.complete then
    local items = {}
    local cands = type(cmd.complete) == 'function' and cmd.complete() or cmd.complete
    for _, a in ipairs(cands) do
      if vim.startswith(a, argp) then
        table.insert(items, { word = a, menu = '/' .. name })
      end
    end
    return #before - #argp, items
  end
  local name2, sub2, argp2 = before:match('^/(%a[%w_-]*)%s+(%S+)%s+(%S*)$')
  local cmd2 = name2 and M.get(name2)
  if cmd2 and type(cmd2.complete_arg) == 'function' then
    local items = {}
    for _, a in ipairs(cmd2.complete_arg(sub2, argp2) or {}) do
      if vim.startswith(a, argp2) then
        table.insert(items, { word = a, menu = '/' .. name2 .. ' ' .. sub2 })
      end
    end
    return #before - #argp2, items
  end
  return nil, {}
end

local function before_cursor()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  return (vim.api.nvim_get_current_line()):sub(1, col), row
end

local function ui_opt(name)
  return require('coagent.config').options.ui[name] ~= false
end

--- `#reference` names for a "#word" ending at the cursor (after whitespace
--- or at the start of the line).
---@param before string
---@return integer? start, table[] items
function M.complete_reference(before)
  local hash, base = before:match('()#(%a*)$')
  if not hash or (hash > 1 and not before:sub(hash - 1, hash - 1):match('%s')) then
    return nil, {}
  end
  local refs = require('coagent.agent.context').REFERENCES
  local names = vim.tbl_keys(refs)
  table.sort(names)
  local items = {}
  local docs = require('coagent.agent.documents').enabled()
  local ok_c, ctrl = pcall(app().controller)
  local viz = require('coagent.agent.plotscope').enabled(nil, ok_c and ctrl and ctrl.session or nil, ok_c and ctrl and ctrl.ws and ctrl.ws.root or nil)
  for _, n in ipairs(names) do
    if vim.startswith(n, base) and (n ~= 'docimage' or docs) and (n ~= 'viz' or viz) then
      local takes_arg = n == 'file' or n == 'url' or n == 'gitdiff' or n == 'image' or n == 'docimage' or n == 'viz'
      local colon = n == 'file' or n == 'url' or n == 'docimage'
      table.insert(items, { word = '#' .. n .. (colon and ':' or ''), abbr = '#' .. n .. (takes_arg and ':' or ''), menu = refs[n] })
    end
  end
  return hash - 1, items
end

--- Candidates for the input buffer: /commands (first line), #references or @paths.
---@param before string
---@param row integer
---@param auto boolean? typing (respects ui.slash_complete / ui.mention_complete)
---@return integer? start, table[] items
function M.input_complete(before, row, auto)
  if row == 1 and (not auto or ui_opt('slash_complete')) then
    local start, items = M.complete(before)
    if start then
      return start, items
    end
  end
  if not auto or ui_opt('mention_complete') then
    local rstart, refs = M.complete_reference(before)
    if rstart then
      return rstart, refs
    end
    local ok, c = pcall(app().controller)
    if ok and c and c.ws then
      return require('coagent.ui.mention').complete(before, c.ws)
    end
  end
  return nil, {}
end

--- 'omnifunc' for the input buffer (<C-x><C-o>).
function M.omnifunc(findstart, base)
  local before, row = before_cursor()
  if findstart == 1 then
    local start = M.input_complete(before, row)
    return start or -3
  end
  local start = M.input_complete(before, row)
  local _, items = M.input_complete(before:sub(1, start or #before) .. base, row)
  return items
end

--- Pop up candidates while typing (TextChangedI in the input buffer).
function M.autocomplete()
  if not vim.fn.mode():match('^i') then
    return
  end
  local before, row = before_cursor()
  local start, items = M.input_complete(before, row, true)
  if not start or #items == 0 then
    return
  end
  if #items == 1 and items[1].word == before:sub(start + 1) then
    return -- already typed in full
  end
  vim.fn.complete(start + 1, items)
end

return M
