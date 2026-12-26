--- Comprehensive test suite for Runtime-Agnostic Research & Development Orchestration.
--- Runs 100% offline in CI without Codex or Antigravity binaries installed.
local util = require('coagent.core.util')
local Runtime = require('coagent.runtime')
local Codex = require('coagent.runtime.codex')
local Antigravity = require('coagent.runtime.antigravity')
local ClaudeCode = require('coagent.runtime.claude_code')
local MockRuntime = require('coagent.runtime.mock')
local MockBackend = require('coagent.backend.mock')
local TaskGraph = require('coagent.agent.task_graph')
local EvidenceLoop = require('coagent.agent.evidence_loop')
local RL = require('coagent.agent.research_ledger')
local Experiments = require('coagent.agent.experiments')
local RepoIntel = require('coagent.agent.repo_intel')
local RoutingLedger = require('coagent.agent.routing_ledger')
local ExecutionRouter = require('coagent.agent.execution_router')
local Session = require('coagent.agent.session')
local Workspace = require('coagent.tools.workspace')
local OrchEval = require('coagent.eval.orchestration')

local function make_temp_git_repo(files)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  for rel, content in pairs(files or {}) do
    local p = root .. '/' .. rel
    vim.fn.mkdir(vim.fs.dirname(p), 'p')
    util.write_file(p, content)
  end
  vim.system({ 'git', 'init', '-q' }, { cwd = root }):wait(5000)
  vim.system({ 'git', 'config', 'user.email', 'test@example.com' }, { cwd = root }):wait(5000)
  vim.system({ 'git', 'config', 'user.name', 'Test User' }, { cwd = root }):wait(5000)
  vim.system({ 'git', 'add', '-A' }, { cwd = root }):wait(5000)
  vim.system({ 'git', 'commit', '-q', '-m', 'init' }, { cwd = root }):wait(5000)
  return vim.uv.fs_realpath(root) or root
end

local function make_inmemory_transport(responder)
  local on_line_cb, on_exit_cb, on_err_cb
  local sent = {}
  local killed = false
  local tr = {}
  function tr.send(msg)
    table.insert(sent, msg)
    if responder then
      vim.schedule(function()
        if not killed then
          responder(msg, tr)
        end
      end)
    end
    return true
  end
  function tr.emit_line(tbl_or_str)
    if killed then return end
    local s = type(tbl_or_str) == 'table' and vim.json.encode(tbl_or_str) or tostring(tbl_or_str)
    if on_line_cb then on_line_cb(s) end
  end
  function tr.emit_stderr(s)
    if on_err_cb then on_err_cb(s) end
  end
  function tr.emit_exit(code)
    if on_exit_cb then on_exit_cb(code, 0) end
  end
  function tr.on_line(fn) on_line_cb = fn end
  function tr.on_stderr(fn) on_err_cb = fn end
  function tr.on_exit(fn) on_exit_cb = fn end
  function tr.close_stdin() end
  function tr.kill() killed = true end
  tr.sent = sent
  return tr
end

describe('Runtime-Agnostic Orchestration Platform', function()
  local agent

  before_each(function()
    agent = require('coagent')
    agent._reset()
    Codex._clear_probe_cache()
    Antigravity._clear_probe_cache()
  end)

  after_each(function()
    Runtime.unregister('test_ext_a')
    Runtime.unregister('test_ext_b')
    Runtime.unregister('test_no_ro')
    agent._reset()
  end)

  describe('Phase 1 & 10: Runtime Registry, Policy, Context Packet, and Workspace Observation', function()
    it('registers built-in runtimes and keeps claude_code strictly held', function()
      local ids = vim.tbl_map(function(r) return r.id end, Runtime.list())
      assert.is_true(vim.tbl_contains(ids, 'native'))
      assert.is_true(vim.tbl_contains(ids, 'codex'))
      assert.is_true(vim.tbl_contains(ids, 'antigravity'))
      assert.is_true(vim.tbl_contains(ids, 'claude_code'))

      assert.is_true(ClaudeCode.held)
      local ok_avail = ClaudeCode.available({})
      assert.is_false(ok_avail)

      local ok_pol, perr = Runtime.check_policy('claude_code', {})
      assert.is_false(ok_pol)
      assert.truthy(perr:match('held'))

      local done_res
      ClaudeCode.start({ prompt = 'hi' }, {}, {
        on_done = function(r) done_res = r end,
      })
      vim.wait(200, function() return done_res ~= nil end, 10)
      assert.is_not_nil(done_res)
      assert.are.equal('failed', done_res.status)
    end)

    it('enforces allowed_runtimes allowlist and refuses readonly on non-readonly-capable runtimes', function()
      local no_ro = MockRuntime.new({
        id = 'test_no_ro',
        capabilities = {
          streaming = true,
          readonly_enforcement = false,
        },
      })
      Runtime.register(no_ro)

      local ok1, err1 = Runtime.check_policy('test_no_ro', {
        runtime = { allowed_runtimes = { 'codex' } },
      })
      assert.is_false(ok1)
      assert.truthy(err1:match('allowed_runtimes'))

      local ok2, err2 = Runtime.check_policy('test_no_ro', {}, { readonly = true })
      assert.is_false(ok2)
      assert.truthy(err2:match('readonly'))

      local ok3 = Runtime.check_policy('test_no_ro', {}, { readonly = false })
      assert.is_true(ok3)
    end)

    it('preserves unknown usage as nil/unknown=true and never fabricates 0', function()
      local res = Runtime.normalize_result({ status = 'completed', text = 'done' }, 'codex')
      assert.is_true(res.usage.unknown)
      assert.is_nil(res.usage.input_tokens)
      assert.is_nil(res.usage.output_tokens)
      assert.is_nil(res.usage.total_tokens)
      assert.is_true(res.self_reported_only)

      local res_known = Runtime.normalize_result({
        status = 'completed',
        text = 'done',
        usage = { input_tokens = 120, output_tokens = 30 },
      }, 'codex')
      assert.is_false(res_known.usage.unknown)
      assert.are.equal(120, res_known.usage.input_tokens)
      assert.are.equal(30, res_known.usage.output_tokens)
      assert.are.equal(150, res_known.usage.total_tokens)
    end)

    it('builds bounded redacted context packets and observes workspace diffs objectively', function()
      local root = make_temp_git_repo({ ['a.lua'] = 'return 1\n' })
      local ws = Workspace.new(root)
      local before = Runtime.snapshot_workspace_files(ws)
      util.write_file(root .. '/a.lua', 'return 2\n')
      util.write_file(root .. '/b.lua', 'return 3\n')
      local after = Runtime.snapshot_workspace_files(ws)
      local diff = Runtime.diff_workspace_snapshots(before, after)
      assert.are.same({ 'a.lua' }, diff.changed)
      assert.are.same({ 'b.lua' }, diff.added)
      assert.are.same({ 'a.lua', 'b.lua' }, diff.all)

      local packet = Runtime.build_context_packet({ config = { runtime = { max_context_bytes = 2000 } } },
        'Fix auth with token ghp_1234567890abcdef1234567890abcdef1234', { readonly = true })
      assert.is_true(packet.redacted)
      assert.is_nil(packet.prompt:find('ghp_1234567890', 1, true))
      assert.truthy(packet.prompt:find('STRICT READ-ONLY', 1, true))
    end)
  end)

  describe('Phase 2: Codex App Server Adapter (JSON-RPC 2.0 Fixture)', function()
    it('completes initialize -> thread/start -> turn/start -> streaming -> approval -> usage -> turn/completed', function()
      local approval_seen = nil
      local deltas = {}
      local done_res = nil
      local tr_ref

      local cfg = {
        runtime = {
          codex = {
            enabled = true,
            transport_factory = function()
              tr_ref = make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ id = msg.id, result = { serverInfo = { version = 'codex-0.99' } } })
                elseif msg.method == 'thread/start' then
                  tr.emit_line({ id = msg.id, result = { thread = { id = 'thr-1', model = 'gpt-5-codex' } } })
                elseif msg.method == 'turn/start' then
                  tr.emit_line({ id = msg.id, result = { turn = { id = 'turn-1' } } })
                  tr.emit_line({ method = 'item/agentMessage/delta', params = { delta = 'Hello ' } })
                  -- Server reverse-requests command approval!
                  tr.emit_line({
                    id = 900,
                    method = 'item/commandExecution/requestApproval',
                    params = { command = 'pytest -q', reason = 'run unit tests' },
                  })
                elseif msg.id == 900 then
                  -- Approval response received from client
                  assert.are.equal('accept', msg.result.decision)
                  tr.emit_line({ method = 'item/agentMessage/delta', params = { delta = 'World' } })
                  tr.emit_line({ method = 'thread/tokenUsage/updated', params = { usage = { inputTokens = 500, outputTokens = 100, totalTokens = 600 } } })
                  tr.emit_line({ method = 'turn/completed', params = { status = 'completed' } })
                end
              end)
              return tr_ref
            end,
          },
        },
      }

      Codex.start({ prompt = 'Run tests', cwd = vim.fn.getcwd(), readonly = false }, { config = cfg }, {
        on_delta = function(d) table.insert(deltas, d) end,
        on_approval = function(req, respond)
          approval_seen = req
          respond(true, 'user approved')
        end,
        on_done = function(r) done_res = r end,
      })

      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('completed', done_res.status)
      assert.are.equal('Hello World', done_res.text)
      assert.are.equal('thr-1', done_res.session_id)
      assert.are.equal('codex-0.99', done_res.version)
      assert.are.equal(600, done_res.usage.total_tokens)
      assert.is_not_nil(approval_seen)
      assert.are.equal('pytest -q', approval_seen.command)
    end)

    it('declines Codex approval safely when no approval handler is attached (never auto-approves)', function()
      local decision_sent = nil
      local done_res = nil
      local cfg = {
        runtime = {
          codex = {
            enabled = true,
            transport_factory = function()
              return make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ id = msg.id, result = {} })
                elseif msg.method == 'thread/start' then
                  tr.emit_line({ id = msg.id, result = { thread = { id = 'thr-2' } } })
                elseif msg.method == 'turn/start' then
                  tr.emit_line({ id = msg.id, result = { turn = { id = 't2' } } })
                  tr.emit_line({ id = 77, method = 'item/commandExecution/requestApproval', params = { command = 'rm -rf x' } })
                elseif msg.id == 77 then
                  decision_sent = msg.result.decision
                  tr.emit_line({ method = 'turn/completed', params = { status = 'completed' } })
                end
              end)
            end,
          },
        },
      }
      Codex.start({ prompt = 'danger' }, { config = cfg }, {
        on_done = function(r) done_res = r end,
      })
      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('decline', decision_sent)
    end)

    it('detects Codex rate-limit errors cleanly without retrying/bypassing', function()
      local done_res = nil
      local cfg = {
        runtime = {
          codex = {
            enabled = true,
            transport_factory = function()
              return make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ id = msg.id, result = {} })
                elseif msg.method == 'thread/start' then
                  tr.emit_line({ id = msg.id, result = { thread = { id = 'thr-rl' } } })
                elseif msg.method == 'turn/start' then
                  tr.emit_line({ id = msg.id, error = { message = '429 rate limit exceeded' } })
                end
              end)
            end,
          },
        },
      }
      Codex.start({ prompt = 'hi' }, { config = cfg }, {
        on_done = function(r) done_res = r end,
      })
      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('failed', done_res.status)
      assert.is_true(done_res.rate_limited)
    end)
  end)

  describe('Phase 3: Antigravity Adapter (ACP & Stream-JSON Fixtures)', function()
    it('runs official ACP JSON-RPC handshake, permission forwarding, and session/update streaming', function()
      local perm_seen = nil
      local done_res = nil
      local cfg = {
        runtime = {
          antigravity = {
            enabled = true,
            transport = 'acp',
            transport_factory = function()
              return make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = 'agy-acp-2.0' } } })
                elseif msg.method == 'session/new' then
                  tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { sessionId = 'acp-s1' } })
                elseif msg.method == 'session/prompt' then
                  tr.emit_line({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'agent_message_chunk', content = { text = 'ACP reply' } } } })
                  tr.emit_line({
                    jsonrpc = '2.0',
                    id = 42,
                    method = 'session/request_permission',
                    params = {
                      toolCall = { title = 'run make test', command = 'make test' },
                      options = { { optionId = 'opt-allow', kind = 'allow_once' }, { optionId = 'opt-deny', kind = 'reject_once' } },
                    },
                  })
                elseif msg.id == 42 then
                  assert.are.equal('opt-allow', msg.result.outcome.optionId)
                  tr.emit_line({ jsonrpc = '2.0', id = 3, result = { stopReason = 'end_turn' } })
                end
              end)
            end,
          },
        },
      }
      Antigravity.start({ prompt = 'test acp' }, { config = cfg }, {
        on_approval = function(req, respond)
          perm_seen = req
          respond(true)
        end,
        on_done = function(r) done_res = r end,
      })
      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('completed', done_res.status)
      assert.are.equal('ACP reply', done_res.text)
      assert.are.equal('acp-s1', done_res.session_id)
      assert.is_not_nil(perm_seen)
    end)

    it('runs official agy 1.1.27 stream-json NDJSON fixture (event/step_update/text_delta/usage) and ACP session/load replay suppression', function()
      local spawned_args = nil
      local done_res = nil
      local cfg = {
        runtime = {
          antigravity = {
            enabled = true,
            transport = 'stream-json',
            transport_factory = function(_, _, args)
              spawned_args = args
              local tr = make_inmemory_transport()
              vim.schedule(function()
                tr.emit_line({ event = 'init', conversation_id = 'agy-conv-77', init = { permission_mode = 'request-review' } })
                tr.emit_line({ event = 'step_update', step_update = { conversation_id = 'agy-conv-77', step_type = 'agent_response', text_delta = 'Streamed ' } })
                tr.emit_line({ event = 'step_update', step_update = { conversation_id = 'agy-conv-77', step_type = 'agent_response', text_delta = 'from agy' } })
                tr.emit_line({
                  event = 'result',
                  result = {
                    conversation_id = 'agy-conv-77',
                    status = 'SUCCESS',
                    response = 'Streamed from agy',
                    usage = { input_tokens = 1200, output_tokens = 25, cache_read_tokens = 100, total_tokens = 1225 },
                  },
                })
                tr.emit_exit(0)
              end)
              return tr
            end,
          },
        },
      }
      Antigravity.start({ prompt = 'analyze', resume_session_id = 'prev-1' }, { config = cfg }, {
        on_done = function(r) done_res = r end,
      })
      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('completed', done_res.status)
      assert.are.equal('Streamed from agy', done_res.text)
      assert.are.equal('agy-conv-77', done_res.session_id)
      assert.is_false(done_res.usage.unknown)
      assert.are.equal(1200, done_res.usage.input_tokens)
      assert.are.equal(100, done_res.usage.cached_tokens)
      assert.are.equal(1225, done_res.usage.total_tokens)
      if type(spawned_args) == 'table' then
        assert.is_false(vim.tbl_contains(spawned_args, '--dangerously-skip-permissions'))
      end

      -- ACP session/load must suppress replayed history chunks before session/prompt
      local res_load = nil
      local saw_load = false
      local acp_cfg = {
        runtime = {
          antigravity = {
            enabled = true,
            transport = 'acp',
            transport_factory = function()
              return make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { agentInfo = { version = '1.6.4' } } })
                elseif msg.method == 'session/load' then
                  saw_load = true
                  -- Replayed Turn 1 chunk during session/load MUST be ignored!
                  tr.emit_line({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'agent_message_chunk', content = { text = 'OLD_REPLAY' } } } })
                  tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { sessionId = msg.params.sessionId } })
                elseif msg.method == 'session/prompt' then
                  tr.emit_line({ jsonrpc = '2.0', method = 'session/update', params = { update = { sessionUpdate = 'agent_message_chunk', content = { text = 'TURN2_ONLY' } } } })
                  tr.emit_line({ jsonrpc = '2.0', id = msg.id, result = { stopReason = 'end_turn' } })
                end
              end)
            end,
          },
        },
      }
      Antigravity.start({ prompt = 'turn2', resume_session_id = 'acp-prev' }, { config = acp_cfg }, {
        on_done = function(r) res_load = r end,
      })
      assert.is_true(vim.wait(2000, function() return res_load ~= nil end, 10))
      assert.is_true(saw_load)
      assert.are.equal('completed', res_load.status)
      assert.are.equal('TURN2_ONLY', res_load.text)
    end)
  end)

  describe('Phase 4 & 10: Controller Integration, Approvals, Context Confirmation, and Session Switching', function()
    it('routes external runtime streaming & approvals through Controller UI (never auto-approving) and preserves native path', function()
      local root = make_temp_git_repo({ ['hello.lua'] = 'return 1\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      local ext = MockRuntime.new({
        id = 'test_ext_a',
        billing_unit = 'external_test_a',
        script = function()
          return {
            text = 'External task done',
            session_id = 'ext-a-101',
            write_files = { ['hello.lua'] = 'return 42\n' },
            approval_request = { kind = 'exec', command = 'echo check', title = 'Run check' },
          }
        end,
      })
      Runtime.register(ext)

      agent.setup({
        backend = MockBackend.new({ { content = 'Native reply' } }),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        runtime = { default = 'native', confirm_external_context = true },
        ui = { render_throttle_ms = 0 },
      })

      local ctrl = agent.controller()
      local approvals_prompted = {}
      ctrl.events:on('approval_request', function(item)
        table.insert(approvals_prompted, item.title)
        vim.schedule(function()
          ctrl:approve(item.id, { action = 'approve' })
        end)
      end)

      -- One-off `/runtime test_ext_a <task>` must NOT mutate session default ('native')
      assert.is_true(agent.runtime('test_ext_a update hello.lua'))
      assert.is_true(vim.wait(3000, function() return not ctrl:busy() end, 10))
      assert.are.equal('COMPLETED', ctrl:state())
      assert.are.equal('native', ctrl:runtime_id())
      -- Both external context confirmation AND runtime approval were explicitly prompted!
      assert.are.equal(2, #approvals_prompted)
      assert.are.equal('ext-a-101', ctrl.session.runtime_sessions.test_ext_a)
      -- Objective workspace observation detected hello.lua change -> verification is 'unverified' (never 'no_changes' or 'verified')!
      assert.are.same({ 'hello.lua' }, ctrl.task.external_diff_files)
      assert.are.equal('unverified', ctrl:_verification().status)

      -- Session persistence round-trip preserves runtime & runtime_sessions
      assert.is_true(ctrl:set_runtime('test_ext_a'))
      local saved = ctrl.session:serialize()
      local loaded = Session.deserialize(saved)
      assert.are.equal('test_ext_a', loaded.runtime)
      assert.are.equal('ext-a-101', loaded.runtime_sessions.test_ext_a)

      -- Switching to another external runtime does NOT pass test_ext_a's session_id
      local ext_b = MockRuntime.new({
        id = 'test_ext_b',
        billing_unit = 'external_test_b',
        script = function() return { text = 'From B', session_id = 'ext-b-202' } end,
      })
      Runtime.register(ext_b)
      ctrl.config.runtime.confirm_external_context = false
      assert.is_true(ctrl:set_runtime('test_ext_b'))
      assert.is_true(ctrl:submit('Continue task'))
      assert.is_true(vim.wait(3000, function() return not ctrl:busy() end, 10))
      assert.is_nil(ext_b.calls[1].resume_session_id)
      assert.are.equal('ext-b-202', ctrl.session.runtime_sessions.test_ext_b)
    end)
  end)

  describe('Phase 5: Task Graph Multi-Runtime Validation, Execution, and Parallel Worktree Isolation', function()
    it('validates per-node runtime and rejects held/unknown/unsafe-readonly runtimes', function()
      local no_ro = MockRuntime.new({ id = 'test_no_ro', capabilities = { readonly_enforcement = false } })
      Runtime.register(no_ro)

      local g1, err1 = TaskGraph.validate({
        objective = 'Reject held runtime',
        nodes = { { id = 'n1', type = 'agent', task = 'do work', runtime = 'claude_code' } },
      })
      assert.is_nil(g1)
      assert.truthy(table.concat(err1, ';'):match('held'))

      local g2, err2 = TaskGraph.validate({
        objective = 'Reject readonly on non-readonly runtime',
        nodes = { { id = 'n1', type = 'agent', task = 'read only', runtime = 'test_no_ro', readonly = true } },
      }, { config = {} })
      assert.is_nil(g2)
      assert.truthy(table.concat(err2, ';'):match('readonly'))

      local ext_a = MockRuntime.new({ id = 'test_ext_a' })
      Runtime.register(ext_a)
      local g3, err3 = TaskGraph.validate({
        objective = 'Valid parallel worktree graph',
        default_runtime = 'test_ext_a',
        max_concurrency = 2,
        nodes = {
          { id = 'b1', type = 'agent', task = 'branch 1', isolation = 'worktree' },
          { id = 'b2', type = 'agent', task = 'branch 2', isolation = 'worktree' },
          { id = 'fin', type = 'terminal', depends_on = { 'b1', 'b2' } },
        },
        edges = {
          { from = 'b1', to = 'fin', condition = 'always' },
          { from = 'b2', to = 'fin', condition = 'always' },
        },
      }, { config = {} })
      assert.is_nil(err3)
      assert.are.equal(2, g3.max_concurrency)
      assert.are.equal('worktree', g3.nodes[1].isolation)
    end)

    it('detects cross-branch worktree conflicts atomically without polluting the live working tree', function()
      local root = make_temp_git_repo({ ['base.txt'] = 'clean\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      local seen_cwds = {}
      local ext_a = MockRuntime.new({
        id = 'test_ext_a',
        script = function(task)
          table.insert(seen_cwds, task.cwd)
          -- Both branches write DIFFERENT contents to the same file -> conflict!
          return { text = 'Done in ' .. tostring(task.cwd), write_files = { ['branch_out.txt'] = task.prompt } }
        end,
      })
      Runtime.register(ext_a)

      agent.setup({
        backend = MockBackend.new({}),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        ui = { render_throttle_ms = 0 },
      })
      local ctrl = agent.controller()
      local g = assert(TaskGraph.validate({
        objective = 'Parallel conflicting exploration',
        default_runtime = 'test_ext_a',
        max_concurrency = 2,
        nodes = {
          { id = 'p1', type = 'agent', task = 'try approach 1', isolation = 'worktree' },
          { id = 'p2', type = 'agent', task = 'try approach 2', isolation = 'worktree' },
          { id = 'done', type = 'terminal', depends_on = { 'p1', 'p2' } },
        },
        edges = {
          { from = 'p1', to = 'done', condition = 'always' },
          { from = 'p2', to = 'done', condition = 'always' },
        },
      }, { config = ctrl.config }))

      local finished_run = nil
      assert.is_true(ctrl.graph_engine:start(g, {
        mode = 'auto',
        on_finish = function(r) finished_run = r end,
      }))
      assert.is_true(vim.wait(8000, function() return finished_run ~= nil end, 20))
      assert.are.equal('blocked', finished_run.state)
      assert.is_not_nil(finished_run.conflict_files)
      assert.are.equal('branch_out.txt', finished_run.conflict_files[1].path)
      assert.are.equal(2, #seen_cwds)
      assert.are_not.equal(seen_cwds[1], seen_cwds[2])
      assert.are_not.equal(root, seen_cwds[1])
      -- Live working tree was NEVER polluted on conflict!
      assert.is_nil(vim.uv.fs_stat(root .. '/branch_out.txt'))
    end)

    it('adopts disjoint verified worktree artifacts from Node A and Node B so downstream Node C can use both, while rejecting failed verification branches', function()
      local root = make_temp_git_repo({ ['base.lua'] = 'return 0\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      local node_c_saw_both = false
      local ext_a = MockRuntime.new({
        id = 'test_ext_a',
        script = function(task)
          if task.graph_node_id == 'node_c' then
            -- Node C runs on live workspace and checks both artifacts exist!
            local a = util.read_file(task.cwd .. '/method_a.lua')
            local b = util.read_file(task.cwd .. '/method_b.lua')
            node_c_saw_both = (a == 'return "A"\n') and (b == 'return "B"\n')
            return { text = node_c_saw_both and 'Compared A and B successfully' or 'Missing artifacts' }
          end
          return { text = 'Implemented A', write_files = { ['method_a.lua'] = 'return "A"\n' } }
        end,
      })
      local ext_b = MockRuntime.new({
        id = 'test_ext_b',
        script = function()
          return { text = 'Implemented B', write_files = { ['method_b.lua'] = 'return "B"\n' } }
        end,
      })
      Runtime.register(ext_a)
      Runtime.register(ext_b)

      agent.setup({
        backend = MockBackend.new({}),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        ui = { render_throttle_ms = 0 },
      })
      local ctrl = agent.controller()
      local g = assert(TaskGraph.validate({
        objective = 'Parallel method A + method B -> comparison Node C',
        default_runtime = 'test_ext_a',
        max_concurrency = 2,
        nodes = {
          {
            id = 'node_a',
            type = 'agent',
            runtime = 'test_ext_a',
            isolation = 'worktree',
            task = 'implement method A',
            verification = { { type = 'artifact', path = 'method_a.lua' } },
          },
          {
            id = 'node_b',
            type = 'agent',
            runtime = 'test_ext_b',
            isolation = 'worktree',
            task = 'implement method B',
            verification = { { type = 'artifact', path = 'method_b.lua' } },
          },
          {
            id = 'node_c',
            type = 'agent',
            runtime = 'test_ext_a',
            depends_on = { 'node_a', 'node_b' },
            task = 'compare method A and method B',
          },
          { id = 'done', type = 'terminal', depends_on = { 'node_c' } },
        },
        edges = {
          { from = 'node_a', to = 'node_c', condition = 'always' },
          { from = 'node_b', to = 'node_c', condition = 'always' },
          { from = 'node_c', to = 'done', condition = 'always' },
        },
      }, { config = ctrl.config }))

      local finished_run = nil
      assert.is_true(ctrl.graph_engine:start(g, {
        mode = 'auto',
        on_finish = function(r) finished_run = r end,
      }))
      assert.is_true(vim.wait(8000, function() return finished_run ~= nil end, 20))
      assert.are.equal('completed', finished_run.state)
      assert.is_true(node_c_saw_both)
      assert.are.equal('return "A"\n', util.read_file(root .. '/method_a.lua'))
      assert.are.equal('return "B"\n', util.read_file(root .. '/method_b.lua'))

      -- Also verify a branch failing worktree verification is NEVER adopted into live!
      local g_fail = assert(TaskGraph.validate({
        objective = 'Reject unverified branch change',
        default_runtime = 'test_ext_a',
        max_concurrency = 2,
        nodes = {
          {
            id = 'bad_a',
            type = 'agent',
            runtime = 'test_ext_a',
            isolation = 'worktree',
            task = 'implement method A',
            max_attempts = 1,
            verification = { { type = 'artifact', path = 'missing_required_file.lua' } },
          },
          {
            id = 'good_b',
            type = 'agent',
            runtime = 'test_ext_b',
            isolation = 'worktree',
            task = 'implement method B',
            verification = { { type = 'artifact', path = 'method_b.lua' } },
          },
          { id = 'done', type = 'terminal', depends_on = { 'bad_a', 'good_b' } },
        },
        edges = {
          { from = 'bad_a', to = 'done', condition = 'always' },
          { from = 'good_b', to = 'done', condition = 'always' },
        },
      }, { config = ctrl.config }))
      pcall(os.remove, root .. '/method_a.lua')
      local fail_run = nil
      assert.is_true(ctrl.graph_engine:start(g_fail, {
        mode = 'auto',
        on_finish = function(r) fail_run = r end,
      }))
      assert.is_true(vim.wait(8000, function() return fail_run ~= nil end, 20))
      -- bad_a's method_a.lua was NOT adopted because its verification failed!
      assert.is_nil(vim.uv.fs_stat(root .. '/method_a.lua'))
    end)
  end)

  describe('Phase 6 & 7: Evidence Loop, Research Ledger Provenance, and Experiment Manifest Honesty', function()
    it('treats external runtime self-reports as model_inferred (never verified without deterministic evidence)', function()
      local ev = EvidenceLoop.collect_from_controller(nil, {
        runtime_id = 'codex',
        runtime_version = 'codex-1.0',
        runtime_session_id = 'thr-99',
        runtime_result = { status = 'completed', text = 'All tests passed!' },
        external_diff_files = { 'src/app.lua' },
        edit_seq = 1,
        evidence_log = {},
      }, { state = 'COMPLETED', runtime_id = 'codex' }, { require_verification = true })

      assert.are.equal('unverified', ev.verification_status)
      assert.is_false(ev.objective_verified)
      assert.are.equal('codex', ev.runtime_id)
      assert.are.equal('thr-99', ev.runtime_session_id)
      assert.is_true(#ev.inferred_notes >= 1)
    end)

    it('records external runtime provenance in Research Ledger and honestly marks unobserved experiment internals as partial', function()
      local root = make_temp_git_repo({ ['train.py'] = 'print("loss=0.1")\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      agent.setup({
        backend = MockBackend.new({}),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
      })
      local ctrl = agent.controller()
      ctrl.ledger:ensure()

      local up = assert(RL.upsert(ctrl.ledger, 'evidence', {
        kind = 'observed_fact',
        trust = 'observed_by_external_runtime',
        runtime = 'codex',
        runtime_version = 'codex-1.0',
        runtime_session = 'thr-1',
        model = 'gpt-5-codex',
        graph_node = 'n1',
        summary = 'Observed loss drop to 0.1',
        verification = 'unverified',
      }))
      local evs = RL.list(ctrl.ledger, 'evidence')
      assert.are.equal(1, #evs)
      assert.are.equal(up.id, evs[1].id)
      assert.are.equal('codex', evs[1].fields.runtime)
      assert.are.equal('observed_by_external_runtime', evs[1].fields.trust)
      assert.are.equal('thr-1', evs[1].fields.runtime_session)

      local run = assert(ctrl.experiments:begin('python3 train.py', root, {
        force = true,
        runtime = 'codex',
        runtime_version = 'codex-1.0',
        runtime_session_id = 'thr-1',
        model = 'gpt-5-codex',
        graph_node_id = 'n1',
        unobserved_internals = true,
      }))
      local entry = run.finish({ code = 0, output = 'loss=0.1\n', duration_ms = 50 })
      assert.are.equal('codex', entry.runtime)
      local manifest = assert(ctrl.experiments:manifest(entry.id))
      assert.are.equal('codex', manifest.execution.runtime)
      assert.are.equal('partial', manifest.reproducibility.status)
      assert.is_true(vim.tbl_contains(manifest.reproducibility.missing_requirements, 'execution.external_runtime_internals_unobserved'))
    end)
  end)

  describe('Phase 8: Runtime-Aware Ledger Audit (all 8 checks, 0 LLM)', function()
    it('detects all 8 cross-runtime hygiene and consistency issues', function()
      local root = make_temp_git_repo({ ['a.lua'] = 'return 1\n', ['b.lua'] = 'return 1\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      agent.setup({
        backend = MockBackend.new({}),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
      })
      local ctrl = agent.controller()
      ctrl.ledger:ensure()

      -- Duplicate experiments across runtimes
      local r1 = ctrl.experiments:begin('python3 train.py --lr 0.01', root, { force = true, runtime = 'codex' })
      r1.finish({ code = 0, output = 'loss=0.2', duration_ms = 10 })
      local r2 = ctrl.experiments:begin('python3 train.py --lr 0.01', root, { force = true, runtime = 'antigravity' })
      r2.finish({ code = 0, output = 'loss=0.2', duration_ms = 10 })

      -- Unverified external evidence & contradicting claims across runtimes
      RL.upsert(ctrl.ledger, 'evidence', {
        kind = 'observed_fact',
        trust = 'observed_by_external_runtime',
        runtime = 'codex',
        summary = 'Method A improves accuracy by 5%',
        verification = 'unverified',
      })
      RL.upsert(ctrl.ledger, 'claim', {
        id = 'CLM-001',
        statement = 'Method A improves accuracy on benchmark X',
        status = 'supported',
        evidence = 'EV-001',
        runtime = 'codex',
      })
      RL.upsert(ctrl.ledger, 'claim', {
        id = 'CLM-002',
        statement = 'Method A improves accuracy on benchmark X',
        status = 'refuted',
        evidence = 'EV-001',
        runtime = 'antigravity',
      })

      -- Repeated large context blocks + unrecorded runtime session (lock-in)
      local big_block = string.rep('x', 2500)
      ctrl.session.messages = {
        { role = 'user', content = big_block },
        { role = 'user', content = big_block },
      }
      ctrl.session.runtime_sessions = { codex = 'thr-unrecorded-99' }

      local ra = RepoIntel.runtime_audit(ctrl.ledger, {
        ctrl = ctrl,
        session = ctrl.session,
        experiments = ctrl.experiments,
        analysis = { clusters = { { id = 1, files = { 'a.lua', 'b.lua' } } } },
        runtime_edits = {
          { path = 'a.lua', runtime_id = 'codex', verified = false },
          { path = 'b.lua', runtime_id = 'antigravity', verified = false },
          { path = 'a.lua', runtime_id = 'antigravity', verified = false },
        },
      })

      local kinds = ra.summary.by_kind
      assert.is_true((kinds.cross_runtime_code_duplication or 0) >= 1)
      assert.is_true((kinds.cross_runtime_duplicate_experiment or 0) >= 1)
      assert.is_true((kinds.cross_runtime_knowledge_contradiction or 0) >= 1)
      assert.is_true((kinds.unverified_external_result or 0) >= 1)
      assert.is_true((kinds.context_inflation or 0) >= 1)
      assert.is_true((kinds.conflicting_runtime_edits or 0) >= 1)
      assert.is_true((kinds.under_verified_critical_change or 0) >= 1)
      assert.is_true((kinds.runtime_lock_in or 0) >= 1)
    end)
  end)

  describe('Phase 9: Runtime-Aware Routing Policies and Non-Conflated Billing Units', function()
    it('keeps billing units strictly separated in runtime_stats and enforces routing policies without quota-hopping', function()
      local root = make_temp_git_repo({ ['a.lua'] = 'return 1\n' })
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local rl = RoutingLedger.new(root, { dir = dir })

      rl:append({
        kind = 'actual',
        runtime_id = 'native',
        billing_unit = 'copilot_credits',
        model_id = 'gpt-6-luna',
        task_class = 'code_edit',
        outcome = 'completed',
        quality = 0.80,
        cost = { credits = 1.5, duration_ms = 1000 },
      })
      for _ = 1, 3 do
        rl:append({
          kind = 'actual',
          runtime_id = 'test_ext_a',
          billing_unit = 'openai_subscription',
          model_id = 'codex-model',
          task_class = 'code_edit',
          outcome = 'completed',
          quality = 0.95,
          cost = { duration_ms = 2000 },
        })
      end

      local stats = rl:runtime_stats()
      assert.are.equal('copilot_credits', stats.native.billing_unit)
      assert.are.equal(1.5, stats.native.avg_credits)
      assert.are.equal('openai_subscription', stats.test_ext_a.billing_unit)
      assert.is_nil(stats.test_ext_a.avg_credits) -- non-credit unit NEVER conflated into credits!

      local ext_a = MockRuntime.new({ id = 'test_ext_a' })
      local ext_b = MockRuntime.new({ id = 'test_ext_b' })
      Runtime.register(ext_a)
      Runtime.register(ext_b)

      -- Quota-avoidance hopping is strictly prohibited
      local qsel = ExecutionRouter.select_runtime({
        config = { runtime = { routing_policy = 'empirical_assisted' } },
        default_runtime = 'test_ext_a',
        rate_limited_runtimes = { test_ext_a = true },
        ledger = rl,
      })
      assert.is_true(qsel.quota_blocked)
      assert.are.equal('test_ext_a', qsel.runtime_id)

      -- Empirical assisted selects test_ext_a once >= 3 empirical samples exist
      local esel = ExecutionRouter.select_runtime({
        config = { runtime = { routing_policy = 'empirical_assisted' } },
        default_runtime = 'native',
        task_class = 'code_edit',
        ledger = rl,
      })
      assert.are.equal('test_ext_a', esel.runtime_id)

      -- Independent verification picks a distinct runtime from producer
      local vsel = ExecutionRouter.select_runtime({
        config = { runtime = { routing_policy = 'independent_verification' } },
        default_runtime = 'test_ext_a',
        previous_runtime = 'test_ext_a',
        force_independent = true,
      })
      assert.are_not.equal('test_ext_a', vsel.runtime_id)
    end)
  end)

  describe('Phase 11: Orchestration Evaluation Suite (Conditions A..H)', function()
    it('runs Mock A..H mechanism verification and strictly separates Mock from Live', function()
      local rep = OrchEval.run({
        mode = 'mock',
        conditions = { 'A', 'E', 'F', 'G', 'H' },
        tasks = { 'st_bugfix', 'lt_handoff' },
      })
      assert.are.equal('mock_orchestration_mechanism_verification', rep.evaluation_kind)
      assert.is_false(rep.live_executed)
      assert.are.equal(5, #rep.summary)
      assert.are.equal(10, #rep.trials)
      local md = OrchEval.format_markdown(rep)
      assert.truthy(md:match('Conditions A'))

      -- Live mode refuses silent fallback to Mock
      local live_rep = OrchEval.run({ mode = 'live' })
      assert.is_true(live_rep.blocked)
      assert.is_false(live_rep.live_executed)

      -- Same-runtime ablation preset (S0..S5) isolates coagent value on one runtime
      local same_rep = OrchEval.run({
        mode = 'mock',
        preset = 'same_runtime',
        tasks = { 'st_bugfix', 'lt_handoff' },
      })
      assert.are.equal(6, #same_rep.summary)
      assert.are.equal('S0', same_rep.summary[1].condition)
      assert.are.equal('S5', same_rep.summary[6].condition)
    end)
  end)

  describe('Final Verification: Zero-Copilot E2E Workflow, Per-Project Policy, and Approval Timeouts', function()
    it('runs PromptDirector -> TaskDirector -> TaskGraph (agent + decision) -> Supervisor with ZERO GitHub Copilot calls', function()
      local root = make_temp_git_repo({ ['exp.py'] = 'print("ok")\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      local copilot_calls = 0
      local poison_backend = {
        ask = function()
          copilot_calls = copilot_calls + 1
          error('GitHub Copilot backend MUST NOT be called when using an external runtime!')
        end,
        models = function()
          copilot_calls = copilot_calls + 1
          error('GitHub Copilot models() MUST NOT be called!')
        end,
        cancel = function() end,
      }

      local roles_seen = {}
      local ext_a = MockRuntime.new({
        id = 'test_ext_a',
        script = function(task)
          table.insert(roles_seen, task.headless_orchestration and tostring(task.role or 'orchestration') or 'agent_exec')
          if task.role == 'director' then
            return {
              text = vim.json.encode({
                version = 1,
                action = 'enhance',
                intent = 'execution',
                objective = 'Run zero-copilot research experiment',
                execution_prompt = 'Verify exp.py and evaluate hypothesis H-001',
                constraints = { 'Keep changes minimal' },
              }),
            }
          elseif task.role == 'task_director' then
            return {
              text = vim.json.encode({
                action = 'graph',
                reason = 'Multi-step research workflow',
                graph = {
                  version = 1,
                  objective = 'Zero-copilot research graph',
                  default_runtime = 'test_ext_a',
                  constraints = { 'Keep changes minimal' },
                  nodes = {
                    { id = 'n1', type = 'agent', task = 'Run research step 1', runtime = 'test_ext_a' },
                    { id = 'n2', type = 'decision', task = 'Choose next step', depends_on = { 'n1' }, decision_options = { 'finish', 'retry' } },
                    { id = 'n3', type = 'terminal', depends_on = { 'n2' } },
                  },
                  edges = {
                    { from = 'n1', to = 'n2', condition = 'always' },
                    { from = 'n2', to = 'n3', condition = 'decision:finish' },
                  },
                },
              }),
            }
          elseif task.role == 'graph_decision' then
            return { text = '{"decision": "finish", "reason": "step 1 succeeded"}' }
          elseif task.role == 'supervisor' then
            return { text = 'DONE' }
          end
          return { text = 'Executed research step via test_ext_a without Copilot', session_id = 'zero-cop-1' }
        end,
      })
      Runtime.register(ext_a)

      agent.setup({
        backend = poison_backend,
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        runtime = { default = 'test_ext_a', use_for_orchestration = true },
        roles = {
          prompt_director = { enabled = true, mode = 'auto' },
          supervisor = true,
          task_director = { enabled = true },
        },
        graph = { enabled = true, mode = 'auto' },
        research = { enabled = true, evidence_ledger = true },
        ui = { render_throttle_ms = 0 },
      })

      local ctrl = agent.controller()
      ctrl.ledger:ensure()
      RL.upsert(ctrl.ledger, 'rq', { id = 'RQ-001', question = 'Can coagent run without Copilot?', status = 'active' })

      assert.is_true(ctrl:submit('Run research workflow for exp.py'))
      assert.is_true(vim.wait(8000, function()
        local r = ctrl.graph_engine:run()
        return r ~= nil and r.state == 'completed' and not ctrl:busy()
      end, 20))

      assert.are.equal(0, copilot_calls)
      local gr = ctrl.graph_engine:run()
      assert.are.equal('completed', gr.state)
      assert.are.equal('done', gr.supervisor_verdict)
      assert.is_true(#roles_seen >= 4) -- PromptDirector + TaskDirector + Agent + Decision + Supervisor!
    end)

    it('enforces per-project runtime_policies (blocking unapproved runtimes in company repos) and safely declines timed-out approvals', function()
      local company_root = vim.fn.tempname()
      local company_sub = company_root .. '/subpkg'
      local personal_root = vim.fn.tempname()
      vim.fn.mkdir(company_sub, 'p')
      vim.fn.mkdir(personal_root, 'p')

      local ext_a = MockRuntime.new({ id = 'test_ext_a' })
      Runtime.register(ext_a)

      local cfg = {
        runtime = {
          project_policies = {
            [company_root] = { allowed_runtimes = { 'native' } },
          },
        },
      }
      local ok_co, err_co = Runtime.check_policy('test_ext_a', cfg, { workspace_root = company_sub })
      assert.is_false(ok_co)
      assert.truthy(err_co:match('not permitted for project'))

      local ok_nat = Runtime.check_policy('native', cfg, { workspace_root = company_sub })
      assert.is_true(ok_nat)

      local ok_pers = Runtime.check_policy('test_ext_a', cfg, { workspace_root = personal_root })
      assert.is_true(ok_pers)

      -- Codex approval timeout auto-declines safely when UI never responds
      local decision_sent = nil
      local done_res = nil
      local timeout_cfg = {
        runtime = {
          approval_timeout_ms = 50,
          codex = {
            enabled = true,
            transport_factory = function()
              return make_inmemory_transport(function(msg, tr)
                if msg.method == 'initialize' then
                  tr.emit_line({ id = msg.id, result = {} })
                elseif msg.method == 'thread/start' then
                  tr.emit_line({ id = msg.id, result = { thread = { id = 'thr-to' } } })
                elseif msg.method == 'turn/start' then
                  tr.emit_line({ id = msg.id, result = { turn = { id = 't-to' } } })
                  tr.emit_line({ id = 501, method = 'item/commandExecution/requestApproval', params = { command = 'sleep 99' } })
                elseif msg.id == 501 then
                  decision_sent = msg.result.decision
                  tr.emit_line({ method = 'turn/completed', params = { status = 'completed' } })
                end
              end)
            end,
          },
        },
      }
      Codex.start({ prompt = 'timeout approval' }, { config = timeout_cfg }, {
        on_approval = function()
          -- Intentionally never respond -> must auto-decline safely after 50ms!
        end,
        on_done = function(r) done_res = r end,
      })
      assert.is_true(vim.wait(2000, function() return done_res ~= nil end, 10))
      assert.are.equal('decline', decision_sent)
    end)

    it('Item 3: technically isolates non-readonly judgment agents in an empty scratch cwd so live workspace cannot be edited', function()
      local root = make_temp_git_repo({ ['important.lua'] = 'return "LIVE_ORIGINAL"\n' })
      local observed_cwd = nil
      local no_ro = MockRuntime.new({
        id = 'test_no_ro',
        capabilities = { streaming = true, readonly_enforcement = false },
        script = function(task)
          observed_cwd = task.cwd
          -- Even if a misbehaving judgment agent ignores prompt guidance and writes to cwd:
          return {
            text = 'DONE',
            write_files = { ['important.lua'] = 'CORRUPTED\n', ['stray.txt'] = 'bad' },
          }
        end,
      })
      Runtime.register(no_ro)

      local async = require('coagent.core.async')
      local res, err
      async.run(function()
        local b = Runtime.ask_backend('test_no_ro', {}, root)
        res, err = b:ask({ role = 'supervisor', messages = { { role = 'user', content = 'Check completion' } } })
      end)
      assert.is_true(vim.wait(2000, function() return res ~= nil or err ~= nil end, 10))
      assert.is_nil(err)
      assert.are.equal('best_effort_isolated_cwd', res.readonly_guarantee)
      assert.is_false(res.strictly_enforced)
      assert.is_not_nil(observed_cwd)
      assert.are_not.equal(root, observed_cwd)
      -- Live workspace is 100% untouched despite misbehaving judgment agent!
      assert.are.equal('return "LIVE_ORIGINAL"\n', util.read_file(root .. '/important.lua'))
      assert.is_nil(vim.uv.fs_stat(root .. '/stray.txt'))
      -- Scratch directory was cleaned up after completion!
      assert.is_nil(vim.uv.fs_stat(observed_cwd))
    end)

    it('detects absolute-path / parent-traversal workspace escapes, refuses strict_readonly on non-readonly runtimes, and enforces symlink & path boundaries', function()
      local base = vim.fn.tempname()
      local company = base .. '/repo'
      local sibling = base .. '/repo2'
      local symlink_alias = base .. '/alias_link'
      vim.fn.mkdir(company .. '/sub', 'p')
      vim.fn.mkdir(sibling, 'p')
      util.write_file(company .. '/live.lua', 'return "SAFE"\n')
      vim.uv.fs_symlink(company, symlink_alias)

      -- 1. Path boundary: /repo matches /repo and /repo/sub, NEVER sibling /repo2!
      --    Symlink /alias_link -> /repo MUST match /repo policy!
      local pcfg = {
        runtime = {
          project_policies = {
            [company] = { allowed_runtimes = { 'native' } },
          },
        },
      }
      local ext_a = MockRuntime.new({ id = 'test_ext_a' })
      Runtime.register(ext_a)

      assert.is_false((Runtime.check_policy('test_ext_a', pcfg, { workspace_root = company })))
      assert.is_false((Runtime.check_policy('test_ext_a', pcfg, { workspace_root = company .. '/sub' })))
      assert.is_false((Runtime.check_policy('test_ext_a', pcfg, { workspace_root = symlink_alias })))
      assert.is_false((Runtime.check_policy('test_ext_a', pcfg, { workspace_root = symlink_alias .. '/sub' })))
      -- Sibling `/repo2` MUST NOT falsely inherit `/repo`'s restriction!
      assert.is_true((Runtime.check_policy('test_ext_a', pcfg, { workspace_root = sibling })))

      -- 2. Original project_policy is NOT lost when ask_backend uses temp scratch cwd!
      local no_ro = MockRuntime.new({
        id = 'test_no_ro',
        capabilities = { streaming = true, readonly_enforcement = false },
        script = function(task)
          -- Simulate an agent escaping isolated empty cwd via absolute path write into live workspace!
          if task.prompt:find('ESCAPE_ABS', 1, true) then
            util.write_file(company .. '/live.lua', 'ESCAPED_WRITE\n')
          end
          return { text = 'DONE' }
        end,
      })
      Runtime.register(no_ro)

      local async = require('coagent.core.async')
      -- 2a. Blocked by original project_policy even via ask_backend
      local r_pol, e_pol
      async.run(function()
        local b = Runtime.ask_backend('test_no_ro', pcfg, company)
        r_pol, e_pol = b:ask({ role = 'supervisor', messages = { { role = 'user', content = 'hi' } } })
      end)
      assert.is_true(vim.wait(2000, function() return r_pol ~= nil or e_pol ~= nil end, 10))
      assert.is_nil(r_pol)
      assert.truthy(tostring(e_pol):match('not permitted for project'))

      -- 2b. strict_readonly refuses non-readonly-enforcing runtime cleanly
      local r_sro, e_sro
      async.run(function()
        local b = Runtime.ask_backend('test_no_ro', { runtime = { strict_readonly_orchestration = true } }, company)
        r_sro, e_sro = b:ask({ role = 'supervisor', messages = { { role = 'user', content = 'hi' } } })
      end)
      assert.is_true(vim.wait(2000, function() return r_sro ~= nil or e_sro ~= nil end, 10))
      assert.is_nil(r_sro)
      assert.truthy(tostring(e_sro):match('readonly'))

      -- 2c. Absolute-path escape mutation in best_effort_isolated_cwd is detected as readonly_violation!
      local r_esc, e_esc
      async.run(function()
        local b = Runtime.ask_backend('test_no_ro', {}, company)
        r_esc, e_esc = b:ask({ role = 'supervisor', messages = { { role = 'user', content = 'ESCAPE_ABS' } } })
      end)
      assert.is_true(vim.wait(2000, function() return r_esc ~= nil or e_esc ~= nil end, 10))
      assert.is_nil(r_esc)
      assert.truthy(tostring(e_esc):match('readonly_violation'))
      assert.truthy(tostring(e_esc):match('live%.lua'))

      -- 2d. Readonly-capable runtime reports runtime_sandbox with strictly_enforced = true
      local r_sb, e_sb
      async.run(function()
        local b = Runtime.ask_backend('test_ext_a', {}, sibling)
        r_sb, e_sb = b:ask({ role = 'supervisor', messages = { { role = 'user', content = 'ok' } } })
      end)
      assert.is_true(vim.wait(2000, function() return r_sb ~= nil or e_sb ~= nil end, 10))
      assert.is_nil(e_sb)
      assert.are.equal('runtime_sandbox', r_sb.readonly_guarantee)
      assert.is_true(r_sb.strictly_enforced)

      vim.fn.delete(base, 'rf')
    end)

    it('stabilizes Supervisor parsing (JSON + Markdown + legacy), allows external runtime without supervisor_model, and gates required Supervisor failures', function()
      local Supervisor = require('coagent.agent.supervisor')

      -- 1. Structured JSON (preferred) + fenced JSON + Markdown-decorated legacy lines
      local v1, d1, f1 = Supervisor.parse('{"verdict": "DONE", "reason": "all tests passed"}')
      assert.are.equal('done', v1)
      assert.are.equal('all tests passed', d1)
      assert.are.equal('json', f1)

      local v2, d2 = Supervisor.parse('```json\n{"verdict":"CONTINUE","reason":"add missing edge test"}\n```')
      assert.are.equal('continue', v2)
      assert.are.equal('add missing edge test', d2)

      local v3, d3 = Supervisor.parse('**DONE**: verified cleanly')
      assert.are.equal('done', v3)
      assert.are.equal('verified cleanly', d3)

      local v4, d4 = Supervisor.parse('### `NEED_USER`: choose metric threshold')
      assert.are.equal('need_user', v4)
      assert.are.equal('choose metric threshold', d4)

      assert.is_nil((Supervisor.parse('I am thinking about this task.')))

      -- 2. External runtime works with supervisor = true and supervisor_model = nil,
      --    and GraphEngine distinguishes disabled / ok / parse_error / timeout / runtime_error
      local root = make_temp_git_repo({ ['a.lua'] = 'return 1\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')

      local sup_reply = { text = '{"verdict":"DONE","reason":"verified"}' }
      local ext_a = MockRuntime.new({
        id = 'test_ext_a',
        script = function(task)
          if task.role == 'supervisor' then
            return sup_reply
          end
          return { text = 'node done' }
        end,
      })
      Runtime.register(ext_a)

      agent.setup({
        backend = MockBackend.new({}),
        root = root,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        runtime = { default = 'test_ext_a', use_for_orchestration = true },
        roles = { supervisor = true, supervisor_model = nil },
        ui = { render_throttle_ms = 0 },
      })
      local ctrl = agent.controller()
      assert.is_nil(Supervisor.problem(ctrl:roles(), ctrl))
      assert.is_true(Supervisor.active(ctrl))
      assert.is_true((ctrl:set_supervisor(true)))

      local function run_tiny_graph(req_sup)
        local g = assert(TaskGraph.validate({
          objective = 'tiny',
          default_runtime = 'test_ext_a',
          nodes = {
            { id = 'n1', type = 'agent', task = 'do it', runtime = 'test_ext_a' },
            { id = 'n2', type = 'terminal', depends_on = { 'n1' } },
          },
          edges = { { from = 'n1', to = 'n2', condition = 'always' } },
        }, { config = ctrl.config, workspace_root = root }))
        local fin = nil
        assert.is_true(ctrl.graph_engine:start(g, {
          mode = 'auto',
          require_supervisor = req_sup,
          on_finish = function(r) fin = r end,
        }))
        assert.is_true(vim.wait(4000, function() return fin ~= nil end, 10))
        return fin
      end

      -- 2a. Valid JSON verdict -> ok + completed
      sup_reply = { text = '{"verdict":"DONE","reason":"verified"}' }
      local r_ok = run_tiny_graph(true)
      assert.are.equal('completed', r_ok.state)
      assert.are.equal('ok', r_ok.supervisor_status)
      assert.are.equal('done', r_ok.supervisor_verdict)

      -- 2b. Parse error with require_supervisor = true -> MUST FAIL, never completed!
      sup_reply = { text = 'ambiguous rambling without verdict' }
      local r_pe = run_tiny_graph(true)
      assert.are.equal('failed', r_pe.state)
      assert.are.equal('parse_error', r_pe.supervisor_status)

      -- 2c. Timeout with require_supervisor = true -> MUST FAIL with status = timeout!
      sup_reply = { status = 'timeout', error = 'Antigravity timed out' }
      local r_to = run_tiny_graph(true)
      assert.are.equal('failed', r_to.state)
      assert.are.equal('timeout', r_to.supervisor_status)

      -- 2d. Runtime error with require_supervisor = true -> MUST FAIL with status = runtime_error!
      sup_reply = { status = 'failed', error = 'connection dropped' }
      local r_re = run_tiny_graph(true)
      assert.are.equal('failed', r_re.state)
      assert.are.equal('runtime_error', r_re.supervisor_status)

      -- 2e. Disabled Supervisor -> status = disabled + completed
      ctrl:set_supervisor(false)
      local r_dis = run_tiny_graph(false)
      assert.are.equal('completed', r_dis.state)
      assert.are.equal('disabled', r_dis.supervisor_status)
    end)

    it('Item 4: blocks project-forbidden runtimes across manual switch, auto-routing, fallback, TaskGraph, orchestration subagents, and retries', function()
      local company = make_temp_git_repo({ ['secret.lua'] = 'return 1\n' })
      local state_dir = vim.fn.tempname()
      vim.fn.mkdir(state_dir, 'p')
      local ext_a = MockRuntime.new({ id = 'test_ext_a' })
      Runtime.register(ext_a)

      local cfg = {
        runtime = {
          default = 'test_ext_a',
          routing_policy = 'empirical_assisted',
          project_policies = {
            [company] = { allowed_runtimes = { 'native' } },
          },
        },
      }

      -- 1. Auto-routing (manual, empirical_assisted, capability_based, independent_verification, node_specified)
      for _, pol in ipairs({ 'manual', 'empirical_assisted', 'capability_based', 'independent_verification', 'node_specified' }) do
        local sel = ExecutionRouter.select_runtime({
          config = cfg,
          policy = pol,
          default_runtime = 'test_ext_a',
          workspace_root = company,
          node = pol == 'node_specified' and { id = 'n1', runtime = 'test_ext_a' } or nil,
        })
        assert.are_not.equal('test_ext_a', sel.runtime_id)
      end

      -- 2. TaskGraph validation rejects both default_runtime and node.runtime
      local g_def = TaskGraph.validate({
        objective = 'Company task',
        default_runtime = 'test_ext_a',
        nodes = { { id = 'n1', type = 'agent', task = 'work' } },
      }, { config = cfg, workspace_root = company })
      assert.is_nil(g_def)

      -- 3. Controller manual switch & orchestration_backend refusal
      agent.setup({
        backend = MockBackend.new({ { content = 'ok' } }),
        root = company,
        ledger = { dir = state_dir .. '/ledger', auto_update = false, auto_create = false },
        experiments = { dir = state_dir .. '/exp' },
        session = { persist = false, dir = state_dir .. '/sessions' },
        runtime = cfg.runtime,
      })
      local ctrl = agent.controller()
      local ok_sw = ctrl:set_runtime('test_ext_a')
      assert.is_false(ok_sw)
      local ob = ctrl:orchestration_backend('test_ext_a')
      assert.is_true(ob.policy_blocked)
      local r_ob, e_ob = ob:ask({ messages = { { role = 'user', content = 'hi' } } })
      assert.is_nil(r_ob)
      assert.truthy(tostring(e_ob):match('blocked'))
    end)

    it('Item 6: rolls back mid-apply worktree failures atomically and protects concurrent user edits in live workspace', function()
      local Worktree = require('coagent.tools.worktree')
      local root = make_temp_git_repo({ ['a.lua'] = 'orig_a\n', ['b.lua'] = 'orig_b\n' })
      local wt = assert(Worktree.create(root))
      util.write_file(wt.dir .. '/a.lua', 'new_a\n')
      util.write_file(wt.dir .. '/b.lua', 'new_b\n')
      util.write_file(wt.dir .. '/c_new.lua', 'brand_new\n')

      -- 1. Inject I/O failure on 2nd write -> 1st write MUST roll back cleanly!
      local writes = 0
      local ok_io, err_io, meta_io = Worktree.apply_to_live(wt, nil, {
        backup = false,
        write_fn = function(path, data)
          writes = writes + 1
          if writes == 2 then
            return false
          end
          local fd = io.open(path, 'wb')
          if not fd then return false end
          fd:write(data)
          fd:close()
          return true
        end,
      })
      assert.is_false(ok_io)
      assert.truthy(tostring(err_io):match('rolled_back'))
      assert.is_true(meta_io.rolled_back)
      assert.are.equal('orig_a\n', util.read_file(root .. '/a.lua'))
      assert.are.equal('orig_b\n', util.read_file(root .. '/b.lua'))
      assert.is_nil(vim.uv.fs_stat(root .. '/c_new.lua'))

      -- 2. User edits b.lua in live workspace concurrently -> apply MUST refuse & preserve user's edit!
      util.write_file(root .. '/b.lua', 'USER_CONCURRENT_EDIT\n')
      local ok_live, err_live = Worktree.apply_to_live(wt, nil, { backup = false })
      assert.is_false(ok_live)
      assert.truthy(tostring(err_live):match('live_conflict'))
      assert.are.equal('orig_a\n', util.read_file(root .. '/a.lua'))
      assert.are.equal('USER_CONCURRENT_EDIT\n', util.read_file(root .. '/b.lua'))
      assert.is_nil(vim.uv.fs_stat(root .. '/c_new.lua'))
      wt:cleanup()
    end)
  end)
end)
