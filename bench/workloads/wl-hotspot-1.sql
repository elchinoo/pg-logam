-- wl-hotspot-1: skewed updates confined to 1% of the keys (fixed hotspot).
-- logical bytes = ops x payload bytes.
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
DECLARE n bigint := GREATEST((SELECT count(*) FROM wt) / 100, 1); i bigint; target_id bigint;
BEGIN
    FOR i IN 1..ops LOOP
        target_id := 1 + floor(random() * n);
        UPDATE wt SET payload = repeat('y', plen)::bytea WHERE id = target_id;
    END LOOP;
END $$;
