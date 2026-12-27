--- Deterministic Task Graph Execution Engine for coagent.nvim.
---
--- Pure Lua state machine running on top of `Controller`:
---   - Drives validated Task Graphs (`task_graph.lua`) node-by-node using the
---     existing Agent Loop, Evidence-driven Loop (`evidence_loop.lua`),
---     Task Board (`task_board.lua`), Permissions, Usage/Budgets, Model Routing,
---     Research Ledger, and Supervisor.
---   - Never re-runs Prompt Director or Task Director per node.
---   - Enforces Graph execution as ONE logical task against `max_task_tokens`
---     and `max_task_credits` (no per-node budget resets).
---   - Preserves completed nodes & artifacts across replans and session resumes.
---   - Never blindly re-runs a node whose interrupted state has unknown side
---     effects.
local async = require('coagent.core.async')
local util = require('coagent.core.util')
local Usage = require('coagent.agent.usage')
local EvidenceLoop = require('coagent.agent.evidence_loop')
local TaskGraph = require('coagent.agent.task_graph')
local TaskDirector = require('coagent.agent.task_director')
local TaskBoard = require('coagent.agent.task_board')

local M = {}

---@class Coagent.GraphEngine
---@field ctrl Coagent.Controller
local GraphEngine = {}
GraphEngine.__index = GraphEngine
M.GraphEngine = GraphEngine

---@param ctrl Coagent.Controller
---@return Coagent.GraphEngine
function M.new(ctrl)
  local self = setmetatable({
    ctrl = ctrl,
    _busy_verify = false,
    _batch_seq = 0,
    _active_batch_id = nil,
    _batches = {}, -- batch_id -> owned { id, run, handles, worktrees, approvals, cancelled, finalized }
  }, GraphEngine)
  local unsub = ctrl.events:on('done', function(summary)
    self:_on_node_done(summary)
  end)
  if ctrl.unsubscribe and unsub then
    table.insert(ctrl.unsubscribe, unsub)
  end
  return self
end

--- Cancel a single owned worktree batch without touching any other batch!
---@param batch table?
function GraphEngine:_cancel_batch(batch)
  if not batch then
    return
  end
  batch.cancelled = true
  if self._batches then
    self._batches[batch.id] = nil
  end
  if self._active_batch_id == batch.id then
    self._active_batch_id = nil
    self._busy_verify = false
  end
  local approvals = batch.approvals or {}
  batch.approvals = {}
  for _, fn in pairs(approvals) do
    if type(fn) == 'function' then
      pcall(fn)
    end
  end
  local handles = batch.handles or {}
  batch.handles = {}
  for _, h in pairs(handles) do
    if type(h) == 'table' and type(h.cancel) == 'function' then
      pcall(h.cancel)
    end
  end
  local wts = batch.worktrees or {}
  batch.worktrees = {}
  for _, wt in pairs(wts) do
    if type(wt) == 'table' and type(wt.cleanup) == 'function' then
      pcall(wt.cleanup, wt)
    end
  end
end

--- Cancel all in-flight worktree batches, invalidate their callbacks via
--- per-batch ownership, abort waiting approvals, and clean up worktrees.
function GraphEngine:_cancel_active_batches()
  self._batch_seq = (self._batch_seq or 0) + 1
  local list = {}
  for _, b in pairs(self._batches or {}) do
    table.insert(list, b)
  end
  self._batches = {}
  self._active_batch_id = nil
  self._busy_verify = false
  for _, b in ipairs(list) do
    self:_cancel_batch(b)
  end
end

---@return table? run
function GraphEngine:run()
  return self.ctrl and self.ctrl.session and self.ctrl.session.graph_state or nil
end

---@return boolean
function GraphEngine:active()
  local r = self:run()
  return r ~= nil and (r.state == 'running' or r.state == 'waiting_approval' or r.state == 'pending_approval')
end

---@return boolean
function GraphEngine:running()
  local r = self:run()
  return r ~= nil and r.state == 'running'
end

--- Compute total cumulative Graph usage (including an in-flight node's task
--- usage without double counting). Used by `Controller:budget_usage()` so a
--- Task Graph is accounted as ONE logical task against task/session/monthly caps.
---@param active_task table?
---@return table usage_acc
function GraphEngine:cumulative_usage(active_task)
  local r = self:run()
  local acc = Usage.new()
  if r and type(r.usage) == 'table' then
    Usage.merge(acc, r.usage)
  end
  if active_task and type(active_task.usage) == 'table' and not active_task._graph_usage_merged then
    Usage.merge(acc, active_task.usage)
  end
  return acc
end

--- Emit status event and update the collapsible `graph` timeline item.
function GraphEngine:_sync_ui()
  local ctrl = self.ctrl
  local r = self:run()
  if not (ctrl and r) then
    return
  end
  local budget_pct = nil
  local bud = ctrl:budgets()
  local u = self:cumulative_usage(ctrl.task)
  if bud and bud.credits and bud.credits > 0 then
    local est_cr = Usage.estimate(u, ctrl.config and ctrl.config.usage and ctrl.config.usage.rates)
    if est_cr then
      budget_pct = math.min(100, (est_cr / bud.credits) * 100)
    end
  elseif bud and bud.tokens and bud.tokens > 0 then
    budget_pct = math.min(100, (Usage.budget_tokens(u) / bud.tokens) * 100)
  end
  local body = TaskGraph.format_status(r.graph, r, { budget_pct = budget_pct })
  local item = r.timeline_item_id and ctrl.session:get_item(r.timeline_item_id) or nil
  if not item then
    item = ctrl:_add({
      type = 'graph',
      graph_id = r.graph.graph_id,
      revision = r.graph.revision,
      status = r.state,
      objective = r.graph.objective,
      text = body,
      budget_pct = budget_pct,
      folded = false,
    })
    r.timeline_item_id = item.id
  else
    item.revision = r.graph.revision
    item.status = r.state
    item.objective = r.graph.objective
    item.text = body
    item.budget_pct = budget_pct
    ctrl:_update(item)
  end
  ctrl.events:emit('graph', self:status())
end

--- Build RQ signature when Research Mode is enabled (preserves RQ approval guard).
---@return string?
function GraphEngine:_rq_signature()
  local ctrl = self.ctrl
  if not (ctrl and ctrl.ledger and ctrl.research and ctrl:research().enabled) then
    return nil
  end
  local ok, RL = pcall(require, 'coagent.agent.research_ledger')
  if not ok then
    return nil
  end
  local rqs = RL.list(ctrl.ledger, 'rq')
  local parts = {}
  for _, it in ipairs(rqs) do
    if (it.fields.status or 'active') == 'active' then
      table.insert(parts, it.id .. ':' .. tostring(it.fields.question or it.title))
    end
  end
  table.sort(parts)
  return table.concat(parts, '|')
end

--- Validate and start (or queue for review) a Task Graph.
---@param graph table
---@param opts {mode:string?, original_request:string?, task_spec:table?, initial_usage:table?, max_replans:integer?, on_finish:fun(run:table)?}?
---@return boolean ok, string? err
function GraphEngine:start(graph, opts)
  opts = opts or {}
  local ctrl = self.ctrl
  if not ctrl then
    return false, 'no controller'
  end
  if ctrl.research_loop and ctrl.research_loop:active() then
    return false, 'Research Loop is already active; stop it before starting a Task Graph'
  end
  local vopts = TaskDirector.validation_opts(ctrl, {
    source_intent = (opts.task_spec and opts.task_spec.intent) or (graph and graph.source_intent) or 'execution',
    approved_constraints = opts.task_spec and opts.task_spec.constraints or nil,
  })
  local validated, errs = TaskGraph.validate(graph, vopts)
  if not validated then
    return false, 'Task Graph validation failed: ' .. table.concat(errs or {}, '; ')
  end
  -- Invalidate any lingering callbacks/handles from an earlier graph run!
  self:_cancel_active_batches()

  local gcfg = TaskDirector.graph_config(ctrl)
  local mode = opts.mode or TaskDirector.mode(ctrl)
  if mode == 'off' then
    mode = 'auto'
  end

  local usage = Usage.new()
  if type(opts.initial_usage) == 'table' then
    Usage.merge(usage, opts.initial_usage)
  end

  local node_states = {}
  local node_attempts = {}
  local node_run_counts = {}
  local node_loop_states = {}
  local node_usage = {}
  for _, n in ipairs(validated.nodes) do
    node_states[n.id] = 'pending'
    node_attempts[n.id] = 0
    node_run_counts[n.id] = 0
    node_usage[n.id] = Usage.new()
  end

  local constraints = vim.deepcopy(validated.constraints or {})
  if opts.task_spec and type(opts.task_spec.constraints) == 'table' then
    local seen = {}
    for _, c in ipairs(constraints) do
      seen[c] = true
    end
    for _, c in ipairs(opts.task_spec.constraints) do
      if not seen[c] then
        seen[c] = true
        table.insert(constraints, c)
      end
    end
  end

  local run = {
    version = 1,
    state = mode == 'review' and 'pending_approval' or 'running',
    mode = mode,
    original_request = tostring(opts.original_request or validated.objective or ''),
    task_spec = opts.task_spec and vim.deepcopy(opts.task_spec) or nil,
    approved_constraints = constraints,
    graph = validated,
    node_states = node_states,
    node_attempts = node_attempts,
    node_run_counts = node_run_counts,
    node_loop_states = node_loop_states,
    node_last_result = {},
    node_last_failure = {},
    node_feedback = {},
    node_fingerprints = {},
    node_artifact_hashes = {},
    invalidations = {},
    completed_summaries = {},
    completed_artifacts = {},
    edge_traversals = {},
    ready_queue = {},
    active_node_id = nil,
    active_instance_id = nil,
    pending_approval_node = nil,
    resume_uncertain_node = nil,
    approved_instances = {},
    instances = {},
    usage = usage,
    node_usage = node_usage,
    replan_count = 0,
    max_replans = opts.max_replans ~= nil and math.max(0, tonumber(opts.max_replans) or 0) or gcfg.max_replans,
    started_ms = util.now(),
    ended_ms = nil,
    stop_reason = nil,
    user_stopped = false,
    timeline_item_id = nil,
    supervisor_checked = false,
    supervisor_status = nil, -- 'disabled' | 'ok' | 'parse_error' | 'timeout' | 'runtime_error'
    supervisor_error = nil,
    require_supervisor = opts.require_supervisor == true
      or (ctrl.config and ctrl.config.graph and ctrl.config.graph.require_supervisor == true)
      or (ctrl:roles().supervisor_opts and ctrl:roles().supervisor_opts.required == true)
      or false,
    baseline_snapshot = require('coagent.agent.review_ledger').capture_baseline(ctrl),
    post_integration_reviewed = false,
    research_initial_rq_sig = self:_rq_signature(),
  }

  self._on_finish = opts.on_finish
  ctrl.session.graph_state = run
  self:_sync_ui()
  ctrl:save()

  if run.state == 'pending_approval' then
    ctrl:notice('info', string.format('Task Graph %s (rev %d, %d nodes) ready for review. Run `/graph approve`, `/graph edit`, or `/graph stop`.', validated.graph_id, validated.revision, #validated.nodes))
    return true
  end

  self:_enqueue_entry_nodes(run)
  vim.schedule(function()
    self:_step_next()
  end)
  return true
end

---@param run table
function GraphEngine:_enqueue_entry_nodes(run)
  for _, nid in ipairs(run.graph.entry_nodes or {}) do
    if run.node_states[nid] == 'pending' then
      run.node_states[nid] = 'ready'
      if not vim.tbl_contains(run.ready_queue, nid) then
        table.insert(run.ready_queue, nid)
      end
    end
  end
end

--- Safe session restore hook: an interrupted `'running'` node has unknown side
--- effects, so mark it `'blocked'` (`resume_uncertain_node`) rather than
--- blindly re-running edits or experiments.
function GraphEngine:on_session_restore()
  local r = self:run()
  if not r then
    return
  end
  if r.state == 'running' then
    r.state = 'paused'
    if r.active_node_id and r.node_states[r.active_node_id] == 'running' then
      r.node_states[r.active_node_id] = 'blocked'
      r.resume_uncertain_node = r.active_node_id
      r.stop_reason = 'interrupted while node `' .. r.active_node_id .. '` was running (confirm side effects before resuming)'
    else
      r.stop_reason = 'paused across session restore'
    end
    self:_sync_ui()
  end
end

--- Check logical-task / session / monthly / graph budgets.
--- Pre-launch (`opts.post_run ~= true`) uses `>=` to prevent starting new work
--- once a limit is reached; post-run (`opts.post_run == true`) uses strict `>`
--- so work that finishes right ON the budget boundary (e.g. 1/1 steps or 100/100
--- tokens) is accepted as within budget!
---@param run table
---@param opts {ignore_step_limit:boolean?, post_run:boolean?}?
---@return string? err
function GraphEngine:_check_graph_budgets(run, opts)
  opts = opts or {}
  local ctrl = self.ctrl
  local u = self:cumulative_usage(opts.active_task or (ctrl and ctrl.task))
  local rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates
  local btok = Usage.budget_tokens(u)
  local est_cr = Usage.estimate(u, rates)
  local b = ctrl:budgets()
  local function over(used, cap)
    if opts.post_run then
      return used > cap
    end
    return used >= cap
  end

  if b.tokens and over(btok, b.tokens) then
    return string.format('reached task token budget across graph (%s / %s)', Usage.k(btok), Usage.k(b.tokens))
  end
  if b.credits and est_cr and over(est_cr, b.credits) then
    return string.format('reached task credit budget across graph (%s / %s)', Usage.format_credits(est_cr), Usage.format_credits(b.credits))
  end
  if b.session_tokens then
    local su = ctrl:budget_usage()
    if su.session_tokens and over(su.session_tokens, b.session_tokens) then
      return string.format('reached session token budget (%s / %s)', Usage.k(su.session_tokens), Usage.k(b.session_tokens))
    end
  end
  if ctrl._check_monthly then
    local merr = ctrl:_check_monthly({ post_run = opts.post_run })
    if merr then
      return merr
    end
  end
  local gb = run.graph and run.graph.budget
  if type(gb) == 'table' then
    if gb.max_tokens and over(btok, gb.max_tokens) then
      return string.format('reached graph token budget (%s / %s)', Usage.k(btok), Usage.k(gb.max_tokens))
    end
    if gb.max_credits and est_cr and over(est_cr, gb.max_credits) then
      return string.format('reached graph credit budget (%s / %s)', Usage.format_credits(est_cr), Usage.format_credits(gb.max_credits))
    end
    if gb.max_duration_ms and over(util.now() - (run.started_ms or util.now()), gb.max_duration_ms) then
      return 'reached graph duration budget'
    end
  end
  local lim_dur = ctrl.config and ctrl.config.limits and ctrl.config.limits.max_duration_ms
  if lim_dur and over(util.now() - (run.started_ms or util.now()), lim_dur) then
    return 'reached task duration limit across graph'
  end
  if not opts.ignore_step_limit and run.graph.max_total_steps and over(#(run.instances or {}), run.graph.max_total_steps) then
    return string.format('reached graph max_total_steps (%d)', run.graph.max_total_steps)
  end
  return nil
end

--- Check node-level token / credit / duration budget for a node (P1-3).
---@param run table
---@param node table
---@param opts {post_run:boolean?, duration_ms:number?}?
---@return string? err
function GraphEngine:_check_node_budget(run, node, opts)
  opts = opts or {}
  local nb = node and node.budget
  if type(nb) ~= 'table' then
    return nil
  end
  local nu = run.node_usage and run.node_usage[node.id]
  local btok = nu and Usage.budget_tokens(nu) or 0
  local rates = self.ctrl and self.ctrl.config and self.ctrl.config.usage and self.ctrl.config.usage.rates
  local est_cr = nu and Usage.estimate(nu, rates) or nil
  local tok_cap = tonumber(nb.max_tokens) or tonumber(nb.tokens)
  local cr_cap = tonumber(nb.max_credits) or tonumber(nb.credits)
  local dur_cap = tonumber(nb.max_duration_ms)
  if tok_cap and ((opts.post_run and btok > tok_cap) or (not opts.post_run and btok >= tok_cap)) then
    return string.format('node `%s` exceeded token budget (%s / %s)', node.id, Usage.k(btok), Usage.k(tok_cap))
  end
  if cr_cap and est_cr and ((opts.post_run and est_cr > cr_cap) or (not opts.post_run and est_cr >= cr_cap)) then
    return string.format('node `%s` exceeded credit budget (%s / %s)', node.id, Usage.format_credits(est_cr), Usage.format_credits(cr_cap))
  end
  if dur_cap and tonumber(opts.duration_ms) and tonumber(opts.duration_ms) > dur_cap then
    return string.format('node `%s` exceeded duration budget (%dms / %dms)', node.id, math.floor(opts.duration_ms), math.floor(dur_cap))
  end
  return nil
end

--- Check whether all `depends_on` prerequisites of `node` have succeeded.
---@param run table
---@param node table
---@return boolean
function GraphEngine:_deps_satisfied(run, node)
  for _, dep in ipairs(node.depends_on or {}) do
    if run.node_states[dep] ~= 'succeeded' then
      return false
    end
  end
  return true
end

--- Pick the next ready node whose dependencies are satisfied.
---@param run table
---@return table? node
function GraphEngine:_pop_ready_node(run)
  local nmap = TaskGraph.node_map(run.graph)
  -- Also promote any pending node that has depends_on all satisfied and no incoming conditional edges
  local has_in_edge = {}
  for _, e in ipairs(run.graph.edges or {}) do
    has_in_edge[e.to] = true
  end
  for _, n in ipairs(run.graph.nodes or {}) do
    if run.node_states[n.id] == 'pending' and not has_in_edge[n.id] and #(n.depends_on or {}) > 0 and self:_deps_satisfied(run, n) then
      run.node_states[n.id] = 'ready'
      if not vim.tbl_contains(run.ready_queue, n.id) then
        table.insert(run.ready_queue, n.id)
      end
    end
  end

  for idx, nid in ipairs(run.ready_queue) do
    local node = nmap[nid]
    if not node or run.node_states[nid] ~= 'ready' then
      table.remove(run.ready_queue, idx)
      return self:_pop_ready_node(run)
    end
    if self:_deps_satisfied(run, node) then
      table.remove(run.ready_queue, idx)
      return node
    end
  end
  return nil
end

--- Resolve model / role / effort for a node AFTER its final Runtime has been
--- determined (P1-4). Respects user pins for THAT runtime, `allowed_models`,
--- and never leaks an external runtime's model into a `'native'` node (R1-06).
---@param run table
---@param node table
---@param final_rt string?
---@param model_hint string?
---@return {model:string?, effort:string?, profile:table?, role_hint:string?}
function GraphEngine:_resolve_node_routing(run, node, final_rt, model_hint)
  local ctrl = self.ctrl
  local Roles = require('coagent.agent.roles')
  local eff_rt = final_rt
    or (ctrl.role_target and ctrl:role_target('builder', { runtime = node.runtime or (run.graph and run.graph.default_runtime) }).runtime)
    or Roles.runtime_for(ctrl.config, ctrl.session, 'builder', { runtime = node.runtime or (run.graph and run.graph.default_runtime) })
    or 'native'
  local explicit_model = model_hint ~= nil and model_hint or (node.runtime == nil or node.runtime == eff_rt) and node.model or nil
  local bt = ctrl.role_target and ctrl:role_target('builder', {
    runtime = eff_rt,
    model = explicit_model,
  }) or Roles.resolve_role_target(ctrl.config, ctrl.session, 'builder', {
    runtime = eff_rt,
    model = explicit_model,
  })
  if eff_rt ~= 'native' then
    return { model = bt and bt.model or nil, effort = node.effort, role_hint = node.role }
  end
  local rt_cfg = ctrl:routing()
  local roles_now = ctrl:roles()
  -- Resolve Native model strictly via `role_target('builder', { runtime = 'native' })`
  -- so an external default runtime's model NEVER leaks into a Native node (R1-06)!
  local native_bt = ctrl.role_target and ctrl:role_target('builder', { runtime = 'native' })
    or Roles.resolve_role_target(ctrl.config, ctrl.session, 'builder', { runtime = 'native' })
  local default_model = (native_bt and native_bt.model) or ctrl.config.model or (ctrl.backend and ctrl.backend.default_model and ctrl.backend:default_model()) or 'gpt-4.1'
  local user_pinned_model = (native_bt and native_bt.source == 'session_override' and native_bt.explicit_model) and rt_cfg.respect_explicit_model ~= false
  local user_pinned_preset = ctrl.session.roles ~= nil and ctrl.session.roles.preset ~= nil and rt_cfg.respect_explicit_model ~= false

  if user_pinned_model then
    return { model = default_model, effort = node.effort, role_hint = node.role }
  end

  local ModelRouter = require('coagent.agent.model_router')
  local cands, infos = ModelRouter.resolve_candidates(rt_cfg, ctrl.config, roles_now, default_model, ctrl.backend, {})
  local cand_set = {}
  for _, m in ipairs(cands) do
    cand_set[m] = true
  end
  local allowed_set = nil
  if type(rt_cfg.allowed_models) == 'table' and #rt_cfg.allowed_models > 0 then
    allowed_set = {}
    for _, m in ipairs(rt_cfg.allowed_models) do
      allowed_set[m] = true
    end
  end

  local rec_model = explicit_model
  if rec_model and allowed_set and not allowed_set[rec_model] then
    rec_model = nil
  end
  if rec_model and #cands > 0 and not cand_set[rec_model] then
    -- Only honor director recommendation when model is known/available or backend is mock without list
    if next(infos) ~= nil then
      rec_model = nil
    end
  end

  -- When Model/Execution Routing is active in adaptive mode, delegate routing
  -- decisions to the existing router (no duplicate router implementation!).
  if rt_cfg.mode == 'adaptive' and not user_pinned_preset then
    local ExecutionRouter = require('coagent.agent.execution_router')
    local exec_cfg = ExecutionRouter.resolve_config(rt_cfg)
    local bud = ctrl:budgets()
    local u = self:cumulative_usage(nil)
    local btok = Usage.budget_tokens(u)
    local pressure = bud and bud.tokens and bud.tokens > 0 and (btok / bud.tokens) >= (tonumber(rt_cfg.budget_pressure_ratio) or 0.80) or false
    local prompt_text = tostring(node.task or node.title or '')
    if exec_cfg.enabled then
      local dec = ExecutionRouter.select_profile({
        config = ctrl.config,
        session = ctrl.session,
        rt_cfg = rt_cfg,
        roles = roles_now,
        prompt = prompt_text,
        task_spec = run.task_spec,
        default_model = rec_model or default_model,
        candidates = cands,
        model_infos = infos,
        ledger = ctrl:get_routing_ledger(),
        user_override = false,
        budget_pressure = pressure,
        research_enabled = ctrl:research().enabled == true,
      })
      if dec and dec.profile then
        return {
          model = dec.model,
          effort = node.effort or dec.effort,
          profile = dec.profile,
          role_hint = node.role,
        }
      end
    else
      local dec = ModelRouter.select({
        config = ctrl.config,
        session = ctrl.session,
        prompt = prompt_text,
        task_spec = run.task_spec,
        role = node.role == 'lead' and 'lead' or 'builder',
        default_model = rec_model or default_model,
        default_effort = node.effort,
        user_override = false,
        candidates = cands,
        model_infos = infos,
        ledger = ctrl:get_routing_ledger(),
        budget_pressure = pressure,
        research_enabled = ctrl:research().enabled == true,
      })
      if dec then
        return {
          model = dec.model,
          effort = node.effort or dec.effort,
          role_hint = node.role,
        }
      end
    end
  end

  return {
    model = rec_model,
    effort = node.effort,
    role_hint = node.role,
  }
end

--- Build a compact, focused prompt for an `agent` node (never floods full history).
---@param run table
---@param node table
---@param attempt integer
---@return string
function GraphEngine:_build_node_prompt(run, node, attempt)
  local parts = {
    string.format('[Task Graph %s (rev %d) · Node %s (%s) · Attempt %d/%d]', run.graph.graph_id, run.graph.revision, node.id, tostring(node.title or node.id), attempt, node.max_attempts),
    'Original User Request (authoritative): ' .. tostring(run.original_request),
    'Node Objective: ' .. tostring(node.task or node.title),
  }
  if #(run.approved_constraints or {}) > 0 then
    table.insert(parts, 'Constraints (must obey):\n- ' .. table.concat(run.approved_constraints, '\n- '))
  end
  if #(node.acceptance_criteria or {}) > 0 then
    table.insert(parts, 'Node Acceptance Criteria:\n- ' .. table.concat(node.acceptance_criteria, '\n- '))
  end
  if #(node.verification or {}) > 0 then
    local vlines = {}
    for _, v in ipairs(node.verification) do
      if v.command then
        table.insert(vlines, string.format('- Run `%s` (expect exit %d)', v.command, v.expect_exit or 0))
      elseif v.path then
        table.insert(vlines, string.format('- Produce artifact `%s`', v.path))
      elseif v.description then
        table.insert(vlines, '- ' .. v.description)
      end
    end
    if #vlines > 0 then
      table.insert(parts, 'Objective Verification Requirements:\n' .. table.concat(vlines, '\n'))
    end
  end

  -- Compact predecessor / dependency outputs ONLY
  local relevant_prev = {}
  local seen = {}
  local function add_prev(pid)
    if pid and not seen[pid] and run.completed_summaries[pid] then
      seen[pid] = true
      local art = run.completed_artifacts[pid]
      local line = string.format('- %s: %s', pid, util.clip(run.completed_summaries[pid], 280))
      if art and #art > 0 then
        line = line .. ' [artifacts: ' .. table.concat(art, ', ') .. ']'
      end
      table.insert(relevant_prev, line)
    end
  end
  for _, dep in ipairs(node.depends_on or {}) do
    add_prev(dep)
  end
  for _, e in ipairs(run.graph.edges or {}) do
    if e.to == node.id then
      add_prev(e.from)
    end
  end
  if #relevant_prev > 0 then
    table.insert(parts, 'Relevant Predecessor Outputs:\n' .. table.concat(relevant_prev, '\n'))
  end

  table.insert(parts, 'Graph State Overview:\n' .. TaskGraph.compact_summary(run.graph, run, node.id))

  if run.node_feedback and run.node_feedback[node.id] then
    table.insert(parts, run.node_feedback[node.id])
  end
  return table.concat(parts, '\n\n')
end

--- Deterministic fingerprint of a node's semantic contract (used to detect
--- changes during Replanning / `/graph edit` that invalidate prior results).
---@param node table?
---@return string
local function node_fingerprint(node)
  if type(node) ~= 'table' then
    return ''
  end
  local ok, enc = pcall(vim.json.encode, {
    type = node.type,
    task = node.task,
    depends_on = node.depends_on or {},
    inputs = node.inputs or {},
    outputs = node.outputs or {},
    acceptance_criteria = node.acceptance_criteria or {},
    verification = node.verification or {},
    readonly = node.readonly == true,
  })
  return vim.fn.sha256(ok and enc or tostring(node.id or ''))
end

--- Snapshot SHA-256 hashes of workspace artifacts produced or verified by `node`.
---@param ctrl Coagent.Controller
---@param run table
---@param node table
---@return table<string, string>
local function snapshot_node_artifacts(ctrl, run, node)
  local hashes = {}
  local paths = {}
  local seen = {}
  local function add(p)
    if type(p) == 'string' and vim.trim(p) ~= '' and not seen[p] then
      seen[p] = true
      table.insert(paths, p)
    end
  end
  for _, p in ipairs((run.completed_artifacts and run.completed_artifacts[node.id]) or {}) do
    add(p)
  end
  for _, v in ipairs(node.verification or {}) do
    if v.type == 'artifact' and v.path then
      add(v.path)
    end
  end
  for _, p in ipairs(node.outputs or {}) do
    -- Only hash outputs that correspond to actual workspace files
    local info = ctrl.ws and ctrl.ws:check(p) or nil
    if info and info.inside and not info.symlink_escape and info.exists and not info.is_dir then
      add(p)
    end
  end
  for _, rel in ipairs(paths) do
    local info = ctrl.ws and ctrl.ws:check(rel) or nil
    if info and info.inside and not info.symlink_escape and info.exists and not info.is_dir then
      local content = util.read_file(info.real or info.abs)
      if content ~= nil then
        hashes[rel] = vim.fn.sha256(content)
      end
    end
  end
  return hashes
end

--- Re-validate all `succeeded` nodes on resume, replan, or graph edit:
---   1. Invalidate any node whose definition fingerprint changed.
---   2. Invalidate any node whose recorded artifact was deleted or modified.
---   3. Propagate invalidation transitively to downstream dependent nodes.
---@param run table
---@return table[] invalidated `{ { id = string, reason = string } }`
function GraphEngine:_revalidate_completed_nodes(run)
  local ctrl = self.ctrl
  local nmap = TaskGraph.node_map(run.graph)
  run.node_fingerprints = run.node_fingerprints or {}
  run.node_artifact_hashes = run.node_artifact_hashes or {}
  run.invalidations = run.invalidations or {}

  local invalid_reasons = {}
  -- Pass 1: direct invalidation (definition drift or artifact deletion/modification)
  for _, n in ipairs(run.graph.nodes or {}) do
    if run.node_states[n.id] == 'succeeded' then
      local old_fp = run.node_fingerprints[n.id]
      if old_fp and old_fp ~= node_fingerprint(n) then
        invalid_reasons[n.id] = 'node definition changed'
      end
      if not invalid_reasons[n.id] then
        local hashes = run.node_artifact_hashes[n.id] or {}
        for rel, old_hash in pairs(hashes) do
          local info = ctrl.ws and ctrl.ws:check(rel) or nil
          if not (info and info.inside and not info.symlink_escape and info.exists and not info.is_dir) then
            invalid_reasons[n.id] = 'artifact missing: ' .. rel
            break
          end
          local content = util.read_file(info.real or info.abs)
          if content == nil or vim.fn.sha256(content) ~= old_hash then
            invalid_reasons[n.id] = 'artifact modified on disk: ' .. rel
            break
          end
        end
      end
      -- Also check explicit artifact verification paths even if hash wasn't saved (legacy restore)
      if not invalid_reasons[n.id] then
        for _, v in ipairs(n.verification or {}) do
          if v.type == 'artifact' and v.path then
            local info = ctrl.ws and ctrl.ws:check(v.path) or nil
            if not (info and info.inside and not info.symlink_escape and info.exists and not info.is_dir) then
              invalid_reasons[n.id] = 'required artifact missing: ' .. v.path
              break
            end
          end
        end
      end
    end
  end

  -- Pass 2: transitive downstream invalidation along depends_on & edges
  local changed = true
  while changed do
    changed = false
    for _, n in ipairs(run.graph.nodes or {}) do
      if run.node_states[n.id] == 'succeeded' and not invalid_reasons[n.id] then
        for _, dep in ipairs(n.depends_on or {}) do
          if invalid_reasons[dep] or (nmap[dep] and run.node_states[dep] ~= 'succeeded') then
            invalid_reasons[n.id] = 'upstream dependency `' .. dep .. '` invalidated'
            changed = true
            break
          end
        end
      end
    end
    for _, e in ipairs(run.graph.edges or {}) do
      if run.node_states[e.to] == 'succeeded' and not invalid_reasons[e.to] then
        if invalid_reasons[e.from] then
          invalid_reasons[e.to] = 'upstream node `' .. e.from .. '` invalidated'
          changed = true
        end
      end
    end
  end

  local out = {}
  for _, n in ipairs(run.graph.nodes or {}) do
    local reason = invalid_reasons[n.id]
    if reason then
      run.node_states[n.id] = 'pending'
      run.node_loop_states[n.id] = nil
      run.node_feedback[n.id] = nil
      run.node_fingerprints[n.id] = nil
      run.node_artifact_hashes[n.id] = nil
      run.completed_summaries[n.id] = nil
      local rec = { id = n.id, reason = reason, ts = os.time() }
      table.insert(out, rec)
      table.insert(run.invalidations, rec)
    end
  end
  return out
end

--- Run deterministic verification specs (command/test_suite/build via existing
--- run_command tool with full permissions/approval/sandbox, artifact check via
--- ws:check, research_ledger). Supports an optional `opts.ws` so worktree
--- branches reuse the EXACT same verification & permission boundary!
--- Unknown verification spec types fail closed (`all_ok = false`).
---@param specs table[]
---@param gen integer
---@param opts {research_snap_before:table?, ws:Coagent.Workspace?, skip_gen_check:boolean?}?
---@return table[] evidence_entries, boolean all_ok
function GraphEngine:_run_verification_specs(specs, gen, opts)
  opts = opts or {}
  local ctrl = self.ctrl
  local target_ws = opts.ws or ctrl.ws
  local out = {}
  local all_ok = true
  for _, spec in ipairs(specs or {}) do
    if not opts.skip_gen_check and ctrl.gen ~= gen then
      return out, false
    end
    if spec.type == 'artifact' and spec.path then
      local p = target_ws:check(spec.path)
      local ok = false
      local summary = 'missing artifact'
      if p and p.inside and not p.symlink_escape then
        local st = vim.uv.fs_stat(p.real or p.abs)
        if st and st.type == 'file' then
          if spec.non_empty ~= false and (st.size or 0) <= 0 then
            summary = 'artifact file is empty: ' .. spec.path
          else
            ok = true
            summary = string.format('artifact verified (%d bytes): %s', st.size or 0, spec.path)
          end
        else
          summary = 'artifact not found: ' .. spec.path
        end
      elseif p and not p.inside then
        summary = 'artifact path outside workspace: ' .. spec.path
      end
      if not ok then
        all_ok = false
      end
      table.insert(out, {
        type = 'artifact',
        provenance = 'deterministic',
        post_edit = true,
        path = spec.path,
        ok = ok,
        status = ok and 'verified' or 'missing',
        summary = summary,
      })
    elseif (spec.type == 'command' or spec.type == 'test_suite' or spec.type == 'build') and spec.command then
      -- Execute strictly through existing run_command tool + permissions + sandbox!
      local tool = ctrl.registry:get('run_command')
      if not tool then
        all_ok = false
        table.insert(out, {
          type = 'command_result',
          provenance = 'deterministic',
          command = spec.command,
          ok = false,
          exit_code = 1,
          summary = 'run_command tool unavailable',
        })
      else
        local prepared, perr = tool.prepare({ command = spec.command }, { ws = target_ws, config = ctrl.config })
        if not prepared then
          all_ok = false
          table.insert(out, {
            type = 'command_result',
            provenance = 'deterministic',
            command = spec.command,
            ok = false,
            exit_code = 1,
            summary = 'prepare failed: ' .. tostring(perr),
          })
        else
          local function build_verify_perm_obj()
            local perm_obj = ctrl.permissions
            local force_readonly = (opts.readonly == true)
              or (ctrl.effective_readonly and ctrl:effective_readonly() == true)
            if perm_obj and (target_ws ~= ctrl.ws or force_readonly) then
              local Permissions = require('coagent.agent.permissions')
              local pcfg = ctrl.config
              if perm_obj.mode == 'auto' and target_ws ~= ctrl.ws then
                pcfg = vim.deepcopy(ctrl.config)
                pcfg.auto = pcfg.auto or {}
                pcfg.auto.workspaces = vim.deepcopy(pcfg.auto.workspaces or {})
                table.insert(pcfg.auto.workspaces, target_ws.root)
              end
              perm_obj = Permissions.new(pcfg, target_ws)
              perm_obj:set_mode(ctrl.permissions.mode, true)
              perm_obj.grants = ctrl.permissions.grants
              perm_obj.rules = ctrl.permissions.rules
              perm_obj.skills = ctrl.permissions.skills
              if force_readonly or (ctrl.permissions.effective_mode and ctrl.permissions:effective_mode() == 'readonly') then
                perm_obj:set_task_readonly(true)
              end
            end
            return perm_obj
          end
          local perm = build_verify_perm_obj():decide(tool, { command = spec.command }, prepared)
          if perm.action == 'deny' then
            all_ok = false
            table.insert(out, {
              type = 'command_result',
              provenance = 'deterministic',
              command = spec.command,
              ok = false,
              exit_code = 126,
              summary = 'permission denied: ' .. tostring(perm.reason or 'denied'),
            })
          else
            local allowed = perm.action == 'allow'
            local deny_summary = 'verification command denied by user/permissions'
            if not allowed and perm.action == 'ask' then
              local vitem = ctrl:_add({
                type = 'tool',
                tool = 'run_command',
                kind = 'exec',
                title = 'Verify: ' .. spec.command,
                status = 'awaiting_approval',
                reason = perm.reason,
              })
              local fut = async.future()
              local entry = { item = vitem, future = fut, prepared = prepared, tool = tool }
              local unreg_cancel = nil
              if type(opts.register_cancel) == 'function' then
                unreg_cancel = opts.register_cancel(function()
                  if not entry.settled then
                    if ctrl._drop_approval_entry then
                      ctrl:_drop_approval_entry(entry)
                    elseif ctrl.pending_approval == entry then
                      ctrl.pending_approval = nil
                    end
                    fut.resolve({ action = 'deny', reason = 'cancelled' })
                  end
                end)
              end
              if ctrl._enqueue_approval then
                ctrl:_enqueue_approval(entry)
              else
                ctrl.pending_approval = entry
                ctrl.events:emit('approval_request', vitem)
              end
              local d = fut.wait()
              if type(unreg_cancel) == 'function' then
                pcall(unreg_cancel)
              end
              if ctrl._drop_approval_entry then
                ctrl:_drop_approval_entry(entry)
              end
              async.main()
              if (type(opts.is_cancelled) == 'function' and opts.is_cancelled()) or (not opts.skip_gen_check and ctrl.gen ~= gen) then
                vitem.status = 'cancelled'
                ctrl:_update(vitem)
                return out, false
              end
              allowed = type(d) == 'table' and (d.action == 'approve' or d.action == 'approve_always')
              -- Round-4 P0-1: Re-evaluate `Permissions:decide()` AFTER approval wait and
              -- IMMEDIATELY BEFORE `tool.run()` so switching to readonly while the approval
              -- prompt is open blocks execution of the command itself!
              if allowed then
                local post_perm = build_verify_perm_obj():decide(tool, { command = spec.command }, prepared)
                if post_perm.action == 'deny' then
                  allowed = false
                  deny_summary = 'permission denied after approval: ' .. tostring(post_perm.reason or 'denied')
                else
                  perm = post_perm
                end
              end
              vitem.status = allowed and 'done' or 'denied'
              ctrl:_update(vitem)
            end
            if not allowed then
              all_ok = false
              table.insert(out, {
                type = 'command_result',
                provenance = 'deterministic',
                command = spec.command,
                ok = false,
                exit_code = 126,
                summary = deny_summary,
              })
            else
              local res = tool.run({ command = spec.command }, { ws = target_ws, config = ctrl.config, ctrl = ctrl, sandbox = perm.sandbox }, prepared)
              local exit_code = res and res.meta and tonumber(res.meta.exit_code or res.meta.code)
              if exit_code == nil then
                exit_code = (res and res.ok) and 0 or 1
              end
              local parsed = EvidenceLoop.parse_command_output(spec.command, res and res.output or '', exit_code)
              local expect = spec.expect_exit ~= nil and tonumber(spec.expect_exit) or 0
              local ok = (exit_code == expect) and (parsed.failed == nil or parsed.failed == 0)
              if not ok then
                all_ok = false
              end
              table.insert(out, {
                type = parsed.is_test and 'test_result' or (parsed.is_build and 'build_check' or 'command_result'),
                provenance = 'deterministic',
                post_edit = true,
                command = spec.command,
                ok = ok,
                exit_code = exit_code,
                passed = parsed.passed,
                failed = parsed.failed,
                summary = (res and (res.summary or util.clip(res.output or '', 240))) or '',
              })
            end
          end
        end
      end
    elseif spec.type == 'research_ledger' then
      local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
      local ok = false
      local summary = 'no fresh research evidence or hypothesis progress recorded'
      if ok_rl and ctrl.ledger then
        if opts.research_snap_before then
          -- Freshness check: require structural progress since THIS node started
          -- so stale pre-existing entries in research.md never satisfy verification!
          local after = RL.progress_snapshot(ctrl.ledger, ctrl.experiments)
          local diff = RL.diff_progress(opts.research_snap_before, after)
          if diff.progressed then
            ok = true
            summary = 'fresh research progress verified: ' .. table.concat(diff.reasons or {}, ', ')
          else
            summary = 'no new evidence or hypothesis status change recorded during this node (stale research.md ignored)'
          end
        else
          local evs = RL.list(ctrl.ledger, 'evidence')
          local hyps = RL.list(ctrl.ledger, 'hypothesis')
          if #evs > 0 or #hyps > 0 then
            ok = true
            summary = string.format('research.md contains %d evidence and %d hypotheses', #evs, #hyps)
          end
        end
      end
      if not ok then
        all_ok = false
      end
      table.insert(out, {
        type = 'research_ledger',
        provenance = 'deterministic',
        post_edit = true,
        ok = ok,
        summary = summary,
      })
    else
      -- Fail closed on any unsupported/malformed verification spec!
      all_ok = false
      table.insert(out, {
        type = 'unsupported_verification',
        provenance = 'deterministic',
        ok = false,
        summary = 'unsupported or incomplete verification spec: ' .. tostring(spec.type or 'unknown'),
      })
    end
  end
  return out, all_ok
end

--- Advance the Graph Engine by one deterministic step (sequential v1).
function GraphEngine:_step_next()
  local ctrl = self.ctrl
  local run = self:run()
  if not (ctrl and run) or run.state ~= 'running' or run.user_stopped then
    return
  end
  if ctrl:busy() or self._busy_verify then
    return
  end

  -- Check Research Question change approval guard (preserves Research Mode safety)
  if run.research_initial_rq_sig then
    local now_rq = self:_rq_signature()
    local rcfg = ctrl:research()
    if rcfg and rcfg.loop and rcfg.loop.require_rq_approval ~= false and now_rq and now_rq ~= run.research_initial_rq_sig then
      run.state = 'waiting_approval'
      run.pending_approval_node = '__rq_change__'
      run.stop_reason = 'active Research Question changed — run `/graph approve` to accept or `/graph stop` to halt'
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      return
    end
  end

  -- Promote any pending dependency-satisfied nodes BEFORE checking if work remains
  local nmap_step = TaskGraph.node_map(run.graph)
  local has_in_step = {}
  for _, e in ipairs(run.graph.edges or {}) do
    has_in_step[e.to] = true
  end
  for _, n in ipairs(run.graph.nodes or {}) do
    if run.node_states[n.id] == 'pending' and not has_in_step[n.id] and #(n.depends_on or {}) > 0 and self:_deps_satisfied(run, n) then
      run.node_states[n.id] = 'ready'
      if not vim.tbl_contains(run.ready_queue, n.id) then
        table.insert(run.ready_queue, n.id)
      end
    end
  end
  local has_runnable = false
  for _, nid in ipairs(run.ready_queue or {}) do
    local n = nmap_step[nid]
    if n and run.node_states[nid] == 'ready' and self:_deps_satisfied(run, n) then
      has_runnable = true
      break
    end
  end
  if not has_runnable then
    -- Round-6 P1-1: If NO work remains (e.g. a 1-node graph just completed its 1st step
    -- with `max_total_steps = 1`, or consumed 100/100 tokens), finish cleanly instead of
    -- tripping the pre-launch budget gate!
    return self:_maybe_finish_graph()
  end

  -- Enforce logical-task / session / monthly / graph budgets BEFORE launching next node
  local berr = self:_check_graph_budgets(run)
  if berr then
    return self:_finish_graph('failed', berr)
  end

  -- Safe bounded parallel execution for independent ready worktree-isolated external nodes
  -- P1-3: Cap batch size by remaining `max_total_steps` so parallel launches NEVER exceed step budget!
  local max_conc = tonumber(run.graph.max_concurrency) or 1
  if run.graph.max_total_steps then
    local rem_steps = math.max(0, run.graph.max_total_steps - #(run.instances or {}))
    if rem_steps <= 0 then
      return self:_finish_graph('failed', string.format('reached graph max_total_steps (%d)', run.graph.max_total_steps))
    end
    max_conc = math.min(max_conc, rem_steps)
  end
  if max_conc > 1 and #run.ready_queue >= 2 then
    local batch = self:_pop_parallel_worktree_batch(run, max_conc)
    if #batch >= 2 then
      return self:_run_parallel_worktree_batch(run, batch)
    end
  end

  local node = self:_pop_ready_node(run)
  if not node then
    return self:_maybe_finish_graph()
  end

  -- Node-level explicit approval gate (approval node or node.approval_required)
  local next_run_seq = (run.node_run_counts[node.id] or 0) + 1
  local approval_key = node.id .. '#' .. tostring(next_run_seq)
  if (node.type == 'approval' or node.approval_required) and run.approved_instances[approval_key] == nil then
    run.state = 'waiting_approval'
    run.pending_approval_node = node.id
    run.node_states[node.id] = 'blocked'
    -- Put node back at front of ready_queue so approve resumes it directly
    table.insert(run.ready_queue, 1, node.id)
    ctrl:notice('info', string.format('Task Graph waiting for approval at node `%s` (%s): %s\nRun `/graph approve` or `/graph reject` (or `/graph stop`).', node.id, node.title, tostring(node.approval_prompt or node.task or 'Approve to continue')))
    self:_sync_ui()
    ctrl:save()
    return
  end

  -- Allocate immutable execution instance ID (preserves history across cycles!)
  run.node_run_counts[node.id] = next_run_seq
  local loop_state = run.node_loop_states[node.id]
  if not loop_state then
    loop_state = EvidenceLoop.new_state({
      max_attempts = node.max_attempts,
      max_same_failure = 2,
      max_no_progress = 2,
      allow_replan = (run.replan_count or 0) < (run.max_replans or 0),
    })
    run.node_loop_states[node.id] = loop_state
  else
    loop_state.allow_replan = (run.replan_count or 0) < (run.max_replans or 0)
  end

  local attempt = (loop_state.attempt or 0) + 1
  run.node_attempts[node.id] = attempt
  local inst_id = string.format('%s#%d', node.id, next_run_seq)
  local r_snap_before = nil
  if ctrl.ledger then
    local needs_rsnap = (ctrl.research and ctrl:research().enabled)
    if not needs_rsnap then
      for _, v in ipairs(node.verification or {}) do
        if v.type == 'research_ledger' then
          needs_rsnap = true
          break
        end
      end
    end
    if needs_rsnap then
      local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
      if ok_rl then
        r_snap_before = RL.progress_snapshot(ctrl.ledger, ctrl.experiments)
      end
    end
  end
  local inst = {
    instance_id = inst_id,
    node_id = node.id,
    node_type = node.type,
    attempt = attempt,
    revision = run.graph.revision,
    state = 'running',
    started_at = os.time(),
    ended_at = nil,
    research_snap_before = r_snap_before,
    result = nil,
  }
  table.insert(run.instances, inst)
  run.node_states[node.id] = 'running'
  run.active_node_id = node.id
  run.active_instance_id = inst_id
  self:_sync_ui()
  ctrl:save()

  if node.type == 'terminal' then
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      attempt = attempt,
      verification_status = 'not_required',
      goal_status = 'achieved',
      summary = 'terminal node reached: ' .. tostring(node.title or node.id),
    })
    return self:_complete_node_attempt(node, inst, res, {})
  end

  if node.type == 'approval' then
    local approved = run.approved_instances[approval_key] == true
    local res = EvidenceLoop.build_result({
      state = 'COMPLETED',
      attempt = attempt,
      evidence = {
        {
          type = 'user_approval',
          provenance = 'deterministic',
          ok = approved,
          status = approved and 'approved' or 'rejected',
          summary = approved and 'approved by user' or 'rejected by user',
        },
      },
      goal_status = approved and 'achieved' or 'not_achieved',
    })
    return self:_complete_node_attempt(node, inst, res, { approved = approved })
  end

  if node.type == 'verify' then
    self._busy_verify = true
    local gen = ctrl.gen
    async.run(function()
      local evs, all_ok = self:_run_verification_specs(node.verification or {}, gen, {
        readonly = node.readonly == true,
      })
      vim.schedule(function()
        self._busy_verify = false
        if run.state ~= 'running' or run.user_stopped then
          return
        end
        local res = EvidenceLoop.build_result({
          state = 'COMPLETED',
          attempt = attempt,
          require_verification = true,
          evidence = evs,
          explicit_artifacts_verified = all_ok and #evs > 0,
          verification_status = all_ok and (#evs > 0 and 'passed' or 'unverified') or 'failed',
          goal_status = all_ok and (#evs > 0 and 'achieved' or 'not_achieved') or 'not_achieved',
        })
        self:_complete_node_attempt(node, inst, res, {})
      end)
    end)
    return
  end

  if node.type == 'decision' then
    -- Evaluate deterministic predecessor state first; invoke bounded read-only
    -- LLM classifier ONLY when semantic decision_options are provided.
    local prev_result = nil
    for _, e in ipairs(run.graph.edges or {}) do
      if e.to == node.id and run.node_last_result[e.from] then
        prev_result = run.node_last_result[e.from]
      end
    end
    if #(node.decision_options or {}) == 0 then
      local res = prev_result and vim.deepcopy(prev_result)
        or EvidenceLoop.build_result({ state = 'COMPLETED', attempt = attempt, verification_status = 'not_required', goal_status = 'achieved' })
      return self:_complete_node_attempt(node, inst, res, {})
    end

    self._busy_verify = true
    local gen = ctrl.gen
    async.run(function()
      -- Pre-call budget check before decision LLM call
      local dberr = self:_check_graph_budgets(run)
      if dberr then
        vim.schedule(function()
          self._busy_verify = false
          self:_finish_graph('failed', dberr)
        end)
        return
      end
      local Roles = require('coagent.agent.roles')
      local td_target = ctrl.role_target and ctrl:role_target('task_director')
        or Roles.resolve_role_target(ctrl.config, ctrl.session, 'task_director')
      local td_rt = (td_target and td_target.runtime) or 'native'
      local model = (td_target and td_target.model) or (td_rt == 'native' and (TaskDirector.model_for(ctrl:roles()) or ctrl:active_model()) or nil)
      local opts_str = table.concat(node.decision_options, ', ')
      local prompt = table.concat({
        'You are a bounded read-only Decision Node classifier for coagent.nvim.',
        'Choose EXACTLY ONE option from: [' .. opts_str .. ']',
        'Node Question: ' .. tostring(node.task or node.title),
        'Graph Context:\n' .. TaskGraph.compact_summary(run.graph, run, node.id),
        prev_result and ('Previous Node Result: ' .. vim.json.encode(prev_result)) or '',
        'Respond with ONLY JSON: {"decision": "<one option>", "reason": "concise rationale"}',
      }, '\n\n')
      local obackend = (ctrl.orchestration_backend and ctrl:orchestration_backend(td_rt)) or ctrl.backend
      local resp, err = obackend:ask({
        model = model,
        headless = true,
        role = 'graph_decision',
        system_prompt = 'Return only valid JSON choosing one allowed decision option based strictly on observed evidence.',
        messages = { { role = 'user', content = prompt } },
        tools = {},
        timeout_ms = 60000,
      })
      vim.schedule(function()
        self._busy_verify = false
        if run.state ~= 'running' or run.user_stopped or ctrl.gen ~= gen then
          return
        end
        if resp then
          local eff_rt = (obackend and obackend.is_runtime_bridge and obackend.runtime_id) or td_rt or 'native'
          local rec_model = (resp and resp.model) or model or eff_rt
          local u_opts = { rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates, runtime_id = eff_rt }
          Usage.add(run.usage, 'graph_decision', rec_model, resp, 'graph_decision', u_opts)
          Usage.add(run.node_usage[node.id], 'graph_decision', rec_model, resp, 'graph_decision', u_opts)
          if ctrl._record_role then
            ctrl:_record_role('graph_decision', rec_model, resp, { runtime_id = eff_rt })
          end
        end
        local picked, rationale = nil, nil
        if resp and resp.content then
          local obj = util.extract_json(resp.content, { 'decision' }) or util.extract_json(resp.content)
          if type(obj) == 'table' and type(obj.decision) == 'string' then
            local cand = vim.trim(obj.decision)
            for _, opt in ipairs(node.decision_options) do
              if opt:lower() == cand:lower() then
                picked = opt
                break
              end
            end
            rationale = obj.reason
          end
        end
        if not picked then
          local res = EvidenceLoop.build_result({
            state = 'FAILED',
            attempt = attempt,
            failure_type = 'inconclusive',
            summary = 'decision node failed to pick valid option: ' .. tostring(err or 'invalid output'),
          })
          return self:_complete_node_attempt(node, inst, res, {})
        end
        local res = EvidenceLoop.build_result({
          state = 'COMPLETED',
          attempt = attempt,
          verification_status = 'not_required',
          goal_status = 'achieved',
          summary = string.format('decision=%s (%s)', picked, tostring(rationale or '')),
        })
        res.decision = picked
        self:_complete_node_attempt(node, inst, res, { decision = picked })
      end)
    end)
    return
  end

  -- Standard `agent` node: resolve Runtime + Model + Effort via unified gateway (P1-4)
  local plan = self:_resolve_node_execution(run, node)
  if plan.policy_blocked then
    local res = EvidenceLoop.build_result({
      state = 'BLOCKED',
      attempt = attempt,
      permission_blocked = true,
      message = tostring(plan.reason),
      summary = 'runtime policy blocked node: ' .. tostring(plan.reason),
    })
    return self:_complete_node_attempt(node, inst, res, {})
  end
  local node_rt = plan.runtime_id
  local resolved = plan
  -- Final mandatory policy check on every execution & retry (even if project_policies or readonly tightened mid-session)
  local eff_ro = (ctrl.effective_readonly and ctrl:effective_readonly({ readonly = node.readonly == true })) or (node.readonly == true)
  if node_rt and node_rt ~= 'native' then
    local ok_pol, perr = require('coagent.runtime').check_policy(node_rt, ctrl.config, {
      readonly = eff_ro,
      workspace_root = ctrl.ws and ctrl.ws.root or nil,
    })
    if not ok_pol then
      local res = EvidenceLoop.build_result({
        state = 'BLOCKED',
        attempt = attempt,
        permission_blocked = true,
        message = tostring(perr),
        summary = 'runtime policy blocked node: ' .. tostring(perr),
      })
      return self:_complete_node_attempt(node, inst, res, {})
    end
    -- Decouple `isolation = 'worktree'` from concurrency (P1-4) AND preserve
    -- the Router-selected runtime, model, and effort!
    if node.isolation == 'worktree' then
      -- Undo the pre-allocated sequential instance record since `_run_parallel_worktree_batch`
      -- manages the unified worktree batch lifecycle (handles, verification, atomic adoption, cleanup).
      table.remove(run.instances)
      run.node_run_counts[node.id] = math.max(0, (run.node_run_counts[node.id] or 1) - 1)
      run.active_node_id = nil
      run.active_instance_id = nil
      run.node_states[node.id] = 'ready'
      return self:_run_parallel_worktree_batch(run, { plan })
    end
  end
  inst.runtime_id = node_rt
  inst.model = resolved.model
  inst.role = resolved.role_hint
  local prompt = self:_build_node_prompt(run, node, attempt)
  local seq_to = (node_rt and node_rt ~= 'native') and require('coagent.runtime').resolve_timeouts(node_rt, ctrl.config, {
    timeout_ms = node.timeout_ms,
    idle_timeout_ms = node.idle_timeout_ms,
    tool_idle_timeout_ms = node.tool_idle_timeout_ms,
    approval_timeout_ms = node.approval_timeout_ms,
    role = 'builder',
  }) or nil
  local ok, err = ctrl:submit(prompt, {
    input = string.format('[graph:%s] %s', node.id, tostring(node.title or node.id)),
    skip_plan = true,
    skip_director = true,
    skip_graph = true,
    suppress_supervisor = true,
    graph_node_id = node.id,
    graph_instance_id = inst_id,
    runtime = node_rt,
    readonly = eff_ro,
    model = resolved.model,
    effort = resolved.effort,
    timeout_ms = seq_to and seq_to.hard_timeout_ms or node.timeout_ms,
    idle_timeout_ms = seq_to and seq_to.idle_timeout_ms or node.idle_timeout_ms,
    tool_idle_timeout_ms = seq_to and seq_to.tool_idle_timeout_ms or node.tool_idle_timeout_ms,
    approval_timeout_ms = seq_to and seq_to.approval_timeout_ms or node.approval_timeout_ms,
    execution_profile = resolved.profile,
    node_budget = node.budget,
    require_verification = #(node.verification or {}) > 0,
  })
  if not ok then
    local res = EvidenceLoop.build_result({
      state = 'FAILED',
      attempt = attempt,
      message = tostring(err),
      summary = 'could not start node: ' .. tostring(err),
    })
    self:_complete_node_attempt(node, inst, res, {})
  end
end

--- Resolve effective Runtime ID, model, effort, and role for an `agent` node
--- through ONE shared gateway across sequential, single worktree, and parallel
--- worktree execution (P1-4):
---   1. Resolve initial runtime via unified `role_target('builder')`
---   2. Run `ExecutionRouter.select_runtime()` to finalize Runtime
---   3. Resolve matching model for the FINAL Runtime (never carrying a model
---      from the pre-routing runtime across runtimes!)
---   4. Validate policy for the final Runtime
---@param run table
---@param node table
---@return table plan { node, runtime_id, model, effort, role_hint, profile, policy_blocked?, reason? }
function GraphEngine:_resolve_node_execution(run, node)
  local ctrl = self.ctrl
  local Roles = require('coagent.agent.roles')
  local Runtime = require('coagent.runtime')
  -- 1. Initial runtime from unified role target
  local init_bt = ctrl.role_target and ctrl:role_target('builder', {
    runtime = node.runtime or (run.graph and run.graph.default_runtime),
  }) or Roles.resolve_role_target(ctrl.config, ctrl.session, 'builder', {
    runtime = node.runtime or (run.graph and run.graph.default_runtime),
  })
  local initial_rt = (init_bt and init_bt.runtime) or 'native'
  local final_rt = initial_rt

  -- 2. Execution Routing determines the final Runtime (when node didn't pin one)
  local ok_er, ExecRouter = pcall(require, 'coagent.agent.execution_router')
  if ok_er and ExecRouter.select_runtime and not node.runtime then
    local prev_rt = nil
    for _, dep in ipairs(node.depends_on or {}) do
      local dep_res = run.node_last_result and run.node_last_result[dep]
      if dep_res and dep_res.runtime_id then
        prev_rt = dep_res.runtime_id
      end
    end
    local rsel = ExecRouter.select_runtime({
      config = ctrl.config,
      default_runtime = initial_rt,
      workspace_root = ctrl.ws and ctrl.ws.root or nil,
      node = node,
      previous_runtime = prev_rt,
      ledger = ctrl.get_routing_ledger and ctrl:get_routing_ledger() or nil,
    })
    if rsel and rsel.policy_blocked then
      return {
        node = node,
        runtime_id = initial_rt,
        model = nil,
        effort = node.effort,
        role_hint = node.role,
        policy_blocked = true,
        reason = tostring(rsel.reason),
      }
    elseif rsel and rsel.runtime_id then
      final_rt = rsel.runtime_id
    end
  end

  -- 3. Resolve model strictly for `final_rt` (if routing switched away from
  -- `initial_rt`, do NOT leak `node.model` meant for `initial_rt`!)
  local model_hint = (node.runtime == final_rt or final_rt == initial_rt) and node.model or nil
  local resolved = self:_resolve_node_routing(run, node, final_rt, model_hint)

  -- 4. Validate unified role policy for `final_rt`
  if final_rt ~= 'native' then
    local ok_pol, perr = Runtime.check_role_policy(final_rt, 'builder', ctrl.config, {
      workspace_root = ctrl.ws and ctrl.ws.root or nil,
      readonly = (ctrl.effective_readonly and ctrl:effective_readonly({ readonly = node.readonly == true })) or (node.readonly == true),
    })
    if not ok_pol then
      return {
        node = node,
        runtime_id = final_rt,
        model = resolved.model,
        effort = resolved.effort,
        role_hint = resolved.role_hint,
        profile = resolved.profile,
        policy_blocked = true,
        reason = tostring(perr),
      }
    end
  end

  return {
    node = node,
    runtime_id = final_rt,
    model = resolved.model,
    effort = resolved.effort,
    role_hint = resolved.role_hint,
    profile = resolved.profile,
  }
end

--- Pop up to `max_conc` independent ready `agent` nodes that explicitly declare
--- `isolation == 'worktree'` (never running concurrent writes on the live tree!).
---@param run table
---@param max_conc integer
---@return table[] plans resolved execution plans
function GraphEngine:_pop_parallel_worktree_batch(run, max_conc)
  local nmap = TaskGraph.node_map(run.graph)
  local picks, idxs = {}, {}
  for idx, nid in ipairs(run.ready_queue) do
    local n = nmap[nid]
    if n and run.node_states[nid] == 'ready' and n.type == 'agent' and n.isolation == 'worktree' and not n.approval_required and self:_deps_satisfied(run, n) then
      local plan = self:_resolve_node_execution(run, n)
      if plan.runtime_id ~= 'native' then
        table.insert(picks, plan)
        table.insert(idxs, idx)
        if #picks >= max_conc then
          break
        end
      end
    end
  end
  if #picks < 2 then
    return {}
  end
  for i = #idxs, 1, -1 do
    table.remove(run.ready_queue, idxs[i])
  end
  return picks
end

--- Execute 1 or N independent external-runtime nodes with `isolation = 'worktree'`,
--- each isolated in its own temporary Git worktree.
--- Enforces ALL unified Controller/Runtime security & lifecycle guarantees:
---   * P0-1: Re-evaluates effective readonly & policy BEFORE confirmation, AFTER
---           confirmation / right BEFORE `rt.start()`, AND right BEFORE `apply_to_live()`.
---   * P0-2: Owns handles, worktrees, and pending approval cancels per-batch (`batch`),
---           so stale callbacks from a stopped Graph A can NEVER corrupt Graph B!
---   * P0-3 / P0-4 / P1-3: Strict symlink/protected-path validation & complete large-file diffs.
---   * P1-1 / P1-2: Reuses async `_run_verification_specs(..., { ws = branch_ws })` with full
---           `Permissions:decide`, cancel-aware user approval, sandbox, and refuses adopting
---           unverified or failed changes.
---   * P1-4: Preserves resolved Runtime Routing (`runtime_id`, `model`, `effort`).
---   * P1-5: Checks rollback return values & surfaces rollback failures explicitly.
---@param run table
---@param nodes_or_plans table[] list of nodes OR pre-resolved execution plans
function GraphEngine:_run_parallel_worktree_batch(run, nodes_or_plans)
  local ctrl = self.ctrl
  local Runtime = require('coagent.runtime')
  local Worktree = require('coagent.tools.worktree')
  local rcfg = (ctrl.config and ctrl.config.runtime) or {}

  -- Normalize inputs into resolved execution plans `{ node, runtime_id, model, effort, role_hint }`
  local plans, nodes = {}, {}
  for _, item in ipairs(nodes_or_plans or {}) do
    local plan = item.node and item or self:_resolve_node_execution(run, item)
    table.insert(plans, plan)
    table.insert(nodes, plan.node)
  end

  self._batch_seq = (self._batch_seq or 0) + 1
  local batch_id = self._batch_seq
  local batch = {
    id = batch_id,
    run = run,
    handles = {},
    worktrees = {},
    approvals = {},
    approval_seq = 0,
    cancelled = false,
    finalized = false,
  }
  self._batches = self._batches or {}
  self._batches[batch_id] = batch
  self._active_batch_id = batch_id
  self._busy_verify = true

  local remaining = #plans
  local results_by_id = {}
  local insts_by_id = {}
  local branches_by_id = {} -- { wt, changes, branch_ws, verified_ok }

  local function is_stale()
    return batch.cancelled == true
      or self._active_batch_id ~= batch_id
      or run.user_stopped == true
      or run.state ~= 'running'
      or self:run() ~= run
  end

  local function register_batch_approval_cancel(fn)
    batch.approval_seq = batch.approval_seq + 1
    local aid = batch.approval_seq
    batch.approvals[aid] = fn
    return function()
      batch.approvals[aid] = nil
    end
  end

  -- Clean up ONLY worktrees owned by THIS batch (never touching another batch!)
  local function cleanup_batch_worktrees()
    for nid, br in pairs(branches_by_id) do
      if br.wt then
        pcall(br.wt.cleanup, br.wt)
      end
      batch.worktrees[nid] = nil
    end
    for nid, wt in pairs(batch.worktrees) do
      pcall(wt.cleanup, wt)
      batch.worktrees[nid] = nil
    end
  end

  local function finalize_batch()
    if batch.finalized then
      return
    end
    batch.finalized = true
    -- Hard P0-2 safety gate: check staleness BEFORE touching ANY shared engine fields!
    if is_stale() then
      cleanup_batch_worktrees()
      if self._batches then
        self._batches[batch_id] = nil
      end
      return
    end
    if self._batches then
      self._batches[batch_id] = nil
    end
    if self._active_batch_id == batch_id then
      self._active_batch_id = nil
      self._busy_verify = false
    end

    -- 1. Collect completed branches with edits for conflict detection, AND separate
    --    branches eligible for live adoption (P1-1: NEVER adopt unverified/failed edits,
    --    P1-3: NEVER adopt changes from budget-exceeded branches!).
    local edited_completed = {}
    local adoptable = {}
    local truncated_nodes = {}
    local budget_exceeded_nodes = {}
    for _, n in ipairs(nodes) do
      local br = branches_by_id[n.id]
      local res = results_by_id[n.id]
      if res and res.budget_exceeded == true then
        res.adopted = false
        res.adoption_reason = 'budget_exceeded'
        table.insert(budget_exceeded_nodes, string.format('%s (%s)', n.id, tostring(res.budget_reason or 'budget exceeded')))
      elseif br and br.wt and res and res.execution_status == 'completed' then
        local ch = br.changes or { changed_files = {}, deleted_files = {}, truncated = false }
        local has_changes = #(ch.changed_files or {}) > 0 or #(ch.deleted_files or {}) > 0
        if ch.truncated == true then
          res.adopted = false
          res.adoption_reason = 'incomplete_worktree_snapshot'
          table.insert(truncated_nodes, n.id)
        elseif has_changes then
          table.insert(edited_completed, { node = n, br = br, ch = ch, res = res })
          local ver_st = res.verification_status
          local can_adopt = br.verified_ok ~= false
            and ver_st ~= 'failed'
            and (ver_st ~= 'unverified' or n.allow_unverified_adopt == true)
          if can_adopt then
            table.insert(adoptable, { node = n, br = br, ch = ch, res = res })
          else
            res.adopted = false
            res.adoption_reason = ver_st == 'unverified' and 'unverified' or 'verification_failed'
          end
        end
      elseif br and br.wt and res then
        res.adopted = false
        res.adoption_reason = 'execution_failed'
      end
    end

    -- P1-3: If ANY branch exceeded its node/graph budget, refuse live adoption and halt cleanly!
    if #budget_exceeded_nodes > 0 then
      cleanup_batch_worktrees()
      run.state = 'failed'
      run.stop_reason = 'Budget exceeded during worktree execution — refusing to adopt changes: ' .. table.concat(budget_exceeded_nodes, '; ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res and res.adopted == nil then
          res.adopted = false
          res.adoption_reason = 'budget_exceeded'
        end
        run.node_last_result[n.id] = res
        run.node_states[n.id] = 'failed'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'failed'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    if #truncated_nodes > 0 then
      cleanup_batch_worktrees()
      run.state = 'blocked'
      run.stop_reason = 'Incomplete worktree snapshot detected (refusing auto-adoption): ' .. table.concat(truncated_nodes, ', ')
      for _, n in ipairs(nodes) do
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = results_by_id[n.id]
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 1b. P0-3b: Refuse adopting edits produced by ANY node marked `node.readonly == true`!
    local readonly_violations = {}
    for _, item in ipairs(edited_completed) do
      if item.node.readonly == true then
        item.res.adopted = false
        item.res.adoption_reason = 'readonly_violation'
        table.insert(readonly_violations, item.node.id)
      end
    end
    if #readonly_violations > 0 then
      cleanup_batch_worktrees()
      run.state = 'blocked'
      run.stop_reason = 'Read-only node produced workspace modifications — refusing to adopt changes: ' .. table.concat(readonly_violations, ', ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res and res.adopted == nil then
          res.adopted = false
          res.adoption_reason = 'readonly_violation'
        end
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 2. Cross-branch conflict detection BEFORE mutating live workspace!
    local touched_by = {}
    local conflicts = {}
    local conflict_seen = {}
    local function mark_touch(rel, nid, wt_dir, is_del)
      local hash = '__DELETED__'
      if not is_del then
        local abs = wt_dir .. '/' .. rel
        local body = util.read_file(abs)
        local st = vim.uv.fs_lstat(abs)
        local mtag = (st and type(st.mode) == 'number' and (math.floor(st.mode / 64) % 2 == 1)) and ':100755' or ':100644'
        hash = body ~= nil and (util.sha256(body) .. mtag) or '__MISSING__'
      end
      local prev = touched_by[rel]
      if prev and prev.node_id ~= nid and prev.hash ~= hash then
        if not conflict_seen[rel] then
          conflict_seen[rel] = true
          table.insert(conflicts, { path = rel, nodes = { prev.node_id, nid } })
        end
      else
        touched_by[rel] = { node_id = nid, hash = hash }
      end
    end

    for _, item in ipairs(edited_completed) do
      local wt_dir = item.br.wt.dir or item.br.wt.path
      for _, rel in ipairs(item.ch.changed_files or {}) do
        mark_touch(rel, item.node.id, wt_dir, false)
      end
      for _, rel in ipairs(item.ch.deleted_files or {}) do
        mark_touch(rel, item.node.id, wt_dir, true)
      end
    end

    if #conflicts > 0 then
      cleanup_batch_worktrees()
      local cpaths = vim.tbl_map(function(c)
        return string.format('%s (%s)', c.path, table.concat(c.nodes, ' vs '))
      end, conflicts)
      run.conflict_files = conflicts
      run.state = 'blocked'
      run.stop_reason = 'Parallel worktree conflict detected — no changes adopted: ' .. table.concat(cpaths, ', ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res then
          res.adopted = false
          res.adoption_reason = 'cross_branch_conflict'
        end
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 2a. P0-1 Gate 3: Re-evaluate effective readonly IMMEDIATELY BEFORE adopting into live!
    if #adoptable > 0 and ctrl.effective_readonly and ctrl:effective_readonly() then
      cleanup_batch_worktrees()
      run.state = 'blocked'
      run.stop_reason = 'Workspace switched to read-only while worktree ran — refusing to apply changes to live workspace'
      for _, item in ipairs(adoptable) do
        item.res.adopted = false
        item.res.adoption_reason = 'live_readonly_blocked'
      end
      for _, n in ipairs(nodes) do
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = results_by_id[n.id]
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 2a-bis. P0-3c: Re-evaluate Runtime policy (e.g. mid-run `project_policies.allow_external = false`)
    --         IMMEDIATELY BEFORE adopting into live workspace!
    local late_policy_blocked = {}
    for _, item in ipairs(adoptable) do
      local node_ro = (ctrl.effective_readonly and ctrl:effective_readonly({ readonly = item.node.readonly == true }))
        or (item.node.readonly == true)
      local rt_id = item.res and item.res.runtime_id
      if rt_id and rt_id ~= 'native' then
        local ok_pol, perr = Runtime.check_policy(rt_id, ctrl.config, {
          readonly = node_ro,
          workspace_root = ctrl.ws and ctrl.ws.root or nil,
        })
        if not ok_pol then
          item.res.adopted = false
          item.res.adoption_reason = 'late_policy_blocked'
          table.insert(late_policy_blocked, string.format('%s (%s)', item.node.id, tostring(perr or 'policy_blocked')))
        end
      end
    end
    if #late_policy_blocked > 0 then
      cleanup_batch_worktrees()
      run.state = 'blocked'
      run.stop_reason = 'Runtime policy changed while worktree ran — refusing to apply changes to live workspace: ' .. table.concat(late_policy_blocked, ', ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res and res.adopted == nil then
          res.adopted = false
          res.adoption_reason = 'late_policy_blocked'
        end
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 2a-ter. Round-6 P1-1: Re-evaluate node & graph budgets (including total elapsed
    --         verification/wait duration) IMMEDIATELY BEFORE applying changes to live!
    local late_budget_exceeded = {}
    for _, item in ipairs(adoptable) do
      local total_ms = item.br and item.br.node_t0 and math.max(tonumber(item.br.norm_duration_ms) or 0, util.now() - item.br.node_t0) or nil
      local lb_err = self:_check_node_budget(run, item.node, { post_run = true, duration_ms = total_ms })
        or self:_check_graph_budgets(run, { post_run = true, ignore_step_limit = true })
      if lb_err then
        item.res.adopted = false
        item.res.adoption_reason = 'budget_exceeded'
        item.res.budget_exceeded = true
        item.res.budget_reason = lb_err
        table.insert(late_budget_exceeded, string.format('%s (%s)', item.node.id, lb_err))
      end
    end
    if #late_budget_exceeded > 0 then
      cleanup_batch_worktrees()
      run.state = 'failed'
      run.stop_reason = 'Budget exceeded before live adoption — refusing to apply changes: ' .. table.concat(late_budget_exceeded, '; ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res and res.adopted == nil then
          res.adopted = false
          res.adoption_reason = 'budget_exceeded'
        end
        run.node_last_result[n.id] = res
        run.node_states[n.id] = 'failed'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'failed'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 2b. Pre-flight live workspace conflict check across ALL adoptable branches
    --     BEFORE modifying a single live file (protects concurrent user edits & unsaved buffers!)
    local live_conflicts = {}
    for _, item in ipairs(adoptable) do
      local lc, lu = Worktree.check_live_conflicts(item.br.wt, item.ch)
      for _, f in ipairs(lc) do
        table.insert(live_conflicts, { path = f, node = item.node.id, reason = 'modified_on_disk' })
      end
      for _, f in ipairs(lu) do
        table.insert(live_conflicts, { path = f, node = item.node.id, reason = 'unsaved_buffer' })
      end
    end
    if #live_conflicts > 0 then
      cleanup_batch_worktrees()
      local ldesc = vim.tbl_map(function(c)
        return string.format('%s (%s: %s)', c.path, c.node, c.reason)
      end, live_conflicts)
      run.live_conflicts = live_conflicts
      run.state = 'blocked'
      run.stop_reason = 'Live workspace changed while worktrees ran — no changes adopted: ' .. table.concat(ldesc, ', ')
      for _, n in ipairs(nodes) do
        local res = results_by_id[n.id]
        if res then
          res.adopted = false
          res.adoption_reason = 'live_conflict'
        end
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = res
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice('warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 3. Transactional multi-branch adoption (strictly enforcing symlink, protected_globs,
    --    live readonly, AND checking EVERY rollback return value — P1-5!)
    local ws_opts = ctrl.config and ctrl.config.auto and {
      protected_globs = ctrl.config.auto.protected_globs,
      writable_globs = ctrl.config.auto.writable_globs,
    } or nil
    local rollbacks = {}
    local apply_failed_err = nil
    local rollback_errors = {}
    for _, item in ipairs(adoptable) do
      if run.user_stopped or run.state ~= 'running' then
        apply_failed_err = 'graph stopped before apply'
        break
      end
      if ctrl.effective_readonly and ctrl:effective_readonly({ readonly = item.node.readonly == true }) then
        apply_failed_err = 'workspace or node is read-only before apply'
        break
      end
      if item.res and item.res.runtime_id and item.res.runtime_id ~= 'native' then
        local ok_pol, perr = Runtime.check_policy(item.res.runtime_id, ctrl.config, {
          readonly = item.node.readonly == true,
          workspace_root = ctrl.ws and ctrl.ws.root or nil,
        })
        if not ok_pol then
          apply_failed_err = 'runtime policy blocked before apply: ' .. tostring(perr)
          break
        end
      end
      local ok_a, aerr, ameta = Worktree.apply_to_live(item.br.wt, item.ch, {
        backup = true,
        ws_opts = ws_opts,
        write_fn = run._test_write_fn,
        rollback_write_fn = run._test_rollback_write_fn,
        remove_fn = run._test_remove_fn,
      })
      if ok_a then
        if ameta and type(ameta.rollback) == 'function' then
          table.insert(rollbacks, ameta.rollback)
        end
        item.res.adopted = true
        run.completed_artifacts[item.node.id] = vim.list_extend(
          vim.deepcopy(item.ch.changed_files or {}),
          item.ch.deleted_files or {}
        )
      else
        if ameta and type(ameta.rollback_errors) == 'table' then
          for _, re in ipairs(ameta.rollback_errors) do
            table.insert(rollback_errors, tostring(re))
          end
        end
        apply_failed_err = string.format('%s: %s', item.node.id, tostring(aerr or 'apply_failed'))
        break
      end
    end
    if apply_failed_err then
      for i = #rollbacks, 1, -1 do
        local ok_call, rb_ok, rb_errs = pcall(rollbacks[i])
        if not ok_call then
          table.insert(rollback_errors, tostring(rb_ok))
        else
          if rb_ok == false and (type(rb_errs) ~= 'table' or #rb_errs == 0) then
            table.insert(rollback_errors, 'rollback returned false')
          end
          if type(rb_errs) == 'table' then
            for _, re in ipairs(rb_errs) do
              table.insert(rollback_errors, tostring(re))
            end
          end
        end
      end
      local rb_failed = #rollback_errors > 0
      for _, item in ipairs(adoptable) do
        item.res.adopted = false
        item.res.adoption_reason = rb_failed and 'rollback_failed' or 'batch_rolled_back'
        run.completed_artifacts[item.node.id] = nil
      end
      cleanup_batch_worktrees()
      if run.user_stopped or run.state == 'cancelled' then
        return
      end
      run.state = 'blocked'
      if rb_failed then
        run.rollback_failed = true
        run.rollback_errors = rollback_errors
        run.stop_reason = 'CRITICAL: Worktree live apply failed AND rollback was incomplete (' .. table.concat(rollback_errors, '; ') .. '): ' .. apply_failed_err
      else
        run.stop_reason = 'Worktree live apply failed and was atomically rolled back: ' .. apply_failed_err
      end
      for _, n in ipairs(nodes) do
        run.node_states[n.id] = 'blocked'
        if insts_by_id[n.id] then
          insts_by_id[n.id].state = 'blocked'
          insts_by_id[n.id].result = results_by_id[n.id]
          insts_by_id[n.id].ended_at = os.time()
        end
      end
      ctrl:notice(rb_failed and 'error' or 'warn', run.stop_reason)
      self:_sync_ui()
      ctrl:save()
      if self._on_finish then
        local cb = self._on_finish
        self._on_finish = nil
        vim.schedule(function() cb(run) end)
      end
      return
    end

    -- 4. Clean up all temporary worktrees owned by this batch
    cleanup_batch_worktrees()

    -- 5. Complete ALL nodes in the batch first before stepping to downstream join nodes!
    for _, n in ipairs(nodes) do
      self:_complete_node_attempt(n, insts_by_id[n.id], results_by_id[n.id], { defer_step = true })
    end
    if run.state == 'running' then
      self:_step_next()
    end
  end

  local function finish_one_node()
    remaining = remaining - 1
    if remaining <= 0 then
      finalize_batch()
    end
  end

  -- Launch inside coroutine so `confirm_external_context`, readonly re-evaluation,
  -- and async verification share the EXACT same Controller/Permissions boundary!
  async.run(function()
    async.main()
    for _, plan in ipairs(plans) do
      local node = plan.node
      if is_stale() then
        cleanup_batch_worktrees()
        return
      end
      local next_seq = (run.node_run_counts[node.id] or 0) + 1
      run.node_run_counts[node.id] = next_seq
      local ls = run.node_loop_states[node.id]
      if not ls then
        ls = EvidenceLoop.new_state({ max_attempts = node.max_attempts, max_same_failure = 2, max_no_progress = 2 })
        run.node_loop_states[node.id] = ls
      end
      local attempt = (ls.attempt or 0) + 1
      run.node_attempts[node.id] = attempt
      -- P1-4: Use the Router-selected runtime, model, and effort!
      local rt_id = plan.runtime_id
      local pre_berr = self:_check_graph_budgets(run) or self:_check_node_budget(run, node, { post_run = false })
      local inst = {
        instance_id = string.format('%s#%d', node.id, next_seq),
        node_id = node.id,
        node_type = node.type,
        runtime_id = rt_id,
        model = plan.model,
        role = plan.role_hint,
        isolation = 'worktree',
        attempt = attempt,
        revision = run.graph.revision,
        state = pre_berr and 'failed' or 'running',
        started_at = os.time(),
      }
      if not pre_berr then
        table.insert(run.instances, inst)
      end
      insts_by_id[node.id] = inst
      run.node_states[node.id] = pre_berr and 'failed' or 'running'

      if pre_berr then
        results_by_id[node.id] = EvidenceLoop.build_result({
          state = 'FAILED',
          attempt = attempt,
          failure_type = 'budget_exceeded',
          message = pre_berr,
          summary = 'worktree branch skipped due to budget: ' .. pre_berr,
        })
        results_by_id[node.id].runtime_id = rt_id
        results_by_id[node.id].budget_exceeded = true
        results_by_id[node.id].budget_reason = pre_berr
        finish_one_node()
      elseif plan.policy_blocked then
        results_by_id[node.id] = EvidenceLoop.build_result({
          state = 'BLOCKED',
          attempt = attempt,
          permission_blocked = true,
          message = tostring(plan.reason or 'runtime policy blocked'),
          summary = 'worktree branch blocked by routing policy: ' .. tostring(plan.reason),
        })
        results_by_id[node.id].runtime_id = rt_id
        finish_one_node()
      else
        -- P0-1 Gate 1: Evaluate live effective readonly before confirmation
        local eff_ro = (ctrl.effective_readonly and ctrl:effective_readonly({ readonly = node.readonly == true }))
          or (node.readonly == true)
        local rt = Runtime.get(rt_id)
        local ok_pol, pol_err = Runtime.check_policy(rt_id, ctrl.config, {
          readonly = eff_ro,
          workspace_root = ctrl.ws and ctrl.ws.root or nil,
        })
        if not rt or not ok_pol then
          results_by_id[node.id] = EvidenceLoop.build_result({
            state = 'BLOCKED',
            attempt = attempt,
            permission_blocked = true,
            message = tostring(pol_err or 'runtime unavailable'),
            summary = 'worktree branch blocked by policy: ' .. tostring(pol_err or 'runtime unavailable'),
          })
          results_by_id[node.id].runtime_id = rt_id
          finish_one_node()
        else
          local prompt = self:_build_node_prompt(run, node, attempt)
          local packet = Runtime.build_context_packet(ctrl, prompt, {
            max_bytes = tonumber(rcfg.max_context_bytes) or 12000,
            share_ledger = rcfg.share_ledger ~= false,
            share_experiments = rcfg.share_experiments ~= false,
            readonly = eff_ro,
            graph_node_id = node.id,
            objective = node.task,
            verification = node.verification,
          })

          -- P0-1 & P1-2: Enforce `confirm_external_context` with batch-owned cancellation!
          local transfer_ok, transfer_err = true, nil
          if rcfg.confirm_external_context == true then
            local unreg_ap = nil
            transfer_ok, transfer_err = ctrl:confirm_external_context_transfer(rt_id, {
              role = 'graph_node:' .. tostring(node.id),
              bytes = packet.context_bytes or 0,
              workspace_root = ctrl.ws and ctrl.ws.root or nil,
              readonly_guarantee = eff_ro and 'runtime_sandbox' or 'worktree_isolated',
              preview = util.clip(packet.prompt or '', 1200),
            }, function(cfn)
              unreg_ap = register_batch_approval_cancel(cfn)
              if is_stale() and type(cfn) == 'function' then
                pcall(cfn)
              end
            end)
            if unreg_ap then
              unreg_ap()
            end
            async.main()
            if is_stale() then
              cleanup_batch_worktrees()
              return
            end
          end

          -- P0-1 Gate 2: Re-evaluate effective readonly & policy AFTER confirmation wait
          -- and IMMEDIATELY BEFORE creating worktree / calling `rt.start()`!
          local eff_ro_now = (ctrl.effective_readonly and ctrl:effective_readonly({ readonly = node.readonly == true }))
            or (node.readonly == true)
          local ok_pol_now, pol_err_now = Runtime.check_policy(rt_id, ctrl.config, {
            readonly = eff_ro_now,
            workspace_root = ctrl.ws and ctrl.ws.root or nil,
          })
          if not transfer_ok then
            results_by_id[node.id] = EvidenceLoop.build_result({
              state = 'BLOCKED',
              attempt = attempt,
              permission_blocked = true,
              message = tostring(transfer_err or 'external context transfer denied by user'),
              summary = 'external context transfer denied: ' .. tostring(transfer_err or 'denied'),
            })
            results_by_id[node.id].runtime_id = rt_id
            finish_one_node()
          elseif not ok_pol_now then
            results_by_id[node.id] = EvidenceLoop.build_result({
              state = 'BLOCKED',
              attempt = attempt,
              permission_blocked = true,
              message = tostring(pol_err_now or 'runtime blocked by policy after approval'),
              summary = 'worktree branch blocked by policy after approval: ' .. tostring(pol_err_now),
            })
            results_by_id[node.id].runtime_id = rt_id
            finish_one_node()
          else
            -- Round-3 P0-1: Always rebuild context packet with LIVE config (share_ledger,
            -- share_experiments, effective_readonly) right after confirmation wait!
            local live_rcfg = (ctrl.config and ctrl.config.runtime) or {}
            eff_ro = eff_ro_now
            packet = Runtime.build_context_packet(ctrl, prompt, {
              max_bytes = tonumber(live_rcfg.max_context_bytes) or 12000,
              share_ledger = live_rcfg.share_ledger ~= false,
              share_experiments = live_rcfg.share_experiments ~= false,
              readonly = eff_ro,
              graph_node_id = node.id,
              objective = node.task,
              verification = node.verification,
            })
            local ws_opts = ctrl.config and ctrl.config.auto and {
              protected_globs = ctrl.config.auto.protected_globs,
              writable_globs = ctrl.config.auto.writable_globs,
            } or nil
            local wt, wt_err = Worktree.create(ctrl.ws.root, { label = 'graph-' .. node.id, ws_opts = ws_opts })
            if not wt then
              results_by_id[node.id] = EvidenceLoop.build_result({
                state = 'FAILED',
                attempt = attempt,
                message = tostring(wt_err or 'worktree create failed'),
                summary = 'worktree creation failed: ' .. tostring(wt_err),
              })
              results_by_id[node.id].runtime_id = rt_id
              finish_one_node()
            else
              batch.worktrees[node.id] = wt
              local wt_dir = wt.dir or wt.path
              local branch_ws = require('coagent.tools.workspace').new(wt_dir, ws_opts)
              local before_snap = Runtime.snapshot_workspace_files(branch_ws)
              local r_snap_before = nil
              if ctrl.ledger then
                local needs_rsnap = (ctrl.research and ctrl:research().enabled)
                if not needs_rsnap then
                  for _, v in ipairs(node.verification or {}) do
                    if v.type == 'research_ledger' then
                      needs_rsnap = true
                      break
                    end
                  end
                end
                if needs_rsnap then
                  local ok_rl, RL = pcall(require, 'coagent.agent.research_ledger')
                  if ok_rl then
                    r_snap_before = RL.progress_snapshot(ctrl.ledger, ctrl.experiments)
                  end
                end
              end

              local rt_model = plan.model
              if rt_model == rt_id then
                rt_model = nil
              end
              local node_to = Runtime.resolve_timeouts(rt_id, ctrl.config, {
                timeout_ms = node.timeout_ms,
                idle_timeout_ms = node.idle_timeout_ms,
                tool_idle_timeout_ms = node.tool_idle_timeout_ms,
                approval_timeout_ms = node.approval_timeout_ms,
                role = 'builder',
              })
              local node_t0 = util.now()
              local ok_s, handle, serr = pcall(rt.start, {
                prompt = packet.prompt,
                cwd = wt_dir,
                readonly = eff_ro,
                model = rt_model or (live_rcfg[rt_id] and live_rcfg[rt_id].model) or nil,
                effort = plan.effort or (live_rcfg[rt_id] and live_rcfg[rt_id].effort) or nil,
                graph_node_id = node.id,
                timeout_ms = node_to.hard_timeout_ms,
                idle_timeout_ms = node_to.idle_timeout_ms,
                tool_idle_timeout_ms = node_to.tool_idle_timeout_ms,
                approval_timeout_ms = node_to.approval_timeout_ms,
              }, {
                config = ctrl.config,
                cwd = wt_dir,
                workspace_root = wt_dir,
                workspace = branch_ws,
                session = ctrl.session,
              }, {
                on_approval = function(req, respond)
                  if is_stale() then
                    respond(false, 'graph stopped')
                    return
                  end
                  local req_id = tostring(req.id or ('wt-req-' .. tostring(util.now())))
                  local is_write = (req.kind == 'write' or req.kind == 'fileChange' or req.method == 'item/fileChange/requestApproval')
                  local item = ctrl:_add({
                    type = 'tool',
                    tool = tostring(req.kind or (is_write and 'write' or 'runtime_approval')),
                    kind = is_write and 'write' or 'exec',
                    title = string.format('[%s:%s approval #%s] %s', rt_id, node.id, req_id, tostring(req.path or req.command or req.title or req.kind or 'action')),
                    status = 'awaiting_approval',
                    summary = util.clip(tostring(req.reason or req.path or req.command or req.detail or ''), 160),
                    output = req.diff and util.redact(tostring(req.diff)) or (req.detail and util.redact(tostring(req.detail)) or nil),
                    expanded = true,
                  })
                  local fut = async.future()
                  local entry = { item = item, future = fut, external = true, request_id = req_id }
                  local unreg_ap = register_batch_approval_cancel(function()
                    if not entry.settled then
                      ctrl:_drop_approval_entry(entry)
                      fut.resolve({ action = 'deny', reason = 'graph stopped' })
                    end
                  end)
                  ctrl:_enqueue_approval(entry)
                  async.run(function()
                    local d = fut.wait()
                    unreg_ap()
                    ctrl:_drop_approval_entry(entry)
                    async.main()
                    local ok_ap = (not is_stale()) and type(d) == 'table' and (d.action == 'approve' or d.action == 'approve_always')
                    item.status = ok_ap and 'done' or 'denied'
                    item.expanded = false
                    ctrl:_update(item)
                    respond(ok_ap, type(d) == 'table' and d.reason or (ok_ap and 'approved' or 'denied'))
                  end)
                end,
                on_done = function(raw_res)
                  async.run(function()
                    async.main()
                    -- Single-shot guard: ignore duplicate/late on_done callbacks for this node
                    if branches_by_id[node.id] ~= nil then
                      return
                    end
                    -- P0-2: Only touch THIS batch's table; check `is_stale()` FIRST!
                    batch.handles[node.id] = nil
                    if is_stale() then
                      pcall(wt.cleanup, wt)
                      batch.worktrees[node.id] = nil
                      return
                    end
                    local norm = Runtime.normalize_result(raw_res, rt_id)

                    -- P1-2, P1-7, & Round-7 P1-1: Aggregate EVERY worktree runtime request
                    -- (including unknown-usage requests) into Graph, Node, Session, AND Monthly
                    -- usage EXACTLY ONCE; if `norm.model_fallback` is true and `norm.model` is
                    -- nil, attribute to `'unknown'` rather than the rejected requested model!
                    local used_model = norm.model
                      or (norm.model_fallback and 'unknown')
                      or rt_model
                      or rt_id
                    local u_payload = Runtime.extract_usage_payload(norm)
                    local u_opts = { rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates, runtime_id = rt_id, billing_unit = norm.billing_unit }
                    local u_res = { model = used_model, runtime_id = rt_id, billing_unit = norm.billing_unit, notices = norm.notices, usage = u_payload }
                    Usage.add(run.usage, 'builder', used_model, u_res, 'builder', u_opts)
                    run.node_usage[node.id] = run.node_usage[node.id] or Usage.new()
                    Usage.add(run.node_usage[node.id], 'builder', used_model, u_res, 'builder', u_opts)
                    if ctrl._record_role then
                      ctrl:_record_role('builder', used_model, u_res, { runtime_id = rt_id, billing_unit = norm.billing_unit })
                    end

                    -- P1-3 & Round-6 P1-1: Check node-level AND graph-level budgets (post_run = true:
                    -- strict `>` so exact-boundary consumption like 100/100 tokens succeeds!).
                    local post_berr = self:_check_node_budget(run, node, {
                      post_run = true,
                      duration_ms = math.max(tonumber(norm.duration_ms) or 0, util.now() - node_t0),
                    }) or self:_check_graph_budgets(run, { post_run = true, ignore_step_limit = true })

                    local evs = {
                      {
                        type = 'runtime_output',
                        provenance = 'model_inferred',
                        source = 'external_runtime:' .. rt_id,
                        ok = norm.status == 'completed' and post_berr == nil,
                        summary = util.clip(norm.text or norm.error or '', 300),
                      },
                    }
                    -- P1-1, P1-2, & Round-3 P0-3a: Run FULL async `_run_verification_specs` inside `branch_ws`
                    -- with node-level readonly enforcement BEFORE taking the final worktree diff so
                    -- artifacts generated during verification are faithfully adopted into live!
                    local ver_ok = true
                    local has_ver_specs = #(node.verification or {}) > 0
                    if has_ver_specs and norm.status == 'completed' and post_berr == nil then
                      local vevs, all_v_ok = self:_run_verification_specs(node.verification, ctrl.gen, {
                        ws = branch_ws,
                        readonly = eff_ro,
                        research_snap_before = r_snap_before,
                        skip_gen_check = true,
                        is_cancelled = is_stale,
                        register_cancel = register_batch_approval_cancel,
                      })
                      async.main()
                      if is_stale() then
                        pcall(wt.cleanup, wt)
                        batch.worktrees[node.id] = nil
                        return
                      end
                      vim.list_extend(evs, vevs)
                      ver_ok = all_v_ok
                    end

                    -- Round-6 P1-1: Re-evaluate node & graph budgets AFTER verification finishes
                    -- so verification duration is counted toward `max_duration_ms`!
                    if not post_berr then
                      local total_node_ms = math.max(tonumber(norm.duration_ms) or 0, util.now() - node_t0)
                      post_berr = self:_check_node_budget(run, node, { post_run = true, duration_ms = total_node_ms })
                        or self:_check_graph_budgets(run, { post_run = true, ignore_step_limit = true })
                    end

                    -- Round-3 P1-2 & Round-4 P1-2: Compute changes & workspace snapshot AFTER
                    -- verification finishes, explicitly including any verified `artifact` spec
                    -- paths (even when `.gitignore`'d, without copying arbitrary ignored files)!
                    local explicit_artifacts = {}
                    for _, ev in ipairs(evs) do
                      if ev.type == 'artifact' and ev.ok == true and type(ev.path) == 'string' and ev.path ~= '' then
                        table.insert(explicit_artifacts, ev.path)
                      end
                    end
                    local after_snap = Runtime.snapshot_workspace_files(branch_ws)
                    local snap_diff = Runtime.diff_workspace_snapshots(before_snap, after_snap)
                    local diff_files = snap_diff.all or {}
                    local ch = Worktree.changes(wt, { explicit_paths = explicit_artifacts })
                    local has_edits = #diff_files > 0 or #(ch.changed_files or {}) > 0 or #(ch.deleted_files or {}) > 0
                    branches_by_id[node.id] = {
                      wt = wt,
                      changes = ch,
                      branch_ws = branch_ws,
                      node_t0 = node_t0,
                      norm_duration_ms = norm.duration_ms,
                      verified_ok = (post_berr == nil) and (has_ver_specs and ver_ok or (not has_edits)),
                      budget_exceeded = post_berr ~= nil,
                      budget_reason = post_berr,
                    }
                    local res = EvidenceLoop.build_result({
                      state = (norm.status == 'completed' and post_berr == nil) and 'COMPLETED' or 'FAILED',
                      failure_type = post_berr and 'budget_exceeded' or nil,
                      message = post_berr or norm.error,
                      attempt = attempt,
                      has_edits = has_edits,
                      applied_changes = #diff_files > 0 and diff_files or (ch.changed_files or {}),
                      require_verification = has_ver_specs or (has_edits and node.allow_unverified_adopt ~= true),
                      explicit_artifacts_verified = (post_berr == nil) and has_ver_specs and ver_ok,
                      verification_status = has_ver_specs and ((post_berr == nil and ver_ok) and 'passed' or 'failed') or nil,
                      evidence = evs,
                      summary = util.clip(post_berr or norm.text or norm.error or ('worktree branch ' .. node.id), 400),
                    })
                    res.runtime_id = rt_id
                    res.runtime_version = norm.version
                    res.runtime_session_id = norm.session_id
                    res.external_diff_files = diff_files
                    if post_berr then
                      res.budget_exceeded = true
                      res.budget_reason = post_berr
                    end
                    results_by_id[node.id] = res
                    finish_one_node()
                  end)
                end,
              })
              if not ok_s or not handle then
                pcall(wt.cleanup, wt)
                batch.worktrees[node.id] = nil
                results_by_id[node.id] = EvidenceLoop.build_result({
                  state = 'FAILED',
                  attempt = attempt,
                  message = tostring(serr or handle),
                  summary = 'worktree branch start error: ' .. tostring(serr or handle),
                })
                results_by_id[node.id].runtime_id = rt_id
                finish_one_node()
              else
                -- P0-2: Owned by THIS batch ONLY!
                batch.handles[node.id] = handle
                if is_stale() then
                  pcall(handle.cancel)
                  batch.handles[node.id] = nil
                  pcall(wt.cleanup, wt)
                  batch.worktrees[node.id] = nil
                  return
                end
              end
            end
          end
        end
      end
    end
    if not is_stale() then
      self:_sync_ui()
    end
  end)
end

--- Called when a Controller task finishes (`done` event).
---@param summary table
function GraphEngine:_on_node_done(summary)
  local ctrl = self.ctrl
  local run = self:run()
  if not (ctrl and run) or run.state ~= 'running' or not run.active_node_id then
    return
  end
  local t = ctrl.task
  if not t or t.graph_node_id ~= run.active_node_id or t.graph_instance_id ~= run.active_instance_id then
    return
  end
  local nmap = TaskGraph.node_map(run.graph)
  local node = nmap[run.active_node_id]
  if not node then
    return
  end
  local inst = run.instances[#run.instances]

  -- Merge task usage into cumulative Graph usage ONCE
  if t.usage and not t._graph_usage_merged then
    Usage.merge(run.usage, t.usage)
    if run.node_usage[node.id] then
      Usage.merge(run.node_usage[node.id], t.usage)
    end
    t._graph_usage_merged = true
  end

  local applied = (summary.changes and summary.changes.files) or {}
  if t.shared_context and type(t.shared_context.applied_changes) == 'table' and #t.shared_context.applied_changes > 0 then
    applied = t.shared_context.applied_changes
  end
  if #applied > 0 then
    run.completed_artifacts[node.id] = vim.deepcopy(applied)
  end

  local has_det_specs = false
  for _, v in ipairs(node.verification or {}) do
    if v.type == 'command' or v.type == 'test_suite' or v.type == 'build' or v.type == 'artifact' or v.type == 'research_ledger' then
      has_det_specs = true
      break
    end
  end

  local result = EvidenceLoop.collect_from_controller(ctrl, t, summary, {
    attempt = inst and inst.attempt or 1,
    require_verification = has_det_specs or t.edit_seq ~= nil,
  })

  -- Extract concise assistant text for completed summary
  local last_text = ''
  local msgs = ctrl.session and ctrl.session.messages or {}
  for i = #msgs, 1, -1 do
    if msgs[i].role == 'assistant' and type(msgs[i].content) == 'string' and vim.trim(msgs[i].content) ~= '' then
      last_text = util.clip(vim.trim(msgs[i].content):gsub('%s+', ' '), 240)
      break
    end
  end
  if last_text ~= '' then
    run.completed_summaries[node.id] = last_text
  else
    run.completed_summaries[node.id] = result.summary
  end

  -- Run any explicit post-agent deterministic verification specs (outside _finish_now)
  if summary.state == 'COMPLETED' and has_det_specs and not run.user_stopped then
    self._busy_verify = true
    local gen = ctrl.gen
    vim.schedule(function()
      async.run(function()
        local extra_ev, all_ok = self:_run_verification_specs(node.verification, gen, {
          readonly = node.readonly == true,
          research_snap_before = inst and inst.research_snap_before or nil,
        })
        vim.schedule(function()
          self._busy_verify = false
          if run.state ~= 'running' or run.user_stopped then
            return
          end
          local merged_ev = vim.deepcopy(result.evidence or {})
          for _, e in ipairs(extra_ev) do
            table.insert(merged_ev, e)
          end
          local final_res = EvidenceLoop.build_result({
            state = summary.state,
            reason = summary.reason,
            message = summary.message,
            attempt = inst and inst.attempt or 1,
            require_verification = true,
            has_edits = t.edit_seq ~= nil,
            edit_seq = t.edit_seq or 0,
            denials = t.denials or 0,
            hypothesis_status = (result.goal_status == 'hypothesis_supported' and 'supported')
              or (result.goal_status == 'hypothesis_refuted' and 'refuted')
              or (result.goal_status == 'inconclusive' and 'inconclusive')
              or nil,
            evidence = merged_ev,
            applied_changes = applied,
            explicit_artifacts_verified = all_ok and #extra_ev > 0,
          })
          self:_complete_node_attempt(node, inst, final_res, {})
        end)
      end)
    end)
    return
  end

  vim.schedule(function()
    self:_complete_node_attempt(node, inst, result, {})
  end)
end

--- Apply Evidence-driven Loop transitions and Task Graph edge routing.
---@param node table
---@param inst table?
---@param result table
---@param cond_ctx table
function GraphEngine:_complete_node_attempt(node, inst, result, cond_ctx)
  local ctrl = self.ctrl
  local run = self:run()
  if not (ctrl and run) then
    return
  end
  if inst then
    inst.ended_at = os.time()
    inst.result = result
  end
  run.node_last_result[node.id] = result
  run.node_last_failure[node.id] = result.failure_type
  run.active_node_id = nil
  run.active_instance_id = nil

  if run.user_stopped or result.execution_status == 'cancelled' then
    if inst then
      inst.state = 'cancelled'
    end
    run.node_states[node.id] = 'cancelled'
    return self:_finish_graph('cancelled', 'stopped by user')
  end

  -- Round-6 P1-1: Use `post_run = true` (strict `>`) for evaluating a just-completed
  -- attempt so a node succeeding right ON the budget boundary (e.g. 1/1 steps or 100/100
  -- tokens) is marked `succeeded` rather than failed after its edits were adopted!
  local berr = self:_check_graph_budgets(run, { post_run = true })
    or self:_check_node_budget(run, node, { post_run = true })
  local loop_state = run.node_loop_states[node.id]
    or EvidenceLoop.new_state({
      max_attempts = node.max_attempts,
      allow_replan = (run.replan_count or 0) < (run.max_replans or 0),
    })
  run.node_loop_states[node.id] = loop_state

  -- Approval node rejection routes via `rejected` edge rather than failing as an error
  if node.type == 'approval' and cond_ctx.approved == false then
    if inst then
      inst.state = 'succeeded'
    end
    run.node_states[node.id] = 'succeeded'
    self:_route_outgoing_edges(run, node, result, cond_ctx)
    self:_sync_ui()
    ctrl:save()
    if cond_ctx.defer_step then
      return
    end
    return self:_step_next()
  end

  local dec = EvidenceLoop.decide_transition(result, loop_state, {
    budget_exceeded = berr ~= nil,
    budget_reason = berr,
    user_stopped = run.user_stopped,
  })

  if dec.action == 'SUCCESS' then
    if inst then
      inst.state = 'succeeded'
    end
    run.node_states[node.id] = 'succeeded'
    run.node_feedback[node.id] = nil
    run.completed_summaries = run.completed_summaries or {}
    if not run.completed_summaries[node.id] or node.type == 'verify' or node.type == 'decision' then
      local ev_briefs = {}
      for _, e in ipairs(result.evidence or {}) do
        if e.provenance == 'deterministic' then
          table.insert(ev_briefs, string.format('%s(ok=%s%s%s)',
            tostring(e.type),
            tostring(e.ok),
            e.command and (', cmd=' .. tostring(e.command)) or '',
            e.exit_code ~= nil and (', exit=' .. tostring(e.exit_code)) or ''))
        end
      end
      run.completed_summaries[node.id] = util.clip(
        string.format(
          '[%s] verification=%s%s%s',
          tostring(node.type),
          tostring(result.verification_status or 'unknown'),
          #ev_briefs > 0 and (' | ' .. table.concat(ev_briefs, '; ')) or '',
          (result.summary and result.summary ~= '') and (' — ' .. tostring(result.summary)) or ''
        ),
        600
      )
    end
    run.node_fingerprints = run.node_fingerprints or {}
    run.node_artifact_hashes = run.node_artifact_hashes or {}
    run.node_fingerprints[node.id] = node_fingerprint(node)
    run.node_artifact_hashes[node.id] = snapshot_node_artifacts(ctrl, run, node)
    self:_route_outgoing_edges(run, node, result, cond_ctx)
    self:_sync_ui()
    ctrl:save()
    if cond_ctx.defer_step then
      return
    end
    return self:_step_next()
  end

  if dec.action == 'RETRY' or dec.action == 'REPAIR' then
    local retry_berr = self:_check_graph_budgets(run) or self:_check_node_budget(run, node, { post_run = false })
    if retry_berr then
      if inst then
        inst.state = 'failed'
      end
      run.node_states[node.id] = 'failed'
      return self:_finish_graph('failed', retry_berr)
    end
    if inst then
      inst.state = 'failed'
    end
    run.node_states[node.id] = 'ready'
    run.node_feedback[node.id] = dec.feedback
    table.insert(run.ready_queue, 1, node.id)
    ctrl:notice('info', string.format('Graph node `%s` -> %s (%s)', node.id, dec.action, dec.reason))
    self:_sync_ui()
    ctrl:save()
    if cond_ctx.defer_step then
      return
    end
    return self:_step_next()
  end

  if dec.action == 'NEED_USER' then
    if inst then
      inst.state = 'blocked'
    end
    run.node_states[node.id] = 'blocked'
    run.state = 'paused'
    run.stop_reason = string.format('node `%s` needs user input: %s', node.id, dec.reason)
    ctrl:notice('warn', run.stop_reason .. '. Run `/graph resume` or `/graph stop`.')
    self:_sync_ui()
    ctrl:save()
    return
  end

  -- Check if an explicit failure / goal_not_achieved / inconclusive outgoing edge handles this!
  local routed = self:_route_outgoing_edges(run, node, result, cond_ctx)
  if routed > 0 then
    if inst then
      inst.state = 'failed'
    end
    run.node_states[node.id] = 'failed'
    self:_sync_ui()
    ctrl:save()
    if cond_ctx.defer_step then
      return
    end
    return self:_step_next()
  end

  if dec.action == 'REPLAN' and (run.replan_count or 0) < (run.max_replans or 0) and not berr then
    if inst then
      inst.state = 'failed'
    end
    run.node_states[node.id] = 'failed'
    return self:_trigger_replan(run, {
      reason = dec.reason,
      failed_node_id = node.id,
      result = result,
    })
  end

  if inst then
    inst.state = 'failed'
  end
  run.node_states[node.id] = 'failed'
  return self:_finish_graph('failed', string.format('node `%s` stopped (%s)', node.id, dec.reason))
end

--- Evaluate outgoing edges from `node` deterministically, respecting
--- `max_traversals` for bounded cycles and `depends_on` for joins.
---@param run table
---@param node table
---@param result table
---@param cond_ctx table
---@return integer matched_count
function GraphEngine:_route_outgoing_edges(run, node, result, cond_ctx)
  local outgoing = TaskGraph.outgoing_edges(run.graph, node.id)
  local matched = 0
  local has_non_default_match = false

  -- Evaluate specific (non-'default') edges first; use 'default' only as fallback
  local specific, defaults = {}, {}
  for _, e in ipairs(outgoing) do
    if e.condition == 'default' then
      table.insert(defaults, e)
    else
      table.insert(specific, e)
    end
  end

  local function activate(e)
    local key = e.from .. '->' .. e.to
    local used = run.edge_traversals[key] or 0
    if e.max_traversals and used >= e.max_traversals then
      return false
    end
    run.edge_traversals[key] = used + 1
    local target = e.to
    -- Revisiting a completed/failed node in a bounded cycle starts a fresh attempt
    if run.node_states[target] == 'succeeded' or run.node_states[target] == 'failed' then
      run.node_loop_states[target] = nil
      run.node_feedback[target] = nil
    end
    local nmap = TaskGraph.node_map(run.graph)
    local tnode = nmap[target]
    if tnode and self:_deps_satisfied(run, tnode) then
      run.node_states[target] = 'ready'
      if not vim.tbl_contains(run.ready_queue, target) then
        table.insert(run.ready_queue, target)
      end
    else
      run.node_states[target] = 'pending'
    end
    return true
  end

  for _, e in ipairs(specific) do
    if TaskGraph.eval_condition(e.condition, result, cond_ctx) then
      if activate(e) then
        matched = matched + 1
        has_non_default_match = true
      end
    end
  end
  if not has_non_default_match then
    for _, e in ipairs(defaults) do
      if activate(e) then
        matched = matched + 1
      end
    end
  end
  return matched
end

--- Trigger bounded adaptive Replanning via Task Director.
---@param run table
---@param trigger table
function GraphEngine:_trigger_replan(run, trigger)
  local ctrl = self.ctrl
  local berr = self:_check_graph_budgets(run)
  if berr then
    return self:_finish_graph('failed', berr)
  end
  self._busy_verify = true
  local gen = ctrl.gen
  ctrl:notice('info', string.format('Task Graph replanning (%d/%d): %s', (run.replan_count or 0) + 1, run.max_replans or 0, tostring(trigger.reason or '')))
  async.run(function()
    local rep = TaskDirector.replan(ctrl, gen, run, trigger)
    vim.schedule(function()
      self._busy_verify = false
      if run.user_stopped or ctrl.gen ~= gen then
        return
      end
      if not rep.ok or not rep.graph then
        return self:_finish_graph('failed', rep.err or 'replan failed')
      end
      run.replan_count = (run.replan_count or 0) + 1
      run.graph = rep.graph
      -- Initialize states for newly added nodes while keeping valid succeeded nodes intact!
      local new_map = TaskGraph.node_map(rep.graph)
      for _, n in ipairs(rep.graph.nodes) do
        if not run.node_states[n.id] then
          run.node_states[n.id] = 'pending'
          run.node_attempts[n.id] = 0
          run.node_run_counts[n.id] = 0
          run.node_usage[n.id] = Usage.new()
        end
      end
      -- Re-validate completed nodes (invalidate if definition changed or artifacts modified/missing,
      -- and propagate invalidation transitively downstream)
      local inv = self:_revalidate_completed_nodes(run)
      if #inv > 0 then
        local notes = vim.tbl_map(function(x)
          return x.id .. ' (' .. x.reason .. ')'
        end, inv)
        ctrl:notice('info', 'Invalidated stale completed node(s) on replan: ' .. table.concat(notes, ', '))
      end
      -- Enqueue newly added or replanned ready nodes whose predecessors are already succeeded
      -- AND whose incoming edge condition actually matches (never activating skipped branches!)
      run.ready_queue = {}
      local in_edges = {}
      for _, e in ipairs(rep.graph.edges or {}) do
        in_edges[e.to] = in_edges[e.to] or {}
        table.insert(in_edges[e.to], e)
      end
      for _, n in ipairs(rep.graph.nodes) do
        local st = run.node_states[n.id]
        if st ~= 'succeeded' and st ~= 'skipped' then
          local iedges = in_edges[n.id] or {}
          local can_start = #iedges == 0 and self:_deps_satisfied(run, n)
          if not can_start and #iedges > 0 and self:_deps_satisfied(run, n) then
            for _, ie in ipairs(iedges) do
              local pid = ie.from
              if run.node_states[pid] == 'succeeded' then
                local pres = run.node_last_result and run.node_last_result[pid] or nil
                if not pres or TaskGraph.eval_condition(ie.condition, pres, { decision = pres.decision }) then
                  can_start = true
                  break
                end
              elseif pid == trigger.failed_node_id and rep.diff and vim.tbl_contains(rep.diff.added_nodes, n.id) then
                can_start = true
                break
              end
            end
          end
          if can_start then
            run.node_states[n.id] = 'ready'
            run.node_loop_states[n.id] = nil
            run.node_feedback[n.id] = nil
            table.insert(run.ready_queue, n.id)
          end
        end
      end
      -- Remove stale states for dropped uncompleted nodes
      for id in pairs(run.node_states) do
        if not new_map[id] then
          run.node_states[id] = nil
        end
      end

      ctrl:notice('info', string.format('Task Graph updated to rev %d (%s): %s', rep.graph.revision, rep.diff.summary, rep.reason))
      if rep.needs_approval then
        run.state = 'pending_approval'
        run.stop_reason = 'replan expanded scope — run `/graph approve` to continue or `/graph stop` to cancel'
        ctrl:notice('warn', run.stop_reason)
        self:_sync_ui()
        ctrl:save()
        return
      end
      run.state = 'running'
      self:_sync_ui()
      ctrl:save()
      self:_step_next()
    end)
  end)
end

--- Check Graph-level completion and optionally run Supervisor ONCE at Graph end.
function GraphEngine:_maybe_finish_graph()
  local ctrl = self.ctrl
  local run = self:run()
  if not (ctrl and run) then
    return
  end

  -- Mark remaining unreachable pending nodes as skipped
  for _, n in ipairs(run.graph.nodes or {}) do
    if run.node_states[n.id] == 'pending' then
      run.node_states[n.id] = 'skipped'
    end
  end

  -- Post-integration Independent Iterative Review Loop (`roles.final_check = 'critic_loop'`):
  -- Runs ONCE on the integrated workspace changes AFTER all graph nodes have succeeded,
  -- starting directly with Critic (0 extra Builder calls when clean), strictly enforcing
  -- the cumulative Graph budget, and re-running affected node verifications after any repair!
  local FinalCheck = require('coagent.agent.final_check')
  if not run.post_integration_reviewed and not run.user_stopped and FinalCheck.current(ctrl) == 'critic_loop' then
    local any_succeeded = false
    for _, n in ipairs(run.graph.nodes or {}) do
      if run.node_states[n.id] == 'succeeded' then
        any_succeeded = true
        break
      end
    end
    if any_succeeded then
      -- Enforce cumulative Graph budget BEFORE starting post-integration review!
      local pre_gberr = self:_check_graph_budgets(run, { ignore_step_limit = true })
      if pre_gberr then
        return self:_finish_graph('failed', 'post-integration review blocked by graph budget: ' .. tostring(pre_gberr))
      end
      local ReviewLedger = require('coagent.agent.review_ledger')
      local Roles = require('coagent.agent.roles')
      local roles_now = ctrl:roles()
      local critic_rt = Roles.runtime_for(ctrl.config, ctrl.session, 'critic')
      local builder_rt = Roles.runtime_for(ctrl.config, ctrl.session, roles_now.lead and 'lead' or 'builder')
      local cur_fp = ReviewLedger.compute_changes(ctrl, run.baseline_snapshot)
      local state = ReviewLedger.new({
        task_id = 'graph-' .. tostring(run.graph.graph_id) .. '-r' .. tostring(run.graph.revision or 1),
        workspace_root = ctrl.ws and ctrl.ws.root or nil,
        request = tostring(run.original_request or ''),
        max_rounds = roles_now.critic_opts and roles_now.critic_opts.max_rounds,
        max_no_progress = roles_now.critic_opts and roles_now.critic_opts.max_no_progress,
        max_same_failure = roles_now.critic_opts and roles_now.critic_opts.max_same_failure,
        independent_verification = roles_now.critic_opts and roles_now.critic_opts.independent_verification,
        final_full_review = roles_now.critic_opts and roles_now.critic_opts.final_full_review,
        blocking_severities = roles_now.critic_opts and roles_now.critic_opts.blocking_severities,
        builder_runtime = builder_rt,
        builder_model = ctrl:active_model(),
        critic_runtime = critic_rt,
        critic_model = FinalCheck.critic_loop_model_for(roles_now, ctrl:active_model(), critic_rt),
        baseline_fingerprint = (run.baseline_snapshot and run.baseline_snapshot.fingerprint) or cur_fp,
        baseline_snapshot = run.baseline_snapshot,
      })
      local integrated_summary = vim.json.encode(run.completed_summaries or {})
      local integrated_prompt = table.concat({
        'Post-integration Independent Iterative Review for Task Graph `' .. tostring(run.graph.graph_id) .. '`.',
        'Original User Request: ' .. tostring(run.original_request or ''),
        'Completed Node Summaries:\n' .. integrated_summary,
        'Repair any blocking Critic findings minimally and re-verify.',
      }, '\n\n')
      local graph_budget_checker = function(chk_opts)
        return self:_check_graph_budgets(run, vim.tbl_extend('force', { ignore_step_limit = true, active_task = ctrl.task }, chk_opts or {}))
      end
      local graph_verify_fn = function(gen)
        for _, n in ipairs(run.graph.nodes or {}) do
          if run.node_states[n.id] == 'succeeded' and type(n.verification) == 'table' and #n.verification > 0 then
            local node_ro = (n.readonly == true) or (n.type == 'analyze') or (n.type == 'review') or (n.type == 'plan')
            local _, all_ok = self:_run_verification_specs(n.verification, gen, { readonly = node_ro })
            if not all_ok then
              return false, string.format('node `%s` deterministic verification failed after post-integration repair', tostring(n.id))
            end
          end
        end
        return true, nil
      end
      local ok_sub, serr = ctrl:submit(integrated_prompt, {
        task_id = state.task_id,
        final_check = 'critic_loop',
        review_state = state,
        baseline_snapshot = run.baseline_snapshot,
        force_critic_loop = true,
        start_with_critic = true,
        initial_answer = integrated_summary,
        graph_budget_checker = graph_budget_checker,
        graph_verify_fn = graph_verify_fn,
        skip_graph = true,
        skip_director = true,
        skip_plan = true,
        suppress_supervisor = true,
        generated = true,
        on_done = function(sum)
          if run.user_stopped or run.state ~= 'running' then
            return
          end
          if ctrl.task and ctrl.task.usage and not ctrl.task._graph_usage_merged then
            ctrl.task._graph_usage_merged = true
            Usage.merge(run.usage, ctrl.task.usage)
          end
          local rstate = ctrl.session.review_state
          run.review_state = ReviewLedger.serialize(rstate)
          local accepted = (sum and sum.state == 'COMPLETED') and (type(rstate) == 'table' and rstate.status == 'accepted')
          if accepted then
            run.post_integration_reviewed = true
            vim.schedule(function()
              self:_maybe_finish_graph()
            end)
          else
            run.post_integration_reviewed = false
            local why = tostring((sum and sum.message) or (sum and sum.reason) or 'post-integration review loop did not accept')
            vim.schedule(function()
              self:_finish_graph('failed', why)
            end)
          end
        end,
      })
      if ok_sub then
        return
      end
      return self:_finish_graph('failed', 'post-integration review loop failed to start: ' .. tostring(serr))
    end
  end

  -- Graph-level Supervisor final verification (runs AT MOST ONCE per completion pass,
  -- never competing with node-level execution!).
  -- Explicitly distinguishes: `disabled`, `ok`, `parse_error`, `timeout`, `runtime_error`.
  local Supervisor = require('coagent.agent.supervisor')
  if not Supervisor.enabled(ctrl) then
    run.supervisor_status = 'disabled'
  elseif not run.supervisor_checked and not run.user_stopped then
    local berr = self:_check_graph_budgets(run)
    if berr then
      run.supervisor_status = 'runtime_error'
      run.supervisor_error = 'budget exhausted before Supervisor: ' .. tostring(berr)
      if run.require_supervisor then
        return self:_finish_graph('failed', 'required Supervisor could not run: ' .. run.supervisor_error)
      end
    else
      local model = Supervisor.model_for(ctrl:roles(), ctrl) or (ctrl.active_model and ctrl:active_model())
      if not model then
        run.supervisor_checked = true
        run.supervisor_status = 'runtime_error'
        run.supervisor_error = Supervisor.problem(ctrl:roles(), ctrl) or 'no supervisor model configured'
        ctrl:notice('warn', 'Graph Supervisor skipped (' .. run.supervisor_status .. '): ' .. tostring(run.supervisor_error))
        if run.require_supervisor then
          return self:_finish_graph('failed', 'required Supervisor unavailable: ' .. tostring(run.supervisor_error))
        end
      else
        run.supervisor_checked = true
        self._busy_verify = true
        local gen = ctrl.gen
        async.run(function()
          local prompt = table.concat({
            'You are the Supervisor evaluating overall completion of a Task Graph.',
            'Original User Request: ' .. tostring(run.original_request),
            'Graph Summary:\n' .. TaskGraph.format_status(run.graph, run),
            'Completed Node Results:\n' .. vim.json.encode(run.completed_summaries),
            'Return ONLY a JSON object: {"verdict": "DONE" | "NEED_USER" | "CONTINUE", "reason": "<concise rationale or missing work>"}',
          }, '\n\n')
          local Roles = require('coagent.agent.roles')
          local sup_rt = Roles.runtime_for(ctrl.config, ctrl.session, 'supervisor')
          local obackend = (ctrl.orchestration_backend and ctrl:orchestration_backend(sup_rt)) or ctrl.backend
          local resp, err = obackend:ask({
            model = model,
            headless = true,
            role = 'supervisor',
            system_prompt = 'Evaluate whether the overall user goal was achieved based strictly on the completed nodes and evidence. Return ONLY JSON: {"verdict": "DONE" | "NEED_USER" | "CONTINUE", "reason": "..."}.',
            messages = { { role = 'user', content = prompt } },
            tools = {},
            timeout_ms = 60000,
          })
          vim.schedule(function()
            self._busy_verify = false
            if run.user_stopped or ctrl.gen ~= gen then
              return
            end
            if resp then
              local u_opts = { rates = ctrl.config and ctrl.config.usage and ctrl.config.usage.rates }
              Usage.add(run.usage, 'supervisor', model, resp, 'supervisor', u_opts)
              if ctrl._record_role then
                ctrl:_record_role('supervisor', model, resp)
              end
            end
            local err_str = err and tostring(err) or ''
            local is_timeout = (resp and resp.timeout == true)
              or err_str:lower():find('timed out', 1, true) ~= nil
              or err_str:lower():find('timeout', 1, true) ~= nil
            if is_timeout then
              run.supervisor_status = 'timeout'
              run.supervisor_verdict = nil
              run.supervisor_error = err_str ~= '' and err_str or 'Supervisor request timed out'
              ctrl:notice('warn', 'Graph Supervisor timed out: ' .. run.supervisor_error)
              if run.require_supervisor then
                return self:_finish_graph('failed', 'required Supervisor judgment timed out: ' .. run.supervisor_error)
              end
              return self:_finish_graph('completed', 'all reachable nodes completed (Supervisor timed out)')
            end
            if err or not resp or vim.trim(tostring(resp.content or '')) == '' then
              run.supervisor_status = 'runtime_error'
              run.supervisor_verdict = nil
              run.supervisor_error = err_str ~= '' and err_str or 'Supervisor returned empty response'
              ctrl:notice('warn', 'Graph Supervisor runtime error: ' .. run.supervisor_error)
              if run.require_supervisor then
                return self:_finish_graph('failed', 'required Supervisor runtime error: ' .. run.supervisor_error)
              end
              return self:_finish_graph('completed', 'all reachable nodes completed (Supervisor runtime error)')
            end
            local verdict, detail, fmt = Supervisor.parse(resp.content)
            if not verdict then
              run.supervisor_status = 'parse_error'
              run.supervisor_verdict = nil
              run.supervisor_error = 'could not parse Supervisor verdict: ' .. util.clip(tostring(resp.content), 160)
              ctrl:notice('warn', 'Graph Supervisor parse error: ' .. run.supervisor_error)
              if run.require_supervisor then
                return self:_finish_graph('failed', 'required Supervisor verdict parse failed: ' .. run.supervisor_error)
              end
              return self:_finish_graph('completed', 'all reachable nodes completed (Supervisor parse error)')
            end
            run.supervisor_status = 'ok'
            run.supervisor_verdict = verdict
            run.supervisor_reason = detail
            run.supervisor_format = fmt
            run.supervisor_error = nil
            if verdict == 'need_user' then
              run.state = 'paused'
              run.stop_reason = 'Supervisor requested user input: ' .. tostring(detail or '')
              ctrl:notice('warn', run.stop_reason)
              self:_sync_ui()
              ctrl:save()
              return
            elseif verdict == 'continue' then
              if (run.replan_count or 0) < (run.max_replans or 0) then
                local berr2 = self:_check_graph_budgets(run)
                if berr2 then
                  return self:_finish_graph('failed', berr2)
                end
                run.supervisor_checked = false
                return self:_trigger_replan(run, {
                  reason = 'Supervisor requested continuation: ' .. tostring(detail or 'additional work needed'),
                })
              elseif run.require_supervisor then
                return self:_finish_graph('failed', 'Supervisor requested continuation (max_replans reached): ' .. tostring(detail or 'additional work needed'))
              end
            end
            self:_finish_graph('completed', 'all reachable nodes completed')
          end)
        end)
        return
      end
    end
  end

  self:_finish_graph('completed', 'all reachable nodes completed')
end

---@param final_state 'completed'|'failed'|'cancelled'
---@param reason string?
function GraphEngine:_finish_graph(final_state, reason)
  local ctrl = self.ctrl
  local run = self:run()
  if not (ctrl and run) then
    return
  end
  run.state = final_state
  run.ended_ms = util.now()
  run.stop_reason = reason
  run.active_node_id = nil
  run.active_instance_id = nil
  self:_sync_ui()
  ctrl:save()
  ctrl:notice(
    final_state == 'completed' and 'info' or 'warn',
    string.format('Task Graph %s (%s): %s', tostring(run.graph.graph_id), final_state, tostring(reason or ''))
  )
  local cb = self._on_finish
  self._on_finish = nil
  if cb then
    pcall(cb, run)
  end
end

--- Approve pending Graph review, approval node, or RQ change.
---@param approved boolean? default true
---@return boolean ok, string? err
function GraphEngine:approve(approved)
  local ctrl = self.ctrl
  local run = self:run()
  if not run then
    return false, 'no active Task Graph'
  end
  approved = approved ~= false

  if run.state == 'pending_approval' then
    if not approved then
      return self:stop('rejected by user before execution')
    end
    run.state = 'running'
    run.stop_reason = nil
    if #run.ready_queue == 0 then
      self:_enqueue_entry_nodes(run)
    end
    self:_sync_ui()
    ctrl:save()
    vim.schedule(function()
      self:_step_next()
    end)
    return true
  end

  if run.state == 'waiting_approval' then
    local pid = run.pending_approval_node
    run.pending_approval_node = nil
    if pid == '__rq_change__' then
      if not approved then
        return self:stop('Research Question change rejected by user')
      end
      run.research_initial_rq_sig = self:_rq_signature()
      run.state = 'running'
      run.stop_reason = nil
      self:_sync_ui()
      ctrl:save()
      vim.schedule(function()
        self:_step_next()
      end)
      return true
    end
    if pid then
      local next_seq = (run.node_run_counts[pid] or 0) + 1
      local key = pid .. '#' .. tostring(next_seq)
      run.approved_instances[key] = approved
      local nmap = TaskGraph.node_map(run.graph)
      local node = nmap[pid]
      if node and node.type ~= 'approval' and not approved then
        return self:stop('approval rejected at node `' .. pid .. '`')
      end
      run.node_states[pid] = 'ready'
      if not vim.tbl_contains(run.ready_queue, pid) then
        table.insert(run.ready_queue, 1, pid)
      end
      run.state = 'running'
      run.stop_reason = nil
      self:_sync_ui()
      ctrl:save()
      vim.schedule(function()
        self:_step_next()
      end)
      return true
    end
  end

  return false, 'Task Graph is not waiting for approval (state: ' .. tostring(run.state) .. ')'
end

--- Stop / cancel the active Task Graph immediately (never auto-restarts).
---@param reason string?
---@return boolean ok, string? err
function GraphEngine:stop(reason)
  local ctrl = self.ctrl
  local run = self:run()
  if not run then
    return false, 'no active Task Graph'
  end
  if run.state == 'completed' or run.state == 'cancelled' then
    return false, 'Task Graph is already ' .. tostring(run.state)
  end
  run.user_stopped = true
  run.pending_approval_node = nil
  -- P0-2: Immediately cancel all active worktree runtime handles & invalidate pending callbacks!
  self:_cancel_active_batches()
  if run.active_node_id and run.node_states[run.active_node_id] == 'running' then
    run.node_states[run.active_node_id] = 'cancelled'
  end
  for nid, st in pairs(run.node_states or {}) do
    if st == 'running' then
      run.node_states[nid] = 'cancelled'
    end
  end
  self:_finish_graph('cancelled', reason or 'stopped by user')
  if ctrl and ctrl:busy() then
    ctrl:stop(reason or 'graph stopped')
  end
  return true
end

--- Safely resume a paused / failed / interrupted Task Graph without duplicating
--- already-succeeded nodes.
---@param opts {action:'retry'|'skip'|nil}?
---@return boolean ok, string? err
function GraphEngine:resume(opts)
  opts = opts or {}
  local ctrl = self.ctrl
  local run = self:run()
  if not run then
    return false, 'no Task Graph to resume'
  end
  if run.state == 'running' then
    return false, 'Task Graph is already running'
  end
  if run.state == 'completed' then
    return false, 'Task Graph already completed'
  end
  if run.state == 'pending_approval' or run.state == 'waiting_approval' then
    return false, 'Task Graph is waiting for approval; run `/graph approve` or `/graph reject`'
  end

  -- Re-validate already-succeeded nodes before resuming (artifact deletion/edits
  -- or upstream invalidation will mark affected nodes to re-run safely)
  local inv = self:_revalidate_completed_nodes(run)
  if #inv > 0 then
    local notes = vim.tbl_map(function(x)
      return x.id .. ' (' .. x.reason .. ')'
    end, inv)
    ctrl:notice('info', 'Re-queuing invalidated node(s) on resume: ' .. table.concat(notes, ', '))
  end

  -- Guard against blindly re-executing a node interrupted mid-flight
  if run.resume_uncertain_node then
    local un = run.resume_uncertain_node
    if opts.action ~= 'retry' and opts.action ~= 'skip' then
      return false, string.format(
        'Node `%s` was interrupted mid-execution and its side effects are uncertain. Verify workspace/experiments, then run `/graph resume retry` to re-run it or `/graph resume skip` to verify & continue.',
        un
      )
    end
    local nmap = TaskGraph.node_map(run.graph)
    local node = nmap[un]
    if opts.action == 'skip' then
      -- NEVER allow skip to bypass approval gates!
      if node and (node.type == 'approval' or node.approval_required == true) then
        return false, string.format('cannot skip approval gate `%s`; use `/graph approve` or `/graph reject`', un)
      end
      -- If the node has objective deterministic verification specs, verify them
      -- BEFORE allowing skip so verification is NEVER bypassed!
      local has_det = false
      for _, v in ipairs((node and node.verification) or {}) do
        if v.type == 'command' or v.type == 'test_suite' or v.type == 'build' or v.type == 'artifact' or v.type == 'research_ledger' then
          has_det = true
          break
        end
      end
      if node and has_det then
        run.resume_uncertain_node = nil
        run.user_stopped = false
        run.state = 'running'
        run.stop_reason = nil
        self._busy_verify = true
        local gen = ctrl.gen
        self:_sync_ui()
        ctrl:save()
        async.run(function()
          local evs, all_ok = self:_run_verification_specs(node.verification, gen)
          vim.schedule(function()
            self._busy_verify = false
            if run.user_stopped or ctrl.gen ~= gen then
              return
            end
            if not all_ok then
              run.state = 'paused'
              run.node_states[un] = 'blocked'
              run.resume_uncertain_node = un
              run.stop_reason = string.format('cannot skip node `%s`: objective verification failed — run `/graph resume retry` to re-run it', un)
              ctrl:notice('warn', run.stop_reason)
              self:_sync_ui()
              ctrl:save()
              return
            end
            run.node_states[un] = 'succeeded'
            run.node_fingerprints[un] = node_fingerprint(node)
            run.node_artifact_hashes[un] = snapshot_node_artifacts(ctrl, run, node)
            local res = EvidenceLoop.build_result({
              state = 'COMPLETED',
              require_verification = true,
              evidence = evs,
              explicit_artifacts_verified = true,
              verification_status = 'passed',
              goal_status = 'achieved',
              summary = 'skipped re-execution after objective verification passed',
            })
            run.node_last_result[un] = res
            self:_route_outgoing_edges(run, node, res, {})
            self:_sync_ui()
            ctrl:save()
            self:_step_next()
          end)
        end)
        return true
      end

      run.resume_uncertain_node = nil
      run.node_states[un] = 'succeeded'
      if node then
        run.node_fingerprints[un] = node_fingerprint(node)
        run.node_artifact_hashes[un] = snapshot_node_artifacts(ctrl, run, node)
        local res = EvidenceLoop.build_result({
          state = 'COMPLETED',
          verification_status = 'not_required',
          goal_status = 'achieved',
          summary = 'marked complete by user on resume',
        })
        run.node_last_result[un] = res
        self:_route_outgoing_edges(run, node, res, {})
      end
    else
      run.resume_uncertain_node = nil
      run.node_states[un] = 'ready'
      run.node_loop_states[un] = nil
      if not vim.tbl_contains(run.ready_queue, un) then
        table.insert(run.ready_queue, 1, un)
      end
    end
  else
    -- Re-queue any failed, blocked, cancelled, or invalidated non-succeeded nodes
    -- whose upstream dependencies are already satisfied (never touching valid succeeded nodes!)
    for _, n in ipairs(run.graph.nodes or {}) do
      local st = run.node_states[n.id]
      if st == 'failed' or st == 'blocked' or st == 'cancelled' then
        run.node_states[n.id] = 'ready'
        run.node_loop_states[n.id] = nil
        if not vim.tbl_contains(run.ready_queue, n.id) then
          table.insert(run.ready_queue, n.id)
        end
      end
    end
    -- Promote invalidated root / ready nodes
    local in_edges_map = {}
    for _, e in ipairs(run.graph.edges or {}) do
      in_edges_map[e.to] = in_edges_map[e.to] or {}
      table.insert(in_edges_map[e.to], e.from)
    end
    for _, rec in ipairs(inv) do
      local nid = rec.id
      local n = TaskGraph.node_map(run.graph)[nid]
      if n and run.node_states[nid] == 'pending' and self:_deps_satisfied(run, n) then
        local preds = in_edges_map[nid] or {}
        local preds_done = true
        for _, pid in ipairs(preds) do
          if run.node_states[pid] ~= 'succeeded' then
            preds_done = false
            break
          end
        end
        if preds_done then
          run.node_states[nid] = 'ready'
          if not vim.tbl_contains(run.ready_queue, nid) then
            table.insert(run.ready_queue, nid)
          end
        end
      end
    end
    if #run.ready_queue == 0 then
      self:_enqueue_entry_nodes(run)
    end
  end

  run.user_stopped = false
  run.state = 'running'
  run.stop_reason = nil
  self:_sync_ui()
  ctrl:save()
  vim.schedule(function()
    self:_step_next()
  end)
  return true
end

--- User-triggered explicit replan (`/graph replan [note]`).
---@param note string?
---@return boolean ok, string? err
function GraphEngine:replan(note)
  local run = self:run()
  if not run then
    return false, 'no active Task Graph to replan'
  end
  if self.ctrl:busy() then
    return false, 'wait for the active node to finish or `/graph stop` before replanning'
  end
  if (run.replan_count or 0) >= (run.max_replans or 0) then
    return false, string.format('reached max_replans (%d)', run.max_replans or 0)
  end
  run.user_stopped = false
  run.post_integration_reviewed = false
  self:_trigger_replan(run, {
    reason = note and vim.trim(note) ~= '' and vim.trim(note) or 'user requested replan',
    user_note = note,
  })
  return true
end

--- Replace the pending graph JSON (used by `/graph edit`) after strict validation.
---@param raw_json string
---@return boolean ok, string? err
function GraphEngine:apply_edited_graph(raw_json)
  local run = self:run()
  if not run then
    return false, 'no Task Graph to edit'
  end
  local vopts = TaskDirector.validation_opts(self.ctrl, {
    source_intent = run.graph and run.graph.source_intent or 'execution',
    approved_constraints = run.approved_constraints,
  })
  local g, errs = TaskGraph.parse(raw_json, vopts)
  if not g then
    return false, 'invalid Task Graph: ' .. table.concat(errs or {}, '; ')
  end
  g.revision = (tonumber(run.graph.revision) or 1) + 1
  run.graph = g
  run.post_integration_reviewed = false
  for _, n in ipairs(g.nodes) do
    if not run.node_states[n.id] then
      run.node_states[n.id] = 'pending'
      run.node_attempts[n.id] = 0
      run.node_run_counts[n.id] = 0
      run.node_usage[n.id] = Usage.new()
    end
  end
  self:_revalidate_completed_nodes(run)
  self:_sync_ui()
  self.ctrl:save()
  return true
end

--- Compact status summary for winbar & `/graph status`.
---@return table?
function GraphEngine:status()
  local r = self:run()
  if not r or not r.graph then
    return nil
  end
  local done, total = 0, #(r.graph.nodes or {})
  for _, n in ipairs(r.graph.nodes or {}) do
    if r.node_states[n.id] == 'succeeded' then
      done = done + 1
    end
  end
  return {
    active = self:active(),
    state = r.state,
    graph_id = r.graph.graph_id,
    revision = r.graph.revision,
    done = done,
    total = total,
    active_node = r.active_node_id,
    replan_count = r.replan_count or 0,
    stop_reason = r.stop_reason,
    text = TaskGraph.format_status(r.graph, r),
  }
end

--- Sync protected Graph context into `TaskBoard` for the active node.
---@param task table
function GraphEngine:sync_task_board(task)
  local r = self:run()
  if not (r and task and task.graph_node_id) then
    return
  end
  local nmap = TaskGraph.node_map(r.graph)
  local node = nmap[task.graph_node_id]
  TaskBoard.update_context(task, {
    user_request = r.original_request,
    task_spec = r.task_spec,
    graph_summary = TaskGraph.compact_summary(r.graph, r, task.graph_node_id),
    active_node = node and {
      id = node.id,
      type = node.type,
      title = node.title,
      task = node.task,
      acceptance_criteria = node.acceptance_criteria,
      outputs = node.outputs,
    } or nil,
  })
end

return M
