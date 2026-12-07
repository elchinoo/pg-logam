# HeapND

HeapND investigates how PostgreSQL can do less storage work on NAND-backed SSDs while retaining heap semantics. It has two buildable parts: a heap-compatible extension for stock PostgreSQL and a patched PostgreSQL 19 research tree for lifetime-aware placement.

The research path keeps same-page updates eligible, including HOT, and uses allocation classes when a new page is needed. The classifier uses tuple lineage, and the range directory and coordination state provide advisory placement hints. TTL, adaptive decay, region heat and FDP instrumentation are separate experiments. A PostgreSQL page-write reduction, lower device host writes and lower NAND media writes are separate results.

| Location | Contents |
|---|---|
| [extension/](extension/) | PGXS extension, access method handler, counter API and extension upgrade SQL |
| [postgres/source/](postgres/source/) | Buildable PostgreSQL 19.0 source with the imported research changes |
| [postgres/patches/](postgres/patches/) | Consolidated upstream delta and ordered experimental patch history |
| [test/](test/) | SQL regressions, extension and server lifecycle qualification, and core-specific conformance tests |
| [bench/](bench/) | Research drivers, reusable workload fixtures, and legacy and device benchmarks |
| [results/](results/) | Phase reports and retained raw experiment data |
| [plan/](plan/) | Implementation contract, evaluation gates and the FDP track |
| [research/](research/) | Manuscript, bibliography and the archived PDF draft |
| [integration/linux/](integration/linux/) | Linux integration boundary and locations for kernel and eBPF work |
| [DESIGN.md](DESIGN.md) | Design history, open limitations and prior measurements |

## Build and verify

From the repository root, using GNU Make on Linux:

```sh
make verify-postgres
make postgres
make stock
```

These build and install into the ignored `build/` directory, with separate prefixes at `build/install/heapnd` and `build/install/stock`. The build script enables assertions and debug symbols to match the imported research setup. Set `JOBS` to control parallelism. See [PostgreSQL source provenance and build options](postgres/README.md).

To build only the extension against an existing PostgreSQL installation, run `make PG_CONFIG=/path/to/pg_config` and `make install PG_CONFIG=/path/to/pg_config`. The root Makefile delegates to the extension. Run `make installcheck PG_CONFIG=/path/to/pg_config` against an isolated running server. [Test entry points](test/README.md)

Review [the gates](plan/README.md) before interpreting a benchmark. The phase reports record results on their respective snapshots and test environments. They do not establish NAND endurance without the device evidence required by Gate E.

## Research runs

Use `make research-list` to discover the captured build, test, benchmark and trace tasks. The [research workflow](research/workflow.md) documents run manifests, raw artifacts, the offline heat analysis, and the distinction between a smoke check and qualification.
