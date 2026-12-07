-- wl-hotspot-1-burn: stationary 1% hotspot like wl-hotspot-1, but each update
-- runs in its own plpgsql exception-block subtransaction (fresh sub-XID per
-- update, so stamp age advances per op), and each of 8 iterations first burns
-- burn = 6 x per XIDs via discarded subtransactions.  Simulates "other
-- database activity" advancing the XID clock without heapnd updates: fixed
-- XID-window decay kills stamps prematurely, update-time (adaptive) decay
-- must survive.  logical bytes = ops x payload bytes.
CREATE OR REPLACE FUNCTION wl_pre(am text, ff int, rows bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE wt (id bigint PRIMARY KEY, payload bytea) USING %I WITH (fillfactor = %L)', am, ff);
    EXECUTE format('INSERT INTO wt (id, payload) SELECT g, repeat(''x'', %L)::bytea FROM generate_series(1, %L) g', plen, rows);
    CREATE TABLE wt_burn (n bigint);
    INSERT INTO wt_burn VALUES (0);
END $$;

-- Burn xids XIDs via discarded subtransaction writes: an UPDATE inside an
-- exception block forces a sub-XID assignment; rolling back (or normally
-- completing) still consumes the XID from the global counter.  Verified:
-- 1000 blocks advance the counter by ~1000 (txid_current()-based burning
-- does NOT work: it re-references the top-level XID and advances ~2/1000).
CREATE OR REPLACE FUNCTION wl_burn(xids bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE b bigint;
BEGIN
    FOR b IN 1..xids LOOP
        BEGIN
            UPDATE wt_burn SET n = n + 1;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION wl_ramp(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM wl_steady(ops, plen);
END $$;

CREATE OR REPLACE FUNCTION wl_steady(ops bigint, plen int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE n bigint := (SELECT count(*) FROM wt);
        hot bigint := GREATEST((SELECT count(*) FROM wt) / 100, 1);
        per bigint := GREATEST(ops / 8, 1);
        burn bigint := GREATEST(ops / 8, 1) * 4;
        s int; i bigint; target_id bigint;
BEGIN
    FOR s IN 1..8 LOOP
        PERFORM wl_burn(burn);
        FOR i IN 1..per LOOP
            BEGIN
                target_id := 1 + floor(random() * hot);
                UPDATE wt SET payload = repeat('y', plen)::bytea WHERE id = target_id;
            EXCEPTION WHEN OTHERS THEN RAISE;
            END;
        END LOOP;
    END LOOP;
END $$;
