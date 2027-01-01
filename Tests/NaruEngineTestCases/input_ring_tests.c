/* Unit tests of the input safety logic (Sources/NaruEngine/input/naru_input.c): no network.
 * Run by Tests/NaruEngineTests (swift test --filter NaruEngineTests). */
#include <stdio.h>
#include <string.h>
#include <freerdp/input.h>
#include "naru_input.h"
#include "NaruEngineTestCases.h"

static int fails = 0, checks = 0;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

static naru_cmd key(uint32_t code, bool down) { return (naru_cmd){ .type = NARU_CMD_SCANCODE, .down = down, .code = code }; }
static naru_cmd move(uint16_t x) { return (naru_cmd){ .type = NARU_CMD_MOUSE, .flags = PTR_FLAGS_MOVE, .x = x, .y = 1 }; }
static naru_cmd btn(bool down) { return (naru_cmd){ .type = NARU_CMD_MOUSE, .flags = (uint16_t)(PTR_FLAGS_BUTTON1 | (down ? PTR_FLAGS_DOWN : 0)), .x = 5, .y = 6 }; }
static naru_cmd wheel(void) { return (naru_cmd){ .type = NARU_CMD_MOUSE, .flags = PTR_FLAGS_WHEEL | 0x78 }; }

static naru_cmd_queue q;
static void reset(void) { memset(&q, 0, sizeof(q)); }
static uint32_t count_type(bool (*p)(const naru_cmd*)) { uint32_t n = 0; for (uint32_t i = 0; i < q.count; i++) if (p(&q.ring[(q.head + i) % NARU_CMD_CAPACITY])) n++; return n; }
static bool is_mv(const naru_cmd* c) { return c->type == NARU_CMD_MOUSE && c->flags == PTR_FLAGS_MOVE; }

int naru_test_input_ring(int* out_checks)
{
	fails = 0; checks = 0;
	/* classification */
	naru_cmd c = key(0x1E, false); CHECK(naru_cmd_is_release(&c));
	c = key(0x1E, true); CHECK(!naru_cmd_is_release(&c));
	c = btn(false); CHECK(naru_cmd_is_release(&c));
	c = btn(true); CHECK(!naru_cmd_is_release(&c));
	c = wheel(); CHECK(!naru_cmd_is_release(&c));
	c = move(1); CHECK(!naru_cmd_is_release(&c));
	c = (naru_cmd){ .type = NARU_CMD_XMOUSE, .flags = PTR_XFLAGS_BUTTON1 }; CHECK(naru_cmd_is_release(&c));
	c = (naru_cmd){ .type = NARU_CMD_UNICODE, .flags = KBD_FLAGS_RELEASE, .code = 'a' }; CHECK(naru_cmd_is_release(&c));
	c = (naru_cmd){ .type = NARU_CMD_FOCUS }; CHECK(naru_cmd_is_release(&c));

	/* moves coalesce */
	reset();
	naru_cmd m1 = move(1), m2 = move(2);
	naru_ring_push(&q, &m1, 10); naru_ring_push(&q, &m2, 20);
	CHECK(q.count == 1 && q.ring[0].x == 2 && q.ring[0].queued_ms == 10);

	/* full of presses + moves: a release evicts a move first, then a press; never dropped */
	reset();
	for (uint32_t i = 0; i < NARU_CMD_CAPACITY; i++) { naru_cmd k = (i % 2) ? key(0x10 + (i % 40), true) : move((uint16_t)i); naru_ring_push(&q, &k, i); }
	CHECK(q.count == NARU_CMD_CAPACITY);
	uint32_t moves = count_type(is_mv);
	naru_cmd up = key(0x1E, false);
	CHECK(naru_ring_push(&q, &up, 9999));
	CHECK(q.count == NARU_CMD_CAPACITY && count_type(is_mv) == moves - 1 && q.evicted == 1);
	naru_cmd last = q.ring[(q.head + q.count - 1) % NARU_CMD_CAPACITY];
	CHECK(last.type == NARU_CMD_SCANCODE && !last.down);
	/* a move into a full ring is dropped */
	naru_cmd m3 = move(7); naru_ring_push(&q, &m3, 1); /* coalesces? last is a key: no */
	CHECK(q.dropped_total == 1);
	/* a press into a full ring evicts a move (moves first) */
	naru_cmd dn = key(0x20, true);
	uint64_t ev = q.evicted; naru_ring_push(&q, &dn, 1);
	CHECK(q.evicted == ev + 1 && count_type(is_mv) == moves - 2);

	/* full of presses only: a release evicts the oldest press; a press is dropped */
	reset();
	for (uint32_t i = 0; i < NARU_CMD_CAPACITY; i++) { naru_cmd k = key(0x10 + (i % 40), true); naru_ring_push(&q, &k, i); }
	naru_cmd p = key(0x30, true); CHECK(!naru_ring_push(&q, &p, 1)); CHECK(q.dropped_total == 1);
	naru_cmd r = btn(false); CHECK(naru_ring_push(&q, &r, 1)); CHECK(q.evicted == 1);
	CHECK(q.ring[q.head].code == 0x11); /* the oldest (0x10) went */

	/* full of releases only: the release sets resync instead */
	reset();
	for (uint32_t i = 0; i < NARU_CMD_CAPACITY; i++) { naru_cmd k = key(0x10 + (i % 40), false); naru_ring_push(&q, &k, i); }
	naru_cmd r2 = key(0x1E, false); naru_ring_push(&q, &r2, 1);
	CHECK(q.resync_wanted && q.dropped_total == 1);

	/* stress: random mix, 200k pushes with a slow consumer: no release is ever lost unless
	 * a resync is pending */
	reset();
	unsigned seed = 7; uint64_t rel_in = 0, rel_out = 0; naru_cmd out[64];
	for (int i = 0; i < 200000; i++)
	{
		seed = seed * 1103515245u + 12345u;
		naru_cmd k;
		switch ((seed >> 16) % 4) { case 0: k = move((uint16_t)i); break; case 1: k = key(0x10 + (seed % 50), true); break; case 2: k = key(0x10 + (seed % 50), false); break; default: k = btn((seed >> 3) & 1); }
		if (naru_cmd_is_release(&k)) rel_in++;
		naru_ring_push(&q, &k, (uint64_t)i);
		if (i % 97 == 0) { uint32_t n = naru_ring_pop(&q, out, 64, (uint64_t)i); for (uint32_t j = 0; j < n; j++) if (naru_cmd_is_release(&out[j])) rel_out++; }
	}
	for (;;) { uint32_t n = naru_ring_pop(&q, out, 64, 300000); if (!n) break; for (uint32_t j = 0; j < n; j++) if (naru_cmd_is_release(&out[j])) rel_out++; }
	CHECK(q.resync_wanted || rel_in == rel_out);
	printf("stress: releases in %llu out %llu, dropped %llu, evicted %llu, max wait %u, max count %u\n",
	       (unsigned long long)rel_in, (unsigned long long)rel_out, (unsigned long long)q.dropped_total,
	       (unsigned long long)q.evicted, q.wait_max_ms, q.max_count);

	/* sent state → releases */
	naru_input_sent* st = naru_input_sent_new();
	naru_cmd seq[] = { key(0x2A, true), key(0x1E, true), key(0x11D, true), btn(true),
	                   (naru_cmd){ .type = NARU_CMD_XMOUSE, .flags = PTR_XFLAGS_BUTTON2 | PTR_XFLAGS_DOWN, .x = 9, .y = 9 },
	                   (naru_cmd){ .type = NARU_CMD_UNICODE, .code = 0xAC00 }, key(0x1E, false) };
	for (size_t i = 0; i < sizeof(seq) / sizeof(seq[0]); i++) naru_input_sent_note(st, &seq[i]);
	CHECK(naru_input_sent_any_down(st));
	naru_cmd rel[NARU_INPUT_RELEASE_MAX];
	uint32_t n = naru_input_sent_releases(st, rel, NARU_INPUT_RELEASE_MAX);
	CHECK(n == 5); /* 0x2A up, 0x11D up, unicode up, button1 up, xbutton2 up (no focus sent yet) */
	for (uint32_t i = 0; i < n; i++) { CHECK(naru_cmd_is_release(&rel[i])); naru_input_sent_note(st, &rel[i]); }
	CHECK(!naru_input_sent_any_down(st));
	/* with a focus-in seen: the releases end with a focus-in carrying the lock state */
	naru_cmd f = { .type = NARU_CMD_FOCUS, .flags = 0x2 }; naru_input_sent_note(st, &f);
	naru_cmd d2 = key(0x1D, true); naru_input_sent_note(st, &d2);
	n = naru_input_sent_releases(st, rel, NARU_INPUT_RELEASE_MAX);
	CHECK(n == 2 && rel[1].type == NARU_CMD_FOCUS && rel[1].flags == 0x2);
	/* many keys held: more than one pass empties it */
	for (uint32_t k = 1; k < 200; k++) { naru_cmd d = key(k, true); naru_input_sent_note(st, &d); }
	int passes = 0;
	while (naru_input_sent_any_down(st) && passes < 32) { n = naru_input_sent_releases(st, rel, NARU_INPUT_RELEASE_MAX); for (uint32_t i = 0; i < n; i++) naru_input_sent_note(st, &rel[i]); passes++; }
	CHECK(!naru_input_sent_any_down(st) && passes == 4); printf("199 held keys released in %d pass(es)\n", passes);
	naru_input_sent_free(st);

	printf("%d checks, %d failures\n", checks, fails);
	*out_checks = checks;
	return fails;
}
