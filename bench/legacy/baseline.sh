#!/bin/sh
# Controlled baseline: which part of heapnd is responsible for the insert-throughput difference?
#   A  heap table                                          standard PostgreSQL
#   B  heapnd, reuse_free_space=on                          cost of the wrapper alone (heap placement)
#   C  heapnd, extend_pages=1, recycle off                  skip-FSM placement, one page per extension
#   D  heapnd, extend_pages=32, recycle off                 + page ranges (one extension lock per range)
#   E  heapnd defaults (extend_pages=32, recycling on)      + recycling (nothing to recycle on a fresh table)
# Each variant runs on a freshly created table in FRESH connections (settings via PGOPTIONS), REPS
# times in rotating order, and reports the median tps plus the extension-lock waits seen.
# Usage: PGHOST=.. PGPORT=.. bench/legacy/baseline.sh [clients] [rows_per_stmt] [seconds] [reps]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
C=${1:-8}; ROWS=${2:-200}; SECS=${3:-8}; REPS=${4:-3}; DB=postgres; T=$(mktemp -d)
q() { psql -X -q -At -d "$DB" "$@"; }
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
printf "INSERT INTO bl_t (a, b) SELECT g, g FROM generate_series(1, %s) g;\n" "$ROWS" > $T/i.sql
run() { # label am options
  q -c "DROP TABLE IF EXISTS bl_t" -c "CREATE TABLE bl_t (a int, b int, pad text DEFAULT 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx') USING $2" >/dev/null
  ( sleep 2; for i in 1 2 3 4 5 6 7 8 9 10; do q -c "SELECT coalesce(wait_event_type||':'||wait_event,'cpu') FROM pg_stat_activity WHERE backend_type='client backend' AND query LIKE 'INSERT INTO bl_t%'"; sleep 0.4; done > $T/w.txt ) &
  TPS=$(PGOPTIONS="$3" pgbench -n -c $C -j $([ $C -gt 8 ] && echo 8 || echo $C) -T $SECS -f $T/i.sql "$DB" 2>&1 | sed -n 's/^tps = \([0-9.]*\).*/\1/p')
  wait
  EXT=$(grep -c "extend" $T/w.txt)
  echo "$1 $TPS $EXT" >> $T/res.txt
}
: > $T/res.txt
i=0
while [ $i -lt $REPS ]; do
  # rotate the order each repetition so no variant always runs first (or right after a checkpoint)
  case $((i % 3)) in
    0) ORDER="A B C D E";; 1) ORDER="E D C B A";; 2) ORDER="C E A D B";;
  esac
  for v in $ORDER; do
    case $v in
      A) run A heap "";;
      B) run B heapnd "-c heapnd.reuse_free_space=on";;
      C) run C heapnd "-c heapnd.extend_pages=1 -c heapnd.recycle_run_pages=0";;
      D) run D heapnd "-c heapnd.extend_pages=32 -c heapnd.recycle_run_pages=0";;
      E) run E heapnd "";;
    esac
  done
  i=$((i+1))
done
echo "clients=$C rows/stmt=$ROWS seconds=$SECS reps=$REPS  (median tps over reps; samples of Lock:extend among 10 wait samples)"
for v in A B C D E; do
  grep "^$v " $T/res.txt | sort -k2 -n | awk -v v=$v '{t[NR]=$2; e+=$3} END{printf "  %s  median=%8.0f tps   min=%8.0f max=%8.0f   extend-lock samples=%d\n", v, t[int((NR+1)/2)], t[1], t[NR], e}'
done
rm -rf $T
