#!/bin/sh
# Extension upgrade tests.  Two different scripts were published as version 1.1; this installs each,
# creates counters with the OLD API (including pending data), upgrades to 1.2, checks the counters
# still work, and compares the extension's function catalog with a fresh 1.2 install.
# Needs a running server, write access to the server's extension directory (temporary versions
# are created there and removed), and git history containing the two published variants.
# Usage: PGHOST=.. PGPORT=.. PG_CONFIG=.. test/upgrade.sh
FAIL=0; PGC=${PG_CONFIG:-pg_config}
EXTDIR="$($PGC --sharedir)/extension"; T=$(mktemp -d)
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got '$2', want '$3')"; FAIL=1; fi; }
q()  { psql -X -q -At -d "$1" -c "$2" 2>&1 | grep -v '^Pager'; }
catalog() { q "$1" "SELECT p.proname||'('||pg_get_function_identity_arguments(p.oid)||') '||md5(p.prosrc)||' '||coalesce(p.proconfig::text,'') FROM pg_proc p JOIN pg_depend d ON d.objid = p.oid AND d.deptype = 'e' JOIN pg_extension e ON e.oid = d.refobjid WHERE e.extname = 'logam' ORDER BY 1"; }
cleanup() { rm -f "$EXTDIR"/logam--1.1orig.sql "$EXTDIR"/logam--1.1orig--1.2.sql "$EXTDIR"/logam--1.1later.sql "$EXTDIR"/logam--1.1later--1.2.sql; for d in up_fresh up_orig up_later; do dropdb --if-exists "$d" >/dev/null 2>&1; done; rm -rf "$T"; }
trap cleanup EXIT

# temporary versions that reproduce the two published 1.1 scripts exactly
mkv() { # name commit
  { cat logam--1.0.sql; echo; git show "$2:logam--1.0--1.1.sql" | grep -v '^\\echo'; } > "$EXTDIR/logam--$1.sql"
  # the new library no longer exports the old \"logam_stats\" symbol (on purpose, see logam.c), so a
  # CREATE FUNCTION naming it cannot be installed any more; use a harmless existing symbol with the old
  # declaration so the catalog entry that the upgrade must remove is still the published one
  sed -i.bak "s/'logam_stats'/'logam_stats_rows'/" "$EXTDIR/logam--$1.sql" && rm -f "$EXTDIR/logam--$1.sql.bak"
  cp logam--1.1--1.2.sql "$EXTDIR/logam--$1--1.2.sql"
}
mkv 1.1orig  520b6b0      # original: 3-argument TRUNCATE fold, no logam_stats
mkv 1.1later 887b2d7      # second publish: 4-argument fold with reclaim, logam_stats() record function

for d in up_fresh up_orig up_later; do dropdb --if-exists $d >/dev/null 2>&1; createdb $d; done
q up_fresh "CREATE EXTENSION logam VERSION '1.2'" >/dev/null
for v in orig later; do
  q up_$v "CREATE EXTENSION logam VERSION '1.1$v'" >/dev/null
  # a counter made by the OLD create function, with data in base and pending in delta
  q up_$v "SELECT logam_counter_create('old_c', 'int', 'bigint', 'heap', 'logam', 86400)" >/dev/null
  q up_$v "INSERT INTO old_c_base (k, v) VALUES (1, 100)" >/dev/null
  q up_$v "INSERT INTO old_c_delta (k, d) VALUES (1, 50), (2, 7)" >/dev/null
  ok "[$v] counter works before the upgrade" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  UPDERR=$(q up_$v "ALTER EXTENSION logam UPDATE TO '1.2'" | grep -E "ERROR|FATAL")
  ok "[$v] ALTER EXTENSION UPDATE reports no error" "$UPDERR" ""
  ok "[$v] extension is at 1.2" "$(q up_$v "SELECT extversion FROM pg_extension WHERE extname='logam'")" "1.2"
  ok "[$v] existing counter still reads the same" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] fold works (3-argument signature) and returns the keys folded" "$(q up_$v "SELECT logam_counter_fold('old_c', force => true)")" "2"
  ok "[$v] total unchanged by the fold" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] no leftover pending rows" "$(q up_$v "SELECT count(*) FROM old_c_delta")" "0"
  ok "[$v] old counter keeps working before it is migrated" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] logam_counter_migrate() migrates it" "$(q up_$v "SELECT logam_counter_migrate()")" "1"
  ok "[$v] migrating again is harmless" "$(q up_$v "SELECT logam_counter_migrate('old_c')")" "1"
  ok "[$v] existing view now adds exactly (numeric)" "$(q up_$v "SELECT pg_get_viewdef('old_c'::regclass) LIKE '%numeric%'")" "t"
  ok "[$v] delta partitions got the autovacuum settings" "$(q up_$v "SELECT count(*) FROM pg_class WHERE relname IN ('old_c_delta_0','old_c_delta_1') AND reloptions::text LIKE '%autovacuum_vacuum_threshold=5000%'")" "2"
  ok "[$v] TRUNCATE mode is gone (4-argument fold does not exist)" "$(q up_$v "SELECT count(*) FROM pg_proc WHERE proname='logam_counter_fold' AND pronargs = 4")" "0"
  ok "[$v] exactly one logam_counter_fold" "$(q up_$v "SELECT count(*) FROM pg_proc WHERE proname='logam_counter_fold'")" "1"
  ok "[$v] logam_stats() is the (name,value) version" "$(q up_$v "SELECT count(*) > 20 FROM logam_stats()")" "t"
  ok "[$v] new counters work after the upgrade" "$(q up_$v "SELECT logam_counter_create('new_c', window_seconds => 86400)" >/dev/null; q up_$v "SELECT logam_counter_add('new_c', 5::bigint, 3)" >/dev/null; q up_$v "SELECT v FROM new_c WHERE k = 5")" "3"
  catalog up_$v > $T/cat_$v.txt
done
catalog up_fresh > $T/cat_fresh.txt
for v in orig later; do
  ok "function catalog of an upgrade from 1.1 ($v) equals a fresh 1.2 install" "$(diff $T/cat_fresh.txt $T/cat_$v.txt | wc -l | tr -d ' ')" "0"
done
[ $FAIL = 0 ] && echo "ALL UPGRADE CHECKS PASSED" || { echo "SOME UPGRADE CHECKS FAILED"; exit 1; }
