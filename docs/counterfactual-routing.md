# Budget-Aware Counterfactual Model Routing for `coagent.nvim`

## 1. Purpose & Design Philosophy

`coagent.nvim` already supports heterogeneous models across roles (`single`, `advisor`, `explorers`, `full`, `lead`, `prompt_director`, `final_check`, `supervisor`), reasoning effort levels, and multi-tier budgets (task / session / monthly). However, model choice today is static or based on simple failure counters (`worker_strong`, `escalate_on_repeated_failure`).

The goal of **Budget-Aware Counterfactual Model Routing** is **not** to run counterfactual evaluations for their own sake, but to **reduce long-term total execution cost**—explicitly including failed retries, reviewer/supervisor overhead, prompt-cache invalidation, wall-clock time, user intervention, and **counterfactual evaluation cost itself**—while preserving or improving task completion rate and output quality.

Core principles:
1. **Opt-in & zero regression**: Default mode is `disabled`, adding zero overhead and zero behavioral change to existing users.
2. **Task-consistent admission & role-boundary routing**: Route at task admission or clean role boundaries (`director`, `lead`/`builder`, `worker`, `supervisor`) rather than noisy per-call switching, preserving provider prompt caches and aligning with delayed terminal outcomes.
3. **Epistemic honesty**: Strictly separate observed full-task outcomes (`actual`), zero-LLM post-hoc hypotheses (`estimate`), single-turn partial re-executions (`partial`), closed-loop branching rollouts (`branch`), and same-model stochastic controls (`control`). Never record unexecuted models as empirical fact and never conflate incompatible cost units.
4. **Closed-loop counterfactuals**: Never statically replay original tool logs under a swapped model ("The Replay Gap"); run branching rollouts in isolated Git worktrees (or copied temp workspaces for non-git repos) so the alternative model acts in its own induced environment.
5. **Budget & ROI discipline**: Evaluation spending is strictly capped by dedicated budgets, cooldowns, and an automatic ROI brake that throttles or pauses automated evaluation when its overhead fails to pay back.

---

## 2. Related Research & Applicability Analysis

### 2.1 Surveyed Papers

| Paper | Core Idea | Key Findings | Adoption / Constraints in `coagent.nvim` |
|---|---|---|---|
| **RouteLLM** ([arXiv:2406.18665](https://arxiv.org/abs/2406.18665)) | Train routers on human/LLM pairwise preference data (SW ranking, matrix factorization, classifiers) to pick strong vs. weak model per single prompt. | Cuts inference cost >2x at comparable quality; generalizes across strong/weak pairs. | **Adopt**: pairwise win-rate / utility comparison concept & cost-quality dial. **Constraint**: assumes single-turn prompts and offline preference datasets; does not handle multi-step agent trajectories, subscription billing, or delayed outcomes. |
| **LLMRouterBench** ([arXiv:2601.07206](https://arxiv.org/abs/2601.07206)) | 400k+ instances, 21 datasets, 33 models, 10 routing baselines across performance & cost-performance trade-offs. | Real **model complementarity** exists across families; **routing plateau** shows simple curated ensembles + lightweight statistical/kNN routers rival heavy neural routers; careful model curation beats large pools. | **Adopt**: track per-`(task_class, role, model_id/family)` complementarity instead of a 1D strong/weak ladder; keep candidate pool small & user-curated; start with transparent statistical routing (no external ML server). |
| **TRACE-Router** ([arXiv:2607.22465](https://arxiv.org/abs/2607.22465)) | Task-consistent online contextual bandit for agentic workflows: selects backend at task admission, pins calls, updates online on delayed terminal outcome. | Dominates Pareto frontier (accuracy vs. latency) over per-call routers because agent sub-calls lack standalone labels and terminal reward is delayed. | **Adopt**: admission-level & role-boundary routing with delayed terminal reward attribution; aligns naturally with `coagent.nvim`'s prompt-cache preservation. **Extend**: allow explicit rescue switch on clear stall/repeated failure. |
| **The Replay Gap** ([arXiv:2608.08239](https://arxiv.org/abs/2608.08239)) | Tests static log-replay vs. closed-loop branching rollouts on SWE-bench Verified with same-model control forks. | Swapping models rewrites 61–94% of post-fork actions (74–77% on the very first step); static replay scores >90% of decisions against non-existent world states. | **Adopt**: prohibit static log-stitching for multi-step agents; require isolated closed-loop branching rollouts (Method C) + optional same-model control reruns (`control`) to separate model delta from sampling variance; restrict Method B to single-turn side-effect-free boundaries. |

### 2.2 Related Techniques
- **Contextual Bandits (UCB / Empirical Bayes)**: Natural fit for partial-feedback online routing where only the chosen arm's outcome is observed. We start with a transparent UCB1 / Empirical-Bayes utility estimator per `(task_class, role, model_id)` with staleness decay, reserving richer linear/neural contextual features for future data volume.
- **Cost-Sensitive Routing**: Scalarized utility $U(a) = w_q \cdot Q(a) - w_c \cdot \tilde{C}(a) - w_t \cdot \tilde{T}(a)$ subject to a hard quality floor $Q \ge Q_{\min}$ so cost savings never silently collapse task reliability.
- **Model Cascade & Task Rescue**: Cheap-first with escalation is already partially implemented in `worker.lua` (`worker_strong`) and `final_check.lua` (`gate`). We unify escalation/rescue signals with routing telemetry while explicitly accounting for mid-task prompt-cache invalidation penalties.
- **Off-Policy Evaluation (OPE — IPS / Doubly Robust)**: Requires logging the candidate set, policy version, and selection probability (propensity score $p(a \mid x)$) at decision time. Recording these fields from Day 1 in `routing_ledger.lua` enables unbiased offline policy evaluation later without schema migration.
- **Value of Information (VoI) & Budgeted Exploration**: Only pay counterfactual evaluation cost when `expected_VoI > eval_cost` (weighted by uncertainty, task frequency, potential cost delta, and model knowledge gap), combined with a small random audit rate (`random_sample_rate`) to prevent failure-only selection bias.

---

## 3. Existing `coagent.nvim` Architecture Analysis

### 3.1 Reused Directly (Zero Duplication)
- **Model & provider adapter** (`lua/coagent/backend/copilotchat.lua`, `mock.lua`): `Backend:models()` (exposes `id`, `provider`, `multiplier`, `reasoning_efforts`, `max_input_tokens`, `vision`), `Backend:usage()` (quota counters), `Backend:ask({ model, effort, headless, role, ... })`.
- **Usage & budget accounting** (`lua/coagent/agent/usage.lua`, `monthly.lua`, `controller.lua`): per-model/per-role token breakdown (`input`, `cached`, `cache_write`, `output`, `reasoning`), `Usage.budget_tokens` (`billed_equivalent`), `Usage.estimate` (credits from user `usage.rates`), task/session/monthly budget enforcement.
- **Role & effort resolution** (`lua/coagent/agent/roles.lua`, `worker.lua`): preset resolution, `Roles.effort`, existing `Worker.pick_model` escalation hooks.
- **Pre-execution & review hooks** (`prompt_director.lua`, `task_spec.lua`, `final_check.lua`, `supervisor.lua`): structured `TaskSpec` (`intent`, `objective`, `acceptance_criteria`), Supervisor/Final Check verdicts (`DONE|NEED_USER|CONTINUE`, `LGTM|ESCALATE`, Critic feedback).
- **Workspace & OS sandboxing** (`tools/workspace.lua`, `tools/sandbox.lua`, `agent/permissions.lua`, `agent/delegate.lua`): `Workspace.new(wt_root)` + `sandbox.wrap(..., wt_root)` + `Permissions.new` provide complete write confinement per worktree; `delegate.git_exclude` keeps `.coagent/` out of `git status`.
- **Evaluation harness** (`eval/init.lua`, `eval/tasks.lua`, `scripts/eval.lua`): isolated workspace trials, Mock/Live dual execution, JSON + Markdown reporting.

### 3.2 Key Constraints Discovered in Codebase
1. **CopilotChat Single Active Foreground Job**: `CopilotChat.client` allows only one active `headless = false` request; starting another aborts the first. Counterfactual evaluations MUST run either sequentially after the task finishes (or on user command `/route eval`) or with `headless = true` and bounded concurrency, always respecting `is_account_limit`.
2. **Heterogeneous Cost Units**: CopilotChat may report `multiplier` (`x0`, `x0.33`, `x1`, `x10`), quota lines, and token breakdowns, while `usage.rates` (USD/1M tokens → AI credits) is user-configured and optional. **We never add incompatible units.** Every cost comparison explicitly tags its `cost_basis` (`credits` > `multiplier` > `tokens`).
3. **Prompt-Cache Economics**: Mid-task model switches invalidate provider prompt caches (`controller.lua:_take_over`), whereas admission-level / role-boundary choices preserve append-only cached prefixes.
4. **In-Place Rewind Limitation**: `Session:checkpoint` / `Changes:rewind` operates in-place on the live tree and cannot isolate shell side effects. Method C therefore adds a lightweight Git worktree / temp-copy isolation module (`lua/coagent/tools/worktree.lua`).
5. **Security Boundary**: Repository files (`AGENTS.md`, ledger, skills) can **never** choose models, expand candidate pools, or raise budgets. Candidate pools are strictly intersected with user-configured / backend-permitted models.

---

## 4. Architecture Comparison & Selection

| Dimension | Option A: Per-Call Router + Static Replay | Option B: External ML Router Service | **Option C (Selected): Admission/Role Hybrid + Closed-Loop Counterfactuals** |
|---|---|---|---|
| Agentic credit assignment | Poor (per-call labels missing) | Poor without trajectory labels | **Strong** (TRACE-Router task/role level) |
| Prompt cache preservation | Broken by frequent switches | Broken if per-call | **Preserved** (pinned per task/role; rescue switch only on stall) |
| Counterfactual validity | Invalid ("Replay Gap" >90% wrong states) | Offline only | **Valid** (Method B for single-turn, Method C closed-loop worktree + control) |
| Dependencies & maintenance | Low | High (Python/GPU/embedding deps) | **Zero external deps** (pure Lua + existing Neovim/git/CopilotChat) |
| Cost & overhead control | Unbounded | High training/serving cost | **Strict budgets + VoI scheduler + ROI brake** |
| Safety & isolation | Weak | External data leakage risk | **Strict**: allowed models only, worktree + OS sandbox, opt-in |

**Selected Architecture: Option C (Hybrid Budget-Aware Counterfactual Router)** organized into 6 clean, composable modules:

```
User Input + TaskSpec + Budget + Quota
                │
                ▼
     ┌─────────────────────┐      reads stats/policy
     │  model_router.lua   │ ◄────────────────────────┐
     │  (Admission / Role) │                          │
     └──────────┬──────────┘                          │
                │ chosen model, effort,               │
                │ candidate_set, propensity (OPE)     │
                ▼                                     │
     ┌─────────────────────┐                          │
     │  Controller Loop    │                          │
     │  (Builder / Lead /  │                          │
     │  Worker / Review)   │                          │
     └──────────┬──────────┘                          │
                │ realized outcome, retries,          │
                │ usage, credits, duration            │
                ▼                                     │
     ┌─────────────────────┐     records 'actual'     │
     │  model_critic.lua   │ ────────────────────────►│
     │  (Method A: 0-LLM)  │     records 'estimate'   │
     └──────────┬──────────┘                          │
                │ uncertainty, root_cause,            │
                │ candidate_alt, est_savings          │
                ▼                                     │
     ┌─────────────────────┐                          │
     │ eval_scheduler.lua  │  VoI > cost & within     │
     │ (Budgeted VoI Gate) │  eval budget / cooldown  │
     └──────────┬──────────┘                          │
                │ decision: skip | partial | branch   │
                ▼                                     │
     ┌─────────────────────┐     records 'partial' /  │
     │ counterfactual.lua  │     'branch' / 'control' │
     │ + worktree.lua      │ ────────────────────────►┴─► routing_ledger.lua
     │ (Methods B & C +    │                               (JSONL + versioned
     │  Safe Task Rescue)  │                                policy & rollback)
     └─────────────────────┘
```

---

## 5. Total Cost Model, Utility & Regret

### 5.1 Non-Conflated Cost Vector
Every routing record stores an explicit structured `cost` object without mixing units:
```lua
cost = {
  requests = integer,
  tokens_total = integer,
  tokens_billed_eq = number,     -- fresh + cache_write + output + 0.1 * cached
  input_tokens = integer?,
  cached_tokens = integer?,
  output_tokens = integer?,
  credits = number?,             -- estimated AI credits (1 cr = $0.01) ONLY if usage.rates covers model; nil otherwise
  credits_rough = boolean?,
  multiplier = number?,          -- model billing multiplier (e.g. 0, 0.33, 1, 3, 10) if known
  multiplier_units = number?,    -- requests * multiplier if known; nil otherwise
  duration_ms = integer,
  retries = integer,             -- failed tool calls / revisions / supervisor continues / escalations
  supervisor_requests = integer,
  eval_requests = integer,       -- counterfactual eval overhead (tracked separately AND in total cost)
  eval_tokens_billed_eq = number,
  eval_credits = number?,
  eval_multiplier_units = number?,
  cache_invalidations = integer,
  user_interventions = integer,
}
```

### 5.2 Cost Basis Selection & Utility Function
When comparing two executions (or scoring candidates in `model_router.lua`), a single common `cost_basis` is selected in strict priority order so units are never mixed:
1. `'credits'` — if every compared model has priced `credits` (from user `usage.rates`),
2. `'multiplier'` — else if every compared model has a known `multiplier_units`,
3. `'tokens'` — else `tokens_billed_eq`.

Normalized utility (weights user-configurable under `routing.weights`):
$$U = w_q \cdot Q - w_c \cdot \tilde{C}_{\text{total}} - w_t \cdot \tilde{T}$$
- $Q \in [0, 1]$: composite task quality grounded primarily in objective signals (completion state, verification/test pass, low retries, Supervisor/Final Check verdict, user feedback if given; research integrity when in Research Mode).
- $\tilde{C}_{\text{total}}$: normalized total cost (task + retries + supervision + switching penalty) on the chosen `cost_basis`.
- $\tilde{T}$: normalized wall-clock latency.
- **Quality Floor (`min_quality`, default `0.70`)**: Adaptive routing never selects a candidate whose empirical lower/mean quality falls below `min_quality` merely to save cost.

### 5.3 Observed Candidate Regret (Explicitly Scoped)
$$\text{ObservedRegret}(t) = \max_{m \in \mathcal{E}_t} U(t, m) - U(t, m_{\text{chosen}})$$
where $\mathcal{E}_t$ is strictly the set of **actually executed** candidates (the realized run plus any Method C branch runs). Unobserved candidates are never treated as ground truth, and records store `regret_scope = 'observed_candidates_only'` so observed regret is never confused with the unobserved theoretical oracle.

---

## 6. Three-Tier Evaluation Design (Methods A, B, C)

### 6.1 Method A: Zero-LLM Post-hoc Model Selection Critic (`model_critic.lua`)
Runs deterministically at task completion (`Controller:_finish_now`) with **0 LLM calls**. Inspects:
- Terminal state (`COMPLETED`, `FAILED`, `CANCELLED`, `PAUSED`), verification/test pass rate, changed files, tool errors, retries, Supervisor/Final Check verdicts (`escalated`, `critic` revisions, `supervisor` rounds), model cost tier, task class & complexity heuristics.
- Classifies root cause:
  - `overprovisioned_suspect`: expensive/high-multiplier model solved a low-complexity, 1–2 step task cleanly on first try → candidate downgrade worth checking.
  - `underprovisioned_suspect`: cheap/low-tier model suffered repeated failures, critic rejections, escalations, or incomplete outcome → candidate upgrade worth checking.
  - `cross_family_uncertain`: moderate/complex task with unclear family advantage (e.g., GPT vs. Claude on refactoring/debugging/research) and low sample count.
  - `non_model_issue`: failure traces back to environment/sandbox/permission denial, missing tool, ambiguous prompt (`clarify`), or user stop — **suppresses pointless model-swap evaluation**.
- Emits an explicit `kind = 'estimate'` record with `uncertainty` $\in [0, 1]$, `likely_recurrence`, `suggested_alternative`, and `estimated_savings_ratio`. **Never updates empirical win rates as observed ground truth.**

### 6.2 Evaluation Scheduler (`eval_scheduler.lua`)
Decides whether to spend evaluation budget on Method B or Method C:
$$\text{VoI\_Score} = \text{uncertainty} \times \text{future\_savings\_potential} \times \text{frequency\_weight} \times \text{importance\_weight} \times \text{knowledge\_gap\_bonus}$$
Gated by hard guards:
1. Mode check (`evaluate` or `adaptive` only; `observe`/`recommend` never spend eval tokens automatically).
2. Eval budget caps: `max_eval_budget_share` (default `0.15` of task/session budget), `max_eval_credits_per_session`, `max_eval_tokens_per_session`, `max_eval_calls_per_session`, `max_branches_per_task` (default `1`), `cooldown_tasks` (default `3`).
3. **Random audit exploration**: `random_sample_rate` (default `0.05`) allows a small unbiased sample of successful/routine tasks to be scheduled when budget permits, mitigating failure-only selection bias.
4. **ROI Auto-Brake**: tracks rolling cumulative eval cost vs. realized/projected savings; automatically halves frequency or pauses auto-eval if net savings stay negative past `roi_warmup_evals`.
5. **Method Selection**: picks `partial` (Method B) when the decision boundary is single-turn & side-effect-free (`director`, `plan`, `review`, `analysis`, `qa`), `branch` (Method C) when closed-loop multi-step execution is needed (`task_start`, `worker`), or `skip` if `VoI_Score < min_voi` or environment is irreproducible.

### 6.3 Method B: Partial Re-execution (`counterfactual.lua`)
- Targets side-effect-free boundaries: Prompt Director spec generation, planning, hypothesis/analysis, code review, Q&A, standalone code draft.
- Replays the **exact same input prompt + read-only context** to an alternative permitted model (`headless = true`, `tools = {}` or read-only).
- Scores deterministically (schema validity, rubric/keyword/constraint checks, token/cost/latency) or optional user/critic comparison.
- Recorded strictly as `kind = 'partial'` with `scope = boundary_name` — **never merged into full-task completion rate**.

### 6.4 Method C: Selective Closed-Loop Branching Rollout & Task Rescue (`counterfactual.lua` + `worktree.lua`)
- **Snapshot & Isolation (`tools/worktree.lua`)**:
  - For Git repositories: captures `HEAD`, staged/unstaged patch, and untracked files (excluding `.git` and `.coagent`); creates detached `git worktree add --detach` under `<state>/coagent/worktrees/<id>` (or temp dir) and applies uncommitted state cleanly; always cleans up via `git worktree remove --force`.
  - For non-Git workspaces: copies workspace files (excluding `.coagent`, `.git`, `node_modules`, `.venv`, etc., capped by size) into an isolated temp directory.
  - Marks `comparability = 'exact'` (clean snapshot reproduced), `'approximate'` (e.g., external/remote terminal or uncaptured env), or `'incomparable'` (irreversible external side effects detected — **blocks automatic branching**).
- **Closed-Loop Execution**: Spawns an isolated `Controller` bound to the worktree `Workspace` + `sandbox` + read-only/auto-safe permissions (hard-denying external network/destructive/irreversible side effects), running the alternative model from `task_start` (or clean role boundary) with its own fresh tool loop — never replaying original tool calls.
- **Same-Model Control Rerun**: With probability `control_rate` (or when requested via `/route eval --control`), runs a control fork with the *same* model to quantify stochastic variance.
- **Three Explicit Purposes**:
  - `eval_only`: worktree discarded after measuring outcome & diff; main workspace untouched.
  - `rescue`: triggered when primary model stalls/fails; candidate runs in isolated worktree; if tests/verification pass and user approves (or existing approval policy permits), the verified patch is offered/applied to the live workspace through existing diff/safety checks.
  - `rescue_and_eval`: performs rescue and logs the paired comparison as a `branch` record (explicitly tagged `purpose = 'rescue_and_eval'`).

---

## 7. Model Performance Ledger & OPE Readiness (`routing_ledger.lua`)

Stored under `<stdpath('state')>/coagent/routing/` (`0700` dir, `0600` files, atomic writes, `util.redact` applied to all free-text fields):
- `<project-key>.jsonl`: append-only ledger of records.
- `<project-key>.policy.json`: current routing policy + versioned history stack for `/route rollback` and `/route reset`.

Every record includes:
- Identity & context: `id`, `ts`, `task_id`, `project`, `task_class` (`qa`, `explain`, `review`, `plan`, `bugfix`, `feature`, `refactor`, `research`, `analysis`, `general`), `difficulty` (`low|medium|high`), `role` (`builder|lead|worker|director|supervisor|critic`).
- Model metadata: `model_id`, `resolved_model`, `model_family` (`gpt|claude|gemini|o-series|other`), `effort`, `model_version_sig`.
- OPE metadata: `policy_version`, `routing_mode`, `candidate_models`, `selection_prob` (propensity score), `user_override` (boolean).
- Record type & comparability: `kind` (`actual|estimate|partial|branch|control`), `purpose` (`primary|eval_only|rescue|rescue_and_eval`), `parent_record_id`, `boundary` (`task_start|director|plan|worker|review|qa`), `comparability` (`exact|approximate|incomparable`), `confidence`.
- Outcome & cost: `outcome` (`completed|failed|cancelled|paused`), `quality` (`0..1`), `quality_signals` (objective flags: tests, supervisor, retries, user_rating), `cost` (full non-conflated vector), `cost_basis`, `utility`, `observed_regret`, `regret_scope`.
- Critic / rationale: `reason`, `root_cause`, `alternative_model`, `alternative_result_summary`.

---

## 8. Adaptive Routing Policy (`model_router.lua`)

### 8.1 Modes
| Mode | Behavior |
|---|---|
| `disabled` (default) | Zero overhead; existing `config.model` / `roles` untouched. |
| `observe` | Logs `actual` task outcomes & costs to `routing_ledger.lua`; zero routing changes, zero extra calls. |
| `recommend` | Runs Method A (`model_critic.lua`) post-hoc and surfaces concrete routing recommendations via `/route recommend` / summary notice; never overrides model automatically. |
| `evaluate` | Adds `eval_scheduler.lua` + bounded Method B/C evaluations within strict eval budget; still keeps user's chosen model unless rescued/approved. |
| `adaptive` | Uses accumulated empirical (`actual` + `branch`, optionally down-weighted `partial`) stats to select `(model, effort)` at task admission / role boundary with UCB exploration, quality floor, quota/budget awareness, and version-staleness decay. |

### 8.2 Selection Algorithm (Phase 4 — Lightweight Empirical Bayes / UCB)
1. **Explicit User Override Always Wins**: If the user set a per-task model (`/strong`, explicit `opts.model`, or `respect_explicit_model = true` when user manually ran `/model`), router records `user_override = true` and never overrides.
2. **Candidate Filtering**: Intersects `routing.candidates` (or configured role models + `fallback_models`) with backend-available permitted models; filters out models lacking required capabilities (e.g., `vision` when images are attached).
3. **Empirical Scoring per `(task_class, role, model_id)`**:
   - Aggregates only **empirical** records (`actual`, `branch`; `estimate` is **never** treated as observed performance).
   - Applies exponential recency / model-version decay (`stale_version_weight = 0.25` when `resolved_model` changed).
   - Computes Empirical-Bayes posterior mean quality $\hat{Q}_m$ and mean cost $\hat{C}_m$ (shrunk toward prior with pseudo-count $n_0 = 2$ so low-count models aren't prematurely eliminated).
   - Applies quality floor $\hat{Q}_m \ge Q_{\min}$ (unless no model meets floor, in which case highest-quality model is chosen).
   - Adds bounded UCB exploration bonus $c \sqrt{\frac{\ln(N+1)}{n_m + 1}}$ and small $\epsilon$-greedy floor (`explore_rate = 0.08`) so selection probabilities $p(a \mid x) > 0$ remain well-defined for OPE!
   - Effort selection: starts at configured effort; downshifts `high → medium → low` on `low`-difficulty tasks with high empirical quality, or when remaining task/monthly budget drops below threshold (`budget_pressure_ratio`).
4. **Policy Versioning & Rollback**: Every policy snapshot stores `version`, `updated_at`, `rules_override`, `roi_state`, and `prev_snapshot`, supporting instant `/route rollback` and `/route reset`.

---

## 9. UI & Command Surface

Minimal single command family consistent with `/director` and `/research`:
- `/route [status]` — show current mode, policy version, active routing summary, eval budget used/remaining, and ROI status.
- `/route mode <disabled|observe|recommend|evaluate|adaptive>` — switch routing mode for this session.
- `/route models` — show per-model empirical stats (tasks, completion rate, avg quality, avg cost by basis, retries, family).
- `/route recommend` — show Method A post-hoc observations & actionable routing suggestions.
- `/route eval [last|<task_id>] [model] [partial|branch]` — run on-demand counterfactual comparison for a recorded task within eval budget.
- `/route budget [status|share <0..1>|calls <n>|credits <n>]` — inspect or adjust evaluation budget caps.
- `/route policy` — inspect current routing policy rules, candidate pool, and weights.
- `/route rollback` / `/route reset` — revert to previous policy snapshot or clear learned policy overrides.
- Neovim user command: `:CoagentRoute`.
- Winbar badge (only when mode ~= `disabled`): compact `route:<mode>` segment.

---

## 10. Phased Implementation Plan & 5-Policy Evaluation

### Implementation Phases
1. **Phase 1**: `routing_ledger.lua` (JSONL + policy store + OPE fields + redaction + atomic writes) and `model_critic.lua` (Method A zero-LLM critic + non-conflated cost model).
2. **Phase 2**: `eval_scheduler.lua` (VoI + random audit + budget/cooldown/ROI brake) and Method B partial re-execution in `counterfactual.lua`.
3. **Phase 3**: `tools/worktree.lua` (Git worktree + non-Git isolated temp copy) and Method C closed-loop branching rollout + same-model control + safe task rescue in `counterfactual.lua`.
4. **Phase 4**: `model_router.lua` (5 modes, Empirical-Bayes/UCB adaptive routing, effort & quota awareness, rollback/reset) + integration into `config.lua`, `controller.lua`, `session.lua`, `worker.lua`, `init.lua`, `ui/slash.lua`, `ui/view.lua`, `plugin/coagent.lua`.
5. **Phase 5**: Comprehensive tests (`tests/counterfactual_routing_spec.lua`), sequential 5-policy evaluation suite (`eval/tasks.lua`, `eval/init.lua`, `scripts/eval.lua`), and documentation updates (`README.md`, `README_ja.md`, `doc/coagent.txt`).

### 5-Policy Sequential Evaluation Protocol (`EVAL_SUITE=routing`)
Compares 5 policies sequentially across a multi-task stream split strictly into **Warmup/Learning tasks** (tasks 1–6) and **Held-out Evaluation tasks** (tasks 7–10) covering simple Q&A/formatting, routine bugfixes, complex multi-file debugging, and research/analysis:
1. `Fixed_Strong`: always uses the designated strong model.
2. `Rule_TaskClass`: static heuristic mapping simple tasks to cheap model and complex tasks to strong model (no learning).
3. `PostHoc_Only`: Method A post-hoc critic estimates only (no counterfactual execution).
4. `Counterfactual_Selective`: Method A + budget-aware Method B/C selective evaluation.
5. `Adaptive_Full`: full budget-aware counterfactual adaptive routing with UCB + quality floor + ROI brake.

Metrics reported per policy:
- Held-out task completion rate & average quality
- Total primary cost, retry cost, additional evaluation cost, and **total combined cost**
- Wall-clock execution time
- Net cost savings vs. `Fixed_Strong` (on held-out tasks and overall)
- **Break-even task count**: estimated number of future tasks needed to amortize cumulative evaluation overhead.

> **Mock vs. Live Distinction**: `EVAL_SUITE=routing EVAL_MODE=mock make eval` deterministically verifies the routing pipeline, budget enforcement, worktree isolation, OPE logging, and break-even accounting. Real model quality and cost savings require running `EVAL_SUITE=routing EVAL_MODE=live` in an authenticated CopilotChat environment.

#### Reproducible Execution Commands
```bash
# 1. Deterministic mock pipeline verification (CI-safe, no network):
EVAL_SUITE=routing EVAL_MODE=mock make eval

# 2. Live LLM 5-policy sequential evaluation (requires authenticated CopilotChat):
EVAL_SUITE=routing EVAL_MODE=live \
  EVAL_STRONG_MODEL=claude-sonnet-4.6 \
  EVAL_CHEAP_MODEL=gpt-5-mini \
  EVAL_OUT_DIR=/tmp/routing-eval \
  make eval
```

#### Mock Pipeline Verification Snapshot (`EVAL_SUITE=routing EVAL_MODE=mock`)
- **Disjoint Cost Accounting Identity (Zero Double Counting)**:
  - `Primary Cr = Base Cr + Retry Cr` (initial attempt + retry attempts)
  - `Total Cr = Base Cr + Retry Cr + Eval Cr` (primary execution + counterfactual evaluation overhead)
  - `Net Savings vs Fixed = Fixed_Strong.Total Cr - Policy.Total Cr`
  - `Break-even Tasks = ceil(Total Eval Cr / Held-out Net Savings per Task)` (where `Held-out Net Savings per Task` subtracts any held-out evaluation spend).

| Policy | Held-out Done | Held-out Q | Base Cr | Retry Cr | Eval Cr | Total Cr (All) | Held-out Savings/Task | Net Savings vs Fixed | Break-even Tasks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Fixed_Strong` | 4/4 | 0.95 | 42.750 | 0.000 | 0.000 | 42.750 | +0.000 | +0.000 | n/a |
| `Rule_TaskClass` | 4/4 | 0.93 | 21.880 | 0.000 | 0.000 | 21.880 | +2.087 | +20.870 | n/a |
| `PostHoc_Only` | 4/4 | 0.95 | 42.750 | 0.000 | 0.000 | 42.750 | +0.000 | +0.000 | n/a |
| `Counterfactual_Selective` | 4/4 | 0.95 | 42.750 | 0.000 | 0.277 | 43.027 | +0.000 | -0.278 | n/a |
| `Adaptive_Full` | 4/4 | 0.91 | 17.706 | 0.000 | 0.092 | 17.799 | +3.131 | +24.951 | 1 |

---

## 11. Final Verification Guarantees, OPE Limits & Residual Risks

### 11.1 Hardened Guarantees Verified by Tests (`tests/counterfactual_routing_spec.lua`, 11/11)
1. **Disjoint Cost Accounting**: Verified mathematically across all 5 policies (`|Base + Retry - Primary| < 1e-9` and `|Base + Retry + Eval - Total| < 1e-9`); Method C reads raw `ctrl.task.usage` (`UsageAcc`) rather than formatted summaries so per-model token rates always compute accurately.
2. **Routing Evaluation Validity**:
   - **Difficulty & role isolation**: Non-trivial (`medium`/`high`) tasks are never downgraded using cross-difficulty or role-fallback stats alone (`stats_scope ~= 'task_class+difficulty'`).
   - **Incomparable & partial separation**: `comparability == 'incomparable'` branches and `kind == 'partial'` runs never enter full-task empirical stats (`model_stats`).
   - **Non-model failure exclusion**: Permission denials, sandbox errors, network errors, and user `/stop` cancellations tag `non_model_failure = true` and are excluded from model quality/completion stats (`n_non_model_excluded`).
   - **Same-model control variance**: `Ledger:control_variance` + `Counterfactual.compare_with_control` compute `mean_abs_delta` across paired `control` vs parent `actual` runs and report `signal_exceeds_noise`.
   - **Budget-safe exploration**: Under `budget_pressure = true`, `eps = 0` and `ucb_c = 0`, and costlier candidates are blocked when `default_model` meets quality floor.
3. **Quality-Cost Trade-offs & Scale Consistency**:
   - Combines absolute `min_quality` with per-difficulty relative `max_quality_drop` (`{ low = 0.12, medium = 0.06, high = 0.02 }`) on the **same** Empirical-Bayes posterior scale, plus a `1.35x` quality weight boost on `high`-difficulty / `research` tasks.
   - Explicit `quality_scale` (`objective_verified` / `user_rating` / `execution_heuristic` / `partial_rubric`) prevents silently averaging disparate evaluation scales; `observed_regret` refuses mismatched scales.
4. **Branching Safety & Isolation**:
   - `Worktree.create` snapshots `HEAD` + uncommitted diff + untracked files and records post-snapshot `baseline_hashes`; `Worktree.changes` diffs strictly against `baseline_hashes` (ignoring pre-existing dirty files).
   - `Worktree.apply_to_live` checks live file hashes against `baseline_hashes`, **refusing on `live_conflict`** so user/primary edits are never overwritten, and writes backups under `<state>/coagent/rescue_backups/`.
   - Counterfactual branches clear `auto.allowed_commands`, force `commands.target = 'local'`, enable `auto.sandbox_all = true`, disable `allow_delete`/`ledger`/`experiments`/`session.persist`, auto-deny approval escalations, and wrap execution in `xpcall` for guaranteed worktree cleanup.
5. **Concurrency-Safe Eval Budget & 3-Tier ROI**:
   - `EvalScheduler:reserve` / `settle` / `release` reserves in-flight calls/tokens/credits/branches synchronously before `async.run`, preventing overlapping async evaluations from exceeding hard caps.
   - `Ledger:roi_summary` strictly separates **expected savings** (Method A, unverified — never counted toward ROI payback), **counterfactual estimated savings** (Method C branches), and **realized savings** (actual adaptive routed runs).

### 11.2 Off-Policy Evaluation (OPE) Constraints
Recording `selection_prob` is **necessary but NOT sufficient** for unbiased Off-Policy Evaluation (IPS / Doubly Robust):
- **Positivity / support requirement**: Unbiased IPS requires $p(a \mid x) > 0$ for every action $a$ that the target policy selects. Deterministic decisions (`disabled`, `observe`, `recommend`, `evaluate`, `user_override`, `policy_rule`, or `budget_pressure` with `eps = 0`) log `selection_prob = 1.0` and `ope_eligibility = 'deterministic_no_positivity'` — they **cannot** be used directly for unbiased IPS!
- **Effective sample size & variance**: Even when `ope_eligibility == 'stochastic_positive_support'` (`eps > 0`), small propensities (`eps / K`) inflate IPS variance; reliable offline OPE requires sufficient empirical volume and clipped/Doubly-Robust estimators (planned as a future offline simulator).

### 11.3 Known Constraints & Future Extensions
- **Live LLM evaluation deferred to real usage**: Mock evaluation verifies harness correctness, cost identities, isolation, and guards; real-model quality/cost curves should be measured locally via `EVAL_SUITE=routing EVAL_MODE=live`.
- **CopilotChat foreground concurrency**: Live branching rollouts run via `headless = true` after primary completion to avoid aborting active foreground chats.
- **Mid-task external/process state**: Arbitrary mid-shell-session memory/GPU-process restoration is marked `incomparable` or `approximate` rather than faked.
- **Future extensions**: Doubly Robust OPE simulator over `stochastic_positive_support` records, contextual LinUCB once >100 empirical tasks accumulate per project, and automatic model-catalog drift alerts.

---

## Counterfactual Execution Routing (Topologies, Consultation & Dynamic Transitions)

Extends Budget-Aware Counterfactual Model Routing beyond single-model selection so coagent optimizes **execution topology** and **mid-task cross-model collaboration** as first-class routing policies.

### 1. Three Independent Concepts

- **Execution Profile** (`lua/coagent/agent/execution_profile.lua`): Initial task-scoped topology (`single_cheap`, `single_strong`, `lead_worker`, `consultative`) with canonical deterministic `profile.id`, model roles, reasoning efforts, consultation toggle, and review policy. Overlaid onto `Controller:roles()` for the running task only — never mutating `session.roles` or `session.model`.
- **Execution Action** (`lua/coagent/agent/execution_router.lua`): Mid-task decision (`continue`, `investigate_more`, `consult`, `delegate`, `escalate`, `switch_model`, `switch_topology`), proposed by the executing model at decision boundaries (never by an expensive per-step Router LLM) and evaluated via remaining-cost vs. terminal-quality utility including cache-invalidation and handoff overhead. Applied strictly at safe loop boundaries after all tool results commit.
- **Execution Trajectory**: Ordered record of initial profile, consultations, and safe-boundary transitions stored in the Routing Ledger. Model-initiated transitions record `selection_prob = nil` rather than fabricating OPE propensities.

### 2. Shared Task Context & Bidirectional Consultation

- **Protected Read-Only Task Context (`task_board.lua`)**: Separates immutable `CTX-REQUEST` (untruncated original user request + chronological follow-ups), `CTX-SPEC` (Prompt Director Task Spec), `CTX-PLAN` (approved plan), `CTX-ASSIGNMENT`, `CTX-CHANGES`, and `CTX-RESULTS` from model-authored `B-*` notes. Models receive a compact index lazily and cannot overwrite `CTX-*` entries; follow-up user instructions bump `revision` and flag earlier `B-*` decisions as stale.
- **General Consultation Engine (`consultation.lua`, `consult` tool)**: Usable by Workers (`lead_worker`) and primary models (`consultative`) with no arbitrary fixed per-assignment/per-task query count caps (bounded by existing task/session/monthly budgets and account limits):
  1. **Local retrieval (0 LLM calls)**: Deduplicates identical queries under unchanged `(revision, edit_seq)` and resolves pure `missing_info` lookups from `CTX-*` / fresh `B-*` decisions.
  2. **Side consultation (`role = 'consultation'`, `tools = {}`)**: Non-recursive bounded-context call returning structured JSON (`status`: `answer` | `needs_lead` | `needs_information`). Cannot alter the user request or established Lead decisions.
  3. **Main Lead escalation / handover**: Pauses Worker cleanly preserving multi-tool-call pairing (`tool_call_id` integrity), without incrementing `worker_fails`, while preserving `continue_previous: true` and already-applied edits.

### 3. Official Pricing Table, Lossless Tier Buckets & Unified Cost Engine

- **Local Official Pricing Table (`lua/coagent/agent/pricing.lua`, `version = 2026-12-25.2`)**: Directly verified against GitHub Copilot's official pricing tables (`https://docs.github.com/ja/copilot/reference/copilot-billing/models-and-pricing` & `/en/...`, `fetched_at = 2026-12-25`). Registers **only** the 33 verified official text models (including `GPT-6 Luna`, `GPT-6 Sol`, `GPT-6.1 Sol`, `GPT-6.1 Terra`, `GPT-6.2 Sol`, `GPT-6.2 Astra`, `GPT-6.3 Astra`, Anthropic Claude, Google Gemini, Microsoft MAI Code, xAI Grok, Moonshot Kimi) and never fabricates unlisted models. Tracks uncached input, cached input, cache write, output, and **per-request long-context tiers** (`> 272,000` input tokens for GPT-6 family, evaluated strictly against each individual request's `input_tokens`, never cumulative task tokens). Normalizes display names and backend/provider/versioned model IDs, prioritizes user `usage.rates`, never double-counts `reasoning_tokens`, and makes zero web/LLM calls at runtime.
- **Lossless `tier_buckets` Accumulation & Re-evaluation Precision (`usage.lua`, `pricing.lua`, `routing_ledger.lua`)**: Separates bounded per-request detail logs (`256` in `Usage`, `64` in `RoutingLedger`) from cost-accounting completeness via compact `tier_buckets` keyed by `(model_id, resolved_model_id, role, tier_threshold, pricing_tier)` plus `min_input_tokens`/`max_input_tokens`. Long tasks (e.g., 300–1,000+ requests) never undercount costs at runtime or on saved-ledger re-evaluation, while honestly distinguishing re-evaluation precision (`exact_any_threshold`, `exact_same_threshold`, `approximate_threshold_changed`, `approximate_aggregate`, `insufficient_tokens`) when long-context thresholds change.
- **Single Cost Engine Across All Subsystems**: `Usage`, `RoutingLedger`, `ExecutionRouter`, `ModelRouter`, `Monthly`, Task/Session/Monthly Budgets, `EvalScheduler`, `Counterfactual`, `:CoagentUsage`, and Live/Mock Evaluation Reports all compute credits through `Pricing.estimate_usage()`, guaranteeing identical totals for the same request set and `sum(by_model) == sum(by_role) == total`.
- **Price vs. Capability Separation (`model_critic.lua`, `execution_profile.lua`)**: `ModelCritic.relative_cost_rank()` and `compare_cost_ranks()` read monetary unit prices directly from `Pricing.unit_price_index()` on a single uniform scale (never tying `gpt-6-luna` and `gpt-6.2-sol` when `usage.rates` is unset and never mixing USD prices with legacy multipliers). Upgrade/alternative selection prefers empirical quality stats when available rather than assuming higher price implies higher quality.
- **Honest Unknown/Incomplete Cost Handling & Pareto Guard (`pricing.lua`, `routing_ledger.lua`, `eval/execution_routing.lua`)**: Explicitly classifies costs into 5 states (`monetary_estimated`, `monetary_partial`, `token_proxy`, `incomplete`, `unavailable`). Unlisted models, unresolved `auto` model IDs, missing usage telemetry, and partial input/output breakdowns are never silently priced as `0` credits and are strictly excluded from monetary Pareto frontiers.
- **Non-Destructive Historical Price Re-evaluation (`routing_ledger.lua`)**: Stored JSONL records retain execution-time estimated credits and `pricing_version` intact; `Ledger:execution_stats()` and `Ledger:model_stats()` non-destructively re-evaluate older-version records under current pricing before averaging, flagging `cost_uncertain_count` if legacy records lack sufficient token breakdown.
- **Unified Monetary Cost Scale & Profile-Level Counterfactual Loop (`execution_router.lua`, `eval_scheduler.lua`, `controller.lua`)**: Candidate Execution Profiles are compared on a single unified scale (`credits` via Empirical-Bayes shrinkage blending cold-start role-token monetary priors with empirical `avg_credits`, or unified `token_proxy` when rates are missing). Method A and `EvalScheduler` evaluate full `ExecutionProfile` alternatives — including same-primary-model different topologies (`Sol single` vs. `Sol Lead + Luna Worker`, `Luna single` vs. `Luna + Sol Consult`) — feeding verified branch records back into `Ledger:execution_stats()`.

### 4. Assignment Spec (`lua/coagent/agent/assignment_spec.lua`)

- Positions Lead as an **Assignment Director** directly inside the `worker` tool call (zero extra LLM calls).
- Supports structured `assignment_spec` (`objective`, `intent`, `scope`, `context_refs`, `constraints`, `design_decisions`, `decision_boundaries`, `dependencies`, `acceptance_criteria`, `verification_methods`, `expected_output`) for complex tasks while keeping concise `task` / `files` / `done_when` backward compatible for simple edits.
- Stored in protected `CTX-ASSIGNMENT` so it survives consultations, Main Lead escalations (`continue_previous`), and topology transitions; linked to consultations, rework, quality, and monetary cost on `RoutingLedger` records (`assignment_specs`).

### 5. Configuration & Migration

```lua
opts = {
  usage = {
    rates = {
      -- USD per 1M tokens (example; configure for your active models)
      ['your-strong-model'] = { input = 15.0, cached = 1.5, output = 75.0 },
      ['your-cheap-model']  = { input = 0.5,  cached = 0.05, output = 2.0 },
    },
  },
  routing = {
    mode = 'adaptive',
    candidates = { 'your-strong-model', 'your-cheap-model' },
    execution = {
      enabled = true,
      objective = 'balanced', -- 'economy' | 'balanced' | 'quality'
      profiles = {
        single = true,
        lead_worker = true,
        consultative = true,
      },
      dynamic_transition = true,
      model_initiated_consultation = true,
    },
  },
}
```

- **Migrating from existing `roles.preset = 'lead'`**: Existing Lead/Worker configs automatically gain protected `CTX-*` Task Context and collaborative `consult` support (opt out via `roles.worker = { consultation = false }`). To let coagent pick between `single_cheap`, `single_strong`, `lead_worker`, and `consultative` automatically per task, set `routing.mode = 'adaptive'` and `routing.execution.enabled = true` (leaving `session.model` and `session.roles.preset` unpinned).
- **Commands**: `/route exec [status|on|off|economy|balanced|quality]`, `/route profiles`, `/route eval last <topology|model> [branch|partial|control|rescue]`.

### 6. Evaluation Suite, Staged Live Evaluation Guide & Known Limitations

- **6-Policy x 7-Category Evaluation (`lua/coagent/eval/execution_routing.lua`, `EVAL_SUITE=execution make eval`)**: Compares `Fixed_Strong`, `Fixed_Cheap`, `Fixed_Lead`, `Bidirectional_Lead`, `Consultative`, and `Adaptive_Execution` across 7 task categories split strictly into `warmup` (4 tasks: `t1_simple_edit`, `t2_multi_file`, `t3_ambiguous_spec`, `t4_complex_bug`) and held-out `eval` (3 tasks: `t5_algorithm`, `t6_test_failure`, `t7_codebase_investigation`).
- **Two Evaluation Modes (`EVAL_WORKFLOW_MODE`)**:
  - `isolated` (default): Standalone execution-profile comparison (`Prompt Director` / `Plan` / `Critic` off) to isolate topology, consultation, and routing behavior cleanly.
  - `workflow`: Full production-equivalent pipeline including **Prompt Director**, **Plan** (headless auto-approve), **Assignment Spec**, **Lead/Worker Consultation**, **Final Check Critic Review**, and **Retries**. Counterfactual branches in `workflow` mode match the exact same Director, Plan, and Review stages (`EVAL_BRANCH_WORKFLOW_MODE=match`, default) so cost differences reflect topology/model choices rather than omitted stages; setting `EVAL_BRANCH_WORKFLOW_MODE=lightweight` explicitly marks those branches `incomparable` (`lightweight_branch_eval`) and keeps them separate from full-workflow empirical stats.
- **Pre-Call Soft Credit Budget (`EVAL_MAX_CREDITS`)**: Enforces a **soft budget** with pre-call gating across EVERY LLM call (primary execution, Director, Plan, Worker, Consultation, Critic, and Counterfactual branches) using estimated input tokens, expected/max output tokens, and model rates. Aborts immediately if usage telemetry is missing or model rates are unknown so budgeted runs never proceed blind. Because an already-dispatched provider response can exceed pre-call output estimates, this is explicitly reported as a **soft budget** (`budget_type = 'soft_budget_pre_call_gated'`) with `overshoot_credits` recorded honestly (never described as an absolute strict cap).
- **Fair Task-Set Comparison on Budget Stops**: Official Pareto frontiers require BOTH complete monetary cost (`monetary_estimated`) AND identical completed target task sets across compared policies; incomplete/budget-stopped policies are separated from official results, and a clearly labeled **provisional comparison over shared completed tasks** is shown when overlapping tasks exist (preserving `warmup` vs. `eval` separation for `Adaptive_Execution`).
- **Recorded Metrics & Breakdowns (`results.json` + `report.md`)**:
  - Task success rate (`success_rate`, `tasks_passed / tasks_total`) and quality (`avg_quality`, `warmup` vs. `eval` splits)
  - Total monetary credits (`total_monetary_credits`, `eval_credits`, `total_with_eval_credits`) and cost per successful task (`cost_per_success_credits`), guarded by honest `cost_status`
  - Breakdown by model (`by_model`), role (`by_role`), and disjoint processing stage (`by_stage`: `director`, `planning`, `execution`, `consultation`, `review`, `counterfactual_eval`)
  - Mechanism cost & effect (`effects.consultation`, `effects.delegation`, `effects.transitions`, `effects.retries`) and evaluation overhead (`eval_branches_run`, `eval_credits`)

#### Staged Live Evaluation Guide (Safe Incremental Rollout)

Run Live evaluations incrementally from 1 task with a soft `EVAL_MAX_CREDITS` budget before scaling up:

```bash
# Stage 0 — Deterministic Mock dry-run (0 paid calls; verifies CLI & filters):
EVAL_SUITE=execution EVAL_MODE=mock \
  EVAL_TASKS=t1_simple_edit,t3_ambiguous_spec \
  EVAL_CONDITIONS=Fixed_Strong,Fixed_Cheap,Bidirectional_Lead,Consultative \
  EVAL_WORKFLOW_MODE=workflow \
  EVAL_MAX_CREDITS=50 \
  EVAL_OUT_DIR=/tmp/exec-eval-mock \
  make eval

# Stage 1 — Live smoke test (1 simple task x 2 policies, 5-credit soft budget):
EVAL_SUITE=execution EVAL_MODE=live \
  EVAL_STRONG_MODEL=gpt-6.2-sol EVAL_CHEAP_MODEL=gpt-6-luna \
  EVAL_TASKS=t1_simple_edit \
  EVAL_CONDITIONS=Fixed_Strong,Fixed_Cheap \
  EVAL_MAX_CREDITS=5 \
  EVAL_OUT_DIR=/tmp/exec-eval-stage1 \
  make eval

# Stage 2 — Small comparative slice (1 simple + 2 ambiguous/complex tasks x 4 topologies):
EVAL_SUITE=execution EVAL_MODE=live \
  EVAL_STRONG_MODEL=gpt-6.2-sol EVAL_CHEAP_MODEL=gpt-6-luna \
  EVAL_TASKS=t1_simple_edit,t3_ambiguous_spec,t4_complex_bug \
  EVAL_CONDITIONS=Fixed_Strong,Fixed_Cheap,Bidirectional_Lead,Consultative \
  EVAL_MAX_CREDITS=30 \
  EVAL_OUT_DIR=/tmp/exec-eval-stage2 \
  make eval

# Stage 3 — Full 6-policy isolated comparison (all 7 tasks, warmup + held-out eval):
EVAL_SUITE=execution EVAL_MODE=live \
  EVAL_STRONG_MODEL=gpt-6.2-sol EVAL_CHEAP_MODEL=gpt-6-luna \
  EVAL_WORKFLOW_MODE=isolated \
  EVAL_MAX_CREDITS=100 \
  EVAL_OUT_DIR=/tmp/exec-eval-stage3 \
  make eval

# Stage 4 — Full production-workflow end-to-end evaluation (Director + Plan + AssignmentSpec + Consult + Critic):
EVAL_SUITE=execution EVAL_MODE=live \
  EVAL_STRONG_MODEL=gpt-6.2-sol EVAL_CHEAP_MODEL=gpt-6-luna \
  EVAL_WORKFLOW_MODE=workflow \
  EVAL_MAX_CREDITS=150 \
  EVAL_OUT_DIR=/tmp/exec-eval-stage4 \
  make eval
```

| Env Var | Values / Example | Purpose |
|---|---|---|
| `EVAL_SUITE` | `execution` | Selects the Counterfactual Execution Routing suite |
| `EVAL_MODE` | `mock` (default) \| `live` | Mock (CI-safe, 0 API cost) vs. real CopilotChat backend |
| `EVAL_WORKFLOW_MODE` | `isolated` (default) \| `workflow` | Standalone topology comparison vs. full Director/Plan/Review workflow |
| `EVAL_BRANCH_WORKFLOW_MODE` | `match` (default) \| `lightweight` | Match primary workflow stages in Counterfactual branches (recommended) vs. separate non-comparable lightweight branches |
| `EVAL_TASKS` | `t1_simple_edit,t3_ambiguous_spec` | Comma-separated subset of the 7 task IDs (`t1_simple_edit` .. `t7_codebase_investigation`) |
| `EVAL_CONDITIONS` | `Fixed_Strong,Consultative` | Comma-separated subset of the 6 policy IDs |
| `EVAL_MAX_CREDITS` | `5`, `30`, `100` | Pre-call gated soft credit budget across primary runs and Counterfactual branches (`overshoot_credits` reported) |
| `EVAL_STRONG_MODEL` / `EVAL_CHEAP_MODEL` | `gpt-6.2-sol` / `gpt-6-luna` | Candidate models (priced via official table or `usage.rates`) |
| `EVAL_OUT_DIR` | `/tmp/exec-eval-stage1` | Saves `results.json` and `report.md` |

- **Strict Mock vs. Live separation**: `EVAL_MODE=mock` sets `live_executed = false`; `EVAL_MODE=live` invokes the real CopilotChat backend and errors cleanly if unavailable (never silently falling back to Mock).
- **Known limitations**:
  - Mid-task counterfactual branching from arbitrary mid-execution states is not yet reconstructed; Method C branches start from `task_start` snapshots (and Method B covers single-turn `consultation` / `director` / `plan` / `review` boundaries).
  - Model-initiated transitions lack known exploration propensities (`selection_prob = nil`), so strict IPS/DR Off-Policy Evaluation applies only to task-admission profile selection with positive `explore_rate`.
  - Official built-in pricing covers the 33 verified GitHub Copilot models (`gpt-6.2-sol`, `gpt-6-luna`, etc.); custom/unlisted models require `usage.rates` or fall back honestly to `token_proxy` / `incomplete` and are excluded from monetary Pareto frontiers.
