---
name: research-hypothesis-evaluation
description: Evaluate hypotheses against accumulated evidence, competing explanations, and falsification criteria to update hypothesis status honestly.
---

# Hypothesis Evaluation

Assess whether accumulated evidence supports, refutes, or leaves a hypothesis inconclusive.

## Evaluation Protocol
1. **Gather Linked Evidence**: Inspect all linked Experiment Plans (`EP-*`), Experiment Runs (`EXP-*`), Evidence (`EV-*`), and Prior Work (`PW-*`) — including negative and failed runs.
2. **Test Against Falsification Criteria**: Check whether pre-stated falsification or success conditions were met.
3. **Check Competing Explanations**: Ask whether confounders, implementation bugs, hyperparameter budgets, data leakage, or variance could explain the result equally well.
4. **Assign Honest Status**:
   - `supported`: Consistent verified evidence across fair comparisons; competing explanations ruled out or bounded.
   - `refuted`: Pre-stated falsification condition triggered or controlled comparison contradicts the mechanism.
   - `inconclusive`: Insufficient statistical power, confounding factors, or mixed evidence; specify the minimal discriminating experiment needed next.
5. **Update Ledger**: Update `H-*` status and link supporting/refuting `EV-*` and `CLM-*` records.
