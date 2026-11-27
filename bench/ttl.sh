#!/bin/sh
# Bloat vs SSD writes over repeated insert / expire / VACUUM cycles.
# Each cycle inserts 100k rows (~13 MB) and expires old rows so ~300k stay live (~40 MB).
#   mode=ttl     expire the OLDEST rows (log retention; whole pages become empty)
#   mode=random  expire a RANDOM 25% of all rows each cycle (holes scattered everywhere)
# Needs autovacuum=off (pg_stat_io is global) and a small shared_buffers.
# Usage: PGHOST=.. PGPORT=.. bench/ttl.sh [ttl|random] [cycles]
[ "${LOGAM_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set LOGAM_BENCH_UNSAFE=1 to confirm"; exit 2; }
MODE=${1:-ttl}; CYC=${2:-12}; DB=postgres
q() { psql -X -q -At -d "$DB" "$@"; }
# DEVICE=disk0 adds device-level MB written+read by the whole machine during the cycles (iostat), an
# indicative number only: it includes WAL, the OS and anything else running.
devmb() { [ -n "$DEVICE" ] && iostat -Id "$DEVICE" 2>/dev/null | tail -1 | awk '{print $3}'; }
q -c "CREATE EXTENSION IF NOT EXISTS logam" >/dev/null 2>&1
[ "$(q -c 'show autovacuum')" = on ] && echo "WARNING: autovacuum=on, numbers will be contaminated"
run() { # label am [guc settings]
  T=ttl_t
  q -c "DROP TABLE IF EXISTS $T" -c "CREATE TABLE $T (id bigint, payload text) USING $2" >/dev/null
  q -c "INSERT INTO $T SELECT g, repeat('x',100) FROM generate_series(1,300000) g" -c "CHECKPOINT" -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
  next=300001
  D0=$(devmb); T0=$(perl -MTime::HiRes=time -e 'printf "%.1f", time')
  for c in $(seq 1 $CYC); do
    if [ $MODE = ttl ]; then DEL="DELETE FROM $T WHERE id < $next - 300000 + 100000"; else DEL="DELETE FROM $T WHERE random() < 0.25"; fi
    # keep the live set near 300k: ttl removes oldest 100k; random removes ~25% (steady state ~400k live, noted below)
    q -c "$3" -c "INSERT INTO $T SELECT g, repeat('y',100) FROM generate_series($next, $next+99999) g" -c "$DEL" -c "VACUUM $T" >/dev/null
    next=$((next+100000))
  done
  q -c "CHECKPOINT" -c "SELECT pg_stat_force_next_flush()" >/dev/null
  T1=$(perl -MTime::HiRes=time -e 'printf "%.1f", time'); sleep 2; D1=$(devmb)
  [ -n "$DEVICE" ] && DEVOUT="  device=$(echo "$D1 - $D0" | bc | cut -d. -f1) MB" || DEVOUT=""
  printf '  [%ss wall]\n' "$(echo "$T1 - $T0" | bc)" >/dev/null
  WR=$(q -c "SELECT round(COALESCE(sum(write_bytes),0)/1048576.0) FROM pg_stat_io WHERE object='relation'")
  EX=$(q -c "SELECT round(COALESCE(sum(extend_bytes),0)/1048576.0) FROM pg_stat_io WHERE object='relation'")
  # pg_stat_io counts file extension (extends) separately from writes; an AM that grows the file
  # (append-only) and one that reuses space differ exactly there, so show both and the total.
  printf '%-34s table=%4s MB  live=%7s rows  written=%4s MB + extended=%4s MB = %4s MB  (%s MB/cycle)\n' "$1" \
    "$(q -c "SELECT round(pg_relation_size('$T')/1048576.0)")" "$(q -c "SELECT count(*) FROM $T")" \
    "$WR" "$EX" "$((WR + EX))" "$(( (WR + EX) / CYC ))"
  [ -n "$DEVOUT" ] && echo "                                     $DEVOUT"
}
echo "== mode=$MODE, $CYC cycles, shared_buffers=$(q -c 'show shared_buffers') =="
# VARIANTS=fallback: only heap and the fsm_fallback variant (for checking that fallback behaves like heap)
if [ "${VARIANTS:-all}" = fallback ]; then
run "heap"                                  heap  "SELECT 1"
run "logam run off + fsm_fallback"          logam "SET logam.recycle_run_pages = 0; SET logam.fsm_fallback = on"
run "logam run=32 + fsm_fallback"           logam "SET logam.fsm_fallback = on"
run "logam run=8 + sparse>=50% + fallback"  logam "SET logam.recycle_run_pages = 8; SET logam.reuse_min_free_pct = 50; SET logam.fsm_fallback = on"
exit 0
fi
# GRID=1: sweep the recycling parameters (run length x sparse reuse) and the optional behaviours
if [ "${GRID:-0}" = 1 ]; then
run "heap"                                  heap  "SELECT 1"
run "logam append-only (run off)"           logam "SET logam.recycle_run_pages = 0"
for r in 4 8 16 32; do
run "logam run=$r"                          logam "SET logam.recycle_run_pages = $r"
done
for p in 50 70 90; do
run "logam run=32 + sparse>=$p%"            logam "SET logam.reuse_min_free_pct = $p"
done
run "logam run=8 + sparse>=50%"             logam "SET logam.recycle_run_pages = 8; SET logam.reuse_min_free_pct = 50"
run "logam run off + fsm_fallback"          logam "SET logam.recycle_run_pages = 0; SET logam.fsm_fallback = on"
run "logam run=32 + align_ranges"           logam "SET logam.align_ranges = on"
exit 0
fi
# VARIANTS=all (default) or VARIANTS=sparse to skip the first three; ORDER=rev runs recycling, append-only, heap
if [ "${ORDER:-fwd}" = rev ]; then
run "logam recycling (default)"         logam "SELECT 1"
run "logam append-only (recycle off)"   logam "SET logam.recycle_run_pages = 0"
run "heap"                              heap  "SELECT 1"
exit 0
fi
if [ "${VARIANTS:-all}" = all ]; then
run "heap"                              heap  "SELECT 1"
run "logam append-only (recycle off)"   logam "SET logam.recycle_run_pages = 0"
run "logam recycling (default)"         logam "SELECT 1"
fi
run "logam + sparse reuse >= 50% empty" logam "SET logam.reuse_min_free_pct = 50"
run "logam + sparse reuse >= 70% empty" logam "SET logam.reuse_min_free_pct = 70"
