if vim.g.loaded_coagent then
  return
end
vim.g.loaded_coagent = true

local function agent()
  return require('coagent')
end

local function cmd(name, fn, opts)
  vim.api.nvim_create_user_command(name, fn, vim.tbl_extend('force', { force = true }, opts or {}))
end

cmd('Coagent', function(a)
  agent().ask(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil })
end, { nargs = '*', range = true, desc = 'Open Coagent or send a task (range = selection)' })
cmd('CoagentPrompt', function(a)
  agent().prompt(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil })
end, {
  nargs = '*',
  range = true,
  desc = 'Run a prompt template: Name [text] (range = selection)',
  complete = function(lead, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    local names = {}
    for _, t in ipairs(require('coagent.agent.templates').list()) do
      if vim.startswith(t.key, lead:lower()) then
        table.insert(names, t.key)
      end
    end
    return names
  end,
})
cmd('CoagentPlan', function(a)
  agent().plan(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = true })
end, {
  nargs = '*',
  range = true,
  desc = 'Plan a task first (read-only), or approve / discard the waiting plan',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    return { 'approve', 'discard' }
  end,
})
cmd('CoagentStrong', function(a)
  agent().strong(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = true })
end, {
  nargs = '*',
  range = true,
  desc = 'Run one task with the strong model (roles.strong_model / advisor model) as the builder',
})
cmd('CoagentSupervision', function(a)
  agent().supervision(a.args)
end, {
  nargs = '?',
  desc = 'Advisor supervision for this session: light | standard | strict | default',
  complete = function()
    return { 'light', 'standard', 'strict', 'default' }
  end,
})
cmd('CoagentFinalCheck', function(a)
  agent().finalcheck(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = a.args:find('%s%S') ~= nil })
end, {
  nargs = '*',
  range = true,
  desc = 'How a result is checked before a task finishes: off | gate | critic | critic_loop | status | resume | default, optionally with a task for one run',
  complete = function()
    return { 'off', 'gate', 'critic', 'critic_loop', 'status', 'resume', 'default' }
  end,
})
cmd('CoagentSupervise', function(a)
  local trimmed = vim.trim(a.args or '')
  local is_task = trimmed ~= '' and trimmed ~= 'on' and trimmed ~= 'off' and trimmed ~= 'default'
  agent().supervise(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = is_task })
end, {
  nargs = '*',
  range = true,
  desc = 'Autonomous goal supervisor: on | off | default, or <task> to supervise one task',
  complete = function()
    return { 'on', 'off', 'default' }
  end,
})
cmd('CoagentDirector', function(a)
  local trimmed = vim.trim(a.args or '')
  local sub = trimmed:match('^%S+') or ''
  local known = { [''] = true, on = true, off = true, auto = true, review = true, default = true, approve = true, edit = true, skip = true, discard = true }
  agent().director(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = not known[sub] })
end, {
  nargs = '*',
  range = true,
  desc = 'Prompt Director: on | off | auto | review | default | approve | edit | skip | discard, or <task> for one run',
  complete = function()
    return { 'on', 'off', 'auto', 'review', 'default', 'approve', 'edit', 'skip', 'discard' }
  end,
})
cmd('CoagentResearch', function(a)
  local trimmed = vim.trim(a.args or '')
  local sub = (trimmed:match('^%S+') or ''):lower()
  local opens = { plan = true, analyze = true, review = true, report = true }
  agent().research(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = opens[sub] == true })
end, {
  nargs = '*',
  range = true,
  desc = 'Research Mode: on | off | default | init | refresh | mode | rq | plan | analyze | review | status | next | report | loop',
  complete = function()
    return { 'on', 'off', 'default', 'init', 'refresh', 'mode', 'rq', 'plan', 'analyze', 'review', 'status', 'next', 'report', 'loop' }
  end,
})
cmd('CoagentSkills', function(a)
  agent().skills(a.args)
end, {
  nargs = '*',
  desc = 'List Agent Skills; enable / disable one for the session, or reload',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    return { 'enable', 'disable', 'reload' }
  end,
})
cmd('CoagentExp', function(a)
  agent().exp(a.args)
end, {
  nargs = '*',
  desc = 'Experiment log: table, show <id>, diff <a> [b], note <id> <text>, compare [ids], run <command>, watch [id], unwatch [id]',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    return { 'show', 'diff', 'note', 'compare', 'run', 'watch', 'unwatch' }
  end,
})
cmd('CoagentViz', function(a)
  agent().viz(a.args)
end, {
  nargs = '*',
  desc = 'PlotScope visualization server: status | on | off | default | start | stop | open [path] | list | selection [plot_id]',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    return { 'status', 'on', 'off', 'default', 'start', 'stop', 'open', 'list', 'selection' }
  end,
})
cmd('CoagentLedger', function(a)
  agent().ledger(a.args)
end, {
  nargs = '*',
  desc = 'Project ledger: open, init [--audit], audit, search, consolidate, check, refresh[!], capture, note, decision, finding, update, review, undo, log, bundle, info',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      if line:match('^%S+%s+open%s+%S*$') then
        return require('coagent.agent.ledger').FILES
      end
      return {}
    end
    return require('coagent').LEDGER_ARGS
  end,
})
cmd('CoagentDelegate', function(a)
  agent().delegate(a.args)
end, {
  nargs = '*',
  desc = 'Bundle a subtask for another chat: <kind> [all] [instruction], list, open <id>, cancel <id>, detach',
  complete = function(_, line)
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    return require('coagent').delegate_args()
  end,
})
cmd('CoagentReceive', function(a)
  agent().receive(a.args)
end, { nargs = '*', desc = 'Import the result of a delegated subtask: [id] [paste|clipboard|files]' })
cmd('CoagentInline', function(a)
  agent().inline(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil })
end, { nargs = '*', range = true, desc = 'Inline edit of the selected lines (one request, previewed in place)' })
cmd('CoagentToggle', function()
  agent().toggle()
end, { desc = 'Toggle the Coagent panel' })
cmd('CoagentOpen', function()
  agent().open()
end, {})
cmd('CoagentClose', function()
  agent().close()
end, {})
cmd('CoagentConfig', function(a)
  agent().config_cmd(a.args)
end, {
  nargs = '*',
  desc = 'Settings & project overlay: [load <path> | unload | reload | status | get <path> | set <path> <value> | unset <path> | edit | path]',
  complete = function(lead, line)
    if line:match('^%S+%s+load%s+%S*$') then
      local ok_c, c = pcall(agent().controller)
      local ws_root = ok_c and c and c.ws and c.ws.root or vim.fn.getcwd()
      return require('coagent.agent.config_overlay').complete_paths(ws_root, lead)
    end
    if line:match('^%S+%s+%S+%s') then
      return {}
    end
    local subs = { 'load', 'unload', 'reload', 'status', 'get', 'set', 'unset', 'edit', 'path' }
    if not lead or lead == '' then
      return subs
    end
    return vim.tbl_filter(function(s) return vim.startswith(s, lead) end, subs)
  end,
})
cmd('CoagentUpdateConfig', function(a)
  agent().update_config(a.args)
end, { nargs = '+', desc = 'Change settings in plain words (the model proposes, you apply)' })
cmd('CoagentLoop', function(a)
  agent().loop(a.args)
end, {
  nargs = '*',
  desc = 'Run a prompt again and again: [interval] [xN] <prompt|/command> | stop | now',
  complete = function()
    return { 'stop', 'now', '10m', '30m', '1h' }
  end,
})
cmd('CoagentStop', function()
  agent().stop()
end, { desc = 'Stop the running task' })
cmd('CoagentPause', function()
  agent().pause()
end, {})
cmd('CoagentResume', function()
  agent().resume()
end, { desc = 'Resume a paused or interrupted task' })
cmd('CoagentApprove', function(a)
  agent().approve(a.bang and 'approve_always' or 'approve')
end, { bang = true, desc = 'Approve the pending action (! = always for this session)' })
cmd('CoagentDeny', function(a)
  agent().deny(a.args, a.bang)
end, { nargs = '*', bang = true, desc = 'Deny the pending action [reason] (! = deny and stop)' })
cmd('CoagentReview', function()
  agent().review()
end, { desc = 'Review the pending edit hunk by hunk' })
cmd('CoagentNew', function(a)
  agent().new_session(a.args)
end, {
  nargs = '*',
  complete = function()
    return { 'default' }
  end,
  desc = 'New session [default] [task] (keeps model, roles, final check, mode; default = from the config)',
})
cmd('CoagentSessions', function(a)
  agent().sessions(a.args)
end, {
  nargs = '?',
  complete = function()
    return { 'all' }
  end,
  desc = 'Restore a saved session (pass "all" to list across all projects)',
})
cmd('CoagentMode', function(a)
  agent().set_mode(a.args)
end, {
  nargs = '?',
  complete = function()
    return { 'supervised', 'readonly', 'auto', 'judge' }
  end,
})
cmd('CoagentHarness', function(a)
  agent().set_harness(a.args)
end, {
  nargs = '*',
  desc = 'Harness profile & feature toggles: standard | compact | minimal | default | +<feat> | -<feat>',
  complete = function()
    return {
      'standard', 'compact', 'minimal', 'default',
      '+fs', '-fs', '+lsp', '-lsp', '+background', '-background',
      '+experiments', '-experiments', '+todo', '-todo', '+delegate', '-delegate',
      '+ledger', '-ledger', '+recall', '-recall', '+skills', '-skills',
      '+meter', '-meter', 'prompt_style',
    }
  end,
})
cmd('CoagentJudge', function(a)
  agent().judge(a.args)
end, {
  nargs = '*',
  desc = 'Judge mode: list the judge decisions (log [n]) or forget cached verdicts (clear)',
  complete = function()
    return { 'log', 'clear' }
  end,
})
cmd('CoagentRuntime', function(a)
  agent().runtime(a.args, { range = a.range > 0 and { a.line1, a.line2 } or nil, open = a.args:find('%s%S') ~= nil })
end, {
  nargs = '*',
  range = true,
  desc = 'Execution runtime: [status|native|codex|antigravity|default|<id> <task>]',
  complete = function()
    return { 'status', 'native', 'codex', 'antigravity', 'default' }
  end,
})
cmd('CoagentModel', function(a)
  local arg = vim.trim(a.args or '')
  agent().select_model(arg ~= '' and arg or nil)
end, {
  nargs = '?',
  desc = 'Pick runtime & model: [builder|critic|gate|supervisor|director|task_director|lead|strong|worker_strong|explorer|advisor|refresh]',
  complete = function(lead)
    local roles = { 'builder', 'critic', 'gate', 'supervisor', 'director', 'task_director', 'lead', 'strong', 'worker_strong', 'explorer', 'advisor', 'refresh' }
    if not lead or lead == '' then
      return roles
    end
    return vim.tbl_filter(function(r)
      return vim.startswith(r, lead)
    end, roles)
  end,
})
cmd('CoagentSettings', function()
  agent().settings()
end, {
  desc = 'Open interactive single-screen settings & feature toggle dashboard',
})
cmd('CoagentChanges', function()
  agent().changes()
end, {})
cmd('CoagentDiff', function()
  agent().diff()
end, {})
cmd('CoagentRevert', function(a)
  agent().revert(a.args)
end, { nargs = '?', complete = 'file' })
cmd('CoagentRewind', function()
  agent().rewind()
end, { desc = 'Rewind code and/or conversation to before a past prompt' })
cmd('CoagentFormat', function(a)
  agent().format(a.args)
end, {
  nargs = '?',
  desc = 'Format the files the agent changed: changed (default, only its lines) | file',
  complete = function()
    return { 'changed', 'file' }
  end,
})
cmd('CoagentOutput', function()
  agent().output()
end, {})
cmd('CoagentRoles', function(a)
  agent().set_roles(a.args)
end, {
  nargs = '?',
  desc = 'Choose model roles: single | advisor | explorers | full',
  complete = function()
    return { 'single', 'advisor', 'explorers', 'full' }
  end,
})
cmd('CoagentEffort', function(a)
  agent().set_effort(a.args)
end, {
  nargs = '*',
  desc = 'Reasoning effort for this session: <minimal|low|medium|high|off|default> [builder|explorer|advisor]',
  complete = function(_, line)
    if line:gsub('^%S+%s*', ''):match('^%S+%s') then
      return { 'builder', 'explorer', 'advisor' }
    end
    return { 'minimal', 'low', 'medium', 'high', 'off', 'default' }
  end,
})
cmd('CoagentUsage', function(a)
  agent().usage(a.args)
end, {
  nargs = '?',
  desc = 'Show Copilot usage / remaining quota and token usage (context: visual breakdown; billing: GitHub billing page)',
  complete = function()
    return { 'context', 'tokens', 'billing' }
  end,
})
cmd('CoagentContext', function()
  agent().context_breakdown()
end, {
  desc = 'Visual context window & token breakdown (user prompts, model output, tools, harness, prompt cache)',
})
cmd('CoagentTokens', function()
  agent().context_breakdown()
end, {
  desc = 'Alias for :CoagentContext (visual token & prompt cache breakdown)',
})
cmd('CoagentPreview', function(a)
  agent().preview(a.args)
end, {
  nargs = '?',
  complete = function()
    return { 'on', 'off', 'split', 'float' }
  end,
  desc = 'Toggle rich Markdown rendering in the panel (on|off) or open response in a split/float preview',
})
cmd('CoagentLearn', function(a)
  agent().learn(a.args)
end, {
  nargs = '*',
  complete = function()
    return { 'sessions' }
  end,
  desc = 'Distill durable lessons from the session into AGENTS.md, skills, ledger, or rules (reviewed before saving)',
})
cmd('CoagentTerminal', function(a)
  agent().terminal(a.args)
end, {
  nargs = '*',
  desc = 'Run the agent\'s commands in your own :terminal (attach [buf] | detach | status)',
  complete = function()
    return { 'attach', 'detach', 'status' }
  end,
})
cmd('CoagentProcesses', function()
  agent().processes()
end, { desc = 'Show or stop background processes started by the agent' })
cmd('CoagentBudget', function(a)
  agent().budget(a.args)
end, {
  nargs = '*',
  desc = 'Token budgets: [tokens|credits|session|month] <n|200k|off|default>',
  complete = function()
    return { 'tokens', 'credits', 'session', 'month', 'off', 'default' }
  end,
})
cmd('CoagentRoute', function(a)
  agent().route(a.args)
end, {
  nargs = '*',
  desc = 'Budget-aware counterfactual model routing: [status|mode <m>|models|recommend|eval|budget|policy|rollback|reset]',
  complete = function()
    return { 'status', 'mode', 'disabled', 'observe', 'recommend', 'evaluate', 'adaptive', 'models', 'eval', 'budget', 'policy', 'rollback', 'reset', 'apply', 'discard' }
  end,
})
cmd('CoagentGraph', function(a)
  agent().graph(a.args)
end, {
  nargs = '*',
  desc = 'Task Graph Engine: [status|on|off|default|mode <auto|review|off>|approve|reject|edit|stop|resume|replan|research|<task>]',
  complete = function()
    return { 'status', 'on', 'off', 'default', 'mode', 'approve', 'reject', 'edit', 'stop', 'resume', 'replan', 'research' }
  end,
})
cmd('CoagentWidth', function(a)
  agent().set_width(a.args)
end, {
  nargs = '?',
  desc = 'Panel width: N columns, N%, +N, -N, reset (remembered)',
  complete = function()
    return { '40%', '50%', '60%', '+10', '-10', 'reset' }
  end,
})
cmd('CoagentLayout', function(a)
  agent().set_layout(a.args ~= '' and a.args or 'vertical')
end, {
  nargs = '?',
  complete = function()
    return { 'vertical', 'float' }
  end,
})
