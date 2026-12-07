# HeapND — consolidated implementation contract (plan 04, amended)

Status: THE single authoritative implementation contract. Supersedes
tmp/plan-01/02/03.md (historical reference only). Amended per the final
review (verdict: GO for Phases 0A, 0B, 1; findings F01–F16 folded into the
relevant sections and appendices). The reviewer explicitly recommended no
Plan 05 — amendments live here.

**Naming:** the perfect-knowledge reference classifier, called "oracle" in
the review documents, is renamed **"reference classifier"** (and "idealized
placement") to avoid any confusion with Oracle Corp. Its controls A/B/C are
now Reference A/B/C. All other content is unchanged.

Amendment summary:

| Finding | Resolution |
|---|---|
| F01 omitted specs | Appendices A–F make this document self-contained |
| F02 fork feasibility | §12 Phase 1 mandatory deliverables; two prototype paths |
| F03 stamp-zero not guaranteed | §4.3 explicit clear-bit policy + regression matrix |
| F04 config scope | Appendix E configuration contract |
| F05 reservation cleanup late | §12 Phase 4A owns reservation-ownership cleanup |
| F06 coalescing vs reservations | §6.3 three stable identities; no coalescing over outstanding reservations |
| F07 atomic publication | §6.2 token-based validation protocol |
| F08 format enforcement | §7 separate experimental TAM recommended |
| F09 oracle definition | §10.1 formal Y(t,H,K) + horizon sweep |
| F10 deferred-work bias | Appendix A measurement boundaries (staged runs) |
| F11 fillfactor counter-effect | §10.2 hot fillfactor sweep 95/85/75/65/50 |
| F12 purity semantics | §10.3 metric definitions |
| F13 XID cases | §4.2 complete case table restored |
| F14 fold duration | §9.1 timeout/duration/transaction semantics |
| F15 observability/verify_heap | Appendix D restored |
| F16 thresholds | §10.4 Gate C: threshold restricted to 2–3 |

---

## 1. What this project is

HeapND is a PostgreSQL extension research project: reduce the total storage
work PostgreSQL and the SSD perform — host writes first, NAND/device write
amplification when hardware telemetry is available — while preserving
PostgreSQL correctness, compatibility, and operational behavior. The existing
1.3 extension (placement wrapper + delta counters) is the stable baseline.
The hot/cold lifetime-separation mechanism is an experimental line that must
prove its hypothesis cheaply before earning complexity.

Strategic principle (evidence-based): the largest measured wins came from
*eliminating* work (delta counters ~12×, partition expiry ~58×, COPY FREEZE
~3×), not from rearranging it (placement alone: ~0% host-write change on
NVMe, DESIGN.md §16a). Every new mechanism must state which work it
eliminates or reduces, and how that will be measured.

## 2. Architecture principles (final)

1. **Heap remains the final validator.** HeapND proposes pages; PostgreSQL
   decides. Stale hints, concurrent allocators, and metadata loss degrade to
   worse placement, never corruption.
2. **Advisory, loss-safe metadata.** Directory and heat map may vanish on
   restart; losing them never makes a page unsafe. But advisory data still
   requires memory safety, synchronization, and reference validity (§6.2) —
   "advisory" describes semantics, not code quality.
3. **Soft stream isolation.** Bounded effort toward the preferred class;
   bounded fallback to any valid heap destination; contamination recorded.
   An optimization failure never becomes a failed write.
4. **Preserve all same-page updates** (HOT and non-HOT same-page). Formal
   wording: *lifetime classification never overrides an otherwise eligible
   same-page placement at the corresponding point in PostgreSQL's normal
   allocation protocol* — including revalidation after lock release and the
   case where the original page wins after rechecks. Identical physical
   placement to a stock-heap execution under concurrency is not guaranteed
   and is not the goal. HeapND adds no independent search/prune to prove
   theoretical same-page reuse; it preserves the stock protocol.
5. **Birth-only stamps; no proactive migration.**
6. **Kill switch + safe fallback at every layer** (§4.4).
7. **Separate allocation state, allocation class, measured activity.** Class
   is immutable per retained generation; activity is telemetry; state is
   allocator bookkeeping. No field overloads another.
8. **Coordination is not authority.** PostgreSQL owns visibility, pages,
   relation size, and physical identity. HeapND owns preferences, estimates,
   and statistics. Soft isolation tolerates wrong classification; it does
   not tolerate unsafe synchronization.

## 3. Physical layout: the interleaving constraint

Three granularities: heap page (8 KiB), allocation batch (32–64 pages,
256–512 KiB), lifetime-class range (2–32 MiB logical, experimental).

A PostgreSQL relation file has one logical end-of-file. Two concurrently
growing class streams cannot both extend contiguously at the tail: batches
interleave (C1 C2 H1 H2 C3…), and a class cannot later extend an earlier
range contiguously because another class now occupies the following blocks.

**Adopted: class batches with coalescing.** Streams allocate 256 KiB batches;
adjacent batches of the same class coalesce into logical ranges in the
directory. Contiguity is emergent, not reserved; reservation slack stays
minimal, and the degree of clustering becomes an experimental outcome rather
than an allocation requirement. Alternatives benchmarked later: pre-extended
multi-MB ranges, single-growing-tail. Separate storage objects per class
deferred. Never promise simultaneously growing contiguous ranges without the
mechanism that makes them possible; if benchmarks show no benefit from large
contiguous ranges, pre-extension slack is unjustified.

## 4. Lineage classifier

### 4.1 Encoding and transition (final)

Bits 0x1800 of `t_infomask2` (verified in REL_19_STABLE); four confidence
states (none/candidate/repeated/strong); promotion threshold default 2.
Single transition on each UPDATE:

```
S_new = min(3, max(0, S_old - age/window) + 1)
```

decode → validate age → decay → increment → saturate → encode. Placement
uses the prospective new stamp. It is a recurring-update detector, not a
rate estimator: fractional age is forgotten at each new `xmin`; the boundary
at exactly one window per update is sharp. No extra bits, timestamps,
probabilistic transitions, or caches until this mechanism is measured. The
algorithm is frozen pending measurements; characterize behavior across update
patterns instead of refining it further.

Explicit modes: `decay_mode = none | xid`; `window` strictly positive when
`xid` (window=0 must not silently become "decay disabled").

### 4.2 Clock contract and complete XID case table (F13)

- Cluster-level allocation horizon (e.g. `ReadNextFullTransactionId()`),
  never the updater's own XID; the helper must never allocate an XID, and
  never uses transaction age to establish actual visibility.
- Per-tuple acquisition adds `XidGenLock` shared-mode traffic to paths that
  otherwise need none (a million-row UPDATE would take it a million times).
  Implement a clock abstraction with a sampling policy — per-statement,
  per-N-updates, time-based, or hybrid — chosen by measurement in Phase 3.
- Stale-sample rule: cached sample preceding a tuple's XID → controlled
  resample or conservative classification; never unsigned underflow.
  Wraparound uses core full-XID/transaction-age helpers; no custom semantics.

Case table (Phase 2 spec must implement and test each row):

| Previous tuple state | Behavior |
|---|---|
| Frozen (`HeapTupleHeaderXminFrozen`) | effective score 0 (policy; vacuum indirectly influences classification) |
| Invalid/special XID | conservative zero effective score where legally applicable |
| Normal older XID | validated activity age |
| Same transaction | defined zero-age policy |
| Current transaction's subtransaction | defined policy |
| XID newer than cached clock sample | resample or classify conservatively |
| XID wraparound | core full-XID/age semantics |
| Long-running txn with old xmin | accepted false-cold possibility (documented; benchmarked Phase 5; no persistent timestamp added) |
| Configuration window change | reinterprets existing stamps; benchmark epochs invalidated with stabilization time |
| Update fails before creating a version | no new stamp persisted |
| Version created then aborted | standard MVCC cleanup; surviving lineage unaffected |

### 4.3 Persistence policy — stamp-zero is explicit, not assumed (F03)

`heap_prepare_insert()` clears `HEAP2_XACT_MASK` from `t_infomask2`, which
does **not** cover 0x1800. Stock insertion therefore does not guarantee
stamp-zero — freshly formed tuples happen to have zero spare bits, but that
is not a physical-format guarantee (INSERT SELECT from a stamped table,
composite records, and reconstruction paths must not leak bits).

Policy: every new lineage begins with stamp zero via an explicit
`heapnd_stamp_clear()` applied to an **owned, writable** tuple representation,
and the audit must show the result survives TOAST reconstruction (the stored
stamp lives on the post-TOAST physical tuple). Never mutate a tuple header
belonging to a pinned existing heap page merely because a slot references it.

Regression matrix (decides whether existing wrappers suffice):

| Operation | Expected stamp |
|---|---|
| Ordinary INSERT | 0 |
| INSERT SELECT from stamped HeapND table | 0 |
| CTAS | 0 |
| COPY / COPY FREEZE | 0 |
| INSERT with composite records | 0 |
| INSERT with TOAST reconstruction | 0 |
| Speculative INSERT | 0 |
| Partition-key update causing row movement | explicit reset policy |
| Successful in-relation UPDATE | correct inherited value |

Other persistence rules (final): reset on VACUUM FULL/CLUSTER/REPACK/ALTER
rewrite; preserved through qualified physical-replication WAL paths;
re-derived on logical replication; stripped on conversion to heap. Stamp
must be set on the physical tuple *before* WAL record construction (heap WAL
carries `t_infomask2`; redo reconstructs it). 1.3's pg_upgrade results do
not transfer to the private-format build.

### 4.4 Kill-switch modes

| Mode | Existing stamps readable | New stamps written | Steering |
|---|---|---|---|
| Legacy (default off) | n/a (zero) | no | no |
| Observation (Policy A) | yes | yes | no |
| Full | yes | yes | yes |
| Classifier disabled (Policy B) | yes (stale) | no — new versions stamped 0 | no |
| Format conversion (Policy C) | removed via explicit rewrite | no | no |

A = ordinary placement kill switch (history intact, resume instantly).
B = explicitly disable computation; re-enable produces a documented mixture
that re-learns. C = operator-requested physical conversion only; never
automatic. A kill switch is never presented as format removal. Disabling the
classifier does not turn an F1 relation into F0 (§7).

## 5. Allocator

### 5.1 Integration sequence (PG 19, verified)

Validate/lock old tuple → prepare new tuple (TOAST, physical length, stamp)
→ stock protocol decides if another page is needed → same page: preserve /
new target: class-aware selection inside stock lock ordering and source-page
rechecks → HOT/index decision → normal completion + WAL. No early rule like
"stamp ≥ 2 → allocate hot page"; never permanently exclude the source page
after a failed first free-space check. The stock path may release the source
buffer's content lock (pin retained) during TOAST/allocation work and
reacquire; the fork must inherit that sequencing exactly, including VM pins
and source/destination lock ordering.

### 5.2 Policy order

(1) same-page update → (2) active page in preferred stream → (3) compatible
reusable space → (4) extend within budget → (5) cross-stream/FSM fallback.
Bounded effort at each step; candidate discovery outside the critical
storage op; final validation inside the normal buffer protocol.

### 5.3 TOCTOU (final rule)

Class eligibility + space check happen under the exclusive buffer lock at
final selection; the 1.3 share-lock check-then-release admission is
insufficient for strict guarantees (retained only for advisory prefetch).

### 5.4 Per-class fillfactor and INSERT/COPY

Two independent requirements: initialize stamp zero (§4.3 explicit policy)
vs enforce class-specific allocation/fillfactor (stock wrappers may not).
Stock heap applies relation fillfactor; bulk multi-insert does its own
per-page accounting. Guarantees:

- Default cold insert: stock behavior acceptable when it matches policy.
- Explicit hot insert: verified hot-class allocation with reserved headroom.
- Any unenforceable preference recorded as fallback/contamination.
- Bulk insertion must not consume a hot page's reserve merely because the
  first tuple fits.
Conformance tests — not just benchmarks — gate whether bulk placement gets
forked/adapted. Never mutate `rd_options`. Never mutate `rd_tableam` beyond
the existing index-scan workaround.

**Factual rule for docs:** 1.3's `LOGAM_BULK_HEAP` restores the caller's
original options (`o = options`); only `native` retains HeapND's
FSM-skipping option; `heap` may still receive SKIP_FSM if the caller
supplied it. CTAS/matview refresh use the single-tuple callback with a
BulkInsertState.

### 5.5 Batch reservations and cleanup ownership (F05)

Backends hold bounded page batches (default 32 pages, max 64) from shared
class ranges — never private multi-MB extents. Initial bounds: ≤4 active
lanes per class, ≤1 outstanding batch per lane (~2 MiB nominal reservation
per relation across two classes).

Two distinct recovery mechanisms:

- **Reservation-ownership cleanup (Phase 4A, mandatory from introduction):**
  reservations can be abandoned by ERROR, subtransaction abort, cancel,
  disconnect, termination, or silent completion. Ownership has an explicit
  lifetime and cleanup path from day one — otherwise lanes exhaust and
  coordination silently degrades (correct via fallback, but inert). Use
  PostgreSQL-compatible resource/error cleanup; never identify owners by OS
  PID alone (reusable); distinguish backend-local placement reservations
  from transaction-owned changes and account for prepared transactions.
- **Physical space rediscovery (Phase 5):** reusable space left inside
  abandoned batches; PostgreSQL owns page contents, so this can lag.

### 5.6 Fallback termination

```
for attempt in 0..max_preferred_attempts(8):
    candidate = find_preferred_candidate()
    if !candidate.valid: break
    if validate_candidate(candidate): return candidate
return allocate_using_heap_fallback()
```

Fallback never catches/suppresses genuine PostgreSQL errors (corruption,
cancel, disk failure). Unbounded search is a bug.

## 6. Coordination and the advisory directory

### 6.1 Staging

Phase 4A delivers **minimal production coordination**: fixed, bounded,
preload-initialized shared-memory pool (hash entries/chunks shared across
relations), batch reservations, generations, lock ordering, kill-switch
semantics, exhaustion behavior, reservation-ownership cleanup (§5.5).
Phase 5 extends: full directory, reusable-range candidate discovery,
physical space rediscovery, optional L1 telemetry. Fixed pool chosen for
predictable memory/lifetime and simple discovery; DSM/DSA deferred unless
justified. Enabling requires preload/restart in v1.

### 6.2 Concurrency contract (mandatory) + publication protocol (F07)

Advisory data can still cause failures through unsafe code: stale relation
identity → candidate into another generation; stale block after truncate →
read past EOF; entry evicted mid-read → use-after-free; slot reuse → ABA;
stale reservation → contradictory allocations; lock inversion → deadlock;
unbounded retries → starvation; allocation failure in a critical section →
error escalation/PANIC. Rules:

- Never do candidate discovery or directory allocation while holding a heap
  buffer content lock.
- Never hold a directory lock while waiting for a heap buffer.
- Never allocate or evict directory memory inside a PostgreSQL critical
  section.
- Under the final buffer lock: only a bounded, nonblocking check; on
  failure, release/retry via the normal buffer protocol.
- Validate relation physical identity (RelFileLocator + generation) and
  block < relation size before candidate use; recheck under locks.
- Exhaustion: bounded eviction of an eligible inactive entry, else skip
  creation, take the no-directory path, increment an observable counter. No
  global eviction sweep per tuple update.

Publication protocol: directory memory uses **fixed stable slots** whose
storage cannot disappear for the segment's lifetime. Candidates are copied
descriptor snapshots taken under the directory lock:

```c
typedef struct LogamCandidate
{
    RelFileLocator locator;
    BlockNumber    block;
    uint32         directory_slot;
    uint64         expected_token;  /* published generation+class version */
    uint8          preferred_class;
} LogamCandidate;
```

The token is atomically published (PostgreSQL atomic APIs + defined memory
ordering), never reusable in a way that lets a stale candidate validate.
Final check is bounded and advisory: a class change after validation is
recorded as contamination, never unsafe page use, never authorization for
destructive operations.

### 6.3 Identities and coalescing (F06)

Three independent identities: **relation generation** (physical lifetime),
**batch reservation ID** (stable allocation coordination), **logical range
ID** (coalesced classification summary). Coalescing logical ranges must
never invalidate active batch reservations. Simplest v1 rule: ranges with
outstanding reservations are not coalesced; merge after release.

Directory entry (conceptual): first_block, block_count, generation,
preferred_class, allocation_state, flags, estimated_free_pages. Invariant:
losing the directory never makes a page unsafe; unknown = conservative;
never infer free. Reuse = normal validated heap insertion into verified
free space; `heapnd_try_recycle`'s 90%-free runs are candidates, nothing
more. Destructive reset/hole-punch/discard/expiry-retirement prohibited
in v1.

### 6.4 Class semantics under eviction

`allocation_class` applies to a retained generation; `class_known` says
whether history is currently held. After eviction/restart, historical class
is UNKNOWN; rediscovery/reassignment is advisory and says nothing about
existing tuples in the range. Benchmark accounting preserves class evidence
in external traces, immune to eviction.

### 6.5 Reusable-range discovery

No full vacuum fork. Lazy, bounded FSM-based sampling first; optional
post-vacuum summary refresh via the inherited vacuum callback wrapper;
targeted FSM search as prototype. Explicit budgets: max probes per request,
max range inspections, max retries, max maintenance work per interval, max
retained candidates per relation. FSM remains the free-space source; the
directory only organizes candidates. If existing interfaces can't yield
efficient discovery, measure the limitation before proposing a core hook.

### 6.6 Space and metadata budgets (amended: global budget)

Categories: live footprint; MVCC debt; intentional fillfactor reserve;
reusable free space; allocation reservation slack; stranded space. The hard
runtime budget controls **extra space reserved or withheld by HeapND** — it
never blocks allocation that MVCC or tuple growth legitimately requires.

Bounds: batch 32 pages (max 64); ≤4 lanes/class; ≤1 outstanding batch/lane;
metadata ≤64 MiB/instance; ≤8 preferred attempts. Per-relation nominal
reservation ≈ 2 MiB, but with N active relations the instance-wide exposure
is `relations × classes × lanes × outstanding batches × batch bytes` (e.g.
1,000 relations ≈ 1.95 GiB worst case) — so an **instance-wide reservation
budget** is required in addition to per-relation limits. Track actual unused
reservation bytes separately from the theoretical maximum. Total exposure
also includes open-range slack, abandoned pages, fallback extension, and
metadata.

## 7. Physical format (F08: separate TAM recommended)

- States: **F0** heap-compatible (no private bits), **F1** stamp-enabled.
  F1 relations contain a mixture of zero and nonzero stamps; arbitrary page
  sampling cannot prove F0.
- **Recommended: separate experimental TableAM** (`heapnd` = stable F0;
  `heapnd_hotcold` = F1, explicitly qualified PG19 builds). Benefits:
  explicit opt-in, differential benchmarks coexist, existing users
  unaffected, clear conversion/downgrade path, version-specific fork
  isolation. Final decision at Phase 2 spec, default yes.
- The AM identity may serve as the conservative declaration that a relation
  may contain F1 tuples — evaluate before adding a separate persistent
  format registry (catalog consistency/DDL/dump/invalidation costs). Add
  registry only if AM identity can't represent needed states.
- Compile-time PG-version gates fail the build on unqualified versions;
  runtime refusal for unsupported combinations, downgrade prevention, and
  mixed-format handling are still required (AM identity alone is not
  upgrade-safety). pg_upgrade does not know private-bit semantics; F1 builds
  are qualified per minor release with the Appendix B audit rerun.

## 8. Observability and L1 telemetry

Full interface in Appendix D. Contracts: cheap-live functions separate from
explicit exact/scan variants; estimates marked; no production UPDATE pays
benchmark instrumentation; stamp-histogram scan is an explicit separate
function; benchmark-only instrumentation in instrumented builds; class
purity and classification-quality data come from benchmark traces, never
from unbounded production lineage history.

L1 (optional telemetry only, never on the allocation path; word layout in
Appendix D): ≥16 epochs → heat=0; stored state bit; transition order decode
→ validate epoch order → decay → cooling transition → add activity →
promotion transition → CAS publish; readers compute effective state; modular
epoch ordering with bounded supported distance (plain `<` fails at
wraparound; map reset at rollover acceptable); RelFileLocator+generation
keying; chunked bounded map; false sharing measured; source-update vs
destination-allocation counted distinctly; physical flushes never inferred
from logical counters.

## 9. Delta-counter subsystem (independent track, Phase 0A)

Ships as its own incremental release; not a prerequisite for hot/cold work.

### 9.1 v1 lifecycle contract (F14 amended)

Folds serialized; reads MVCC-consistent; writers may block on partition-lock
conflicts; fold lock acquisition has a bounded timeout; failed folds never
silently lose increments; backlog grows when folding can't keep pace;
warnings flag sustained failure/excess backlog. **Distinguish:** lock
acquisition timeout ≠ statement execution timeout ≠ total fold duration ≠
transaction lifetime ≠ writer blocking duration. A fold with bounded lock
waits can still run long (aggregation, temp-file spill, base updates,
deletes) and writers may remain blocked after the fold returns if the caller
holds its transaction open — do not promise "brief" blocking without an
operational transaction-duration contract. Generation-based redesign
(OPEN→SEALED→FOLDING→FOLDED→RECLAIMABLE) deferred, gated by evidence.

### 9.2 Carried fixes

Partial-fold overflow = explicit condition + `force` retry (not type
outgrowth); `sum(d::numeric)` uniformly (view/get/fold/diagnostic/migrate)
with overhead benchmarked; overflow diagnostic left-joins (missing base=0),
best-effort; validator strengthened (base exactly bigint, delta types,
NOT NULL, unique constraint, partition key, collation, triggers/RLS, actual
view expression).

### 9.3 Status function

`heapnd_counter_status()` (cheap: last fold ts/duration, consecutive
failures, estimated pending rows, relation bytes — estimates marked) and
`heapnd_counter_status_exact()` (explicit expensive inspection).
`oldest_pending_generation` needs metadata the two-partition schema lacks —
replaced by a supported measurement or deliberate schema extension.
Abort-surviving statistics (failed-fold counters) use a volatile/logging
facility, not the aborting transaction.

### 9.4 Administrative locking and security

One serialization contract for create/drop/fold/migrate/supported-DDL:
stable pre-resolution identity with explicit collision/rename semantics;
identities resolved and revalidated *under* the administrative lock;
relation locks held before operations. Advisory locks do not stop arbitrary
DDL — relation locks + revalidation remain mandatory. Define per-function
execution privileges (invoker/definer), ownership/admin requirements, safe
identifier resolution, `search_path`/RLS/trigger boundaries, and behavior
on direct object modification.

## 10. Benchmarks and the causal model

### 10.1 Reference classifiers (F09 formal definition)

- **Reference A** — perfect initial placement; layout reference only.
- **Reference B** — perfect update-time classification from the same initial
  layout as the learned classifier; same-page preservation. **Primary fair
  comparison.**
- **Reference C** — randomized control with a comparable class-allocation
  budget; labels independent of actual future activity.

Reference classifier definition: at allocation opportunity t, row i is hot iff
`U_i(t, t+H) ≥ K` — H = declared prediction horizon, K = required future
update count, U = future updates from the pregenerated trace. Benchmark
**several horizons**, never cherry-pick the favorable one. This is a
future-repeat-update oracle, not a proven-optimal placement policy. Traces
(event_id, time, txn, key, op, payload, horizon count, oracle_class) are
pregenerated for reproducibility; oracle overhead excluded or measured;
scheduled vs successfully committed operations distinguished — retries,
serialization failures and aborts are reported, not silently dropped.
Reference classifier remains a research-only policy.

### 10.2 Matrix and fillfactor sweep (F11)

B0 heap FF100; B1 heap FF90; B2 heap FF75; space-matched heap (~FF92–93);
B3 HeapND 1.3; B4 HeapND tuned; one-class allocator (allocator-effect
isolation); two-class randomized; Reference A/B/C; stamp no-decay; stamp
decayed; +directory/reuse; +L1; FDP variants (Phase 7).

Hot fillfactor is a sweep, not a constant: 95 / 85 / 75 / 65 / 50. Lower
fillfactor has an opposing effect — the hot working set occupies more
buffers and distinct pages, diluting concentration. The optimum is
workload-dependent; never assume lowest fillfactor or highest HOT ratio
minimizes total traffic.

Same SQL, operation counts, initial data, checkpoint config; normalize by
completed operations. Steady-state methodology and measurement boundaries
in Appendix A.

### 10.3 Causal model and metrics (F12)

classification → placement purity → HOT/locality/maintenance improvement →
host-write reduction → (device placement → NAND WA). Every arrow tested
independently; per-link investigation table (good classification+poor
purity → allocator; good purity+no HOT gain → fillfactor/workload; improved
HOT+flat host writes → other sources; fewer heap+higher total → extension/
WAL/index/maintenance; fewer host+flat NAND → device; space up+writes down
→ trade-off evaluation).

Metric definitions (do not conflate):

- Classifier accuracy: did it predict future activity?
- Placement hit rate: matching-class destinations / classified requests.
- Contamination rate: known mismatches / classified requests.
- Unknown placement rate: unknown-class destinations / requests.
- Tuple purity: live tuples matching reference class / live tuples.
- Byte purity: live tuple bytes matching / live tuple bytes (a 95%
  tuple-pure hot range can be far lower by bytes; a cold range with one
  intense row can be physically hot despite high count purity).
- Page activity distribution: modifications and flushes per range.
- Post-promotion same-page rate: same-page updates following a qualifying
  migration (a migration that enables 1,000 later in-page updates can be a
  win even when steering opportunities are rare).
- Migration counters: baseline_steering_opportunities,
  actual_steering_opportunities, successful_promotions,
  post_promotion_same_page_updates.

### 10.4 Acceptance gates (final)

- **Gate A correctness:** existing suite 100%; new regression/isolation
  100%; differential clean; crash/PITR within configured durability;
  physical + logical replication; heap/index validation (Appendix D
  verifier) clean; unsupported format combinations safely rejected. Any
  failure blocks release.
- **Gate B bounded resources:** metadata within budget; bounded attempts;
  reservation slack within per-relation and instance-wide budgets; no
  unbounded stranded growth; eviction safe/observable; metadata loss safe.
- **Gate C classification:** precision/recall at allocation opportunities;
  moving-hotspot adaptation delay quantified; bulk false promotions
  quantified; **one-shot rule qualified:** promotion threshold is restricted
  to 2–3, and under the default threshold of 2 a single update from
  stamp-zero must not qualify for hot placement (classifier promotion ≠
  landing in a hot range via ordinary fallback); **oracle benefit capture
  ≥ 80%** where the oracle's improvement is substantial and reproducible —
  capture = (W_H−W_L)/(W_H−W_O); "substantial" defined in Phase 1 before
  running (provisional: ≥15% reduction on representative skewed workloads,
  reproducible with narrow uncertainty; capture is meaningless when the
  denominator is noise — a 100→99 oracle makes 200% capture vacuous).
- **Gate D performance:** uniform throughput ≤5% regression; insert-only
  ≤5%; read-only ≤5%; p99 ≤10%; representative skewed workloads ≥15%
  host-write reduction (not required of every workload — define the
  workload class where the mechanism is valuable and bound regressions
  elsewhere); space excess ≤10% over calibrated packing baseline; moving
  hotspot growth explicitly bounded. Comparator, duration, variance,
  confidence defined before final qualification.
- **Gate E device claims:** host-write claims need measured device traffic;
  NAND-endurance claims need physical NAND measurement or validated model;
  FDP claims need demonstrated hint propagation; ZNS separate architecture.
  Host qualification can pass with zero device claims; a negative host-write
  result stops this line unless another benefit is shown — it does not
  falsify the separate FDP hypothesis.

## 11. Tests

Consolidated matrix in Appendix C (supersedes the scattered lists). Notable
invariants: differential logical equivalence vs stock heap is
release-blocking; the stamp-zero matrix (§4.3) decides wrapper sufficiency;
physical TID equality is never required.

## 12. Roadmap (gates are exit criteria; F02/F05 amended)

- **0A — stable-extension hardening.** Counter fixes + status function +
  admin/security + timeout/duration semantics; docs; upgrade qualification.
  Independent release. *Gate: existing functionality remains correct.*
- **0B — benchmark foundation.** Complete workload matrix + four WA
  definitions + staged measurement boundaries + baseline instrumentation;
  maintenance-timeline measurements (insert→all-visible→all-frozen, flush
  history, vacuum locality, residency, checkpoint interaction) start here —
  measurement only. *Gate: reproducible, comparable measurements.*
- **1 — oracle research allocator.** Mandatory deliverables: exact PG source
  commit + build config; inventory of required copied functions and private
  dependencies; modified allocation integration points; provenance per
  copied function; reproducible patch/generation process; CI checks for
  unexpected upstream changes; documented maintenance-surface estimate.
  Two prototype paths explicitly permitted: a minimal **core patch** as a
  research instrument (validates the optimization with minimal copied code)
  and the **extension-local prototype** (validates the deployment
  architecture); a positive oracle result on the former does not prove the
  latter is maintainable — both questions are gated. Reference classifier definition per
  §10.1; class batches + coalescing; interchangeable classifier slot; trace
  replay; initial runs may use a single writer or tightly controlled
  concurrency before scaling up. Do not copy thousands of lines of heap code
  before the oracle justifies it. *Gate: quantified potential benefit, or
  stop the line.*
- **2 — physical-format feasibility.** F1 bits, §4.3 stamp-zero policy,
  propagation, WAL, TOAST, recovery, rewrites, Appendix B audit; separate-
  TAM decision; kill-switch modes. Disabled by default. *Gate: no
  persistent-format correctness failures.*
- **3 — classifier comparison.** No-decay vs decayed vs Reference B through the
  Phase 1 allocator; clock sampling policy chosen. *Gate: measured benefit
  capture.*
- **4A — production coordination.** Fixed bounded shm registry; stable
  reservation IDs; atomic publication (§6.2); **reservation-ownership
  cleanup** (§5.5); instance-wide reservation budget; kill switches;
  exhaustion. *Gate: concurrency contract tests pass; metadata loss safe.*
- **4B — production allocation.** Same-page preservation, per-class
  fillfactor, bulk conformance, bounded fallback. *Gate: policy conformance,
  correctness, space bounds.*
- **5 — reuse and directory.** Candidate discovery, physical space
  rediscovery, optional L1. *Gate: discovery scales; recovery safe.*
- **6 — full qualification.** Differential, structural verification, fault
  injection, steady-state, tuned-heap comparisons, gates A–E. *Gate:
  demonstrated net benefit.*
- **7 — advanced research (independent evidence each).** Maintenance
  locality implementation, expiry, persistent directory, adaptive decay,
  richer encoding, FDP, ZNS (Appendix F).

**Minimum viable hot/cold implementation:** existing 1.3 + interchangeable
classifier (oracle/no-decay/decay) + stock same-page protocol + bounded
target selection (small batches, minimal coordination) + swept hot
fillfactor + stock storage/WAL. Excluded from MVP: private bits, L1,
persistent metadata, multi-MB reservations, FDP, ZNS, insert prediction,
production directory, advanced recycling, complete extension-local fork.
Failure stays cheap; success stays interpretable.

## 13. Deferred/prohibited in v1

Destructive extent ops; automatic insert prediction; demotion; L2/L3;
private header byte; reloptions promises; new `rd_tableam` mutations;
direct ZNS; production-path global instrumentation; DSM/DSA (unless
justified); generation-based counter redesign; maintenance implementation
(measurement starts 0B); persistent format registry (unless AM identity
proves insufficient).

---

# Appendix A — Workload and benchmark specifications (F01/F10/F20)

**Write-amplification definitions (restored, normative):**
WA_version = heap tuple-version bytes / logical application bytes modified.
WA_WAL = WAL bytes / logical application bytes modified.
WA_host = bytes written to host storage devices (heap+index+WAL+TOAST+
metadata, declared boundary) / logical application bytes modified.
WA_device = physical NAND bytes programmed / host bytes written to SSD —
device telemetry only, no numerical claim before Phase 7 hardware. The
layers overlap; never additive. "Logical application bytes" is precisely
defined per benchmark and consistent across runs; publish absolute bytes
per committed business operation alongside ratios.

**Workload matrix (normative):** insert-only; read-only; uniform random
updates; fixed 1%/10%/50% hotspots; zipfian; moving hotspot; periodic bulk
UPDATE; repeated bulk UPDATE; indexed-column updates; unindexed-column
updates; variable-length tuples; TOAST-heavy; long snapshots; high
delete/insert churn; multi-database XID interference; batched transactions;
queue workload (hot insert policy); TTL workload. Each under cache-resident
and storage-pressure configurations.

**Measurement boundaries (anti deferred-work bias):** each run has four
stages — (1) preconditioning/ramp, (2) steady-state measurement window,
(3) defined drain (consistent final flush procedure, separately reported —
an artificial final VACUUM/checkpoint itself alters results), (4) debt
measurement. Publish both steady-state host bytes/committed-op and total
bytes including the drain phase; report residual debt (dirty buffers,
writeback, vacuum debt, dead tuples, index cleanup, WAL backlog, device GC
state) at both boundaries. Deferred work must never masquerade as reduction.

**Methodology:** documented device preconditioning; controlled free
capacity; long steady-state windows; randomized run order; repetitions with
variance reported; never one best run; instrumentation via instrumented
builds for per-range claims (WAL block-reference analysis, block-modification
tracking, write-path tracing, fs/block tracing), never permanent production
cost.

# Appendix B — PostgreSQL integration and source audit (F01/F02)

**Callback inventory (normative; review before stream work):** tuple_insert,
multi_insert, tuple_insert_speculative, tuple_complete_speculative,
tuple_update, tuple_delete, tuple_lock, relation_vacuum,
relation_copy_for_cluster, relation_copy_data, relation_set_new_filelocator/
truncate, TOAST paths, relation init, REPACK paths, AM conversion — plus SQL
routes: COPY, COPY FREEZE, UPSERT, MERGE, partition moves, FK cascades,
triggers, replication apply, CTAS/matview refresh.

**Physical-format audit (rerun per qualified minor release):** insert
(stamp-zero per §4.3), update (propagation), TOAST (reconstruction),
locking (preserve), MultiXact, pruning (stamp never affects decisions),
freezing (per §4.2), speculative insert (init/abort), multi-insert
(per-tuple), WAL serialization (both bits carried), WAL replay
(primary/standby equivalence), logical decoding (no behavior change),
rewrites (reset policy), minimal tuples (0x1800 must not acquire transient
semantics), extension upgrades (old data interpretable), pg_upgrade.

**Fork provenance and upstream synchronization:** pinned upstream tag;
provenance (version/file/modifications) for every copied function;
automated patch application or generation where practical; CI failure on
unexpected upstream change; backport review; assertions-enabled builds;
sanitizer runs; differential testing. Private helpers confirmed in
REL_19_STABLE (`log_heap_update`, `HeapDetermineColumnsInfo`,
`heap_acquire_tuplock`, `compute_new_xmax_infomask`, …) are static and
unexported — copying `heap_update` chains into more internals; the Phase 1
inventory measures this empirically.

**Mandatory crash-injection points:** after range reservation; during
relation extension; after extension before publication; after extent
publication; after tuple insertion before commit; during stream rollover;
during extent recycling; during relation rewrite; during metadata reset;
during batch acquisition/release. Both process-crash and power-loss-style
durability failure within test-environment limits.

# Appendix C — Correctness and recovery test matrix (F01)

- Classifier arithmetic: all states, boundaries, saturation, expired
  history, decay window edges, threshold restriction (2–3).
- XID clock: full §4.2 case table.
- Stamp-zero: full §4.3 matrix.
- Update placement: HOT, same-page non-HOT, cross-page, large tuples,
  TOAST-shrink, lock-release races, source-page-wins-after-recheck,
  destination class-check failure (bounded retry/fallback).
- Indexes: btree, expression, partial, unique, BRIN.
- Transactions: abort, savepoints, prepared, EPQ, serialization.
- DML: INSERT/UPDATE/DELETE/UPSERT/MERGE/COPY (+FREEZE)/CTAS/matview.
- Relations: permanent, temporary, unlogged, partitioned.
- Rewrites: CLUSTER/VACUUM FULL/REPACK/SET ACCESS METHOD (reset policy).
- Coordination: concurrent reservations conflict-free; eviction mid-lookup;
  slot-reuse ABA; truncate/reextend stale rejection; backend-exit cleanup;
  shm exhaustion fallback; search-exhaustion fallback; no false contiguity
  claims under alternating extension; coalescing never invalidates active
  reservations.
- Kill switches: placement disabled mid-workload; classifier disable/
  re-enable relearning; window-change reinterpretation; long-txn false-cold.
- Crash: Appendix B injection points; recovery within configured durability.
- Replication: physical (stamp equivalence), logical (identical committed
  data), promotion, PITR.
- Format: F0/F1 mixed refusal, conversion both ways, downgrade refusal,
  pg_upgrade per qualified release.
- Counter subsystem: partial overflow, force retry, clock rotation,
  backlog, concurrent DDL, failed fold loses no increments and reports,
  fold duration semantics.
- Differential: deterministic randomized workloads vs stock heap; logical
  equivalence release-blocking; transient states never reported as
  corruption by the verifier.

# Appendix D — Observability interface (F01/F15/F23)

**heapnd_relation_stats:** relid, generation, heap/hot/cold/unknown bytes,
open/closed extents, stranded/reusable/reserved free bytes, hot updates,
same-page non-HOT updates, cross-page updates, cold→hot/hot→cold moves,
stream fallbacks, stats_reset.
**heapnd_extent_stats(rel):** extent id, block range, class, state,
generation, used %, usable free, recent activity, last alloc.
**heapnd_classifier_stats:** insert_stamp_zero, increments, saturations,
decay events, freeze resets; promotion candidates/actual/prevented-by-
same-page/fallbacks; placement matrix (hot→hot, cold→cold, cold→hot,
hot→cold); §10.3 purity and migration counters (benchmark builds).
**heapnd_heat_stats:** memory bytes, tracked regions, allocated/evicted
chunks, CAS attempts/retries, saturations, epoch advances, stale-epoch
rejections, allocation failures.
**heapnd_verify_heap(rel):** read-only structural validator — page headers/
boundaries, line-pointer validity, tuple-header consistency + attribute
bounds + stamp mask sanity, HOT-chain structure, physical references,
directory identity/range bounds, conflicting reservations, format
compatibility. Adapts existing heap-verification logic where feasible;
accounts for concurrent modification or documents a locking mode; never
flags legal transient states. Qualification tool, not per-update cost.
**Stamp histogram:** explicit scan function only.
**L1 atomic word:** `pg_atomic_uint64` packed (epoch:32 | state:1 |
flags:15 | heat:16), mask/shift access, explicit initialization, alignment
per PostgreSQL atomic APIs; no struct-cast-to-atomic.

# Appendix E — Configuration contract (F04/F16)

Relation-wide policies must be consistent across all participating backends
— session-local fillfactor disagreement is not permitted. For Phase 1,
uniform global research settings suffice; an extension-owned relation-policy
catalog (visibility/drop/invalidation/dump/restore/upgrade semantics) is
evaluated later; no reloptions promises until a mechanism is chosen.

| Parameter | Initial value | Scope |
|---|---|---|
| hot/cold enabled | off | relation/build |
| classifier mode | observation/full/off | relation-wide |
| insert policy | cold | relation-wide |
| hot threshold | 2 (supported range 2–3) | relation-wide |
| decay mode | xid (none for benchmark) | relation-wide |
| decay window | 100,000 XIDs (experimental) | relation-wide |
| hot fillfactor | swept 95/85/75/65/50 | relation-wide |
| cold fillfactor | 95 | relation-wide |
| batch size | 32 pages (max 64) | relation-wide/default |
| lanes per class | 4 | shared policy |
| preferred attempts | 8 | shared policy |
| metadata memory | 64 MiB | instance |
| reservation budget | explicitly configured | instance + relation |
| L1 telemetry | off | instance/relation |
| emergency placement kill switch | available | instance/session |

Changing relation-wide policy must define how backends obtain a consistent
snapshot and what in-flight allocations do; window changes reinterpret
stamps (§4.2). Kill-switch modes per §4.4.

# Appendix F — Deferred research definitions (F01)

**Expiry (staged):** C1 group rows by explicitly supplied expiration class;
C2 observe expiry-class locality and normal deletion; C3 accelerate reuse
of ranges PostgreSQL has already cleaned; C4 whole-range retirement under a
formally specified MVCC/index/WAL protocol (research); C5 physical release/
discard where safe (research). Partition DROP/DETACH is the mandatory
comparison baseline; expiration is application semantics — PostgreSQL never
infers invisibility from TTL.
**FDP (tracks):** D1 ordinary-NVMe telemetry; D2 kernel/filesystem
capability check; D3 hint-propagation prototype — stream class must be
available at the *flush* path (checkpointer/bgwriter flush, per-extent not
per-file); D4 FDP-enabled measurement.
**ZNS:** separate storage architecture (out-of-place writes, page mapping,
zone lifecycle/GC/reset, crash-safe map, checkpoint coordination); never
bundled with FDP; HeapND can succeed without it.
**Extent-aware maintenance:** measurement starts Phase 0B (insert→all-
visible/all-frozen timelines, flush history, vacuum locality, buffer
residency, checkpoint interaction); implementation is independent research
with its own gate; never freeze prematurely; visibility horizon and
durability rules untouched.
**Also deferred:** adaptive decay, richer lineage encoding, probabilistic
transitions, L2/L3, automatic insert prediction, persistent directory,
generation-based counter redesign.
