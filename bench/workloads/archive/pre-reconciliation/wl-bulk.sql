-- wl-bulk: periodic mass UPDATE of the whole table (4 passes, batched per 5000 rows).
-- Probe for false hot promotion of one-shot updaters.  logical bytes = ops x payload bytes.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
    EXECUTE format('INSERT INTO wt (id, payload) SELECT g, repeat(''x'', %L)::bytea FROM generate_series(1, %L) g', plen, rows);
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void LANGUAGE sql AS $$ SELECT 1 $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE n bigint := (SELECT count(*) FROM wt);
        batch bigint := 5000;
        passes int := GREATEST(ops / GREATEST(n, 1), 1);
        p int; lo bigint;
BEGIN
    FOR p IN 1..passes LOOP
        lo := 1;
        WHILE lo <= n LOOP
            UPDATE wt SET payload = repeat('z', plen)::bytea
            WHERE id >= lo AND id < lo + batch;
            lo := lo + batch;
        END LOOP;
    END LOOP;
END $$;
