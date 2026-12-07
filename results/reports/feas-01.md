# feas-01 — Phase 1: fork feasibility inventory (PG 19.0)

Pin: PostgreSQL **REL_19_0 release tarball** at /proj/pgsql/postgresql-19.0
(not a git clone; pin = release tarball; pg_config.h: PG_MAJORVERSION 19).
Provenance rule from plan-04: every copied function must record
version/file/modifications; CI must fail on unexpected upstream change.

## 1. Callback structure (what we would have to fork)

- TAM callback: `heapam_tuple_update` (heapam_handler.c:224) — thin wrapper:
  fetch tuple from slot, stamp table oid, call `heap_update`, map result to
  TU_UpdateIndexes. Own file-local statics are for rewrite/sample paths, not
  the update path.
- Core: `heap_update` (heapam.c:3271–4747, ~1,476 lines).
- Inserts: `heapam_tuple_insert`/`heapam_multi_insert` wrappers → heap_insert /
  heap_multi_insert → `heap_prepare_insert` (static, heapam.c:60).

## 2. Static (file-private) dependencies of heap_update — closure, 11 functions, ~1,015 lines

| function | lines | notes |
|---|---|---|
| compute_new_xmax_infomask | 263 | xmax/infomask computation; calls GetMultiXactIdHintBits |
| log_heap_update | 233 | WAL for update (needed for WAL fidelity) |
| ExtractReplicaIdentity | 98 | replica identity cols |
| check_lock_if_inplace_updateable_rel | 76 | inplace-update relation lock |
| HeapDetermineColumnsInfo | 79 | modified-column detection (drives HOT decision) |
| DoesMultiXactIdConflict | 69 | multixact conflict |
| GetMultiXactIdHintBits | 68 | multixact hint bits |
| log_heap_new_cid | 65 | WAL new cid (logical decoding) |
| check_inplace_rel_lock | 30 | inplace update check |
| heap_acquire_tuplock | 28 | tuple locking entry |
| MultiXactIdWait | 6 | wrapper |
Total copied surface for a full extension-local fork of the update path:
~1,476 + ~1,015 ≈ **2,491 lines of heapam.c internals** + the handler
wrapper + includes. Insert path adds heap_prepare_insert + insert bodies if
forked (plan: verify stamp-zero instead of forking inserts first).

## 3. Exported integration points (usable from an extension)

- `RelationGetBufferForTuple` (hio.h:56) — the actual page-selection function
  used by insert, update (non-HOT branch, heapam.c:~4020) and multi-insert.
- `RelationPutHeapTuple`, `RelationAddExtraBlocks`, GetBulkInsertState etc.
- The rest of heapam's public API (heapam.h) — visibility, prune, freeze,
  vacuum all stay stock.

## 4. The steering point (verified)

In `heap_update` the branch `need_toast || newtupsize > pagefree` (~3860):
temporarily locks the old tuple, releases the buffer lock, does TOAST work,
then either revalidates the SAME page (possible per stock protocol) or selects
a new target via `RelationGetBufferForTuple` (~4020). HOT/non-HOT decision at
~4093 comes AFTER target selection. Class-aware steering must:
- preserve the same-page revalidation exactly (never force a cross-page move);
- only choose the target when the stock path actually needs one;
- set the lineage stamp on the post-TOAST physical tuple (TOAST happens in
  this branch, before WAL).

## 5. Prototype paths (per plan-04 §12 Phase 1)

- **Path A — minimal core patch (research instrument).** A patched postgres
  build with a small Ideal allocator in hio.c (per-class sequential block
  runs from EOF, per-class fillfactor target) and ~30 lines of caller changes
  in heapam.c to classify by tuple attribute (Ideal = key-range rule readable
  from the tuple itself) and steer. Zero copied heap code; requires a modified
  server build; the cheapest way to answer "does perfect lifetime-aware
  placement reduce host writes / improve HOT".
- **Path B — extension-local fork.** ~2.5k lines copied internals + wrapper,
  with provenance and upstream-sync machinery. Only worth it if Path A's
  Ideal shows real benefit.

**Decision: build Path A first.** A negative Ideal result stops the hot/cold
line here per plan-04; a positive one justifies the fork investment in Path B.

## 6. Next concrete steps

1. Copy the PG19 source to a scratch build dir; configure --enable-cassert
   --prefix=/proj/pgsql/install/19.0-Ideal.
2. hio.c: RelationGetBufferForTupleClass() — per-class sequential runs,
   batches of 32 pages from EOF, per-class fillfactor target (hot ~75,
   cold ~100), FSM bypass for class runs, ordinary fallback when disabled.
3. heapam.c: classify new tuple by attribute 1 (id) vs Ideal.hot_threshold
   GUC; steer insert + non-HOT update target selection; preserve same-page.
4. ideal classifier workloads through the 0B harness: wl-upd-uni (uniform control),
   wl-hotspot-1 (1% hot = id range), wl-upd-idx (non-HOT heavy), plus
   heap:100/heap:90 baselines. Measure: hot_ratio, newpage/op, WAL/op,
   sectors/op, per-class purity, post-promotion same-page rate.
