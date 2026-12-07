#!/bin/sh
# Reference-classifier experiment driver (Phase 1): run the same workloads against
# (a) the stock PG 19 build with heap:100 and heap:90 baselines, and (b) the
# patched reference-classifier build with heapnd.enabled=true, then print both
# summaries.  Answers the Phase 1 gate question: does perfect lifetime-aware
# placement (a research allocator with a reference, future-knowing classifier)
# reduce host writes / improve HOT behavior / improve concentration?
#
# Env: STOCK_CONFIG, HEAPND_CONFIG (pg_config paths of the two builds),
#      HEAPND_HOT (1000), ROWS, STEADY_OPS, REPS, WL (workload list).
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
STOCK_CONFIG=${STOCK_CONFIG:-$ROOT/build/install/stock/bin/pg_config}
HEAPND_CONFIG=${HEAPND_CONFIG:-$ROOT/build/install/heapnd/bin/pg_config}
HEAPND_HOT=${HEAPND_HOT:-1000}
WL=${WL:-wl-hotspot-1 wl-upd-uni wl-upd-idx}

echo "# === stock build: heap:100 and heap:90 baselines ==="
PG_CONFIG=$STOCK_CONFIG TREATMENTS="heap:100 heap:90" sh "$SD/workload.sh" $WL 2>/dev/null | grep -E '^wl-|^# summary'

echo "# === HeapND build: heapnd.enabled=true hot_threshold=$HEAPND_HOT ==="
HEAPND=1 HEAPND_HOT=$HEAPND_HOT WL_MEASURE=1 PG_CONFIG=$HEAPND_CONFIG TREATMENTS="heap:100" sh "$SD/workload.sh" $WL 2>/dev/null | grep -E '^wl-|^# summary|^#   '
echo "# reference driver done"
