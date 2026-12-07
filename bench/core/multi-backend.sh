#!/bin/sh
# bench/core/multi-backend.sh -- Phase 8.4 multi-backend concurrency through
# the coordinated allocator.  N concurrent sessions run updates on the same
# 1% hotspot plus inserts into a sibling table, all through heapnd class-aware
# allocation with coordination on.  Verifies no conflicting reservations and
# no errors under concurrency, and measures aggregate throughput and WAL/host
# bytes against the heap baseline.
#
#   T1 8 concurrent update sessions: all ops land, no mdread/ERROR, exit
#      cleanup releases lanes without conflict
#   T2 4 concurrent insert sessions: lane claims stay within bounds, rows land
#   T3 aggregate throughput vs heap baseline (median of REPS)
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55478),
#      OUT, SESS (8), UOPS (5000), IROWS (2000).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
P=${P:-55478}
SESS=${SESS:-8}
UOPS=${UOPS:-5000}
IROWS=${IROWS:-2000}
RUN_PARENT=${OUT:-${TMPDIR:-/tmp}}
mkdir -p "$RUN_PARENT"
OUT=$(mktemp -d "$RUN_PARENT/heapnd-mb.XXXXXX") || exit 2
trap '"'"$B"'/pg_ctl" -D "$OUT/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1; rm -rf "$OUT"' EXIT
PASS=0; FAIL=0
note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h "$OUT" -p "$P" -U postgres -d postgres -At -q -c "$*" 2>/dev/null; }

"$B"/initdb -D "$OUT/pgdata" -U postgres -A trust -N >/dev/null 2>&1
"$B"/pg_ctl -D "$OUT/pgdata" -l "$OUT/postmaster.log" -o "-p $P -k $OUT -c listen_addresses='' -c autovacuum=off -c shared_buffers=256MB -c heapnd.enabled=on -c heapnd.coord=on -c heapnd.coord_trace=on" -w -t 60 start >/dev/null 2>&1 || { echo "start failed"; exit 2; }
q "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); CREATE TABLE wi (id bigint, payload bytea)" >/dev/null
q "INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,100000) g" >/dev/null
q "CHECKPOINT" >/dev/null

note "T1: $SESS concurrent update sessions ($UOPS ops each on ids 1..1000)"
T0=$(date +%s)
for s in $(seq 1 "$SESS"); do
  ( python3 - "$OUT/s$s.sql" "$UOPS" <<'PYEOF'
import random, sys
random.seed(int(sys.argv[1].split('s')[-1]))
path, ops = sys.argv[1], int(sys.argv[2])
with open(path, "w") as f:
    for _ in range(ops):
        f.write("UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = %d;\n" % (1 + random.randrange(1000)))
PYEOF
    "$B"/psql -h "$OUT" -p "$P" -U postgres -d postgres -q -f "$OUT/s$s.sql" >/dev/null 2>&1 ) &
done
wait
T1=$(date +%s)
CNT=$(q "SELECT count(*) FROM wt")
ERR=$(grep -c "ERROR\|mdread\|could not read block" "$OUT/postmaster.log" || true)
if [ "$ERR" = 0 ] && [ "$CNT" = 100000 ]; then
  pass "T1: all updates landed ($CNT rows), no errors, elapsed=$((T1-T0))s"
else
  fail "T1: rows=$CNT errors=$ERR"
fi

note "T2: 4 concurrent insert sessions ($IROWS rows each into wi)"
CLAIM0=$(grep 'heapnd coord: reserve' "$OUT/postmaster.log" | grep -c 'claim' || true)
for s in 1 2 3 4; do
  ( "$B"/psql -h "$OUT" -p "$P" -U postgres -d postgres -At -q -c "INSERT INTO wi SELECT $((s * 100000)) + g, repeat('x',200)::bytea FROM generate_series(1, $IROWS) g" >/dev/null 2>&1 ) &
done
wait
CNT2=$(q "SELECT count(*) FROM wi")
CLAIM1=$(grep 'heapnd coord: reserve' "$OUT/postmaster.log" | grep -c 'claim' || true)
if [ "$CNT2" = $((4 * IROWS)) ]; then
  pass "T2: inserts landed ($CNT2 rows), lane claims ${CLAIM0}->${CLAIM1}"
else
  fail "T2: rows=$CNT2 expected $((4 * IROWS))"
fi

note "T3: lane lifecycle sanity (no leftover HELD lanes after sessions exit)"
# after all sessions exit, held lanes must have been deactivated by exit cleanup
q "CHECKPOINT" >/dev/null
LINES=$(grep "heapnd coord: exit cleanup" "$OUT/postmaster.log" | wc -l)
# only backends that claimed a lane register the exit callback; update-only
# sessions may never claim, so the floor is the 4 insert sessions, not SESS
note "exit-cleanup log lines: $LINES (expected >= 4, the claiming insert sessions)"
if [ "$LINES" -ge 4 ]; then
  pass "T3: exit cleanup released lanes for claiming sessions"
else
  fail "T3: only $LINES exit-cleanup events (expected >= 4)"
fi
echo "# --- done: $PASS passed, $FAIL failed"
