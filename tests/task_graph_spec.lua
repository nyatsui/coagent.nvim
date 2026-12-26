local Agent = require('coagent.agent')
local Config = require('coagent.config')
local Mock = require('coagent.backend.mock')
local Session = require('coagent.agent.session')
local TaskGraph = require('coagent.agent.task_graph')
local TaskBoard = require('coagent.agent.task_board')
local Render = require('coagent.ui.render')
local Icons = require('coagent.ui.icons')
local util = require('coagent.core.util')

local function build_ctrl(root, backend, cfg_override)
  local cfg = Config.defaults()
  cfg.root = root
  cfg.mode = 'auto'
  cfg.auto.workspaces = { root }
  cfg.model = 'gpt-6.2-sol'
  if cfg_override then
    cfg_override(cfg)
  end
  return Agent.build({ config = cfg, backend = backend, root = root })
end

describe('Task Graph Schema & Validator (Phase 2)', function()
  it('validates clean DAGs, safe structured conditions, and bounded cycles', function()
    local g, errs = TaskGraph.validate({
      version = 1,
      graph_id = 'G-test',
      revision = 1,
      objective = 'Evaluate and iterate safely',
      nodes = {
        { id = 'n1', type = 'agent', task = 'Run baseline', max_attempts = 2 },
        { id = 'n2', type = 'verify', verification = { { type = 'artifact', path = 'out.txt' } } },
        { id = 'n3', type = 'terminal', title = 'Done' },
      },
      edges = {
        { from = 'n1', to = 'n2', condition = 'success', priority = 1 },
        { from = 'n2', to = 'n3', condition = { field = 'exit_code', op = 'eq', value = 0 }, priority = 1 },
        { from = 'n2', to = 'n1', condition = 'failure', priority = 2, max_traversals = 2 },
      },
    })
    assert.is_nil(errs)
    assert.is_not_nil(g)
    assert.are.same({ 'n1' }, g.entry_nodes)
  end)

  it('rejects duplicate IDs, unknown edges, unreachable nodes, unbounded cycles, unsafe Lua conditions, and privilege escalation', function()
    -- Duplicate IDs
    local g1, e1 = TaskGraph.validate({
      objective = 'dup',
      nodes = {
        { id = 'a', type = 'agent', task = 'x' },
        { id = 'a', type = 'agent', task = 'y' },
      },
    })
    assert.is_nil(g1)
    assert.is_truthy(table.concat(e1, ';'):match('duplicate node id'))

    -- Unbounded cycle
    local g2, e2 = TaskGraph.validate({
      objective = 'cycle',
      entry_nodes = { 'a' },
      nodes = {
        { id = 'a', type = 'agent', task = 'x' },
        { id = 'b', type = 'agent', task = 'y' },
        { id = 'c', type = 'terminal' },
      },
      edges = {
        { from = 'a', to = 'b', condition = 'success', priority = 1 },
        { from = 'b', to = 'a', condition = 'failure', priority = 1 }, -- missing max_traversals!
        { from = 'b', to = 'c', condition = 'success', priority = 2 },
      },
    })
    assert.is_nil(g2)
    assert.is_truthy(table.concat(e2, ';'):match('unbounded cycle'))

    -- Arbitrary Lua condition rejected
    local g3, e3 = TaskGraph.validate({
      objective = 'lua',
      nodes = {
        { id = 'a', type = 'agent', task = 'x' },
        { id = 'b', type = 'terminal' },
      },
      edges = {
        { from = 'a', to = 'b', condition = 'os.execute("rm -rf /") == 0' },
      },
    })
    assert.is_nil(g3)
    assert.is_truthy(table.concat(e3, ';'):match('unsupported or unsafe edge condition'))

    -- Unreachable node rejected
    local g4, e4 = TaskGraph.validate({
      objective = 'orphan',
      entry_nodes = { 'a' },
      nodes = {
        { id = 'a', type = 'agent', task = 'x' },
        { id = 'orphan', type = 'agent', task = 'y' },
      },
      edges = {},
    })
    assert.is_nil(g4)
    assert.is_truthy(table.concat(e4, ';'):match('unreachable node'))

    -- Privilege escalation & budget escalation rejected
    local g5, e5 = TaskGraph.validate({
      objective = 'escalate',
      bypass_sandbox = true,
      nodes = {
        { id = 'a', type = 'agent', task = 'x', allow_tools = { 'run_command' }, budget = { max_tokens = 999999 } },
      },
    }, { max_task_tokens = 10000 })
    assert.is_nil(g5)
    local joined = table.concat(e5, ';')
    assert.is_truthy(joined:match('privilege%-escalation'))
    assert.is_truthy(joined:match('exceeds configured limit'))

    -- Consultation intent cannot create mutating execution nodes
    local g6, e6 = TaskGraph.validate({
      objective = 'answer question',
      source_intent = 'consultation',
      nodes = {
        { id = 'a', type = 'agent', task = 'edit everything', readonly = false },
      },
    })
    assert.is_nil(g6)
    assert.is_truthy(table.concat(e6, ';'):match('cannot be a mutating agent node'))

    -- Dropping user-approved constraints is rejected
    local g7, e7 = TaskGraph.validate({
      objective = 'keep constraints',
      constraints = { 'no schema changes' },
      nodes = { { id = 'a', type = 'agent', task = 'work' } },
    }, { approved_constraints = { 'no schema changes', 'preserve backward compatibility' } })
    assert.is_nil(g7)
    assert.is_truthy(table.concat(e7, ';'):match('dropped user%-approved constraint'))
  end)

  it('evaluates safe structured numeric and decision conditions accurately', function()
    assert.is_true(TaskGraph.eval_condition({ field = 'metric.acc', op = 'gte', value = 0.85 }, {
      evidence = { { provenance = 'deterministic', metrics = { acc = 0.88 } } },
    }))
    assert.is_false(TaskGraph.eval_condition({ field = 'metric.acc', op = 'gte', value = 0.90 }, {
      evidence = { { provenance = 'deterministic', metrics = { acc = 0.88 } } },
    }))
    assert.is_true(TaskGraph.eval_condition('decision:branch_b', { decision = 'branch_b' }))
    assert.is_false(TaskGraph.eval_condition('decision:branch_a', { decision = 'branch_b' }))
  end)
end)

describe('Graph Execution Engine & Integrations (Phases 3-6)', function()
  it('executes sequential nodes, dependency joins (fan-in), post-node verification, and protected TaskBoard context', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local ran = {}
    local saw_ctx_graph = false

    local backend = Mock.new(function(messages)
      local txt = messages[#messages].content or ''
      local nid = txt:match('Node ([%w_%-]+)')
      table.insert(ran, nid)
      if nid == 'n1' then
        util.write_file(root .. '/a.txt', 'hello\n')
        return { content = 'Created a.txt', usage = { input_tokens = 200, output_tokens = 50 } }
      elseif nid == 'n2' then
        util.write_file(root .. '/b.txt', 'world\n')
        return { content = 'Created b.txt', usage = { input_tokens = 200, output_tokens = 50 } }
      elseif nid == 'n3_join' then
        saw_ctx_graph = txt:match('Graph G%-join') ~= nil
        util.write_file(root .. '/final.txt', 'joined\n')
        return { content = 'Joined a.txt and b.txt into final.txt', usage = { input_tokens = 200, output_tokens = 50 } }
      end
      return { content = 'ok', usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    local ok, err = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-join',
      revision = 1,
      objective = 'Create two files, verify, and join',
      entry_nodes = { 'n1', 'n2' },
      nodes = {
        { id = 'n1', type = 'agent', title = 'Create A', task = 'Create a.txt', verification = { { type = 'artifact', path = 'a.txt' } } },
        { id = 'n2', type = 'agent', title = 'Create B', task = 'Create b.txt', verification = { { type = 'artifact', path = 'b.txt' } } },
        { id = 'n3_join', type = 'agent', title = 'Join', task = 'Join outputs', depends_on = { 'n1', 'n2' }, verification = { { type = 'artifact', path = 'final.txt' } } },
        { id = 'v_final', type = 'verify', title = 'Verify final', verification = { { type = 'artifact', path = 'final.txt' } } },
      },
      edges = {
        { from = 'n1', to = 'n3_join', condition = 'verified', priority = 1 },
        { from = 'n2', to = 'n3_join', condition = 'verified', priority = 1 },
        { from = 'n3_join', to = 'v_final', condition = 'verified', priority = 1 },
      },
    })
    assert.is_true(ok, tostring(err))
    vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed' and not ctrl:busy()
    end, 15)

    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal('succeeded', r.node_states.n1)
    assert.are.equal('succeeded', r.node_states.n2)
    assert.are.equal('succeeded', r.node_states.n3_join)
    assert.are.equal('succeeded', r.node_states.v_final)
    assert.are.equal('n3_join', ran[3]) -- join waited for both n1 and n2
    assert.is_true(saw_ctx_graph)

    -- Protected CTX-GRAPH cannot be overwritten via TaskBoard.post
    local posted, perr = TaskBoard.post(ctrl.task, { id = 'CTX-GRAPH', title = 'hack', body = 'evil' })
    assert.is_nil(posted)
    assert.is_truthy(tostring(perr):match('read%-only'))

    -- Renders collapsible TUI timeline item cleanly
    local gitem = ctrl.session:get_item(r.timeline_item_id)
    assert.is_not_nil(gitem)
    assert.are.equal('graph', gitem.type)
    local rendered = Render.item(gitem, { icons = Icons.get('unicode'), width = 80 })
    assert.is_truthy(table.concat(rendered.lines, '\n'):match('Task Graph G%-join'))

    vim.fn.delete(root, 'rf')
  end)

  it('handles bounded cycles without overwriting prior execution instances', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local iter_count = 0

    local backend = Mock.new(function(messages)
      local txt = messages[#messages].content or ''
      if txt:match('Node n_work') then
        iter_count = iter_count + 1
        if iter_count >= 2 then
          util.write_file(root .. '/done.txt', 'ok\n')
        end
        return { content = 'iteration ' .. iter_count, usage = { input_tokens = 150, output_tokens = 40 } }
      end
      return { content = 'done', usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    local ok = ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-cycle',
      revision = 1,
      objective = 'Bounded cycle test',
      nodes = {
        { id = 'n_work', type = 'agent', title = 'Work', task = 'Produce done.txt on second pass', max_attempts = 1 },
        { id = 'n_check', type = 'verify', title = 'Check done.txt', verification = { { type = 'artifact', path = 'done.txt' } }, max_attempts = 1 },
        { id = 'n_end', type = 'terminal', title = 'End' },
      },
      edges = {
        { from = 'n_work', to = 'n_check', condition = 'success', priority = 1 },
        { from = 'n_check', to = 'n_end', condition = 'verified', priority = 1 },
        { from = 'n_check', to = 'n_work', condition = 'failure', priority = 2, max_traversals = 2 },
      },
    })
    assert.is_true(ok)
    vim.wait(4000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed' and not ctrl:busy()
    end, 15)

    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal(2, iter_count)
    -- Both instances of n_work are preserved distinctly (`n_work#1` and `n_work#2`)
    local work_insts = vim.tbl_filter(function(i)
      return i.node_id == 'n_work'
    end, r.instances)
    assert.are.equal(2, #work_insts)
    assert.are.equal('n_work#1', work_insts[1].instance_id)
    assert.are.equal('n_work#2', work_insts[2].instance_id)

    vim.fn.delete(root, 'rf')
  end)

  it('pauses at approval nodes and routes via approved or rejected edges', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local executed = {}
    local backend = Mock.new(function(messages)
      local nid = (messages[#messages].content or ''):match('Node ([%w_%-]+)')
      table.insert(executed, nid)
      return { content = 'ran ' .. tostring(nid), usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-approve',
      revision = 1,
      objective = 'Human gate',
      nodes = {
        { id = 'n_gate', type = 'approval', title = 'Approve deploy', approval_prompt = 'Proceed?' },
        { id = 'n_yes', type = 'agent', title = 'Approved path', task = 'Run approved branch' },
        { id = 'n_no', type = 'agent', title = 'Rejected path', task = 'Run fallback branch' },
      },
      edges = {
        { from = 'n_gate', to = 'n_yes', condition = 'approved', priority = 1 },
        { from = 'n_gate', to = 'n_no', condition = 'rejected', priority = 2 },
      },
    })

    vim.wait(1000, function()
      return ctrl.graph_engine:run().state == 'waiting_approval'
    end, 10)
    assert.are.equal('waiting_approval', ctrl.graph_engine:run().state)
    assert.are.equal(0, #executed)

    -- Reject -> routes cleanly to n_no
    assert.is_true(ctrl.graph_engine:approve(false))
    vim.wait(3000, function()
      return ctrl.graph_engine:run().state == 'completed' and not ctrl:busy()
    end, 15)
    assert.are.same({ 'n_no' }, executed)

    vim.fn.delete(root, 'rf')
  end)

  it('persists across session save/restore, never duplicates completed nodes, and guards interrupted running nodes', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local ran = {}
    local backend = Mock.new(function(messages)
      local nid = (messages[#messages].content or ''):match('Node ([%w_%-]+)')
      table.insert(ran, nid)
      return { content = 'done ' .. tostring(nid), usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    -- Construct a saved mid-flight state: n1 succeeded, n2 was running when interrupted, n3 pending
    ctrl.session.graph_state = {
      version = 1,
      state = 'running',
      mode = 'auto',
      original_request = '3-step pipeline',
      approved_constraints = {},
      graph = TaskGraph.validate({
        version = 1,
        graph_id = 'G-res',
        revision = 1,
        objective = '3-step pipeline',
        nodes = {
          { id = 'n1', type = 'agent', title = 'Step 1', task = 'Step 1' },
          { id = 'n2', type = 'agent', title = 'Step 2', task = 'Step 2' },
          { id = 'n3', type = 'agent', title = 'Step 3', task = 'Step 3' },
        },
        edges = {
          { from = 'n1', to = 'n2', condition = 'success', priority = 1 },
          { from = 'n2', to = 'n3', condition = 'success', priority = 1 },
        },
      }),
      node_states = { n1 = 'succeeded', n2 = 'running', n3 = 'pending' },
      node_attempts = { n1 = 1, n2 = 1, n3 = 0 },
      node_run_counts = { n1 = 1, n2 = 1, n3 = 0 },
      node_loop_states = {},
      node_last_result = {},
      node_last_failure = {},
      node_feedback = {},
      completed_summaries = { n1 = 'step 1 artifact ready' },
      completed_artifacts = { n1 = { 's1.txt' } },
      edge_traversals = { ['n1->n2'] = 1 },
      ready_queue = {},
      active_node_id = 'n2',
      active_instance_id = 'n2#1',
      approved_instances = {},
      instances = { { instance_id = 'n1#1', node_id = 'n1', state = 'succeeded' } },
      usage = require('coagent.agent.usage').new(),
      node_usage = { n1 = require('coagent.agent.usage').new(), n2 = require('coagent.agent.usage').new(), n3 = require('coagent.agent.usage').new() },
      replan_count = 0,
      max_replans = 2,
    }

    -- Serialize & deserialize via Session, then restore Controller
    local data = ctrl.session:serialize()
    local restored_session = Session.deserialize(data)
    local cfg = Config.defaults()
    cfg.root = root
    cfg.mode = 'auto'
    cfg.auto.workspaces = { root }
    cfg.model = 'gpt-6.2-sol'
    local ctrl2 = Agent.build({ config = cfg, backend = backend, root = root, session = restored_session })

    local gr = ctrl2.graph_engine:run()
    assert.are.equal('paused', gr.state)
    assert.are.equal('blocked', gr.node_states.n2)
    assert.are.equal('n2', gr.resume_uncertain_node)

    -- Blind resume without retry/skip is refused!
    local ok_blind, err_blind = ctrl2.graph_engine:resume()
    assert.is_false(ok_blind)
    assert.is_truthy(tostring(err_blind):match('uncertain'))

    -- Explicit `resume({ action = 'skip' })` marks n2 complete and runs ONLY n3 (never duplicating n1!)
    assert.is_true(ctrl2.graph_engine:resume({ action = 'skip' }))
    vim.wait(3000, function()
      return ctrl2.graph_engine:run().state == 'completed' and not ctrl2:busy()
    end, 15)
    assert.are.same({ 'n3' }, ran)

    vim.fn.delete(root, 'rf')
  end)

  it('shares ONE logical task budget across nodes and stops immediately on manual /stop', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local ran = {}

    local backend = Mock.new(function(messages)
      local nid = (messages[#messages].content or ''):match('Node ([%w_%-]+)')
      table.insert(ran, nid)
      -- Each node spends 700 tokens; overall task cap is 1000 so node 2 must be blocked!
      return { content = 'spent 700 tokens', usage = { input_tokens = 500, output_tokens = 200 } }
    end)

    local ctrl = build_ctrl(root, backend, function(cfg)
      cfg.limits.max_task_tokens = 1000
    end)

    ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-bud',
      revision = 1,
      objective = 'Budget continuity check',
      nodes = {
        { id = 'n1', type = 'agent', title = 'Node 1', task = 'Run 1' },
        { id = 'n2', type = 'agent', title = 'Node 2', task = 'Run 2' },
        { id = 'n3', type = 'agent', title = 'Node 3', task = 'Run 3' },
      },
      edges = {
        { from = 'n1', to = 'n2', condition = 'success', priority = 1 },
        { from = 'n2', to = 'n3', condition = 'success', priority = 1 },
      },
    })

    vim.wait(3000, function()
      local r = ctrl.graph_engine:run()
      return r and (r.state == 'failed' or r.state == 'completed') and not ctrl:busy()
    end, 15)

    -- Node 1 uses 700, Node 2 pushes cumulative to 1400 >= 1000 -> Graph stops before Node 3!
    local r = ctrl.graph_engine:run()
    assert.are.equal('failed', r.state)
    assert.is_truthy(tostring(r.stop_reason):match('budget'))
    assert.is_false(vim.tbl_contains(ran, 'n3'))

    -- Manual stop cancels active graph immediately and prevents further execution
    ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-stop',
      revision = 1,
      objective = 'Manual stop test',
      nodes = {
        { id = 'n_gate', type = 'approval', title = 'Wait' },
        { id = 'n_after', type = 'agent', title = 'After', task = 'Should not run' },
      },
      edges = {
        { from = 'n_gate', to = 'n_after', condition = 'approved', priority = 1 },
      },
    })
    vim.wait(500, function()
      return ctrl.graph_engine:run().state == 'waiting_approval'
    end, 10)
    ctrl:stop('user cancel')
    assert.are.equal('cancelled', ctrl.graph_engine:run().state)
    assert.is_true(ctrl.graph_engine:run().user_stopped)

    vim.fn.delete(root, 'rf')
  end)

  it('integrates Task Director, Prompt Director, Supervisor (no per-node conflict), adaptive Replanning, and Research Mode template', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local director_calls = 0
    local task_director_calls = 0
    local supervisor_calls = 0
    local n1_calls = 0

    local backend = Mock.new(function(messages, _, req)
      local role = req.role or 'builder'
      local last = messages[#messages].content or ''
      if role == 'director' or role == 'prompt_director' then
        director_calls = director_calls + 1
        return {
          content = vim.json.encode({
            version = 1,
            action = 'enhance',
            intent = 'execution',
            objective = 'Produce final.out cleanly',
            execution_prompt = 'Focus on objective artifact verification.',
            constraints = { 'keep existing API' },
          }),
          usage = { input_tokens = 200, output_tokens = 80 },
        }
      elseif role == 'task_director' then
        task_director_calls = task_director_calls + 1
        if last:match('Current Graph') then
          -- Replan triggered after n2_bad fails: preserves n1, replaces n2_bad with n2_good
          return {
            content = vim.json.encode({
              reason = 'switch to working strategy while keeping completed n1',
              scope_expanded = false,
              graph = {
                version = 1,
                graph_id = 'G-int',
                revision = 2,
                objective = 'Produce final.out cleanly',
                constraints = { 'keep existing API' },
                nodes = {
                  { id = 'n1', type = 'agent', title = 'Prep', task = 'Prep step' },
                  { id = 'n2_good', type = 'agent', title = 'Working build', task = 'Write final.out', verification = { { type = 'artifact', path = 'final.out' } } },
                },
                edges = {
                  { from = 'n1', to = 'n2_good', condition = 'success', priority = 1 },
                },
              },
            }),
            usage = { input_tokens = 300, output_tokens = 120 },
          }
        end
        return {
          content = vim.json.encode({
            action = 'graph',
            graph = {
              version = 1,
              graph_id = 'G-int',
              revision = 1,
              objective = 'Produce final.out cleanly',
              constraints = { 'keep existing API' },
              nodes = {
                { id = 'n1', type = 'agent', title = 'Prep', task = 'Prep step' },
                { id = 'n2_bad', type = 'agent', title = 'Broken build', task = 'Attempt broken build', max_attempts = 1, verification = { { type = 'artifact', path = 'final.out' } } },
              },
              edges = {
                { from = 'n1', to = 'n2_bad', condition = 'success', priority = 1 },
              },
            },
          }),
          usage = { input_tokens = 300, output_tokens = 120 },
        }
      elseif role == 'supervisor' then
        supervisor_calls = supervisor_calls + 1
        return { content = 'DONE: final.out produced and verified.', usage = { input_tokens = 200, output_tokens = 40 } }
      elseif role == 'builder' or role == 'lead' then
        if last:match('Node n1') then
          n1_calls = n1_calls + 1
          return { content = 'Prep done.', usage = { input_tokens = 150, output_tokens = 30 } }
        elseif last:match('Node n2_bad') then
          return { content = 'Could not create final.out.', usage = { input_tokens = 150, output_tokens = 30 } }
        elseif last:match('Node n2_good') then
          util.write_file(root .. '/final.out', 'verified\n')
          return { content = 'Created final.out.', usage = { input_tokens = 150, output_tokens = 30 } }
        end
        return { content = 'ok', usage = { input_tokens = 100, output_tokens = 20 } }
      else
        return { content = 'eval ok', usage = { input_tokens = 80, output_tokens = 20 } }
      end
    end)
    backend.models = function()
      return { { id = 'gpt-6.2-sol', tools = true }, { id = 'gpt-6-luna', tools = true } }
    end

    local ctrl = build_ctrl(root, backend, function(cfg)
      cfg.roles.prompt_director.enabled = true
      cfg.roles.supervisor = true
      cfg.graph.enabled = true
      cfg.graph.max_replans = 2
      cfg.routing.mode = 'adaptive'
      cfg.routing.candidates = { 'gpt-6.2-sol', 'gpt-6-luna' }
    end)

    ctrl:submit('Produce final.out cleanly')
    vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed' and not ctrl:busy()
    end, 20)

    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal(2, r.graph.revision)
    assert.are.equal(1, r.replan_count)
    assert.are.equal(1, director_calls) -- Prompt Director ran ONCE, NOT per node!
    assert.are.equal(2, task_director_calls) -- 1 initial generate + 1 replan
    assert.are.equal(1, supervisor_calls) -- Supervisor ran ONCE at Graph completion, NOT per node!
    assert.are.equal(1, n1_calls) -- Completed n1 was preserved across replan, NOT re-run!
    assert.is_not_nil(util.read_file(root .. '/final.out'))

    -- Research template builds valid bounded research graph & blocks ResearchLoop collision
    local rg = TaskGraph.research_template('Test whether feature X improves F1', { max_cycles = 2 })
    assert.is_not_nil(rg)
    assert.is_true(#rg.nodes >= 6)

    vim.fn.delete(root, 'rf')
  end)

  it('preserves existing single-task behavior completely when graph is disabled (default)', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local td_calls = 0
    local backend = Mock.new(function(_, _, req)
      if req.role == 'task_director' then
        td_calls = td_calls + 1
      end
      return { content = 'Direct reply.', usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    ctrl:submit('Explain Lua metatables')
    vim.wait(2000, function()
      return not ctrl:busy()
    end, 10)
    assert.are.equal(0, td_calls)
    assert.is_nil(ctrl.graph_engine:run())

    vim.fn.delete(root, 'rf')
  end)

  it('runs the A/B/C/D Mock evaluation suite cleanly with honest comparative metrics', function()
    local EvalGraph = require('coagent.eval.graph_loop')
    local report = EvalGraph.run({ mode = 'mock' })
    assert.is_false(report.live_executed)
    assert.are.equal(4, #report.summary)
    local by_id = {}
    for _, s in ipairs(report.summary) do
      by_id[s.id] = s
    end
    -- D (+Adaptive Replan) outperforms A (Agent Loop) on complex/replan/verified tasks
    assert.is_true(by_id.D.task_success_rate > by_id.A.task_success_rate)
    assert.is_true(by_id.D.verified_task_rate > by_id.A.verified_task_rate)
    assert.are.equal(0, by_id.C.resume_duplicate_rate)
    assert.are.equal(0, by_id.D.resume_duplicate_rate)
    assert.is_true(by_id.A.simple_tokens <= by_id.C.simple_tokens)
    assert.are.equal('mock_control_mechanism_verification', report.evaluation_kind)
  end)

  it('enforces pre-call budget checks before Task Director, Decision, and Replanning LLM calls', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local ask_calls = 0
    local backend = Mock.new(function()
      ask_calls = ask_calls + 1
      return { content = '{}', usage = { input_tokens = 100, output_tokens = 50 } }
    end)

    -- 1. Session token budget already exhausted before submit -> 0 Task Director calls
    local ctrl = build_ctrl(root, backend, function(cfg)
      cfg.graph.enabled = true
      cfg.limits.max_session_tokens = 500
    end)
    ctrl.session.usage_totals = { requests = 1, tokens = 600, models = {}, roles = {} }
    ctrl:submit('Run complex pipeline')
    vim.wait(1500, function()
      return not ctrl:busy()
    end, 15)
    assert.are.equal(0, ask_calls)

    -- 2. Exhausted graph budget before replan & decision -> 0 additional LLM calls
    local ctrl2 = build_ctrl(root, backend, function(cfg)
      cfg.limits.max_task_tokens = 100
    end)
    ctrl2.graph_engine:start({
      version = 1,
      graph_id = 'G-prebud',
      revision = 1,
      objective = 'Decision budget check',
      nodes = {
        { id = 'd1', type = 'decision', title = 'Decide', task = 'Pick a or b', decision_options = { 'a', 'b' } },
        { id = 'na', type = 'agent', title = 'A', task = 'Do A' },
        { id = 'nb', type = 'agent', title = 'B', task = 'Do B' },
      },
      edges = {
        { from = 'd1', to = 'na', condition = 'decision:a', priority = 1 },
        { from = 'd1', to = 'nb', condition = 'decision:b', priority = 2 },
      },
    }, {
      initial_usage = { requests = 1, tokens = 150, models = {}, roles = {} },
    })
    vim.wait(1500, function()
      local r = ctrl2.graph_engine:run()
      return r and r.state == 'failed'
    end, 15)
    assert.are.equal('failed', ctrl2.graph_engine:run().state)
    assert.are.equal(0, ask_calls)

    vim.fn.delete(root, 'rf')
  end)

  it('invalidates modified artifacts and propagates invalidation transitively on resume without re-running unrelated nodes', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local ran = {}
    local backend = Mock.new(function(messages)
      local nid = (messages[#messages].content or ''):match('Node ([%w_%-]+)')
      table.insert(ran, nid)
      if nid == 'n1' then
        util.write_file(root .. '/a.txt', 'v1\n')
      elseif nid == 'n2' then
        util.write_file(root .. '/b.txt', 'derived_from_' .. vim.trim(util.read_file(root .. '/a.txt') or '') .. '\n')
      elseif nid == 'n_indep' then
        util.write_file(root .. '/indep.txt', 'untouched\n')
      elseif nid == 'n3' then
        util.write_file(root .. '/c.txt', 'final\n')
      end
      return { content = 'done ' .. tostring(nid), usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    local ctrl = build_ctrl(root, backend)
    ctrl.graph_engine:start({
      version = 1,
      graph_id = 'G-inv',
      revision = 1,
      objective = 'Transitive invalidation test',
      entry_nodes = { 'n1', 'n_indep' },
      nodes = {
        { id = 'n1', type = 'agent', title = 'N1', task = 'Write a.txt', verification = { { type = 'artifact', path = 'a.txt' } } },
        { id = 'n2', type = 'agent', title = 'N2', task = 'Write b.txt', depends_on = { 'n1' }, verification = { { type = 'artifact', path = 'b.txt' } } },
        { id = 'n_indep', type = 'agent', title = 'Indep', task = 'Write indep.txt', verification = { { type = 'artifact', path = 'indep.txt' } } },
        { id = 'n3', type = 'agent', title = 'N3', task = 'Write c.txt', depends_on = { 'n2', 'n_indep' }, verification = { { type = 'artifact', path = 'c.txt' } } },
      },
      edges = {
        { from = 'n1', to = 'n2', condition = 'verified', priority = 1 },
        { from = 'n2', to = 'n3', condition = 'verified', priority = 1 },
        { from = 'n_indep', to = 'n3', condition = 'verified', priority = 1 },
      },
    })
    vim.wait(4000, function()
      return ctrl.graph_engine:run().state == 'completed' and not ctrl:busy()
    end, 15)

    -- Pause at n3, tamper with n1's artifact a.txt on disk, then resume
    local gr = ctrl.graph_engine:run()
    gr.state = 'paused'
    gr.node_states.n3 = 'failed'
    util.write_file(root .. '/a.txt', 'externally_corrupted\n')
    ran = {}

    assert.is_true(ctrl.graph_engine:resume())
    vim.wait(4000, function()
      return gr.state == 'completed' and not ctrl:busy()
    end, 15)

    -- n1 invalidated (artifact modified) -> n2 transitively invalidated -> n3 runs; n_indep is NOT re-run!
    assert.is_true(vim.tbl_contains(ran, 'n1'))
    assert.is_true(vim.tbl_contains(ran, 'n2'))
    assert.is_true(vim.tbl_contains(ran, 'n3'))
    assert.is_false(vim.tbl_contains(ran, 'n_indep'))

    vim.fn.delete(root, 'rf')
  end)

  it('prevents resume skip from bypassing approval gates or mandatory verification, and blocks silent fallback in review mode', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local builder_calls = 0
    local backend = Mock.new(function(_, _, req)
      if req.role == 'task_director' then
        return { content = 'not valid json at all', usage = { input_tokens = 100, output_tokens = 20 } }
      end
      builder_calls = builder_calls + 1
      return { content = 'mutated', usage = { input_tokens = 100, output_tokens = 20 } }
    end)

    -- 1. In graph.mode = 'review', invalid Task Director output must NOT silently run builder
    local ctrl = build_ctrl(root, backend, function(cfg)
      cfg.graph.enabled = true
      cfg.graph.mode = 'review'
    end)
    ctrl:submit('Refactor core module')
    vim.wait(2000, function()
      return not ctrl:busy()
    end, 15)
    assert.are.equal(0, builder_calls)

    -- 2. resume skip refuses approval gate & fails verification when required artifact is missing
    local ctrl2 = build_ctrl(root, backend)
    ctrl2.session.graph_state = {
      version = 1,
      state = 'paused',
      mode = 'auto',
      original_request = 'safety test',
      approved_constraints = {},
      graph = TaskGraph.validate({
        version = 1,
        graph_id = 'G-safe',
        revision = 1,
        objective = 'safety test',
        nodes = {
          { id = 'n_app', type = 'approval', title = 'Gate' },
          { id = 'n_ver', type = 'agent', title = 'Verified work', task = 'Write req.out', verification = { { type = 'artifact', path = 'req.out' } } },
        },
        edges = {
          { from = 'n_app', to = 'n_ver', condition = 'approved', priority = 1 },
        },
      }),
      node_states = { n_app = 'blocked', n_ver = 'pending' },
      node_attempts = { n_app = 1, n_ver = 0 },
      node_run_counts = { n_app = 1, n_ver = 0 },
      node_loop_states = {},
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
      resume_uncertain_node = 'n_app',
      approved_instances = {},
      instances = {},
      usage = require('coagent.agent.usage').new(),
      node_usage = { n_app = require('coagent.agent.usage').new(), n_ver = require('coagent.agent.usage').new() },
      replan_count = 0,
      max_replans = 1,
    }
    local ok_app, err_app = ctrl2.graph_engine:resume({ action = 'skip' })
    assert.is_false(ok_app)
    assert.is_truthy(tostring(err_app):match('cannot skip approval gate'))

    -- Now test interrupted verified node with missing artifact: skip MUST refuse and stay blocked!
    ctrl2.session.graph_state.node_states.n_app = 'succeeded'
    ctrl2.session.graph_state.node_states.n_ver = 'blocked'
    ctrl2.session.graph_state.resume_uncertain_node = 'n_ver'
    ctrl2.graph_engine:resume({ action = 'skip' })
    vim.wait(1500, function()
      return ctrl2.graph_engine:run().state == 'paused'
    end, 15)
    assert.are.equal('paused', ctrl2.graph_engine:run().state)
    assert.are.equal('blocked', ctrl2.graph_engine:run().node_states.n_ver)
    assert.are.equal('n_ver', ctrl2.graph_engine:run().resume_uncertain_node)

    -- Once artifact actually exists on disk, skip verifies objectively and completes!
    util.write_file(root .. '/req.out', 'verified\n')
    ctrl2.graph_engine:resume({ action = 'skip' })
    vim.wait(1500, function()
      return ctrl2.graph_engine:run().state == 'completed'
    end, 15)
    assert.are.equal('completed', ctrl2.graph_engine:run().state)
    assert.are.equal('succeeded', ctrl2.graph_engine:run().node_states.n_ver)

    vim.fn.delete(root, 'rf')
  end)

  it('exercises Decision LLM classifier, Supervisor CONTINUE -> Replan, Research freshness, and single_task zero-graph-state end-to-end', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local sup_calls = 0
    local ran_nodes = {}
    local backend = Mock.new(function(messages, _, req)
      local role = req.role or 'builder'
      local last = messages[#messages].content or ''
      if role == 'task_director' then
        if last:match('Current Graph') then
          -- Supervisor CONTINUE triggered replan: add n_extra after n_b
          return {
            content = vim.json.encode({
              reason = 'Supervisor requested final verification artifact',
              scope_expanded = false,
              graph = {
                version = 1,
                graph_id = 'G-e2e',
                revision = 2,
                objective = 'Decide route and complete',
                nodes = {
                  { id = 'n_dec', type = 'decision', title = 'Choose path', task = 'Pick path_a or path_b', decision_options = { 'path_a', 'path_b' } },
                  { id = 'n_a', type = 'agent', title = 'Path A', task = 'Run A' },
                  { id = 'n_b', type = 'agent', title = 'Path B', task = 'Run B' },
                  { id = 'n_extra', type = 'agent', title = 'Extra', task = 'Write extra.txt', verification = { { type = 'artifact', path = 'extra.txt' } } },
                },
                edges = {
                  { from = 'n_dec', to = 'n_a', condition = 'decision:path_a', priority = 1 },
                  { from = 'n_dec', to = 'n_b', condition = 'decision:path_b', priority = 2 },
                  { from = 'n_b', to = 'n_extra', condition = 'success', priority = 1 },
                },
              },
            }),
            usage = { input_tokens = 200, output_tokens = 100 },
          }
        end
        if last:match('simple question') then
          return {
            content = vim.json.encode({ action = 'single_task', reason = 'simple question' }),
            usage = { input_tokens = 100, output_tokens = 30 },
          }
        end
        return {
          content = vim.json.encode({
            action = 'graph',
            graph = {
              version = 1,
              graph_id = 'G-e2e',
              revision = 1,
              objective = 'Decide route and complete',
              nodes = {
                { id = 'n_dec', type = 'decision', title = 'Choose path', task = 'Pick path_a or path_b', decision_options = { 'path_a', 'path_b' } },
                { id = 'n_a', type = 'agent', title = 'Path A', task = 'Run A' },
                { id = 'n_b', type = 'agent', title = 'Path B', task = 'Run B' },
              },
              edges = {
                { from = 'n_dec', to = 'n_a', condition = 'decision:path_a', priority = 1 },
                { from = 'n_dec', to = 'n_b', condition = 'decision:path_b', priority = 2 },
              },
            },
          }),
          usage = { input_tokens = 200, output_tokens = 100 },
        }
      elseif role == 'graph_decision' then
        return { content = vim.json.encode({ decision = 'path_b', reason = 'evidence favors path_b' }), usage = { input_tokens = 120, output_tokens = 30 } }
      elseif role == 'supervisor' then
        sup_calls = sup_calls + 1
        if sup_calls == 1 then
          return { content = 'CONTINUE: missing extra.txt artifact', usage = { input_tokens = 150, output_tokens = 30 } }
        end
        return { content = 'DONE: all requirements verified', usage = { input_tokens = 150, output_tokens = 30 } }
      else
        local nid = last:match('Node ([%w_%-]+)')
        if nid then
          table.insert(ran_nodes, nid)
          if nid == 'n_extra' then
            util.write_file(root .. '/extra.txt', 'ok\n')
          end
        end
        return { content = 'done ' .. tostring(nid or 'direct'), usage = { input_tokens = 100, output_tokens = 20 } }
      end
    end)

    -- 1. single_task passthrough leaves session.graph_state == nil
    local ctrl0 = build_ctrl(root, backend, function(cfg)
      cfg.graph.enabled = true
    end)
    ctrl0:submit('This is a simple question')
    vim.wait(2000, function()
      return not ctrl0:busy()
    end, 15)
    assert.is_nil(ctrl0.session.graph_state)

    -- 2. Full Decision -> Path B -> Supervisor CONTINUE -> Replan -> n_extra -> Supervisor DONE
    local ctrl = build_ctrl(root, backend, function(cfg)
      cfg.graph.enabled = true
      cfg.graph.max_replans = 2
      cfg.roles.supervisor = true
    end)
    ctrl:submit('Decide route and complete')
    vim.wait(6000, function()
      local r = ctrl.graph_engine:run()
      return r and r.state == 'completed' and not ctrl:busy()
    end, 20)

    local r = ctrl.graph_engine:run()
    assert.are.equal('completed', r.state)
    assert.are.equal(2, r.graph.revision)
    assert.are.equal(1, r.replan_count)
    assert.are.equal(2, sup_calls)
    assert.are.same({ 'n_b', 'n_extra' }, ran_nodes)
    assert.are.equal('skipped', r.node_states.n_a)
    assert.are.equal('done', r.supervisor_verdict)

    -- 3. Research Ledger freshness: stale pre-existing research.md entry must NOT pass new node verification
    local root_r = vim.fn.tempname()
    vim.fn.mkdir(root_r, 'p')
    local RL = require('coagent.agent.research_ledger')
    local stale_calls = 0
    local backend_r = Mock.new(function()
      stale_calls = stale_calls + 1
      return { content = 'Claimed done without updating research.md.', usage = { input_tokens = 100, output_tokens = 20 } }
    end)
    local ctrl_r = build_ctrl(root_r, backend_r, function(cfg)
      cfg.research.enabled = true
    end)
    -- Seed pre-existing entry BEFORE the node starts
    RL.upsert(ctrl_r.ledger, 'evidence', { id = 'EV-001', title = 'Old evidence', kind = 'experiment', summary = 'pre-existing' })
    ctrl_r.graph_engine:start({
      version = 1,
      graph_id = 'G-rfresh',
      revision = 1,
      objective = 'Require fresh research progress',
      nodes = {
        { id = 'n_res', type = 'agent', title = 'Record fresh evidence', task = 'Add new EV-* to research.md', max_attempts = 1, verification = { { type = 'research_ledger', expect = 'evidence_or_hypothesis' } } },
      },
      edges = {},
    }, { max_replans = 0 })
    vim.wait(3000, function()
      local rr = ctrl_r.graph_engine:run()
      return rr and (rr.state == 'failed' or rr.state == 'completed') and not ctrl_r:busy()
    end, 15)
    assert.are.equal('failed', ctrl_r.graph_engine:run().state)
    assert.are.equal('failed', ctrl_r.graph_engine:run().node_last_result.n_res.verification_status)
    assert.are.equal(1, ctrl_r.graph_engine:run().node_run_counts.n_res)
    vim.fn.delete(root_r, 'rf')

    vim.fn.delete(root, 'rf')
  end)
end)
