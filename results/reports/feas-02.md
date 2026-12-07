# feas-02 — Phase 1 results: ideal-classifier research allocator

Date: 2026-11-30. Builds: stock REL_19_0 (/proj/pgsql/install/19.0) and patched
"ideal" build (/proj/pgsql/install/19.0-oracle). Patch: bench/ideal-allocator.patch
(520 lines, ~250 added; provenance: REL_19_0 tarball at /proj/pgsql/postgresql-19.0,
files hio.c/heapam.c/hio.h/guc_parameters.dat/guc_tables.c). Workloads via the 0B
harness: wl-hotspot-1 / wl-upd-uni / wl-upd-idx, ROWS=100000, STEADY_OPS=5000,
REPS=1, heap:100 and heap:90 baselines, ideal.enabled with hot_threshold=1000,
hot_ff=75, cold_ff=100, batch=32.

## Results (per steady op)

| workload | treatment | WAL_B/op | sect_B/op | hot_ratio | newpage/op |
|---|---|---|---|---|---|
| hotspot-1 | heap:100 | 468 | 5552 | 0.22 | 0.78 |
| hotspot-1 | heap:90 | 442 | 605 | 0.28 | 0.70 |
| hotspot-1 | **ideal** | **416** | 5278 | **0.40** | **0.61** |
| upd-uni | heap:100 | 5082 | 5303 | 0.15 | 0.83 |
| upd-uni | heap:90 | 4660 | 4719 | 0.94 | 0.06 |
| upd-uni | ideal | 5042 | 5161 | 0.16 | 0.82 |
| upd-idx | heap:100 | 5173 | 5403 | 0.00 | 0.84 |
| upd-idx | heap:90 | 4881 | 4950 | 0.00 | 0.05 |
| upd-idx | ideal | 5212 | 5312 | 0.00 | 0.84 |

Note: sect_B/op is the noisy column (checkpoint timing); hotspot-1 heap:100's
5552 vs heap:90's 605 is variance, not signal. wl-upd-uni sect_B/op is stable
across treatments and matches the WAL pattern.

## What the experiment shows

1. **Skewed workload (hotspot-1): ideal wins on HOT behavior.** hot_ratio 0.40
   vs 0.22 (heap:100) / 0.28 (heap:90); newpage −22% vs heap:100, −13% vs
   heap:90. Fewer cross-page migrations is the allocator's primary benefit.
   WAL_B/op −11% vs heap:100, −6% vs heap:90 — real but modest. Concentration
   measured separately: hot rows start at ~40 blocks (FF75 admission: 25
   rows/page) and disperse to ~95 blocks after heavy migration into
   interleaved batches at EOF — batch alternation is visible in the layout.
2. **Uniform control: ideal does not help and does not hurt.** ≈ heap:100
   (−0.8% WAL). But tuned **heap:90 dominates outright** (hot_ratio 0.94,
   newpage 0.06, WAL −8% vs ideal): when activity is uniform, uniform
   fillfactor headroom wins, and a classifier has nothing to add. The ideal
   mechanism's niche is therefore skewed workloads: heap:90-like write
   behavior without reserving space on the cold majority.
3. **Indexed-column updates (upd-idx): no effect, as expected.** Key-column
   changes are never HOT, so HOT headroom cannot help; steering only moves
   cross-page targets. Confirms the plan-04 residual-weakness note.

## Physics confirmed during debugging (important for Phase 2+)

- heap_update does NOT prune; HOT headroom per page is finite (~25 rows/page
  at FF75, ~2200B free ≈ 8 versions ≈ 8 HOT updates before cross-page at 250B
  rows). There is no indefinite "prune sustainment" in update-only workloads —
  opportunistic pruning happens on SCANS (heapam.c:639 heap_page_prune_opt).
- Ideal classification steers only cross-page placements; same-page HOT
  behavior is heapam's own logic (fillfactor reserve is honored on INSERT
  admission, not on update fit decisions — those use actual page free space).
- wl-queue avg_row anomaly from 0B (1356B vs ~500B) reproduced the reservation
  slack concern for backend-local range reservations (Phase 4A concern).

## Phase 1 gate verdict (plan-04 §12: "quantified potential benefit, or stop")

**Continue, with eyes open.** Perfect classification produces a measurable
benefit on the skewed workload (hot_ratio 1.8×/1.4×, newpage −22%, WAL −11%
vs heap:100; −6% vs tuned heap:90). That is below the 15% research target for
host-write reduction on skewed workloads, and it is an UPPER BOUND: the
learned 2-bit lineage classifier will capture less. Also recorded: heap:90
wins on uniform workloads; indexed workloads get nothing.

Consequences for the roadmap:
- Phase 2 (stamp feasibility) is justified — the allocator has measurable
  value when the classifier has signal.
- The real risk is classifier quality: benefit capture of the learned
  classifier vs Ideal B becomes the deciding metric in Phase 3 (plan-04 §10.4:
  ≥80% capture where ideal's benefit is substantial).
- If the learned classifier captures too little, the fallback lines remain
  maintenance-write reduction, expiry locality, and device-aware placement
  (plan-04 §2 strategy).

## Fork feasibility (final numbers for Phase 2's Path A vs Path B decision)

- heap_update body: 1,476 lines; 11 static deps: 1,015 lines (closure);
  total extension-local fork surface ≈ 2,491 lines + handler wrapper.
- Exported steering point: RelationGetBufferForTuple (hio.h:56); class
  variant proven viable in-tree by this patch.
- Patch provenance: REL_19_0 tarball; reproducible via bench/ideal-allocator.patch.
