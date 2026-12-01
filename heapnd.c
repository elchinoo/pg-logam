/*-------------------------------------------------------------------------
 *
 * heapnd.c
 *	  "heapnd": a heap-compatible table access method for NAND/SSD storage.
 *
 * heapnd stores tuples in the standard heap page format, so WAL, MVCC,
 * VACUUM, indexes, TOAST, logical decoding and crash recovery are inherited
 * from heapam (its TableAmRoutine is copied and a few callbacks replaced).
 * What differs is *placement*, which is decided here:
 *
 *   - Each backend keeps a cursor per recently written table: a range of
 *     pages that it tries to fill in block order by pointing heap_insert() at
 *     the cursor's page.  Ranges are backend-local hints, not reservations:
 *     other backends and heap's own fallback may write to the same pages.  A
 *     range comes from one of:
 *
 *       recycle  a run of >= heapnd.recycle_run_pages consecutive pages that
 *                the FSM records as (almost) empty, i.e. space VACUUM freed
 *       sparse   (opt-in, heapnd.reuse_min_free_pct > 0) individual pages at
 *                least that percent empty
 *       extend   new pages added under one relation-extension lock
 *
 *     The FSM is only a hint (cursor inserts do not update it), so every
 *     recycled or sparse page is re-checked when the cursor first reaches
 *     it ("admission") and skipped if it no longer meets the policy that
 *     selected it.  Once admitted a page is filled normally.
 *
 *   - Bulk loads (multi_insert) can follow the cursor in page-sized pieces
 *     (heapnd.bulk_policy = range) or be delegated to heap.
 *
 *   - heapnd.reuse_free_space = on restores plain heap placement.
 *
 * The cursor is only a hint.  heap_insert() still verifies that a tuple fits
 * and WAL-logs it; if the hinted page is full or unavailable, heap simply
 * extends the relation, so correctness never depends on this file.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/heapam.h"
#include "access/heaptoast.h"
#include "access/htup_details.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/pg_am_d.h"
#include "catalog/pg_class.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "storage/bufmgr.h"
#include "storage/bufpage.h"
#include "storage/freespace.h"
#include "storage/lmgr.h"
#include "storage/proc.h"
#include "storage/smgr.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/timestamp.h"
#include "nodes/pg_list.h"
#include "utils/tuplestore.h"

#include "heapnd_compat.h"

PG_MODULE_MAGIC;

/*
 * Version support.  The code relies on ExtendBufferedRelBy() (16+), PGPROC.vxid (17+) and the
 * table AM callback signatures of 17 and 19.0.  PG 18 has not been built or tested here.
 */
#if PG_VERSION_NUM < 170000
#error "heapnd requires PostgreSQL 17 or later"
#endif
#if PG_VERSION_NUM >= 180000 && PG_VERSION_NUM < 190000
#warning "heapnd has not been built or tested against PostgreSQL 18"
#endif

PG_FUNCTION_INFO_V1(heapnd_tableam_handler);
/*
 * The (name, value) statistics function has its own symbol.  An earlier 1.1 script declared a
 * differently shaped function with the symbol name "heapnd_stats"; calling a new library through that
 * old declaration must fail with "could not find function", not run code that returns the wrong shape.
 */
PG_FUNCTION_INFO_V1(heapnd_stats_rows);
PG_FUNCTION_INFO_V1(heapnd_stats_reset);

static TableAmRoutine heapnd_methods;
static const TableAmRoutine *heap_methods = NULL;
static bool heapnd_methods_ready = false;

/* ---- GUCs ---- */
typedef enum HeapndBulkPolicy
{
	HEAPND_BULK_RANGE,			/* split batches into page-sized pieces that follow the cursor */
	HEAPND_BULK_NATIVE,			/* delegate to heap, still skipping the FSM */
	HEAPND_BULK_HEAP				/* delegate to heap, plain heap placement (FSM) */
} HeapndBulkPolicy;

static const struct config_enum_entry heapnd_bulk_policy_options[] = {
	{"range", HEAPND_BULK_RANGE, false},
	{"native", HEAPND_BULK_NATIVE, false},
	{"heap", HEAPND_BULK_HEAP, false},
	{NULL, 0, false}
};

static bool heapnd_reuse_free_space = false;
static int	heapnd_extend_pages = 32;
static int	heapnd_recycle_run_pages = 32;
static int	heapnd_cursor_slots = 64;
static int	heapnd_reuse_min_free_pct = 0;
static bool heapnd_fsm_fallback = false;
static int	heapnd_bulk_policy = HEAPND_BULK_RANGE;
static bool heapnd_align_ranges = false;
static int	heapnd_idle_reset_ms = 30000;
static int	heapnd_warmup_kb = 64;
static int	heapnd_backlog_warn_rows = -1;

/*
 * Generation of the placement policy.  Every cursor remembers the generation it
 * last ran under; when any placement GUC changes (including a revert after a
 * savepoint rollback) cursors drop the recycled/sparse state they selected under
 * the old policy the next time they are used.
 */
static uint32 heapnd_policy_gen = 1;

static void
heapnd_policy_assign_bool(bool newval, void *extra)
{
	heapnd_policy_gen++;
}

static void
heapnd_policy_assign_int(int newval, void *extra)
{
	heapnd_policy_gen++;
}

/* ExtendBufferedRelBy() accepts at most this many buffers (bufmgr.c, not exported) */
#define HEAPND_MAX_EXTEND		64
/* first range of a new cursor, doubling up to heapnd.extend_pages */
#define HEAPND_FIRST_EXTEND		2
/* FSM probes per recycle sweep */
#define HEAPND_SCAN_BUDGET		4096
/* after a fruitless sweep, wait this long (doubling) before sweeping again */
#define HEAPND_BACKOFF_MIN_US	100000
#define HEAPND_BACKOFF_MAX_US	5000000
/*
 * Sparse pages remembered per sweep.  Chosen so that sizeof(HeapndCursor) is
 * exactly three 128-byte cache lines (asserted below); see the struct.
 */
#define HEAPND_LIST_MAX			64

/*
 * Layout matters here: heapnd_prepare_target() touches the hot fields for every
 * tuple.  Everything it reads or writes sits in the first 56 bytes, 8-byte
 * members first and the bools packed together, so there are no padding holes and
 * a tuple costs one cache line.  Per-range bookkeeping (touched once per range,
 * i.e. every few thousand tuples) and the sparse page list follow.  The total is
 * a multiple of PG_CACHE_LINE_SIZE so array elements never share a line, and the
 * array itself is allocated cache-line aligned.
 */
typedef struct HeapndCursor
{
	/* ---- hot: per-tuple path (bytes 0..55) ---- */
	Size		est_free;		/* room left on est_blk; may be optimistic or pessimistic */
	Oid			relid;
	RelFileLocator locator;		/* full physical identity: rewrite/move => cursor is stale */
	BlockNumber cur;			/* next page to fill */
	BlockNumber end;			/* one past the range */
	BlockNumber est_blk;
	BlockNumber nblocks;		/* once per transaction; see heapnd_subxact_callback */
	LocalTransactionId lxid;
	int			extend_next;	/* size of the next new range: slow start */
	uint32		policy_gen;		/* placement-policy generation this cursor last ran under */
	bool		in_use;
	bool		recycled;		/* range came from the FSM (admission check applies) */
	bool		scan_started;
	bool		sweep_complete;	/* last sweep covered the whole relation (or could not run) */

	/* ---- cold: once per range (starts at byte 56) ---- */
	/*
	 * Throttle for fruitless FSM sweeps.  A sweep is skipped until next_scan, unless the table's
	 * statistics changed (vac_sig).  VACUUM and ANALYZE both update pg_class, but so can other
	 * things, and a VACUUM can free space without changing these numbers, so this is only a
	 * heuristic for "maintenance may have happened"; the timer is what bounds the cost.
	 */
	TimestampTz next_scan;
	int64		backoff_us;
	uint64		vac_sig;
	Size		admit_min;		/* free bytes a recycled/sparse page needs when first reached */
	TimestampTz last_extend;	/* when this cursor last added pages (idle detection) */
	BlockNumber scan_pos;		/* where the next FSM sweep resumes */
	int			nlist;			/* sparse pages found by the last sweep */
	int			li;				/* next list entry to hand out */
	BlockNumber admitted_blk;	/* last recycled/sparse page that passed admission */
	BlockNumber pend_start;		/* unfinished empty run at the end of the last sweep, */
	uint32		pend_len;		/* continued by the next sweep (revalidated at admission) */
	uint32		scan_covered;	/* blocks probed since the last success / full revolution */
	bool		fsm_known;		/* the FSM fork exists (cached: smgrexists() reopens the file) */
	uint16		warm_units;		/* bytes this cursor placed heap-style so far, in 16-byte units */
	BlockNumber list[HEAPND_LIST_MAX];
} HeapndCursor;

StaticAssertDecl(offsetof(HeapndCursor, est_free) == 0,
				 "8-byte hot member must come first");
StaticAssertDecl(offsetof(HeapndCursor, sweep_complete) < 56,
				 "per-tuple fields must stay in the first 56 bytes");
StaticAssertDecl(offsetof(HeapndCursor, next_scan) == 56,
				 "cold section starts right after the hot one");
StaticAssertDecl(offsetof(HeapndCursor, next_scan) % MAXIMUM_ALIGNOF == 0,
				 "cold 8-byte members must be naturally aligned");
StaticAssertDecl(offsetof(HeapndCursor, list) == 128,
				 "the cold members must fit in the first 128 bytes, before the sparse list");
StaticAssertDecl(sizeof(HeapndCursor) % PG_CACHE_LINE_SIZE == 0,
				 "HeapndCursor must be a whole number of cache lines");

/*
 * Per-backend counters, readable through heapnd_stats().  They count physical
 * operations, including those of transactions that later abort, so they measure
 * allocation effort, not committed rows; and they are per backend, so a
 * multi-client benchmark must collect them from each connection.
 */
typedef enum HeapndStat
{
	ST_INSERT_CALLS,			/* single-tuple inserts seen (any table, any policy) */
	ST_BULK_CALLS,				/* multi_insert calls seen */
	ST_PLACEMENT_REQUESTS,		/* inserts / bulk pieces for which a page was requested */
	ST_PLACEMENT_ROWS,			/* tuples covered by those requests */
	ST_ROWS_MATCHED,			/* tuples that landed on the requested page */
	ST_ROWS_MISSED,				/* tuples heap put elsewhere (page full, estimate optimistic) */
	ST_BULK_PIECES,
	ST_BULK_PIECES_SPLIT,		/* pieces with at least one missed tuple */
	ST_NO_HINT,					/* no page offered; heap used its own policy */
	ST_FSM_FALLBACKS,			/* handed to heap's FSM because of heapnd.fsm_fallback */
	ST_PROBATION_OPS,			/* inserts/bulk batches placed heap-style while the cursor was warming up */
	ST_RANGES_EXTENDED,
	ST_RANGES_RECYCLED,
	ST_RANGES_SPARSE,
	ST_PAGES_EXTENDED,
	ST_PAGES_RECYCLED,
	ST_PAGES_ABANDONED,			/* unused pages of an extended range left behind */
	ST_MAX_RANGE_PAGES,
	ST_EXTENSION_CALLS,			/* ExtendBufferedRelBy() calls */
	ST_EXTENSION_PARTIAL,		/* ... that returned fewer pages than asked */
	ST_EXT_1,					/* histogram of pages returned per call */
	ST_EXT_2_8,
	ST_EXT_9_16,
	ST_EXT_17_32,
	ST_EXT_33_64,
	ST_SWEEPS,					/* FSM sweeps that probed the FSM */
	ST_SWEEPS_NO_FSM,			/* sweeps skipped: no FSM fork yet */
	ST_SWEEPS_FRUITLESS,
	ST_FSM_PAGES_PROBED,
	ST_STALE_FSM_ENTRIES,		/* recycled/sparse pages rejected at admission */
	ST_CURSOR_EVICTIONS,
	ST_CURSOR_SUBXACT_RESETS,
	ST_CURSOR_POLICY_RESETS,
	ST_CURSOR_REL_RESETS,		/* table rewritten/moved */
	ST_CURSOR_SHRINKS,			/* table found shorter than the cursor remembered */
	ST_COUNT
} HeapndStat;

static const char *const heapnd_stat_names[ST_COUNT] = {
	"insert_calls", "bulk_calls", "placement_requests", "placement_rows",
	"placement_rows_matched", "placement_rows_missed", "bulk_pieces", "bulk_pieces_split",
	"no_hint", "fsm_fallbacks", "probation_ops", "ranges_extended", "ranges_recycled", "ranges_sparse",
	"pages_extended", "pages_recycled", "pages_abandoned", "max_range_pages",
	"extension_calls", "extension_calls_partial", "extension_calls_1_page",
	"extension_calls_2_to_8_pages", "extension_calls_9_to_16_pages",
	"extension_calls_17_to_32_pages", "extension_calls_33_to_64_pages",
	"sweeps", "sweeps_skipped_no_fsm", "sweeps_fruitless", "fsm_pages_probed",
	"stale_fsm_entries", "cursor_evictions", "cursor_subxact_resets",
	"cursor_policy_resets", "cursor_rel_resets", "cursor_shrinks"
};

static uint64 heapnd_st[ST_COUNT];
#define ST_INC(x)		(heapnd_st[x]++)
#define ST_ADD(x, n)	(heapnd_st[x] += (n))

static HeapndCursor *cursors = NULL;
static int	ncursors = 0;
static int	cursor_victim = 0;
static HeapndCursor *last_cursor = NULL;	/* hit by nearly every insert */

static inline heapnd_options
heapnd_insert_options(heapnd_options options)
{
	if (!heapnd_reuse_free_space)
		options |= TABLE_INSERT_SKIP_FSM;
	return options;
}

static inline bool
heapnd_placement_active(void)
{
	return !heapnd_reuse_free_space &&
		(heapnd_extend_pages > 1 || heapnd_recycle_run_pages > 0 ||
		 heapnd_reuse_min_free_pct > 0 || heapnd_fsm_fallback);
}

/* Largest free-space value the FSM can record for a page (BLCKSZ/256 steps, minus the header). */
static inline Size
heapnd_fsm_max(void)
{
	return ((BLCKSZ - SizeOfPageHeaderData) / (BLCKSZ / 256)) * (BLCKSZ / 256);
}

static inline Size
heapnd_sparse_threshold(void)
{
	Size		t = (Size) BLCKSZ * heapnd_reuse_min_free_pct / 100;

	return Min(t, heapnd_fsm_max());
}

static inline Size
heapnd_run_threshold(void)
{
	return (BLCKSZ - SizeOfPageHeaderData) * 9 / 10;
}

static void
heapnd_cursor_forget(HeapndCursor *c, Oid relid, const RelFileLocator *locator)
{
	/* an extended range that was never used leaves empty pages behind */
	if (c->in_use && !c->recycled && c->cur < c->end)
		ST_ADD(ST_PAGES_ABANDONED, c->end - c->cur);
	memset(c, 0, sizeof(*c));
	c->in_use = true;
	c->relid = relid;
	c->locator = *locator;
	c->policy_gen = heapnd_policy_gen;
	c->est_blk = InvalidBlockNumber;
	c->admitted_blk = InvalidBlockNumber;
}

static HeapndCursor *
heapnd_cursor(Relation rel)
{
	Oid			relid = RelationGetRelid(rel);
	HeapndCursor *c;
	int			i;

	if (unlikely(cursors == NULL))
	{
		ncursors = heapnd_cursor_slots;
		cursors = MemoryContextAllocAligned(TopMemoryContext,
											sizeof(HeapndCursor) * ncursors,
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
				ST_INC(ST_CURSOR_EVICTIONS);
			cursor_victim = (cursor_victim + 1) % ncursors;
			heapnd_cursor_forget(c, relid, &rel->rd_locator);
		}
		last_cursor = c;
	}

	if (unlikely(!RelFileLocatorEquals(c->locator, rel->rd_locator)))
	{
		/* table was rewritten, truncated or moved: forget the old layout entirely */
		ST_INC(ST_CURSOR_REL_RESETS);
		heapnd_cursor_forget(c, relid, &rel->rd_locator);
	}
	return c;
}

/* The placement policy changed since this cursor last ran: drop what it selected under the old one. */
static void
heapnd_cursor_policy_reset(HeapndCursor *c)
{
	if (c->recycled)
		c->cur = c->end;		/* give up the recycled / sparse range; its pages stay reusable */
	c->recycled = false;
	c->nlist = 0;
	c->li = 0;
	c->pend_len = 0;
	c->scan_covered = 0;
	c->next_scan = 0;
	c->backoff_us = 0;
	c->vac_sig = 0;
	c->est_blk = InvalidBlockNumber;
	c->admitted_blk = InvalidBlockNumber;
	c->policy_gen = heapnd_policy_gen;
	ST_INC(ST_CURSOR_POLICY_RESETS);
}

/* Free bytes on a page, as heap would see it. */
static Size
heapnd_page_free(Relation rel, BlockNumber blk)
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
 * Sweep the FSM for a run of heapnd_recycle_run_pages consecutive nearly empty
 * pages (and, if enabled, for individually sparse pages).  The FSM is only a hint
 * (inserts through the cursor do not update it), so every page is re-verified at
 * admission.  A run that is still open when the budget ends is remembered and
 * continued by the next sweep, and a full sparse list does not stop the search for
 * a contiguous run.
 */
static bool
heapnd_try_recycle(Relation rel, HeapndCursor *c, BlockNumber rel_blocks)
{
	/*
	 * Probe only blocks the FSM can describe.  VACUUM fills the FSM and records pg_class.relpages at
	 * the same time, so relpages bounds what it knows about; pages added since (including this
	 * backend's own extended ranges) are not in it.  Probing past the end of the FSM is not free:
	 * fsm_readbuf() re-checks the FSM file with an open()/lseek() on every such probe, which
	 * profiled at ~40% of a recycling COPY.
	 */
	BlockNumber nblocks = Min(rel_blocks, (BlockNumber) Max(rel->rd_rel->relpages, 0));
	uint32		want = (uint32) heapnd_recycle_run_pages;
	Size		thresh = heapnd_run_threshold();
	Size		sparse = (heapnd_reuse_min_free_pct > 0) ? heapnd_sparse_threshold() : 0;
	bool		runs = (heapnd_recycle_run_pages > 0) && nblocks >= want;
	BlockNumber pos;
	BlockNumber runstart = 0;
	uint32		runlen = 0;
	uint32		scanned = 0;
	uint32		limit;

	c->sweep_complete = true;	/* until a sweep ends early with part of the relation unexamined */
	if ((!runs && sparse == 0) || nblocks == 0)
		return false;

	c->nlist = 0;
	c->li = 0;

	/*
	 * Never vacuumed: no FSM fork, and probing it would cost a syscall per block.  smgrexists()
	 * closes and reopens the file, which profiled at a third of a recycling COPY's time when run for
	 * every sweep, so a positive answer is remembered (a rewrite or truncate changes the locator and
	 * resets the cursor).  A negative answer is rechecked, but only as often as sweeps are allowed.
	 */
	if (!c->fsm_known)
	{
		if (!smgrexists(RelationGetSmgr(rel), FSM_FORKNUM))
		{
			ST_INC(ST_SWEEPS_NO_FSM);
			return false;
		}
		c->fsm_known = true;
	}
	ST_INC(ST_SWEEPS);

	if (!c->scan_started)
	{
		/* spread backends over the table so they tend to pick different runs */
		c->scan_pos = (BlockNumber) (((uint64) MyProcPid * 2654435761U) % nblocks);
		c->scan_started = true;
	}
	pos = (c->scan_pos >= nblocks) ? 0 : c->scan_pos;

	/* continue an empty run that the previous sweep had not finished */
	if (runs && c->pend_len > 0 && c->pend_start + c->pend_len == pos)
	{
		runstart = c->pend_start;
		runlen = c->pend_len;
	}
	c->pend_len = 0;

	/*
	 * One full revolution plus enough extra to finish a run that straddles the starting position
	 * (a sweep starts at a pid-derived offset), bounded by the probe budget on big relations.
	 */
	limit = (nblocks + want < HEAPND_SCAN_BUDGET) ? nblocks + want : HEAPND_SCAN_BUDGET;

	while (scanned < limit)
	{
		Size		avail = GetRecordedFreeSpace(rel, pos);

		ST_INC(ST_FSM_PAGES_PROBED);
		if (runs && avail >= thresh &&
			!(runlen == 0 && heapnd_align_ranges && (pos & 1)))
		{
			/* with alignment on, runs begin on an even block, i.e. a 16 kB file offset */
			if (runlen == 0)
				runstart = pos;
			if (++runlen >= want)
			{
				c->cur = runstart;
				c->end = runstart + runlen;
				c->recycled = true;
				c->admit_min = thresh;
				c->nlist = 0;
				c->scan_pos = (c->end >= nblocks) ? 0 : c->end;
				c->scan_covered = 0;
				ST_INC(ST_RANGES_RECYCLED);
				ST_ADD(ST_PAGES_RECYCLED, runlen);
				return true;
			}
		}
		else
			runlen = 0;

		/* a full list stops collecting but not the search for a contiguous run */
		if (sparse > 0 && avail >= sparse && c->nlist < HEAPND_LIST_MAX && scanned < nblocks)
			c->list[c->nlist++] = pos;

		scanned++;
		pos++;
		if (pos >= nblocks)
		{
			pos = 0;
			runlen = 0;			/* a run cannot wrap around the end */
		}
		/* cursor state is only committed after the loop, so an error here leaves nothing half done */
		if ((scanned & 255) == 0)
			CHECK_FOR_INTERRUPTS();
	}
	c->scan_pos = pos;
	if (runs && runlen > 0)
	{
		c->pend_start = runstart;
		c->pend_len = runlen;
	}

	/*
	 * A sweep that ran out of probe budget before examining the whole relation has NOT shown that
	 * there is nothing to recycle; the next range acquisition continues from scan_pos with no
	 * backoff.  Only a full revolution without a result counts as fruitless.
	 */
	c->scan_covered += Min(scanned, nblocks);
	if (c->scan_covered >= nblocks)
	{
		c->scan_covered = 0;
		c->sweep_complete = true;
	}
	else
		c->sweep_complete = (c->nlist > 0);
	if (c->nlist == 0)
		ST_INC(ST_SWEEPS_FRUITLESS);
	return c->nlist > 0;		/* sparse pages found even though no run was */
}

/* Hand out the next sparse page from the last sweep as a one-page range. */
static bool
heapnd_next_sparse(HeapndCursor *c)
{
	if (c->li >= c->nlist)
		return false;
	c->cur = c->list[c->li++];
	c->end = c->cur + 1;
	c->recycled = true;
	c->admit_min = heapnd_sparse_threshold();
	ST_INC(ST_RANGES_SPARSE);
	ST_INC(ST_PAGES_RECYCLED);
	return true;
}

/*
 * Add pages for a new range.  ExtendBufferedRelBy() may return FEWER pages than asked for (it is
 * capped by this backend's pin allowance, which is only a few buffers on a small shared_buffers),
 * and each call takes the relation extension lock.  So take that lock once, loop until the range
 * is full, and release the buffers after every call to get the pin allowance back.  The pages are
 * then contiguous by construction: nobody else can extend meanwhile.
 *
 * Note for file extension: md.c only uses posix_fallocate() for extensions of MORE than 8 blocks
 * in one call, so the first ranges (2, 4, 8) and pin-limited pieces always take the zero-writing
 * path.  heapnd.extend_pages therefore also decides which I/O path extension takes.
 */
static bool
heapnd_extend_range(Relation rel, HeapndCursor *c, BlockNumber *nblocks)
{
	Buffer		bufs[HEAPND_MAX_EXTEND];
	uint32		want;
	uint32		total = 0;
	BlockNumber first = InvalidBlockNumber;
	bool		locked = !RELATION_IS_LOCAL(rel);
	TimestampTz now = GetCurrentTimestamp();

	if (heapnd_extend_pages <= 1)
		return false;

	/*
	 * Slow start: a cursor begins with a few pages and doubles each time it uses a range up, so a
	 * table touched only briefly (or evicted from the cursor array) strands a handful of pages,
	 * not heapnd.extend_pages.  A cursor that has been quiet for heapnd.idle_reset_ms starts over,
	 * so a pooled connection that once loaded millions of rows does not keep over-allocating.
	 */
	if (heapnd_idle_reset_ms > 0 && c->last_extend != 0 &&
		now - c->last_extend > (int64) heapnd_idle_reset_ms * 1000)
		c->extend_next = HEAPND_FIRST_EXTEND;
	c->last_extend = now;
	if (c->extend_next < HEAPND_FIRST_EXTEND)
		c->extend_next = HEAPND_FIRST_EXTEND;
	want = Min(c->extend_next, heapnd_extend_pages);
	c->extend_next = Min(c->extend_next * 2, heapnd_extend_pages);

	if (locked)
		LockRelationForExtension(rel, ExclusiveLock);

	/*
	 * Optional alignment: make the range END on a boundary of its own size (a power of two).  With
	 * the extension lock held the current length is exact, so the next range then starts aligned
	 * too.  Page n lives at byte offset n * BLCKSZ, so this puts ranges on 16 kB..256 kB file
	 * offsets.  No device benefit has been demonstrated, so it is off by default
	 * (heapnd.align_ranges).
	 */
	if (heapnd_align_ranges)
	{
		uint32		align = 1;
		BlockNumber cur_len = RelationGetNumberOfBlocks(rel);
		uint32		to_boundary;

		while ((align << 1) <= want)
			align <<= 1;
		to_boundary = align - (cur_len % align);
		/* avoid a uselessly tiny range, but never exceed the configured maximum:
		 * other backends (and heap's own extension) can leave the relation at any length */
		if (to_boundary < align / 2 && to_boundary + align <= (uint32) heapnd_extend_pages)
			to_boundary += align;
		want = Min(to_boundary, (uint32) heapnd_extend_pages);
	}

	while (total < want)
	{
		uint32		ask = Min(want - total, HEAPND_MAX_EXTEND);
		uint32		got = 0;
		uint32		i;
		BlockNumber b;

		b = ExtendBufferedRelBy(BMR_REL(rel), MAIN_FORKNUM, NULL,
								locked ? EB_SKIP_EXTENSION_LOCK : 0,
								ask, bufs, &got);
		for (i = 0; i < got; i++)
			ReleaseBuffer(bufs[i]);

		ST_INC(ST_EXTENSION_CALLS);
		if (got < ask)
			ST_INC(ST_EXTENSION_PARTIAL);
		if (got <= 1)
			ST_INC(ST_EXT_1);
		else if (got <= 8)
			ST_INC(ST_EXT_2_8);
		else if (got <= 16)
			ST_INC(ST_EXT_9_16);
		else if (got <= 32)
			ST_INC(ST_EXT_17_32);
		else
			ST_INC(ST_EXT_33_64);

		if (got == 0)
			break;
		if (total == 0)
			first = b;
		total += got;
	}

	if (locked)
		UnlockRelationForExtension(rel, ExclusiveLock);

	Assert(total <= (uint32) heapnd_extend_pages);	/* range-size cap */

	if (total == 0)
		return false;

	c->cur = first;
	c->end = first + total;
	c->recycled = false;
	*nblocks = first + total;
	ST_INC(ST_RANGES_EXTENDED);
	ST_ADD(ST_PAGES_EXTENDED, total);
	if (total > heapnd_st[ST_MAX_RANGE_PAGES])
		heapnd_st[ST_MAX_RANGE_PAGES] = total;
	return true;
}

/*
 * A heuristic for "VACUUM or ANALYZE may have run": it changes when pg_class statistics do.  That
 * is neither necessary (VACUUM can free space without changing these numbers) nor sufficient
 * (ANALYZE changes them without freeing anything), which is why the timer in heapnd_acquire_range()
 * is what actually bounds sweep cost.
 */
static uint64
heapnd_vacuum_signature(Relation rel)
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

/*
 * Get the cursor a new range.  Order: contiguous recycled run, then sparse pages, then (if
 * heapnd.fsm_fallback) heap's ordinary FSM placement, otherwise relation extension.  *fallback is
 * set when the caller should let heap consult its FSM for this insert.
 */
static bool
heapnd_acquire_range(Relation rel, HeapndCursor *c, BlockNumber *nblocks, bool *fallback)
{
	*fallback = false;

	if (heapnd_reuse_min_free_pct > 0 && heapnd_next_sparse(c))
		return true;

	if (heapnd_recycle_run_pages > 0 || heapnd_reuse_min_free_pct > 0)
	{
		uint64		sig = heapnd_vacuum_signature(rel);
		TimestampTz now = GetCurrentTimestamp();

		if (sig != c->vac_sig || now >= c->next_scan)
		{
			c->vac_sig = sig;
			if (heapnd_try_recycle(rel, c, *nblocks))
			{
				c->backoff_us = 0;
				c->next_scan = 0;	/* keep sweeping while it pays off */
				/* a whole run sets cur/end itself; otherwise start on the sparse list */
				if (c->nlist > 0 && c->li == 0)
					return heapnd_next_sparse(c);
				return true;
			}
			if (c->sweep_complete)
			{
				c->backoff_us = (c->backoff_us == 0) ? HEAPND_BACKOFF_MIN_US :
					Min(c->backoff_us * 2, HEAPND_BACKOFF_MAX_US);
				c->next_scan = now + c->backoff_us;
			}
			/* else: partial sweep; keep sweeping on the next acquisition, no backoff */
		}
	}

	if (heapnd_fsm_fallback)
	{
		*fallback = true;
		return false;
	}
	return heapnd_extend_range(rel, c, nblocks);
}

/*
 * Free space heap wants on a page for a tuple of "len" bytes, as RelationGetBufferForTuple()
 * computes it: len plus the fillfactor reserve, except that a tuple too big to leave the reserve on
 * an otherwise empty page just needs a nearly empty page.
 */
static inline Size
heapnd_need(Relation rel, Size len)
{
	Size		save = RelationGetTargetPageFreeSpace(rel, HEAP_DEFAULT_FILLFACTOR);
	Size		nearly_empty = MaxHeapTupleSize - (MaxHeapTuplesPerPage / 8 * sizeof(ItemIdData));

	if (len + save > nearly_empty)
		return Max(len, nearly_empty);
	return len + save;
}

/* The fillfactor reserve the bulk-piece budget must leave free (0 for tuples that ignore it). */
static inline Size
heapnd_reserve_for(Relation rel, Size len)
{
	Size		save = RelationGetTargetPageFreeSpace(rel, HEAP_DEFAULT_FILLFACTOR);
	Size		nearly_empty = MaxHeapTupleSize - (MaxHeapTuplesPerPage / 8 * sizeof(ItemIdData));

	return (len + save > nearly_empty) ? 0 : save;
}

/*
 * Point heap at the cursor's current page, advancing past pages that cannot take a tuple needing
 * "needed" bytes, and charge "consume" bytes to the page's running estimate.  Recycled and sparse
 * pages are admitted only if they still meet the policy that selected them (the FSM entry may be
 * stale), and that check happens once per page, when the cursor first reaches it.  Returns the
 * room the chosen page had, or 0 if no hint was set; then *fallback says whether heap should use
 * its own FSM (heapnd.fsm_fallback) or its tail policy.
 */
static Size
heapnd_prepare_target(Relation rel, Size needed, Size consume,
					 BlockNumber *requested, bool *fallback)
{
	HeapndCursor *c = heapnd_cursor(rel);
	int			guard;

	*requested = InvalidBlockNumber;
	*fallback = false;

	if (unlikely(c->policy_gen != heapnd_policy_gen))
		heapnd_cursor_policy_reset(c);

	if (unlikely(c->lxid != MyProc->vxid.lxid))
	{
		/* first use in this transaction: the table may have been truncated since */
		BlockNumber nb = RelationGetNumberOfBlocks(rel);

		if (nb < c->nblocks)
		{
			/* shorter than we remembered: drop everything that points past the new end */
			ST_INC(ST_CURSOR_SHRINKS);
			if (c->end > nb)
				c->end = nb;
			if (c->cur > c->end)
				c->cur = c->end;
			c->nlist = 0;
			c->li = 0;
			c->pend_len = 0;
			c->admitted_blk = InvalidBlockNumber;
			if (c->scan_pos >= nb)
				c->scan_pos = 0;
		}
		c->lxid = MyProc->vxid.lxid;
		c->nblocks = nb;
		c->est_blk = InvalidBlockNumber;
	}

	/* Try the existing range and then up to four newly acquired ranges. */
	for (guard = 0; guard <= 4; guard++)
	{
		while (c->cur < c->end && c->cur < c->nblocks)
		{
			Size		free;

			if (!(c->est_blk == c->cur && c->est_free >= needed))
			{
				free = heapnd_page_free(rel, c->cur);
				c->est_blk = c->cur;
				c->est_free = free;

				if (c->recycled && c->admitted_blk != c->cur)
				{
					/* first visit to a recycled/sparse page: the FSM may be stale */
					if (free < c->admit_min)
					{
						ST_INC(ST_STALE_FSM_ENTRIES);
						RecordPageWithFreeSpace(rel, c->cur, free);
						c->cur++;
						c->est_blk = InvalidBlockNumber;
						continue;
					}
					c->admitted_blk = c->cur;
				}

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
		if (guard == 4 || !heapnd_acquire_range(rel, c, &c->nblocks, fallback))
			break;
		c->est_blk = InvalidBlockNumber;
		c->admitted_blk = InvalidBlockNumber;
	}

	if (*fallback)
	{
		/*
		 * heapnd.fsm_fallback: behave exactly like heap.  Heap keeps its cached target block until the
		 * page is full and only then asks the FSM, so its cached target must be left alone.  (Clearing
		 * it made heap ask the FSM for EVERY tuple, which spreads rows over many pages: measured at 5x
		 * heap's write volume.)
		 */
		ST_INC(ST_FSM_FALLBACKS);
	}
	else
	{
		/*
		 * No page to offer.  Do not leave heap's previously cached target block in place: it would be
		 * used instead of heap's tail fallback.  An invalid target makes heap (with SKIP_FSM) pick the
		 * last page of the relation.
		 */
		RelationSetTargetBlock(rel, InvalidBlockNumber);
		ST_INC(ST_NO_HINT);
	}
	return 0;
}

/*
 * Record where tuples actually went versus where we asked for them to go.  A miss, or a wide tuple
 * whose stored size we only estimated, makes the next visit to the page re-read its real free
 * space instead of trusting the running estimate.
 */
static void
heapnd_note_rows(Relation rel, BlockNumber requested, int nrows, int nmatched, bool refresh)
{
	if (requested == InvalidBlockNumber)
		return;
	ST_INC(ST_PLACEMENT_REQUESTS);
	ST_ADD(ST_PLACEMENT_ROWS, nrows);
	ST_ADD(ST_ROWS_MATCHED, nmatched);
	ST_ADD(ST_ROWS_MISSED, nrows - nmatched);
	if (nmatched < nrows || refresh)
		heapnd_cursor(rel)->est_blk = InvalidBlockNumber;
}

/* Charge bytes actually placed by a bulk piece to the cursor's estimate. */
static void
heapnd_consume(Relation rel, Size bytes)
{
	HeapndCursor *c = heapnd_cursor(rel);

	c->est_free -= Min(bytes, c->est_free);
}

/*
 * Warm-up ("probation").  A page range is worth having only for a backend that keeps writing.  A
 * backend that inserts a row and exits (cron jobs, non-pooled clients) would otherwise strand a
 * fresh two-page range per connection: measured 600 pages for 300 one-row connections against 6 for
 * heap.  Until a cursor has placed heapnd.warmup_kb of tuples it therefore places them exactly as
 * heap would (shared pages, the free space map), and only then starts ranges.  An operation that is
 * itself at least that large (a COPY batch) starts ranges at once.  Returns true if the caller must
 * hand this operation to heap with the caller's own options.
 */
static bool
heapnd_probation(Relation rel, Size bytes)
{
	Size		limit = (Size) heapnd_warmup_kb * 1024;
	HeapndCursor *c;
	Size		units;

	if (limit == 0)
		return false;
	c = heapnd_cursor(rel);
	if (c->cur < c->end)
		return false;			/* a range is active: already warm */
	units = (bytes + 15) / 16;
	if (limit / 16 > PG_UINT16_MAX)
		limit = (Size) PG_UINT16_MAX * 16;
	if ((Size) c->warm_units * 16 >= limit)
		return false;
	if (bytes >= limit)
	{
		c->warm_units = (uint16) (limit / 16);
		return false;
	}
	c->warm_units = (uint16) Min((Size) c->warm_units + units, limit / 16);
	ST_INC(ST_PROBATION_OPS);
	return true;
}

/*
 * Bytes heap will want on a page for this tuple (before the fillfactor reserve).  The length is
 * capped at the TOAST threshold because TOAST usually brings a wide tuple under it, which is NOT
 * guaranteed: non-toastable columns keep it large, and compression can shrink it.  *wide reports
 * tuples above the threshold so the caller can refresh its estimate after the insert instead of
 * trusting it.
 */
static Size
heapnd_tuple_bytes(TupleTableSlot *slot, bool *wide)
{
	bool		shouldFree;
	HeapTuple	tup = ExecFetchSlotHeapTuple(slot, true, &shouldFree);
	Size		len = Min((Size) tup->t_len, (Size) TOAST_TUPLE_THRESHOLD);

	*wide = tup->t_len > TOAST_TUPLE_THRESHOLD;
	if (shouldFree)
		pfree(tup);
	return MAXALIGN(len);
}

static void
heapnd_tuple_insert(Relation relation, TupleTableSlot *slot, CommandId cid,
				   heapnd_options options, BulkInsertState bistate)
{
	/* with a BulkInsertState (CTAS, matviews) heap manages its own pages */
	BlockNumber requested = InvalidBlockNumber;
	bool		fallback = false;
	bool		wide = false;
	heapnd_options o = heapnd_insert_options(options);

	ST_INC(ST_INSERT_CALLS);
	if (bistate == NULL && heapnd_placement_active())
	{
		Size		bytes = heapnd_tuple_bytes(slot, &wide);

		if (heapnd_probation(relation, bytes + sizeof(ItemIdData)))
			o = options;		/* heap placement while the cursor warms up */
		else
		{
			heapnd_prepare_target(relation, heapnd_need(relation, bytes),
								 bytes + sizeof(ItemIdData), &requested, &fallback);
			if (fallback)
				o = options;
		}
	}

	heap_methods->tuple_insert(relation, slot, cid, o, bistate);

	if (requested != InvalidBlockNumber)
	{
		bool		hit = ItemPointerGetBlockNumber(&slot->tts_tid) == requested;

		heapnd_note_rows(relation, requested, 1, hit ? 1 : 0, wide);
	}
}

static void
heapnd_tuple_insert_speculative(Relation relation, TupleTableSlot *slot,
							   CommandId cid, heapnd_options options,
							   BulkInsertState bistate, uint32 specToken)
{
	BlockNumber requested = InvalidBlockNumber;
	bool		fallback = false;
	bool		wide = false;
	heapnd_options o = heapnd_insert_options(options);

	ST_INC(ST_INSERT_CALLS);
	if (bistate == NULL && heapnd_placement_active())
	{
		Size		bytes = heapnd_tuple_bytes(slot, &wide);

		if (heapnd_probation(relation, bytes + sizeof(ItemIdData)))
			o = options;		/* heap placement while the cursor warms up */
		else
		{
			heapnd_prepare_target(relation, heapnd_need(relation, bytes),
								 bytes + sizeof(ItemIdData), &requested, &fallback);
			if (fallback)
				o = options;
		}
	}

	heap_methods->tuple_insert_speculative(relation, slot, cid, o, bistate, specToken);

	if (requested != InvalidBlockNumber)
	{
		bool		hit = ItemPointerGetBlockNumber(&slot->tts_tid) == requested;

		heapnd_note_rows(relation, requested, 1, hit ? 1 : 0, wide);
	}
}

/*
 * Bulk insert.  heapnd.bulk_policy = range hands heap one page's worth of tuples at a time so that
 * each piece lands on the cursor's page (one WAL record per page); native and heap delegate the
 * whole batch to heap (native keeps SKIP_FSM, heap does not).
 */
static void
heapnd_multi_insert(Relation relation, TupleTableSlot **slots, int ntuples,
				   CommandId cid, heapnd_options options, BulkInsertState bistate)
{
	heapnd_options o = heapnd_insert_options(options);
	int			done = 0;

	ST_INC(ST_BULK_CALLS);

	if (ntuples <= 0 || !heapnd_placement_active() || heapnd_bulk_policy != HEAPND_BULK_RANGE)
	{
		if (heapnd_bulk_policy == HEAPND_BULK_HEAP)
			o = options;
		heap_methods->multi_insert(relation, slots, ntuples, cid, o, bistate);
		return;
	}

	if (heapnd_warmup_kb > 0 && ntuples > 0)
	{
		/* a batch too small to be worth a range goes to heap like a few single inserts would */
		Size		total = 0;
		int			i;

		for (i = 0; i < ntuples && total < (Size) heapnd_warmup_kb * 1024; i++)
		{
			bool		w;

			total += heapnd_tuple_bytes(slots[i], &w) + sizeof(ItemIdData);
		}
		if (heapnd_probation(relation, total))
		{
			heap_methods->multi_insert(relation, slots, ntuples, cid, options, bistate);
			return;
		}
	}

	while (done < ntuples)
	{
		bool		wide;
		Size		first = heapnd_tuple_bytes(slots[done], &wide);
		Size		reserve = heapnd_reserve_for(relation, first);
		BlockNumber requested;
		bool		fallback;
		Size		free = heapnd_prepare_target(relation, heapnd_need(relation, first), 0,
												&requested, &fallback);
		heapnd_options po = o;
		int			n = 1;
		bool		any_wide = wide;

		if (free > 0)
		{
			Size		budget = (free > reserve) ? free - reserve : 0;
			Size		used = first + sizeof(ItemIdData);

			while (done + n < ntuples)
			{
				bool		w;
				Size		nd = heapnd_tuple_bytes(slots[done + n], &w) + sizeof(ItemIdData);

				if (used + nd > budget)
					break;
				used += nd;
				any_wide |= w;
				n++;
			}
			heapnd_consume(relation, used);
		}
		else
		{
			n = ntuples - done;	/* no hint: let heap bulk-extend the rest */
			if (fallback)
				po = options;
		}

		/* heap prefers the BulkInsertState's current page over our hint */
		if (bistate != NULL)
			ReleaseBulkInsertStatePin(bistate);

		heap_methods->multi_insert(relation, slots + done, n, cid, po, bistate);

		if (requested != InvalidBlockNumber)
		{
			int			matched = 0;
			int			i;

			for (i = 0; i < n; i++)
				if (ItemPointerGetBlockNumber(&slots[done + i]->tts_tid) == requested)
					matched++;
			ST_INC(ST_BULK_PIECES);
			if (matched < n)
				ST_INC(ST_BULK_PIECES_SPLIT);
			heapnd_note_rows(relation, requested, n, matched, any_wide);
		}
		done += n;
	}
}

/*
 * heapam_index_build_range_scan() and heapam_index_validate_scan() call
 * heap_getnext() directly, and heap_getnext() refuses any relation whose
 * rd_tableam is not heap's own routine (an identity check, so a copy of the
 * routine would not pass either).  Both functions only read the table and
 * heapnd's page format is heap's, so they run with heap's routine installed.
 * The swap is undone on every exit path, including errors.  The only heapnd
 * behaviour lost during the window is insert placement, never correctness.
 */
static double
heapnd_index_build_range_scan(Relation table_rel, Relation index_rel,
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
heapnd_index_validate_scan(Relation table_rel, Relation index_rel,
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
 * TOAST tables of a heapnd table are ordinary heap tables: out-of-line values
 * are rewritten and deleted wholesale and benefit from space reuse.
 */
static Oid
heapnd_relation_toast_am(Relation rel)
{
	return HEAP_TABLE_AM_OID;
}

Datum
heapnd_tableam_handler(PG_FUNCTION_ARGS)
{
	if (!heapnd_methods_ready)
	{
		heap_methods = GetHeapamTableAmRoutine();
		memcpy(&heapnd_methods, heap_methods, sizeof(TableAmRoutine));

		heapnd_methods.tuple_insert = heapnd_tuple_insert;
		heapnd_methods.tuple_insert_speculative = heapnd_tuple_insert_speculative;
		heapnd_methods.multi_insert = heapnd_multi_insert;
		heapnd_methods.index_build_range_scan = heapnd_index_build_range_scan;
		heapnd_methods.index_validate_scan = heapnd_index_validate_scan;
		heapnd_methods.relation_toast_am = heapnd_relation_toast_am;

		heapnd_methods_ready = true;
	}

	PG_RETURN_POINTER(&heapnd_methods);
}

/*
 * Locks taken inside a subtransaction are released when it aborts, and with them the
 * protection that kept the relation from being truncated (VACUUM may then cut empty tail
 * pages).  The per-transaction block count cached in each cursor is therefore stale after a
 * ROLLBACK TO SAVEPOINT even though the top-level transaction id is unchanged, so forget it.
 */
static void
heapnd_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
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
	ST_INC(ST_CURSOR_SUBXACT_RESETS);
}

/* heapnd_stats(): this backend's placement counters as (name, value) rows. */
Datum
heapnd_stats_rows(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	int			i;

	InitMaterializedSRF(fcinfo, 0);
	for (i = 0; i < ST_COUNT; i++)
	{
		Datum		values[2];
		bool		nulls[2] = {false, false};

		values[0] = CStringGetTextDatum(heapnd_stat_names[i]);
		values[1] = Int64GetDatum((int64) heapnd_st[i]);
		tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, values, nulls);
	}
	return (Datum) 0;
}

/* heapnd_stats_reset(): zero this backend's counters (handy between benchmark runs). */
Datum
heapnd_stats_reset(PG_FUNCTION_ARGS)
{
	memset(heapnd_st, 0, sizeof(heapnd_st));
	PG_RETURN_VOID();
}

void
_PG_init(void)
{
	RegisterSubXactCallback(heapnd_subxact_callback, NULL);

	DefineCustomBoolVariable("heapnd.reuse_free_space",
							 "Use heap's free space map placement instead of heapnd's page ranges.",
							 "Off (default): inserts follow backend-local page ranges. "
							 "On: plain heap placement (fills holes anywhere).",
							 &heapnd_reuse_free_space,
							 false, PGC_USERSET, 0, NULL, heapnd_policy_assign_bool, NULL);

	DefineCustomIntVariable("heapnd.extend_pages",
							"Largest number of pages added per range by one relation extension.",
							"A new cursor starts with 2 and doubles up to this value; 1 disables ranges "
							"and extends one page at a time. Maximum 64. The extension takes the "
							"posix_fallocate path (where available) only above 8 pages.",
							&heapnd_extend_pages,
							32, 1, HEAPND_MAX_EXTEND,
							PGC_USERSET, 0, NULL, heapnd_policy_assign_int, NULL);

	DefineCustomIntVariable("heapnd.recycle_run_pages",
							"Minimum run of consecutive empty pages worth recycling.",
							"0 disables the search for recycled runs: heapnd then never goes looking "
							"for space VACUUM freed (inherited heap operations may still reuse it). "
							"Larger runs mean longer sequential rewrites but fewer reusable runs.",
							&heapnd_recycle_run_pages,
							32, 0, 4096,
							PGC_USERSET, 0, NULL, heapnd_policy_assign_int, NULL);

	DefineCustomIntVariable("heapnd.reuse_min_free_pct",
							"Also reuse scattered pages that are at least this percent empty (0 = never).",
							"A page is admitted when the cursor first reaches it and its real free "
							"space is at least this percent; it is then filled normally. This is an "
							"admission threshold, not a bound on the number of times a page is written. "
							"0 keeps heapnd to append and contiguous-run recycling; 70 is a starting "
							"point for tables with random deletes.",
							&heapnd_reuse_min_free_pct,
							0, 0, 100,
							PGC_USERSET, 0, NULL, heapnd_policy_assign_int, NULL);

	DefineCustomBoolVariable("heapnd.fsm_fallback",
							 "When no recycled run or sparse page is available, let heap use its free space map.",
							 "Off (default): extend the relation instead. On: trade some sequentiality "
							 "for space utilization; extension is then left to heap.",
							 &heapnd_fsm_fallback,
							 false, PGC_USERSET, 0, NULL, heapnd_policy_assign_bool, NULL);

	DefineCustomEnumVariable("heapnd.bulk_policy",
							 "How COPY and other bulk inserts are placed.",
							 "range: split batches into page-sized pieces that follow the cursor. "
							 "native: delegate to heap but still skip the free space map. "
							 "heap: delegate to heap with its normal free space map placement.",
							 &heapnd_bulk_policy,
							 HEAPND_BULK_RANGE,
							 heapnd_bulk_policy_options,
							 PGC_USERSET, 0, NULL, heapnd_policy_assign_int, NULL);

	DefineCustomBoolVariable("heapnd.align_ranges",
							 "End extended ranges, and start recycled runs, on power-of-two page boundaries.",
							 "Off by default: no device benefit has been demonstrated, and alignment makes "
							 "range sizes variable.",
							 &heapnd_align_ranges,
							 false, PGC_USERSET, 0, NULL, heapnd_policy_assign_bool, NULL);

	DefineCustomIntVariable("heapnd.idle_reset_ms",
							"Quiet time after which a cursor's range size starts over from the smallest.",
							"Measured between range extensions of one cursor; 0 disables.",
							&heapnd_idle_reset_ms,
							30000, 0, 3600000,
							PGC_USERSET, GUC_UNIT_MS, NULL, NULL, NULL);

	DefineCustomIntVariable("heapnd.warmup_kb",
							"Tuple volume a backend places like heap does before it starts using page ranges.",
							"A backend that inserts only a little (one row per connection, say) then shares "
							"heap's pages instead of stranding a fresh range per connection. 0 starts ranges "
							"on the first insert. A single insert or COPY batch at least this large starts "
							"them at once. Counted per backend and table, in 16-byte units, at most 1023 kB.",
							&heapnd_warmup_kb,
							64, 0, 1023,
							PGC_USERSET, GUC_UNIT_KB, NULL, NULL, NULL);

	DefineCustomIntVariable("heapnd.cursor_slots",
							"Number of heapnd tables a backend keeps a page range for.",
							"Writing to more tables than this in one session makes ranges thrash. "
							"Takes effect for new connections.",
							&heapnd_cursor_slots,
							64, 1, 256,
							PGC_BACKEND, 0, NULL, NULL, NULL);

	DefineCustomIntVariable("heapnd.counter_backlog_warn_rows",
							  "Fold warns when more than this many delta rows remain pending.",
							  "-1 disables (default). 0 or more: a counter fold that leaves more "
							  "than this many pending delta rows raises WARNING. Read by the SQL "
							  "counter functions via current_setting(); needs no restart and does "
							  "not affect placement policy.",
							  &heapnd_backlog_warn_rows,
							  -1, -1, INT_MAX,
							  PGC_USERSET, 0, NULL, NULL, NULL);

	MarkGUCPrefixReserved("heapnd");
}

/* -------------------------------------------------------------------------
 * heapnd_verify_heap(regclass) -- structural heap verification (plan-04
 * F15; qualification tool, not a production hot path).
 *
 * Returns one row per violation found; a single 'ok' row when clean.
 * Checks, per page: page-header bounds, line-pointer offsets/lengths/
 * states, tuple-header consistency (t_hoff/natts bounds; HeapND stamp
 * bits 0x1800 are tolerated), HOT-chain links that stay within the page
 * and are acyclic, and physical references within block/item bounds.
 * Directory/coordination state is core-internal and intentionally out of
 * scope here (plan-04: qualification tool, advisory).
 * -------------------------------------------------------------------------
 */
PG_FUNCTION_INFO_V1(heapnd_verify_heap);

typedef struct HeapndVerifyState
{
	List	   *tuples;
	TupleDesc	tupdesc;
	int			nvio;
} HeapndVerifyState;

static void
heapnd_violation(HeapndVerifyState *state, const char *component,
				 const char *object, const char *detail)
{
	Datum		values[4];
	bool		nulls[4] = {false, false, false, false};
	HeapTuple	tup;

	values[0] = CStringGetTextDatum(component);
	values[1] = CStringGetTextDatum(object);
	values[2] = CStringGetTextDatum("violation");
	values[3] = CStringGetTextDatum(detail);
	tup = heap_form_tuple(state->tupdesc, values, nulls);
	state->tuples = lappend(state->tuples, tup);
	state->nvio++;
}

Datum
heapnd_verify_heap(PG_FUNCTION_ARGS)
{
	FuncCallContext *funcctx;
	HeapndVerifyState *state;

	if (SRF_IS_FIRSTCALL())
	{
		MemoryContext oldcontext;
		Oid			relid;
		Relation	rel;
		BlockNumber nblocks;
		BlockNumber blkno;

		funcctx = SRF_FIRSTCALL_INIT();
		oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

		state = (HeapndVerifyState *) palloc(sizeof(HeapndVerifyState));
		state->tupdesc = CreateTemplateTupleDesc(4);
		TupleDescInitEntry(state->tupdesc, (AttrNumber) 1, "component",
						   TEXTOID, -1, 0);
		TupleDescInitEntry(state->tupdesc, (AttrNumber) 2, "object",
						   TEXTOID, -1, 0);
		TupleDescInitEntry(state->tupdesc, (AttrNumber) 3, "status",
						   TEXTOID, -1, 0);
		TupleDescInitEntry(state->tupdesc, (AttrNumber) 4, "detail",
						   TEXTOID, -1, 0);
		TupleDescFinalize(state->tupdesc);
		state->tupdesc = BlessTupleDesc(state->tupdesc);
		state->tuples = NIL;
		state->nvio = 0;

		relid = PG_GETARG_OID(0);
		rel = relation_open(relid, AccessShareLock);
		if (rel->rd_rel->relkind != RELKIND_RELATION &&
			rel->rd_rel->relkind != RELKIND_MATVIEW)
			ereport(ERROR,
					(errcode(ERRCODE_WRONG_OBJECT_TYPE),
					 errmsg("relation \"%s\" is not a table or materialized view",
							RelationGetRelationName(rel))));

		nblocks = RelationGetNumberOfBlocksInFork(rel, MAIN_FORKNUM);
		for (blkno = 0; blkno < nblocks; blkno++)
		{
			Buffer		buf;
			Page		page;
			OffsetNumber maxoff;
			OffsetNumber off;
			char		obj[64];

			buf = ReadBufferExtended(rel, MAIN_FORKNUM, blkno,
									 RBM_NORMAL, NULL);
			LockBuffer(buf, BUFFER_LOCK_SHARE);
			page = BufferGetPage(buf);
			maxoff = PageGetMaxOffsetNumber(page);
			snprintf(obj, sizeof(obj), "block %u", blkno);

			if (maxoff > MaxOffsetNumber)
				heapnd_violation(state, "page", obj,
								 "max offset number exceeds page capacity");

			for (off = FirstOffsetNumber; off <= maxoff; off++)
			{
				ItemId		itemid = PageGetItemId(page, off);
				Size		lp_off,
							lp_len;

				if (!ItemIdIsNormal(itemid))
					continue;	/* unused/redirect/dead lines are legal */

				lp_off = ItemIdGetOffset(itemid);
				lp_len = ItemIdGetLength(itemid);

				if (lp_len < sizeof(HeapTupleHeaderData) ||
					lp_len > BLCKSZ ||
					lp_off < SizeOfPageHeaderData ||
					lp_off + lp_len > BLCKSZ)
				{
					heapnd_violation(state, "line pointer", obj,
									 "offset/length out of page bounds");
					continue;
				}

				{
					HeapTupleHeader header = (HeapTupleHeader) PageGetItem(page, itemid);
					ItemPointerData *ctid = &header->t_ctid;

					if (header->t_hoff < sizeof(HeapTupleHeaderData) ||
						header->t_hoff > lp_len)
						heapnd_violation(state, "tuple", obj,
										 "t_hoff out of bounds");

					/* HOT-chain: links stay in-page, finite and acyclic */
					if (ItemPointerGetBlockNumber(ctid) == blkno &&
						ItemPointerGetOffsetNumber(ctid) != off)
					{
						OffsetNumber hop = off;
						OffsetNumber nxt = ItemPointerGetOffsetNumber(ctid);
						int			steps = 0;

						while (nxt != hop)
						{
							ItemId		hid;
							HeapTupleHeader hhdr;

							if (nxt < FirstOffsetNumber || nxt > maxoff)
							{
								heapnd_violation(state, "hot chain", obj,
												 "link points outside page");
								break;
							}
							if (++steps > maxoff)
							{
								heapnd_violation(state, "hot chain", obj,
												 "chain too long or cyclic");
								break;
							}
							hop = nxt;
							hid = PageGetItemId(page, hop);
							if (!ItemIdIsNormal(hid))
								break;	/* chain ends on dead/redirect line */
							hhdr = (HeapTupleHeader) PageGetItem(page, hid);
							if (ItemPointerGetBlockNumber(&hhdr->t_ctid) != blkno)
								break;	/* chain leaves the page */
							nxt = ItemPointerGetOffsetNumber(&hhdr->t_ctid);
						}
					}
				}
			}
			UnlockReleaseBuffer(buf);
		}

		if (state->nvio == 0)
		{
			Datum		values[4];
			bool		nulls[4] = {false, false, false, false};
			HeapTuple	tup;

			values[0] = CStringGetTextDatum("relation");
			values[1] = CStringGetTextDatum(RelationGetRelationName(rel));
			values[2] = CStringGetTextDatum("ok");
			values[3] = CStringGetTextDatum("all structural checks passed");
			tup = heap_form_tuple(state->tupdesc, values, nulls);
			state->tuples = lappend(state->tuples, tup);
			state->nvio = 1;
		}

		relation_close(rel, AccessShareLock);
		MemoryContextSwitchTo(oldcontext);
		funcctx->user_fctx = state;
		funcctx->max_calls = state->nvio;
	}

	funcctx = SRF_PERCALL_SETUP();
	state = (HeapndVerifyState *) funcctx->user_fctx;
	if (funcctx->call_cntr < funcctx->max_calls)
	{
		HeapTuple	tup;

		tup = (HeapTuple) list_nth(state->tuples, funcctx->call_cntr);
		SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tup));
	}
	else
		SRF_RETURN_DONE(funcctx);
}
