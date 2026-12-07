#!/bin/sh
# Diagnose run-to-run variance of the churn benchmark: for each trial record everything that could
# explain the data-page write volume. Usage: PGHOST=.. PGPORT=.. bench/legacy/churn_diag.sh am [trials] [autovac_on|off]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
AM=${1:-heap}; N=${2:-4}; AV=${3:-on}; DB=postgres
q() { psql -X -q -At -d "$DB" "$@"; }
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
for i in $(seq 1 $N); do
  T=dg_$AM
  q <<SQL >/dev/null
DROP TABLE IF EXISTS $T;
CREATE TABLE $T (id bigint, payload text) USING $AM;
$( [ "$AV" = off ] && echo "ALTER TABLE $T SET (autovacuum_enabled = off);" )
INSERT INTO $T SELECT g, repeat('x', 100) FROM generate_series(1, 1200000) g;
DELETE FROM $T WHERE id % 2 = 0;
SQL
  VAC=$(psql -X -d "$DB" -c "VACUUM (VERBOSE) $T" 2>&1 | sed -n 's/^.*tuples: \([0-9]* removed, [0-9]* remain, [0-9]* are dead but not yet removable\).*/\1/p' | head -1)
  q <<SQL >/dev/null
CHECKPOINT;
CHECKPOINT;
SELECT pg_stat_reset_shared('io');
SQL
  PRE=$(q -c "SELECT pg_relation_size('$T')/8192, (SELECT num_timed+num_requested FROM pg_stat_checkpointer)")
  q -c "INSERT INTO $T SELECT g, repeat('y', 100) FROM generate_series(2000001, 2400000) g" >/dev/null
  q -c "SELECT pg_stat_force_next_flush()" >/dev/null
  MID=$(q -c "SELECT COALESCE(sum(writes),0)::bigint||' w/'||round(COALESCE(sum(write_bytes),0)/1048576.0)||'MB' FROM pg_stat_io WHERE object='relation'")
  q -c "CHECKPOINT" >/dev/null; q -c "SELECT pg_stat_force_next_flush()" >/dev/null
  POST=$(q -c "SELECT COALESCE(sum(writes),0)::bigint||' w/'||round(COALESCE(sum(write_bytes),0)/1048576.0)||'MB' FROM pg_stat_io WHERE object='relation'")
  BY=$(q -c "SELECT string_agg(backend_type||'='||round(w/1048576.0)||'MB', ' ') FROM (SELECT backend_type, sum(write_bytes) w FROM pg_stat_io WHERE object='relation' GROUP BY 1 HAVING sum(write_bytes)>0) s")
  NEW=$(q -c "SELECT count(DISTINCT (ctid::text::point)[0])||' pages, blk '||min((ctid::text::point)[0])::int||'..'||max((ctid::text::point)[0])::int FROM $T WHERE id > 2000000")
  CP=$(q -c "SELECT num_timed+num_requested FROM pg_stat_checkpointer")
  AVC=$(q -c "SELECT vacuum_count||'/'||autovacuum_count FROM pg_stat_user_tables WHERE relname='$T'")
  echo "$AM#$i nblocks-before=${PRE%|*} vacuum: $VAC"
  echo "      after-insert=$MID after-ckpt=$POST | new rows: $NEW | by: $BY | ckpts-during-run=$(( CP - $(echo $PRE | cut -d'|' -f2) - 1 )) vac/autovac=$AVC"
done
