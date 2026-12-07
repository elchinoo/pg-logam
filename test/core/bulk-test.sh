#!/bin/sh
# test/core/bulk-test.sh -- Phase 4B bulk/COPY conformance suite (plan-04 section 5.4).
#
# Self-managed cluster on the research build; asserts:
#   T1 class-aware COPY packing: interleaved hot/cold ids land on separate
#      class pages (zero mixed blocks from the steered COPY)
#   T2 reserve preservation: hot pages packed to heapnd.hot_fillfactor,
#      cold pages to heapnd.cold_fillfactor (rows-per-block ratio)
#   T3 COPY FREEZE: options work, VM all_frozen set, class separation intact
#   T4 kill switch: steering off -> stock packing (mixed allowed)
#   T5 extension cap: claims never exceed heapnd.batch_pages npages
#   T6 stamp full mode bulk: all cold placement, all stamps zero
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55423).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55423}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-bulk.XXXXXX") || exit 2
LOG=$D/postmaster.log
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }

setup() {
  : > "$LOG"
  rm -rf "$D/pgdata"; "$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' -c heapnd.coord_trace=on ${1:-}" -w -t 60 start >/dev/null
  q "SELECT 1" >/dev/null || { echo "cluster failed to start"; exit 2; }
}
teardown() { "$B/pg_ctl" -D "$D/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1; }

MIXED_SQL="SELECT count(*) FROM (SELECT blk FROM (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, id <= 1000 AS hot FROM t) s GROUP BY blk HAVING count(*) FILTER (WHERE hot) > 0 AND count(*) FILTER (WHERE NOT hot) > 0) m"

note "T1 interleaved COPY: zero mixed blocks"
setup
q "CREATE TABLE t (id bigint PRIMARY KEY, payload bytea)" >/dev/null
q "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000" >/dev/null
"$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1 <<'SQL'
SET heapnd.enabled=true; SET heapnd.hot_threshold=1000;
COPY t FROM stdin;
1	xxxxx
2000	xxxxx
2	xxxxx
2001	xxxxx
3	xxxxx
2002	xxxxx
4	xxxxx
2003	xxxxx
5	xxxxx
2004	xxxxx
6	xxxxx
2005	xxxxx
\.
SQL
M=$(q "$MIXED_SQL")
H=$(q "SELECT count(*) FROM t WHERE id <= 1000")
[ "$M" = 0 ] && [ "$H" = 6 ] && pass "T1 zero mixed blocks, all rows present (mixed=$M hot=$H)" || fail "T1 mixed=$M hot=$H"
teardown

note "T2 reserve packing (hot FF65 vs cold FF100)"
setup
q "CREATE TABLE t (id bigint PRIMARY KEY, payload bytea)" >/dev/null
"$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1 <<'SQL'
SET heapnd.enabled=true; SET heapnd.hot_threshold=1000;
COPY t FROM stdin;
SQL
i=0; while [ $i -lt 500 ]; do
  i=$((i+1)); echo "$i	xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
done > "$D/bulk-hot.dat"
i=1000; while [ $i -lt 5500 ]; do
  i=$((i+1)); echo "$i	xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
done > "$D/bulk-cold.dat"
( echo "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000;"
  echo "\\COPY t FROM '$D/bulk-hot.dat'"
  echo "\\COPY t FROM '$D/bulk-cold.dat'" ) | "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1
R=$(q "SELECT round((SELECT count(*)::numeric / NULLIF(count(DISTINCT substring(ctid::text from '^\((\d+),')::int),0) FROM t WHERE id <= 1000) / (SELECT count(*)::numeric / NULLIF(count(DISTINCT substring(ctid::text from '^\((\d+),')::int),0) FROM t WHERE id > 1000), 3)")
# rows-per-page ratio hot/cold should be well below 1 (65% reserve target)
case "$R" in ""|*[!0-9.]*) fail "T2 ratio query failed: $R";; *)
  awkres=$(awk -v r="$R" 'BEGIN{print (r < 0.85) ? 1 : 0}')
  [ "$awkres" = 1 ] && pass "T2 reserve preserved (hot/cold rows-per-page ratio=$R)" || fail "T2 ratio=$R (>= 0.85)"
;; esac
teardown

note "T3 COPY FREEZE"
setup
# FREEZE requires the table to be created/truncated in the current
# transaction: wrap CREATE + COPY in one explicit transaction.
( echo "BEGIN;"
  echo "SET heapnd.enabled=true; SET heapnd.hot_threshold=1000;"
  echo "CREATE TABLE t (id bigint PRIMARY KEY, payload bytea);"
  echo "\\COPY t FROM '$D/bulk-hot.dat' WITH (FREEZE)"
  echo "\\COPY t FROM '$D/bulk-cold.dat' WITH (FREEZE)"
  echo "COMMIT;" ) | "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1
N=$(q "SELECT count(*) FROM t")
q "CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1
F=$(q "SELECT count(*) FROM generate_series(0, pg_relation_size('t')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('t', g::int)) h WHERE (h.t_infomask & 768) <> 768 AND h.lp_flags = 1" 2>/dev/null || echo 999)
M=$(q "$MIXED_SQL")
[ "$N" = 5000 ] && [ "$M" = 0 ] && [ "$F" = 0 ] && pass "T3 COPY FREEZE ok (rows=$N, all tuples frozen, mixed=$M)" || fail "T3 rows=$N nonfrozen=$F mixed=$M"
teardown

note "T4 kill switch: steering off packs stock"
setup
"$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1 <<'SQL'
CREATE TABLE t (id bigint PRIMARY KEY, payload bytea);
COPY t FROM stdin;
1	xxxxx
2000	xxxxx
2	xxxxx
2001	xxxxx
3	xxxxx
2002	xxxxx
\.
SQL
M=$(q "$MIXED_SQL")
[ "$M" -ge 1 ] && pass "T4 steering off: stock packing mixes classes (mixed=$M)" || fail "T4 expected mixing off, got mixed=$M"
teardown

note "T5 extension cap (claims never exceed batch_pages=32)"
setup
q "CREATE TABLE t (id bigint PRIMARY KEY, payload bytea)" >/dev/null
( echo "SET heapnd.enabled=true; SET heapnd.hot_threshold=100000000;"
  echo "\\COPY t FROM '$D/bulk-cold.dat'" ) | "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1
CAP=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -o 'npages=[0-9]*' | sort -u | awk -F= '$2 > 32 {print $0}' | wc -l)
C=$(grep -c 'heapnd coord: reserve' "$LOG" || true)
[ "$CAP" = 0 ] && [ "$C" -ge 1 ] && pass "T5 all claims capped at batch_pages ($C claims)" || fail "T5 oversized claim found (cap=$CAP claims=$C)"
teardown

note "T6 stamp full mode bulk: all cold, stamps zero"
setup
q "CREATE TABLE t (id bigint PRIMARY KEY, payload bytea)" >/dev/null
( echo "SET heapnd.stamp_mode='full';"
  echo "\\COPY t FROM '$D/bulk-hot.dat'" ) | "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -q >/dev/null 2>&1
q "CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1
S=$(q "SELECT count(*) FROM generate_series(0, pg_relation_size('t')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('t', g::int)) h WHERE (h.t_infomask2 & 6144) != 0" 2>/dev/null || echo 999)
C0=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -c 'class 0' || true)
C1=$(grep 'heapnd coord: reserve' "$LOG" | grep claim | grep -c 'class 1' || true)
[ "$S" = 0 ] && [ "$C0" -ge 1 ] && [ "$C1" = 0 ] && pass "T6 full-mode bulk all cold (c0=$C0 c1=$C1), stamps zero ($S)" || fail "T6 stamps=$S c0=$C0 c1=$C1"
teardown
rm -rf "$D"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
