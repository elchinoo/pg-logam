#!/bin/sh
# Phase 3 driver (plan-04 section 10.4): classifier comparison through the same
# experimental allocator.  For each workload:
#   stock    stock PG19 build, heap:100 and heap:90 baselines
#   refB-*   reference classifier (future-knowing; "Reference B" update-time),
#            fillfactor sweep on wl-hotspot-1
#   refC-*   randomized control ("Reference C"): deterministic hash subset with
#            the same row-level hot budget, independent of future activity
#   learned-* two-bit lineage stamps (heapnd.stamp_mode=full), ff sweep on
#            wl-hotspot-1
# Writes one raw CSV per workload x treatment-tag to $OUT plus one merged
# per-rep file $OUT/all.csv; medians are computed by feas-04 analysis.
#
# Env: STOCK_CONFIG, HEAPND_CONFIG, ROWS (200000), STEADY_OPS (20000),
#      REPS (3), OUT ($ROOT/build/results/classify-raw), WL (default: the three Phase 3
#      workloads), SWEEP (default "95 85 75 65 50"; wl-hotspot-1 only), BASELINES.
set -eu
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
STOCK_CONFIG=${STOCK_CONFIG:-$ROOT/build/install/stock/bin/pg_config}
HEAPND_CONFIG=${HEAPND_CONFIG:-$ROOT/build/install/heapnd/bin/pg_config}
ROWS=${ROWS:-200000}
STEADY_OPS=${STEADY_OPS:-20000}
REPS=${REPS:-3}
OUT=${OUT:-$ROOT/build/results/classify-raw}
WL=${WL:-"wl-hotspot-1 wl-upd-uni wl-hotspot-moving"}
SWEEP=${SWEEP:-"95 85 75 65 50"}
BASELINES=${BASELINES:-"heap:100 heap:90"}

HOT=$((ROWS / 100))   # wl-hotspot-1 hotspot size (workload uses count(*)/100)
SEG=$((ROWS / 8))     # wl-hotspot-moving segment size (workload uses count(*)/8)

mkdir -p "$OUT"
: > "$OUT/all.csv"
echo "# Phase 3 classifier comparison: rows=$ROWS ops=$STEADY_OPS reps=$REPS hot=$HOT seg=$SEG out=$OUT"
echo "# workloads: $WL ; sweep: $SWEEP ; stock: $BASELINES"

runit() { # tag workload... ; env from caller's exported vars; tag "skip" keeps raw labels
  tag=$1; shift
  for w in "$@"; do
    RAW="$OUT/$w-$tag.csv"
    export RAW WL_MEASURE=1 WL_REQUIRE_UPDATES=1 REPS ROWS STEADY_OPS
    sh "$SD/workload.sh" "$w" > "$OUT/$w-$tag.log" 2>&1 || { echo "# FAILED $w $tag (see log)" >&2; exit 1; }
    if [ "$tag" = skip ]; then
      tail -n +2 "$RAW" >> "$OUT/all.csv"
    else
      tail -n +2 "$RAW" | sed "s/^$w|heap:100|/$w|$tag|/" >> "$OUT/all.csv"
    fi
    echo "# done $w $tag ($(date +%T))"
  done
}

want() { case " $WL " in *" $1 "*) return 0;; *) return 1;; esac; }

if want wl-hotspot-1; then
  ( export PG_CONFIG=$STOCK_CONFIG TREATMENTS="$BASELINES"
    WL_MEASURE=1; runit skip wl-hotspot-1 )
  for ff in $SWEEP; do
    ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
             HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=$ff \
             HEAPND_HOTPRED="id <= $HOT"
      runit refB-ff$ff wl-hotspot-1 )
  done
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 \
           HEAPND_GUC="-c heapnd.classifier=random -c heapnd.random_rows=$ROWS" \
           HEAPND_HOTPRED="((id * 2654435761::numeric) % $ROWS) < $HOT"
    runit refC-ff75 wl-hotspot-1 )
  for ff in $SWEEP; do
    ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
             HEAPND_STAMP=full HEAPND_HOT_FF=$ff
      runit learned-ff$ff wl-hotspot-1 )
  done
fi

if want wl-upd-uni; then
  ( export PG_CONFIG=$STOCK_CONFIG TREATMENTS="$BASELINES"
    WL_MEASURE=1; runit skip wl-upd-uni )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 HEAPND_HOTPRED="id <= $HOT"
    runit refB-ff75 wl-upd-uni )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 \
           HEAPND_GUC="-c heapnd.classifier=random -c heapnd.random_rows=$ROWS" \
           HEAPND_HOTPRED="((id * 2654435761::numeric) % $ROWS) < $HOT"
    runit refC-ff75 wl-upd-uni )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75
    runit learned-ff75 wl-upd-uni )
fi

if want wl-hotspot-moving; then
  # refB starts all-cold (HEAPND_HOT=0); the workload SETs the segment range
  # per segment (zero-lag reference).  refC's row budget = one segment.
  ( export PG_CONFIG=$STOCK_CONFIG TREATMENTS="$BASELINES"
    WL_MEASURE=1; runit skip wl-hotspot-moving )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=0 HEAPND_HOT_FF=75
    runit refB-ff75 wl-hotspot-moving )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$SEG HEAPND_HOT_FF=75 \
           HEAPND_GUC="-c heapnd.classifier=random -c heapnd.random_rows=$ROWS"
    runit refC-ff75 wl-hotspot-moving )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75
    runit learned-ff75 wl-hotspot-moving )
fi

echo "# all raw rows: $OUT/all.csv ; per-run logs: $OUT/*.log"
echo "# classify driver done"
