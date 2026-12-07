# feas-03 — Phase 2 results: two-bit lineage stamps (F1 physical-format feasibility)

Date: 2026-12-01. Research build: PG 19.0 + postgres/patches/history/heapnd-allocator.patch + postgres/patches/history/heapnd-stamp.patch
(stacked; byte-exact reconstruction of the research tree verified by patch application).
Install: /proj/pgsql/install/19.0-heapnd (source tree /proj/pgsql/pg19-heapnd-src).
Naming: the project was renamed LogAM -> HeapND and the research prefix oracle/ideal ->
heapnd after these tests were run; below, read `heapnd.` for `ideal.` GUC names and
HEAPND_* for LOGAM_* constants (the content is otherwise as measured).

## What was implemented (plan-04 §4)

- `src/include/access/logam_stamp.h`: stamp helpers on `t_infomask2` bits 0x1800
  (verified free in PG19, htup_details.h:324), get/set/clear, kill-switch and
  decay-mode constants.
- `heapam.c`:
  - `logam_stamp_compute_next()`: S_new = min(3, max(0, S_old - age/window) + 1),
    computed from the superseded tuple before the TOAST/page-selection branch;
    frozen or non-normal xmin -> effective 0 (then +1). Age measured against the
    cluster allocation horizon (`ReadNextFullTransactionId`), sampled once per
    top-level transaction (backend-local cache keyed on top XID); stale samples
    (tuple xmin newer than the sample) trigger one bounded resample, then a
    conservative classification. No unsigned underflow possible.
  - Stamp applied to the final physical tuple (post-TOAST) at the single point
    where all heap_update paths converge, before any WAL record construction.
  - Explicit `logam_stamp_clear()` after `heap_prepare_insert()` in both
    heap_insert and heap_multi_insert — stock prepare clears only
    HEAP2_XACT_MASK, which does not cover 0x1800 (plan-04 F03).
  - Steering: `ideal.stamp_mode = full` steers cross-page update placement by
    prospective stamp >= `ideal.stamp_hot_threshold` (default 2); inserts always
    go cold in full mode (new lineage = stamp 0, default cold insert, §5.4).
    Precedence: full stamp mode > ideal.enabled > stock.
- `rewriteheap.c`: rewrite (VACUUM FULL / CLUSTER / REPACK / ALTER) clears stamps
  unconditionally — every lineage restarts at zero.
- GUCs: `ideal.stamp_mode` (off/observation/full, default off),
  `ideal.decay_mode` (none/xid, default xid), `ideal.decay_window`
  (int, default 100000, min 1), `ideal.stamp_hot_threshold` (int 1..3, default 2).

## TOAST audit (plan-04 §4.3 requirement)

`heap_toast_insert_or_update()` builds the result header by
`memcpy(new_data, newtup->t_data, SizeofHeapTupleHeader)` — it copies the header
of the *input* tuple (the new version being toasted), never the superseded
tuple's.  Consequences: (a) the stamp applied post-TOAST in heap_update is on
the final physical tuple by construction; (b) in off mode a toasted new version
inherits the fresh-formed zeroed header — Policy B (new versions stamped 0)
holds without special handling.

## Test results

### test/core/stamp-test.sh — 37/37 PASS

- T1 stamp-zero matrix (all zero): INSERT, INSERT SELECT from stamped table,
  CTAS, COPY, COPY FREEZE, composite records, TOAST insert, speculative insert,
  partition-key row movement. Plus: TOAST-path update carries the stamp on the
  post-TOAST tuple.
- T2 propagation: 0 -> 1 -> 2 -> 3 -> 3 (saturates); HOT (same-page) and
  non-HOT (indexed-column) updates both propagate; a single update from stamp 0
  yields exactly 1 (Gate C premise: one-shot never reaches threshold 2).
- T3 decay (xid mode, window 20): stamp 3 + 51-XID age -> 2; then 101-XID age -> 1.
  decay_mode=none: saturates at 3 and never decays.
- T4 freeze: VACUUM FREEZE then update -> stamp 1 (frozen = effective 0).
- T5 rewrite: VACUUM FULL and CLUSTER both reset all stamps to 0.
- T6 physical WAL replay: standby reproduces the primary's stamp histogram
  byte-identically (stamps ride the standard heap WAL tuple headers).
- T7 kill switch: off writes nothing; off->observation resumes writing;
  observation->off stamps new versions 0; full steers without errors.

### PG19 core regression suite (make check, 243 tests)

- default (off):        243/243 PASS
- observation:          243/243 PASS  (stamps written on every path; zero behavioral change)
- full:                 35 test files differ, ALL placement artifacts, no errors:
  plan-shape changes (seq/bitmap/index-only choices follow relpages/VM stats),
  row order without ORDER BY, TABLESAMPLE SYSTEM sample content,
  brin_summarize_new_values counts (rows land in unsummarized ranges),
  vacuum page-removal counts.  Zero "could not read blocks", zero wrong data,
  zero statement failures.  Full-mode regression diffs are inherent to any
  placement-changing allocator and are why Phase 6 differential testing must
  compare result sets, not EXPLAIN plans.

## Bug found and fixed (Phase 1 allocator, latent)

Full-mode regression exposed a Phase-1 defect the Phase-1 benchmarks never hit:
`RelationGetBufferForTupleClass` cached `batchend[class]` beyond EOF.  Plain
VACUUM truncates a batch's unused tail pages (they are empty and FSM-recorded);
the next allocation walked `curblk` up to the stale `batchend` and read a block
past EOF ("could not read blocks N..N: read only 0 of 8192 bytes"), failing the
statement.  Reproduced minimally (insert 1000 rows + indexes, parallel vacuum,
update).  Fix: validate both bounds against `RelationGetNumberOfBlocks` —
drop stale target, clamp stale batch end.  Regression + repro both clean after.
Lesson recorded for plan-04: batch reservations must be treated as volatile
hints revalidated against current relation size at every use.

## Design notes for Phase 3+

- Full-mode inserts currently always classify cold (no insert prediction, per
  plan-04).  The Ideal A (ideal initial placement) comparison needs the
  id-based ideal classifier at insert, i.e. `ideal.enabled=true` mode.
- Ideal C (randomized control with a comparable class budget) is NOT yet
  implemented in the research build; it is owed for the Phase 3 comparison
  (benefit-capture metric vs Ideal B per plan-04 §10.4).
- The class allocator never consults the FSM for existing reusable space —
  on batch exhaustion it extends.  Vacuum tail-truncation currently reclaims
  the empty slack, but the interplay (batch slack vs vacuum truncation churn)
  deserves a measurement in Phase 3/4 (host-write accounting).
- Clock sampling is per-top-transaction; the plan's per-statement vs per-N
  alternatives remain to be measured (Phase 3, plan-04 §4.2).
- Not yet covered (deferred to Phase 6 qualification): amcheck/verify_heapam
  acceptance of the 0x1800 bits, pg_upgrade of F1 relations, crash-recovery
  fault injection (physical replay covered here; crash mid-update not).

## Phase 2 gate verdict (plan-04: "no persistent-format correctness failures")

PASS.  Stamp-zero invariant holds on every new-lineage path tested; propagation,
decay, freeze, rewrite, kill-switch and physical-replication behavior match the
§4 spec; the stock regression suite is unaffected in off/observation modes and
shows only expected placement artifacts in full mode.  Ready for Phase 3
(learned classifier vs Ideal B, benefit capture >= 80% of substantial,
reproducible ideal benefit).
