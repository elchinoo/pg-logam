/*-------------------------------------------------------------------------
 *
 * hio.h
 *	  POSTGRES heap access method input/output definitions.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/access/hio.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef HIO_H
#define HIO_H

#include "access/htup.h"
#include "storage/buf.h"
#include "utils/relcache.h"

/*
 * state for bulk inserts --- private to heapam.c and hio.c
 *
 * If current_buf isn't InvalidBuffer, then we are holding an extra pin
 * on that buffer.
 *
 * "typedef struct BulkInsertStateData *BulkInsertState" is in heapam.h
 */
typedef struct BulkInsertStateData
{
	BufferAccessStrategy strategy;	/* our BULKWRITE strategy object */
	Buffer		current_buf;	/* current insertion target page */

	/*
	 * State for bulk extensions.
	 *
	 * last_free..next_free are further pages that were unused at the time of
	 * the last extension. They might be in use by the time we use them
	 * though, so rechecks are needed.
	 *
	 * XXX: Eventually these should probably live in RelationData instead,
	 * alongside targetblock.
	 *
	 * already_extended_by is the number of pages that this bulk inserted
	 * extended by. If we already extended by a significant number of pages,
	 * we can be more aggressive about extending going forward.
	 */
	BlockNumber next_free;
	BlockNumber last_free;
	uint32		already_extended_by;
} BulkInsertStateData;


extern void RelationPutHeapTuple(Relation relation, Buffer buffer,
								 HeapTuple tuple, bool token);
extern Buffer RelationGetBufferForTuple(Relation relation, Size len,
										Buffer otherBuffer, uint32 options,
										BulkInsertStateData *bistate,
										Buffer *vmbuffer, Buffer *vmbuffer_other,
										int num_pages);
extern Buffer RelationGetBufferForTupleClass(Relation relation, Size len,
										   Buffer otherBuffer, uint32 options,
										   Buffer *vmbuffer, Buffer *vmbuffer_other,
										   int num_pages, int oclass);
extern int heapnd_class_savefreespace(int oclass);
extern bool heapnd_enabled;
extern int heapnd_classifier;
extern int heapnd_hot_lo;
extern int heapnd_hot_threshold;
extern int heapnd_random_rows;
extern int heapnd_hot_fillfactor;
extern int heapnd_cold_fillfactor;
extern int heapnd_batch_pages;
extern int heapnd_ttl_buckets;
extern int	heapnd_stamp_mode;
extern int	heapnd_stamp_hot_threshold;
extern int	heapnd_decay_mode;
extern int	heapnd_decay_window;

#endif							/* HIO_H */
