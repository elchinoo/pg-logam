\echo Use "CREATE EXTENSION heapnd" to load this file. \quit

CREATE FUNCTION heapnd_tableam_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME'
LANGUAGE C STRICT;

CREATE ACCESS METHOD heapnd TYPE TABLE HANDLER heapnd_tableam_handler;

COMMENT ON ACCESS METHOD heapnd IS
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
-- state at all (no state table, no lock, no sequence).  heapnd_counter_fold()
-- folds the partition that is NOT current, so writers are never stalled by a
-- fold: it locks the retired partition SHARE ROW EXCLUSIVE (waits for its
-- in-flight writers to commit), adds per-key sums to the base table in key
-- order, and TRUNCATEs it, all in one transaction.
--
-- Correctness does not depend on the clock.  Whatever partition a row is in,
-- the fold takes the lock before it reads and truncates in the same
-- transaction, so a row is either seen by the fold or waits for it.  A stale
-- or skewed clock only decides which partition is "retired", i.e. whether a
-- writer may have to wait.
-- ---------------------------------------------------------------------

-- Registry of counters.  Metadata lives in a table, not in a comment string
-- that anyone can edit.  Keyed by (schema, name) of the counter view so it
-- survives dump/restore (OIDs would not).
CREATE TABLE @extschema@.heapnd_counters (
    schema_name    name NOT NULL,
    counter_name   name NOT NULL,
    window_seconds int  NOT NULL CHECK (window_seconds >= 1),
    PRIMARY KEY (schema_name, counter_name)
);
SELECT pg_catalog.pg_extension_config_dump('@extschema@.heapnd_counters', '');

CREATE FUNCTION heapnd_counter_create(
    name           text,
    key_type       regtype DEFAULT 'bigint',
    value_type     regtype DEFAULT 'bigint',
    base_am        name    DEFAULT 'heap',
    delta_am       name    DEFAULT 'heapnd',
    window_seconds int     DEFAULT 10)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    sch text := current_schema();
    base_cols text;
    delta_cols text;
BEGIN
    IF window_seconds < 1 THEN
        RAISE EXCEPTION 'window_seconds must be >= 1';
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
    EXECUTE format('CREATE TABLE %I.%I PARTITION OF %I.%I FOR VALUES IN (0) USING %I',
                   sch, name || '_delta_0', sch, name || '_delta', delta_am);
    EXECUTE format('CREATE TABLE %I.%I PARTITION OF %I.%I FOR VALUES IN (1) USING %I',
                   sch, name || '_delta_1', sch, name || '_delta', delta_am);
    EXECUTE format($v$
        CREATE VIEW %1$I.%2$I AS
        SELECT COALESCE(b.k, s.k) AS k,
               COALESCE(b.v, 0) + COALESCE(s.d, 0) AS v
          FROM %1$I.%3$I b
          FULL JOIN (SELECT k, sum(d)::bigint AS d FROM %1$I.%5$I GROUP BY k) s
            ON b.k = s.k
        $v$, sch, name, name || '_base', value_type, name || '_delta');
    INSERT INTO @extschema@.heapnd_counters VALUES (sch, name, window_seconds);
END $$;

-- Remove a counter and everything heapnd_counter_create made for it.
CREATE FUNCTION heapnd_counter_drop(counter regclass)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
BEGIN
    EXECUTE format('DROP VIEW %I.%I', p.sch, p.rel);
    EXECUTE format('DROP TABLE %s', p.delta);
    EXECUTE format('DROP TABLE %s', p.base);
    DELETE FROM @extschema@.heapnd_counters WHERE schema_name = p.sch AND counter_name = p.rel;
END $$;

-- Resolve the counter's object names from the counter view.
CREATE FUNCTION heapnd_counter_parts(counter regclass,
    OUT sch text, OUT rel text, OUT base text, OUT delta text,
    OUT value_type text, OUT window_seconds int)
LANGUAGE plpgsql STABLE AS $$
DECLARE
BEGIN
    SELECT n.nspname, c.relname, r.window_seconds
      INTO STRICT sch, rel, window_seconds
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN @extschema@.heapnd_counters r
        ON r.schema_name = n.nspname AND r.counter_name = c.relname
     WHERE c.oid = counter AND c.relkind = 'v';
    base  := format('%I.%I', sch, rel || '_base');
    delta := format('%I.%I', sch, rel || '_delta');
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = to_regclass(base) AND a.attname = 'v';
EXCEPTION WHEN no_data_found OR undefined_table THEN
    RAISE EXCEPTION '% is not a heapnd counter', counter;
END $$;

-- Record one increment (append-only).
CREATE FUNCTION heapnd_counter_add(counter regclass, key anyelement, delta bigint DEFAULT 1)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
BEGIN
    EXECUTE format('INSERT INTO %s (k, d) VALUES ($1, $2)', p.delta) USING key, delta;
END $$;

-- Record many increments in one statement: one executor run and one parse
-- instead of one per increment.  deltas defaults to 1 per key.
CREATE FUNCTION heapnd_counter_add_many(counter regclass, keys anyarray, deltas bigint[] DEFAULT NULL)
RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE FUNCTION heapnd_counter_get(counter regclass, key anyelement)
RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE FUNCTION heapnd_counter_fold(counter regclass,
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
    old_lock_timeout text := current_setting('lock_timeout');
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'heapnd_counter_fold requires READ COMMITTED isolation';
    END IF;

    -- One fold per counter at a time.  Two folds that lock the two partitions
    -- and the base rows in different orders can deadlock (shown by test), so
    -- the loser reports "busy" instead of waiting.
    IF NOT pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int) THEN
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
            -- TRUNCATE needs ACCESS EXCLUSIVE.  Never queue for it: a queued request would
            -- block every new reader of the view behind it, and a steady stream of readers
            -- would starve the fold.  If readers are active, remove the rows instead (plain
            -- row-level DELETE, which needs no strong lock and is safe under MVCC); VACUUM
            -- reclaims them later.
            BEGIN
                EXECUTE format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE NOWAIT', p.sch, p.rel || '_delta_' || part);
                EXECUTE format('TRUNCATE %I.%I', p.sch, p.rel || '_delta_' || part);
            EXCEPTION WHEN lock_not_available THEN
                EXECUTE format('DELETE FROM %I.%I', p.sch, p.rel || '_delta_' || part);
            END;
        END LOOP;
        -- give the caller's transaction its own lock_timeout back
        PERFORM set_config('lock_timeout', old_lock_timeout, true);
    EXCEPTION WHEN lock_not_available THEN
        RAISE NOTICE 'heapnd_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
        RETURN -1;
    END;
    RETURN n;
END $$;


-- ---------------------------------------------------------------------
-- 1.1 -> 1.2
--
-- Two different scripts were published under the name 1.1: the original, whose
-- heapnd_counter_fold(counter, lock_wait, force) folded with TRUNCATE (not
-- snapshot-safe), and a later one that changed it to a 4-argument function and
-- added a record-returning heapnd_stats().  This script upgrades either of them.
-- Functions whose signature did not change are replaced in place (CREATE OR REPLACE), so their
-- OIDs, grants, ownership and dependent objects (a view that calls one) survive the upgrade; only
-- the two that cannot be replaced are dropped: the 4-argument fold of the later variant and the old
-- heapnd_stats().  Counters that already exist are migrated separately (their views are separate
-- objects that CREATE OR REPLACE FUNCTION would never touch).
--
-- Changes: folding is always MVCC-safe (DELETE); counter validation (NULL
-- arguments, lock_wait, object structure, generated-name length); delta tables
-- default to heap; drop and fold share one lock; the view adds exactly (numeric)
-- and checks only the final value; heapnd_stats() returns (name, value) rows and
-- heapnd_stats_reset() exists.
-- ---------------------------------------------------------------------

DROP FUNCTION IF EXISTS heapnd_counter_fold(regclass, interval, boolean, text);
DROP FUNCTION IF EXISTS heapnd_stats();

-- Create a counter: <name>_base, <name>_delta (+ _delta_0/_delta_1) and the view <name>.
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
    base_cols text;
    delta_cols text;
BEGIN
    IF name IS NULL OR key_type IS NULL OR value_type IS NULL OR base_am IS NULL
       OR delta_am IS NULL OR window_seconds IS NULL THEN
        RAISE EXCEPTION 'heapnd_counter_create: arguments must not be NULL';
    END IF;
    IF window_seconds < 1 THEN
        RAISE EXCEPTION 'window_seconds must be >= 1';
    END IF;
    -- Generated names are <name>_base, <name>_delta and <name>_delta_0/1.  PostgreSQL silently
    -- truncates identifiers to 63 bytes, which could make two counters collide or make a name
    -- no longer match what heapnd_counter_parts() derives, so reject long names instead.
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
    INSERT INTO @extschema@.heapnd_counters VALUES (sch, name, window_seconds);
END $$;

-- Remove a counter and everything heapnd_counter_create made for it.  Waits for a fold in
-- progress (same lock) instead of failing, so a counter is never dropped under a fold.
CREATE OR REPLACE FUNCTION heapnd_counter_drop(counter regclass)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int);
    EXECUTE format('DROP VIEW %I.%I', p.sch, p.rel);
    EXECUTE format('DROP TABLE %s', p.delta);
    EXECUTE format('DROP TABLE %s', p.base);
    DELETE FROM @extschema@.heapnd_counters WHERE schema_name = p.sch AND counter_name = p.rel;
END $$;

-- Resolve the counter's object names from the counter view, and check that the objects
-- it was created with are still what we expect (a counter whose tables were dropped and
-- replaced by something else must not be folded or dropped).
CREATE OR REPLACE FUNCTION heapnd_counter_parts(counter regclass,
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
      JOIN @extschema@.heapnd_counters r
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
        RAISE EXCEPTION '% is registered as a heapnd counter but its base/delta tables are missing or not what heapnd_counter_create made', counter;
    END IF;
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = base_oid AND a.attname = 'v';
EXCEPTION WHEN no_data_found THEN
    RAISE EXCEPTION '% is not a heapnd counter', counter;
END $$;

-- Record one increment (append-only).
CREATE OR REPLACE FUNCTION heapnd_counter_add(counter regclass, key anyelement, delta bigint DEFAULT 1)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE OR REPLACE FUNCTION heapnd_counter_add_many(counter regclass, keys anyarray, deltas bigint[] DEFAULT NULL)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE OR REPLACE FUNCTION heapnd_counter_get(counter regclass, key anyelement)
RETURNS bigint
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE OR REPLACE FUNCTION heapnd_counter_fold(counter regclass,
                                   lock_wait interval DEFAULT '2 seconds',
                                   force boolean DEFAULT false)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
        RAISE EXCEPTION 'heapnd_counter_fold requires READ COMMITTED isolation';
    END IF;

    -- One fold per counter at a time.  Two folds that lock the two partitions
    -- and the base rows in different orders can deadlock (shown by test), so
    -- the loser reports "busy" instead of waiting.
    IF NOT pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int) THEN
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
        RAISE NOTICE 'heapnd_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
        RETURN -1;
    END;
    RETURN n;
END $$;

-- This backend's placement counters as (name, value) rows; see DESIGN.md for what each
-- means.  placement_rows_matched / placement_rows is the placement-success rate.  Counters
-- are per backend and count physical operations (including those of aborted transactions).
CREATE FUNCTION heapnd_stats()
RETURNS TABLE (name text, value bigint)
AS 'MODULE_PATHNAME', 'heapnd_stats_rows'
LANGUAGE C VOLATILE;

CREATE FUNCTION heapnd_stats_reset()
RETURNS void
AS 'MODULE_PATHNAME', 'heapnd_stats_reset'
LANGUAGE C VOLATILE;

-- Migrate counters made by an older heapnd_counter_create().  Their views and delta partitions are
-- ordinary user objects, not members of the extension, and PostgreSQL does not let an extension
-- script replace non-member objects, so this cannot run as part of the upgrade.  Run it once after
-- ALTER EXTENSION heapnd UPDATE (it is idempotent).  Until then old counters keep working: the new
-- fold and functions accept the old views; only the exact-arithmetic view and the autovacuum
-- settings on the delta partitions are missing.
--   SELECT heapnd_counter_migrate();            -- every registered counter
--   SELECT heapnd_counter_migrate('my_counter'); -- one counter
-- Needs to own the counter's objects (SECURITY INVOKER).  Returns the number of counters migrated.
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
            RAISE NOTICE 'heapnd: counter %.% has missing or changed objects and was not migrated', r.sch, r.nm;
        END;
    END LOOP;
    RETURN n;
END $$;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM @extschema@.heapnd_counters) THEN
        RAISE NOTICE 'heapnd 1.2: existing counters keep working; run SELECT heapnd_counter_migrate() once to update their views and delta-table autovacuum settings';
    END IF;
END $$;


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


-- ---------------------------------------------------------------------
-- 1.3 -> 1.4: counter hardening.  Only CREATE OR REPLACE FUNCTION is used for existing
-- functions, so their OIDs, grants, ownership and dependent objects survive; the new objects
-- (statistics table, status functions) are additions and change no existing behavior.
--
--  * partial-fold overflow is now a distinct condition: when folding only the retired partition
--    would push a key past bigint but the FULL pending total (both partitions) fits, the fold
--    fails with an error that says so and advises retrying with force => true, instead of
--    reporting the counter as having outgrown its type.
--  * the overflow diagnostic LEFT JOINs the base table (a key that exists only in the delta
--    tables is now named correctly; a missing base row counts as 0).
--  * exact arithmetic is applied uniformly: sum(d::numeric) in the view, heapnd_counter_get(),
--    the fold and the diagnostics, so a large backlog of smallint/integer increments can never
--    overflow the aggregate before the final value is checked (bigint increments already
--    aggregate as numeric; this closes the int/smallint gap).
--  * heapnd_counter_parts() also requires: base.v exactly bigint and base.k with its unique
--    constraint (the fold's ON CONFLICT (k) relies on it), k/v/d/g still NOT NULL, delta.d an
--    allowed integer type, the partition key g smallint, matching k collations, the view's own
--    (k, v) columns with v bigint, and no triggers or row-level security on the base, delta or
--    partitions (they would silently change what the fold reads and writes).  It fails closed:
--    an unsupported shape is refused, never folded.
--  * fold/drop resolve and validate the counter's identity AFTER taking the administrative
--    advisory lock, so concurrent administrative operations are serialized (plain DDL by a
--    privileged user outside these functions can still change objects; that is outside the
--    supported-DDL contract and the validator refuses such counters on next use).
--  * fold statistics are kept in @extschema@.heapnd_counter_stats.  WHICH OUTCOMES CAN BE
--    COUNTED: outcomes that RETURN (successful folds, "busy", lock-timeout) are written in
--    the caller's transaction and survive commit.  Outcomes that RAISE (partial overflow,
--    true overflow) can never persist to a SQL table: the error necessarily aborts the
--    surrounding (sub)transaction, taking the statistics with it.  The durable channel for
--    raised failures is the server log (the ERROR itself).  This is a limitation of a
--    SQL-only extension (no autonomous transactions), documented here deliberately.
--  * heapnd_counter_status() (cheap catalog reads; row counts are pg_class.reltuples estimates,
--    marked as such) and heapnd_counter_status_exact() (exact count(*) scans; potentially
--    expensive) report backlog, fold health and vacuum debt.  The two-partition schema has no
--    monotonically increasing generation, so "oldest pending generation" is reported as which
--    partition is the retired (older) one rather than as an absolute epoch.
--  * optional backlog warning: the GUC heapnd.counter_backlog_warn_rows (-1 = disabled, the
--    default; >= 0 = warn when a fold leaves more than that many pending delta rows) makes a
--    fold raise WARNING (exact count of the delta parent after folding).
-- ---------------------------------------------------------------------

-- Fold statistics.  Member of the extension (created by this script); deliberately NOT
-- registered with pg_extension_config_dump: statistics are operational state, not user
-- configuration, and a dump/restore starts fresh.
CREATE TABLE @extschema@.heapnd_counter_stats (
    schema_name         name NOT NULL,
    counter_name        name NOT NULL,
    folds_total         bigint NOT NULL DEFAULT 0,
    folds_failed_total  bigint NOT NULL DEFAULT 0,
    keys_folded_total   bigint NOT NULL DEFAULT 0,
    lock_timeouts_total bigint NOT NULL DEFAULT 0,
    last_fold_ts        timestamptz,
    last_fold_ms        numeric,
    last_keys_folded    bigint,
    last_failure_ts     timestamptz,
    last_failure_msg    text,
    PRIMARY KEY (schema_name, counter_name)
);

-- Record a fold that returned with a failure outcome ("busy" or lock timeout).  Internal
-- helper for heapnd_counter_fold(); resolves the counter's names from the view OID (full
-- validation is not needed for a statistic).  Runs in the caller's transaction, which is
-- fine here: these outcomes RETURN rather than raise, so a caller that commits keeps them.
CREATE FUNCTION heapnd_counter_stats_fail(counter regclass, kind text, msg text)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    sch name;
    rel name;
BEGIN
    SELECT n.nspname, c.relname INTO sch, rel
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.oid = counter AND c.relkind = 'v';
    IF sch IS NULL THEN
        RETURN;
    END IF;
    INSERT INTO @extschema@.heapnd_counter_stats AS s
        (schema_name, counter_name, folds_failed_total, lock_timeouts_total,
         last_failure_ts, last_failure_msg)
    VALUES (sch, rel, 1,
            CASE WHEN kind = 'lock_timeout' THEN 1 ELSE 0 END,
            clock_timestamp(), msg)
    ON CONFLICT (schema_name, counter_name) DO UPDATE SET
        folds_failed_total  = s.folds_failed_total + 1,
        lock_timeouts_total = s.lock_timeouts_total
                              + CASE WHEN kind = 'lock_timeout' THEN 1 ELSE 0 END,
        last_failure_ts     = EXCLUDED.last_failure_ts,
        last_failure_msg    = EXCLUDED.last_failure_msg;
END $$;

-- Create a counter: <name>_base, <name>_delta (+ _delta_0/_delta_1) and the view <name>.
-- 1.4: the view aggregates with sum(d::numeric) (see the header notes).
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
          FULL JOIN (SELECT k, sum(d::numeric) AS d FROM %1$I.%5$I GROUP BY k) s
            ON b.k = s.k
        $v$, sch, name, name || '_base', value_type, name || '_delta');
    INSERT INTO @extschema@.heapnd_counters VALUES (sch, name, window_seconds);
END $$;

-- Remove a counter and everything heapnd_counter_create made for it.  Waits for a fold in
-- progress (same lock) instead of failing, so a counter is never dropped under a fold.  The
-- identity is resolved and validated under that lock, so administrative operations on the same
-- counter are serialized.  Also removes the counter's fold statistics.
CREATE OR REPLACE FUNCTION heapnd_counter_drop(counter regclass)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('heapnd_counter_fold'), counter::oid::int);
    p := heapnd_counter_parts(counter);
    EXECUTE format('DROP VIEW %I.%I', p.sch, p.rel);
    EXECUTE format('DROP TABLE %s', p.delta);
    EXECUTE format('DROP TABLE %s', p.base);
    DELETE FROM @extschema@.heapnd_counters WHERE schema_name = p.sch AND counter_name = p.rel;
    DELETE FROM @extschema@.heapnd_counter_stats WHERE schema_name = p.sch AND counter_name = p.rel;
END $$;

-- Resolve the counter's object names from the counter view, and check that the objects it was
-- created with are still what we expect.  1.4 adds checks on the value and increment types, NOT
-- NULL constraints, the base key's unique constraint, the partition key type, collations, the
-- view's own columns, and rejects triggers and row-level security: they would change what the
-- fold reads and writes.  Triggers are checked in pg_trigger (exact), not via
-- pg_class.relhastriggers, which is a hint that stays true after DROP TRIGGER; row-level
-- security is checked via relrowsecurity/relforcerowsecurity, which ALTER TABLE keeps exact.
-- This validates STRUCTURE; it does not make a counter owned by someone else safe to operate
-- on: the functions run with the CALLER's privileges, so folding a counter you do not trust
-- runs its owner's code as you (that is outside the supported-DDL contract).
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
    kattnum smallint;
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
     WHERE attrelid = delta_oid AND attname = 'g' AND NOT attisdropped
       AND atttypid = 'smallint'::regtype AND attnotnull;
    SELECT attnum INTO kattnum FROM pg_attribute
     WHERE attrelid = base_oid AND attname = 'k' AND NOT attisdropped AND attnotnull;
    IF (SELECT relkind FROM pg_class WHERE oid = base_oid) <> 'r'
       OR (SELECT relkind FROM pg_class WHERE oid = delta_oid) <> 'p'
       -- exactly the two partitions heapnd_counter_create made, in the counter's schema, with their
       -- bounds (compare pg_get_expr's rendering; a different future rendering fails closed)
       OR (SELECT count(*) FROM pg_inherits WHERE inhparent = delta_oid) <> 2
       OR (SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = delta_oid AND c.relnamespace = nsp_oid
              AND ((c.relname = rel || '_delta_0' AND replace(pg_get_expr(c.relpartbound, c.oid), '''', '') = 'FOR VALUES IN (0)')
                OR (c.relname = rel || '_delta_1' AND replace(pg_get_expr(c.relpartbound, c.oid), '''', '') = 'FOR VALUES IN (1)'))) <> 2
       OR gattnum IS NULL
       OR (SELECT count(*) FROM pg_partitioned_table pt
            WHERE pt.partrelid = delta_oid AND pt.partstrat = 'l' AND pt.partnatts = 1
              AND pt.partattrs[0] = gattnum) <> 1
       -- required columns exist, live and NOT NULL
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = base_oid AND attname IN ('k', 'v') AND NOT attisdropped AND attnotnull) <> 2
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = delta_oid AND attname IN ('k', 'd') AND NOT attisdropped AND attnotnull) <> 2
       -- base.v is exactly bigint (the arithmetic contract); delta.d is an allowed integer type
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = base_oid AND attname = 'v' AND NOT attisdropped
              AND atttypid = 'bigint'::regtype) <> 1
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = delta_oid AND attname = 'd' AND NOT attisdropped
              AND atttypid IN ('smallint'::regtype, 'integer'::regtype, 'bigint'::regtype)) <> 1
       -- one key type and one key collation across base, delta and the view
       OR (SELECT count(DISTINCT atttypid) FROM pg_attribute
            WHERE attname = 'k' AND NOT attisdropped
              AND attrelid IN (base_oid, delta_oid, counter)) <> 1
       OR (SELECT count(DISTINCT attcollation) FROM pg_attribute
            WHERE attname = 'k' AND NOT attisdropped
              AND attrelid IN (base_oid, delta_oid)) <> 1
       -- base.k keeps a live unique constraint: the fold's ON CONFLICT (k) relies on it
       OR kattnum IS NULL
       OR (SELECT count(*) FROM pg_index
            WHERE indrelid = base_oid AND indisunique AND indisvalid AND indisready
              AND indnkeyatts = 1 AND indkey[0] = kattnum) <> 1
       -- the view itself exposes exactly (k, v) with v bigint
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = counter AND attname = 'v' AND NOT attisdropped
              AND atttypid = 'bigint'::regtype) <> 1
       OR (SELECT count(*) FROM pg_attribute
            WHERE attrelid = counter AND attname = 'k' AND NOT attisdropped) <> 1
       -- the view is built on these two tables
       OR NOT EXISTS (SELECT 1 FROM pg_rewrite rw JOIN pg_depend d
                        ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
                       WHERE rw.ev_class = counter AND d.refclassid = 'pg_class'::regclass
                         AND d.refobjid = base_oid)
       OR NOT EXISTS (SELECT 1 FROM pg_rewrite rw JOIN pg_depend d
                        ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
                       WHERE rw.ev_class = counter AND d.refclassid = 'pg_class'::regclass
                         AND d.refobjid = delta_oid)
       -- no row-level security enabled or forced on the base, delta or partitions (the flags
       -- are exact: ALTER TABLE updates them)
       OR (SELECT count(*) FROM pg_class
            WHERE oid IN (base_oid, delta_oid) AND (relrowsecurity OR relforcerowsecurity)) <> 0
       OR (SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = delta_oid AND (c.relrowsecurity OR c.relforcerowsecurity)) <> 0
       -- no live triggers on the base, delta parent or partitions (pg_trigger is exact:
       -- pg_class.relhastriggers is a hint that stays true after DROP TRIGGER)
       OR (SELECT count(*) FROM pg_trigger WHERE tgrelid IN (base_oid, delta_oid)) <> 0
       OR (SELECT count(*) FROM pg_trigger WHERE tgrelid IN
            (SELECT i.inhrelid FROM pg_inherits i WHERE i.inhparent = delta_oid)) <> 0 THEN
        RAISE EXCEPTION '% is registered as a heapnd counter but its base/delta tables are missing or not what heapnd_counter_create made', counter;
    END IF;
    SELECT format_type(a.atttypid, a.atttypmod) INTO STRICT value_type
      FROM pg_attribute a
     WHERE a.attrelid = base_oid AND a.attname = 'v';
EXCEPTION WHEN no_data_found THEN
    RAISE EXCEPTION '% is not a heapnd counter', counter;
END $$;

-- Record one increment (append-only).
CREATE OR REPLACE FUNCTION heapnd_counter_add(counter regclass, key anyelement, delta bigint DEFAULT 1)
RETURNS void
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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
CREATE OR REPLACE FUNCTION heapnd_counter_add_many(counter regclass, keys anyarray, deltas bigint[] DEFAULT NULL)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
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

-- Current value of one key.  Cost is O(pending deltas): keep folding.  1.4: exact
-- aggregation (numeric) so a large backlog of smallint/integer increments cannot overflow
-- the aggregate; only the final value has to fit bigint.
CREATE OR REPLACE FUNCTION heapnd_counter_get(counter regclass, key anyelement)
RETURNS bigint
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
    r bigint;
BEGIN
    IF key IS NULL THEN
        RAISE EXCEPTION 'key must not be NULL';
    END IF;
    EXECUTE format($q$
        SELECT (COALESCE((SELECT v FROM %1$s WHERE k = $1), 0)::numeric
             + COALESCE((SELECT sum(d::numeric) FROM %2$s WHERE k = $1), 0))::bigint$q$,
        p.base, p.delta) INTO r USING key;
    RETURN r;
END $$;

-- Fold pending deltas into the base table; returns the number of keys updated, or -1 if it
-- did nothing: another fold of this counter is running, or a lock could not be had within
-- lock_wait (which applies to EACH lock request: the fold takes one lock per partition it
-- folds).  Either way nothing is changed; just call again later.  Errors if lock_wait is not
-- a positive interval of at most about 24 days; values below 1 ms are rounded up to 1 ms.
--
-- By default only the RETIRED partition (not the one writers use right now) is folded, so
-- writers never wait for the fold; rows written during the current window are folded on a
-- later call.  force => true folds both, which makes writers of the active partition wait
-- for the fold.
--
-- DURATION CONTRACT.  lock_wait bounds each lock ACQUISITION, not the whole operation.  The
-- fold then aggregates, upserts and deletes; its total duration is unbounded (a huge backlog
-- may spill to disk) and its table locks are held until the CALLER commits, so writers may
-- be blocked after the function returns if the caller keeps its transaction open.  Call it
-- in a short transaction of its own.
--
-- OVERFLOWS.  The deltas of all folded partitions are added per key exactly (numeric) and
-- only the final value has to fit bigint.  A final value that does not fit is a true
-- overflow: the fold fails naming a key and nothing is folded.  A PARTIAL overflow is
-- different: with force => false the folded partitions alone would push a key past bigint,
-- but the full pending total (both partitions) fits; the fold fails with a distinct message
-- advising force => true (it is not a sign that the counter outgrew its type).  Raised
-- failures are observable in the server log; they cannot be counted in heapnd_counter_stats
-- because the error necessarily aborts the surrounding (sub)transaction (see the header
-- notes).
--
-- The folded rows are removed with DELETE, which is MVCC-safe: a REPEATABLE READ or
-- SERIALIZABLE transaction whose snapshot predates the fold still sees both the old base row
-- and the not-yet-deleted deltas.  (TRUNCATE is not: such a reader could see the partition
-- empty and read a total that is too small.  bench/unsafe_fold.sql has a TRUNCATE fold for
-- benchmarks only.)
--
-- Runs in the caller's transaction, so it can be called from anywhere (pg_cron, a loop,
-- psql) and a failure leaves nothing half done.  It needs READ COMMITTED: under a snapshot
-- taken before the lock was granted it would miss rows.  The counter's identity is resolved
-- and validated AFTER the fold's advisory lock is taken, so concurrent administrative
-- operations are serialized.
--
-- Outcome statistics for outcomes that RETURN (successful folds, busy, lock timeout) are
-- recorded in heapnd_counter_stats and shown by heapnd_counter_status().  With
-- heapnd.counter_backlog_warn_rows >= 0 a fold that leaves more than that many pending rows
-- raises WARNING (the GUC defaults to -1, disabled).
CREATE OR REPLACE FUNCTION heapnd_counter_fold(counter regclass,
                                              lock_wait interval DEFAULT '2 seconds',
                                              force boolean DEFAULT false)
RETURNS bigint
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record;
    cur smallint;
    parts smallint[];
    part smallint;
    src text;
    allsrc text;
    n bigint := 0;
    k bigint;
    big record;
    badkey text;
    partialkey text;
    ms numeric;
    t0 timestamptz := clock_timestamp();
    warn_rows bigint;
    pending bigint;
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
        PERFORM heapnd_counter_stats_fail(counter, 'busy', 'another fold of this counter is running');
        RAISE NOTICE 'heapnd_counter_fold(%): another fold of this counter is running; nothing changed', counter;
        RETURN -1;
    END IF;

    -- identity resolved and validated under the fold lock (serialized administration)
    p := heapnd_counter_parts(counter);
    -- the window is the clock's, not the caller's transaction start (a long-running caller would
    -- otherwise lock the partition writers are using right now)
    cur := (floor(date_part('epoch', clock_timestamp()) / p.window_seconds)::bigint % 2)::smallint;
    parts := CASE WHEN force THEN ARRAY[1 - cur, cur]::smallint[] ELSE ARRAY[1 - cur]::smallint[] END;
    SELECT string_agg(format('SELECT k, d FROM %I.%I', p.sch, p.rel || '_delta_' || x), ' UNION ALL ')
      INTO src FROM unnest(parts) AS x;
    SELECT string_agg(format('SELECT k, d FROM %I.%I', p.sch, p.rel || '_delta_' || x), ' UNION ALL ')
      INTO allsrc FROM unnest(ARRAY[0, 1]::smallint[]) AS x;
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
              FROM (SELECT k, sum(d::numeric) AS t FROM (%2$s) u GROUP BY k) s
             WHERE t BETWEEN -9223372036854775808 AND 9223372036854775807
             ORDER BY k
            ON CONFLICT (k) DO UPDATE SET v = b.v + EXCLUDED.v$q$, p.base, src);
        GET DIAGNOSTICS k = ROW_COUNT;
        n := n + k;

        -- Keys whose pending total alone exceeds bigint (the base may bring the final value back
        -- into range): exact arithmetic.  A final value that does not fit raises
        -- numeric_value_out_of_range in the cast below; the outer exception handler rolls the
        -- whole fold back and reports it.
        FOR big IN EXECUTE format($q$
            SELECT k, sum(d::numeric) AS t FROM (%s) u GROUP BY k
            HAVING sum(d::numeric) NOT BETWEEN -9223372036854775808 AND 9223372036854775807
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
            PERFORM heapnd_counter_stats_fail(counter, 'lock_timeout', 'gave up waiting for a lock');
            RAISE NOTICE 'heapnd_counter_fold(%): gave up waiting for a lock; nothing changed', counter;
            RETURN -1;
        WHEN numeric_value_out_of_range THEN
            -- the fold's changes are rolled back.  Distinguish a partial overflow (only possible
            -- with force => false: the folded partitions alone overflow, but the full pending
            -- total fits) from a true overflow, and name a key (LEFT JOIN: a key that exists
            -- only in the delta tables must be found too).  No statistics are written here:
            -- the raised error necessarily aborts the surrounding (sub)transaction.
            IF NOT force THEN
                EXECUTE format($q$
                    WITH fullset AS (SELECT k, sum(d::numeric) AS t FROM (%1$s) u GROUP BY k),
                         partset AS (SELECT k, sum(d::numeric) AS t FROM (%2$s) u GROUP BY k)
                    SELECT f.k::text FROM fullset f
                      JOIN partset pp ON pp.k = f.k
                      LEFT JOIN %3$s b ON b.k = f.k
                     WHERE (COALESCE(b.v, 0)::numeric + f.t)
                            BETWEEN -9223372036854775808 AND 9223372036854775807
                       AND (COALESCE(b.v, 0)::numeric + pp.t)
                            NOT BETWEEN -9223372036854775808 AND 9223372036854775807
                     ORDER BY f.k LIMIT 1$q$, allsrc, src, p.base) INTO partialkey;
            END IF;
            IF partialkey IS NOT NULL THEN
                RAISE EXCEPTION 'counter %: folding only the retired partition would push key % past bigint, but the full pending total fits; retry with force => true; nothing was folded', counter, partialkey
                    USING ERRCODE = 'numeric_value_out_of_range';
            END IF;
            EXECUTE format($q$
                SELECT s.k::text FROM (SELECT k, sum(d::numeric) AS t FROM (%1$s) u GROUP BY k) s
                  LEFT JOIN %2$s b ON b.k = s.k
                 WHERE COALESCE(b.v, 0)::numeric + s.t
                    NOT BETWEEN -9223372036854775808 AND 9223372036854775807
                 ORDER BY s.k LIMIT 1$q$, src, p.base) INTO badkey;
            RAISE EXCEPTION 'counter %: the value for key % would exceed bigint; nothing was folded',
                counter, COALESCE(badkey, '(unknown)')
                USING ERRCODE = 'numeric_value_out_of_range';
    END;

    -- success statistics (in the caller's transaction; the outcome RETURNs, so a caller that
    -- commits keeps them)
    INSERT INTO @extschema@.heapnd_counter_stats AS s
        (schema_name, counter_name, folds_total, keys_folded_total,
         last_fold_ts, last_fold_ms, last_keys_folded)
    VALUES (p.sch, p.rel, 1, n, clock_timestamp(),
            extract(epoch FROM clock_timestamp() - t0) * 1000, n)
    ON CONFLICT (schema_name, counter_name) DO UPDATE SET
        folds_total       = s.folds_total + 1,
        keys_folded_total = s.keys_folded_total + EXCLUDED.keys_folded_total,
        last_fold_ts      = EXCLUDED.last_fold_ts,
        last_fold_ms      = EXCLUDED.last_fold_ms,
        last_keys_folded  = EXCLUDED.last_keys_folded;

    -- optional backlog warning: exact count of the delta parent after folding.
    -- heapnd.counter_backlog_warn_rows is -1 to disable, or >= 0 to warn when more
    -- pending rows than that remain (see the 1.4 header notes).  NULLIF guards the
    -- placeholder case: a backend that has not loaded the heapnd library may report
    -- an empty string for the unset custom option.
    warn_rows := NULLIF(current_setting('heapnd.counter_backlog_warn_rows', true), '')::bigint;
    IF warn_rows >= 0 THEN
        EXECUTE format('SELECT count(*) FROM %s', p.delta) INTO pending;
        IF pending > warn_rows THEN
            RAISE WARNING 'counter %: % pending delta rows remain after the fold (warning threshold %); check that folds keep up with ingestion', counter, pending, warn_rows;
        END IF;
    END IF;
    RETURN n;
END $$;

-- Cheap status of one counter.  base_rows and pending_rows are pg_class.reltuples ESTIMATES
-- (freshly inserted rows are not reflected until ANALYZE); *_bytes are exact; dead_tuples is
-- the autovacuum estimator's count for the delta partitions.  Fold statistics come from
-- heapnd_counter_stats (0 before the first recorded outcome); raised failures are not counted
-- there (see the fold's documentation and the header notes).
CREATE FUNCTION heapnd_counter_status(counter regclass,
    OUT schema_name name, OUT counter_name name, OUT window_seconds int,
    OUT current_partition smallint,
    OUT base_rows bigint, OUT base_bytes bigint,
    OUT pending_rows bigint, OUT pending_bytes bigint, OUT dead_tuples bigint,
    OUT folds_total bigint, OUT folds_failed_total bigint, OUT keys_folded_total bigint,
    OUT lock_timeouts_total bigint,
    OUT last_fold_ts timestamptz, OUT last_fold_ms numeric, OUT last_keys_folded bigint,
    OUT last_failure_ts timestamptz, OUT last_failure_msg text)
LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
    base_oid oid := to_regclass(p.base);
    d0 oid := to_regclass(format('%I.%I', p.sch, p.rel || '_delta_0'));
    d1 oid := to_regclass(format('%I.%I', p.sch, p.rel || '_delta_1'));
BEGIN
    schema_name := p.sch;
    counter_name := p.rel;
    window_seconds := p.window_seconds;
    current_partition := (floor(date_part('epoch', clock_timestamp()) / p.window_seconds)::bigint % 2)::smallint;
    SELECT reltuples::bigint, pg_total_relation_size(base_oid)
      INTO base_rows, base_bytes FROM pg_class WHERE oid = base_oid;
    SELECT COALESCE(sum(GREATEST(c.reltuples, 0)), 0)::bigint,
           COALESCE(sum(s.n_dead_tup), 0)
      INTO pending_rows, dead_tuples
      FROM pg_class c LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
     WHERE c.oid IN (d0, d1);
    pending_bytes := pg_total_relation_size(to_regclass(p.delta));
    SELECT COALESCE(s.folds_total, 0), COALESCE(s.folds_failed_total, 0),
           COALESCE(s.keys_folded_total, 0), COALESCE(s.lock_timeouts_total, 0),
           s.last_fold_ts, s.last_fold_ms, s.last_keys_folded,
           s.last_failure_ts, s.last_failure_msg
      INTO folds_total, folds_failed_total, keys_folded_total, lock_timeouts_total,
           last_fold_ts, last_fold_ms, last_keys_folded, last_failure_ts, last_failure_msg
      FROM (SELECT 1) dummy
      LEFT JOIN @extschema@.heapnd_counter_stats s
        ON s.schema_name = p.sch AND s.counter_name = p.rel;
END $$;

-- Exact status of one counter: count(*) scans of the base table and both delta partitions.
-- Potentially expensive on a large backlog; use heapnd_counter_status() for monitoring and
-- this for investigations.  The two-partition schema has no absolute generation, so the age
-- of pending work is reported as which partition is retired (holds the older rows).
CREATE FUNCTION heapnd_counter_status_exact(counter regclass,
    OUT schema_name name, OUT counter_name name,
    OUT base_rows bigint, OUT pending_rows bigint,
    OUT pending_rows_partition0 bigint, OUT pending_rows_partition1 bigint,
    OUT pending_bytes bigint, OUT retired_partition smallint)
LANGUAGE plpgsql
    SET search_path = pg_catalog, @extschema@, pg_temp
AS $$
DECLARE
    p record := heapnd_counter_parts(counter);
    cur smallint := (floor(date_part('epoch', clock_timestamp()) / p.window_seconds)::bigint % 2)::smallint;
BEGIN
    schema_name := p.sch;
    counter_name := p.rel;
    retired_partition := 1 - cur;
    EXECUTE format('SELECT count(*) FROM %s', p.base) INTO base_rows;
    EXECUTE format('SELECT count(*) FROM %I.%I', p.sch, p.rel || '_delta_0') INTO pending_rows_partition0;
    EXECUTE format('SELECT count(*) FROM %I.%I', p.sch, p.rel || '_delta_1') INTO pending_rows_partition1;
    pending_rows := pending_rows_partition0 + pending_rows_partition1;
    pending_bytes := pg_total_relation_size(to_regclass(p.delta));
END $$;

-- Migrate counters made by an older heapnd_counter_create() (see 1.1 -> 1.2).  Each counter is
-- validated with heapnd_counter_parts() first, so a registry row whose objects were replaced,
-- drifted (including triggers or row-level security added later) or are missing is reported
-- and skipped instead of having its view rewritten.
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
            -- add exactly (numeric) per increment and check only the final value
            EXECUTE format($v$
                CREATE OR REPLACE VIEW %1$I.%2$I AS
                SELECT COALESCE(b.k, s.k) AS k,
                       (COALESCE(b.v, 0)::numeric + COALESCE(s.d, 0))::bigint AS v
                  FROM %1$I.%3$I b
                  FULL JOIN (SELECT k, sum(d::numeric) AS d FROM %1$I.%4$I GROUP BY k) s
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


-- ---------------------------------------------------------------------
-- 1.4 -> 1.5: structural heap verification for the qualification suite
-- (plan-04 F15).  heapnd_verify_heap(regclass) reports one row per
-- violation found; a single 'ok' row when clean.  Checks per page: page
-- header bounds, line-pointer offset/length/state, tuple-header
-- consistency (HeapND stamp bits 0x1800 tolerated), HOT-chain links
-- in-page and acyclic, physical references within block/item bounds.
-- It is a qualification tool, not a production hot path.
-- ---------------------------------------------------------------------

CREATE FUNCTION heapnd_verify_heap(relation regclass)
RETURNS TABLE (component text, object text, status text, detail text)
AS 'MODULE_PATHNAME', 'heapnd_verify_heap'
LANGUAGE C STRICT;
