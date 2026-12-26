-- Headless reproducible evaluation runner for coagent.nvim.
-- Usage:
--   make eval                          # deterministic mock mode (default, CI-safe)
--   EVAL_OUT_DIR=/tmp/out make eval    # write results.json and report.md
--   EVAL_CONDITIONS=Baseline,E make eval
--   EVAL_TASKS=reuse_capability,context_restore make eval
--   EVAL_MODE=live make eval           # opt-in live CopilotChat evaluation (not CI)
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)
vim.opt.swapfile = false
vim.opt.shadafile = 'NONE'

for _, name in ipairs({ 'plenary.nvim', 'CopilotChat.nvim' }) do
  local path = root .. '/.dependencies/' .. name
  if vim.fn.isdirectory(path) == 1 then
    vim.opt.runtimepath:append(path)
  end
end

local state = vim.fn.tempname()
vim.fn.mkdir(state, 'p')
vim.env.XDG_STATE_HOME = state
vim.env.XDG_DATA_HOME = state

local function split_env(name)
  local v = vim.env[name]
  if not v or vim.trim(v) == '' then
    return nil
  end
  local out = {}
  for part in v:gmatch('[^,]+') do
    part = vim.trim(part)
    if part ~= '' then
      table.insert(out, part)
    end
  end
  return #out > 0 and out or nil
end

local Eval = require('coagent.eval')
local mode = vim.env.EVAL_MODE == 'live' and 'live' or 'mock'
local suite = (vim.env.EVAL_SUITE or 'extension'):lower()
local out_dir = vim.env.EVAL_OUT_DIR
if not out_dir or vim.trim(out_dir) == '' then
  out_dir = nil
end

local max_credits = tonumber(vim.env.EVAL_MAX_CREDITS)
local workflow_mode = vim.env.EVAL_WORKFLOW_MODE
if not workflow_mode or vim.trim(workflow_mode) == '' then
  workflow_mode = nil
end
local branch_workflow_mode = vim.env.EVAL_BRANCH_WORKFLOW_MODE
if not branch_workflow_mode or vim.trim(branch_workflow_mode) == '' then
  branch_workflow_mode = nil
end

local is_exec_routing = (suite == 'execution' or suite == 'execution_routing')
local is_graph = (suite == 'graph' or suite == 'graph_loop')
local is_consolidation = (suite == 'consolidation')
local is_orchestration = (suite == 'orchestration' or suite == 'runtime')
local run_fn = is_orchestration and Eval.run_orchestration_comparison
  or (is_consolidation and Eval.run_consolidation_comparison
    or (is_graph and Eval.run_graph_comparison
      or (is_exec_routing and Eval.run_execution_routing_comparison
        or (suite == 'routing' and Eval.run_routing_comparison
          or (suite == 'research' and Eval.run_research_comparison
            or (suite == 'director' and Eval.run_director_comparison or Eval.run))))))
local report = run_fn({
  mode = mode,
  preset = vim.env.EVAL_PRESET,
  workflow_mode = workflow_mode,
  branch_workflow_mode = branch_workflow_mode,
  conditions = split_env('EVAL_CONDITIONS'),
  tasks = split_env('EVAL_TASKS'),
  max_credits = max_credits,
  est_output_tokens = tonumber(vim.env.EVAL_EST_OUTPUT_TOKENS),
  out_dir = out_dir,
  model = vim.env.EVAL_MODEL,
  strong_model = vim.env.EVAL_STRONG_MODEL,
  cheap_model = vim.env.EVAL_CHEAP_MODEL,
})

local md = is_orchestration and require('coagent.eval.orchestration').format_markdown(report)
  or (is_consolidation and require('coagent.eval.consolidation').format_markdown(report)
    or (is_graph and require('coagent.eval.graph_loop').format_markdown(report)
      or (is_exec_routing and require('coagent.eval.execution_routing').format_markdown(report)
        or (suite == 'routing' and require('coagent.eval.routing').format_markdown(report) or Eval.format_markdown(report)))))
io.stdout:write(md)
if out_dir then
  io.stdout:write(string.format('\nWrote %s/results.json and %s/report.md\n', out_dir, out_dir))
end
vim.cmd('qall!')
