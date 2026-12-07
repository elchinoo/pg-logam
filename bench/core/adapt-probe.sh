#!/bin/sh
# Adaptive-decay discrimination probe (Phase 7.3 final).  Real per-op top-level
# transactions: a generated SQL file executed by psql -f in autocommit mode, so
# every statement consumes its own top-level XID.  Interleaved burn lines
# (UPDATE on a one-row scratch table, own transaction each) advance the XID
# clock without heapnd updates.  Earlier experiments with plpgsql
# exception-block subtransactions (results/reports/feas-11.md section 5) could
# not discriminate: the stamp clock's per-topxid cache + lazy refresh seesaws
# under subxact XIDs, and random-hotspot re-update intervals are Poisson-heavy
# with a large small-gap mass, so the fixed window rarely bites.
#
# Design (feas-11 section 6): rows=20000, hotspot=200, ops=12000, burn=4x ops
# (dhat = 5).  Per-row re-update cadence = (200/12000) x 60000 = 1000 XIDs.
# Fixed window=300 -> decay 3 -> stamps pinned at 1 (hot_rows ~ small tail).
# Adaptive window_eff = 300 x 5 = 1500 -> decay 0 -> climbs (hot_rows ~ 200).
#
# Usage: PG_CONFIG=.. bench/core/adapt-probe.sh
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SD/../harness.sh"

ROWS=20000
HOT=200
OPS=12000
WINDOW=300
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-aprobe.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 7.3 adapt discrimination probe: rows=$ROWS hot=$HOT ops=$OPS window=$WINDOW burn=4x"

run_mode() { # decay_mode
  rm -rf "$HC_DIR/pgdata" "$HC_DIR/sock"; mkdir -p "$HC_DIR/pgdata" "$HC_DIR/sock"
  "$B"/initdb -D "$HC_DIR/pgdata" -A trust -U "$PGUSER" --no-locale -E UTF8 -N \
      --data-checksums --no-instructions >/dev/null 2>&1
  HC_PORT=$(hc_resolve_port); HC_SOCK=$HC_DIR/sock; export HC_PORT HC_SOCK
  "$B"/pg_ctl -D "$HC_DIR/pgdata" -o "-p $HC_PORT -c listen_addresses='' -k $HC_SOCK -c shared_buffers=$SHARED_BUFFERS -c fsync=on -c autovacuum=off -c heapnd.enabled=on -c heapnd.stamp_mode=full -c heapnd.decay_mode=$1 -c heapnd.decay_window=$WINDOW" \
      -l "$HC_DIR/postmaster.log" -w -t 60 start >/dev/null 2>&1 || { echo "start failed"; exit 2; }
  psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
  hc -q -c "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
  hc -q -c "CREATE EXTENSION pageinspect" >/dev/null 2>&1

  python3 - "$HC_DIR/probe.sql" "$HOT" "$OPS" <<'PYEOF'
import random, sys
path, hot, ops = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
random.seed(42)
with open(path, "w") as f:
    for _ in range(ops):
        f.write("UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = %d;\n" % (1 + random.randrange(hot)))
        # XID burn with no heapnd update: txid_current() forces a top-level
        # XID assignment in its own autocommit transaction (XID clock advances,
        # no stamp event).  An UPDATE burn line would itself be a heapnd
        # update and deflate dhat to ~1 (measured: adapt==fixed, wrong burn).
        for _ in range(4):
            f.write("SELECT txid_current();\n")
PYEOF
  START=$(date +%s)
  psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d bench -f "$HC_DIR/probe.sql" >/dev/null 2>&1
  END=$(date +%s)

  hc -At -c "WITH items AS (SELECT g blk, row_number() OVER (PARTITION BY g) AS off, ((h.t_infomask2 & 6144)>>11) AS stamp FROM generate_series(0, pg_relation_size('wt')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('wt', g::int)) h), live AS (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, substring(ctid::text from ',(\d+)\)\$')::int AS off FROM wt) SELECT count(*) FILTER (WHERE items.stamp >= 2), count(*) FILTER (WHERE items.stamp = 1), count(*) FILTER (WHERE items.stamp = 0) FROM live JOIN items ON items.blk = live.blk AND items.off = live.off" | sed "s/^/# $1 stamps(>=2|1|0) elapsed=${END}s-${START}s: /"
}

run_mode xid
run_mode adaptive
echo "# done"
