/* Input safety: the command ring's overflow policy and the "sent state" (which keys and
 * buttons the server believes are down), so a stall, an overflow or a reconnect can never leave
 * a key or button held on the remote. Pure logic: no FreeRDP calls, no I/O — unit-tested by
 * build/liveness/input-test (liveness.md, "Input safety"). Private to NaruEngine. */
#ifndef NARU_INPUT_H
#define NARU_INPUT_H

#include <stdbool.h>
#include <stdint.h>

#include "naru_internal.h"

/* ---- ring (caller holds q->lock) ---- */

/* Queues c (moves coalesce with a trailing move). When the ring is full: a move is dropped; any
 * other event first evicts the oldest queued move, then (for a release) the oldest press. A
 * press that finds no room is dropped (harmless: nothing is held). A release that finds no
 * room at all sets resync_wanted (releases for everything held go out before new input).
 * Returns true if the ring changed (wake the protocol thread). */
bool naru_ring_push(naru_cmd_queue* q, const naru_cmd* c, uint64_t now_ms);

/* Takes up to max entries, oldest first; records the longest wait. */
uint32_t naru_ring_pop(naru_cmd_queue* q, naru_cmd* out, uint32_t max, uint64_t now_ms);

/* Forgets queued input (the connection it was meant for is gone) and asks for a resync. */
void naru_ring_discard(naru_cmd_queue* q);

/* A release: key up, Unicode key up, mouse / extended button up, focus-in (sync). */
bool naru_cmd_is_release(const naru_cmd* c);

/* ---- sent state (protocol thread) ---- */

typedef struct naru_input_sent naru_input_sent;

naru_input_sent* naru_input_sent_new(void);
void naru_input_sent_free(naru_input_sent* st);

/* As c goes out on the wire. naru_cmd_drain notes a batch under q->lock before it sends it,
 * so a copy taken under the lock (naru_session_copy_held_input) never misses a press that may
 * reach the server. */
void naru_input_sent_note(naru_input_sent* st, const naru_cmd* c);

/* dst also believes everything src holds is down (keys, Unicode keys, buttons at src's last
 * pointer position); the focus / lock-key state is not carried. A new engine session takes
 * over the old one's holds this way (naru_session_inherit_held_input). */
void naru_input_sent_inherit(naru_input_sent* dst, const naru_input_sent* src);

/* Anything held? */
bool naru_input_sent_any_down(const naru_input_sent* st);

/* Fills out[] with the releases for everything the server believes is held (key ups, Unicode
 * key ups, button ups at the last pointer position), then — if any focus/lock state was ever
 * sent — one focus-in with the last lock-key state, so the lock keys match. Returns the count
 * (out must hold at least NARU_INPUT_RELEASE_MAX entries). The caller sends them and notes
 * each with naru_input_sent_note, which clears the state. */
#define NARU_INPUT_RELEASE_MAX 64u
uint32_t naru_input_sent_releases(const naru_input_sent* st, naru_cmd* out, uint32_t max);

/* naru_session_get_stats: the input_* fields (takes q->lock). */
void naru_input_fill_stats(naru_cmd_queue* q, naru_stats* out);

#endif /* NARU_INPUT_H */
