#!/bin/sh
# COPY ingestion: heapnd's page-sized batch splitting (bulk_policy=range) vs delegating to heap
# (native = heap batching still skipping the FSM; heap = heap batching with its FSM) vs a heap table.
#   fresh    COPY into an empty table
#   recycle  COPY into a table whose oldest 60% was deleted and vacuumed (recyclable space)
# Each variant runs in a fresh connection, REPS times in rotating order.  Reports median wall time,
# WAL bytes, resulting pages and relation extension bytes.   Needs autovacuum=off.
# Usage: PGHOST=.. PGPORT=.. bench/legacy/bulk.sh [rows] [reps]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
ROWS=${1:-1500000}; REPS=${2:-3}; DB=postgres; T=$(mktemp -d)
q() { psql -X -q -At -d "$DB" "$@"; }
ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
q -c "COPY (SELECT g, repeat(md5(g::text),2) FROM generate_series(1,$ROWS) g) TO '$T/data.csv' CSV" >/dev/null
: > $T/res.txt
one() { # scenario label am policy
  S=$1; L=$2; AM=$3; POL=$4
  q -c "DROP TABLE IF EXISTS bk_t" -c "CREATE TABLE bk_t (id int, pad text) USING $AM" >/dev/null
  if [ $S = recycle ]; then
    PGOPTIONS="-c heapnd.bulk_policy=range" psql -X -q -d "$DB" -c "COPY bk_t FROM '$T/data.csv' CSV" >/dev/null
    q -c "DELETE FROM bk_t WHERE id <= $((ROWS * 6 / 10))" -c "VACUUM bk_t" >/dev/null
  fi
  P0=$(q -c "select pg_relation_size('bk_t')/8192")
  q -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
  W0=$(q -c "select pg_current_wal_insert_lsn()"); T0=$(ms)
  PGOPTIONS="-c heapnd.bulk_policy=$POL" psql -X -q -d "$DB" -c "COPY bk_t FROM '$T/data.csv' CSV" >/dev/null
  T1=$(ms); W1=$(q -c "select pg_current_wal_insert_lsn()")
  q -c "CHECKPOINT" -c "SELECT pg_stat_force_next_flush()" >/dev/null
  echo "$S $L $((T1-T0)) $(q -c "select round(pg_wal_lsn_diff('$W1','$W0')/1048576.0)") $(( $(q -c "select pg_relation_size('bk_t')/8192") - P0 )) $(q -c "SELECT round(COALESCE(sum(extend_bytes),0)/1048576.0)||' '||round(COALESCE(sum(write_bytes),0)/1048576.0) FROM pg_stat_io WHERE object='relation'")" >> $T/res.txt
}
i=0
while [ $i -lt $REPS ]; do
  case $((i % 3)) in 0) ORD="heap range native heapnd-heap";; 1) ORD="heapnd-heap native range heap";; 2) ORD="native heap heapnd-heap range";; esac
  for s in fresh recycle; do
    for v in $ORD; do
      case $v in
        heap) one $s heap-table heap range;;
        range) one $s heapnd/range heapnd range;;
        native) one $s heapnd/native heapnd native;;
        heapnd-heap) one $s heapnd/heap heapnd heap;;
      esac
    done
  done
  i=$((i+1))
done
echo "rows=$ROWS reps=$REPS  (median wall ms | WAL MB | pages added | MB extended | MB written)"
for s in fresh recycle; do
  echo " scenario=$s"
  for l in heap-table heapnd/range heapnd/native heapnd/heap; do
    grep "^$s $l " $T/res.txt | sort -k3 -n | awk -v l=$l '{t[NR]=$3; w=$4; p=$5; e=$6; x=$7} END{printf "  %-12s %7d ms  WAL %4s MB  +%6s pages  ext %4s MB  wr %4s MB\n", l, t[int((NR+1)/2)], w, p, e, x}'
  done
done
rm -rf $T
