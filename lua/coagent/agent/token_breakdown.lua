--- Context window & token breakdown computation.
--- Breaks down the active context window into:
---   - User prompts
---   - Assistant output (text + tool calls)
---   - Tool outputs
---   - Compact summary (if compacted)
---   - Harness: System prompt, Built-in tools, MCP tools, Skills, Memory/Ledger
---   - Autocompact buffer & Free space
--- Plus API-reported prompt cache breakdown (cached read, cache write, uncached
--- input, model output, hit rate) for both the last request and session totals.
local Context = require('coagent.agent.context')
local ContextManager = require('coagent.agent.context_manager')
local Harness = require('coagent.agent.harness')
local Prompt = require('coagent.agent.prompt')
local Usage = require('coagent.agent.usage')

local M = {}

local CHARS_PER_TOKEN = 3.5

---@param text string?
---@return integer
local function est_str(text)
  if type(text) ~= 'string' or text == '' then
    return 0
  end
  return math.ceil(#text / CHARS_PER_TOKEN)
end

---@param msg table
---@return integer
local function est_msg(msg)
  local chars = #(msg.content or '') + 16
  for _, img in ipairs(type(msg.images) == 'table' and msg.images or {}) do
    chars = chars + (tonumber(img.tokens) or 1000) * CHARS_PER_TOKEN
  end
  for _, tc in ipairs(msg.tool_calls or {}) do
    chars = chars + #(tc.arguments or '') + #(tc.name or '') + 16
  end
  return math.ceil(chars / CHARS_PER_TOKEN)
end

--- Extract an XML-like tagged block (`<tag>...</tag>`) from `text`, returning
--- the extracted content and the remaining text with that block removed.
---@param text string
---@param tag string
---@return string extracted, string rest
local function extract_block(text, tag)
  local pat = '<' .. tag .. '[^>]*>.-</' .. tag .. '>'
  local found = {}
  local rest = text:gsub(pat, function(m)
    table.insert(found, m)
    return ''
  end)
  return table.concat(found, '\n'), rest
end

--- Build the system prompt and active tool list that the controller would send
--- on its next request (or reuse `ctrl.task.system_prompt` when active).
---@param ctrl Coagent.Controller
---@return string system_prompt, table[] schemas, table hfeatures
local function active_harness_payload(ctrl)
  local mode = ctrl.permissions:effective_mode()
  local planning = ctrl.task and ctrl.task.planning and true or false
  local hfeatures = Harness.features(ctrl.config, ctrl.session)
  local roles = ctrl:roles()

  local system_prompt = ctrl.task and ctrl.task.system_prompt or nil
  if not system_prompt then
    local skills_section
    if hfeatures.skills and ctrl.skills then
      local ok, sec = pcall(ctrl.skills.prompt_section, ctrl.skills)
      if ok and type(sec) == 'string' and sec ~= '' then
        skills_section = sec
      end
    end
    local prompt_opts = {
      root = ctrl.ws.root,
      mode = mode,
      plan = planning,
      instruction_files = ctrl.config.instruction_files,
      instructions_override = (ctrl.config.instructions or {}).override,
      skills = skills_section,
      monitor = hfeatures.experiments and require('coagent.agent.monitor').enabled(ctrl.config) and require('coagent.agent.monitor').cfg(ctrl.config) or nil,
      lead = roles.lead and not (ctrl.task and (ctrl.task.strong or ctrl.task.model_override)),
      lead_hands = roles.lead_hands,
      lead_roles = roles,
      todo = not planning and hfeatures.todo and require('coagent.agent.todo').enabled(ctrl.config),
      features = hfeatures,
      config = ctrl.config,
      terminal = ctrl:attached_terminal(),
    }
    system_prompt = hfeatures.prompt_style == 'compact' and Prompt.build_minimal(prompt_opts) or Prompt.build(prompt_opts)
  end

  local raw_schemas = ctrl.registry:schemas(function(kind)
    return ctrl.permissions:offers(kind)
  end, ctrl.config, { session = ctrl.session, root = ctrl.ws and ctrl.ws.root })

  local active_schemas = {}
  for _, s in ipairs(raw_schemas) do
    local keep = true
    if s.name == 'explore' and not roles.explorer then
      keep = false
    elseif s.name == 'use_skill' and not (hfeatures.skills and ctrl.skills and ctrl.task and ctrl.task.skills_section) then
      -- When idle (no task), include use_skill if skills feature is on and skills exist
      if ctrl.task then
        keep = false
      elseif not hfeatures.skills then
        keep = false
      end
    elseif s.name == 'loop_control' and not (ctrl.loop and ctrl.loop:active()) then
      keep = false
    elseif s.name == 'worker' and not roles.lead then
      keep = false
    elseif s.name == 'task_board' and not (roles.lead and require('coagent.agent.task_board').enabled(ctrl.config)) then
      keep = false
    elseif s.name == 'ledger' and not (ctrl.ledger and ctrl.ledger:enabled()) then
      keep = false
    end
    if keep then
      local tool = ctrl.registry:get(s.name)
      if tool and not Harness.allows_tool(s.name, tool.kind, mode, ctrl.config, {
        session = ctrl.session,
        planning = planning,
        lead = roles.lead,
        explorer = roles.explorer,
        loop = ctrl.loop and ctrl.loop:active() or false,
      }) then
        keep = false
      end
      if keep and tool and ctrl._lead_may_use and not ctrl:_lead_may_use(tool) then
        keep = false
      end
    end
    if keep then
      table.insert(active_schemas, s)
    end
  end

  return system_prompt or '', active_schemas, hfeatures
end

--- Build a normalized cache summary from a usage table (`session.usage` or `session.usage_totals`).
---@param u table?
---@param is_totals boolean?
---@return table
local function cache_summary(u, is_totals)
  if type(u) ~= 'table' then
    return { available = false }
  end
  local input = tonumber(u.input_tokens)
  local output = tonumber(u.output_tokens)
  local total = tonumber(is_totals and u.tokens or u.total_tokens) or 0
  if not input and not output then
    return {
      available = false,
      total_tokens = total,
      requests = is_totals and (tonumber(u.requests) or 0) or nil,
    }
  end
  input = input or 0
  output = output or 0
  local cached = tonumber(u.cached_tokens) or 0
  local write = tonumber(u.cache_write_tokens) or 0
  local reasoning = tonumber(u.reasoning_tokens) or 0
  local uncached = math.max(0, input - cached - write)
  local hit_pct = input > 0 and (cached / input * 100) or 0
  return {
    available = true,
    requests = is_totals and (tonumber(u.requests) or 0) or 1,
    input_tokens = input,
    cached_tokens = cached,
    cache_write_tokens = write,
    uncached_input = uncached,
    output_tokens = output,
    reasoning_tokens = reasoning,
    total_tokens = total > 0 and total or (input + output),
    hit_pct = hit_pct,
    billed_equivalent = is_totals and math.floor(Usage.budget_tokens(u, 'billed_equivalent') + 0.5)
      or math.floor(uncached + write + output + 0.1 * cached + 0.5),
  }
end

--- Compute a full context-window & prompt-cache breakdown for `ctrl`.
---@param ctrl Coagent.Controller
---@return table
function M.compute(ctrl)
  local model = ctrl:active_model()
  local session = ctrl.session
  local ctx = session.context or {}
  local window = (tonumber(ctx.max) and ctx.max > 0) and ctx.max or ctrl:_max_tokens(model)
  local budget = (tonumber(ctx.budget) and ctx.budget > 0) and ctx.budget or ctrl:_budget(model)
  local sys_prompt, schemas, hfeatures = active_harness_payload(ctrl)

  -- Split system prompt into core prompt, <skills>, and <project_notes> (AGENTS.md)
  local skills_txt, rem1 = extract_block(sys_prompt, 'skills')
  local notes_txt, core_txt = extract_block(rem1, 'project_notes')

  local tok_sys_prompt = est_str(core_txt)
  local tok_skills = est_str(skills_txt)
  local tok_memory = est_str(notes_txt)

  -- Split active tool schemas into built-in vs MCP tools
  local tok_builtin_tools, builtin_count = 0, 0
  local tok_mcp_tools, mcp_count = 0, 0
  for _, s in ipairs(schemas) do
    local tool = ctrl.registry:get(s.name)
    local ok_j, enc = pcall(vim.json.encode, s)
    local t = ok_j and est_str(enc) or 0
    if tool and tool.mcp then
      tok_mcp_tools = tok_mcp_tools + t
      mcp_count = mcp_count + 1
    else
      tok_builtin_tools = tok_builtin_tools + t
      builtin_count = builtin_count + 1
    end
  end

  -- Project active conversation messages (reflecting /compact summary & context_ops)
  local projected = ContextManager.project(session.messages or {}, session.compact_summary, session.context_ops)
  local tok_user = 0
  local tok_assistant = 0
  local tok_tool = 0
  local tok_summary = 0
  local tok_harness_notes = 0
  local user_count, assistant_count, tool_count = 0, 0, 0

  for _, m in ipairs(projected) do
    local t = est_msg(m)
    local c = type(m.content) == 'string' and m.content or ''
    if m.role == 'tool' then
      tok_tool = tok_tool + t
      tool_count = tool_count + 1
    elseif m.role == 'assistant' then
      tok_assistant = tok_assistant + t
      assistant_count = assistant_count + 1
    elseif m.role == 'user' then
      if
        m.summary
        or vim.startswith(c, '[Context note: the earlier conversation was summarized')
        or (Context.SUMMARY_PREFIX and vim.startswith(c, Context.SUMMARY_PREFIX))
      then
        tok_summary = tok_summary + t
      elseif c:find('<project_ledger', 1, true) then
        tok_memory = tok_memory + t
      elseif m.injected and vim.startswith(c, '[Harness updated (') then
        tok_harness_notes = tok_harness_notes + t
      else
        tok_user = tok_user + t
        user_count = user_count + 1
      end
    end
  end

  local raw_messages = tok_user + tok_assistant + tok_tool + tok_summary
  local raw_harness = tok_sys_prompt + tok_builtin_tools + tok_mcp_tools + tok_skills + tok_memory + tok_harness_notes
  local raw_total = raw_messages + raw_harness

  -- Calibrate per-segment estimates to API-reported input_tokens when available
  -- on the latest request (and not stale after a manual compaction).
  local last_cache = cache_summary(session.usage, false)
  local session_cache = cache_summary(session.usage_totals, true)
  local reported_input = nil
  if ctx.reported and last_cache.available and (last_cache.input_tokens or 0) > 0 then
    reported_input = last_cache.input_tokens
  elseif ctx.reported and tonumber(ctx.reported) and tonumber(ctx.reported) > 0 and not last_cache.available then
    reported_input = tonumber(ctx.reported)
  end

  local calibrated = false
  local scale = 1.0
  if reported_input and reported_input > 0 and raw_total > 0 then
    scale = reported_input / raw_total
    calibrated = true
  end

  local function scaled(v)
    if v <= 0 then
      return 0
    end
    return math.max(1, math.floor(v * scale + 0.5))
  end

  local seg = {
    user_prompts = scaled(tok_user),
    assistant_output = scaled(tok_assistant),
    tool_outputs = scaled(tok_tool),
    compact_summary = scaled(tok_summary),
    system_prompt = scaled(tok_sys_prompt + tok_harness_notes),
    builtin_tools = scaled(tok_builtin_tools),
    mcp_tools = scaled(tok_mcp_tools),
    skills = scaled(tok_skills),
    memory_files = scaled(tok_memory),
  }

  local messages_total = seg.user_prompts + seg.assistant_output + seg.tool_outputs + seg.compact_summary
  local harness_total = seg.system_prompt + seg.builtin_tools + seg.mcp_tools + seg.skills + seg.memory_files
  local used_total = messages_total + harness_total

  local buffer = math.max(0, window - budget)
  if used_total + buffer > window then
    buffer = math.max(0, window - used_total)
  end
  local free_space = math.max(0, window - used_total - buffer)

  local pct = function(n)
    return window > 0 and (n / window * 100) or 0
  end

  return {
    model = model,
    harness_profile = ctrl:harness_profile(),
    prompt_style = hfeatures.prompt_style,
    window = window,
    budget = budget,
    used = used_total,
    used_pct = pct(used_total),
    calibrated = calibrated,
    raw_estimate = raw_total,
    reported_input = reported_input,
    full_session_estimate = Context.estimate(session.messages or {}, sys_prompt),
    elided = ctx.elided or 0,
    dropped = ctx.dropped or 0,
    messages_total = messages_total,
    messages_pct = pct(messages_total),
    harness_total = harness_total,
    harness_pct = pct(harness_total),
    buffer = buffer,
    buffer_pct = pct(buffer),
    free = free_space,
    free_pct = pct(free_space),
    counts = {
      user = user_count,
      assistant = assistant_count,
      tool = tool_count,
      builtin_tools = builtin_count,
      mcp_tools = mcp_count,
    },
    segments = seg,
    cache = {
      last = last_cache,
      session = session_cache,
    },
  }
end

return M
