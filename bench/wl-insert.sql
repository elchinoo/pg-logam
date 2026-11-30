-- wl-insert: one-pass INSERT of new rows.  logical bytes = ops x payload bytes.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void LANGUAGE sql AS $$ SELECT 1 $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE base bigint := (SELECT COALESCE(max(id), 0) FROM wt);
BEGIN
    INSERT INTO wt (id, payload)
    SELECT base + g, repeat('x', plen)::bytea FROM generate_series(1, ops) g;
END $$;
