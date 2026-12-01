-- BENCHMARK ONLY.  A fold that reclaims with TRUNCATE instead of DELETE, to measure what the
-- MVCC-safe default costs.  It is NOT snapshot-safe: a REPEATABLE READ / SERIALIZABLE transaction
-- whose snapshot predates the fold, and which has not yet read the delta partition, sees the
-- partition empty and reads a total that is too small (reproduced: 100 instead of 150).  Never
-- install this in a database whose applications use those isolation levels.  It is deliberately
-- not part of the extension.
CREATE OR REPLACE FUNCTION bench_counter_fold_truncate(counter regclass,
                                   lock_wait interval DEFAULT '2 seconds',
                                   force boolean DEFAULT false)
RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
    cur smallint := (floor(date_part('epoch', now()) / p.window_seconds)::bigint % 2)::smallint;
    part smallint;
    n bigint := 0;
    k bigint;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int) THEN
        RETURN -1;
    END IF;
    PERFORM set_config('lock_timeout', (extract(epoch FROM lock_wait) * 1000)::bigint::text || 'ms', true);
    FOR part IN SELECT x FROM unnest(CASE WHEN force THEN ARRAY[1 - cur, cur]::smallint[]
                                          ELSE ARRAY[1 - cur]::smallint[] END) AS x
    LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', p.sch, p.rel || '_delta_' || part);
        EXECUTE format($q$
            INSERT INTO %1$s AS b (k, v)
            SELECT k, sum(d)::bigint FROM %2$s GROUP BY k ORDER BY k
            ON CONFLICT (k) DO UPDATE SET v = b.v + EXCLUDED.v$q$,
            p.base, format('%I.%I', p.sch, p.rel || '_delta_' || part));
        GET DIAGNOSTICS k = ROW_COUNT;
        n := n + k;
        BEGIN
            EXECUTE format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE NOWAIT', p.sch, p.rel || '_delta_' || part);
            EXECUTE format('TRUNCATE %I.%I', p.sch, p.rel || '_delta_' || part);
        EXCEPTION WHEN lock_not_available THEN
            EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
        END;
    END LOOP;
    RETURN n;
END $$;
