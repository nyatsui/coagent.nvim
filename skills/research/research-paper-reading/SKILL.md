---
name: research-paper-reading
description: Dissect a research paper's core problem, formulation, equations, experimental protocol, baselines, limitations, and verifiable claims with source locators.
---

# Paper Reading Methodology

Extract precise, auditable technical knowledge from a paper rather than a shallow high-level summary.

## Extraction Checklist
1. **Metadata & Checked Scope**: Title, authors/year/identifier, and exact sections/pages/tables actually inspected.
2. **Problem & Core Hypothesis**: Exact problem statement, assumptions, and what mechanism is claimed to cause the improvement.
3. **Formulation & Equations**: Key variables, objective functions, constraints, and algorithmic steps (with exact section/equation locators).
4. **Experimental Protocol**: Datasets/benchmarks, splits, baselines, metrics, compute/runtime budget, seeds/variance reporting, and tuning conditions.
5. **Claims vs Evidence**: Map each major claim to its exact table/figure locator and note whether the evidence actually supports the claim (watch for unfair baselines, missing ablations, or narrow benchmarks).
6. **Limitations & Transferability**: Explicit author-stated limitations plus unstated assumptions or failure conditions.

## Ledger Output
Record a `PW-*` entry in the Research Ledger containing citation, locator, checked scope, key findings, and verification status (`verified` only for inspected sections/tables).
