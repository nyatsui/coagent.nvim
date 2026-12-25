--- Counterfactual Executor: Method B (Partial Re-execution) & Method C
--- (Selective Closed-Loop Branching Rollout + Safe Task Rescue).
---
--- Respects "The Replay Gap" (arXiv:2608.08239):
---   * Method B is strictly limited to single-turn / side-effect-free boundaries
---     (director, plan, review, analysis, qa) and NEVER recorded as full-task
---     success.
---   * Method C executes closed-loop in an isolated Git worktree (or temp copy),
---     never replaying original tool calls, optionally running a same-model
---     control fork to measure stochastic variance, and never mutating the live
---     workspace without explicit safety/approval gating.
local async = require('coagent.core.async')
local Usage = require('coagent.agent.usage')
local RoutingLedger = require('coagent.agent.routing_ledger')
local Worktree = require('coagent.tools.worktree')
local TaskSpec = require('coagent.agent.task_spec')

local M = {}

local uv = vim.uv or vim.loop

--- Run `fn()` inside an async coroutine if currently on the main thread,
--- blocking via vim.wait until completion so both sync callers (tests/eval)
--- and async callers (Controller) work seamlessly.
local function with_coroutine(fn, timeout_ms)
  if async.in_async() then
    return fn()
  end
  local done, res, err = false, nil, nil
  async.run(function()
    local ok, a, b = xpcall(fn, debug.traceback)
    if ok then
      res, err = a, b
    else
      err = tostring(a)
    end
    done = true
  end)
  local ok_w = vim.wait(timeout_ms or 120000, function()
    return done
  end, 10)
  if not ok_w then
    return nil, 'counterfactual_timeout'
  end
  return res, err
end

--- Deterministic structural quality scorer for Method B partial re-executions.
---@param boundary string
---@param content string
---@param opts table?
---@return number quality (0..1), string note
function M.score_partial(boundary, content, opts)
  opts = opts or {}
  if type(opts.evaluator) == 'function' then
    local ok, q, note = pcall(opts.evaluator, content, opts)
    if ok and tonumber(q) then
      return math.max(0, math.min(1, tonumber(q))), tostring(note or 'custom evaluator')
    end
  end
  local text = vim.trim(tostring(content or ''))
  if text == '' then
    return 0.0, 'empty output'
  end
  if boundary == 'director' then
    local spec, err = TaskSpec.parse(text)
    if spec then
      return 0.9, 'valid TaskSpec JSON (' .. tostring(spec.action) .. ')'
    end
    return 0.2, 'invalid TaskSpec JSON: ' .. tostring(err)
  end
  if boundary == 'consultation' then
    local parsed = require('coagent.agent.consultation').parse_response(text)
    if parsed and parsed.decision and parsed.decision ~= '' then
      return parsed.rationale ~= '' and 0.9 or 0.78, 'structured consultation (' .. tostring(parsed.status) .. ')'
    end
    return 0.3, 'unstructured consultation reply'
  end
  if boundary == 'review' then
    local low = text:lower()
    if low:find('lgtm', 1, true) or low:find('done', 1, true) or low:find('continue', 1, true) or low:find('issue', 1, true) or low:find('risk', 1, true) then
      return 0.85, 'structured review response'
    end
    return 0.65, 'non-empty review response'
  end
  if boundary == 'plan' then
    local has_steps = text:find('1%.', 1, false) or text:find('- ', 1, true) or text:find('##', 1, true)
    return has_steps and 0.85 or 0.65, has_steps and 'structured plan' or 'unstructured plan'
  end
  -- qa / analysis / general partial
  return #text >= 40 and 0.85 or 0.6, 'non-empty response'
end

--- Method B: Partial Re-execution on a side-effect-free single-turn boundary.
--- Always uses `headless = true` and `tools = {}` (zero side effects).
--- Records strictly as `kind = 'partial'` (never full-task success).
---@param backend table Coagent.Backend
---@param spec {boundary:string, system_prompt:string?, messages:table[]?, prompt:string?, alt_model:string, effort:string?, task_id:string?, task_class:string?, difficulty:string?, role:string?, primary_record:table?, rates:table?, multiplier:number?, ledger:Coagent.RoutingLedger?, scheduler:Coagent.EvalScheduler?, evaluator:function?, candidate_models:string[]?, policy_version:integer?}
---@return table? record, string? err
function M.run_partial(backend, spec)
  return with_coroutine(function()
    return M._run_partial_impl(backend, spec)
  end, spec and spec.timeout_ms or 60000)
end

function M._run_partial_impl(backend, spec)
  if not backend or type(backend.ask) ~= 'function' then
    return nil, 'invalid backend'
  end
  if not spec or not spec.alt_model or spec.alt_model == '' then
    return nil, 'alt_model required'
  end

  local messages = spec.messages
  if not messages or #messages == 0 then
    messages = { { role = 'user', content = tostring(spec.prompt or '') } }
  end

  local t0 = uv.hrtime()
  local res, err = backend:ask({
    model = spec.alt_model,
    effort = spec.effort,
    system_prompt = spec.system_prompt or 'Provide a concise, accurate response.',
    messages = messages,
    tools = {}, -- strictly side-effect-free
    headless = true,
    role = 'routing_eval',
  })
  local elapsed_ms = math.floor((uv.hrtime() - t0) / 1e6)

  local acc = Usage.new()
  if res then
    Usage.add(acc, 'routing_eval', spec.alt_model, res, 'routing_evaluation', { rates = spec.rates })
  end
  local cost = RoutingLedger.build_cost(acc, {
    rates = spec.rates,
    multiplier = spec.multiplier,
    duration_ms = elapsed_ms,
    eval_requests = res and 1 or 0,
    eval_tokens_billed_eq = Usage.budget_tokens(acc, 'billed_equivalent'),
  })
  if cost.credits then
    cost.eval_credits = cost.credits
  end
  if cost.multiplier_units then
    cost.eval_multiplier_units = cost.multiplier_units
  end

  local boundary = spec.boundary or 'qa'
  local q, note
  if err or not res or res.cancelled then
    q, note = 0.0, tostring(err or 'cancelled')
  else
    q, note = M.score_partial(boundary, res.content, { evaluator = spec.evaluator, primary_record = spec.primary_record })
  end

  local rec = {
    kind = 'partial',
    empirical = false, -- partial boundary only; NOT full-task completion!
    purpose = 'eval_only',
    parent_record_id = spec.primary_record and spec.primary_record.id or nil,
    task_id = spec.task_id or (spec.primary_record and spec.primary_record.task_id) or nil,
    task_class = spec.task_class or (spec.primary_record and spec.primary_record.task_class) or 'general',
    difficulty = spec.difficulty or (spec.primary_record and spec.primary_record.difficulty) or 'medium',
    role = spec.role or (spec.primary_record and spec.primary_record.role) or 'builder',
    boundary = boundary,
    comparability = 'exact',
    model_id = spec.alt_model,
    resolved_model = res and res.model or nil,
    effort = res and res.effort or spec.effort,
    candidate_models = spec.candidate_models or (spec.primary_record and spec.primary_record.candidate_models) or { spec.alt_model },
    policy_version = spec.policy_version or (spec.primary_record and spec.primary_record.policy_version) or 1,
    outcome = (not err and res and not res.cancelled) and 'completed' or 'failed',
    quality = q,
    quality_scale = 'partial_rubric',
    cost = cost,
    cost_basis = RoutingLedger.select_cost_basis({ cost }),
    reason = 'Method B partial re-execution (' .. boundary .. '): ' .. note,
    alternative_result_summary = res and res.content and res.content:sub(1, 240) or nil,
    error = err and tostring(err) or nil,
  }

  if spec.ledger then
    rec = spec.ledger:append(rec) or rec
  end
  if spec.scheduler then
    if spec.reservation_id then
      spec.scheduler:settle(spec.reservation_id, cost)
    else
      spec.scheduler:record_eval(rec.task_id, 'partial', cost)
    end
  end
  return rec, err
end

--- Compare a branch model's quality delta against same-model control variance
--- so stochastic noise is distinguished from genuine model differences.
---@param primary table
---@param branch table
---@param ledger Coagent.RoutingLedger?
---@return {delta_quality:number, control_noise:number?, signal_exceeds_noise:boolean?, n_controls:integer}
function M.compare_with_control(primary, branch, ledger)
  local dq = (tonumber(branch and branch.quality) or 0) - (tonumber(primary and primary.quality) or 0)
  if not ledger or not primary or not primary.model_id then
    return { delta_quality = dq, control_noise = nil, signal_exceeds_noise = nil, n_controls = 0 }
  end
  local cv = ledger:control_variance(primary.model_id, { task_class = primary.task_class, role = primary.role })
  if (cv.n_pairs or 0) == 0 then
    cv = ledger:control_variance(primary.model_id, {})
  end
  local noise = cv.mean_abs_delta
  local sig = nil
  if noise ~= nil then
    sig = math.abs(dq) > (noise + 0.02)
  end
  return {
    delta_quality = math.floor(dq * 1000 + 0.5) / 1000,
    control_noise = noise and (math.floor(noise * 1000 + 0.5) / 1000) or nil,
    signal_exceeds_noise = sig,
    n_controls = cv.n_pairs or 0,
  }
end

--- Wait for an isolated Controller to finish running (bounded by timeout_ms).
local function wait_controller(ctrl, timeout_ms)
  local deadline = uv.hrtime() + (timeout_ms or 120000) * 1e6
  while ctrl:busy() do
    if uv.hrtime() >= deadline then
      pcall(ctrl.stop, ctrl)
      return false, 'branch_timeout'
    end
    async.sleep(20)
  end
  return true
end

--- Method C: Selective Closed-Loop Branching Rollout in an isolated workspace.
--- Never mutates the live workspace. Never replays old tool calls.
--- Supports:
---   - purpose = 'eval_only' (cleans up worktree immediately)
---   - purpose = 'rescue' | 'rescue_and_eval' (returns rescue handle gated by caller approval)
---   - is_control = true (same-model control fork to separate stochastic variance)
---@param opts {root:string, snapshot:table?, prompt:string, alt_model:string, effort:string?, config:table, backend:table, primary_record:table?, purpose:'eval_only'|'rescue'|'rescue_and_eval'?, is_control:boolean?, boundary:string?, rates:table?, multiplier:number?, weights:table?, ledger:Coagent.RoutingLedger?, scheduler:Coagent.EvalScheduler?, verify_fn:(fun(wt_dir:string, ctrl:table):boolean,string?)?, timeout_ms:integer?, max_steps:integer?, irreversible_side_effects:boolean?}
---@return table? result, string? err
function M.run_branch(opts)
  return with_coroutine(function()
    return M._run_branch_impl(opts)
  end, opts and opts.timeout_ms or 120000)
end

function M._run_branch_impl(opts)
  opts = opts or {}
  local ExecutionProfile = require('coagent.agent.execution_profile')
  local alt_profile = nil
  if type(opts.alternative_profile) == 'table' then
    alt_profile = opts.alternative_profile.id and opts.alternative_profile or ExecutionProfile.new(opts.alternative_profile)
  elseif opts.is_control == true and type(opts.primary_profile) == 'table' then
    alt_profile = opts.primary_profile.id and opts.primary_profile or ExecutionProfile.new(opts.primary_profile)
  end
  local alt_model = opts.alt_model or (alt_profile and alt_profile.models and alt_profile.models.primary)
  if not opts.root or not opts.backend or not alt_model or not opts.prompt then
    return nil, 'root, backend, alt_model (or alternative_profile), and prompt are required'
  end

  local purpose = opts.purpose or 'eval_only'
  local boundary = opts.boundary or 'task_start'
  local is_control = opts.is_control == true

  -- Refuse branching if irreversible external side effects are flagged
  if opts.irreversible_side_effects then
    local rec = {
      kind = is_control and 'control' or 'branch',
      purpose = purpose,
      parent_record_id = opts.primary_record and opts.primary_record.id or nil,
      task_id = opts.primary_record and opts.primary_record.task_id or nil,
      task_class = opts.primary_record and opts.primary_record.task_class or 'general',
      difficulty = opts.primary_record and opts.primary_record.difficulty or 'medium',
      role = opts.primary_record and opts.primary_record.role or 'builder',
      boundary = boundary,
      comparability = 'incomparable',
      model_id = alt_model,
      profile_id = alt_profile and alt_profile.id or nil,
      initial_profile_id = alt_profile and alt_profile.id or nil,
      topology = alt_profile and alt_profile.topology or nil,
      profile_label = alt_profile and alt_profile.label or nil,
      outcome = 'cancelled',
      quality = 0,
      reason = 'Skipped branching rollout: irreversible external side effects detected.',
    }
    if opts.ledger then
      rec = opts.ledger:append(rec) or rec
    end
    return { record = rec, skipped = true }, 'irreversible_side_effects'
  end

  local wt, werr = Worktree.create(opts.root, { snapshot = opts.snapshot })
  if not wt then
    if opts.scheduler and opts.reservation_id then
      opts.scheduler:release(opts.reservation_id)
    end
    return nil, 'failed to create isolated branch workspace: ' .. tostring(werr)
  end

  local keep_wt = false
  local ok_run, out_res, out_err = xpcall(function()
    local Agent = require('coagent.agent')
    local Config = require('coagent.config')
    local base_cfg = vim.deepcopy(opts.config or Config.defaults())
    base_cfg.model = alt_model
    base_cfg.reasoning_effort = opts.effort or (alt_profile and alt_profile.efforts and alt_profile.efforts.primary)
    base_cfg.mode = 'auto'
    -- Strict security confinement inside counterfactual worktree:
    -- NEVER inherit dangerous/external user allowed_commands or remote terminals!
    base_cfg.auto = vim.tbl_deep_extend('force', base_cfg.auto or {}, {
      workspaces = { wt.dir },
      allow_edit = true,
      allow_write = true,
      allow_delete = false,
      allowed_commands = opts.allowed_commands or {},
      sandbox_all = true,
    })
    base_cfg.commands = { target = 'local' }
    -- Never recurse counterfactual routing, auto-ledger updates, experiments, or session saves
    base_cfg.routing = vim.tbl_deep_extend('force', base_cfg.routing or {}, { mode = 'disabled' })
    base_cfg.ledger = vim.tbl_deep_extend('force', base_cfg.ledger or {}, { enabled = false, auto_update = false })
    base_cfg.experiments = vim.tbl_deep_extend('force', base_cfg.experiments or {}, { enabled = false })
    base_cfg.session = vim.tbl_deep_extend('force', base_cfg.session or {}, { persist = false })
    base_cfg.limits = vim.tbl_deep_extend('force', base_cfg.limits or {}, {
      max_steps = opts.max_steps or math.min(12, (base_cfg.limits and base_cfg.limits.max_steps) or 12),
    })
    if not opts.keep_roles then
      base_cfg.roles = vim.tbl_deep_extend('force', base_cfg.roles or {}, {
        preset = 'single',
        final_check = opts.include_final_check and (base_cfg.roles and base_cfg.roles.final_check) or 'off',
        supervisor = opts.include_supervisor == true and (base_cfg.roles and base_cfg.roles.supervisor) or false,
        prompt_director = opts.include_director == true and (base_cfg.roles and base_cfg.roles.prompt_director) or { enabled = false },
      })
    end
    base_cfg.plan = vim.tbl_deep_extend('force', base_cfg.plan or {}, {
      default = opts.include_plan == true,
    })

    -- Wrap backend to force headless = true so we never abort a live foreground CopilotChat request.
    -- Preserve worker/consultation/director/critic/gate/supervisor role tags so multi-model
    -- profiles and workflow stages behave identically to primary runs.
    local PRESERVED_ROLES = {
      worker = true,
      consultation = true,
      director = true,
      critic = true,
      gate = true,
      supervisor = true,
      review_gate = true,
    }
    local branch_backend = setmetatable({
      ask = function(_, req)
        local r = vim.deepcopy(req)
        r.headless = true
        r.eval_branch = true
        if not PRESERVED_ROLES[req.role] then
          r.role = is_control and 'routing_control' or 'routing_branch'
        end
        return opts.backend:ask(r)
      end,
      cancel = function() end,
      models = function()
        return opts.backend.models and opts.backend:models() or {}
      end,
      model_info = function(_, id)
        return opts.backend.model_info and opts.backend:model_info(id) or nil
      end,
    }, { __index = opts.backend })

    local ctrl = Agent.build({
      root = wt.dir,
      config = base_cfg,
      backend = branch_backend,
    })
    -- Auto-deny any approval request that escapes safe worktree boundaries
    ctrl.events:on('approval_request', function(item)
      if item and item.id then
        ctrl:approve(item.id, 'deny')
      end
    end)
    -- Auto-stop if branch hits budget/limit pause so headless eval never hangs
    ctrl.events:on('state', function(ev)
      if ev and ev.to == 'PAUSED' then
        vim.schedule(function()
          pcall(ctrl.stop, ctrl, 'branch budget/limit reached')
        end)
      end
    end)

    local done_info = nil
    ctrl.events:on('done', function(info)
      done_info = info
    end)

    local t0 = uv.hrtime()
    local ok_sub, serr = ctrl:submit(opts.prompt, {
      skip_director = opts.include_director ~= true,
      skip_plan = opts.include_plan ~= true,
      execution_profile = alt_profile,
      skip_routing_telemetry = true,
    })
    local ok_wait, w_timeout = true, nil
    if ok_sub then
      ok_wait, w_timeout = wait_controller(ctrl, opts.timeout_ms or 120000)
    end
    -- When workflow plan stage is active, auto-approve the ready plan and run execution
    if opts.include_plan == true and ok_sub and ok_wait and ctrl.session and ctrl.session.plan and ctrl.session.plan.phase == 'ready' then
      done_info = nil
      local ok_ap, aerr = ctrl:plan_approve({
        execution_profile = alt_profile,
        skip_routing_telemetry = true,
      })
      if ok_ap then
        ok_wait, w_timeout = wait_controller(ctrl, opts.timeout_ms or 120000)
      else
        ok_sub, serr = false, aerr
      end
    end
    local elapsed_ms = math.floor((uv.hrtime() - t0) / 1e6)

    local tests_passed, tests_failed, verify_note = nil, nil, nil
    if type(opts.verify_fn) == 'function' and ok_sub and ok_wait then
      local vok, vpass, vnote = pcall(opts.verify_fn, wt.dir, ctrl)
      if vok then
        tests_passed = vpass == true
        tests_failed = vpass == false
        verify_note = vnote
      end
    end

    -- Read full UsageAcc across all executed stages (including Director + Plan + Execution + Review)
    local task_usage = (opts.include_plan == true and ctrl.session and ctrl.session.usage_totals)
      or (ctrl.task and ctrl.task.usage)
      or Usage.new()
    local retries = (ctrl.task and ctrl.task.tool_errors) or 0
    local cost = RoutingLedger.build_cost(task_usage, {
      rates = opts.rates or (base_cfg.usage and base_cfg.usage.rates),
      multiplier = opts.multiplier,
      model_multipliers = opts.model_multipliers,
      duration_ms = elapsed_ms,
      retries = retries,
      eval_requests = task_usage.requests or 0,
      eval_tokens_billed_eq = Usage.budget_tokens(task_usage, 'billed_equivalent'),
    })
    if cost.credits then
      cost.eval_credits = cost.credits
    end
    if cost.multiplier_units then
      cost.eval_multiplier_units = cost.multiplier_units
    end

    local state = (done_info and done_info.state) or (ok_sub and ok_wait and 'COMPLETED' or 'FAILED')
    local st_low = tostring(state):lower()
    local outcome = st_low == 'completed' and 'completed' or (st_low == 'cancelled' and 'cancelled' or 'failed')
    local q, q_scale = RoutingLedger.score_quality({
      completed = outcome == 'completed',
      failed = outcome == 'failed',
      cancelled = outcome == 'cancelled',
      tests_passed = tests_passed,
      tests_failed = tests_failed,
      retries = retries,
    })

    local change_info = Worktree.changes(wt)

    local savings_tokens, savings_credits, regret, best_model, basis, regret_meta = nil, nil, nil, nil, nil, nil
    local primary = opts.primary_record
    if primary and type(primary.cost) == 'table' then
      basis = RoutingLedger.select_cost_basis({ primary.cost, cost })
      if not is_control and q >= (tonumber(primary.quality) or 0) - 0.05 then
        local p_tok = tonumber(primary.cost.tokens_billed_eq) or tonumber(primary.cost.tokens_total) or 0
        local b_tok = tonumber(cost.tokens_billed_eq) or tonumber(cost.tokens_total) or 0
        if p_tok > b_tok then
          savings_tokens = p_tok - b_tok
        end
        if tonumber(primary.cost.credits) and tonumber(cost.credits) and primary.cost.credits > cost.credits then
          savings_credits = primary.cost.credits - cost.credits
        end
      end
    else
      basis = RoutingLedger.select_cost_basis({ cost })
    end

    local final_ep = (ctrl.task and ctrl.task.execution_profile) or alt_profile
    local branch_workflow_mode = opts.workflow_mode
      or ((opts.include_director or opts.include_plan or opts.include_final_check) and 'workflow' or 'isolated')
    local branch_stages = {
      director = opts.include_director == true,
      plan = opts.include_plan == true,
      final_check = base_cfg.roles and base_cfg.roles.final_check or 'off',
      supervisor = base_cfg.roles and base_cfg.roles.supervisor == true or false,
    }
    -- Prevent mixing lightweight branches (omitting Director/Plan/Review) with
    -- full-workflow primary measurements on the same empirical cost/quality scale!
    local workflow_mismatch = false
    if primary and primary.workflow_mode and primary.workflow_mode ~= branch_workflow_mode then
      workflow_mismatch = true
    end
    local effective_comparability = workflow_mismatch and 'incomparable' or wt.comparability
    local effective_q_scale = workflow_mismatch and 'lightweight_branch_eval' or q_scale
    local rec = {
      kind = is_control and 'control' or 'branch',
      empirical = (not is_control) and (not workflow_mismatch),
      purpose = purpose,
      parent_record_id = primary and primary.id or nil,
      task_id = primary and primary.task_id or nil,
      task_class = primary and primary.task_class or 'general',
      difficulty = primary and primary.difficulty or 'medium',
      role = primary and primary.role or (alt_profile and alt_profile.topology == 'lead_worker' and 'lead' or 'builder'),
      boundary = boundary,
      comparability = effective_comparability,
      workflow_mode = branch_workflow_mode,
      workflow_stages = branch_stages,
      workflow_mismatch = workflow_mismatch or nil,
      model_id = alt_model,
      effort = opts.effort or (alt_profile and alt_profile.efforts and alt_profile.efforts.primary),
      profile_id = final_ep and final_ep.id or nil,
      initial_profile_id = alt_profile and alt_profile.id or nil,
      topology = final_ep and final_ep.topology or nil,
      profile_label = final_ep and final_ep.label or nil,
      execution_trajectory = ctrl.task and ctrl.task.execution_trajectory or nil,
      consultations_count = ctrl.task and ctrl.task.consultations and #ctrl.task.consultations or 0,
      transitions_count = ctrl.task and ctrl.task.execution_state and ctrl.task.execution_state.transitions or 0,
      candidate_models = primary and primary.candidate_models or { alt_model },
      policy_version = primary and primary.policy_version or 1,
      outcome = outcome,
      quality = q,
      quality_scale = effective_q_scale,
      cost = cost,
      cost_basis = basis,
      savings_tokens = savings_tokens,
      savings_credits = savings_credits,
      reason = string.format(
        'Method C %s rollout (%s, %s%s): outcome=%s, Q=%.2f (%s), changed=%d%s',
        is_control and 'same-model control' or 'closed-loop branch',
        boundary,
        tostring(wt.comparability),
        alt_profile and (', ' .. tostring(alt_profile.topology)) or '',
        outcome,
        q,
        q_scale,
        #(change_info.changed_files or {}),
        verify_note and ('; ' .. tostring(verify_note)) or (w_timeout and ('; ' .. w_timeout) or (serr and ('; ' .. tostring(serr)) or ''))
      ),
    }

    if primary and not is_control then
      regret, best_model, _, regret_meta = RoutingLedger.observed_regret(primary, { rec }, opts.weights)
      rec.observed_regret = regret
      rec.regret_scope = 'observed_candidates_only'
      rec.best_observed_model = best_model
      if regret_meta and (regret_meta.scale_mismatches or 0) > 0 then
        rec.scale_mismatch = true
      end
      local ctrl_cmp = M.compare_with_control(primary, rec, opts.ledger)
      rec.control_noise = ctrl_cmp.control_noise
      rec.signal_exceeds_noise = ctrl_cmp.signal_exceeds_noise
    end

    if opts.ledger then
      rec = opts.ledger:append(rec) or rec
    end
    if opts.scheduler then
      if opts.reservation_id then
        opts.scheduler:settle(opts.reservation_id, cost)
      else
        opts.scheduler:record_eval(rec.task_id, is_control and 'control' or 'branch', cost)
      end
    end

    pcall(ctrl.dispose, ctrl)

    local improved = primary and (outcome == 'completed') and (q > (tonumber(primary.quality) or 0) + 0.05)
    local rescue_ready = (purpose == 'rescue' or purpose == 'rescue_and_eval')
      and improved
      and (#(change_info.changed_files or {}) > 0 or #(change_info.deleted_files or {}) > 0)

    if rescue_ready then
      keep_wt = true
      return {
        record = rec,
        rescue_ready = true,
        changes = change_info,
        apply = function(apply_opts)
          local ok_a, aerr, ameta = Worktree.apply_to_live(wt, change_info, apply_opts)
          if ok_a then
            wt:cleanup()
          end
          return ok_a, aerr, ameta
        end,
        discard = function()
          wt:cleanup()
        end,
      }
    end

    return {
      record = rec,
      rescue_ready = false,
      changes = change_info,
    }
  end, debug.traceback)

  if not ok_run then
    if opts.scheduler and opts.reservation_id then
      opts.scheduler:release(opts.reservation_id)
    end
    wt:cleanup()
    return nil, tostring(out_res)
  end
  if not keep_wt then
    wt:cleanup()
  end
  return out_res, out_err
end

return M
