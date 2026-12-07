# Running and reproducing HeapND research

The top-level Makefile is the entry point. `make research-list` lists the available tasks. Timed experiments should run serially on an isolated system. The Python runner serializes its own tasks within this checkout and propagates nonzero process exits to Make.

| Work | Entry points |
|---|---|
| Build and verify | `make research-build-stock`, `make research-build-heapnd`, `make research-verify-source` |
| Correctness | `make research-test-postgres`, `make research-test-extension`, `make research-test-core`, `make research-differential`, `make research-qualify` |
| Host experiments | `make research-classifier`, `make research-adaptive`, `make research-performance`, `make research-workload`, `make research-maintenance`, `make research-expiry`, `make research-heat` |
| Device experiments | `make research-fdp` characterizes file I/O. `make research-device` requires an explicitly selected scratch device directory and `HEAPND_BENCH_UNSAFE=1`. Consult [Gate E](../plan/plan-04-fdp.md) for hardware qualification and media counters. |
| Historical benchmarks | `make research-legacy-NAME`; consult `make research-list`. These require an explicitly selected scratch server and `HEAPND_BENCH_UNSAFE=1`. |
| Trace analysis | `make research-trace-export`, `make research-trace` |
| Inspect outputs | `make research-verify RUN=path/to/run`, `make research-report CSV=path/to/all.csv` |

Build both PostgreSQL variants before cross-engine experiments. `research-test-extension` creates its own cluster and runs the extension suites on the selected installation. Lifecycle qualification defaults to non-mount scenarios on the research server. Supply `PG_CONFIGS` for cross-major coverage. The disposable loop-device ENOSPC area requires explicit selection with `--arg=enospc` and the prerequisites listed by the qualification script.

## Run records

Each run creates a unique directory under `build/research/`, or under `--runs`. The manifest records command vectors, declared parameter overrides, timestamps, Git revision and dirty state, hashes for relevant input files and available local server binaries, per-step status, and output hashes. Each step has a separate log. Drivers that produce CSV files write into the run's `artifacts/` directory. A failed gate keeps its evidence and returns failure. A successful smoke run does not certify every gate. Freeze the source revision before collecting publication evidence, and keep manifests and raw results in [results/raw](../results/README.md) or an equivalent archive.

```sh
make research-classifier RESEARCH_ARGS='--set REPS=1 --set ROWS=10000 --set STEADY_OPS=1000 --set WL=wl-hotspot-1 --set SWEEP=50'
make research-workload RESEARCH_ARGS='--arg=wl-hotspot-moving'
make research-verify RUN=build/research/<run-id>
make research-report CSV=results/raw/classify-corrected/all.csv
```

## Offline heat prediction

Supply an ordered CSV with `op,key` columns, ideally observed committed update events from a representative application. Use opaque, consistent keys. The analysis fits a small recurrence model from earlier windows and evaluates later windows chronologically at a fixed key budget. It reports precision, recall and the share of future update operations covered, against last-window frequency and decayed count. For a supplied trace, retain the collection protocol and keep training and test windows disjoint. A short synthetic or reconstructed trace establishes only the pipeline and that particular out-of-sample result.

```sh
make research-trace-export RESEARCH_ARGS='--arg=wl-hotspot-moving'
make research-trace RESEARCH_ARGS='--arg=path/to/update-trace.csv --arg=--window --arg=500 --arg=--budget --arg=200'
make research-trace RESEARCH_ARGS='--arg=--demo'
```

The export reconstructs the planned target selection for a seeded test fixture with PostgreSQL's PRNG in a separate cluster. It leaves the timed database path free of tracing writes. The estimator reports predictive accuracy at each held-out window. Its result is an offline model comparison. Before introducing a learned policy, compare against the simple baselines on held-out workload instances and replay an identical committed trace through PostgreSQL to measure actual placement, HOT, host bytes, latency, and footprint.

## Evidence for a thesis or paper

Pre-register workload families, comparators, uncertainty method, effect threshold and stopping rules. Preserve raw repeat-level results, including invalid and negative runs with their reasons. Keep syscall/page counters, device host bytes, and device media bytes distinct. For confirmatory runs, randomize or block order and use an isolated device, measured warm-up and drain intervals, consistent occupancy and durability, and enough independent repetitions to resolve the claimed effect. Use matched-seed comparisons within a workload and separate workload instances for external validation. A claim about NAND endurance requires compatible media telemetry or a validated device-specific model. [Research contract](../plan/plan-04.md)
