#!/bin/sh
# Self-checking concurrency tests that a single-session regression test cannot express.
# Needs a running server (PGHOST/PGPORT), pgbench, and the heapnd extension installable.
# Exits non-zero if any check fails.  Runs in a scratch database that it creates and drops, so it is safe
# to point at a server that has other databases.   Usage: PGHOST=.. PGPORT=.. test/stress.sh
DB=heapnd_stress_$$; FAIL=0; T=$(mktemp -d)
createdb "$DB" || { echo "cannot create scratch database $DB"; exit 2; }
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1; rm -rf "$T"' EXIT
q()  { psql -X -q -At -d "$DB" "$@" 2>&1 | grep -v '^Pager'; }
ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got '$2', want '$3')"; FAIL=1; fi; }
le() { if [ "$2" -le "$3" ] 2>/dev/null; then echo "PASS  $1 ($2 <= $3)"; else echo "FAIL  $1 (got '$2', limit '$3')"; FAIL=1; fi; }
q -c "CREATE EXTENSION heapnd" >/dev/null

echo "== 1. fold gives lock_timeout back even when it gives up on a lock"
q -c "select heapnd_counter_create('s1', window_seconds => 86400)" >/dev/null
q -c "BEGIN" -c "INSERT INTO s1_delta (k,d,g) VALUES (1,1,0)" -c "INSERT INTO s1_delta (k,d,g) VALUES (1,1,1)" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null &
sleep 1
R=$(printf "SET lock_timeout='7s';\nBEGIN;\nSELECT heapnd_counter_fold('s1','200 ms',true);\nSHOW lock_timeout;\nCOMMIT;\n" | psql -X -q -At -d "$DB" 2>&1 | grep -v -E '^Pager|NOTICE' | tr '\n' ' ')
ok "gave up (-1) and lock_timeout restored" "$R" "-1 7s "
wait

echo "== 1b. a submillisecond lock_wait still times out (it used to become 0 ms = no timeout at all)"
q -c "BEGIN" -c "INSERT INTO s1_delta (k,d,g) VALUES (1,1,0)" -c "INSERT INTO s1_delta (k,d,g) VALUES (1,1,1)" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null &
sleep 1; S=$(ms)
R=$(q -c "select heapnd_counter_fold('s1', interval '100 microseconds', true)" | grep -v NOTICE | tr -d ' \n'); E=$(ms)
ok "gave up (-1)" "$R" "-1"
le "and did not wait for the holder (ms)" "$((E - S))" 1500
wait

echo "== 2. exact sum: writers + batch writers + 2 unforced + 1 forced fold + a reader, 1 s window"
q -c "select heapnd_counter_create('s2', window_seconds => 1)" >/dev/null
printf '\\set k random(1,10)\nINSERT INTO s2_delta (k, d) VALUES (:k, 1);\n' > $T/a.sql
printf '\\set k random(1,10)\nSELECT heapnd_counter_add_many(%s, ARRAY[:k,:k,:k]::bigint[]);\n' "'s2'" > $T/b.sql
: > $T/err.txt
for f in 1 2; do ( for i in $(seq 1 40); do q -c "select heapnd_counter_fold('s2')" >>$T/err.txt; sleep 0.15; done ) & done
( for i in $(seq 1 5); do q -c "select heapnd_counter_fold('s2', force => true)" >>$T/err.txt; sleep 1.2; done ) &
( for i in $(seq 1 30); do q -c "select sum(v) from s2" >>$T/read.txt; sleep 0.2; done ) &
A=$(pgbench -n -c 4 -j 2 -T 6 -f $T/a.sql "$DB" 2>&1 | sed -n 's/.*actually processed: //p')
B=$(pgbench -n -c 2 -j 2 -T 6 -f $T/b.sql "$DB" 2>&1 | sed -n 's/.*actually processed: //p')
wait
q -c "select heapnd_counter_fold('s2', force => true)" >/dev/null
ok "view sum equals increments issued" "$(q -c 'select sum(v) from s2')" "$((A + 3*B))"
ok "no fold or read errors" "$(grep -c ERROR $T/err.txt $T/read.txt | tr '\n' ' ')" "$T/err.txt:0 $T/read.txt:0 "
ok "readers never saw the total decrease" "$(grep -E '^[0-9]+$' $T/read.txt | awk 'NR>1 && $1<p {b++} {p=$1} END{print b+0}')" "0"

echo "== 3. fold does not stall behind a long reader (DELETE reclaim takes no strong lock)"
q -c "select heapnd_counter_create('s3', window_seconds => 86400)" -c "select heapnd_counter_add_many('s3', array_agg((g%10)+1)::bigint[]) from generate_series(1,100000) g" >/dev/null
q -c "BEGIN" -c "SELECT count(*) FROM s3" -c "SELECT pg_sleep(4)" -c "COMMIT" >/dev/null &
sleep 1; S=$(ms)
R=$(q -c "select heapnd_counter_fold('s3', force => true)"); E=$(ms)
le "fold finished while a reader held the view (ms)" "$((E - S))" 1500
ok "fold folded all keys" "$R" "10"
ok "total exact afterwards" "$(q -c 'select sum(v) from s3')" "100000"
wait

echo "== 4. stale cursors: inserts racing DELETE+VACUUM (tail truncation), TRUNCATE, VACUUM FULL"
q -c "DROP TABLE IF EXISTS st" -c "CREATE TABLE st (id bigserial primary key, k int, pad text) USING heapnd" >/dev/null
printf "INSERT INTO st (k, pad) SELECT 1, repeat('x',100) FROM generate_series(1,20);\n" > $T/st.sql
: > $T/m.txt
( for i in $(seq 1 20); do q -c "DELETE FROM st WHERE id % 3 = 0" -c "VACUUM st" >>$T/m.txt; sleep 0.2; done ) &
( for i in $(seq 1 5); do sleep 1.1; q -c "TRUNCATE st" >>$T/m.txt; done ) &
( for i in $(seq 1 2); do sleep 2.3; q -c "VACUUM FULL st" >>$T/m.txt; done ) &
F=$(pgbench -n -c 8 -j 4 -T 7 -f $T/st.sql "$DB" 2>&1 | sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p')
wait
ok "no failed transactions" "$F" "0"
ok "no maintenance errors" "$(grep -c ERROR $T/m.txt)" "0"
ok "sequential count equals index count" "$(q -c 'select count(*) from st')" "$(q -c 'set enable_seqscan=off; set enable_bitmapscan=off; select count(*) from st where id > 0' | grep -v '^SET')"

echo "== 5. a REPEATABLE READ snapshot older than a fold still sees the pre-fold total (MVCC-safe reclaim)"
q -c "select heapnd_counter_create('s5', window_seconds => 86400)" -c "insert into s5_base (k,v) values (1,100)" -c "insert into s5_delta (k,d) values (1,50)" >/dev/null
( printf "BEGIN ISOLATION LEVEL REPEATABLE READ;\nSELECT pg_current_snapshot() IS NOT NULL;\nSELECT pg_sleep(2.5);\nSELECT v FROM s5 WHERE k = 1;\nCOMMIT;\n" | psql -X -q -At -d "$DB" 2>&1 | grep -E '^[0-9]+$' > $T/rr.txt ) &
sleep 0.8; q -c "select heapnd_counter_fold('s5', force => true)" >/dev/null; wait
ok "old snapshot reads 150, not 100" "$(cat $T/rr.txt)" "150"
ok "fresh reader reads 150" "$(q -c 'select v from s5 where k = 1')" "150"

echo "== 6. insert, ROLLBACK TO SAVEPOINT, VACUUM truncates the tail, insert again in the same transaction"
q -c "DROP TABLE IF EXISTS sp6" -c "CREATE TABLE sp6 (a int, pad text) USING heapnd" >/dev/null
( printf "BEGIN;\nSAVEPOINT s;\nINSERT INTO sp6 SELECT g,'x' FROM generate_series(1,10) g;\nROLLBACK TO s;\nSELECT pg_sleep(2.5);\nINSERT INTO sp6 SELECT g,'y' FROM generate_series(1,10) g;\nSELECT count(*) FROM sp6;\nCOMMIT;\n" | psql -X -q -At -d "$DB" 2>&1 | grep -E 'ERROR|^[0-9]+$' > $T/sp.txt ) &
sleep 1; q -c "VACUUM sp6" >/dev/null; wait
ok "second insert succeeds (no stale block count)" "$(cat $T/sp.txt)" "10"
q -c "DROP TABLE sp6" >/dev/null

echo "== cleanup"
[ $FAIL = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
