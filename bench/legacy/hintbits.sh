#!/bin/sh
# How much write volume does an append-only table incur AFTER the initial insert?
#   P1 load            INSERT ... SELECT 600k rows            (the unavoidable write)
#   P2 first read      SELECT count(*): sets hint bits        (dirties every page again)
#   P3 VACUUM          sets all-visible                       (dirties every page again)
#   P4 VACUUM FREEZE   freezes tuples                         (dirties every page again)
# Variant "frozen load": COPY ... (FREEZE) into a table created in the same transaction:
# rows are written already frozen and all-visible, so P2..P4 have nothing to do.
# Each phase is followed by CHECKPOINT; writes come from pg_stat_io, WAL from the LSN.
# Needs autovacuum=off. Usage: PGHOST=.. PGPORT=.. bench/legacy/hintbits.sh [am]
[ "${HEAPND_BENCH_UNSAFE:-0}" = 1 ] || { echo "this benchmark drops fixed-name tables and may reset GLOBAL I/O statistics (pg_stat_reset_shared); run it only against a disposable cluster and set HEAPND_BENCH_UNSAFE=1 to confirm"; exit 2; }
AM=${1:-heapnd}; DB=postgres; N=600000
q() { psql -X -q -At -d "$DB" "$@"; }
q -c "CREATE EXTENSION IF NOT EXISTS heapnd" >/dev/null 2>&1
echo "data_checksums=$(q -c 'show data_checksums') wal_log_hints=$(q -c 'show wal_log_hints') shared_buffers=$(q -c 'show shared_buffers') am=$AM"
phase() { # label sql
  q -c "CHECKPOINT" -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
  S=$(q -c "select pg_current_wal_insert_lsn()")
  q -c "$2" >/dev/null
  q -c "CHECKPOINT" -c "SELECT pg_stat_force_next_flush()" >/dev/null
  E=$(q -c "select pg_current_wal_insert_lsn()")
  printf '  %-34s data pages written=%4s MB   WAL=%4s MB\n' "$1" \
    "$(q -c "SELECT round(COALESCE(sum(write_bytes),0)/1048576.0) FROM pg_stat_io WHERE object='relation'")" \
    "$(q -c "select round(pg_wal_lsn_diff('$E','$S')/1048576.0)")"
}
q -c "DROP TABLE IF EXISTS hb" -c "CREATE TABLE hb (id bigint, payload text) USING $AM" >/dev/null
echo "regular load, then read, then vacuum:"
phase "P1 load $N rows" "INSERT INTO hb SELECT g, repeat('x',100) FROM generate_series(1,$N) g"
phase "P2 first read (hint bits)" "SELECT count(*) FROM hb"
phase "P3 VACUUM (all-visible)" "VACUUM hb"
phase "P4 VACUUM FREEZE" "VACUUM (FREEZE) hb"
echo "table size: $(q -c "select round(pg_relation_size('hb')/1048576.0)") MB"
echo "frozen load (COPY FREEZE in the creating transaction):"
q -c "DROP TABLE IF EXISTS hf" >/dev/null
q -c "CHECKPOINT" -c "CHECKPOINT" -c "SELECT pg_stat_reset_shared('io')" >/dev/null
S=$(q -c "select pg_current_wal_insert_lsn()")
{ echo "BEGIN; CREATE TABLE hf (id bigint, payload text) USING $AM; COPY hf FROM STDIN (FREEZE);"; q -c "COPY (SELECT g, repeat('x',100) FROM generate_series(1,$N) g) TO STDOUT"; echo '\.'; echo "COMMIT;"; } | psql -X -q -d "$DB" >/dev/null 2>&1
q -c "CHECKPOINT" -c "SELECT pg_stat_force_next_flush()" >/dev/null; E=$(q -c "select pg_current_wal_insert_lsn()")
printf '  %-34s data pages written=%4s MB   WAL=%4s MB\n' "P1 load $N rows (frozen)" "$(q -c "SELECT round(COALESCE(sum(write_bytes),0)/1048576.0) FROM pg_stat_io WHERE object='relation'")" "$(q -c "select round(pg_wal_lsn_diff('$E','$S')/1048576.0)")"
phase "P2 first read" "SELECT count(*) FROM hf"
phase "P3 VACUUM" "VACUUM hf"
phase "P4 VACUUM FREEZE" "VACUUM (FREEZE) hf"
