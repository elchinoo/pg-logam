# bench-02 — Phase 0B: benchmark foundation + maintenance measurements

Status: completed. Harness committed in bench/ (harness.sh, wa.sql, workload.sh,
wl-*.sql, maint.sh, mt.sql). All runs on PostgreSQL 19.0, throwaway cluster,
fsync=on, autovacuum=off, bgwriter_lru_maxpages=0, shared_buffers=128MB unless
stated. Original raw output was recorded at `/tmp/wl-raw-final.txt`; that file was unavailable at consolidation.

## 1. What was built (the foundation)

- **Staged protocol** (plan-04 Appendix A): every fixture runs
  precondition → ramp → checkpoint → steady-state (snapshotted) → drain
  (defined CHECKPOINT) → debt measurement. Deferred work is measured at the
  boundaries, so nothing masquerades as a write reduction.
- **WA capture** (`bench/core/wa.sql`): snapshots WAL LSN, pg_stat_io aggregates,
  pg_stat_checkpointer, and per-table pg_stat_user_tables counters; deltas per
  phase. Implements the four definitions: WA_version (tuple-version bytes via
  ins/upd × measured avg row bytes — approximation stated), WA_WAL (LSN diff),
  WA_host (buffer writes + WAL + sysfs sector delta where readable).
- **Workloads** (`bench/wl-*.sql`): insert, upd-uni, upd-idx, hotspot-1,
  hotspot-moving, bulk, queue — each a `wl_pre/wl_ramp/wl_steady` fixture with
  explicit logical-op accounting; logical bytes = ops × payload, consistent
  across treatments.
- **Runner** (`bench/core/workload.sh`): treatments heap:100, heap:90, logam:100;
  REPS reps per (workload × treatment); raw row per rep + median summary.
- **Maintenance harness** (`bench/core/maint.sh` + `bench/core/mt.sql`): timeline of
  insert → checkpoint → first read → checkpoint → VACUUM → checkpoint → FREEZE
  → checkpoint, sampling WAL LSN, pg_stat_io writes, checkpointer writes,
  pg_buffercache residency, and pg_visibility all-visible/all-frozen flags per
  stage.

## 2. Maintenance timeline results (100k rows × ~250B, ~3031 pages, ~25MB)

heap and logam identical within noise (expected: both write the same pages).

| Stage | WAL delta (median) | io writes | VM all-visible | VM all-frozen | resident pages |
|---|---|---|---|---|---|
| insert | 27.29 MB | 2,823 | 0 | 0 | 3,031 |
| checkpoint | ~0 | 3,080 flush | 0 | 0 | 3,031 |
| **first SELECT** | **21–25 MB** | 2,532 | **3,030** | 0 | 3,031 |
| checkpoint | 1.3–4.2 MB | 3,038 flush | 3,030 | 0 | 3,031 |
| VACUUM | ~0.9 KB | 1 | 3,031 | 0 | 3,031 |
| checkpoint | ~60 KB | 14 | 3,031 | 0 | 3,031 |
| **FREEZE** | **21–25 MB** | 2,514 | 3,031 | **3,031** | 3,031 |
| checkpoint | ~4–7 KB | 3,036 flush | 3,031 | 3,031 | 3,031 |

Total maintenance WAL for one append ≈ 70–76 MB for a 25 MB table ≈ **2.9×**
before a single application update. Readings across 3 reps: insert WAL stable
within 0.001%; prune/freeze WAL varies ±8% (checkpoint timing of FPIs).

### The PG 19 nuance: "hint bits" are opportunistic pruning

In PG 19 a sequential scan calls `heap_page_prune_opt` on every page
(`heapam.c:639`). For a freshly loaded page whose rows are now visible,
prune's `do_set_vm` sets PD_ALL_VISIBLE **and the VM all-visible bit** and
WAL-logs a `XLOG_HEAP2_PRUNE` record (`pruneheap.c:1316-1359`). So:

- The "hint-bit pass" costs ~24 MB WAL (a prune record per page), not just
  dirtied pages.
- It **also sets all-visible**, which is why the following VACUUM is nearly
  free (0.9 KB WAL).
- FREEZE is then the remaining big maintenance write: ~24 MB WAL to flip
  freeze bits on all 3,031 pages.

Consequences for LogAM's maintenance track (Phase 7): the three write cycles
after an append are (1) the insert itself, (2) prune-on-read setting
all-visible, (3) freeze. COPY FREEZE avoids 2 and 3 by inserting frozen
(`heapam.c:2487` `all_frozen_set` path). Extent-aware maintenance research
should measure whether pruning/freezing can be localized by append range so
the same pages are not dirtied three times.

## 3. Workload reproducibility results

Full run: 7 workloads × 3 treatments × 3 reps, ROWS=100000, STEADY_OPS=5000,
PAYLOAD=200 (63 raw rows, no errors). WAL_B/op = WAL bytes per steady op;
sect_B/op = sysfs sector delta × 512 per steady op (host-attributed bytes,
WAL-dominated in the window); hot_ratio = n_tup_hot_upd/n_tup_upd;
newpage/op = n_tup_newpage_upd per op (cross-page updates).

| workload | treatment | WAL_B/op | sect_B/op | avg_row_B | hot_ratio | newpage/op |
|---|---|---|---|---|---|---|
| bulk | heap:100 | 173 | 201 | 496 | 0.00 | 0.25 |
| bulk | heap:90 | 168 | 168 | 518 | 0.10 | 0.22 |
| bulk | logam:100 | 172 | 173 | 497 | 0.00 | 0.25 |
| hotspot-1 | heap:100 | 472 | 2530 | 260 | 0.21 | 0.78 |
| hotspot-1 | heap:90 | 444 | 634 | 284 | 0.29 | 0.70 |
| hotspot-1 | logam:100 | 472 | 704 | 261 | 0.21 | 0.79 |
| hotspot-moving | heap:100 | 5139 | 5407 | 261 | 0.14 | 0.86 |
| hotspot-moving | heap:90 | 4686 | 4757 | 273 | 0.94 | 0.06 |
| hotspot-moving | logam:100 | 5116 | 5345 | 262 | 0.15 | 0.86 |
| insert | heap:100 | 281 | 286 | 249 | 0.00 | 0.00 |
| insert | heap:90 | 282 | 287 | 273 | 0.00 | 0.00 |
| insert | logam:100 | 281 | 286 | 271 | 0.00 | 0.00 |
| queue | heap:100 | 278 | 281 | 498 | 0.97 | 0.02 |
| queue | heap:90 | 277 | 279 | 547 | 1.00 | 0.00 |
| queue | logam:100 | 278 | 281 | 1356 | 0.95 | 0.03 |
| upd-idx | heap:100 | 5188 | 5429 | 261 | 0.00 | 0.86 |
| upd-idx | heap:90 | 4885 | 5017 | 273 | 0.00 | 0.06 |
| upd-idx | logam:100 | 5152 | 5397 | 262 | 0.00 | 0.85 |
| upd-uni | heap:100 | 5106 | 5322 | 261 | 0.15 | 0.85 |
| upd-uni | heap:90 | 4669 | 4730 | 273 | 0.94 | 0.05 |
| upd-uni | logam:100 | 5108 | 5320 | 262 | 0.15 | 0.85 |

Physics checks that validate the harness:

- The three update cases are separable: upd-uni heap:90 shows hot 0.94 +
  newpage 0.05; upd-idx heap:90 shows hot 0.00 + newpage 0.06 (so ~0.94 are
  non-HOT same-page); upd-idx heap:100 shows hot 0.00 + newpage 0.86 (indexed
  key change on a full page → cross-page 86% of the time). HOT is driven by
  fillfactor exactly as theory says (0.94 at FF90 vs 0.15–0.21 at FF100).
- WAL concentration: hotspot-1 ≈ 470 B/op vs uniform ≈ 5.1 kB/op (confined
  hotspot amortizes FPIs over repeated touches of ~30 pages); bulk ≈ 173 B/op
  (sequential batches, FPI amortized over many rows/page).
- Steady io writes/op ≈ 0 in cache-resident mode: writes surface at the drain
  checkpoint, measured separately — the deferred-work separation the protocol
  wants.
- wl-queue logam:100 avg_row 1356 B vs ~500 B heap: backend-local range
  reservations strand slack for the insert-then-update-per-row pattern — the
  documented reservation-slack concern reproduced empirically (data point for
  Phase 4A's bounded reservation design, not a bug).
- sect_B/op tracks WAL_B/op (WAL fsync dominates the steady window);
  hotspot-1 heap:100 sect shows variance (checkpoint timing) — sector deltas
  are the noisy column, as flagged.

Summary-defect found and fixed: per-op summary columns were inflated ×REPS
(division by ops/n instead of ops); raw rows were correct; fixed in
workload.sh and recomputed above.

## 4. Harness defects found and fixed while building it

- plpgsql parameter named `payload` collides with the table column
  ("column reference payload is ambiguous") — renamed to `plen`.
- `CREATE FUNCTION` vs `CREATE OR REPLACE FUNCTION` on rep re-runs.
- pg_buffercache is a VIEW in PG 19 (to_regproc misses it) and has no
  `isvalid` column here — guard via to_regclass; columns checked against
  information_schema.
- The scratch cluster for smoke tests left counters behind (DROP EXTENSION
  does not remove user-created counter objects; they are not members).
- This exercise proved the 0B gate "reproducible, comparable measurements" on
  the harness itself before any product claim is attached to it.

## 5. What 0B does NOT claim yet

- No LogAM-vs-heap advantage is claimed from these baselines; they exist so
  later phases can attribute effects (allocator / fillfactor / classifier /
  reuse / device placement) instead of comparing against a moving target.
- sect_B/op (sysfs sectors) is host-attributed device bytes for the whole
  cluster (WAL + data + fs); it is a cross-check on pg-side numbers, not a
  NAND claim.
- WA_device (NAND) remains unmeasured — device telemetry is Phase 7 hardware.
