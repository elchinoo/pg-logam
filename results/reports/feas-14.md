# Phase 9 — FDP continuation (feas-14)

**Gate: FDP-4 per-relation lifetime policies implemented and validated; the
hardware-dependent track explicitly gated. Status: PASS (implementable part),
BLOCKED (device part).**
Patch: `postgres/patches/history/heapnd-fdp4.patch` (top of stack; chain
verified: pristine + 13 patches == research tree).

## FDP-3 — qualification on real hardware: BLOCKED

No FDP-capable NVMe device is available (FDP-0, tmp/fdp-00.md in the old
layout: kernel 7.0.0-44 has >= 6.16 write-stream plumbing, but both local
devices report max_write_streams=0). The qualification protocol stands in
plan/plan-04-fdp.md (hint -> stream -> placement ID -> HBMW/MBMW interval
WAF). Nothing to execute without hardware.

## FDP-4 — per-relation lifetime overrides: IMPLEMENTED + VALIDATED

FDP-2 hinted whole-file categories (WAL/temp/main/meta) because heap/index/
toast are indistinguishable at the md layer (SMgrLocator carries no relkind).
FDP-4 closes that gap the right way: the relcache knows relkind.

- `write_placement.c` gains a backend-local, bounded (256-entry) per-relation
  policy map keyed by RelFileLocator; `pg_set/get_relation_write_lifetime()`.
- `relcache.c` registers the override at both relation build paths
  (RelationBuildDesc and RelationBuildLocalRelation, covering open and
  CREATE): relnamespace==pg_catalog -> catalog class; relkind==index ->
  index class; relkind==toast -> toast class. relkind is identical in every
  backend, so per-inode policies are consistent cluster-wide.
- `md.c` main-fork open/create applies the override instead of the fork
  default when one is registered (meta forks keep the category path).
- GUCs: `heapnd.fdp_catalog_lifetime` (default medium),
  `heapnd.fdp_index_lifetime` (long), `heapnd.fdp_toast_lifetime` (long),
  inserted in alphabetical order in guc_parameters.dat (the generator enforces
  it).

Validation (advisory hints only, no hardware): with
main=long, index=extreme, toast=medium, catalog=short, trace shows
32 short + 3 extreme + 2 medium applied to `rel` files out of 37 (81 total
including fork defaults). The CREATE-path hook was the missing piece
(freshly created relations are built by RelationBuildLocalRelation, not
RelationBuildDesc). Full battery green: test-core, test-postgres,
differential, test-extension.

## FDP-5 — per-I/O placement at buffer flush: DOCUMENTED BOUNDARY

F_SET_RW_HINT is a per-inode hint: every write to the file inherits it, so it
cannot express per-I/O/per-block placement. Per-I/O placement requires
block-layer write streams (io_uring write_stream, merged >= 6.16) or NVMe
passthrough. PG19 does ship io_method=io_uring, so the integration path
exists, but validating it (and any WAF claim) requires an FDP-capable
device; QEMU emulation validates propagation only, never WAF. Recorded as
the boundary; no code claimed.

## FDP-6/7/8 — range-aware integration, combined qualification, adaptive
streams: BLOCKED on hardware

## Engineering notes

- `heapnd-import-tail.patch` and `heapnd-harden.patch` were corrected during
  chain maintenance: debug elog traces removed, an unterminated comment
  closed, and `pg_atomic_add_u64` fixed to the real API
  `pg_atomic_add_fetch_u64` (compile-breaking undefined reference).
- Chain-verification contamination lesson: a partially-applied patch
  (context mismatch in one hunk, others applied) silently contaminated a
  verification tree; verification trees must be rebuilt fresh, and failed
  applications must never be diffed against.
- The guc_parameters.dat generator enforces alphabetical ordering of custom
  GUC names (build error if violated).
