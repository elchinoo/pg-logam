/*-------------------------------------------------------------------------
 *
 * logam_compat.h
 *	  All PostgreSQL-version differences that logam has to know about.
 *
 * Verified against 17.5 and 19.0.  PG 18 has not been checked; if it needs
 * a different branch, add it here and nowhere else.
 *
 *-------------------------------------------------------------------------
 */
#ifndef LOGAM_COMPAT_H
#define LOGAM_COMPAT_H

#include "postgres.h"

/* "options" argument of the table AM insert callbacks: int in 17, uint32 in 19.0 */
#if PG_VERSION_NUM >= 190000
typedef uint32 logam_options;
#else
typedef int logam_options;
#endif

#endif							/* LOGAM_COMPAT_H */
