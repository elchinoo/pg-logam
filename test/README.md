# Validation

- [regression/](regression/) contains SQL fixtures and expected output for the PGXS extension. The root `make installcheck` uses these fixtures.
- `stress.sh`, `upgrade.sh`, `compat.sh`, `review.py` and `qualify.sh` cover supported SQL behavior, extension upgrades, maintenance tooling, concurrency and server lifecycle. `qualify.sh` uses throwaway clusters. Its ENOSPC scenario has extra device/mount requirements.
- [core/](core/) covers mechanisms that require the patched PostgreSQL build: stamps, coordination, class-aware bulk allocation, directory reuse, FDP hints, differential execution, isolation, resource bounds and crash/PITR/replication.
- `review-ingest.sql` and `review-retention.sql` are SQL fixtures that validate retained contents while gathering write metrics.

Typical research smoke checks after `make postgres`:

```sh
sh test/core/stamp-test.sh
sh test/core/coord-test.sh
sh test/core/bulk-test.sh
sh test/core/dir-test.sh
sh test/core/fdp-test.sh
```

Run these scratch-cluster drivers serially unless their ports and scratch files have been explicitly isolated. See the script headers for requirements and overrides. The research [gates](../plan/README.md) combine this evidence with benchmark and device results.
