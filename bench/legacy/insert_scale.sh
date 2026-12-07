#!/bin/sh
# Insert-only scaling and wait events: heap vs heapnd. Usage: bench/legacy/insert_scale.sh [clients...]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
DB=postgres; SECS=${SECS:-8}; T=$(mktemp -d)
q() { psql -X -q -At -d "$DB" "$@"; }
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
printf "INSERT INTO ins_t (a, b) SELECT g, g FROM generate_series(1, ${ROWS:-4}) g;\n" > $T/i.sql
for c in "$@"; do
  for am in heap heapnd; do
    q -c "DROP TABLE IF EXISTS ins_t" -c "CREATE TABLE ins_t (a int, b int, pad text DEFAULT 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx') USING $am" >/dev/null
    ( sleep 2; for i in $(seq 1 12); do q -c "SELECT coalesce(wait_event_type||':'||wait_event,'cpu') FROM pg_stat_activity WHERE backend_type='client backend' AND query LIKE 'INSERT INTO ins_t%'"; sleep 0.4; done > $T/w.txt ) &
    TPS=$(pgbench -n -c $c -j $([ $c -gt 8 ] && echo 8 || echo $c) -T $SECS -f $T/i.sql "$DB" 2>&1 | sed -n 's/^tps = \([0-9.]*\).*/\1/p')
    wait
    W=$(sort $T/w.txt | uniq -c | sort -rn | head -3 | awk '{printf "%s(%s) ", $2, $1}')
    printf '%-6s clients=%-3s tps=%-9s top waits: %s | pages=%s\n' $am $c "$TPS" "$W" "$(q -c "SELECT pg_relation_size('ins_t')/8192")"
  done
done
rm -rf $T
