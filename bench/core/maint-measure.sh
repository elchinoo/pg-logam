#!/bin/sh
# Maintenance-locality runner (Phase 7.1).  Extends the 0B maint.sh timeline with the
# deeper experiments from the final plan-04 review:
#   - insert -> all-visible / all-frozen timelines (per-stage VM state)
#   - per-page VM transitions between stages (which stages (re)dirty which pages)
#   - buffer-pool residency + dirty counts per stage (flush history)
#   - pg_stat_io per-(object,context) write attribution per stage (vacuum locality:
#     does a maintenance pass re-write pages, and at what granularity?)
#   - checkpoint interaction: bgwriter LRU is disabled, so checkpoint flush deltas
#     directly attribute every dirty-page write to the stage that caused it
#   - repeat-vacuum idempotence control (vacuum2 after no change: should write ~0)
#   - one-tuple-per-page touch: page-granularity write amplification, the foundational
#     NAND number (logical bytes modified vs physical pages flushed)
# Runs on the stock build first; 'heapnd' treatment is the plain-heap AM clone and
# serves as parity evidence.  Measurement only; changes nothing about MVCC, visibility
# horizon or durability rules.
#
# Usage: PG_CONFIG=.. bench/core/maint-measure.sh
# Env: ROWS (100000), PAYLOAD (200), TREATMENTS ("heap heapnd"), REPS (1), HC_DIR,
#      SHARED_BUFFERS (128MB).
set -u
# capture user intent before harness.sh applies its own defaults (REPS 3)
U_REPS=${REPS:-}
U_TREATMENTS=${TREATMENTS:-}
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$SD/../harness.sh"

ROWS=${ROWS:-100000}
PAYLOAD=${PAYLOAD:-200}
TREATMENTS=${U_TREATMENTS:-"heap heapnd"}
REPS=${U_REPS:-1}
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-mm.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 7.1 maintenance locality: treatments=[$TREATMENTS] reps=$REPS rows=$ROWS payload=$PAYLOAD sb=$SHARED_BUFFERS"

hc_setup "$HC_DIR" "off"
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -c "CREATE EXTENSION heapnd" >/dev/null
hc -c "CREATE EXTENSION IF NOT EXISTS pg_visibility" >/dev/null 2>&1 || true
hc -c "CREATE EXTENSION IF NOT EXISTS pg_buffercache" >/dev/null 2>&1 || true

stage() { hc -q -c "SELECT mm.take('$1')" >/dev/null; }

for am in $TREATMENTS; do
  for rep in $(seq 1 "$REPS"); do
    hc -q -c "DROP TABLE IF EXISTS mm_t; DROP SCHEMA IF EXISTS mm CASCADE" >/dev/null 2>&1
    hc -q -f "$SD/mm.sql" >/dev/null
    hc -q -c "CREATE TABLE mm_t (id bigint, payload bytea) USING $am" >/dev/null

    stage "00-before"
    hc -q -c "INSERT INTO mm_t (id, payload) SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, $ROWS) g" >/dev/null
    stage "01-insert"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "02-ckpt-after-insert"
    # full read pass: forces per-tuple hint-bit sets -> dirty pages again
    hc -q -c "SELECT sum(length(payload)) FROM mm_t" >/dev/null
    stage "03-first-read"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "04-ckpt-after-read"
    hc -q -c "VACUUM mm_t" >/dev/null
    stage "05-vacuum1"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "06-ckpt-after-vacuum1"
    # idempotence control: vacuum again with no intervening change
    hc -q -c "VACUUM mm_t" >/dev/null
    stage "07-vacuum2-control"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "08-ckpt-after-vacuum2"
    # one-tuple-per-page touch: logical bytes << physical pages dirtied
    hc -q -c "UPDATE mm_t t SET payload = t.payload WHERE t.ctid IN (SELECT DISTINCT ON (blk) ctid FROM (SELECT ctid, (substring(ctid::text from '^\((\d+)'))::int AS blk FROM mm_t) q ORDER BY blk, ctid::text)" >/dev/null
    stage "09-touch"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "10-ckpt-after-touch"
    # vacuum after the touch: HOT/prune locality - does it re-dirty untouched pages?
    hc -q -c "VACUUM mm_t" >/dev/null
    stage "11-vacuum3-after-touch"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "12-ckpt-after-vacuum3"
    hc -q -c "VACUUM (FREEZE) mm_t" >/dev/null
    stage "13-freeze"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "14-ckpt-after-freeze"
    # post-freeze idempotence control
    hc -q -c "VACUUM mm_t" >/dev/null
    stage "15-vacuum4-control"
    hc -q -c "CHECKPOINT" >/dev/null
    stage "16-ckpt-after-vacuum4"

    echo "# $am rep $rep"
    echo "# stages: stage | wal_bytes | io_writes | chk_writes | buf_pages | buf_dirty | vm_av | vm_af | vm_av_only"
    hc -At -f - <<'SQL'
SELECT stage, wal_bytes, io_writes, chk_writes, buf_pages, buf_dirty, vm_av, vm_af, vm_av_only FROM mm_report();
SQL
    echo "# io: stage | object | context | write_bytes_delta"
    hc -At -f - <<'SQL'
SELECT stage, object, context, write_bytes FROM mm_io_report();
SQL
    echo "# vm-transitions: stage | av_set | av_clear | af_set"
    hc -At -f - <<'SQL'
SELECT stage, av_set, av_clear, af_set FROM mm_vm_report();
SQL
    echo "# summary: stages | pages | rel_main_write_bytes | wal_bytes | chk_writes | flushes_per_page"
    hc -At -f - <<'SQL'
SELECT stages, pages, rel_main_wb, wal_bytes, chk_writes, round(flushes_per_page, 3) FROM mm_summary();
SQL
  done
done
echo "# done"
