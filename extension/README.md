# HeapND extension

This is the PGXS project for `CREATE EXTENSION heapnd`, including the heap-compatible placement method and the counter SQL API. It can build against stock PostgreSQL. Use the patched server in [postgres](../postgres/README.md) for the lineage, allocator and device-hint research scenarios.

`heapnd--1.0.sql` and the numbered upgrade scripts are the SQL sources. PGXS assembles later full install scripts during the build. The SQL regression fixtures are in [test/regression](../test/regression/).
