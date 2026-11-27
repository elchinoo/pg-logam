# logam: an append/log-friendly Table AM for PostgreSQL

Status: placement AM (Phase 1), page-range recycling, and delta counters (Phase 2) are implemented
and tested on PostgreSQL **17.5 and 19.0** (19.0 built with `--enable-cassert`) from one source file.
Phase 3 is design only. PG 18 was not checked.

Every number below was measured on one laptop SSD (macOS/APFS) unless it says otherwise; trust the ratios,
not the megabytes. Where a number was measured against older code or a single run, it says so.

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

## 2. When to use logam (and when not to)

| Workload shape | Use | Why (measured) |
|---|---|---|
| Insert-only, time-partitioned, old partitions dropped | **logam** + `DROP`/`DETACH` | zero page rewrites on expiry; no hole-filling |
| Log / queue with TTL: insert new, delete the *oldest*, VACUUM | **logam** (default recycling) | table stays bounded (54 MB vs heap 40 MB, append-only 203 MB); writes+extensions within ~9% of heap (616 vs 566 MB), append-only is 50% worse |
| Bulk loads (COPY) into a table that also expires old data | **logam** | COPY follows the same page ranges (tested for placement; recycling via COPY not benchmarked separately) |
| Large key space, random-key counters, many increments | **delta counters** (work on heap; logam adds nothing measurable) | ~12x fewer data-page writes than in-place UPDATE, identical on heap and logam delta tables (7a) |
| Hot counter bumped inside longer transactions | **delta counters** | 9x to 47x the throughput of in-place UPDATE (hot row lock) |
| Delete/update random rows all over a large table | **heap** | logam is worse on size and writes (section 7); `reuse_min_free_pct` only recovers parity |
| Counter on a few keys, autocommit, no long transactions | **heap UPDATE** | delta rows give equal WAL and equal tps, so no benefit |
| Ordinary OLTP tables | **heap** | logam adds nothing |

## 3. Why an extension, not a patch to `src/backend/access/table/`

That directory is the AM dispatch layer, not storage. A new AM belongs in a module registered with
`CREATE ACCESS METHOD ... TYPE TABLE`: `heap` stays untouched, there is no core patch to rebase, and it
is selectable per table, per partition, or via `default_table_access_method`. It could move to
`contrib/logam/` unchanged. Version differences live in one header, `logam_compat.h` (today: the
`options` argument is `int` in 17.5 and `uint32` in 19.0).

## 4. Mechanism

logam is heap with a different **placement policy**. `GetHeapamTableAmRoutine()` is copied and these
callbacks replaced; everything else (WAL, redo, MVCC, HOT, pruning, VACUUM, freezing, autovacuum,
index AMs, scans, ON CONFLICT, logical decoding, pg_dump, CLUSTER, `SET ACCESS METHOD`) is inherited.

**Page-range cursors.** Each backend keeps a small cursor per recently written table (ranges are *advisory*:
nothing reserves them in shared memory, so another backend, heap's own fallback, or a recycle sweep can
write into the same pages. That is always safe, because heap re-checks and locks the page, but it costs
the "private" performance benefit. A shared reservation directory was proposed in review and is not built): a range
of pages filled strictly in block order, and `heap_insert` is pointed at the cursor's page. A range is:

| source | what | why |
|---|---|---|
| **recycle** | a run of >= `logam.recycle_run_pages` (32) consecutive pages the FSM records as >= 90% empty | reusing whole runs rewrites each page completely and in sequence |
| **sparse** (opt-in) | individual pages >= `logam.reuse_min_free_pct` % empty, in block order | bounds the write amplification of reusing scattered holes to 100/pct |
| **extend** | up to `logam.extend_pages` (32, max 64) new pages, starting at 2 and doubling per range (slow start), added under ONE relation-extension lock | one lock acquisition per range, private pages so backends never share a page lock |

The cursor is only a hint: `heap_insert` still checks fit and WAL-logs, and falls back to extending the
relation, so correctness never depends on cursor state. After every insert logam compares the tuple's real
page with the requested one: a miss re-reads the page's true free space instead of trusting the estimate,
and when no page can be offered heap's cached target is cleared so heap uses its tail fallback. The
counters are readable per backend with `SELECT * FROM logam_stats()` (placements, hits, misses, ranges by
source, pages extended, largest range, FSM sweeps, evictions, invalidations); `placement_hits /
placements` is the placement-success rate. Bulk loads (`multi_insert`) are cut into
one-page pieces so they follow the cursor too, still with one WAL record per page.

Costs and protections that were needed, each found by measurement or test (section 9):
- Free space on the cursor page is *estimated* from what this backend already placed (it only
  decreases, so it is conservative) and the page is re-read only when the estimate runs low;
  `nblocks` is read once per transaction (truncation needs a lock an open transaction blocks).
- A recycle sweep is skipped when the FSM fork does not exist, and after a fruitless sweep is
  throttled by time (100 ms doubling to 5 s) **unless the table's `pg_class` statistics changed**,
  which is how a backend notices VACUUM/ANALYZE. Fillfactor's reserve is included when judging fit.
- `ExtendBufferedRelBy` may return **fewer pages than asked** (it is capped by the backend's pin allowance,
  only a few buffers when `shared_buffers` is small). Every benchmark before this fix ran with ranges of
  about 3 pages. logam now takes the extension lock itself, loops until the range is full, and releases
  the buffers after each call; the pages are contiguous because nobody else can extend meanwhile.
- **Savepoints.** The block count is cached per top-level transaction on the grounds that VACUUM cannot
  truncate a table while our transaction holds a lock on it. Locks taken in a subtransaction are released
  when it aborts, so that reasoning fails after `ROLLBACK TO SAVEPOINT`: reproduced as `could not read
  blocks 0..0 ... read only 0 of 8192 bytes`. A subtransaction-abort callback now forgets every cursor's
  cached size (`test/stress.sh`, check 6).
- **Range cap.** To end a range on a boundary the size was rounded up by one alignment unit when the gap
  to the boundary was small, which could exceed `logam.extend_pages` by up to 50% when another backend or
  heap's own extension had left the relation at an odd length (an `Assert` on the cap tripped under mixed
  concurrent extenders). The size is now capped, and the assertion stays in the code.
- Cursors live in an array of `logam.cursor_slots` (default 64, set at connection start) with a
  last-used fast path. With fewer slots than hot tables a cursor is evicted and its range abandoned;
  slow start bounds that to ~2 pages per eviction (measured: 20 tables x 2000 rows took 1,600 pages with 4
  slots, 320 with 64, ideal ~180; before slow start and the extension fix it was 2,400 pages).
- `ExtendBufferedRelBy` pages are left zeroed; vacuum later records unused ones as free, so an
  exiting backend's unused range (<= 64 pages per table) is reclaimed like any other space.

**FSM sweep scalability (known limit).** A recycle sweep probes at most 4,096 blocks and resumes where it
stopped, so the share of a relation covered per sweep is 3.1% at 1 GiB, 0.31% at 10 GiB and 0.003% at 1 TiB
(131,072 / 1.3M / 134M pages). A run of empty pages that straddles a sweep boundary is forgotten, each
backend sweeps on its own, and the FSM records approximate free space, not data lifetime. That is adequate
for tables of a few GiB and is the wrong primary allocator for very large relations; an extent-level free-space
map was proposed in review and is not built.

Other overrides: `relation_toast_am` returns heap (TOAST data is rewritten wholesale and wants
reuse), and the two index-scan callbacks (below).

**The `rd_tableam` swap.** Heap's `index_build_range_scan` and `index_validate_scan` call
`heap_getnext()`, which errors unless `rel->rd_tableam` is heap's own routine (an identity check; a
copy would not pass). They only read, so logam's wrappers install heap's routine for the duration
and restore it in `PG_FINALLY`, with an `Assert` that nobody changed it meanwhile. Present and
still required in 19.0. During the window insert placement reverts to heap's, never correctness.
A stricter guard (erroring on inserts during the window) is not possible without a routine that
passes heap's identity check.

GUCs: `logam.extend_pages`, `logam.cursor_slots`, `logam.recycle_run_pages` (0 = never reuse VACUUM-freed space),
`logam.reuse_min_free_pct` (0 = off), `logam.reuse_free_space` (on = plain heap placement). No table AM
reloptions hook exists in 17.5 or 19.0, so these are GUCs, not `WITH (...)`.

## 5. Root cause of the churn variance (the "56 / 108 / 248 MB" question)

Earlier I reported heap writing 56 to 248 MB in the churn benchmark and called it noise. It was not.
Setup: 1.2M rows, delete every second row, VACUUM, CHECKPOINT, insert 400k rows,
`shared_buffers=16MB`, writes from `pg_stat_io`.

| observed | cause | evidence |
|---|---|---|
| heap **108 MB** (typical, identical in 7 trials) | every page is half empty, so heap's FSM spreads 400k rows over all 13,794 existing pages and rewrites each once | new rows on blocks 0..13793; 13,794 x 8 KB = 108 MB |
| heap **56 MB** | an old transaction held back the xmin horizon, so VACUUM removed nothing ("600000 dead but not yet removable"), there were no holes, and heap appended exactly like logam | reproduced: 54 MB, new rows on blocks 20689..27586 |
| heap **248 MB** | `pg_stat_io` is global: other tables' background writes (autovacuum/bgwriter on the previous run's tables) were charged to the run | reproduced: 215 MB charged with *no* churn at all |
| logam 54 to 56 MB | writes only new pages, so about the data volume, every time | every run (the churn runs in sections 5 and 7a); **but also extended the file by 54 MB, which these figures did not count (section 7a)** |

Operational rule: heap's churn cost depends on VACUUM actually freeing space, so anything holding the
xmin horizon (long or idle-in-transaction sessions, lagging replicas, slots) silently switches heap into
append mode. The benchmarks now require `autovacuum=off` and warn otherwise.

## 6. Contention

My original design note said the tail page would be a contention point. I never measured it, and it was
wrong in the other direction. Measured (PG 19.0, insert-only, wait events sampled from `pg_stat_activity`):

- **Small statements (autocommit, 4 rows), 1/16/64 clients:** heap and logam identical (11.0k, 41k, 39k tps);
  both client-bound. (Measured with the Phase 1 code, before page ranges.)
- **Server-bound (200 rows per statement):** logam was already faster than heap (12.4k vs 9.4k at 64
  clients: heap queues on `BufferExclusive`, logam does not), but its dominant wait was
  **`Lock:extend`** (703 samples): `SKIP_FSM` without a bulk state extends the relation one page at a time.
- **After page ranges** (extension once per 32 private pages), 200-row statements:

| clients | heap tps | logam tps | top logam waits |
|---|---|---|---|
| 8 | 15.4k | **21.3k** | cpu, ClientRead |
| 64 | 9.4k | **11.9k** | WALInsert (393), `Lock:extend` (201) |

**Correction.** Those numbers were taken while ranges were silently capped at about 3 pages (see
section 4, pin allowance), which is why `Lock:extend` was still visible at 64 clients. After taking the
extension lock once and filling ranges properly (200-row statements; waits sampled at 64 clients):

| shared_buffers | clients | heap tps | logam tps | top logam waits |
|---|---|---|---|---|
| 16 MB | 8 | 13.3k | **19.0k** | cpu, WALBufMapping |
| 16 MB | 64 | 9.0k | **11.6k** | WALInsert (636), cpu |
| 512 MB | 8 | 15.0k | **19.5k** | cpu, WALInsert |
| 512 MB | 64 | 11.7k | **12.8k** | WALInsert (575), cpu |

`Lock:extend` no longer appears among logam's top waits; what remains is WAL, which is inherent. With a
realistic 512 MB cache logam's lead at 64 clients is 9% (heap does better with more buffers). Pages per
statement are equal for both AMs (no fragmentation). Re-run after the layout/alignment work:
18.6k vs 14.2k (8 clients), 12.8k vs 11.7k (64), unchanged within noise. PG 17.5 (older ranges): 24.2k vs 17.0k, 13.7k vs 11.9k.

## 7. Bloat versus SSD writes (`bench/ttl.sh`)

Each cycle inserts 100k rows and expires old ones; ~300k rows stay live (~40 MB); 12 cycles, PG 19.0,
`shared_buffers=16MB`, autovacuum off, one run per cell. Writes = relation writes from `pg_stat_io`.

**TTL pattern (delete the oldest):** `pg_stat_io` counts file extension (`extend_bytes`) separately from
writes. Earlier versions of this table counted writes only, which hid the cost of an AM that grows the file.
Both are shown; "total" is what to compare on a filesystem where extension zero-fills (macOS here).

| variant | table | written | extended | total (per cycle) |
|---|---|---|---|---|
| heap | 40 MB | 485 MB | 81 MB | 566 MB (47) |
| logam append-only (`recycle_run_pages=0`) | **203 MB** | 648 MB | 203 MB | **851 MB (70)** |
| logam recycling (default) | **54 MB** | 538 MB | 78 MB | 616 MB (51) |
| logam + sparse >= 50% / 70% | 54 MB / 54 MB | 505 / 501 MB | 54 / 68 MB | 559 / 569 MB (46 / 47) |

Recycling bounds the table at about 1.35x heap for about 1.09x heap's I/O. I do **not** claim a write win over
heap for this pattern: heap also reuses only whole empty pages here. What recycling buys over append-only
is a 3.8x smaller table and 28% less I/O; the extra ~14 MB over heap is range granularity.

**Random-delete pattern (25% of all rows per cycle):** (written + extended)

| variant | table | total (per cycle) |
|---|---|---|
| heap | 54 MB | 1,816 MB (151) |
| logam append-only | 203 MB | 3,033 MB (252) |
| logam recycling (default) | 203 MB | 3,034 MB (252) |
| logam + sparse >= 50% empty | 77 MB | 1,906 MB (158) |
| logam + sparse >= 70% empty | 97 MB | 2,254 MB (187) |

Scattered holes never form runs of 32 empty pages, so recycling does nothing, and heap wins. Sparse
reuse turns bloat into a dial: at 50% logam is near heap (1.4x size, +5% I/O) but still not better.
Most write volume here is delete stamps and VACUUM work, which scale with table size. **For random
deletes use heap.**

Considered and rejected: a cleaner that relocates live tuples out of sparse pages. In heap semantics
that is delete+insert, which fails unique constraints inside one statement, fires triggers and floods
logical decoding; an `UPDATE` would put the new version back on the same sparse page. A correct
relocator needs a heap-level primitive that does not exist in 17.5 or 19.0.

## 7a. Data-page writes: churn and counters (`bench/io.sh`, PG 19.0)

`shared_buffers=16MB`, tables ~10x larger, `pg_stat_io`, autovacuum off. **Writes and extensions are shown
separately**: my earlier tables summed writes only, and a third review pointed out that extension is counted
in other columns. It matters most for churn, where heap reuses holes (extends nothing) and logam extends.

| scenario | heap / UPDATE | logam |
|---|---|---|
| churn: delete half, VACUUM, insert 400k rows | 108 MB written + 0 extended = **108 MB** | 54 MB written + 54 MB extended = **108 MB** |

**The "logam writes half" result was an accounting artifact.** logam flushes half as many pages, but it also
grows the file by the same amount. Whether extension is a real device write depends on the platform: PostgreSQL
zero-fills new pages (real writes) where `posix_fallocate` is unavailable, as on macOS, but on Linux
`fallocate` normally makes it a metadata-only operation, in which case the data-page comparison (54 vs 108 MB)
would stand. I could not test Linux, so the claim is withdrawn here and open on Linux.

Counters, 2M random keys, 8 clients, 15 s, three ways of counting the same increments:

| variant | txns | written + extended | vs UPDATE |
|---|---|---|---|
| in-place UPDATE (heap) | 550,555 | 4,412 + 2 = **4,415 MB** | 1x |
| delta rows on a **heap** table, fold `delete` | 614,468 | 334 + 31 = **365 MB** | 12x less |
| delta rows on a **logam** table, fold `delete` | 615,491 | 332 + 34 = **366 MB** | 12x less |
| delta rows on a heap table, fold `truncate` | 603,269 | 303 + 30 = **333 MB** | 13x less |
| delta rows on a logam table, fold `truncate` | 620,740 | 300 + 34 = **334 MB** | 13x less |

- The benefit is **entirely the counter algorithm**. Heap and logam delta tables are indistinguishable, so the
  storage AM adds nothing measurable here, and the delta tables now default to `heap`.
- The earlier "~25x (182 MB)" figure does not reproduce with the current code (300-366 MB); I do not know why the
  earlier run was lower and have replaced it.
- The MVCC-safe `DELETE` reclaim costs ~10% more data-page writes than `TRUNCATE` here (see section 8 for WAL).

WAL for the churn case (17.5, Phase 1 code, not re-measured): heap 30 MB (14 MB full-page images) vs
logam 16 MB (2.4 kB), because logam writes only new, initialised pages.

## 8. Delta counters (Phase 2, v2)

`logam_counter_create('hits')` builds, from plain SQL (no C, no `shared_preload_libraries`):

| object | role |
|---|---|
| `hits_base (k, v)` | folded totals, **always bigint** (heap, fillfactor 70) |
| `hits_delta (k, d, g)` | append-only increments, `PARTITION BY LIST (g)`, two partitions (**heap by default**; pass `delta_am => 'logam'` to choose logam, which measured no different, section 7a) |
| `hits (k, v)` | view: base + sum of deltas |

An increment is `INSERT INTO hits_delta (k, d)`, or `logam_counter_add`, or batched with
`logam_counter_add_many(counter, keys[], deltas[])` (one executor run for many increments).

**Contention-free writes.** The partition `g` is chosen by the clock, `floor(epoch / window) % 2`
(window default 10 s), so a write reads *no* shared state: no state table, no lock, no sequence. (v1
read a state row per insert, a hot spot.)

**Fold** (`SELECT logam_counter_fold('hits')`, a plain function in one transaction):
1. one fold per counter at a time (advisory lock; the loser returns -1);
2. by default only the **retired** partition (not the one writers use now) is folded, so writers never
   wait for it; `force => true` folds both;
3. `LOCK ... SHARE ROW EXCLUSIVE` waits for in-flight writers of that partition, then per-key sums are
   upserted into base **in key order**, then the partition's rows are removed (see 5);
4. the first lock wait (for in-flight writers) is bounded by `lock_wait` (default 2 s); on timeout the fold
   rolls back and returns -1;
5. **reclaim is MVCC-safe by default.** `reclaim => 'delete'` (default) removes the rows with a plain `DELETE`.
   Earlier versions used `TRUNCATE`, which PostgreSQL documents as not MVCC-safe, and I had not tested the
   consequence: a `REPEATABLE READ` or `SERIALIZABLE` transaction whose snapshot predates a fold, and which has
   not yet read the delta partition, takes its lock after the `TRUNCATE` commits and sees the partition empty
   while still seeing the old base row. **Reproduced: such a reader got 100 where the answer is 150.** (My
   earlier `NOWAIT` fallback only helped readers that already held a lock on the partition.) With `DELETE` the
   old snapshot still sees both the old base row and the not-yet-deleted deltas, and reads 150 (`test/stress.sh`,
   check 5). `reclaim => 'truncate'` remains as an opt-in: it is faster and leaves no dead rows, but is only
   correct when no such long-snapshot readers exist. It never queues for the strong lock (a queued request
   blocks every new reader of the view) and falls back to `DELETE` when readers are active. The delta
   partitions get aggressive autovacuum settings because `DELETE` leaves dead rows.
   Cost of the safe default, measured with autovacuum on (8 clients, 500k keys): throughput unchanged
   (40.6k / 39.6k tps vs 40.3k / 40.7k for `truncate`), **WAL per increment +14%** (291-293 B vs 251-260 B),
   data-page writes about +10%. Fold under a reader that holds the view for 6 s: finishes in under 100 ms,
   readers never stall (no strong lock is needed).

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
- Schedule `SELECT logam_counter_fold('hits')` every few seconds from pg_cron or any loop. Because a
  fold is one transaction, there is no "pending" state to recover after a crash: an interrupted fold
  rolls back completely.
- Reading the view costs O(pending deltas); fold often. A fold may leave up to one window of
  increments unfolded; they are still visible in the view.
- The default fold deletes rows (WAL per row, dead tuples until autovacuum) so that old snapshots stay correct.
  Use `reclaim => 'truncate'` only if no `REPEATABLE READ` / `SERIALIZABLE` transaction can predate a fold.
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
  the view and `logam_counter_get()` add exactly (numeric) and check only the final total, so increments that
  sum past bigint are still readable when the total fits (tested); the fold's per-key sum of one generation
  must itself fit bigint, otherwise that fold fails and the rows stay pending (an extreme edge, not wedged by
  ordinary use). Key type is free.
- Counter metadata is a registry table (`logam_counters`, dumped with the extension), not a comment, so
  editing the view's comment cannot break it. `logam_counter_drop(counter)` removes everything.
  The extension is now non-relocatable (it references its own schema explicitly).
- Hardening from the third review: generated names (`<name>_base`, `_delta`, `_delta_0/1`) are validated
  (a counter name over 55 bytes is rejected instead of being silently truncated to 63, which could make two
  counters collide); NULL arguments raise clear errors; every function except `create` runs with a pinned
  `search_path = pg_catalog, <extension schema>, pg_temp`; functions stay `SECURITY INVOKER` (not DEFINER).
  Still not handled: renaming a counter's view or tables (breaks the name-keyed registry with a clear
  "not a logam counter" error), and users writing directly to `*_base`/`*_delta` beyond the supported
  `INSERT INTO *_delta (k, d)`.
- The fold sets `lock_timeout` transaction-locally and restores the caller's value before returning.
- Folds of one counter are serialized with `pg_try_advisory_xact_lock(hashtext('logam_counter_fold'),
  counter::oid::int)`. The review worried that casting the OID (uint32) to int wraps and collides; it
  does not: the cast is a bijection, and the two-int key space is separate from the common single-bigint one.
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
| `logam.cursor_slots` C initializer changed to 64 but the GUC boot value left at 16 | **assertion-enabled build** crashed every backend (`check_GUC_init`) | boot value fixed; a production build would have silently disagreed |
| `LogamCursor`: 352 bytes, 13 padding bytes, hot fields over several cache lines | `clang -fdump-record-layouts` | section 13 |
| integer counter wedged: sum of valid increments overflowed the value type in both the view and the fold | review claim, reproduced | bigint aggregation (section 8) |
| delta-counter fold used `TRUNCATE`: `REPEATABLE READ` reader with an older snapshot read 100 instead of 150 | third review (Critical); reproduced with two sessions | MVCC-safe `DELETE` default, `truncate` opt-in, regression check in `test/stress.sh` |
| cached block count stale after `ROLLBACK TO SAVEPOINT` (`could not read blocks 0..0`) | third review; reproduced with two sessions | subtransaction-abort callback invalidates cursors; stress check 6 |
| range could exceed `logam.extend_pages` by up to 50% | third review; `Assert` tripped under mixed concurrent extenders | size capped; assertion kept |
| float-to-`uint32` cast of `reltuples` (undefined for -1 / huge); FSM threshold of 100% could never match | third review, confirmed by reading | clamped |
| heap's old cached target block survived when logam offered no page, so heap did not use its tail fallback | third review, confirmed by reading | target cleared; no-hint counter |
| write accounting summed `pg_stat_io` writes but not `extend_bytes`: the churn "2x" is a tie once extension is counted | third review audit point; measured | benchmarks report both; claim withdrawn (7a) |
| counter benefit attributed to the AM: heap and logam delta tables are identical | third review (heap-delta vs logam-delta); measured | delta tables default to heap |
| generated counter names could be silently truncated at 63 bytes | third review, confirmed by reading | rejected over 55 bytes |
| benchmark WAL figure doubled for one variant with `autovacuum=on` | investigated: low-throughput runs spread the same checkpoint full-page images over fewer transactions, and autovacuum of the previous variant's table inflates a global LSN difference | benchmarks vacuum and quiesce between variants; read WAL/txn only from runs with comparable tps |
| `logam.dylib` built for PG 17 was installed into the PG 19 prefix (`Symbol not found: _LockBuffer`) | tests failed to create the extension | known: `make clean` between server versions (documented); not fixable inside PGXS |
| counter benchmarks silently failed to recreate a counter (registry row left behind) | missing result lines | cleanup goes through the registry |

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
4. **Not tested:** PG 18; Linux and `io_method=io_uring`; filesystem discard/TRIM and hole punching and their
   interaction with range extension and `TRUNCATE`; NVMe SMART / NAND-write counters; any device but this
   laptop SSD. Section 17 covers what *was* checked (`fsync=on`, `autovacuum=on`, `io_method`, `io_combine_limit`,
   device-level `iostat`) and where the macOS platform limits it.
   `TRUNCATE` and `DROP` release space to the filesystem; whether that issues discards depends on the
   filesystem and mount options, which I did not inspect.
5. An exiting backend can leave up to `extend_pages` unused pages per table until VACUUM reclaims them.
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
   section 12 ran on logam with no later rewrites); CTAS and matview refresh use a BulkInsertState and bypass
   range placement by design.
7. Version dependence: the `rd_tableam` swap and the `heap_getnext` guard are not a public contract.
   Re-run `make installcheck` on each major version. The build now refuses PostgreSQL older than 17 and
   warns on 18 (untested). An upstream heap-format compatibility capability would remove the swap.
8. Several backends can pick the same recycled run (one run per backend is the goal, not a guarantee).
   That only shares page locks; it is correct.
9. Not implemented, by design of this prototype: table-specific policy (no table AM reloptions in 17/19;
   everything is a session GUC), adaptive policy selection, hot/cold lifetime classes, HOT-aware placement,
   extent-aware VACUUM and writeback, device placement hints (FDP/ZNS), per-table and per-extent
   observability views (only the per-backend `logam_stats()`), differential testing against heap, replication
   and recovery fault-injection suites. The review's roadmap for these is credible; none of it is built.

## 12. Hint bits and freezing: where the other writes come from (`bench/hintbits.sh`)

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
  PostgreSQL's cost, not logam's, and no placement policy touches it.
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
`palloc` (8-byte aligned). Now: 8-byte member first, every per-tuple field in bytes 0..47, bools packed,
cold sweep state starting at the natural 8-byte boundary (48), `LOGAM_LIST_MAX = 75` so
`sizeof = 384` = 3 x `PG_CACHE_LINE_SIZE` (128), allocated with `MemoryContextAllocAligned`. Compile-time
`StaticAssertDecl`s fail the build if the layout regresses. The other statics are naturally aligned scalars;
I did not restructure them because there is no measurable gain. No throughput change from the re-layout
(18.6k vs 14.2k tps unchanged within noise): it removes waste and fixes the invariant, it is not a speedup.

**Row layout of tables logam creates.** PostgreSQL pads each column to its type's alignment. Delta rows
`(k int, d bigint, g smallint)` wasted 4 bytes per row: **1,274 pages vs 1,082 (-15%)** for 200k rows when
ordered `(d, k, g)`. `logam_counter_create` now orders columns by alignment (fixed-width widest first,
variable-length last: bigint `k,d,g`; int `d,k,g`; text `d,g,k`). The default bigint counter has no padding
to remove. Row data is `MAXALIGN` (8) aligned by heap itself; logam does not change that.

**On disk.**
- Pages are 8,192 bytes, exactly 2 x the 4,096-byte APFS allocation block, so every page starts on a 4 kB
  boundary. Segments are 131,072 pages (1 GiB); WAL blocks 8 kB, WAL segments 16 MiB. All powers of two.
- logam pages are filled to 100% in block order, so a page written is a page of useful data.
- New: page ranges **end on a boundary equal to their own size** (2, 4, 8, 16, 32 pages = 16 kB to 256 kB),
  so successive ranges start aligned; recycled runs start on an even block (16 kB). Measured relation growth
  2 -> 4 -> 8 -> 16 -> 32 pages on both 17.5 and 19.0; file size stayed a whole number of pages and an even
  number of pages with 1 and with 16 concurrent writers.
- **Not demonstrable here:** that this helps the device. Whether 16 kB / 256 kB alignment matters depends on
  the drive's NAND page and erase-block size, which the OS does not expose, and the FTL remaps logical
  blocks internally. This is alignment by construction, not a measured wear or write-amplification gain.

## 14. Review response

A reviewer's list of concerns, checked against the code before acting on any of it:

| claim | verdict |
|---|---|
| `Oid` -> `int` advisory key wraps and collides | **wrong**: the cast is a bijection; no change |
| `ExecFetchSlotHeapTuple` runs even when placement is inactive | **wrong**: all three insert paths test `logam_placement_active()` first; for heap-format slots the call is shared with heap's own and does not copy |
| `RelationGetNumberOfBlocks` per tuple / cursor thrash | partly: it is once per transaction; the fixed 8 slots did thrash badly (13x), now fixed |
| `COMMENT`-string metadata is fragile | **true**, fixed (registry table) |
| `lock_timeout` leaks to the caller | **true**, fixed (restored) |
| `bigint` casts with other value types | **true**, fixed (integer types only, rejected otherwise) |
| busy readers can starve / stall the fold (`TRUNCATE`) | **true and worse than stated** (1,715 ms reader stall measured), fixed with `NOWAIT` + `DELETE` fallback |
| search_path makes `to_regclass(base)` fragile | **mostly wrong**: names come from the view's own schema; the comment part was real |
| `rd_tableam` swap needs a re-entrancy guard / helper | cannot be done properly: heap's guard is an identity check, so only an `Assert` is possible; nested dispatch cannot reach logam's wrapper during the window |
| subtransaction + advisory lock interaction | not a defect: the xact lock belongs to the outer transaction and is correctly held across the inner block |
| PG 18 unverified | **true**, still unverified: no PG 18 source here (would need a download) |
| fsync=off, one laptop SSD, autovacuum off, no `io_combine_limit`/AIO/discard tests | **true**, still open (section 10, item 4) |
| measure hint bits/freezing before Phase 3 | done (section 12) |

### 14b. Second review

| claim | verdict |
|---|---|
| `lock_timeout` is not restored when the fold gives up on a lock | **wrong, tested**: the `set_config` runs inside the subtransaction the exception handler rolls back, so the caller's value is back (`test/stress.sh`, check 1) |
| `logam_counter_add`/`get` hardcode `bigint`; sums can overflow smaller types | **real, and worse than stated**: the sum overflow made the counter unreadable and unfoldable. Fixed: bigint aggregation, tested. The per-increment `bigint` parameter stays; an oversized single increment is rejected loudly |
| `add_many` unchecked on empty arrays / type mismatches / concurrent drop | **mostly wrong**: an empty batch is a tested no-op, a mismatched key type errors on insert, and a concurrently dropped base table is caught and reported as "not a logam counter" |
| `PGC_BACKEND` semantics need documenting and testing | fair: now tested (`SET` is rejected in a session) and documented as read at connection start |
| `guard < 4` / sparse pages handed out one at a time | accurate description of intended behaviour, not a defect (the guard bounds the loop; pages skipped as full are not revisited) |
| add an explicit `logam--1.1.sql` | the file existed, but it was a hand-concatenated copy, which *can* drift: the Makefile now generates it from `logam--1.0.sql` + `logam--1.0--1.1.sql` |
| run real-world I/O validation | done as far as this platform allows (section 17), still open on Linux/NVMe |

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
| **21 separate the counter algorithm from the AM** | **True**: heap and logam delta tables are indistinguishable (365 vs 366 MB). The benefit is algorithmic; delta tables default to heap |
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
| 26 observability views | only per-backend `logam_stats()` exists |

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

## 17. Production-like validation (fsync=on, autovacuum=on, io settings, device I/O)

PG 19.0, `shared_buffers=512MB` unless noted, `fsync=on`, `synchronous_commit=on`, `autovacuum=on`.
**macOS caveat:** PostgreSQL's default `wal_sync_method` there does not force the drive's write cache to
flush, so `fsync=on` is a weaker durability test than on Linux.

| check | result |
|---|---|
| insert-only, 200-row statements, 8 / 64 clients | logam 17.3k / 12.0k vs heap 12.5k / 11.0k tps (+39% / +9%) |
| insert-only, 4-row autocommit, 16 clients (commit-bound) | logam 39.0k vs heap 39.4k: equal |
| hot row inside a 2 ms transaction, 8 clients | UPDATE 264 vs delta inserts **2,489 tps** (9.4x) |
| counters, 500k keys autocommit, 3 repeats | tps ranged 16k to 39k **for every variant**; no AM difference resolvable; delta view sum exact in all 3 runs |
| TTL pattern, 8 cycles, table size under autovacuum | heap 40 MB, logam recycling 54-62 MB, append-only 149 MB |
| device MB (`iostat`) for the same TTL runs, forward and reversed order | heap 317-333, recycling 320-349, append-only 520-549 (one heap outlier of 508 on the first run of a session) |
| `io_method=sync` + `io_combine_limit=8kB` vs default `worker` + 128kB | churn *writes* **identical** under both (heap 13,825 writes / 108 MB, logam 6,921 / 54 MB; writes only, extension excluded, see 7a); logam insert tps 16.7k vs 17.3k; heap's tps varied 9.5k to 13.7k |

What this does and does not show:
- The earlier conclusions survive `fsync=on` and `autovacuum=on`: larger-statement inserts favour logam,
  small autocommit inserts and low-key-count counters are a tie, hot rows favour delta counters by ~9x,
  append-only bloats and recycling bounds it.
- With 512 MB of cache the TTL tables never leave memory, so `pg_stat_io` writes equal the final table
  size; the per-cycle rewrite advantage in section 7 only appears under cache pressure. Cache-sized
  conclusions need a table larger than the cache.
- The machine's idle device noise is ~66 MB per 10 s, so only large `iostat` differences are meaningful.
  Append-only's extra ~200 MB is real (its table is 109 MB larger); heap vs recycling is a tie.
- Throughput under `fsync=on` on this laptop is noisy (+/-50% between identical runs). Single runs of
  anything close are not evidence; the differences quoted above are the ones that repeated.
- Still untested: Linux, `io_uring`, discard/TRIM, NVMe SMART or NAND-write counters, multi-TB tables,
  replication, PG 18.

## 16. Build, test, use

```sh
make PG_CONFIG=/path/to/pg_config && make install PG_CONFIG=/path/to/pg_config
make installcheck PG_CONFIG=/path/to/pg_config      # against a running server; run `make clean` between server versions
test/stress.sh                                       # self-checking two-session and concurrency tests (exit 1 on failure):
                                                     #   lock_timeout, exact sums, fold vs readers, stale cursors,
                                                     #   REPEATABLE READ snapshot safety, savepoint rollback
```

```sql
CREATE EXTENSION logam;
CREATE TABLE events (ts timestamptz, payload jsonb) USING logam;   -- or SET default_table_access_method = logam

SELECT logam_counter_create('hits');                 -- bigint key/value, 10 s window
INSERT INTO hits_delta (k, d) VALUES (42, 1);
SELECT logam_counter_add_many('hits', ARRAY[1,2,3]::bigint[]);
SELECT * FROM hits;
SELECT logam_counter_fold('hits');                   -- schedule this every few seconds (MVCC-safe reclaim by default)
SELECT * FROM logam_stats();                         -- this backend's placement counters (hits, misses, ranges)
```

On macOS, if the SDK path recorded in `pg_config` no longer exists, add `PG_SYSROOT=$(xcrun --show-sdk-path)`.

Benchmarks (all need a running server; I/O ones need `autovacuum=off` and a small `shared_buffers`):
`logam--1.1.sql` is generated by `make` from `logam--1.0.sql` + `logam--1.0--1.1.sql`; edit those, not it.
`bench/churn_diag.sh` (variance diagnostics), `bench/insert_scale.sh` (contention), `bench/ttl.sh`
(bloat vs writes), `bench/io.sh` (data-page writes), `bench/hintbits.sh` (post-load rewrites), `bench/counter.sh`,
`bench/hotrow.sh`, `bench/churn.sh` (WAL).
