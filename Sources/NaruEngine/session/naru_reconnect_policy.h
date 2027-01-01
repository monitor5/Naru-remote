/* Reconnect-storm guard: the pure decision (no globals, no FreeRDP types; a future Rust
 * replacement point, architecture.md 2.3 / 4.1). Called by the protocol thread (naru_thread.c)
 * each time the link is lost while connected. */
#ifndef NARU_RECONNECT_POLICY_H
#define NARU_RECONNECT_POLICY_H

#include <stdbool.h>
#include <stdint.h>

/* Owned by the caller; zero-initialised at the start of a session. */
typedef struct
{
	uint32_t short_lived; /* short-lived reconnects in a row */
} naru_storm_state;

typedef struct
{
	bool give_up;     /* end the session, reported as `unstable` */
	uint32_t wait_ms; /* back off this long before reconnecting, 0 = reconnect now */
} naru_storm_verdict;

/* One lost link. network_cause: the link died of the network (liveness verdict, attempt
 * deadline, network event), which never counts. reconnected_once: this connection came from an
 * auto-reconnect. life_ms: how long it had been connected. */
naru_storm_verdict naru_storm_note(naru_storm_state* st, bool network_cause, bool reconnected_once,
                                   uint64_t life_ms);

#endif
