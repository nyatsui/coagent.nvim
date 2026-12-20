---
name: research-critical-review
description: Perform scientific critical review / simulated peer review checking experimental validity, leakage, baseline fairness, statistical rigor, reproducibility, citations, and overclaiming.
---

# Scientific Critical Review

Pressure-test code, experiment plans, result analyses, and research claims like a rigorous, constructive peer reviewer.

## Scientific Validity Checklist
1. **Hypothesis–Experiment Alignment**: Does the experiment actually test the stated hypothesis and distinguish it from competing explanations?
2. **Baseline & Protocol Fairness**: Are baselines properly tuned, comparable in budget/capacity, and evaluated on identical splits and metrics?
3. **Data Leakage & Test Overfitting**: Any leakage across splits, target leakage, normalization on full data, or repeated tuning/early-stopping on the test set?
4. **Statistical Validity**: Are differences meaningful beyond seed/sampling noise (variance, CIs, effect size, slice consistency)?
5. **Reproducibility**: Are seeds, configs, commit/diff state, data splits, and environment recorded so another run can reproduce the claim?
6. **Causation vs Correlation**: Are causal claims backed by controlled interventions/ablations rather than observational correlation?
7. **Alternative Hypotheses**: Are plausible alternative explanations tested or honestly acknowledged?
8. **Claim–Evidence Consistency**: Does every claim trace directly to verified `EXP-*` / `EV-*` / `PW-*` records without exaggeration?
9. **Negative Results**: Are negative, null, or mixed outcomes reported honestly rather than hidden?
10. **Citation & Source Accuracy**: Are all literature citations verified against actual sources rather than guessed from memory?
11. **Novelty Overclaiming**: Are novelty claims bounded accurately against closest prior work?

Report each concrete issue with **location/artifact**, **severity** (`major` | `minor`), **evidence**, and **actionable fix**.
