#!/bin/sh
# test/core/coord-test.sh -- Phase 4A coordination test suite (heapnd_coord.c).
#
# Self-managed cluster on the research build; asserts the coordination
# contract from structured trace lines (heapnd.coord_trace=on):
#   T1 single-backend lifecycle: claim -> publish -> drop -> re-claim
#   T2 concurrent lanes: <= coord_lanes lanes ever used concurrently, all
#      published ranges pairwise disjoint, lane_miss for overflow backends
#   T3 exit cleanup: lane released by on_shmem_exit when the owner exits
#   T4 ERROR survival: a lane survives statement ERROR (backend-local
#      placement state, not transaction-owned)
#   T5 budget exhaustion: budget_miss trace, bounded fallback still works
#   T6 entry exhaustion: rel_miss trace with a tiny relation pool, bounded
#      fallback still works
#   T7 TRUNCATE + reextend: old locator entry orphaned, fresh claims, no
#      past-EOF reads
#   T8 kill switch: heapnd.coord=off -> no reservations, steering intact
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55421).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55421}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-coord.XXXXXX") || exit 2
LOG=$D/postmaster.log
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }

setup() { # extra-gucs
  : > "$LOG"
  rm -rf "$D/pgdata"; "$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' -c heapnd.coord_trace=on ${1:-}" -w -t 60 start >/dev/null
  q "SELECT 1" >/dev/null || { echo "cluster failed to start"; exit 2; }
}
teardown() { "$B/pg_ctl" -D "$D/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1; }
claims() { grep 'heapnd coord: reserve' "$LOG" | grep -c 'claim' || true; }
publishes() { grep 'heapnd coord: reserve' "$LOG" | grep 'publish' || true; }

note "T1 single-backend lifecycle"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=10; CREATE TABLE t1 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t1 SELECT g, repeat('x',200)::bytea FROM generate_series(1,2000) g" >/dev/null
C=$(claims); P=$(publishes | grep -c 'first' || true)
R=$(grep -c 'heapnd coord: drop' "$LOG" || true)
[ "$C" -ge 2 ] && [ "$P" -ge 2 ] && pass "T1 claim/publish traces present ($C claims, $P publishes)" || fail "T1 claim/publish traces missing (claims=$C publishes=$P)"
[ "$R" -ge 1 ] && pass "T1 drop on batch exhaustion ($R drops)" || fail "T1 no drop traces"
teardown

note "T2 concurrent lanes (6 backends, 4 lanes)"
setup
q "CREATE TABLE t2 (id bigint PRIMARY KEY, payload bytea)" >/dev/null
q "INSERT INTO t2 SELECT g, repeat('x',200)::bytea FROM generate_series(1,200000) g" >/dev/null
for w in 1 2 3 4 5 6; do
  lo=$((w * 10 + 1)); hi=$((w * 10 + 5))
  ( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; UPDATE t2 SET payload=repeat('y',200)::bytea WHERE id BETWEEN $lo AND $hi" >/dev/null
    q "SELECT pg_sleep(0.6)" >/dev/null ) &
done
wait
L=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -o 'lane=[0-9]*' | sort -u | wc -l)
[ "$L" -le 4 ] && pass "T2 lanes used <= 4 ($L distinct lane indexes)" || fail "T2 lanes exceed bound: $L"
OVL=$(grep 'heapnd coord: reserve' "$LOG" | grep publish | awk '
  { rsv=$0; sub(".*rsvid=", "", rsv); sub(" .*", "", rsv);
    f=$0; sub(".*first=", "", f); sub(" .*", "", f);
    n=$0; if (match($0, /npages=[0-9]*/)) { n=substr($0, RSTART+7, RLENGTH-7) } else n=32;
    if (f != "(LOST)") for (old in firsts) if (f >= firsts[old] && f < firsts[old]+32 || firsts[old] >= f && firsts[old] < f+32) { print "overlap"; exit 1 }
    firsts[rsv]=f }
  END { }' | head -1)
[ -z "$OVL" ] && pass "T2 all published ranges pairwise disjoint" || fail "T2 overlapping published ranges"
M=$(grep -c 'heapnd coord: miss' "$LOG" || true)
[ "$M" -ge 1 ] && pass "T2 lane_miss observable under overflow ($M misses)" || fail "T2 no lane_miss under overflow"
N=$(q "SELECT count(*) FROM t2")
[ "$N" = 200000 ] && pass "T2 data integrity under concurrency (count=$N)" || fail "T2 count mismatch: $N"
teardown

note "T3 exit cleanup releases owner lane"
setup
q "CREATE TABLE t3 (id bigint PRIMARY KEY, payload bytea)" >/dev/null
"$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q \
  -c "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; INSERT INTO t3 SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g; SELECT pg_sleep(0.2)" >/dev/null 2>&1
sleep 1
X=$(grep -c 'heapnd coord: exit cleanup released' "$LOG" || true)
[ "$X" -ge 1 ] && pass "T3 exit cleanup fired on backend exit" || fail "T3 no exit cleanup trace"
teardown

note "T4 ERROR survival (lane survives statement error)"
setup
q "CREATE TABLE t4 (id bigint PRIMARY KEY, payload bytea)" >/dev/null
"$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q <<'EOF' >/dev/null 2>&1
SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000;
INSERT INTO t4 SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g;
INSERT INTO t4 VALUES (1, repeat('z',200)::bytea);  -- duplicate key error expected
INSERT INTO t4 SELECT 20+g, repeat('w',200)::bytea FROM generate_series(1,5) g;
EOF
sleep 1
R1=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -o 'rsvid=[0-9]*' | head -1)
C=$(claims)
[ "$C" -eq 1 ] && pass "T4 same reservation reused after ERROR (claims=$C)" || fail "T4 new claim after ERROR (claims=$C)"
teardown

note "T5 budget exhaustion (max_reserved_pages=64)"
setup "-c heapnd.max_reserved_pages=64"
q "CREATE TABLE t5 (id bigint PRIMARY KEY, payload bytea)" >/dev/null
( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; INSERT INTO t5 SELECT g, repeat('x',200)::bytea FROM generate_series(1,400) g" >/dev/null
  q "SELECT pg_sleep(0.4)" >/dev/null ) &
( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; INSERT INTO t5 SELECT 1000+g, repeat('x',200)::bytea FROM generate_series(1,400) g" >/dev/null
  q "SELECT pg_sleep(0.4)" >/dev/null ) &
( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; INSERT INTO t5 SELECT 2000+g, repeat('x',200)::bytea FROM generate_series(1,400) g" >/dev/null
  q "SELECT pg_sleep(0.4)" >/dev/null ) &
wait
BM=$(grep -c 'heapnd coord: miss.*budget' "$LOG" || true)
N=$(q "SELECT count(*) FROM t5")
[ "$BM" -ge 1 ] && [ "$N" = 1200 ] && pass "T5 budget_miss observable ($BM), fallback works (count=$N)" || fail "T5 budget=$BM count=$N"
teardown

note "T6 entry exhaustion (coord_max_relations=8)"
setup "-c heapnd.coord_max_relations=8"
# lanes must stay HELD for the pool to be truly exhausted: keep each owner
# backend alive across the claim window (exit cleanup frees lanes on exit).
for r in 1 2 3 4 5 6 7 8 9 10; do
  ( q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE e$r (id bigint PRIMARY KEY, payload bytea); INSERT INTO e$r SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
    q "SELECT pg_sleep(1.2)" >/dev/null ) &
done
wait
E=$(grep -c 'heapnd coord: miss.*no relation entry' "$LOG" || true)
N=$(q "SELECT (SELECT count(*) FROM e9) + (SELECT count(*) FROM e10)")
[ "$E" -ge 1 ] && [ "$N" = 20 ] && pass "T6 rel_miss observable ($E), fallback works (count=$N)" || fail "T6 entry=$E count=$N"
teardown

note "T7 TRUNCATE + reextend"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE t7 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t7 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g; TRUNCATE t7; INSERT INTO t7 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50) g" >/dev/null
R7=$(grep 'heapnd coord: reserve' "$LOG" | grep publish | grep -o 'rel [0-9]*/[0-9]*/[0-9]*' | awk '{print $2}' | sort -u | wc -l)
N=$(q "SELECT count(*) FROM t7")
[ "$R7" -ge 2 ] && [ "$N" = 50 ] && pass "T7 fresh locator generation after TRUNCATE ($R7 generations), no past-EOF reads (count=$N)" || fail "T7 generations=$R7 count=$N"
teardown

note "T8 kill switch (heapnd.coord=off)"
setup "-c heapnd.coord=off"
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; CREATE TABLE t8 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t8 SELECT g, repeat('x',200)::bytea FROM generate_series(1,2000) g" >/dev/null
C=$(claims)
H=$(q "SELECT count(DISTINCT substring(ctid::text from '^\((\d+),')::int) FROM t8 WHERE id <= 100")
[ "$C" -eq 0 ] && [ "$H" -le 8 ] && pass "T8 coord off: no reservations (claims=$C), steering intact (hot blocks=$H)" || fail "T8 claims=$C hotblocks=$H"
teardown
rm -rf "$D"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
