#!/bin/sh
# Ideal-classifier experiment driver (Phase 1): run the same workloads against
# (a) the stock PG 19 build with heap:100 and heap:90 baselines, and (b) the
# patched ideal-classifier build with ideal.enabled=true, then print both
# summaries.  Answers the Phase 1 gate question: does perfect lifetime-aware
# placement (a research allocator with an ideal, future-knowing classifier)
# reduce host writes / improve HOT behavior / improve concentration?
#
# Env: STOCK_CONFIG, IDEAL_CONFIG (pg_config paths of the two builds),
#      IDEAL_HOT (1000), ROWS, STEADY_OPS, REPS, WL (workload list).
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
STOCK_CONFIG=${STOCK_CONFIG:-/proj/pgsql/install/19.0/bin/pg_config}
IDEAL_CONFIG=${IDEAL_CONFIG:-/proj/pgsql/install/19.0-oracle/bin/pg_config}
IDEAL_HOT=${IDEAL_HOT:-1000}
WL=${WL:-wl-hotspot-1 wl-upd-uni wl-upd-idx}

echo "# === stock build: heap:100 and heap:90 baselines ==="
PG_CONFIG=$STOCK_CONFIG TREATMENTS="heap:100 heap:90" sh "$SD/workload.sh" $WL 2>/dev/null | grep -E '^wl-|^# summary'

echo "# === ideal build: ideal.enabled=true hot_threshold=$IDEAL_HOT ==="
IDEAL=1 IDEAL_HOT=$IDEAL_HOT WL_MEASURE=1 PG_CONFIG=$IDEAL_CONFIG TREATMENTS="heap:100" sh "$SD/workload.sh" $WL 2>/dev/null | grep -E '^wl-|^# summary|^#   '
echo "# ideal driver done"
