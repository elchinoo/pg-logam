# NAND experiment 01 — host write attribution on a client NVMe drive

**Date:** 2026-11-28. **Commit:** (fill). **Harness:** `bench/device/device.sh` + `bench/device-*.sql`.

## Device and platform

- Device under test: ADATA **SM2P41D8Q-512GC1** (PCIe 4.0 x4, NVMe 1.4, 3D TLC, DRAM-less client
  class, no power-loss protection), firmware X1106A00. Partition `nvme1n1p4` (ext4, 364 GiB,
  ~93% occupied, verified idle before the run: 0 sectors written in 10 s).
- System drive (WD Blue SN570 1TB) hosts the OS, PG binaries and the harness; it is not measured.
- PostgreSQL 19.0 assert build; throwaway cluster per run: `shared_buffers=128MB`, `fsync=on`,
  `synchronous_commit=on`, `autovacuum=off`, `bgwriter_lru_maxpages=0`, `checkpoint_timeout=3600`,
  `max_wal_size=8GB` — so device writes during a measurement bracket come from WAL fsyncs and the
  explicit CHECKPOINTs only.

## What is measured (and what is not)

- `wal_bytes`: `pg_current_wal_insert_lsn()` delta across the measured region (includes the final
  checkpoint record).
- `backend_writes` / `ckpt_writes`: `pg_stat_io` buffer-write deltas by backend type — who pushed
  relation pages out (ring-buffer eviction during COPY vs checkpoint drain).
- `wal_fsyncs`: walwriter fsync delta (commit durability events).
- `device_bytes`: `/sys/class/block/nvme1n1p4/stat` sectors-written delta x 512, bracketing exactly
  the measured phase (fixture runs between the two reads). This is **host bytes at the block
  layer**, including ext4 journal/metadata. It is NOT NAND media bytes: these drives do not expose
  media counters, and their SMART logs require root (unavailable). `media/host` amplification is
  therefore unmeasured — the open question the doc poses for a controlled device.
- logam placement counters from `logam_stats()` (per-backend; each fixture is its own backend).
- 3 reps per treatment, AM order alternated; medians reported. Fixture DDL (CREATE/DROP TABLE)
  sits inside the device bracket (a few tens of KB of WAL — negligible); prefill phases are
  excluded via a separate setup stage.

## Treatments

| workload | shape | durable ops |
|---|---|---|
| ingest | 16 committed batches x 4096 rows x ~600 B, 150 ms apart | 16 |
| copy | one COPY of 262144 rows (~160 MB) | 1 |
| ttl | 8 cycles of delete-oldest-8192 + insert-8192 + VACUUM on 65536 rows | 16 |
| expiry | heap partitions, 2 x 32768 rows; expire the old one by DROP vs DELETE+VACUUM | 1 |

## Results

### Cache-resident matrix (shared_buffers=128MB; tables 22-171 MB; medians of 3 reps)

| workload | AM/expiry | WAL bytes | relation writes (buffers) | device bytes | dev/op |
|---|---|---:|---:|---:|---:|
| ingest (16 x 4096 rows) | heap  | 49,095,520 | 5,650 (all at checkpoint) | 140,464,128 | 8.8 MB |
|                        | logam | 49,071,480 | 5,649 (all at checkpoint) | 140,668,928 | 8.8 MB |
| copy (262144 rows, 171 MB) | heap  | 166,553,192 | 2,008 ckpt (rest via ring/writeback during load) | 522,735,616 | 522.7 MB |
|                        | logam | 166,487,720 | 16,194 ckpt (little ring writeback) | 522,637,312 | 522.6 MB |
| ttl (8 cycles, 65536-row table) | heap  | 98,686,000 | 6,380 | 151,515,136 | 9.5 MB |
|                                 | logam | 98,676,056 | 6,439 | 152,047,616 | 9.5 MB |
| expiry (32768 rows) | DROP partition   | 36,792     | 8     | 409,600     | 0.4 MB |
|                     | DELETE + VACUUM  | 23,658,224 | 3 ckpt + 1,891 WAL-writer | 24,002,560 | 24.0 MB |

### TTL under cache pressure (shared_buffers=32MB; 400000-row, ~240 MB table; 8 cycles x 50000 rows)

| AM | WAL bytes | backend eviction writes (buffers) | device bytes | main fork |
|---|---:|---:|---:|---:|
| heap  | 602,039,272 | 135,199 (~1.06 GB) | 925,798,400 | 307,200,000 |
| logam | 602,028,968 | 135,243 (~1.06 GB) | 951,619,584 | 309,633,024 |

(logam placement counters active: ~4,5xx pages extended, ~29k pages recycled, 399,900 placement rows.)

## Reading

1. **logam placement does not reduce host writes on this device.** Ingest, COPY and TTL are ties
   within noise (+-0.5% cache-resident; logam +2.8% under cache pressure), and WAL is byte-identical.
   Cache pressure multiplies total writes ~6x for BOTH AMs (eviction rewrites, ~1.06 GB of backend
   writes vs 602 MB WAL) — placement cannot touch that either. logam's measured benefits remain on
   other axes (Lock:extend contention, TTL footprint under autovacuum-paced reclaim — section 7/16);
   "fewer host bytes on ordinary NVMe" is not among them at these scales.
2. **Expiry granularity is the retention write lever**: DROP PARTITION costs 0.4 MB of device writes
   where row DELETE + VACUUM costs 24 MB for the same 32768 rows (58x; 644x in WAL). Where the
   service contract allows whole-partition expiry, it dominates any AM-level choice.
3. **ext4 charges ~1.5x on allocation-heavy phases**: ingest device bytes 140 MB for 93 MB of
   WAL+relation, COPY 522 MB for 337 MB; steady-state churn adds almost nothing (ttl 149 -> 151 MB).
   Create/extend/drop metadata and journal traffic, not data, drives the overhead.
4. **First-rep effect**: heap's first run on a fresh cluster wrote 26-41% more device bytes than its
   later, very repeatable runs (ingest 198 vs 140 MB, copy 657 vs 522 MB, pressure-ttl 1228 vs 925 MB).
   Single runs would mislead; medians of alternated reps are the minimum.
5. **Measurement caveats**: consumer drives expose no media-byte counters (and SMART needs root here),
   so NAND write amplification stays unmeasured — the residual question the analysis doc reserves for
   a controlled device. `pg_stat_io` under `io_method=worker` attributes bulk-load writes to
   `background worker`/`bulkread` and by-type deltas can undercount in-flight worker completions;
   the sysfs device counter is the ground truth used for all comparisons above.
6. This TTL fixture vacuums every cycle (operator-paced reclaim), which lets heap stay flat too;
   the footprint divergence in section 7 appears under autovacuum pacing, a regime not re-run here.

