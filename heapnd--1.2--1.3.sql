\echo Use "ALTER EXTENSION heapnd UPDATE TO '1.3'" to load this file. \quit

-- ---------------------------------------------------------------------
-- 1.2 -> 1.3: counter fixes.  Only CREATE OR REPLACE FUNCTION is used, so function OIDs, grants,
-- ownership and objects that depend on the functions are preserved, and the upgrade cannot be
-- blocked by a view that calls one of them.
--
--  * heapnd_counter_fold adds the pending deltas of every locked partition per key in NUMERIC
--    and checks only the FINAL value.  Before, each partition's per-key subtotal had to fit bigint
--    on its own and partitions were added one after the other, so a counter whose true value was
--    representable (base -1, pending +9223372036854775807 and +1) could not be folded while the
--    view showed it.  A value that really exceeds bigint now fails with a message that names the
--    counter and the key instead of a bare "bigint out of range".
--  * lock_wait: values below 1 ms are rounded UP to 1 ms (they used to become "0ms", which turns
--    the timeout off), and values beyond what lock_timeout accepts are rejected with a clear error.
--  * the active window is taken from the clock (clock_timestamp), not from transaction start, so a
--    long-running caller does not mistake the current partition for the retired one.
--  * heapnd_counter_parts also checks that the counter has exactly its two partitions with the
--    expected bounds, in the counter's schema, that the view depends on the base and delta tables,
--    and that the key columns have the same type.  heapnd_counter_migrate uses it too.
--  * heapnd_counter_create uses max_identifier_length and rejects a NULL current schema.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION heapnd_counter_create(
    name           text,
    key_type       regtype DEFAULT 'bigint',
    value_type     regtype DEFAULT 'bigint',
    base_am        name    DEFAULT 'heap',
    delta_am       name    DEFAULT 'heap',
    window_seconds int     DEFAULT 10)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    sch text := current_schema();
    maxlen int := current_setting('max_identifier_length')::int;
    base_cols text;
    delta_cols text;
BEGIN
    IF name IS NULL OR key_type IS NULL OR value_type IS NULL OR base_am IS NULL
       OR delta_am IS NULL OR window_seconds IS NULL THEN
        RAISE EXCEPTION 'heapnd_counter_create: arguments must not be NULL';
    END IF;
    IF sch IS NULL THEN
        RAISE EXCEPTION 'heapnd_counter_create: there is no current schema (search_path names no existing schema); create the counter in an explicit schema';
    END IF;
    IF window_seconds < 1 THEN
        RAISE EXCEPTION 'window_seconds must be >= 1';
    END IF;
    -- Generated names are <name>_base, <name>_delta and <name>_delta_0/1.  PostgreSQL silently
    -- truncates identifiers beyond max_identifier_length (63 bytes unless compiled otherwise), which
    -- could make two counters collide or no longer match what heapnd_counter_parts() derives.
    IF octet_length(name) > maxlen - octet_length('_delta_0') THEN
        RAISE EXCEPTION 'counter name "%" is too long: at most % bytes (generated table names add a suffix)',
            name, maxlen - octet_length('_delta_0');
    END IF;
    -- Only integer value types are correct by construction (numeric or float would silently round or
    -- lose precision through the bigint API).  value_type is the type of ONE increment.  The fold and
    -- the view add increments up exactly (numeric); only the final total has to fit bigint.
    IF value_type NOT IN ('smallint'::regtype, 'integer'::regtype, 'bigint'::regtype) THEN
        RAISE EXCEPTION 'value_type must be smallint, integer or bigint, not %', value_type;
    END IF;
    -- Column order is chosen for the row layout (see DESIGN.md): fixed-width columns first, widest
    -- first, variable-length ones last.  Everything uses column NAMES, so the physical order is private.
    SELECT string_agg(def, ', ' ORDER BY varlen, -al, ord)
      INTO delta_cols
      FROM (
        SELECT 1 AS ord, format('k %s NOT NULL', key_type) AS def, t.typlen < 0 AS varlen,
               CASE t.typalign WHEN 'd' THEN 8 WHEN 'i' THEN 4 WHEN 's' THEN 2 ELSE 1 END AS al
          FROM pg_type t WHERE t.oid = key_type
        UNION ALL
        SELECT 2, format('d %s NOT NULL', value_type), t.typlen < 0,
               CASE t.typalign WHEN 'd' THEN 8 WHEN 'i' THEN 4 WHEN 's' THEN 2 ELSE 1 END
          FROM pg_type t WHERE t.oid = value_type
        UNION ALL
        SELECT 3, format($g$g smallint NOT NULL DEFAULT ((floor(date_part('epoch', now()) / %s)::bigint %% 2)::smallint)$g$,
                         window_seconds), false, 2
      ) s;
    SELECT string_agg(def, ', ' ORDER BY varlen, -al, ord)
      INTO base_cols
      FROM (
        SELECT 1 AS ord, format('k %s NOT NULL', key_type) AS def, t.typlen < 0 AS varlen,
               CASE t.typalign WHEN 'd' THEN 8 WHEN 'i' THEN 4 WHEN 's' THEN 2 ELSE 1 END AS al
          FROM pg_type t WHERE t.oid = key_type
        UNION ALL
        SELECT 2, 'v bigint NOT NULL', false, 8
      ) s;

    EXECUTE format('CREATE TABLE %I.%I (%s, PRIMARY KEY (k)) USING %I WITH (fillfactor = 70)',
                   sch, name || '_base', base_cols, base_am);
    EXECUTE format('CREATE TABLE %I.%I (%s) PARTITION BY LIST (g)',
                   sch, name || '_delta', delta_cols);
    EXECUTE format('CREATE TABLE %I.%I PARTITION OF %I.%I FOR VALUES IN (0) USING %I WITH (autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_threshold = 5000)',
                   sch, name || '_delta_0', sch, name || '_delta', delta_am);
    EXECUTE format('CREATE TABLE %I.%I PARTITION OF %I.%I FOR VALUES IN (1) USING %I WITH (autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_threshold = 5000)',
                   sch, name || '_delta_1', sch, name || '_delta', delta_am);
    EXECUTE format($v$
        CREATE VIEW %1$I.%2$I AS
        SELECT COALESCE(b.k, s.k) AS k,
               (COALESCE(b.v, 0)::numeric + COALESCE(s.d, 0))::bigint AS v
          FROM %1$I.%3$I b
          FULL JOIN (SELECT k, sum(d) AS d FROM %1$I.%5$I GROUP BY k) s
            ON b.k = s.k
        $v$, sch, name, name || '_base', value_type, name || '_delta');
    INSERT INTO @extschema@.heapnd_counters VALUES (sch, name, window_seconds);
END $$;

-- Resolve the counter's object names from the counter view, and check that the objects it was
-- created with are still what we expect: a counter whose tables were dropped and replaced by
-- something else, or that gained or lost a partition, must not be folded, migrated or dropped.
-- This validates structure (names, schema, partition bounds, view dependencies, key types); it does
-- not make a counter owned by someone else safe to operate on: the functions run with the CALLER's
-- privileges, so folding a counter you do not trust runs its owner's triggers as you.
CREATE OR REPLACE FUNCTION heapnd_counter_parts(counter regclass,
    OUT sch text, OUT rel text, OUT base text, OUT delta text,
    OUT value_type text, OUT window_seconds int)
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    base_oid oid;
    delta_oid oid;
    nsp_oid oid;
    gattnum smallint;
BEGIN
    IF counter IS NULL THEN
        RAISE EXCEPTION 'counter must not be NULL';
    END IF;
    SELECT n.nspname, c.relname, r.window_seconds, c.relnamespace
      INTO STRICT sch, rel, window_seconds, nsp_oid
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN @extschema@.heapnd_counters r
        ON r.schema_name = n.nspname AND r.counter_name = c.relname
     WHERE c.oid = counter AND c.relkind = 'v';
    base  := format('%I.%I', sch, rel || '_base');
    delta := format('%I.%I', sch, rel || '_delta');
    base_oid := to_regclass(base);
    delta_oid := to_regclass(delta);
    IF base_oid IS NULL OR delta_oid IS NULL THEN
        RAISE EXCEPTION '% is registered as a heapnd counter but its base/delta tables are missing or not what heapnd_counter_create made', counter;
    END IF;
    SELECT attnum INTO gattnum FROM pg_attribute
     WHERE attrelid = delta_oid AND attname = 'g' AND NOT attisdropped;
    IF (SELECT relkind FROM pg_class WHERE oid = base_oid) <> 'r'
       OR (SELECT relkind FROM pg_class WHERE oid = delta_oid) <> 'p'
       -- exactly the two partitions heapnd_counter_create made, in the counter's schema, with their
       -- bounds.  The bounds are compared against pg_get_expr's rendering of a smallint list
       -- partition bound; if a future PostgreSQL formats it differently this check rejects a valid
       -- counter, i.e. it fails closed (refuses to fold), never open.
       OR (SELECT count(*) FROM pg_inherits WHERE inhparent = delta_oid) <> 2
       OR (SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = delta_oid AND c.relnamespace = nsp_oid
              AND ((c.relname = rel || '_delta_0' AND replace(pg_get_expr(c.relpartbound, c.oid), '''', '') = 'FOR VALUES IN (0)')
                OR (c.relname = rel || '_delta_1' AND replace(pg_get_expr(c.relpartbound, c.oid), '''', '') = 'FOR VALUES IN (1)'))) <> 2
       OR gattnum IS NULL
       OR (SELECT count(*) FROM pg_partitioned_table pt
            WHERE pt.partrelid = delta_oid AND pt.partstrat = 'l' AND pt.partnatts = 1
              AND pt.partattrs[0] = gattnum) <> 1
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = base_oid AND attname IN ('k', 'v') AND NOT attisdropped) <> 2
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = delta_oid AND attname IN ('k', 'd', 'g') AND NOT attisdropped) <> 3
       OR (SELECT count(DISTINCT atttypid) FROM pg_attribute
            WHERE attname = 'k' AND NOT attisdropped AND attrelid IN (base_oid, delta_oid)) <> 1
       -- the view must be built on these two tables
       OR NOT EXISTS (SELECT 1 FROM pg_rewrite rw JOIN pg_depend d
                        ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
                       WHERE rw.ev_class = counter AND d.refclassid = 'pg_class'::regclass
                         AND d.refobjid = base_oid)
       OR NOT EXISTS (SELECT 1 FROM pg_rewrite rw JOIN pg_depend d
                        ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
                       WHERE rw.ev_class = counter AND d.refclassid = 'pg_class'::regclass
                         AND d.refobjid = delta_oid) THEN
        RAISE EXCEPTION '% is registered as a heapnd counter but its base/delta tables are missing or not what heapnd_counter_create made', counter;
    END IF;
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = base_oid AND a.attname = 'v';
EXCEPTION WHEN no_data_found THEN
    RAISE EXCEPTION '% is not a heapnd counter', counter;
END $$;

-- Fold pending deltas into the base table; returns the number of keys updated, or -1 if it did
-- nothing: another fold of this counter is running, or a lock could not be had within lock_wait
-- (which applies to EACH lock request: the fold takes one lock per partition it folds).  Either way
-- nothing is changed; just call again later.  Errors if lock_wait is not a positive interval of at
-- most about 24 days; values below 1 ms are rounded up to 1 ms.
--
-- By default only the RETIRED partition (not the one writers use right now) is folded, so writers
-- never wait for the fold; rows written during the current window are folded on a later call.
-- force => true folds both, which makes writers of the active partition wait for the fold.
--
-- The deltas of all folded partitions are added up per key exactly (numeric) and only the final
-- value has to fit bigint.  If it does not, the fold fails with an error naming the key and the
-- pending rows stay (the counter has outgrown its type: the view cannot show that key either).
--
-- The folded rows are removed with DELETE, which is MVCC-safe: a REPEATABLE READ or SERIALIZABLE
-- transaction whose snapshot predates the fold still sees both the old base row and the not-yet-deleted
-- deltas.  (TRUNCATE is not: such a reader could see the partition empty and read a total that is
-- too small.  bench/unsafe_fold.sql has a TRUNCATE fold for benchmarks only.)
--
-- Runs in the caller's transaction, so it can be called from anywhere (pg_cron, a loop, psql) and a
-- failure leaves nothing half done; its locks are held until the caller commits, so call it in a
-- short transaction of its own.  It needs READ COMMITTED: under a snapshot taken before the lock was
-- granted it would miss rows.
CREATE OR REPLACE FUNCTION heapnd_counter_fold(counter regclass,
                                              lock_wait interval DEFAULT '2 seconds',
                                              force boolean DEFAULT false)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
    -- the window is the clock's, not the caller's transaction start (a long-running caller would
    -- otherwise lock the partition writers are using right now)
    cur smallint := (floor(date_part('epoch', clock_timestamp()) / p.window_seconds)::bigint % 2)::smallint;
    parts smallint[];
    part smallint;
    src text;
    n bigint := 0;
    k bigint;
    big record;
    badkey text;
    ms numeric;
    old_lock_timeout text := current_setting('lock_timeout');
BEGIN
    IF lock_wait IS NULL OR lock_wait <= interval '0' THEN
        RAISE EXCEPTION 'lock_wait must be a positive interval (0 would disable the lock timeout)';
    END IF;
    ms := ceil(extract(epoch FROM lock_wait) * 1000);       -- never 0: a submillisecond wait means 1 ms
    IF ms > 2147483647 THEN
        RAISE EXCEPTION 'lock_wait % is too large: lock_timeout accepts at most 2147483647 ms (about 24 days)', lock_wait;
    END IF;
    IF force IS NULL THEN
        RAISE EXCEPTION 'force must not be NULL';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'heapnd_counter_fold requires READ COMMITTED isolation';
    END IF;

    -- One fold per counter at a time.  Two folds that lock the two partitions and the base rows in
    -- different orders can deadlock (shown by test), so the loser reports "busy" instead of waiting.
    IF NOT pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int) THEN
        RETURN -1;
    END IF;

    parts := CASE WHEN force THEN ARRAY[1 - cur, cur]::smallint[] ELSE ARRAY[1 - cur]::smallint[] END;
    SELECT string_agg(format('SELECT k, d FROM %I.%I', p.sch, p.rel || '_delta_' || x), ' UNION ALL ')
      INTO src FROM unnest(parts) AS x;
    BEGIN
        -- bound every wait: on timeout the subtransaction (and the fold) rolls back
        PERFORM set_config('lock_timeout', ms::bigint::text || 'ms', true);

        -- waits for in-flight writers of these partitions to commit
        FOREACH part IN ARRAY parts LOOP
            EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', p.sch, p.rel || '_delta_' || part);
        END LOOP;

        -- Keys whose pending total fits bigint: one upsert in key order; "b.v + EXCLUDED.v" is a single
        -- bigint addition, which fails only if the FINAL value does not fit.  Fresh snapshot per
        -- statement (READ COMMITTED): sees everything the writers committed before we got the locks.
        EXECUTE format($q$
            INSERT INTO %1$s AS b (k, v)
            SELECT k, t::bigint
              FROM (SELECT k, sum(d)::numeric AS t FROM (%2$s) u GROUP BY k) s
             WHERE t BETWEEN -9223372036854775808 AND 9223372036854775807
             ORDER BY k
            ON CONFLICT (k) DO UPDATE SET v = b.v + EXCLUDED.v$q$, p.base, src);
        GET DIAGNOSTICS k = ROW_COUNT;
        n := n + k;

        -- Keys whose pending total alone exceeds bigint (the base may bring the final value back
        -- into range): exact arithmetic.  A final value that does not fit raises
        -- numeric_value_out_of_range in the cast below; the outer exception handler rolls the
        -- whole fold back and reports it with a key name.
        FOR big IN EXECUTE format($q$
            SELECT k, sum(d)::numeric AS t FROM (%s) u GROUP BY k
            HAVING sum(d)::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807
            ORDER BY k$q$, src)
        LOOP
            EXECUTE format('INSERT INTO %s (k, v) VALUES ($1, 0) ON CONFLICT (k) DO NOTHING', p.base)
              USING big.k;
            EXECUTE format('UPDATE %s SET v = (v::numeric + $2)::bigint WHERE k = $1', p.base)
              USING big.k, big.t;
            n := n + 1;
        END LOOP;

        FOREACH part IN ARRAY parts LOOP
            EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
        END LOOP;
        -- give the caller's transaction its own lock_timeout back
        PERFORM set_config('lock_timeout', old_lock_timeout, true);
    EXCEPTION
        WHEN lock_not_available THEN
            RAISE NOTICE 'heapnd_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
            RETURN -1;
        WHEN numeric_value_out_of_range THEN
            -- the fold's changes are rolled back; name a key whose total does not fit (best effort)
            EXECUTE format($q$
                SELECT s.k::text FROM (SELECT k, sum(d)::numeric AS t FROM (%s) u GROUP BY k) s
                  JOIN %s b ON b.k = s.k
                 WHERE b.v::numeric + s.t NOT BETWEEN -9223372036854775808 AND 9223372036854775807
                 ORDER BY s.k LIMIT 1$q$, src, p.base) INTO badkey;
            RAISE EXCEPTION 'counter %: the value for key % would exceed bigint; nothing was folded', counter, badkey
                USING ERRCODE = 'numeric_value_out_of_range';
    END;
    RETURN n;
END $$;

-- Migrate counters made by an older heapnd_counter_create() (see 1.1 -> 1.2).  Each counter is
-- validated with heapnd_counter_parts() first, so a registry row whose objects were replaced or
-- are missing is reported and skipped instead of having its view rewritten.
CREATE OR REPLACE FUNCTION heapnd_counter_migrate(counter regclass DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    FOR r IN SELECT l.schema_name AS sch, l.counter_name AS nm
               FROM @extschema@.heapnd_counters l
              WHERE counter IS NULL
                 OR counter = to_regclass(format('%I.%I', l.schema_name, l.counter_name))
              ORDER BY 1, 2
    LOOP
        BEGIN
            PERFORM heapnd_counter_parts(to_regclass(format('%I.%I', r.sch, r.nm)));
            -- add exactly (numeric) and check only the final value; same column names and types
            EXECUTE format($v$
                CREATE OR REPLACE VIEW %1$I.%2$I AS
                SELECT COALESCE(b.k, s.k) AS k,
                       (COALESCE(b.v, 0)::numeric + COALESCE(s.d, 0))::bigint AS v
                  FROM %1$I.%3$I b
                  FULL JOIN (SELECT k, sum(d) AS d FROM %1$I.%4$I GROUP BY k) s
                    ON b.k = s.k
                $v$, r.sch, r.nm, r.nm || '_base', r.nm || '_delta');
            -- rows are removed by DELETE now, so keep autovacuum on their heels
            EXECUTE format('ALTER TABLE %I.%I SET (autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_threshold = 5000)',
                           r.sch, r.nm || '_delta_0');
            EXECUTE format('ALTER TABLE %I.%I SET (autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_threshold = 5000)',
                           r.sch, r.nm || '_delta_1');
            n := n + 1;
        EXCEPTION WHEN undefined_table OR undefined_object OR invalid_table_definition OR raise_exception THEN
            RAISE NOTICE 'heapnd: counter %.% has missing or changed objects and was not migrated', r.sch, r.nm;
        END;
    END LOOP;
    RETURN n;
END $$;
