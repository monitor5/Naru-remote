/* Link liveness: dead-link detection, per-attempt connect deadlines, our own reconnect loop
 * and network / sleep hints. Private to the NaruEngine target. Design and measurements:
 * docs/handoff/liveness.md. Every hook below is marked "liveness" where it is called. */
#ifndef NARU_LIVENESS_H
#define NARU_LIVENESS_H

#include <stdbool.h>
#include <stdint.h>

#include <freerdp/freerdp.h>

#include "NaruRDP.h"

typedef struct naru_liveness naru_liveness;

/* (public: naru_liveness_is_enabled() in NaruRDP.h — OFF by default, NARU_LIVENESS=1 / the
 * NaruLiveness user default turns it on; off = the engine behaves exactly as before.) */

/* naru_session_new / naru_session_free. destroy stops the watchdog thread (joins it); call it
 * after the protocol thread was joined and before the FreeRDP context is freed. */
bool naru_liveness_init(naru_session* s);
void naru_liveness_destroy(naru_session* s);

/* naru_session_connect, before the protocol thread starts: starts the watchdog thread. */
void naru_liveness_start(naru_session* s);

/* PreConnect (protocol thread): transport I/O wrappers, Heartbeat callback, socket options. */
void naru_liveness_pre_connect(naru_session* s);

/* Around every freerdp_connect / freerdp_reconnect (protocol thread): arms / disarms the
 * attempt deadline. end returns true if the attempt was aborted by its deadline. */
void naru_liveness_attempt_begin(naru_session* s, bool reconnect);
bool naru_liveness_attempt_end(naru_session* s);

/* Around the certificate / credential prompts (protocol thread): no deadline while the user
 * decides. */
void naru_liveness_prompt(naru_session* s, bool active);

/* The first connect failed: true when it should go on as a reconnect (deadline abort, or the
 * server answered TCP and the handshake then died of the network). Refused / unreachable
 * hosts, credentials, certificates and protocol errors return false (shown to the user). */
bool naru_liveness_first_connect_lost(naru_session* s, bool timed_out);

/* Protocol thread: the connection is (again) up; resets the silence tracking. */
void naru_liveness_connected(naru_session* s);

/* Protocol thread, after every wake-up of the main loop while connected. Returns true when the
 * link was declared dead: the transport sockets are shut down already (no graceful close can
 * block on them) and the caller goes straight to reconnecting. */
bool naru_liveness_tick(naru_session* s);

/* How long the main loop may sleep before the next tick. */
uint32_t naru_liveness_wait_ms(naru_session* s);

/* The link died because of the network (liveness verdict, recent network event or a timed out
 * attempt) rather than the server closing it: not a "reconnect storm". */
bool naru_liveness_network_cause(naru_session* s);

/* Our reconnect loop (replaces client_auto_reconnect_ex). Returns true when connected again.
 * *network_failure: gave up because the server could not be reached. */
bool naru_liveness_reconnect(naru_session* s, bool* network_failure);

/* naru_session_get_stats: fills the liveness fields of a snapshot. */
void naru_liveness_fill_stats(naru_session* s, naru_stats* out);

#endif /* NARU_LIVENESS_H */
