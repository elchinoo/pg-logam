#!/bin/sh
# bench/perf-test.sh -- Phase 6 Gate D: throughput + latency comparison.
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
#
# Compares the research build (heapnd.stamp_mode=full, learned classifier
# steering, coordination on) against the stock PG19 build on identical
# procedure, median of $REPS reps:
#   P1 uniform updates: ops/s (20000 ops, wl-upd-uni semantics)
#   P2 insert-only: ops/s (20000 single-row inserts)
#   P3 read-only: ops/s (20000 point selects on an unindexed payload)
#   P4 uniform p50/p95/p99 latency (4000 sampled ops per rep)
# Targets (plan-04 Gate D): TPS regression <= 5% on P1/P2/P3, p99
# regression <= 10% on P4.
#
# Env: STOCK_BIN (/proj/pgsql/install/19.0/bin),
#      HEAPND_BIN (/proj/pgsql/install/19.0-heapnd/bin), ROWS (200000),
#      OPS (20000), LATOPS (4000), REPS (3), PORTS (55450/55451), OUT
#      (/tmp/perf-test).
set -u
STOCK_BIN=${STOCK_BIN:-/proj/pgsql/install/19.0/bin}
HEAPND_BIN=${HEAPND_BIN:-/proj/pgsql/install/19.0-heapnd/bin}
ROWS=${ROWS:-200000}
OPS=${OPS:-20000}
LATOPS=${LATOPS:-4000}
REPS=${REPS:-3}
OUT=${OUT:-/tmp/perf-test}
mkdir -p "$OUT"
PASS=0; FAIL=0

pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }

SQL_FN='CREATE OR REPLACE FUNCTION perf_steady(kind text, ops bigint, rows bigint) RETURNS void LANGUAGE plpgsql AS $$
DECLARE i bigint;
BEGIN
    IF kind = '"'"'upd'"'"' THEN
        FOR i IN 1..ops LOOP
            UPDATE wt SET payload = repeat('"'"'y'"'"', 200)::bytea WHERE id = 1 + floor(random() * rows);
        END LOOP;
    ELSIF kind = '"'"'ins'"'"' THEN
        FOR i IN 1..ops LOOP
            INSERT INTO wt VALUES (nextval('"'"'iseq'"'"'), repeat('"'"'z'"'"', 200)::bytea);
        END LOOP;
    ELSE
        FOR i IN 1..ops LOOP
            PERFORM payload FROM wt WHERE id = 1 + floor(random() * rows);
        END LOOP;
    END IF;
END $$;'

LAT_FN='CREATE OR REPLACE FUNCTION perf_latency(ops bigint, rows bigint) RETURNS TABLE (p50 numeric, p95 numeric, p99 numeric) LANGUAGE plpgsql AS $$
DECLARE us bigint[]; t0 timestamptz; t1 timestamptz;
BEGIN
    FOR i IN 1..ops LOOP
        t0 := clock_timestamp();
        UPDATE wt SET payload = repeat('"'"'y'"'"', 200)::bytea WHERE id = 1 + floor(random() * rows);
        t1 := clock_timestamp();
        us := us || (EXTRACT(EPOCH FROM t1 - t0) * 1000000)::bigint;
    END LOOP;
    RETURN QUERY
    SELECT percentile_cont(0.50) WITHIN GROUP (ORDER BY u)::numeric,
           percentile_cont(0.95) WITHIN GROUP (ORDER BY u)::numeric,
           percentile_cont(0.99) WITHIN GROUP (ORDER BY u)::numeric
      FROM unnest(us) u;
END $$;'

run_one() { # build-tag bindir extra-gucs outfile
  tag=$1; BIN=$2; GUC=$3; OUTF=$4
  D=$(mktemp -d /tmp/perf-one.XXXXXX)
  "$BIN/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
  "$BIN/pg_ctl" -D "$D/pgdata" -l "$D/postmaster.log" -o "-p $5 -k /tmp -c listen_addresses='' -c autovacuum=off -c shared_buffers=128MB -c fsync=on -c bgwriter_lru_maxpages=0 $GUC" -w -t 60 start >/dev/null 2>&1 || { echo "start failed for $tag"; exit 2; }
  PSQL="$BIN/psql -h /tmp -p $5 -U postgres -d postgres -At -q"
  $PSQL -c "CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea)" >/dev/null
  $PSQL -c "CREATE SEQUENCE iseq START 2000000" >/dev/null
  $PSQL -c "INSERT INTO wt SELECT g, repeat('x',200)::bytea FROM generate_series(1,$ROWS) g" >/dev/null
  $PSQL -c "CHECKPOINT" >/dev/null
  $PSQL -c "$SQL_FN" >/dev/null 2>&1
  $PSQL -c "$LAT_FN" >/dev/null 2>&1
  for kind in upd ins sel; do
    for rep in $(seq 1 "$REPS"); do
      T0=$(date +%s%N)
      $PSQL -c "SELECT perf_steady('$kind', $OPS, $ROWS)" >/dev/null
      T1=$(date +%s%N)
      EL=$((T1 - T0))
      echo "$tag|$kind|$rep|$EL" >> "$OUTF"
    done
  done
  for rep in $(seq 1 "$REPS"); do
    row=$($PSQL -c "SELECT p50, p95, p99 FROM perf_latency($LATOPS, $ROWS)" 2>/dev/null)
    echo "$tag|lat|$rep|$row" >> "$OUTF"
  done
  "$BIN/pg_ctl" -D "$D/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
  rm -rf "$D"
}

RAW=$OUT/raw.csv; : > "$RAW"
echo "# perf-test: rows=$ROWS ops=$OPS latops=$LATOPS reps=$REPS out=$OUT"
run_one stock "$STOCK_BIN" "" "$RAW" 55450
run_one heapnd "$HEAPND_BIN" "-c heapnd.stamp_mode='full'" "$RAW" 55451

echo "# == summary (median) =="
python3 "$SD/perf-report.py" "$RAW" "$OPS"
RC=$?
echo "# raw: $RAW"
[ "$RC" -eq 0 ]
