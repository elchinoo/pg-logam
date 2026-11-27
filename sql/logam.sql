CREATE EXTENSION logam;

SELECT amname, amtype FROM pg_am WHERE amname = 'logam';

-- ---------------------------------------------------------------------
-- Basic DML round trip, including indexes, UPDATE and DELETE
-- ---------------------------------------------------------------------
CREATE TABLE l (id int PRIMARY KEY, v int, pad text) USING logam;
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
CREATE TABLE c (a int, b text) USING logam;
COPY c FROM STDIN;
1	one
2	two
3	three
\.
SELECT * FROM c ORDER BY a;

CREATE TABLE ctas USING logam AS SELECT g AS a FROM generate_series(1, 500) g;
SELECT count(*), a.amname FROM ctas, pg_class k, pg_am a
 WHERE k.relname = 'ctas' AND a.oid = k.relam GROUP BY a.amname;

CREATE TABLE big (id int, doc text) USING logam;
INSERT INTO big SELECT g, repeat(md5(g::text), 2000) FROM generate_series(1, 20) g;
SELECT count(*), min(length(doc)) FROM big;
-- the TOAST table of a logam table is a plain heap table
SELECT a.amname FROM pg_class k
  JOIN pg_class t ON t.oid = k.reltoastrelid
  JOIN pg_am a ON a.oid = t.relam
 WHERE k.relname = 'big';

-- ---------------------------------------------------------------------
-- Placement: after DELETE + VACUUM leaves holes, heap refills the holes
-- (rewriting old pages) while logam only touches the tail.
-- ---------------------------------------------------------------------
CREATE TABLE p_heap (id int, pad text) USING heap;
CREATE TABLE p_log  (id int, pad text) USING logam;
INSERT INTO p_heap SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;
INSERT INTO p_log  SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g;
DELETE FROM p_heap WHERE id % 2 = 0;
DELETE FROM p_log  WHERE id % 2 = 0;
VACUUM p_heap;
VACUUM p_log;

CREATE TEMP TABLE last_old AS
SELECT 'heap'::text AS am, max((ctid::text::point)[0]::int) AS blk FROM p_heap
UNION ALL
SELECT 'logam', max((ctid::text::point)[0]::int) FROM p_log;

INSERT INTO p_heap SELECT g, repeat('y', 100) FROM generate_series(100001, 105000) g;
INSERT INTO p_log  SELECT g, repeat('y', 100) FROM generate_series(100001, 105000) g;

-- heap refills holes in old pages; logam only writes at or after the last page that held data
SELECT 'heap' AS am,
       min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'heap') AS touches_old_pages
  FROM p_heap WHERE id > 100000
UNION ALL
SELECT 'logam',
       min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'logam')
  FROM p_log WHERE id > 100000;

-- logam never fills the half-empty holes in the middle of the table: new rows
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

-- escape hatch: logam.reuse_free_space restores heap's hole filling
SET logam.reuse_free_space = on;
INSERT INTO p_log SELECT g, repeat('w', 100) FROM generate_series(400001, 402000) g;
RESET logam.reuse_free_space;
SELECT min((ctid::text::point)[0]::int) < (SELECT blk FROM last_old WHERE am = 'logam') AS reuse_guc_fills_holes
  FROM p_log WHERE id > 400000;

-- ---------------------------------------------------------------------
-- Table rewrites and AM switching, partitioning, truncate
-- ---------------------------------------------------------------------
VACUUM FULL p_log;
SELECT count(*) FROM p_log;
ALTER TABLE c SET ACCESS METHOD heap;
SELECT a.amname FROM pg_class k JOIN pg_am a ON a.oid = k.relam WHERE k.relname = 'c';
ALTER TABLE c SET ACCESS METHOD logam;
SELECT count(*) FROM c;

CREATE TABLE ev (ts int, msg text) PARTITION BY RANGE (ts);
CREATE TABLE ev_1 PARTITION OF ev FOR VALUES FROM (0) TO (100) USING logam;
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
CREATE TABLE ttl (id int, pad text) USING logam;
INSERT INTO ttl SELECT g, repeat('x', 100) FROM generate_series(1, 40000) g;
CREATE TEMP TABLE ttl_size AS SELECT pg_relation_size('ttl') AS bytes;
DELETE FROM ttl WHERE id <= 30000;
VACUUM ttl;
INSERT INTO ttl SELECT g, repeat('y', 100) FROM generate_series(40001, 70000) g;
SELECT pg_relation_size('ttl') <= (SELECT bytes FROM ttl_size) * 1.1 AS recycled_no_growth;
SELECT count(*) AS rows_after, count(*) FILTER (WHERE id > 40000) AS new_rows FROM ttl;

SET logam.recycle_run_pages = 0;
DELETE FROM ttl WHERE id <= 70000 - 10000;
VACUUM ttl;
CREATE TEMP TABLE ttl_size2 AS SELECT pg_relation_size('ttl') AS bytes;
INSERT INTO ttl SELECT g, repeat('z', 100) FROM generate_series(80001, 110000) g;
SELECT pg_relation_size('ttl') > (SELECT bytes FROM ttl_size2) * 1.5 AS no_recycling_grows;
RESET logam.recycle_run_pages;

-- recycled pages are rewritten completely, and the data survives
SELECT count(*) = count(DISTINCT id) AS ids_unique FROM ttl;
VACUUM FULL ttl;
SELECT count(*) FROM ttl;

-- a table whose rows are larger than a page's reserve still behaves (toast path, fillfactor)
CREATE TABLE ff (id int, pad text) USING logam WITH (fillfactor = 50);
INSERT INTO ff SELECT g, repeat('f', 200) FROM generate_series(1, 5000) g;
SELECT count(*) FROM ff;
SELECT max(c) <= 4096 / 200 + 1 AS fillfactor_respected FROM
  (SELECT count(*) AS c FROM ff GROUP BY (ctid::text::point)[0]) s;

-- placement feedback: every request is a hit or a miss, ranges never exceed the configured maximum
SELECT placements > 0 AS asked_for_pages,
       placement_hits + placement_misses = placements AS hits_plus_misses_equal_requests,
       placement_hits::numeric / placements > 0.9 AS placement_success_above_90pct,
       max_range_pages <= current_setting('logam.extend_pages')::int AS ranges_within_cap,
       ranges_extended > 0 AS extended
  FROM logam_stats();

DROP TABLE ttl, ff;
DROP TABLE l, c, ctas, big, p_heap, p_log, ev;
DROP EXTENSION logam;
