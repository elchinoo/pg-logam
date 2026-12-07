-- device.sh workload "ttl", setup stage: prefill the table and snapshot the counters.
-- Rows per cycle and table size come from device.sh (TTL_ROWS/TTL_CYCLES), so both a
-- cache-resident and a larger-than-cache table can be run against the same harness.
-- psql -v rows=N -f bench/device/device-ttl-setup.sql
-- Prints one SNAP row: SNAP|lsn|relwr_backend|relwr_worker|relwr_ckpt|walwr|walfsyncs
CREATE TABLE dev_ttl (id bigint PRIMARY KEY, payload text) USING :am;
INSERT INTO dev_ttl SELECT i, repeat(md5(i::text), 19) FROM generate_series(1, :rows) i;
VACUUM dev_ttl;
CHECKPOINT;
SELECT 'SNAP', pg_current_wal_insert_lsn(),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'background worker'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'checkpointer'),
       sum(writes) FILTER (WHERE object = 'wal'),
       sum(fsyncs) FILTER (WHERE object = 'wal')
FROM pg_stat_io;
