# feas-06 — Phase 4B results: production class-aware allocation (bulk conformance)

Date: 2026-12-01. Research build: PG 19.0 + heapnd-{allocator, stamp,
classify, coord, bulk}.patch (stacked; byte-exact reconstruction of
/proj/pgsql/pg19-heapnd-src verified). Install: /proj/pgsql/install/19.0-heapnd.

## What was implemented (plan-04 §5.4, §10.5 roadmap item 4B)

Gate: "policy conformance, correctness and space bounds."

1. **Class-aware bulk packing (heap_multi_insert)** — the pre-4B packing
   loop admitted any tuple that fit, regardless of its lifetime class, and
   used the relation's fillfactor for the pack target.  Two conformance
   bugs in one: a cold tuple joined a hot page "merely because it fits"
   (plan-04 §5.4 explicitly prohibits consuming a hot page's reserve that
   way), and a hot page's reserve was consumed by packing at cold
   fillfactor.  Fixed: the page's class is recorded when the buffer is
   chosen; subsequent tuples whose class differs break the page loop (the
   outer loop re-classifies them onto their own class's page), and the
   packing test uses the class's fillfactor reserve
   (heapnd_class_savefreespace(), exported from hio.c).  Stock path
   byte-identical when steering is off.
2. **Extension size cap** — RelationGetBufferForTupleClass now caps
   num_pages at heapnd.batch_pages (32 default, max 64).  A large caller
   estimate (e.g. COPY's remaining-pages estimate) can no longer turn into
   a private multi-batch extent or an oversized budget charge (plan-04
   §6.6 bounds).
3. **Hot fillfactor default 65** — evidence-based (Phase 3 sweep): ff65
   captured the reference classifier's full benefit with a smaller reserve
   footprint than ff75; ff50 remains the aggressive option.  Cold default
   stays 100.

## Test results

### test/core/bulk-test.sh — 6/6 PASS

- T1 interleaved hot/cold COPY: zero mixed blocks (every tuple on its own
  class's page), all rows present.
- T2 reserve packing: hot pages hold ~0.61 rows per cold page row (FF65
  vs FF100), reserve preserved through COPY.
- T3 COPY FREEZE (BEGIN; CREATE; COPY FREEZE; COMMIT): all tuples carry
  the frozen hint bits (t_infomask 0x0300), zero mixed blocks.
- T4 kill switch: steering off packs stock (mixed blocks allowed).
- T5 extension cap: 16 claims on a 4500-row COPY, every claim at exactly
  batch_pages, none larger.
- T6 stamp full mode bulk: all-cold placement, all stamps zero.

### Regression — all green

test/core/stamp-test.sh 37/37; test/core/coord-test.sh 12/12; PG19 make check
243/243 (default) and 243/243 (observation mode).

## Phase 4B gate verdict: PASS

Policy conformance (bulk never consumes a hot reserve for a misfit tuple;
pack targets follow class fillfactor), correctness (regression suites
green, COPY FREEZE semantics intact), space bounds (extensions capped at
batch_pages, budget-charged).

## Phase 5 entry point

Reusable-range discovery on top of the coordination pool: bounded
FSM-based candidate sampling, the directory's logical-range identities,
abandoned-batch physical space rediscovery (the CLAIMING/HELD lanes whose
owners died before exhaustion), optional L1 telemetry.  The publication
token protocol (F07) is already in place for non-owner readers.
