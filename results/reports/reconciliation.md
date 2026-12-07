# Repository consolidation validation

**Date:** 2026-12-02. **Starting application revision:** `03cfbbde`. PostgreSQL source came from the active research tree, including the changes beyond the archived patch series. See the [source record](../../postgres/README.md).

## Verified

| Area | Result |
|---|---|
| Source import | Reversing the consolidated delta reconstructed the locally extracted PostgreSQL 19.0 release. Replaying the historical series including the import tail recreated the vendored source. [Transcript](../raw/reconciliation/source-check.log) |
| Builds | Both the research build and reconstructed stock PostgreSQL 19.0 built and installed the extension plus the test contrib modules through repository-local targets. |
| PostgreSQL regression | All 243 tests passed on the research build. [Transcript](../raw/reconciliation/postgres-regression.log) |
| Extension | Both PGXS regressions, focused review checks, and all seven expected compatibility outcomes passed on both local 19.0 builds. The historical extension upgrade and stress suites passed on the stock build. [Transcript](../raw/reconciliation/extension.log) |
| Core experiments | Stamps 37/37, coordination 12/12, bulk 6/6, directory 6/6, FDP file hints 5/5, isolation 6/6, bounds 4/4. [Transcript](../raw/reconciliation/core-tests.log) |
| Research recovery | Crash recovery with stamps, recovery to a named WAL target, and logical replication of stamped tuples passed. [Transcript](../raw/reconciliation/crash-and-replication.log) |
| Differential and staged workloads | Seven default differential workloads matched on complete-row hashes and counts, with structural validation clean. The XID-burn fixture passed a separate small differential run. The relocated staged benchmark ran with a small fixed-hotspot workload. [Default run](../raw/reconciliation/differential.log) · [XID burn](../raw/reconciliation/differential-burn.log) · [Staged workload](../raw/reconciliation/workload.log) |

## Fixture correction

A small differential run produced matching counts and clean structure but a different uniform-update fingerprint. The original fixture sampled `random()` in the UPDATE predicate. With a volatile predicate, evaluating it during a scan can consume a different sequence of random draws as rows move, and it does not enforce one selected key per statement. The active fixtures now draw the target key into a variable before the UPDATE. The differential runner now hashes all columns, checks SQL exit status and requires successful structural verification on the research build. The [first mismatch](../raw/reconciliation/differential-before-fixture-fix.csv) and [original workload inputs](../../bench/workloads/archive/pre-reconciliation/) remain available for provenance. Historical measurements belong to the workload versions that produced them.

These checks cover consolidation and reproducibility on the local Linux PostgreSQL 19.0 builds. They do not rerun the old performance matrices or measure NAND media writes. The FDP test verifies the PostgreSQL-side file-hint mechanism. Device qualification remains governed by [Gate E](../../plan/README.md).
