# Extension Design: Repository Intelligence, Minimal Harness, and Self-managed Context

This document records the Phase 0 survey of `coagent.nvim` and [Microsoft FreeHand](https://github.com/microsoft/FreeHand), the architectural design for the three extensions, reuse of existing primitives, safety constraints, and intentional deviations from the initial proposal.

---

## 1. Existing `coagent.nvim` Architecture & Overlap Analysis

### Core Building Blocks Reused
| Subsystem | Existing Module(s) | Reused For |
|---|---|---|
| Agent loop & state machine | `lua/coagent/agent/controller.lua`, `state.lua` | Harness profile dispatch, per-turn meter, Active Context overlay, Consolidation tasks |
| Prompt builder | `lua/coagent/agent/prompt.lua`, `notes.lua` | Minimal system prompt builder (`M.build_minimal`) and prompt measurement (`M.measure`) |
| Tool registry & execution | `lua/coagent/tools/init.lua`, `shell.lua`, `fs.lua` | Profile-based tool filtering, `context` tool registration, extended `ledger` tool |
| Ledger | `lua/coagent/agent/ledger.lua` | `capabilities.md` & `audit.md` storage, `.meta.json` edit protection, `.history/` snapshots & `/ledger undo`, `digest()`, `stale()`, `M.list_files`/`M.score`/`M.tree` |
| Skills | `lua/coagent/agent/skills.lua`, `skill_extract.lua` | Promoting recurring procedures from Audit/Ledger into `SKILL.md` drafts without duplicating extraction |
| Context & output archive | `lua/coagent/agent/context.lua`, `archive.lua`, `session.lua` | Immutable `session.messages` vs projected Active Context, `recall_output`, `/compact`, `Session:repair` |
| Permissions & approvals | `lua/coagent/agent/permissions.lua`, `cmdparse.lua`, `judge.lua`, `rules.lua` | Preserved intact across Standard/Minimal harnesses and Consolidation |
| Slash commands & UI | `lua/coagent/ui/slash.lua`, `view.lua`, `init.lua`, `config.lua` | `/ledger audit|search|consolidate|check`, `/harness`, winbar badges, config/session overrides |
| Backend & usage tracking | `lua/coagent/backend/copilotchat.lua`, `agent/usage.lua` | Existing CopilotChat connection, real API token/cache breakdown (`cached_tokens`, `input_tokens`) |

### Overlap Identification
1. **Ledger `overview.md` / `methods.md` vs. Repository Intelligence**:
   - `overview.md` (`/ledger init`, `/ledger refresh`) already maps repository layout, files, entry points, and tracks backticked file staleness.
   - `methods.md` (`/ledger capture`) records domain/pipeline procedures (data loading, evaluation, visualization, conventions).
   - **Gap filled**: Neither provides an intent-searchable **Capability Catalog** (`capabilities.md`) nor non-destructive **Audit** (duplication/consistency findings), **Consolidation**, or incremental **Check**.
2. **Skills vs. Ledger**:
   - Skills (`SKILL.md`, `use_skill`, `/skills extract`) own reusable *step-by-step workflows*.
   - Ledger owns *project knowledge* (overview, goals, status, methods, decisions, findings, and now Capability Catalog).
   - `skill_extract.lua` will consume `capabilities.md` / `audit.md` when present instead of introducing a second skill generator.
3. **Context Compaction & `recall_output` vs. Self-managed Context**:
   - `coagent.nvim` already separates raw `session.messages` from compacted request views (`context.with_summary` + `context.compact`) and archives truncated/elided tool outputs to disk (`archive.lua`, `recall_output`).
   - **Gap filled**: Compaction was strictly harness-driven (watermark + auto-summary). Adding an Active Context overlay (`session.context_ops`) + `context` tool lets the model inspect, drop, summarize, compact, and restore context while reusing `Archive`, `context.compact`, and `Controller:compact`.

---

## 2. Microsoft FreeHand Analysis & `coagent.nvim` Adaptations

**References**:
- Repository: [microsoft/FreeHand](https://github.com/microsoft/FreeHand) (MIT License)
- Paper: *Freehand: The Bitter Lesson Comes to Agent Harnesses* (arXiv:2612.02442, Microsoft Research et al.)

### What FreeHand Does
1. **Minimal System Prompt (`prompt.md`, ~200 words)**: Describes only runtime environment and available capability; omits rigid workflows, mandatory planning rituals, and behavioral rules.
2. **Single `bash` Tool**: Shell-centric execution with model-controlled timeouts (`timeout_s`).
3. **Model-driven Execution**: Frontier models decide planning, search, editing, verification, and completion without heavy scaffolding ("crutch for weaker models, cage for frontier models").
4. **Self-managed Context (`transcript.json`)**: Exposes conversation history as a mutable JSON file that the model edits directly via bash; harness validates/reverts malformed edits when the API rejects them; automatic threshold compaction is off by default.
5. **Per-turn Meter**: Reports context length, token/cache usage, cost, and elapsed time on each turn so the model can decide when to prune context.
6. **Prompt Cache Stability**: Tiny static prefix without large shifting tool suites keeps prefix cache hit rates high; however, editing earlier transcript turns invalidates cache from the earliest modified position onward.
7. **Security Posture**: FreeHand explicitly assumes no built-in sandbox or approval prompts and relies on external containers/VMs.

### How `coagent.nvim` Adapts FreeHand Safely
No external code from FreeHand is copied; ideas are re-implemented natively in Lua with explicit safety adaptations:

| Aspect | FreeHand | `coagent.nvim` Adaptation | Rationale |
|---|---|---|---|
| Execution safety | Unrestricted local `bash` | All shell calls still pass through `Permissions:decide`, `cmdparse`, `sandbox`, `judge`, and approvals; `readonly`/`plan` falls back to minimal read-only tools (`read_file`, `list_dir`, `glob`, `search`) and never enables `run_command` | Preserve `coagent.nvim`'s permission boundaries; shell string inspection alone cannot guarantee read-only safety |
| Context editing | Direct shell edit of `transcript.json` | Structured `context` tool operating on an overlay (`session.context_ops`) over immutable `session.messages` | Prevents deleting user constraints, forging tool/approval history, or corrupting UI/audit/rewind state; atomic pre-flight validation before API call |
| Compaction default | Auto-compaction off | `context.management = 'auto'` (default), `'agent'`, or `'hybrid'` | 100% backward compatibility; `'agent'` still enforces a hard budget safety net |
| Telemetry meter | Always on | Optional compact `<meter>` line appended to tool outputs (never mutating system prompt); explicitly marks estimated vs. API-reported values | Preserves prompt cache prefix stability and avoids fabricating metrics CopilotChat does not report |
| Model tier | Assumes frontier model | Opt-in `harness.profile = 'minimal'` (`/harness minimal`), keeping `'standard'` as default | Matches FreeHand's "crutch vs. cage" finding: users choose per model/task |

---

## 3. Detailed Phase Design

### Phase 1: Ledger Repository Intelligence (`lua/coagent/agent/repo_intel.lua` + `ledger.lua`)
- **Capability Catalog (`capabilities.md`)**:
  - Added to `Ledger.FILES` with section `## Catalog` and entries `### CAP-001: <title>` (also tolerates `## CAP-001: <title>` if user-edited).
  - Fields: `Purpose`, `Applicability`, `Implementation`, `Entry point`, `Inputs`, `Outputs`, `Usage`, `Constraints`, `Related methods`, `Related tests`, `Status` (`verified` | `draft` | `deprecated`).
  - Digest exposes a concise 1-line-per-capability index (capped by `digest_capabilities`, `digest_capability_bytes`) rather than injecting the full catalog.
- **Audit (`audit.md`, `/ledger audit [path]`, `/ledger init --audit`)**:
  - Strictly non-destructive (reads workspace, writes only ledger `audit.md` + upserts `capabilities.md` after snapshot).
  - Adapts audit focus dynamically to repository characteristics (e.g. data/ML vs library/app) without language-specific hardcoding.
- **Search (`/ledger search <query>`, `ledger(action="search", query=...)`)**:
  - Local zero-dependency keyword/phrase/prefix/field-weighted search across `capabilities`, `methods`, `decisions`, `findings`, `overview`, `audit`, `goals`, `status`.
- **Consolidation (`/ledger consolidate [path]`)**:
  - Starts a plan-first task referencing `audit.md` and `capabilities.md` so scope, change plan, impact, and equivalence verification are reviewed before any code change, fully governed by existing permissions/approvals.
- **Check (`/ledger check [path]`)**:
  - Local read-only consistency check verifying capability files/symbols, git-diff or fingerprint-based incremental changes (works with or without git), `overview.md` staleness, and uncataloged candidate modules.
- **Configuration**: `ledger.repo_intelligence = { enabled = true, digest_capabilities = 10, digest_capability_bytes = 2000, audit_max_bytes = 180 * 1024 }`.

### Phase 2: Minimal Harness (`lua/coagent/agent/harness.lua` + `prompt.lua` + `controller.lua`)
- **Config**: `harness = { profile = 'standard', minimal = { extra_tools = { 'ledger', 'use_skill', 'context', 'recall_output' }, background = false, meter = true } }`.
- **Commands**: `/harness [standard|minimal|default]` and `:CoagentHarness`. Persisted on `session.harness_profile` and carried across `/new` (reset on `/new default`).
- **Prompt**: `Prompt.build_minimal(opts)` (~180 words) + `Prompt.measure(text)` (`chars`, `words`, `est_tokens`).
- **Tools**:
  - Writable/exec modes: `run_command` (+ `start_process`/`wait_process`/`read_process_output`/`list_processes`/`stop_process` when `harness.minimal.background = true`) + configured `extra_tools` (`ledger`, `use_skill`, `context`, `recall_output` when their feature is enabled).
  - `readonly` / `plan` mode: never exposes `run_command`; switches safely to `{ 'read_file', 'list_dir', 'glob', 'search' }` + enabled read-only `extra_tools`.
- **Execution**: Single-model, skips automatic `todo` nudges and intermediate advisor checkpoints in minimal mode (still honors explicit `/plan`, `/roles`, `/finalcheck` if set by user). Appends compact `<meter>` telemetry line to tool outputs when `meter = true`.

### Phase 3: Self-managed Context (`lua/coagent/agent/context_manager.lua` + `context.lua` + `controller.lua`)
- **Config**: `context.management = 'auto' | 'agent' | 'hybrid'` (default `'auto'`), `context.agent_hint_ratio = 0.65`.
- **Separation**: `session.messages` remains immutable Session History; `session.context_ops` stores reversible Active Context operations (`dropped`, `replacements`, `stats`, `cache_invalidations`).
- **`context` Tool** (`kind = 'read'`, available when `context.management ~= 'auto'`):
  - `inspect` (`start?`, `limit?`): compact inventory of Active Context items with IDs (`m1`, `R1`), roles, sizes, editability, restorability, and token/cache telemetry.
  - `drop_outputs` (`ids`): replaces specified tool outputs in Active Context with short archive/restore stubs.
  - `replace` (`ids`, `summary`): replaces a contiguous range of complete turns with a model-authored summary while preserving verbatim user instructions if needed and refusing protected items.
  - `compact` (`summary?`): invokes existing `Controller:compact` on demand.
  - `restore` (`ids`): restores dropped outputs or replaced turn ranges back from `session.messages` / `Archive`, rejecting restores that exceed the hard context budget.
- **Validation & Atomicity**: `ContextManager.validate` verifies IDs, protected indices (system prompt, first user message, in-flight tool call group, permissions/approvals), `assistant.tool_calls` ↔ `tool.tool_call_id` pairing, role ordering, and budget limits before committing. Invalid edits fail atomically with zero mutation.
- **Mode Semantics**:
  - `auto`: existing behavior unchanged.
  - `agent`: no silent auto-summary; model manages context; safety net refuses sending over-budget requests and falls back safely (lossless elision or clear error) if needed.
  - `hybrid`: model can manage context proactively (with at most one advisory hint per cycle above `agent_hint_ratio`), while existing auto-compaction protects against overflow.

### Phase 4: Reproducible Evaluation & Comparison Harness (`lua/coagent/eval/`)
- `lua/coagent/eval/tasks.lua`: 6 deterministic fixture tasks (`reuse_capability`, `analysis_consistency`, `refactor_audit_consolidate`, `general_coding`, `long_running_context`, `context_restore`).
- `lua/coagent/eval/init.lua` & `scripts/eval.lua`: runs matrix `Baseline`, `A`, `B`, `C`, `D`, `E` in isolated temporary directories (separate ledger/sessions/archive per run), supports `mock` (CI-friendly deterministic run) and `live` (real CopilotChat LLM, opt-in), and emits structured JSON + Markdown reports with strictly measured metrics (`null`/`n/a` when unavailable).

---

## 4. Intentional Adjustments from Initial Proposal (with Reasons)

1. **`capabilities.md` entry header format**: Uses `### CAP-001: <title>` inside a `## Catalog` section (while also parsing `## CAP-001: <title>` if manually edited) so it integrates directly with `ledger.lua`'s existing `##`-section edit protection and `###`-entry parser.
2. **Active Context overlay (`session.context_ops`) instead of raw `transcript.json` editing**: Preserves `coagent.nvim`'s permission model, UI timeline, auditability, and `/rewind` without granting shell write access to session state files.
3. **Minimal Harness in `readonly` / `plan` mode**: Falls back to minimal read-only tools (`read_file`, `list_dir`, `glob`, `search`) instead of exposing `run_command`, guaranteeing `readonly` safety cannot be bypassed via shell commands.
4. **Default settings remain `harness.profile = 'standard'` and `context.management = 'auto'`**: Guarantees 100% backward compatibility for existing users; every new capability is independently toggleable.

---

## 5. Implementation & Verification Summary

### Implemented Modules
- **Phase 1 — Ledger Repository Intelligence**:
  - `lua/coagent/agent/repo_intel.lua` (new): Capability Catalog (`capabilities.md`), zero-dependency EN/JA natural-language search, strictly read-only Repository Audit (`audit.md` + `capabilities.md`), plan-first Consolidation, and local git/non-git Repository Check.
  - Integrated into `lua/coagent/agent/ledger.lua`, `lua/coagent/agent/skill_extract.lua`, `lua/coagent/config.lua`, `lua/coagent/init.lua`, `lua/coagent/ui/slash.lua`, `plugin/coagent.lua`.
  - Tests: `tests/repo_intel_spec.lua`.
- **Phase 2 — Minimal Harness**:
  - `lua/coagent/agent/harness.lua` (new): `standard` / `minimal` profile resolution, tool filtering (strict `readonly`/`plan` fallback blocking `run_command`), and truthful per-turn `<meter>` appended to tool results (preserving byte-identical `system_prompt` for prompt caching).
  - Integrated into `lua/coagent/agent/prompt.lua` (`Prompt.build_minimal`, `Prompt.measure`), `lua/coagent/agent/controller.lua`, `lua/coagent/agent/session.lua`, `lua/coagent/config.lua`, `lua/coagent/init.lua`, `lua/coagent/ui/slash.lua`, `lua/coagent/ui/view.lua`, `plugin/coagent.lua`.
  - Tests: `tests/harness_spec.lua`.
- **Phase 3 — Self-managed Context**:
  - `lua/coagent/agent/context_manager.lua` (new): immutable Session History (`session.messages`) vs Active Context overlay (`session.context_ops`), `context` tool (`inspect`, `drop_outputs`, `replace`, `compact`, `restore`), atomic validation & rollback (protected items, tool-call pairing, budget check on restore), and `cache_invalidations` tracking.
  - Integrated into `lua/coagent/tools/init.lua`, `lua/coagent/agent/controller.lua`, `lua/coagent/agent/session.lua`, `lua/coagent/config.lua`.
  - Tests: `tests/context_manager_spec.lua`.
- **Phase 4 — Reproducible Evaluation Harness**:
  - `lua/coagent/eval/tasks.lua`, `lua/coagent/eval/init.lua`, `scripts/eval.lua`, `Makefile` (`make eval`).
  - Tests: `tests/eval_spec.lua`.

### Mock Evaluation Results (`make eval`, `mode = "mock"`)
> **Note**: Results below verify harness behavior, workspace isolation, prompt-size reduction, active-context shrinkage, and honest `n/a` reporting under the deterministic mock backend. They are **not** real-LLM reasoning quality benchmarks. Run `EVAL_MODE=live make eval` in an authenticated CopilotChat Neovim environment for real-LLM evaluation.

| Condition | Config | Passed | Reused Cap | Unnec. Reimpl | Prompt Words | Max Ctx (est) | Reqs | Tools | Compacts | Restores | Cache Inv. | Errors |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Baseline | Standard + AutoCtx | 6/6 | 2/3 | 1 | 1070 | 4602 | 23 | 17 | 0 | 0 | 0 | 0 |
| A | Standard + AutoCtx + RepoIntel | 6/6 | 3/3 | 0 | 1070 | 4603 | 24 | 18 | 0 | 0 | 0 | 0 |
| B | Minimal + AutoCtx | 6/6 | 2/3 | 1 | 159 | 3003 | 23 | 17 | 0 | 0 | 0 | 0 |
| C | Standard + SelfCtx | 6/6 | 2/3 | 1 | 1070 | 4123 | 26 | 20 | 3 | 1 | 3 | 0 |
| D | Minimal + SelfCtx | 6/6 | 2/3 | 1 | 159 | 2456 | 26 | 20 | 3 | 1 | 3 | 0 |
| E | Minimal + SelfCtx + RepoIntel | 6/6 | 3/3 | 0 | 159 | 2456 | 27 | 21 | 3 | 1 | 3 | 0 |

### Current Limitations & Future Improvements
- **Live LLM benchmark not executed in CI**: Automated verification uses the mock backend (and fake-HTTP CopilotChat client tests); real CopilotChat model comparison requires `EVAL_MODE=live make eval` with user credentials.
- **Model capability trade-off**: Consistent with FreeHand (arXiv:2612.02442), `minimal` harness + `agent` context management targets strong frontier models; weaker models should stay on `standard` + `auto` or `hybrid`.
- **Search extensibility**: `/ledger search` currently uses zero-dependency EN/JA tokenization + field-weighted scoring; optional local BM25 or pluggable embedding providers could be added later without changing the `ledger(action="search")` interface.
- **Monorepo scale audits**: Large repositories should use scoped `/ledger audit <path>` to stay well within `audit_max_bytes`.

