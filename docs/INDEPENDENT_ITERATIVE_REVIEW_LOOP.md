# Independent Iterative Review Loop (`critic_loop`)

## 1. Overview & Goals

The **Independent Iterative Review Loop** automates the implement → independently review → independently verify → repair → re-review cycle inside `coagent.nvim`.

Key design principles:
- **Reuse existing foundations**: builds directly on `final_check.lua`, `advisor.lua`, `review_brief.lua`, `review_gate.lua`, `evidence_loop.lua`, `supervisor.lua`, `graph_engine.lua`, `roles.lua`, and `runtime/init.lua`.
- **100% backward compatible**: existing `final_check` modes (`off`, `gate`, `critic`) keep their exact behavior; `critic_loop` is strictly opt-in.
- **Native-first (Copilot-only works completely)**: works with GitHub Copilot alone (different models or the same model in an independent conversation history) AND seamlessly supports optional per-role external runtimes (`codex`, `antigravity`).
- **No chaotic nested loops**: clear single-responsibility boundaries between `Critic Loop`, `Evidence Loop`, `Supervisor`, and `GraphEngine`.
- **Fail-closed safety**: Critic never edits production files, never self-approves on timeout/error/truncation, and never accepts Builder claims without independent verification.

---

## 2. Architecture & Responsibilities

```
User / Prompt Director / Task Director
                │
                ▼
┌─────────────────────────────────────────┐
│        Iterative Review Loop            │
│                                         │
│  IMPLEMENT ──► VERIFY ──► REVIEW        │
│      ▲                       │          │
│      │                       ▼          │
│   REPAIR ◄──────────────  ASSESS        │
│                              │          │
│                              ▼          │
│                           ACCEPT        │
└─────────────────────────────────────────┘
                │
                ▼
     Supervisor (optional, once at end)
```

| Component | Responsibility |
| --- | --- |
| **Builder** | Implements & repairs code; adds permanent regression tests; may rebut findings with evidence (never self-resolves). |
| **Independent Critic** | Reviews changes in a completely separate conversation history (never sees Builder's internal history), inspects code/diffs, runs isolated reproduction tests, and issues structured findings. |
| **Review Ledger (`review_ledger.lua`)** | Deterministic Lua state machine storing structured findings, statuses, fingerprints, progress/repetition counters, and session-scoped persistence (never pollutes Project/Research Ledger). |
| **Critic Verifier (`critic_verifier.lua`)** | Isolated scratch directory + read-only live workspace guard for Critic's independent reproduction tests, enforcing `Permissions`, OS `Sandbox`, `Runtime.check_policy`, and post-run live-tree immutability checks. |
| **Evidence Loop** | Objective verification evidence collection, failure classification, and bounded retry/repair. |
| **Task Graph (`graph_engine.lua`)** | Multi-node dependency execution; runs `critic_loop` once post-integration rather than nesting inside individual nodes. |
| **Supervisor** | Big-picture goal completion check after review acceptance (never competes with in-progress review rounds). |

---

## 3. Configuration & Precedence

### 3.1 `roles` Configuration

```lua
roles = {
  final_check = 'critic_loop', -- 'off' | 'gate' | 'critic' | 'critic_loop'

  -- Optional per-role runtime overrides (all default to nil = inherit default/routing)
  lead_runtime = nil,       -- deprecated / native-only (non-native values fail closed; Lead/Worker runs on native harness)
  builder_runtime = nil,    -- e.g. 'antigravity'
  critic_runtime = nil,     -- e.g. 'codex'
  supervisor_runtime = nil, -- e.g. 'codex'

  -- Works identically in Copilot-only (native) environments:
  builder_model = nil,
  critic_model = nil,       -- nil -> strong_model -> lead_model -> builder_model (fresh context)

  critic = {
    max_brief_bytes = 24000,
    tools = 'read',
    max_tool_steps = 6,
    max_tool_result_bytes = 4000,
    -- Iterative review loop options (used when final_check == 'critic_loop'):
    max_rounds = 5,
    max_no_progress = 2,
    max_same_failure = 2,
    independent_verification = true,
    final_full_review = true,
    blocking_severities = { 'P0', 'P1' },
    timeout_ms = 120000,
  },
}
```

### 3.2 Runtime Selection Precedence

For each role (`builder`, `lead`, `critic`, `supervisor`), the active runtime is resolved deterministically in order:

1. Explicit per-call / per-node override (`opts.runtime`, `node.runtime`)
2. Session role runtime override (`session.roles.<role>_runtime`)
3. Config role runtime override (`config.roles.<role>_runtime`)
4. Runtime Routing (when enabled and not pinned)
5. Session default runtime (`/runtime <id>`) → `config.runtime.default` → `'native'`

**No silent fallback**: if the resolved runtime is unavailable or blocked by `runtime.project_policies` / `readonly` enforcement, the step fails explicitly rather than silently falling back to GitHub Copilot or another runtime.

### 3.3 Commands

- `/finalcheck critic_loop` — enable iterative critic loop for the current session
- `/finalcheck critic_loop <task>` — run one task with iterative critic loop
- `/finalcheck status` — inspect current Review Ledger state (round, findings, phase, stop reason)
- `/finalcheck resume` — resume an interrupted/paused iterative review loop preserving findings & state

---

## 4. Review Ledger & Finding Lifecycle

Findings are stored strictly on `session.review_state` (persisted in session JSON, redacted, size-bounded) and never written into Project Ledger or Research Ledger.

```lua
{
  id = 'F001',
  severity = 'P1',            -- 'P0' | 'P1' | 'P2' | 'P3'
  category = 'permission',    -- bug|security|permission|regression|async|data_loss|spec_mismatch|test_gap|design|other
  path = 'lua/coagent/tools/worktree.lua',
  line = 1241,
  description = '...',
  reproduction = '...',
  expected = '...',
  actual = '...',
  status = 'open',            -- open|repairing|pending_verification|resolved|reopened|rejected|deferred
  detected_round = 1,
  last_seen_round = 1,
  resolved_round = nil,
  evidence = {},
  reproduction_test = nil,    -- { name = 'repro_F001.lua', command = '...' }
  rebuttals = {},
}
```

### Deduplication & Rebuttals
- Findings are matched across rounds by explicit `id` (`F001`) or normalized `(path, category, description similarity)` so recurring defects update the existing entry rather than creating duplicates.
- Previously `resolved` findings reported again transition to `reopened`.
- Builder rebuttals transition `repairing` → `pending_verification`; **only** the independent Critic may mark a finding `resolved` or `rejected`.

---

## 5. Deterministic State Machine, Fingerprints & Stop Conditions

- **Task-Scoped Acceptance & Complete Workspace Baseline**:
  - Every task captures a complete baseline (`git_head` + full file content SHA-256 and permission `mode` snapshot across tracked, untracked, large, committed, and non-git files — with no 200-file cap and chunked hashing for >1MB files).
  - Review Ledger acceptance is strictly scoped to `(task_id, request, workspace_root, accepted_fingerprint)`. Distinct tasks in the same session ALWAYS start a fresh Review Ledger; prior state is reused only via explicit `/finalcheck resume` or Graph post-integration review.
  - Permission-only changes (`0600 -> 0644`), new untracked files, and Builder commits moving `HEAD` all update the fingerprint and appear in the review diff.
- **Deterministic Verification Gate**:
  - Findings with attached `reproduction_test` (`expect_exit`, `expect_stdout_contains`, `expect_stdout_not_contains`) CANNOT transition to `resolved` unless deterministic verification ran and passed (`verification.status == 'passed'`) on the current workspace fingerprint.
  - Critic CANNOT unilaterally defer blocking (`P0`/`P1`) findings without explicit user approval (`NEED_USER` fail-closed).
  - Strict JSON schema validation rejects non-JSON text (including bare `LGTM`) and malformed fields.
- **Incremental + Final Full Review**:
  - Round 1: full brief (user request, approved plan/constraints, Task Spec, baseline, full diff, test results).
  - Round 2+: incremental brief (delta diff since last reviewed snapshot + open/reopened/pending_verification findings + Builder rebuttals + deterministic re-run reproduction test results).
  - Final pass (`final_full_review = true`): when Round 2+ clears all blocking findings, executes one full-diff verification pass from the task baseline before `ACCEPT`.
  - Truncated diff protection: if `ReviewBrief` had to excerpt the diff (`truncated_keys` includes `diff`), every changed file must be explicitly inspected via `read_file` / `read_symbol` / `git_diff` (unrelated tool calls such as `list_dir` do not satisfy coverage), otherwise `ACCEPT` is refused.
- **Task Graph Post-Integration**:
  - Starts directly with the Independent Critic (0 unnecessary Builder turns when already clean), enforces cumulative Graph budgets across review and repair turns, re-runs deterministic verifications of succeeded Graph nodes before allowing `ACCEPT`, and invalidates acceptance on replan or edit.
- **Fail-Closed Stop Conditions** (NEVER treated as LGTM / `COMPLETED`):
  - `readonly_violation` (permanent unrecoverable failure — `state.readonly_violated = true`, forbids further `REPAIR` or `ACCEPT`)
  - `max_rounds`, `no_progress_streak >= max_no_progress`, `same_failure_streak >= max_same_failure`
  - Token / credit / monthly / duration / Graph cumulative budget exceeded
  - Critic runtime unavailable, policy-blocked, denied external context transfer, timed out, errored, or schema-invalid verdict
  - User stop (`/stop`) or `NEED_USER` (including unapproved `P0`/`P1` deferral)

---

## 6. Independent Verification Security Boundary

When `roles.critic.independent_verification = true`:
- Critic gets a dedicated isolated scratch directory (`<state>/coagent/critic_verify/<session>/<run>/`, mode `0700`).
- **Live workspace is strictly read-only at the OS level**: Critic cannot call `write_file`, `edit_file`, or `delete_file`, and `critic_run_verify` wraps commands with `sandbox.wrap_readonly_workspace()` (macOS Seatbelt trailing `(deny file-write* (subpath "<workspace>"))` / Linux `bwrap` trailing `--ro-bind <workspace> <workspace>`), allowing writes **only** inside the writable `work/` scratch subdirectory (`scripts/` is `0500` read-only with `0400` scripts).
- **Protected & internal path enforcement (`git_diff` + review diffs)**: Both `ReviewLedger.safe_git_diff()` and the `git_diff` tool (for **both Builder and Critic**) use NUL-delimited `--name-status -z`, `--literal-pathspecs`, file/directory prefix-collision checks, and fail-closed `Workspace:check()` to withhold protected files (`.env`, private keys, `auto.protected_globs`) and internal `.coagent/` paths even when named explicitly.
- **Fail-closed when OS sandbox is unavailable**: if neither `sandbox-exec` nor `bwrap` works on the host, any verification command not proven pure read-only is refused before execution unless `roles.critic.allow_unsandboxed_verify = true` (default `false`).
- `critic_write_repro` writes temporary reproduction scripts **only** inside the scratch directory (enforcing normalized path, no `..`, no symlinks, size cap, `0600` mode) and persists script content, SHA-256 hash, command, and expected criteria on `ReviewLedger` so `/finalcheck resume` safely restores and re-verifies them.
- As defense-in-depth, `critic_run_verify` snapshots the live workspace (content + permission bits) before & after execution; any mutation triggers an immediate, permanent `readonly_violation`.
- External runtimes used for Critic enforce `Runtime.check_policy`, `confirm_external_context` (user denial cleanly finishes the task as `FAILED` / `critic_loop_denied`), `share_ledger`, and live-workspace integrity snapshots.

---

## 7. Verification Strategy

- **Offline Regression Tests** (`tests/iterative_review_loop_spec.lua`): 32 deterministic Mock Backend & Mock Runtime tests with zero network access covering all core flows plus T01–T14 security, verification-gate, task-scoping, fingerprint, Graph budget/verification, runtime selection, external denial, and resume persistence regressions.
- **Live E2E Tests** (separate, opt-in): require live credentials and network access to Copilot / Codex / Antigravity and are explicitly distinguished from offline tests.
