---
name: research-experiment-planning
description: Design falsifiable, reproducible, non-duplicate experiments specifying hypotheses, competing hypotheses, controls, variables, ablations, confounders, budgets, and stop criteria.
---

# Experiment Planning Methodology

Design experiments to **discriminate between competing hypotheses**, not merely to chase metric improvements through ad-hoc tuning.

## Mandatory Pre-Check (Avoid Duplicate Work)
1. Check existing experiments (`experiments` tool) and the Research Ledger (`research.md` / `methods.md` / `findings.md`) first.
2. Never plan a duplicate run that repeats an existing valid experiment unless explicitly verifying reproducibility or fixing a documented bug/confounder.

## Experiment Plan Specification (`EP-*`)
1. **Purpose & Linked IDs**: Target `RQ-*`, primary `H-*`, and competing hypothesis to distinguish.
2. **Baselines & Controls**: Fair baseline(s) and negative/sanity control under identical data, budget, and evaluation protocol.
3. **Variables**:
   - Independent variables (what is deliberately varied)
   - Dependent variables (primary & secondary evaluation metrics)
   - Controlled variables (held strictly fixed across arms)
4. **Dataset & Split Conditions**: Exact dataset, train/val/test split boundaries, and leakage safeguards.
5. **Ablations & Confounders**: Minimal ablations isolating the proposed mechanism; explicit list of potential confounders (compute budget, tuning effort, parameter count, seed variance, preprocessing differences).
6. **Reproducibility**: Seeds, deterministic flags, code commit/diff tracking, config snapshot, and environment notes.
7. **Compute & Time Budget**: Expected runtime, hardware cost, and early-stop / abort criteria.
8. **Decision & Falsification Criteria**: Exact quantitative/qualitative outcome that supports the hypothesis AND exact outcome that **refutes** it.

Record the plan as `EP-*` in the Research Ledger before execution.
