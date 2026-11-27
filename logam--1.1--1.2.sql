\echo Use "ALTER EXTENSION logam UPDATE TO '1.2'" to load this file. \quit

-- ---------------------------------------------------------------------
-- 1.1 -> 1.2
--
-- Two different scripts were published under the name 1.1: the original, whose
-- logam_counter_fold(counter, lock_wait, force) folded with TRUNCATE (not
-- snapshot-safe), and a later one that changed it to a 4-argument function and
-- added logam_stats().  This script upgrades either of them, so it drops every
-- variant before recreating the functions, and it migrates counters that already
-- exist (their views are separate objects that CREATE OR REPLACE FUNCTION would
-- never touch).
--
-- Changes: folding is always MVCC-safe (DELETE); counter validation (NULL
-- arguments, lock_wait, object structure, generated-name length); delta tables
-- default to heap; drop and fold share one lock; the view adds exactly (numeric)
-- and checks only the final value; logam_stats() returns (name, value) rows and
-- logam_stats_reset() exists.
-- ---------------------------------------------------------------------

DROP FUNCTION IF EXISTS logam_counter_fold(regclass, interval, boolean, text);
DROP FUNCTION IF EXISTS logam_counter_fold(regclass, interval, boolean);
DROP FUNCTION IF EXISTS logam_counter_get(regclass, anyelement);
DROP FUNCTION IF EXISTS logam_counter_add_many(regclass, anyarray, bigint[]);
DROP FUNCTION IF EXISTS logam_counter_add(regclass, anyelement, bigint);
DROP FUNCTION IF EXISTS logam_counter_parts(regclass);
DROP FUNCTION IF EXISTS logam_counter_drop(regclass);
DROP FUNCTION IF EXISTS logam_counter_migrate(regclass);
DROP FUNCTION IF EXISTS logam_counter_create(text, regtype, regtype, name, name, integer);
DROP FUNCTION IF EXISTS logam_stats();

-- Create a counter: <name>_base, <name>_delta (+ _delta_0/_delta_1) and the view <name>.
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

-- Remove a counter and everything logam_counter_create made for it.  Waits for a fold in
-- progress (same lock) instead of failing, so a counter is never dropped under a fold.
CREATE FUNCTION logam_counter_drop(counter regclass)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('logam_counter_fold'), counter::oid::int);
    EXECUTE format('DROP VIEW %I.%I', p.sch, p.rel);
    EXECUTE format('DROP TABLE %s', p.delta);
    EXECUTE format('DROP TABLE %s', p.base);
    DELETE FROM @extschema@.logam_counters WHERE schema_name = p.sch AND counter_name = p.rel;
END $$;

-- Resolve the counter's object names from the counter view, and check that the objects
-- it was created with are still what we expect (a counter whose tables were dropped and
-- replaced by something else must not be folded or dropped).
CREATE FUNCTION logam_counter_parts(counter regclass,
    OUT sch text, OUT rel text, OUT base text, OUT delta text,
    OUT value_type text, OUT window_seconds int)
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    base_oid oid;
    delta_oid oid;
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
    base_oid := to_regclass(base);
    delta_oid := to_regclass(delta);
    IF base_oid IS NULL OR delta_oid IS NULL
       OR (SELECT relkind FROM pg_class WHERE oid = base_oid) <> 'r'
       OR (SELECT relkind FROM pg_class WHERE oid = delta_oid) <> 'p'
       OR (SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = delta_oid
              AND c.relname IN (rel || '_delta_0', rel || '_delta_1')) <> 2
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = base_oid AND attname IN ('k', 'v') AND NOT attisdropped) <> 2
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = delta_oid AND attname IN ('k', 'd', 'g') AND NOT attisdropped) <> 3 THEN
        RAISE EXCEPTION '% is registered as a logam counter but its base/delta tables are missing or not what logam_counter_create made', counter;
    END IF;
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = base_oid AND a.attname = 'v';
EXCEPTION WHEN no_data_found THEN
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
    IF key IS NULL THEN
        RAISE EXCEPTION 'key must not be NULL';
    END IF;
    IF delta IS NULL THEN
        RAISE EXCEPTION 'delta must not be NULL';
    END IF;
    EXECUTE format('INSERT INTO %s (k, d) VALUES ($1, $2)', p.delta) USING key, delta;
END $$;

-- Record many increments in one statement: one executor run and one parse
-- instead of one per increment.  deltas defaults to 1 per key (NULL is the
-- "use the default" convention, so this function is not STRICT); NULL keys or NULL
-- deltas inside the arrays are rejected.
CREATE FUNCTION logam_counter_add_many(counter regclass, keys anyarray, deltas bigint[] DEFAULT NULL)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := logam_counter_parts(counter);
    n bigint;
BEGIN
    IF keys IS NULL THEN
        RAISE EXCEPTION 'keys must not be NULL';
    END IF;
    IF deltas IS NOT NULL AND cardinality(deltas) <> cardinality(keys) THEN
        RAISE EXCEPTION 'keys and deltas must have the same length';
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(keys) AS u(k) WHERE k IS NULL) THEN
        RAISE EXCEPTION 'keys must not contain NULL';
    END IF;
    IF deltas IS NOT NULL AND EXISTS (SELECT 1 FROM unnest(deltas) AS u(d) WHERE d IS NULL) THEN
        RAISE EXCEPTION 'deltas must not contain NULL';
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
    IF key IS NULL THEN
        RAISE EXCEPTION 'key must not be NULL';
    END IF;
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
-- The folded rows are removed with DELETE, which is MVCC-safe: a REPEATABLE READ
-- or SERIALIZABLE transaction whose snapshot predates the fold still sees both the
-- old base row and the not-yet-deleted deltas.  (TRUNCATE is not: such a reader
-- could see the partition empty and read a total that is too small.  There is no
-- TRUNCATE mode in this API; bench/unsafe_fold.sql has one for benchmarks only.)
--
-- Runs in one transaction, so it can be called from anywhere (pg_cron, a
-- loop, psql) and a failure leaves nothing half done.  It needs READ
-- COMMITTED: under a snapshot taken before the lock was granted it would
-- miss rows.  lock_wait must be positive: PostgreSQL treats lock_timeout = 0
-- as "no timeout", which would mean waiting forever.
CREATE FUNCTION logam_counter_fold(counter regclass,
                                   lock_wait interval DEFAULT '2 seconds',
                                   force boolean DEFAULT false)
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
    IF lock_wait IS NULL OR lock_wait <= interval '0' THEN
        RAISE EXCEPTION 'lock_wait must be a positive interval (0 would disable the lock timeout)';
    END IF;
    IF force IS NULL THEN
        RAISE EXCEPTION 'force must not be NULL';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'logam_counter_fold requires READ COMMITTED isolation';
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
            -- fresh snapshot per statement (READ COMMITTED): sees everything they committed.
            -- The per-key sum of one fold's deltas must fit bigint (the final total is checked
            -- when it is stored); beyond that this fold fails and the rows stay pending.
            EXECUTE format($q$
                INSERT INTO %1$s AS b (k, v)
                SELECT k, sum(d)::bigint FROM %2$s GROUP BY k ORDER BY k
                ON CONFLICT (k) DO UPDATE SET v = b.v + EXCLUDED.v$q$,
                p.base, format('%I.%I', p.sch, p.rel || '_delta_' || part));
            GET DIAGNOSTICS k = ROW_COUNT;
            n := n + k;
            EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
        END LOOP;
        -- give the caller's transaction its own lock_timeout back
        PERFORM set_config('lock_timeout', old_lock_timeout, true);
    EXCEPTION WHEN lock_not_available THEN
        RAISE NOTICE 'logam_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
        RETURN -1;
    END;
    RETURN n;
END $$;

-- This backend's placement counters as (name, value) rows; see DESIGN.md for what each
-- means.  placement_rows_matched / placement_rows is the placement-success rate.  Counters
-- are per backend and count physical operations (including those of aborted transactions).
CREATE FUNCTION logam_stats()
RETURNS TABLE (name text, value bigint)
AS 'MODULE_PATHNAME', 'logam_stats_rows'
LANGUAGE C VOLATILE;

CREATE FUNCTION logam_stats_reset()
RETURNS void
AS 'MODULE_PATHNAME', 'logam_stats_reset'
LANGUAGE C VOLATILE;

-- Migrate counters made by an older logam_counter_create().  Their views and delta partitions are
-- ordinary user objects, not members of the extension, and PostgreSQL does not let an extension
-- script replace non-member objects, so this cannot run as part of the upgrade.  Run it once after
-- ALTER EXTENSION logam UPDATE (it is idempotent).  Until then old counters keep working: the new
-- fold and functions accept the old views; only the exact-arithmetic view and the autovacuum
-- settings on the delta partitions are missing.
--   SELECT logam_counter_migrate();            -- every registered counter
--   SELECT logam_counter_migrate('my_counter'); -- one counter
-- Needs to own the counter's objects (SECURITY INVOKER).  Returns the number of counters migrated.
CREATE FUNCTION logam_counter_migrate(counter regclass DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    FOR r IN SELECT l.schema_name AS sch, l.counter_name AS nm
               FROM @extschema@.logam_counters l
              WHERE counter IS NULL
                 OR counter = to_regclass(format('%I.%I', l.schema_name, l.counter_name))
              ORDER BY 1, 2
    LOOP
        BEGIN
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
        EXCEPTION WHEN undefined_table OR undefined_object OR invalid_table_definition THEN
            RAISE NOTICE 'logam: counter %.% has missing or changed objects and was not migrated', r.sch, r.nm;
        END;
    END LOOP;
    RETURN n;
END $$;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM @extschema@.logam_counters) THEN
        RAISE NOTICE 'logam 1.2: existing counters keep working; run SELECT logam_counter_migrate() once to update their views and delta-table autovacuum settings';
    END IF;
END $$;
