# feas-05 — Phase 4A results: shared-memory coordination (heapnd_coord)

Date: 2026-12-01. Research build: PG 19.0 + heapnd-allocator.patch +
heapnd-stamp.patch + heapnd-classify.patch + heapnd-coord.patch (stacked;
byte-exact reconstruction of /proj/pgsql/pg19-heapnd-src verified).
Install: /proj/pgsql/install/19.0-heapnd.

## What was implemented (plan-04 §5.5, §6.1-6.6; review F05/F06/F07)

- `src/backend/access/heap/heapnd_coord.c` + `src/include/access/heapnd_coord.h`:
  fixed, bounded coordination pool allocated at postmaster start via the
  builtin ShmemCallbacks mechanism (subsystemlist.h) - no preload required.
  Pool: dynahash of HeapndRelEntry keyed by RelFileLocator (= relation
  generation identity, F06), each entry holding 2 classes x coord_lanes
  reservation lanes (default 4, hard max 8).
- Protocol: claim (under the directory LWLock, lane -> CLAIMING, budget
  charged) -> RelationAddBlocks outside the lock -> publish (HELD) /
  unclaim on error.  Lane release at batch exhaustion or when the owner's
  backend-local state slot is recycled (no lane leak through cache
  eviction).  Claim->publish->release->re-claim verified live in the
  postmaster trace.
- Owner cleanup (F05): on_shmem_exit callback releases all lanes owned by
  the exiting backend's PGPROC slot (MyProcNumber, never OS PID; slot reuse
  is safe because cleanup runs before reuse).  ERROR and subtransaction
  abort deliberately do NOT release - reservations are backend-local
  placement state, not transaction-owned changes; verified by T4.  SIGKILL
  leak is bounded by lane count and stays correct via the FSM (batch pages
  are recorded there at reservation time).
- Identities (F06): relation generation = RelFileLocator (TRUNCATE/rewrite
  creates a new relfilenode, so stale entries cannot match a live Relation;
  worst case is advisory contamination).  Reservation serial = 64-bit
  sequence, never reused.  Entry epoch guards freelist reuse (ABA).
  Eviction is only eligible for entries with all lanes FREE - ranges with
  outstanding reservations are never invalidated.
- Budget (§6.6): instance-wide heapnd.max_reserved_pages (default 8192 =
  64 MiB of reserved pages), charged at claim, refunded at
  release/unclaim/exit; exhaustion -> observable budget_miss trace +
  bounded fallback.
- Exhaustion behavior: relation-entry pool full -> evict one inactive
  entry, else rel_miss; no free lane -> lane_miss; budget full ->
  budget_miss.  All are observable counters + trace lines; all degrade to
  the pre-4A backend-local ephemeral batch (bounded fallback), never to
  allocation failure.
- Kill switch: heapnd.coord=off (PGC_POSTMASTER) disables the whole pool;
  heapnd.enabled/stamp_mode steering then works with backend-local state
  exactly as Phases 1-3 (T8).

## Concurrency contract (plan-04 §6.2, F07)

The directory LWLock is held only for short in-memory operations - never
while extending the relation or waiting for a heap buffer, never during
candidate use, and no directory memory is allocated inside a PostgreSQL
critical section.  Publication tokens are pg_atomic_uint64 per lane and
bump on every state transition.  A lane is exclusive to its owner for the
reservation's lifetime, so the owner's cached reservation needs no
per-insert lock traffic (hot path is unchanged); the publication protocol
serves non-owner readers (Phase 5 candidates) and the test suite
(heapnd_coord_validate).

## GUCs added

heapnd.coord (bool, PGC_POSTMASTER, default true), heapnd.coord_lanes
(int 1..8, PGC_POSTMASTER, default 4), heapnd.coord_max_relations
(int 8..4096, PGC_POSTMASTER, default 256), heapnd.max_reserved_pages
(int, PGC_SIGHUP, default 8192), heapnd.coord_trace (bool, USERSET,
default false - structured LOG lines, the observability interface for this
phase).

## Test results

### test/core/coord-test.sh — 12/12 PASS

- T1 lifecycle: claim/publish/release traces present and ordered.
- T2 concurrency: 6 backends, 4 lanes - exactly 4 distinct lane indexes
  used, all published ranges pairwise disjoint, 2 lane_miss observable,
  data integrity (200000 rows).
- T3 exit cleanup: on_shmem_exit releases the owner's lane.
- T4 ERROR survival: same reservation reused after a statement error.
- T5 budget exhaustion (max_reserved_pages=64): budget_miss observable,
  fallback completes all inserts.
- T6 entry exhaustion (pool=8, 10 concurrent owners): rel_miss observable,
  fallback completes all inserts.
- T7 TRUNCATE + reextend: fresh locator generation, stale candidates
  rejected, no past-EOF reads.
- T8 kill switch: coord=off -> zero reservations, steering intact.

### Regression — all green

test/core/stamp-test.sh 37/37; PG19 make check 243/243 (default config) and
243/243 (observation mode).

## Notes / side effects observed

- Steering with heapnd.enabled applies to every relation whose first
  attribute is int8, including system catalogs that match - advisory by
  design and safe through the normal heap acceptance test, but Phase 4B
  should consider restricting coordination to user tables for clarity.
- Build gotcha: PostgreSQL's Makefile does not track header dependencies,
  so ipci.o (which includes subsystemlist.h via subsystems.h) is NOT
  rebuilt automatically after editing subsystemlist.h - touch the .c file
  or rebuild manually (lesson recorded for the patch workflow).
- Phase 4A gate (plan-04: "safe concurrency and metadata loss"): PASS -
  lane exclusivity under overflow, bounded budget, observable misses,
  cleanup on all callback-supported exit paths.

## Phase 4B entry point

The coordination layer is inert unless steering is on, and per-class
fillfactor is still driven by GUCs rather than relation policy.  Phase 4B:
production class-aware allocation - per-class fillfactor policy (hot ~65
default per Phase 3 findings), bounded fallback semantics inside the
allocator, COPY/bulk conformance, and the observability SQL interface.
