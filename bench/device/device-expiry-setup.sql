-- device.sh workload "expiry", setup stage: heap-partitioned table, two 32768-row partitions,
-- then snapshot.  Partitions use the default AM (heap): expiry granularity is the factor under
-- test, not the AM (review-retention.sql found no AM effect here).
-- Prints one SNAP row: SNAP|lsn|backend_writes|checkpointer_writes|walwriter_fsyncs
CREATE TABLE dev_exp (id bigint, payload text) PARTITION BY RANGE (id);
CREATE TABLE dev_exp1 PARTITION OF dev_exp FOR VALUES FROM (1) TO (32769);
CREATE TABLE dev_exp2 PARTITION OF dev_exp FOR VALUES FROM (32769) TO (65537);
INSERT INTO dev_exp SELECT i, repeat(md5(i::text), 19) FROM generate_series(1, 65536) i;
VACUUM dev_exp1;
VACUUM dev_exp2;
CHECKPOINT;
SELECT 'SNAP', pg_current_wal_insert_lsn(),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'background worker'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'checkpointer'),
       sum(writes) FILTER (WHERE object = 'wal'),
       sum(fsyncs) FILTER (WHERE object = 'wal')
FROM pg_stat_io;
