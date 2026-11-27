#!/bin/sh
# Qualification tests: run logam through the lifecycle events a single-cluster regression test
# cannot cover.  Each area builds and destroys its own throwaway clusters under a mktemp
# directory; no existing server is touched.
#   replication  physical streaming replication to a standby, then promotion and writes on the new primary
#   pitr         base backup + WAL archive, point-in-time recovery to a restore point, pg_dump/pg_restore
#   upgrade      pg_upgrade --link across every consecutive pair of PG_CONFIGS
#   crash        kill -9 the postmaster mid-workload; recovery must replay exactly the committed prefix
#   enospc       full data volume (statement ERROR, server survives, resumes after space is freed) and
#                full WAL volume (PANIC crash loop, recovers once space is freed), on small loop-mounted
#                ext4 images (needs udisksctl and debugfs; the area is SKIPped without them)
#
# The newest PG_CONFIGS entry runs everything except upgrade, which walks the list pairwise, oldest
# first:
#   PG_CONFIGS="/proj/pgsql/install/17.12/bin/pg_config /proj/pgsql/install/18.7/bin/pg_config /proj/pgsql/install/19.0/bin/pg_config" \
#     test/qualify.sh [replication|pitr|upgrade|crash|enospc]...
# Exit status: 0 all checks passed, 1 a check failed, 2 a setup step failed.  Skipped areas are
# counted and are not failures (same convention as test/compat.sh).
set -u

FAIL=0; SKIPS=0
T=$(mktemp -d /tmp/logam-qual.XXXXXX)
mkdir -p "$T/sock"
: > "$T/clusters"; : > "$T/loops"
PGUSER=${PGUSER:-postgres}; export PGUSER
PGCS="${PG_CONFIGS:-${PG_CONFIG:-pg_config}}"
NPG=$(echo $PGCS | wc -w)
NEWEST=pg_config; for C in $PGCS; do NEWEST=$C; done
NEWB="$("$NEWEST" --bindir)" || exit 2
PATH="$NEWB:$PATH"; export PATH
PORT=${QUALIFY_PORT_BASE:-55931}

ok()  { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got '$2', want '$3')"; FAIL=1; fi; }
die() { echo "SETUP FAILED: $1"; exit 2; }
newport() { while ss -ltn 2>/dev/null | grep -q ":$PORT "; do PORT=$((PORT + 1)); done; P=$PORT; PORT=$((PORT + 1)); }
q()  { psql -X -q -At -h "$T/sock" -p "$1" -U $PGUSER -d "$2" -c "$3" 2>&1 | grep -v '^Pager'; }
qr() { OUT=$(psql -X -q -At -v ON_ERROR_STOP=1 -h "$T/sock" -p "$1" -U $PGUSER -d "$2" -c "$3" 2>&1); RC=$?; }
# setup statement with a real exit status (q's grep pipeline masks psql's), for steps that must not fail
set1() { psql -X -q -At -v ON_ERROR_STOP=1 -h "$T/sock" -p "$1" -U $PGUSER -d "$2" -c "$3" >/dev/null 2>&1 || die "SQL failed: $3"; }

boot() { # datadir bindir port [conf ...]  (WALDIR env places pg_wal elsewhere)
  BD=$1; BB=$2; BP=$3; shift 3
  W=""; [ -n "${WALDIR:-}" ] && W="--waldir=$WALDIR"
  "$BB/initdb" -D "$BD" $W -A trust -U $PGUSER --no-locale -E UTF8 -N --data-checksums --no-instructions >"$T/initdb.$BP.log" 2>&1 \
    || { tail -20 "$T/initdb.$BP.log"; die "initdb $BD"; }
  { echo "port = $BP"; echo "unix_socket_directories = '$T/sock'"; for C in "$@"; do echo "$C"; done; } >> "$BD/postgresql.conf"
  "$BB/pg_ctl" -D "$BD" -l "$BD/server.log" -w -t 90 start >/dev/null 2>&1 \
    || { tail -30 "$BD/server.log"; die "start $BD"; }
  echo "$BB|$BD" >> "$T/clusters"
}
startc() { "$2/pg_ctl" -D "$1" -l "$1/$3" -w -t 90 start >/dev/null 2>&1; }
stopc()  { "$2/pg_ctl" -D "$1" -w -t 90 -m fast stop >/dev/null 2>&1; }

cleanup() {
  while IFS='|' read -r B D; do [ -n "$B" ] && "$B/pg_ctl" -D "$D" -m immediate -w -t 30 stop >/dev/null 2>&1; done < "$T/clusters"
  while read -r DEV MP; do
    [ -n "$DEV" ] || continue
    udisksctl unmount -b "$DEV" >/dev/null 2>&1 || udisksctl unmount -f -b "$DEV" >/dev/null 2>&1
    udisksctl loop-delete -b "$DEV" >/dev/null 2>&1 || { sleep 2; udisksctl loop-delete -b "$DEV" >/dev/null 2>&1; }
  done < "$T/loops"
  rm -rf "$T"
}
trap cleanup EXIT

waitfor() { # port db sql expected [max_seconds] — poll once a second
  W=0; M=${5:-90}
  while [ $W -lt $M ]; do
    R=$(q "$1" "$2" "$3"); [ "$R" = "$4" ] && return 0
    sleep 1; W=$((W + 1))
  done
  return 1
}

num() { case "$1" in (""|*[!0-9]*) return 1;; (*) return 0;; esac; }
neednum() { # value label — guard arithmetic against a dead server (dash aborts on bad arithmetic)
  num "$1" && return 0
  echo "FAIL  $2: server did not return a number (got '$1')"; FAIL=1; return 1
}

# checksum queries over the workload objects: logical sums; plus relpages (a catalog value,
# replicated/replayed identically); plus exact relation size (only valid for link-mode pg_upgrade —
# a replayed replica can be SMALLER than the primary because range pages a backend extended but never
# filled ("abandoned" in logam_stats) do not enter WAL and are never materialized on the replica).
LQ="SELECT (SELECT count(*) FROM qt)||' '||(SELECT sum(id) FROM qt)||' '||(SELECT sum(k) FROM qt)||' '||(SELECT sum(length(pad)) FROM qt)||' '||(SELECT sum(v) FROM qc)||' '||(SELECT count(*) FROM qc_base)||' '||(SELECT count(*) FROM qc_delta)"
LPRQ="SELECT r||' '||(SELECT relpages FROM pg_class WHERE oid='qt'::regclass) FROM ($LQ) s(r)"
LSQ="SELECT r||' '||pg_relation_size('qt') FROM ($LQ) s(r)"

szdiff() { # primary_size other_port label — replica size must be within [0, 256 pages] below the primary's
  S2=$(q "$2" qdb "SELECT pg_relation_size('qt')"); D=$(($1 - S2))
  ok "$3: replica relation size within range slack (delta $D bytes)" "$([ $D -ge 0 ] && [ $D -le 2097152 ] && echo t || echo f)" t
}

workload() { # port — qdb: a logam table with an index, dead space and a second burst, and a
             # logam-delta counter with folded and pending rows.  Leaves qc_delta = {key 7: +5}.
  q "$1" postgres "CREATE DATABASE qdb" >/dev/null
  set1 "$1" qdb "CREATE EXTENSION logam"
  set1 "$1" qdb "CREATE TABLE qt (id bigint PRIMARY KEY, k int, pad text) USING logam"
  set1 "$1" qdb "INSERT INTO qt SELECT g, g%37, repeat('x', (g%97)::int) FROM generate_series(1,30000) g"
  set1 "$1" qdb "DELETE FROM qt WHERE id % 11 = 0"
  set1 "$1" qdb "VACUUM qt"
  set1 "$1" qdb "INSERT INTO qt SELECT 30000+g, g%37, repeat('y', (g%53)::int) FROM generate_series(1,9000) g"
  set1 "$1" qdb "CREATE INDEX qt_k ON qt (k)"
  set1 "$1" qdb "SELECT logam_counter_create('qc', delta_am => 'logam', window_seconds => 86400)"
  set1 "$1" qdb "SELECT logam_counter_add('qc', (g%100)::bigint, 1) FROM generate_series(1,5000) g"
  set1 "$1" qdb "SELECT logam_counter_fold('qc', force => true)"
  set1 "$1" qdb "SELECT logam_counter_add('qc', 7::bigint, 5)"
}

probe() { # port label probe_id — the database must still take logam writes and keep counter
          # arithmetic exact.  Adds key 9 (+3), folds, checks the delta.  probe_id must be
          # unique across the cluster's lifetime (probes accumulate).
  PP=$1; PL=$2; PID=$3
  q "$PP" qdb "CREATE EXTENSION IF NOT EXISTS amcheck" >/dev/null
  ok "$PL: amcheck bt_index_check" "$(q "$PP" qdb "SELECT bt_index_check('qt_pkey'::regclass, true)")" ""
  S0=$(q "$PP" qdb "SELECT sum(v) FROM qc")
  PD=$(q "$PP" qdb "SELECT count(*) FROM qc_delta")
  q "$PP" qdb "SELECT logam_counter_add('qc', 9::bigint, 3)" >/dev/null
  FR=$(q "$PP" qdb "SELECT logam_counter_fold('qc', force => true)")
  ok "$PL: fold folds the pending keys" "$FR" "$((PD + 1))"
  S1=$(q "$PP" qdb "SELECT sum(v) FROM qc")
  ok "$PL: counter total exact across the fold (+3)" "$((S1 - S0))" "3"
  qr "$PP" qdb "INSERT INTO qt VALUES ($PID, 9, 'probe')"
  ok "$PL: logam insert works" "$RC" "0"
  ok "$PL: logam_stats runs" "$(q "$PP" qdb "SELECT count(*) >= 0 FROM logam_stats()")" "t"
}

area_replication() {
  echo "== replication: streaming physical standby, then promotion ($("$NEWB"/postgres --version | awk '{print $NF}'))"
  newport; PP=$P; newport; SP=$P
  boot "$T/rprim" "$NEWB" $PP "autovacuum = off"
  workload $PP
  WANT=$(q $PP qdb "$LPRQ"); WSZ=$(q $PP qdb "SELECT pg_relation_size('qt')")
  LSN=$(q $PP postgres "SELECT pg_current_wal_lsn()")
  "$NEWB/pg_basebackup" -h "$T/sock" -p $PP -U $PGUSER -D "$T/rstby" -X stream -R -c fast -S qslot --create-slot >/dev/null 2>&1 \
    || die "pg_basebackup"
  echo "port = $SP" >> "$T/rstby/postgresql.auto.conf"
  echo "$NEWB|$T/rstby" >> "$T/clusters"
  startc "$T/rstby" "$NEWB" server.log || { tail -30 "$T/rstby/server.log"; die "standby start"; }
  ok "standby catches up" "$(waitfor $SP qdb "SELECT pg_last_wal_replay_lsn() >= '$LSN'::pg_lsn" t && echo t || echo f)" t
  ok "primary sees the standby" "$(q $PP postgres "SELECT count(*) FROM pg_stat_replication")" "1"
  ok "state identical on the standby (logical + catalog)" "$(q $SP qdb "$LPRQ")" "$WANT"
  szdiff $WSZ $SP "standby"
  q $PP qdb "INSERT INTO qt SELECT 40000+g, 5, repeat('z', 20) FROM generate_series(1,2000) g" >/dev/null
  q $PP qdb "SELECT logam_counter_add('qc', 8::bigint, 4)" >/dev/null
  WANT=$(q $PP qdb "$LPRQ"); WSZ=$(q $PP qdb "SELECT pg_relation_size('qt')")
  LSN=$(q $PP postgres "SELECT pg_current_wal_lsn()")
  ok "standby tracks post-backup writes" "$(waitfor $SP qdb "SELECT pg_last_wal_replay_lsn() >= '$LSN'::pg_lsn" t && echo t || echo f)" t
  ok "post-backup state identical (logical + catalog)" "$(q $SP qdb "$LPRQ")" "$WANT"
  szdiff $WSZ $SP "standby post-backup"
  "$NEWB/pg_ctl" -D "$T/rstby" -w -t 90 promote >/dev/null 2>&1
  ok "standby promotes" "$(waitfor $SP qdb "SELECT NOT pg_is_in_recovery()" t && echo t || echo f)" t
  probe $SP "promoted standby" 990001
  stopc "$T/rstby" "$NEWB"; stopc "$T/rprim" "$NEWB"
}

area_pitr() {
  echo "== pitr: base backup + restore point + PITR, and pg_dump/pg_restore ($("$NEWB"/postgres --version | awk '{print $NF}'))"
  newport; PP=$P; newport; RP=$P
  mkdir -p "$T/archive"
  boot "$T/pprim" "$NEWB" $PP "autovacuum = off" "archive_mode = on" "archive_command = 'cp %p $T/archive/%f'"
  q $PP postgres "CREATE DATABASE qdb" >/dev/null
  set1 $PP qdb "CREATE EXTENSION logam"
  set1 $PP qdb "CREATE TABLE qt (id bigint PRIMARY KEY, k int, pad text) USING logam"
  set1 $PP qdb "SELECT logam_counter_create('qc', delta_am => 'logam', window_seconds => 86400)"
  "$NEWB/pg_basebackup" -h "$T/sock" -p $PP -U $PGUSER -D "$T/pbck" -X stream >/dev/null 2>&1 || die "pg_basebackup"
  # workload A belongs to the recovery target; workload B comes after and must not survive
  set1 $PP qdb "INSERT INTO qt SELECT g, g%37, repeat('x', (g%97)::int) FROM generate_series(1,20000) g"
  set1 $PP qdb "SELECT logam_counter_add('qc', (g%100)::bigint, 1) FROM generate_series(1,2000) g"
  set1 $PP qdb "SELECT logam_counter_fold('qc', force => true)"
  set1 $PP qdb "SELECT logam_counter_add('qc', 7::bigint, 5)"
  set1 $PP qdb "CREATE INDEX qt_k ON qt (k)"
  AWANT=$(q $PP qdb "$LPRQ"); ASZ=$(q $PP qdb "SELECT pg_relation_size('qt')")
  q $PP postgres "SELECT pg_create_restore_point('qmark')" >/dev/null
  set1 $PP qdb "INSERT INTO qt SELECT 50000+g, 1, 'B' FROM generate_series(1,5000) g"
  set1 $PP qdb "SELECT logam_counter_add('qc', 8::bigint, 9)"
  FULL=$(q $PP qdb "$LQ")
  BEFORE=$(q $PP postgres "SELECT pg_walfile_name(pg_current_wal_insert_lsn())")
  q $PP postgres "SELECT pg_switch_wal()" >/dev/null
  ok "post-workload WAL archived" "$(waitfor $PP postgres "SELECT last_archived_wal >= '$BEFORE' FROM pg_stat_archiver" t && echo t || echo f)" t
  "$NEWB/pg_dump" -h "$T/sock" -p $PP -U $PGUSER -d qdb -f "$T/qdb.dump" 2>/dev/null || die "pg_dump"
  q $PP postgres "CREATE DATABASE qdb2" >/dev/null
  psql -X -q -v ON_ERROR_STOP=1 -h "$T/sock" -p $PP -U $PGUSER -d qdb2 -f "$T/qdb.dump" >/dev/null 2>&1
  ok "pg_dump output restores cleanly" "$?" "0"
  ok "restored database matches logically" "$(q $PP qdb2 "$LQ")" "$FULL"
  ok "counter fold works in the restored database (registry survived the dump)" \
     "$(q $PP qdb2 "SELECT logam_counter_fold('qc', force => true)")" "2"   # keys 7 and 8 pending
  stopc "$T/pprim" "$NEWB"
  cp -a "$T/pbck" "$T/prestore"
  chmod 700 "$T/prestore"
  { echo "port = $RP"
    echo "restore_command = 'cp $T/archive/%f %p'"
    echo "recovery_target_name = 'qmark'"
    echo "recovery_target_action = 'promote'"
    echo "archive_mode = off"
  } >> "$T/prestore/postgresql.auto.conf"
  touch "$T/prestore/recovery.signal"
  echo "$NEWB|$T/prestore" >> "$T/clusters"
  startc "$T/prestore" "$NEWB" server.log || { tail -30 "$T/prestore/server.log"; die "restore start"; }
  ok "PITR reaches the restore point and promotes" "$(waitfor $RP qdb "SELECT NOT pg_is_in_recovery()" t && echo t || echo f)" t
  ok "recovered state is exactly workload A (B rolled back)" "$(q $RP qdb "$LPRQ")" "$AWANT"
  szdiff $ASZ $RP "PITR replica"
  probe $RP "PITR replica" 990002
  stopc "$T/prestore" "$NEWB"
}

area_upgrade() {
  if [ $NPG -lt 2 ]; then echo "SKIP  upgrade (needs at least two PG_CONFIGS)"; SKIPS=$((SKIPS + 1)); return; fi
  echo "== pg_upgrade --link across: $(for C in $PGCS; do "$C" --version | awk '{printf "%s ", $NF}'; done)"
  I=0; OLDB=""; OLDD=""; OLDV=""
  for C in $PGCS; do
    I=$((I + 1)); B="$("$C" --bindir)"; V="$("$C" --version | awk '{print $NF}')"
    if [ $I = 1 ]; then
      newport; boot "$T/upg1" "$B" $P "autovacuum = off"
      workload $P
      WANT=$(q $P qdb "$LSQ")
      stopc "$T/upg1" "$B"
      OLDB=$B; OLDD="$T/upg1"; OLDV=$V; continue
    fi
    D="$T/upg$I"; newport; NP=$P
    "$B/initdb" -D "$D" -A trust -U $PGUSER --no-locale -E UTF8 -N --data-checksums --no-instructions >/dev/null 2>&1 || die "initdb $V"
    { echo "port = $NP"; echo "unix_socket_directories = '$T/sock'"; echo "autovacuum = off"; } >> "$D/postgresql.conf"
    mkdir -p "$T/upgwork$I"
    ( cd "$T/upgwork$I" && "$B/pg_upgrade" -b "$OLDB" -B "$B" -d "$OLDD" -D "$D" -U $PGUSER --socketdir="$T/sock" --check > check.log 2>&1 )
    RC=$?; ok "[$OLDV -> $V] pg_upgrade --check" "$RC" "0"
    [ $RC = 0 ] || { tail -20 "$T/upgwork$I/check.log"; FAIL=1; return; }
    ( cd "$T/upgwork$I" && "$B/pg_upgrade" -b "$OLDB" -B "$B" -d "$OLDD" -D "$D" -U $PGUSER --socketdir="$T/sock" --link > run.log 2>&1 )
    RC=$?; ok "[$OLDV -> $V] pg_upgrade --link" "$RC" "0"
    [ $RC = 0 ] || { tail -30 "$T/upgwork$I/run.log"; FAIL=1; return; }
    echo "$B|$D" >> "$T/clusters"
    startc "$D" "$B" server.log || { tail -30 "$D/server.log"; die "start upgraded cluster ($V)"; }
    ok "[$OLDV -> $V] data identical after the upgrade" "$(q $NP qdb "$LSQ")" "$WANT"
    probe $NP "[$V]" 99001$I
    WANT=$(q $NP qdb "$LSQ")     # the probe mutates the database; re-baseline for the next hop
    stopc "$D" "$B"
    OLDB=$B; OLDD=$D; OLDV=$V
  done
}

area_crash() {
  echo "== crash: kill -9 mid-workload, exact-prefix recovery ($("$NEWB"/postgres --version | awk '{print $NF}'))"
  newport; CP=$P
  boot "$T/crash" "$NEWB" $CP "autovacuum = off" "checkpoint_timeout = 1800" "max_wal_size = 4GB"
  q $CP postgres "CREATE DATABASE qdb" >/dev/null
  set1 $CP qdb "CREATE EXTENSION logam; CREATE TABLE cr (id bigint PRIMARY KEY, pad text) USING logam"
  : > "$T/acked"
  ( I=0; while :; do
      I=$((I + 1))
      psql -X -q -h "$T/sock" -p $CP -U $PGUSER -d qdb \
        -c "INSERT INTO cr SELECT ($I - 1) * 200 + g, repeat('x', 500) FROM generate_series(1, 200) g" >/dev/null 2>&1 \
        && echo $I >> "$T/acked" || break
    done ) &
  WPID=$!
  W=0
  while [ $W -lt 240 ]; do
    [ "$(wc -l < "$T/acked")" -ge 20 ] && break
    kill -0 $WPID 2>/dev/null || break
    sleep 0.5; W=$((W + 1))
  done
  [ "$(wc -l < "$T/acked")" -ge 20 ] || { kill $WPID 2>/dev/null; die "workload did not reach 20 committed batches"; }
  PID=$(head -1 "$T/crash/postmaster.pid")
  kill -9 $PID
  # orphaned backends notice the dead postmaster on their own; make sure nothing lingers
  for PR in $(pgrep -x postgres); do
    [ "$(readlink /proc/$PR/cwd 2>/dev/null)" = "$T/crash" ] && kill -9 $PR 2>/dev/null
  done
  wait $WPID 2>/dev/null
  ok "postmaster died mid-workload" "$([ -d /proc/$PID ] && echo alive || echo gone)" "gone"
  ACKED=$(tail -1 "$T/acked")
  startc "$T/crash" "$NEWB" server2.log || { tail -30 "$T/crash/server2.log"; die "restart after crash"; }
  ok "crash recovery ran" "$(grep -c 'not properly shut down' "$T/crash/server2.log")" "1"
  CNT=$(q $CP qdb "SELECT count(*) FROM cr"); MX=$(q $CP qdb "SELECT max(id) FROM cr")
  neednum "$CNT" "crash: count(*)" || { stopc "$T/crash" "$NEWB"; return; }
  neednum "$MX" "crash: max(id)" || { stopc "$T/crash" "$NEWB"; return; }
  ok "recovered rows are a committed prefix (count = max id)" "$CNT" "$MX"
  ok "no partial batch survived" "$((CNT % 200))" "0"
  D=$((CNT / 200 - ACKED))
  ok "at most one in-flight batch past the last ack" "$([ $D -ge 0 ] && [ $D -le 1 ] && echo t || echo f)" t
  q $CP qdb "CREATE EXTENSION IF NOT EXISTS amcheck" >/dev/null
  ok "index consistent after the crash" "$(q $CP qdb "SELECT bt_index_check('cr_pkey'::regclass, true)")" ""
  N0=$(q $CP qdb "SELECT count(*) FROM cr")
  qr $CP qdb "INSERT INTO cr SELECT 900000+g, repeat('y', 300) FROM generate_series(1, 2000) g"
  ok "logam takes writes after the crash" "$RC" "0"
  ok "post-crash insert count" "$(q $CP qdb "SELECT count(*) FROM cr")" "$((N0 + 2000))"
  q $CP qdb "SELECT logam_counter_create('cc', delta_am => 'logam', window_seconds => 86400)" >/dev/null
  q $CP qdb "SELECT logam_counter_add('cc', 1::bigint, 10) FROM generate_series(1, 100) g" >/dev/null
  ok "counter folds after the crash" "$(q $CP qdb "SELECT logam_counter_fold('cc', force => true)")" "1"
  ok "counter sum exact after the crash" "$(q $CP qdb "SELECT sum(v) FROM cc")" "1000"
  q $CP qdb "VACUUM cr" >/dev/null; q $CP qdb "CHECKPOINT" >/dev/null
  stopc "$T/crash" "$NEWB"
}

make_image() { # imgfile label size_mb -> IMGDEV IMGMP (loop-mounted ext4 owned by us)
  truncate -s "$3"M "$1" || return 1
  mkfs.ext4 -q -F -L "$2" -m 0 -O ^has_journal "$1" >/dev/null 2>&1 || return 1
  debugfs -w -R "set_inode_field / uid $(id -u)" "$1" >/dev/null 2>&1 || return 1
  debugfs -w -R "set_inode_field / gid $(id -g)" "$1" >/dev/null 2>&1 || return 1
  IMGDEV=$(udisksctl loop-setup -f "$1" 2>&1 | sed -n 's/.* as \([^ ]*\)\.$/\1/p')
  [ -n "$IMGDEV" ] || return 1
  echo "$IMGDEV pending" >> "$T/loops"
  # a desktop session may auto-mount the fresh loop device before we get to it; either way is fine
  IMGMP=""; W=0
  while [ $W -lt 20 ]; do
    IMGMP=$(findmnt -n -o TARGET "$IMGDEV" 2>/dev/null | head -1)
    [ -n "$IMGMP" ] && break
    sleep 0.5; W=$((W + 1))
  done
  if [ -z "$IMGMP" ]; then
    OUT=$(udisksctl mount -b "$IMGDEV" 2>&1)
    IMGMP=$(echo "$OUT" | sed -n 's/.* at \(.*\)$/\1/p' | sed 's/\.$//')
    [ -d "${IMGMP:-/nonexistent}" ] || IMGMP=$(findmnt -n -o TARGET "$IMGDEV" 2>/dev/null | head -1)
  fi
  [ -n "$IMGMP" ] && [ -d "$IMGMP" ] || return 1
  sed -i "s|^$IMGDEV pending\$|$IMGDEV $IMGMP|" "$T/loops"
  return 0
}

area_enospc() {
  command -v udisksctl >/dev/null 2>&1 && command -v debugfs >/dev/null 2>&1 \
    || { echo "SKIP  enospc (needs udisksctl and debugfs)"; SKIPS=$((SKIPS + 1)); return; }
  echo "== enospc: full data volume, then full WAL volume ($("$NEWB"/postgres --version | awk '{print $NF}'))"

  # --- A: data volume full.  The failing statement errors, committed rows stay, the server
  #        stays up (WAL is on another volume), and writes resume once space is freed.
  make_image "$T/dta.img" "logamdta$$" 96 \
    || { echo "SKIP  enospc (loop image setup failed)"; SKIPS=$((SKIPS + 1)); return; }
  DTA=$IMGMP
  newport; EP=$P
  WALDIR="$T/walA" boot "$DTA/pgdata" "$NEWB" $EP "autovacuum = off" "shared_buffers = 32MB" "max_wal_size = 2GB"
  q $EP postgres "CREATE DATABASE qdb" >/dev/null
  set1 $EP qdb "CREATE EXTENSION logam; CREATE TABLE et (id bigint PRIMARY KEY, pad text) USING logam; CREATE EXTENSION amcheck"
  FREE=$(df -Pm "$DTA" | awk 'NR == 2 {print $4}')
  FILL=$((FREE - 18))
  [ $FILL -gt 5 ] || die "data image too small after initdb (free ${FREE}M)"
  dd if=/dev/zero of="$DTA/filler" bs=1M count=$FILL status=none
  N=0; ERR=""
  while [ $N -lt 600 ]; do
    OUT=$(psql -X -q -h "$T/sock" -p $EP -U $PGUSER -d qdb \
      -c "INSERT INTO et SELECT $N * 200 + g, repeat('x', 1000) FROM generate_series(1, 200) g" 2>&1) \
      || { ERR=$OUT; break; }
    N=$((N + 1))
  done
  ok "A: inserts fail when the data volume is full" "$(printf '%s' "$ERR" | grep -c 'No space left')" "1"
  ok "A: server survives data ENOSPC" "$(q $EP qdb 'SELECT 1')" "1"
  ok "A: committed rows intact" "$(q $EP qdb 'SELECT count(*) FROM et')" "$((N * 200))"
  ok "A: index consistent" "$(q $EP qdb "SELECT bt_index_check('et_pkey'::regclass, true)")" ""
  rm -f "$DTA/filler"
  q $EP qdb "CHECKPOINT" >/dev/null
  ok "A: writes resume after space is freed" \
     "$(q $EP qdb "WITH x AS (INSERT INTO et SELECT 990000 + g, repeat('r', 1000) FROM generate_series(1, 1000) g RETURNING 1) SELECT count(*) FROM x")" "1000"
  ok "A: final count" "$(q $EP qdb 'SELECT count(*) FROM et')" "$((N * 200 + 1000))"
  qr $EP qdb "VACUUM et"; ok "A: vacuum after ENOSPC" "$RC" "0"
  stopc "$DTA/pgdata" "$NEWB"

  # --- B: WAL volume full.  WAL insert fails -> PANIC -> crash loop until space is freed,
  #        then recovery must replay exactly the committed prefix.
  make_image "$T/wal.img" "logamwal$$" 96 || die "second loop image"
  WALM=$IMGMP
  newport; WP=$P
  WALDIR="$WALM/wal" boot "$T/wdata" "$NEWB" $WP "autovacuum = off"
  q $WP postgres "CREATE DATABASE qdb" >/dev/null
  set1 $WP qdb "CREATE EXTENSION logam; CREATE TABLE wt (id bigint PRIMARY KEY, pad text) USING logam; CREATE EXTENSION amcheck"
  FREE=$(df -Pm "$WALM" | awk 'NR == 2 {print $4}')
  FILL=$((FREE - 14))
  [ $FILL -gt 5 ] || die "wal image too small after initdb (free ${FREE}M)"
  dd if=/dev/zero of="$WALM/filler" bs=1M count=$FILL status=none
  : > "$T/wacked"
  ( I=0; while :; do
      I=$((I + 1))
      psql -X -q -h "$T/sock" -p $WP -U $PGUSER -d qdb \
        -c "INSERT INTO wt SELECT ($I - 1) * 100 + g, repeat('x', 2000) FROM generate_series(1, 100) g" >/dev/null 2>&1 \
        && echo $I >> "$T/wacked" || break
    done ) &
  WPID=$!
  W=0; FULL=f
  while [ $W -lt 240 ]; do
    grep -q 'No space left' "$T/wdata/server.log" 2>/dev/null && { FULL=t; break; }
    sleep 0.5; W=$((W + 1))
  done
  ok "B: WAL write fails with ENOSPC" "$FULL" t
  NP=$(grep -c 'PANIC' "$T/wdata/server.log" 2>/dev/null || echo 0)
  ok "B: cluster panics on full WAL ($NP PANIC lines)" "$([ "$NP" -ge 1 ] && echo t || echo f)" t
  wait $WPID 2>/dev/null
  ACKED=$(tail -1 "$T/wacked" 2>/dev/null); num "${ACKED:-}" || ACKED=0
  rm -f "$WALM/filler"
  # the cluster is crash-looping; the current cycle may already be past its WAL write, so one more
  # full replay may be needed before recovery succeeds — give it longer than the other waits
  R=$(waitfor $WP qdb 'SELECT 1' 1 240 && echo t || echo f)
  [ "$R" = t ] || { echo "--- last server.log lines after failed recovery:"; tail -40 "$T/wdata/server.log"; echo "---"; }
  ok "B: cluster recovers once WAL space is freed" "$R" t
  CNT=$(q $WP qdb "SELECT count(*) FROM wt"); MX=$(q $WP qdb "SELECT max(id) FROM wt")
  neednum "$CNT" "B: count(*)" || { stopc "$T/wdata" "$NEWB"; return; }
  neednum "$MX" "B: max(id)" || { stopc "$T/wdata" "$NEWB"; return; }
  ok "B: recovered rows are a committed prefix (count = max id)" "$CNT" "$MX"
  ok "B: no partial batch survived" "$((CNT % 100))" "0"
  D=$((CNT / 100 - ACKED))
  ok "B: at most one in-flight batch past the last ack" "$([ $D -ge 0 ] && [ $D -le 1 ] && echo t || echo f)" t
  ok "B: index consistent" "$(q $WP qdb "SELECT bt_index_check('wt_pkey'::regclass, true)")" ""
  ok "B: logam takes writes after recovery" \
     "$(q $WP qdb "WITH x AS (INSERT INTO wt SELECT 990000 + g, 'z' FROM generate_series(1, 500) g RETURNING 1) SELECT count(*) FROM x")" "500"
  stopc "$T/wdata" "$NEWB"
}

AREAS="${*:-replication pitr upgrade crash enospc}"
for A in $AREAS; do
  case "$A" in
    replication|pitr|upgrade|crash|enospc) area_$A ;;
    *) echo "unknown area: $A"; exit 2 ;;
  esac
done
echo "----"
[ $SKIPS -gt 0 ] && echo "$SKIPS area(s) skipped (skipped areas certify nothing)"
[ $FAIL = 0 ] && echo "ALL QUALIFICATION CHECKS PASSED" || { echo "SOME QUALIFICATION CHECKS FAILED"; exit 1; }
