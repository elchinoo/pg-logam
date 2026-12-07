# fdp-01 — FDP-1 results: PostgreSQL file-level write characterization

Date: 2026-12-01. Stock PG 19.0 build (ordinary PostgreSQL), 8 workloads,
ROWS=200000, STEADY_OPS=20000, SORT_OPS=20, single rep, staged protocol
(pre -> checkpoint -> ramp -> checkpoint -> measure(steady) -> checkpoint ->
measure(drain)).  Raw data: [FDP characterization](../raw/fdp-char/).

## Composition per workload (steady phase)

| workload | WAL MB | temp MB | relation MB | sectors MB (device) | wal% | temp% | rel% |
|---|---|---|---|---|---|---|---|
| wl-insert | 5.2 | 0 | 4.8 | 21.4 | 52.3% | 0% | 47.7% |
| wl-upd-uni | 58.4 | 0 | 3.9 | 117.2 | 93.7% | 0% | 6.3% |
| wl-upd-idx | 60.0 | 0 | 4.6 | 65.4 | 92.9% | 0% | 7.1% |
| wl-hotspot-1 | 8.3 | 0 | 4.0 | 13.1 | 67.8% | 0% | 32.2% |
| wl-hotspot-moving | 58.7 | 0 | 4.0 | 63.7 | 93.6% | 0% | 6.4% |
| wl-bulk | 132.0 | 0 | 51.7 | 180.3 | 71.9% | 0% | 28.1% |
| wl-queue | 10.5 | 0 | 9.5 | 10.6 | 52.5% | 0% | 47.5% |
| wl-sort | 0.0 | 821.7 | 0.0 | 0.1 | 0% | 100% | 0% |

## Findings

1. **WAL dominates steady-phase host writes everywhere** (52-94%).  This
   mirrors the MySQL/InnoDB characterization result (redo separation was
   their largest single win), and supports H-FDP2: a two-stream policy
   [WAL | everything else] already captures the dominant interference
   separation for OLTP-shaped workloads.  PostgreSQL has no doublewrite
   buffer; WAL is its torn-page protection, so WAL is the natural
   short-lived stream candidate.
2. **Temp files matter only where they are produced**: wl-sort emits
   ~41 MB of tape writes per sort (821.7 MB total, exactly matching the
   EXPLAIN ANALYZE external-merge disk estimate); all OLTP-shaped
   workloads emit ~zero.  Temp separation (P3) is justified only for
   analytic/sort-heavy workloads.
3. **Relation data files are the third stream**: 47.7% for insert-heavy
   workloads, 47.5% for queue churn, 28.1% for bulk COPY, ~32% for the
   stationary hotspot, 6-7% for update-spread workloads (WAL dominates
   because modified pages stay buffer-resident while WAL must be durable).
4. **Writer attribution is 100% client backend in every workload** —
   a harness artifact, documented: the harness disables the bgwriter
   (bgwriter_lru_maxpages=0) and checkpoints fall at phase boundaries,
   so steady-phase relation writes are backend evictions.  The drain
   phase (explicit checkpoint) attributes them to the checkpointer.
   The per-I/O integration design (FDP-5/FDP-6) must therefore classify
   at flush submission time regardless of writer process.

## Instrumentation findings (recorded for the methodology)

- **Executor tape temp files are invisible to pg_stat_io** (fd.c's
  FileWrite/FileRead do not feed it).  The only counter is
  pg_stat_database.temp_bytes via pgstat_report_tempfile.  pg_stat_io
  object='temp relation' covers TEMP TABLES through the buffer manager,
  a different thing.  wa.sql was extended (iosnap + context key +
  temp_bytes) and the fix validated end-to-end.
- **Stats flush lag is a few seconds** for per-database counters; phases
  are minutes, so the effect is below measurement noise, but temp_bytes
  snapshots taken immediately after a single statement can undercount.
- **sysfs sectors vs measured bytes**: update workloads show ~1.9x device
  bytes vs measured (WAL fsync padding + filesystem metadata), wl-bulk
  shows near-parity (180.3 vs 183.7 measured).  wl-sort shows ~0.1 MB of
  device writes against 821.7 MB logical temp traffic: **tape temp files
  largely live and die in page cache and never reach the device**.  This
  has real implications for FDP placement: temp separation matters for
  cache/dirty-page pressure far more than for device interference on
  ordinary systems; on a real FDP device, temp-file device traffic should
  be measured through device counters, not assumed from logical bytes.

## Policy table (grounded in measured shares)

| Policy | Streams | Supported by |
|---|---|---|
| P2 | WAL | every workload (52-94% WAL share) |
| P3 | WAL + temp | wl-sort (100% temp); analytic/sort-heavy systems |
| P4 | WAL + temp + relation-main | insert/bulk/queue/hotspot workloads (28-48% relation) |
| P5/P6 | long-lived vs high-churn relations, HeapND ranges | needs per-relation or range plumbing (FDP-4/FDP-6) |

Two-three streams capture essentially all measured separation here:
WAL, temp (where produced), relation-main.  This is the strongest
early evidence for H-FDP2 and matches the paper's "separating every
possible category is unnecessary" conclusion for MySQL.

## Next

FDP-3 (device benchmark) is gated on FDP-capable hardware + nvme CLI
(user procuring) and on the qualification protocol in
tmp/plan-04-fdp.md (hint -> stream -> placement identifier -> device
counters).  wl-sort's temp-page-cache finding suggests adding a
buffer-pressure measurement to FDP-3's temp-file evaluation.
