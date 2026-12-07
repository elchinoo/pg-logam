/*-------------------------------------------------------------------------
 *
 * heapnd_coord.c
 *	  Shared-memory batch-reservation coordination (HeapND research
 *	  prototype, plan-04 section 6, Phase 4A).
 *
 * See heapnd_coord.h for the identity, cleanup and concurrency contracts.
 * This module only manages advisory lane state; it never touches buffer
 * content locks, never extends the relation itself, and never runs inside
 * a PostgreSQL critical section.
 *
 * src/backend/access/heap/heapnd_coord.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/heapnd_coord.h"
#include "miscadmin.h"
#include "storage/ipc.h"
#include "storage/procnumber.h"
#include "utils/guc.h"

bool		heapnd_coord = true;
int			heapnd_coord_lanes = 4;
int			heapnd_coord_max_relations = 256;
int			heapnd_max_reserved_pages = 8192;
bool		heapnd_coord_trace = false;
bool		heapnd_heat = false;
bool		heapnd_heat_dump = false;

static HeapndCoordHeader *heapnd_hdr = NULL;
static HTAB *heapnd_rels = NULL;
static bool heapnd_exit_registered = false;

/* forward declarations */
static void heapnd_shmem_request(void *arg);
static void heapnd_shmem_init(void *arg);
static void heapnd_exit_cb(int code, Datum arg);
static HeapndRelEntry *heapnd_entry_lookup(RelFileLocator locator,
										   bool create, bool *evicted);

const ShmemCallbacks HeapndShmemCallbacks = {
	.request_fn = heapnd_shmem_request,
	.init_fn = heapnd_shmem_init,
};

static void
heapnd_trace(const char *event, RelFileLocator locator, int oclass,
			 const char *detail)
{
	if (heapnd_coord_trace)
		ereport(LOG,
				(errmsg("heapnd coord: %s rel %u/%u/%u class %d %s",
						event, locator.spcOid, locator.dbOid,
						locator.relNumber, oclass, detail)));
}

/*
 * Register the fixed-size pool.  Entry sizing is bounded by the GUCs at
 * postmaster start (PGC_POSTMASTER), which is why the pool can be plain
 * fixed memory: an entry never grows for the segment's lifetime.
 */
static void
heapnd_shmem_request(void *arg)
{
	ShmemRequestStruct(.name = "heapnd coord header",
					   .size = CACHELINEALIGN(sizeof(HeapndCoordHeader)),
					   .ptr = (void **) &heapnd_hdr);

	ShmemRequestHash(.name = "heapnd coord rels",
					 .nelems = heapnd_coord_max_relations,
					 .ptr = &heapnd_rels,
					 .hash_info.keysize = sizeof(RelFileLocator),
					 .hash_info.entrysize = sizeof(HeapndRelEntry),
					 .hash_flags = HASH_ELEM | HASH_BLOBS | HASH_FIXED_SIZE);
}

static void
heapnd_shmem_init(void *arg)
{
	LWLockInitialize(&heapnd_hdr->lock,
					 LWLockNewTrancheId("heapnd coord"));
	heapnd_hdr->rsvid_seq = 1;
	heapnd_hdr->epoch_seq = 1;
	heapnd_hdr->budget_used = 0;
	heapnd_hdr->ctr_rel_miss = 0;
	heapnd_hdr->ctr_lane_miss = 0;
	heapnd_hdr->ctr_budget_miss = 0;
	heapnd_hdr->ctr_evict = 0;
}

/*
 * hash-search wrapper: optionally create the entry, evicting one inactive
 * entry (all lanes FREE) when the fixed pool is exhausted.  Caller holds the
 * directory lock.  *evicted (when given) records that an eviction happened.
 */
static HeapndRelEntry *
heapnd_entry_lookup(RelFileLocator locator, bool create, bool *evicted)
{
	HeapndRelEntry *entry;
	bool		found;

	entry = hash_search(heapnd_rels, &locator,
						create ? HASH_ENTER_NULL : HASH_FIND, &found);
	if (!create)
		return entry;
	if (entry)
	{
		if (!found)
		{
			/* fresh entry: make lane and region state explicit */
			int			c;
			int			l;

			entry->epoch = ++heapnd_hdr->epoch_seq;
			for (c = 0; c < HEAPND_NUM_CLASSES; c++)
				for (l = 0; l < HEAPND_COORD_MAX_LANES; l++)
				{
					HeapndLane *lane = &entry->lanes[c][l];

					lane->state = HEAPND_LANE_FREE;
					lane->procslot = -1;
					lane->rsvid = 0;
					lane->first = InvalidBlockNumber;
					lane->npages = 0;
				}
			for (l = 0; l < HEAPND_REGIONS_PER_REL; l++)
			{
				entry->regions[l].region = InvalidBlockNumber;
				entry->regions[l].heat = 0;
				entry->regions[l].epoch = 0;
				entry->regions[l].flags = 0;
			}
			pg_atomic_write_u64(&entry->truncate_epoch, 0);
		}
		return entry;
	}

	/* pool exhausted: evict one entry with no outstanding reservations */
	{
		HASH_SEQ_STATUS seq;
		HeapndRelEntry *cand;

		hash_seq_init(&seq, heapnd_rels);
		while ((cand = hash_seq_search(&seq)) != NULL)
		{
			bool		inactive = true;
			int			c;
			int			l;

			for (c = 0; c < HEAPND_NUM_CLASSES && inactive; c++)
				for (l = 0; l < heapnd_coord_lanes; l++)
					if (cand->lanes[c][l].state != HEAPND_LANE_FREE)
						inactive = false;
			if (!inactive)
				continue;

			hash_seq_term(&seq);
			hash_search(heapnd_rels, &cand->locator, HASH_REMOVE, NULL);
			heapnd_hdr->ctr_evict++;
			if (evicted)
				*evicted = true;
			entry = hash_search(heapnd_rels, &locator,
								HASH_ENTER_NULL, NULL);
			return entry;
		}
	}

	heapnd_hdr->ctr_rel_miss++;
	return NULL;
}

/*
 * heapnd_coord_claim
 *
 * Claim a free lane for (locator, oclass), charging npages against the
 * instance-wide reservation budget.  The lane is left in CLAIMING state
 * with no published range; the caller extends the relation outside the
 * directory lock and then calls heapnd_coord_publish() (or
 * heapnd_coord_unclaim() on failure).
 */
bool
heapnd_coord_claim(RelFileLocator locator, int oclass, BlockNumber npages,
				   uint64 *rsvid)
{
	HeapndRelEntry *entry;
	HeapndLane *lane = NULL;
	int			l;
	bool		evicted = false;

	if (!heapnd_coord || !heapnd_hdr)
		return false;

	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;

	if (!heapnd_exit_registered)
	{
		on_shmem_exit(heapnd_exit_cb, (Datum) 0);
		heapnd_exit_registered = true;
	}

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);

	entry = heapnd_entry_lookup(locator, true, &evicted);
	if (!entry)
	{
		LWLockRelease(&heapnd_hdr->lock);
		heapnd_trace("miss", locator, oclass, "no relation entry");
		return false;
	}

	for (l = 0; l < heapnd_coord_lanes; l++)
	{
		if (entry->lanes[oclass][l].state == HEAPND_LANE_FREE)
		{
			lane = &entry->lanes[oclass][l];
			break;
		}
	}
	if (!lane)
	{
		heapnd_hdr->ctr_lane_miss++;
		LWLockRelease(&heapnd_hdr->lock);
		heapnd_trace("miss", locator, oclass, "no free lane");
		return false;
	}

	if (heapnd_hdr->budget_used + npages > (uint64) heapnd_max_reserved_pages)
	{
		heapnd_hdr->ctr_budget_miss++;
		LWLockRelease(&heapnd_hdr->lock);
		heapnd_trace("miss", locator, oclass, "reservation budget exhausted");
		return false;
	}

	lane->state = HEAPND_LANE_CLAIMING;
	lane->procslot = MyProcNumber;
	lane->rsvid = heapnd_hdr->rsvid_seq++;
	lane->first = InvalidBlockNumber;
	lane->npages = npages;
	pg_atomic_write_u64(&lane->token,
						pg_atomic_read_u64(&lane->token) + 1);
	heapnd_hdr->budget_used += npages;

	*rsvid = lane->rsvid;

	LWLockRelease(&heapnd_hdr->lock);

	if (heapnd_coord_trace)
	{
		char		detail[64];

		snprintf(detail, sizeof(detail), "claim rsvid=%llu lane=%d npages=%u",
				 (unsigned long long) *rsvid, l, npages);
		heapnd_trace("reserve", locator, oclass, detail);
	}
	return true;
}

/*
 * heapnd_coord_publish
 *
 * Publish the extended range for a claimed lane: CLAIMING -> HELD.
 * Called after the (successful) relation extension, outside the directory
 * lock's critical span.
 */
void
heapnd_coord_publish(RelFileLocator locator, int oclass, uint64 rsvid,
					 BlockNumber first)
{
	HeapndRelEntry *entry;
	int			l;
	bool		found = false;

	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
	{
		for (l = 0; l < heapnd_coord_lanes; l++)
		{
			HeapndLane *lane = &entry->lanes[oclass][l];

			if (lane->state == HEAPND_LANE_CLAIMING && lane->rsvid == rsvid &&
				lane->procslot == MyProcNumber)
			{
				lane->first = first;
				lane->state = HEAPND_LANE_HELD;
				pg_atomic_write_u64(&lane->token,
									pg_atomic_read_u64(&lane->token) + 1);
				found = true;
				break;
			}
		}
	}
	LWLockRelease(&heapnd_hdr->lock);

	if (heapnd_coord_trace)
	{
		char		detail[64];

		snprintf(detail, sizeof(detail), "publish rsvid=%llu first=%u%s",
				 (unsigned long long) rsvid, first, found ? "" : " (LOST)");
		heapnd_trace("reserve", locator, oclass, detail);
	}
	if (!found)
		heapnd_trace("lost", locator, oclass,
					 "claimed lane vanished before publish");
}

/* shared helper: drop a lane owned by this backend; refunds the budget */
static bool
heapnd_lane_drop(RelFileLocator locator, int oclass, uint64 rsvid,
				 uint8 expected_state, const char *event)
{
	HeapndRelEntry *entry;
	int			l;
	bool		found = false;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
	{
		for (l = 0; l < heapnd_coord_lanes; l++)
		{
			HeapndLane *lane = &entry->lanes[oclass][l];

			if (lane->state == expected_state && lane->rsvid == rsvid &&
				lane->procslot == MyProcNumber)
			{
				heapnd_hdr->budget_used -= lane->npages;
				lane->state = HEAPND_LANE_FREE;
				lane->procslot = -1;
				lane->rsvid = 0;
				lane->first = InvalidBlockNumber;
				lane->npages = 0;
				pg_atomic_write_u64(&lane->token,
									pg_atomic_read_u64(&lane->token) + 1);
				found = true;
				break;
			}
		}
	}
	LWLockRelease(&heapnd_hdr->lock);

	if (heapnd_coord_trace)
	{
		char		detail[64];

		snprintf(detail, sizeof(detail), "rsvid=%llu%s",
				 (unsigned long long) rsvid, found ? "" : " (LOST)");
		heapnd_trace(event, locator, oclass, detail);
	}
	return found;
}

/*
 * heapnd_coord_unclaim: the relation extension failed; drop the CLAIMING
 * lane and refund the budget charge.
 */
void
heapnd_coord_unclaim(RelFileLocator locator, int oclass, uint64 rsvid)
{
	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;
	heapnd_lane_drop(locator, oclass, rsvid, HEAPND_LANE_CLAIMING, "unclaim");
}

/*
 * heapnd_range_coalesce
 *
 * Merge adjacent INACTIVE ranges of one class into union spans (plan-04
 * F06: only after release - active reservations are never coalesced).
 * Merged lanes become FREE slots again.  INACTIVE ranges carry no budget
 * charge, so merging does not touch budget_used.  Caller holds the
 * directory lock; the scan is bounded (lanes^2).
 */
static void
heapnd_range_coalesce(HeapndRelEntry *entry, int oclass)
{
	int			l1;
	int			l2;
	bool		merged;

	do
	{
		merged = false;
		for (l1 = 0; l1 < heapnd_coord_lanes; l1++)
		{
			HeapndLane *a = &entry->lanes[oclass][l1];

			if (a->state != HEAPND_LANE_INACTIVE)
				continue;
			for (l2 = l1 + 1; l2 < heapnd_coord_lanes; l2++)
			{
				HeapndLane *b = &entry->lanes[oclass][l2];

				if (b->state != HEAPND_LANE_INACTIVE)
					continue;
				if (a->first + a->npages == b->first)
					a->npages += b->npages;
				else if (b->first + b->npages == a->first)
				{
					a->npages += b->npages;
					a->first = b->first;
				}
				else
					continue;
				b->state = HEAPND_LANE_FREE;
				b->procslot = -1;
				b->rsvid = 0;
				b->first = InvalidBlockNumber;
				b->npages = 0;
				pg_atomic_write_u64(&a->token,
									pg_atomic_read_u64(&a->token) + 1);
				pg_atomic_write_u64(&b->token,
									pg_atomic_read_u64(&b->token) + 1);
				merged = true;
			}
		}
	} while (merged);
}

/*
 * heapnd_coord_deactivate: batch exhausted or the owner's backend-local
 * cache slot is being recycled.  HELD -> INACTIVE: the published range
 * stays in the directory as a reusable candidate for its class (physical
 * space rediscovery, plan-04 section 6.5), and adjacent INACTIVE ranges
 * are coalesced.
 */
void
heapnd_coord_deactivate(RelFileLocator locator, int oclass, uint64 rsvid)
{
	HeapndRelEntry *entry;
	int			l;
	bool		found = false;

	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
	{
		for (l = 0; l < heapnd_coord_lanes; l++)
		{
			HeapndLane *lane = &entry->lanes[oclass][l];

			if (lane->state == HEAPND_LANE_HELD && lane->rsvid == rsvid &&
				lane->procslot == MyProcNumber)
			{
				heapnd_hdr->budget_used -= lane->npages;
				lane->state = HEAPND_LANE_INACTIVE;
				lane->procslot = -1;
				lane->rsvid = 0;
				pg_atomic_write_u64(&lane->token,
									pg_atomic_read_u64(&lane->token) + 1);
				found = true;
				heapnd_range_coalesce(entry, oclass);
				break;
			}
		}
	}
	LWLockRelease(&heapnd_hdr->lock);

	if (heapnd_coord_trace)
	{
		char		detail[64];

		snprintf(detail, sizeof(detail), "rsvid=%llu%s",
				 (unsigned long long) rsvid, found ? "" : " (LOST)");
		heapnd_trace("deactivate", locator, oclass, detail);
	}
}

/*
 * heapnd_coord_activate
 *
 * Activate a reusable candidate: INACTIVE -> HELD with a fresh
 * reservation serial and owner, budget charged.  The range's published
 * span is returned for the caller to walk with the normal heap
 * acceptance test - reuse is ordinary validated heap insertion into
 * verified free space, never inferred free (plan-04 section 6.3).
 */
bool
heapnd_coord_activate(RelFileLocator locator, int oclass,
					  uint64 *rsvid, BlockNumber *first, BlockNumber *npages)
{
	HeapndRelEntry *entry;
	int			l;
	bool		ok = false;

	if (!heapnd_coord || !heapnd_hdr)
		return false;

	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;

	if (!heapnd_exit_registered)
	{
		on_shmem_exit(heapnd_exit_cb, (Datum) 0);
		heapnd_exit_registered = true;
	}

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
	{
		for (l = 0; l < heapnd_coord_lanes; l++)
		{
			HeapndLane *lane = &entry->lanes[oclass][l];

			if (lane->state != HEAPND_LANE_INACTIVE)
				continue;
			if (heapnd_hdr->budget_used + lane->npages >
				(uint64) heapnd_max_reserved_pages)
			{
				heapnd_hdr->ctr_budget_miss++;
				break;
			}
			lane->state = HEAPND_LANE_HELD;
			lane->procslot = MyProcNumber;
			lane->rsvid = heapnd_hdr->rsvid_seq++;
			pg_atomic_write_u64(&lane->token,
								pg_atomic_read_u64(&lane->token) + 1);
			heapnd_hdr->budget_used += lane->npages;
			*rsvid = lane->rsvid;
			*first = lane->first;
			*npages = lane->npages;
			ok = true;
			break;
		}
	}
	LWLockRelease(&heapnd_hdr->lock);

	if (ok && heapnd_coord_trace)
	{
		char		detail[64];

		snprintf(detail, sizeof(detail),
				 "activate rsvid=%llu range [%u,%u)",
				 (unsigned long long) *rsvid, *first, *first + *npages);
		heapnd_trace("candidate", locator, oclass, detail);
	}
	return ok;
}

/*
 * heapnd_coord_drop: HELD -> FREE with budget refund.  Used to reject a
 * candidate that failed validation (stale after truncate) or acceptance
 * (no usable space), and to retire a batch fully exhausted by its owner.
 * Unlike deactivate, it keeps no history: the lane returns to the free
 * pool and the range disappears from the directory.
 */
void
heapnd_coord_drop(RelFileLocator locator, int oclass, uint64 rsvid)
{
	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;
	heapnd_lane_drop(locator, oclass, rsvid, HEAPND_LANE_HELD, "drop");
}

/*
 * heapnd_coord_validate
 *
 * Non-owner-facing read: confirm that the reservation identified by
 * (locator, oclass, rsvid) is still published and report its publication
 * token.  Bounded and advisory by design (plan-04 F07).
 */
bool
heapnd_coord_validate(RelFileLocator locator, int oclass, uint64 rsvid,
					  uint64 token)
{
	HeapndRelEntry *entry;
	int			l;
	bool		valid = false;

	if (oclass < 0 || oclass >= HEAPND_NUM_CLASSES)
		oclass = 0;
	if (!heapnd_coord || !heapnd_hdr)
		return false;

	LWLockAcquire(&heapnd_hdr->lock, LW_SHARED);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
	{
		for (l = 0; l < heapnd_coord_lanes; l++)
		{
			HeapndLane *lane = &entry->lanes[oclass][l];

			if (lane->state == HEAPND_LANE_HELD && lane->rsvid == rsvid &&
				pg_atomic_read_u64(&lane->token) == token)
			{
				valid = true;
				break;
			}
		}
	}
	LWLockRelease(&heapnd_hdr->lock);
	return valid;
}

/*
 * heapnd_exit_cb
 *
 * Owner cleanup (plan-04 F05): HELD lanes owned by the exiting backend's
 * PGPROC slot are deactivated to INACTIVE - their published ranges become
 * reusable candidates (the physical-space rediscovery of abandoned
 * batches, plan-04 section 6.5); CLAIMING lanes are freed (their extended
 * pages stay FSM-visible).  Runs on normal exit, ERROR-induced abort,
 * cancel and disconnect - anywhere on_shmem_exit callbacks run.  Cost is
 * a bounded O(relations * classes * lanes) walk at backend exit, never on
 * the tuple hot path.
 */
static void
heapnd_exit_cb(int code, Datum arg)
{
	HASH_SEQ_STATUS seq;
	HeapndRelEntry *entry;
	int			nreleased = 0;

	if (!heapnd_hdr)
		return;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	hash_seq_init(&seq, heapnd_rels);
	while ((entry = hash_seq_search(&seq)) != NULL)
	{
		int			c;
		int			l;
		bool		inactive_transition[HEAPND_NUM_CLASSES] = {false};

		for (c = 0; c < HEAPND_NUM_CLASSES; c++)
		{
			for (l = 0; l < heapnd_coord_lanes; l++)
			{
				HeapndLane *lane = &entry->lanes[c][l];

				if (lane->state == HEAPND_LANE_FREE ||
					lane->procslot != MyProcNumber)
					continue;

				heapnd_hdr->budget_used -= lane->npages;
				if (lane->state == HEAPND_LANE_HELD)
				{
					lane->state = HEAPND_LANE_INACTIVE;	/* rediscovery */
					inactive_transition[c] = true;
				}
				else
				{
					lane->state = HEAPND_LANE_FREE;
					lane->first = InvalidBlockNumber;
					lane->npages = 0;
				}
				lane->procslot = -1;
				lane->rsvid = 0;
				pg_atomic_write_u64(&lane->token,
									pg_atomic_read_u64(&lane->token) + 1);
				nreleased++;
			}
		}
		/* merge adjacent abandoned candidates of each class (plan-04 F06) */
		for (c = 0; c < HEAPND_NUM_CLASSES; c++)
			if (inactive_transition[c])
				heapnd_range_coalesce(entry, c);
	}
	LWLockRelease(&heapnd_hdr->lock);

	if (heapnd_coord_trace && nreleased > 0)
		ereport(LOG,
				(errmsg("heapnd coord: exit cleanup released %d lane(s) for procslot %d",
						nreleased, MyProcNumber)));
}

/*
 * heapnd_heat_touch
 *
 * L1 telemetry (measurement only): increment the saturating heat counter of
 * the 64-block region containing block, with lazy epoch decay on access.
 * epoch_clock is the caller's activity-clock sample (XIDs); one decay epoch
 * is HEAPND_HEAT_EPOCH_XIDS clock units.  Slot = region base modulo
 * HEAPND_REGIONS_PER_REL; collisions overwrite (bounded benchmark tables,
 * documented aliasing).  Never read by the allocator.
 */
void
heapnd_heat_touch(RelFileLocator locator, BlockNumber block, uint32 epoch_clock)
{
	HeapndRelEntry *entry;
	HeapndRegion *r;
	uint32		epoch = epoch_clock / HEAPND_HEAT_EPOCH_XIDS;
	int			slot;

	if (!heapnd_coord || !heapnd_hdr || block == InvalidBlockNumber)
		return;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	entry = heapnd_entry_lookup(locator, false, NULL);
	if (!entry)
	{
		LWLockRelease(&heapnd_hdr->lock);
		return;
	}

	slot = (int) ((block / HEAPND_REGION_BLOCKS) % HEAPND_REGIONS_PER_REL);
	r = &entry->regions[slot];
	if (r->region != (block / HEAPND_REGION_BLOCKS) * HEAPND_REGION_BLOCKS)
	{
		/* unused or colliding slot: (re)assign */
		r->region = (block / HEAPND_REGION_BLOCKS) * HEAPND_REGION_BLOCKS;
		r->epoch = epoch;
		r->heat = 0;
		r->flags = 0;
	}
	else if (epoch > r->epoch)
	{
		uint32		elapsed = epoch - r->epoch;

		if (elapsed >= 8)
			r->heat = 0;
		else
			r->heat >>= elapsed;
		r->epoch = epoch;
	}
	if (r->heat < HEAPND_HEAT_MAX)
		r->heat++;
	LWLockRelease(&heapnd_hdr->lock);
}

/*
 * heapnd_heat_dump_all
 *
 * Emit every tracked region of every relation as a structured LOG line,
 * the established introspection channel of the prototype suites.  Invoked
 * from the heapnd.heat_dump GUC assign hook.
 */
void
heapnd_heat_dump_all(void)
{
	HASH_SEQ_STATUS seq;
	HeapndRelEntry *entry;

	if (!heapnd_coord || !heapnd_hdr)
		return;

	LWLockAcquire(&heapnd_hdr->lock, LW_EXCLUSIVE);
	hash_seq_init(&seq, heapnd_rels);
	while ((entry = hash_seq_search(&seq)) != NULL)
	{
		int			i;

		for (i = 0; i < HEAPND_REGIONS_PER_REL; i++)
		{
			HeapndRegion *r = &entry->regions[i];

			if (r->region == InvalidBlockNumber || r->heat == 0)
				continue;
			ereport(LOG,
					(errmsg("heapnd heat: rel=%u region=%u heat=%u epoch=%u",
							entry->locator.relNumber, r->region, r->heat, r->epoch)));
		}
	}
	LWLockRelease(&heapnd_hdr->lock);
}

/*
 * heapnd.heat_dump assign hook: emit the map, then reset to off so that
 * repeated SET heapnd.heat_dump=on produces a fresh dump each time.
 */
void
heapnd_heat_dump_assign(bool newval, void *extra)
{
	if (newval)
	{
		heapnd_heat_dump_all();
		heapnd_heat_dump = false;
	}
}

/*
 * heapnd_coord_truncate_notify
 *
 * Called from smgrtruncate (research-tree hook, Phase 8.1): bump the
 * relation's truncate epoch so heapnd's insert guard can detect that batch
 * reservations may now end beyond EOF without paying an smgr stat syscall
 * per insert.  No entry creation; a truncate of a never-coordinated
 * relation needs no tracking.
 */
void
heapnd_coord_truncate_notify(RelFileLocator locator)
{
	HeapndRelEntry *entry;

	if (!heapnd_coord || !heapnd_hdr)
		return;

	LWLockAcquire(&heapnd_hdr->lock, LW_SHARED);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
		pg_atomic_add_fetch_u64(&entry->truncate_epoch, 1);
	LWLockRelease(&heapnd_hdr->lock);
}

/*
 * heapnd_coord_truncate_epoch
 *
 * Read the relation's truncate epoch (0 when the relation has no entry).
 */
uint64
heapnd_coord_truncate_epoch(RelFileLocator locator)
{
	HeapndRelEntry *entry;
	uint64		epoch = 0;

	if (!heapnd_coord || !heapnd_hdr)
		return 0;

	LWLockAcquire(&heapnd_hdr->lock, LW_SHARED);
	entry = hash_search(heapnd_rels, &locator, HASH_FIND, NULL);
	if (entry)
		epoch = pg_atomic_read_u64(&entry->truncate_epoch);
	LWLockRelease(&heapnd_hdr->lock);

	return epoch;
}
