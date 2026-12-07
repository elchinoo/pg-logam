# Research plans and gates

[Plan 04](plan-04.md) is the implementation contract. [The FDP annex](plan-04-fdp.md) owns device-hint experiments independently of the heap allocation policy. The plan preserves stock same-page placement, constrains range search and reservation, and treats the directory and heat telemetry as advisory.

[Acceptance gates and thresholds](plan-04.md#104-acceptance-gates-final) remain authoritative. This index links each gate to its evidence:

| Gate | Evidence |
|---|---|
| A · Correctness | [Regression and lifecycle tests](../test/README.md), [Phase 6 report](../results/reports/feas-08.md) |
| B · Bounded resources | [Coordination, directory and bounds tests](../test/core/), [Phase 6 report](../results/reports/feas-08.md) |
| C · Classification | [Reference versus learned classifier report](../results/reports/feas-04.md), [raw data](../results/raw/classify-full/), [adaptive decay report](../results/reports/feas-11.md) |
| D · Performance | [Performance driver](../bench/core/perf-test.sh), [Phase 6 report](../results/reports/feas-08.md), [raw performance data](../results/raw/perf-full/raw.csv) |
| E · Device claims | [Host-write report](../results/reports/nand-01.md), [FDP qualification protocol](plan-04-fdp.md#qualification-protocol-fdp-3-entry-must-pass-before-any-waf-claim) |

Phase reports apply to their measured build and workload. Compare [what the evidence covers](../results/README.md) before carrying a phase verdict forward. Gate E remains open for NAND media-write and FDP placement claims.

The [corrected-fixture rerun](../results/reports/classifier-corrected.md) is the latest evidence for Gates C and D. It qualifies the stationary classifier case and records misses against the host-write and update/insert throughput targets. The [research workflow](../research/workflow.md) describes how to reproduce and extend those measurements.
