\echo Use "CREATE EXTENSION heapnd" to load this file. \quit

CREATE FUNCTION heapnd_tableam_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME'
LANGUAGE C STRICT;

CREATE ACCESS METHOD heapnd TYPE TABLE HANDLER heapnd_tableam_handler;

COMMENT ON ACCESS METHOD heapnd IS
  'Append/log-friendly table AM: heap page format and WAL; inserts follow per-backend sequential page ranges (new pages, or runs of emptied pages)';
