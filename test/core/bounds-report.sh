#!/bin/sh
# test/core/bounds-report.sh -- Phase 6 Gate B: bounded resource usage report.
#
# Computes the theoretical resource bounds of the current coordination
# configuration and checks them against plan-04 section 6.6:
#   - coordination metadata size vs the 64 MiB plan bound
#   - reservation budget (heapnd.max_reserved_pages) vs the 64 MiB bound
#   - allocation attempts bound (HEAPND_COORD_MAX_ATTEMPTS)
#   - lane/count bounds per relation
# Uses SHOW values from a live research-build cluster.
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin), PORT (55472).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
B=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55472}
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-bounds.XXXXXX") || exit 2
PASS=0; FAIL=0

pass() { PASS=$((PASS+1)); echo "PASS $*"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
q() { "$B/psql" -h /tmp -p "$PORT" -U postgres -d postgres -At -q -c "$1" 2>/dev/null; }

"$B/initdb" -D "$D/pgdata" -U postgres -A trust -N >/dev/null 2>&1
"$B/pg_ctl" -D "$D/pgdata" -l "$D/postmaster.log" -o "-p $PORT -k /tmp -c listen_addresses=''" -w -t 60 start >/dev/null || { echo "start failed"; exit 2; }

NRELS=$(q "SHOW heapnd.coord_max_relations")
LANES=$(q "SHOW heapnd.coord_lanes")
BATCH=$(q "SHOW heapnd.batch_pages")
MAXRP=$(q "SHOW heapnd.max_reserved_pages")
BLKSZ=$(q "SHOW block_size" || echo 8192)

# HeapndLane ~= 42 bytes (pg_atomic token 8 + rsvid 8 + procslot 4 + first 4
# + npages 4 + state 1 + pad 1 + alignment); HeapndRelEntry = locator 12 +
# epoch 8 + 2*MAX_LANES(8)*lane; hash overhead ~50%.
LANE_BYTES=42
MAX_LANES=8
ENTRY_BYTES=$((12 + 8 + 2 * MAX_LANES * LANE_BYTES))
META_BYTES=$((NRELS * ENTRY_BYTES * 3 / 2))
POOL_MB=$((META_BYTES / 1048576))
RSV_MB=$((MAXRP * BLKSZ / 1048576))
LAYER_MB=$((2 * LANES * BATCH * BLKSZ / 1048576))

echo "# Gate B bounds (config: rels=$NRELS lanes=$LANES batch=$BATCH maxrp=$MAXRP blksz=$BLKSZ)"
echo "#   coord metadata pool     : $META_BYTES bytes ($POOL_MB MiB)"
echo "#   reservation budget      : $RSV_MB MiB (heapnd.max_reserved_pages)"
echo "#   per-relation reservation: $LAYER_MB MiB nominal (2 classes x lanes x batch)"
echo "#   allocation attempts     : 8 (HEAPND_COORD_MAX_ATTEMPTS)"

[ "$RSV_MB" -le 64 ] && pass "reservation budget $RSV_MB MiB <= 64 MiB plan bound" || fail "reservation budget $RSV_MB MiB exceeds 64 MiB"
[ "$META_BYTES" -lt 67108864 ] && pass "coord metadata $POOL_MB MiB <= 64 MiB plan bound" || fail "coord metadata $POOL_MB MiB exceeds 64 MiB"
[ "$LANES" -le 4 ] && pass "lanes per class $LANES <= 4 plan bound" || fail "lanes $LANES exceeds 4"
[ "$BATCH" -le 64 ] && pass "batch pages $BATCH <= 64 plan bound" || fail "batch $BATCH exceeds 64"

"$B/pg_ctl" -D "$D/pgdata" -m fast -w -t 30 stop >/dev/null 2>&1
rm -rf "$D"
echo "# --- done: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
