-- wl-hotspot-moving: the active key range shifts every segment (8 segments over the
-- steady window).  Exposes stale classification, stranded extents and adaptation lag.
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
DECLARE n bigint := (SELECT count(*) FROM wt);
        seg bigint := GREATEST(n / 8, 1);
        per bigint := GREATEST(ops / 8, 1);
        s int; i bigint; lo bigint;
BEGIN
    FOR s IN 0..7 LOOP
        lo := 1 + s * seg;
        FOR i IN 1..per LOOP
            UPDATE wt SET payload = repeat('y', plen)::bytea
            WHERE id = lo + floor(random() * seg);
        END LOOP;
    END LOOP;
END $$;
