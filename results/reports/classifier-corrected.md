# Corrected-fixture classifier rerun

**Date:** 2026-12-02. **Builds:** PostgreSQL 19.0 stock and the vendored HeapND research tree, both with assertions and debug symbols. [Environment and binary hashes](../raw/classify-corrected/environment.txt)

The matrix completed 114 trials with matched replicate seeds, one key draw per UPDATE and exactly 20,000 successful updates per trial. Each treatment used 200,000 rows, 200-byte payloads, 4,000 ramp updates, 128 MiB shared buffers, fsync on, and autovacuum off. The steady phase committed its update batch in one transaction. A final checkpoint drained dirty pages. Stock heap swept seven fillfactors from 100 to 50. The stationary classifier swept five hot fillfactors from 95 to 50, with cold fillfactor 100. Moving, uniform, and random control used hot fillfactor 75. Runs were grouped by treatment, with three repeats per cell.

## Results

All rows below are medians including the checkpoint drain, except the explicit HOT and main-fork metrics. Host bytes are sector deltas from the shared Linux ext4 logical volume. WAL bytes are PostgreSQL LSN deltas. Neither measures NAND media writes. The denominator is updated rows within the committed batch.

| Workload | Treatment | WAL B/update | Host B/update | HOT | Main fork MiB |
|---|---|---:|---:|---:|---:|
| Stationary | Heap 90 | 408.2 | 716.4 | 27.3% | 56.8 |
| Stationary | Heap 50 | 290.9 | 604.6 | 61.4% | 102.1 |
| Stationary | Learned, hot 50 | 296.1 | 612.1 | 60.8% | 52.8 |
| Stationary | Known-key reference, hot 50 | 293.0 | 608.7 | 61.4% | 52.5 |
| Stationary | Random control, hot 75 | 434.7 | 745.1 | 20.1% | 52.5 |
| Moving | Heap 90 | 2,963.3 | 5,928.1 | 78.2% | 53.2 |
| Moving | Learned, hot 75 | 3,072.6 | 6,016.4 | 18.4% | 52.5 |
| Uniform | Heap 90 | 2,963.7 | 5,928.1 | 78.3% | 53.2 |
| Uniform | Learned, hot 75 | 3,069.9 | 6,011.9 | 18.4% | 52.5 |

**The strongest result is selective headroom.** On the stationary workload, learned hot-50 had nearly heap-50 HOT rate and write volume with about **half the main-fork space**. Against heap-90 it used **14.6% fewer host bytes** and **27.5% less WAL** after the drain. The earlier 41–48% host reduction does not reproduce under this protocol. The uniform and moving controls had more host writes and WAL under learned placement than heap-90. At hot-75, the stationary known-key control wrote 679.1 host B/update and the random control wrote 745.1, which distinguishes targeted headroom from splitting an arbitrary set of rows.

**Gate C:** at hot fillfactor 50, learned placement captured **0.97** of the reference savings in both host and WAL bytes against heap-90. The reference host saving was about 15.0%, barely above the eligibility threshold. The other host comparisons did not have a 15% reference benefit. This qualifies the tested stationary configuration only. **Gate D host target:** the learned 14.6% reduction fell short of 15% on this rerun. Grouped order and shared-volume attribution matter near the threshold. **Gate E:** both installed NVMe devices exposed zero Linux write streams and this run had no media telemetry. Device placement and endurance remain open.

## Reproduce

```sh
REPS=3 ROWS=200000 STEADY_OPS=20000 \
  BASELINES='heap:100 heap:95 heap:90 heap:85 heap:75 heap:65 heap:50' \
  make research-classifier
```

The Python report reads the pipe-delimited raw output, validates replicate counts and rejects a benefit-capture denominator below 15% or within its conservative noise rule. Three repeats give descriptive spreads rather than a strong estimate of external variability. These batch experiments do not cover per-commit latency, production vacuum debt, or long-run media amplification.

[Raw trials](../raw/classify-corrected/all.csv) · [Per-treatment ranges and capture](../raw/classify-corrected/summary.txt) · [Acceptance protocol](../../plan/plan-04.md#104-acceptance-gates-final)

## Corrected throughput comparison

The [performance run](../raw/performance-corrected/01.log) used the corrected point-key update and read paths, matched seeds, five repeats, 20,000 operations per throughput batch, and 4,000 in-engine latency samples per repeat. The recorded medians were **−8.5% update TPS**, **−11.6% insert TPS**, and **+2.9% point-read TPS**. Point-update p99 within the measured batch was 24 µs versus 27 µs on stock. The run failed the 5% update/insert throughput targets. The p99 measure excludes client round trips and per-row durable commits. It does not qualify production tail latency. [Run manifest and raw data](../raw/performance-corrected/)

## Exploratory heat prediction

Using reconstructed planned target traces from one seeded replicate per workload, I evaluated three rankings over later 500-update windows with a 200-key budget. On the stationary trace the learned recurrence model covered **10.22%** of held-out updates, versus **10.05%** for decayed count and **9.94%** for last-window frequency. On the moving trace all covered **about 0.74–0.75%**. This small planned-trace experiment gives no persuasive reason to replace the simple baseline. The model was evaluated offline and did not steer any PostgreSQL writes. [Trace artifacts and run manifests](../raw/trace-study/) · [Evaluation protocol](../../research/workflow.md#offline-heat-prediction)
