#!/bin/sh
# TTL/expiry-class locality runner (Phase 7.2, plan-04 section 12).
# Question: when rows that share an expiration window are placed in their own
# allocation classes (expiry buckets), does expiring a window touch only that
# window's pages, or is the churn scattered over the whole relation?
#
# Two treatments, identical logical workload:
#   baseline - heapnd allocator on, ttl_buckets=0: all inserts cold; a page
#              mixes rows of all four expiry windows (arrival interleaves).
#   ttl      - heapnd.ttl_buckets=4: INSERTs route to class 2+(id mod buckets);
#              pages are bucket-pure at batch granularity.
# Workload: 100k rows (id 1..N, 200B payload), then expire window 0
# (DELETE WHERE id % 4 = 0).  Measurements: per-bucket distinct-block spread
# (logical locality), relation-main write_bytes across DELETE+checkpoint and
# VACUUM+checkpoint (physical locality), and visibility-map pages cleared by
# the delete (VM locality).  Measurement only; no destructive reuse.
#
# Usage: PG_CONFIG=.. bench/core/ttl-measure.sh
# Env: ROWS (100000), PAYLOAD (200), BUCKETS (4), HC_DIR, SHARED_BUFFERS.
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_CONFIG=${PG_CONFIG:-"$SD/../../build/install/heapnd/bin/pg_config"}
. "$SD/../harness.sh"

ROWS=${ROWS:-100000}
PAYLOAD=${PAYLOAD:-200}
BUCKETS=${BUCKETS:-4}
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-ttl.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 7.2 TTL expiry locality: rows=$ROWS payload=$PAYLOAD buckets=$BUCKETS sb=$SHARED_BUFFERS"

hc_setup "$HC_DIR" "off" "-c heapnd.enabled=on -c heapnd.coord=on"
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -c "CREATE EXTENSION IF NOT EXISTS pg_visibility" >/dev/null 2>&1 || true

snap() { # label -> "label|wal_lsn|rel_write_bytes"
  hc -At -f - <<'SQL' | sed "s/^/$1|/"
SELECT pg_current_wal_lsn(), (SELECT sum(write_bytes) FROM pg_stat_io WHERE object = 'relation');
SQL
}

for t in baseline ttl; do
  hc -q -c "DROP TABLE IF EXISTS tt_t" >/dev/null 2>&1
  hc -q -c "CREATE TABLE tt_t (id bigint, p bytea)" >/dev/null
  if [ "$t" = "ttl" ]; then
    hc -q -c "SET heapnd.ttl_buckets=$BUCKETS; INSERT INTO tt_t SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
  else
    hc -q -c "INSERT INTO tt_t SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
  fi
  hc -q -c "CHECKPOINT" >/dev/null
  # settle hint bits so the delete-stage flush measures delete locality only
  # (the first visibility check of freshly inserted rows dirties every page)
  hc -q -c "SELECT sum(length(p)) FROM tt_t" >/dev/null
  hc -q -c "CHECKPOINT" >/dev/null

  echo "# $t: per-bucket block spread (bucket | distinct_blocks | min_blk | max_blk)"
  hc -At -f - <<SQL
SELECT id % $BUCKETS,
       count(DISTINCT substring(ctid::text from '^\((\d+)')::int),
       min(substring(ctid::text from '^\((\d+)')::int),
       max(substring(ctid::text from '^\((\d+)')::int)
FROM tt_t GROUP BY 1 ORDER BY 1;
SQL

  SNAP0=$(snap before-delete)
  hc -q -c "DELETE FROM tt_t WHERE id % $BUCKETS = 0" >/dev/null
  hc -q -c "CHECKPOINT" >/dev/null
  SNAP1=$(snap after-delete-ckpt)
  hc -q -c "VACUUM tt_t" >/dev/null
  hc -q -c "CHECKPOINT" >/dev/null
  SNAP2=$(snap after-vacuum-ckpt)

  echo "# $t: stage snapshots (label | wal_lsn | relation_write_bytes)"
  echo "$SNAP0"; echo "$SNAP1"; echo "$SNAP2"
  echo "# $t: VM all_visible after insert / after delete (pages)"
  hc -At -f - <<'SQL'
SELECT (SELECT count(*) FROM pg_visibility('tt_t') WHERE all_visible), relpages FROM pg_class WHERE oid = 'tt_t'::regclass;
SQL
done
echo "# done"
