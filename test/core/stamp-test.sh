#!/bin/sh
# Phase 2 physical-format feasibility tests for the two-bit lineage stamp
# (plan-04 section 4), run against the patched HeapND research build.
#
# Covers:
#   T1  stamp-zero matrix (plan-04 4.3): INSERT, INSERT SELECT from a
#       stamped table, CTAS, COPY, COPY FREEZE, composite, TOAST,
#       speculative insert, partition-key row movement
#   T2  propagation: HOT and non-HOT updates increment and saturate
#   T3  decay: xid mode with a small window; none mode never decays
#   T4  freeze: frozen tuple updates restart at stamp 1
#   T5  rewrite: VACUUM FULL / CLUSTER reset stamps to zero
#   T6  WAL replay: physical replica reproduces identical stamps
#   T7  kill-switch transitions (off / observation / full, plan-04 4.4)
#
# Prints one PASS/FAIL line per assertion and exits non-zero on any FAIL.
#
# Env: HEAPND_BIN (default $ROOT/build/install/heapnd/bin),
#      PORT (55419), KEEP (set to keep the temp cluster).
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
HEAPND_BIN=${HEAPND_BIN:-$ROOT/build/install/heapnd/bin}
PORT=${PORT:-55419}
SPORT=$((PORT + 1))
D=$(mktemp -d /tmp/heapnd-stamp.XXXXXX)
KEEP=${KEEP:-}
export PGCONNECT_TIMEOUT=5

PASS=0
FAIL=0
check() { # name expected actual
	if [ "$2" = "$3" ]; then
		echo "PASS $1"
		PASS=$((PASS + 1))
	else
		echo "FAIL $1 (expected [$2] got [$3])"
		FAIL=$((FAIL + 1))
	fi
}

cleanup() {
	$HEAPND_BIN/pg_ctl -D "$D/standby" -m immediate stop >/dev/null 2>&1
	$HEAPND_BIN/pg_ctl -D "$D/data" -m immediate stop >/dev/null 2>&1
	[ -n "$KEEP" ] || rm -rf "$D"
}
trap cleanup EXIT

$HEAPND_BIN/initdb -D "$D/data" -U postgres -N >/dev/null 2>&1
{
	echo "port = $PORT"
	echo "listen_addresses = ''"
	echo "unix_socket_directories = '$D'"
	echo "autovacuum = off"
	echo "fsync = off"
	echo "max_wal_senders = 10"
} >>"$D/data/postgresql.conf"
$HEAPND_BIN/pg_ctl -D "$D/data" -l "$D/primary.log" -w start >/dev/null

PSQL="$HEAPND_BIN/psql -h $D -p $PORT -U postgres -d postgres -X -q -v ON_ERROR_STOP=1 -tA"
PSQLS="$HEAPND_BIN/psql -h $D -p $SPORT -U postgres -d postgres -X -q -v ON_ERROR_STOP=1 -tA"

$PSQL <<'SQL'
CREATE EXTENSION pageinspect;

-- live (xmax-invalid) tuple stamps of a relation, across all pages
CREATE FUNCTION live_stamps(p_rel text) RETURNS TABLE(stamp int, n bigint) AS $$
	SELECT (p.t_infomask2::int & 6144) >> 11, count(*)
	FROM generate_series(0, (pg_relation_size(p_rel)/8192)::int - 1) b,
		 LATERAL heap_page_items(get_raw_page(p_rel, b)) p
	WHERE p.t_infomask & 2048 <> 0
	GROUP BY 1 ORDER BY 1;
$$ LANGUAGE sql;

-- stamp of the single live tuple of a one-row relation
CREATE FUNCTION live_stamp(p_rel text) RETURNS int AS $$
	SELECT (p.t_infomask2::int & 6144) >> 11
	FROM generate_series(0, (pg_relation_size(p_rel)/8192)::int - 1) b,
		 LATERAL heap_page_items(get_raw_page(p_rel, b)) p
	WHERE p.t_infomask & 2048 <> 0
	LIMIT 1;
$$ LANGUAGE sql;

-- burn n transaction IDs (each PERFORM assigns one, each COMMIT ends a xact)
CREATE PROCEDURE burn_xids(n int) LANGUAGE plpgsql AS $$
BEGIN
	FOR i IN 1..n LOOP
		PERFORM txid_current();
		COMMIT;
	END LOOP;
END $$;

SET heapnd.stamp_mode = 'observation';
SQL

echo "# --- T7a: GUC defaults and accepted values"
check "default stamp_mode off" "off" "$($PSQL -c "RESET heapnd.stamp_mode; SHOW heapnd.stamp_mode;")"
check "default decay_mode xid" "xid" "$($PSQL -c "SHOW heapnd.decay_mode;")"
check "default decay_window 100000" "100000" "$($PSQL -c "SHOW heapnd.decay_window;")"
check "default stamp_hot_threshold 2" "2" "$($PSQL -c "SHOW heapnd.stamp_hot_threshold;")"

echo "# --- T1: stamp-zero matrix (mode=observation)"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
-- a stamped source table to test leakage from
CREATE TABLE t_hot (id bigint, v int);
INSERT INTO t_hot VALUES (1, 0);
UPDATE t_hot SET v = 1; UPDATE t_hot SET v = 2; UPDATE t_hot SET v = 3;

CREATE TABLE t_ins (id bigint, v int);
INSERT INTO t_ins VALUES (1, 1), (2, 2);

CREATE TABLE t_isel (id bigint, v int);
INSERT INTO t_isel SELECT * FROM t_hot;

CREATE TABLE t_ctas AS SELECT * FROM t_hot;

CREATE TABLE t_copy (id bigint, v int);
COPY t_copy FROM stdin;
1	1
2	2
\.

BEGIN;
CREATE TABLE t_cf (id bigint, v int);
COPY t_cf FROM stdin WITH (FREEZE);
1	1
\.
COMMIT;

CREATE TYPE comp AS (a int, b text);
CREATE TABLE t_comp (id bigint, c comp);
INSERT INTO t_comp VALUES (1, ROW(1,'x')::comp);

CREATE TABLE t_toast (id bigint, big text);
ALTER TABLE t_toast ALTER COLUMN big SET STORAGE EXTERNAL;	-- no compression: force out-of-line
INSERT INTO t_toast VALUES (1, repeat('x', 100000));

CREATE TABLE t_spec (id bigint primary key, v int);
INSERT INTO t_spec VALUES (1, 1) ON CONFLICT (id) DO NOTHING;

CREATE TABLE tp (id int, v int) PARTITION BY RANGE (id);
CREATE TABLE tp1 PARTITION OF tp FOR VALUES FROM (0) TO (1000);
CREATE TABLE tp2 PARTITION OF tp FOR VALUES FROM (1000) TO (2000);
INSERT INTO tp VALUES (500, 1);
UPDATE tp SET v = 2 WHERE id = 500;				-- stamp 1 in tp1
UPDATE tp SET id = 1500 WHERE id = 500;			-- moves to tp2
SQL

check "t_hot row stamped after 3 updates" "3" "$($PSQL -c "SELECT live_stamp('t_hot');")"
check "INSERT: stamps zero" "0|2" "$($PSQL -c "SELECT * FROM live_stamps('t_ins');")"
check "INSERT SELECT from stamped table: zero" "0|1" "$($PSQL -c "SELECT * FROM live_stamps('t_isel');")"
check "CTAS: zero" "0|1" "$($PSQL -c "SELECT * FROM live_stamps('t_ctas');")"
check "COPY: zero" "0|2" "$($PSQL -c "SELECT * FROM live_stamps('t_copy');")"
check "COPY FREEZE: zero" "0|1" "$($PSQL -c "SELECT * FROM live_stamps('t_cf');")"
check "composite insert: zero" "0" "$($PSQL -c "SELECT live_stamp('t_comp');")"
check "TOAST insert: zero" "0" "$($PSQL -c "SELECT live_stamp('t_toast');")"
check "TOAST actually out-of-line" "t" "$($PSQL -c "SELECT pg_relation_size((SELECT reltoastrelid FROM pg_class WHERE oid='t_toast'::regclass)::regclass) > 0;")"
$PSQL -c "SET heapnd.stamp_mode='observation'; UPDATE t_toast SET id = 2 WHERE id = 1;" >/dev/null
check "TOAST-path update: stamp survives post-TOAST tuple" "1" "$($PSQL -c "SELECT live_stamp('t_toast');")"
check "speculative insert: zero" "0" "$($PSQL -c "SELECT live_stamp('t_spec');")"
check "partition row movement: new lineage zero" "0" "$($PSQL -c "SELECT live_stamp('tp2');")"

echo "# --- T2: propagation, HOT and non-HOT, saturation"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
CREATE TABLE t_prop (id bigint, v int) WITH (fillfactor = 50);
INSERT INTO t_prop VALUES (1, 0);
UPDATE t_prop SET v = 1;
SQL
check "first update: stamp 1" "1" "$($PSQL -c "SELECT live_stamp('t_prop');")"
$PSQL -c "SET heapnd.stamp_mode='observation'; UPDATE t_prop SET v = 2;" >/dev/null
check "second update: stamp 2" "2" "$($PSQL -c "SELECT live_stamp('t_prop');")"
$PSQL -c "SET heapnd.stamp_mode='observation'; UPDATE t_prop SET v = 3;" >/dev/null
check "third update: stamp 3" "3" "$($PSQL -c "SELECT live_stamp('t_prop');")"
$PSQL -c "SET heapnd.stamp_mode='observation'; UPDATE t_prop SET v = 4;" >/dev/null
check "fourth update: saturates at 3" "3" "$($PSQL -c "SELECT live_stamp('t_prop');")"
check "updates stayed on one page (HOT)" "1" "$($PSQL -c "SELECT pg_relation_size('t_prop')/8192;")"

$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
CREATE TABLE t_nhot (id bigint, v int);
CREATE INDEX ON t_nhot (v);			-- index on the updated column: never HOT
INSERT INTO t_nhot VALUES (1, 0);
UPDATE t_nhot SET v = 1;
UPDATE t_nhot SET v = 2;
SQL
check "non-HOT update propagates stamp" "2" "$($PSQL -c "SELECT live_stamp('t_nhot');")"
check "single update never exceeds stamp 1" "t" "$($PSQL -c "SET heapnd.stamp_mode='observation'; CREATE TABLE t_one (id bigint, v int); INSERT INTO t_one VALUES (1,0); UPDATE t_one SET v=1; SELECT live_stamp('t_one') = 1;")"

echo "# --- T3: decay (xid mode, small window)"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
SET heapnd.decay_window = 20;
CREATE TABLE t_dec (id bigint, v int);
INSERT INTO t_dec VALUES (1, 0);
UPDATE t_dec SET v = 1; UPDATE t_dec SET v = 2; UPDATE t_dec SET v = 3;
CALL burn_xids(50);					-- age ~51: decay 2 -> stamp 2
UPDATE t_dec SET v = 4;
SQL
check "decay window 20, age 51: 3 -> 2" "2" "$($PSQL -c "SELECT live_stamp('t_dec');")"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
SET heapnd.decay_window = 20;
CALL burn_xids(100);				-- age ~101: decay 5 -> 0 -> stamp 1
UPDATE t_dec SET v = 5;
SQL
check "decay window 20, age 101: 2 -> 1" "1" "$($PSQL -c "SELECT live_stamp('t_dec');")"

$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
SET heapnd.decay_mode = 'none';
CREATE TABLE t_ndec (id bigint, v int);
INSERT INTO t_ndec VALUES (1, 0);
UPDATE t_ndec SET v = 1; UPDATE t_ndec SET v = 2; UPDATE t_ndec SET v = 3;
CALL burn_xids(100);
UPDATE t_ndec SET v = 4;
SQL
check "decay_mode none: saturates, never decays" "3" "$($PSQL -c "SELECT live_stamp('t_ndec');")"

echo "# --- T4: freeze restarts at stamp 1"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
CREATE TABLE t_frz (id bigint, v int);
INSERT INTO t_frz VALUES (1, 0);
UPDATE t_frz SET v = 1; UPDATE t_frz SET v = 2;
VACUUM (FREEZE, INDEX_CLEANUP OFF) t_frz;
UPDATE t_frz SET v = 3;
SQL
check "frozen tuple update: stamp 1" "1" "$($PSQL -c "SELECT live_stamp('t_frz');")"

echo "# --- T5: rewrite resets stamps"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
CREATE TABLE t_rw (id bigint, v int);
INSERT INTO t_rw VALUES (1, 0), (2, 0);
UPDATE t_rw SET v = 9;
UPDATE t_rw SET v = 10;
VACUUM FULL t_rw;
SQL
check "VACUUM FULL resets stamps" "0|2" "$($PSQL -c "SELECT * FROM live_stamps('t_rw');")"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
UPDATE t_rw SET v = 11;
UPDATE t_rw SET v = 12;
CREATE INDEX t_rw_id ON t_rw (id);
CLUSTER t_rw USING t_rw_id;
SQL
check "CLUSTER resets stamps" "0|2" "$($PSQL -c "SELECT * FROM live_stamps('t_rw');")"

echo "# --- T6: physical WAL replay reproduces stamps"
$HEAPND_BIN/pg_basebackup -h "$D" -p $PORT -U postgres -D "$D/standby" -R -X stream >/dev/null 2>&1
{
	echo "port = $SPORT"
	echo "listen_addresses = ''"
	echo "unix_socket_directories = '$D'"
} >>"$D/standby/postgresql.auto.conf"
$HEAPND_BIN/pg_ctl -D "$D/standby" -l "$D/standby.log" -w start >/dev/null
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
CREATE TABLE t_rep (id bigint, v int);
INSERT INTO t_rep VALUES (1, 0), (2, 0), (3, 0);
UPDATE t_rep SET v = 1 WHERE id = 1;
UPDATE t_rep SET v = 2 WHERE id = 1;
UPDATE t_rep SET v = 9 WHERE id = 2;
SQL
PRIMARY_LSN=$($PSQL -c "SELECT pg_current_wal_lsn();")
i=0
while [ $i -lt 300 ]; do
	REPLAY_LSN=$($PSQLS -c "SELECT pg_last_wal_replay_lsn();" 2>/dev/null)
	[ "$REPLAY_LSN" = "$PRIMARY_LSN" ] && break
	sleep 0.2
	i=$((i + 1))
done
check "standby caught up" "$PRIMARY_LSN" "$REPLAY_LSN"
check "standby stamp histogram matches primary" \
	"$($PSQL -c "SELECT * FROM live_stamps('t_rep');")" \
	"$($PSQLS -c "SELECT * FROM live_stamps('t_rep');")"
check "standby histogram is non-trivial (0/1/2 present)" "0|1
1|1
2|1" "$($PSQLS -c "SELECT * FROM live_stamps('t_rep');")"

echo "# --- T7b: kill-switch transitions"
$PSQL <<'SQL'
CREATE TABLE t_kill (id bigint, v int);
INSERT INTO t_kill VALUES (1, 0);	-- mode off: no stamps written
UPDATE t_kill SET v = 1;
UPDATE t_kill SET v = 2;
SQL
check "mode off: updates leave stamp 0" "0" "$($PSQL -c "SELECT live_stamp('t_kill');")"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'observation';
UPDATE t_kill SET v = 3;
SQL
check "off -> observation: writes resume at 1" "1" "$($PSQL -c "SELECT live_stamp('t_kill');")"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'off';		-- Policy B: new versions stamped 0
UPDATE t_kill SET v = 4;
SQL
check "observation -> off: new version stamped 0" "0" "$($PSQL -c "SELECT live_stamp('t_kill');")"
$PSQL <<'SQL'
SET heapnd.stamp_mode = 'full';		-- steering path must not error
UPDATE t_kill SET v = 5;
UPDATE t_kill SET v = 6;
SQL
check "full mode: stamps written (2)" "2" "$($PSQL -c "SELECT live_stamp('t_kill');")"
check "full mode: tuple still readable" "6" "$($PSQL -c "SELECT v FROM t_kill;")"

echo "# --- done: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
