-- wl-sort: sort-heavy workload for temporary-file interference (FDP-1).
-- Forces external-merge sorts onto temp files with tiny work_mem.
-- ops = number of sorts to run per steady phase.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
    EXECUTE format('INSERT INTO wt (id, payload) SELECT g, repeat(''x'', %L)::bytea FROM generate_series(1, %L) g', plen, rows);
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM wl_steady(ops, plen);
END $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE i bigint;
BEGIN
    SET LOCAL work_mem = '64kB';
    FOR i IN 1..ops LOOP
        -- LIMIT ALL forces the ORDER BY to execute (external merge -> temp tapes)
        PERFORM count(*) FROM (SELECT id FROM wt ORDER BY payload LIMIT ALL) s;
    END LOOP;
END $$;
