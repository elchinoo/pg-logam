-- wl-upd-idx: uniform random single-row updates of an INDEXED column (k2): key-column
-- updates cannot be HOT, so this exercises non-HOT same-page and cross-page paths.
-- logical bytes = ops x payload bytes.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint PRIMARY KEY, k2 int, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
    EXECUTE format('INSERT INTO wt (id, k2, payload) SELECT g, 0, repeat(''x'', %L)::bytea FROM generate_series(1, %L) g', plen, rows);
    CREATE INDEX wt_k2 ON wt (k2);
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM wl_steady(ops, plen);
END $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE n bigint := (SELECT count(*) FROM wt); i bigint; target_id bigint;
BEGIN
    FOR i IN 1..ops LOOP
        target_id := 1 + floor(random() * n);
        UPDATE wt SET k2 = floor(random() * 1000000)::int WHERE id = target_id;
    END LOOP;
END $$;
