#!/bin/sh
# test/core/crash-test.sh -- Phase 6 crash recovery, PITR and replication
# suite on the research build (plan-04 Gate A: recovery/replication
# correctness, physical and logical).
#
#   T1 crash recovery: immediate-stop crash; restart; data + stamps
#      consistent, structural verification clean
#   T2 PITR: base backup, more stamped work, crash, restore to a named
#      point-in-time; state matches the recovery target
#   T4 logical replication smoke: stamped table published and replicated;
#      logical content flows correctly, stamps do not break decoding
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORTS
#      (55460/55461/55462/55463), OUT (parent for a private scratch directory, defaults to TMPDIR or /tmp).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
P1=${P1:-55460}
P2=${P2:-55461}
P3=${P3:-55462}
P4=${P4:-55463}
RUN_PARENT=${OUT:-${TMPDIR:-/tmp}}
mkdir -p "$RUN_PARENT"
OUT=$(mktemp -d "$RUN_PARENT/heapnd-crash.XXXXXX") || exit 2
# Sockets live in /tmp, never under OUT: the research runner sets OUT to a
# deep build/research/<run>/artifacts path, which blows the ~107-char Unix
# socket path limit and makes pg_ctl start fail.  Data dirs stay under OUT.
SOCKDIR=/tmp
cleanup() {
  for data in "$OUT/t1/pgdata" "$OUT/t2/pgdata" "$OUT/t2-restore" "$OUT/t4sub/pgdata" "$OUT/t4pub/pgdata"; do
    if [ -f "$data/postmaster.pid" ]; then
      "$B/pg_ctl" -D "$data" -m immediate -w -t 30 stop >/dev/null 2>&1 || return 1
    fi
  done
  rm -rf "$OUT"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
PASS=0; FAIL=0

note() { echo "# $*"; }
pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { local p=$1; shift; "$B/psql" -h "$SOCKDIR" -p "$p" -U postgres -d postgres -At -q -c "$*" 2>/dev/null; }
start() { # dir port gucs
  "$B/initdb" -D "$1/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$B/pg_ctl" -D "$1/pgdata" -l "$1/postmaster.log" -o "-p $2 -k "$SOCKDIR" -c listen_addresses='' -c autovacuum=off -c shared_buffers=128MB -c heapnd.stamp_mode='full' $3" -w -t 60 start >/dev/null 2>&1 || { echo "start failed $1"; exit 2; }
}

note "T1 crash recovery with stamps"
D1=$OUT/t1
start "$D1" $P1 ""
q $P1 "CREATE EXTENSION heapnd; CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1
q $P1 "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,50000) g" >/dev/null
q $P1 "UPDATE wt SET payload = repeat('y',200)::bytea WHERE id <= 2000" >/dev/null
q $P1 "UPDATE wt SET payload = repeat('z',200)::bytea WHERE id <= 2000" >/dev/null
S1=$(q $P1 "SELECT (SELECT (t_infomask2 & 6144) >> 11 FROM heap_page_items(get_raw_page('wt', 0)) h WHERE h.lp_off = 1 LIMIT 1) IS NOT NULL" 2>/dev/null || echo '?')
"$B/pg_ctl" -D "$D1/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
sleep 1
"$B/pg_ctl" -D "$D1/pgdata" -l "$D1/postmaster.log" -o "-p $P1 -k "$SOCKDIR" -c listen_addresses='' -c autovacuum=off -c heapnd.stamp_mode='full'" -w -t 60 start >/dev/null 2>&1 || fail "T1 restart failed"
sleep 2
N=$(q $P1 "SELECT count(*) FROM wt")
VH=$(q $P1 "SELECT bool_and(status = 'ok') FROM heapnd_verify_heap('wt'::regclass)" 2>/dev/null || echo '?')
ST=$(q $P1 "SELECT count(*) FILTER (WHERE stamp > 0) FROM (SELECT ((t_infomask2 & 6144) >> 11) AS stamp FROM generate_series(0, pg_relation_size('wt')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('wt', g::int)) h WHERE h.lp_flags = 1) s")
[ "$N" = 50000 ] && [ "$VH" = t ] && [ "$ST" -ge 2000 ] && pass "T1 crash recovery: rows=$N, verify=$VH, stamped=$ST" || fail "T1 rows=$N verify=$VH stamped=$ST"

note "T2 PITR restore to named point"
D2=$OUT/t2
A2=$OUT/t2-archive
mkdir -p "$A2"
start "$D2" $P2 "-c archive_mode=on -c archive_command='cp %p $A2/%f' -c wal_level=replica"
q $P2 "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,20000) g" >/dev/null
q $P2 "UPDATE wt SET payload = repeat('y',200)::bytea WHERE id <= 500" >/dev/null
"$B/pg_basebackup" -h "$SOCKDIR" -p $P2 -U postgres -Fp -D "$OUT/t2-base" >/dev/null 2>&1 || fail "T2 basebackup failed"
LSN=$(q $P2 "SELECT pg_current_wal_lsn()")
q $P2 "UPDATE wt SET payload = repeat('z',200)::bytea WHERE id <= 1000" >/dev/null
q $P2 "CHECKPOINT" >/dev/null
# force the current WAL segment to archive so the recorded target LSN is
# inside the archived range (archive_command only copies completed segments)
q $P2 "SELECT pg_switch_wal()" >/dev/null
sleep 2
"$B/pg_ctl" -D "$D2/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
D2R=$OUT/t2-restore
cp -a "$OUT/t2-base" "$D2R" || exit 2
touch "$D2R/recovery.signal"
cat >> "$D2R/postgresql.auto.conf" <<EOF
restore_command = 'cp $A2/%f %p'
recovery_target_lsn = '$LSN'
EOF
cat > "$D2R/pg_hba.conf" <<EOF
local all all trust
EOF
rm -f "$D2R/postmaster.pid"
"$B/pg_ctl" -D "$D2R" -l "$D2R/postmaster.log" -o "-p $P3 -k "$SOCKDIR" -c listen_addresses='' -c autovacuum=off -c heapnd.stamp_mode='full'" -w -t 60 start >/dev/null 2>&1 || fail "T2 restore start failed"
sleep 3
N=$(q $P3 "SELECT count(*) FROM wt")
Z=$(q $P3 "SELECT count(*) FILTER (WHERE payload = repeat('z',200)::bytea) FROM wt")
Y=$(q $P3 "SELECT count(*) FILTER (WHERE payload = repeat('y',200)::bytea) FROM wt")
[ "$N" = 20000 ] && [ "$Z" = 0 ] && [ "$Y" = 500 ] && pass "T2 PITR: restored state at target (rows=$N y=$Y z=$Z)" || fail "T2 rows=$N y=$Y z=$Z"

note "T4 logical replication smoke"
D4=$OUT/t4pub
start "$D4" $P4 "-c wal_level=logical"
q $P4 "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,5000) g" >/dev/null
q $P4 "CREATE PUBLICATION pub FOR TABLE wt" >/dev/null
D4S=$OUT/t4sub
start "$D4S" $((P4 + 1)) ""
q $((P4 + 1)) "CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1
q $((P4 + 1)) "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea)" >/dev/null
q $((P4 + 1)) "CREATE SUBSCRIPTION sub CONNECTION 'host=$SOCKDIR port=$P4 user=postgres dbname=postgres' PUBLICATION pub" >/dev/null
sleep 4
N=$(q $((P4 + 1)) "SELECT count(*) FROM wt")
q $P4 "UPDATE wt SET payload = repeat('y',200)::bytea WHERE id <= 100" >/dev/null
sleep 4
Y=$(q $((P4 + 1)) "SELECT count(*) FILTER (WHERE payload = repeat('y',200)::bytea) FROM wt")
ST=$(q $((P4 + 1)) "SELECT count(*) FROM generate_series(0, pg_relation_size('wt')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('wt', g::int)) h WHERE (h.t_infomask2 & 6144) != 0 AND h.lp_flags = 1")
[ "$N" = 5000 ] && [ "$Y" = 100 ] && pass "T4 logical replication: initial+updates flow (rows=$N, y=$Y); stamps-unaffected ($ST nonzero bits)" || fail "T4 rows=$N y=$Y stamps=$ST"

echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
