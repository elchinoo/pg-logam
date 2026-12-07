/*-------------------------------------------------------------------------
 *
 * write_placement.h
 *	  Storage write-lifetime hints (HeapND-FDP research prototype).
 *
 * Storage-independent abstraction over Linux F_SET_RW_HINT /
 * RWH_WRITE_LIFE_* (and, when verified, block-layer write streams / NVMe
 * FDP).  PostgreSQL assigns each of its file categories a lifetime class
 * from a server-wide GUC policy; the hint is applied to the inode at file
 * creation/open.  Hinting is strictly advisory: on unsupported platforms
 * it degrades to ordinary PostgreSQL I/O and never suppresses or alters a
 * failed write, and it never changes durability semantics.
 *
 * The inode hint is deterministic per category and identical in every
 * backend, so no two sessions can fight over the same inode's value
 * (plan: "an inode-level policy must remain consistent across backends").
 * Heap/index/toast are NOT distinguishable at the md layer (SMgrLocator
 * carries no relkind); that distinction belongs to FDP-4's higher-level
 * plumbing.
 *
 * src/include/storage/write_placement.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef WRITE_PLACEMENT_H
#define WRITE_PLACEMENT_H

#include "utils/guc.h"
#include "storage/relfilelocator.h"

/* PostgreSQL file categories eligible for a lifetime-hint policy */
typedef enum PgWriteCategory
{
	PG_WRITECAT_WAL = 0,		/* pg_wal segments */
	PG_WRITECAT_TEMP,			/* executor temporary files */
	PG_WRITECAT_MAIN,			/* relation main fork (heap/index/toast) */
	PG_WRITECAT_META,			/* FSM/VM forks */
	PG_WRITECAT_OTHER			/* everything else (never hinted) */
} PgWriteCategory;

/* storage-independent lifetime classes (map to RWH_WRITE_LIFE_* on Linux) */
typedef enum PgWriteLifetime
{
	PG_WRITE_LIFE_DEFAULT = 0,	/* leave the inode untouched */
	PG_WRITE_LIFE_SHORT,
	PG_WRITE_LIFE_MEDIUM,
	PG_WRITE_LIFE_LONG,
	PG_WRITE_LIFE_EXTREME
} PgWriteLifetime;

extern bool heapnd_fdp_enabled;
extern int	heapnd_fdp_wal_lifetime;
extern int	heapnd_fdp_temp_lifetime;
extern int	heapnd_fdp_main_lifetime;
extern int	heapnd_fdp_meta_lifetime;
extern int	heapnd_fdp_index_lifetime;
extern int	heapnd_fdp_toast_lifetime;
extern int	heapnd_fdp_catalog_lifetime;
extern bool heapnd_fdp_trace;
extern const struct config_enum_entry heapnd_fdp_lifetime_options[];

/* apply the category's configured hint to an open descriptor (advisory) */
extern void pg_apply_write_lifetime(int fd, PgWriteCategory cat,
									const char *what);
/* apply an explicit lifetime to an open descriptor (advisory, FDP-4) */
extern void pg_apply_write_lifetime_direct(int fd, int life, const char *what);

/*
 * FDP-4 per-relation overrides (backend-local, bounded): the relcache
 * learns each relation's relkind and registers a policy; md.c's main-fork
 * open/create applies it instead of the fork default.  Policies derive from
 * relkind, which is identical in every backend, so no two sessions can
 * fight over the same inode's value.
 */
extern void pg_set_relation_write_lifetime(RelFileLocator locator, int life);
extern int	pg_get_relation_write_lifetime(RelFileLocator locator);

#endif							/* WRITE_PLACEMENT_H */
