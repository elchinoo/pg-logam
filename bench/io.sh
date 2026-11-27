#!/bin/sh
# Data-page write volume, measured with pg_stat_io, on tables much larger than
# shared_buffers (start the server with a small one, e.g. shared_buffers=16MB).
# Counts relation writes by every backend type (backends, bgwriter, checkpointer).
# Usage: PGHOST=.. PGPORT=.. bench/io.sh [dbname]
DB=${1:-postgres}
SECTIONS=${SECTIONS:-AB}   # run only part: SECTIONS=A or SECTIONS=B
T=$(mktemp -d)
q() { psql -X -q -At -d "$DB" "$@"; }
io_writes() { # prints "<writes> <MB>" for object=relation since the last reset
  q -c "SELECT pg_stat_force_next_flush()" >/dev/null
  q -c "SELECT COALESCE(sum(writes),0)::bigint || ' writes, ' || round(COALESCE(sum(write_bytes),0)/1048576.0)::text || ' MB' FROM pg_stat_io WHERE object='relation'"
}
q -c "CREATE EXTENSION IF NOT EXISTS logam" >/dev/null 2>&1
echo "shared_buffers=$(q -c 'show shared_buffers')"
[ "$(q -c 'show autovacuum')" = on ] && echo "WARNING: autovacuum=on. pg_stat_io is global, so autovacuum/bgwriter writes to OTHER tables are charged to the run (seen: +140 MB). Use autovacuum=off for clean numbers."

if [ "${SECTIONS#*A}" != "$SECTIONS" ]; then
echo "== A. churn: delete half + VACUUM + CHECKPOINT, then insert 400k rows (table ~170MB) =="
for am in heap logam; do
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
  printf '%-6s %s\n' $am "$(io_writes)"
done

fi
if [ "${SECTIONS#*B}" != "$SECTIONS" ]; then
echo "== B. random-key counters: 2M keys (~150MB with PK), 8 clients, 15s =="
K=2000000
q <<SQL >/dev/null
DROP TABLE IF EXISTS io_cu; CREATE TABLE io_cu (k int PRIMARY KEY, n bigint) USING heap;
INSERT INTO io_cu SELECT g, 0 FROM generate_series(1, $K) g;
DROP VIEW IF EXISTS io_cd; DROP TABLE IF EXISTS io_cd_base, io_cd_delta; DELETE FROM logam_counters WHERE counter_name = 'io_cd';
SELECT logam_counter_create('io_cd', window_seconds => 2);
INSERT INTO io_cd_base SELECT g, 0 FROM generate_series(1, $K) g;
VACUUM ANALYZE io_cu; VACUUM ANALYZE io_cd_base;
SQL
printf '\\set k random(1,%s)\nUPDATE io_cu SET n = n + 1 WHERE k = :k;\n' $K > $T/u.sql
printf '\\set k random(1,%s)\nINSERT INTO io_cd_delta (k, d) VALUES (:k, 1);\n' $K > $T/d.sql
for mode in update delta; do
  q -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
  f=$T/u.sql; [ $mode = delta ] && f=$T/d.sql
  N=$(pgbench -n -c 8 -j 4 -T 15 -f $f "$DB" 2>&1 | sed -n 's/.*actually processed: //p')
  [ $mode = delta ] && q -c "SELECT logam_counter_fold('io_cd', force => true)" >/dev/null 2>&1
  q -c "CHECKPOINT" >/dev/null
  printf '%-7s txns=%-8s %s\n' $mode "$N" "$(io_writes)"
done
fi
rm -rf $T
