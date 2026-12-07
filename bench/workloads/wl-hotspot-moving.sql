-- wl-hotspot-moving: the active key range shifts every segment (8 segments over the
-- steady window).  Exposes stale classification, stranded extents and adaptation lag.
-- logical bytes = ops x payload bytes.
--
-- When the HeapND reference classifier is active (heapnd.enabled=on and
-- heapnd.classifier='reference'), each segment first SETs heapnd.hot_lo /
-- heapnd.hot_threshold to the segment's key range, giving the reference
-- classifier zero-lag knowledge of the moving hotspot (prediction horizon H =
-- one segment, threshold K = 1 future update).  The guard skips the SET on
-- stock builds, on the randomized control (heapnd.classifier='random', whose
-- hot budget must stay fixed) and on stamp-classifier runs (where the GUCs
-- are inert anyway).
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
        s int; i bigint; target_id bigint; lo bigint;
BEGIN
    FOR s IN 0..7 LOOP
        lo := 1 + s * seg;
        BEGIN
            IF current_setting('heapnd.enabled', true) = 'on'
               AND current_setting('heapnd.classifier', true) = 'reference' THEN
                EXECUTE format('SET heapnd.hot_lo = %s', lo);
                EXECUTE format('SET heapnd.hot_threshold = %s', lo + seg - 1);
            END IF;
        EXCEPTION WHEN undefined_object THEN NULL;
        END;
        FOR i IN 1..per LOOP
            target_id := lo + floor(random() * seg);
            UPDATE wt SET payload = repeat('y', plen)::bytea WHERE id = target_id;
        END LOOP;
    END LOOP;
END $$;
