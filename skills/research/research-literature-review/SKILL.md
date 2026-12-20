---
name: research-literature-review
description: Survey prior work systematically, group competing approaches, identify real research gaps, and record verified citations in the Research Ledger.
---

# Literature Review Methodology

Conduct a structured, evidence-grounded survey of prior work without fabricating citations or relying on unverified memory.

## Workflow
1. **Define Scope & Questions**: State the exact research question, problem setting, and inclusion/exclusion criteria.
2. **Search & Verify**: Inspect local files, PDFs/notes, repository references, and verified sources. Mark anything recalled from memory without direct source inspection as `unverified`.
3. **Group by Axis, Not Chronology**: Organize prior methods along meaningful technical axes (assumptions, representations, optimization/inference mechanisms, constraints, failure modes).
4. **Expose True Gaps & Falsification**: For every claimed gap, cite the closest prior works and explicitly state what evidence in those works would disprove the claimed gap.
5. **Record in Research Ledger**: Log verified prior works as `PW-*` entries (citation, source locator, checked scope, verification status: `verified` | `partial` | `unverified`) and open gaps as `OQ-*`.

## Guardrails
- Never invent paper titles, authors, arXiv IDs, equation numbers, or table metrics.
- Clearly separate verified findings from unverified leads that still require source inspection.
