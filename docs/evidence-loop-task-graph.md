# Evidence-driven Loop & Task Graph Engine (`coagent.nvim`)

Architecture, implementation design, safety invariants, evaluation results, and usage guide for the 3-layer **Harness / Loop / Graph** execution model in `coagent.nvim`.

---

## 1. Three-Layer Architecture Mapping (Harness / Loop / Graph)

| Layer | Responsibility | Existing `coagent.nvim` Components (Reused) | Newly Added Components |
|---|---|---|---|
| **Harness Engineering** | Tools, context, memory, permissions, OS sandbox, budgets, sessions, pricing | `Harness`, `ContextManager`, `Ledger` / `RepoIntel`, `TaskBoard` (`CTX-*`), `Permissions` / `Judge` / `Sandbox`, `Usage` / `Pricing` / `Monthly`, `Session` / `Checkpoints`, `Experiments` / `Processes`, `ModelRouter` / `ExecutionRouter` | Protected `CTX-GRAPH` / `CTX-NODE` entries in `task_board.lua`; lossless `Usage.merge()` & `Usage.tokens()`; `session.graph_state` persistence & rewind |
| **Loop Engineering** | Objective verification, failure taxonomy, structured progress & stop guards | `Controller:_loop()`, `FinalCheck` (Gate/Critic), `Supervisor`, `ResearchLoop`, `Loop` (`/loop`) | `lua/coagent/agent/evidence_loop.lua` (deterministic evidence collector, 3-axis result schema, failure classifier, `SUCCESS / RETRY / REPAIR / REPLAN / NEED_USER / STOP` transitions, standalone opt-in `evidence_loop`) |
| **Graph Engineering** | Explicit task decomposition, dependencies, joins, safe branching, bounded cycles, human gates, adaptive replanning | `PromptDirector` + `TaskSpec`, `Lead / Worker`, `ResearchLedger`, `UI Timeline / Winbar` | `lua/coagent/agent/task_graph.lua` (Schema v1, safe condition evaluator, strict validator, diff, Research template, TUI formatter), `lua/coagent/agent/graph_engine.lua` (deterministic Lua execution engine), `lua/coagent/agent/task_director.lua` (Task Director LLM role + bounded replanning) |

---

## 2. Role & Responsibility Separation

```
User Request (immutable)
    │
    ▼
Prompt Director (WHAT to achieve → Task Spec v1)
    │
    ▼
Task Director (HOW work is structured globally → Task Graph v1, or `single_task` passthrough)
    │
    ▼
Graph Execution Engine (Deterministic Lua state machine; ZERO LLM in scheduler)
    ├─ Node (agent):    Lead / Builder / Worker + Evidence-driven Loop
    ├─ Node (verify):   Deterministic command / artifact / Research Ledger checks (via Permissions + Sandbox)
    ├─ Node (decision): Deterministic rule check or bounded single-turn read-only JSON classifier
    ├─ Node (approval): Human-in-the-loop gate (`/graph approve` / `/graph reject`)
    └─ Node (terminal): Clean graph completion
    │
    ▼
Supervisor (evaluated ONCE at Graph completion → DONE / NEED_USER / structured CONTINUE→Replan)
```

Key anti-conflict invariants:
- Prompt Director and Task Director NEVER re-run on every node execution (only at task admission and bounded replanning).
- Standalone `evidence_loop` is automatically skipped inside Graph nodes because `GraphEngine` owns node-level retries — zero nested retry amplification.
- `Supervisor.after_turn` is suppressed on intermediate nodes (`suppress_supervisor = true`) and runs once at Graph completion so it never competes with Graph Engine transitions.
- `ResearchLoop` and `GraphEngine` are mutually guarded so `ResearchLoop` cannot recursively launch Graphs.

---

## 3. Data Schemas & State Transitions

### 3.1 Structured Execution Result (`lua/coagent/agent/evidence_loop.lua`)
Separates three independent axes:
- `execution_status`: `completed | failed | cancelled | paused | blocked`
- `verification_status`: `passed | failed | unverified | not_required | inconclusive`
- `goal_status`: `achieved | not_achieved | partially_achieved | hypothesis_supported | hypothesis_refuted | inconclusive | unknown`

Epistemic guarantees:
- Deterministic evidence (`command_result`, `test_result`, `build_check`, `artifact`, `schema_check`, `experiment_result`, `background_process`, `user_approval`, `research_ledger`) is strictly separated from `model_inferred` notes (`review_verdict`, `model_claim`).
- Critic LGTM, Supervisor DONE, or model self-claims **alone** can NEVER set `verification_status = 'passed'` or `objective_verified = true` when verification is required or files were edited.
- Scientific hypothesis refutation (`execution_status = 'completed'`, `verification_status = 'passed'`, `goal_status = 'hypothesis_refuted'`) is classified as a valid **SUCCESS** of the experiment step, distinct from `implementation_error` or `test_failure`.

Transitions:
- `SUCCESS` · `RETRY` (transient `environment_error`) · `REPAIR` (actionable failure with concrete evidence brief) · `REPLAN` (repeated identical failure, no structural progress, or exhausted attempts when replanning is enabled) · `NEED_USER` (`permission_blocked` / `user_decision_required`) · `STOP` (manual stop, budget/time limit, or non-retryable failure).

### 3.2 Task Graph Schema v1 & Strict Validator (`lua/coagent/agent/task_graph.lua`)
- Node types: `agent`, `verify`, `decision`, `approval`, `terminal`.
- Safe Condition Language (ZERO arbitrary Lua `loadstring` / `eval`):
  - String enums: `always`, `default`, `success`, `failure`, `verified`, `unverified`, `goal_achieved`, `goal_not_achieved`, `hypothesis_supported`, `hypothesis_refuted`, `inconclusive`, `retryable`, `approved`, `rejected`, `decision:<label>`.
  - Structured comparisons: `{ field = 'exit_code'|'passed'|'failed'|'attempt'|'decision'|'failure_type'|'execution_status'|'verification_status'|'goal_status'|'metric.<name>', op = 'eq'|'ne'|'gt'|'gte'|'lt'|'lte'|'in', value = ... }`.
- Pre-execution validation (`TaskGraph.validate`) rejects:
  - Duplicate/invalid node IDs, unknown edge/`depends_on` targets, unreachable orphan nodes, missing entry or termination points, ambiguous duplicate branches on decision/approval nodes.
  - Any cycle lacking a finite `max_traversals` bound.
  - Privilege-escalation keys (`allow_tools`, `bypass_sandbox`, `bypass_permissions`, etc.), budgets exceeding Controller caps, disallowed models, consultation/explanation intents turned into mutating nodes, or dropped user-approved constraints.

- **Freshness guarantees**:
  - Pre-edit test results (`seq <= edit_seq`) are marked `stale = true` and NEVER satisfy post-edit verification after subsequent file edits.
  - Read-only `experiments` list/show calls over old runs (`exp_id <= exp_id_start`) are never recorded as fresh `experiment_result` evidence.
  - `research_ledger` verification specs compare `ResearchLedger.progress_snapshot` before vs. after each node so pre-existing entries in `research.md` cannot satisfy a new node.
- **Completed-node revalidation & transitive invalidation**: On `/graph resume`, `/graph replan`, and `/graph edit`, every `succeeded` node is re-checked against its definition fingerprint and recorded artifact SHA-256 hashes on disk; modified/deleted artifacts or changed definitions invalidate the node and propagate invalidation transitively to downstream dependents without re-running unrelated completed nodes.
- **No-bypass resume & fallback**: `/graph resume skip` refuses to skip `approval` / `approval_required` gates and executes objective deterministic verification specs before allowing skip on verified nodes; `graph.mode = 'review'` never silently falls back to unreviewed mutating execution if Task Director validation fails.
- **Pre-call budget enforcement**: Task, cumulative Graph, session, and monthly budgets are checked BEFORE every LLM call (Prompt Director, Task Director generation/repair/replan, Decision node, Worker, and Graph-level Supervisor).

### 3.3 Persistence, Budget Integrity & Safe Resume (`lua/coagent/agent/graph_engine.lua`)
- **One logical task budget**: `GraphEngine:cumulative_usage(active_task)` merges all completed nodes, Director/Replan calls, Decision calls, Supervisor calls, and in-flight node usage into `Controller:budget_usage()`. Switching nodes NEVER resets `max_task_tokens` or `max_task_credits`. Per-node `node.budget` is enforced strictly as a tighter sub-cap.
- **Cycle instance history**: Every node execution allocates an immutable `instance_id` (`<node_id>#<seq>`) so cyclic revisits never overwrite earlier attempt evidence.
- **Safe restore & resume**: `session.graph_state` persists via `Session:serialize` / `Session:checkpoint`. Already-`succeeded` nodes are NEVER re-executed on `/graph resume`. Any node that was `running` when interrupted is marked `blocked` (`resume_uncertain_node`) so the user must explicitly confirm `/graph resume retry` or `/graph resume skip` rather than blindly re-running edits or experiments.
- **Manual stop finality**: `/stop` or `/graph stop` sets `user_stopped = true` and `state = 'cancelled'`, preventing any automatic retry or replanning.

---

## 4. Configuration & Usage

```lua
require('coagent').setup({
  -- Optional standalone Evidence-driven Loop (without Graph)
  evidence_loop = {
    enabled = false,
    max_attempts = 3,
    max_same_failure = 2,
    max_no_progress = 2,
    require_verification_on_edits = true,
  },
  -- Optional Task Director role settings
  roles = {
    task_director = {
      enabled = false,
      model = nil, -- falls back to strong -> lead -> advisor -> critic -> builder
      effort = 'medium',
      mode = 'auto', -- 'auto' | 'review' | 'off'
    },
  },
  -- Optional Task Graph Engine
  graph = {
    enabled = false,
    mode = 'auto', -- 'auto' | 'review' | 'off'
    max_nodes = 20,
    max_node_attempts = 3,
    max_replans = 3,
    max_concurrency = 1, -- sequential v1
    combine_with_prompt_director = false, -- true = single combined LLM call
  },
})
```

### Slash & Ex Commands (`/graph`, `:CoagentGraph`)
- `/graph` or `/graph status` — show active Task Graph checklist, revision, budget consumption, and config
- `/graph on` / `/graph off` / `/graph default` — toggle Task Graph for the current session
- `/graph mode <auto|review|off>` — switch between automatic execution and pre-execution review
- `/graph <task>` — one-shot Task Graph run for `<task>`
- `/graph approve` / `/graph reject` — approve or reject pending Graph review, approval node, or RQ change
- `/graph edit [json]` — open scratch JSON buffer to edit & re-validate the Graph before approval
- `/graph stop` — cancel the entire Graph immediately
- `/graph resume [retry|skip]` — resume paused/failed/interrupted Graph (requires `retry` or `skip` for an interrupted in-flight node)
- `/graph replan [note]` — trigger bounded Task Director replanning while preserving completed nodes
- `/graph research <goal>` — start the Research Mode bounded-cycle Graph template backed by `research.md`
- `/model task_director` — pick the model for Task Director

---

## 5. Controlled A / B / C / D Control-Mechanism Verification (`EVAL_SUITE=graph make eval`)

Deterministic scripted Mock verification (`evaluation_kind = 'mock_control_mechanism_verification'`, `live_executed = false`) comparing 4 conditions with identical model (`gpt-6.2-sol`) across 6 scenarios (`g1_simple_edit`, `g2_test_failure_repair`, `g3_multi_stage_branch`, `g4_unrecoverable_replan`, `g5_research_refuted`, `g6_interrupted_resume`). The mock backend NEVER branches on condition flags—responses depend strictly on messages, role, and workspace state so differences reflect control-loop/graph mechanics alone.

> **Important distinction**: Mock trials verify control-mechanism behavior (repair feedback, verification gating, bounded replanning, resume deduplication) and are **NOT** a live LLM capability benchmark. Live LLM evaluation should be run separately with an explicit budget and model configuration.

| Condition | Pass | Verified | Recovery | SameFail | UnnecWork | ResumeDup | SimpleTok | TotalTok | Credits | ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| A: Agent Loop | 33% (2/6) | 0% | 0% | 0% | 0 | 100% | 1,710 | 9,200 | 2.6800 | 141 |
| B: +Evidence Loop | 50% (3/6) | 33% | 50% | 0% | 0 | 100% | 1,710 | 11,530 | 3.3300 | 162 |
| C: +Task Graph | 83% (5/6) | 83% | 50% | 17% | 0 | 0% | 2,390 | 22,240 | 6.9200 | 358 |
| D: +Adaptive Replan | 100% (6/6) | 100% | 100% | 17% | 0 | 0% | 2,390 | 24,590 | 7.7500 | 379 |

Key takeaways:
- **Simple tasks (`SimpleTok`)**: A and B remain lower-cost (`1,710` tokens) than C/D (`2,390` tokens) even when Task Director chooses `single_task` passthrough — confirming Graph mode should stay opt-in for multi-stage/complex workflows.
- **Complex & failure-recovery tasks**: Objective evidence gating (B) lifts verified failure recovery from `0%` to `50%`; structured Task Graph execution (C) lifts verified completion to `83%` and eliminates duplicate work on resume (`ResumeDup: 100% → 0%`); adaptive replanning (D) recovers from dead-end approaches while preserving completed nodes (`100%` pass, `100%` verified).

Live evaluation (opt-in, real CopilotChat backend with budget guard):
```bash
EVAL_SUITE=graph EVAL_MODE=live EVAL_MAX_CREDITS=30 EVAL_TASKS=g1_simple_edit,g2_test_failure_repair make eval
```

---

## 6. Known Limitations & Future Roadmap

1. **Sequential execution v1 (`max_concurrency = 1`)**: Fan-in/join dependencies and branching are fully supported, while actual concurrent multi-node editing/experiment execution (requiring isolated worktrees, shared GPU/memory reservation, and concurrent budget reservation) is deferred to a follow-up phase.
2. **Mock vs. Live evaluation**: Reported benchmark numbers above are deterministic Mock trials (`live_executed = false`); real-model validation should be run incrementally with `EVAL_SUITE=graph EVAL_MODE=live EVAL_MAX_CREDITS=...`.
3. **Research Loop coexistence**: Existing `/research loop` remains fully supported for backward compatibility alongside `/graph research <goal>`.
