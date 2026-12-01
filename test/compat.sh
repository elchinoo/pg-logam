#!/bin/sh
# Which PostgreSQL diagnostic extensions work on a heapnd table?  heapnd shares heap's page format, but
# several tools also check the table access method's identity, so each is tried and the outcome is
# compared with the documented expectation given with each check.  A tool that works where a refusal is
# expected, or refuses where it is expected to work, is a failure: either heapnd changed or the tool did.
# Setup problems abort with status 2.  Extensions that are not installed are SKIPPED, which is not a
# pass: the summary counts them and REQUIRE_ALL=1 turns them into failures.
# Runs in a scratch database that it creates and drops.  Usage: PGHOST=.. PGPORT=.. test/compat.sh
DB=heapnd_compat_$$; FAIL=0; SKIP=0; PASS=0
createdb "$DB" || { echo "cannot create scratch database $DB"; exit 2; }
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1' EXIT
# run SQL; sets RC and OUT (first ERROR line if any).  ON_ERROR_STOP makes psql's status reliable, and
# it is captured BEFORE any filtering.
run() { OUT=$(psql -X -q -At -v ON_ERROR_STOP=1 -d "$DB" -c "$1" 2>&1); RC=$?; }
need() { run "$1"; [ $RC = 0 ] || { echo "SETUP FAILED: $1"; echo "$OUT"; exit 2; }; }
have() { run "SELECT count(*) FROM pg_available_extensions WHERE name = '$1'"; [ $RC = 0 ] && [ "$OUT" = 1 ]; }
need "CREATE EXTENSION heapnd"
need "CREATE TABLE cc_l (id int PRIMARY KEY, v int, pad text) USING heapnd"
need "INSERT INTO cc_l SELECT g, g%10, repeat('x',50) FROM generate_series(1,5000) g"
need "DELETE FROM cc_l WHERE id%5=0"
need "VACUUM cc_l"
# extension, label, expected (works|refuses), query
try() {
  have "$1" || { echo "SKIP  $2 ($1 not installed)"; SKIP=$((SKIP + 1)); return; }
  need "CREATE EXTENSION IF NOT EXISTS $1"
  run "$4"
  if [ $RC = 0 ]; then got=works; else got=refuses; fi
  if [ "$got" = "$3" ]; then
    echo "OK    $2: $got$( [ $got = refuses ] && echo " ($(echo "$OUT" | grep -m1 ERROR))")"; PASS=$((PASS + 1))
  else
    echo "FAIL  $2: expected $3, got $got: $(echo "$OUT" | head -1)"; FAIL=1
  fi
}
try amcheck       "amcheck bt_index_check on a heapnd index" works   "SELECT bt_index_check('cc_l_pkey'::regclass, true)"
try amcheck       "amcheck verify_heapam"                   refuses "SELECT count(*) FROM verify_heapam('cc_l')"
try pageinspect   "pageinspect heap_page_items"             works   "SELECT count(*) FROM heap_page_items(get_raw_page('cc_l', 0))"
try pgstattuple   "pgstattuple"                             refuses "SELECT tuple_count FROM pgstattuple('cc_l')"
try pgstattuple   "pgstattuple_approx"                      refuses "SELECT approx_tuple_count FROM pgstattuple_approx('cc_l')"
try pg_visibility "pg_visibility_map"                       works   "SELECT count(*) FROM pg_visibility_map('cc_l')"
try pg_visibility "pg_check_visible / pg_check_frozen"      works   "SELECT count(*) FROM pg_check_visible('cc_l') UNION ALL SELECT count(*) FROM pg_check_frozen('cc_l')"
echo "$PASS as expected, $SKIP skipped$( [ $SKIP -gt 0 ] && echo ' (skipped checks certify nothing)')"
[ "${REQUIRE_ALL:-0}" = 1 ] && [ $SKIP -gt 0 ] && FAIL=1
exit $FAIL
