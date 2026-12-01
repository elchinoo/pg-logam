\set VERBOSITY terse
CREATE EXTENSION IF NOT EXISTS heapnd;
-- a one-day window makes "which partition is current" stable for the whole test
SELECT heapnd_counter_create('hits', window_seconds => 86400);
-- delta partitions and base both default to heap (the counter algorithm does not need the heapnd AM)
SELECT c.relname, a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.relname IN ('hits_base', 'hits_delta_0', 'hits_delta_1') ORDER BY 1;

-- heapnd can be chosen for the delta tables explicitly
SELECT heapnd_counter_create('hl', delta_am => 'heapnd', window_seconds => 86400);
SELECT c.relname, a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.relname IN ('hl_base', 'hl_delta_0', 'hl_delta_1') ORDER BY 1;
SELECT heapnd_counter_drop('hl');

-- increments are appends
SELECT heapnd_counter_add('hits', 1::bigint);
SELECT heapnd_counter_add('hits', 1::bigint, 4);
SELECT heapnd_counter_add('hits', 2::bigint, 10);
INSERT INTO hits_delta SELECT 3, 1 FROM generate_series(1, 100);   -- raw inserts work too
SELECT * FROM hits ORDER BY k;
SELECT heapnd_counter_get('hits', 1::bigint) AS k1, heapnd_counter_get('hits', 99::bigint) AS missing;
SELECT (SELECT count(*) FROM hits_base) AS base_rows, (SELECT count(*) FROM hits_delta) AS pending;

-- batch increments: one statement, default delta 1
SELECT heapnd_counter_add_many('hits', ARRAY[1, 1, 2, 4]::bigint[]);
SELECT heapnd_counter_add_many('hits', ARRAY[5, 6]::bigint[], ARRAY[50, 60]::bigint[]);
SELECT heapnd_counter_add_many('hits', ARRAY[1, 2]::bigint[], ARRAY[1]::bigint[]);
SELECT * FROM hits ORDER BY k;

-- a normal fold only touches the retired partition, so it never waits for writers
-- of the active one; with everything written in the current window it folds nothing
SELECT heapnd_counter_fold('hits') AS keys_folded_unforced;
SELECT * FROM hits ORDER BY k;

-- force folds everything; the view is unchanged by a fold
SELECT heapnd_counter_fold('hits', force => true) AS keys_folded;
SELECT (SELECT count(*) FROM hits_base) AS base_rows, (SELECT count(*) FROM hits_delta) AS pending;
SELECT * FROM hits ORDER BY k;

-- fold again on top of existing base rows, plus a new key
SELECT heapnd_counter_add('hits', 1::bigint, 5);
SELECT heapnd_counter_add('hits', 7::bigint, 2);
SELECT heapnd_counter_fold('hits', force => true);
SELECT * FROM hits ORDER BY k;

-- nothing pending
SELECT heapnd_counter_fold('hits', force => true);

-- gives up instead of stalling when a reader holds the table: use a second lock holder
-- (same session cannot conflict with itself, so only check the argument is accepted)
SELECT heapnd_counter_fold('hits', '100 ms', true);

-- other key/value types, heap as the delta AM, names that need quoting
SELECT heapnd_counter_create('Bytes In', 'text', 'bigint', 'heap', 'heap', 86400);
SELECT heapnd_counter_add('"Bytes In"', 'a'::text, 100);
SELECT heapnd_counter_add('"Bytes In"', 'a'::text, 23);
SELECT heapnd_counter_fold('"Bytes In"', force => true);
SELECT * FROM "Bytes In";

-- metadata is in a registry table, so editing the view's comment cannot break a counter
COMMENT ON VIEW hits IS 'my own words';
SELECT heapnd_counter_get('hits', 1::bigint);
SELECT schema_name, counter_name, window_seconds FROM heapnd_counters ORDER BY 2;

-- the fold gives the caller's lock_timeout back
SET lock_timeout = '7s';
BEGIN;
SELECT heapnd_counter_fold('hits', force => true) >= 0 AS folded;
SHOW lock_timeout;
COMMIT;
RESET lock_timeout;

-- many individually valid integer increments whose SUM exceeds integer must not wedge the
-- counter: the view and the fold add up in bigint
SELECT heapnd_counter_create('ov', 'int', 'integer', 'heap', 'heap', 86400);
SELECT heapnd_counter_add('ov', 1, 2000000000);
SELECT heapnd_counter_add('ov', 1, 2000000000);
SELECT heapnd_counter_add('ov', 1, 2000000000);
SELECT * FROM ov;
SELECT heapnd_counter_fold('ov', force => true);
SELECT * FROM ov;
SELECT heapnd_counter_add('ov', 1, 2000000000);
SELECT * FROM ov;
-- a single increment that does not fit the declared type is rejected on insert
SELECT heapnd_counter_add('ov', 1, 3000000000);
SELECT format_type(atttypid, atttypmod) AS base_total_type FROM pg_attribute
 WHERE attrelid = 'ov_base'::regclass AND attname = 'v';
SELECT heapnd_counter_drop('ov');

-- empty batch is a no-op
SELECT heapnd_counter_add_many('hits', ARRAY[]::bigint[]);

-- heapnd.cursor_slots is read when a connection starts, not changeable in a session
SET heapnd.cursor_slots = 8;

-- hardening: names that would be silently truncated, NULLs, bad reclaim mode
SELECT heapnd_counter_create(repeat('a', 56));
SELECT heapnd_counter_create(NULL);
SELECT heapnd_counter_fold(NULL);
SELECT heapnd_counter_fold('hits', lock_wait => NULL);
SELECT heapnd_counter_fold('hits', lock_wait => '0 seconds');
SELECT heapnd_counter_fold('hits', force => NULL);
SELECT heapnd_counter_add('hits', NULL::bigint);
SELECT heapnd_counter_add('hits', 1::bigint, NULL);
SELECT heapnd_counter_get('hits', NULL::bigint);
SELECT heapnd_counter_add_many('hits', NULL::bigint[]);
SELECT heapnd_counter_add_many('hits', ARRAY[1, NULL]::bigint[]);
SELECT heapnd_counter_add_many('hits', ARRAY[1, 2]::bigint[], ARRAY[1, NULL]::bigint[]);
SELECT heapnd_counter_create(repeat('b', 55), window_seconds => 86400);
SELECT heapnd_counter_drop(repeat('b', 55)::regclass);

-- the view and heapnd_counter_get() add up exactly and check only the final value: increments whose
-- sum alone exceeds bigint are still read correctly when the total is representable
SELECT heapnd_counter_create('wide', window_seconds => 86400);
INSERT INTO wide_base (k, v) VALUES (1, -9000000000000000000);
SELECT heapnd_counter_add('wide', 1::bigint, 9000000000000000000);
SELECT heapnd_counter_add('wide', 1::bigint, 9000000000000000000);
SELECT * FROM wide;
SELECT heapnd_counter_get('wide', 1::bigint);
SELECT heapnd_counter_drop('wide');

-- the FOLD adds exactly too: a total that is representable can be folded even when a partition's
-- pending subtotal, or the running sum in the order the partitions are folded, is not
SELECT heapnd_counter_create('fw', window_seconds => 86400);
INSERT INTO fw_base VALUES (1, -1), (2, 5);
INSERT INTO fw_delta (k, d, g) VALUES (1, 9223372036854775807, 0), (1, 1, 0),   -- subtotal alone is max + 1
                                      (2, 9223372036854775807, 0), (2, -10, 1); -- partitions of opposite sign
SELECT * FROM fw ORDER BY k;
SELECT heapnd_counter_fold('fw', force => true) AS keys_folded;
SELECT * FROM fw ORDER BY k;
SELECT (SELECT count(*) FROM fw_delta) AS pending, (SELECT count(*) FROM fw_base) AS base_rows;
-- a total that really exceeds bigint is an error naming the key, and nothing changes
INSERT INTO fw_delta (k, d, g) VALUES (1, 1, 0), (2, 1, 1);
SELECT heapnd_counter_fold('fw', force => true);
SELECT (SELECT count(*) FROM fw_delta) AS pending, (SELECT v FROM fw_base WHERE k = 2) AS k2_base;
DELETE FROM fw_delta WHERE k = 1;
SELECT heapnd_counter_fold('fw', force => true) AS keys_folded;
SELECT * FROM fw ORDER BY k;
-- lock_wait: submillisecond values are rounded up (0 would switch the timeout off), huge ones rejected
SELECT heapnd_counter_fold('fw', lock_wait => interval '100 microseconds', force => true) AS keys_folded;
SELECT heapnd_counter_fold('fw', lock_wait => interval '30 days');
SELECT heapnd_counter_drop('fw');

-- lifecycle: a counter whose tables were replaced behind its back is refused, not folded or dropped
SELECT heapnd_counter_create('tamper', window_seconds => 86400);
ALTER TABLE tamper_base RENAME TO tamper_base_orig;
SELECT heapnd_counter_fold('tamper');
SELECT heapnd_counter_drop('tamper');
CREATE TABLE tamper_base (x int);
SELECT heapnd_counter_fold('tamper');
SELECT heapnd_counter_drop('tamper');
DROP TABLE tamper_base;
ALTER TABLE tamper_base_orig RENAME TO tamper_base;
SELECT heapnd_counter_fold('tamper', force => true);       -- works again once the objects are back
SELECT heapnd_counter_drop('tamper');

-- structure drift beyond a renamed table: an extra partition (its rows would be in the view but never
-- folded), a replaced view, a partition with the wrong bounds
SELECT heapnd_counter_create('drift', window_seconds => 86400);
CREATE TABLE drift_delta_x PARTITION OF drift_delta FOR VALUES IN (2);
SELECT heapnd_counter_fold('drift', force => true);
SELECT heapnd_counter_migrate('drift');
DROP TABLE drift_delta_x;
SELECT heapnd_counter_fold('drift', force => true);
CREATE OR REPLACE VIEW drift AS SELECT 1::bigint AS k, 1::bigint AS v;   -- a lookalike, not built on the tables
SELECT heapnd_counter_fold('drift', force => true);
SELECT heapnd_counter_migrate('drift');
SELECT definition NOT LIKE '%drift_base%' AS lookalike_left_alone FROM pg_views WHERE viewname = 'drift';
DROP VIEW drift;
CREATE VIEW drift AS SELECT k, v FROM drift_base;                         -- built on the base table only
SELECT heapnd_counter_fold('drift', force => true);
DROP VIEW drift;
DROP TABLE drift_base, drift_delta;
DELETE FROM heapnd_counters WHERE counter_name = 'drift';

-- permissions: an ordinary user needs USAGE/CREATE on the schema and SELECT/INSERT/DELETE on the registry
DROP ROLE IF EXISTS heapnd_t_user;
CREATE ROLE heapnd_t_user;
GRANT USAGE, CREATE ON SCHEMA public TO heapnd_t_user;
SET ROLE heapnd_t_user;
SELECT heapnd_counter_create('perm', window_seconds => 86400);   -- no registry grants yet
RESET ROLE;
GRANT SELECT, INSERT, DELETE ON heapnd_counters TO heapnd_t_user;
SET ROLE heapnd_t_user;
SELECT heapnd_counter_create('perm', window_seconds => 86400);
SELECT heapnd_counter_add('perm', 1::bigint, 5);
SELECT heapnd_counter_add_many('perm', ARRAY[1, 2]::bigint[]);
SELECT heapnd_counter_fold('perm', force => true);
SELECT * FROM perm ORDER BY k;
SELECT heapnd_counter_migrate('perm');
SELECT heapnd_counter_drop('perm');
RESET ROLE;
-- another user cannot touch it
SELECT heapnd_counter_create('mine', window_seconds => 86400);
CREATE ROLE heapnd_t_other;
GRANT SELECT, INSERT, DELETE ON heapnd_counters TO heapnd_t_other;
GRANT USAGE ON SCHEMA public TO heapnd_t_other;
SET ROLE heapnd_t_other;
SELECT heapnd_counter_add('mine', 1::bigint, 1);
SELECT heapnd_counter_drop('mine');
RESET ROLE;
SELECT heapnd_counter_drop('mine');
DROP OWNED BY heapnd_t_other;
DROP OWNED BY heapnd_t_user;
DROP ROLE heapnd_t_other, heapnd_t_user;

-- misuse
SELECT heapnd_counter_create('fl', value_type => 'numeric');
SELECT heapnd_counter_create('fl', value_type => 'float8');
SELECT heapnd_counter_fold('pg_class'::regclass);
SELECT heapnd_counter_add_many('hits', ARRAY[1]::bigint[], ARRAY[1, 2]::bigint[]);
SELECT heapnd_counter_create('bad', window_seconds => 0);
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT heapnd_counter_fold('hits');
ROLLBACK;

-- physical column order follows type alignment (names, not positions, are the interface)
SELECT heapnd_counter_create('al_i', 'int', 'bigint', 'heap', 'heap', 86400);
SELECT heapnd_counter_create('al_t', 'text', 'bigint', 'heap', 'heap', 86400);
SELECT heapnd_counter_create('al_b', 'bigint', 'bigint', 'heap', 'heap', 86400);
SELECT relname, string_agg(attname, ',' ORDER BY attnum) AS physical_order
  FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
 WHERE relname IN ('al_i_delta', 'al_t_delta', 'al_b_delta', 'al_i_base', 'al_t_base') GROUP BY relname ORDER BY 1;
SELECT heapnd_counter_add('al_i', 7, 3);
SELECT heapnd_counter_add('al_t', 'x'::text, 4);
SELECT heapnd_counter_fold('al_i', force => true), heapnd_counter_fold('al_t', force => true);
SELECT * FROM al_i;
SELECT * FROM al_t;
SELECT heapnd_counter_drop('al_i'), heapnd_counter_drop('al_t'), heapnd_counter_drop('al_b');

-- integer value types other than bigint work
SELECT heapnd_counter_create('small_c', 'int', 'integer', 'heap', 'heap', 86400);
SELECT heapnd_counter_add('small_c', 1, 5);
SELECT heapnd_counter_fold('small_c', force => true);
SELECT * FROM small_c;

-- 1.4: fold statistics and status functions
SELECT heapnd_counter_create('st', window_seconds => 86400);
SELECT heapnd_counter_add('st', 1::bigint, 5);
SELECT heapnd_counter_fold('st', force => true) AS keys_folded;
SELECT folds_total, folds_failed_total, keys_folded_total,
       last_fold_ts IS NOT NULL AS has_last_fold, last_fold_ms >= 0 AS has_duration
  FROM heapnd_counter_status('st');
SELECT heapnd_counter_add('st', 2::bigint, 3);
SELECT base_rows, pending_rows,
       pending_rows_partition0 + pending_rows_partition1 = pending_rows AS partitions_sum_ok,
       retired_partition BETWEEN 0 AND 1 AS retired_ok
  FROM heapnd_counter_status_exact('st');
SELECT heapnd_counter_fold('st', force => true) AS keys_folded;
SELECT folds_total, keys_folded_total FROM heapnd_counter_stats WHERE counter_name = 'st';
SELECT base_rows, pending_rows FROM heapnd_counter_status_exact('st');

-- 1.4: backlog warning: an unforced fold leaves the active partition pending (threshold 0)
SET heapnd.counter_backlog_warn_rows = '0';
SELECT heapnd_counter_add('st', 4::bigint, 1);
SELECT heapnd_counter_fold('st');
RESET heapnd.counter_backlog_warn_rows;
SELECT heapnd_counter_add('st', 5::bigint, 1);
SELECT heapnd_counter_fold('st', force => true) AS keys_folded;
SELECT heapnd_counter_drop('st');

-- 1.4: partial-fold overflow is a distinct condition, resolved by force => true
SELECT heapnd_counter_create('po', window_seconds => 86400);
INSERT INTO po_base VALUES (1, 9223372036854775807);
-- retired partition +1, active partition -1: the full pending total fits bigint
INSERT INTO po_delta (k, d, g)
SELECT 1, 1, 1 - ((floor(date_part('epoch', clock_timestamp()) / 86400)::bigint % 2)::smallint);
INSERT INTO po_delta (k, d, g)
SELECT 1, -1, ((floor(date_part('epoch', clock_timestamp()) / 86400)::bigint % 2)::smallint);
SELECT heapnd_counter_fold('po');          -- partial overflow: names the key, advises force
-- a raised failure cannot be counted in the stats table (the error aborts the transaction)
SELECT count(*) AS po_stats_rows FROM heapnd_counter_stats WHERE counter_name = 'po';
SELECT heapnd_counter_fold('po', force => true) AS keys_folded;
SELECT * FROM po;
SELECT heapnd_counter_drop('po');

-- 1.4: true overflow names a key that exists only in the delta tables (LEFT JOIN diagnostic)
SELECT heapnd_counter_create('po2', window_seconds => 86400);
INSERT INTO po2_base VALUES (1, 5);
INSERT INTO po2_delta (k, d, g) VALUES (1, 10, 0),
                                       (2, 9223372036854775807, 0), (2, 9223372036854775807, 0);
SELECT heapnd_counter_fold('po2', force => true);   -- overflows naming key 2 (no base row)
SELECT count(*) AS pending_after_failed_fold FROM po2_delta;
DELETE FROM po2_delta;
SELECT heapnd_counter_drop('po2');

-- 1.4: the validator fails closed on triggers and row-level security, and recovers once removed
SELECT heapnd_counter_create('trig', window_seconds => 86400);
CREATE FUNCTION heapnd_trig_fn() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END;';
CREATE TRIGGER heapnd_trig_t BEFORE INSERT ON trig_base FOR EACH ROW EXECUTE FUNCTION heapnd_trig_fn();
SELECT heapnd_counter_fold('trig', force => true);      -- refused: live trigger on the base
DROP TRIGGER heapnd_trig_t ON trig_base;
SELECT heapnd_counter_fold('trig', force => true) >= 0 AS works_after_trigger_drop;
ALTER TABLE trig_delta ENABLE ROW LEVEL SECURITY;
SELECT heapnd_counter_fold('trig', force => true);      -- refused: row-level security enabled
ALTER TABLE trig_delta DISABLE ROW LEVEL SECURITY;
SELECT heapnd_counter_fold('trig', force => true) >= 0 AS works_after_rls_disable;
SELECT heapnd_counter_drop('trig');
DROP FUNCTION heapnd_trig_fn();

SELECT heapnd_counter_drop('hits');
SELECT heapnd_counter_drop('"Bytes In"');
SELECT heapnd_counter_drop('small_c');
SELECT count(*) AS registry_rows, (SELECT count(*) FROM pg_class WHERE relname LIKE 'hits%' OR relname LIKE 'Bytes%' OR relname LIKE 'small_c%') AS leftover_objects FROM heapnd_counters;
