# Continuous Code & Research Consolidation

`coagent.nvim` integrates continuous, verification-gated code and research asset consolidation directly into existing modules (`prompt.lua`, `prompt_director.lua`, `task_spec.lua`, `experiments.lua`, `code_analysis.lua`, `repo_intel.lua`, `research_ledger.lua`, and `consolidation.lua`) — inspired by NVIDIA Research's `nanolize` without creating duplicate subsystems.

## Architecture (6 Phases)

```text
User Request
  ↓
Phase 1: Lean Coding (Prompt Director + Default Prompts + Opt-in Skill)
  ↓  (reuse existing capabilities, smallest complete solution, preserve distinct research methods)
Lead / Builder / Worker Execution
  ↓
Phase 2: Experiment Lifecycle Management (experiments.lua)
  ├─ Experiment Manifest v1 (schema_version, source snapshot, env fingerprint, artifacts, reproducibility)
  ├─ Non-destructive snapshots (git clean / git dirty patch + safe untracked / non-git / remote)
  ├─ Active / Archived lossless split (`experiments.jsonl` + `experiments-archive.jsonl` + Artifact Index)
  └─ Isolated reproduction (`/exp reproduce <id> [--confirm]`, separate code vs result verification)
  ↓
Phase 3: Extended 4-Pillar Read-Only Audit (`/ledger audit --local | --deep`, `/research audit`)
  ├─ Code Audit (metrics, incremental hash cache, clusters, thin wrappers, capability reimplementations)
  ├─ Experiment Audit (`Experiments.audit`: missing snapshots/artifacts, unlinked runs, duplicate configs)
  ├─ Knowledge Audit (`ResearchLedger.audit_integrity`: reproposed refuted H, contradictory claims, caveats, stale actions)
  └─ Structured Candidates (`CON-NNN` in `candidates.json`, strictly tagged `provenance = "static_analysis"`)
  ↓
Phase 4: Verified Consolidation (`consolidation.lua`, `/ledger consolidate`)
  1. Candidate Selection (`list` / `show CON-NNN`)
  2. Behavior Specification (`strategy = refactor | rebuild | archive`, locked tolerances)
  3. Baseline & Test Freeze (`--freeze CON-NNN`: SHA-256 of frozen test files + baseline commands + baseline metrics)
  4. Consolidation Execution (plan-first task respecting permissions)
  5. Independent Verification (`--verify CON-NNN`: SHA-256 tamper guard + deterministic commands + quantitative delta)
  6. Acceptance Gate (`--accept CON-NNN`: refuses unverified or tampered candidates; `--reject CON-NNN [reason]`)
  7. Ledger Update (records decision & verified deltas)
  ↓
Phase 5: Research Ledger Knowledge Normalization & Digest Slimming
  ├─ `ResearchLedger.normalize_knowledge` (`/research normalize`): links duplicate `CLM-*` -> canonical (`superseded`)
  │  while preserving ALL original `CLM-*`/`EV-*` IDs, refutations, and merged Caveats
  └─ Query-relevant `ResearchLedger.digest()`: excludes `superseded` duplicates from default prompt digest
  ↓
Phase 6: Quantitative Evaluation (`EVAL_SUITE=consolidation make eval`)
  └─ 5 controlled conditions (Baseline, LeanCoding, Consolidated, LedgerOptimized, Full) x 10 metrics + Break-Even
```

## Safety & Design Invariants

- **Automatic consolidation is OFF by default**: `consolidation.auto = false` and `consolidation.builtin_skills = false`.
- **Audit is strictly read-only**: `/ledger audit --local`, `/ledger audit`, `/ledger audit --deep`, and `/research audit` never edit repository source files.
- **Frozen test, config, expected-output, permission & post-verify code protection**: `Consolidation.freeze_baseline()` hashes frozen test files, config files, expected outputs, locked numerical tolerances (`spec_hash`), and pre-consolidation code fingerprints (`baseline_hash`). Frozen verification commands run through coagent's existing `Shell.run_command.prepare`, `Permissions:decide` (`readonly` / `deny` / `ask` enforcement), and `Sandbox.wrap` (never raw `vim.system()`). `Consolidation.verify_independent()` requires >= 1 executed frozen command (code reduction can NEVER offset missing or failing tests) and records `post_code_fingerprint` / `post_repo_fingerprint`. `Consolidation.accept_candidate()` re-verifies all frozen hashes and live workspace code fingerprints and invalidates acceptance (`status = 'stale_verification'`) if anything changed after `--verify`.
- **No silent loss of experiments or research history**: Compaction and `/exp archive` move non-running older runs atomically (`.tmp` + rename) to `experiments-archive.jsonl` (running experiments always stay Active; IDs are deduplicated and monotonic; Research Ledger links to archived `EXP-#N` remain valid). Knowledge Normalization classifies claim pairs into 5 categories (`identical`, `similar`, `different_conditions`, `subset`, `contradictory`) and links **only exact normalized `identical` matches** (never bag-of-words Jaccard alone, preserving word order/causal direction) as `superseded`, merging **all** evidence/citation references (`EV-*`, `EXP-#*`, `PW-*`) while keeping every original ID, caveat, subset, and refutation intact.
- **Complete Experiment Manifest, snapshot integrity & explicit isolation boundaries**: Reproducibility is never overestimated to `complete` when binary diffs, secret redactions (`source.redacted`), mid-run code edits, omitted untracked files, external path dependencies, missing lockfiles, or zero comparable numeric metrics exist. Saved `changes.patch` and untracked/non-git files store SHA-256 hashes verified before restoration (refusing tampered/corrupted snapshots). Reproduction explicitly distinguishes workspace separation (`git_worktree` / `temp_copy`) from OS-level write sandboxing (`sandbox-exec` / `bwrap` via `Sandbox.wrap`) and warns when OS sandboxing is unavailable.
- **Stable monotonic `CON-NNN` candidates & function-level similarity**: `candidates.json` persists `next_id_num` so retired IDs are never reassigned; code edits change `target_fingerprint` and demote `verified`/`planned` candidates to `stale`; vanished candidates become `obsolete`. `CodeAnalysis.find_similar_functions()` detects both same-name and differently-named structurally equivalent functions across files.
- **Safe unused-code labeling**: `isolated` scripts and `thin_wrappers` are explicitly labeled `candidate_only` because static analysis cannot prove unused/dead status when dynamic imports or historical experiment commands exist.
- **Honest token & reproducibility reporting**: Static code token counts are explicitly tagged `exact_tokenizer = false` (heuristic `bytes/4`); Experiment reproducibility uses 4 honest states (`complete`, `unverified`, `partial`, `unavailable`) and separates `code_reproduced` from `result_reproduced`.
- **Non-destructive snapshots**: Capturing dirty diffs and safe untracked files never mutates git branch/index/working tree, and excludes `.env`/keys/secrets/binaries/model weights.

## Commands

| Command | Description | LLM Calls |
|---|---|---:|
| `/exp manifest <id>` | View Experiment Manifest v1 & reproducibility breakdown | 0 |
| `/exp reproduce <id> [--confirm]` | Inspect plan or run approval-gated isolated worktree reproduction | 0 |
| `/exp archive [keep_n]` | Losslessly archive older runs while preserving IDs & search | 0 |
| `/ledger audit --local [path]` | 4-pillar static Code + Experiment + Knowledge audit & `CON-NNN` generation (with incremental cache) | 0 |
| `/ledger audit --deep [path]` | Read-only semantic audit prioritizing top high-impact `CON-NNN` candidates | 1 |
| `/ledger consolidate list` | List structured `CON-NNN` candidates from `candidates.json` | 0 |
| `/ledger consolidate show <CON-NNN>` | Inspect candidate details, risks, preservation rules & affected experiments | 0 |
| `/ledger consolidate --freeze <CON-NNN> [--tests f1,f2] [--cmd <cmd>]` | Freeze baseline SHA-256 hashes, metrics, and passing verification commands | 0 |
| `/ledger consolidate <CON-NNN> [--strategy refactor\|rebuild\|archive]` | Launch plan-first Verified Consolidation task | task |
| `/ledger consolidate --verify <CON-NNN>` | Run independent tamper check, frozen commands & quantitative delta verification | 0 |
| `/ledger consolidate --accept <CON-NNN>` | Accept verified candidate and record in Ledger | 0 |
| `/ledger consolidate --reject <CON-NNN> [reason]` | Reject candidate with reason | 0 |
| `/research audit [--normalize]` | Combined 0-LLM Knowledge + Experiment + Reproducibility audit | 0 |
| `/research normalize [--dry-run]` | Non-destructively link duplicate claims to canonical entries | 0 |

## Configuration

```lua
opts = {
  consolidation = {
    auto = false,              -- MUST stay false by default; consolidation is explicit
    builtin_skills = false,    -- opt-in: expose skills/consolidation/verified-consolidation/SKILL.md
    default_strategy = 'refactor', -- 'refactor' | 'rebuild' | 'archive'
  },
}
```

## Real Self-Audit Results on `coagent.nvim`

Running the extended read-only `/ledger audit --local` (0 LLM requests) directly on `coagent.nvim` itself produced:

- **Scope**: 210 analyzed source files, 120,653 lines, 4,749,439 bytes (~1,187,360 est. code tokens, `exact_tokenizer = false`)
- **Structure**: 113 shared hubs, 10 standalone scripts (4 isolated), 1,084 local dependency edges
- **Duplication signals**: 0 high-similarity script clusters, 170 cross-file duplicate symbols, **13 structured `CON-NNN` candidates** (`CON-001`: `scripts/minimal_init.lua` thin wrapper `candidate_only`, plus 12 high-recurrence non-generic `duplicate_symbol_candidate` entries requiring semantic review via `/ledger audit --deep`, led by `ensure_dir` in 7 modules, `prune` in 6, `review` in 6, `active` in 5, `append`/`cancel_fn`/`extract`/`format_markdown`/`human`/`model_for`/`models`/`settle` in 4)
- **Top dependency hubs**: `lua/coagent/core/util.lua` (in=84, 574L), `lua/coagent/backend/mock.lua` (in=75, 214L), `lua/coagent/agent/init.lua` (in=54, 126L), `lua/coagent/config.lua` (in=49, 1,379L), `lua/coagent/init.lua` (in=48, 5,070L), `lua/coagent/tools/workspace.lua` (in=38, 236L)
- **Function-level similarity audit (`CodeAnalysis.find_similar_functions`, 494 ms, 0 LLM)**: Discovered 15 duplicate/similar function groups (including 8 differently-named groups) across 210 files.
- **Real Verified Consolidation on `coagent.nvim` (3 low-risk candidates executed via `freeze_baseline -> refactor -> verify_independent -> accept_candidate` in an isolated throwaway verification ledger `/tmp/coagent-self-consolidation`, separate from any persistent repo `candidates.json` so persistent `CON-NNN` IDs are never reassigned)**:
  1. `CON-001` (isolated validation ID; `ask_timed`: `prompt_director.lua`, `review_gate.lua`, `supervisor.lua` → `coagent.core.async.ask_timed`): -96 lines across targets (eliminating duplicate `ask_timed`/`settle`/`cancel_fn`), 0 new dependency edges, 3 frozen suites passed.
  2. `CON-002` (isolated validation ID; `changes_diff`: `final_check.lua`, `supervisor.lua` → `coagent.agent.review_brief.changes_diff`): 100% equivalent helper consolidated, 0 new dependency edges, 2 frozen suites passed.
  3. `CON-003` (isolated validation ID; `ensure_dir`: `experiments.lua`, `ledger.lua`, `session.lua` → `coagent.core.util.ensure_private_dir`): consolidated ONLY the 3 identical `0700` `mkdir+fs_chmod` variants while intentionally preserving `delegate.lua` (no `fs_chmod`), `routing_ledger.lua` (`pcall` + boolean return), `monthly.lua` (no `util` dep), and `proclog.lua` (different signature); 0 new dependency edges, 3 frozen suites passed.
  - **Net measured repo delta**: **-96 lines**, **-2,077 bytes**, **-519 est. code tokens** (`exact_tokenizer = false`), **-2 duplicate symbols** (170 → 168), **±0 dependency edges** (1,086 → 1,086); freeze 17.9s + verify/accept 18.1s.
  - **Cost accounting separation**: coagent's deterministic audit/freeze/verify/accept pipeline consumed **0 coagent LLM credits**; semantic inspection and code editing were performed by the driving agent outside coagent's internal credit meter (separate agent inference cost).

## Quantitative Evaluation (`EVAL_SUITE=consolidation make eval`)

Deterministic Mock control-mechanism verification (`evaluation_kind = "mock_control_mechanism_verification"`, `live_executed = false`, pricing reference `gpt-6-luna`; **NOT** a live LLM benchmark). `Total Cr (3 tasks)` is the sum across all 3 evaluated tasks, `Avg Cr/task = Total Cr / 3`, and `Break-Even (tasks) = ceil(Upfront Cr / (Baseline Avg Cr/task - Condition Avg Cr/task))`:

| Condition | Code Tok (est) | Files | Dup Count | Dep Edges | Ctx Tok | Ctx Δ% | Total Cr (3 tasks) | Avg Cr/task | Upfront Cr | Break-Even (tasks) | Success | Behavior Preserved |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Baseline | 789 | 5 | 4 | 0 | 3,108 | 0.0% | 0.08808 | 0.02936 | 0.00000 | n/a | 3/3 | yes |
| LeanCoding | 789 | 5 | 4 | 0 | 2,397 | -22.9% | 0.08697 | 0.02899 | 0.00000 | 0 | 3/3 | yes |
| Consolidated | 381 | 6 | 0 | 4 | 1,741 | -44.0% | 0.07441 | 0.02480 | 0.12500 | 28 | 3/3 | yes |
| LedgerOptimized | 789 | 5 | 4 | 0 | 2,901 | -6.7% | 0.08601 | 0.02867 | 0.00000 | 0 | 3/3 | yes |
| Full | 381 | 6 | 0 | 4 | 1,418 | -54.4% | 0.07718 | 0.02573 | 0.12500 | 35 | 3/3 | yes |

## Known Limitations & Unverified Items

- **Live LLM benchmark not executed**: All automated evaluations run in deterministic Mock mode (`live_executed = false`). Real-world multi-turn LLM consolidation quality and live monetary savings should be measured with opt-in `EVAL_MODE=live EVAL_SUITE=consolidation make eval` on a real target repository.
- **Heuristic token estimation**: Static code token metrics use `bytes/4` (`exact_tokenizer = false`) rather than a model-specific BPE tokenizer.
- **Statistical / stochastic ML reproducibility**: `Log:reproduce` checks exact numeric metric tolerances (`metric_tol`, default `1e-3`) and distinguishes `code_reproduced` vs `result_reproduced`, but GPU nondeterminism or multi-seed statistical significance testing still requires domain-specific test scripts in `frozen_tests`.
- **Remote experiments**: Experiments run on remote hosts (`host` set) cannot be locally snapshotted or reproduced locally and are honestly marked `partial` / `unavailable`.
