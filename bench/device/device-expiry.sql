-- device.sh workload "expiry", measured stage: expire the older partition by DROP
-- (isdrop=true) or by DELETE + VACUUM (isdrop=false).
-- psql -X -v ON_ERROR_STOP=1 -v isdrop=true|false -v before_lsn=.. -v before_be=..
--        -v before_ck=.. -v before_fs=.. -f bench/device/device-expiry.sql DB
\if :isdrop
ALTER TABLE dev_exp DETACH PARTITION dev_exp1;
DROP TABLE dev_exp1;
\else
DELETE FROM dev_exp1;
VACUUM dev_exp1;
\endif
CHECKPOINT;
SELECT 'RESULT', pg_wal_lsn_diff(pg_current_wal_insert_lsn(), :'before_lsn'),
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'client backend')  - :before_rbe,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'background worker') - :before_rwk,
       sum(writes) FILTER (WHERE object = 'relation' AND backend_type = 'checkpointer')    - :before_rck,
       sum(writes) FILTER (WHERE object = 'wal')    - :before_walwr,
       sum(fsyncs) FILTER (WHERE object = 'wal')    - :before_walfs,
       pg_relation_size('dev_exp2')
FROM pg_stat_io;
SELECT 'STAT', name, value FROM heapnd_stats();
DO $$
BEGIN
    IF (SELECT count(*) FROM dev_exp) <> 32768 THEN
        RAISE EXCEPTION 'expiry rows differ from expected';
    END IF;
END;
$$;
DROP TABLE dev_exp;
