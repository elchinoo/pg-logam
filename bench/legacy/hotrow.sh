#!/bin/sh
# Hot-row contention: the counter bump happens inside a transaction that does other work
# (simulated by pg_sleep), so an in-place UPDATE holds the row lock for the whole transaction.
# Requires the tables created by bench/legacy/counter.sh. Usage: bench/legacy/hotrow.sh [dbname] [work_ms] [clients]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
DB=${1:-postgres}; MS=${2:-2}; C=${3:-8}; T=$(mktemp -d)
printf "BEGIN;\nUPDATE cu_heap SET n = n + 1 WHERE k = 1;\nSELECT pg_sleep(%s/1000.0);\nCOMMIT;\n" $MS > $T/u.sql
printf "BEGIN;\nINSERT INTO cd_delta (k, d) VALUES (1, 1);\nSELECT pg_sleep(%s/1000.0);\nCOMMIT;\n" $MS > $T/d.sql
for f in u d; do
  printf '%-34s' "$([ $f = u ] && echo 'UPDATE one hot row' || echo 'INSERT delta for same key')"
  pgbench -n -c $C -j 4 -T 6 -f $T/$f.sql "$DB" 2>&1 | sed -n 's/^tps = \([0-9.]*\).*/tps=\1/p'
done
rm -rf $T
