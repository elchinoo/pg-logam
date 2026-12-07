#!/bin/sh
# Shared harness for the HeapND benchmark foundation (Phase 0B).  Sourced by the runners;
# provides cluster lifecycle, the staged protocol, WA capture and median helpers.
#
# Staged protocol (Appendix A of the plan): every fixture runs
#   precondition -> ramp -> steady-state -> drain -> debt
# so deferred work (dirty buffers, writeback, vacuum debt, WAL backlog) is measured at the
# boundaries instead of masquerading as a write reduction.  Two measurements are published
# per treatment: steady-state bytes per committed op, and total bytes including the drain.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PGC=${PG_CONFIG:-"$ROOT/build/install/stock/bin/pg_config"}
B="$("$PGC" --bindir)"
PATH="$B:$PATH"; export PATH
PGUSER=${PGUSER:-postgres}; export PGUSER
REPS=${REPS:-3}
SHARED_BUFFERS=${SHARED_BUFFERS:-128MB}
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

# ---- cluster -------------------------------------------------------------
HC_DIR=; HC_PORT=; HC_SOCK=
hc_resolve_port() { P=56173; while ss -ltn 2>/dev/null | grep -q ":$P "; do P=$((P + 1)); done; echo "$P"; }

hc_setup() { # dir sb autovacuum(on|off) [extra-config]
  HC_DIR=$1; HC_PORT=$(hc_resolve_port); HC_SOCK=$HC_DIR/sock
  mkdir -p "$HC_DIR/pgdata" "$HC_SOCK"
  "$B/initdb" -D "$HC_DIR/pgdata" -A trust -U "$PGUSER" --no-locale -E UTF8 -N \
      --data-checksums --no-instructions >/dev/null 2>&1 || { echo "initdb failed"; exit 2; }
  AUTOVAC=$2
  "$B/pg_ctl" -D "$HC_DIR/pgdata" -o "-p $HC_PORT -c listen_addresses='' -k $HC_SOCK \
-c shared_buffers=$SHARED_BUFFERS -c fsync=on -c autovacuum=$AUTOVAC \
-c bgwriter_lru_maxpages=0 -c wal_compression=off -c log_checkpoints=on ${3:-}" \
      -l "$HC_DIR/postmaster.log" -w -t 60 start >/dev/null 2>&1 || { echo "pg_ctl start failed"; exit 2; }
  export HC_PORT HC_SOCK
}
hc_teardown() {
  [ -n "$HC_DIR" ] && "$B/pg_ctl" -D "$HC_DIR/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
}
hc() { psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d bench "$@"; }
hc_q() { hc -At -c "$1"; }

# ---- sysfs sectors written (host bytes for the partition holding a dir) --
hc_stat_file() { # dir -> sysfs stat path or empty
  SRC=$(findmnt -n -o SOURCE --target "$1" 2>/dev/null) || return 0
  [ -n "$SRC" ] || return 0
  F=/sys/class/block/$(basename "$(readlink -f "$SRC")")/stat
  [ -r "$F" ] && echo "$F"
}
hc_sectors() { S=$(hc_stat_file "$1"); [ -n "$S" ] && awk '{print $7}' "$S" || echo -1; }

# ---- median + spread helpers (one number per line on stdin) --------------
hc_med() { sort -n | awk '{a[NR]=$1} END {print (NR ? (NR%2 ? a[(NR+1)/2] : int((a[NR/2]+a[NR/2+1])/2)) : 0)}'; }
hc_minmax() { sort -n | awk 'NR==1{mn=$1}{mx=$1} END{if(NR)print mn"-"mx; else print "0-0"}'; }
