// SPDX-License-Identifier: GPL-2.0 OR BSD-3-Clause
// 802.11 A-MPDU receive reorder buffer (what mac80211 does before handing frames to the network stack).
// Without it, frames that arrive out of order or retransmitted reach TCP in the wrong order, which collapses
// throughput and inflates jitter on weak links. Generic over the frame pointer so it can be tested alone.
#ifndef RXREORDER_H
#define RXREORDER_H
#include <stdbool.h>
#include <stdint.h>

#define RXRO_SLOTS 64
#define RXRO_SEQ_MASK 0xfff

struct rxro {
	bool active;
	uint16_t head, size;			/* next sequence number due, window size (<= RXRO_SLOTS) */
	int stored;
	void *item[RXRO_SLOTS];
	uint64_t at[RXRO_SLOTS];		/* arrival time in ms */
};

typedef void (*rxro_fn)(void *item, void *ctx);
enum rxro_result { RXRO_PASS, RXRO_TAKEN, RXRO_DROP };	/* PASS: no session, deliver now. DROP: caller frees. */

static inline bool rxro_before(uint16_t a, uint16_t b) { return ((a - b) & RXRO_SEQ_MASK) >= 2048; }

static inline void rxro_start(struct rxro *r, uint16_t ssn, uint16_t size)
{
	r->active = true;
	r->head = ssn & RXRO_SEQ_MASK;
	r->size = size < 1 ? 1 : size > RXRO_SLOTS ? RXRO_SLOTS : size;
	r->stored = 0;
}

static inline void rxro_release_ready(struct rxro *r, rxro_fn fn, void *ctx)
{
	while (r->stored) {
		unsigned i = r->head % RXRO_SLOTS;
		if (!r->item[i]) break;
		void *it = r->item[i];
		r->item[i] = NULL;
		r->stored--;
		r->head = (r->head + 1) & RXRO_SEQ_MASK;
		fn(it, ctx);
	}
}

static inline enum rxro_result rxro_in(struct rxro *r, uint16_t sn, void *item, uint64_t now, rxro_fn fn, void *ctx)
{
	if (!r->active) return RXRO_PASS;
	sn &= RXRO_SEQ_MASK;
	if (rxro_before(sn, r->head)) return RXRO_DROP;		/* already passed: duplicate or very late */
	if (!rxro_before(sn, (r->head + r->size) & RXRO_SEQ_MASK)) {
		/* beyond the window: the sender moved on, give up on the frames we are still missing */
		uint16_t new_head = (sn - r->size + 1) & RXRO_SEQ_MASK;
		while (r->head != new_head) {
			unsigned i = r->head % RXRO_SLOTS;
			void *it = r->item[i];
			if (it) { r->item[i] = NULL; r->stored--; }
			r->head = (r->head + 1) & RXRO_SEQ_MASK;
			if (it) fn(it, ctx);
		}
		rxro_release_ready(r, fn, ctx);
	}
	if (sn == r->head) {
		r->head = (r->head + 1) & RXRO_SEQ_MASK;
		fn(item, ctx);
		rxro_release_ready(r, fn, ctx);
		return RXRO_TAKEN;
	}
	unsigned i = sn % RXRO_SLOTS;
	if (r->item[i]) return RXRO_DROP;			/* duplicate of a frame we hold */
	r->item[i] = item;
	r->at[i] = now;
	r->stored++;
	return RXRO_TAKEN;
}

/* Frames held longer than timeout_ms are released even though earlier ones never arrived. */
static inline void rxro_tick(struct rxro *r, uint64_t now, uint64_t timeout_ms, rxro_fn fn, void *ctx)
{
	while (r->active && r->stored) {
		unsigned k;
		for (k = 0; k < RXRO_SLOTS && !r->item[(r->head + k) % RXRO_SLOTS]; k++) ;
		if (k == RXRO_SLOTS) { r->stored = 0; break; }
		if (now - r->at[(r->head + k) % RXRO_SLOTS] < timeout_ms) break;
		r->head = (r->head + k) & RXRO_SEQ_MASK;
		rxro_release_ready(r, fn, ctx);
	}
}

/* Hand over (or free, depending on fn) everything still held, in sequence order, and end the session. */
static inline void rxro_stop(struct rxro *r, rxro_fn fn, void *ctx)
{
	for (unsigned k = 0; k < RXRO_SLOTS && r->stored; k++) {
		unsigned i = (r->head + k) % RXRO_SLOTS;
		if (r->item[i]) { void *it = r->item[i]; r->item[i] = NULL; r->stored--; fn(it, ctx); }
	}
	r->active = false;
	r->stored = 0;
}
#endif
