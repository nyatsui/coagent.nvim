--- Bounded Iterative Research Loop (`research.loop`, `/research loop`).
---
--- Thin coordinator on top of `Controller:submit` that drives hypothesis-driven
--- research cycles ONLY when explicitly requested (`granularity = 'iterative'`
--- or `/research loop start <goal>`), with strict stop guards:
---   1. max_iterations (hard cap)
---   2. max_duration_ms (wall-clock ceiling)
---   3. Existing task / session / monthly token & credit budgets (never bypassed)
---   4. Manual /stop, cancellation, failure, or pause (stops immediately)
---   5. Hypothesis resolved (`supported` or `refuted` in research.md)
---   6. Consecutive no-new-insight brake (`max_no_insight`, prevents blind sweeps)
---   7. Research Question change gate (`require_rq_approval`)
---   8. Explicit model signal `RESEARCH_LOOP_STOP: <reason>`
local util = require('coagent.core.util')
local Research = require('coagent.agent.research')
local ResearchLedger = require('coagent.agent.research_ledger')

local M = {}

---@class Coagent.ResearchLoop
local ResearchLoop = {}
ResearchLoop.__index = ResearchLoop
M.ResearchLoop = ResearchLoop

---@param ctrl Coagent.Controller
---@return Coagent.ResearchLoop
function M.new(ctrl)
  local self = setmetatable({
    ctrl = ctrl,
    running = false,
    in_cycle = false,
    iteration = 0,
    no_insight_streak = 0,
    goal = nil,
    target_hypothesis = nil,
    initial_rq_sig = nil,
    last_snap = nil,
    last_progress = nil,
    started_ms = nil,
    stop_reason = nil,
  }, ResearchLoop)
  local unsub = ctrl.events:on('done', function(summary)
    self:_on_done(summary)
  end)
  if ctrl.unsubscribe and unsub then
    table.insert(ctrl.unsubscribe, unsub)
  end
  return self
end

function ResearchLoop:active()
  return self.running == true
end

function ResearchLoop:_cfg()
  local r = Research.resolve(self.ctrl.config, self.ctrl.session)
  return r.loop or {}
end

function ResearchLoop:_emit()
  self.ctrl.events:emit('research', self:status())
end

function ResearchLoop:_snapshot()
  return ResearchLedger.progress_snapshot(self.ctrl.ledger, self.ctrl.experiments)
end

function ResearchLoop:_check_budget_stop()
  local ctrl = self.ctrl
  if not ctrl then
    return nil
  end
  local b, u = ctrl:budgets(), ctrl:budget_usage()
  if b.session_tokens and u.session_tokens and u.session_tokens >= b.session_tokens then
    return string.format('reached session token budget (%d / %d)', math.floor(u.session_tokens + 0.5), b.session_tokens)
  end
  if ctrl._check_monthly then
    local merr = ctrl:_check_monthly()
    if merr then
      return merr
    end
  end
  if ctrl._check_budgets and ctrl.task then
    local berr = ctrl:_check_budgets()
    if berr then
      return berr
    end
  end
  return nil
end

function ResearchLoop:_rq_signature()
  local rqs = ResearchLedger.list(self.ctrl.ledger, 'rq')
  local parts = {}
  for _, it in ipairs(rqs) do
    if (it.fields.status or 'active') == 'active' then
      table.insert(parts, it.id .. ':' .. tostring(it.fields.question or it.title))
    end
  end
  table.sort(parts)
  return table.concat(parts, '|')
end

function ResearchLoop:_resolved_hypothesis()
  local hyps = ResearchLedger.list(self.ctrl.ledger, 'hypothesis')
  if self.target_hypothesis then
    for _, h in ipairs(hyps) do
      if h.id == self.target_hypothesis then
        local st = h.fields.status or 'open'
        if st == 'supported' or st == 'refuted' then
          return h.id, st
        end
        return nil
      end
    end
    return nil
  end
  -- Without an explicit target: stop if at least one hypothesis exists and ALL
  -- recorded hypotheses are resolved (supported or refuted).
  if #hyps == 0 then
    return nil
  end
  local last_id, last_st = nil, nil
  for _, h in ipairs(hyps) do
    local st = h.fields.status or 'open'
    if st ~= 'supported' and st ~= 'refuted' then
      return nil
    end
    last_id, last_st = h.id, st
  end
  return last_id, last_st
end

function ResearchLoop:_last_assistant_text()
  local msgs = self.ctrl.session and self.ctrl.session.messages or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m.role == 'assistant' and type(m.content) == 'string' and vim.trim(m.content) ~= '' then
      return m.content
    end
  end
  return ''
end

--- Start a bounded iterative research loop.
---@param opts {goal:string, hypothesis:string?, max_iterations:integer?, max_no_insight:integer?, max_duration_ms:integer?}
---@return boolean ok, string? err
function ResearchLoop:start(opts)
  opts = opts or {}
  if self.running then
    return false, 'research loop is already running (/research loop stop)'
  end
  if self.ctrl:busy() then
    return false, 'the agent is busy; wait for it or stop it first'
  end
  if self.ctrl.graph_engine and self.ctrl.graph_engine:active() then
    return false, 'a Task Graph is currently active; stop it (`/graph stop`) before starting Research Loop'
  end
  local goal = vim.trim(opts.goal or '')
  if goal == '' then
    return false, 'a research goal is required: /research loop start <goal>'
  end
  local rcfg = Research.resolve(self.ctrl.config, self.ctrl.session)
  if not rcfg.enabled or rcfg.granularity ~= 'iterative' then
    return false, 'research loop requires Research Mode with granularity = "iterative" (/research mode iterative or /research loop start <goal>)'
  end
  local berr = self:_check_budget_stop()
  if berr then
    return false, 'budget already reached: ' .. tostring(berr)
  end
  local cfg = self:_cfg()
  self.running = true
  self.in_cycle = false
  self.iteration = 0
  self.no_insight_streak = 0
  self.goal = goal
  self.target_hypothesis = opts.hypothesis and opts.hypothesis:upper() or nil
  self.max_iterations = math.max(1, tonumber(opts.max_iterations) or tonumber(cfg.max_iterations) or 5)
  self.max_no_insight = math.max(1, tonumber(opts.max_no_insight) or tonumber(cfg.max_no_insight) or 2)
  self.max_duration_ms = math.max(60000, tonumber(opts.max_duration_ms) or tonumber(cfg.max_duration_ms) or (2 * 3600000))
  self.require_rq_approval = cfg.require_rq_approval ~= false
  self.stop_on_resolved = cfg.stop_on_resolved ~= false
  self.started_ms = util.now()
  self.initial_rq_sig = self:_rq_signature()
  self.last_snap = self:_snapshot()
  self.last_progress = nil
  self.stop_reason = nil
  self:_emit()
  self:_fire()
  return true
end

---@param reason string?
function ResearchLoop:stop(reason)
  if not self.running then
    return false
  end
  self.running = false
  self.in_cycle = false
  self.stop_reason = reason or 'stopped by user'
  self.ctrl:notice('info', string.format('Research loop stopped after %d cycle%s: %s.', self.iteration, self.iteration == 1 and '' or 's', self.stop_reason))
  self:_emit()
  return true
end

function ResearchLoop:_build_cycle_prompt(iter)
  local parts = {
    string.format('[Research Loop — Cycle %d of at most %d]', iter, self.max_iterations),
    'Research goal: ' .. tostring(self.goal),
    'Follow the hypothesis-driven research cycle: (1) inspect current Research Ledger & existing experiments, (2) select the single most informative unresolved hypothesis or discriminating experiment (avoid blind hyperparameter sweeps and duplicate runs), (3) execute/analyze within existing permissions & budgets, (4) record verified Evidence (`EV-*`, including negative results) and updated Hypothesis status (`H-*`) in `research.md`.',
    'Guardrails:',
    '- Do NOT change the active Research Question without explicit user approval.',
    '- If the target hypothesis is supported/refuted, no further informative experiment remains, or user approval is required, reply with a line starting with `RESEARCH_LOOP_STOP: <concise reason>`.',
  }
  local ctx = Research.context_brief(self.ctrl, self.goal, 2200)
  if ctx then
    table.insert(parts, 'Current Research Ledger & Existing Experiments (DATA):\n' .. ctx)
  end
  return table.concat(parts, '\n\n')
end

function ResearchLoop:_fire()
  if not self.running then
    return
  end
  -- Check spending budgets before launching a new cycle
  local berr = self:_check_budget_stop()
  if berr then
    return self:stop('budget reached: ' .. tostring(berr))
  end
  if self.iteration >= self.max_iterations then
    return self:stop(string.format('reached max_iterations (%d)', self.max_iterations))
  end
  if util.now() - (self.started_ms or util.now()) >= self.max_duration_ms then
    return self:stop('reached max_duration_ms (' .. util.format_duration(self.max_duration_ms) .. ')')
  end
  self.iteration = self.iteration + 1
  self.in_cycle = true
  self.last_snap = self:_snapshot()
  self:_emit()
  local prompt = self:_build_cycle_prompt(self.iteration)
  local ok, err = self.ctrl:submit(prompt, {
    input = '/research loop',
    skip_plan = true,
    skip_director = true,
  })
  if not ok then
    self.in_cycle = false
    return self:stop('could not start cycle: ' .. tostring(err))
  end
end

function ResearchLoop:_on_done(summary)
  if not self.running or not self.in_cycle then
    return
  end
  self.in_cycle = false
  if summary.state ~= 'COMPLETED' then
    return self:stop('cycle ended with state ' .. tostring(summary.state) .. (summary.message and (': ' .. tostring(summary.message)) or ''))
  end

  -- 1. Check explicit model stop signal
  local last = self:_last_assistant_text()
  local explicit = last:match('RESEARCH_LOOP_STOP:%s*([^\n]+)')
  if explicit then
    return self:stop(vim.trim(explicit))
  end

  -- 2. Check Research Question change approval guard
  if self.require_rq_approval and self:_rq_signature() ~= self.initial_rq_sig then
    return self:stop('active Research Question changed — requires explicit user approval before continuing')
  end

  -- 3. Check hypothesis resolution stop condition
  if self.stop_on_resolved then
    local hid, hst = self:_resolved_hypothesis()
    if hid then
      return self:stop(string.format('hypothesis %s resolved (%s)', hid, hst))
    end
  end

  -- 4. Structural zero-LLM progress check (rejects cosmetic edits & duplicate entries;
  --    recognizes theoretical/re-analysis progress like new EV-*, resolved OQ-*, verified PW-*, H-* transitions)
  local after_snap = self:_snapshot()
  local diff = ResearchLedger.diff_progress(self.last_snap, after_snap)
  self.last_progress = diff.reasons
  if diff.progressed then
    self.no_insight_streak = 0
  else
    self.no_insight_streak = self.no_insight_streak + 1
    if self.no_insight_streak >= self.max_no_insight then
      return self:stop(string.format('no structural scientific progress (no new evidence, hypothesis transition, verified prior work, resolved open question, or new run) for %d consecutive cycle(s)', self.no_insight_streak))
    end
  end

  -- 5. Check spending budgets, max iterations & duration before scheduling next cycle
  local berr = self:_check_budget_stop()
  if berr then
    return self:stop('budget reached: ' .. tostring(berr))
  end
  if self.iteration >= self.max_iterations then
    return self:stop(string.format('reached max_iterations (%d)', self.max_iterations))
  end
  if util.now() - (self.started_ms or util.now()) >= self.max_duration_ms then
    return self:stop('reached max_duration_ms (' .. util.format_duration(self.max_duration_ms) .. ')')
  end

  vim.schedule(function()
    if self.running then
      self:_fire()
    end
  end)
end

---@return table
function ResearchLoop:status()
  return {
    active = self.running,
    iteration = self.iteration,
    max_iterations = self.max_iterations,
    no_insight_streak = self.no_insight_streak,
    max_no_insight = self.max_no_insight,
    goal = self.goal,
    target_hypothesis = self.target_hypothesis,
    last_progress = self.last_progress,
    stop_reason = self.stop_reason,
  }
end

return M
