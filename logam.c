/*-------------------------------------------------------------------------
 *
 * logam.c
 *	  "logam": an append/log-friendly table access method.
 *
 * logam stores tuples in the standard heap page format, so WAL, MVCC,
 * VACUUM, indexes, TOAST, logical decoding and crash recovery are inherited
 * from heapam (its TableAmRoutine is copied and a few callbacks replaced).
 * What differs is *placement*, which is decided here:
 *
 *   - Inserts never consult the free space map to pick a page.  Each backend
 *     keeps a private cursor over a *range of pages* for each logam table and
 *     fills it strictly in block order.  A range comes from one of:
 *
 *       recycle  a run of >= logam.recycle_run_pages consecutive pages that
 *                the FSM records as (almost) completely empty, i.e. space
 *                VACUUM reclaimed.  Reusing whole runs rewrites each page
 *                completely, in sequence, instead of scattering small
 *                updates over half-full pages.
 *       sparse   (opt-in, logam.reuse_min_free_pct > 0) individual pages that
 *                are at least that percent empty, visited in block order.
 *                Bounds the write amplification of reusing scattered holes
 *                to 100/pct, instead of heap's "any hole will do".
 *       extend   logam.extend_pages brand new pages added in ONE relation
 *                extension, so the extension lock is taken once per range
 *                instead of once per page.  Ranges are private, so backends
 *                do not fight over page content locks either.
 *
 *   - Bulk loads (multi_insert) are cut into per-page pieces so they also
 *     follow the cursor, still with one WAL record per page.
 *
 *   - logam.reuse_free_space = on restores plain heap placement.
 *
 * The cursor is only a hint.  heap_insert() still verifies that a tuple fits
 * and WAL-logs it; if the hinted page is full or unavailable, heap simply
 * extends the relation, so correctness never depends on this file.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/heapam.h"
#include "access/xact.h"
#include "funcapi.h"
#include "access/heaptoast.h"
#include "access/htup_details.h"
#include "access/tableam.h"
#include "catalog/pg_am_d.h"
#include "catalog/pg_class.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "storage/bufmgr.h"
#include "storage/bufpage.h"
#include "storage/freespace.h"
#include "storage/lmgr.h"
#include "storage/proc.h"
#include "storage/smgr.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/timestamp.h"

#include "logam_compat.h"

PG_MODULE_MAGIC;

/*
 * Version support.  The code relies on ExtendBufferedRelBy() (16+), PGPROC.vxid (17+) and the
 * table AM callback signatures of 17 and 19.0.  PG 18 has not been built or tested here.
 */
#if PG_VERSION_NUM < 170000
#error "logam requires PostgreSQL 17 or later"
#endif
#if PG_VERSION_NUM >= 180000 && PG_VERSION_NUM < 190000
#warning "logam has not been built or tested against PostgreSQL 18"
#endif

PG_FUNCTION_INFO_V1(logam_tableam_handler);
PG_FUNCTION_INFO_V1(logam_stats);

static TableAmRoutine logam_methods;
static const TableAmRoutine *heap_methods = NULL;
static bool logam_methods_ready = false;

/* GUCs */
static bool logam_reuse_free_space = false;
static int	logam_extend_pages = 32;
static int	logam_recycle_run_pages = 32;
static int	logam_cursor_slots = 64;
static int	logam_reuse_min_free_pct = 0;

/* ExtendBufferedRelBy() accepts at most this many buffers (bufmgr.c, not exported) */
#define LOGAM_MAX_EXTEND		64
/* first range of a new cursor, doubling up to logam.extend_pages */
#define LOGAM_FIRST_EXTEND		2
/* FSM probes per recycle sweep */
/*
 * Sparse pages remembered per sweep.  Chosen so that sizeof(LogamCursor) is
 * exactly three 128-byte cache lines (asserted below); see the struct.
 */
#define LOGAM_LIST_MAX			75
#define LOGAM_SCAN_BUDGET		4096
/* after a fruitless sweep, wait this long (doubling) before sweeping again */
#define LOGAM_BACKOFF_MIN_US	100000
#define LOGAM_BACKOFF_MAX_US	5000000

/*
 * Layout matters here: logam_prepare_target() touches these fields for every
 * tuple.  Everything it reads or writes sits in the first 64 bytes, 8-byte
 * members first and the three bools packed together, so there are no padding
 * holes and a tuple costs one cache line.  Sweep bookkeeping (touched once
 * per range, i.e. every few thousand tuples) and the sparse page list follow.
 * The total is a multiple of PG_CACHE_LINE_SIZE so elements of the array never
 * share a line, and the array itself is allocated cache-line aligned.
 */
typedef struct LogamCursor
{
	/* ---- hot: per-tuple path (bytes 0..47) ---- */
	Size		est_free;		/* conservative room left on est_blk */
	Oid			relid;
	RelFileNumber relnumber;	/* detects rewrite/truncate: cursor then stale */
	BlockNumber cur;			/* next page to fill */
	BlockNumber end;			/* one past the range */
	BlockNumber est_blk;
	BlockNumber nblocks;		/* once per transaction; cannot shrink while we hold a lock */
	LocalTransactionId lxid;
	int			extend_next;	/* size of the next new range: slow start */
	bool		in_use;
	bool		recycled;		/* range came from the FSM (vs. fresh pages) */
	bool		scan_started;

	/* ---- cold: once per range (starts at byte 48) ---- */
	/*
	 * Throttle for fruitless FSM sweeps.  A sweep is skipped until next_scan,
	 * unless the table's statistics changed (vac_sig): VACUUM and ANALYZE
	 * update pg_class and invalidate the relcache, so that is how a backend
	 * notices that space may have been freed.
	 */
	TimestampTz next_scan;
	int64		backoff_us;
	uint64		vac_sig;
	BlockNumber scan_pos;		/* where the next FSM sweep resumes */
	int			nlist;			/* sparse pages found by the last sweep */
	int			li;				/* next list entry to hand out */
	BlockNumber list[LOGAM_LIST_MAX];
} LogamCursor;

StaticAssertDecl(offsetof(LogamCursor, est_free) == 0,
				 "8-byte hot member must come first");
StaticAssertDecl(offsetof(LogamCursor, scan_started) < 48,
				 "per-tuple fields must stay in the first 48 bytes");
StaticAssertDecl(offsetof(LogamCursor, next_scan) % MAXIMUM_ALIGNOF == 0,
				 "cold 8-byte members must be naturally aligned");
StaticAssertDecl(sizeof(LogamCursor) % PG_CACHE_LINE_SIZE == 0,
				 "LogamCursor must be a whole number of cache lines");

/*
 * Private cursors, one per recently written table, allocated on first use
 * with logam.cursor_slots entries.  Writing to more tables than that in one
 * backend evicts round robin, and an evicted cursor abandons the unused part
 * of its range (<= logam.extend_pages pages, reclaimed by VACUUM).
 */
/*
 * Per-backend counters, readable through logam_stats().  "Placement success" is
 * placement_hits / placements: how often a tuple really landed on the page logam
 * asked heap to use.
 */
typedef struct LogamStats
{
	uint64		placements;		/* inserts / bulk pieces that asked for a page */
	uint64		placement_hits;	/* landed on the requested page */
	uint64		placement_misses;	/* heap put it elsewhere (page full, estimate too optimistic) */
	uint64		no_hint;		/* no page could be offered; heap used its own policy */
	uint64		ranges_extended;
	uint64		ranges_recycled;
	uint64		ranges_sparse;
	uint64		pages_extended;
	uint64		max_range_pages;
	uint64		sweeps;			/* FSM sweeps run */
	uint64		sweeps_empty;	/* ... that found nothing */
	uint64		cursor_evictions;
	uint64		cursor_invalidations;	/* subtransaction aborts */
} LogamStats;

static LogamStats logam_st;

static LogamCursor *cursors = NULL;
static int	ncursors = 0;
static int	cursor_victim = 0;
static LogamCursor *last_cursor = NULL;	/* hit by nearly every insert */

static inline logam_options
logam_insert_options(logam_options options)
{
	if (!logam_reuse_free_space)
		options |= TABLE_INSERT_SKIP_FSM;
	return options;
}

static inline bool
logam_placement_active(void)
{
	return !logam_reuse_free_space &&
		(logam_extend_pages > 1 || logam_recycle_run_pages > 0 ||
		 logam_reuse_min_free_pct > 0);
}

static LogamCursor *
logam_cursor(Relation rel)
{
	Oid			relid = RelationGetRelid(rel);
	RelFileNumber rn = rel->rd_locator.relNumber;
	LogamCursor *c;
	int			i;

	if (cursors == NULL)
	{
		ncursors = logam_cursor_slots;
		cursors = MemoryContextAllocAligned(TopMemoryContext,
											sizeof(LogamCursor) * ncursors,
											PG_CACHE_LINE_SIZE, MCXT_ALLOC_ZERO);
	}

	if (last_cursor != NULL && last_cursor->in_use && last_cursor->relid == relid)
		c = last_cursor;
	else
	{
		c = NULL;
		for (i = 0; i < ncursors; i++)
		{
			if (cursors[i].in_use && cursors[i].relid == relid)
			{
				c = &cursors[i];
				break;
			}
		}
		if (c == NULL)
		{
			c = &cursors[cursor_victim];
			if (c->in_use)
				logam_st.cursor_evictions++;
			cursor_victim = (cursor_victim + 1) % ncursors;
			memset(c, 0, sizeof(*c));
			c->in_use = true;
			c->relid = relid;
			c->relnumber = rn;
		}
		last_cursor = c;
	}

	if (c->relnumber != rn)
	{
		/* table was rewritten or truncated: forget the old layout */
		memset(c, 0, sizeof(*c));
		c->in_use = true;
		c->relid = relid;
		c->relnumber = rn;
	}
	return c;
}

/* Free bytes on a page, as heap would see it. */
static Size
logam_page_free(Relation rel, BlockNumber blk)
{
	Buffer		buf = ReadBufferExtended(rel, MAIN_FORKNUM, blk, RBM_NORMAL, NULL);
	Page		page;
	Size		free;

	LockBuffer(buf, BUFFER_LOCK_SHARE);
	page = BufferGetPage(buf);
	if (PageIsNew(page))
		free = BLCKSZ - SizeOfPageHeaderData;
	else
		free = PageGetHeapFreeSpace(page);
	UnlockReleaseBuffer(buf);
	return free;
}

/*
 * Sweep the FSM for a run of logam_recycle_run_pages consecutive nearly empty
 * pages.  The FSM is only a hint (inserts through the cursor do not update it),
 * so every page is re-verified before use and corrected if stale.
 */
static bool
logam_try_recycle(Relation rel, LogamCursor *c, BlockNumber nblocks)
{
	uint32		want = (uint32) logam_recycle_run_pages;
	Size		thresh = (BLCKSZ - SizeOfPageHeaderData) * 9 / 10;
	BlockNumber pos;
	BlockNumber runstart = 0;
	uint32		runlen = 0;
	uint32		scanned = 0;
	Size		sparse = (logam_reuse_min_free_pct > 0) ?
		(Size) BLCKSZ * logam_reuse_min_free_pct / 100 : 0;
	/* The FSM stores free space in BLCKSZ/256 steps and no page is ever 100% free (header),
	 * so a threshold above its largest recordable value could never match. */
	Size		fsm_max = ((BLCKSZ - SizeOfPageHeaderData) / (BLCKSZ / 256)) * (BLCKSZ / 256);
	bool		runs = (logam_recycle_run_pages > 0);

	if (runs && nblocks < want)
		runs = false;
	if (!runs && sparse == 0)
		return false;
	if (nblocks == 0)
		return false;

	if (sparse > fsm_max)
		sparse = fsm_max;
	logam_st.sweeps++;

	c->nlist = 0;
	c->li = 0;

	/* never vacuumed: no FSM fork, and probing it would cost a syscall per block */
	if (!smgrexists(RelationGetSmgr(rel), FSM_FORKNUM))
		return false;

	if (!c->scan_started)
	{
		/* spread backends over the table so they tend to pick different runs */
		c->scan_pos = (BlockNumber) (((uint64) MyProcPid * 2654435761U) % nblocks);
		c->scan_started = true;
	}
	pos = (c->scan_pos >= nblocks) ? 0 : c->scan_pos;

	while (scanned < LOGAM_SCAN_BUDGET && scanned < nblocks)
	{
		Size		avail = GetRecordedFreeSpace(rel, pos);

		if (runs && avail >= thresh && !(runlen == 0 && (pos & 1)))
		{
			/* runs begin on an even block, i.e. a 16 kB file offset */
			if (runlen == 0)
				runstart = pos;
			if (++runlen >= want)
			{
				c->cur = runstart;
				c->end = runstart + runlen;
				c->recycled = true;
				c->nlist = 0;
				c->scan_pos = (c->end >= nblocks) ? 0 : c->end;
				logam_st.ranges_recycled++;
				return true;
			}
		}
		else
			runlen = 0;

		if (sparse > 0 && avail >= sparse && c->nlist < LOGAM_LIST_MAX)
		{
			c->list[c->nlist++] = pos;
			if (c->nlist >= LOGAM_LIST_MAX)
			{
				/* enough sparse pages for one range; stop sweeping here */
				pos = (pos + 1 >= nblocks) ? 0 : pos + 1;
				break;
			}
		}

		scanned++;
		pos++;
		if (pos >= nblocks)
		{
			pos = 0;
			runlen = 0;			/* a run cannot wrap around the end */
		}
	}
	c->scan_pos = pos;
	if (c->nlist == 0)
		logam_st.sweeps_empty++;
	return c->nlist > 0;		/* sparse pages found even though no run was */
}

/* Hand out the next sparse page from the last sweep as a one-page range. */
static bool
logam_next_sparse(LogamCursor *c)
{
	if (c->li >= c->nlist)
		return false;
	c->cur = c->list[c->li++];
	c->end = c->cur + 1;
	c->recycled = true;
	logam_st.ranges_sparse++;
	return true;
}

/*
 * Add pages for a new range.  ExtendBufferedRelBy() may return FEWER pages
 * than asked for (it is capped by this backend's pin allowance, which is only
 * a few buffers on a small shared_buffers), and each call takes the relation
 * extension lock.  So take that lock once, loop until the range is full, and
 * release the buffers after every call to get the pin allowance back.  The
 * pages are then contiguous by construction: nobody else can extend meanwhile.
 */
static bool
logam_extend_range(Relation rel, LogamCursor *c, BlockNumber *nblocks)
{
	Buffer		bufs[LOGAM_MAX_EXTEND];
	uint32		want;
	uint32		total = 0;
	BlockNumber first = InvalidBlockNumber;
	bool		locked = !RELATION_IS_LOCAL(rel);

	if (logam_extend_pages <= 1)
		return false;

	/*
	 * Slow start: a cursor begins with a few pages and doubles each time it
	 * uses a range up, so a table touched only briefly (or evicted from the
	 * cursor array) strands a handful of pages, not logam_extend_pages.
	 */
	if (c->extend_next < LOGAM_FIRST_EXTEND)
		c->extend_next = LOGAM_FIRST_EXTEND;
	want = Min(c->extend_next, logam_extend_pages);
	c->extend_next = Min(c->extend_next * 2, logam_extend_pages);

	if (locked)
		LockRelationForExtension(rel, ExclusiveLock);

	/*
	 * Make the range END on a boundary of its own size (a power of two,
	 * 2..32 pages = 16..256 kB of file).  With the extension lock held the
	 * current length is exact, so the next range then starts aligned too.
	 * Page n of a relation lives at byte offset n * BLCKSZ, so a range that
	 * starts on a multiple of 2 pages starts on a 16 kB boundary, the common
	 * NAND page size, and larger ranges on 32..256 kB boundaries.  A short
	 * first range is fine: its pages are used like any other.
	 */
	{
		uint32		align = 1;
		BlockNumber cur_len = RelationGetNumberOfBlocks(rel);
		uint32		to_boundary;

		while ((align << 1) <= want)
			align <<= 1;
		to_boundary = align - (cur_len % align);
		/* avoid a uselessly tiny range, but never exceed the configured maximum:
		 * other backends (and heap's own extension) can leave the relation at any length */
		if (to_boundary < align / 2 && to_boundary + align <= (uint32) logam_extend_pages)
			to_boundary += align;
		want = Min(to_boundary, (uint32) logam_extend_pages);
	}

	while (total < want)
	{
		uint32		got = 0;
		uint32		i;
		BlockNumber b;

		b = ExtendBufferedRelBy(BMR_REL(rel), MAIN_FORKNUM, NULL,
								locked ? EB_SKIP_EXTENSION_LOCK : 0,
								Min(want - total, LOGAM_MAX_EXTEND), bufs, &got);
		for (i = 0; i < got; i++)
			ReleaseBuffer(bufs[i]);
		if (got == 0)
			break;
		if (total == 0)
			first = b;
		total += got;
	}

	if (locked)
		UnlockRelationForExtension(rel, ExclusiveLock);

	Assert(total <= (uint32) logam_extend_pages);	/* range-size cap */

	if (total == 0)
		return false;

	c->cur = first;
	c->end = first + total;
	c->recycled = false;
	*nblocks = first + total;
	logam_st.ranges_extended++;
	logam_st.pages_extended += total;
	if (total > logam_st.max_range_pages)
		logam_st.max_range_pages = total;
	return true;
}

/* Changes whenever VACUUM or ANALYZE has refreshed the table's statistics. */
static uint64
logam_vacuum_signature(Relation rel)
{
	Form_pg_class f = rel->rd_rel;
	float4		rt = f->reltuples;
	uint32		tuples;

	/* converting an out-of-range or negative (-1 = unknown) float to unsigned is undefined in C */
	if (!(rt > 0))
		tuples = 0;
	else if (rt >= 4294967295.0f)
		tuples = PG_UINT32_MAX;
	else
		tuples = (uint32) rt;

	return ((uint64) (uint32) f->relpages << 32) ^
		((uint64) (uint32) f->relallvisible << 16) ^
		(uint64) tuples ^
		((uint64) f->relfrozenxid << 7);
}

static bool
logam_acquire_range(Relation rel, LogamCursor *c, BlockNumber *nblocks)
{
	if (logam_next_sparse(c))
		return true;

	if (logam_recycle_run_pages > 0 || logam_reuse_min_free_pct > 0)
	{
		uint64		sig = logam_vacuum_signature(rel);
		TimestampTz now = GetCurrentTimestamp();

		if (sig != c->vac_sig || now >= c->next_scan)
		{
			c->vac_sig = sig;
			if (logam_try_recycle(rel, c, *nblocks))
			{
				c->backoff_us = 0;
				c->next_scan = 0;	/* keep sweeping while it pays off */
				/* a whole run sets cur/end itself; otherwise start on the sparse list */
				if (c->nlist > 0 && c->li == 0)
					return logam_next_sparse(c);
				return true;
			}
			c->backoff_us = (c->backoff_us == 0) ? LOGAM_BACKOFF_MIN_US :
				Min(c->backoff_us * 2, LOGAM_BACKOFF_MAX_US);
			c->next_scan = now + c->backoff_us;
		}
	}
	return logam_extend_range(rel, c, nblocks);
}

/*
 * Point heap at the cursor's current page, advancing past pages that cannot
 * take a tuple needing "needed" bytes (fillfactor reserve included), and
 * charge "consume" bytes to the page's running estimate.  Returns the room
 * the chosen page had, or 0 if no hint was set (heap then falls back to its
 * own tail policy).
 */
static Size
logam_prepare_target(Relation rel, Size needed, Size consume, BlockNumber *requested)
{
	LogamCursor *c = logam_cursor(rel);
	int			guard;

	*requested = InvalidBlockNumber;

	if (c->lxid != MyProc->vxid.lxid)
	{
		/* first use in this transaction: the table may have been truncated since */
		c->lxid = MyProc->vxid.lxid;
		c->nblocks = RelationGetNumberOfBlocks(rel);
		c->est_blk = InvalidBlockNumber;
	}

	for (guard = 0; guard < 4; guard++)
	{
		while (c->cur < c->end && c->cur < c->nblocks)
		{
			Size		free;

			if (!(c->est_blk == c->cur && c->est_free >= needed))
			{
				free = logam_page_free(rel, c->cur);
				c->est_blk = c->cur;
				c->est_free = free;
				if (free < needed)
				{
					/* full: teach the FSM so recycling does not offer it again */
					if (c->recycled)
						RecordPageWithFreeSpace(rel, c->cur, free);
					c->cur++;
					c->est_blk = InvalidBlockNumber;
					continue;
				}
			}

			free = c->est_free;
			c->est_free -= Min(consume, c->est_free);
			RelationSetTargetBlock(rel, c->cur);
			*requested = c->cur;
			return free;
		}
		if (!logam_acquire_range(rel, c, &c->nblocks))
			break;
		c->est_blk = InvalidBlockNumber;
	}

	/*
	 * No page to offer.  Do not leave heap's previously cached target block in place: it
	 * would be used instead of heap's tail fallback.  An invalid target makes heap (with
	 * SKIP_FSM) pick the last page of the relation.
	 */
	RelationSetTargetBlock(rel, InvalidBlockNumber);
	logam_st.no_hint++;
	return 0;
}

/* Record where a tuple actually went versus where we asked for it to go. */
static void
logam_note_placement(LogamCursor *c, BlockNumber requested, BlockNumber actual)
{
	if (requested == InvalidBlockNumber)
		return;
	logam_st.placements++;
	if (actual == requested)
		logam_st.placement_hits++;
	else
	{
		logam_st.placement_misses++;
		/* our room estimate was too optimistic (or another backend used the page): re-read it */
		c->est_blk = InvalidBlockNumber;
	}
}

/* Charge bytes actually placed by a bulk piece to the cursor's estimate. */
static void
logam_consume(Relation rel, Size bytes)
{
	LogamCursor *c = logam_cursor(rel);

	c->est_free -= Min(bytes, c->est_free);
}

/* Bytes heap will want on a page for this tuple (before fillfactor reserve). */
static Size
logam_tuple_bytes(TupleTableSlot *slot)
{
	bool		shouldFree;
	HeapTuple	tup = ExecFetchSlotHeapTuple(slot, true, &shouldFree);
	Size		len = Min((Size) tup->t_len, (Size) TOAST_TUPLE_THRESHOLD);

	if (shouldFree)
		pfree(tup);
	return MAXALIGN(len);
}

static inline Size
logam_reserve(Relation rel)
{
	return RelationGetTargetPageFreeSpace(rel, HEAP_DEFAULT_FILLFACTOR);
}

static void
logam_tuple_insert(Relation relation, TupleTableSlot *slot, CommandId cid,
				   logam_options options, BulkInsertState bistate)
{
	/* with a BulkInsertState (CTAS, matviews) heap manages its own pages */
	BlockNumber requested = InvalidBlockNumber;

	if (bistate == NULL && logam_placement_active())
	{
		Size		bytes = logam_tuple_bytes(slot);

		logam_prepare_target(relation, bytes + logam_reserve(relation),
							 bytes + sizeof(ItemIdData), &requested);
	}

	heap_methods->tuple_insert(relation, slot, cid,
							   logam_insert_options(options), bistate);

	if (requested != InvalidBlockNumber)
		logam_note_placement(logam_cursor(relation), requested,
							 ItemPointerGetBlockNumber(&slot->tts_tid));
}

static void
logam_tuple_insert_speculative(Relation relation, TupleTableSlot *slot,
							   CommandId cid, logam_options options,
							   BulkInsertState bistate, uint32 specToken)
{
	BlockNumber requested = InvalidBlockNumber;

	if (bistate == NULL && logam_placement_active())
	{
		Size		bytes = logam_tuple_bytes(slot);

		logam_prepare_target(relation, bytes + logam_reserve(relation),
							 bytes + sizeof(ItemIdData), &requested);
	}

	heap_methods->tuple_insert_speculative(relation, slot, cid,
										   logam_insert_options(options),
										   bistate, specToken);

	if (requested != InvalidBlockNumber)
		logam_note_placement(logam_cursor(relation), requested,
							 ItemPointerGetBlockNumber(&slot->tts_tid));
}

/*
 * Bulk insert: hand heap one page's worth of tuples at a time so that each
 * piece lands on the cursor's page (one WAL record per page, as before).
 */
static void
logam_multi_insert(Relation relation, TupleTableSlot **slots, int ntuples,
				   CommandId cid, logam_options options, BulkInsertState bistate)
{
	logam_options o = logam_insert_options(options);
	int			done = 0;

	if (!logam_placement_active() || ntuples <= 0)
	{
		heap_methods->multi_insert(relation, slots, ntuples, cid, o, bistate);
		return;
	}

	while (done < ntuples)
	{
		Size		reserve = logam_reserve(relation);
		Size		first = logam_tuple_bytes(slots[done]);
		BlockNumber requested;
		Size		free = logam_prepare_target(relation, first + reserve, 0, &requested);
		int			n = 1;

		if (free > 0)
		{
			Size		budget = (free > reserve) ? free - reserve : 0;
			Size		used = first + sizeof(ItemIdData);

			while (done + n < ntuples)
			{
				Size		nd = logam_tuple_bytes(slots[done + n]) + sizeof(ItemIdData);

				if (used + nd > budget)
					break;
				used += nd;
				n++;
			}
			logam_consume(relation, used);
		}
		else
			n = ntuples - done;	/* no hint: let heap bulk-extend the rest */

		/* heap prefers the BulkInsertState's current page over our hint */
		if (bistate != NULL)
			ReleaseBulkInsertStatePin(bistate);

		heap_methods->multi_insert(relation, slots + done, n, cid, o, bistate);
		if (requested != InvalidBlockNumber)
			logam_note_placement(logam_cursor(relation), requested,
								 ItemPointerGetBlockNumber(&slots[done]->tts_tid));
		done += n;
	}
}

/*
 * heapam_index_build_range_scan() and heapam_index_validate_scan() call
 * heap_getnext() directly, and heap_getnext() refuses any relation whose
 * rd_tableam is not heap's own routine (an identity check, so a copy of the
 * routine would not pass either).  Both functions only read the table and
 * logam's page format is heap's, so they run with heap's routine installed.
 * The swap is undone on every exit path, including errors.  The only logam
 * behaviour lost during the window is insert placement, never correctness.
 */
static double
logam_index_build_range_scan(Relation table_rel, Relation index_rel,
							 struct IndexInfo *index_info, bool allow_sync,
							 bool anyvisible, bool progress,
							 BlockNumber start_blockno, BlockNumber numblocks,
							 IndexBuildCallback callback, void *callback_state,
							 TableScanDesc scan)
{
	const TableAmRoutine *saved = table_rel->rd_tableam;
	double		reltuples;

	table_rel->rd_tableam = heap_methods;
	PG_TRY();
	{
		reltuples = heap_methods->index_build_range_scan(table_rel, index_rel,
														 index_info, allow_sync,
														 anyvisible, progress,
														 start_blockno, numblocks,
														 callback, callback_state,
														 scan);
	}
	PG_FINALLY();
	{
		Assert(table_rel->rd_tableam == heap_methods);	/* nobody else touched it */
		table_rel->rd_tableam = saved;
	}
	PG_END_TRY();

	return reltuples;
}

static void
logam_index_validate_scan(Relation table_rel, Relation index_rel,
						  struct IndexInfo *index_info, Snapshot snapshot,
						  struct ValidateIndexState *state)
{
	const TableAmRoutine *saved = table_rel->rd_tableam;

	table_rel->rd_tableam = heap_methods;
	PG_TRY();
	{
		heap_methods->index_validate_scan(table_rel, index_rel, index_info,
										  snapshot, state);
	}
	PG_FINALLY();
	{
		Assert(table_rel->rd_tableam == heap_methods);
		table_rel->rd_tableam = saved;
	}
	PG_END_TRY();
}

/*
 * TOAST tables of a logam table are ordinary heap tables: out-of-line values
 * are rewritten and deleted wholesale and benefit from space reuse.
 */
static Oid
logam_relation_toast_am(Relation rel)
{
	return HEAP_TABLE_AM_OID;
}

Datum
logam_tableam_handler(PG_FUNCTION_ARGS)
{
	if (!logam_methods_ready)
	{
		heap_methods = GetHeapamTableAmRoutine();
		memcpy(&logam_methods, heap_methods, sizeof(TableAmRoutine));

		logam_methods.tuple_insert = logam_tuple_insert;
		logam_methods.tuple_insert_speculative = logam_tuple_insert_speculative;
		logam_methods.multi_insert = logam_multi_insert;
		logam_methods.index_build_range_scan = logam_index_build_range_scan;
		logam_methods.index_validate_scan = logam_index_validate_scan;
		logam_methods.relation_toast_am = logam_relation_toast_am;

		logam_methods_ready = true;
	}

	PG_RETURN_POINTER(&logam_methods);
}

/*
 * Locks taken inside a subtransaction are released when it aborts, and with them the
 * protection that kept the relation from being truncated (VACUUM may then cut empty tail
 * pages).  The per-transaction block count cached in each cursor is therefore stale after a
 * ROLLBACK TO SAVEPOINT even though the top-level transaction id is unchanged, so forget it.
 */
static void
logam_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
					   SubTransactionId parentSubid, void *arg)
{
	int			i;

	if (event != SUBXACT_EVENT_ABORT_SUB || cursors == NULL)
		return;
	for (i = 0; i < ncursors; i++)
	{
		cursors[i].lxid = InvalidLocalTransactionId;
		cursors[i].est_blk = InvalidBlockNumber;
	}
	logam_st.cursor_invalidations++;
}

/* logam_stats(): this backend's placement counters. */
Datum
logam_stats(PG_FUNCTION_ARGS)
{
	TupleDesc	tupdesc;
	Datum		values[13];
	bool		nulls[13] = {false};

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");
	tupdesc = BlessTupleDesc(tupdesc);

	values[0] = Int64GetDatum((int64) logam_st.placements);
	values[1] = Int64GetDatum((int64) logam_st.placement_hits);
	values[2] = Int64GetDatum((int64) logam_st.placement_misses);
	values[3] = Int64GetDatum((int64) logam_st.no_hint);
	values[4] = Int64GetDatum((int64) logam_st.ranges_extended);
	values[5] = Int64GetDatum((int64) logam_st.ranges_recycled);
	values[6] = Int64GetDatum((int64) logam_st.ranges_sparse);
	values[7] = Int64GetDatum((int64) logam_st.pages_extended);
	values[8] = Int64GetDatum((int64) logam_st.max_range_pages);
	values[9] = Int64GetDatum((int64) logam_st.sweeps);
	values[10] = Int64GetDatum((int64) logam_st.sweeps_empty);
	values[11] = Int64GetDatum((int64) logam_st.cursor_evictions);
	values[12] = Int64GetDatum((int64) logam_st.cursor_invalidations);

	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}

void
_PG_init(void)
{
	RegisterSubXactCallback(logam_subxact_callback, NULL);

	DefineCustomBoolVariable("logam.reuse_free_space",
							 "Use heap's free space map placement instead of logam's page ranges.",
							 "Off (default): inserts follow per-backend sequential page ranges. "
							 "On: plain heap placement (fills holes anywhere).",
							 &logam_reuse_free_space,
							 false, PGC_USERSET, 0, NULL, NULL, NULL);

	DefineCustomIntVariable("logam.extend_pages",
							"Pages added per relation extension for a backend's private range.",
							"1 disables ranges and extends one page at a time. Maximum 64.",
							&logam_extend_pages,
							32, 1, LOGAM_MAX_EXTEND,
							PGC_USERSET, 0, NULL, NULL, NULL);

	DefineCustomIntVariable("logam.recycle_run_pages",
							"Minimum run of consecutive empty pages worth recycling.",
							"0 disables recycling: space freed by VACUUM is then never reused. "
							"Larger runs mean more sequential rewrites but fewer reusable runs.",
							&logam_recycle_run_pages,
							32, 0, 4096,
							PGC_USERSET, 0, NULL, NULL, NULL);

	DefineCustomIntVariable("logam.reuse_min_free_pct",
							"Also reuse scattered pages that are at least this percent empty (0 = never).",
							"Reusing a page that is X% empty writes at most 100/X times more page bytes than "
							"the data it adds. 0 keeps logam append/run-recycle only; 70 is a reasonable "
							"starting point for tables with random deletes.",
							&logam_reuse_min_free_pct,
							0, 0, 100,
							PGC_USERSET, 0, NULL, NULL, NULL);

	DefineCustomIntVariable("logam.cursor_slots",
							"Number of logam tables a backend keeps a private page range for.",
							"Writing to more tables than this in one session makes ranges thrash. "
							"Takes effect for new connections.",
							&logam_cursor_slots,
							64, 1, 256,
							PGC_BACKEND, 0, NULL, NULL, NULL);

	MarkGUCPrefixReserved("logam");
}
