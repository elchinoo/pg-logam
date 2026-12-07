# HeapND: evolving PostgreSQL heap storage for NAND/NVMe drives

See the [repository map](README.md) for the current build and test layout.
This document records the extension's design and experiments. The [research
contract](plan/plan-04.md) describes the additional PostgreSQL 19 core work,
including the lifetime classifier and class-aware allocator.

Status: placement AM (Phase 1), page-range recycling, and delta counters (Phase 2) are implemented
and tested on PostgreSQL **17.5 and 19.0** (19.0 built with `--enable-cassert`) from one source file.
Phase 3 is design only. PG 18: the suites pass on 18.7 (Linux x86-64, assert build), and the build still
warns on 18. **Support focus: the current development line (the hot/cold lifetime-separation program)
targets PG 19.x only; PG 17/18 are frozen at the 1.4 feature level and any backporting decision is deferred
until after implementation and validation on 19.**

Every number below was measured on one laptop SSD (macOS/APFS) unless it says otherwise; trust the ratios,
not the megabytes. Where a number was measured against older code or a single run, it says so.

**Corrections from the sixth review (section 14f).** Documentation only, no code behaviour change: the
advisory-lock wording in 14e was too broad (the lock outlives a caught timeout while the caller's transaction
stays open); a regression test now pins that CTAS and matview refresh bypass placement (row-by-row
`tuple_insert` with a BulkInsertState), confirming section 10; `HEAPND_LIST_MAX` is 64, not 75; section 11
exists and the old 16/17 swap is resolved; all suites pass on PG 17.12, 18.7 and 19.0 here (Linux x86-64,
assert builds) and the compile warning for 18 stays as a support marker; the benchmark scripts now refuse to
run without `HEAPND_BENCH_UNSAFE=1`; the 1.3 fold lost a redundant inner exception block.

**Corrections from the fifth review (section 14e).** One real placement defect, found by measuring a claim:
a backend that inserted a single row and exited stranded a fresh two-page range, so 300 one-row connections
grew a table to **600 pages against heap's 6**; a warm-up threshold (`heapnd.warmup_kb`) fixes it (6 pages).
The delta-counter fold could not fold a total that was representable (each partition's subtotal and the running
sum had to fit bigint separately), turned a submillisecond `lock_wait` into "no timeout", and used the
transaction's start time to decide which partition is active; all fixed in version **1.3**. The 1.2 upgrade no
longer drops functions that did not change, so a view that calls one no longer blocks it. A regression test
that could fail on a correct cancellation is now deterministic, and the compatibility and stress scripts run in
scratch databases with reliable exit status. Three more findings (admission of block 0, the unused last range
acquisition, `SKIP_FSM` cleared on fallback) had already been fixed in the tree by commit de77e9a.

**Corrections from the fourth review (section 14d).** A stale FSM entry let "recycling" fill pages that did not meet its policy; placement GUC changes were ignored by existing cursors; COPY into recyclable space recycled almost nothing and was 43-60% slower than heap (partial FSM sweeps were treated as empty, and every probe past the FSM's end cost an `open()`); `fsm_fallback`, once added, cost 5x heap's writes (found by the benchmark grid); version 1.1 had been published twice with different contents (now 1.2 with a tested upgrade); and the unsafe `TRUNCATE` fold mode is gone from the API.

**Corrections from the third review (section 14c).** Four earlier statements were wrong or incomplete and
are corrected throughout: (1) delta-counter folds used `TRUNCATE`, which returned wrong totals to
`REPEATABLE READ` readers (reproduced: 100 instead of 150); the default is now an MVCC-safe `DELETE`;
(2) a savepoint rollback could leave a stale cached block count and make the next insert fail
(reproduced, fixed); (3) page ranges could exceed their configured maximum (assertion tripped, fixed);
(4) my write measurements summed `pg_stat_io` writes but not extensions, which turns the "2x fewer writes"
churn result into a tie once file extension is counted (section 7a).

## 1. Goal

Reduce SSD/NAND write amplification for append-heavy and counter-style tables without touching
`heap` for ordinary tables. NAND is written in pages and erased in much larger blocks, so scattered
page rewrites can cost more than sequential ones. (Modern SSDs write out of place, so an overwrite is not a
literal read-modify-write; the cost shows up later as garbage collection, mapping overhead and mixed-lifetime
erase blocks, and depends on firmware and free space. That mechanism is a hypothesis here: nothing in
this project measures NAND wear. See section 14c.)

## 2. When to use heapnd (and when not to)

| Workload shape | Use | Why (measured) |
|---|---|---|
| Insert-only, time-partitioned, old partitions dropped | **heapnd** + `DROP`/`DETACH` | zero page rewrites on expiry; no hole-filling |
| Log / queue with TTL: insert new, delete the *oldest*, VACUUM | **heapnd** (default recycling) | table stays bounded (54 MB vs heap 40 MB, append-only 202 MB); writes+extensions within ~3% of heap (553 vs 567 MB), append-only is 50% worse |
| Bulk loads (COPY) into a table that also expires old data | **heapnd** | COPY follows the same page ranges (tested for placement; recycling via COPY not benchmarked separately) |
| Large key space, random-key counters, many increments | **delta counters** (work on heap; heapnd adds nothing measurable) | ~12x fewer data-page writes than in-place UPDATE, identical on heap and heapnd delta tables (7a) |
| Hot counter bumped inside longer transactions | **delta counters** | 9x to 47x the throughput of in-place UPDATE (hot row lock) |
| Delete/update random rows all over a large table | **heap**, or heapnd with `recycle_run_pages=8, reuse_min_free_pct=50, fsm_fallback=on` | default heapnd is worse (3.0 GB vs 1.8 GB total I/O); that setting measured equal to heap (1,768 vs 1,817 MB), so it keeps the option of heapnd's other behaviour without losing to heap (section 7) |
| Counter on a few keys, autocommit, no long transactions | **heap UPDATE** | delta rows give equal WAL and equal tps, so no benefit |
| Ordinary OLTP tables | **heap** | heapnd adds nothing |

## 3. Why an extension, not a patch to `src/backend/access/table/`

That directory is the AM dispatch layer, not storage. A new AM belongs in a module registered with
`CREATE ACCESS METHOD ... TYPE TABLE`: `heap` stays untouched, there is no core patch to rebase, and it
is selectable per table, per partition, or via `default_table_access_method`. It could move to
`contrib/heapnd/` unchanged. Version differences live in one header, `heapnd_compat.h` (today: the
`options` argument is `int` in 17.5 and `uint32` in 19.0).

## 4. Mechanism

heapnd is heap with a different **placement policy**. `GetHeapamTableAmRoutine()` is copied and these
callbacks replaced; everything else (WAL, redo, MVCC, HOT, pruning, VACUUM, freezing, autovacuum,
index AMs, scans, ON CONFLICT, logical decoding, pg_dump, CLUSTER, `SET ACCESS METHOD`) is inherited.

**Page-range cursors.** Each backend keeps a cursor per recently written table: a range of pages that it
*attempts* to fill in block order by pointing `heap_insert` at the cursor's page. Ranges are backend-local
placement **hints**, not reservations: nothing is stored in shared memory, so another backend, heap's own
fallback, or a recycle sweep can write into the same pages. That is always safe, because heap re-checks
and locks the page, and it only costs the benefit of not sharing pages. (A shared reservation directory
was proposed in review and is deliberately not built.) A range is:

| source | what | why |
|---|---|---|
| **recycle** | a run of >= `heapnd.recycle_run_pages` (32) consecutive pages the FSM records as >= 90% empty | reusing whole runs rewrites each page completely and in sequence |
| **sparse** (opt-in) | individual pages >= `heapnd.reuse_min_free_pct` % empty, in block order | reuses scattered holes only where most of the page is free |
| **extend** | up to `heapnd.extend_pages` (32, max 64) new pages, starting at 2 and doubling per range (slow start), added under ONE relation-extension lock | one lock acquisition per range instead of one per page |
| **heap FSM** (opt-in, `heapnd.fsm_fallback`) | when no run or sparse page is found, let heap's own free space map place the tuple instead of extending | trades sequentiality for space utilization |

**Admission.** The FSM is only a hint: heapnd's own inserts do not update it, so an entry can say "empty"
for a page another backend has since filled. When a cursor first reaches a recycled or sparse page it
re-reads the page's real free space and **admits it only if it still meets the policy that selected it**
(90% free for a run, `reuse_min_free_pct` for sparse); otherwise the FSM entry is corrected and the page
skipped. Once admitted a page is filled normally; the threshold is about admission, not every tuple.
Reproduced before the fix: a second backend put rows on a page the first had filled to ~200 rows, so a
"recycling" table behaved like a scattered-hole filler. (`test/regression/sql/heapnd.sql`, and `stale_fsm_entries`.)

**Policy changes.** Every placement GUC change, including the revert of a `SET LOCAL` after a savepoint
rollback, bumps a policy generation; a cursor that notices drops its recycled/sparse range and sweep state
(an already extended range is kept: its pages are valid). Reproduced before: switching recycling off
mid-session left the cursor consuming its recycled run.

**Estimates and feedback.** Free space on the cursor page is a running *estimate* (tuples are charged at
their size, capped at the TOAST threshold), which can be optimistic (a wide non-toastable tuple) or
pessimistic (compression). After each insert heapnd compares the tuple's real page with the requested one,
per row for bulk pieces; a miss, or a tuple wider than the TOAST threshold, makes the next visit re-read the
page. The fit rule copies heap's, including its treatment of tuples too large to leave the fillfactor
reserve. Before this, a non-toastable 7 kB tuple at fillfactor 50 missed on 50% of placements and used
134 pages for 120 rows. `SELECT * FROM heapnd_stats()` returns per-backend counters as (name, value) rows
(placement rows matched/missed, bulk pieces and splits, ranges by source, pages recycled/extended/abandoned,
the extension-call histogram, sweeps/probes/stale entries, cursor resets); `heapnd_stats_reset()` zeroes them.
They count physical operations including those of aborted transactions, and only this backend's.

**Sweeps.** A recycle sweep probes at most 4,096 blocks. It only probes blocks the FSM can describe
(`pg_class.relpages` bounds what VACUUM recorded: probing past the FSM's end makes PostgreSQL's
`fsm_readbuf` re-open the file for every probe, which profiled at ~40% of a recycling COPY), remembers
an unfinished empty run for the next sweep, is not stopped by a full sparse list, and completes a run
that straddles its own start. A **partial** sweep does not back off: only a full revolution with nothing
found does (100 ms doubling to 5 s), unless `pg_class` statistics changed, which is a heuristic for "VACUUM
or ANALYZE may have run" (VACUUM can free space without changing them, ANALYZE changes them without
freeing any). The FSM fork's existence is cached because `smgrexists()` reopens the file. Before the
partial-sweep and probe-bound fixes a COPY into a recyclable table recycled almost nothing and was 43-60%
slower than heap; now it recycles as fully as heap and is within ~6%.

**Extension.** `ExtendBufferedRelBy` may return fewer pages than asked (its pin allowance is only a few
buffers on a small `shared_buffers`), so heapnd takes the extension lock itself, loops until the range is
full and releases buffers after each call. Ranges are capped at `heapnd.extend_pages`. A cursor quiet for
`heapnd.idle_reset_ms` (30 s) starts over at 2 pages. **File extension and fallocate:** `md.c` uses
`posix_fallocate` only for extensions of **more than 8 blocks in one call** (17.5 and 19.0; 19.0 adds
`file_extend_method`). heapnd's first ranges (2, 4, 8 pages) and any pin-limited pieces therefore always take
the zero-writing path, so `extend_pages` also decides which I/O path extension takes on Linux. The
histogram counters (`extension_calls_*_pages`) exist to measure this; it has not been measured on Linux.
**Alignment** (`heapnd.align_ranges`, off by default): ending ranges and starting runs on power-of-two
boundaries makes range sizes variable and has no demonstrated device benefit (section 13).

**Bulk loads.** `heapnd.bulk_policy = range` (default) splits a batch into page-sized pieces that follow the
cursor, still one WAL record per page; `native` delegates to heap but still skips the FSM; `heap` is plain
heap. Measured in section 6a: for a fresh table all three are equal; into a table with recyclable space
`range` and `heap` reuse the freed pages and `native` does not.

**Cursor identity and lifetime.** A cursor is keyed by relation OID and compared against the full
`RelFileLocator` (tablespace, database, relfilenumber); a rewrite or move resets it. When the table is found
shorter than the cursor remembered (VACUUM truncation) everything pointing past the new end is dropped.
The block count is cached per top-level transaction because VACUUM cannot truncate a table while we hold a
lock on it; locks taken in a subtransaction are released when it aborts, so a subtransaction-abort callback
forgets the cached size (reproduced: `could not read blocks 0..0 ... read only 0 of 8192 bytes`). Cursors
live in an array of `heapnd.cursor_slots` (64, set at connection start) with a last-used fast path; with
fewer slots than hot tables a cursor is evicted and its range abandoned (measured: 20 tables x 2,000 rows
took 1,600 pages with 4 slots, 320 with 64, ideal ~180). The struct is exactly three cache lines with
every per-tuple field in the first 56 bytes (`StaticAssert`s) and the array is cache-line aligned.

Other overrides: `relation_toast_am` returns heap (TOAST data is rewritten wholesale and wants reuse), and
the two index-scan callbacks (below).

**The `rd_tableam` swap.** Heap's `index_build_range_scan` and `index_validate_scan` call `heap_getnext()`,
which errors unless `rel->rd_tableam` is heap's own routine (an identity check; a copy would not pass). They
only read, so heapnd's wrappers install heap's routine for the duration and restore it in `PG_FINALLY`, with
an `Assert` that nobody changed it meanwhile. Present and still required in 19.0. During the window insert
placement reverts to heap's, never correctness. Tested: expression and partial indexes, an error raised by an
index expression, cancellation, concurrent and parallel builds; after each, inserts still go through heapnd.

**Warm-up.** A page range is worth having only for a backend that keeps writing. A backend that inserts a row
and exits (cron jobs, scripts, clients without a pooler) used to strand a fresh 2-page range per connection:
300 connections inserting one 100-byte row each grew the table to **600 pages; heap used 6**. Until a cursor has
placed `heapnd.warmup_kb` (default 64 kB) of tuples in a table it now places them exactly as heap would (the
caller's own options, shared pages, the FSM) and only then starts ranges; an insert or COPY batch that is itself
at least that large starts them at once (`probation_ops` in `heapnd_stats()` counts the operations placed this way). Same experiment afterwards: **6 pages, equal to heap**; single-row
autocommit inserts 42.5k tps vs heap's 42.8k, 100-row transactions 13.9k vs heap's 12.3k (8 clients, PG 17.5,
one run each, laptop). The counter is a 16-bit count of 16-byte units in padding the cursor already had (struct
size unchanged), so the per-tuple cost after warm-up is one comparison of `cur < end`. A backend that writes a
little and then a lot pays up to 64 kB of heap-style placement once per cursor lifetime. Not covered: an
exiting backend that already warmed up still leaves the unused part of its last range (limit 5).

GUCs (all session-level; no table AM reloptions hook exists in 17.5 or 19.0): `heapnd.reuse_free_space`
(on = plain heap placement), `heapnd.warmup_kb`, `heapnd.extend_pages`, `heapnd.recycle_run_pages` (0 = heapnd does not go looking
for freed space; inherited heap operations may still reuse it), `heapnd.reuse_min_free_pct`,
`heapnd.fsm_fallback`, `heapnd.bulk_policy`, `heapnd.align_ranges`, `heapnd.idle_reset_ms`, `heapnd.cursor_slots`
(connection start only). Which settings suit which workload is in section 2 and 7.

## 5. Root cause of the churn variance (the "56 / 108 / 248 MB" question)

Earlier I reported heap writing 56 to 248 MB in the churn benchmark and called it noise. It was not.
Setup: 1.2M rows, delete every second row, VACUUM, CHECKPOINT, insert 400k rows,
`shared_buffers=16MB`, writes from `pg_stat_io`.

| observed | cause | evidence |
|---|---|---|
| heap **108 MB** (typical, identical in 7 trials) | every page is half empty, so heap's FSM spreads 400k rows over all 13,794 existing pages and rewrites each once | new rows on blocks 0..13793; 13,794 x 8 KB = 108 MB |
| heap **56 MB** | an old transaction held back the xmin horizon, so VACUUM removed nothing ("600000 dead but not yet removable"), there were no holes, and heap appended exactly like heapnd | reproduced: 54 MB, new rows on blocks 20689..27586 |
| heap **248 MB** | `pg_stat_io` is global: other tables' background writes (autovacuum/bgwriter on the previous run's tables) were charged to the run | reproduced: 215 MB charged with *no* churn at all |
| heapnd 54 to 56 MB | writes only new pages, so about the data volume, every time | every run (the churn runs in sections 5 and 7a); **but also extended the file by 54 MB, which these figures did not count (section 7a)** |

Operational rule: heap's churn cost depends on VACUUM actually freeing space, so anything holding the
xmin horizon (long or idle-in-transaction sessions, lagging replicas, slots) silently switches heap into
append mode. The benchmarks now require `autovacuum=off` and warn otherwise.

## 6. Contention

My original design note said the tail page would be a contention point. I never measured it, and it was
wrong in the other direction. Measured (PG 19.0, insert-only, wait events sampled from `pg_stat_activity`):

- **Small statements (autocommit, 4 rows), 1/16/64 clients:** heap and heapnd identical (11.0k, 41k, 39k tps);
  both client-bound. (Measured with the Phase 1 code, before page ranges.)
- **Server-bound (200 rows per statement):** heapnd was already faster than heap (12.4k vs 9.4k at 64
  clients: heap queues on `BufferExclusive`, heapnd does not), but its dominant wait was
  **`Lock:extend`** (703 samples): `SKIP_FSM` without a bulk state extends the relation one page at a time.
- **After page ranges** (extension once per 32 backend-local pages), 200-row statements:

| clients | heap tps | heapnd tps | top heapnd waits |
|---|---|---|---|
| 8 | 15.4k | **21.3k** | cpu, ClientRead |
| 64 | 9.4k | **11.9k** | WALInsert (393), `Lock:extend` (201) |

**Correction.** Those numbers were taken while ranges were silently capped at about 3 pages (see
section 4, pin allowance), which is why `Lock:extend` was still visible at 64 clients. After taking the
extension lock once and filling ranges properly (200-row statements; waits sampled at 64 clients):

| shared_buffers | clients | heap tps | heapnd tps | top heapnd waits |
|---|---|---|---|---|
| 16 MB | 8 | 13.3k | **19.0k** | cpu, WALBufMapping |
| 16 MB | 64 | 9.0k | **11.6k** | WALInsert (636), cpu |
| 512 MB | 8 | 15.0k | **19.5k** | cpu, WALInsert |
| 512 MB | 64 | 11.7k | **12.8k** | WALInsert (575), cpu |

`Lock:extend` no longer appears among heapnd's top waits; what remains is WAL, which is inherent. With a
realistic 512 MB cache heapnd's lead at 64 clients is 9% (heap does better with more buffers). Pages per
statement are equal for both AMs (no fragmentation). Re-run after the layout/alignment work:
18.6k vs 14.2k (8 clients), 12.8k vs 11.7k (64), unchanged within noise. PG 17.5 (older ranges): 24.2k vs 17.0k, 13.7k vs 11.9k.

## 6a. What each part contributes (`bench/legacy/baseline.sh`, `bench/legacy/bulk.sh`)

**Controlled baseline.** Insert-only, 200-row statements, fresh connections and tables, 3 repetitions in
rotating order, median tps, `shared_buffers=512MB`, `fsync=off`, autovacuum off. Variants isolate one change each:

| variant | 8 clients | 64 clients |
|---|---|---|
| A heap table | 15,847 | 11,686 |
| B heapnd, `reuse_free_space=on` (wrapper cost only) | 15,520 | 11,464 |
| C heapnd, `extend_pages=1`, recycling off (skip-FSM placement, one page per extension) | 14,988 | 12,788 |
| D heapnd, `extend_pages=32`, recycling off (+ page ranges) | **19,801** | 12,616 |
| E heapnd defaults (+ recycling; nothing to recycle on a fresh table) | 19,839 | 12,527 |

Samples of `Lock:extend` among 10 wait samples per run (summed over 3 runs): 8 clients A 39, B 20, C 79, D 1,
E 0; 64 clients A 229, B 107, C 1,665, D 2, E 23.

- The wrapper itself costs about 2% (A vs B) and having recycling enabled costs nothing (D vs E).
- **At 8 clients the gain is from page ranges**: +32% over skip-FSM placement alone (C to D), and the extension-lock
  waits disappear.
- **At 64 clients the gain (+9% over heap) is from skip-FSM placement alone**; ranges remove the extension-lock
  waits (1,665 to 2 samples) but do not raise throughput, which is WAL-bound there.

**Bulk loads (COPY, 1.5M rows, 3 reps, median).** `fresh` = empty table; `recycle` = a table whose oldest 60% was
deleted and vacuumed.

| variant | fresh | recycle: time | recycle: pages added |
|---|---|---|---|
| heap table | 386 ms | 361 ms | +7,444 |
| heapnd `range` (custom page-sized pieces) | 394 ms | **384 ms** | +7,422 |
| heapnd `native` (heap batching, skip FSM) | 384 ms | 383 ms | +18,524 (no recycling) |
| heapnd `heap` (heap batching, FSM) | 390 ms | 375 ms | +7,456 |

WAL (113 MB), file extension and data written are identical across variants. For fresh COPY the custom splitting
gives no benefit and no cost, so it is not justified there on speed. It is justified only where it recycles:
`native` skips the FSM and cannot, and `heap` recycles but through heap's FSM (scattered, no sequentiality). So
`range` stays the default and `native`/`heap` are the options for pure ingestion. **Before two fixes the `range`
policy was 602 ms in the recycle case**: a partial FSM sweep was treated as "nothing to recycle" and backed off,
and every probe past the end of the FSM re-opened the file (found by sampling the backend, where `open()` was the
top function at 34-60% of samples). Both are in section 4.

## 7. Bloat versus SSD writes (`bench/legacy/ttl.sh`)

Each cycle inserts 100k rows and expires old ones; ~300k rows stay live (~40 MB); 12 cycles, PG 19.0,
`shared_buffers=16MB`, autovacuum off, one run per cell. Writes = relation writes from `pg_stat_io`.

**Recycling-parameter grid** (`GRID=1 bench/legacy/ttl.sh`; 12 cycles; one run per cell; "total" = written + extended, per
cycle in parentheses). `pg_stat_io` counts file extension separately from writes; both are shown, and "total"
is what to compare where extension zero-fills (macOS here).

| variant | TTL: table | TTL: total | random deletes: table | random: total |
|---|---|---|---|---|
| heap | 40 MB | 567 MB (47) | 54 MB | 1,817 MB (151) |
| heapnd append-only (`recycle_run_pages=0`) | 202 MB | 854 MB (71) | 202 MB | 3,031 MB (252) |
| heapnd run=4 | 54 MB | 569 MB (47) | 165 MB | 2,928 MB (244) |
| heapnd run=8 | 54 MB | 567 MB (47) | 176 MB | 2,965 MB (247) |
| heapnd run=16 | 54 MB | 552 MB (46) | 184 MB | 2,989 MB (249) |
| heapnd run=32 (default) | 54 MB | 553 MB (46) | 196 MB | 3,024 MB (252) |
| run=32 + sparse >= 50% | 54 MB | 561 MB (46) | 77 MB | 1,917 MB (159) |
| run=32 + sparse >= 70% | 54 MB | 564 MB (47) | 102 MB | 2,339 MB (194) |
| run=32 + sparse >= 90% | 54 MB | 565 MB (47) | 175 MB | 2,953 MB (246) |
| run=8 + sparse >= 50% | 54 MB | 557 MB (46) | 77 MB | 1,908 MB (159) |
| `align_ranges` on (run=32) | 54 MB | 555 MB (46) | 197 MB | 3,018 MB (251) |
| run off + `fsm_fallback` | 40 MB | 565 MB (47) | 54 MB | 1,817 MB (151) |
| run=32 + `fsm_fallback` | 40 MB | 566 MB (47) | 54 MB | 1,816 MB (151) |
| **run=8 + sparse >= 50% + `fsm_fallback`** | 40 MB | **558 MB (46)** | 54 MB | **1,768 MB (147)** |

- **TTL pattern (delete the oldest):** every recycling variant is within about 3% of heap's I/O (552-569 vs 567)
  and the table is bounded (54 MB vs 40); run length 4 to 32 is a wash, and so is alignment. Append-only is 50%
  worse. The earlier "recycling is +9% over heap" was the sweep bugs of section 4, now fixed.
- **Random deletes:** plain recycling does little (shorter runs help a little: 165 MB at run=4 vs 196 at 32),
  sparse reuse at 50% brings heapnd to within ~5% of heap, and **adding `fsm_fallback` makes heapnd equal to or
  marginally better than heap** (1,768 vs 1,817 MB), with heap's table size.
- **`fsm_fallback` bug found by this grid:** my first version cleared heap's cached target block on every insert,
  which made heap consult its FSM for every row and wrote 9,228 MB (5x heap) on the random pattern. Fixed (heap's
  target is left alone); a unit test that only checked "reused existing space" had passed.
- **Caveat on `fsm_fallback`:** it replaces extension, so on a pure-append table (nothing to recycle) every range
  acquisition falls back to heap and the range benefit of section 6a is lost. It is a setting for delete-heavy
  tables, not for append-only ones.

Recycling suggestions from this grid (starting points, one run per cell, one platform; not tuned optima):

| workload | `extend_pages` | `recycle_run_pages` | `reuse_min_free_pct` | `fsm_fallback` |
|---|---|---|---|---|
| append-heavy, little expiry | 32 | 0 | 0 | off |
| TTL / time-correlated expiry | 32 | 8 to 32 | 0 | off (on is equal) |
| mixed deletes / unknown | 32 | 8 | 50 | on |
| anything doubtful | `heapnd.reuse_free_space = on` makes heapnd behave as heap (and can be set per session or role) | | | |

Considered and rejected: a cleaner that relocates live tuples out of sparse pages. In heap semantics
that is delete+insert, which fails unique constraints inside one statement, fires triggers and floods
logical decoding; an `UPDATE` would put the new version back on the same sparse page. A correct
relocator needs a heap-level primitive that does not exist in 17.5 or 19.0.

## 7a. Data-page writes: churn and counters (`bench/legacy/io.sh`, PG 19.0)

`shared_buffers=16MB`, tables ~10x larger, `pg_stat_io`, autovacuum off. **Writes and extensions are shown
separately**: my earlier tables summed writes only, and a third review pointed out that extension is counted
in other columns. It matters most for churn, where heap reuses holes (extends nothing) and heapnd extends.

| scenario | heap / UPDATE | heapnd |
|---|---|---|
| churn: delete half, VACUUM, insert 400k rows | 108 MB written + 0 extended = **108 MB** | 54 MB written + 54 MB extended = **108 MB** |

**The "heapnd writes half" result was an accounting artifact.** heapnd flushes half as many pages, but it also
grows the file by the same amount. Whether extension is a real device write depends on the platform: PostgreSQL
zero-fills new pages (real writes) where `posix_fallocate` is unavailable, as on macOS, but on Linux
`fallocate` normally makes it a metadata-only operation, in which case the data-page comparison (54 vs 108 MB)
would stand. I could not test Linux, so the claim is withdrawn here and open on Linux.

Counters, 2M random keys, 8 clients, 15 s, three ways of counting the same increments:

| variant | txns | written + extended | vs UPDATE |
|---|---|---|---|
| in-place UPDATE (heap) | 550,555 | 4,412 + 2 = **4,415 MB** | 1x |
| delta rows on a **heap** table, fold `delete` | 614,468 | 334 + 31 = **365 MB** | 12x less |
| delta rows on a **heapnd** table, fold `delete` | 615,491 | 332 + 34 = **366 MB** | 12x less |
| delta rows on a heap table, fold `truncate` | 603,269 | 303 + 30 = **333 MB** | 13x less |
| delta rows on a heapnd table, fold `truncate` | 620,740 | 300 + 34 = **334 MB** | 13x less |

- The benefit is **entirely the counter algorithm**. Heap and heapnd delta tables are indistinguishable, so the
  storage AM adds nothing measurable here, and the delta tables now default to `heap`.
- The earlier "~25x (182 MB)" figure does not reproduce with the current code (300-366 MB); I do not know why the
  earlier run was lower and have replaced it.
- The MVCC-safe `DELETE` reclaim costs ~10% more data-page writes than `TRUNCATE` here (see section 8 for WAL).

WAL for the churn case (17.5, Phase 1 code, not re-measured): heap 30 MB (14 MB full-page images) vs
heapnd 16 MB (2.4 kB), because heapnd writes only new, initialised pages.

## 8. Delta counters (Phase 2, v2)

`heapnd_counter_create('hits')` builds, from plain SQL (no C, no `shared_preload_libraries`):

| object | role |
|---|---|
| `hits_base (k, v)` | folded totals, **always bigint** (heap, fillfactor 70) |
| `hits_delta (k, d, g)` | append-only increments, `PARTITION BY LIST (g)`, two partitions (**heap by default**; pass `delta_am => 'heapnd'` to choose heapnd, which measured no different, section 7a) |
| `hits (k, v)` | view: base + sum of deltas |

An increment is `INSERT INTO hits_delta (k, d)`, or `heapnd_counter_add`, or batched with
`heapnd_counter_add_many(counter, keys[], deltas[])` (one executor run for many increments).

**Contention-free writes.** The partition `g` is chosen by the clock, `floor(epoch / window) % 2`
(window default 10 s), so a write reads *no* shared state: no state table, no lock, no sequence. (v1
read a state row per insert, a hot spot.)

**Fold** (`SELECT heapnd_counter_fold('hits')`, a plain function in one transaction):
1. one fold per counter at a time (advisory lock; the loser returns -1);
2. by default only the **retired** partition (not the one writers use now) is folded, so writers never
   wait for it; `force => true` folds both;
3. `LOCK ... SHARE ROW EXCLUSIVE` waits for in-flight writers of that partition, then per-key sums are
   upserted into base **in key order**, then the partition's rows are removed (see 5);
4. the first lock wait (for in-flight writers) is bounded by `lock_wait` (default 2 s); on timeout the fold
   rolls back and returns -1;
5. **reclaim is always MVCC-safe.** Folded rows are removed with a plain `DELETE`. Earlier versions used
   `TRUNCATE`, which PostgreSQL documents as not MVCC-safe, and I had not tested the consequence: a
   `REPEATABLE READ` or `SERIALIZABLE` transaction whose snapshot predates a fold, and which has not yet read
   the delta partition, takes its lock after the `TRUNCATE` commits and sees the partition empty while still
   seeing the old base row. **Reproduced: such a reader got 100 where the answer is 150.** With `DELETE` the old
   snapshot still sees both the old base row and the not-yet-deleted deltas and reads 150 (`test/stress.sh`,
   check 5). A later version kept `TRUNCATE` as an opt-in `reclaim => 'truncate'`; the fourth review pointed out
   that an application cannot know no older snapshot exists anywhere in the database, so **that mode is removed
   from the API.** `bench/legacy/unsafe_fold.sql` has a benchmark-only copy, used to price the safe default. Cost of
   the default, measured with autovacuum on (8 clients, 500k keys): throughput unchanged (40.6k / 39.6k tps vs
   40.3k / 40.7k for `TRUNCATE`), **WAL per increment +14%** (291-293 B vs 251-260 B), data-page writes ~+10%.
   Fold under a reader that holds the view for 6 s finishes in under 100 ms and readers never stall (no strong
   lock is needed). The delta partitions get aggressive autovacuum settings because `DELETE` leaves dead rows.

The key-order sort matters: with hash-order upserts the fold wrote 3.9 GB on the I/O benchmark; sorted,
182 MB.

**Correctness does not depend on the clock.** Whatever partition a row is in, the fold locks before it
reads and removes the rows in the same transaction, so a row is either seen or waits. A skewed or jumping
clock only changes which partition counts as "retired", i.e. whether a writer may wait. The fold refuses to
run outside READ COMMITTED (a snapshot older than the lock would miss rows). Note `now()` is the
*transaction's* start time, so a long write transaction keeps writing to the partition of its start window and
makes folds of that partition wait for it (they give up after `lock_wait` and report -1); a long loader
therefore delays folding and lets a backlog build. Backlog is not bounded or reported by the code.

**Throughput (8 clients, PG 19.0):**

| scenario | UPDATE heap | delta + fold |
|---|---|---|
| 10 keys, autocommit | 40.1k tps, 115 B WAL/txn | 40.3k tps, 120 B |
| 500k keys, autocommit | 39.3k tps, 246 B | 39.4k tps, 261 B |
| 1 hot key, bump inside a 2 ms transaction, 8 clients | 251 tps | **2,249 tps** |
| same, 32 clients | 196 tps | **9,223 tps** |

Autocommit counters: no win in WAL or tps. Hot row in a longer transaction: 9x to 47x. Large key space:
~12x fewer data-page writes, all of it from the delta algorithm and none from the storage AM (7a). (The
table above was measured with `TRUNCATE` folds; the safe default adds ~14% WAL per increment, see item 5.)

**Operations.**
- Schedule `SELECT heapnd_counter_fold('hits')` every few seconds from pg_cron or any loop. Because a
  fold is one transaction, there is no "pending" state to recover after a crash: an interrupted fold
  rolls back completely.
- Reading the view costs O(pending deltas); fold often. A fold may leave up to one window of
  increments unfolded; they are still visible in the view.
- The fold deletes rows (WAL per row, dead tuples until autovacuum) so that old snapshots stay correct.
  A generation-numbered design (rows carry a monotonic generation, a watermark in the base row says which
  were applied, physical reclamation waits for the snapshot horizon) would give cheap AND safe reclaim and a
  bounded backlog; it adds 8 bytes per delta row and is not built.
- Increments are inserts, so `UPDATE hits SET v = v + 1` is unsupported. `value_type` is **smallint,
  integer or bigint only** (numeric/float would round silently through the bigint API and are rejected at
  create time). It is the type of ONE increment, stored compactly in the delta table, and a single
  increment that does not fit it is rejected on insert. Everything that adds increments up (fold, view,
  base total) is **bigint**: an earlier version cast the sum back to the value type, so three valid
  increments of 2,000,000,000 made an `integer` counter unreadable *and* unfoldable (found by a review,
  confirmed, fixed, covered by a test). **Arithmetic semantics:** signed 64-bit, negative increments allowed;
  the view and `heapnd_counter_get()` add exactly (numeric) and check only the final total, so increments that
  sum past bigint are still readable when the total fits (tested). **Since 1.3 the fold does the same**: it
  adds the pending deltas of all folded partitions per key in numeric and checks only the final value (base -1,
  pending +9223372036854775807 and +1 folds to 9223372036854775807; before 1.3 it failed with "bigint out of
  range" while the view showed the value). A value that really exceeds bigint makes the fold fail with a
  message naming the key and leaves the pending rows in place; the view cannot show that key either, so the
  counter has outgrown its type (it is not silently wrapped or dropped). Key type is free.
- Counter metadata is a registry table (`heapnd_counters`, dumped with the extension), not a comment, so
  editing the view's comment cannot break it. `heapnd_counter_drop(counter)` removes everything.
  The extension is now non-relocatable (it references its own schema explicitly).
- Hardening from the third review: generated names (`<name>_base`, `_delta`, `_delta_0/1`) are validated
  (a counter name over 55 bytes is rejected instead of being silently truncated to 63, which could make two
  counters collide); NULL arguments raise clear errors; every function except `create` runs with a pinned
  `search_path = pg_catalog, <extension schema>, pg_temp`; functions stay `SECURITY INVOKER` (not DEFINER).
  Fourth-review additions: `heapnd_counter_parts()` (used by every function) now checks that the registered
  base table is a table, the delta table is a partitioned table with exactly its two partitions, and the
  expected columns exist, so a counter whose tables were dropped or replaced is refused by fold and drop
  (tested); drop and fold take the same advisory lock (drop waits, fold reports -1); NULL `key`, `delta`,
  `keys`, `lock_wait` and `force`, and NULL *elements* of the arrays, raise clear errors (`deltas DEFAULT NULL`
  stays the "use 1" convention, so the functions are not STRICT); `lock_wait` must be positive, because
  PostgreSQL treats `lock_timeout = 0` as no timeout (it would wait forever). Fifth-review additions (1.3):
  a `lock_wait` below 1 ms is rounded **up** to 1 ms (it used to be converted to `0ms`, i.e. no timeout; found by
  a review, reproduced, `test/stress.sh` check 1b) and one above `lock_timeout`'s range (about 24 days) is
  rejected with a clear message; `lock_wait` applies to **each** lock request (one per folded partition), not to
  the whole call; the active window comes from `clock_timestamp()`, not the caller's transaction start (a
  long-running caller used to lock the partition writers were using); `heapnd_counter_parts()` also requires
  exactly the two partitions with the expected bounds in the counter's schema, list partitioning on `g`, equal key
  types, and a view that depends on both tables (a lookalike view or an extra partition is refused by fold, drop
  and `heapnd_counter_migrate()`); generated-name length uses `max_identifier_length`. Still not handled: renaming a
  counter's view or tables (clear "not a heapnd counter" error; a stale registry row stays until deleted), and
  writing to `*_base`/`*_delta` other than `INSERT INTO *_delta (k, d)`.
  Sixth-review additions (1.4): **partial-fold overflow** is now a distinct condition — when folding only the
  retired partition would push a key past bigint but the full pending total (both partitions) fits, the fold
  fails with a message that says so and advises `force => true` (it no longer claims the counter outgrew its
  type); the overflow diagnostic `LEFT JOIN`s the base table, so a key that exists only in the delta tables is
  named correctly (missing base row counts as 0). Exact aggregation is uniform: `sum(d::numeric)` in the view,
  `heapnd_counter_get()`, the fold and the diagnostics, so a backlog of smallint/integer increments cannot
  overflow the aggregate before the final value is checked (run `heapnd_counter_migrate()` once after upgrading
  so existing counters' views pick this up, as with 1.2 -> 1.3). `heapnd_counter_parts()` also requires base.v
  exactly bigint and base.k with its unique constraint, k/v/d/g still `NOT NULL`, delta.d an allowed integer
  type, partition key `g` smallint, matching k collations, and view columns `(k, v)` with v bigint, and it
  rejects triggers and row-level security — triggers checked in `pg_trigger` (exact; `pg_class.relhastriggers`
  is a hint that stays true after `DROP TRIGGER`), RLS via `relrowsecurity`/`relforcerowsecurity` (exact). It
  fails closed: an unsupported shape is refused, never folded (tested: trigger and RLS are rejected and the
  counter works again once removed). Fold and drop resolve and validate the counter's identity **after** taking
  the administrative advisory lock, serializing administrative operations; plain DDL by a privileged user
  outside these functions remains outside the supported-DDL contract. **Fold statistics and status:**
  `heapnd_counter_stats` records outcomes that RETURN (successful folds, busy, lock timeout — they persist on
  commit); outcomes that RAISE (partial overflow, true overflow) can never persist to a SQL table because the
  error necessarily aborts the surrounding (sub)transaction — the durable channel for those is the server log
  (a limitation of a SQL-only extension, no autonomous transactions). `heapnd_counter_status()` reports cheap
  catalog data (row counts are `pg_class.reltuples` estimates, marked; sizes exact; vacuum debt estimate from
  `pg_stat_user_tables.n_dead_tup`) plus the fold statistics; `heapnd_counter_status_exact()` does exact
  `count(*)` scans (potentially expensive) and reports which partition is retired (the two-partition schema has
  no absolute generation, so there is no "oldest pending generation"). **Duration contract:** `lock_wait`
  bounds each lock *acquisition*, not the total fold duration (a large backlog aggregates/spills unbounded),
  and table locks are held until the caller commits, so writers may be blocked after the fold returns if the
  caller keeps its transaction open — call the fold in a short transaction of its own. Backlog warning: the GUC
  `heapnd.counter_backlog_warn_rows` (-1 = disabled, default; >= 0) makes a fold that leaves more than that many
  pending delta rows raise `WARNING` (exact count of the delta parent after folding).
- **Permissions.** Functions are `SECURITY INVOKER`. An ordinary user needs `USAGE`/`CREATE` on the schema and
  `SELECT, INSERT, DELETE` on `heapnd_counters` (create inserts, every function reads, drop deletes). They then
  own what they create; another user is refused (`permission denied`, `must be owner`). Tested with
  non-superuser roles; no blanket grants on the registry or the base tables are needed or recommended.
  **Trust model, stated explicitly (fifth review):** the registry is extension-owned and gives no application
  role any right by default, so `heapnd_counter_create` by an ordinary role fails with `permission denied for
  table heapnd_counters` until an administrator grants `SELECT, INSERT, DELETE` on it (reproduced). Those grants let
  that role register or delete *any* counter name, so grant them only to roles you trust to administer counters.
  The functions run with the **caller's** privileges: folding a counter someone else owns runs that owner's
  triggers and RLS as you. Do not operate on counters you do not trust. Structure validation (above) catches
  drift, not malice. A designed owner/writer/reader/operator split with `SECURITY DEFINER` helpers is not built.
- **Upgrading (1.3).** `heapnd--1.2--1.3.sql` uses only `CREATE OR REPLACE FUNCTION`, and since the fifth review
  so does `heapnd--1.1--1.2.sql` for every function whose signature did not change: OIDs, grants, ownership and
  dependent objects survive, and a view calling `heapnd_counter_get()` no longer blocks the upgrade (it did: the
  script dropped and recreated every function). Only the 4-argument fold of the later 1.1 and the old record-
  returning `heapnd_stats()` are dropped, because their signature or result type changed. `test/upgrade.sh` now
  installs both published 1.1 scripts and the published 1.2 (commit `fa1a048`), puts a dependent view and a
  custom `EXECUTE` grant on `heapnd_counter_fold`, upgrades to the current version, and checks OIDs, grants, the
  view, counters and the function catalog against a fresh install. Upgrading 1.1 -> 1.3 runs both scripts.
  Original 1.1 -> 1.2 text follows. 1.1 was published twice with different contents (the original had a 3-argument `TRUNCATE`
  fold and no `heapnd_stats`; a later push changed it to a 4-argument fold and added `heapnd_stats`). Changing a
  released script was the mistake; the fix is version **1.2** (`heapnd--1.1--1.2.sql`), which drops every variant
  of the counter functions before recreating them and so upgrades either. `heapnd--1.1.sql` is again the original
  script and `1.1`/`1.2` install scripts are generated by `make`, so fresh installs and upgrades cannot differ
  (`test/upgrade.sh` installs both published variants, upgrades, checks counters keep working and diffs the
  function catalog against a fresh 1.2). Existing counters' views and delta-table autovacuum settings are
  ordinary user objects that PostgreSQL does not allow an extension script to replace, so run
  `SELECT heapnd_counter_migrate();` once after `ALTER EXTENSION heapnd UPDATE`; until then old counters keep
  working. The new C `heapnd_stats` function has its own symbol so that an old SQL declaration of the old
  shape fails with "could not find function" instead of crashing (it crashed an assertion build before).
- The fold sets `lock_timeout` transaction-locally and restores the caller's value before returning.
- Folds of one counter are serialized with `pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'),
  counter::oid::int)`. The review worried that casting the OID (uint32) to int wraps and collides; it
  does not: the cast is a bijection, and the two-int key space is separate from the common single-bigint one.
- The advisory lock is taken before the fold's inner subtransaction, so its lifecycle is the CALLER's
  transaction: a fold that gives up (`-1`) inside an explicit transaction that stays open keeps the lock
  until that transaction ends, and a competing fold keeps getting `-1` meanwhile. Autocommit, `ROLLBACK`,
  or `ROLLBACK TO` a savepoint from before the call releases it early. All four lifecycles are pinned by
  `test/review.py`. Call the fold in a short transaction of its own, as the examples do.
- Row layout: counter tables order their columns by type alignment (fixed-width, widest first, variable-length
  last), see section 13. Use column lists, not positional `INSERT`s, on `*_delta`.

## 9. Defects found and fixed while building this (so you can judge the test coverage)

| defect | how found | fix |
|---|---|---|
| my "tail-page contention" claim was backwards | measured wait events (section 6) | replaced by `Lock:extend` fix |
| first page-range version cut insert throughput 4x to 12x: an `lseek` per tuple, a buffer read per tuple, thousands of FSM probes per range | 200-row insert benchmark | per-transaction `nblocks`, free-space estimate, FSM-existence check |
| recycling stopped working on PG 17 (worked by luck on 19): backoff counted ranges, so a fruitless sweep during the initial load suppressed the sweep after VACUUM | same test failed on 17 only | vacuum-signature rescan + time throttle; clear the throttle on success (a second bug of the same kind) |
| two folds can deadlock: one holds base-row locks and wants the 2nd partition, the other holds that partition and wants the rows | reasoned, then reproduced with two sessions (`deadlock detected`) | one fold per counter (advisory lock) |
| partition names built as `<quoted table>_<n>` broke on names needing quotes | review | built with `%I` |
| placement test asserted a property that pre-extended ranges do not have | failed on 19 | restated: new rows land at or after the last page that held data |
| a queued `TRUNCATE` stalled readers (1,715 ms) and a steady reader stream could starve the fold | review claim, then measured | `NOWAIT` upgrade with `DELETE` fallback |
| counter metadata was a parsed comment string, `lock_timeout` leaked to the caller, `bigint` API with numeric/float value types | review, confirmed in code | registry table, restore, integer-only types |
| cursor array fixed at 8: 20 tables in one backend stranded a range per eviction (13x pages) | review claim, measured | configurable slots (64), slow-start ranges |
| ranges were silently ~3 pages: `ExtendBufferedRelBy` returns fewer pages under a low pin allowance | traced page growth per eviction | take the extension lock once, loop until full |
| `heapnd.cursor_slots` C initializer changed to 64 but the GUC boot value left at 16 | **assertion-enabled build** crashed every backend (`check_GUC_init`) | boot value fixed; a production build would have silently disagreed |
| `LogamCursor`: 352 bytes, 13 padding bytes, hot fields over several cache lines | `clang -fdump-record-layouts` | section 13 |
| integer counter wedged: sum of valid increments overflowed the value type in both the view and the fold | review claim, reproduced | bigint aggregation (section 8) |
| delta-counter fold used `TRUNCATE`: `REPEATABLE READ` reader with an older snapshot read 100 instead of 150 | third review (Critical); reproduced with two sessions | MVCC-safe `DELETE` default, `truncate` opt-in, regression check in `test/stress.sh` |
| cached block count stale after `ROLLBACK TO SAVEPOINT` (`could not read blocks 0..0`) | third review; reproduced with two sessions | subtransaction-abort callback invalidates cursors; stress check 6 |
| range could exceed `heapnd.extend_pages` by up to 50% | third review; `Assert` tripped under mixed concurrent extenders | size capped; assertion kept |
| float-to-`uint32` cast of `reltuples` (undefined for -1 / huge); FSM threshold of 100% could never match | third review, confirmed by reading | clamped |
| heap's old cached target block survived when heapnd offered no page, so heap did not use its tail fallback | third review, confirmed by reading | target cleared; no-hint counter |
| write accounting summed `pg_stat_io` writes but not `extend_bytes`: the churn "2x" is a tie once extension is counted | third review audit point; measured | benchmarks report both; claim withdrawn (7a) |
| counter benefit attributed to the AM: heap and heapnd delta tables are identical | third review (heap-delta vs heapnd-delta); measured | delta tables default to heap |
| generated counter names could be silently truncated at 63 bytes | third review, confirmed by reading | rejected over 55 bytes |
| benchmark WAL figure doubled for one variant with `autovacuum=on` | investigated: low-throughput runs spread the same checkpoint full-page images over fewer transactions, and autovacuum of the previous variant's table inflates a global LSN difference | benchmarks vacuum and quiesce between variants; read WAL/txn only from runs with comparable tps |
| `heapnd.dylib` built for PG 17 was installed into the PG 19 prefix (`Symbol not found: _LockBuffer`) | tests failed to create the extension | known: `make clean` between server versions (documented); not fixable inside PGXS |
| counter benchmarks silently failed to recreate a counter (registry row left behind) | missing result lines | cleanup goes through the registry |
| recycled page admitted on the strength of a stale FSM entry (a second backend filled a page to ~200 rows that "recycling" then reused) | fourth review; reproduced with two sessions and a forced collision | admission check against the policy threshold, FSM entry corrected, `stale_fsm_entries` |
| disabling recycling mid-session did not stop the cursor consuming its recycled run | fourth review; reproduced | policy generation bumped by every placement GUC change (and reverts) |
| non-toastable wide tuples: 50% placement misses, 134 pages for 120 rows | `heapnd_stats()` showed the miss rate | heap's large-tuple fit rule copied; estimate re-read after a wide tuple |
| a sweep that ran out of budget was treated as "nothing to recycle" and backed off, so COPY into a recyclable table recycled nothing and was 43-60% slower than heap | bulk benchmark (reviewer asked for native vs custom) | partial sweeps continue without backoff |
| every FSM probe past the FSM's end, and every `smgrexists()`, cost an `open()` | `sample` of the backend (open() was the top function, 34-60% of samples) | probes bounded by `relpages`; FSM existence cached; COPY 602 -> 384 ms |
| a sweep could not complete a run straddling its own start offset | test with one 32-page run was non-deterministic | sweeps run one revolution plus the run length |
| 1.1 re-published with different contents (3-argument `TRUNCATE` fold -> 4-argument fold + `heapnd_stats`) | fourth review | version 1.2 upgrading either, `test/upgrade.sh` |
| an extension script cannot replace counter views it did not create (`not a member of extension`) | `test/upgrade.sh` | `heapnd_counter_migrate()` |
| the new C `heapnd_stats` behind an old SQL declaration crashed an assertion build | `test/upgrade.sh` | new C symbol name, so the old declaration fails cleanly |
| a backend that inserted one row and exited stranded a 2-page range: 300 one-row connections -> 600 pages (heap 6) | fifth review (C1); measured | warm-up threshold `heapnd.warmup_kb` -> 6 pages |
| fold failed on a representable total (base -1, pending max + 1); `lock_wait` below 1 ms became "no timeout"; `now()` picked the partition | fifth review; each reproduced | version 1.3 (exact per-key numeric, rounding, `clock_timestamp()`) |
| the 1.2 upgrade dropped every counter function, so a view calling one blocked it and OIDs/grants were lost | fifth review | `CREATE OR REPLACE` for unchanged signatures; `test/upgrade.sh` with real published scripts |
| a cancelled index build made the expected regression output a coin flip; `test/compat.sh` printed OK for failures | fifth review | deterministic cancellation; asserted outcomes, scratch databases |
| my own tests: a session that populated a table still held a cursor on its tail, so "recycled" checks passed vacuously | tests that should have failed before the fix | each step runs in a fresh connection |

Stress that now passes on 17.5 and 19.0: 12 writers inserting 20 rows per transaction against
concurrent `DELETE`+`VACUUM` (tail truncation), `TRUNCATE` and `VACUUM FULL` (stale cursors): 0 errors, sequential
and index counts equal; 6 writers plus batch writers against two unforced, one forced and one reader of a
counter: exact sum, readers never saw it decrease; `kill -9` recovery with recycled pages, new pages and
updates: identical; `CREATE INDEX CONCURRENTLY` / `REINDEX CONCURRENTLY` under load; a parallel index build.

## 10. Known limits

1. **Random deletes and updates**: use heap (section 7).
2. **UPDATE** is heap's `heap_update`. A non-HOT update can land on a page through heap's FSM logic, and the
   old version's `xmax` stamp dirties the old page. Use delta counters for counters.
3. **Hint bits and freezing** dirty every page again after the load. Measured, section 12: they are **two
   thirds** of an insert-only table's data-page writes, and placement cannot touch them.
4. **Not tested:** Linux and `io_method=io_uring`; filesystem discard/TRIM and hole punching and their
   interaction with range extension and `TRUNCATE`; NVMe SMART / NAND-write counters; any device but this
   laptop SSD. Section 16 covers what *was* checked (`fsync=on`, `autovacuum=on`, `io_method`, `io_combine_limit`,
   device-level `iostat`) and where the macOS platform limits it.
   `TRUNCATE` and `DROP` release space to the filesystem; whether that issues discards depends on the
   filesystem and mount options, which I did not inspect.
5. An exiting backend can leave up to `extend_pages` unused pages per table until VACUUM reclaims them
   (a backend that wrote less than `heapnd.warmup_kb` leaves none; slow start means a new cursor holds 2 pages,
   not 32). VACUUM records those empty pages in the FSM, so they are reused afterwards, but an insert-only table
   waits for autovacuum's insert threshold and trailing truncation takes only a contiguous empty suffix. There is
   no per-relation growth budget and no report of growth versus reusable space.
   Abandoned pages never enter WAL, so a physical replica or PITR copy can be smaller than the primary by
   up to the abandoned-range slack (32-188 KB measured after burst inserts; `test/qualify.sh` asserts the
   bound). Content is identical; the difference stays within that slack.
   Worst case is multiplicative: 500 backends each abandoning 64 pages on each of 10 tables is about
   2.4 GiB of relation space (1.2 GiB at the default 32), and partitioned tables with many active partitions
   multiply it again. Separating logical reservation from physical extension would remove it but needs a
   PostgreSQL core change; not built. File extension itself is also real I/O where it zero-fills (7a).
   Ranges are advisory, not exclusive reservations (section 4), and recycling does not scale to very large
   relations (section 4, FSM sweep).
6. A tuple larger than the room left on a cursor page skips that page's remainder. Fit is estimated with the
   tuple size capped at the TOAST threshold (~2 kB), which is not a guarantee: a wide tuple of non-toastable
   columns stays above it, and a compressed or out-of-line value can shrink it. An optimistic estimate makes
   heap put the tuple on another page (now counted as a placement miss, and the page is re-read); heap never
   overfills a page.
   `COPY ... (FREEZE)`, `CREATE TABLE AS` and materialized views: COPY FREEZE is verified (the frozen load in
   section 12 ran on heapnd with no later rewrites); CTAS and matview refresh insert row by row through
   `tuple_insert` with a BulkInsertState, which heapnd deliberately leaves to heap (no range placement;
   pinned by a regression test, `test/regression/sql/heapnd.sql`).
7. Version dependence: the `rd_tableam` swap and the `heap_getnext` guard are not a public contract.
   Re-run `make installcheck` on each major version. The build now refuses PostgreSQL older than 17 and
   warns on 18 (the suites pass on 18.7 here and on the reviewer's 18.4, section 14f; the warning stays as
   a support marker until 18 is in CI). An upstream heap-format compatibility capability would remove the swap.
8. Several backends can pick the same recycled run (one run per backend is the goal, not a guarantee).
   That only shares page locks; it is correct.
9. **Diagnostic extensions** (PG 19.0, `test/compat.sh`): `amcheck` B-tree checks, `pageinspect` and all of
   `pg_visibility` work on a heapnd table; **`verify_heapam`, `pgstattuple` and `pgstattuple_approx` fail with
   "only heap AM is supported"** because they check the access method's identity. `pg_repack` and
   `pg_squeeze` were not tested; `pg_upgrade --link` across 17.12 -> 18.7 -> 19.0 with heapnd tables and
   counters passes in `test/qualify.sh`.
10. **Linux extension behaviour is unmeasured and depends on heapnd's own sizes**: `md.c` takes the
   `posix_fallocate` path only for extensions of more than 8 blocks per call, so the 2/4/8-page ranges and any
   pin-limited pieces write zeros even on Linux (section 4). The `extension_calls_*` counters are there to
   measure it; strace/eBPF on Linux ext4/XFS is the unanswered question.
11. **Operating it.** All control is by GUC, which means roles and databases can be opted in or out without
   touching tables: `ALTER ROLE etl SET heapnd.extend_pages = 1` (no ranges), `ALTER DATABASE d SET
   heapnd.warmup_kb = 1023`, and `ALTER SYSTEM SET heapnd.reuse_free_space = on; SELECT pg_reload_conf();` is a
   fleet-wide kill switch that sessions pick up on their next insert (placement reverts to plain heap; the cloned
   AM, TOAST choice and index-build wrappers stay). Pooled sessions keep any `SET` the previous client made; use
   `RESET ALL`/`DISCARD ALL` in the pooler. There is no per-table opt-out except choosing `USING heap`.
12. **Qualification covered by `test/qualify.sh`** (throwaway clusters; PG 17.12/18.7/19.0 on Linux x86-64,
   assert builds): physical streaming replication and promotion, base backup + PITR to a restore point,
   `pg_dump`/restore (the counter registry is `pg_extension_config_dump`'d, so counters keep working after a
   logical restore), `pg_upgrade --link` 17 -> 18 -> 19, crash recovery (kill -9; recovery replays exactly
   the committed prefix), two-phase commit across a crash (prepared inserts and counter adds survive and
   commit/rollback correctly), cancellation during inserts and relation extension (30 cancels under load;
   no corruption, no PANIC), a >1 GB relation crossing the segment boundary (page reads on both sides,
   index build, delete/recycle/insert), 150 concurrent backends on one table (no failures; abandoned-page
   slack measured 1.63x, bounded well under the worst case of item 5), serializable write-skew through the
   heapnd insert path (exactly one writer commits), and ENOSPC — a full data volume errors the statement and
   the server resumes after space is freed, a full WAL volume PANICs and crash-loops until space is freed
   (both on small loop-mounted ext4 volumes). **Still not covered:** logical replication/decoding of heapnd
   tables, hosted platforms, and any device-level endurance measurement (media bytes; section 16a measures
   host bytes only). PG 17.5 and 19.0 are exercised by the suites; 17.2 and 18.4 were exercised by the
   reviewer, and the suites have since also passed on 17.12 and 18.7.
13. Not implemented, by design of this prototype: table-specific policy (no table AM reloptions in 17/19;
   everything is a session GUC), adaptive policy selection, hot/cold lifetime classes, HOT-aware placement,
   extent-aware VACUUM and writeback, device placement hints (FDP/ZNS), per-table and per-extent
   observability views (only the per-backend `heapnd_stats()`), differential testing against heap, replication
   and recovery fault-injection suites. The review's roadmap for these is credible; none of it is built.

## 11. Build, test, use

```sh
make PG_CONFIG=/path/to/pg_config && make install PG_CONFIG=/path/to/pg_config
make installcheck PG_CONFIG=/path/to/pg_config      # against a running server; run `make clean` between server versions
test/stress.sh      # (scratch database) self-checking two-session and concurrency tests (exit 1 on failure): lock_timeout, exact sums,
                    # fold vs readers, stale cursors, REPEATABLE READ snapshot safety, savepoint rollback
test/upgrade.sh     # installs the published 1.1 (two variants) and 1.2 scripts from git history, with a dependent view
                    # and a grant, upgrades to the current version, checks counters, OIDs, grants, function catalog
test/compat.sh      # asserts which PostgreSQL diagnostic extensions work on a heapnd table (skips are counted, not passed)
test/review.py DB   # (scratch database) focused evidence probes: advisory-lock lifecycles after a failed fold,
                    # fold arithmetic at the bigint edge, registry validation, upgrade with a dependent view,
                    # ordinary-role provisioning (needs a superuser)
test/review-ingest.sql / test/review-retention.sql
                    # WAL/checkpoint measurement fixtures for a disposable cluster
test/qualify.sh     # throwaway clusters, no running server needed: streaming replication + promotion, base
                    # backup + PITR, pg_dump/restore, pg_upgrade --link across PG_CONFIGS, crash recovery
                    # (kill -9), 2PC across a crash, cancellation under load, >1GB segment crossing,
                    # 150-backend growth, serializable write-skew, ENOSPC on data and WAL volumes
                    # (loop-mounted ext4 via udisks; the enospc area is skipped without udisksctl/debugfs).
                    # PG_CONFIGS="...17... ...18... ...19..." test/qualify.sh [area]...
```

The complete install scripts after 1.0 are generated in [extension/](extension/)
by PGXS from the numbered upgrade scripts. Edit the inputs and add another
version for published changes. A server-version
change needs `make clean` first: a library built for one major version loads into another only to fail at
`dlopen` (it happened here).

```sql
CREATE EXTENSION heapnd;
CREATE TABLE events (ts timestamptz, payload jsonb) USING heapnd;   -- or SET default_table_access_method = heapnd

SELECT heapnd_counter_create('hits');                 -- bigint key/value, heap tables, 10 s window
INSERT INTO hits_delta (k, d) VALUES (42, 1);
SELECT heapnd_counter_add_many('hits', ARRAY[1,2,3]::bigint[]);
SELECT * FROM hits;
SELECT heapnd_counter_fold('hits');                   -- schedule this every few seconds; always MVCC-safe
SELECT * FROM heapnd_stats();                         -- this backend's placement counters, as (name, value) rows
SELECT heapnd_counter_migrate();                      -- once, after ALTER EXTENSION heapnd UPDATE from 1.1
SET heapnd.warmup_kb = 64;                            -- default; tuples a backend places like heap before ranges start
```

On macOS, if the SDK path recorded in `pg_config` no longer exists, add `PG_SYSROOT=$(xcrun --show-sdk-path)`.

Benchmarks (all need a running server; I/O ones need `autovacuum=off` and a small `shared_buffers`):
`bench/legacy/baseline.sh` (what each part of heapnd contributes to insert throughput), `bench/legacy/bulk.sh` (COPY policies),
`bench/legacy/ttl.sh` (bloat vs I/O; `GRID=1` sweeps the recycling parameters), `bench/legacy/insert_scale.sh` (contention and
wait events), `bench/legacy/io.sh` (data-page writes), `bench/legacy/hintbits.sh` (post-load rewrites), `bench/legacy/counter.sh`,
`bench/legacy/hotrow.sh`, `bench/legacy/churn_diag.sh` (variance diagnostics), `bench/legacy/churn.sh` (WAL),
`bench/device/device.sh` (host device writes on a target partition vs WAL/pg_stat_io; section 16a),
`bench/legacy/unsafe_fold.sql` (benchmark-only TRUNCATE fold; not part of the extension).
The benchmarks drop fixed-name tables and the I/O ones reset GLOBAL statistics (`pg_stat_reset_shared`),
so they refuse to run unless you confirm the target is disposable: `HEAPND_BENCH_UNSAFE=1 bench/legacy/ttl.sh`.

## 12. Hint bits and freezing: where the other writes come from (`bench/legacy/hintbits.sh`)

The question that decides whether Phase 3 is worth building: for an insert-only table, how much write
volume comes from placement, and how much from what happens *after* the load? PG 19.0, data checksums on
(so hint-bit writes are also WAL-logged as full-page images), 600k rows = an 81 MB table, CHECKPOINT after
each phase, autovacuum off:

| phase | data pages written | WAL |
|---|---|---|
| P1 load | 81 MB | 96 MB |
| P2 first read (hint bits) | **81 MB** | 82 MB |
| P3 `VACUUM` | 0 MB | 0 MB |
| P4 `VACUUM (FREEZE)` | **81 MB** | 81 MB |
| *frozen load*: `COPY ... (FREEZE)` into a table created in the same transaction | 81 MB (all phases) | 69 MB |

- A normal insert-only table is written **three times** (load, hint bits, freeze): two thirds of its
  data-page writes happen after the load. Heap gives the identical profile for the regular path, so this is
  PostgreSQL's cost, not heapnd's, and no placement policy touches it.
- A frozen load writes each page once and leaves nothing for the first read, `VACUUM` or `VACUUM FREEZE`
  to rewrite. For time-partitioned logs: create the partition, `COPY ... (FREEZE)` into it in the same
  transaction, then attach it. That is the single biggest write reduction found in this project for
  insert-only data, and it needs no new code.
- P3 (`VACUUM`) wrote nothing on this build; I did not investigate why (all-visible was apparently
  already set), so do not assume the same on other versions.
- Consequence for Phase 3: `COPY ... (FREEZE)` removes this cost only for bulk loads into a *new* table or
  partition. Ordinary transactional ingestion into existing relations cannot use it and pays all three
  writes, so this experiment shows a large opportunity for ordinary inserts as much as it weakens the case
  for a new storage format. The three-write pattern is also not a constant: the experiment forces a
  checkpoint between phases, and with normal checkpoint timing some of the writes combine. An extent must
  not be treated as frozen merely because its inserting transactions committed: older snapshots and the
  visibility horizon still matter. Cheaper steps than Phase 3 (sealing append extents, grouping maintenance
  per extent) are plausible and unbuilt.
  Without checksums the hint-bit WAL disappears **only if `wal_log_hints` is also off** (either setting
  logs hint-bit page changes; this cluster had checksums on and `wal_log_hints` off), and the data-page half
  never disappears (not measured here).

## 13. Alignment audit (CPU words, cache lines, SSD)

Checked with `clang -fdump-record-layouts`, `pg_controldata`, `stat`/`diskutil` and by inspecting file sizes.

**In memory.** `LogamCursor` was `sizeof = 352`: three bools scattered at offsets 0/20/28 (13 padding bytes),
the per-tuple fields spread from offset 4 to 352, and elements not cache-line sized; the array came from
`palloc` (8-byte aligned). Now: 8-byte member first, every per-tuple field in bytes 0..55, bools packed,
cold sweep state starting at the natural 8-byte boundary (56), `HEAPND_LIST_MAX = 64` so
`sizeof = 384` = 3 x `PG_CACHE_LINE_SIZE` (128), allocated with `MemoryContextAllocAligned`. Compile-time
`StaticAssertDecl`s fail the build if the layout regresses. The other statics are naturally aligned scalars;
I did not restructure them because there is no measurable gain. No throughput change from the re-layout
(18.6k vs 14.2k tps unchanged within noise): it removes waste and fixes the invariant, it is not a speedup.

**Row layout of tables heapnd creates.** PostgreSQL pads each column to its type's alignment. Delta rows
`(k int, d bigint, g smallint)` wasted 4 bytes per row: **1,274 pages vs 1,082 (-15%)** for 200k rows when
ordered `(d, k, g)`. `heapnd_counter_create` now orders columns by alignment (fixed-width widest first,
variable-length last: bigint `k,d,g`; int `d,k,g`; text `d,g,k`). The default bigint counter has no padding
to remove. Row data is `MAXALIGN` (8) aligned by heap itself; heapnd does not change that.

**On disk.**
- Pages are 8,192 bytes, exactly 2 x the 4,096-byte APFS allocation block, so every page starts on a 4 kB
  boundary. Segments are 131,072 pages (1 GiB); WAL blocks 8 kB, WAL segments 16 MiB. All powers of two.
- heapnd attempts to maximize page utilization subject to tuple size and fillfactor, filling selected pages in block order, so a page written is mostly a page of useful data.
- **Optional, off by default (`heapnd.align_ranges`).** When on, page ranges end on a boundary equal to their own
  size (2, 4, 8, 16, 32 pages = 16 kB to 256 kB) so successive ranges start aligned, and recycled runs start on
  an even block (16 kB). Measured with it on: relation growth 2 -> 4 -> 8 -> 16 -> 32 pages, files a whole
  number of pages. The fourth review asked for it to be optional because it makes range sizes variable and no
  benefit has been shown; in the TTL grid it made **no difference** (555 MB total I/O vs 553 with it off).
  It stays off unless a device-level measurement shows a reason.
- **Not demonstrable here:** that this helps the device. Whether 16 kB / 256 kB alignment matters depends on
  the drive's NAND page and erase-block size, which the OS does not expose, and the FTL remaps logical
  blocks internally. This is alignment by construction, not a measured wear or write-amplification gain.

## 14. Review response

A reviewer's list of concerns, checked against the code before acting on any of it:

| claim | verdict |
|---|---|
| `Oid` -> `int` advisory key wraps and collides | **wrong**: the cast is a bijection; no change |
| `ExecFetchSlotHeapTuple` runs even when placement is inactive | **wrong**: all three insert paths test `heapnd_placement_active()` first; for heap-format slots the call is shared with heap's own and does not copy |
| `RelationGetNumberOfBlocks` per tuple / cursor thrash | partly: it is once per transaction; the fixed 8 slots did thrash badly (13x), now fixed |
| `COMMENT`-string metadata is fragile | **true**, fixed (registry table) |
| `lock_timeout` leaks to the caller | **true**, fixed (restored) |
| `bigint` casts with other value types | **true**, fixed (integer types only, rejected otherwise) |
| busy readers can starve / stall the fold (`TRUNCATE`) | **true and worse than stated** (1,715 ms reader stall measured), fixed with `NOWAIT` + `DELETE` fallback |
| search_path makes `to_regclass(base)` fragile | **mostly wrong**: names come from the view's own schema; the comment part was real |
| `rd_tableam` swap needs a re-entrancy guard / helper | cannot be done properly: heap's guard is an identity check, so only an `Assert` is possible; nested dispatch cannot reach heapnd's wrapper during the window |
| subtransaction + advisory lock interaction | not a defect: the xact lock belongs to the outer transaction and is correctly held across the inner block |
| PG 18 unverified | **true**, still unverified: no PG 18 source here (would need a download) |
| fsync=off, one laptop SSD, autovacuum off, no `io_combine_limit`/AIO/discard tests | **true**, still open (section 10, item 4) |
| measure hint bits/freezing before Phase 3 | done (section 12) |

### 14b. Second review

| claim | verdict |
|---|---|
| `lock_timeout` is not restored when the fold gives up on a lock | **wrong, tested**: the `set_config` runs inside the subtransaction the exception handler rolls back, so the caller's value is back (`test/stress.sh`, check 1) |
| `heapnd_counter_add`/`get` hardcode `bigint`; sums can overflow smaller types | **real, and worse than stated**: the sum overflow made the counter unreadable and unfoldable. Fixed: bigint aggregation, tested. The per-increment `bigint` parameter stays; an oversized single increment is rejected loudly |
| `add_many` unchecked on empty arrays / type mismatches / concurrent drop | **mostly wrong**: an empty batch is a tested no-op, a mismatched key type errors on insert, and a concurrently dropped base table is caught and reported as "not a heapnd counter" |
| `PGC_BACKEND` semantics need documenting and testing | fair: now tested (`SET` is rejected in a session) and documented as read at connection start |
| `guard < 4` / sparse pages handed out one at a time | accurate description of intended behaviour, not a defect (the guard bounds the loop; pages skipped as full are not revisited) |
| add an explicit `heapnd--1.1.sql` | the file existed, but it was a hand-concatenated copy, which *can* drift: the Makefile now generates it from `heapnd--1.0.sql` + `heapnd--1.0--1.1.sql` |
| run real-world I/O validation | done as far as this platform allows (section 16), still open on Linux/NVMe |

### 14c. Third review (`analysis.txt`): verdicts, with what was reproduced

That review was a static read of the source. Its concrete claims were checked by running them; its roadmap
(EFSM, FDP, extent classes, adaptive policy, LSM engine) is architecture advice and is addressed in sections 4,
10 and 15, not implemented.

| claim | verdict |
|---|---|
| **4.1 `TRUNCATE` breaks snapshot consistency (Critical)** | **True, reproduced**: `REPEATABLE READ` reader got 100, correct 150. Default fold is now MVCC-safe; `truncate` is opt-in |
| **3.2 cached block count stale after savepoint rollback** | **True, reproduced**: `could not read blocks 0..0 ... read only 0 of 8192 bytes`. Fixed with a subtransaction-abort callback |
| **3.4 range can exceed the configured maximum** | **True**: an `Assert` tripped under mixed concurrent extenders (it needs unaligned relation lengths, so single-writer tests never hit it). Fixed |
| **20 write accounting excludes relation extension** | **True and it changes a conclusion**: the churn "2x" is a tie (108 vs 108 MB) once `extend_bytes` is counted; withdrawn (7a). TTL conclusions survive |
| **21 separate the counter algorithm from the AM** | **True**: heap and heapnd delta tables are indistinguishable (365 vs 366 MB). The benefit is algorithmic; delta tables default to heap |
| 3.9 `reltuples` float cast; FSM threshold can never match; stale heap target | true, fixed (clamps; target cleared) |
| 3.6 estimate not conservative; no post-insert feedback | partly: the estimate can be optimistic (heap never overfills). Feedback and a miss counter added |
| 4.5 intermediate arithmetic can overflow even if the total fits | true for the view/`get` (fixed: exact numeric, one final check); the fold's per-key generation sum must still fit bigint (documented) |
| 4.6 lifecycle: long names, NULLs, unqualified calls | long names (silent 63-byte truncation) and NULLs fixed; `search_path` pinned; rename and direct-write handling not done |
| 25 stale text claims inserts "always go to the relation tail" | true, fixed (extension and AM descriptions); version guards and header dependency added |
| 12 wal_log_hints wording; Phase 3 conclusion too strong | fair, wording corrected (section 12) |
| 5 "read-modify-write in the FTL" oversimplified | fair, corrected (section 1) |
| 3.1 ranges are not exclusive reservations | true and documented as advisory (section 4); a shared directory is not built |
| 3.3 FSM recycling does not scale | true, quantified (section 4); not fixed |
| 3.5 pre-extension strands space / extra writes | true, quantified (section 10); a core change is needed to fix it properly |
| 3.7 bulk insert splits batches | by design to follow the cursor; COPY FREEZE verified; CTAS/matview bypass |
| 3.8 `rd_tableam` swap is fragile | agreed, unchanged (needs an upstream change) |
| 4.2 `now()` is transaction start; lifecycle and backlog | true: documented (section 8); generation-numbered design described, not built |
| 4.3 / 4.4 reads O(pending); fold unbounded | true, already documented; no execution budget or bounded folding built |
| 4.7 split the counters into their own extension | reasonable, not done; they now work on heap |
| 24 correctness suite too thin (row counts can cancel out) | true: differential testing against heap, recovery/replication fault injection are not built |
| 23 / 22 Linux + NVMe validation, steady-state, device WAF | not done; no NAND counter is available here and I did not claim one |
| 26 observability views | only per-backend `heapnd_stats()` exists |

### 14d. Fourth review (`analysis.txt`): verdicts

This review kept the scope to an extension (no core patch, no shared allocator, no new storage format). As
before, each concrete claim was run before being fixed.

| claim | verdict |
|---|---|
| **4 page recycling does not enforce its own policy** | **True, reproduced** (10 rows landed on a page another backend had filled). Admission check added (section 4) |
| 5.2 runs crossing sweep boundaries are lost; 5.3 a full sparse list stops the scan | true; unfinished runs carry over, a full list no longer stops the search, and a sweep completes a run straddling its start |
| 5.1 use `GetPageWithFreeSpace` to find a start | not built: once probes were bounded to what the FSM knows and partial sweeps continued, sweep cost stopped mattering at the sizes tested (up to ~74k pages); untested at 100 GiB+ |
| 5.4 optional heap-FSM fallback | built as `heapnd.fsm_fallback`, measured (TTL: worse than recycling, better than append-only, section 7) |
| **6 cursors ignore GUC changes** | **True, reproduced**; policy generation, including reverts after savepoint rollback (tested) |
| 7 estimate can be optimistic on a "hit"; 7.1 bulk stats count only the first tuple | true; wide-tuple refresh and per-row bulk statistics added |
| 8 external extension lock may lengthen the hold; benchmark three variants, p99 | **not done**: only the current strategy exists plus the `extension_calls_*` histogram; no p99 measurement |
| 8.1 idle reset of range size | built (`heapnd.idle_reset_ms`, tested) |
| 9 alignment should be optional | built, **off by default**; no measurable difference (section 13) |
| 10 allow native heap batching for COPY | built (`heapnd.bulk_policy`) and measured (section 6a): equal for fresh COPY; only `range`/`heap` recycle |
| 11 large tuples / fillfactor use heap's formula | true; heap's rule copied; tested over 5 widths x 4 fillfactors x plain/compressible: all within one range of heap |
| 12 invalidate after shrinkage; compare the whole locator | done |
| 13 reltuples cast fine; the VACUUM comment is inaccurate | true; comment rewritten (heuristic) |
| 14 keep the `rd_tableam` swap, test it | agreed; tests added for expression/partial indexes, an error in an index expression, cancellation |
| 14.1 diagnostic extensions | tested on 19.0: amcheck B-tree, pageinspect, pg_visibility work; `verify_heapam` and `pgstattuple` do not (section 10) |
| 15 do not expand the counters | agreed |
| **16 remove the TRUNCATE mode from the API** | agreed and done; benchmark-only copy in `bench/legacy/unsafe_fold.sql` |
| **17 upgrade compatibility broken** | **True, and 1.1 had been published twice with different contents**; version 1.2 upgrades both (tested), plus `heapnd_counter_migrate()` |
| 18 counter arithmetic only partly corrected | accepted as documented: the view and `get` add exactly; the fold's per-key generation sum must fit bigint. `sum(d::numeric)` would change nothing in behaviour (sum of bigint is already numeric) |
| 19 NULL handling incomplete; `lock_wait = 0` disables the timeout | true: all listed inputs validated; non-positive `lock_wait` rejected |
| 20 lifecycle: structure checks, shared drop/fold lock, permissions | done and tested (including non-superusers); renaming a counter is still unsupported |
| 21 Linux fallocate behaviour and the >8-block threshold | **confirmed in `md.c`** (17.5 and 19.0); histogram counters added; Linux itself still unmeasured |
| 22 full-lifecycle comparisons over hundreds of cycles | not done (12-cycle runs only) |
| 23 benchmark smaller recycling runs and sparse thresholds | done (grid, section 7): run length 4-32 is a wash for TTL; defaults kept |
| 24 documented policy profiles | section 2 |
| 25 BRIN interaction | not done |
| 26 more counters, reset function, fix the sweep counter | done (33 counters, `heapnd_stats_reset()`, sweeps counted only when they probe) |
| 27/28 controlled baseline A-F | done (section 6a) |
| 29 Linux/ext4/XFS matrix | not done |
| 30 targeted tests | added: admission, GUC changes and reverts, wide tuples, bulk counters and policies, COPY FREEZE, `rd_tableam` error and cancel paths, idle reset, `fsm_fallback`, differential comparison against heap, lifecycle, permissions, upgrade. **Not done:** ENOSPC during extension, cancel during range extension, replication |
| 31 `DATA_built` | done |
| 32 documentation overstates | corrected throughout ("private" ranges, "strictly in block order", "filled to 100%", "conservative", the `100/pct` bound, "metadata-only on Linux") |

### 14e. Fifth review (`analysis-01.md`, "Production readiness assessment"): verdicts

The review's decision is "keep heapnd in research; qualify each major separately", with a 20% host-byte
reduction gate for any SSD claim, and I agree with it: nothing in this repository measures NAND writes. Scope
stayed extension-only. Each concrete claim was run before being changed; the roadmap parts (device
experiments, FDP/ZNS, a log-structured format, a core write-back scheduler) are design advice that this
repository does not implement. The review also says three of its C findings were fixed by commit de77e9a
before I started; I verified each against the current tree.

| claim | verdict |
|---|---|
| **C1 the default space policy can grow without bound under backend churn** | **True for short-lived backends, measured**: 300 connections inserting one row grew a table to 600 pages (heap: 6) because every new cursor extended a 2-page range. Fixed by the warm-up threshold (`heapnd.warmup_kb`, section 4): 6 pages. The review's worst case (500 backends x 31 pages) is arithmetic for backends that each filled several ranges; slow start and idle reset bound the normal case. **Not built:** per-relation growth budgets, growth-versus-reusable-space reporting, "automatic fallback before space pressure". Operator controls (roles, databases, kill switch) documented and the reload kill switch verified on an open session (section 10) |
| C2 a per-sweep probe ceiling is not a foreground-work ceiling | partly true. The sweep had no interrupt check, so a cancel waited for up to 4,096 probes: `CHECK_FOR_INTERRUPTS()` every 256 probes added (cursor state is only committed after the loop). **Not built:** a time budget, relation-level throttling, jitter, cache-cold multi-TiB measurements |
| **C3 `admitted_blk` is zero after `memset`, so block 0 can skip the admission check** | **True** (source), fixed in de77e9a (cursor creation, relation reset, policy reset, shrink and every new range set it to `InvalidBlockNumber`); the regression test, "stale FSM entry for block zero", passes here on 17.5 and 19.0 |
| **C4 the retry guard never tries its last acquired range** | **True**, fixed in de77e9a (an existing range plus up to four acquired ranges are all tried). Separate counters for acquisition/admission/attempt/consumption: not built |
| C5 the extension lock is held across several allocations; test ENOSPC, segments, low buffers, cancellation | accepted as unqualified, unchanged. Not run: ENOSPC part-way through a range, segment crossing, cancellation during extension. Temp relations and the normal path are tested |
| C6 cursor lifecycle needs adversarial coverage | partly added: temporary relations, `VACUUM FULL`, `CLUSTER`, `SET ACCESS METHOD` heap <-> heapnd with TOAST, partition attach/detach, parallel/TID-range/bitmap/sample scans (`test/regression/sql/heapnd.sql`, all correct). **Not tested:** prepared transactions, OID reuse, tablespace moves, many-backend eviction |
| C7 range COPY may duplicate tuple sizing and add overhead | not benchmarked further; `bulk_policy = native` exists and equals `range` on fresh loads (section 6a) |
| **C8 fallback clears a caller's `TABLE_INSERT_SKIP_FSM`** | **True**, fixed in de77e9a (the caller's `options` pass through). `reuse_free_space = on` leaves the cloned AM, TOAST choice and index wrappers in place, as stated |
| C9 the `rd_tableam` swap and layout assertions | agreed (section 10, item 7). Both majors compile clean with `-Wall -Wextra -Werror` here; PG 18: suites pass on 18.7 here and on the reviewer's 18.4 (section 14f) |
| C10 heap-compatible tooling needs a contract | `verify_heapam`, `pgstattuple`, `pgstattuple_approx` still refuse (documented); `test/compat.sh` now **asserts** the expected outcome of each tool instead of printing OK for anything without "ERROR" |
| C11 per-backend counters cannot answer fleet questions | true; unchanged (`heapnd_stats()` is per backend, resets with the connection) |
| **Fold arithmetic (P0)** | **True, reproduced**: base -1 with pending +9223372036854775807 and +1 in one partition failed with "bigint out of range" while the view showed 9223372036854775807. The cross-partition case is order-dependent. Version 1.3 adds up per key in numeric over all folded partitions and checks the final value; a real overflow names the key and leaves the rows. My earlier note that `sum(d::numeric)` "would change nothing" was wrong for this case |
| **Registry identity and DDL drift (P0)** | partly true, reproduced: an extra partition, a replaced view and a partition with other bounds were accepted. `heapnd_counter_parts()` now checks exact partitions, bounds, schema, list partitioning on `g`, key types and that the view depends on both tables; migrate uses it. Still true: a lookalike built on the same tables passes, renamed counters leave stale registry rows, concurrent DDL is not serialized |
| **Permissions and tenancy (P0)** | reproduced (`permission denied for table heapnd_counters` for an ordinary role). Behaviour kept; the trust model is now written down (section 8) instead of an owner/writer/operator redesign. The advisory lock after a failed fold is subtler than either side said: it survives a caught lock timeout while the caller's transaction stays open (a competing fold keeps getting `-1`), and is released early only by autocommit, `ROLLBACK`, or `ROLLBACK TO` a savepoint from before the call. All four lifecycles pinned by `test/review.py`; documented in section 8 |
| **Lock-wait holes (P1)** | **True, reproduced**: `100 microseconds` became `0ms` (timeout off) and 30 days was a raw GUC error; fixed (round up to 1 ms, explicit range error; `test/stress.sh` 1b). `now()` following transaction start: true, now `clock_timestamp()`. Per-lock (not total) timeout: documented. Fold in a short dedicated transaction and epoch handover: not built |
| unbounded read/fold work; API edge cases | true and unchanged except `max_identifier_length` and a NULL current schema; bounded folding, key coercion and chunked batch APIs are not built |
| **Upgrade drops functions (P0 for upgrades)** | **True, reproduced** in principle (PostgreSQL refuses to drop a function a view depends on): 1.1 -> 1.2 now replaces unchanged functions in place and 1.2 -> 1.3 only replaces. `test/upgrade.sh` installs the real published scripts from git history (both 1.1 variants and 1.2), with a dependent view and a custom grant, and compares OIDs, grants and the function catalog. Published artifacts are identified by commit, not checksum. One substitution is made in the historical fixtures: the removed C symbol `heapnd_stats` is renamed to `heapnd_stats_rows`, because the new library no longer exports it and the old declaration could not be created otherwise; the fixtures are otherwise the published texts |
| regression test cannot pass if the 1 ms timeout cancels the index build | **True**: the expected file contained one outcome of a race. Now a deliberately slow immutable expression always cancels mid-build, and the test checks no index is left |
| `test/compat.sh` labels failures OK and can return nonzero spuriously | **True**: rewritten (`ON_ERROR_STOP`, status captured before filtering, expected outcome per tool, skips counted and not certified, scratch database). `test/stress.sh` now also uses a scratch database (it used to `DROP EXTENSION ... CASCADE` in the database you passed); wall-clock limits remain (measured 70-84 ms against a 1,500 ms limit) |
| benchmarks reset global I/O stats and drop fixed-name tables | true: they now refuse to run unless `HEAPND_BENCH_UNSAFE=1` confirms a disposable target (section 11); machine-readable output not built |
| SSD/NAND experiment, FDP/ZNS, log-structured format, adaptive write-back | not built; the 75% relation-write reduction the review reports (not reproduced here) came from delaying checkpoints for a repeatedly updated hot set on Btrfs; by its own table it is a property of PostgreSQL's cache and identical for heap and heapnd |
| validation on Linux x86-64 with 17.2, 18.4, 19.0 | not repeatable here (macOS arm64, 17.5 and 19.0 with cassert); this change was built and run on those, `-Werror` clean |

### 14f. Sixth review (`analysis-01.md` revised, "evidence review and NAND design decision"): verdicts

The review verified the 1.3 fixes on PostgreSQL 17.2, 18.4 and 19.0 (Linux x86-64): the focused probes
(`test/review.py`) and both regression suites pass, and it reports no new code defects. Its decision — keep
the heap-compatible AM as the development target, evaluate ordinary NVMe first, and gate any NAND claim on a
controlled device experiment — matches sections 7a and 15. Its evidence items led to these corrections here:

| claim | verdict |
|---|---|
| advisory-lock lifecycle after a failed fold | my 14e wording was too broad: after a caught lock timeout inside a still-open explicit transaction the lock **is** held until that transaction ends; autocommit, `ROLLBACK` and `ROLLBACK TO` a savepoint release it early. All four lifecycles are pinned by `test/review.py`; sections 8 and 14e corrected |
| batched INSERT comparison (16,384 indexed rows in 4 batches) | WAL and checkpoint buffers tie; heapnd's main fork is 1.15% larger (7 pages = the abandoned range tail, known limit 5). No insert-write advantage for default heapnd on this workload; consistent with section 7a |
| whole-partition expiry vs DELETE+VACUUM | expiry granularity dominates WAL (~50x) and checkpoint buffers; identical for heap and heapnd, as section 2 already recommends (`DROP`/`DETACH` for time-correlated expiry) |
| PG 18 | built with the checkout's version warning; all suites pass on 18.4 (reviewer) and on 17.12 and 18.7 (here, Linux x86-64, assert builds). The `#warning` stays as a support marker until 18 is in CI |

Documentation fixes from this round (no code behaviour change): `HEAPND_LIST_MAX` is 64, not 75 (the layout
`StaticAssert`s made 75 impossible; section 13); section 10, item 6 was checked by a new regression pin rather
than reworded: CTAS and matview refresh really do bypass placement (row-by-row `tuple_insert` with a
BulkInsertState), so the original text stands, now pinned by a test; the stress check whose title still said
"truncate fallback"; section numbering (11 now exists, and the old 16/17 swap is resolved); the benchmark
scripts now refuse to run unless `HEAPND_BENCH_UNSAFE=1` (they reset global I/O statistics and drop fixed-name
tables, section 11); `bench/legacy/counter.sh` no longer divides by zero when pgbench fails; the 1.3 fold lost a
redundant inner exception block (the outer handler already names the key and rolls everything back); and
`test/upgrade.sh`'s fixture substitution is documented in 14e.

## 15. Phase 3 (design only): true log-structured segments

Phase 3 as sketched (fixed-size append-only segments, a per-segment commit-xid map, tombstones, a compactor) is a list
of building blocks, **not a storage-engine design**. A review rightly lists what is unresolved before it could be
built; this project has answered none of it:

- **Tuple identity.** Existing index AMs store `(block, offset)`. Moving a tuple during compaction needs either
  index updates (index and WAL amplification), forwarding pointers, or stable logical TIDs with an indirection map
  that itself must not become a random-write structure and must fit PostgreSQL's TID representation.
- **Visibility.** A commit map is not enough: it must reproduce subtransactions, aborts, command ids,
  READ COMMITTED / REPEATABLE READ / SERIALIZABLE (SSI), tuple locks, multixacts, prepared transactions,
  speculative insertion, unique checks, wraparound, snapshot horizons, replication and logical decoding.
- **Cleaner cost.** Compaction is itself write amplification: cleaning a segment whose live fraction is `u` copies
  `u` per unit recovered, total about `1/(1-u)` (80% live: 5x, 90%: 10x, 95%: 20x). Without cost-benefit selection,
  hot/cold separation and a reserved free-space floor, a log-structured engine can be worse than heap for endurance.
- **WAL and recovery.** Custom resource-manager records for segment creation, append, version creation,
  tombstones, sealing, relocation, mapping publication, retirement and reclamation, with a strict ordering
  protocol (a source segment cannot be reclaimed until old snapshots, replication and crash recovery no longer
  need it), and the extension must be loadable on every replaying server.

Section 12 shows hint bits and freezing are two thirds of an insert-only table's writes. `COPY (FREEZE)` removes
that only for bulk loads into new tables, so the opportunity is real for ordinary ingestion; but it argues for
cheaper steps first (sealed extents, grouped maintenance), not for a new format. Phase 3 stays design-only and
should live in a separate branch so that heap-compatible improvements do not depend on it.

## 16. Production-like validation (fsync=on, autovacuum=on, io settings, device I/O)

PG 19.0, `shared_buffers=512MB` unless noted, `fsync=on`, `synchronous_commit=on`, `autovacuum=on`.
**macOS caveat:** PostgreSQL's default `wal_sync_method` there does not force the drive's write cache to
flush, so `fsync=on` is a weaker durability test than on Linux.

| check | result |
|---|---|
| insert-only, 200-row statements, 8 / 64 clients | heapnd 17.3k / 12.0k vs heap 12.5k / 11.0k tps (+39% / +9%) |
| insert-only, 4-row autocommit, 16 clients (commit-bound) | heapnd 39.0k vs heap 39.4k: equal |
| hot row inside a 2 ms transaction, 8 clients | UPDATE 264 vs delta inserts **2,489 tps** (9.4x) |
| counters, 500k keys autocommit, 3 repeats | tps ranged 16k to 39k **for every variant**; no AM difference resolvable; delta view sum exact in all 3 runs |
| TTL pattern, 8 cycles, table size under autovacuum | heap 40 MB, heapnd recycling 54-62 MB, append-only 149 MB |
| device MB (`iostat`) for the same TTL runs, forward and reversed order | heap 317-333, recycling 320-349, append-only 520-549 (one heap outlier of 508 on the first run of a session) |
| `io_method=sync` + `io_combine_limit=8kB` vs default `worker` + 128kB | churn *writes* **identical** under both (heap 13,825 writes / 108 MB, heapnd 6,921 / 54 MB; writes only, extension excluded, see 7a); heapnd insert tps 16.7k vs 17.3k; heap's tps varied 9.5k to 13.7k |

What this does and does not show:
- The earlier conclusions survive `fsync=on` and `autovacuum=on`: larger-statement inserts favour heapnd,
  small autocommit inserts and low-key-count counters are a tie, hot rows favour delta counters by ~9x,
  append-only bloats and recycling bounds it.
- With 512 MB of cache the TTL tables never leave memory, so `pg_stat_io` writes equal the final table
  size; the per-cycle rewrite advantage in section 7 only appears under cache pressure. Cache-sized
  conclusions need a table larger than the cache.
- The machine's idle device noise is ~66 MB per 10 s, so only large `iostat` differences are meaningful.
  Append-only's extra ~200 MB is real (its table is 109 MB larger); heap vs recycling is a tie.
- Throughput under `fsync=on` on this laptop is noisy (+/-50% between identical runs). Single runs of
  anything close are not evidence; the differences quoted above are the ones that repeated.
- Still untested: Linux performance numbers, `io_uring`, discard/TRIM, NVMe SMART or NAND-write counters,
  multi-TB tables. Replication, PITR, `pg_dump`, `pg_upgrade`, crash recovery and ENOSPC are covered on
  Linux by `test/qualify.sh` (section 10, item 12). PG 18 is covered by the reviewer's 18.4 run and by a
  local 18.7 run of these suites (section 14f).


## 16a. Device-level writes on a client NVMe (`bench/device/device.sh`, PG 19.0, Linux)

First host-byte measurement off the macOS laptop: a throwaway cluster on an otherwise idle ext4
partition of an ADATA SM2P41D8Q-512GC1 (PCIe 4.0, 3D TLC, DRAM-less, no PLP; firmware X1106A00),
`fsync=on`, `autovacuum=off`, bgwriter disabled, so device writes during a bracket come from WAL
fsyncs and explicit checkpoints. Device bytes are the partition's sysfs sectors-written delta —
host writes at the block layer, including ext4 journal/metadata. These drives expose no NAND media
counters (and SMART needs root here), so media amplification is unmeasured; that question stays
open for a controlled device (section 14f's criteria).

Medians of 3 alternated reps, PG 19.0:

| workload | heap device bytes | heapnd device bytes |
|---|---:|---:|
| one-pass insert, 16 batches x 4096 rows | 140.5 MB | 140.7 MB |
| COPY 262144 rows (171 MB table) | 522.7 MB | 522.6 MB |
| TTL churn, 8 cycles on 65536 rows (cache-resident) | 151.5 MB | 152.0 MB |
| TTL churn, 8 x 50000 on a 400000-row table (~7.5x cache) | 925.8 MB | 951.6 MB |
| expire 32768 rows: DROP partition | 0.4 MB | (heap partitions) |
| expire 32768 rows: DELETE + VACUUM | 24.0 MB | (heap partitions) |

- Placement does not change host write volume: WAL is byte-identical between the AMs and device
  bytes are within noise (heapnd +2.8% under cache pressure). Cache pressure multiplies total writes
  about 6x for BOTH AMs (eviction rewrites dominate: ~1.06 GB of backend writes vs 602 MB WAL) and
  placement cannot touch that either. heapnd's write-path wins remain the contention and footprint
  ones (sections 6, 7, 16), not write volume; "fewer host bytes on ordinary NVMe" is not
  established by this experiment.
- Expiry granularity dominates retention cost: 58x fewer device bytes for DROP over
  DELETE + VACUUM (644x in WAL). Whole-partition expiry should be the baseline retention design
  wherever the service contract allows it.
- ext4 charges about 1.5x on allocation-heavy phases (create/extend/drop: ingest 93 -> 140 MB,
  COPY 337 -> 522 MB of WAL+relation to device bytes) and about 1.0x on steady churn.
- heap's first run on a fresh cluster writes 26-41% more device bytes than its own (very
  repeatable) later runs; medians of alternated reps are the minimum for any such comparison.
- Measurement notes: `pg_stat_io` under `io_method=worker` attributes bulk-load writes to
  `background worker`/`bulkread` and by-type deltas can undercount in-flight worker completions;
  the sysfs counter is the comparison basis. The TTL fixture vacuums every cycle (operator-paced
  reclaim); the footprint divergence of section 7 appears under autovacuum pacing, a regime not
  re-run here. Method and raw fields: `bench/device/device.sh` header and fixtures (`bench/device-*.sql`).

## 16b. Benchmark foundation: staged protocol, WA capture, maintenance timeline (0B)

New harness (bench/harness.sh, wa.sql, workload.sh, wl-*.sql, maint.sh, mt.sql) built for the
hot/cold evaluation program: every fixture runs precondition -> ramp -> checkpoint ->
steady-state -> defined drain checkpoint -> debt measurement, so deferred work (dirty buffers,
writeback, vacuum debt) is measured at the boundaries instead of masquerading as a write
reduction. bench/core/wa.sql snapshots WAL LSN, pg_stat_io, pg_stat_checkpointer and per-table
tuple counters per phase and diffs them; workloads (insert, upd-uni, upd-idx, hotspot-1,
hotspot-moving, bulk, queue) carry explicit logical-operation accounting so results normalize
per committed operation. Detailed results: tmp/bench-02.md (not committed).

The maintenance timeline (bench/core/maint.sh, PG 19.0, 100k rows ~25MB) reproduces section 12's
three-write story in a controlled way and adds a PG 19 nuance: a sequential scan calls
heap_page_prune_opt on every page (heapam.c:639), so the first read after an append WAL-logs
an XLOG_HEAP2_PRUNE record per page (~21-25MB WAL for 3031 pages) that sets both
PD_ALL_VISIBLE and the VM all-visible bit. The following VACUUM is then nearly free (~0.9kB
WAL), and FREEZE is the remaining big maintenance write (~21-25MB WAL to freeze all pages).
Total maintenance WAL after one append ~= 2.9x the table size before any application update;
the insert WAL itself is stable within 0.001% across reps. Buffer residency, flush history
and VM timelines are sampled per stage. These are baselines: no HeapND advantage is claimed
from them; they exist so later phases can attribute effects.
