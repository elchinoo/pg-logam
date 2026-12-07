#!/bin/sh
# test/core/diff-test.sh -- Phase 6 differential logical testing + structural
# verification (plan-04 Gate A: "no unexplained mismatches", F15).
#
# Runs the same seeded workloads on the stock PG19 build and the research
# build (heapnd.stamp_mode='full') and asserts identical logical
# fingerprints (row count + ordered full-row hashes), and a clean
# heapnd_verify_heap() result on the research build.
#
# Env: STOCK_BIN ($ROOT/build/install/stock/bin),
#      HEAPND_BIN ($ROOT/build/install/heapnd/bin), ROWS (50000),
#      OPS (10000), OUT ($ROOT/build/results/diff-test).
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
STOCK_BIN=${STOCK_BIN:-$ROOT/build/install/stock/bin}
HEAPND_BIN=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
ROWS=${ROWS:-50000}
OPS=${OPS:-10000}
OUT=${OUT:-$ROOT/build/results/diff-test}
WL=${WL:-"wl-insert wl-upd-uni wl-upd-idx wl-hotspot-1 wl-hotspot-moving wl-bulk wl-queue"}
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WORKLOAD_DIR=${WORKLOAD_DIR:-"$SD/../../bench/workloads"}
mkdir -p "$OUT"
PASS=0; FAIL=0

pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }

fp_sql() {
  cat <<'EOF'
SELECT md5(string_agg(md5(to_jsonb(wt)::text), '' ORDER BY id)), count(*) FROM wt
EOF
}

run_build() ( # bindir port tag gucs outfile
  set -e
  BIN=$1; PORT=$2; TAG=$3; GUC=$4; OUTF=$5
  D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-diff.XXXXXX")
  trap '"$BIN/pg_ctl" -D "$D/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1 || :; rm -rf "$D"' EXIT
  "$BIN/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null
  "$BIN/pg_ctl" -D "$D/pgdata" -l "$D/postmaster.log" -o "-p $PORT -k $D -c listen_addresses='' -c autovacuum=off -c shared_buffers=128MB $GUC" -w -t 60 start >/dev/null
  sql() { "$BIN/psql" -XAtq -v ON_ERROR_STOP=1 -h "$D" -p "$PORT" -U postgres -d postgres "$@"; }
  sql -f "$SD/../../bench/core/wa.sql" >/dev/null
  sql -c "CREATE EXTENSION heapnd" >/dev/null
  for w in $WL; do
    if [ ! -f "$WORKLOAD_DIR/$w.sql" ]; then
      echo "No fixture $WORKLOAD_DIR/$w.sql" >&2
      exit 2
    fi
    sql -c "DROP TABLE IF EXISTS wt" >/dev/null
    sql -f "$WORKLOAD_DIR/$w.sql" >/dev/null
    sql -c "SELECT wl_pre('heap', 100, $ROWS, 200)" >/dev/null
    sql -c "SELECT setseed(0.123456789); SELECT wl_ramp($((OPS / 5)), 200)" >/dev/null
    sql -c "SELECT setseed(0.123456789); SELECT wl_steady($OPS, 200)" >/dev/null
    FP=$(sql -c "$(fp_sql)")
    VH=skip
    if [ "$TAG" = heapnd ]; then
      VH=$(sql -c "SELECT bool_and(status = 'ok') FROM heapnd_verify_heap('wt'::regclass)")
    fi
    echo "$TAG|$w|$FP|$VH" >> "$OUTF"
    echo "# $TAG $w fp=$FP vh=$VH"
  done
)

RAW=$OUT/raw.csv; : > "$RAW"
run_build "$STOCK_BIN" 55455 stock "" "$RAW"
run_build "$HEAPND_BIN" 55456 heapnd "-c heapnd.stamp_mode='full'" "$RAW"

echo "# == differential comparison =="
RC=0
python3 "$SD/diff-report.py" "$RAW" || RC=$?
[ "$RC" -eq 0 ] && pass "differential: fingerprints identical, verify_heap clean"
[ "$RC" -ne 0 ] && fail "differential: mismatch or verification failure"
echo "# raw: $RAW"
[ "$FAIL" -eq 0 ]
