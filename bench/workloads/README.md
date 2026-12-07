# Staged SQL workloads

The active fixtures are in this directory. Runners resolve them with `WORKLOAD_DIR` or use this directory by default. The single-row update fixtures draw one key per operation before executing UPDATE, independent of the scan and physical row order.

[archive/pre-reconciliation](archive/pre-reconciliation/) keeps the original fixtures for interpreting earlier evidence. Those fixtures evaluated random keys inside UPDATE predicates. Use `WORKLOAD_DIR="$PWD/bench/workloads/archive/pre-reconciliation"` when intentionally replaying that historical version. A corrected-fixture result belongs to a new series and should carry the fixture revision.
