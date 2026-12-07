-- wl-queue: rows inserted and then updated once almost immediately (insert-then-soon-update
-- pipeline).  Probe for the hot insert policy.  logical bytes = ops x (row + payload) bytes.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void LANGUAGE sql AS $$ SELECT 1 $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE base bigint := (SELECT COALESCE(max(id), 0) FROM wt); i bigint;
BEGIN
    FOR i IN 1..ops LOOP
        INSERT INTO wt (id, payload) VALUES (base + i, repeat('q', plen)::bytea);
        UPDATE wt SET payload = repeat('r', plen)::bytea WHERE id = base + i;
    END LOOP;
END $$;
