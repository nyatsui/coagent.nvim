---
name: research-reporting
description: Draft clear, auditable technical reports or paper sections grounded strictly in verified Research Ledger evidence, linked experiments, and honest limitations.
---

# Research Reporting Methodology

Produce concise, reproducible technical reports or paper drafts where every quantitative statement and citation traces back to verified evidence.

## Report Structure
1. **Research Question & Motivation**: Concise statement of `RQ-*`, context, and verified prior-work gap (`PW-*`).
2. **Hypotheses & Method**: Primary and competing hypotheses (`H-*`), methodology/formulation, and design rationale (`D-*`).
3. **Experimental Setup**: Datasets, splits, baselines, controlled variables, metrics, compute budget, and reproducibility details (commits, configs, seeds).
4. **Results & Analysis**:
   - Tables/summaries referencing exact `EXP-#*` and `EV-*` IDs.
   - Variance/uncertainty and slice behavior where available.
   - Explicit reporting of negative or inconclusive results.
5. **Claim–Evidence Traceability**: Map each headline claim (`CLM-*`) to its supporting/qualifying evidence and verification status.
6. **Limitations, Threats to Validity & Next Steps**: Honest constraints (`LIM-*`), open questions (`OQ-*`), and prioritized next actions (`NA-*`).

## Guardrails
- Never invent numbers, error bars, or citations.
- Explicitly flag any claim whose backing evidence is `unverified` or `partial`.
- When a method or model is difficult to understand from prose or tables alone,
  suggest a visual explanation. If requested or within the report's authorized
  scope, use research-figure-generation if available: keep the Python source,
  rendered figure, caption and evidence links together. Do not imply schematic
  data are measurements or bypass execution-mode permissions.
