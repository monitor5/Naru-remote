/* Liveness verdict: the pure decision part of naru_liveness_tick (docs/handoff/liveness.md 3.2,
 * 3.3). Plain integers and flags in, thresholds, probe bookkeeping and the verdict out; no
 * globals, no clock, no FreeRDP types (a future Rust replacement point, architecture.md 2.3).
 * The caller (naru_liveness.c, protocol thread) gathers the evidence of life, applies the
 * outputs, sends the probe and shuts the sockets down. */
#ifndef NARU_LIVENESS_VERDICT_H
#define NARU_LIVENESS_VERDICT_H

#include <stdbool.h>
#include <stdint.h>

#include "NaruRDP.h" /* naru_liveness_state */

typedef struct
{
	uint64_t now_ms;
	uint64_t last_rx_ms;     /* last evidence of life */
	uint64_t accel_until_ms; /* fast thresholds until then (after a network event / wake) */
	uint32_t unacked_ms;     /* our data unacknowledged by the server's TCP this long, 0 = none */
	bool have_tcp_info;      /* the main socket's TCP_CONNECTION_INFO was read */
	uint32_t tcp_srtt_ms;    /* from it (only when have_tcp_info) */
	uint32_t tcp_rto_ms;     /* from it (only when have_tcp_info) */
	uint32_t autodetect_rtt_ms; /* the server's Network Characteristics RTT, 0 = none */
	uint32_t hb_period_s;    /* Heartbeat PDU period, 0 = the server sends none */
	bool hidden;             /* output suppressed (the window is hidden) */
	bool answers_shown;      /* a probe was answered in time with output on */
	bool answers_hidden;     /* … with output off */
	bool forced;             /* a probe was requested now (network event / wake) */
	/* probe state of the current silence (protocol thread) */
	uint64_t probe_sent_ms;  /* outstanding probe, 0 = none */
	uint64_t first_probe_ms; /* first probe of the current silence, 0 = none */
	uint32_t unanswered;     /* probes of this silence that timed out */
} naru_lv_inputs;

typedef enum
{
	NARU_LV_PROBE_NONE = 0,
	NARU_LV_PROBE_ANSWERED = 1,  /* the outstanding probe was answered (probe_rtt_ms) */
	NARU_LV_PROBE_TIMED_OUT = 2  /* the outstanding probe went unanswered */
} naru_lv_probe_event;

typedef enum
{
	NARU_LV_ALIVE = 0,
	NARU_LV_DEAD_UNACKNOWLEDGED = 1, /* (a) kernel: "unacknowledged" */
	NARU_LV_DEAD_PROBES = 2          /* (b) application: "probes unanswered" */
} naru_lv_verdict;

typedef struct
{
	/* thresholds of this tick */
	bool accel;
	uint64_t silence_ms;
	uint32_t probe_after_ms, probe_timeout_ms, dead_after_ms, kernel_dead_after_ms;
	/* probe bookkeeping */
	naru_lv_probe_event probe_event;
	uint32_t probe_rtt_ms;   /* NARU_LV_PROBE_ANSWERED: how long the answer took */
	bool mark_answers;       /* set answers_hidden (hidden) / answers_shown: answered in time */
	uint64_t probe_sent_ms;  /* the new probe state, before a probe this tick goes out */
	uint64_t first_probe_ms;
	uint32_t unanswered;
	bool send_probe;         /* send one now; if it goes out: probe_sent_ms = now, and
	                          * first_probe_ms = now when it is 0 */
	/* verdict */
	naru_lv_verdict verdict;
	naru_liveness_state state; /* NARU_LIVENESS_OK / QUIET / SUSPECT when alive */
} naru_lv_outputs;

void naru_liveness_verdict(const naru_lv_inputs* in, naru_lv_outputs* out);

#endif
