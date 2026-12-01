-- Run with psql -X -v ON_ERROR_STOP=1 -v am=heap -v drop_old=true -f FILE DBNAME.
-- Use an isolated cluster. CHECKPOINT affects the whole cluster.
-- Repeat with am=heapnd and with drop_old=false for both AMs.
CREATE EXTENSION IF NOT EXISTS heapnd;
CREATE TABLE review_retention (id int PRIMARY KEY, payload text) PARTITION BY RANGE (id);
CREATE TABLE review_old PARTITION OF review_retention FOR VALUES FROM (1) TO (8193) USING :am;
CREATE TABLE review_current PARTITION OF review_retention FOR VALUES FROM (8193) TO (16385) USING :am;
INSERT INTO review_retention SELECT i, repeat(md5(i::text), 8) FROM generate_series(1, 16384) i;
VACUUM (FREEZE, ANALYZE) review_retention;
CHECKPOINT;

SELECT pg_current_wal_insert_lsn() AS lsn,
       buffers_written AS buffers FROM pg_stat_checkpointer \gset before_
\if :drop_old
DROP TABLE review_old;
\else
DELETE FROM review_retention WHERE id < 8193;
VACUUM review_old;
\endif
CHECKPOINT;
SELECT pg_wal_lsn_diff(pg_current_wal_insert_lsn(), :'before_lsn') AS wal_bytes,
       buffers_written - :before_buffers AS checkpoint_buffers
FROM pg_stat_checkpointer;

DO $$
BEGIN
    IF EXISTS (
        (SELECT id, payload FROM review_retention
         EXCEPT ALL
         SELECT i, repeat(md5(i::text), 8) FROM generate_series(8193, 16384) i)
        UNION ALL
        (SELECT i, repeat(md5(i::text), 8) FROM generate_series(8193, 16384) i
         EXCEPT ALL
         SELECT id, payload FROM review_retention)
    ) THEN
        RAISE EXCEPTION 'retained rows differ from expected';
    END IF;
END;
$$;
DROP TABLE review_retention;
