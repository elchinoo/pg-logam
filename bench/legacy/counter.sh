#!/bin/sh
# Counter workload: in-place UPDATE (heap, heapnd) vs delta rows + background fold.
# Usage: PGHOST=.. PGPORT=.. bench/legacy/counter.sh [dbname] [keys] [seconds] [clients] [fold_interval_s]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
DB=${1:-postgres}; KEYS=${2:-10}; SECS=${3:-10}; CLIENTS=${4:-8}; FOLD_EVERY=${5:-1}
T=$(mktemp -d)
# RECLAIM=truncate loads the benchmark-only TRUNCATE fold (bench/legacy/unsafe_fold.sql); the default is the real, MVCC-safe fold
FOLD=heapnd_counter_fold
if [ "${RECLAIM:-delete}" = truncate ]; then FOLD=bench_counter_fold_truncate; psql -X -q -d "$DB" -f "$(dirname "$0")/unsafe_fold.sql" >/dev/null 2>&1; fi
psql -X -q -d "$DB" <<SQL >/dev/null 2>&1
CREATE EXTENSION IF NOT EXISTS heapnd;
DROP TABLE IF EXISTS cu_heap, cu_logam;
CREATE TABLE cu_heap  (k int PRIMARY KEY, n bigint) USING heap;
CREATE TABLE cu_logam (k int PRIMARY KEY, n bigint) USING heapnd;
INSERT INTO cu_heap  SELECT g, 0 FROM generate_series(1, $KEYS) g;
INSERT INTO cu_logam SELECT g, 0 FROM generate_series(1, $KEYS) g;
DROP VIEW IF EXISTS cd; DROP TABLE IF EXISTS cd_base, cd_delta; DELETE FROM heapnd_counters WHERE counter_name = 'cd';
SELECT heapnd_counter_create('cd', window_seconds => 2);
INSERT INTO cd_base SELECT g, 0 FROM generate_series(1, $KEYS) g;
SQL
for t in cu_heap cu_logam; do
  printf '\\set k random(1,%s)\nUPDATE %s SET n = n + 1 WHERE k = :k;\n' $KEYS $t > $T/$t.sql
done
printf '\\set k random(1,%s)\nINSERT INTO cd_delta (k, d) VALUES (:k, 1);\n' $KEYS > $T/cd.sql

run() { # label script [folder]
  # With autovacuum=on the WAL figure (a global LSN difference) would include autovacuum work on the
  # PREVIOUS variant's table. Clean every table and let the system go quiet before measuring.
  psql -X -q -At -d "$DB" -c "VACUUM cu_heap, cu_logam, cd_base" >/dev/null 2>&1
  n=0; while [ "$(psql -X -At -d "$DB" -c "select count(*) from pg_stat_activity where backend_type='autovacuum worker'")" != 0 ] && [ $n -lt 60 ]; do sleep 1; n=$((n+1)); done
  psql -X -q -At -d "$DB" -c "CHECKPOINT" >/dev/null
  S=$(psql -X -At -d "$DB" -c "select pg_current_wal_insert_lsn()")
  if [ -n "$3" ]; then ( while [ ! -f $T/stop ]; do psql -X -q -At -d "$DB" -c "select $FOLD('cd')" >/dev/null; sleep $FOLD_EVERY; done ) & F=$!; fi
  OUT=$(pgbench -n -c $CLIENTS -j 4 -T $SECS -f $2 "$DB" 2>&1)
  if [ -n "$3" ]; then touch $T/stop; wait $F; fi
  E=$(psql -X -At -d "$DB" -c "select pg_current_wal_insert_lsn()")
  N=$(echo "$OUT" | sed -n 's/.*actually processed: //p'); TPS=$(echo "$OUT" | sed -n 's/^tps = \([0-9.]*\).*/\1/p')
  W=$(psql -X -At -d "$DB" -c "select pg_wal_lsn_diff('$E','$S')::bigint")
  case $N in ''|*[!0-9]*) N=0;; esac   # pgbench failure leaves N empty; report instead of crashing
  printf '%-28s tps=%-9s txns=%-8s wal=%6s MB  wal/txn=%s B\n' "$1" "$TPS" "$N" "$((W/1048576))" "$([ $N -gt 0 ] && echo $((W/N)) || echo -)"
}
echo "keys=$KEYS clients=$CLIENTS seconds=$SECS"
run "UPDATE heap"            $T/cu_heap.sql
run "UPDATE heapnd"           $T/cu_logam.sql
run "delta insert + fold/${FOLD_EVERY}s" $T/cd.sql fold
psql -X -At -d "$DB" -c "select $FOLD('cd', force => true) is not null" -c "select 'check: delta view sum='||sum(v) from cd" -c "select 'check: sums match txns? heap='||sum(n) from cu_heap"
rm -rf $T
