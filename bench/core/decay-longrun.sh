#!/bin/sh
# bench/core/decay-longrun.sh -- Phase 8.3 long-run steady-state decay
# differentiation with per-transaction commits (the feas-04 deferred
# experiment).  Real per-op top-level transactions via psql -f autocommit, so
# stamp age advances per op and XID burn actually bites.  Two workloads:
#   stationary: stationary 1% hotspot, 24000 ops + 2x burn; adaptive and
#               fixed must both track (burn is mild: cadence ~3000, window 3000)
#   moving:     hotspot shifts to the next 2000-id segment every 6000 ops with
#               3x burn; fixed-window stamps of the left-behind segment must
#               die faster, adaptive keeps classifying the active segment
# Measurements: final stamp distribution (>=2/1/0), blocks_with_hot purity,
# WAL bytes and relation-main write bytes during the steady phase.
# Env: PG_CONFIG (research build), PORT (55476), OUT, ROWS (200000), OPS.
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SD/../harness.sh"

ROWS=${ROWS:-200000}
OPS=${OPS:-24000}
HOT=2000
WINDOW=3000
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-dlr.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 8.3 decay long-run: rows=$ROWS ops=$OPS hot=$HOT window=$WINDOW"

setup() { # decay_mode
  rm -rf "$HC_DIR/pgdata" "$HC_DIR/sock"; mkdir -p "$HC_DIR/pgdata" "$HC_DIR/sock"
  "$B"/initdb -D "$HC_DIR/pgdata" -A trust -U "$PGUSER" --no-locale -E UTF8 -N \
      --data-checksums --no-instructions >/dev/null 2>&1
  HC_PORT=$(hc_resolve_port); HC_SOCK=$HC_DIR/sock; export HC_PORT HC_SOCK
  "$B"/pg_ctl -D "$HC_DIR/pgdata" -o "-p $HC_PORT -c listen_addresses='' -k $HC_SOCK -c shared_buffers=$SHARED_BUFFERS -c fsync=on -c autovacuum=off -c heapnd.enabled=on -c heapnd.stamp_mode=full -c heapnd.decay_mode=$1 -c heapnd.decay_window=$WINDOW" \
      -l "$HC_DIR/postmaster.log" -w -t 60 start >/dev/null 2>&1 || { echo "start failed"; exit 2; }
  psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
  hc -q -c "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea); INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
  hc -q -c "CREATE EXTENSION pageinspect" >/dev/null 2>&1
}

measure() { # label
  local lbl=$1
  hc -At -c "WITH items AS (SELECT g blk, row_number() OVER (PARTITION BY g) AS off, ((h.t_infomask2 & 6144)>>11) AS stamp FROM generate_series(0, pg_relation_size('wt')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('wt', g::int)) h), live AS (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, substring(ctid::text from ',(\d+)\)\$')::int AS off FROM wt), j AS (SELECT live.blk, items.stamp >= 2 AS hot FROM live JOIN items ON items.blk = live.blk AND items.off = live.off) SELECT count(*) FILTER (WHERE hot), count(DISTINCT blk) FILTER (WHERE hot), count(DISTINCT blk), count(*) FILTER (WHERE NOT hot) FROM j" | sed "s/^/# $lbl stamps-hot|blocks-hot|blocks-live|stamp1: /"
  hc -At -c "SELECT (SELECT pg_current_wal_lsn()), (SELECT sum(write_bytes) FROM pg_stat_io WHERE object = 'relation')" | sed "s/^/# $lbl wal_lsn|rel_wb: /"
}

for MODE in xid adaptive; do
  setup "$MODE"
  W0=$(hc -At -c "SELECT pg_current_wal_lsn()")
  R0=$(hc -At -c "SELECT sum(write_bytes) FROM pg_stat_io WHERE object = 'relation'")
  # stationary: 24000 ops on ids 1..2000, 2x burn per op
  python3 - "$HC_DIR/stationary.sql" "$HOT" "$OPS" <<'PYEOF'
import random, sys
path, hot, ops = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
random.seed(7)
with open(path, "w") as f:
    for _ in range(ops):
        f.write("UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = %d;\n" % (1 + random.randrange(hot)))
        f.write("SELECT txid_current();\nSELECT txid_current();\n")
PYEOF
  psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d bench -f "$HC_DIR/stationary.sql" >/dev/null 2>&1
  W1=$(hc -At -c "SELECT pg_current_wal_lsn()")
  R1=$(hc -At -c "SELECT sum(write_bytes) FROM pg_stat_io WHERE object = 'relation'")
  echo "# $MODE stationary: wal=$(( $(hc -At -c "SELECT pg_wal_lsn_diff('$W1','$W0')") - 0 )) rel_wb_delta=$((R1 - R0))"
  measure "$MODE stationary"
  # moving: segments shift every 6000 ops (4 segments of 2000 ids), 3x burn
  python3 - "$HC_DIR/moving.sql" "$HOT" "$ROWS" <<'PYEOF'
import random, sys
path, seg, rows = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
random.seed(11)
with open(path, "w") as f:
    for s in range(4):
        lo = 1 + s * seg
        hi = min(lo + seg - 1, rows)
        for _ in range(1500):
            f.write("UPDATE wt SET payload = repeat('y',200)::bytea WHERE id = %d;\n" % (lo + random.randrange(hi - lo + 1)))
            f.write("SELECT txid_current();\nSELECT txid_current();\nSELECT txid_current();\n")
PYEOF
  psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d bench -f "$HC_DIR/moving.sql" >/dev/null 2>&1
  W2=$(hc -At -c "SELECT pg_current_wal_lsn()")
  R2=$(hc -At -c "SELECT sum(write_bytes) FROM pg_stat_io WHERE object = 'relation'")
  echo "# $MODE moving: wal=$(( $(hc -At -c "SELECT pg_wal_lsn_diff('$W2','$W1')") - 0 )) rel_wb_delta=$((R2 - R1))"
  measure "$MODE moving"
done
echo "# done"
