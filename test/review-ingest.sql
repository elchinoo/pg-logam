-- Run with psql -X -v ON_ERROR_STOP=1 -v am=heap -f FILE DBNAME.
-- Repeat with am=heapnd on the same isolated cluster. CHECKPOINT is cluster-wide.
CREATE EXTENSION IF NOT EXISTS heapnd;
CREATE TABLE review_ingest (id int PRIMARY KEY, payload text) USING :am;
CHECKPOINT;
SELECT pg_current_wal_insert_lsn() AS lsn,
       buffers_written AS buffers FROM pg_stat_checkpointer \gset before_

INSERT INTO review_ingest SELECT i, repeat(md5(i::text), 8) FROM generate_series(1, 4096) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO review_ingest SELECT i, repeat(md5(i::text), 8) FROM generate_series(4097, 8192) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO review_ingest SELECT i, repeat(md5(i::text), 8) FROM generate_series(8193, 12288) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO review_ingest SELECT i, repeat(md5(i::text), 8) FROM generate_series(12289, 16384) i;
CHECKPOINT;

SELECT pg_wal_lsn_diff(pg_current_wal_insert_lsn(), :'before_lsn') AS wal_bytes,
       buffers_written - :before_buffers AS checkpoint_buffers,
       pg_relation_size('review_ingest') AS main_fork_bytes
FROM pg_stat_checkpointer;

DO $$
BEGIN
    IF (SELECT count(*) FROM review_ingest) <> 16384
       OR EXISTS (SELECT 1 FROM review_ingest
                  WHERE id NOT BETWEEN 1 AND 16384
                     OR payload IS DISTINCT FROM repeat(md5(id::text), 8)) THEN
        RAISE EXCEPTION 'ingested rows differ from expected';
    END IF;
END;
$$;
DROP TABLE review_ingest;
