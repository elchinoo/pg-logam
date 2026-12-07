# fdp-02 — FDP-2 results: file-level write-lifetime hints (write_placement)

Date: 2026-12-01. Research build: PG 19.0 + heapnd-{allocator, stamp,
classify, coord, bulk, fdp}.patch (stacked; byte-exact reconstruction of
/proj/pgsql/pg19-heapnd-src verified). Install: /proj/pgsql/install/19.0-heapnd.

## What was implemented (proposal section 4)

- `src/include/storage/write_placement.h` +
  `src/backend/storage/file/write_placement.c`:
  - `PgWriteCategory`: WAL / TEMP / MAIN (relation main fork) / META
    (FSM/VM forks) / OTHER.  Heap vs index vs toast is NOT distinguishable
    at the md layer (SMgrLocator carries no relkind); that distinction is
    FDP-4's higher-level plumbing.
  - `PgWriteLifetime`: default / short / medium / long / extreme, mapping
    to RWH_WRITE_LIFE_* on Linux.
  - `pg_apply_write_lifetime(fd, cat, what)`: looks up the category's
    configured lifetime, applies it with fcntl(F_SET_RW_HINT, &hint).
    STRICTLY advisory: failures degrade to ordinary PostgreSQL I/O and are
    logged once per category per process (trace); the I/O is never
    suppressed or altered.
  - `FileGetOSFd(File)` added to fd.c: public accessor from a VFD handle
    to the OS descriptor (needed because md.c's smgr layer uses VFDs).
- Call sites:
  - `fd.c`: OpenTemporaryFileInTablespace -> TEMP hint at temp-file creation.
  - `md.c`: mdopenfork + mdcreate -> MAIN hint on the main fork, META hint
    on FSM/VM forks (per fork category).
  - `xlog.c`: XLogFileInitInternal (both the reuse-existing and the
    create-and-fill paths) + XLogFileOpen -> WAL hint.  The hint is on the
    inode, so it survives the xlogtemp rename.
- GUCs (server-wide policy, PGC_SIGHUP except trace USERSET):
  heapnd.fdp_enabled (default off), heapnd.fdp_wal_lifetime (short),
  heapnd.fdp_temp_lifetime (short), heapnd.fdp_main_lifetime (long),
  heapnd.fdp_meta_lifetime (default), heapnd.fdp_trace (off).

## ABI verification (the empirical part that matters)

- F_SET_RW_HINT takes a userspace POINTER to the u64 hint value, NOT the
  value itself.  Verified empirically on kernel 7.0.0-44: a by-value call
  fails with EFAULT ("Bad address"), matching the kernel's copy_from_user
  path; the pointer form succeeds on ext4 (/tmp) and btrfs (/proj).
  linux/fcntl.h conflicts with glibc's fcntl.h, so the constants are
  defined locally in write_placement.c (stable kernel uapi).
- A successful fcntl() is NOT evidence of FDP placement - it only proves
  the hint was accepted onto the inode.  This machine has no FDP-capable
  device (fdp-00), so end-to-end placement propagation remains an open
  qualification gate for FDP-3 on real hardware.

## Test results

### test/core/fdp-test.sh — 5/5 PASS

- T1 default off: zero hint activity, DB works.
- T2 enabled: main=long (89), wal=short (5), temp=short (2), zero failure
  lines on ext4.
- T3 policy change: fdp_main_lifetime='medium' flips main hints to medium.
- T4 kill switch: ALTER SYSTEM disable is effective for query backends
  (a relation created after the disable receives zero hints).  Documented
  convergence behavior: long-lived auxiliary processes (checkpointer,
  bgwriter) do not reprocess GUCs on SIGHUP, so they may keep applying the
  same deterministic hint until restart - harmless (identical value), and
  recorded here for the qualification phase.  Two harness lessons
  recorded: -c options override postgresql.auto.conf, and ALTER SYSTEM
  cannot batch inside one implicit transaction.
- T5 durability unchanged: clean restart, data consistent.

### Regression — all green

test/core/stamp-test.sh 37/37; test/core/coord-test.sh 12/12;
test/core/bulk-test.sh 6/6; PG19 make check 243/243 (default) and 243/243
(observation mode).

## Observed instrumentation gap (fed back into FDP-1)

pg_stat_io does NOT track executor tape temp files (tuplesort spills):
FileWrite/FileRead in fd.c do not feed pg_stat_io; only
pg_stat_database.temp_bytes counts them (via pgstat_report_tempfile).
pg_stat_io object='temp relation' covers TEMP TABLES through the buffer
manager.  FDP-1's wa.sql snapshot chain was extended accordingly
(wa.snap.temp_bytes + wa.globals OUT).

## FDP-3 entry point

On an FDP-capable device + nvme CLI (user is procuring): the FDP-0
qualification protocol from tmp/plan-04-fdp.md - hint -> stream ->
placement identifier -> device statistics (HBMW/MBMW) chain, then the
P1/P2/P3/P4 policy matrix from the FDP-1 characterization data.
