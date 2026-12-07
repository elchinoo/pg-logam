-- device.sh workload "copy": one bulk COPY of 262144 rows (~160 MB) from a server-side file.
-- psql -X -v ON_ERROR_STOP=1 -v am=heap|heapnd -v datafile=PATH -f bench/device/device-copy.sql DB
CREATE TABLE dev_copy (id bigint, payload text) USING :am;
CHECKPOINT;
SELECT pg_current_wal_insert_lsn() AS lsn,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend')    AS rbe,
       sum(writes) FILTER (WHERE object='relation' AND backend_type = 'background worker')   AS rwk,
       sum(writes) FILTER (WHERE object='relation' AND backend_type = 'checkpointer')        AS rck,
       sum(writes) FILTER (WHERE object = 'wal')                                             AS walwr,
       sum(fsyncs) FILTER (WHERE object = 'wal')                                             AS walfs
FROM pg_stat_io \gset before_
COPY dev_copy FROM :'datafile';
CHECKPOINT;
SELECT 'RESULT', pg_wal_lsn_diff(pg_current_wal_insert_lsn(), :'before_lsn'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend')  - :before_rbe,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'background worker') - :before_rwk,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'checkpointer')    - :before_rck,
       sum(writes) FILTER (WHERE object = 'wal')    - :before_walwr,
       sum(fsyncs) FILTER (WHERE object = 'wal')    - :before_walfs,
       pg_relation_size('dev_copy')
FROM pg_stat_io;
SELECT 'STAT', name, value FROM heapnd_stats();
DO $$
BEGIN
    IF (SELECT count(*) FROM dev_copy) <> 262144 THEN
        RAISE EXCEPTION 'copied rows differ from expected';
    END IF;
END;
$$;
DROP TABLE dev_copy;
