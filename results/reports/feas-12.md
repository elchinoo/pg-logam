# Phase 7.4 — L1 region-heat telemetry (feas-12)

**Gate: measurement-only telemetry implemented and verified. Status: PASS.**
Tooling: `bench/core/heat-measure.sh` (committed); research-tree patch
`postgres/patches/history/heapnd-heat.patch` (top of stack, chain verified:
pristine + 10 patches == research tree).

## 1. What it is

Per-relation L1 region-heat counters in the coordination shmem: one
saturating uint16 counter per 64-block region, 128 slots per relation entry,
slot = region modulo 128. Lazy decay: each entry carries the last decay
epoch; on touch, heat shifts down by elapsed epochs (epoch = activity-clock
XID / 10000), then saturating-increments. Tracking is enabled by
`heapnd.heat=on`; `heapnd.heat_dump=on` dumps the map to the server log
(assign hook, resets to off for repeatable dumps). Nothing in the allocator,
classifier, or lane management reads these counters — spatial analysis only,
kept deliberately separate from tuple-heat classification (region heat is
not tuple heat; the aliasing critique from the plan reviews stands).

## 2. Verification (heat-measure.sh, all 5 checks pass)

| Check | Result |
|---|---|
| T1 touch increments heat on updated regions | PASS — hotspot updates (ids 1..1000 of 100k) saturated 3 regions (3008/3072/3136) at heat=255 |
| T2 no spurious heat on untouched regions | PASS — only the 3 touched regions + catalog rel=1259 present |
| T3 lazy decay on touch after 50000 XIDs (5 epochs) | PASS — one subsequent update re-decayed its region: heat 255 → 8 (255 >> 5 + 1 for the touch), epoch 0 → 5; the two untouched regions correctly remained 255/0 |
| T4 dump emits structured log lines via `heapnd.heat_dump=on` | PASS |
| T5 heat=off produces no tracking/dump | PASS |

## 3. Engineering notes

- **Lazy decay is only observable on access.** A burn followed immediately
  by a dump shows unchanged heat (255/0) — correct semantics, and the first
  version of the T3 check misread that as a bug. Decay is demonstrated by a
  single subsequent touch.
- **The plpgsql subxact XID burn (wl_burn) cannot demonstrate decay:** under
  single-top-transaction workloads the stamp activity clock's per-topxid
  cache + lazy refresh seesaws, keeping the epoch ≈ 0 (the same artifact
  found in Phase 7.3). The real burn is `SELECT txid_current()` autocommit
  lines — top-level XIDs, no heapnd work, clock advances 1/statement.
- The touch hook is off the hot path unless `heapnd.heat=on`.
- Entry init (regions array) is explicit on fresh entries; freelist reuse is
  safe.

## 4. Where this feeds next

Offline heat analysis (`research/workflow.md` "Offline heat prediction") can
consume these maps to overlay class ranges vs actual update activity per
region — evidence for/against the spatial-aliasing concern without coupling
the counters to any steering decision.
