#!/bin/sh
# Reconstruct the planned steady-phase target keys separately from the timed workload.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PG_CONFIG=${PG_CONFIG:-"$ROOT/build/install/stock/bin/pg_config"}
B=$("$PG_CONFIG" --bindir)
OUT=${OUT:?set OUT to a new artifact directory}
ROWS=${ROWS:-200000}
STEADY_OPS=${STEADY_OPS:-20000}
TRACE_REP=${TRACE_REP:-1}
SHAPE=${1:-wl-hotspot-1}
case "$SHAPE" in
  wl-hotspot-1|wl-hotspot-moving|wl-upd-uni) ;;
  *) echo "Unknown study workload: $SHAPE" >&2; exit 2 ;;
esac
mkdir -p "$OUT"
if [ -e "$OUT/update-trace.csv" ]; then
  echo "Trace already exists: $OUT/update-trace.csv" >&2; exit 2
fi
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-keys.XXXXXX")
trap '"$B/pg_ctl" -D "$D/data" stop >/dev/null 2>&1 || :; rm -rf "$D"' EXIT
trap 'exit 1' INT TERM HUP
"$B/initdb" -D "$D/data" -A trust -U postgres --no-locale -E UTF8 -N >/dev/null
"$B/pg_ctl" -D "$D/data" -l "$D/postgres.log" -o "-k $D -p 55885 -c listen_addresses=''" -w start >/dev/null
"$B/psql" -Xq -v ON_ERROR_STOP=1 -h "$D" -p 55885 -U postgres -d postgres \
  -v nrows="$ROWS" -v ops="$STEADY_OPS" -v rep="$TRACE_REP" -v shape="$SHAPE" <<'SQL' > "$OUT/update-trace.csv"
CREATE FUNCTION pg_temp.trace_targets(shape text, nrows bigint, ops bigint, rep integer)
RETURNS TABLE (op bigint, key bigint) LANGUAGE plpgsql AS $$
DECLARE
    width bigint;
    per_window bigint;
BEGIN
    PERFORM setseed((rep % 10000 + 1) / 10001.0);
    width := CASE shape WHEN 'wl-hotspot-1' THEN greatest(nrows / 100, 1)
                        WHEN 'wl-hotspot-moving' THEN greatest(nrows / 8, 1)
                        ELSE nrows END;
    per_window := greatest(ops / 8, 1);
    FOR step IN 1..(CASE WHEN shape = 'wl-hotspot-moving' THEN per_window * 8 ELSE ops END) LOOP
        op := step;
        key := 1 + floor(random() * width);
        IF shape = 'wl-hotspot-moving' THEN
            key := key + ((op - 1) / per_window) * width;
        END IF;
        RETURN NEXT;
    END LOOP;
END;
$$;
COPY (SELECT op, key FROM pg_temp.trace_targets(:'shape', :nrows, :ops, :rep) ORDER BY op) TO STDOUT WITH (FORMAT CSV, HEADER);
SQL
printf 'Exported planned targets for %s, rows=%s, steady_ops=%s, replicate=%s\n' "$SHAPE" "$ROWS" "$STEADY_OPS" "$TRACE_REP"
