\echo Use "CREATE EXTENSION logam" to load this file. \quit

CREATE FUNCTION logam_tableam_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME'
LANGUAGE C STRICT;

CREATE ACCESS METHOD logam TYPE TABLE HANDLER logam_tableam_handler;

COMMENT ON ACCESS METHOD logam IS
  'Append/log-friendly table AM: heap page format and WAL; inserts follow per-backend sequential page ranges (new pages, or runs of emptied pages)';
