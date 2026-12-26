--- Wiring for a controller (no UI). Used by the plugin entry point and tests.
local Controller = require('coagent.agent.controller')
local Permissions = require('coagent.agent.permissions')
local Session = require('coagent.agent.session')
local Workspace = require('coagent.tools.workspace')
local Emitter = require('coagent.core.events')
local tools = require('coagent.tools')
local Skills = require('coagent.agent.skills')
local Experiments = require('coagent.agent.experiments')
local Ledger = require('coagent.agent.ledger')

local M = {}

---@param opts {config:table, backend:table, root:string?, session:Coagent.Session?, store:table?, events:Coagent.Emitter?, registry:table?}
---@return Coagent.Controller
function M.build(opts)
  local config = opts.config
  local root = opts.root or (opts.session and opts.session.root) or config.root or Workspace.detect_root()
  local ws = Workspace.new(root, {
    protected_globs = config.auto.protected_globs,
    writable_globs = config.auto.writable_globs,
  })
  local perms = Permissions.new(config, ws)
  local carry_same_root = opts.carry and opts.carry.root == ws.root
  local session = opts.session or Session.new({ root = ws.root, mode = perms.mode })
  if opts.session and opts.session.mode then
    local sroot = opts.session.root and (vim.uv.fs_realpath(vim.fs.normalize(opts.session.root)) or vim.fs.normalize(opts.session.root)) or nil
    local same_root = sroot ~= nil and sroot == ws.root
    local allow_explicit = same_root and (opts.session.mode == 'judge' or opts.session.mode == 'auto')
    perms:set_mode(opts.session.mode, allow_explicit)
    session.mode = perms.mode
  end
  session.skills_disabled = session.skills_disabled or {}
  local Research = require('coagent.agent.research')
  local skills = Skills.new(config, ws, session.skills_disabled, {
    builtin_paths = Research.builtin_skill_paths(config, session),
  })
  perms.skills = skills
  -- command prefix rules: the config's and the ones saved for this project
  perms.rules = require('coagent.agent.rules').new(config, ws.root)
  local experiments = Experiments.new(config, ws)
  local c = Controller.new({
    skills = skills,
    experiments = experiments,
    config = config,
    backend = opts.backend,
    session = session,
    registry = opts.registry or tools.new(),
    workspace = ws,
    permissions = perms,
    events = opts.events or Emitter.new(),
    store = opts.store,
  })
  -- the ledger is shared per project directory; its requests and notices go
  -- through the newest controller
  c.ledger = Ledger.new(config, ws, { experiments = experiments, ctrl = c })
  -- entry commands of the ledger's "How to run" mark experiment runs
  experiments.ledger = c.ledger
  c.loop = require('coagent.agent.loop').new(c)
  c.research_loop = require('coagent.agent.research_loop').new(c)
  c.graph_engine = require('coagent.agent.graph_engine').new(c)
  c.routing_ledger = require('coagent.agent.routing_ledger').new(ws.root, { dir = config.routing and config.routing.dir })
  c.eval_scheduler = require('coagent.agent.eval_scheduler').new()
  -- deletes without approval (auto / judge): files the agent created in this
  -- session that nobody changed since
  perms.agent_created = function(abs)
    local f = c.session.changes:get(abs)
    if not (f and f.baseline == nil and f.current ~= nil) then
      return false
    end
    local buf = require('coagent.core.util').find_buf(abs)
    if buf and vim.bo[buf].modified then
      return false
    end
    return require('coagent.core.util').read_file(abs) == f.current
  end
  local carry_will_auto = carry_same_root and opts.carry.auto_enabled == true and opts.carry.mode == 'auto'
  local carry_will_judge = carry_same_root and opts.carry.judge_enabled == true and opts.carry.mode == 'judge'
  if config.mode == 'auto' and perms.mode ~= 'auto' and not carry_will_auto then
    c:notice('warn', 'mode = "auto" is not enabled for ' .. ws.root .. ' (not in auto.workspaces); using supervised. Enable it with :CoagentMode auto.')
  elseif config.mode == 'judge' and perms.mode ~= 'judge' and not carry_will_judge then
    c:notice('warn', 'mode = "judge" is not enabled for ' .. ws.root .. ' (not in judge.workspaces or auto.workspaces); using supervised. Enable it with :CoagentMode judge.')
  end
  if opts.session then
    -- Restored session: never re-run calls that did not complete.
    session:repair()
    -- background processes do not survive a restart
    for _, item in ipairs(session.items) do
      if item.meta and item.meta.bg_id and item.meta.bg_running then
        item.meta.bg_running = false
        item.summary = item.meta.bg_id .. ' not running (session restored)'
      end
    end
    -- the user's terminal: re-attach while the same terminal buffer is open
    if session.terminal then
      local term = require('coagent.tools.terminal').restore(config, ws, session.terminal)
      if term then
        c:attach_terminal(term, { restored = true })
        c:notice('info', 'Commands run in the attached terminal again: ' .. term:describe() .. '.')
      else
        session.terminal = nil
        c:notice('warn', 'The terminal attached to this session is no longer open; commands run locally (:CoagentTerminal attach).')
      end
    end
    if session.waiting then
      -- the task waits for a delegated subtask (/receive, /delegate detach)
      c.machine:reset('WAITING_EXTERNAL')
    elseif session:can_continue() then
      c.machine:reset('PAUSED')
    elseif session.status == 'COMPLETED' or session.status == 'FAILED' or session.status == 'CANCELLED' then
      c.machine:reset(session.status)
    else
      c.machine:reset('IDLE')
    end
    if c.machine.current ~= 'PAUSED' then
      session.pause_reason = nil
    end
    if c.graph_engine then
      c.graph_engine:on_session_restore()
    end
  end
  return c
end

return M
