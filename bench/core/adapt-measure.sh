#!/bin/sh
# Phase 7.3 driver: adaptive decay window vs fixed XID window through the same
# allocator and the same learned-stamp classifier.
#
#   wl-hotspot-1      parity check: without XID burn, adaptive must behave
#                     like the fixed window (estimator sees ~1 XID per update).
#   wl-hotspot-1-burn discrimination: 6x ops of XID burn between segments;
#                     fixed-window decay must die (stamps never reach the hot
#                     threshold, placement drifts cold) while adaptive must
#                     survive (window measured in update-time).
# Controls: stock heap:100/heap:90, reference classifier (refB, upper bound),
# randomized control (refC) on the burn workload.
#
# Env: STOCK_CONFIG, HEAPND_CONFIG, ROWS (200000), STEADY_OPS (20000),
#      REPS (3), OUT ($ROOT/build/results/adapt-raw), WL, PARITY_WINDOW (5000), BURN_WINDOW (4000).
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
STOCK_CONFIG=${STOCK_CONFIG:-$ROOT/build/install/stock/bin/pg_config}
HEAPND_CONFIG=${HEAPND_CONFIG:-$ROOT/build/install/heapnd/bin/pg_config}
ROWS=${ROWS:-200000}
STEADY_OPS=${STEADY_OPS:-20000}
REPS=${REPS:-3}
OUT=${OUT:-$ROOT/build/results/adapt-raw}
WL=${WL:-"wl-hotspot-1 wl-hotspot-1-burn"}
PARITY_WINDOW=${PARITY_WINDOW:-5000}
BURN_WINDOW=${BURN_WINDOW:-4000}

HOT=$((ROWS / 100))

mkdir -p "$OUT"
: > "$OUT/all.csv"
echo "# Phase 7.3 adaptive decay: rows=$ROWS ops=$STEADY_OPS reps=$REPS hot=$HOT out=$OUT"
echo "# workloads: $WL ; parity_window=$PARITY_WINDOW burn_window=$BURN_WINDOW"

runit() { # tag workload... ; env from caller's exported vars
  tag=$1; shift
  for w in "$@"; do
    RAW="$OUT/$w-$tag.csv"
    export RAW WL_MEASURE=1 REPS ROWS STEADY_OPS
    sh "$SD/workload.sh" "$w" > "$OUT/$w-$tag.log" 2>&1 || echo "# FAILED $w $tag (see log)"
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
  ( export PG_CONFIG=$STOCK_CONFIG TREATMENTS="heap:100 heap:90"
    WL_MEASURE=1; runit skip wl-hotspot-1 )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 \
           HEAPND_HOTPRED="id <= $HOT"
    runit refB-ff75 wl-hotspot-1 )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75 \
           HEAPND_DECAY=xid HEAPND_DECAY_WINDOW=$PARITY_WINDOW
    runit learned-fixed-ff75 wl-hotspot-1 )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75 \
           HEAPND_DECAY=adaptive HEAPND_DECAY_WINDOW=$PARITY_WINDOW
    runit learned-adapt-ff75 wl-hotspot-1 )
fi

if want wl-hotspot-1-burn; then
  ( export PG_CONFIG=$STOCK_CONFIG TREATMENTS="heap:100 heap:90"
    WL_MEASURE=1; runit skip wl-hotspot-1-burn )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 \
           HEAPND_HOTPRED="id <= $HOT"
    runit refB-ff75 wl-hotspot-1-burn )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND=1 HEAPND_HOT=$HOT HEAPND_HOT_FF=75 \
           HEAPND_GUC="-c heapnd.classifier=random -c heapnd.random_rows=$ROWS" \
           HEAPND_HOTPRED="((id * 2654435761::numeric) % $ROWS) < $HOT"
    runit refC-ff75 wl-hotspot-1-burn )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75 \
           HEAPND_DECAY=xid HEAPND_DECAY_WINDOW=$BURN_WINDOW
    runit learned-fixed-ff75 wl-hotspot-1-burn )
  ( export PG_CONFIG=$HEAPND_CONFIG TREATMENTS=heap:100 \
           HEAPND_STAMP=full HEAPND_HOT_FF=75 \
           HEAPND_DECAY=adaptive HEAPND_DECAY_WINDOW=$BURN_WINDOW
    runit learned-adapt-ff75 wl-hotspot-1-burn )
fi

echo "# all raw rows: $OUT/all.csv ; per-run logs: $OUT/*.log"
echo "# adapt driver done"
