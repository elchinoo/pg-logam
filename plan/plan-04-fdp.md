# HeapND-FDP track contract (appendix to plan-04)

Status: adopted as an independent near-term research track parallel to the
HeapND phases.  Source: user proposal of 2026-12-01, grounded in Lan et
al., "FDP: The Data Placement Promise of Modern NVMe SSDs" (arXiv
2610.02676, October 2026), Linux 6.16 block write streams, and the
RocksDB/MySQL/CacheLib production results.

## Objective separation

- **HeapND**: reduce bytes PostgreSQL sends to the host storage device
  (host-write reduction).
- **HeapND-FDP**: reduce bytes the SSD internally programs/relocates per
  host byte (device WAF reduction).
  WA_total = WA_host x WA_device; the tracks multiply, and must be
  measured both independently and jointly (T0/T1/T2/T3 matrix).

## Phases

| Phase | Objective | Status/dependency |
|---|---|---|
| FDP-0 | Hardware/kernel qualification | DONE (fdp-00.md): kernel 7.0.0-44 (>=6.16 write-stream plumbing); 2 consumer NVMe devices, max_write_streams=0 -> NO FDP hardware; nvme CLI absent |
| FDP-1 | PostgreSQL file-level write characterization | DONE (bench/core/fdp-characterize.sh, wl-sort.sql, wa.sql iosnap/temp_bytes) |
| FDP-2 | File-level lifetime-hint implementation | DONE (write_placement.h/.c; fd.c/md.c/xlog.c; heapnd-fdp.patch; fdp-test 5/5; fdp-02.md) |
| FDP-3 | PostgreSQL FDP benchmark on FDP-capable device | BLOCKED on hardware (user procuring) |
| FDP-4 | Per-relation lifetime policies (heap vs index vs toast) | FDP-3; needs relkind plumbing above md.c |
| FDP-5 | Per-I/O filesystem feasibility (buffer-flush placement) | FDP-0 qualification on hardware |
| FDP-6 | HeapND range-aware FDP integration | Phase 5 directory or equivalent lookup |
| FDP-7 | Combined host+device qualification | FDP-3, FDP-6 |
| FDP-8 | Adaptive stream assignment, multi-tenancy, RUH sharing | FDP-7 |

## Qualification protocol (FDP-3 entry, must pass before any WAF claim)

1. Assign different lifetime hints to two ordinary files.
2. Generate writes with deliberately different overwrite frequencies.
3. Test buffered and direct I/O.
4. Observe distinct stream IDs at the block layer (eBPF/kernel tracing).
5. Observe distinct placement identifiers at the NVMe driver.
6. Verify placement behavior through device FDP statistics
   (HBMW/MBMW counters; interval WAF, not cumulative).
7. Repeat on the selected ext4 and XFS configurations.

A successful fcntl() return is NOT sufficient evidence that FDP is
working; observe the resulting NVMe placement directives.
No destructive namespace reconfiguration, formatting or raw-device
workload on a device holding production data.

## Initial file-category policy candidates (verify against FDP-1 data)

| Component | Behavior | Initial candidate |
|---|---|---|
| WAL (pg_wal) | sequential, recycled | short |
| Executor temp files | transient | short |
| pg_xact / pg_multixact (SLRU) | transaction-status updates | medium (deferred, OTHER in v1) |
| Heap main fork | mixed random/sequential | long |
| B-tree indexes | random updates/splits | long/default (measure first) |
| TOAST relations | distinct replacement frequency | measure first |
| FSM/VM forks | small metadata updates | default |
| Append-only/archive relations | mostly immutable | extreme (per-relation, FDP-4) |
| HeapND hot ranges | frequently modified pages | short/medium (FDP-6) |

These are experimental assignments, not established lifetimes; H-FDP2
(2-3 streams capture most benefit) is a hypothesis to test, not an
assumption.  Do not allocate a dedicated RUH per component - RUHs are a
limited device resource.

## Policy matrix (FDP-3)

P0 conventional (no FDP); P1 FDP enabled, all default placement (isolates
FDP-mode effects from policy effects); P2 WAL separated; P3 WAL + temp;
P4 WAL + relation-main + temp; P5 long-lived vs high-churn relations;
P6 HeapND hot/cold ranges; P7 combined range-aware + file-aware.

## Metrics layers

Application (TPS, p50/p95/p99/p99.9); PostgreSQL (WAL/op, HOT ratio,
cross-page, buffer flushes); host (bytes, IOPS, fsync latency);
filesystem; FDP (stream distribution, placement IDs, RUH activity);
device (MBMW, interval WAF, latency distribution); space (footprint,
utilization, retained invalid data where observable).
Device WAF = (MBMW(t1)-MBMW(t0)) / (HBMW(t1)-HBMW(t0)).

## Hard rules (all inherited from plan-04's contracts)

- Hinting never suppresses/alters a failed write and never changes
  durability semantics; advisory failure degrades to ordinary I/O.
- Inode policy is deterministic per category and identical across
  backends (no cross-backend hint conflicts).
- No FIEMAP-to-raw-LBA shortcuts; no bypassing filesystem allocation or
  synchronization guarantees.
- QEMU FDP emulation may validate the software propagation path only;
  it cannot validate WAF (no NAND GC emulation).

## Research hypotheses (for the manuscript)

H-FDP1 existing file categories suffice for device WAF reduction;
H-FDP2 two-three streams capture most benefit; H-FDP3 lineage-aware
allocation improves separation beyond file hinting; H-FDP4 combined
reduction exceeds each track independently; H-FDP5 flush-aware
classification outperforms tuple-activity classification for placement;
H-FDP6 placement purity vs I/O aggregation trade-off; H-FDP7 all of this
retains stock recovery/durability architecture.

## Lifetime concepts kept distinct (do not conflate)

Logical row lifetime (app deletes), MVCC tuple-version lifetime
(becomes reclaimable), logical block write lifetime (LBA overwritten or
deallocated - what FDP needs), physical NAND copy lifetime (device
invalidation/ relocation).
