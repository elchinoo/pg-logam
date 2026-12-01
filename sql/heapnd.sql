\set VERBOSITY terse
CREATE EXTENSION heapnd;
CREATE FUNCTION heapnd_test_st(n text) RETURNS bigint LANGUAGE sql AS
$$ SELECT value FROM heapnd_stats() WHERE name = n $$;

SELECT amname, amtype FROM pg_am WHERE amname = 'heapnd';

-- Most tests below look at range placement from the first insert, so the warm-up threshold is 0 for
-- them (also after \c, hence the database-level setting); it has its own test further down.
DO $$ BEGIN EXECUTE format('ALTER DATABASE %I SET heapnd.warmup_kb = 0', current_database()); END $$;
SET heapnd.warmup_kb = 0;

-- ---------------------------------------------------------------------
-- Basic DML round trip, including indexes, UPDATE and DELETE
-- ---------------------------------------------------------------------
CREATE TABLE l (id int PRIMARY KEY, v int, pad text) USING heapnd;
SELECT c.relname, a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.relname = 'l';

INSERT INTO l SELECT g, 0, repeat('x', 50) FROM generate_series(1, 1000) g;
UPDATE l SET v = v + 1 WHERE id <= 10;
UPDATE l SET v = v + 1 WHERE id <= 10;
DELETE FROM l WHERE id > 990;
SELECT count(*), sum(v) FROM l;
SET enable_seqscan = off;
SELECT id, v FROM l WHERE id IN (1, 10, 11, 991) ORDER BY id;   -- index scan
RESET enable_seqscan;

-- index builds (plain and concurrent) scan the table via the AM
CREATE INDEX l_v_idx ON l (v);
CREATE INDEX CONCURRENTLY l_v_idx2 ON l (v) WHERE v > 0;
REINDEX TABLE CONCURRENTLY l;
SELECT count(*) FROM l WHERE v > 0;

-- upsert goes through the speculative insertion path
INSERT INTO l VALUES (1, 100, 'a') ON CONFLICT (id) DO UPDATE SET v = l.v + EXCLUDED.v;
INSERT INTO l VALUES (2000, 5, 'b') ON CONFLICT (id) DO UPDATE SET v = l.v + EXCLUDED.v;
SELECT id, v FROM l WHERE id IN (1, 2000) ORDER BY id;

-- ---------------------------------------------------------------------
-- COPY (multi_insert), CTAS, TOAST
-- ---------------------------------------------------------------------
CREATE TABLE c (a int, b text) USING heapnd;
COPY c FROM STDIN;
1	one
2	two
3	three
\.
SELECT * FROM c ORDER BY a;

-- CTAS and matview refresh insert row by row through tuple_insert with a BulkInsertState,
-- which heapnd deliberately leaves to heap (no range placement).  Pin that down: after a
-- reset, all 500 CTAS rows went through heapnd's tuple_insert (insert_calls) but none of
-- them asked for a page (placement_rows = 0).
SELECT heapnd_stats_reset();
CREATE TABLE ctas USING heapnd AS SELECT g AS a FROM generate_series(1, 500) g;
SELECT count(*), a.amname FROM ctas, pg_class k, pg_am a
 WHERE k.relname = 'ctas' AND a.oid = k.relam GROUP BY a.amname;
DO $$
BEGIN
    IF heapnd_test_st('insert_calls') IS DISTINCT FROM 500
       OR heapnd_test_st('placement_rows') IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'CTAS should bypass heapnd placement (tuple_insert with a BulkInsertState)';
    END IF;
END $$;

CREATE TABLE big (id int, doc text) USING heapnd;
INSERT INTO big SELECT g, repeat(md5(g::text), 2000) FROM generate_series(1, 20) g;
SELECT count(*), min(length(doc)) FROM big;
-- the TOAST table of a heapnd table is a plain heap table
SELECT a.amname FROM pg_class k
  JOIN pg_class t ON t.oid = k.reltoastrelid
  JOIN pg_am a ON a.oid = t.relam
 WHERE k.relname = 'big';

-- ---------------------------------------------------------------------
-- Placement: after DELETE + VACUUM leaves holes, heap refills the holes
-- (rewriting old pages) while heapnd only touches the tail.
-- ---------------------------------------------------------------------
CREATE TABLE p_heap (id int, pad text) USING heap;
CREATE TABLE p_log  (id int, pad text) USING heapnd;
INSERT INTO p_heap SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;
INSERT INTO p_log  SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;
DELETE FROM p_heap WHERE id % 2 = 0;
DELETE FROM p_log  WHERE id % 2 = 0;
VACUUM p_heap;
VACUUM p_log;

CREATE TEMP TABLE last_old AS
SELECT 'heap'::text AS am, max((ctid::text::point)[0]::int) AS blk FROM p_heap
UNION ALL
SELECT 'heapnd', max((ctid::text::point)[0]::int) FROM p_log;

INSERT INTO p_heap SELECT g, repeat('y', 100) FROM generate_series(100001, 105000) g;
INSERT INTO p_log  SELECT g, repeat('y', 100) FROM generate_series(100001, 105000) g;

-- heap refills holes in old pages; heapnd only writes at or after the last page that held data
SELECT 'heap' AS am,
       min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'heap') AS touches_old_pages
  FROM p_heap WHERE id > 100000
UNION ALL
SELECT 'heapnd',
       min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'heapnd')
  FROM p_log WHERE id > 100000;

-- heapnd never fills the half-empty holes in the middle of the table: new rows
-- land at or after the last page that held data (it may keep filling that page)
CREATE TEMP TABLE last_blk AS
SELECT max((ctid::text::point)[0]::int) AS blk FROM p_log;
INSERT INTO p_log SELECT g, 'z' FROM generate_series(200001, 200010) g;
SELECT min((ctid::text::point)[0]::int) >= (SELECT blk FROM last_blk) AS single_inserts_stay_at_tail
  FROM p_log WHERE id > 200000;
-- same for bulk loads
CREATE TEMP TABLE last_blk2 AS
SELECT max((ctid::text::point)[0]::int) AS blk FROM p_log;
COPY p_log FROM STDIN;
300001	c
300002	c
300003	c
\.
SELECT min((ctid::text::point)[0]::int) >= (SELECT blk FROM last_blk2) AS copy_stays_at_tail
  FROM p_log WHERE id > 300000;

-- escape hatch: heapnd.reuse_free_space restores heap's hole filling
SET heapnd.reuse_free_space = on;
INSERT INTO p_log SELECT g, repeat('w', 100) FROM generate_series(400001, 402000) g;
RESET heapnd.reuse_free_space;
SELECT min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'heapnd') AS reuse_guc_fills_holes
  FROM p_log WHERE id > 400000;

-- ---------------------------------------------------------------------
-- Table rewrites and AM switching, partitioning, truncate
-- ---------------------------------------------------------------------
VACUUM FULL p_log;
SELECT count(*) FROM p_log;
ALTER TABLE c SET ACCESS METHOD heap;
SELECT a.amname FROM pg_class k JOIN pg_am a ON a.oid = k.relam WHERE k.relname = 'c';
ALTER TABLE c SET ACCESS METHOD heapnd;
SELECT count(*) FROM c;

CREATE TABLE ev (ts int, msg text) PARTITION BY RANGE (ts);
CREATE TABLE ev_1 PARTITION OF ev FOR VALUES FROM (0) TO (100) USING heapnd;
CREATE TABLE ev_2 PARTITION OF ev FOR VALUES FROM (100) TO (200) USING heap;
INSERT INTO ev SELECT g, 'm' FROM generate_series(0, 199) g;
SELECT tableoid::regclass, count(*) FROM ev GROUP BY 1 ORDER BY 1;

TRUNCATE l;
SELECT count(*) FROM l;

-- ---------------------------------------------------------------------
-- Recycling: a TTL-style table (delete the oldest, vacuum, insert) must
-- stop growing; with recycling off it keeps growing. New rows go to the
-- vacated (empty) pages, in order.
-- ---------------------------------------------------------------------
CREATE TABLE ttl (id int, pad text) USING heapnd;
INSERT INTO ttl SELECT g, repeat('x', 100) FROM generate_series(1, 40000) g;
CREATE TEMP TABLE ttl_size AS SELECT pg_relation_size('ttl') AS bytes;
DELETE FROM ttl WHERE id <= 30000;
VACUUM ttl;
INSERT INTO ttl SELECT g, repeat('y', 100) FROM generate_series(40001, 70000) g;
SELECT pg_relation_size('ttl') <= (SELECT bytes FROM ttl_size) * 1.1 AS recycled_no_growth;
SELECT count(*) AS rows_after, count(*) FILTER (WHERE id > 40000) AS new_rows FROM ttl;

SET heapnd.recycle_run_pages = 0;
DELETE FROM ttl WHERE id <= 70000 - 10000;
VACUUM ttl;
CREATE TEMP TABLE ttl_size2 AS SELECT pg_relation_size('ttl') AS bytes;
INSERT INTO ttl SELECT g, repeat('z', 100) FROM generate_series(80001, 110000) g;
SELECT pg_relation_size('ttl') > (SELECT bytes FROM ttl_size2) * 1.5 AS no_recycling_grows;
RESET heapnd.recycle_run_pages;

-- recycled pages are rewritten completely, and the data survives
SELECT count(*) = count(DISTINCT id) AS ids_unique FROM ttl;
VACUUM FULL ttl;
SELECT count(*) FROM ttl;

-- a table whose rows are larger than a page's reserve still behaves (toast path, fillfactor)
CREATE TABLE ff (id int, pad text) USING heapnd WITH (fillfactor = 50);
INSERT INTO ff SELECT g, repeat('f', 200) FROM generate_series(1, 5000) g;
SELECT count(*) FROM ff;
SELECT max(c) <= 4096 / 200 + 1 AS fillfactor_respected FROM
  (SELECT count(*) AS c FROM ff GROUP BY (ctid::text::point)[0]) s;

-- placement feedback: every row of a request is matched or missed, and ranges never exceed the maximum
SELECT heapnd_test_st('placement_rows') > 0 AS asked_for_pages,
       heapnd_test_st('placement_rows_matched') + heapnd_test_st('placement_rows_missed') = heapnd_test_st('placement_rows') AS matched_plus_missed_equal_rows,
       heapnd_test_st('placement_rows_matched')::numeric / heapnd_test_st('placement_rows') > 0.9 AS placement_success_above_90pct,
       heapnd_test_st('max_range_pages') <= current_setting('heapnd.extend_pages')::int AS ranges_within_cap,
       heapnd_test_st('ranges_extended') > 0 AS extended;
SELECT heapnd_stats_reset();
SELECT sum(value) AS all_counters_zero_after_reset FROM heapnd_stats();


-- ---------------------------------------------------------------------
-- Admission: a recycled page must still meet the policy that selected it
-- ---------------------------------------------------------------------
-- Exactly one run of 32 empty pages (blocks 100..131), so both sessions are forced onto the same pages.
-- Session A fills the first page almost completely, leaving its FSM entry stale (it still says "empty").
-- Each step runs in a fresh connection: the session that built the table still holds a cursor on its tail.
CREATE TABLE adm (id int, pad text) USING heapnd;
INSERT INTO adm SELECT g, repeat('x', 100) FROM generate_series(1, 40000) g;
DELETE FROM adm WHERE (ctid::text::point)[0]::int BETWEEN 100 AND 131;
VACUUM adm;
\c
SET heapnd.recycle_run_pages = 32;
INSERT INTO adm SELECT g, 'A' FROM generate_series(100001, 100200) g;
\c
SET heapnd.recycle_run_pages = 32;
INSERT INTO adm SELECT g, 'B' FROM generate_series(200001, 200010) g;
SELECT count(*) AS b_rows_on_pages_a_already_filled
  FROM adm b WHERE b.pad = 'B'
   AND (b.ctid::text::point)[0] IN (SELECT (a.ctid::text::point)[0] FROM adm a WHERE a.pad = 'A');
SELECT heapnd_test_st('stale_fsm_entries') > 0 AS stale_fsm_entry_detected;
DROP TABLE adm;

-- ---------------------------------------------------------------------
-- A cursor honours placement-GUC changes, including reverts after a savepoint rollback
-- ---------------------------------------------------------------------
CREATE TABLE gucc (id int, pad text) USING heapnd;
INSERT INTO gucc SELECT g, repeat('x', 100) FROM generate_series(1, 40000) g;
DELETE FROM gucc WHERE (ctid::text::point)[0]::int BETWEEN 100 AND 170;
VACUUM gucc;
\c
CREATE TEMP TABLE gucc_len AS SELECT pg_relation_size('gucc') / 8192 AS pages;
SET heapnd.recycle_run_pages = 32;
INSERT INTO gucc SELECT g, 'first' FROM generate_series(100001, 100100) g;
SELECT max((ctid::text::point)[0]::int) < (SELECT pages FROM gucc_len) AS first_batch_recycled
  FROM gucc WHERE pad = 'first';
-- recycling switched off: the rest of the recycled run must not be consumed
SET heapnd.recycle_run_pages = 0;
INSERT INTO gucc SELECT g, 'second' FROM generate_series(200001, 200100) g;
SELECT min((ctid::text::point)[0]::int) >= (SELECT pages FROM gucc_len) AS second_batch_not_recycled
  FROM gucc WHERE pad = 'second';
-- re-enabled by rolling a SET LOCAL back: the policy is back, so recycling resumes once the cursor's
-- current extended range (kept on purpose: its pages are valid) is used up
SET heapnd.recycle_run_pages = 32;
BEGIN;
SAVEPOINT s;
SET LOCAL heapnd.recycle_run_pages = 0;
INSERT INTO gucc SELECT g, 'inside' FROM generate_series(300001, 300010) g;
ROLLBACK TO s;
INSERT INTO gucc SELECT g, 'after' FROM generate_series(400001, 403000) g;
COMMIT;
SELECT min((ctid::text::point)[0]::int) < (SELECT pages FROM gucc_len) AS recycling_resumed_after_revert
  FROM gucc WHERE pad = 'after';
-- fsm_fallback: with no recycled run available heap's own free space map is used instead of extending
-- (fresh connection: a cursor that still holds a range does not consult the policy until it is used up)
\c
SET heapnd.recycle_run_pages = 0;
SET heapnd.fsm_fallback = on;
CREATE TEMP TABLE gucc_len2 AS SELECT pg_relation_size('gucc') / 8192 AS pages;
INSERT INTO gucc SELECT g, 'fallback' FROM generate_series(500001, 500100) g;
SELECT heapnd_test_st('fsm_fallbacks') > 0 AS fsm_fallbacks_counted;
SELECT min((ctid::text::point)[0]::int) < (SELECT pages FROM gucc_len2) AS fallback_reused_existing_space
  FROM gucc WHERE pad = 'fallback';
RESET heapnd.fsm_fallback;
RESET heapnd.recycle_run_pages;
DROP TABLE gucc;

-- ---------------------------------------------------------------------
-- Wide tuples and low fillfactors: space stays near heap's, and the estimate is refreshed
-- ---------------------------------------------------------------------
CREATE TABLE wide_res (width int, ff int, kind text, heap_pages int, heapnd_pages int);
DO $$
DECLARE
    w int; f int; kind text; n int; hp int; lp int;
BEGIN
    FOREACH w IN ARRAY ARRAY[128, 512, 2000, 4000, 7000] LOOP
        FOREACH f IN ARRAY ARRAY[50, 70, 90, 100] LOOP
            FOREACH kind IN ARRAY ARRAY['plain', 'compressible'] LOOP
                CONTINUE WHEN kind = 'compressible' AND w < 4000;   -- below the TOAST threshold nothing is compressed
                n := GREATEST(40, 300000 / w);
                EXECUTE format('CREATE TEMP TABLE wh (id int, pad text) WITH (fillfactor = %s)', f);
                EXECUTE format('CREATE TEMP TABLE wl (id int, pad text) USING heapnd WITH (fillfactor = %s)', f);
                IF kind = 'plain' THEN
                    EXECUTE 'ALTER TABLE wh ALTER COLUMN pad SET STORAGE PLAIN';
                    EXECUTE 'ALTER TABLE wl ALTER COLUMN pad SET STORAGE PLAIN';
                END IF;
                EXECUTE format('INSERT INTO wh SELECT g, substr(repeat(md5(g::text), %s), 1, %s) FROM generate_series(1, %s) g', w / 32 + 1, w, n);
                EXECUTE format('INSERT INTO wl SELECT g, substr(repeat(md5(g::text), %s), 1, %s) FROM generate_series(1, %s) g', w / 32 + 1, w, n);
                hp := pg_relation_size('wh') / 8192;
                lp := pg_relation_size('wl') / 8192;
                INSERT INTO wide_res VALUES (w, f, kind, hp, lp);
                DROP TABLE wh, wl;
            END LOOP;
        END LOOP;
    END LOOP;
END $$;
-- one range of slack (32 pages) plus 10% is the allowance
SELECT count(*) AS combinations,
       count(*) FILTER (WHERE heapnd_pages <= heap_pages * 1.1 + 34) AS within_allowance
  FROM wide_res;
SELECT width, ff, kind, heap_pages, heapnd_pages FROM wide_res WHERE heapnd_pages > heap_pages * 1.1 + 34 ORDER BY 1, 2, 3;
DROP TABLE wide_res;
-- a non-toastable 7000-byte tuple fits one per page whatever the fillfactor; the placement estimate
-- must not keep offering a page that is already used up
CREATE TABLE wide1 (id int, pad text) USING heapnd WITH (fillfactor = 50);
ALTER TABLE wide1 ALTER COLUMN pad SET STORAGE PLAIN;
SELECT heapnd_stats_reset();
DO $$ BEGIN FOR i IN 1..60 LOOP INSERT INTO wide1 VALUES (i, repeat('x', 7000)); END LOOP; END $$;
SELECT heapnd_test_st('placement_rows_missed')::numeric / heapnd_test_st('placement_rows') < 0.1 AS wide_tuple_miss_rate_below_10pct;
DROP TABLE wide1;

-- ---------------------------------------------------------------------
-- Bulk inserts: policies, counters, and content identical to heap
-- ---------------------------------------------------------------------
CREATE TABLE bk_h (id int, pad text);
CREATE TABLE bk_r (id int, pad text) USING heapnd;
CREATE TABLE bk_n (id int, pad text) USING heapnd;
CREATE TABLE bk_p (id int, pad text) USING heapnd;
CREATE TEMP TABLE bulk_src AS
  SELECT g AS id, repeat('b', CASE WHEN g % 7 = 0 THEN 3000 WHEN g % 3 = 0 THEN 400 ELSE 20 END) AS pad
    FROM generate_series(1, 3000) g;
SELECT heapnd_stats_reset();
INSERT INTO bk_h SELECT * FROM bulk_src;
INSERT INTO bk_r SELECT * FROM bulk_src;      -- INSERT..SELECT goes through single-tuple inserts
SET heapnd.bulk_policy = 'native';
INSERT INTO bk_n SELECT * FROM bulk_src;
SET heapnd.bulk_policy = 'heap';
INSERT INTO bk_p SELECT * FROM bulk_src;
RESET heapnd.bulk_policy;
SELECT (SELECT count(*) FROM bk_h) AS h, (SELECT count(*) FROM bk_r) AS r, (SELECT count(*) FROM bk_n) AS n, (SELECT count(*) FROM bk_p) AS p;
SELECT count(*) AS differences FROM (
  (SELECT * FROM bk_h EXCEPT ALL SELECT * FROM bk_r) UNION ALL (SELECT * FROM bk_r EXCEPT ALL SELECT * FROM bk_h)
  UNION ALL (SELECT * FROM bk_h EXCEPT ALL SELECT * FROM bk_n) UNION ALL (SELECT * FROM bk_n EXCEPT ALL SELECT * FROM bk_h)
  UNION ALL (SELECT * FROM bk_h EXCEPT ALL SELECT * FROM bk_p) UNION ALL (SELECT * FROM bk_p EXCEPT ALL SELECT * FROM bk_h)) d;
-- COPY goes through multi_insert: pieces are counted per row, and a miss splits a piece
SELECT heapnd_stats_reset();
CREATE TABLE bk_c (id int, pad text) USING heapnd;
COPY bk_c FROM STDIN;
1	aaaaaaaaaa
2	bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
3	c
\.
SELECT heapnd_test_st('bulk_calls') >= 1 AS bulk_call_seen,
       heapnd_test_st('bulk_pieces') >= 1 AS pieces_counted,
       heapnd_test_st('placement_rows') = 3 AS rows_counted_individually,
       heapnd_test_st('placement_rows_matched') + heapnd_test_st('placement_rows_missed') = heapnd_test_st('placement_rows') AS rows_add_up;
SELECT count(*) FROM bk_c;
-- COPY FREEZE keeps working on heapnd
BEGIN;
CREATE TABLE bk_f (id int, pad text) USING heapnd;
COPY bk_f FROM STDIN (FREEZE);
1	x
2	y
\.
COMMIT;
SELECT count(*) AS frozen_copy_rows FROM bk_f;
DROP TABLE bk_h, bk_r, bk_n, bk_p, bk_c, bk_f;
SET heapnd.bulk_policy = 'nope';

-- ---------------------------------------------------------------------
-- rd_tableam swap during index builds is undone on errors and cancellation
-- ---------------------------------------------------------------------
CREATE FUNCTION boom(int) RETURNS int IMMUTABLE LANGUAGE plpgsql AS
$$ BEGIN IF $1 = 5 THEN RAISE EXCEPTION 'boom on 5'; END IF; RETURN $1; END $$;
CREATE TABLE ix (id int, pad text) USING heapnd;
INSERT INTO ix SELECT g, 'x' FROM generate_series(1, 20) g;
CREATE INDEX ix_boom ON ix (boom(id));                       -- fails inside the build
CREATE INDEX ix_ok_expr ON ix ((id * 2));                    -- expression index
CREATE INDEX ix_ok_part ON ix (id) WHERE id > 10;            -- partial index
SELECT heapnd_stats_reset();
INSERT INTO ix SELECT g, 'y' FROM generate_series(21, 30) g; -- placement still heapnd's after the error
SELECT heapnd_test_st('placement_rows') = 10 AS insert_still_goes_through_logam;
-- the build evaluates the (deliberately slow) expression for every row, so the timeout always
-- cancels it in the middle of the scan, never before it starts or after it finishes
CREATE FUNCTION slow_id(int) RETURNS int IMMUTABLE LANGUAGE plpgsql AS
$$ BEGIN PERFORM pg_sleep(0.05); RETURN $1; END $$;
SET statement_timeout = '200ms';
CREATE INDEX ix_cancelled ON ix (slow_id(id));
RESET statement_timeout;
SELECT to_regclass('ix_cancelled') IS NULL AS cancelled_build_left_no_index;
DROP FUNCTION slow_id(int);
SELECT heapnd_stats_reset();
INSERT INTO ix SELECT g, 'z' FROM generate_series(31, 40) g;
SELECT heapnd_test_st('placement_rows') = 10 AS insert_still_goes_through_heapnd_after_cancel;
SELECT count(*) AS rows_after FROM ix;
DROP TABLE ix;
DROP FUNCTION boom(int);

-- ---------------------------------------------------------------------
-- Idle reset: a cursor that has been quiet starts over with the smallest range
-- ---------------------------------------------------------------------
CREATE TABLE idl (id int, pad text) USING heapnd;
SET heapnd.idle_reset_ms = 50;
INSERT INTO idl SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;   -- ramps the range size up
SELECT heapnd_test_st('max_range_pages') > 2 AS ramped_up;
SELECT pg_sleep(0.2);
CREATE TEMP TABLE idl_mark AS SELECT heapnd_test_st('pages_extended') AS before;
DO $$
DECLARE b bigint; a bigint; i int := 0;
BEGIN
    SELECT value INTO b FROM heapnd_stats() WHERE name = 'pages_extended';
    LOOP
        INSERT INTO idl VALUES (0, repeat('x', 100));
        SELECT value INTO a FROM heapnd_stats() WHERE name = 'pages_extended';
        EXIT WHEN a > b;
        i := i + 1;
        IF i > 10000 THEN
            RAISE EXCEPTION 'no new range was extended after the idle reset';
        END IF;
    END LOOP;
    CREATE TEMP TABLE idl_first_range AS SELECT a - b AS pages;
END $$;
SELECT pages AS first_range_after_idle FROM idl_first_range;
RESET heapnd.idle_reset_ms;
DROP TABLE idl;

-- ---------------------------------------------------------------------
-- Differential test: identical statements on heap and heapnd leave identical contents
-- ---------------------------------------------------------------------
CREATE TABLE dif_h (id int PRIMARY KEY, v int, pad text);
CREATE TABLE dif_l (id int PRIMARY KEY, v int, pad text) USING heapnd;
DO $$
DECLARE t text; stmts text[];
BEGIN
    FOREACH t IN ARRAY ARRAY['dif_h', 'dif_l'] LOOP
        EXECUTE format('INSERT INTO %I SELECT g, g %% 10, repeat(md5(g::text), 1 + g %% 5) FROM generate_series(1, 5000) g', t);
        EXECUTE format('UPDATE %I SET v = v + 1, pad = pad || ''u'' WHERE id %% 3 = 0', t);
        EXECUTE format('DELETE FROM %I WHERE id %% 7 = 0', t);
        EXECUTE format('INSERT INTO %I SELECT g, 0, ''again'' FROM generate_series(1, 6000, 7) g ON CONFLICT (id) DO UPDATE SET v = %I.v + 100', t, t);
        BEGIN
            EXECUTE format('INSERT INTO %I SELECT g, 9, ''rolled back'' FROM generate_series(7001, 7100) g', t);
            RAISE EXCEPTION 'undo';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        EXECUTE format('DELETE FROM %I WHERE id %% 11 = 0 AND id > 3000', t);
        EXECUTE format('INSERT INTO %I SELECT g, g %% 4, ''late'' FROM generate_series(8001, 9000) g', t);
    END LOOP;
END $$;
VACUUM dif_h, dif_l;
INSERT INTO dif_h SELECT g, 1, 'after vacuum' FROM generate_series(20001, 20500) g;
INSERT INTO dif_l SELECT g, 1, 'after vacuum' FROM generate_series(20001, 20500) g;
SELECT (SELECT count(*) FROM dif_h) = (SELECT count(*) FROM dif_l) AS same_count,
       (SELECT count(*) FROM ((SELECT * FROM dif_h EXCEPT ALL SELECT * FROM dif_l)
                              UNION ALL (SELECT * FROM dif_l EXCEPT ALL SELECT * FROM dif_h)) d) AS differing_rows;
DROP TABLE dif_h, dif_l;

-- A stale FSM entry for block zero still needs admission on a fresh cursor.
CREATE TABLE admission_probe (payload text) USING heapnd;
ALTER TABLE admission_probe ALTER COLUMN payload SET STORAGE PLAIN;
SET heapnd.reuse_free_space = on;
INSERT INTO admission_probe VALUES ('seed');
DELETE FROM admission_probe;
VACUUM (TRUNCATE FALSE) admission_probe;
INSERT INTO admission_probe VALUES (repeat('a', 1200));
BEGIN;
SET LOCAL heapnd.reuse_free_space = off;
SET LOCAL heapnd.recycle_run_pages = 0;
SET LOCAL heapnd.reuse_min_free_pct = 90;
SET LOCAL heapnd.fsm_fallback = off;
DO $$
BEGIN
    PERFORM heapnd_stats_reset();
    INSERT INTO admission_probe VALUES ('probe');
    IF heapnd_test_st('stale_fsm_entries') IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'recycled block zero was not checked against the admission threshold';
    END IF;
END $$;
COMMIT;
RESET heapnd.reuse_free_space;
DROP TABLE admission_probe;
-- ---------------------------------------------------------------------
-- Warm-up: a backend that has placed little shares heap's pages instead of stranding a range
-- ---------------------------------------------------------------------
CREATE TABLE wu (id int, pad text) USING heapnd;
\c -
SET heapnd.warmup_kb = 64;
INSERT INTO wu VALUES (1, repeat('x', 100));
SELECT heapnd_test_st('probation_ops') AS probation_ops, heapnd_test_st('ranges_extended') AS ranges_extended;
\c -
SET heapnd.warmup_kb = 64;
INSERT INTO wu VALUES (2, repeat('x', 100));
\c -
SET heapnd.warmup_kb = 64;
INSERT INTO wu VALUES (3, repeat('x', 100));
SELECT count(*) AS rows, pg_relation_size('wu') / current_setting('block_size')::int AS pages
  FROM wu;                                              -- three connections, one shared page
-- the same backend keeps writing: after 64 kB it starts ranges
INSERT INTO wu SELECT g, repeat('x', 100) FROM generate_series(4, 1000) g;
SELECT heapnd_test_st('ranges_extended') >= 1 AS ranges_started,
       heapnd_test_st('probation_ops') BETWEEN 2 AND 999 AS probation_was_short;
-- a COPY batch below the threshold goes to heap, a large one does not
\c -
SET heapnd.warmup_kb = 64;
COPY wu FROM STDIN;
2000	a
2001	b
\.
SELECT heapnd_test_st('bulk_calls') AS bulk_calls, heapnd_test_st('probation_ops') AS probation_ops,
       heapnd_test_st('ranges_extended') AS ranges_extended;
INSERT INTO wu SELECT g, repeat('x', 100) FROM generate_series(3000, 4000) g;
SELECT heapnd_test_st('ranges_extended') >= 1 AS ranges_after_warm_up;
-- 0 turns the warm-up off
\c -
SET heapnd.warmup_kb = 0;
INSERT INTO wu VALUES (5000, 'z');
SELECT heapnd_test_st('probation_ops') AS probation_ops, heapnd_test_st('ranges_extended') AS ranges_extended;
SELECT count(*) AS rows FROM wu;
DROP TABLE wu;
SET heapnd.warmup_kb = 0;

-- ---------------------------------------------------------------------
-- Interoperability with heap's own commands and scan types
-- ---------------------------------------------------------------------
-- temporary relation: vacuum frees pages, inserts reuse them
CREATE TEMP TABLE io_t (id int, pad text) USING heapnd;
INSERT INTO io_t SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;
DELETE FROM io_t WHERE id % 2 = 0;
VACUUM io_t;
INSERT INTO io_t SELECT g, repeat('y', 100) FROM generate_series(1, 10000) g;
SELECT count(*) AS temp_rows FROM io_t;
DROP TABLE io_t;

-- rewrites and access-method changes in both directions, with out-of-line (TOAST) values
CREATE TABLE io_w (id int PRIMARY KEY, p text) USING heapnd;
INSERT INTO io_w SELECT g, (SELECT string_agg(md5(g::text || i), '') FROM generate_series(1, 200) i)
  FROM generate_series(1, 100) g;
SELECT count(*) AS rows, sum(length(p)) AS payload_bytes FROM io_w;
ALTER TABLE io_w SET ACCESS METHOD heap;
SELECT amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam WHERE c.relname = 'io_w';
INSERT INTO io_w SELECT g, 'heap' FROM generate_series(101, 110) g;
ALTER TABLE io_w SET ACCESS METHOD heapnd;
INSERT INTO io_w SELECT g, 'heapnd' FROM generate_series(111, 120) g;
VACUUM FULL io_w;
INSERT INTO io_w SELECT g, 'vf' FROM generate_series(121, 130) g;
CLUSTER io_w USING io_w_pkey;
INSERT INTO io_w SELECT g, 'cl' FROM generate_series(131, 140) g;
SELECT count(*) AS rows, sum(length(p)) AS payload_bytes FROM io_w;
-- scan types that go through the table AM
ANALYZE io_w;
SELECT count(*) AS tablesample_rows FROM io_w TABLESAMPLE SYSTEM (100);
SELECT count(*) AS tid_range_rows FROM io_w WHERE ctid >= '(0,1)' AND ctid < '(100000,1)';
SET enable_seqscan = off; SET enable_indexscan = off;
SELECT count(*) AS bitmap_rows FROM io_w WHERE id < 50;
RESET enable_seqscan; RESET enable_indexscan;
DROP TABLE io_w;

-- partitions: attach and detach a heapnd partition, inserts keep working on both sides
CREATE TABLE io_p (id int, p text) PARTITION BY RANGE (id);
CREATE TABLE io_p1 PARTITION OF io_p FOR VALUES FROM (0) TO (100) USING heapnd;
CREATE TABLE io_p2 (LIKE io_p) USING heapnd;
INSERT INTO io_p SELECT g, 'a' FROM generate_series(0, 99) g;
ALTER TABLE io_p ATTACH PARTITION io_p2 FOR VALUES FROM (100) TO (200);
INSERT INTO io_p SELECT g, 'b' FROM generate_series(100, 199) g;
ALTER TABLE io_p DETACH PARTITION io_p1;
INSERT INTO io_p1 SELECT g, 'c' FROM generate_series(0, 99) g;
SELECT (SELECT count(*) FROM io_p) AS parent_rows, (SELECT count(*) FROM io_p1) AS detached_rows;
DROP TABLE io_p, io_p1;

-- a parallel scan reads heapnd like heap
CREATE TABLE io_par (id int, p text) USING heapnd;
INSERT INTO io_par SELECT g, repeat('x', 50) FROM generate_series(1, 100000) g;
SET max_parallel_workers_per_gather = 2; SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SELECT count(*) AS parallel_rows, sum(id) AS parallel_sum FROM io_par;
RESET max_parallel_workers_per_gather; RESET parallel_setup_cost; RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
DROP TABLE io_par;

DROP FUNCTION heapnd_test_st(text);
DROP TABLE ttl, ff;
DROP TABLE l, c, ctas, big, p_heap, p_log, ev;
DROP EXTENSION heapnd;
