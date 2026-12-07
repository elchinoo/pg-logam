/*-------------------------------------------------------------------------
 *
 * heapnd_stamp.h
 *	  Two-bit tuple lineage stamps (HeapND hot/cold research prototype).
 *
 * The lineage stamp records how confidently a row is believed to be
 * "hot" (frequently updated).  It lives in t_infomask2 bits 0x1800,
 * verified unused by core heap in PG19 (htup_details.h: "bits 0x1800 are
 * available").  heap_prepare_insert() clears only HEAP2_XACT_MASK, so no
 * stock code path touches these bits; every writer in the prototype sets
 * them explicitly.
 *
 * Semantics (plan-04 section 4):
 *
 *	S_new = min(3, max(0, S_old - age/window) + 1)
 *
 * applied once per UPDATE, where S_old is the superseded tuple's stamp
 * and age is the distance of the superseded tuple's xmin behind the
 * cluster's allocation horizon in XIDs.  It is a recurring-update
 * detector, not a rate estimator.
 *
 * Stamp-zero for every new lineage is an explicit invariant: inserts
 * clear the bits unconditionally, and so do heap rewrites (VACUUM FULL /
 * CLUSTER / REPACK / ALTER ... rewrite).
 *
 * This is a research prototype wired into a core patch.  The constants
 * and helpers live in this header so that heapam.c, hio.c and
 * rewriteheap.c share one definition and a future extension-local fork
 * can lift them verbatim.
 *
 * src/include/access/heapnd_stamp.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef HEAPND_STAMP_H
#define HEAPND_STAMP_H

#include "access/htup_details.h"

#define HEAPND_STAMP_MASK	((uint16) 0x1800)
#define HEAPND_STAMP_SHIFT	11
#define HEAPND_STAMP_MAX		3

/* heapnd.stamp_mode values (kill switch, plan-04 section 4.4) */
#define HEAPND_STAMP_MODE_OFF			0	/* legacy: no writes, no reads */
#define HEAPND_STAMP_MODE_OBSERVATION	1	/* write stamps, never steer */
#define HEAPND_STAMP_MODE_FULL			2	/* write stamps and steer */

/* heapnd.decay_mode values (plan-04 section 4.1) */
#define HEAPND_DECAY_NONE	0
#define HEAPND_DECAY_XID		1
#define HEAPND_DECAY_ADAPTIVE	2	/* window in update-time (Phase 7.3) */

/*
 * heapnd.classifier values (plan-04 section 10.4): the reference classifier
 * is the future-knowing benchmark aid; "random" is the randomized control
 * (Reference C) with the same row-level hot budget and no future knowledge.
 */
#define HEAPND_CLASSIFIER_REFERENCE	0
#define HEAPND_CLASSIFIER_RANDOM	1

static inline uint8
heapnd_stamp_get(const HeapTupleHeaderData *hdr)
{
	return (uint8) ((hdr->t_infomask2 & HEAPND_STAMP_MASK) >> HEAPND_STAMP_SHIFT);
}

static inline void
heapnd_stamp_set(HeapTupleHeaderData *hdr, uint8 stamp)
{
	Assert(stamp <= HEAPND_STAMP_MAX);
	hdr->t_infomask2 = (uint16) ((hdr->t_infomask2 & ~HEAPND_STAMP_MASK) |
								 (((uint16) stamp << HEAPND_STAMP_SHIFT) & HEAPND_STAMP_MASK));
}

static inline void
heapnd_stamp_clear(HeapTupleHeaderData *hdr)
{
	hdr->t_infomask2 &= (uint16) ~HEAPND_STAMP_MASK;
}

#endif							/* HEAPND_STAMP_H */
