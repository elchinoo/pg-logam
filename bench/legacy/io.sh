#!/bin/sh
# Data-page write volume from pg_stat_io on tables much larger than shared_buffers
# (start the server with a small one, e.g. shared_buffers=16MB).
#
# Reports WRITES and EXTENSIONS separately.  pg_stat_io counts relation extension
# (growing the file) in its own columns (extends / extend_bytes), not in writes.  An AM that
# grows the file (heapnd) and one that reuses space (heap) differ exactly there, so a
# comparison that sums only write_bytes is incomplete.  On filesystems where extension is
# a metadata-only fallocate the extend bytes are not device writes; where PostgreSQL zero-fills
# (e.g. macOS) they are.  Both numbers are shown so the reader can pick the right total.
#
# Counts relation I/O by every backend type (backends, bgwriter, checkpointer).
# Needs autovacuum=off (pg_stat_io is global).
#   SECTIONS=A|B|AB   RECLAIM=delete|truncate (counter fold reclaim mode)
# Usage: PGHOST=.. PGPORT=.. bench/legacy/io.sh [dbname]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
DB=${1:-postgres}
SECTIONS=${SECTIONS:-AB}
RECLAIM=${RECLAIM:-delete}
T=$(mktemp -d)
FOLD=heapnd_counter_fold   # RECLAIM=truncate loads the benchmark-only TRUNCATE fold (bench/legacy/unsafe_fold.sql)
if [ "$RECLAIM" = truncate ]; then FOLD=bench_counter_fold_truncate; psql -X -q -d "$DB" -f "$(dirname "$0")/unsafe_fold.sql" >/dev/null 2>&1; fi
q() { psql -X -q -At -d "$DB" "$@"; }
io() { # prints "<W> MB written + <E> MB extended = <S> MB"
  q -c "SELECT pg_stat_force_next_flush()" >/dev/null
  q -c "SELECT round(COALESCE(sum(write_bytes),0)/1048576.0)::int || ' MB written + ' || round(COALESCE(sum(extend_bytes),0)/1048576.0)::int || ' MB extended = ' || round((COALESCE(sum(write_bytes),0)+COALESCE(sum(extend_bytes),0))/1048576.0)::int || ' MB' FROM pg_stat_io WHERE object='relation'"
}
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
echo "shared_buffers=$(q -c 'show shared_buffers') reclaim=$RECLAIM"
[ "$(q -c 'show autovacuum')" = on ] && echo "WARNING: autovacuum=on. pg_stat_io is global, so autovacuum/bgwriter writes to OTHER tables are charged to the run."

if [ "${SECTIONS#*A}" != "$SECTIONS" ]; then
echo "== A. churn: delete half + VACUUM + CHECKPOINT, then insert 400k rows (table ~170MB) =="
for am in heap heapnd; do
  q <<SQL >/dev/null
DROP TABLE IF EXISTS io_churn_$am;
CREATE TABLE io_churn_$am (id bigint, payload text) USING $am;
INSERT INTO io_churn_$am SELECT g, repeat('x', 100) FROM generate_series(1, 1200000) g;
DELETE FROM io_churn_$am WHERE id % 2 = 0;
VACUUM io_churn_$am;
CHECKPOINT;
SELECT pg_stat_reset_shared('io');
INSERT INTO io_churn_$am SELECT g, repeat('y', 100) FROM generate_series(2000001, 2400000) g;
CHECKPOINT;
SQL
  printf '%-6s %s\n' $am "$(io)"
done
fi

if [ "${SECTIONS#*B}" != "$SECTIONS" ]; then
echo "== B. random-key counters: 2M keys (~150MB with PK), 8 clients, 15s =="
K=2000000
q <<SQL >/dev/null
DROP TABLE IF EXISTS io_cu; CREATE TABLE io_cu (k int PRIMARY KEY, n bigint) USING heap;
INSERT INTO io_cu SELECT g, 0 FROM generate_series(1, $K) g;
SQL
# one counter per delta AM, so the counter ALGORITHM and the storage AM can be separated:
#   update        in-place UPDATE on heap                     (baseline)
#   delta/heap    delta rows on a HEAP table + fold           (algorithm alone)
#   delta/heapnd   delta rows on a HEAPND table + fold          (algorithm + AM)
for c in io_cdh io_cdl; do
  q -c "DROP VIEW IF EXISTS $c" -c "DROP TABLE IF EXISTS ${c}_base, ${c}_delta" -c "DELETE FROM heapnd_counters WHERE counter_name = '$c'" >/dev/null 2>&1
done
q -c "SELECT heapnd_counter_create('io_cdh', window_seconds => 2, delta_am => 'heap')" \
  -c "SELECT heapnd_counter_create('io_cdl', window_seconds => 2, delta_am => 'heapnd')" \
  -c "INSERT INTO io_cdh_base SELECT g, 0 FROM generate_series(1, $K) g" \
  -c "INSERT INTO io_cdl_base SELECT g, 0 FROM generate_series(1, $K) g" \
  -c "VACUUM ANALYZE io_cu, io_cdh_base, io_cdl_base" >/dev/null
printf '\\set k random(1,%s)\nUPDATE io_cu SET n = n + 1 WHERE k = :k;\n' $K > $T/u.sql
printf '\\set k random(1,%s)\nINSERT INTO io_cdh_delta (k, d) VALUES (:k, 1);\n' $K > $T/dh.sql
printf '\\set k random(1,%s)\nINSERT INTO io_cdl_delta (k, d) VALUES (:k, 1);\n' $K > $T/dl.sql
for mode in update delta/heap delta/heapnd; do
  case $mode in update) f=$T/u.sql; c="";; delta/heap) f=$T/dh.sql; c=io_cdh;; delta/heapnd) f=$T/dl.sql; c=io_cdl;; esac
  q -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
  N=$(pgbench -n -c 8 -j 4 -T 15 -f $f "$DB" 2>&1 | sed -n 's/.*actually processed: //p')
  [ -n "$c" ] && q -c "SELECT $FOLD('$c', force => true)" >/dev/null 2>&1
  q -c "CHECKPOINT" >/dev/null
  printf '%-12s txns=%-8s %s\n' $mode "$N" "$(io)"
done
fi
rm -rf $T
