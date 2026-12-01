#!/bin/sh
# bench/diff-test.sh -- Phase 6 differential logical testing + structural
# verification (plan-04 Gate A: "no unexplained mismatches", F15).
#
# Runs the same seeded workloads on the stock PG19 build and the research
# build (heapnd.stamp_mode='full') and asserts identical logical
# fingerprints (row count + ordered id/payload hash), and a clean
# heapnd_verify_heap() result on the research build.
#
# Env: STOCK_BIN (/proj/pgsql/install/19.0/bin),
#      HEAPND_BIN (/proj/pgsql/install/19.0-heapnd/bin), ROWS (50000),
#      OPS (10000), OUT (/tmp/diff-test).
set -u
STOCK_BIN=${STOCK_BIN:-/proj/pgsql/install/19.0/bin}
HEAPND_BIN=${HEAPND_BIN:-/proj/pgsql/install/19.0-heapnd/bin}
ROWS=${ROWS:-50000}
OPS=${OPS:-10000}
OUT=${OUT:-/tmp/diff-test}
WL=${WL:-"wl-insert wl-upd-uni wl-hotspot-1 wl-bulk wl-queue"}
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$OUT"
PASS=0; FAIL=0

pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }

fp_sql() {
  cat <<'EOF'
SELECT md5(string_agg(md5(id::text || '|' || md5(payload)), '' ORDER BY id)), count(*) FROM wt
EOF
}

run_build() { # bindir port tag gucs outfile
  BIN=$1; PORT=$2; TAG=$3; GUC=$4; OUTF=$5
  D=$(mktemp -d /tmp/diff-one.XXXXXX)
  "$BIN/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$BIN/pg_ctl" -D "$D/pgdata" -l "$D/postmaster.log" -o "-p $PORT -k /tmp -c listen_addresses='' -c autovacuum=off -c shared_buffers=128MB $GUC" -w -t 60 start >/dev/null 2>&1 || { echo "start failed for $TAG"; exit 2; }
  PSQL="$BIN/psql -h /tmp -p $PORT -U postgres -d postgres -At -q"
  $PSQL -f "$SD/wa.sql" >/dev/null 2>&1
  $PSQL -c "CREATE EXTENSION heapnd" >/dev/null 2>&1 || true
  VH_AVAILABLE=$($PSQL -At -c "SELECT to_regproc('heapnd_verify_heap') IS NOT NULL" 2>/dev/null || echo f)
  for w in $WL; do
    [ -f "$SD/$w.sql" ] || continue
    $PSQL -c "DROP TABLE IF EXISTS wt" >/dev/null 2>&1
    $PSQL -f "$SD/$w.sql" >/dev/null 2>&1
    $PSQL -c "SELECT wl_pre('heap', 100, $ROWS, 200)" >/dev/null
    $PSQL -c "SELECT setseed(0.123456789); SELECT wl_ramp($((OPS / 5)), 200)" >/dev/null
    $PSQL -c "SELECT setseed(0.123456789); SELECT wl_steady($OPS, 200)" >/dev/null
    FP=$($PSQL -c "$(fp_sql)")
    VH=skip
    if [ "$VH_AVAILABLE" = t ]; then
      VH=$($PSQL -At -c "SELECT bool_and(status = 'ok') FROM heapnd_verify_heap('wt'::regclass)" 2>/dev/null || echo '?')
    fi
    echo "$TAG|$w|$FP|$VH" >> "$OUTF"
    echo "# $TAG $w fp=$FP vh=$VH"
  done
  "$BIN/pg_ctl" -D "$D/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
  rm -rf "$D"
}

RAW=$OUT/raw.csv; : > "$RAW"
run_build "$STOCK_BIN" 55455 stock "" "$RAW"
run_build "$HEAPND_BIN" 55456 heapnd "-c heapnd.stamp_mode='full'" "$RAW"

echo "# == differential comparison =="
python3 "$SD/diff-report.py" "$RAW"
RC=$?
[ "$RC" -eq 0 ] && pass "differential: fingerprints identical, verify_heap clean"
[ "$RC" -ne 0 ] && fail "differential: mismatch or verification failure"
echo "# raw: $RAW"
[ "$FAIL" -eq 0 ]
