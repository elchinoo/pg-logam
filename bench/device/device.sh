#!/bin/sh
# What does a workload cost the device?  For each fixture: PostgreSQL WAL bytes and checkpoint
# buffers, the host bytes the kernel reports written to the partition holding DEVICE_DIR
# (sysfs block stat), the final main-fork size, and heapnd's placement counters; reported per
# durable committed operation, heap vs heapnd, REPS times each with alternating order.
#   ingest  one-pass INSERT in 16 batches of 4096 rows (~600 B each)
#   copy    one bulk COPY of 262144 rows
#   ttl     8 cycles of delete-oldest-8192 + insert-8192 + VACUUM on a 65536-row table
#   expiry  heap-partition expiry: DROP vs DELETE+VACUUM (granularity factor, not an AM test)
#
# Creates a throwaway cluster in DEVICE_DIR/run-$$ (removed afterwards).  The partition should be
# otherwise idle: everything its sysfs write counter sees during a fixture is attributed to it.
# The block layer counts requests sent to the device, not NAND writes; consumer drives do not
# report media bytes, and reading their SMART log needs root here — host bytes are what this
# measures.  Needs HEAPND_BENCH_UNSAFE=1 (it creates and deletes a cluster under DEVICE_DIR).
#   HEAPND_BENCH_UNSAFE=1 PG_CONFIG=/path/to/pg_config DEVICE_DIR=/media/.../heapnd-nand \
#     bench/device/device.sh [ingest|copy|ttl|expiry]...    (default: all; REPS=3)
set -u
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "refusing without HEAPND_BENCH_UNSAFE=1 (creates and deletes a cluster under DEVICE_DIR)"; exit 2; }
PGC=${PG_CONFIG:-pg_config}
B="$("$PGC" --bindir)" || exit 2
PATH="$B:$PATH"; export PATH
PGUSER=${PGUSER:-postgres}; export PGUSER
REPS=${REPS:-3}
SHARED_BUFFERS=${SHARED_BUFFERS:-128MB}
TTL_ROWS=${TTL_ROWS:-65536}
TTL_CYCLES=${TTL_CYCLES:-8}
[ -n "${DEVICE_DIR:-}" ] || { echo "DEVICE_DIR is required (writable directory on the partition under test)"; exit 2; }
[ -d "$DEVICE_DIR" ] && [ -w "$DEVICE_DIR" ] || { echo "DEVICE_DIR $DEVICE_DIR is not a writable directory"; exit 2; }
SD=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEVSRC=$(findmnt -n -o SOURCE --target "$DEVICE_DIR") || { echo "no filesystem at $DEVICE_DIR"; exit 2; }
STAT=/sys/class/block/$(basename "$(readlink -f "$DEVSRC")")/stat
[ -r "$STAT" ] || { echo "cannot read $STAT"; exit 2; }
sectors() { awk '{print $7}' "$STAT"; }

RUNDIR="$DEVICE_DIR/run-$$"
mkdir "$RUNDIR" || { echo "cannot create $RUNDIR"; exit 2; }
T=$(mktemp -d /tmp/heapnd-device.XXXXXX)
mkdir -p "$T/sock"
PORT=56171; while ss -ltn 2>/dev/null | grep -q ":$PORT "; do PORT=$((PORT + 1)); done
cleanup() {
  "$B/pg_ctl" -D "$RUNDIR/pgdata" -m immediate -w -t 30 stop >/dev/null 2>&1
  rm -rf "$T" "$RUNDIR"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

BASE=$(basename "$(readlink -f "$DEVSRC")")
DISK=$BASE
[ -f /sys/class/block/$BASE/partition ] && DISK=$(basename "$(dirname "$(readlink -f /sys/class/block/$BASE)")")
MODEL=$(cat /sys/class/block/$DISK/device/model 2>/dev/null || echo "$DEVSRC")
FW=$(cat /sys/class/block/$DISK/device/firmware_rev 2>/dev/null || echo '?')
FREE=$(df -Pm "$DEVICE_DIR" | awk 'NR == 2 {print $4}')
[ "$FREE" -gt 8192 ] || { echo "only ${FREE}M free at $DEVICE_DIR (want > 8G)"; exit 2; }
echo "# device: $MODEL  firmware: $FW"
echo "# target: $DEVICE_DIR on $DEVSRC ($(findmnt -n -o FSTYPE --target "$DEVICE_DIR")), ${FREE}M free"
echo "# $($B/postgres --version), shared_buffers=$SHARED_BUFFERS, fsync=on, autovacuum=off, bgwriter_lru_maxpages=0; ttl: $TTL_ROWS rows x $TTL_CYCLES cycles"
echo "# reps per treatment: $REPS (order alternated); device bytes = sysfs sectors-written delta x 512"

"$B/initdb" -D "$RUNDIR/pgdata" -A trust -U $PGUSER --no-locale -E UTF8 -N --data-checksums --no-instructions >/dev/null 2>&1 \
  || { echo "initdb failed"; exit 2; }
{ echo "port = $PORT"
  echo "unix_socket_directories = '$T/sock'"
  echo "autovacuum = off"
  echo "shared_buffers = $SHARED_BUFFERS"
  echo "bgwriter_lru_maxpages = 0"
  echo "bgwriter_delay = 10s"
  echo "checkpoint_timeout = 3600"
  echo "max_wal_size = 8GB"
} >> "$RUNDIR/pgdata/postgresql.conf"
"$B/pg_ctl" -D "$RUNDIR/pgdata" -l "$RUNDIR/pgdata/server.log" -w -t 90 start >/dev/null 2>&1 \
  || { tail -20 "$RUNDIR/pgdata/server.log"; exit 2; }
psql -X -q -h "$T/sock" -p $PORT -U $PGUSER -d postgres -c "CREATE DATABASE qdb" >/dev/null
psql -X -q -h "$T/sock" -p $PORT -U $PGUSER -d qdb -c "CREATE EXTENSION heapnd" >/dev/null \
  || { echo "CREATE EXTENSION heapnd failed"; exit 2; }
# bulk data for the copy fixture (a plain SELECT: no WAL)
psql -X -q -h "$T/sock" -p $PORT -U $PGUSER -d qdb \
  -c "COPY (SELECT i, repeat(md5(i::text), 19) FROM generate_series(1, 262144) i) TO '$T/copydata.txt'" \
  || { echo "cannot generate copy data"; exit 2; }

SECTORS_START=$(sectors)

run_one() { # workload variant rep — appends one RAW line to $T/raw.txt
  WL=$1; AM=$2; RP=$3
  BV=""
  if [ -f "$SD/device-$WL-setup.sql" ]; then
    SNAP=$(psql -X -q -At -v ON_ERROR_STOP=1 -h "$T/sock" -p $PORT -U $PGUSER -d qdb \
           -v am=$AM -v rows=$TTL_ROWS -f "$SD/device-$WL-setup.sql" 2>&1) \
      || { echo "SETUP-FAIL  $WL/$AM rep $RP:"; echo "$SNAP" | head -30; exit 1; }
    BL=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $2}')
    BE=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $3}')
    WK=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $4}')
    CK=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $5}')
    WW=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $6}')
    FS=$(echo "$SNAP" | awk -F'|' '$1=="SNAP"{print $7}')
    [ -n "$BL" ] && [ -n "$BE" ] && [ -n "$WK" ] && [ -n "$CK" ] && [ -n "$WW" ] && [ -n "$FS" ] \
      || { echo "SETUP-FAIL  $WL/$AM rep $RP (no SNAP row): $SNAP"; exit 1; }
    BV="-v before_lsn=$BL -v before_rbe=$BE -v before_rwk=$WK -v before_rck=$CK -v before_walwr=$WW -v before_walfs=$FS"
  fi
  ISDROP=false; [ "$WL" = expiry ] && [ "$AM" = drop ] && ISDROP=true
  if [ "$WL" = ttl ]; then
    CYCF="$T/ttl-cycles.$AM.$RP.sql"; : > "$CYCF"
    BCH=$((TTL_ROWS / TTL_CYCLES)); C=0
    while [ $C -lt $TTL_CYCLES ]; do
      LO=$((1 + C * BCH)); HI=$((LO + BCH - 1))
      NI=$((TTL_ROWS + C * BCH + 1)); NH=$((NI + BCH - 1))
      { echo "DELETE FROM dev_ttl WHERE id BETWEEN $LO AND $HI;"
        echo "INSERT INTO dev_ttl SELECT i, repeat(md5(i::text), 19) FROM generate_series($NI, $NH) i;"
        echo "VACUUM dev_ttl;"
      } >> "$CYCF"
      C=$((C + 1))
    done
    # the content check lives in the generated file: psql does not expand :vars inside DO $$ bodies
    { echo "DO \$\$"
      echo "BEGIN"
      echo "    IF (SELECT count(*) FROM dev_ttl) <> $TTL_ROWS"
      echo "       OR (SELECT min(id) FROM dev_ttl) <> $((TTL_ROWS + 1)) THEN"
      echo "        RAISE EXCEPTION 'ttl rows differ from expected';"
      echo "    END IF;"
      echo "END;"
      echo "\$\$;"
    } >> "$CYCF"
    BV="$BV -v cyclesfile=$CYCF"
  fi
  S0=$(sectors)
  OUT=$(psql -X -q -At -v ON_ERROR_STOP=1 -h "$T/sock" -p $PORT -U $PGUSER -d qdb \
        -v am=$AM -v datafile="$T/copydata.txt" -v isdrop=$ISDROP $BV \
        -f "$SD/device-$WL.sql" 2>&1) || { echo "FIXTURE-FAIL  $WL/$AM rep $RP:"; echo "$OUT" | head -30; exit 1; }
  S1=$(sectors)
  RES=$(echo "$OUT" | grep '^RESULT|')
  PE=$(echo "$OUT" | awk -F'|' '$2=="pages_extended"{print $3}')
  PR=$(echo "$OUT" | awk -F'|' '$2=="pages_recycled"{print $3}')
  PA=$(echo "$OUT" | awk -F'|' '$2=="pages_abandoned"{print $3}')
  PL=$(echo "$OUT" | awk -F'|' '$2=="placement_rows"{print $3}')
  DEV=$(( (S1 - S0) * 512 ))
  echo "$WL|$AM|$RP|$(echo "$RES" | awk -F'|' '{print $2"|"$3"|"$4"|"$5"|"$6"|"$7"|"$8}')|$DEV|${PE:-0}|${PR:-0}|${PA:-0}|${PL:-0}" >> "$T/raw.txt"
}

WLs="${*:-ingest copy ttl expiry}"
: > "$T/raw.txt"
R=1
while [ $R -le $REPS ]; do
  for WL in $WLs; do
    case $WL in
      ingest|copy|ttl)
        AMS="heap heapnd"; [ $((R % 2)) = 0 ] && AMS="heapnd heap"
        for AM in $AMS; do run_one $WL $AM $R; done ;;
      expiry)
        MODES="drop delete"; [ $((R % 2)) = 0 ] && MODES="delete drop"
        for AM in $MODES; do run_one expiry $AM $R; done ;;
      *) echo "unknown workload: $WL"; exit 2 ;;
    esac
  done
  R=$((R + 1))
done

echo "# raw: workload|am|rep|wal_bytes|relwr_backend|relwr_worker|relwr_ckpt|walwr_bufs|wal_fsyncs|main_fork_bytes|device_bytes|pages_extended|pages_recycled|pages_abandoned|placement_rows"
cat "$T/raw.txt"
if [ -n "${OUT:-}" ]; then
  mkdir -p "$OUT" || exit 2
  cp "$T/raw.txt" "$OUT/device-raw.csv" || exit 2
fi
echo
echo "# summary (median of $REPS; dev/op = device bytes per committed statement-batch)"
TOTAL_ATTR=$(awk -F'|' '{s += $11} END {print s}' "$T/raw.txt")
BG=$(( ( $(sectors) - SECTORS_START ) * 512 - TOTAL_ATTR ))
echo "# device bytes outside fixture brackets (setup stages + background/flush drift): $BG"
awk -v ttl_ops=$((2 * TTL_CYCLES)) -F'|' '
  { key = $1 "|" $2
    wal[key] = wal[key] " " $4; rbe[key] = rbe[key] " " $5; rwk[key] = rwk[key] " " $6
    rck[key] = rck[key] " " $7; wwr[key] = wwr[key] " " $8; wfs[key] = wfs[key] " " $9
    main[key] = main[key] " " $10; dev[key] = dev[key] " " $11
    pext[key] = pext[key] " " $12; prec[key] = prec[key] " " $13
    pabn[key] = pabn[key] " " $14; prows[key] = prows[key] " " $15; n[key]++ }
  function med(s,   a, m, i, t) {
    m = split(s, a, " ")
    for (i = 1; i <= m; i++) a[i] += 0
    for (i = 1; i <= m; i++) for (t = i + 1; t <= m; t++) if (a[t] < a[i]) { x = a[i]; a[i] = a[t]; a[t] = x }
    return a[int((m + 1) / 2)]
  }
  END { for (key in n) {
          split(key, ka, "|"); w = ka[1]
          ops = (w == "copy" || w == "expiry") ? 1 : (w == "ttl" ? ttl_ops : 16)
          dv = med(dev[key])
          printf "%-7s %-6s wal=%d relwr_be=%d relwr_wk=%d relwr_ckpt=%d walwr_bufs=%d wal_fsyncs=%d main=%d dev=%d dev/op=%d pages_ext=%d pages_recyc=%d pages_aband=%d placement_rows=%d\n", \
                 w, ka[2], med(wal[key]), med(rbe[key]), med(rwk[key]), med(rck[key]), med(wwr[key]), med(wfs[key]), med(main[key]), dv, dv / ops, med(pext[key]), med(prec[key]), med(pabn[key]), med(prows[key])
        } }' "$T/raw.txt" | sort
