/*-------------------------------------------------------------------------
 *
 * heapnd_coord.h
 *	  Shared-memory batch-reservation coordination (HeapND research
 *	  prototype, plan-04 section 6, Phase 4A).
 *
 * Fixed, bounded pool of per-relation reservation state allocated at
 * postmaster start via the builtin ShmemCallbacks mechanism (no preload
 * required).  Coordination is advisory: reservations only steer which
 * pages a backend targets for a lifetime class; every destination is
 * still validated by the normal heap acceptance test, so placement
 * quality can degrade, never correctness.
 *
 * Identities (plan-04 F06):
 *   - relation generation  = RelFileLocator (a TRUNCATE/rewrite creates a
 *     new relfilenode, so stale entries can never match a live Relation;
 *     worst case is advisory contamination, never unsafe page use)
 *   - batch reservation ID = 64-bit serial, never reused for the
 *     segment's lifetime
 *   - logical range        = the [first, first+npages) block run itself
 *
 * Owner cleanup (plan-04 F05): owners are PGPROC slot numbers
 * (MyProcNumber), never OS PIDs; a slot is only reused after the previous
 * owner's on_shmem_exit cleanup has run.  ERROR and subtransaction
 * abort do NOT release a lane: reservations are backend-local placement
 * state, not transaction-owned changes.  At backend exit, HELD lanes are
 * deactivated to INACTIVE (their published ranges become reusable
 * candidates for their class - the physical-space rediscovery of
 * abandoned batches, plan-04 section 6.5) and CLAIMING lanes are freed
 * (their extended pages stay FSM-visible).  SIGKILL cannot run the
 * callback; a kill -9 leak is bounded by the lane count and stays
 * correct because batch pages are recorded in the FSM at reservation
 * time.
 *
 * Concurrency contract (plan-04 section 6.2): the directory lock is only
 * ever held for short in-memory operations - never while extending the
 * relation or waiting for a heap buffer, and never during candidate use.
 * A lane is exclusive to its owner for the reservation's lifetime, so the
 * owner re-uses its cached reservation without per-insert lock traffic;
 * the publication token exists for non-owner readers (Phase 5) and the
 * test suite.
 *
 * src/include/access/heapnd_coord.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef HEAPND_COORD_H
#define HEAPND_COORD_H

#include "port/atomics.h"
#include "storage/block.h"
#include "storage/lwlock.h"
#include "storage/relfilelocator.h"
#include "storage/shmem.h"

/* bounds (lane count is a GUC up to this hard maximum) */
#define HEAPND_COORD_MAX_LANES	8

/*
 * allocation classes: 0 = cold, 1 = hot, 2..HEAPND_NUM_CLASSES-1 = expiry
 * buckets (TTL prototype, Phase 7.2).  The hot/cold machinery uses only
 * classes 0/1; expiry buckets share the cold fillfactor and otherwise follow
 * identical lane semantics.
 */
#define HEAPND_NUM_CLASSES		6

/* lane states (every transition bumps the lane's publication token) */
#define HEAPND_LANE_FREE		0	/* available for reservation */
#define HEAPND_LANE_CLAIMING	1	/* claimed, relation extension in flight */
#define HEAPND_LANE_HELD		2	/* published batch range (ACTIVE) */
#define HEAPND_LANE_INACTIVE	3	/* reusable candidate range (plan-04 6.5) */

/*
 * L1 region-heat telemetry (Phase 7.4, measurement only).  Per relation,
 * a small array of per-64-block region counters, lazy-decayed by activity-
 * clock epochs.  Spatial analysis only: NOTHING in the allocator, the
 * classifier or lane management reads these counters; they exist to answer
 * "which physical regions actually receive update activity" without the
 * spatial aliasing of classification decisions (region heat is not tuple
 * heat).  Slot allocation is modulo HEAPND_REGIONS_PER_REL; collisions
 * overwrite (acceptable for bounded benchmark tables, documented).
 */
#define HEAPND_REGIONS_PER_REL	128
#define HEAPND_REGION_BLOCKS	64
#define HEAPND_HEAT_EPOCH_XIDS	10000	/* one decay epoch per 10k clock XIDs */
#define HEAPND_HEAT_MAX		255

typedef struct HeapndRegion
{
	BlockNumber region;			/* region base block, InvalidBlockNumber = unused */
	uint32		epoch;			/* last decay epoch (lazy decay) */
	uint16		heat;			/* saturating counter, shifted down per epoch */
	uint8		flags;
	uint8		pad;
} HeapndRegion;

/* bounded attempts for candidate activation before extension (plan-04) */
#define HEAPND_COORD_MAX_ATTEMPTS	8

typedef struct HeapndLane
{
	pg_atomic_uint64 token;		/* publication token (plan-04 F07) */
	uint64		rsvid;			/* reservation serial */
	int			procslot;		/* owner (MyProcNumber), -1 when free */
	BlockNumber first;			/* published range start (when HELD) */
	BlockNumber npages;			/* intended/published range length */
	uint8		state;
	uint8		pad;
} HeapndLane;

typedef struct HeapndRelEntry
{
	RelFileLocator locator;		/* hash key = generation identity */
	uint64		epoch;			/* create/evict epoch (ABA guard) */
	pg_atomic_uint64 truncate_epoch;	/* bumped by smgrtruncate's notify (Phase 8.1) */
	HeapndLane	lanes[HEAPND_NUM_CLASSES][HEAPND_COORD_MAX_LANES];
	HeapndRegion regions[HEAPND_REGIONS_PER_REL];	/* L1 telemetry */
} HeapndRelEntry;

typedef struct HeapndCoordHeader
{
	LWLock		lock;			/* directory lock: short in-memory ops only */
	uint64		rsvid_seq;		/* next reservation serial (under lock) */
	uint64		epoch_seq;		/* next entry epoch (under lock) */
	uint64		budget_used;	/* reserved pages, instance-wide (under lock) */
	uint64		ctr_rel_miss;	/* relation-entry exhaustion events */
	uint64		ctr_lane_miss;	/* no free lane events */
	uint64		ctr_budget_miss;	/* reservation-budget exhaustion events */
	uint64		ctr_evict;		/* inactive-entry evictions */
} HeapndCoordHeader;

extern const ShmemCallbacks HeapndShmemCallbacks;

extern bool heapnd_coord;
extern int	heapnd_coord_lanes;
extern int	heapnd_coord_max_relations;
extern int	heapnd_max_reserved_pages;
extern bool heapnd_coord_trace;
extern bool heapnd_heat;
extern bool heapnd_heat_dump;

/* claim a free lane for (locator, oclass); false -> caller falls back */
extern bool heapnd_coord_claim(RelFileLocator locator, int oclass,
							   BlockNumber npages, uint64 *rsvid);
/* publish the extended range: CLAIMING -> HELD */
extern void heapnd_coord_publish(RelFileLocator locator, int oclass,
								 uint64 rsvid, BlockNumber first);
/* undo a claim (extension failed); refunds the budget charge */
extern void heapnd_coord_unclaim(RelFileLocator locator, int oclass,
								 uint64 rsvid);
/*
 * deactivate a held lane (batch exhausted or owner cache evicted):
 * HELD -> INACTIVE.  The range stays in the directory as a reusable
 * candidate for its class (physical space rediscovery, plan-04 section
 * 6.5), and adjacent INACTIVE ranges of the same class are coalesced
 * (only after release - active reservations are never coalesced, F06).
 */
extern void heapnd_coord_deactivate(RelFileLocator locator, int oclass,
									uint64 rsvid);
/*
 * activate a reusable candidate: INACTIVE -> HELD with a fresh
 * reservation serial, owner = caller, budget charged.  Returns the
 * candidate's published range.  false -> caller proceeds to claim+extend.
 * Bounded by the relation's lane count; the caller retries up to
 * HEAPND_COORD_MAX_ATTEMPTS times.
 */
extern bool heapnd_coord_activate(RelFileLocator locator, int oclass,
								  uint64 *rsvid, BlockNumber *first,
								  BlockNumber *npages);
/*
 * drop a held lane entirely (HELD -> FREE, budget refunded): reject a
 * candidate that failed validation/acceptance, or retire a batch fully
 * exhausted by its owner.  Unlike deactivate, no history is kept.
 */
extern void heapnd_coord_drop(RelFileLocator locator, int oclass,
							  uint64 rsvid);
/* validate that a reservation snapshot is still published (tests/Phase 5) */
extern bool heapnd_coord_validate(RelFileLocator locator, int oclass,
								  uint64 rsvid, uint64 token);

/*
 * L1 telemetry (measurement only, Phase 7.4): record an update event on a
 * block's 64-block region.  Called only from the stamp-mode update path
 * when heapnd.heat=on; never read back by the allocator.
 */
extern void heapnd_heat_touch(RelFileLocator locator, BlockNumber block,
							  uint32 epoch_clock);

/*
 * Truncate-aware batch validation (Phase 8.1): smgrtruncate calls
 * heapnd_coord_truncate_notify() to bump the relation's truncate epoch;
 * the heapnd insert guard reads it and re-stats only when it changed.
 * Both are cheap no-ops when coordination is off or the relation has no
 * entry (then the insert path falls back to the legacy smgr stat).
 */
extern void heapnd_coord_truncate_notify(RelFileLocator locator);
extern uint64 heapnd_coord_truncate_epoch(RelFileLocator locator);
/* dump every tracked region of every relation as structured LOG lines */
extern void heapnd_heat_dump_all(void);
/* heapnd.heat_dump assign hook: dump then reset to off */
extern void heapnd_heat_dump_assign(bool newval, void *extra);

#endif							/* HEAPND_COORD_H */
