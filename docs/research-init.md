# Research Init (`/research init` & `/research refresh`) Design for `coagent.nvim`

## 1. Purpose

`/research init` provides a structured, low-cost, safe entry point to onboard **existing research repositories** (as well as bootstrap **new/empty research repositories**) into `coagent.nvim`'s Research Mode (`research.md` Evidence Ledger).

The goal is **not** to build a new research management system, memory store, or document engine, but to reuse `coagent.nvim`'s existing Project Ledger, Research Ledger, Repository Intelligence, Experiment Log, Documents (MarkItDown), and Routing/Budget primitives so users do not have to re-explain past research or manually re-enter historical results.

---

## 2. Existing Architecture Survey & Reuse Map

| Existing Module | Reused Directly | Extension / Hook Needed |
|---|---|---|
| `lua/coagent/agent/ledger.lua` | `list_files()`, `read()`, `ensure()`, `ensure_file('research')`, `update_sections()` (atomic write + `.history/` snapshot + `/ledger undo` + `.meta.json` user-edit protection), `_meta()` / `_save_meta()`, `_ask()` | None (store incremental source fingerprints under `meta.research_init`) |
| `lua/coagent/agent/research_ledger.lua` | `parse()`, `read()`, `upsert()`, `audit_integrity()`, `extract_refs()`, `status_report()`, `digest()` | Extend `EVIDENCE_TRUST` metadata & provenance/conflict fields cleanly (100% backward compatible) |
| `lua/coagent/agent/repo_intel.lua` | `tokenize()`, `search()`, exclude directory conventions | Reused for keyword/dedup matching & exclusions |
| `lua/coagent/agent/experiments.lua` | `list()`, recorded `EXP-#*` runs, metrics, commit SHAs | Direct deterministic import as `observed_by_coagent` (never fabricates missing runs) |
| `lua/coagent/agent/documents.lua` | `enabled()`, `format()`, `load()`, `read()` (MarkItDown PDF/DOCX/PPTX/XLSX with SHA-256 disk cache) | Optional bounded PDF/report ingestion when `documents.enabled = true` |
| `lua/coagent/agent/judge.lua` | `data_block()` nonce-delimited untrusted data framing | Defends optional LLM structuring pass against prompt injection inside repo docs |
| `lua/coagent/agent/model_router.lua` | `select()` (when routing mode is `adaptive`) | Respects user/routed model selection without triggering counterfactual branching |
| `lua/coagent/init.lua` & `ui/slash.lua` | `/research` command family, `:CoagentResearch` | Add `init` (`--dry-run`, `--local`, `--apply`, `--path`, `status`, `apply`, `discard`) and `refresh` subcommands |

---

## 3. Comparison of Initialization Approaches

| Dimension | Option A: LLM-Led Agentic Exploration | Option B: Deterministic-Only Extraction | **Option C (Selected): Hybrid (Deterministic-First + Optional 1-Request LLM + Approval Gate)** |
|---|---|---|---|
| Accuracy & groundedness | Moderate (risk of hallucinating runs or misreading tables) | High on structured files; blind to prose hypotheses/claims | **High**: structured files extracted deterministically; prose synthesized only with file+line provenance |
| Research understanding | High (understands prose & intent) | Low (misses RQs, competing hypotheses, negative conclusions in prose) | **High**: captures both exact metrics and prose RQs/hypotheses/limitations |
| Execution cost | High (many multi-turn tool calls; expensive on large repos) | Zero LLM cost | **Low & bounded**: 0 LLM calls on empty repos, `--local`, or unchanged `/research refresh`; at most **1** headless tool-less request when prose synthesis is needed |
| Reproducibility & incremental refresh | Poor (non-deterministic multi-turn loops) | Excellent | **Strong**: SHA-256 source cache skips unchanged files cleanly (0 LLM calls when nothing changed) |
| Prompt injection & safety | Exposed to multi-step tool hijacking | Immune | **Hardened**: read-only, zero tools in LLM pass, `Judge.data_block` nonce framing, explicit user approval before writing |

**Selected Approach**: **Option C (Hybrid)** with explicit `--local` (deterministic-only, 0 LLM calls) and `--dry-run` (preview-only, 0 writes) modes.

---

## 4. Prioritized Source Discovery & Exclusions

Sources are discovered via `Workspace` / `Ledger:list_files()` (respecting `.gitignore`, `ledger.exclude_dirs`, `auto.protected_globs`, and optional `--path <subdir>`), prioritized into tiers and capped by `max_files`, `max_total_bytes`, `max_file_bytes`, and `max_pdf_files`:

1. **Tier 1 — Existing Coagent Records (0 file I/O cost)**:
   - Existing `Ledger` (`overview.md`, `goals.md`, `status.md`, `methods.md`, `findings.md`, `decisions.md`, `capabilities.md`)
   - Existing `experiments.jsonl` (`EXP-#*` observed by coagent)
2. **Tier 2 — Project & Research Docs**:
   - `README*`, `AGENTS.md`, `AGENTS.override.md`, Markdown research notes/reports (`docs/**/*.md`, `notes/**/*.md`, `reports/**/*.md`, `experiments/**/*.md`, `*.md`)
3. **Tier 3 — Structured Evaluation Results & Logs**:
   - `.csv`, `.json`, `.jsonl` result/metric summaries (excluding lockfiles & huge datasets)
   - Experiment `.log` / `.txt` metric logs (tail/metric lines extracted deterministically)
4. **Tier 4 — Experiment Configs & Scripts**:
   - `.yaml`, `.yml`, `.toml` experiment/training/evaluation configs
   - Experiment entry scripts (detected via naming/entrypoint cues, summarized concisely)
5. **Tier 5 — Optional Documents (PDF/DOCX) & Git History**:
   - PDF/DOCX reports only when `documents.enabled = true`, capped by `max_pdf_files` and read via existing `Documents.load` + `Documents.read`
   - Recent `git log --oneline -n 20` (read-only metadata for commit provenance & milestone context)

**Strictly Excluded**: binary blobs, model weights (`.pt`, `.pth`, `.ckpt`, `.safetensors`, `.onnx`, `.bin`, `.h5`, `.npz`, `.npy`, `.parquet`), archives, images/videos/audio, datasets, caches, `.git/`, `.coagent/`, `.venv/`, `node_modules/`, lockfiles, credential/secret files (`.env*`, `*.pem`, `*.key`, etc.), and **symlinks resolving outside the repository root** (`uv.fs_realpath` confinement). All extracted text passes through `util.redact`.

**Large Repository Staged Ingestion**:
- Files excluded by `max_files`, `max_total_bytes`, or `max_pdf_files` are tracked explicitly in `unprocessed_sources` (`meta.research_init.unprocessed`), never silently marked ingested, and never misclassified as `deleted` (deletion is always verified on disk via `uv.fs_stat`).
- When unprocessed sources remain, `meta.research_init.complete` is `false` and reports show `partial`. Subsequent `/research refresh` calls prioritize changed and unprocessed files so large repositories can be ingested in bounded batches until `complete = true`.

---

## 5. Provenance, Trust Levels & Historical vs Observed Experiments

Every imported entry carries explicit provenance metadata in `research.md`:
- `Source`: original repo-relative path (or `ledger:<file>` / `experiments.jsonl`)
- `Locator`: line range (`L12-L24`), section heading, CSV/JSON key, or PDF page
- `Trust`: explicit epistemic classification (never blurred!):
  1. `observed_by_coagent` — directly executed/logged by coagent in `experiments.jsonl` (`EXP-#*`)
  2. `historical_log` — parsed directly from existing repo `.log`/`.csv`/`.json`/`.jsonl` result files
  3. `report_claimed` — stated in README / Markdown / PDF report
  4. `code_inferred` — inferred from scripts or YAML/TOML configs
  5. `researcher_interpretation` — human-authored notes (`findings.md`, `decisions.md`, `AGENTS.md`)
  6. `llm_inferred` — synthesized by optional LLM pass (always tagged `Verification: partial` or `unverified`)
  7. `unverified` — mentioned without verifiable source/log
- `Commit`: current or source Git SHA (when in a Git repo)
- `Source updated`: file mtime (`YYYY-MM-DD`)
- `Ingested`: ingestion date (`YYYY-MM-DD`)
- `Verification`: `verified` | `partial` | `unverified` | `refuted`

**Strict No-Fabrication Rule**:
- When no experiment log exists, Research Init **NEVER** creates fake `EXP-#*` entries or fake execution runs in `experiments.jsonl`.
- Historical results parsed from repo files are stored as `EV-*` entries with `Trust: historical_log` or `report_claimed` (explicitly distinguished from `EXP-#*` runs observed by coagent).

**Contradiction Preservation (Condition/Split-Aware)**:
- When two sources report conflicting metric values for the same method/metric key (or conflicting conclusions, e.g., a report claiming improvement while a log shows regression/negative result), Research Init does **not** silently overwrite either value. It preserves both provenance-tagged entries and adds an explicit `OQ-*` / `LIM-*` conflict record referencing both sources.
- Results measured under explicitly different experimental conditions (`split`, `dataset`/`benchmark`, `seed`, `condition`/`setting`/`regime`) are **not** falsely flagged as contradictions.

---

## 6. Incremental Refresh, Caching & User-Edit Protection

- **Fingerprint Cache (`meta.research_init`)**: Stored inside the existing Ledger's `.meta.json`:
  ```json
  {
    "version": 1,
    "last_run": 1766200000,
    "last_commit": "abc1234",
    "sources": {
      "docs/results.md": {
        "sha256": "...",
        "mtime": 1766199000,
        "size": 2410,
        "kind": "markdown",
        "ingested_at": "2026-12-20",
        "entry_ids": ["RQ-001", "EV-001", "CLM-001"]
      }
    }
  }
  ```
- **`/research refresh`**:
  - Computes SHA-256 of discovered files locally and verifies missing paths on disk before marking anything deleted.
  - If no actionable files were added, modified, or deleted and no unprocessed files remain, exits immediately with **0 LLM calls** and **0 writes**.
  - If tracked files were **modified** or **deleted**, traces both direct `EV-*` entries **and downstream dependent `CLM-*`/`H-*`/`EP-*` entries** (`trace_dependents`) and persists them under `meta.research_init.stale_entries`.
  - `ResearchLedger.audit_integrity()` flags stale entries (and claims backed only by stale evidence) as `major` issues, and `ResearchLedger.digest()` tags them `[STALE SOURCE - REVERIFY]` so stale evidence is never blindly relied upon as currently valid.
- **Apply Drift Check, `--dry-run` Reuse & User-Edit Protection**:
  - `--dry-run` caches the proposal in memory (`0` disk writes); running `/research init apply` (or re-running `/research init` while undrifted) reuses the cached proposal with **0 extra LLM calls**.
  - Before applying, `check_plan_drift()` verifies that neither `research.md`, `meta.research_init`, nor any inspected source changed since proposal generation; if drift is detected, `apply()` refuses cleanly without mutating the ledger or ingestion history.
  - Only actually inspected sources whose entries applied cleanly are recorded in `meta.research_init.sources`; unapproved, budget-skipped, or failed sources are never marked ingested.
  - Budget-Aware Counterfactual Model Routing may advise model selection when `routing.mode = 'adaptive'`, but Research Init never triggers counterfactual branching or partial re-execution evaluations.
  - All writes go through `Ledger:update_sections('research', ...)` (after creating a `.history/` snapshot) so any section manually edited by the user is **never overwritten**—conflicting updates go to `meta.pending` for `/ledger review`, and `/ledger undo` restores the prior state.
  - Existing IDs (`RQ-*`, `H-*`, `EP-*`, `EV-*`, `CLM-*`, `LIM-*`, `OQ-*`, `NA-*`) are preserved; normalized duplicates are skipped rather than duplicated.

---

## 7. Workflow & Commands

1. **Workflow**:
   1. Inspect workspace structure & existing Ledger (`research.md`, `overview.md`, `goals.md`, `findings.md`, `experiments.jsonl`)
   2. Select & prioritize sources within budget caps (`--path`, `max_files`, `max_total_bytes`)
   3. Diff against `meta.research_init.sources` (detect added/changed/deleted sources)
   4. Run deterministic extractors (Ledger, experiments, CSV/JSON/JSONL metrics, logs, configs, Markdown, optional PDFs)
   5. Optionally run **at most 1** headless, tool-less LLM structuring pass (skipped for empty repos, `--local`, or no changed prose; untrusted text wrapped in `Judge.data_block`)
   6. Run deduplication, contradiction detection, and no-fabrication validation
   7. Build proposed `research.md` updates & structured report (sources inspected, counts by kind, duplicates skipped, contradictions, stale/deleted sources, unconfirmed gaps, cost/calls)
   8. Present proposal to user (`--dry-run` stops here; interactive default holds pending proposal for `/research init apply` or `/research init discard`; `--apply` applies directly)
   9. On apply: write safely via `Ledger:update_sections`, update `meta.research_init`, run `ResearchLedger.audit_integrity`, and report final status
   10. Never executes code, never edits repo files, and never starts `ResearchLoop`.

2. **Commands** (integrated into existing `/research` & `:CoagentResearch`):
   - `/research init [--dry-run] [--local] [--apply] [--path <dir>]` — scan & build proposal (or apply directly with `--apply`)
   - `/research init status` — show cached sources, stale/deleted sources, and last init metadata (0 LLM calls)
   - `/research init apply` / `/research init discard` — approve or discard the pending init/refresh proposal
   - `/research refresh [--dry-run] [--local] [--apply] [--path <dir>]` — incremental diff update for added/changed/deleted sources (0 LLM calls when unchanged)

---

## 8. Configuration

```lua
opts = {
  research = {
    enabled = false,
    init = {
      use_llm = true,            -- hybrid by default; false = deterministic-only (--local)
      auto_apply = false,        -- false = present proposal & wait for `/research init apply`
      max_files = 60,            -- max repository files scanned per run
      max_total_bytes = 120000,  -- max total bytes read into extraction/LLM context
      max_file_bytes = 16000,    -- per-file read cap
      max_pdf_files = 5,         -- cap on PDF/DOCX files converted via Documents
      max_llm_requests = 1,      -- hard cap on LLM requests per init/refresh run
      include_git_log = true,    -- read recent commit subjects (read-only)
      git_log_limit = 20,
    },
  },
}
```

---

## 9. Known Constraints
- Deterministic metric extraction parses common Markdown tables, CSV/JSON/JSONL key-value pairs, and `key=value` / `key: value` log lines; exotic custom binary or proprietary log formats require either exporting a summary JSON/CSV or enabling the optional 1-request LLM pass.
- PDF ingestion depends on the user's optional `documents.enabled = true` (MarkItDown) configuration; when disabled, PDFs are recorded as uninspected references in the report (`unconfirmed_sources`) rather than silently ignored or faked.
- Re-running `/research init` after manually editing a section of `research.md` places conflicting updates into `/ledger review` (`meta.pending`) rather than overwriting manual edits.
