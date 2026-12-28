--- Interactive single-screen feature & session settings dashboard
--- (`:CoagentSettings`, `/settings`).
---
--- Organized strictly along `coagent.nvim`'s 2-layer architecture:
---   1. Orchestration & Review (Runtime-Agnostic):
---        Prompt Director, Final Check, Supervisor, Research Mode, Task Graph,
---        Evidence Loop
---   2. Execution & Safety (All Runtimes):
---        Builder (or Lead/Worker when `preset == 'lead'`), Permission Mode
---   3. Native Harness (Copilot Only):
---        Roles Preset (+ child `Supervision` row shown only when `advisor`/`full`),
---        Model Routing, Harness Profile
---   4. Tools & Extensions:
---        PlotScope (#viz)
---
--- Safety & layer invariants:
---   - All toggles write ONLY to L4 session overrides (never mutating
---     `settings_file` or an active L3 Project Configuration Overlay).
---   - Enforces `Overlay.check_idle(ctrl)` before mutations (read-only viewing
---     works even while a task is running).
---   - Delegates to existing Controller / Permission / FinalCheck / Supervisor
---     setters so every policy, readonly, and confirmation guard stays intact.
local M = {}

local ns = vim.api.nvim_create_namespace('coagent_settings')

-- Keep a single active floating window so repeated `:CoagentSettings` focuses
-- and refreshes instead of stacking duplicate floats.
local active_win = nil
local active_redraw = nil

local function cycle_next(list, cur)
  for i, v in ipairs(list) do
    if v == cur then
      return list[(i % #list) + 1]
    end
  end
  return list[1]
end

local function fmt_target(ctrl, role)
  local Runtime = require('coagent.runtime')
  local tgt = ctrl and ctrl.role_target and ctrl:role_target(role) or nil
  if not tgt then
    return 'Default'
  end
  local rt_disp = Runtime.display_name(tgt.runtime)
  local m = (type(tgt.model) == 'string' and tgt.model ~= '') and tgt.model or (tgt.runtime ~= 'native' and 'Default' or '(unset)')
  return string.format('%s (%s)', m, rt_disp)
end

local function src_tag(is_session, ov_touched)
  if is_session then
    return '[session]'
  end
  if ov_touched then
    return '[overlay]'
  end
  return ''
end

--- Open (or focus & refresh) the interactive settings floating window.
---@param ctrl Coagent.Controller
---@param opts {on_change:fun()?, open_model:fun(role:string?, on_done:fun()?)?, open_mode:fun(on_done:fun()?)?, get_controller:(fun():Coagent.Controller)?}?
---@return table handle { buf, win, close, redraw, trigger, reset_all }
function M.open(ctrl, opts)
  opts = opts or {}
  if active_win and vim.api.nvim_win_is_valid(active_win) then
    pcall(vim.api.nvim_set_current_win, active_win)
    if active_redraw then
      active_redraw()
    end
    return { win = active_win, buf = vim.api.nvim_win_get_buf(active_win), redraw = active_redraw }
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'coagent-settings'

  local Overlay = require('coagent.agent.config_overlay')
  local Roles = require('coagent.agent.roles')
  local Research = require('coagent.agent.research')
  local Harness = require('coagent.agent.harness')
  local TaskDirector = require('coagent.agent.task_director')
  local ModelRouter = require('coagent.agent.model_router')
  local PlotScope = require('coagent.agent.plotscope')

  local last_msg = nil -- { level = 'ok'|'warn'|'error'|'info', text = string }
  local last_fc_on = 'critic_loop'
  local last_route_on = 'recommend'
  local row_map = {} -- 1-indexed buffer line -> item spec
  local item_lines = {} -- ordered 1-indexed buffer lines of selectable items
  local win = nil

  local function current_ctrl()
    if type(opts.get_controller) == 'function' then
      local c = opts.get_controller()
      if c then
        ctrl = c
      end
    end
    return ctrl
  end

  local function check_mutable()
    local c = current_ctrl()
    local ok_idle, ierr = Overlay.check_idle(c)
    if not ok_idle then
      last_msg = { level = 'warn', text = tostring(ierr) }
      return nil
    end
    return c
  end

  local function notify_change()
    if type(opts.on_change) == 'function' then
      pcall(opts.on_change)
    end
  end

  local function build_items(c)
    local r = c:roles()
    local sr = type(c.session.roles) == 'table' and c.session.roles or {}
    local ov = Overlay.is_active() and Overlay.data() or nil
    local ov_roles = type(ov) == 'table' and type(ov.roles) == 'table' and ov.roles or nil
    local pd = r.prompt_director or {}
    local res = c:research()
    local gcfg = TaskDirector.graph_config(c)
    local el_on = c.evidence_loop_enabled and c:evidence_loop_enabled() or (type(c.config.evidence_loop) == 'table' and c.config.evidence_loop.enabled == true)
    local rt_cfg = c:routing()
    local plot_on = PlotScope.enabled(c.config, c.session)
    local hprof = c:harness_profile()
    local pmode = c.permissions and c.permissions.mode or (c.config.mode or 'supervised')
    local builder_tgt = c:role_target('builder')
    local ext_builder = builder_tgt and builder_tgt.runtime ~= 'native'

    if r.final_check and r.final_check ~= 'off' then
      last_fc_on = r.final_check
    end
    if rt_cfg.mode and rt_cfg.mode ~= 'disabled' then
      last_route_on = rt_cfg.mode
    end

    local fc_role = r.final_check == 'gate' and 'gate' or 'critic'
    local fc_detail = r.final_check == 'off'
        and ('off · critic: ' .. fmt_target(c, 'critic'))
      or string.format('%s · %s', r.final_check, fmt_target(c, fc_role))

    local builder_label = r.lead and 'Lead / Worker' or 'Builder'
    local builder_detail = r.lead
        and string.format('lead: %s · worker: %s (Copilot)', fmt_target(c, 'lead'), tostring(r.worker_model or 'default'))
      or fmt_target(c, 'builder')
    local builder_model_role = r.lead and 'lead' or 'builder'

    local preset_detail = tostring(r.preset)
    if r.lead_wanted then
      preset_detail = preset_detail .. ' · lead: ' .. fmt_target(c, 'lead')
    elseif r.advisor then
      preset_detail = preset_detail .. ' · supervision=' .. tostring(r.supervision or 'standard')
    end
    if ext_builder and not r.lead and r.preset ~= 'single' then
      preset_detail = preset_detail .. ' (Copilot only; Builder is external)'
    end

    local items = {
      -- 1. Outer Orchestration & Review (works across Native, Codex, Antigravity)
      { section = 'Orchestration & Review (Runtime-Agnostic)' },
      {
        id = 'director',
        label = 'Prompt Director',
        on = pd.enabled == true,
        badge = pd.enabled and 'ON ' or 'OFF',
        detail = string.format('mode=%s · %s', tostring(pd.mode or 'auto'), fmt_target(c, 'prompt_director')),
        tag = src_tag(sr.prompt_director ~= nil, ov_roles and ov_roles.prompt_director ~= nil),
        model_role = 'director',
        toggle = function(cc)
          local cur = (cc:roles().prompt_director or {}).enabled == true
          local ok, err = cc:set_director({ enabled = not cur })
          if not ok then return false, err end
          local now_pd = cc:roles().prompt_director or {}
          return true, string.format('Prompt Director: %s (mode=%s)', now_pd.enabled and 'ON' or 'OFF', tostring(now_pd.mode or 'auto'))
        end,
        cycle = function(cc)
          local cur_mode = (cc:roles().prompt_director or {}).mode or 'auto'
          local nxt = cur_mode == 'auto' and 'review' or 'auto'
          local ok, err = cc:set_director({ mode = nxt })
          if not ok then return false, err end
          return true, 'Prompt Director mode: ' .. nxt
        end,
        reset = function(cc)
          cc:set_director({ reset = true })
          return true, 'Prompt Director reset to config default'
        end,
      },
      {
        id = 'final_check',
        label = 'Final Check',
        on = r.final_check ~= 'off',
        badge = r.final_check ~= 'off' and 'ON ' or 'OFF',
        detail = fc_detail,
        tag = src_tag(sr.final_check ~= nil, ov_roles and ov_roles.final_check ~= nil),
        model_role = fc_role,
        toggle = function(cc)
          local cur = cc:roles().final_check or 'off'
          if cur ~= 'off' then
            last_fc_on = cur
            local ok, err = cc:set_final_check('off')
            if not ok then return false, err end
            return true, 'Final Check: OFF'
          end
          local candidates = { last_fc_on, 'critic_loop', 'critic', 'gate' }
          local first_err = nil
          for _, cand in ipairs(candidates) do
            if cand and cand ~= 'off' then
              local ok, err = cc:set_final_check(cand)
              if ok then
                return true, 'Final Check: ' .. cand
              end
              first_err = first_err or err
            end
          end
          return false, tostring(first_err or 'cannot enable Final Check') .. ' (press m to pick a model)'
        end,
        cycle = function(cc)
          local order = { 'off', 'critic', 'critic_loop', 'gate' }
          local cur = cc:roles().final_check or 'off'
          local idx = 1
          for i, v in ipairs(order) do
            if v == cur then idx = i break end
          end
          local last_err = nil
          for step = 1, #order do
            local cand = order[((idx + step - 1) % #order) + 1]
            local ok, err = cc:set_final_check(cand)
            if ok then
              return true, 'Final Check: ' .. cand
            end
            last_err = err
          end
          return false, tostring(last_err or 'cannot switch Final Check')
        end,
        reset = function(cc)
          cc:set_final_check(nil)
          return true, 'Final Check reset to config default (' .. tostring(cc:roles().final_check) .. ')'
        end,
      },
      {
        id = 'supervisor',
        label = 'Supervisor',
        on = r.supervisor == true,
        badge = r.supervisor and 'ON ' or 'OFF',
        detail = fmt_target(c, 'supervisor'),
        tag = src_tag(sr.supervisor ~= nil, ov_roles and ov_roles.supervisor ~= nil),
        model_role = 'supervisor',
        toggle = function(cc)
          local cur = cc:roles().supervisor == true
          local ok, err = cc:set_supervisor(not cur)
          if not ok then return false, tostring(err) .. ' (press m to pick a model)' end
          return true, 'Supervisor: ' .. (cc:roles().supervisor and 'ON' or 'OFF')
        end,
        reset = function(cc)
          cc:set_supervisor(nil)
          return true, 'Supervisor reset to config default'
        end,
      },
      {
        id = 'research',
        label = 'Research Mode',
        on = res.enabled == true,
        badge = res.enabled and 'ON ' or 'OFF',
        detail = string.format('granularity=%s%s', tostring(res.granularity or 'advisory'), res.multi_perspective_review and ' · multi-review' or ''),
        tag = src_tag(type(c.session.research) == 'table' and next(c.session.research) ~= nil, type(ov) == 'table' and type(ov.research) == 'table'),
        toggle = function(cc)
          local cur = cc:research().enabled == true
          local ok, err = cc:set_research({ enabled = not cur })
          if not ok then return false, err end
          local now_r = cc:research()
          return true, string.format('Research Mode: %s (granularity=%s)', now_r.enabled and 'ON' or 'OFF', tostring(now_r.granularity))
        end,
        cycle = function(cc)
          local cur_g = cc:research().granularity or 'advisory'
          local nxt = cycle_next(Research.GRANULARITIES, cur_g)
          local ok, err = cc:set_research({ granularity = nxt })
          if not ok then return false, err end
          return true, 'Research granularity: ' .. nxt
        end,
        reset = function(cc)
          cc:set_research({ reset = true })
          return true, 'Research Mode reset to config default'
        end,
      },
      {
        id = 'graph',
        label = 'Task Graph',
        on = gcfg.enabled == true,
        badge = gcfg.enabled and 'ON ' or 'OFF',
        detail = string.format('mode=%s · %s', tostring(gcfg.mode or 'auto'), fmt_target(c, 'task_director')),
        tag = src_tag(type(c.session.graph_cfg) == 'table' and next(c.session.graph_cfg) ~= nil, type(ov) == 'table' and type(ov.graph) == 'table'),
        model_role = 'task_director',
        toggle = function(cc)
          local cur = TaskDirector.graph_config(cc).enabled == true
          cc.session.graph_cfg = cc.session.graph_cfg or {}
          cc.session.graph_cfg.enabled = not cur
          if not cur and cc.session.graph_cfg.mode == 'off' then
            cc.session.graph_cfg.mode = 'auto'
          end
          cc.events:emit('graph', cc.graph_engine and cc.graph_engine:status() or nil)
          cc:save()
          local now_g = TaskDirector.graph_config(cc)
          return true, string.format('Task Graph: %s (mode=%s)', now_g.enabled and 'ON' or 'OFF', tostring(now_g.mode))
        end,
        cycle = function(cc)
          local cur_m = TaskDirector.graph_config(cc).mode or 'auto'
          local nxt = cycle_next(TaskDirector.MODES, cur_m)
          cc.session.graph_cfg = cc.session.graph_cfg or {}
          cc.session.graph_cfg.mode = nxt
          cc.session.graph_cfg.enabled = nxt ~= 'off'
          cc.events:emit('graph', cc.graph_engine and cc.graph_engine:status() or nil)
          cc:save()
          return true, 'Task Graph mode: ' .. nxt
        end,
        reset = function(cc)
          cc.session.graph_cfg = nil
          cc.events:emit('graph', cc.graph_engine and cc.graph_engine:status() or nil)
          cc:save()
          return true, 'Task Graph reset to config default'
        end,
      },
      {
        id = 'evidence_loop',
        label = 'Evidence Loop',
        on = el_on == true,
        badge = el_on and 'ON ' or 'OFF',
        detail = el_on and 'verify-driven retry & completion gate' or 'disabled',
        tag = src_tag(type(c.session.evidence_loop_enabled) == 'boolean', type(ov) == 'table' and type(ov.evidence_loop) == 'table'),
        toggle = function(cc)
          local cur = cc:evidence_loop_enabled()
          local ok, err = cc:set_evidence_loop(not cur)
          if not ok then return false, err end
          return true, 'Evidence Loop: ' .. (cc:evidence_loop_enabled() and 'ON' or 'OFF')
        end,
        reset = function(cc)
          cc:set_evidence_loop(nil)
          return true, 'Evidence Loop reset to config default (' .. (cc:evidence_loop_enabled() and 'ON' or 'OFF') .. ')'
        end,
      },

      -- 2. Execution & Safety (applies to all runtimes)
      { section = 'Execution & Safety (All Runtimes)' },
      {
        id = 'builder',
        label = builder_label,
        on = true,
        badge = 'RT ',
        detail = builder_detail,
        tag = src_tag(sr.builder_runtime ~= nil or sr.builder_model ~= nil or c.session.runtime ~= nil or c.session.model ~= nil, ov_roles and ov_roles.builder_runtime ~= nil),
        model_role = builder_model_role,
        toggle = function()
          return 'open_model', builder_model_role
        end,
        reset = function(cc)
          local ok, err = cc:reset_role_target(builder_model_role)
          if not ok then return false, err end
          return true, builder_label .. ' reset to config default: ' .. fmt_target(cc, builder_model_role)
        end,
      },
      {
        id = 'mode',
        label = 'Permission Mode',
        on = pmode ~= 'readonly',
        badge = pmode == 'readonly' and 'RO ' or 'MOD',
        detail = tostring(pmode),
        tag = src_tag(c.session.mode_explicit == true, false),
        toggle = function()
          return 'open_mode', nil
        end,
      },

      -- 3. Native Harness (Copilot inner loop only)
      { section = 'Native Harness (Copilot Only)' },
      {
        id = 'roles_preset',
        label = 'Roles Preset',
        on = r.preset ~= 'single',
        badge = r.preset ~= 'single' and 'ON ' or '1x ',
        detail = preset_detail,
        tag = src_tag(sr.preset ~= nil, ov_roles and ov_roles.preset ~= nil),
        model_role = nil,
        toggle = function(cc)
          local cur = cc:roles().preset or 'single'
          local nxt = cycle_next(Roles.ORDER, cur)
          local ok, err = cc:set_roles(nxt)
          if not ok then return false, err end
          cc:save()
          return true, 'Roles preset: ' .. nxt
        end,
        cycle = function(cc)
          local cur = cc:roles().preset or 'single'
          local nxt = cycle_next(Roles.ORDER, cur)
          local ok, err = cc:set_roles(nxt)
          if not ok then return false, err end
          cc:save()
          return true, 'Roles preset: ' .. nxt
        end,
        reset = function(cc)
          if type(cc.session.roles) == 'table' then
            cc.session.roles.preset = nil
          end
          cc.events:emit('roles', cc:roles())
          cc:save()
          return true, 'Roles preset reset to config default (' .. tostring(cc:roles().preset) .. ')'
        end,
      },
    }

    -- Child row of `Roles Preset`: shown ONLY when `advisor` / `full` preset is active
    if r.advisor then
      table.insert(items, {
        id = 'supervision',
        label = '  └ Supervision',
        on = true,
        badge = 'LVL',
        detail = tostring(r.supervision or 'standard') .. ' (advisor checkpoints)',
        tag = src_tag(sr.supervision ~= nil, ov_roles and ov_roles.supervision ~= nil),
        model_role = 'advisor',
        toggle = function(cc)
          local cur = cc:roles().supervision or 'standard'
          local nxt = cycle_next(Roles.SUPERVISION, cur)
          local ok, err = cc:set_supervision(nxt)
          if not ok then return false, err end
          return true, 'Advisor supervision: ' .. nxt
        end,
        cycle = function(cc)
          local cur = cc:roles().supervision or 'standard'
          local nxt = cycle_next(Roles.SUPERVISION, cur)
          local ok, err = cc:set_supervision(nxt)
          if not ok then return false, err end
          return true, 'Advisor supervision: ' .. nxt
        end,
        reset = function(cc)
          cc:set_supervision(nil)
          return true, 'Advisor supervision reset to config default'
        end,
      })
    end

    table.insert(items, {
      id = 'routing',
      label = 'Model Routing',
      on = rt_cfg.mode ~= 'disabled',
      badge = rt_cfg.mode ~= 'disabled' and 'ON ' or 'OFF',
      detail = tostring(rt_cfg.mode or 'disabled'),
      tag = src_tag(type(c.session.routing) == 'table' and next(c.session.routing) ~= nil, type(ov) == 'table' and type(ov.routing) == 'table'),
      toggle = function(cc)
        local cur = cc:routing().mode or 'disabled'
        local nxt = cur == 'disabled' and (last_route_on ~= 'disabled' and last_route_on or 'recommend') or 'disabled'
        local ok, err = cc:set_routing({ mode = nxt })
        if not ok then return false, err end
        return true, 'Model Routing: ' .. nxt
      end,
      cycle = function(cc)
        local cur = cc:routing().mode or 'disabled'
        local nxt = cycle_next(ModelRouter.MODES, cur)
        local ok, err = cc:set_routing({ mode = nxt })
        if not ok then return false, err end
        return true, 'Model Routing: ' .. nxt
      end,
      reset = function(cc)
        cc:set_routing({ reset = true })
        return true, 'Model Routing reset to config default (' .. tostring(cc:routing().mode) .. ')'
      end,
    })

    table.insert(items, {
      id = 'harness',
      label = 'Harness Profile',
      on = true,
      badge = 'CFG',
      detail = tostring(hprof) .. (ext_builder and not r.lead and ' (Copilot only)' or ''),
      tag = src_tag(c.session.harness_profile ~= nil, type(ov) == 'table' and type(ov.harness) == 'table'),
      toggle = function(cc)
        local cur = cc:harness_profile()
        local nxt = cycle_next(Harness.PROFILES, cur)
        local ok, err = cc:set_harness(nxt, { reset_features = true })
        if not ok then return false, err end
        return true, 'Harness profile: ' .. nxt
      end,
      cycle = function(cc)
        local cur = cc:harness_profile()
        local nxt = cycle_next(Harness.PROFILES, cur)
        local ok, err = cc:set_harness(nxt, { reset_features = true })
        if not ok then return false, err end
        return true, 'Harness profile: ' .. nxt
      end,
      reset = function(cc)
        cc:set_harness(nil, { reset_features = true })
        return true, 'Harness profile reset to config default (' .. cc:harness_profile() .. ')'
      end,
    })

    -- 4. Tools & Extensions
    table.insert(items, { section = 'Tools & Extensions' })
    table.insert(items, {
      id = 'plotscope',
      label = 'PlotScope (#viz)',
      on = plot_on == true,
      badge = plot_on and 'ON ' or 'OFF',
      detail = plot_on and 'enabled' or 'disabled',
      tag = src_tag(type(c.session.plotscope_enabled) == 'boolean', false),
      toggle = function(cc)
        local cur = PlotScope.enabled(cc.config, cc.session) == true
        cc.session.plotscope_enabled = not cur
        cc:save()
        return true, 'PlotScope (#viz): ' .. (cc.session.plotscope_enabled and 'ON' or 'OFF')
      end,
      reset = function(cc)
        cc.session.plotscope_enabled = nil
        cc:save()
        return true, 'PlotScope reset to config default'
      end,
    })

    return items
  end

  local function draw()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local prev_id = nil
    if win and vim.api.nvim_win_is_valid(win) then
      local cur_l = vim.api.nvim_win_get_cursor(win)[1]
      prev_id = row_map[cur_l] and row_map[cur_l].id or nil
    end

    local c = current_ctrl()
    local ov = Overlay.get()
    local ws = (c.ws and c.ws.root) and vim.fn.fnamemodify(c.ws.root, ':~') or ''
    local ov_str = ov and ('Overlay: ' .. ov.display_path) or 'Overlay: inactive'

    local lines = {
      string.format('Coagent Settings  ·  %s  ·  %s', ws, ov_str),
      '<CR>/<Space> toggle  c/<Tab> cycle mode  m model  d reset  D reset all L4  R refresh  q close',
    }
    local hls = {
      { row = 0, col = 0, end_col = #lines[1], hl = 'CoagentUser' },
      { row = 1, col = 0, end_col = #lines[2], hl = 'CoagentDim' },
    }
    row_map = {}
    item_lines = {}
    local target_line = nil

    local items = build_items(c)
    for _, it in ipairs(items) do
      if it.section then
        table.insert(lines, '')
        local sec_line = '── ' .. it.section .. ' '
        table.insert(lines, sec_line)
        table.insert(hls, { row = #lines - 1, col = 0, end_col = #sec_line, hl = 'CoagentSummary' })
      else
        local badge_str = '[' .. it.badge .. ']'
        local tag_str = (it.tag and it.tag ~= '') and ('  ' .. it.tag) or ''
        local pad = math.max(1, 20 - vim.fn.strdisplaywidth(it.label))
        local line = '  ' .. it.label .. string.rep(' ', pad) .. ' ' .. badge_str .. '  ' .. it.detail .. tag_str
        table.insert(lines, line)
        local ridx = #lines
        row_map[ridx] = it
        table.insert(item_lines, ridx)
        if prev_id and it.id == prev_id then
          target_line = ridx
        end

        local bstart = line:find(badge_str, 1, true)
        if bstart then
          local bhl = it.badge == 'ON ' and 'CoagentOk'
            or (it.badge == 'OFF' and 'CoagentDim'
              or (it.badge == 'RO ' and 'CoagentWarn' or 'CoagentInfo'))
          table.insert(hls, { row = ridx - 1, col = bstart - 1, end_col = bstart - 1 + #badge_str, hl = bhl })
        end
        if tag_str ~= '' then
          local tstart = line:find(it.tag, 1, true)
          if tstart then
            table.insert(hls, { row = ridx - 1, col = tstart - 1, end_col = tstart - 1 + #it.tag, hl = 'CoagentKey' })
          end
        end
      end
    end

    table.insert(lines, '')
    if last_msg then
      local prefix = last_msg.level == 'error' and '✗ ' or (last_msg.level == 'warn' and '⚠ ' or '✓ ')
      local msg_line = '  ' .. prefix .. last_msg.text
      table.insert(lines, msg_line)
      local mhl = last_msg.level == 'error' and 'CoagentError'
        or (last_msg.level == 'warn' and 'CoagentWarn' or 'CoagentOk')
      table.insert(hls, { row = #lines - 1, col = 0, end_col = #msg_line, hl = mhl })
    end
    local foot = '  Changes apply to this session (L4) only; settings_file & L3 Overlay are untouched.'
    table.insert(lines, foot)
    table.insert(hls, { row = #lines - 1, col = 0, end_col = #foot, hl = 'CoagentDim' })

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, h in ipairs(hls) do
      local ltxt = lines[h.row + 1] or ''
      local ec = math.min(h.end_col, #ltxt)
      if ec > h.col then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, h.row, h.col, { end_row = h.row, end_col = ec, hl_group = h.hl })
      end
    end

    -- Auto-adjust window height when child rows (e.g. Supervision) appear/disappear
    if win and vim.api.nvim_win_is_valid(win) then
      local desired_h = math.min(math.max(vim.o.lines - 6, 8), #lines + 1)
      local cfg = vim.api.nvim_win_get_config(win)
      if cfg and cfg.height ~= desired_h then
        pcall(vim.api.nvim_win_set_config, win, {
          relative = 'editor',
          row = math.max(0, math.floor((vim.o.lines - desired_h) / 2) - 1),
          col = cfg.col,
          width = cfg.width,
          height = desired_h,
        })
      end
      if target_line then
        pcall(vim.api.nvim_win_set_cursor, win, { target_line, 0 })
      end
    end
  end

  draw()

  local line_count = vim.api.nvim_buf_line_count(buf)
  local width = math.min(math.max(vim.o.columns - 6, 40), 98)
  local height = math.min(math.max(vim.o.lines - 6, 8), line_count + 1)
  win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = 'rounded',
    style = 'minimal',
    title = ' Coagent Settings ',
    title_pos = 'center',
  })
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].wrap = false
  active_win = win
  active_redraw = draw

  if item_lines[1] then
    pcall(vim.api.nvim_win_set_cursor, win, { item_lines[1], 0 })
  end

  local function close()
    if active_win == win then
      active_win = nil
      active_redraw = nil
    end
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      if active_win == win then
        active_win = nil
        active_redraw = nil
      end
    end,
  })

  local function current_item()
    if not (win and vim.api.nvim_win_is_valid(win)) then
      return nil
    end
    local l = vim.api.nvim_win_get_cursor(win)[1]
    return row_map[l]
  end

  local function run_action(kind, explicit_item)
    local it = explicit_item or current_item()
    if not it then
      return false
    end
    local c = check_mutable()
    if not c then
      draw()
      return false
    end
    if kind == 'model' then
      local role = it.model_role
      if type(opts.open_model) == 'function' then
        opts.open_model(role, function()
          if vim.api.nvim_buf_is_valid(buf) then
            last_msg = { level = 'ok', text = vim.trim(it.label) .. ' model updated' }
            draw()
          end
          notify_change()
        end)
        return true
      end
      last_msg = { level = 'info', text = 'Use :CoagentModel ' .. tostring(role or '') }
      draw()
      return false
    end
    local fn = it[kind]
    if type(fn) ~= 'function' then
      if kind == 'cycle' and type(it.toggle) == 'function' then
        fn = it.toggle
      else
        last_msg = { level = 'info', text = vim.trim(it.label) .. ': no ' .. kind .. ' action' }
        draw()
        return false
      end
    end
    local ok, msg = fn(c)
    if ok == 'open_model' then
      if type(opts.open_model) == 'function' then
        opts.open_model(msg, function()
          if vim.api.nvim_buf_is_valid(buf) then
            last_msg = { level = 'ok', text = vim.trim(it.label) .. ' updated' }
            draw()
          end
          notify_change()
        end)
        return true
      end
      return false
    elseif ok == 'open_mode' then
      if type(opts.open_mode) == 'function' then
        opts.open_mode(function()
          if vim.api.nvim_buf_is_valid(buf) then
            last_msg = { level = 'ok', text = 'Permission mode: ' .. tostring(current_ctrl().permissions.mode) }
            draw()
          end
          notify_change()
        end)
        return true
      end
      return false
    end
    if ok then
      last_msg = { level = 'ok', text = tostring(msg or (vim.trim(it.label) .. ' updated')) }
      draw()
      notify_change()
      return true
    else
      last_msg = { level = 'warn', text = tostring(msg or 'action refused') }
      draw()
      return false
    end
  end

  local function reset_all_l4()
    local c = check_mutable()
    if not c then
      draw()
      return false
    end
    c:set_director({ reset = true })
    c:set_supervisor(nil)
    c:set_final_check(nil)
    c:set_research({ reset = true })
    c.session.graph_cfg = nil
    c:set_evidence_loop(nil)
    c:set_routing({ reset = true })
    c.session.plotscope_enabled = nil
    c:set_supervision(nil)
    c:set_harness(nil, { reset_features = true })
    if type(c.session.roles) == 'table' then
      c.session.roles.preset = nil
    end
    c.session.runtime = nil
    for _, rname in ipairs({ 'builder', 'critic', 'gate', 'supervisor', 'prompt_director', 'task_director' }) do
      c:reset_role_target(rname)
    end
    c.events:emit('runtime', c:runtime_id())
    c.events:emit('roles', c:roles())
    c.events:emit('graph', c.graph_engine and c.graph_engine:status() or nil)
    c:save()
    last_msg = { level = 'ok', text = 'All session (L4) feature & model overrides reset to L0–L3 defaults' }
    draw()
    notify_change()
    return true
  end

  local function move(delta)
    if #item_lines == 0 or not (win and vim.api.nvim_win_is_valid(win)) then
      return
    end
    local cur_l = vim.api.nvim_win_get_cursor(win)[1]
    local idx = 1
    for i, l in ipairs(item_lines) do
      if l == cur_l then
        idx = i
        break
      elseif l > cur_l then
        idx = delta > 0 and (i - 1) or i
        break
      else
        idx = i
      end
    end
    local next_idx = ((idx - 1 + delta) % #item_lines) + 1
    pcall(vim.api.nvim_win_set_cursor, win, { item_lines[next_idx], 0 })
  end

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true })
  end

  map('q', close)
  map('<Esc>', close)
  map('R', function()
    last_msg = { level = 'info', text = 'Refreshed' }
    draw()
  end)
  map('j', function() move(1) end)
  map('<Down>', function() move(1) end)
  map('k', function() move(-1) end)
  map('<Up>', function() move(-1) end)
  map('<CR>', function() run_action('toggle') end)
  map('<Space>', function() run_action('toggle') end)
  map('c', function() run_action('cycle') end)
  map('<Tab>', function() run_action('cycle') end)
  map('m', function() run_action('model') end)
  map('d', function() run_action('reset') end)
  map('D', reset_all_l4)

  return {
    buf = buf,
    win = win,
    close = close,
    redraw = draw,
    trigger = function(item_id, kind)
      for l, it in pairs(row_map) do
        if it.id == item_id then
          pcall(vim.api.nvim_win_set_cursor, win, { l, 0 })
          return run_action(kind or 'toggle', it)
        end
      end
      return false
    end,
    reset_all = reset_all_l4,
  }
end

return M
