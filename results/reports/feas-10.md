# Phase 7.2 — TTL/expiry classes prototype (feas-10)

**Gate: prototype implemented, expiry-locality measured. Status: PASS.**

Adds expiry buckets to the HeapND allocation-class space on top of hot/cold,
and measures whether rows that share an expiration window, once placed in
their own classes, die *together* — physically.

## 1. Implementation (research-tree patch `heapnd-ttl.patch`, top of stack)

- `HEAPND_NUM_CLASSES 6` in heapnd_coord.h: classes 0 = cold, 1 = hot,
  2..5 = expiry buckets. Lanes, per-backend state arrays, owner-cleanup
  loops and class normalization widened accordingly; buckets share the cold
  fillfactor and identical lane semantics.
- `heapnd.ttl_buckets` GUC (USERSET, 0 = disabled, max 4): demo insert-routing
  stand-in for an application-declared expiration lifetime. When > 0,
  `heapnd_insert_class()` routes INSERTs to class `2 + (id % buckets)` off the
  first bigint attribute (same keying as `heapnd_classify`); otherwise it
  falls back to the update-side classifier. Updates keep the normal classifier
  path. Multi-insert batch-breaking uses the insert-class routing so a batch
  never packs two buckets into one page.
- No destructive reuse, reset, hole-punch or discard — placement evidence
  only, per plan-04 §12.

## 2. Expiry-locality experiment (bench/core/ttl-measure.sh)

100k rows (id 1..100000, 200B payload, ~3031 pages), expiry window = id mod 4
(arrival order interleaves windows), then expire window 0
(`DELETE WHERE id % 4 = 0`, 25k rows). Baseline: allocator on, ttl_buckets=0
(all cold — every page holds rows of all four windows). TTL: ttl_buckets=4.
Autovac off, bgwriter LRU off, read pass + checkpoint before the delete so
first-touch hint-bit dirtying is settled and does not pollute the delete
stage.

| Measurement | baseline | ttl | ratio |
|---|---|---|---|
| Blocks per bucket | 3031 (all pages) | 758 | **4.0×** |
| DELETE+ckpt relation-main flush | 24.85 MB | 6.22 MB | **4.0×** |
| DELETE WAL delta | ~25.4 MB | ~7.5 MB | **3.4×** |
| VACUUM+ckpt relation-main flush | 24.87 MB | 6.27 MB | **4.0×** |
| VM all-visible preserved on untouched buckets | 0 | ~2274 pages | — |

Every bucket in the baseline touches every block; in the TTL treatment each
bucket occupies 758 bucket-pure pages (batches interleave only at the
32-block batch granularity, never inside a page). Expiring one window
dirties ~760 pages instead of ~3033, and vacuum prunes ~766 pages instead of
~3036. WAL shows the same concentration (FPIs follow the same pages).

## 3. Findings

**F-7.2.1 — Expiry classes make expiration physically local.** Both the
expire (DELETE) write cycle and the subsequent prune cycle concentrate on
exactly the expired bucket's pages: ~4× less relation-main write and ~3.4×
less WAL for one expired window out of four. This is the same mechanism
family as hot/cold separation, but the classifier is application-declared
(expiration time), not learned — accuracy is perfect by construction and no
lineage stamps are needed. For NAND: expired ranges become uniformly dead
and stop participating in rewrite cycles, and their VM state survives.

**F-7.2.2 — The win is page purity, not range contiguity.** Buckets
interleave at 32-block batch granularity (lane rounds) and their min/max
block ranges overlap, yet the full win materializes because flush units are
pages. Large contiguous reserved extents are not required for expiry
locality — corroborating plan-04's small-batch design choice.

**F-7.2.3 — Boundaries are not free.** The ttl treatment's relation is a few
pages larger (3072 vs 3040 relpages): per-bucket batches leave tail-page
slack, the same space cost as hot/cold fillfactor. Quantifiable and small
(~1%).

**F-7.2.4 — First-touch hint-bit dirtying is a benchmark hazard for
delete-locality measurements.** Without the settling read pass, the DELETE
itself dirties every page in both treatments (F-7.1.1's first-scan effect),
masking the locality entirely. All future expiry/maintenance benchmarks must
settle hint bits before measuring a modification stage.

## 4. Engineering notes

- **Build-race lesson (codified):** never run edits and builds in the same
  parallel tool-call block — the build compiled the pre-fix source and
  installed a stale binary that stack-smashed in the exit callback
  (`inactive_transition[2]` vs 6-class loop). Caught via gdb backtrace
  (`__stack_chk_fail` at heapnd_exit_cb epilogue), fixed by sequential
  rebuild. Detection rule: always compare `.o`/`.c` mtimes after a suspected
  stale build.
- The unused-class-array widen surfaced one real pre-existing-latent issue
  (`inactive_transition[2]` overflow for classes 2..5), now fixed and covered
  by the multi-class path in dir/coord suites.
- Regression battery after this patch: stamp 37/37, coord 12/12, bulk 6/6,
  dir 6/6, isolation 6/6, fdp 5/5, crash 3/3, diff PASS, make check 243/243
  (obs and full configs).
- Contribs pg_visibility, pageinspect, pg_buffercache installed into the
  research install (they were only in the stock install).

## 5. What this prototype deliberately does NOT do

- No per-relation TTL policy plumbing (reloption/catalog); routing is a GUC
  demo keyed on the first bigint attribute.
- No expiry-aware reclamation (no destructive reset/discard — prohibited v1).
- No persistent expiry-directory metadata; lanes remain advisory.
- Not yet integrated with the learned classifier: a row updated after
  expiry-class insert follows the update-side classifier and can migrate
  hot, leaving its bucket's page — acceptable for the measurement, and a real
  design question for later phases (does TTL routing override lineage
  promotion or vice versa).
