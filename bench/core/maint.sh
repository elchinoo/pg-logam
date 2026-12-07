#!/bin/sh
# Maintenance timeline runner (0B): for each treatment, stages of the
# load -> checkpoint -> read pass -> checkpoint -> vacuum -> checkpoint -> freeze ->
# checkpoint sequence, sampled between stages.  Answers: after a fresh append, how many
# physical write cycles (hint bits, visibility, freeze) happen before pages are all-frozen?
# Measurement only; changes nothing about MVCC, visibility horizon or durability rules.
#
# Usage: PG_CONFIG=.. bench/core/maint.sh
# Env: ROWS (100000), PAYLOAD (200), TREATMENTS, REPS (2), HC_DIR, SHARED_BUFFERS.
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SD/../harness.sh"

ROWS=${ROWS:-100000}
PAYLOAD=${PAYLOAD:-200}
TREATMENTS=${TREATMENTS:-"heap heapnd"}
REPS=${REPS:-2}
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-mt.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 0B maintenance timeline: treatments=[$TREATMENTS] reps=$REPS rows=$ROWS payload=$PAYLOAD sb=$SHARED_BUFFERS"

hc_setup "$HC_DIR" "off"
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -c "CREATE EXTENSION heapnd" >/dev/null
hc -c "CREATE EXTENSION IF NOT EXISTS pg_visibility" >/dev/null 2>&1 || true
hc -c "CREATE EXTENSION IF NOT EXISTS pg_buffercache" >/dev/null 2>&1 || true

for am in $TREATMENTS; do
  for rep in $(seq 1 "$REPS"); do
    hc -q -c "DROP TABLE IF EXISTS mt_t; DROP SCHEMA IF EXISTS mt CASCADE" >/dev/null 2>&1
    hc -q -f "$SD/mt.sql" >/dev/null
    hc -q -c "CREATE TABLE mt_t (id bigint, payload bytea) USING $am" >/dev/null
    hc -q -c "SELECT mt.take('00-before')" >/dev/null
    hc -q -c "INSERT INTO mt_t (id, payload) SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
    hc -q -c "SELECT mt.take('01-insert')" >/dev/null
    hc -q -c "CHECKPOINT" >/dev/null
    hc -q -c "SELECT mt.take('02-ckpt-after-insert')" >/dev/null
    hc -q -c "SELECT sum(length(payload)) FROM mt_t" >/dev/null
    hc -q -c "SELECT mt.take('03-first-read')" >/dev/null
    hc -q -c "CHECKPOINT" >/dev/null
    hc -q -c "SELECT mt.take('04-ckpt-after-read')" >/dev/null
    hc -q -c "VACUUM mt_t" >/dev/null
    hc -q -c "SELECT mt.take('05-vacuum')" >/dev/null
    hc -q -c "CHECKPOINT" >/dev/null
    hc -q -c "SELECT mt.take('06-ckpt-after-vacuum')" >/dev/null
    hc -q -c "VACUUM (FREEZE) mt_t" >/dev/null
    hc -q -c "SELECT mt.take('07-freeze')" >/dev/null
    hc -q -c "CHECKPOINT" >/dev/null
    hc -q -c "SELECT mt.take('08-ckpt-after-freeze')" >/dev/null
    echo "# $am rep $rep"
    hc -At -f - <<SQL
SELECT stage, wal_bytes, io_writes, chk_writes, buf_pages, vm_av, vm_af FROM mt_report();
SQL
  done
done
echo "# done"
