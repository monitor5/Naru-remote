/*
 * Reconnect-storm guard (the decision part of the protocol thread's reconnect loop).
 * A connection that dies again shortly after an auto-reconnect (typically another client
 * logging in to the same Windows account and both sides reconnecting, each kicking the other)
 * must not flap forever: back off, then give up. A link that died of the network is not a
 * storm: it never counts (liveness.md).
 */
#include "naru_reconnect_policy.h"

/* A reconnected session that dies within this time counts towards a reconnect storm. */
#define NARU_RECONNECT_MIN_LIFE_MS 10000
/* This many short-lived reconnects in a row end the session (reported as `unstable`). */
#define NARU_RECONNECT_STORM_LIMIT 4

naru_storm_verdict naru_storm_note(naru_storm_state* st, bool network_cause, bool reconnected_once,
                                   uint64_t life_ms)
{
	naru_storm_verdict v = { false, 0 };
	if (!network_cause && reconnected_once && life_ms < NARU_RECONNECT_MIN_LIFE_MS)
		st->short_lived++;
	else
		st->short_lived = 0;
	if (st->short_lived >= NARU_RECONNECT_STORM_LIMIT)
	{
		v.give_up = true;
		return v;
	}
	if (st->short_lived > 0)
	{
		/* 2 s, 4 s, 8 s … before trying again */
		uint32_t wait_ms = 2000u << (st->short_lived - 1);
		if (wait_ms > 15000u)
			wait_ms = 15000u;
		v.wait_ms = wait_ms;
	}
	return v;
}
