#!/bin/sh
# bench/core/fdp-characterize.sh -- FDP-1: PostgreSQL file-level write
# characterization on the STOCK build (ordinary PostgreSQL).  For each
# workload, staged protocol pre -> checkpoint -> ramp -> checkpoint ->
# snap(1) -> steady -> snap(2) -> checkpoint -> snap(3), capturing:
#   - WAL bytes (LSN diff, steady and drain)
#   - pg_stat_io deltas per (object, backend_type): writes/bytes/extends/fsyncs
#   - sysfs sector delta (host device truth)
# and prints a per-workload composition report feeding the P2/P3/P4
# placement policies.
#
# Env: PG_CONFIG (stock build, default $ROOT/build/install/stock/bin/pg_config),
#      ROWS (200000), STEADY_OPS (20000), SORT_OPS (20), OUT ($ROOT/build/results/fdp-char),
#      WL (default all eight).
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WORKLOAD_DIR=${WORKLOAD_DIR:-"$SD/../workloads"}
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PG_CONFIG=${PG_CONFIG:-$ROOT/build/install/stock/bin/pg_config}
. "$SD/../harness.sh"
ROWS=${ROWS:-200000}
STEADY_OPS=${STEADY_OPS:-20000}
SORT_OPS=${SORT_OPS:-20}
OUT=${OUT:-$ROOT/build/results/fdp-char}
WL=${WL:-"wl-insert wl-upd-uni wl-upd-idx wl-hotspot-1 wl-hotspot-moving wl-bulk wl-queue wl-sort"}
mkdir -p "$OUT"

HC_DIR=${HC_DIR:-$(mktemp -d /tmp/fdp-c1.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT
echo "# FDP-1 characterization: rows=$ROWS steady=$STEADY_OPS sort_ops=$SORT_OPS out=$OUT"
hc_setup "$HC_DIR" "off" ""
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null

RAW="$OUT/all.csv"
: > "$RAW"
hdr="workload|phase|wal_bytes|obj|backend|writes|write_bytes|extends|extend_bytes|fsyncs"
echo "$hdr" > "$OUT/split.csv"

for w in $WL; do
  [ -f "$WORKLOAD_DIR/$w.sql" ] || { echo "# no fixture $WORKLOAD_DIR/$w.sql"; continue; }
  OPS=$STEADY_OPS; [ "$w" = wl-sort ] && OPS=$SORT_OPS
  hc -q -c "DROP TABLE IF EXISTS wt; DROP SCHEMA IF EXISTS wa CASCADE" >/dev/null 2>&1
  hc -q -f "$SD/wa.sql" >/dev/null
  hc -q -f "$WORKLOAD_DIR/$w.sql" >/dev/null
  hc -q -c "SELECT wl_pre('heap', 100, $ROWS, 200)" >/dev/null
  hc -q -c "CHECKPOINT" >/dev/null
  hc -q -c "SELECT wl_ramp($((OPS / 5)), 200)" >/dev/null
  hc -q -c "CHECKPOINT" >/dev/null
  S1=$(hc_sectors "$HC_DIR")
  hc -q -c "SELECT wa.take(1, ARRAY['wt'])" >/dev/null
  hc -q -c "SELECT wl_steady($OPS, 200)" >/dev/null
  hc -q -c "SELECT wa.take(2, ARRAY['wt'])" >/dev/null
  S2=$(hc_sectors "$HC_DIR")
  hc -q -c "CHECKPOINT" >/dev/null
  hc -q -c "SELECT wa.take(3, ARRAY['wt'])" >/dev/null
  S3=$(hc_sectors "$HC_DIR")

  WALS=$(hc -At -c "SELECT wal_bytes FROM wa.globals(1, 2)")
  WALD=$(hc -At -c "SELECT wal_bytes FROM wa.globals(2, 3)")
  TB=$(hc -At -c "SELECT temp_bytes FROM wa.globals(1, 2)")
  SECD=$([ "$S1" -ge 0 ] && [ "$S2" -ge 0 ] && echo $((S2 - S1)) || echo -1)
  SECDR=$([ "$S2" -ge 0 ] && [ "$S3" -ge 0 ] && echo $((S3 - S2)) || echo -1)
  echo "$w|steady|$WALS|$TB||||||$SECD" >> "$RAW"
  echo "$w|drain|$WALD||||||||$SECDR" >> "$RAW"
  hc -At -c "SELECT 'steady', object, backend_type, context, writes, write_bytes, extends, extend_bytes, fsyncs FROM wa.iosplit(1, 2)" \
    | sed "s/^/$w|/" >> "$OUT/split.csv"
  hc -At -c "SELECT 'drain', object, backend_type, context, writes, write_bytes, extends, extend_bytes, fsyncs FROM wa.iosplit(2, 3)" \
    | sed "s/^/$w|/" >> "$OUT/split.csv"
  echo "# done $w ($(date +%T))"
done

echo "# == per-workload composition (steady phase) =="
python3 "$SD/fdp-report.py" "$OUT/all.csv" "$OUT/split.csv" "$OUT"
echo "# characterize done"
