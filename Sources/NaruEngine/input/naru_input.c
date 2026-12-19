/*
 * Input safety (naru_input.h; liveness.md "Input safety").
 *
 * Before: the 2048-entry ring dropped the NEWEST event when full, so after a stall a key-up or
 * button-up could be lost (the key stays down on the remote); and input queued for a dead
 * connection was thrown away on reconnect without telling the new connection that the keys
 * and buttons were up. Now:
 *  - a full ring never loses a release: moves go first, then older presses;
 *  - the protocol thread remembers what the server was told is held (sent state) and, after a
 *    reconnect, a discard or an overflow, sends the releases for it (and a focus-in so the
 *    lock keys match) before any new input;
 *  - the sent state outlives the engine session: when the app replaces the session (quiet
 *    reconnect, display-mode switch, network retry), the new one inherits it and releases it
 *    once connected (naru_session_copy_held_input / naru_session_inherit_held_input).
 */
#include <stdlib.h>
#include <string.h>

#include <freerdp/input.h>

#include "naru_input.h"

#define BTN_MASK (PTR_FLAGS_BUTTON1 | PTR_FLAGS_BUTTON2 | PTR_FLAGS_BUTTON3)
#define XBTN_MASK (PTR_XFLAGS_BUTTON1 | PTR_XFLAGS_BUTTON2)
#define KEY_CODES 1024u /* scancode | KBDEXT (0x100) | KBDEXT1 (0x200) */

struct naru_input_sent
{
	uint8_t keys[KEY_CODES / 8];
	uint8_t unicode[65536 / 8];
	uint32_t keys_down, unicode_down;
	uint16_t buttons;  /* PTR_FLAGS_BUTTON1..3 held */
	uint16_t xbuttons; /* PTR_XFLAGS_BUTTON1..2 held */
	uint16_t x, y;     /* last pointer position sent */
	bool have_focus;
	uint16_t focus_flags; /* last lock-key state sent with a focus-in */
};

/* ---- classification ---------------------------------------------------------------------- */

static bool is_move(const naru_cmd* c)
{
	return c->type == NARU_CMD_MOUSE && c->flags == PTR_FLAGS_MOVE;
}

bool naru_cmd_is_release(const naru_cmd* c)
{
	switch (c->type)
	{
		case NARU_CMD_SCANCODE:
			return !c->down;
		case NARU_CMD_UNICODE:
			return (c->flags & KBD_FLAGS_RELEASE) != 0;
		case NARU_CMD_MOUSE:
			return (c->flags & BTN_MASK) && !(c->flags & PTR_FLAGS_DOWN) &&
			       !(c->flags & (PTR_FLAGS_WHEEL | PTR_FLAGS_HWHEEL));
		case NARU_CMD_XMOUSE:
			return (c->flags & XBTN_MASK) && !(c->flags & PTR_XFLAGS_DOWN);
		case NARU_CMD_FOCUS:
			return true;
		default:
			return false;
	}
}

/* ---- ring --------------------------------------------------------------------------------- */

static naru_cmd* at(naru_cmd_queue* q, uint32_t i)
{
	return &q->ring[(q->head + i) % NARU_CMD_CAPACITY];
}

/* removes entry i (0 = oldest), keeping the order of the rest */
static void remove_at(naru_cmd_queue* q, uint32_t i)
{
	for (uint32_t k = i; k + 1 < q->count; k++)
		*at(q, k) = *at(q, k + 1);
	q->count--;
}

static bool evict_first(naru_cmd_queue* q, bool (*pred)(const naru_cmd*))
{
	for (uint32_t i = 0; i < q->count; i++)
	{
		if (pred(at(q, i)))
		{
			remove_at(q, i);
			q->evicted++;
			return true;
		}
	}
	return false;
}

static bool is_not_release(const naru_cmd* c)
{
	return !naru_cmd_is_release(c);
}

bool naru_ring_push(naru_cmd_queue* q, const naru_cmd* in, uint64_t now_ms)
{
	naru_cmd c = *in;
	c.queued_ms = now_ms;
	if (is_move(&c) && q->count > 0)
	{
		naru_cmd* last = at(q, q->count - 1);
		if (is_move(last))
		{
			c.queued_ms = last->queued_ms; /* the wait counts from the first coalesced move */
			*last = c;
			return true;
		}
	}
	if (q->count == NARU_CMD_CAPACITY)
	{
		if (is_move(&c))
		{
			q->dropped++;
			q->dropped_total++;
			return false;
		}
		if (!evict_first(q, is_move))
		{
			if (!naru_cmd_is_release(&c))
			{
				/* a press with no room: dropping it holds nothing down */
				q->dropped++;
				q->dropped_total++;
				return false;
			}
			if (!evict_first(q, is_not_release))
			{
				/* the ring is all releases: this one is covered by a full resync */
				q->dropped++;
				q->dropped_total++;
				q->resync_wanted = true;
				return true;
			}
		}
	}
	*at(q, q->count) = c;
	q->count++;
	if (q->count > q->max_count)
		q->max_count = q->count;
	return true;
}

uint32_t naru_ring_pop(naru_cmd_queue* q, naru_cmd* out, uint32_t max, uint64_t now_ms)
{
	uint32_t n = 0;
	while (n < max && q->count > 0)
	{
		out[n] = q->ring[q->head];
		const uint64_t w = now_ms > out[n].queued_ms ? now_ms - out[n].queued_ms : 0;
		if (w > q->wait_max_ms)
			q->wait_max_ms = (uint32_t)(w > UINT32_MAX ? UINT32_MAX : w);
		q->head = (q->head + 1) % NARU_CMD_CAPACITY;
		q->count--;
		n++;
	}
	return n;
}

void naru_ring_discard(naru_cmd_queue* q)
{
	q->head = q->count = 0;
	q->resync_wanted = true;
}

/* ---- sent state ---------------------------------------------------------------------------- */

naru_input_sent* naru_input_sent_new(void)
{
	return calloc(1, sizeof(naru_input_sent));
}

void naru_input_sent_free(naru_input_sent* st)
{
	free(st);
}

static bool bit_get(const uint8_t* b, uint32_t i)
{
	return (b[i >> 3] >> (i & 7)) & 1;
}

static void bit_set(uint8_t* b, uint32_t i, bool v, uint32_t* count)
{
	const bool was = bit_get(b, i);
	if (v == was)
		return;
	if (v)
	{
		b[i >> 3] |= (uint8_t)(1u << (i & 7));
		(*count)++;
	}
	else
	{
		b[i >> 3] &= (uint8_t)~(1u << (i & 7));
		(*count)--;
	}
}

void naru_input_sent_note(naru_input_sent* st, const naru_cmd* c)
{
	if (!st || !c)
		return;
	switch (c->type)
	{
		case NARU_CMD_SCANCODE:
			if (c->code < KEY_CODES)
				bit_set(st->keys, c->code, c->down, &st->keys_down);
			break;
		case NARU_CMD_UNICODE:
			bit_set(st->unicode, c->code & 0xFFFF, !(c->flags & KBD_FLAGS_RELEASE), &st->unicode_down);
			break;
		case NARU_CMD_MOUSE:
			st->x = c->x;
			st->y = c->y;
			if ((c->flags & BTN_MASK) && !(c->flags & (PTR_FLAGS_WHEEL | PTR_FLAGS_HWHEEL)))
			{
				if (c->flags & PTR_FLAGS_DOWN)
					st->buttons |= (uint16_t)(c->flags & BTN_MASK);
				else
					st->buttons &= (uint16_t)~(c->flags & BTN_MASK);
			}
			break;
		case NARU_CMD_XMOUSE:
			st->x = c->x;
			st->y = c->y;
			if (c->flags & PTR_XFLAGS_DOWN)
				st->xbuttons |= (uint16_t)(c->flags & XBTN_MASK);
			else
				st->xbuttons &= (uint16_t)~(c->flags & XBTN_MASK);
			break;
		case NARU_CMD_FOCUS:
			/* only the lock-key state: a Synchronize does not release keys on every server */
			st->have_focus = true;
			st->focus_flags = c->flags;
			break;
		default:
			break;
	}
}

void naru_input_sent_inherit(naru_input_sent* dst, const naru_input_sent* src)
{
	if (!dst || !src || !naru_input_sent_any_down(src))
		return;
	for (uint32_t i = 0; i < KEY_CODES / 8; i++)
		dst->keys[i] |= src->keys[i];
	for (uint32_t i = 0; i < 65536 / 8; i++)
		dst->unicode[i] |= src->unicode[i];
	uint32_t keys = 0, uni = 0;
	for (uint32_t k = 0; k < KEY_CODES; k++)
		keys += bit_get(dst->keys, k);
	for (uint32_t u = 0; u < 65536; u++)
		uni += bit_get(dst->unicode, u);
	dst->keys_down = keys;
	dst->unicode_down = uni;
	if (src->buttons || src->xbuttons)
	{
		/* the buttons go up where the server last saw the pointer */
		dst->x = src->x;
		dst->y = src->y;
	}
	dst->buttons |= src->buttons;
	dst->xbuttons |= src->xbuttons;
	/* the lock-key state is not carried: the view sends a focus-in for the new connection */
}

bool naru_input_sent_any_down(const naru_input_sent* st)
{
	return st && (st->keys_down || st->unicode_down || st->buttons || st->xbuttons);
}

uint32_t naru_input_sent_releases(const naru_input_sent* st, naru_cmd* out, uint32_t max)
{
	uint32_t n = 0;
	if (!st || !out || max == 0)
		return 0;
	const uint32_t room = max - 1; /* keep one for the focus-in */
	for (uint32_t k = 0; k < KEY_CODES && st->keys_down && n < room; k++)
	{
		if (bit_get(st->keys, k))
			out[n++] = (naru_cmd){ .type = NARU_CMD_SCANCODE, .down = false, .code = k };
	}
	for (uint32_t u = 0; u < 65536 && st->unicode_down && n < room; u++)
	{
		if (bit_get(st->unicode, u))
			out[n++] = (naru_cmd){ .type = NARU_CMD_UNICODE, .flags = KBD_FLAGS_RELEASE, .code = u };
	}
	static const uint16_t btn[] = { PTR_FLAGS_BUTTON1, PTR_FLAGS_BUTTON2, PTR_FLAGS_BUTTON3 };
	for (size_t i = 0; i < sizeof(btn) / sizeof(btn[0]) && n < room; i++)
	{
		if (st->buttons & btn[i])
			out[n++] = (naru_cmd){ .type = NARU_CMD_MOUSE, .flags = btn[i], .x = st->x, .y = st->y };
	}
	static const uint16_t xbtn[] = { PTR_XFLAGS_BUTTON1, PTR_XFLAGS_BUTTON2 };
	for (size_t i = 0; i < sizeof(xbtn) / sizeof(xbtn[0]) && n < room; i++)
	{
		if (st->xbuttons & xbtn[i])
			out[n++] = (naru_cmd){ .type = NARU_CMD_XMOUSE, .flags = xbtn[i], .x = st->x, .y = st->y };
	}
	if (st->have_focus)
		out[n++] = (naru_cmd){ .type = NARU_CMD_FOCUS, .flags = st->focus_flags };
	return n;
}

void naru_input_fill_stats(naru_cmd_queue* q, naru_stats* out)
{
	pthread_mutex_lock(&q->lock);
	out->input_queue_len = q->count;
	out->input_queue_max = q->max_count;
	out->input_wait_max_ms = q->wait_max_ms;
	out->input_dropped = q->dropped_total;
	out->input_evicted = q->evicted;
	out->input_resyncs = q->resyncs;
	pthread_mutex_unlock(&q->lock);
}
