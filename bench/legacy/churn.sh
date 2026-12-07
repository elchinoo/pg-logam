#!/bin/sh
# Write-amplification comparison, heap vs heapnd, for a "log table with churn":
#   1. load N rows, delete half, VACUUM  (leaves holes in old pages)
#   2. CHECKPOINT so every page is clean (the next touch of any page costs a full-page image)
#   3. insert M new rows; report WAL bytes, full-page-image bytes (pg_walinspect) and
#      the number of distinct pages that received the new rows
# Usage: PGHOST=.. PGPORT=.. bench/legacy/churn.sh [dbname]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
DB=${1:-postgres}
psql -X -q -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS heapnd" -c "CREATE EXTENSION IF NOT EXISTS pg_walinspect" 2>/dev/null
for am in heap heapnd; do
psql -X -q -At -d "$DB" <<SQL
DROP TABLE IF EXISTS churn_$am;
CREATE TABLE churn_$am (id bigint, payload text) USING $am;
INSERT INTO churn_$am SELECT g, repeat('x', 100) FROM generate_series(1, 400000) g;
DELETE FROM churn_$am WHERE id % 2 = 0;
VACUUM churn_$am;
CHECKPOINT;
SELECT pg_current_wal_insert_lsn() AS start_lsn \gset
INSERT INTO churn_$am SELECT g, repeat('y', 100) FROM generate_series(1000001, 1100000) g;
SELECT pg_current_wal_insert_lsn() AS end_lsn \gset
SELECT format('%-6s wal=%s  fpi_bytes=%s  pages_receiving_new_rows=%s',
  '$am',
  pg_size_pretty(pg_wal_lsn_diff(:'end_lsn', :'start_lsn')),
  (SELECT pg_size_pretty(COALESCE(sum(fpi_size), 0)) FROM pg_get_wal_stats(:'start_lsn', :'end_lsn')),
  (SELECT count(DISTINCT (ctid::text::point)[0]) FROM churn_$am WHERE id > 1000000));
SQL
done
