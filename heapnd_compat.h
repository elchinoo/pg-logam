/*-------------------------------------------------------------------------
 *
 * heapnd_compat.h
 *	  All PostgreSQL-version differences that heapnd has to know about.
 *
 * Verified against 17.5 and 19.0.  PG 18 has not been checked; if it needs
 * a different branch, add it here and nowhere else.
 *
 *-------------------------------------------------------------------------
 */
#ifndef HEAPND_COMPAT_H
#define HEAPND_COMPAT_H

#include "postgres.h"

/* "options" argument of the table AM insert callbacks: int in 17, uint32 in 19.0 */
#if PG_VERSION_NUM >= 190000
typedef uint32 heapnd_options;
#else
typedef int heapnd_options;
#endif

#endif							/* HEAPND_COMPAT_H */
