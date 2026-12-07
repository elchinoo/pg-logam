# feas-07 — Phase 5 results: directory + reusable-range discovery

Date: 2026-12-01. Research build: PG 19.0 + heapnd-{allocator, stamp,
classify, coord, bulk, fdp, dir}.patch (stacked; byte-exact reconstruction
of /proj/pgsql/pg19-heapnd-src verified). Install: /proj/pgsql/install/19.0-heapnd.

## What was implemented (plan-04 sections 6.3-6.5; roadmap item 5)

Gate: "discovery scales and recovery remains safe."

1. **Unified lane lifecycle with candidates**: FREE -> CLAIMING -> HELD
   (active batch) -> INACTIVE (reusable candidate for its class) -> HELD
   (activation) -> ... -> drop (rejection).  The lanes are the fixed
   stable slots of plan-04 F07; no second metadata structure exists, so
   the directory can never leak into an unsafe state (losing it degrades
   to the pre-5A allocator = safe fallback).
2. **Abandoned-batch rediscovery (F05/6.5)**: at backend exit, HELD lanes
   deactivate to INACTIVE instead of being freed - their published ranges
   become candidates for other backends of the same class.  CLAIMING lanes
   are freed (their extended pages stay FSM-visible, no leak).
3. **Candidate activation (bounded)**: at the extension point, the
   allocator first tries up to HEAPND_COORD_MAX_ATTEMPTS=8 activations of
   INACTIVE ranges of the same class.  A candidate's span is validated
   against the current relation size (truncate) and every page must pass
   the normal heap acceptance test - reuse is ordinary validated heap
   insertion into verified free space, never inferred free (6.3).  A
   rejected candidate is DROPPED from the pool, so retries always make
   progress.
4. **Deactivation with coalescing (F06)**: batch exhaustion drops the
   lane (no usable space for its class); cache-slot recycling deactivates
   it to INACTIVE; adjacent INACTIVE ranges of the same class merge into
   union spans - only after release, active reservations are never
   coalesced.  Coalesced spans are the logical-range identities of 6.3
   (relation generation = RelFileLocator, batch reservation = serial,
   logical range = union span).
5. **Eviction semantics (6.4)**: an entry is only evictable when ALL its
   lanes are FREE; INACTIVE history keeps an entry alive (pool exhaustion
   with candidate history -> observable rel_miss + bounded fallback).
   After eviction/restart, class is UNKNOWN - advisory by design.
6. **Optional L1 telemetry**: deferred (decision recorded); the
   fixed-pool lane structure plus trace counters already covers the
   observable surface needed by the qualification suite.

## Test results

### test/core/dir-test.sh — 6/6 PASS

- T1 rediscovery: an abandoned 32-page hot batch is activated by a later
  backend; 150 rows packed inside the candidate span (max block 7).
- T2 coalescing: two adjacent 32-page INACTIVE ranges merge into one
  logical range [0,64) after both owners exit.
- T3 TRUNCATE + reextend: old-generation candidates are unreachable
  (locator mismatch), zero LOST traces, no past-EOF reads.
- T4 kill switch: coord=off -> zero activations, steering intact.
- T5 class purity: hot candidates are never activated for cold rows -
  zero mixed blocks.
- T6 pool exhaustion with candidate history (pool=8): 8 rel_miss events,
  bounded fallback completes all inserts.

### Regression — all green

test/core/stamp-test.sh 37/37; test/core/coord-test.sh 12/12 (T1 updated for
drop semantics); test/core/bulk-test.sh 6/6; test/core/fdp-test.sh 5/5;
PG19 make check 243/243 (default) and 243/243 (observation mode).

## Phase 5 gate verdict: PASS

Discovery scales (bounded attempts, bounded ranges per relation, bounded
pool, observable misses) and recovery remains safe (abandoned batches
rediscovered for their class with zero mixed blocks, truncate rejection,
drop-not-requeue semantics prevent candidate churn loops).

## Phase 6 entry point

Full qualification (gates A-E): differential testing against tuned heap,
structural verification (heapnd_verify_heap), crash injection, PITR,
long-run steady-state with per-transaction commits (the decay experiment
declared out in feas-04), and the documented bounds from plan-04 section
12.  FDP-6 can now consume the directory's class ranges for per-I/O
placement lookup.
