-- device.sh workload "ingest": one-pass INSERT in 16 committed batches of 4096 rows, 150 ms apart.
-- psql -X -v ON_ERROR_STOP=1 -v am=heap|heapnd -f bench/device/device-ingest.sql DB
CREATE TABLE dev_ingest (id bigint PRIMARY KEY, payload text) USING :am;
CHECKPOINT;
SELECT pg_current_wal_insert_lsn() AS lsn,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend')    AS rbe,
       sum(writes) FILTER (WHERE object='relation' AND backend_type = 'background worker')   AS rwk,
       sum(writes) FILTER (WHERE object='relation' AND backend_type = 'checkpointer')        AS rck,
       sum(writes) FILTER (WHERE object = 'wal')                                             AS walwr,
       sum(fsyncs) FILTER (WHERE object = 'wal')                                             AS walfs
FROM pg_stat_io \gset before_
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series(     1,  4096) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series(  4097,  8192) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series(  8193, 12288) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 12289, 16384) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 16385, 20480) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 20481, 24576) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 24577, 28672) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 28673, 32768) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 32769, 36864) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 36865, 40960) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 40961, 45056) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 45057, 49152) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 49153, 53248) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 53249, 57344) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 57345, 61440) i;
DO 'BEGIN PERFORM pg_sleep(0.15); END';
INSERT INTO dev_ingest SELECT i, repeat(md5(i::text), 19) FROM generate_series( 61441, 65536) i;
CHECKPOINT;
SELECT 'RESULT', pg_wal_lsn_diff(pg_current_wal_insert_lsn(), :'before_lsn'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend')  - :before_rbe,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'background worker') - :before_rwk,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'checkpointer')    - :before_rck,
       sum(writes) FILTER (WHERE object = 'wal')    - :before_walwr,
       sum(fsyncs) FILTER (WHERE object = 'wal')    - :before_walfs,
       pg_relation_size('dev_ingest')
FROM pg_stat_io;
SELECT 'STAT', name, value FROM heapnd_stats();
DO $$
BEGIN
    IF (SELECT count(*) FROM dev_ingest) <> 65536
       OR EXISTS (SELECT 1 FROM dev_ingest
                  WHERE id NOT BETWEEN 1 AND 65536
                     OR payload IS DISTINCT FROM repeat(md5(id::text), 19)) THEN
        RAISE EXCEPTION 'ingested rows differ from expected';
    END IF;
END;
$$;
DROP TABLE dev_ingest;
