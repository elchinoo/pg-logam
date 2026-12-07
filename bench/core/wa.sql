-- bench/core/wa.sql - write-amplification capture for the 0B benchmark foundation.
-- wa.take() snapshots catalog counters; wa.globals()/wa.tuples() diff two snapshots.
-- Definitions (plan Appendix A):
--   WA_version = heap tuple-version bytes created / logical application bytes modified
--                (version bytes approximated as (n_tup_ins + n_tup_upd) x measured avg row
--                bytes; the approximation is stated, not hidden)
--   WA_WAL     = WAL bytes / logical bytes  (pg_wal_lsn_diff)
--   WA_host    = bytes written to host storage / logical bytes
--                (pg_stat_io buffer writes + WAL; sysfs sector delta captured by the shell
--                harness when available is the cross-check)
--   WA_device  = NAND bytes / host bytes - device telemetry only, not measured here.
CREATE SCHEMA wa;
CREATE TABLE wa.snap (
    seq            int PRIMARY KEY,
    at             timestamptz,
    wal_lsn        pg_lsn,
    io_reads       bigint,
    io_read_bytes  bigint,
    io_writes      bigint,
    io_write_bytes bigint,
    io_fsyncs      bigint,
    chk_writes     bigint,
    temp_bytes     bigint,
    tup            jsonb
);

-- per-(object, backend_type, context) pg_stat_io snapshot rows, for the
-- FDP-1 file-level write characterization (who writes which file category).
CREATE TABLE wa.iosnap (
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

CREATE FUNCTION wa.take(seq int, tbls text[]) RETURNS void
LANGUAGE sql AS $$
    INSERT INTO wa.snap
    SELECT seq, clock_timestamp(), pg_current_wal_lsn(),
           sum(io.reads), sum(io.read_bytes), sum(io.writes), sum(io.write_bytes), sum(io.fsyncs),
           (SELECT buffers_written FROM pg_stat_checkpointer),
           (SELECT temp_bytes FROM pg_stat_database WHERE datname = current_database()),
           (SELECT jsonb_agg(jsonb_build_object(
                'relname', s.relname, 'ins', s.n_tup_ins, 'upd', s.n_tup_upd, 'del', s.n_tup_del,
                'hot', s.n_tup_hot_upd, 'newpage', s.n_tup_newpage_upd,
                'live', s.n_live_tup, 'dead', s.n_dead_tup,
                'vac', s.vacuum_count, 'avac', s.autovacuum_count))
              FROM pg_stat_user_tables s WHERE s.relname = ANY (tbls))
    FROM pg_stat_io io;
    INSERT INTO wa.iosnap
    SELECT seq, io.object::text, io.backend_type::text, io.context::text,
           io.writes, io.write_bytes, io.extends, io.extend_bytes, io.fsyncs
      FROM pg_stat_io io;
$$;

-- global deltas between two snapshots (WAL, buffer I/O, checkpointer, temp files)
CREATE FUNCTION wa.globals(a int, b int,
    OUT wal_bytes numeric, OUT reads bigint, OUT read_bytes bigint,
    OUT writes bigint, OUT write_bytes bigint, OUT fsyncs bigint,
    OUT chk_writes bigint, OUT temp_bytes bigint)
LANGUAGE plpgsql STABLE AS $$
DECLARE r1 wa.snap%ROWTYPE; r2 wa.snap%ROWTYPE;
BEGIN
    SELECT * INTO r1 FROM wa.snap WHERE seq = a;
    SELECT * INTO r2 FROM wa.snap WHERE seq = b;
    wal_bytes   := pg_wal_lsn_diff(r2.wal_lsn, r1.wal_lsn);
    reads       := r2.io_reads       - r1.io_reads;
    read_bytes  := r2.io_read_bytes  - r1.io_read_bytes;
    writes      := r2.io_writes      - r1.io_writes;
    write_bytes := r2.io_write_bytes - r1.io_write_bytes;
    fsyncs      := r2.io_fsyncs      - r1.io_fsyncs;
    chk_writes  := r2.chk_writes     - r1.chk_writes;
    temp_bytes  := r2.temp_bytes     - r1.temp_bytes;
END $$;

-- per-table tuple-counter deltas between two snapshots
CREATE FUNCTION wa.tuples(a int, b int,
    OUT relname text, OUT ins bigint, OUT upd bigint, OUT del bigint,
    OUT hot bigint, OUT newpage bigint, OUT live_delta bigint, OUT dead_delta bigint,
    OUT vac bigint, OUT avac bigint)
RETURNS SETOF record
LANGUAGE sql STABLE AS $$
    SELECT bj.relname,
           bj.ins - aj.ins, bj.upd - aj.upd, bj.del - aj.del,
           bj.hot - aj.hot, bj.newpage - aj.newpage,
           bj.live - aj.live, bj.dead - aj.dead, bj.vac - aj.vac, bj.avac - aj.avac
      FROM (SELECT s.seq, x.* FROM wa.snap s, jsonb_to_recordset(s.tup)
              AS x(relname text, ins bigint, upd bigint, del bigint, hot bigint,
                   newpage bigint, live bigint, dead bigint, vac bigint, avac bigint)) aj(seq, relname, ins, upd, del, hot, newpage, live, dead, vac, avac)
      JOIN (SELECT s.seq, x.* FROM wa.snap s, jsonb_to_recordset(s.tup)
              AS x(relname text, ins bigint, upd bigint, del bigint, hot bigint,
                   newpage bigint, live bigint, dead bigint, vac bigint, avac bigint)) bj(seq, relname, ins, upd, del, hot, newpage, live, dead, vac, avac)
        ON aj.seq = a AND bj.seq = b AND aj.relname = bj.relname;
$$;
-- wl_debt: residual state after the drain phase (Appendix A: deferred work must be
-- reported, not left to masquerade as a write reduction).  Estimates are marked.
CREATE OR REPLACE FUNCTION wl_debt(OUT metric text, OUT value numeric)
RETURNS SETOF record
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY SELECT 'n_live_tup_est'::text, s.n_live_tup::numeric
                   FROM pg_stat_user_tables s WHERE s.relname = 'wt';
    RETURN QUERY SELECT 'n_dead_tup_est'::text, s.n_dead_tup::numeric
                   FROM pg_stat_user_tables s WHERE s.relname = 'wt';
    RETURN QUERY SELECT 'rel_bytes'::text, pg_relation_size('wt'::regclass)::numeric;
    RETURN QUERY SELECT 'avg_row_bytes'::text,
                        pg_relation_size('wt'::regclass)::numeric / GREATEST((SELECT count(*) FROM wt), 1);
    IF to_regproc('pg_visibility') IS NOT NULL THEN
        RETURN QUERY SELECT 'vm_all_visible_pages'::text,
                            (SELECT count(*) FROM pg_visibility('wt'::regclass) WHERE all_visible)::numeric;
        RETURN QUERY SELECT 'vm_all_frozen_pages'::text,
                            (SELECT count(*) FROM pg_visibility('wt'::regclass) WHERE all_frozen)::numeric;
    END IF;
END $$;

-- per-(object, backend_type, context) deltas between two snapshots (FDP-1).
CREATE FUNCTION wa.iosplit(a int, b int,
    OUT object text, OUT backend_type text, OUT context text,
    OUT writes bigint, OUT write_bytes bigint,
    OUT extends bigint, OUT extend_bytes bigint, OUT fsyncs bigint)
RETURNS SETOF record
LANGUAGE sql STABLE AS $$
    SELECT bj.object, bj.backend_type, bj.context,
           bj.writes - aj.writes, bj.write_bytes - aj.write_bytes,
           bj.extends - aj.extends, bj.extend_bytes - aj.extend_bytes,
           bj.fsyncs - aj.fsyncs
      FROM wa.iosnap aj
      JOIN wa.iosnap bj ON bj.seq = b
        AND bj.object = aj.object AND bj.backend_type = aj.backend_type
        AND bj.context = aj.context
     WHERE aj.seq = a
     ORDER BY 5 DESC;
$$;
