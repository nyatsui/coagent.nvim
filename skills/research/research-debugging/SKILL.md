---
name: research-debugging
description: Diagnose failed, unstable, or unexpectedly poor experiments systematically by isolating data, code, optimization, and evaluation root causes before tuning hyperparameters.
---

# Research Debugging Methodology

Avoid blind hyperparameter sweeping when an experiment fails or underperforms. Isolate the root cause systematically.

## Diagnostic Triage Order
1. **Reproduce & Inspect Raw Artifacts**: Check exact command, exit code, config, git diff, logs, and metric trajectories (`experiments` tool / log files).
2. **Data & Input Integrity**: Verify shapes, units, alignment, labels, missing/NaN/Inf values, normalization statistics, and train/val/test split leakage.
3. **Minimal Sanity Checks**:
   - Can the method succeed on a tiny synthetic or single-batch sanity case?
   - Does a known baseline reproduce its expected reference result on the same pipeline?
4. **Implementation & Math-Code Parity**: Compare equations/specifications line-by-line against code (signs, scaling factors, masking, indexing, boundary conditions, gradient flow).
5. **Numerical & Optimization Stability**: Check divergence timing, gradient/update norms, learning-rate/step-size regimes, precision/overflow, and resource limits (memory/timeout).
6. **Evaluation Pipeline Bug**: Verify metric definitions, direction (higher vs lower is better), aggregation, and post-processing.

## Output
Document the confirmed root cause (with evidence), fix, verification check, and any reusable pitfall in the Research Ledger (`findings.md` / `research.md`).
