# pg-logam evidence review and NAND design decision

**Review target:** commit `919e5d4`, logam 1.3, 2026-11-27. This revision replaces the earlier assessment. Findings below give a test or a reproduction. The design section records decisions, constraints and open questions separately from results.

## Decision

Keep the initial development target **stock PostgreSQL with the existing heap-compatible logam implementation**. Evaluate ordinary NVMe SSDs first. For the initial NAND experiment, compare heap and logam under identical INSERT/COPY and retention workloads, and test native time-partition expiry as a separate factor. The work so far does not establish that logam reduces NAND media writes, that it is the best NAND design, or that it is production-qualified. A different conclusion requires a controlled device experiment, not a stronger interpretation of PostgreSQL counters.

## Verified behavior and defects

Run the following against a **new database on a disposable cluster**, with logam installed from this checkout and a superuser connection supplied through libpq. The script intentionally tests different outcomes for a caught SQL lock timeout, a caller rollback and a normal commit.

```sh
createdb logam_review
python3 test/review.py logam_review
dropdb logam_review
```

| Case | Reproduction and observed result |
|---|---|
| Fold times out in autocommit | A separate session holds conflicting partition locks. A forced fold returns `-1`. Another session can immediately acquire the advisory lock. |
| Fold catches a timeout inside an open explicit transaction | After the fold returns `-1`, another session cannot take the advisory lock. Releasing the partition blocker does not release that transaction's advisory lock. A competing fold still returns `-1`. After the original session commits, the competing lock probe succeeds. |
| Fold timeout followed by rollback to a prior savepoint | The competing lock probe succeeds immediately after the rollback, while the outer transaction remains open. |
| Fold raises a numeric error, rolled back by the caller | The test catches `numeric_value_out_of_range` in the caller's exception block and checks that the delta is still present. A separate session can acquire the advisory lock while the outer transaction remains open. |
| Registry permissions | A normal role owning its own schema fails to provision a counter with default grants. Its attempted creation rolls back. This is an observed provisioning limitation. The required privilege model is a separate product decision. |
| Upgrade and previous 1.2 issues | With the current install scripts, a view depending on `logam_counter_fold` survived the 1.1→1.3 upgrade. In 1.3 a 100 µs fold wait under a conflicting lock returned `-1` before a 500 ms statement timeout, an oversized subtotal with a representable final result folded successfully, and an unrelated replacement view was rejected. These are passing probes, so the earlier observed versions of these problems are not listed as present in 1.3. |

**Correction:** the earlier wording about a failed fold keeping a lock was too broad. The reproduced case is a *caught partition lock timeout returning `-1` while the owning SQL transaction stays open*. That result differs from autocommit, rollback to savepoint and caller-handled SQL errors. The test checks from a different session rather than probing from the session that already owns the lock. This is an operational constraint for long caller transactions, with no reproduced advisory lock leak after transaction completion. [Reproduction](../../test/review.py) · [logam 1.3 fold SQL](../../extension/heapnd--1.2--1.3.sql#L206)

The block-zero reuse issue was reproduced before the placement fix on PostgreSQL 19.0. A page whose stale FSM entry qualified it for 90% sparse reuse received an insert at `(0,2)` and reported zero rejected entries. After the fix, logam reported one stale entry and inserted at `(1,1)`. The current AM suite retains the regression assertion. This evidence covers that admission bug, rather than the behavior of all recycling and fallback paths. [Regression](../../test/regression/sql/heapnd.sql)

### Coverage boundaries

The review suite exercises specific SQL and concurrency scenarios, checks their concrete outputs and fails when a result changes. It is not exhaustive. Do not treat existing stress and SQL regression results as qualification of power-loss durability, physical and logical replication, backup/restore, major-version upgrades, ENOSPC recovery, multi-terabyte workloads or hosted-platform support. These are qualification questions and have no open-defect verdict in this report. Source-only possibilities from the earlier review are removed from the findings.

## NAND design review

### Design constraints and options

Logam's present AM wraps heap insert placement, including speculative and multi-insert callbacks. It uses heap-format pages and delegates normal tuple visibility, UPDATE/DELETE, scans and vacuum to heap callbacks. These are implementation properties. They bound what the experiment can attribute to logam: an UPDATE-only burst test is a checkpoint/buffer test, while mixed workloads must measure insert placement separately from inherited operations. [AM handler](../../extension/heapnd.c)

| Candidate | Where it fits | Decision or open question |
|---|---|---|
| Heap with time-partition expiry | Workloads where users can align retention to whole partitions | Use as a required baseline. Partition dropping changes retention granularity and can affect DDL locking, so compare only where the service contract permits it. [PostgreSQL partition maintenance](https://www.postgresql.org/docs/19/ddl-partitioning.html#DDL-PARTITIONING-MAINTENANCE) |
| Logam on ordinary block NVMe | Existing PostgreSQL storage and deployment model with extension-only changes | Use as the development candidate. Compare heap, native/heap/range COPY placement and bounded reuse over repeated bursts and TTL cycles. Does any variant reduce end-to-end host and media writes without a footprint or latency penalty? |
| NVMe Flexible Data Placement | Conventional SSDs that advertise FDP, with a verified way to map database data lifetime to device placement handles | Consider when the I/O stack can preserve placement metadata and the device exposes useful, scoped media counters. Does isolation of short-lived and persistent data reduce device-side writes after accounting for WAL, indexes, and maintenance? No FDP integration was tested. [NVMe Base Specification](https://nvmexpress.org/wp-content/uploads/NVM-Express-Base-Specification-Revision-2.2-2025.03.11-Ratified-1.pdf) |
| Zoned NVMe or a separate log-structured format | A distinct device/storage contract | Sequential zones require sequential writes and reset before overwrite. Keep this outside the stock AM release experiment. Any proposal must specify tuple identity and index maintenance, snapshot-safe reclamation, recovery and cleaner headroom before comparing costs. No such design was built or tested. [Linux zonefs](https://docs.kernel.org/filesystems/zonefs.html) |

### Criteria for choosing a design on real devices

- Use a dedicated, disposable SSD with documented firmware, power-loss protection, filesystem and occupancy. Separate representative TLC and QLC test cases if the goal covers both. Keep durability, indexes, transaction size, offered load and logical retention equivalent across treatments.
- Collect committed operations, PostgreSQL relation and WAL bytes, host device bytes, and media bytes when the device reports them at the appropriate namespace/endurance-group scope. Include WAL, index, TOAST and maintenance costs. Report **media bytes per durable operation**, **host bytes per durable operation**, and **media/host bytes** separately. A test with host counters alone cannot choose a winning NAND design.
- Run one-pass INSERT/COPY, repeated bursts, sustained ingestion, TTL with and without whole-partition expiry, and mixed updates. Include cache-resident and larger-than-memory sets, varied concurrency and long snapshots. Run at comparable occupancy through enough cycles to stabilize writes and footprint. Measure quiet drain, replay cost, p99 latency, throughput, footprint and growth. A candidate must satisfy recovery and space/latency constraints before any endurance gain justifies recommending it.
- On the extension side, compare measured placement coverage, stale rejections, extended and abandoned pages and relation size with the device traces. A contiguous PostgreSQL block sequence is an observed logical placement metric. Whether it results in larger device requests or less media traffic is a device experiment. Defer changes to core writeback, device hints and physical log formats until those measurements identify a remaining problem.

## Test results on the current checkout

| PostgreSQL build | Installed logam 1.3 | Focused review tests | Both SQL regression suites | Additional coverage |
|---|---|---|---|---|
| 17.2 | Built on x86-64 Linux | Pass | Pass | — |
| 18.4 | Built on x86-64 Linux with the checkout's existing version warning | Pass | Pass | — |
| 19.0 | Built on x86-64 Linux | Pass | Pass | Concurrency stress passed. All seven diagnostic checks returned the expected result. |

With PostgreSQL 19.0, B-tree `bt_index_check` with heap-all-indexed checking, `pageinspect` and the visibility checks worked in the compatibility suite. `verify_heapam`, `pgstattuple`, and `pgstattuple_approx` returned the heap-only error. This is a reproduced tooling limitation. [Compatibility harness](../../test/compat.sh)

### Whole-partition retention versus row deletion

On a disposable PostgreSQL 19.0 cluster on Linux Btrfs, I created two 8,192-row partitions with primary-key indexes, expired one partition, and checked the retained rows and payloads in both directions with `EXCEPT ALL`. I ran three repetitions of each combination. Durability and full-page writes were enabled. Autovacuum and background-writer cleaning were disabled for this isolated measurement. WAL values are LSN deltas including the final checkpoint. Checkpoint buffers are cluster-wide deltas on the isolated cluster.

| AM | Expiry operation | WAL bytes, median [min–max] | Checkpoint buffers, median [min–max] |
|---|---|---:|---:|
| heap | Drop partition | 63,776 [63,288–76,568] | 10 [10–12] |
| heap | DELETE then VACUUM | 3,163,720 [3,160,744–3,167,592] | 29 [29–29] |
| logam | Drop partition | 59,328 [54,872–60,112] | 10 [10–10] |
| logam | DELETE then VACUUM | 3,165,384 [3,163,416–3,167,752] | 29 [29–29] |

In this test, expiry granularity accounted for the large difference. It is direct evidence for including native partition retention in the baseline whenever the workload can expire a whole partition. It does not establish comparative throughput, locking behavior under load, or NAND savings. [Reproduction](../../test/review-retention.sql)

### Direct logam comparison for batched INSERT

On the same PostgreSQL 19.0 setup, I alternated three repetitions per AM, using stock heap and default logam settings. Each trial inserted 16,384 indexed rows in four committed batches of 4,096 rows, with 150 ms gaps, and then ran a final checkpoint. The SQL fixture checks row count, key domain, and every payload. WAL and checkpoint counters use the same definitions as in the retention test. Main-fork size includes allocated but unused heap pages and excludes indexes, TOAST and auxiliary forks.

| AM | WAL bytes, median [min–max] | Checkpoint buffers, median [min–max] | Main-fork bytes, all runs |
|---|---:|---:|---:|
| heap | 6,373,208 [6,372,656–6,384,936] | 659 [659–659] | 4,972,544 |
| logam | 6,374,384 [6,369,736–6,378,512] | 659 [659–660] | 5,029,888 |

The WAL ranges overlapped and checkpoint writes were almost identical. Logam allocated seven additional 8 KiB pages in each trial, a 1.15% larger main fork. This workload provides no evidence of an insert-write advantage for default logam. It does not cover concurrent writers, COPY, cache pressure, sustained growth, or device writes. [Reproduction](../../test/review-ingest.sql)

### What the earlier checkpoint results measured

The previous report's cache-resident UPDATE tests on PostgreSQL 19.0 used four committed updates to the same 768 HOT-updated rows, in a 6,144-row table with 3,200-byte inline values and fillfactor 50. With 192 MiB shared buffers and 150 ms gaps, four forced checkpoints yielded about 24.02 MiB of relation writes, versus 6.02 MiB with one forced checkpoint after the last burst. In eight additional runs, starting a spread checkpoint after the first update versus the fourth gave 1,538 versus 770 written buffers including an identical final drain. These were historical timing experiments on the earlier implementation, not reproduced under 1.3 in this review. They do not establish a logam insert effect or validate an adaptive scheduler.
