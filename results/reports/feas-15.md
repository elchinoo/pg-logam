# Phase 10 — Wrap-up: backport assessment + release engineering (feas-15)

**Status: assessment recorded, release entry points verified, tag created.**

## PG17/18 backport assessment

Decision: **do not backport now.** PG 17/18 remain frozen at the 1.4 feature
level and the build `#warning` stays as the honest marker that they are
untested there (as already recorded in DESIGN.md).

What is version-agnostic: the two-bit lineage stamps, allocation classes,
coordination machinery, truncate-epoch guard, adaptive decay, L1 region-heat
telemetry, TTL/expiry classes and the FDP hint layer. Heap internals are
structurally similar in 17/18, so the mechanism could be ported.

What is genuinely PG19-specific in our measured findings:

- Opportunistic prune + visibility-map set during sequential scans
  (heapgetpage, heapam.c:639 in PG19). The "fresh append range written twice
  before vacuum" cycle (F-7.1.1) is a PG19 observation; 17/18 have different
  read-path prune behavior and the maintenance write-cycle map would need
  re-measurement.
- Opportunistic freeze during vacuum prune (PG19's eager-freeze machinery in
  pruneheap.c: the do_freeze heuristics, the "folds freeze into prune write"
  finding, the all-frozen VM semantics). 17/18 vacuum/freeze behavior
  differs, so F-7.1.3 does not transfer without new evidence.
- The 4.069 flushes/page insert-to-all-frozen number is a PG19 measurement;
  17/18 would produce a different lifecycle cost profile.

Cost vs gain: backporting means re-running the maintenance-locality
experiments, re-validating stamp semantics against different freeze/vacuum
behavior, re-running the full differential battery and every benchmark on
17/18, and retiring the warning. That multiplies work for no additional
device-level evidence — and device-level value (Gate E) is not proven yet
even on PG19 (it is hardware-blocked, feas-14). The constraint remains
PG19-only; revisiting after Gate E is the right order.

## Release engineering

- `make verify-postgres` passes: the consolidated patch
  (`postgres/patches/against-19.0.patch`) and the archived series both
  produce `postgres/source`. The consolidated patch was regenerated (3049
  lines, 21 hunks including the root-level .gitignore change) after catching
  that it was stale vs the current tree and that its first regeneration
  dropped the root-level hunk by diffing src/ only — reverse-apply of a
  consolidated patch must cover the full tree, not just src/.
- `make postgres`, `make stock` build into repository-local prefixes.
- `make research-*` battery green: test-core (incl. truncate-guard),
  test-postgres, test-extension, differential, qualify.
- Git tag `heapnd-research-2026-12-07` marks the state at this assessment.
- Manuscript: `research/paper.tex` is user-owned; not modified.

## Outstanding blockers

- FDP-3/5/6/7/8 (device-level work) remain blocked on an FDP-capable NVMe
  device; QEMU emulation validates propagation only, never WAF.
- CI green status could not be verified locally (gh auth invalid, GitHub API
  rate-limited); the local battery is the evidence.
