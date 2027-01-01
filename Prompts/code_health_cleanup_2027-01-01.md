# Code-Health Cleanup — 2027-01-01

**Status:** Implemented prompt archive
**Date:** 2027-01-01

## Request

Look at `CODE_HEALTH.md` and fix all outstanding issues there (debt and bug).

## Scope

Resolve every open `[Bug]` and `[Debt]` entry recorded in `docs/CODE_HEALTH.md` as of 2027-01-01 (excluding the explicitly marked `DO NOT IMPLEMENT` proposals):

- 2026-12-27 first-assignment field-drop bug and `MethodReceiverKind` debt
- 2026-12-30 object-init double-assignment leak and local nominal persistent metadata debt
- 2027-01-01 typespec default metadata / synchronized wrapper debt and first-class method-reflection debt
- 2027-01-01 Tier 1 stale diagnostic span bug, generic template reflection stub debt, and invocation method-call debt
- 2027-01-01 Tier 2 eager generic-default effect validation bug, canonical key memoization debt, and stale validation span bug

## Outcome

All entries were resolved; see `Reports/code_health_cleanup_2027-01-01.md`.
