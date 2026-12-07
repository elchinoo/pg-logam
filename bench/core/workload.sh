#!/bin/sh
# Staged benchmark runner (Phase 0B foundation).  For each workload x treatment x rep:
#   wl_pre -> CHECKPOINT -> wl_ramp -> CHECKPOINT -> wa.take(1) -> wl_steady ->
#   wa.take(2) -> CHECKPOINT -> wa.take(3) -> wl_debt
# Steady metrics = snapshots 2-1; drain metrics = snapshots 3-2; debt measured last.
# Prints one raw row per rep and a median summary per workload x treatment.
#
# Usage: PG_CONFIG=.. bench/core/workload.sh [wl-insert|wl-upd-uni|wl-upd-idx|wl-hotspot-1|
#                                        wl-hotspot-moving|wl-bulk|wl-queue]...
# Env: REPS (3), ROWS (200000), STEADY_OPS (20000), PAYLOAD (200), TREATMENTS,
#      SHARED_BUFFERS (128MB), HC_DIR (mktemp dir), AUTOVACUUM (off), RAW (/dev/stdout).
#      HEAPND=1        reference/random classifier: HEAPND_HOT, HEAPND_HOT_FF,
#                      HEAPND_COLD_FF, HEAPND_BATCH, HEAPND_GUC (extra -c args)
#      HEAPND_STAMP=full|observation   learned stamp classifier: HEAPND_STAMP_HOT,
#                      HEAPND_DECAY, HEAPND_DECAY_WINDOW, plus the fillfactor/batch vars
#      WL_MEASURE=1    print per-rep placement stats: HEAPND_HOTPRED (SQL hot
#                      predicate) for classifier runs, live-tuple stamp purity
#                      (pageinspect) for stamp runs.
set -eu
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WORKLOAD_DIR=${WORKLOAD_DIR:-"$SD/../workloads"}
. "$SD/../harness.sh"

ROWS=${ROWS:-200000}
STEADY_OPS=${STEADY_OPS:-20000}
PAYLOAD=${PAYLOAD:-200}
AUTOVAC=${AUTOVACUUM:-off}
TREATMENTS=${TREATMENTS:-"heap:100 heap:90 heapnd:100"}
WL=${*:-$(cd "$WORKLOAD_DIR" && ls wl-*.sql | sed 's/\.sql$//')}
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-0b.XXXXXX)}
RAW_USERSET=1; [ -z "${RAW:-}" ] && { RAW=$(mktemp /tmp/heapnd-wl-raw.XXXXXX); RAW_USERSET=; }
RAW=${RAW}
trap 'hc_teardown; rm -rf "$HC_DIR"; [ -n "$RAW_USERSET" ] || rm -f "$RAW"' EXIT

echo "# 0B staged runner: workloads=[$WL] treatments=[$TREATMENTS] reps=$REPS"
echo "# rows=$ROWS steady_ops=$STEADY_OPS payload=$PAYLOAD sb=$SHARED_BUFFERS autovacuum=$AUTOVAC dir=$HC_DIR"
[ -n "${HEAPND:-}" ] && echo "# reference: enabled hot_threshold=${HEAPND_HOT:-0} hot_ff=${HEAPND_HOT_FF:-75} cold_ff=${HEAPND_COLD_FF:-100} batch=${HEAPND_BATCH:-32} guc=${HEAPND_GUC:-}"
[ -n "${HEAPND_STAMP:-}" ] && echo "# stamp: mode=${HEAPND_STAMP} stamp_hot=${HEAPND_STAMP_HOT:-2} decay=${HEAPND_DECAY:-xid}/${HEAPND_DECAY_WINDOW:-100000} hot_ff=${HEAPND_HOT_FF:-75} cold_ff=${HEAPND_COLD_FF:-100} batch=${HEAPND_BATCH:-32}"

EXTRA=
if [ "${HEAPND:-0}" = 1 ]; then
  EXTRA="-c heapnd.enabled=true -c heapnd.hot_threshold=${HEAPND_HOT:-0} -c heapnd.hot_fillfactor=${HEAPND_HOT_FF:-75} -c heapnd.cold_fillfactor=${HEAPND_COLD_FF:-100} -c heapnd.batch_pages=${HEAPND_BATCH:-32}"
fi
if [ "${HEAPND_STAMP:-off}" != off ]; then
  EXTRA="$EXTRA -c heapnd.stamp_mode=${HEAPND_STAMP} -c heapnd.stamp_hot_threshold=${HEAPND_STAMP_HOT:-2} -c heapnd.decay_mode=${HEAPND_DECAY:-xid} -c heapnd.decay_window=${HEAPND_DECAY_WINDOW:-100000} -c heapnd.hot_fillfactor=${HEAPND_HOT_FF:-75} -c heapnd.cold_fillfactor=${HEAPND_COLD_FF:-100} -c heapnd.batch_pages=${HEAPND_BATCH:-32}"
fi
EXTRA="$EXTRA ${HEAPND_GUC:-}"
hc_setup "$HC_DIR" "$AUTOVAC" "$EXTRA"
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -c "CREATE EXTENSION heapnd" >/dev/null 2>&1 || true
hc -c "CREATE EXTENSION IF NOT EXISTS pg_visibility" >/dev/null 2>&1 || true
HAVE_PGV=$(hc -At -c "SELECT to_regproc('pg_visibility') IS NOT NULL" 2>/dev/null || echo f)
hc -c "CREATE EXTENSION IF NOT EXISTS pageinspect" >/dev/null 2>&1 || true
HAVE_PGI=$(hc -At -c "SELECT to_regproc('heap_page_items') IS NOT NULL" 2>/dev/null || echo f)

hdr="workload|treatment|rep|ops|logical_bytes|avg_row_bytes|wal_steady|writes_steady|wb_bytes_steady|sectors_steady|wal_drain|writes_drain|sectors_drain|ins|upd|del|hot|newpage|dead_delta|rel_bytes|vm_av|vm_af"
echo "$hdr" > "$RAW"

for w in $WL; do
  [ -f "$WORKLOAD_DIR/$w.sql" ] || { echo "no fixture $WORKLOAD_DIR/$w.sql"; exit 2; }
  for tr in $TREATMENTS; do
    AM=${tr%%:*}; FF=${tr##*:}
    for rep in $(seq 1 "$REPS"); do
      hc -q -c "DROP TABLE IF EXISTS wt; DROP SCHEMA IF EXISTS wa CASCADE" >/dev/null 2>&1
      hc -q -f "$SD/wa.sql" >/dev/null
      hc -q -f "$WORKLOAD_DIR/$w.sql" >/dev/null
      hc -q -c "SELECT wl_pre('$AM', $FF, $ROWS, $PAYLOAD)" >/dev/null
      hc -q -c "CHECKPOINT" >/dev/null
      hc -v ON_ERROR_STOP=1 -q -c "SELECT setseed(-(($rep % 10000 + 1) / 10001.0)); SELECT wl_ramp($((STEADY_OPS / 5)), $PAYLOAD)" >/dev/null
      hc -q -c "CHECKPOINT" >/dev/null
      S1=$(hc_sectors "$HC_DIR")
      hc -q -c "SELECT wa.take(1, ARRAY['wt'])" >/dev/null
      hc -v ON_ERROR_STOP=1 -q -c "SELECT setseed(($rep % 10000 + 1) / 10001.0); SELECT wl_steady($STEADY_OPS, $PAYLOAD)" >/dev/null
      hc -q -c "SELECT wa.take(2, ARRAY['wt'])" >/dev/null
      S2=$(hc_sectors "$HC_DIR")
      hc -q -c "CHECKPOINT" >/dev/null
      hc -q -c "SELECT wa.take(3, ARRAY['wt'])" >/dev/null
      S3=$(hc_sectors "$HC_DIR")

      row=$(hc -At -c "SELECT wal_bytes, reads, read_bytes, writes, write_bytes, fsyncs, chk_writes FROM wa.globals(1, 2)")
      oldIFS=$IFS; IFS='|'; set -- $row; IFS=$oldIFS; WAL1=${1:-0}; WR1=${4:-0}; WB1=${5:-0}
      row=$(hc -At -c "SELECT wal_bytes, reads, read_bytes, writes, write_bytes, fsyncs, chk_writes FROM wa.globals(2, 3)")
      oldIFS=$IFS; IFS='|'; set -- $row; IFS=$oldIFS; WAL2=${1:-0}; WR2=${4:-0}
      row=$(hc -At -c "SELECT ins, upd, del, hot, newpage, live_delta, dead_delta FROM wa.tuples(1, 2) WHERE relname = 'wt'")
      oldIFS=$IFS; IFS='|'; set -- $row; IFS=$oldIFS; INS=${1:-0}; UPD=${2:-0}; DEL=${3:-0}; HOT=${4:-0}; NP=${5:-0}; DED=${7:-0}
      ARB=$(hc_q "SELECT pg_relation_size('wt') / GREATEST((SELECT count(*) FROM wt), 1)")
      RELB=$(hc_q "SELECT pg_relation_size('wt')")
      if [ "$HAVE_PGV" = t ]; then
        VMAV=$(hc_q "SELECT count(*) FROM pg_visibility('wt') WHERE all_visible")
        VMAF=$(hc_q "SELECT count(*) FROM pg_visibility('wt') WHERE all_frozen")
      else VMAV=-1; VMAF=-1; fi
      if [ "$S1" -ge 0 ] && [ "$S2" -ge 0 ]; then SSEC=$((S2 - S1)); else SSEC=-1; fi
      if [ "$S2" -ge 0 ] && [ "$S3" -ge 0 ]; then SSEC3=$((S3 - S2)); else SSEC3=-1; fi
      OPS=$STEADY_OPS; case $w in wl-bulk) OPS=$((ROWS * 4));; wl-queue) OPS=$((STEADY_OPS * 2));; esac
      if [ "${WL_REQUIRE_UPDATES:-0}" = 1 ] && [ "$UPD" -ne "$OPS" ]; then
        echo "$w $tr rep $rep: expected $OPS updates, observed $UPD" >&2
        exit 1
      fi
      LBYTES=$((OPS * PAYLOAD))
      echo "$w|$tr|$rep|$OPS|$LBYTES|$ARB|$WAL1|$WR1|$WB1|$SSEC|$WAL2|$WR2|$SSEC3|$INS|$UPD|$DEL|$HOT|$NP|$DED|$RELB|$VMAV|$VMAF" >> "$RAW"
      if [ "${WL_MEASURE:-0}" = 1 ]; then
        if [ -n "${HEAPND_HOTPRED:-}" ]; then
          echo "# concentration $w $tr rep$rep"
          hc -At -c "SELECT (${HEAPND_HOTPRED}) AS hot, count(DISTINCT substring(ctid::text from '^\((\d+),')::int) AS blocks, count(*) AS rows FROM wt GROUP BY 1 ORDER BY 1" 2>/dev/null | sed 's/^/#   /'
        fi
        if [ "${HEAPND_STAMP:-off}" != off ] && [ "${HAVE_PGI:-f}" = t ]; then
          echo "# stamp-purity $w $tr rep$rep"
          hc -At -c "WITH items AS (SELECT g AS blk, (row_number() OVER (PARTITION BY g))::int AS off, ((h.t_infomask2 & 6144) >> 11) AS stamp FROM generate_series(0, pg_relation_size('wt')/8192 - 1) g, LATERAL heap_page_items(get_raw_page('wt', g::int)) h), live AS (SELECT substring(ctid::text from '^\((\d+),')::int AS blk, substring(ctid::text from ',(\d+)\)\$')::int AS off FROM wt), j AS (SELECT live.blk, items.stamp >= ${HEAPND_STAMP_HOT:-2} AS hot FROM live JOIN items ON items.blk = live.blk AND items.off = live.off) SELECT count(DISTINCT blk) AS live_blocks, count(DISTINCT blk) FILTER (WHERE hot) AS blocks_with_hot, count(DISTINCT blk) FILTER (WHERE NOT hot) AS blocks_with_cold, count(*) FILTER (WHERE hot) AS hot_rows, count(*) AS live_rows FROM j" 2>/dev/null | sed 's/^/#   /'
        fi
      fi
    done
  done
done

echo "# summary (median of $REPS reps; per-op values = totals / ops)"
printf "%-18s %-10s %10s %12s %12s %12s %12s %12s %10s %8s %10s\n" \
  workload treatment logical_KB WAL_B/op writes/op sect_B/op WALdrain_B sectdrain_B avgrow_B hot_ratio newpage/op
for w in $WL; do
  for tr in $TREATMENTS; do
    grep "^$w|$tr|" "$RAW" | awk -F'|' -v w="$w" -v t="$tr" '
      { n++;
        lb += $5; arb += $6; wal += $7; wr += $8; wbb += $9; sec += $10;
        wal2 += $11; wr2 += $12; sec2 += $13; hot += $17; upd += $15; np += $18; ops += $4; }
      END { if (n) printf "%-18s %-10s %10d %12d %12d %12d %12d %12d %10d %8.2f %10.2f\n",
               w, t, lb/n/1024, wal/ops, wr/ops, sec/ops*512, wal2/n, sec2/n*512, arb/n,
               (upd ? hot/upd : 0), np/ops; }'
  done
done
echo "# done"
