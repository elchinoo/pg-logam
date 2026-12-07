-- bench/core/mm.sql - maintenance-locality capture (Phase 7.1).  Extends the 0B mt.sql
-- timeline with per-page visibility-map transitions, buffer-pool dirty/residency state,
-- pg_stat_io per-context write attribution and extra stages (repeat-vacuum idempotence
-- control, one-tuple-per-page touch) so each physical write cycle of the
-- insert -> all-visible -> all-frozen lifecycle is attributed to the stage that caused it.
-- Measurement only; changes nothing about MVCC, visibility horizon or durability rules.
CREATE SCHEMA mm;
CREATE SEQUENCE mm.seq;

CREATE TABLE mm.snap (
    seq          int PRIMARY KEY,
    stage        text,
    at           timestamptz,
    wal_lsn      pg_lsn,
    io_writes    bigint,
    chk_writes   bigint,
    buf_pages    bigint,     -- relation main-fork pages resident in shared_buffers
    buf_dirty    bigint,     -- resident pages with isdirty
    vm_av        bigint,     -- pages all_visible
    vm_af        bigint,     -- pages all_frozen
    vm_av_only   bigint      -- all_visible and not all_frozen (intermediate state)
);

-- per-(object, backend_type, context) pg_stat_io snapshot rows (same shape as wa.iosnap)
CREATE TABLE mm.iosnap (
    seq          int,
    object       text,
    backend_type text,
    context      text,
    writes       bigint,
    write_bytes  bigint,
    extends      bigint,
    extend_bytes bigint,
    fsyncs       bigint
);

-- per-stage per-page visibility state, for transition counts between stages
CREATE TABLE mm.vmpage (
    seq    int,
    blkno  int,
    av     boolean,
    af     boolean
);

CREATE OR REPLACE FUNCTION mm.take(stage text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    s    int := nextval('mm.seq');
    buf  bigint := -1;
    bdirt bigint := -1;
BEGIN
    IF to_regclass('pg_buffercache') IS NOT NULL THEN
        SELECT count(*), count(*) FILTER (WHERE isdirty) INTO buf, bdirt
          FROM pg_buffercache
         WHERE relfilenode = pg_relation_filenode('mm_t'::regclass)
           AND relforknumber = 0;
    END IF;
    INSERT INTO mm.snap
    SELECT s, stage, clock_timestamp(), pg_current_wal_lsn(),
           (SELECT sum(writes) FROM pg_stat_io),
           (SELECT buffers_written FROM pg_stat_checkpointer), buf, bdirt,
           (SELECT count(*) FROM pg_visibility('mm_t') WHERE all_visible),
           (SELECT count(*) FROM pg_visibility('mm_t') WHERE all_frozen),
           (SELECT count(*) FROM pg_visibility('mm_t') WHERE all_visible AND NOT all_frozen);
    INSERT INTO mm.iosnap
    SELECT s, object, backend_type, context, writes, write_bytes, extends, extend_bytes, fsyncs
      FROM pg_stat_io;
    INSERT INTO mm.vmpage
    SELECT s, blkno, all_visible, all_frozen
      FROM pg_visibility('mm_t');
END $$;

-- stage-by-stage deltas (mirrors mt_report with the extra columns)
CREATE OR REPLACE FUNCTION mm_report(OUT stage text, OUT wal_bytes numeric,
                                     OUT io_writes bigint, OUT chk_writes bigint,
                                     OUT buf_pages bigint, OUT buf_dirty bigint,
                                     OUT vm_av bigint, OUT vm_af bigint, OUT vm_av_only bigint)
RETURNS SETOF record
LANGUAGE plpgsql STABLE AS $$
DECLARE prev mm.snap%ROWTYPE; cur mm.snap%ROWTYPE; first boolean := true;
BEGIN
    FOR cur IN SELECT * FROM mm.snap ORDER BY seq LOOP
        IF first THEN
            first := false;
            stage := cur.stage; wal_bytes := 0; io_writes := 0; chk_writes := 0;
            buf_pages := cur.buf_pages; buf_dirty := cur.buf_dirty;
            vm_av := cur.vm_av; vm_af := cur.vm_af; vm_av_only := cur.vm_av_only;
            RETURN NEXT;
        ELSE
            stage := cur.stage;
            wal_bytes := pg_wal_lsn_diff(cur.wal_lsn, prev.wal_lsn);
            io_writes := cur.io_writes - prev.io_writes;
            chk_writes := cur.chk_writes - prev.chk_writes;
            buf_pages := cur.buf_pages; buf_dirty := cur.buf_dirty;
            vm_av := cur.vm_av; vm_af := cur.vm_af; vm_av_only := cur.vm_av_only;
            RETURN NEXT;
        END IF;
        prev := cur;
    END LOOP;
END $$;

-- pg_stat_io write_bytes delta per stage, per (object, context), summed over backends
CREATE OR REPLACE FUNCTION mm_io_report(OUT stage text, OUT object text, OUT context text,
                                        OUT write_bytes numeric)
RETURNS SETOF record
LANGUAGE sql STABLE AS $$
    SELECT s.stage, c.object, c.context, sum(c.write_bytes - coalesce(p.write_bytes, 0))
      FROM mm.snap s
      JOIN mm.iosnap c ON c.seq = s.seq
      LEFT JOIN mm.iosnap p ON p.seq = s.seq - 1
                            AND p.object = c.object
                            AND p.backend_type = c.backend_type
                            AND p.context = c.context
     WHERE (SELECT count(*) FROM mm.snap) >= 2
       AND s.seq > (SELECT min(seq) FROM mm.snap)
     GROUP BY s.seq, s.stage, c.object, c.context
     HAVING sum(c.write_bytes - coalesce(p.write_bytes, 0)) <> 0
     ORDER BY s.seq, sum(c.write_bytes - coalesce(p.write_bytes, 0)) DESC;
$$;

-- VM transitions between consecutive stages: pages gaining/losing all_visible,
-- pages gaining all_frozen
CREATE OR REPLACE FUNCTION mm_vm_report(OUT stage text, OUT av_set bigint,
                                        OUT av_clear bigint, OUT af_set bigint)
RETURNS SETOF record
LANGUAGE sql STABLE AS $$
    SELECT s.stage,
           count(*) FILTER (WHERE NOT p.av AND c.av),
           count(*) FILTER (WHERE p.av AND NOT c.av),
           count(*) FILTER (WHERE NOT p.af AND c.af)
      FROM mm.snap s
      JOIN mm.vmpage c ON c.seq = s.seq
      JOIN mm.vmpage p ON p.seq = s.seq - 1 AND p.blkno = c.blkno
     WHERE s.seq > (SELECT min(seq) FROM mm.snap)
     GROUP BY s.seq, s.stage
     ORDER BY s.seq;
$$;

-- summary: cumulative physical work between the insert snapshot and the final snapshot
CREATE OR REPLACE FUNCTION mm_summary(OUT stages int, OUT pages bigint,
                                      OUT rel_main_wb numeric, OUT wal_bytes numeric,
                                      OUT chk_writes bigint, OUT flushes_per_page numeric)
RETURNS record
LANGUAGE plpgsql STABLE AS $$
DECLARE lo int; hi int;
BEGIN
    SELECT min(seq), max(seq) INTO lo, hi FROM mm.snap;
    stages := (SELECT count(*) FROM mm.snap);
    pages := (SELECT relpages FROM pg_class WHERE oid = 'mm_t'::regclass);
    rel_main_wb := (SELECT sum(c.write_bytes - coalesce(p.write_bytes, 0))
                      FROM mm.iosnap c
                      LEFT JOIN mm.iosnap p ON p.seq = c.seq - 1
                                            AND p.object = c.object
                                            AND p.backend_type = c.backend_type
                                            AND p.context = c.context
                     WHERE c.seq > lo AND c.object = 'relation');
    wal_bytes := (SELECT pg_wal_lsn_diff(s2.wal_lsn, s1.wal_lsn)
                    FROM mm.snap s1, mm.snap s2
                   WHERE s1.seq = lo AND s2.seq = hi);
    chk_writes := (SELECT s2.chk_writes - s1.chk_writes
                     FROM mm.snap s1, mm.snap s2
                    WHERE s1.seq = lo AND s2.seq = hi);
    flushes_per_page := rel_main_wb / nullif(pages, 0) / 8192.0;
END $$;
