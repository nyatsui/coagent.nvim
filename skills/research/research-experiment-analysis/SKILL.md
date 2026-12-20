---
name: research-experiment-analysis
description: Analyze experiment outcomes rigorously, separating observed facts, statistical conclusions, inferences, competing explanations, failure cases, and negative results.
---

# Experiment Analysis Methodology

Interpret experimental outputs with strict epistemic discipline. Negative or null results are valuable scientific findings and must be preserved honestly.

## Required Distinctions
Always structure your analysis to separate:
1. **Observed Facts**: Exact numbers, logs, commit/run IDs (`EXP-#*`), seeds, and artifacts directly verified via tools.
2. **Statistically Supported Conclusions**: Variance across seeds/folds, confidence intervals or effect sizes, per-subset / per-slice behavior — never conclude from a single noisy mean alone.
3. **Inferences & Interpretations**: Explanations inferred beyond raw measurements (clearly labeled as inference, not fact).
4. **Unverified Hypotheses**: Ideas suggested by the data that have NOT yet been directly tested.
5. **Alternative Explanations & Confounders**: Other plausible causes for the observed pattern (bugs, leakage, unequal budgets, distribution quirks).
6. **Failure Cases & Limitations**: Concrete error slices, edge cases, and scope boundaries.
7. **Next Discriminating Step**: What single check or follow-up experiment would resolve the main remaining uncertainty (or why investigation should stop).

## Ledger Integration
- Record verified evidence as `EV-*` (including `kind: negative_result` when an idea does not improve over baseline) and linked claims as `CLM-*`.
- Update linked `H-*` status honestly (`supported` | `refuted` | `inconclusive`).
