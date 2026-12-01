\echo Use "ALTER EXTENSION heapnd UPDATE TO '1.5'" to load this file. \quit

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
