\set VERBOSITY terse
CREATE EXTENSION IF NOT EXISTS logam;
-- a one-day window makes "which partition is current" stable for the whole test
SELECT logam_counter_create('hits', window_seconds => 86400);
-- delta partitions and base both default to heap (the counter algorithm does not need the logam AM)
SELECT c.relname, a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.relname IN ('hits_base', 'hits_delta_0', 'hits_delta_1') ORDER BY 1;

-- logam can be chosen for the delta tables explicitly
SELECT logam_counter_create('hl', delta_am => 'logam', window_seconds => 86400);
SELECT c.relname, a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.relname IN ('hl_base', 'hl_delta_0', 'hl_delta_1') ORDER BY 1;
SELECT logam_counter_drop('hl');

-- increments are appends
SELECT logam_counter_add('hits', 1::bigint);
SELECT logam_counter_add('hits', 1::bigint, 4);
SELECT logam_counter_add('hits', 2::bigint, 10);
INSERT INTO hits_delta SELECT 3, 1 FROM generate_series(1, 100);   -- raw inserts work too
SELECT * FROM hits ORDER BY k;
SELECT logam_counter_get('hits', 1::bigint) AS k1, logam_counter_get('hits', 99::bigint) AS missing;
SELECT (SELECT count(*) FROM hits_base) AS base_rows, (SELECT count(*) FROM hits_delta) AS pending;

-- batch increments: one statement, default delta 1
SELECT logam_counter_add_many('hits', ARRAY[1, 1, 2, 4]::bigint[]);
SELECT logam_counter_add_many('hits', ARRAY[5, 6]::bigint[], ARRAY[50, 60]::bigint[]);
SELECT logam_counter_add_many('hits', ARRAY[1, 2]::bigint[], ARRAY[1]::bigint[]);
SELECT * FROM hits ORDER BY k;

-- a normal fold only touches the retired partition, so it never waits for writers
-- of the active one; with everything written in the current window it folds nothing
SELECT logam_counter_fold('hits') AS keys_folded_unforced;
SELECT * FROM hits ORDER BY k;

-- force folds everything; the view is unchanged by a fold
SELECT logam_counter_fold('hits', force => true) AS keys_folded;
SELECT (SELECT count(*) FROM hits_base) AS base_rows, (SELECT count(*) FROM hits_delta) AS pending;
SELECT * FROM hits ORDER BY k;

-- fold again on top of existing base rows, plus a new key
SELECT logam_counter_add('hits', 1::bigint, 5);
SELECT logam_counter_add('hits', 7::bigint, 2);
SELECT logam_counter_fold('hits', force => true);
SELECT * FROM hits ORDER BY k;

-- nothing pending
SELECT logam_counter_fold('hits', force => true);

-- gives up instead of stalling when a reader holds the table: use a second lock holder
-- (same session cannot conflict with itself, so only check the argument is accepted)
SELECT logam_counter_fold('hits', '100 ms', true);

-- other key/value types, heap as the delta AM, names that need quoting
SELECT logam_counter_create('Bytes In', 'text', 'bigint', 'heap', 'heap', 86400);
SELECT logam_counter_add('"Bytes In"', 'a'::text, 100);
SELECT logam_counter_add('"Bytes In"', 'a'::text, 23);
SELECT logam_counter_fold('"Bytes In"', force => true);
SELECT * FROM "Bytes In";

-- metadata is in a registry table, so editing the view's comment cannot break a counter
COMMENT ON VIEW hits IS 'my own words';
SELECT logam_counter_get('hits', 1::bigint);
SELECT schema_name, counter_name, window_seconds FROM logam_counters ORDER BY 2;

-- the fold gives the caller's lock_timeout back
SET lock_timeout = '7s';
BEGIN;
SELECT logam_counter_fold('hits', force => true) >= 0 AS folded;
SHOW lock_timeout;
COMMIT;
RESET lock_timeout;

-- many individually valid integer increments whose SUM exceeds integer must not wedge the
-- counter: the view and the fold add up in bigint
SELECT logam_counter_create('ov', 'int', 'integer', 'heap', 'heap', 86400);
SELECT logam_counter_add('ov', 1, 2000000000);
SELECT logam_counter_add('ov', 1, 2000000000);
SELECT logam_counter_add('ov', 1, 2000000000);
SELECT * FROM ov;
SELECT logam_counter_fold('ov', force => true);
SELECT * FROM ov;
SELECT logam_counter_add('ov', 1, 2000000000);
SELECT * FROM ov;
-- a single increment that does not fit the declared type is rejected on insert
SELECT logam_counter_add('ov', 1, 3000000000);
SELECT format_type(atttypid, atttypmod) AS base_total_type FROM pg_attribute
 WHERE attrelid = 'ov_base'::regclass AND attname = 'v';
SELECT logam_counter_drop('ov');

-- empty batch is a no-op
SELECT logam_counter_add_many('hits', ARRAY[]::bigint[]);

-- logam.cursor_slots is read when a connection starts, not changeable in a session
SET logam.cursor_slots = 8;

-- hardening: names that would be silently truncated, NULLs, bad reclaim mode
SELECT logam_counter_create(repeat('a', 56));
SELECT logam_counter_create(NULL);
SELECT logam_counter_fold(NULL);
SELECT logam_counter_fold('hits', lock_wait => NULL);
SELECT logam_counter_fold('hits', lock_wait => '0 seconds');
SELECT logam_counter_fold('hits', force => NULL);
SELECT logam_counter_add('hits', NULL::bigint);
SELECT logam_counter_add('hits', 1::bigint, NULL);
SELECT logam_counter_get('hits', NULL::bigint);
SELECT logam_counter_add_many('hits', NULL::bigint[]);
SELECT logam_counter_add_many('hits', ARRAY[1, NULL]::bigint[]);
SELECT logam_counter_add_many('hits', ARRAY[1, 2]::bigint[], ARRAY[1, NULL]::bigint[]);
SELECT logam_counter_create(repeat('b', 55), window_seconds => 86400);
SELECT logam_counter_drop(repeat('b', 55)::regclass);

-- the view and logam_counter_get() add up exactly and check only the final value: increments whose
-- sum alone exceeds bigint are still read correctly when the total is representable
SELECT logam_counter_create('wide', window_seconds => 86400);
INSERT INTO wide_base (k, v) VALUES (1, -9000000000000000000);
SELECT logam_counter_add('wide', 1::bigint, 9000000000000000000);
SELECT logam_counter_add('wide', 1::bigint, 9000000000000000000);
SELECT * FROM wide;
SELECT logam_counter_get('wide', 1::bigint);
SELECT logam_counter_drop('wide');

-- lifecycle: a counter whose tables were replaced behind its back is refused, not folded or dropped
SELECT logam_counter_create('tamper', window_seconds => 86400);
ALTER TABLE tamper_base RENAME TO tamper_base_orig;
SELECT logam_counter_fold('tamper');
SELECT logam_counter_drop('tamper');
CREATE TABLE tamper_base (x int);
SELECT logam_counter_fold('tamper');
SELECT logam_counter_drop('tamper');
DROP TABLE tamper_base;
ALTER TABLE tamper_base_orig RENAME TO tamper_base;
SELECT logam_counter_fold('tamper', force => true);       -- works again once the objects are back
SELECT logam_counter_drop('tamper');

-- permissions: an ordinary user needs USAGE/CREATE on the schema and SELECT/INSERT/DELETE on the registry
DROP ROLE IF EXISTS logam_t_user;
CREATE ROLE logam_t_user;
GRANT USAGE, CREATE ON SCHEMA public TO logam_t_user;
SET ROLE logam_t_user;
SELECT logam_counter_create('perm', window_seconds => 86400);   -- no registry grants yet
RESET ROLE;
GRANT SELECT, INSERT, DELETE ON logam_counters TO logam_t_user;
SET ROLE logam_t_user;
SELECT logam_counter_create('perm', window_seconds => 86400);
SELECT logam_counter_add('perm', 1::bigint, 5);
SELECT logam_counter_add_many('perm', ARRAY[1, 2]::bigint[]);
SELECT logam_counter_fold('perm', force => true);
SELECT * FROM perm ORDER BY k;
SELECT logam_counter_migrate('perm');
SELECT logam_counter_drop('perm');
RESET ROLE;
-- another user cannot touch it
SELECT logam_counter_create('mine', window_seconds => 86400);
CREATE ROLE logam_t_other;
GRANT SELECT, INSERT, DELETE ON logam_counters TO logam_t_other;
GRANT USAGE ON SCHEMA public TO logam_t_other;
SET ROLE logam_t_other;
SELECT logam_counter_add('mine', 1::bigint, 1);
SELECT logam_counter_drop('mine');
RESET ROLE;
SELECT logam_counter_drop('mine');
DROP OWNED BY logam_t_other;
DROP OWNED BY logam_t_user;
DROP ROLE logam_t_other, logam_t_user;

-- misuse
SELECT logam_counter_create('fl', value_type => 'numeric');
SELECT logam_counter_create('fl', value_type => 'float8');
SELECT logam_counter_fold('pg_class'::regclass);
SELECT logam_counter_add_many('hits', ARRAY[1]::bigint[], ARRAY[1, 2]::bigint[]);
SELECT logam_counter_create('bad', window_seconds => 0);
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT logam_counter_fold('hits');
ROLLBACK;

-- physical column order follows type alignment (names, not positions, are the interface)
SELECT logam_counter_create('al_i', 'int', 'bigint', 'heap', 'heap', 86400);
SELECT logam_counter_create('al_t', 'text', 'bigint', 'heap', 'heap', 86400);
SELECT logam_counter_create('al_b', 'bigint', 'bigint', 'heap', 'heap', 86400);
SELECT relname, string_agg(attname, ',' ORDER BY attnum) AS physical_order
  FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
 WHERE relname IN ('al_i_delta', 'al_t_delta', 'al_b_delta', 'al_i_base', 'al_t_base') GROUP BY relname ORDER BY 1;
SELECT logam_counter_add('al_i', 7, 3);
SELECT logam_counter_add('al_t', 'x'::text, 4);
SELECT logam_counter_fold('al_i', force => true), logam_counter_fold('al_t', force => true);
SELECT * FROM al_i;
SELECT * FROM al_t;
SELECT logam_counter_drop('al_i'), logam_counter_drop('al_t'), logam_counter_drop('al_b');

-- integer value types other than bigint work
SELECT logam_counter_create('small_c', 'int', 'integer', 'heap', 'heap', 86400);
SELECT logam_counter_add('small_c', 1, 5);
SELECT logam_counter_fold('small_c', force => true);
SELECT * FROM small_c;

SELECT logam_counter_drop('hits');
SELECT logam_counter_drop('"Bytes In"');
SELECT logam_counter_drop('small_c');
SELECT count(*) AS registry_rows, (SELECT count(*) FROM pg_class WHERE relname LIKE 'hits%' OR relname LIKE 'Bytes%' OR relname LIKE 'small_c%') AS leftover_objects FROM logam_counters;
