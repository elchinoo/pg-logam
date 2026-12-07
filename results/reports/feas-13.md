# Phase 8 — Production hardening (feas-13)

**Gate: insert-only truncate-guard cost removed, concurrency and long-run
decay qualified. Status: PASS.**
Patch: `postgres/patches/history/heapnd-harden.patch` (top of stack; chain
verified: pristine + 12 patches == research tree). New test:
`test/core/truncate-guard-test.sh` (added to test-core). Bench:
`bench/core/decay-longrun.sh`, `bench/core/multi-backend.sh`.

## 8.1 — Truncate-aware batch validation replaces the per-insert smgr stat

The feas-08 insert-only caveat: `RelationGetBufferForTupleClass` called
`RelationGetNumberOfBlocks` on every insert while a batch was active, because
plain VACUUM can truncate the unused (FSM-recorded) tail pages of a batch and
the cached batch end would then point past EOF (`mdread` errors). The stat
syscall measured ~3.6% per insert.

**Fix:** smgrtruncate now calls `heapnd_coord_truncate_notify()` (research
tree), which bumps a per-relation truncate epoch in the coordination shmem.
The insert guard reads the epoch (`pg_atomic_uint64`, hash-find under a
shared lock, ~0.2 µs) and re-stats **only when the epoch changed**; with
coordination off it falls back to the legacy per-insert stat (correctness
first). No-op when the relation has no coordination entry.

**Correctness proof (`test/core/truncate-guard-test.sh`, 2/2 PASS):**
relation grown to 64 pages (two 32-page batches with an empty FSM tail),
plain VACUUM truncates it to 43 pages, then 1200 inserts continue without
any mdread/past-EOF error on both the coord=on (epoch) and coord=off
(legacy stat) paths. `test/core/truncate-guard-test.sh` is now a permanent
member of test-core's CORE_CHECKS.

**Performance:** replaces a ~1 µs smgr stat syscall per insert with a
~0.2 µs shared-memory epoch read per insert. perf-test insert TPS ratio
vs stock moved from ~0.94 to 0.95 (meets the ≤5% target); ambient machine
contention makes TPS variance large (±30% across runs), so the mechanism
change (syscall eliminated in the no-truncate common case) is the primary
evidence, not the TPS number.

Engineering notes: `truncate_epoch` is `pg_atomic_uint64` (read without an
exclusive lock); `heapnd_coord_truncate_epoch` takes the coord lock shared.
While fixing the chain, two latent issues were found and fixed in
`postgres/patches/history/heapnd-import-tail.patch`: it carried temporary
debug `elog` traces (removed), and the atomic `truncate_epoch` field comment
was unterminated (closed). The header-dependency staleness lesson holds:
edit-then-build must be sequential, and a stale `.o` can hide an ABI break.

## 8.2 — Coordination integrity

Covered by the existing suites (dir-test 6/6, coord-test 12/12) plus the
multi-backend lifecycle test (T3): exit cleanup fires for every claiming
session, no conflicting reservations, no leftover HELD lanes. The
truncate-guard test additionally exercises reservation invalidation after
truncate on both coord modes.

## 8.3 — Long-run steady-state decay differentiation (feas-04 deferred)

Real per-op top-level transactions (psql -f autocommit) with `SELECT
txid_current()` burn lines, rows=200000, hotspot=2000, window=3000:

| Workload | fixed hot rows | adaptive hot rows | blocks-with-hot | WAL |
|---|---|---|---|---|
| stationary 24k ops, 2× burn | 1140 / 2000 (57%) | 1965 / 2000 (98%) | 68 (both) | ≈ equal |
| moving 4 segments, 3× burn | 1905 / 2000 (95%) | 2614 / 2000 (131%) | 256 (both) | ≈ equal |

With real per-op transactions the XID burn finally differentiates: adaptive
covers ~1.7× (stationary) / ~1.4× (moving) more hotspot rows than the fixed
window, with identical block purity and essentially identical WAL. The
fixed-window stamps die for slow-cadence rows whose ages are inflated by
burn; adaptive's update-time window survives. This closes the feas-04
"decay differentiation needs multi-transaction traces" caveat.

## 8.4 — Multi-backend concurrency (`bench/core/multi-backend.sh`, 3/3 PASS)

8 concurrent update sessions (5000 ops each on a 1% hotspot) + 4 concurrent
insert sessions (2000 rows each) through the coordinated allocator:

- T1: all updates land (100000 rows), zero mdread/ERROR in the log.
- T2: all inserts land (8000 rows); lane claims stay within bounds
  (101 → 109 across the run).
- T3: exit cleanup fires for every claiming session (update-only sessions
  may not claim, so the floor is the claiming insert sessions, not SESS).

No conflicting reservations and no lane leaks under concurrency; coordination
holds up as designed.
