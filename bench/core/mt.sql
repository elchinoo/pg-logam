-- mt.sql - maintenance timeline capture (0B).  Samples the state after each maintenance
-- stage of a load -> read -> checkpoint -> vacuum -> checkpoint -> freeze -> checkpoint
-- sequence: where does a fresh append range's first write-after-insert go, and how many
-- physical writes happen before its pages are all-frozen?
CREATE SCHEMA mt;
CREATE TABLE mt.snap (
    stage       text PRIMARY KEY,
    at          timestamptz,
    wal_lsn     pg_lsn,
    io_writes   bigint,
    chk_writes  bigint,
    buf_pages   bigint,
    vm_av       bigint,
    vm_af       bigint
);

CREATE OR REPLACE FUNCTION mt.take(stage text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE buf bigint := -1;
BEGIN
    IF to_regclass('pg_buffercache') IS NOT NULL THEN
        SELECT count(*) INTO buf FROM pg_buffercache
         WHERE relfilenode = pg_relation_filenode('mt_t'::regclass)
           AND relforknumber = 0;
    END IF;
    INSERT INTO mt.snap
    SELECT stage, clock_timestamp(), pg_current_wal_lsn(),
           (SELECT sum(writes) FROM pg_stat_io),
           (SELECT buffers_written FROM pg_stat_checkpointer), buf,
           (SELECT count(*) FROM pg_visibility('mt_t') WHERE all_visible),
           (SELECT count(*) FROM pg_visibility('mt_t') WHERE all_frozen);
END $$;

CREATE OR REPLACE FUNCTION mt_report(OUT stage text, OUT wal_bytes numeric,
                                     OUT io_writes bigint, OUT chk_writes bigint,
                                     OUT buf_pages bigint, OUT vm_av bigint, OUT vm_af bigint)
RETURNS SETOF record
LANGUAGE plpgsql STABLE AS $$
DECLARE prev mt.snap%ROWTYPE; cur mt.snap%ROWTYPE; first boolean := true;
BEGIN
    FOR cur IN SELECT * FROM mt.snap ORDER BY at LOOP
        IF first THEN
            first := false;
            stage := cur.stage; wal_bytes := 0; io_writes := 0; chk_writes := 0;
            buf_pages := cur.buf_pages; vm_av := cur.vm_av; vm_af := cur.vm_af;
            RETURN NEXT;
        ELSE
            stage := cur.stage;
            wal_bytes := pg_wal_lsn_diff(cur.wal_lsn, prev.wal_lsn);
            io_writes := cur.io_writes - prev.io_writes;
            chk_writes := cur.chk_writes - prev.chk_writes;
            buf_pages := cur.buf_pages; vm_av := cur.vm_av; vm_af := cur.vm_af;
            RETURN NEXT;
        END IF;
        prev := cur;
    END LOOP;
END $$;
