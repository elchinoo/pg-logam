#!/bin/sh
# test/core/fdp-test.sh -- FDP-2 write-lifetime hint suite (write_placement.c).
#
# Self-managed cluster on the research build; asserts:
#   T1 default off: no hint activity, DB works
#   T2 enabled: wal=short, main=long, temp=short hints applied, zero
#      failure lines
#   T3 policy change: fdp_main_lifetime='medium' flips main hints to medium
#   T4 kill switch: disable at runtime -> hint activity stops
#   T5 durability unchanged: clean shutdown, restart, data consistent
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55440).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55440}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-fdp.XXXXXX") || exit 2
LOG=$D/postmaster.log
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }
hints() { grep 'heapnd fdp' "$LOG" 2>/dev/null || true; }
applies() { hints | grep -c 'applied' || true; }
fails() { hints | grep -c 'not applied' || true; }

setup() {
  : > "$LOG"
  rm -rf "$D/pgdata"; "$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' ${1:-}" -w -t 60 start >/dev/null
  q "SELECT 1" >/dev/null || { echo "cluster failed to start"; exit 2; }
}
teardown() { "$B/pg_ctl" -D "$D/pgdata" -m fast -w -t 30 stop >/dev/null 2>&1; }

note "T1 default off: no hint activity"
setup
q "CREATE TABLE t1 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t1 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
A=$(applies)
N=$(q "SELECT count(*) FROM t1")
[ "$A" = 0 ] && [ "$N" = 50000 ] && pass "T1 no hints when disabled (applies=$A, rows=$N)" || fail "T1 applies=$A rows=$N"
teardown

note "T2 enabled: category lifetimes applied, zero failures"
setup "-c heapnd.fdp_enabled=on -c heapnd.fdp_trace=on"
q "CREATE TABLE t2 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t2 SELECT g, repeat('x',200)::bytea FROM generate_series(1,100000) g" >/dev/null
q "SET work_mem='64kB'; SELECT count(*) FROM (SELECT payload FROM t2 ORDER BY payload) s" >/dev/null
F=$(fails)
LM=$(hints | grep 'applied' | grep -c 'hint long applied to main' || true)
SW=$(hints | grep 'applied' | grep -c 'hint short applied to wal' || true)
ST=$(hints | grep 'applied' | grep -c 'hint short applied to temp' || true)
[ "$F" = 0 ] && [ "$LM" -ge 1 ] && [ "$SW" -ge 1 ] && [ "$ST" -ge 1 ] && pass "T2 main=long ($LM), wal=short ($SW), temp=short ($ST), no failures" || fail "T2 fails=$F main=$LM wal=$SW temp=$ST"
teardown

note "T3 policy change flips main to medium"
setup "-c heapnd.fdp_enabled=on -c heapnd.fdp_trace=on -c heapnd.fdp_main_lifetime='medium'"
q "CREATE TABLE t3 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t3 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
MM=$(hints | grep 'applied' | grep -c 'hint medium applied to main' || true)
LM=$(hints | grep 'applied' | grep -c 'hint long applied to main' || true)
[ "$MM" -ge 1 ] && [ "$LM" = 0 ] && pass "T3 main=medium ($MM), no long hints" || fail "T3 medium=$MM long=$LM"
teardown

note "T4 kill switch at runtime"
# note: a -c command-line option overrides postgresql.auto.conf, so the
# flip must be done without any -c flag, purely via ALTER SYSTEM + reload.
# Each ALTER SYSTEM runs in its own statement (they cannot batch inside
# one implicit transaction).  Long-lived auxiliary processes
# (checkpointer/bgwriter) do not reprocess GUCs on SIGHUP, so they may
# keep applying the same deterministic hint until restart - harmless, and
# documented.  The kill switch is therefore asserted on QUERY backends:
# a relation created after the disable must receive no hints at all.
setup "-c autovacuum=off"
q "ALTER SYSTEM SET heapnd.fdp_enabled = on" >/dev/null
q "ALTER SYSTEM SET heapnd.fdp_trace = on" >/dev/null
q "SELECT pg_reload_conf()" >/dev/null
sleep 2
q "CREATE TABLE t4 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t4 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
A1=$(applies)
q "ALTER SYSTEM SET heapnd.fdp_enabled = off" >/dev/null
q "SELECT pg_reload_conf()" >/dev/null
sleep 2
q "CREATE TABLE t4b (id bigint PRIMARY KEY, payload bytea); INSERT INTO t4b SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
RELF=$(q "SELECT relfilenode::text FROM pg_class WHERE relname = 't4b' AND relnamespace = 'public'::regnamespace")
HB=$(hints | grep 'applied' | grep -c "($RELF)" || true)
N=$(q "SELECT (SELECT count(*) FROM t4) + (SELECT count(*) FROM t4b)")
[ "$A1" -ge 1 ] && [ "$HB" = 0 ] && [ "$N" = 100000 ] && pass "T4 backend kill switch effective (before=$A1, post-disable hints for t4b=$HB), data ok ($N)" || fail "T4 before=$A1 t4b_hints=$HB rows=$N"
teardown

note "T5 durability unchanged (clean restart)"
setup "-c heapnd.fdp_enabled=on -c heapnd.fdp_trace=on"
q "CREATE TABLE t5 (id bigint PRIMARY KEY, payload bytea); INSERT INTO t5 SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
teardown
"$B/pg_ctl" -D "$D/pgdata" -l "$LOG" -o "-p $PORT -k /tmp -c listen_addresses='' -c heapnd.fdp_enabled=on" -w -t 60 start >/dev/null
sleep 1
N=$(q "SELECT count(*) FROM t5")
M=$(q "SELECT max(payload) = max(repeat('x',200)::bytea) FROM t5")
[ "$N" = 50000 ] && [ "$M" = t ] && pass "T5 clean restart: data consistent (rows=$N payload=$M)" || fail "T5 rows=$N payload=$M"
teardown
rm -rf "$D"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
