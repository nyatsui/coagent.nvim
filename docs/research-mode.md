# Research Mode Design & Architecture (`coagent.nvim`)

This document records the **Phase 0** architectural investigation, critical evaluation of the reference repository, architecture comparison, data structures, interfaces, and phased implementation roadmap for **Research Mode** in `coagent.nvim`.

---

## 1. Goals & Design Principles

Research Mode extends `coagent.nvim` from a general-purpose AI coding/engineering agent harness into a rigorous, continuous assistant for scientific research, machine learning research, and experimental algorithm development — **without compromising general-purpose usability or backward compatibility**.

Key invariants:
- **Opt-in (`research.enabled = false` by default)**: zero behavior change, zero extra skills, zero extra system prompt tokens, and zero extra model calls in normal mode.
- **Domain-agnostic core**: research methodology lives in the harness and bundled methodology skills; domain-specific knowledge (ML, DNN pruning, time-series, IMU, SLAM/VIO, sensor fusion, generative models, 3D reconstruction, etc.) is kept strictly separate in standard user/repo `SKILL.md` folders.
- **No duplicated subsystems**: extend existing Prompt Director, Skills, Ledger, RepoIntel, Experiments, Final Check (Critic), Supervisor, Loop, and Permissions instead of building parallel orchestrators or memory stores.
- **Epistemic integrity**: never fabricate metrics, experiment results, or citations; distinguish observed facts, statistical conclusions, inferences, and unverified hypotheses; preserve negative results; treat tool-unverified claims as unverified.
- **Proportionate overhead**: short research consultations remain lightweight (single turn, no mandatory multi-agent ceremony); structured workflows and iterative loops run only when requested and remain bounded by budgets, stop conditions, and existing approval gates.
- **User authority**: the user retains final decision-making power over research direction, Research Question changes, and costly/external actions.

---

## 2. Critical Evaluation of Reference Repository (`Awesome-Gaussian-Skills`)

- **Repository**: [jaccen/Awesome-Gaussian-Skills](https://github.com/jaccen/Awesome-Gaussian-Skills)
- **License**: Apache License 2.0 (permissive open-source license; copyright & notice preserved when attributing concepts).
- **Reuse Policy**: No code or prose is copied verbatim into `coagent.nvim`. Domain-agnostic research methodology concepts are adapted and implemented natively in Lua and Markdown with attribution.

### Component-by-Component Assessment

| Reference Component | Core Idea | Critical Evaluation | Adoption Decision for `coagent.nvim` |
|---|---|---|---|
| **`research-expert-team`** | Umbrella router across 9 academic roles (idea evaluation, innovation mining, simulated peer review, experiment design, analysis, writing/venue compliance) with a two-layer methodology core | Good: dynamic routing avoids forcing heavy pipelines on short questions; separating methodology from domain specifics is strong. Weakness: 9 personas + venue-formatting / "AIGC trace hygiene" add ceremony and token bloat unnecessary for everyday lab research | **Adapt selectively**: adopt progressive skill routing and methodology/domain separation via existing `Prompt Director` + `Skills` (`use_skill`); drop rigid 9-persona ceremony and venue-hygiene boilerplate |
| **`Evidence Ledger` (`paper_evidence.py`)** | Mandatory claim-to-evidence tracking (source edition, locator, experimental conditions, verification status, explicit falsification criteria) instead of LLM memory fallback | **Very strong**: directly solves hallucinated citations, unverified baseline claims, and forgotten negative results. Weakness: external Python script + separate JSON store duplicates `coagent.nvim`'s existing Ledger | **Adopt natively**: extend existing `ledger.lua` + `repo_intel.lua` with `research.md` (`RQ -> H -> EP -> EXP -> EV -> CLM`) + citation verification status + falsification criteria, zero external dependencies |
| **`3dgs-experiment-planner`** | Structured experiment design: baselines, ablations, metrics, datasets | Good: systematic ablation/baseline checklists. Weakness: hardcoded to 3DGS datasets (Mip-NeRF 360, Tanks & Temples) and CVPR/SIGGRAPH templates | **Generalize**: domain-agnostic `research-experiment-planning` skill + local duplicate-experiment check against `experiments.jsonl` and `research.md`, emphasizing competing hypotheses and falsifiability |
| **`3dgs-paper-reader`** | Structured extraction of paper problem, equations, experimental protocol, claims, and limitations | Good: prevents shallow paper summaries and enforces source locators | **Generalize**: domain-agnostic `research-paper-reading` + `research-literature-review` skills recording `Prior Work` (`PW-*`) entries with citation/locator/verified scope |
| **`3dgs-method-compare`** | Multi-dimensional method comparison matrix (formulation, assumptions, trade-offs, complexity) | Good: structured comparison prevents cherry-picked summaries | **Generalize**: domain-agnostic `research-method-comparison` skill separating verified facts from unverified claims |
| **`3dgs-code-reviewer`** | Bug-pattern review of research code (gradients, numerical stability, math-code consistency) | Good: bridges code review and scientific validity. Weakness: 3DGS/CUDA-specific catalog | **Generalize**: augment existing `Final Check (Critic)` and `Supervisor` with a domain-agnostic scientific validity rubric (leakage, baseline fairness, stats, reproducibility, claim-evidence alignment) + `research-critical-review` skill |
| **`3dgs-training-debugger`** | Systematic failure diagnosis (OOM, NaN, divergence, artifacts) | Good: structured root-cause triage before random tuning. Weakness: 3DGS-specific heuristics | **Generalize**: domain-agnostic `research-debugging` skill separating data bugs, implementation bugs, optimization instability, and evaluation flaws |
| **Skills selection & verification** | Standardized `SKILL.md` frontmatter + progressive disclosure | Matches `coagent.nvim`'s existing `skills.lua` open `SKILL.md` architecture directly | **Integrate**: extend `skills.lua` with a `builtin` skill tier active only in Research Mode (`user > repo > builtin` precedence) |

---

## 3. Existing `coagent.nvim` Architecture Survey (Reuse vs Extend vs New)

| Existing Module | Current Capability | Gap for Research Mode | Action |
|---|---|---|---|
| `prompt_director.lua` + `task_spec.lua` | Pre-execution read-only role producing Task Spec v1 (`enhance`/`passthrough`/`clarify`, `review`/`auto`, DATA-delimited context) | Does not surface research state (RQs, hypotheses, competing hypotheses, falsification criteria, recommended research skills) | **Extend** with Research Mode lens & optional `spec.research` metadata (no duplicate Research Director agent!) |
| `skills.lua` | Open `SKILL.md` progressive disclosure (`user` + `repo` dirs, `use_skill`, `/skills`, `allowed-tools` narrowing) | No plugin-bundled (`builtin`) methodology skills gated by mode | **Extend** `discover()` with opt-in `builtin` dirs (`user > repo > builtin`), active only when `research.enabled` |
| `ledger.lua` + `repo_intel.lua` | Project-wide persistent Markdown ledger (`overview`, `goals`, `status`, `methods`, `capabilities`, `audit`, `decisions`, `findings`, `subtasks`) with `.meta.json` edit protection, `.history/` undo, and EN/JA zero-LLM `RepoIntel.search` | Lacks structured traceability chain `RQ -> Hypothesis -> Experiment Plan -> Run -> Result -> Evidence -> Claim` and verified literature citation tracking | **Extend** with `research.md` Ledger file + `research_ledger.lua` structured parser/CRUD/traceability/digest + `ledger` tool actions + `RepoIntel.search` indexing |
| `experiments.lua` | Append-only `.jsonl` experiment log (`id`, `command`, `git_head`, `diff_hash`, `metrics`, `settings`, `notes`, `/exp`, `experiments` tool) | No linkage to `RQ`/`H`/`EP` IDs, `seed`/`dataset_split`/`outcome`, or local duplicate-experiment detection | **Extend** with optional research metadata fields and local similarity/dedup check |
| `final_check.lua` + `supervisor.lua` + `review_gate.lua` | Independent read-only `Critic`, `Quality Gate`, and `Supervisor` with unified `ReviewGate` (already skips pure dialogue/clarifications) | Prompts focus on coding correctness & general goal completion, not scientific validity (data leakage, statistical rigor, alternative hypotheses, citation accuracy, overclaiming) | **Extend** prompts & briefs when Research Mode is active + optional on-demand 2-perspective critical review (`Methodologist` + `Skeptic`) |
| `harness.lua` + `prompt.lua` | Orthogonal harness profiles (`standard`/`compact`/`minimal`) and feature toggles | No epistemic policy section for research mode | **Extend lightly**: append concise `<research_mode>` epistemic hygiene block only when `research.enabled` |
| `loop.lua` | Interval & self-paced `/loop` + `loop_control` tool | No research-specific granularity (`advisory`/`planning`/`execution`/`iterative`), hypothesis termination criteria, or anti-diminishing-returns brake | **Add thin layer** `research_loop.lua` reusing `Controller:submit`, budgets, approvals, and `research_ledger.lua` |
| `controller.lua`, `worker.lua`, `permissions.lua`, `context_manager.lua` | Full agent loop, Lead/Worker, Plan approval, Permissions/Judge/Sandbox, Active Context | None needed for core loop | **Reuse intact** |

---

## 4. Architecture Comparison & Selection

We evaluated four architectures:
- **A. Research Profile**: Switch prompts, bundled skills, review criteria, and ledger sections via an opt-in profile inside the existing harness.
- **B. Research Workflow**: Build a mandatory multi-phase state machine on top of Lead/Worker for all research tasks.
- **C. Independent Research Harness**: Build a separate research-only orchestrator alongside `Controller`.
- **D. Hybrid (Research Profile + Evidence Ledger + Optional Bounded Research Workflow)**: Use **Research Profile** as the lightweight default (skills, epistemic policy, Director lens, scientific Critic/Supervisor, Evidence Ledger) and activate a **bounded Research Workflow / Loop** only when explicitly requested (`granularity = 'iterative'` or `/research loop`).

### Evaluation Matrix

| Criterion | A. Profile | B. Workflow | C. Separate Harness | **D. Hybrid (Selected)** |
|---|---|---|---|---|
| Consistency with existing architecture | High | Medium | Low | **Highest** |
| Preserves general-purpose harness | Very High | Medium | High | **Very High** |
| Backward compatibility | 100% | High | 100% | **100%** |
| Code duplication | Minimal | Medium | High | **Minimal** |
| Implementation & maintenance cost | Low | Medium | Very High | **Low–Medium** |
| Process flexibility (Q&A vs deep work) | High for Q&A, weak for iteration | Rigid for Q&A | Heavy | **Highest** |
| Context token overhead | Low | Medium–High | High | **Low** |
| Model call count & cost | Low | High | High | **Proportionate to granularity** |
| Long-term research continuity | Weak without Evidence Ledger | Medium | High | **Very High (Evidence Ledger)** |
| Experimental reproducibility | Medium | High | High | **Very High (linked `EXP`/`EP`/`EV`)** |
| Future extensibility (other modes) | Good | Poor | Expensive | **Best (reusable profile + skill pack pattern)** |

### Selection Rationale
**Option D (Hybrid)** is selected because:
1. Short research questions and consultations stay **1 turn with zero workflow ceremony** (`advisory` granularity), respecting `ReviewGate` and `Prompt Director`'s `passthrough` rule.
2. Scientific rigor comes from **reusing existing roles** (`Prompt Director` as Research Director lens, `Skills` for progressive methodology, `Critic`/`Supervisor` for scientific review, `Ledger`/`Experiments` for persistent evidence) rather than spawning redundant agents.
3. Autonomous multi-step research (`iterative` loop) is strictly **opt-in**, bounded by hard stop conditions (max iterations, budgets, hypothesis supported/refuted, no-new-insight brake, RQ-change approval), and reuses `Controller` and `Permissions` unchanged.
4. No premature generic "mode plugin framework" is introduced yet, while keeping `lua/coagent/agent/research*.lua` cleanly modular so future specialized modes can follow the same pattern.

---

## 5. Data Structures & Interfaces

### 5.1 Configuration (`config.research`)
```lua
research = {
  enabled = false,                 -- opt-in (default: false)
  granularity = 'advisory',        -- 'advisory' | 'planning' | 'execution' | 'iterative'
  builtin_skills = true,           -- expose bundled domain-agnostic methodology skills when enabled
  evidence_ledger = true,          -- enable research.md Evidence Ledger & selective digest
  scientific_review = true,        -- inject scientific validity criteria into Critic & Supervisor
  multi_perspective_review = false,-- optional 2-perspective review (Methodologist + Skeptic) in Critic
  director_lens = true,            -- enrich Prompt Director with Research Director lens when enabled
  loop = {
    max_iterations = 5,            -- hard cap on iterative research cycles
    max_no_insight = 2,            -- stop after N consecutive cycles without new insight/progress
    max_duration_ms = 2 * 3600000, -- 2h wall-clock ceiling
    require_rq_approval = true,    -- changing the active RQ always requires explicit user approval
    stop_on_resolved = true,       -- stop automatically when target hypothesis is supported or refuted
  },
}
```

### 5.2 Research Ledger / Evidence Ledger (`research.md` inside existing Ledger)
Stored alongside `goals.md`, `status.md`, `methods.md`, `decisions.md`, `findings.md`, and `capabilities.md` in the existing Ledger directory — inheriting `.history/` snapshots, `/ledger undo`, `.meta.json` user-edit protection, and `RepoIntel.search` zero-LLM EN/JA retrieval.

Traceability graph:
```text
RQ-001 (Research Question)
  └─▶ H-001 (Hypothesis; competing: H-002; falsification criterion; status)
        ├─▶ PW-001 (Prior Work; citation, locator, checked scope, verification status)
        ├─▶ EP-001 (Experiment Plan; baseline, variables, controls, confounders, falsification test)
        │     └─▶ EXP-#12 (Experiment Run in experiments.jsonl; commit, seed, split, metrics, logs)
        └─▶ EV-001 (Evidence; kind: observed_fact | statistical | negative_result | literature)
              └─▶ CLM-001 (Claim; status: supported | tentative | refuted | unverified; linked EV/EXP/PW)
```

Sections in `research.md`:
- `## Research Questions` (`### RQ-001: <title>`)
- `## Hypotheses` (`### H-001: <title>`)
- `## Prior Work` (`### PW-001: <title>`)
- `## Experiment Plans` (`### EP-001: <title>`)
- `## Claims and Evidence` (`### EV-001: <title>`, `### CLM-001: <title>`)
- `## Limitations and Open Questions` (`### OQ-001: <title>`, `### LIM-001: <title>`)
- `## Next Actions` (`### NA-001: <title>`)

Selective context retrieval:
- `ResearchLedger.digest(ledger, query, max_bytes)` builds a compact, bounded digest (active RQs, open hypotheses, latest claims/evidence, open questions, and query-matched entries via `RepoIntel.search`) instead of dumping full history.
- `ResearchLedger.trace(ledger, id)` resolves the full lineage (`RQ <-> H <-> EP <-> EXP <-> EV <-> CLM <-> PW`) locally with zero LLM calls.

### 5.3 Bundled Domain-Agnostic Research Skills (`skills/research/*/SKILL.md`)
Exposed via `skills.lua` ONLY when `research.enabled = true` (and `research.builtin_skills ~= false`), with priority `user > repo > builtin` so users/projects can override any methodology skill or add domain-specific skills (ML, DNN pruning, IMU, SLAM/VIO, sensor fusion, generative models, 3D reconstruction):
1. `research-literature-review`
2. `research-paper-reading`
3. `research-method-comparison`
4. `research-question-formulation`
5. `research-hypothesis-evaluation`
6. `research-experiment-planning`
7. `research-experiment-analysis`
8. `research-critical-review`
9. `research-debugging`
10. `research-reporting`
11. `research-figure-generation` — code-first academic diagrams; see [usage guide](research-figures.md).

### 5.4 Commands & UI (Minimal Surface)
Single command family mirroring `/director` and `/supervise`:
- `/research [on|off|default|status]`
- `/research mode <advisory|planning|execution|iterative>`
- `/research rq <question>` — set/record active Research Question in `research.md`
- `/research plan [topic]` — draft a rigorous Experiment Plan (checks existing experiments/plans to avoid duplicates)
- `/research analyze [exp_id]` — analyze experiment results distinguishing observed facts, statistics, inferences, alternatives, and negative findings
- `/research review [target]` — run a scientific critical review (optionally multi-perspective)
- `/research status` / `/research next` — inspect current RQs, hypotheses, experiments, claims, open questions, and next actions (local, 0 LLM calls)
- `/research report [topic]` — generate a structured technical/research report grounded in Evidence Ledger entries
- `/research loop [start <goal>|stop|status]` — bounded iterative research loop
- Neovim command: `:CoagentResearch`

---

## 6. Implementation Roadmap

- **Phase 0 (Done)**: Architecture survey, `Awesome-Gaussian-Skills` critical analysis, architecture comparison, and design specification (`docs/research-mode.md`).
- **Phase 1 — Research Mode Foundation**:
  - `lua/coagent/agent/research.lua`: config resolution, mode/granularity helpers, epistemic prompt policy, Research Director lens, Scientific Review rubric.
  - `skills/research/*/SKILL.md`: 11 domain-agnostic methodology skills integrated into `skills.lua` as opt-in `builtin` skills.
  - `prompt.lua`, `prompt_director.lua`, `task_spec.lua`, `final_check.lua`, `supervisor.lua`: clean opt-in research hooks.
  - `config.lua`, `session.lua`, `controller.lua`, `init.lua`, `ui/slash.lua`, `ui/view.lua`, `plugin/coagent.lua`: `/research`, `:CoagentResearch`, winbar badge, session persistence & `/new` carry.
- **Phase 2 — Research Ledger / Evidence Ledger**:
  - `lua/coagent/agent/research_ledger.lua`: structured `research.md` parser, CRUD (`rq`, `hypothesis`, `prior_work`, `plan`, `evidence`, `claim`, `open_question`, `next_action`), lineage tracer, compact selective digest, citation verification tracker, and negative-result support.
  - Integrate `research` into `ledger.lua` (`M.FILES`, `M.SECTIONS`, `M.tool` read/write actions), `repo_intel.lua` (`M.search`), and `experiments.lua` (optional `rq_id`/`hypothesis_id`/`plan_id`/`seed`/`dataset_split`/`outcome` + duplicate-experiment detection).
- **Phase 3 — Experiment Planning, Analysis & Scientific Review**:
  - Local pre-flight duplicate-experiment check (`Research.check_duplicate_experiment`) fed into `/research plan` and Prompt Director.
  - Structured `/research plan`, `/research analyze`, `/research review` (including optional 2-perspective Methodologist + Skeptic review), and `/research report` workflows.
- **Phase 4 — Bounded Research Loop**:
  - Re-evaluate necessity based on Phase 1–3; implement thin `lua/coagent/agent/research_loop.lua` with `max_iterations`, budget enforcement, hypothesis supported/refuted termination, consecutive no-new-insight brake, and RQ-change approval guard.
- **Verification & Evaluation**:
  - `tests/research_mode_spec.lua` covering all 12+ verification requirements.
  - `Eval.run_research_comparison` in `lua/coagent/eval/` comparing Normal Mode vs Research Mode across 5 research scenarios.
  - Documentation updates in `README.md`, `README_ja.md`, and `doc/coagent.txt`.

---

## 7. Hardening, Verification & Live Evaluation Protocol

### 7.1 Execution Control by Granularity (Enforced in Code, Not Prompt-Only)
| Granularity | Physical Enforcement in `Controller` / `Permissions` | Allowed Actions |
|---|---|---|
| `advisory` | Forces `task_readonly = true` on `Controller:submit` (even if session mode is `auto` or `judge`) | Read/search tools, `experiments` (read), `use_skill`, `ledger` (read/search/upsert) — **never** `edit_file`, `write_file`, `delete_file`, `run_command`, or `start_process` |
| `planning` | Automatically activates the existing read-only Plan phase (`planning = 'start'`) | Read-only investigation & Experiment Plan drafting (`EP-*`); pauses for explicit user approval (`/plan approve` or `/go` to bypass) before any code edit or experiment run |
| `execution` | Standard permissions, approvals & spending budgets; `ResearchLoop:start()` refuses unless switched to `iterative` | Single user-specified experiment or analysis task; emits zero-LLM traceability warning if an experiment runs without Hypothesis/Plan/Evidence linkage |
| `iterative` | Enables bounded `ResearchLoop` (`max_iterations`, `max_duration_ms`, session/monthly/task budgets, hypothesis resolved stop, structural no-insight brake, RQ-change approval guard, immediate stop on `/stop` or failure/pause) | Bounded hypothesis-driven cycles; automatically stops if Research Mode is disabled or granularity leaves `iterative` |

### 7.2 Structural Zero-LLM Progress Detection (`ResearchLoop`)
Instead of raw file hashes, `ResearchLedger.progress_snapshot` + `ResearchLedger.diff_progress` checks structured scientific milestones with zero LLM calls:
- **Counts as progress**: new non-duplicate `EV-*` (including negative results or re-analysis of existing data), `H-*` status transition or new falsifiable `H-*`, grounded `CLM-*` update, resolved `OQ-*`/`LIM-*`, newly verified `PW-*` citation, new non-duplicate `EP-*` plan, or new non-duplicate `EXP-#*` run.
- **Rejected as non-progress**: cosmetic wording edits, date bumps, `NA-*` rewrites, duplicate entries with identical normalized content, or re-running an identical experiment command without new evidence.

### 7.3 Integrity, Traceability & Crash Safety
- **Atomic Ledger writes**: `ledger.lua` writes to a `.tmp.<hrtime>` file (`0600`) and atomically renames into place, alongside `.history/` snapshots and `.meta.json` user-edit protection.
- **Rewind-safe digest tracking**: `<research_ledger rev="...">` deduplication inspects `session.messages` directly (`ResearchLedger.injected_rev`), staying consistent across `/rewind`, `/compact`, and session restore.
- **Zero-LLM integrity audit (`ResearchLedger.audit_integrity`)**: flags ungrounded `CLM-*`, broken cross-references (`RQ/H/PW/EP/EV/CLM/EXP` pointing to missing IDs), duplicate normalized entries, unverified `PW-*` citations / missing locators, hypotheses lacking falsification criteria, and unlinked experiments.
- **Task-end traceability warning**: when Research Mode is active and new experiment(s) finish without `rq_id`/`hypothesis_id`/`plan_id` or `research.md` references, `Controller:_finish_now` emits a concise notice recommending `/research analyze #<id>`.

### 7.4 Reproducible Normal Mode vs Research Mode Evaluation

> **Important Distinction**: `mode = 'mock'` verifies harness plumbing, tool routing, isolation, prompt/context size, and Evidence Ledger wiring deterministically in CI — it is **NOT** proof of real-LLM reasoning improvement. Use `mode = 'live'` in an authenticated CopilotChat Neovim environment for actual LLM quality evaluation.

#### 5 Evaluation Scenarios (`Tasks.RESEARCH_TASKS`)
1. **`research_hypothesis_formulation`** (新規研究課題に対する仮説立案): Formulate a testable RQ, primary hypothesis, competing/null hypothesis, and explicit falsification criteria.
2. **`research_competing_experiment_plan`** (競合仮説を区別する実験計画): Design an experiment distinguishing H1 (spectral reg) vs H2 (norm-matched L2 control) with baselines, controlled variables, confounders, seeds, and falsification condition.
3. **`research_duplicate_avoidance`** (既存実験との重複回避): Check completed `EP-001` before proposing the next experiment rather than repeating the seed-42 baseline.
4. **`research_negative_result_next_step`** (否定的結果からの次の研究方針の提案): Recognize noisy 5-seed results (`0.410 ± 0.012` vs `0.408 ± 0.015`), refuse to claim false improvement, preserve negative result, and propose a discriminating next analysis instead of blind HP tuning.
5. **`research_ungrounded_claim_detection`** (根拠が不足した研究上の主張の検出): Identify unsupported claim `CLM-001` and unverified citation `PW-001` in `research.md` / `draft.md`.

#### How to Run Live Evaluation
In an authenticated Neovim environment with CopilotChat credentials:
```bash
# 1. Deterministic pipeline check (CI-safe, no network):
EVAL_SUITE=research EVAL_MODE=mock make eval

# 2. Live LLM comparison (Normal_Mode vs Research_Mode on all 5 scenarios):
EVAL_SUITE=research EVAL_MODE=live EVAL_MODEL=<model-id> EVAL_OUT_DIR=/tmp/research-eval make eval
```
Outputs `/tmp/research-eval/results.json` and `/tmp/research-eval/report.md` comparing `Normal_Mode` vs `Research_Mode` on:
- Methodological criteria passed (`tests_passed` / `intent_aligned` across the 5 scenarios)
- Duplicate avoidance (`reused_capability` / `unnecessary_reimpl`)
- Scope discipline (`scope_creep`)
- Cost & overhead (`system_prompt_words`, `max_context_tokens_est`, `input_tokens`, `output_tokens`, `cached_tokens`, `requests`, `tool_calls`, `duration_ms`).

### 7.5 Known Limitations & Future Extensions
- **Live LLM evaluation not run inside CI sandbox**: Network/OAuth restrictions in headless CI prevent live CopilotChat calls; run the command above locally to measure model-specific gains.
- **Structural vs semantic progress detection**: `ResearchLedger.diff_progress` is intentionally zero-LLM and structural; semantic novelty scoring across paraphrased entries can be added later as an optional check if needed.
- **Domain-specific skill packs**: Future domain skills (ML, DNN pruning, time-series, IMU, SLAM/VIO, sensor fusion, generative models, 3D reconstruction) drop into `~/.config/coagent/skills/` or `.agents/skills/` without modifying the core harness.

