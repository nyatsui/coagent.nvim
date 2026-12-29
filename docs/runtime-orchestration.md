# Runtime-Agnostic Research & Development Orchestration

## 0. Background & Design Philosophy

`coagent.nvim` evolves from a GitHub Copilot–coupled coding assistant into a **Runtime-Agnostic Research & Development Orchestration Platform** using a **two-layer agent loop**:

```mermaid
flowchart TB
    subgraph Outer["Outer Orchestration Layer (coagent.nvim)"]
        direction LR
        Dir["Prompt Director &<br/>Task Director"]
        Graph["Task Graph Engine<br/>(Sequential / Parallel Worktrees)"]
        Loop["Evidence Loop &<br/>Final Check (Critic Loop) &<br/>Supervisor"]
        State["Research Ledger · Experiment Log<br/>Ledger Audit · Consolidation"]
    end

    subgraph Policy["Unified Role Target & Policy Gateway"]
        RT["Roles.resolve_role_target()<br/>Runtime.check_role_policy()<br/>(allowed_runtimes · project_policies · readonly)"]
    end

    subgraph Runtimes["Inner Pluggable Official Runtimes"]
        direction LR
        Native["native<br/>CopilotChat.nvim<br/>(Lead/Worker · Advisor · Explorers)"]
        Codex["codex<br/>codex app-server<br/>(JSON-RPC 2.0)"]
        Agy["antigravity<br/>agy acp / stream-json<br/>(--sandbox)"]
        CC["claude_code<br/>(held stub)"]
    end

    Dir --> RT
    Graph --> RT
    RT --> Runtimes
    Runtimes -- "Normalized Result +<br/>Objective Workspace Diff +<br/>by_runtime Usage" --> Loop
    Loop <--> State
```

- **Outer Orchestration Layer (`coagent.nvim`)**: Owns long-horizon research and engineering value — `Task Director` / `Task Graph`, `Evidence Loop`, `Research Loop`, `Research Ledger`, `Experiment Lifecycle Management`, `Ledger Audit`, `Verified Consolidation`, `Counterfactual Routing`, and `Permissions / Budget / Quality Gates`.
- **Inner Execution Layer (Pluggable Agent Runtimes)**: Executes individual tasks via official harnesses without duplicating their internal tool loops:
  - **Native Runtime (`native`)**: Existing `coagent.nvim` harness + GitHub Copilot (`CopilotChat.nvim`) / `Mock` backend — preserved 100% intact.
  - **Codex Runtime (`codex`)**: Official OpenAI **Codex App Server** (`codex app-server`, JSON-RPC 2.0 over stdio: `initialize`, `thread/start`, `thread/resume`, `turn/start`, `turn/interrupt`, `item/*/requestApproval`, `turn/completed`).
  - **Antigravity Runtime (`antigravity`)**: Official Google **Antigravity** runtime (`agy acp` JSON-RPC 2.0 ACP when supported, or official `agy --print --output-format stream-json` CLI with `--sandbox` and `--conversation` resume on CLI `v1.1.x`).
  - **Claude Code (`claude_code`)**: Architectural slot only — **held / non-executable** until official OSS distribution terms with Anthropic are confirmed.

### Strict Terms & Security Principles (Phase 10)

- **Official auth & harnesses only**: Never extract or reuse external OAuth tokens, never call unofficial APIs, never bypass official sandboxes or usage limits, never auto-switch accounts/runtimes to circumvent quotas.
- **No auto-approval**: External runtime approval requests (`item/*/requestApproval`, `session/request_permission`) are forwarded directly to `coagent`'s approval UI (`WAITING_APPROVAL`).
- **Capability honesty**: Unknown usage/metrics are recorded as `nil` / `unknown` (never fabricated as `0`); incompatible billing units across services are never converted into a single synthetic credit number.
- **Readonly safety**: Forced read-only tasks are never dispatched to an external runtime whose `capabilities.readonly_enforcement ~= true`.
- **Secret & scope protection**: Context packets sent to external runtimes are bounded via existing digest/search builders (never dumping the entire Ledger), redacted via `util.redact()`, and exclude credentials/account info.

## Phase 0: Existing Module Reuse Map

| Existing Module | Reused As-Is / Extended | New Duplication Avoided |
|---|---|---|
| `agent/controller.lua` | Keeps Native loop untouched; adds `_run_external_runtime()` emitting identical timeline/approval/done events | Reuses `ui/view.lua`, `session.lua`, `changes`, `pending_approval` |
| `agent/task_graph.lua` & `agent/graph_engine.lua` | Extends node schema with optional `runtime`, `isolation`, `parallel_group`; dispatches per-node runtime & worktree-isolated parallel branches | No new workflow/DAG engine |
| `tools/worktree.lua` | Reused directly for isolated parallel node execution & pre/post diff observation | No duplicate worktree manager |
| `agent/evidence_loop.lua` | Evaluates deterministic post-task diffs, exit codes, tests, artifacts regardless of runtime; treats external self-claims as `model_inferred` | No separate runtime verifier |
| `agent/research_loop.lua` | Drives outer research cycles over active runtime or Task Graph | No separate outer loop |
| `agent/research_ledger.lua` & `agent/experiments.lua` | Adds optional `Runtime`, `RuntimeVersion`, `RuntimeSession`, `Model`, `GraphNode` provenance fields; reuses `digest()` for selective context supply | No separate database |
| `agent/repo_intel.lua`, `code_analysis.lua`, `consolidation.lua` | Adds `runtime_audit` checks into existing `/ledger audit` & `/research audit`; gates external-runtime code via existing Verified Consolidation | No separate audit/consolidation subsystem |
| `agent/routing_ledger.lua` & `execution_router.lua` | Adds `runtime_id`, `billing_unit`, and deterministic runtime policies (`manual`, `fixed_graph`, `node_specified`, `capability_based`, `empirical_assisted`, `independent_verification`) | Reuses existing OPE/UCB/policy/rollback engine |
| `init.lua`, `plugin/coagent.lua`, `ui/slash.lua`, `ui/view.lua` | Extends model picker & adds `/runtime`, `:CoagentRuntime`, winbar runtime badge, `/new` carry | Preserves existing `/model`, `:CoagentModel` |

## New Modules (Minimal Surface)

- `lua/coagent/runtime/init.lua`: Runtime registry, capability contract, bounded context packet builder, security/readonly/information-sharing guards, normalized result structure.
- `lua/coagent/runtime/native.lua`: Thin Native Runtime adapter wrapping existing `Controller` + `CopilotChat`/`Mock`.
- `lua/coagent/runtime/codex.lua`: Official Codex App Server JSON-RPC 2.0 stdio adapter (with injectable transport for CI/offline fixture tests).
- `lua/coagent/runtime/antigravity.lua`: Official Antigravity ACP / `agy stream-json` CLI adapter (auto-probing installed CLI capabilities, with injectable transport for CI tests).
- `lua/coagent/runtime/claude_code.lua`: Held stub (non-executable until OSS terms confirmed).
- `lua/coagent/runtime/mock.lua`: Deterministic Mock External Runtime for unit/integration/orchestration evaluation tests.
- `lua/coagent/eval/orchestration.lua`: Conditions A–H orchestration value evaluation suite (short-term + long-term multi-task scenarios, strict Mock vs Live separation).

## Official Terms & Protocol Verification Record

- **Verified Date**: `2026-12-26`
- **OpenAI Codex**:
  - Protocol: Official `codex app-server` JSON-RPC 2.0 over stdio (`initialize`, `initialized`, `thread/start`, `thread/resume`, `turn/start`, `turn/interrupt`, `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `turn/completed`).
  - References: `https://developers.openai.com/blog/codex-as-a-platform`, `https://openai.com/policies/terms-of-use/`
  - Local probe on build host: `codex` CLI not installed in sandbox; protocol validated via official JSON-RPC fixtures and graceful `available() -> false` reporting.
- **Google Antigravity**:
  - Protocol: Official `agy acp` (JSON-RPC 2.0 ACP: `initialize`, `session/new`, `session/prompt`, `session/update`, `session/request_permission`, `session/cancel`) when supported, and official `agy --print --output-format stream-json --sandbox` CLI (`--conversation` resume, `--mode plan|accept-edits`, `--model`, `--effort`).
  - Reference: `https://antigravity.google/terms/`
  - Local probe on build host: live-verified on both `agy v1.1.27` (`--output-format stream-json --sandbox --print=<prompt>`) and `agy v1.6.4` (`agy acp` JSON-RPC 2.0 with `session/new`, `session/load` resume with history replay suppression, `session/request_permission` approval forwarding, and Zero-Copilot E2E orchestration including required Supervisor verdict).
- **Anthropic Claude Code**:
  - Reference: `https://code.claude.com/docs/en/legal-and-compliance`
  - Status: **Held** — architectural slot registered with `held = true`, `available() -> false`; execution disabled pending explicit OSS integration confirmation.

---

## Implementation Summary & Verification Record (Phases 0–12)

### New Minimal Runtime Modules (`lua/coagent/runtime/`)
- `init.lua`: Runtime registry, capability normalization, `probe()` / `probe_all()`, `check_policy()` (held/allowlist/availability/readonly enforcement), bounded redacted `build_context_packet()`, non-fabricating `normalize_result()`, objective `snapshot_workspace_files()` / `diff_workspace_snapshots()`.
- `native.lua`: Thin Native Runtime wrapper preserving 100% of existing CopilotChat / Mock harness.
- `codex.lua`: Official OpenAI Codex App Server (`codex app-server`) JSON-RPC 2.0 stdio adapter (`initialize` -> `initialized`, `thread/start` / `thread/resume`, `turn/start` / `turn/interrupt`, streaming deltas/items/usage, bidirectional approval forwarding with safe decline default, rate-limit detection, timeout/cancel cleanup).
- `antigravity.lua`: Official Google Antigravity adapter auto-probing `agy acp` (JSON-RPC 2.0 + `session/request_permission`) or `agy --print --output-format stream-json --sandbox` (`--conversation`, `--mode plan`, never passing `--dangerously-skip-permissions`).
- `claude_code.lua`: Held stub (`held = true`, `available() == false`, refuses execution).
- `mock.lua`: Deterministic offline Mock External Runtime for CI tests and A–H evaluation.

### Extended Existing Orchestration Modules (Maximal Reuse)
- `config.lua`, `session.lua`, `controller.lua`, `init.lua`, `ui/slash.lua`, `ui/view.lua`, `plugin/coagent.lua`: `/runtime`, `:CoagentRuntime`, `rt:<id>` status bar indicator, approval UI forwarding, optional `confirm_external_context`, session persistence & `/new` carry.
- `task_graph.lua`, `graph_engine.lua`: Graph `default_runtime`, per-node `runtime`, `isolation = 'worktree'`, `max_concurrency`, and safe parallel execution in isolated Git worktrees via `tools/worktree.lua`.
- `evidence_loop.lua`: Objectively observed external diffs merged with deterministic checks; external runtime self-reports strictly tagged `model_inferred` (never `verified`).
- `research_ledger.lua`, `experiments.lua`: `observed_by_external_runtime` trust level, `Runtime` / `Runtime version` / `Runtime session` / `Model` / `Graph node` fields, and honest `'partial'` reproducibility (`execution.external_runtime_internals_unobserved`) when external internals are unobserved.
- `repo_intel.lua`: `runtime_audit()` implementing all 8 cross-runtime checks (0 LLM, read-only), integrated into `/ledger audit --local`.
- `routing_ledger.lua`, `execution_router.lua`: Non-conflated `billing_unit` stats (`runtime_stats()`) and deterministic runtime policies (`manual`, `fixed_graph`, `node_specified`, `capability_based`, `empirical_assisted`, `independent_verification`) prohibiting quota-avoidance hopping.
- `eval/orchestration.lua`, `eval/init.lua`, `scripts/eval.lua`: Conditions A–H across short-term & long-term tracks (`EVAL_SUITE=orchestration make eval`), plus single-runtime ablation preset `S0..S5` (`EVAL_PRESET=same_runtime`), strictly separating Mock mechanism verification (`live_executed = false`) from Live LLM evaluation.

### Final Pre-Commit Verification Additions
- **Zero-Copilot End-to-End Orchestration**: `Runtime.ask_backend()` + `Controller:orchestration_backend()` route `PromptDirector`, `TaskDirector`, `GraphEngine` (`decision` & graph-level `Supervisor`), `Advisor`/`Critic`, `ReviewGate`, and `Supervisor` through the active external runtime when `runtime.use_for_orchestration ~= false`, and `init.lua:M.backend()` boots cleanly without `CopilotChat.nvim` installed/authenticated when `runtime.default ~= 'native'`. Verified with a poison backend (0 Copilot calls).
- **Worktree Artifact Handoff, Verification & Conflict Atomicity**: Parallel `isolation = 'worktree'` branches verify inside each worktree before adoption; disjoint verified changes are atomically applied to the live workspace for downstream nodes (`Node A + Node B -> Node C`), failed-verification branches are rejected, and cross-branch file conflicts halt the graph (`blocked`) without modifying the live tree.
- **Per-Project Governance & Approval Timeouts**: `runtime.project_policies` enforces per-workspace runtime allowlists using both logical and symlink-resolved paths with strict directory boundary matching (longest prefix wins; siblings never collide; symlinks into restricted repos cannot bypass policy). Runtime switches and `confirm_external_context` explicitly disclose destination services AND direct workspace read access. External approval requests correlate by request ID and auto-decline safely after `runtime.approval_timeout_ms` (default 120s).
- **Supervisor Stabilization & Strict Isolation Distinction**: `Supervisor.parse()` prioritizes structured JSON (`{"verdict","reason"}`) while preserving Markdown-decorated and plain-text compatibility; external runtimes can run Supervisor without a separate `supervisor_model`; Graph runs explicitly distinguish `supervisor_status` (`disabled | ok | parse_error | timeout | runtime_error`) and never mark `completed` on failure when `require_supervisor = true`; `verify` node deterministic evidence is recorded in `completed_summaries`. Judgment agents distinguish `'runtime_sandbox'` (`strictly_enforced = true`) from `'best_effort_isolated_cwd'` (`strictly_enforced = false`, with pre/post live workspace integrity checks detecting absolute-path / `../` escapes as `readonly_violation`), and refuse execution cleanly when `strict_readonly` is required on non-readonly-enforcing runtimes.

### Phase A: Auxiliary Commands Runtime-Agnostic Migration
- **Migrated Commands**: `/review`, `/learn`, `/ledger init` / `refresh` / `capture` / `update` / `audit --deep`, `/research init`, `/skills extract`, and `/update-config` now route all headless LLM requests through `Controller:orchestration_backend()` via `async.ask_timed(..., { aux = true })` (0 Copilot calls on external runtimes; 100% unchanged on `native`).
- **Safety & Policy Parity**: Enforces `runtime.project_policies`, `runtime.strict_readonly_orchestration` / `permissions.mode == 'readonly'`, and `runtime.confirm_external_context` (with explicit confirmation hook / approval UI / `vim.ui.select`) across all auxiliary commands. Refuses silent fallback to Copilot when `runtime.use_for_orchestration = false`, policy-blocked, or unavailable.
- **Model, Timeout & Cancellation**: `Controller:resolve_aux_model()` preserves native model fallback chains while avoiding leaking Copilot defaults (`gpt-4.1` / `roles.strong_model`) to external runtimes; `runtime.aux_timeout_ms` (default 120s) enforces bounded execution with subprocess cancellation, and `Controller:stop()` cancels in-flight auxiliary requests even while the main agent loop is idle.
- **Verification**: Verified offline with Poison Copilot Backend across all 10 commands/subcommands plus policy-block, confirmation deny/approve, parse-error, timeout, and cancellation tests (`tests/runtime_phase_a_spec.lua`), and live-verified against Antigravity `agy 1.6.4` (ACP) for `/review`, `/update-config`, and `/research init` with 0 Copilot calls.

### Unified Runtime-Aware Model Picker (`:CoagentModel`, `/model`)
- **Runtime Model Catalog Interface (`adapter.list_models`, `Runtime.list_models_for_runtime`, `Runtime.list_models_all`)**:
  - `native`: reads `backend:models()` (preserving `auto` and Copilot pricing/multipliers).
  - `codex`: queries official `codex app-server` JSON-RPC `initialize` -> `initialized` -> `model/list` (paginated via `nextCursor`, filtering `hidden == true`, running in an empty scratch `cwd`, zero `thread/start` or `turn/start` inference calls).
  - `antigravity`: queries official `agy acp` JSON-RPC `initialize` -> `session/options` with `session/new` (`availableModels` / `configOptions`) fallback in an empty scratch `cwd` (zero `session/prompt` inference calls); returns `status = 'unsupported'` cleanly on `stream-json`.
  - `claude_code`: held (`status = 'policy_blocked'`, never spawns).
  - Policy gates (`allowed_runtimes`, `project_policies`, `use_for_orchestration`, `enabled`, `held`, `readonly`) run **before** adapter dispatch (0 catalog calls or subprocesses for forbidden runtimes). Failures/timeouts are isolated per runtime with `[configured / unverified]` fallback entries and a 60s cache (`Refresh model catalog` / `/model refresh`).
- **Unified Role Target Resolution & Execution Propagation**:
  - Added `roles.gate_runtime`, `roles.prompt_director_runtime`, `roles.task_director_runtime` (alongside `critic_runtime`, `supervisor_runtime`) in `config.lua` and the L3 Overlay allowlist (`config_overlay.lua`), resolved through `Roles.resolve_role_target()` / `Controller:role_target()` with strict `L0 -> L1 -> L2 -> L3 -> L4 -> L5` precedence and zero cross-runtime model leakage.
  - `Controller:set_role_target()` / `reset_role_target()` update L4 session overrides atomically (never mutating `settings_file`, L3 Overlay, or role `enabled` flags), persist `model_runtime` in `session.lua` and `/new` carry, invalidate stale caches/external sessions on model change, and guard against busy state and stale async picker callbacks.
  - Propagated `(runtime, model)` selections across Builder (initial + repair turns), Prompt Director (including Builder target preservation after `review` approval), Task Director, one-shot Critic & Critic Loop, Quality Gate (distinct from Builder & Strong takeover), Supervisor, and Task Graph sequential/parallel/worktree/decision nodes, with exact per-runtime usage attribution (`by_runtime`).


