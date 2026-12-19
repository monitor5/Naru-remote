/* Unit tests of the reconnect-storm guard (Sources/NaruEngine/session/naru_reconnect_policy.c),
 * pinning the behaviour it had inside naru_thread_main: 10 s minimum life, 4 in a row give up,
 * back-off 2 / 4 / 8 s, network causes never count. Run by Tests/NaruEngineTests. */
#include <stdio.h>
#include "naru_reconnect_policy.h"
#include "NaruEngineTestCases.h"

static int fails = 0, checks = 0;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

typedef struct
{
	bool network_cause, reconnected_once;
	uint64_t life_ms;
	/* expected */
	bool give_up;
	uint32_t wait_ms, short_lived;
} step;

static void run(const char* name, const step* steps, int n)
{
	naru_storm_state st = { 0 };
	for (int i = 0; i < n; i++)
	{
		const step* p = &steps[i];
		const naru_storm_verdict v = naru_storm_note(&st, p->network_cause, p->reconnected_once, p->life_ms);
		checks++;
		if (v.give_up != p->give_up || v.wait_ms != p->wait_ms || st.short_lived != p->short_lived)
		{
			fails++;
			printf("FAIL %s step %d: give_up=%d wait=%u short=%u, expected %d %u %u\n", name, i,
			       v.give_up, v.wait_ms, st.short_lived, p->give_up, p->wait_ms, p->short_lived);
		}
	}
}

int naru_test_reconnect_policy(int* out_checks)
{
	fails = 0; checks = 0;

	/* the first connection (not from an auto-reconnect) never counts, however short */
	const step first[] = { { false, false, 0, false, 0, 0 }, { false, false, 500, false, 0, 0 } };
	run("first", first, 2);

	/* a storm: short-lived reconnects back off 2, 4, 8 s, the fourth gives up */
	const step storm[] = {
		{ false, true, 1000, false, 2000, 1 },
		{ false, true, 9999, false, 4000, 2 },
		{ false, true, 0, false, 8000, 3 },
		{ false, true, 5000, true, 0, 4 },
	};
	run("storm", storm, 4);

	/* 10 s is not short-lived (strictly less than counts), and it resets the run */
	const step edge[] = {
		{ false, true, 9999, false, 2000, 1 },
		{ false, true, 10000, false, 0, 0 },
		{ false, true, 9999, false, 2000, 1 },
		{ false, true, 60000, false, 0, 0 },
	};
	run("edge", edge, 4);

	/* a network cause never counts and resets the run, even right after a reconnect */
	const step net[] = {
		{ false, true, 100, false, 2000, 1 },
		{ false, true, 100, false, 4000, 2 },
		{ true, true, 100, false, 0, 0 },
		{ false, true, 100, false, 2000, 1 },
		{ true, false, 0, false, 0, 0 },
	};
	run("network", net, 5);

	/* a long-lived connection between short ones starts the count again: no give-up */
	const step reset[] = {
		{ false, true, 1, false, 2000, 1 }, { false, true, 1, false, 4000, 2 },
		{ false, true, 1, false, 8000, 3 }, { false, true, 20000, false, 0, 0 },
		{ false, true, 1, false, 2000, 1 }, { false, true, 1, false, 4000, 2 },
		{ false, true, 1, false, 8000, 3 }, { false, true, 1, true, 0, 4 },
	};
	run("reset", reset, 8);

	/* a huge life (tick wrap is not possible, but the type is unsigned) is not short-lived */
	const step big[] = { { false, true, UINT64_MAX, false, 0, 0 } };
	run("big", big, 1);

	*out_checks = checks;
	return fails;
}
