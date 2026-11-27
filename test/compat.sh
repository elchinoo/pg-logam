#!/bin/sh
# Which PostgreSQL diagnostic extensions work on a logam table?  logam shares heap's page format, but
# several tools also check the table access method's identity, so each is tried and reported.
# Extensions that are not installed are skipped.  Usage: PGHOST=.. PGPORT=.. test/compat.sh [dbname]
DB=${1:-postgres}
q() { psql -X -q -At -d "$DB" -c "$1" 2>&1 | grep -v -E '^Pager|^NOTICE'; }
have() { [ "$(q "SELECT count(*) FROM pg_available_extensions WHERE name = '$1'")" = 1 ]; }
q "CREATE EXTENSION IF NOT EXISTS logam" >/dev/null
q "DROP TABLE IF EXISTS cc_l; CREATE TABLE cc_l (id int PRIMARY KEY, v int, pad text) USING logam" >/dev/null
q "INSERT INTO cc_l SELECT g, g%10, repeat('x',50) FROM generate_series(1,5000) g" >/dev/null
q "DELETE FROM cc_l WHERE id%5=0" >/dev/null; q "VACUUM cc_l" >/dev/null
try() { # extension, label, query
  have "$1" || { echo "SKIP  $2 ($1 not installed)"; return; }
  q "CREATE EXTENSION IF NOT EXISTS $1" >/dev/null
  r=$(q "$3")
  case "$r" in *ERROR*) echo "NO    $2: $(echo "$r" | head -1)";; *) echo "OK    $2";; esac
}
try amcheck       "amcheck bt_index_check on a logam index" "SELECT bt_index_check('cc_l_pkey'::regclass, true)"
try amcheck       "amcheck verify_heapam"                   "SELECT count(*) FROM verify_heapam('cc_l')"
try pageinspect   "pageinspect heap_page_items"             "SELECT count(*) FROM heap_page_items(get_raw_page('cc_l', 0))"
try pgstattuple   "pgstattuple"                             "SELECT tuple_count FROM pgstattuple('cc_l')"
try pgstattuple   "pgstattuple_approx"                      "SELECT approx_tuple_count FROM pgstattuple_approx('cc_l')"
try pg_visibility "pg_visibility_map"                       "SELECT count(*) FROM pg_visibility_map('cc_l')"
try pg_visibility "pg_check_visible / pg_check_frozen"      "SELECT count(*) FROM pg_check_visible('cc_l') UNION ALL SELECT count(*) FROM pg_check_frozen('cc_l')"
q "DROP TABLE cc_l" >/dev/null
