# Phase 7.1 — Maintenance-locality measurements (feas-09)

**Gate: measurement complete, findings recorded. Status: PASS.**
Tooling: `bench/core/maint-measure.sh` + `bench/core/mm.sql` (committed). Raw run: stock
PostgreSQL 19.0 install (`/proj/pgsql/install/19.0`), treatments `heap` and `heapnd`
(plain-heap AM clone), 100k rows × 200B payload (~20 MB logical, 3031–3123 pages),
shared_buffers=128MB, autovacuum off, bgwriter LRU disabled (checkpoint does all
flushing), data checksums on (harness default). Both treatments agree within
checkpoint-timing noise — parity holds.

## 1. The measured write cycle of a fresh append range (insert → all-frozen)

Stages: insert, ckpt, full read pass, ckpt, vacuum×1, ckpt, vacuum×2 (idempotence
control), ckpt, one-tuple-per-page touch, ckpt, vacuum, ckpt, FREEZE, ckpt,
vacuum (post-freeze control), ckpt. Per-stage deltas of WAL generation,
pg_stat_io (per object/context), checkpoint flush counts, buffer-pool
residency/dirty counts and per-page visibility-map state (pg_visibility), plus
VM transitions between consecutive stages.

Headline (heapnd treatment; heap identical within noise):

| Stage | WAL delta | relation flush delta | VM transitions |
|---|---|---|---|
| insert | 27.3 MB | – | – |
| ckpt after insert | – | **25.5 MB (3042 pages)** | – |
| **first read pass (SELECT only)** | **21.5–24.9 MB** | – | **av_set ≈ 3030** |
| ckpt after read | – | **25.2 MB (all pages)** | – |
| vacuum #1 | 0.25 MB | ~0 (io_writes=1) | av_set 2, af_set 1 |
| vacuum #2 control | ~0 | ~0 | none — idempotent |
| touch (1 tuple/page) | 25.9 MB | – | **av_clear 3031 (every page)** |
| ckpt after touch | – | **26.0 MB (3170 pages)** | – |
| **vacuum #3 (plain)** | **22.0–23.4 MB** | – | **av_set 3123, af_set 3123** |
| ckpt after vacuum #3 | – | **26.0 MB (3169 pages)** | – |
| VACUUM (FREEZE) | 0.25 MB | ~0 (io_writes=1) | none — already frozen |
| vacuum #4 control | ~0 | ~0 | none — idempotent |

Summary: relation-main writes 104.1 MB, WAL 107.5 MB, **4.069 page-flushes per
page** from insert to all-frozen. Logical payload was 20 MB → the host wrote
≈ 211 MB (rel + WAL) ≈ **10.5× host write amplification** for a completely
benign timeline. Relation-main flushes alone: 4× relation size. WAL alone:
4.2× relation size.

## 2. Findings (all verified against PG19 source)

**F-7.1.1 — A fresh append range is physically written TWICE before any vacuum
runs.** The insert checkpoint flushes all pages (25.5 MB). Then the *first
sequential-scan read* opportunistically prunes every page and sets the VM
all-visible bit (`heap_page_prune_opt` from `heapgetpage`,
access/heap/heapam.c:639, `HEAP_PAGE_PRUNE_SET_VM`). That generates ~21–25 MB
of WAL (one full-page image per page — first modification after the checkpoint)
and re-dirties every page, so the next checkpoint flushes the whole relation
again (25.2 MB). VM ownership therefore does not belong to vacuum alone: any
read can trigger the second write cycle. Consequence for HeapND: the "cold
append range gets VM-set once and never revisited" assumption is false in PG19;
the second write cycle is unavoidable but *concentrated* in the first scan.

**F-7.1.2 — Page-granularity write amplification ~40×.** Touching exactly one
tuple per page (3031 tuples, ~654 KB logical) dirtied all 3123 pages and
cleared all_visible on all 3031 previously-VM'd pages; the checkpoint flushed
26.0 MB. Physical/logical ≈ 40× at 8 kB pages, and the VM benefit of the
previous write cycles is destroyed on every page. This is the fundamental NAND
argument: tuple-level dirtiness forces page-level (and VM-level) rewrites.
The touch also grew the relation (+92 pages): packed pages leave no HOT
headroom, so 3031 one-tuple updates spilled new versions to 92 fresh pages —
evidence for the class-fillfactor rationale.

**F-7.1.3 — Plain VACUUM opportunistically freezes whole pages, folding the
freeze cycle into the prune write.** After the touch, `VACUUM` (not FREEZE)
pruned the dead tuple on each page and froze **all 33 live tuples on every
page**, setting all_visible **and all_frozen** on all 3123 pages
(relrozenxid advanced to the current xid). Mechanism, verified in source:
`heap_prepare_freeze_tuple` (access/heap/heapam.c:7238+) builds a freeze plan
for every live tuple with `xmin < OldestXmin` (i.e. every committed tuple);
`do_freeze` fires opportunistically when the page needs a full-page image
anyway — first WAL modification after a checkpoint
(access/heap/pruneheap.c:804-822). Frozen state is recorded in the infomask
(t_xmin preserved, e.g. 673 visible in heap_page_items), so it is
in-place-cheap but the page still takes an FPI: vacuum #3 emitted 22–23 MB WAL
and re-dirtied all pages → one more full relation flush (26.0 MB). The
subsequent explicit `VACUUM (FREEZE)` was a no-op. Consequence: on PG19 the
freeze write cycle is *folded* into the prune write when checkpoint timing
allows — good for write concentration — but a single touch→checkpoint→vacuum
sequence still costs a full extra flush of the relation plus a WAL burst.
Whether opportunistic freeze fires is checkpoint-timing dependent (the
insert→touch→vacuum variant *without* an intervening checkpoint did not
freeze: af=0). This is a real source of run-to-run benchmark variance that
must be controlled when measuring freeze costs.

**F-7.1.4 — Vacuum idempotence holds; re-vacuum of an untouched table writes
~0.** vacuum #2 (control) generated no VM transitions and negligible IO. So
maintenance write reduction from better placement is not wasted by repeat
passes; the costs are the first-pass cycles above, not steady-state rescans.

**F-7.1.5 — Maintenance writes concentrate at three full-relation flush events,
not gradually.** Buffer-pool dirty counts flip from 0 → 3031/3123 in a single
stage each time (insert flush, post-read flush, post-touch flush,
post-freeze flush); between events, dirty count is ~0. Checkpoint interaction
(bgwriter disabled) confirms each flush is checkpoint-driven and attributable
to exactly one causal stage. There is no gradual trickle of maintenance
writes: the write budget is spent in bursts of ~relation size.

## 3. Implications for the HeapND design

1. **The biggest maintenance lever is avoiding the re-dirtying of pages whose
   tuples are not actually changing.** F-7.1.2 shows a single changed tuple
   re-writes an 8 kB page (~40×) and destroys VM state. HeapND's hot/cold
   separation directly attacks this: cold ranges keep their VM bits and their
   physical pages across unrelated updates; hot churn stays in hot ranges.
2. **F-7.1.1 caps how much a placement strategy can save on append-mostly
   data**: even a perfectly classified cold range is written twice (insert
   flush + first-scan prune/VM flush) before it can settle. Benefit models must
   count both cycles as the floor.
3. **F-7.1.3 means freeze cost is already partially amortized by PG19's
   opportunistic freeze** — the "expensive separate freeze pass" concern from
   plan-04 §12 is weaker on 19 than on older versions, but the WAL burst it
   creates (22–23 MB on a 25 MB table) must be modeled in the WAL-WA metric.
4. **Checkpoint-timing variance** (F-7.1.3 caveat) must be controlled in all
   future freeze/maintenance benchmarks: whether a checkpoint sits between
   modification and vacuum changes physical outcomes materially.

## 4. Tooling fixes made during this phase

- `mm_summary()` moved to plpgsql: SQL-language functions are eagerly
  validated at CREATE time and failed because `mm_t` did not exist yet.
- pg_stat_io object filter corrected to `relation` (PG19's object value;
  `relation_main` is not an object value in 19).
- `REPS` default no longer collides with harness.sh's default (user intent
  captured before sourcing).
- Verified multi-statement `psql -c` implicit-batch constraint again: VACUUM
  must be issued as its own `-c` invocation.
- `pageinspect` is the extension name providing `heap_page_items` /
  `get_raw_page`.

## 5. Evidence artifacts

- Runner + schema: `bench/core/maint-measure.sh`, `bench/core/mm.sql` (this commit).
- Two-treatment output captured during the run (raw numbers embedded in
  section 1 tables above).
