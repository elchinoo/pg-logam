#!/bin/sh
# test/core/truncate-guard-test.sh -- Phase 8.1 truncate-aware batch
# validation.  The heapnd batch reservation may extend past EOF after plain
# VACUUM truncates the unused (FSM-recorded) tail pages of the relation.
# The per-insert guard must detect the shrink and revalidate without an
# mdread past-EOF error.  Phase 8.1 replaces the per-insert smgr stat with a
# truncate epoch bumped by smgrtruncate (shared-memory read), so this test
# also exercises the epoch path and the coord=off legacy fallback.
#
#   T1 coord on: batch forms, vacuum truncates empty tail, inserts continue
#      without mdread errors
#   T2 coord off (legacy stat fallback): same sequence, same requirement
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55474/55475),
#      OUT (scratch parent, defaults to TMPDIR or /tmp).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
P1=${P1:-55474}
P2=${P2:-55475}
RUN_PARENT=${OUT:-${TMPDIR:-/tmp}}
mkdir -p "$RUN_PARENT"
OUT=$(mktemp -d "$RUN_PARENT/heapnd-tg.XXXXXX") || exit 2
cleanup() {
  for data in "$OUT/t1/pgdata" "$OUT/t2/pgdata"; do
    if [ -f "$data/postmaster.pid" ]; then
      "$B/pg_ctl" -D "$data" -m immediate -w -t 30 stop >/dev/null 2>&1 || return 1
    fi
  done
  rm -rf "$OUT"
}
trap cleanup EXIT
PASS=0; FAIL=0
note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
SOCKDIR=/tmp
q() { local p=$1; shift; "$B/psql" -h "$SOCKDIR" -p "$p" -U postgres -d postgres -At -q -c "$*" 2>/dev/null; }
start() { # dir port gucs
  "$B/initdb" -D "$1/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$1/pgdata" -l "$1/postmaster.log" -o "-p $2 -k $SOCKDIR -c listen_addresses='' -c autovacuum=off -c shared_buffers=128MB -c heapnd.enabled=on $3" -w -t 60 start >/dev/null 2>&1 || { echo "start failed $1"; exit 2; }
}

case_test() { # port gucs label
  local p=$1; shift; local lbl=$1; shift
  start "$OUT/$lbl" "$p" "$*"
  q "$p" "CREATE TABLE wt (id bigint, payload bytea)" >/dev/null
  # fill ~1.5 batches (48 pages worth), leaving empty FSM tail blocks in the
  # second batch at relation end
  q "$p" "INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,1400) g" >/dev/null
  N1=$(q "$p" "SELECT pg_relation_size('wt') / 8192")
  q "$p" "CHECKPOINT" >/dev/null
  # plain VACUUM truncates the unused tail pages (empty, FSM-recorded)
  q "$p" "VACUUM wt" >/dev/null
  N2=$(q "$p" "SELECT pg_relation_size('wt') / 8192")
  # keep inserting: any stale batchend past the truncated EOF must be
  # revalidated; without the guard this errors in mdread
  q "$p" "INSERT INTO wt SELECT g+10000, repeat('x',200)::bytea FROM generate_series(1,1200) g" >/dev/null
  ERR=$(grep -c "could not read block\|does not exist\|mdread" "$OUT/$lbl/postmaster.log" || true)
  CNT=$(q "$p" "SELECT count(*) FROM wt")
  note "$lbl: relpages $N1 -> $N2, rows=$CNT, mdread-errors=$ERR"
  if [ "$ERR" = 0 ] && [ "$CNT" = 2600 ]; then
    pass "$lbl: truncate guard revalidated, inserts continued ($N1 -> $N2 pages, $CNT rows)"
  else
    fail "$lbl: mdread errors=$ERR rows=$CNT"
  fi
}

note "truncate-guard test"
case_test $P1 t1 "-c heapnd.coord=on"
case_test $P2 t2 "-c heapnd.coord=off"
echo "# --- done: $PASS passed, $FAIL failed"
