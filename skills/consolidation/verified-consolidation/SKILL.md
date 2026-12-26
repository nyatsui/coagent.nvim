---
name: verified-consolidation
description: Lean coding & nanolize-inspired Verified Consolidation workflow (Candidate Selection -> Behavior Spec -> Baseline & Test Freeze -> Refactor/Rebuild/Archive -> Independent Verification -> Acceptance -> Ledger Update).
---

# Verified Consolidation & Lean Coding

Use this skill when consolidating duplicated code, trimming unnecessary abstractions, or cleaning up accumulated experiment scripts without regressing behavior or losing reproducibility.

## 1. Lean Coding Principles
- Prefer existing capabilities over new implementations.
- Implement the smallest complete solution.
- Consolidate genuinely equivalent duplicated logic.
- Keep intentionally different research methods separate.
- Avoid speculative abstractions and unnecessary compatibility layers.
- Preserve explicit behavior and reproducibility.
- Stop after the required implementation is verified.

## 2. Verified Consolidation 7-Stage Protocol
1. **Candidate Selection**: Select structured `CON-NNN` candidates from `/ledger audit` (`refactor` first; `rebuild` only when existing structure is fundamentally over-complex; `archive` for rejected methods that must remain reproducible).
2. **Behavior Specification**: Explicitly define inputs, outputs, public APIs, CLI flags, side effects, and numerical tolerances before touching code.
3. **Baseline & Test Freeze**: Run tests/benchmarks on the unmodified baseline first, freeze test files & expected outputs/metrics (SHA-256 verified). Never relax frozen assertions or tolerances silently.
4. **Consolidation**: Merge duplicated logic or simplify structure without altering frozen tests.
5. **Independent Verification**: Verify frozen tests were untouched, run them objectively, and for research code check preprocessing parity, forward outputs, loss/gradients, metrics, latency, memory, and fixed-seed short training.
6. **Acceptance**: Accept ONLY when every required check passes AND measurable simplification/reduction is verified; otherwise reject or roll back.
7. **Ledger Update**: Record before/after mapping, metrics, and verification results in `candidates.json`, `audit.md`, `capabilities.md`, and `decisions.md`.
