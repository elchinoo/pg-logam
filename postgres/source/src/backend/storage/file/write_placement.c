/*-------------------------------------------------------------------------
 *
 * write_placement.c
 *	  Storage write-lifetime hints (HeapND-FDP research prototype).
 *
 * See write_placement.h for the design contract.  Implementation notes:
 *
 * - F_SET_RW_HINT takes a userspace POINTER to the u64 hint value, not
 *   the value itself (verified empirically on kernel 7.0.0-44: a by-value
 *   call fails with EFAULT, matching the kernel's copy_from_user path).
 * - A successful fcntl() is not evidence of FDP placement (kernel/device
 *   qualification lives in tmp/fdp-00.md); it only proves the hint was
 *   accepted.  Placement propagation is a separate qualification gate.
 * - Failure is never propagated: hinting is advisory.  The first failure
 *   per category per process is logged (trace), subsequent ones silent.
 *
 * src/backend/storage/file/write_placement.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "storage/write_placement.h"

#include <fcntl.h>

/*
 * Linux write-lifetime hint ABI (uapi linux/fcntl.h).  glibc's fcntl.h may
 * lag the kernel, and linux/fcntl.h conflicts with it (struct
 * redefinitions), so define the constants locally when absent.  The values
 * are part of the stable kernel uapi.
 */
#ifdef __linux__
#ifndef F_SET_RW_HINT
#ifndef F_LINUX_SPECIFIC_BASE
#define F_LINUX_SPECIFIC_BASE	1024
#endif
#define F_SET_RW_HINT		(F_LINUX_SPECIFIC_BASE + 12)
#define RWH_WRITE_LIFE_NOT_SET	0
#define RWH_WRITE_LIFE_NONE	1
#define RWH_WRITE_LIFE_SHORT	2
#define RWH_WRITE_LIFE_MEDIUM	3
#define RWH_WRITE_LIFE_LONG		4
#define RWH_WRITE_LIFE_EXTREME	5
#endif							/* !F_SET_RW_HINT */
#endif							/* __linux__ */

bool		heapnd_fdp_enabled = false;
int			heapnd_fdp_wal_lifetime = PG_WRITE_LIFE_SHORT;
int			heapnd_fdp_temp_lifetime = PG_WRITE_LIFE_SHORT;
int			heapnd_fdp_main_lifetime = PG_WRITE_LIFE_LONG;
int			heapnd_fdp_meta_lifetime = PG_WRITE_LIFE_DEFAULT;
bool		heapnd_fdp_trace = false;

const struct config_enum_entry heapnd_fdp_lifetime_options[] = {
	{"default", PG_WRITE_LIFE_DEFAULT, false},
	{"short", PG_WRITE_LIFE_SHORT, false},
	{"medium", PG_WRITE_LIFE_MEDIUM, false},
	{"long", PG_WRITE_LIFE_LONG, false},
	{"extreme", PG_WRITE_LIFE_EXTREME, false},
	{NULL, 0, false}
};

/* first-failure flags per category (process-local; trace only) */
static bool heapnd_fdp_failed[PG_WRITECAT_OTHER + 1];

static const char *
heapnd_fdp_category_name(PgWriteCategory cat)
{
	switch (cat)
	{
		case PG_WRITECAT_WAL:
			return "wal";
		case PG_WRITECAT_TEMP:
			return "temp";
		case PG_WRITECAT_MAIN:
			return "main";
		case PG_WRITECAT_META:
			return "meta";
		default:
			return "other";
	}
}

static const char *
heapnd_fdp_lifetime_name(int life)
{
	switch (life)
	{
		case PG_WRITE_LIFE_SHORT:
			return "short";
		case PG_WRITE_LIFE_MEDIUM:
			return "medium";
		case PG_WRITE_LIFE_LONG:
			return "long";
		case PG_WRITE_LIFE_EXTREME:
			return "extreme";
		default:
			return "default";
	}
}

static int
heapnd_fdp_category_lifetime(PgWriteCategory cat)
{
	switch (cat)
	{
		case PG_WRITECAT_WAL:
			return heapnd_fdp_wal_lifetime;
		case PG_WRITECAT_TEMP:
			return heapnd_fdp_temp_lifetime;
		case PG_WRITECAT_MAIN:
			return heapnd_fdp_main_lifetime;
		case PG_WRITECAT_META:
			return heapnd_fdp_meta_lifetime;
		default:
			return PG_WRITE_LIFE_DEFAULT;
	}
}

void
pg_apply_write_lifetime(int fd, PgWriteCategory cat, const char *what)
{
	int			life;
#ifdef F_SET_RW_HINT
	uint64		hint;
#endif

	if (!heapnd_fdp_enabled)
		return;
	life = heapnd_fdp_category_lifetime(cat);
	if (life == PG_WRITE_LIFE_DEFAULT)
		return;

#ifdef F_SET_RW_HINT
	switch (life)
	{
		case PG_WRITE_LIFE_SHORT:
			hint = RWH_WRITE_LIFE_SHORT;
			break;
		case PG_WRITE_LIFE_MEDIUM:
			hint = RWH_WRITE_LIFE_MEDIUM;
			break;
		case PG_WRITE_LIFE_LONG:
			hint = RWH_WRITE_LIFE_LONG;
			break;
		case PG_WRITE_LIFE_EXTREME:
			hint = RWH_WRITE_LIFE_EXTREME;
			break;
		default:
			hint = RWH_WRITE_LIFE_NOT_SET;
			break;
	}

	if (fcntl(fd, F_SET_RW_HINT, &hint) == 0)
	{
		if (heapnd_fdp_trace)
			ereport(LOG,
					(errmsg("heapnd fdp: hint %s applied to %s file (%s)",
							heapnd_fdp_lifetime_name(life),
							heapnd_fdp_category_name(cat), what)));
		return;
	}

	/* advisory: report once per category per process, never fail the I/O */
	if (!heapnd_fdp_failed[cat])
	{
		int			save_errno = errno;

		heapnd_fdp_failed[cat] = true;
		ereport(LOG,
				(errmsg("heapnd fdp: write-lifetime hint not applied to %s file (%s): %m",
						heapnd_fdp_category_name(cat), what)));
		errno = save_errno;
	}
#else							/* !F_SET_RW_HINT */
	if (!heapnd_fdp_failed[cat])
	{
		heapnd_fdp_failed[cat] = true;
		ereport(LOG,
				(errmsg("heapnd fdp: write-lifetime hints unsupported by this build (%s file, %s)",
						heapnd_fdp_category_name(cat), what)));
	}
#endif
}
