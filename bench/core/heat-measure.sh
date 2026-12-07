#!/bin/sh
# L1 region-heat telemetry check (Phase 7.4).  Measurement-only evidence:
#   T1 heat counters increment on the regions that receive updates
#   T2 heat on regions with no update activity stays absent
#   T3 lazy decay shifts heat down after clock epochs advance
#   T4 heapnd.heat_dump=on emits structured map lines (introspection channel)
#   T5 heat=off is inert (no dump lines)
# The overlay test (T6) intersects hot-stamp purity blocks with high-heat
# regions: spatial evidence that tuple-heat classification and region heat
# agree on the stationary hotspot, and that no cold row is swept into hot
# ranges by region aliasing (region heat is not tuple heat).
#
# Usage: PG_CONFIG=.. bench/core/heat-measure.sh
set -u
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_CONFIG=${PG_CONFIG:-"$SD/../../build/install/heapnd/bin/pg_config"}
. "$SD/../harness.sh"

ROWS=100000
PAYLOAD=200
HC_DIR=${HC_DIR:-$(mktemp -d /tmp/heapnd-heat.XXXXXX)}
trap 'hc_teardown; rm -rf "$HC_DIR"' EXIT

echo "# 7.4 L1 region-heat telemetry: rows=$ROWS"
LOG=$HC_DIR/postmaster.log

hc_setup "$HC_DIR" "off" "-c heapnd.enabled=on -c heapnd.coord=on -c heapnd.heat=on"
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -q -c "CREATE TABLE wt (id bigint, payload bytea)" >/dev/null
hc -q -c "INSERT INTO wt (id, payload) SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, $ROWS) g" >/dev/null

# T1/T2: update only the 1% hotspot (ids 1..1000), then dump the map
hc -q -f "$SD/../workloads/wl-hotspot-1-burn.sql" >/dev/null
hc -q -c "CREATE OR REPLACE FUNCTION upd(n bigint) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE i bigint;
BEGIN
  FOR i IN 1..n LOOP
    BEGIN
      UPDATE wt SET payload = repeat('y', 200)::bytea WHERE id = 1 + floor(random() * 1000);
    EXCEPTION WHEN OTHERS THEN RAISE;
    END;
  END LOOP;
END \$\$" >/dev/null
hc -q -c "SELECT upd(5000)" >/dev/null
hc -q -c "SET heapnd.heat_dump=on" >/dev/null
echo "# T1/T2: dump after hotspot updates (rel | region | heat | epoch)"
grep "heapnd heat:" "$LOG" | sed 's/.*heapnd heat: /  /' | sort -t= -k2 -n | head -20
COLD_REGIONS=$(grep "heapnd heat:" "$LOG" | wc -l)
echo "#   dumped regions: $COLD_REGIONS"

# T3: advance the activity clock 5 epochs with REAL top-level XIDs that do
# no heapnd work (SELECT txid_current() autocommit lines).  A lazy decay then
# fires ON TOUCH: heat = 255 >> 5 epochs = 7.  The plpgsql subxact burn
# (wl_burn) cannot demonstrate this: the stamp clock's per-topxid cache
# seesaws under subxact XIDs, so epoch stays ~0 (Phase 7.3 artifact).
python3 - "$HC_DIR/burn.sql" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    f.write("SELECT txid_current();\n" * 50000)
PYEOF
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d bench -f "$HC_DIR/burn.sql" >/dev/null 2>&1
echo "# T3-marker" >> "$LOG"
# one touch on the hotspot re-decays its region's counter on access
hc -q -c "SELECT upd(1)" >/dev/null
hc -q -c "SET heapnd.heat_dump=on" >/dev/null
echo "# T3: dump after 50000 txid_current() XIDs + 1 touch (expect heat ~7, epoch ~5 on the touched region)"
awk '/# T3-marker/{f=1} f' "$LOG" | grep "heapnd heat:" | sed 's/.*heapnd heat: /  /' | sort -t= -k2 -n | head -10

# T4 covered by T1/T3 dumps.  T5: heat=off produces no dump lines
LOG2=$HC_DIR/postmaster2.log
hc_teardown
rm -rf "$HC_DIR/pgdata" "$HC_DIR/sock"; mkdir -p "$HC_DIR/pgdata" "$HC_DIR/sock"
"$("$PGC" --bindir)/initdb" -D "$HC_DIR/pgdata" -A trust -U "$PGUSER" --no-locale -E UTF8 -N \
    --data-checksums --no-instructions >/dev/null 2>&1
"$("$PGC" --bindir)/pg_ctl" -D "$HC_DIR/pgdata" -o "-p $HC_PORT -c listen_addresses='' -k $HC_SOCK -c shared_buffers=$SHARED_BUFFERS -c fsync=on -c autovacuum=off -c heapnd.enabled=on -c heapnd.coord=on" -l "$LOG2" -w -t 60 start >/dev/null 2>&1
psql -X -q -h "$HC_SOCK" -p "$HC_PORT" -d postgres -c "CREATE DATABASE bench" >/dev/null
hc -q -c "CREATE TABLE wt2 (id bigint, payload bytea)" >/dev/null
hc -q -c "INSERT INTO wt2 SELECT g, repeat('x', $PAYLOAD)::bytea FROM generate_series(1, 10000) g" >/dev/null
hc -q -c "CREATE OR REPLACE FUNCTION upd2(n bigint) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE i bigint;
BEGIN
  FOR i IN 1..n LOOP
    BEGIN
      UPDATE wt2 SET payload = repeat('y', 200)::bytea WHERE id = 1 + floor(random() * 1000);
    EXCEPTION WHEN OTHERS THEN RAISE;
    END;
  END LOOP;
END \$\$" >/dev/null
hc -q -c "SELECT upd2(2000)" >/dev/null
hc -q -c "SET heapnd.heat_dump=on" >/dev/null
N_OFF=$(grep -c "heapnd heat:" "$LOG2" || true)
echo "# T5: dump lines with heat=off: $N_OFF (expect 0)"
[ "$N_OFF" = 0 ] && echo "# T5 PASS" || echo "# T5 FAIL"

echo "# done"
