#!/bin/sh
# Extension upgrade tests.  Two different scripts were published as version 1.1 and one as 1.2; this
# installs each, creates counters with the OLD API (including pending data) and objects that depend on the
# extension's functions, upgrades to the current version, checks the counters still work and that function
# OIDs, grants and dependent objects survived, and compares the extension's function catalog with a fresh
# install of the current version.
# Needs a running server, write access to the server's extension directory (temporary versions
# are created there and removed), and git history containing the two published variants.
# Usage: PGHOST=.. PGPORT=.. PG_CONFIG=.. test/upgrade.sh
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
FAIL=0; PGC=${PG_CONFIG:-pg_config}
EXTDIR="$($PGC --sharedir)/extension"; T=$(mktemp -d)
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got '$2', want '$3')"; FAIL=1; fi; }
q()  { psql -X -q -At -d "$1" -c "$2" 2>&1 | grep -v '^Pager'; }
catalog() { q "$1" "SELECT p.proname||'('||pg_get_function_identity_arguments(p.oid)||') '||md5(p.prosrc)||' '||coalesce(p.proconfig::text,'') FROM pg_proc p JOIN pg_depend d ON d.objid = p.oid AND d.deptype = 'e' JOIN pg_extension e ON e.oid = d.refobjid WHERE e.extname = 'heapnd' ORDER BY 1"; }
cleanup() { rm -f "$EXTDIR"/heapnd--1.1orig.sql "$EXTDIR"/heapnd--1.1orig--1.2.sql "$EXTDIR"/heapnd--1.1later.sql "$EXTDIR"/heapnd--1.1later--1.2.sql "$EXTDIR"/heapnd--1.2pub.sql "$EXTDIR"/heapnd--1.2pub--1.3.sql; for d in up_fresh up_orig up_later up_pub; do dropdb --if-exists "$d" >/dev/null 2>&1; done; psql -X -q -d postgres -c "DROP ROLE IF EXISTS up_role" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT

# temporary versions that reproduce the two published 1.1 scripts exactly.
# History predates the logam -> heapnd rename: the files live at their old
# paths in the old commits, and their content is renamed on the fly so it
# installs under the new name against the new library.
hist() { git -C "$ROOT" show "$1:$2" | sed 's/\blogam_/heapnd_/g; s/\blogam\b/heapnd/g; s/\bLogAM\b/HeapND/g'; }
mkv() { # name commit
  { cat "$ROOT/extension/heapnd--1.0.sql"; echo; hist "$2" logam--1.0--1.1.sql | grep -v '^\\echo'; } > "$EXTDIR/heapnd--$1.sql"
  # the new library no longer exports the old \"heapnd_stats\" symbol (on purpose, see heapnd.c), so a
  # CREATE FUNCTION naming it cannot be installed any more; use a harmless existing symbol with the old
  # declaration so the catalog entry that the upgrade must remove is still the published one
  sed -i.bak "s/'heapnd_stats'/'heapnd_stats_rows'/" "$EXTDIR/heapnd--$1.sql" && rm -f "$EXTDIR/heapnd--$1.sql.bak"
  cp "$ROOT/extension/heapnd--1.1--1.2.sql" "$EXTDIR/heapnd--$1--1.2.sql"
}
mkv 1.1orig  520b6b0      # original: 3-argument TRUNCATE fold, no heapnd_stats
mkv 1.1later 887b2d7      # second publish: 4-argument fold with reclaim, heapnd_stats() record function
# the published 1.2 (fa1a048): its generated install script, plus the current 1.2 -> 1.3 script
{ hist fa1a048 logam--1.0.sql; echo; hist fa1a048 logam--1.0--1.1.sql | grep -v '^\\echo'; echo; hist fa1a048 logam--1.1--1.2.sql | grep -v '^\\echo'; } > "$EXTDIR/heapnd--1.2pub.sql"
cp "$ROOT/extension/heapnd--1.2--1.3.sql" "$EXTDIR/heapnd--1.2pub--1.3.sql"
CUR=$(sed -n "s/^default_version *= *'\(.*\)'/\1/p" "$ROOT/extension/heapnd.control")

for d in up_fresh up_orig up_later up_pub; do dropdb --if-exists $d >/dev/null 2>&1; createdb $d; done
psql -X -q -d postgres -c "DROP ROLE IF EXISTS up_role" -c "CREATE ROLE up_role" >/dev/null 2>&1
q up_fresh "CREATE EXTENSION heapnd VERSION '$CUR'" >/dev/null
for v in orig later; do
  q up_$v "CREATE EXTENSION heapnd VERSION '1.1$v'" >/dev/null
  # a counter made by the OLD create function, with data in base and pending in delta
  q up_$v "SELECT heapnd_counter_create('old_c', 'int', 'bigint', 'heap', 'heapnd', 86400)" >/dev/null
  q up_$v "INSERT INTO old_c_base (k, v) VALUES (1, 100)" >/dev/null
  q up_$v "INSERT INTO old_c_delta (k, d) VALUES (1, 50), (2, 7)" >/dev/null
  ok "[$v] counter works before the upgrade" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  # things that depend on the extension's functions, and a grant: neither may block or be lost by the upgrade
  q up_$v "CREATE VIEW dep_v AS SELECT heapnd_counter_get('old_c'::regclass, 1) AS total" >/dev/null
  q up_$v "REVOKE EXECUTE ON FUNCTION heapnd_counter_fold(regclass, interval, boolean) FROM PUBLIC" >/dev/null
  q up_$v "GRANT EXECUTE ON FUNCTION heapnd_counter_fold(regclass, interval, boolean) TO up_role" >/dev/null
  BEFORE=$(q up_$v "SELECT oid::text || ' ' || proacl::text FROM pg_proc WHERE proname = 'heapnd_counter_fold'")
  GETOID=$(q up_$v "SELECT oid FROM pg_proc WHERE proname = 'heapnd_counter_get'")
  UPDERR=$(q up_$v "ALTER EXTENSION heapnd UPDATE TO '$CUR'" | grep -E "ERROR|FATAL")
  ok "[$v] ALTER EXTENSION UPDATE reports no error (with a view depending on a function)" "$UPDERR" ""
  ok "[$v] extension is at $CUR" "$(q up_$v "SELECT extversion FROM pg_extension WHERE extname='heapnd'")" "$CUR"
  ok "[$v] the dependent view still works" "$(q up_$v "SELECT total FROM dep_v")" "150"
  ok "[$v] fold keeps its OID and grants" "$(q up_$v "SELECT oid::text || ' ' || proacl::text FROM pg_proc WHERE proname = 'heapnd_counter_fold'")" "$BEFORE"
  ok "[$v] heapnd_counter_get keeps its OID" "$(q up_$v "SELECT oid FROM pg_proc WHERE proname = 'heapnd_counter_get'")" "$GETOID"
  ok "[$v] existing counter still reads the same" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] fold works (3-argument signature) and returns the keys folded" "$(q up_$v "SELECT heapnd_counter_fold('old_c', force => true)")" "2"
  ok "[$v] total unchanged by the fold" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] no leftover pending rows" "$(q up_$v "SELECT count(*) FROM old_c_delta")" "0"
  ok "[$v] old counter keeps working before it is migrated" "$(q up_$v "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM old_c")" "1=150,2=7"
  ok "[$v] heapnd_counter_migrate() migrates it" "$(q up_$v "SELECT heapnd_counter_migrate()")" "1"
  ok "[$v] migrating again is harmless" "$(q up_$v "SELECT heapnd_counter_migrate('old_c')")" "1"
  ok "[$v] existing view now adds exactly (numeric)" "$(q up_$v "SELECT pg_get_viewdef('old_c'::regclass) LIKE '%numeric%'")" "t"
  ok "[$v] delta partitions got the autovacuum settings" "$(q up_$v "SELECT count(*) FROM pg_class WHERE relname IN ('old_c_delta_0','old_c_delta_1') AND reloptions::text LIKE '%autovacuum_vacuum_threshold=5000%'")" "2"
  ok "[$v] TRUNCATE mode is gone (4-argument fold does not exist)" "$(q up_$v "SELECT count(*) FROM pg_proc WHERE proname='heapnd_counter_fold' AND pronargs = 4")" "0"
  ok "[$v] exactly one heapnd_counter_fold" "$(q up_$v "SELECT count(*) FROM pg_proc WHERE proname='heapnd_counter_fold'")" "1"
  ok "[$v] heapnd_stats() is the (name,value) version" "$(q up_$v "SELECT count(*) > 20 FROM heapnd_stats()")" "t"
  ok "[$v] new counters work after the upgrade" "$(q up_$v "SELECT heapnd_counter_create('new_c', window_seconds => 86400)" >/dev/null; q up_$v "SELECT heapnd_counter_add('new_c', 5::bigint, 3)" >/dev/null; q up_$v "SELECT v FROM new_c WHERE k = 5")" "3"
  catalog up_$v > $T/cat_$v.txt
done

# the published 1.2 itself
q up_pub "CREATE EXTENSION heapnd VERSION '1.2pub'" >/dev/null
q up_pub "SELECT heapnd_counter_create('pub_c', 'int', 'bigint', 'heap', 'heap', 86400)" >/dev/null
q up_pub "INSERT INTO pub_c_base (k, v) VALUES (1, -1)" >/dev/null
q up_pub "INSERT INTO pub_c_delta (k, d, g) VALUES (1, 9223372036854775807, 0), (1, 1, 0), (2, 4, 1)" >/dev/null
q up_pub "CREATE VIEW dep_v AS SELECT heapnd_counter_get('pub_c'::regclass, 2) AS total" >/dev/null
GETOID=$(q up_pub "SELECT oid FROM pg_proc WHERE proname = 'heapnd_counter_get'")
ok "[1.2] the fold of the published 1.2 cannot fold a representable total (known defect)" "$(q up_pub "SELECT heapnd_counter_fold('pub_c', force => true)" | grep -c 'out of range')" "1"
UPDERR=$(q up_pub "ALTER EXTENSION heapnd UPDATE TO '$CUR'" | grep -E "ERROR|FATAL")
ok "[1.2] ALTER EXTENSION UPDATE reports no error" "$UPDERR" ""
ok "[1.2] heapnd_counter_get keeps its OID" "$(q up_pub "SELECT oid FROM pg_proc WHERE proname = 'heapnd_counter_get'")" "$GETOID"
ok "[1.2] the dependent view still works" "$(q up_pub "SELECT total FROM dep_v")" "4"
ok "[1.2] the view shows the representable total" "$(q up_pub "SELECT v FROM pub_c WHERE k = 1")" "9223372036854775807"
ok "[1.2] the fold now folds it" "$(q up_pub "SELECT heapnd_counter_fold('pub_c', force => true)")" "2"
ok "[1.2] and the total is unchanged" "$(q up_pub "SELECT string_agg(k||'='||v, ',' ORDER BY k) FROM pub_c")" "1=9223372036854775807,2=4"
catalog up_pub > $T/cat_pub.txt
catalog up_fresh > $T/cat_fresh.txt
for v in orig later pub; do
  ok "function catalog of an upgrade from $v equals a fresh $CUR install" "$(diff $T/cat_fresh.txt $T/cat_$v.txt | wc -l | tr -d ' ')" "0"
done
[ $FAIL = 0 ] && echo "ALL UPGRADE CHECKS PASSED" || { echo "SOME UPGRADE CHECKS FAILED"; exit 1; }
