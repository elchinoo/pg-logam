#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PG_CONFIG=${PG_CONFIG:-"$ROOT/build/install/stock/bin/pg_config"}
B=$("$PG_CONFIG" --bindir)
D=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-extension.XXXXXX")
cleanup() {
  "$B/pg_ctl" -D "$D/data" -w stop >/dev/null 2>&1 || :
  rm -rf "$D"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
export PG_CONFIG PGUSER=postgres PGHOST="$D" PGPORT=55805
PATH="$B:$PATH"; export PATH
cd "$ROOT"
initdb -D "$D/data" -A trust -U "$PGUSER" --no-locale -E UTF8 --data-checksums >/dev/null
pg_ctl -D "$D/data" -l "$D/postgres.log" -o "-k $D -p $PGPORT -c listen_addresses=''" -w start
make installcheck
REQUIRE_ALL=1 sh test/compat.sh
createdb heapnd_review
python3 test/review.py heapnd_review
sh test/upgrade.sh
sh test/stress.sh
