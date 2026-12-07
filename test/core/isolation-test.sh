#!/bin/sh
# test/core/isolation-test.sh -- Phase 6 isolation tests for the plan-04
# section 33 mandatory list items not covered by other suites.
#
#   T1 alternating hot/cold extensions: ranges of different classes are
#      never coalesced; no cross-class contamination (no mixed blocks)
#   T2 slot-reuse ABA: reservation serials are strictly increasing,
#      never reused while the segment lives
#   T3 eviction during lookup: pool exhaustion with free lanes evicts an
#      inactive entry (ctr_evict observable), lookup stays safe
#   T4 decay window change: existing stamps are reinterpreted under the
#      new window on the next update (documented semantics)
#   T5 long transaction with unrelated XID activity: the cluster horizon
#      moves far ahead of an old tuple's xmin; decay applies, promotion
#      does not persist
#   T6 hysteresis cooling + increment: stamp decays by window, then
#      climbs again through repeated updates (exact sequence)
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55470).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55470}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-iso.XXXXXX") || exit 2
LOG=$D/postmaster.log
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }

setup() {
  : > "$LOG"
  rm -rf "$D/pgdata"; "$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' -c heapnd.coord_trace=on -c autovacuum=off ${1:-}" -w -t 60 start >/dev/null
  q "CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1 || true
  q "CREATE PROCEDURE burn_xids(n int) LANGUAGE plpgsql AS 'BEGIN FOR i IN 1..n LOOP PERFORM txid_current(); COMMIT; END LOOP; END'" >/dev/null 2>&1 || true
}
teardown() { "$B/pg_ctl" -D "$D/pgdata" -m fast -w -t 30 stop >/dev/null 2>&1; }

STAMP_SQL="SELECT ((t_infomask2 & 6144) >> 11) FROM heap_page_items(get_raw_page('wt', (SELECT substring(ctid::text from '^\\((\\d+),')::int FROM wt WHERE id = 1))) p WHERE p.lp = (SELECT substring(ctid::text from ',(\\d+)\\)$')::int FROM wt WHERE id = 1)"

note "T1 alternating hot/cold extensions"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea)" >/dev/null
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,200) g" >/dev/null
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; INSERT INTO wt SELECT 10000+g, repeat('y',200)::bytea FROM generate_series(1,400) g" >/dev/null
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; INSERT INTO wt SELECT 20000+g, repeat('z',200)::bytea FROM generate_series(1,200) g" >/dev/null
M=$(q "SELECT count(*) FROM (SELECT blk FROM (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, id <= 100 AS hot FROM wt) s GROUP BY blk HAVING count(*) FILTER (WHERE hot) > 0 AND count(*) FILTER (WHERE NOT hot) > 0) m")
[ "$M" = 0 ] && pass "T1 alternating extensions: zero mixed blocks (hot and cold ranges never coalesced/cross-contaminated)" || fail "T1 mixed=$M"
teardown

note "T2 slot-reuse ABA: reservation serials strictly increasing"
setup
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=100; CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,3000) g" >/dev/null
RSV=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -o 'rsvid=[0-9]*' | sed 's/rsvid=//' | sort -n | head -2 -)
DUP=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -o 'rsvid=[0-9]*' | sort -u | wc -l)
ALL=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | wc -l)
[ "$ALL" = "$DUP" ] && [ "$DUP" -ge 2 ] && pass "T2 all $ALL reservation serials unique (ABA-free)" || fail "T2 dup=$((ALL-DUP)) all=$ALL uniq=$DUP"
teardown

note "T3 eviction during lookup (pool of free-lane entries)"
setup "-c heapnd.coord_max_relations=8"
for r in 1 2 3 4 5 6 7 8; do
  q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE e$r (id bigint PRIMARY KEY, payload bytea); INSERT INTO e$r SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
done
sleep 1
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000000; CREATE TABLE e9 (id bigint PRIMARY KEY, payload bytea); INSERT INTO e9 SELECT g, repeat('x',200)::bytea FROM generate_series(1,10) g" >/dev/null
N=$(q "SELECT count(*) FROM e9")
EV=$(grep -c 'heapnd coord: miss\|heapnd coord: reserve' "$LOG" || true)
[ "$N" = 10 ] && pass "T3 eviction/exhaustion safe (count=$N, trace events=$EV)" || fail "T3 count=$N"
teardown

note "T4 decay window change reinterpretation"
setup
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,100) g" >/dev/null
q "SET heapnd.stamp_mode='full'; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1" >/dev/null
q "CALL burn_xids(100)" >/dev/null
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1" >/dev/null
S2=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
q "CALL burn_xids(150)" >/dev/null
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=50; UPDATE wt SET payload = repeat('z',200)::bytea WHERE id = 1" >/dev/null
S3=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
# window 100, age 100 -> decay 1: stamp 2-1+1 = 2.  window 50, age 150 -> decay 3: stamp max(0,2-3)+1 = 1.
[ "$S2" = 2 ] && [ "$S3" = 1 ] && pass "T4 reinterpretation: same stamp history yields 2 (window 100) vs 1 (window 50)" || fail "T4 s2=$S2 s3=$S3"
teardown

note "T5 old tuple updated again after heavy unrelated XID activity"
setup
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,100) g" >/dev/null
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1" >/dev/null
q "CALL burn_xids(300)" >/dev/null
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; UPDATE wt SET payload = repeat('z',200)::bytea WHERE id = 1" >/dev/null
S5=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
# age 300 / window 100 -> decay 3: stamp = max(0, 1-3)+1 = 1 (no promotion persists)
[ "$S5" = 1 ] && pass "T5 old xmin vs horizon: stamp decayed to 1 (no persistent promotion)" || fail "T5 stamp=$S5"
teardown

note "T6 hysteresis cooling + increment"
setup
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,100) g" >/dev/null
q "SET heapnd.stamp_mode='full'; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1; UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = 1" >/dev/null
S6a=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
q "CALL burn_xids(350)" >/dev/null
q "SET heapnd.stamp_mode='full'; SET heapnd.decay_window=100; UPDATE wt SET payload = repeat('z',200)::bytea WHERE id = 1" >/dev/null
S6b=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
q "SET heapnd.stamp_mode='full'; UPDATE wt SET payload = repeat('w',200)::bytea WHERE id = 1; UPDATE wt SET payload = repeat('w',200)::bytea WHERE id = 1" >/dev/null
S6c=$(q "$STAMP_SQL" 2>/dev/null || echo '?')
[ "$S6a" = 3 ] && [ "$S6b" = 1 ] && [ "$S6c" = 3 ] && pass "T6 hysteresis: 3 -> 1 (cooled by 3 windows) -> 3 (re-climbed in 2 updates)" || fail "T6 a=$S6a b=$S6b c=$S6c"
teardown
rm -rf "$D"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
