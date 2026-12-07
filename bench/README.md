# Benchmark entry points

- [core/](core/) contains classifier, allocation, maintenance, expiry, adaptive-decay, region-heat and FDP characterization drivers, plus their reporting tools.
- [workloads/](workloads/) contains the staged SQL workloads shared by the research drivers and differential tests.
- [device/](device/) contains the Linux partition host-write harness and its SQL fixtures.
- [legacy/](legacy/) contains the original stock-PostgreSQL and extension-only experiments.
- [harness.sh](harness.sh) is the shared cluster and staged measurement helper.

Build the research and stock installations with `make postgres` and `make stock`. Drivers that compare both builds use the repo-local prefixes by default. Single-server drivers accept `PG_CONFIG` and use the research prefix for TTL and heat, or the stock prefix for general workloads, maintenance and file characterization. New captured output defaults to `build/results/` in the aggregate drivers that save CSV files. Existing overrides such as `STOCK_CONFIG`, `HEAPND_CONFIG`, `STOCK_BIN` and `HEAPND_BIN` still work.

Examples from the repository root:

```sh
REPS=1 ROWS=10000 STEADY_OPS=1000 sh bench/core/workload.sh wl-hotspot-1
sh bench/core/classify.sh
python3 bench/core/classify-report.py results/raw/classify-full/all.csv
```

Use disposable database clusters and dedicated devices where applicable. Some legacy and device benchmarks reset shared stats or remove scratch tables and require `HEAPND_BENCH_UNSAFE=1`. Device measurements must identify scope, foreground and drain intervals, and whether the counter measures host or media writes. See [results](../results/README.md) and the [benchmark protocol](../plan/plan-04.md#10-benchmarks-and-the-causal-model).
