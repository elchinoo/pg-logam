#!/bin/sh
# test/core/dir-test.sh -- Phase 5 directory/reuse suite (heapnd_coord
# INACTIVE candidates + coalescing, plan-04 sections 6.3-6.5).
#
# Self-managed cluster on the research build; asserts:
#   T1 rediscovery: an abandoned batch (owner exited) is activated as a
#      candidate by a later backend
#   T2 coalescing: two adjacent INACTIVE ranges of a class merge into one
#      logical range
#   T3 TRUNCATE + reextend: old-generation candidates unreachable, no
#      past-EOF reads
#   T4 kill switch: coord=off -> no candidate activation, steering intact
#   T5 class purity: candidates of one class are never activated for the
#      other class (no mixed blocks)
#   T6 pool full of candidates -> rel_miss with bounded fallback
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55442).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55442}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-dir.XXXXXX") || exit 2
LOG=$D/postmaster.log
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }
act() { grep 'heapnd coord: candidate' "$LOG" 2>/dev/null | grep -c 'activate' || true; }

setup() {
  : > "$LOG"
  rm -rf "$D/pgdata"; "$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' -c heapnd.coord_trace=on ${1:-}" -w -t 60 start >/dev/null
  q "SELECT 1" >/dev/null || { echo "cluster failed to start"; exit 2; }
}
teardown() { "$B/pg_ctl" -D "$D/pgdata" -m fast -w -t 30 stop >/dev/null 2>&1; }

note "T1 rediscovery: abandoned batch activated by later backend"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; CREATE TABLE t1 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t1 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; INSERT INTO t1 SELECT 1000+g, repeat('x',200)::bytea FROM generate_series(1,100) g" >/dev/null
A=$(act)
N=$(q "SELECT count(*) FROM t1")
D1=$(q "SELECT max(substring(ctid::text from '^\((\d+),')::int) FROM t1")
[ "$A" -ge 1 ] && [ "$N" = 150 ] && [ "$D1" -lt 32 ] && pass "T1 abandoned candidate activated (activate=$A), rows=$N packed in-range (maxblk=$D1)" || fail "T1 activate=$A rows=$N maxblk=$D1"
teardown

note "T2 coalescing: adjacent abandoned ranges merge"
setup
q "CREATE TABLE t2 (id bigint PRIMARY KEY, payload bytea)" >/dev/null
( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; INSERT INTO t2 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null; q "SELECT pg_sleep(0.5)" >/dev/null ) &
( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; INSERT INTO t2 SELECT 1000+g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null; q "SELECT pg_sleep(0.5)" >/dev/null ) &
wait
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; INSERT INTO t2 SELECT 2000+g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
SPAN=$(grep 'heapnd coord: candidate' "$LOG" | grep activate | grep -o 'range \[[0-9]*,[0-9]*)' | head -1)
NP=$(echo "$SPAN" | sed 's/range \[[0-9]*,\([0-9]*\))/\1/')
[ "$NP" -ge 64 ] && pass "T2 adjacent ranges coalesced to one logical range ($SPAN)" || fail "T2 span=$SPAN"
teardown

note "T3 TRUNCATE + reextend: old candidates unreachable, no past-EOF reads"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; CREATE TABLE t3 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t3 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000; TRUNCATE t3; INSERT INTO t3 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null
N=$(q "SELECT count(*) FROM t3")
B0=$(q "SELECT min(substring(ctid::text from '^\((\d+),')::int) FROM t3")
LOST=$(grep -c 'LOST' "$LOG" || true)
[ "$N" = 50 ] && [ "$B0" = 0 ] && [ "$LOST" = 0 ] && pass "T3 fresh generation after TRUNCATE (rows=$N, firstblk=$B0), no lost candidates" || fail "T3 rows=$N firstblk=$B0 lost=$LOST"
teardown

note "T4 kill switch: coord=off -> no activation, steering intact"
setup "-c heapnd.coord=off"
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; CREATE TABLE t4 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t4 SELECT g, repeat('x',200)::bytea FROM generate_series(1,2000) g" >/dev/null
A=$(act)
H=$(q "SELECT count(DISTINCT substring(ctid::text from '^\((\d+),')::int) FROM t4 WHERE id <= 100")
[ "$A" = 0 ] && [ "$H" -le 8 ] && pass "T4 no candidate activation (activate=$A), steering intact (hot blocks=$H)" || fail "T4 activate=$A hotblocks=$H"
teardown

note "T5 class purity: candidates never cross classes"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; CREATE TABLE t5 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t5 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; INSERT INTO t5 SELECT 1000+g, repeat('x',200)::bytea FROM generate_series(1,500) g" >/dev/null
M=$(q "SELECT count(*) FROM (SELECT blk FROM (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, id <= 100 AS hot FROM t5) s GROUP BY blk HAVING count(*) FILTER (WHERE hot) > 0 AND count(*) FILTER (WHERE NOT hot) > 0) m")
[ "$M" = 0 ] && pass "T5 zero mixed blocks (hot candidates never used by cold rows)" || fail "T5 mixed=$M"
teardown

note "T6 pool full of candidates -> rel_miss fallback"
setup "-c heapnd.coord_max_relations=8"
for r in 1 2 3 4 5 6 7 8; do
  q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE c$r (id bigint PRIMARY KEY, payload bytea); INSERT INTO c$r SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
done
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE c9 (id bigint PRIMARY KEY, payload bytea); INSERT INTO c9 SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE c10 (id bigint PRIMARY KEY, payload bytea); INSERT INTO c10 SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
E=$(grep -c 'heapnd coord: miss.*no relation entry' "$LOG" || true)
N=$(q "SELECT (SELECT count(*) FROM c9) + (SELECT count(*) FROM c10)")
[ "$E" -ge 1 ] && [ "$N" = 20 ] && pass "T6 rel_miss with candidate history ($E), fallback works (count=$N)" || fail "T6 rel_miss=$E count=$N"
teardown
rm -rf "$D"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
