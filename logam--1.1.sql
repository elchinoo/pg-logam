\echo Use "CREATE EXTENSION logam" to load this file. \quit

CREATE FUNCTION logam_tableam_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME'
LANGUAGE C STRICT;

CREATE ACCESS METHOD logam TYPE TABLE HANDLER logam_tableam_handler;

COMMENT ON ACCESS METHOD logam IS
  'Append/log-friendly table AM: heap page format and WAL; inserts follow per-backend sequential page ranges (new pages, or runs of emptied pages)';


-- ---------------------------------------------------------------------
-- Delta counters
--
-- A counter "hits" is:
--   hits_base   (k, v)     one row per key, holds the folded total
--   hits_delta  (k, d, g)  append-only increments, partitioned by g in {0,1};
--                          never updated or deleted row by row
--   hits        (k, v)     view = base + sum(all deltas)
--
-- Increments are plain INSERTs.  The partition they go to is chosen by the
-- CLOCK: g = floor(epoch / window) % 2, so the write path reads no shared
-- state at all (no state table, no lock, no sequence).  logam_counter_fold()
-- folds the partition that is NOT current, so writers are never stalled by a
-- fold: it locks the retired partition SHARE ROW EXCLUSIVE (waits for its
-- in-flight writers to commit), adds per-key sums to the base table in key
-- order, and removes them (DELETE by default, MVCC-safe), all in one transaction.
--
-- Correctness does not depend on the clock.  Whatever partition a row is in,
-- the fold takes the lock before it reads and removes the rows in the same
-- transaction, so a row is either seen by the fold or waits for it.  A stale
-- or skewed clock only decides which partition is "retired", i.e. whether a
-- writer may have to wait.
-- ---------------------------------------------------------------------

-- Registry of counters.  Metadata lives in a table, not in a comment string
-- that anyone can edit.  Keyed by (schema, name) of the counter view so it
-- survives dump/restore (OIDs would not).
CREATE TABLE @extschema@.logam_counters (
    schema_name    name NOT NULL,
    counter_name   name NOT NULL,
    window_seconds int  NOT NULL CHECK (window_seconds >= 1),
    PRIMARY KEY (schema_name, counter_name)
);
SELECT pg_catalog.pg_extension_config_dump('@extschema@.logam_counters', '');

CREATE FUNCTION logam_counter_create(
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
    base_cols text;
    delta_cols text;
BEGIN
    IF name IS NULL OR key_type IS NULL OR value_type IS NULL OR base_am IS NULL
       OR delta_am IS NULL OR window_seconds IS NULL THEN
        RAISE EXCEPTION 'logam_counter_create: arguments must not be NULL';
    END IF;
    IF window_seconds < 1 THEN
        RAISE EXCEPTION 'window_seconds must be >= 1';
    END IF;
    -- Generated names are <name>_base, <name>_delta and <name>_delta_0/1.  PostgreSQL silently
    -- truncates identifiers to 63 bytes, which could make two counters collide or make a name
    -- no longer match what logam_counter_parts() derives, so reject long names instead.
    IF octet_length(name) > 63 - octet_length('_delta_0') THEN
        RAISE EXCEPTION 'counter name "%" is too long: at most % bytes (generated table names add a suffix)',
            name, 63 - octet_length('_delta_0');
    END IF;
    -- Only integer value types are correct by construction (numeric or float would
    -- silently round or lose precision through the bigint API).  value_type is the
    -- type of ONE increment, stored compactly in the delta table.  Everything that
    -- ADDS increments up (the fold, the view, the base total) is bigint, so a pile of
    -- individually valid integer increments can never overflow and wedge the counter.
    IF value_type NOT IN ('smallint'::regtype, 'integer'::regtype, 'bigint'::regtype) THEN
        RAISE EXCEPTION 'value_type must be smallint, integer or bigint, not %', value_type;
    END IF;
    -- Column order is chosen for the row layout.  PostgreSQL pads every column to its
    -- type's alignment, so fixed-width columns go first, widest first, and variable-length
    -- ones last (a short varlena needs no alignment).  An int key beside a bigint value in
    -- (k, d, g) order wastes 4 padding bytes per row: 15% more pages, measured.  The
    -- counter view and every function use column NAMES, so the physical order is private.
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
    INSERT INTO @extschema@.logam_counters VALUES (sch, name, window_seconds);
END $$;

-- Remove a counter and everything logam_counter_create made for it.
CREATE FUNCTION logam_counter_drop(counter regclass)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
BEGIN
    EXECUTE format('DROP VIEW %I.%I', p.sch, p.rel);
    EXECUTE format('DROP TABLE %s', p.delta);
    EXECUTE format('DROP TABLE %s', p.base);
    DELETE FROM @extschema@.logam_counters WHERE schema_name = p.sch AND counter_name = p.rel;
END $$;

-- Resolve the counter's object names from the counter view.
CREATE FUNCTION logam_counter_parts(counter regclass,
    OUT sch text, OUT rel text, OUT base text, OUT delta text,
    OUT value_type text, OUT window_seconds int)
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
BEGIN
    IF counter IS NULL THEN
        RAISE EXCEPTION 'counter must not be NULL';
    END IF;
    SELECT n.nspname, c.relname, r.window_seconds
      INTO STRICT sch, rel, window_seconds
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN @extschema@.logam_counters r
        ON r.schema_name = n.nspname AND r.counter_name = c.relname
     WHERE c.oid = counter AND c.relkind = 'v';
    base  := format('%I.%I', sch, rel || '_base');
    delta := format('%I.%I', sch, rel || '_delta');
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = to_regclass(base) AND a.attname = 'v';
EXCEPTION WHEN no_data_found OR undefined_table THEN
    RAISE EXCEPTION '% is not a logam counter', counter;
END $$;

-- Record one increment (append-only).
CREATE FUNCTION logam_counter_add(counter regclass, key anyelement, delta bigint DEFAULT 1)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
BEGIN
    EXECUTE format('INSERT INTO %s (k, d) VALUES ($1, $2)', p.delta) USING key, delta;
END $$;

-- Record many increments in one statement: one executor run and one parse
-- instead of one per increment.  deltas defaults to 1 per key.
CREATE FUNCTION logam_counter_add_many(counter regclass, keys anyarray, deltas bigint[] DEFAULT NULL)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
    n bigint;
BEGIN
    IF deltas IS NOT NULL AND cardinality(deltas) <> cardinality(keys) THEN
        RAISE EXCEPTION 'keys and deltas must have the same length';
    END IF;
    EXECUTE format('INSERT INTO %s (k, d) SELECT k, d FROM unnest($1, $2) AS u(k, d)', p.delta)
      USING keys, COALESCE(deltas, array_fill(1::bigint, ARRAY[cardinality(keys)]));
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Current value of one key.  Cost is O(pending deltas): keep folding.
CREATE FUNCTION logam_counter_get(counter regclass, key anyelement)
RETURNS bigint
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
    r bigint;
BEGIN
    EXECUTE format($q$
        SELECT COALESCE((SELECT v FROM %1$s WHERE k = $1), 0)
             + COALESCE((SELECT sum(d) FROM %2$s WHERE k = $1), 0)$q$,
        p.base, p.delta) INTO r USING key;
    RETURN r;
END $$;

-- Fold pending deltas into the base table; returns the number of keys
-- updated, or -1 if it did nothing: another fold of this counter is running,
-- or a lock could not be had within lock_wait.  Either way nothing is
-- changed; just call again later.
--
-- By default only the RETIRED partition (not the one writers use right now)
-- is folded, so writers never wait for the fold; rows written during the
-- current window are folded on a later call.  force => true folds both,
-- which makes writers of the active partition wait for the fold.
--
-- Runs in one transaction, so it can be called from anywhere (pg_cron, a
-- loop, psql) and a failure leaves nothing half done.  It needs READ
-- COMMITTED: under a snapshot taken before the lock was granted it would
-- miss rows and then truncate them.
CREATE FUNCTION logam_counter_fold(counter regclass,
                                   lock_wait interval DEFAULT '2 seconds',
                                   force boolean DEFAULT false,
                                   reclaim text DEFAULT 'delete')
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
    cur smallint := (floor(date_part('epoch', now()) / p.window_seconds)::bigint % 2)::smallint;
    part smallint;
    n bigint := 0;
    k bigint;
    old_lock_timeout text := current_setting('lock_timeout');
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'logam_counter_fold requires READ COMMITTED isolation';
    END IF;
    IF reclaim IS NULL OR reclaim NOT IN ('delete', 'truncate') THEN
        RAISE EXCEPTION 'reclaim must be ''delete'' or ''truncate'', not %', reclaim;
    END IF;

    -- One fold per counter at a time.  Two folds that lock the two partitions
    -- and the base rows in different orders can deadlock (shown by test), so
    -- the loser reports "busy" instead of waiting.
    IF NOT pg_try_advisory_xact_lock(hashtext('logam_counter_fold'), counter::oid::int) THEN
        RETURN -1;
    END IF;

    BEGIN
        -- bound every wait: on timeout the subtransaction (and the fold) rolls back
        PERFORM set_config('lock_timeout', (extract(epoch FROM lock_wait) * 1000)::bigint::text || 'ms', true);

        FOR part IN SELECT x FROM unnest(CASE WHEN force THEN ARRAY[1 - cur, cur]::smallint[]
                                              ELSE ARRAY[1 - cur]::smallint[] END) AS x
        LOOP
            -- waits for in-flight writers of this partition to commit
            EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', p.sch, p.rel || '_delta_' || part);
            -- fresh snapshot per statement (READ COMMITTED): sees everything they committed
            EXECUTE format($q$
                INSERT INTO %1$s AS b (k, v)
                SELECT k, sum(d)::bigint FROM %2$s GROUP BY k ORDER BY k
                ON CONFLICT (k) DO UPDATE SET v = b.v + EXCLUDED.v$q$,
                p.base, format('%I.%I', p.sch, p.rel || '_delta_' || part), p.value_type);
            GET DIAGNOSTICS k = ROW_COUNT;
            n := n + k;
            IF reclaim = 'delete' THEN
                -- MVCC-safe: transactions whose snapshot predates this fold still see the rows
                -- (their deleter commits after their snapshot), so REPEATABLE READ and
                -- SERIALIZABLE readers keep reading consistent totals.  Costs row-level WAL and
                -- dead tuples that autovacuum reclaims (the partitions are tuned for it).
                EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
            ELSE
                -- TRUNCATE is fast and leaves no dead rows, but it is NOT MVCC-safe: a
                -- REPEATABLE READ / SERIALIZABLE transaction whose snapshot predates this fold
                -- and that has not yet read the partition will see it empty, and so read the
                -- old base value without the folded deltas (reproduced: 100 instead of 150).
                -- Use only when no such transactions exist.  It never queues for the strong
                -- lock (a queued request would block every new reader of the view); with
                -- readers active it falls back to DELETE.
                BEGIN
                    EXECUTE format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE NOWAIT', p.sch, p.rel || '_delta_' || part);
                    EXECUTE format('TRUNCATE %I.%I', p.sch, p.rel || '_delta_' || part);
                EXCEPTION WHEN lock_not_available THEN
                    EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
                END;
            END IF;
        END LOOP;
        -- give the caller's transaction its own lock_timeout back
        PERFORM set_config('lock_timeout', old_lock_timeout, true);
    EXCEPTION WHEN lock_not_available THEN
        RAISE NOTICE 'logam_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
        RETURN -1;
    END;
    RETURN n;
END $$;

-- This backend's placement counters (see DESIGN.md).  placement_hits / placements is the
-- "placement success" rate: how often a tuple landed on the page logam asked heap to use.
CREATE FUNCTION logam_stats(
    OUT placements bigint, OUT placement_hits bigint, OUT placement_misses bigint,
    OUT no_hint bigint, OUT ranges_extended bigint, OUT ranges_recycled bigint,
    OUT ranges_sparse bigint, OUT pages_extended bigint, OUT max_range_pages bigint,
    OUT sweeps bigint, OUT sweeps_empty bigint, OUT cursor_evictions bigint,
    OUT cursor_invalidations bigint)
RETURNS record
AS 'MODULE_PATHNAME', 'logam_stats'
LANGUAGE C STRICT;
