/*
 * Link liveness (build/handoff/liveness.md).
 *
 * 1. Dead-link detection while connected (protocol thread, naru_liveness_tick):
 *    - "rx": anything from the server — decrypted bytes read by the transport (ReadBytes wrapper,
 *      counts partial PDUs, so a big frame trickling in over a slow link is life), the kernel's
 *      received byte count of the main socket, and the UDP tunnel's byte counter (patch 0003).
 *    - When the server has been silent for `probe_after`, a probe goes out: a 1x1 Refresh Rect.
 *      It is a round trip at two levels: the server's TCP must acknowledge it (seen through
 *      TCP_CONNECTION_INFO: our send buffer drains / new data leaves), and a server that
 *      answers Refresh Rect sends a little picture back.
 *    - Dead when (a) our data has stayed unacknowledged by the server's TCP for
 *      `kernel_dead_after` (a real path loss: Wi-Fi gone, NAT mapping gone, route changed), or
 *      (b) the server is known to answer probes on this connection (or sends Heartbeat PDUs)
 *      and two probes in a row went unanswered while it stayed silent for `dead_after`
 *      (server or middlebox swallowing the stream). A static screen on a server that never
 *      answers probes is never declared dead by (b): only the TCP evidence (a) counts there.
 *    - On "dead" the transport sockets are shut down here (shutdown(2), never close: FreeRDP
 *      still owns the descriptors) so nothing — TLS close_notify, the MCS disconnect PDU, a
 *      blocked read — can hang on a blackholed path, and the caller reconnects at once.
 * 2. Attempt deadlines (watchdog thread): every connect / reconnect attempt has stage limits
 *    (TCP, TLS, NLA, RDP) and a total limit; a stuck attempt gets its sockets shut down, then
 *    (if still stuck) freerdp_abort_connect_context. Our reconnect loop tells such a timeout
 *    from a user cancel (s->user_abort) and goes on.
 * 3. Our reconnect loop: back-off 0.5, 0.5, 2, 2, 2, 5 … 10 s; paused while the app says the
 *    network is down (no attempt used up, never gives up then); next attempt at once on a
 *    network change / wake; gives up only after the profile's attempt count AND 10 min of
 *    failing with the network up.
 */
#include <errno.h>
#include <stdarg.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

#include <CoreFoundation/CoreFoundation.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

#include <freerdp/freerdp.h>
#include <freerdp/error.h>
#include <freerdp/heartbeat.h>
#include <freerdp/multitransport.h>
#include <freerdp/autodetect.h>
#include <freerdp/transport_io.h>

#include "naru_internal.h"
#include "naru_liveness.h"

#define TAG "com.naru.liveness"

/* ---- tunables (ms) ---------------------------------------------------------------------- */
#define LV_TICK_MS 250u
#define LV_PROBE_AFTER_MS 3000u      /* silence before the first probe */
#define LV_DEAD_MIN_MS 8000u         /* app verdict never before this much silence */
#define LV_ACCEL_MS 15000u           /* fast thresholds this long after a network event */
#define LV_TCP_CONNECT_MS 8000u      /* FreeRDP's TcpConnectTimeout for our attempts */
#define LV_RXT_DROP_S 12             /* kernel: drop after this long of unacked retransmits */
#define LV_STAGE_TCP_MS 10000u       /* DNS + TCP connect */
#define LV_STAGE_TLS_MS 8000u
#define LV_STAGE_NLA_MS 10000u
#define LV_STAGE_RDP_MS 15000u       /* MCS … capabilities … finalization */
#define LV_ATTEMPT_MS 20000u         /* whole attempt */
#define LV_ABORT_GRACE_MS 1500u      /* after the shutdown, before freerdp_abort_connect_context */
#define LV_GIVEUP_MS (10u * 60u * 1000u)
#define LV_NET_CAUSE_MS 20000u
#define LV_MAX_FDS 4

enum
{
	STAGE_NONE = 0,
	STAGE_TCP,
	STAGE_TLS,
	STAGE_NLA,
	STAGE_RDP
};

typedef struct
{
	int fd;
	struct sockaddr_storage local, peer;
	socklen_t local_len, peer_len;
} lv_fd;

struct naru_liveness
{
	naru_session* s;

	/* watchdog thread */
	pthread_mutex_t lock; /* guards fds, nfds, stop, last_death */
	pthread_mutex_t attempt_lock; /* attempt_active transitions vs. the watchdog's abort */
	pthread_cond_t cond;
	pthread_t thread;
	bool thread_started;
	bool stop;

	/* transport sockets FreeRDP opened through our TCPConnect wrapper (guarded by lock) */
	lv_fd fds[LV_MAX_FDS];
	int nfds;

	/* original transport I/O (copied once in pre_connect) */
	rdpTransportIo orig;
	bool io_installed;

	HANDLE poke; /* manual reset: a network event for the reconnect loop's waits */

	/* any thread */
	_Atomic uint64_t last_rx_ms;
	_Atomic uint64_t rx_bytes;
	_Atomic int state; /* naru_liveness_state */
	_Atomic int net;   /* 0 unknown, 1 up, 2 down */
	_Atomic uint64_t accel_until_ms;
	_Atomic uint64_t last_net_event_ms;
	atomic_bool force_probe;
	_Atomic uint32_t hb_period_s, hb_count1, hb_count2, heartbeats;
	_Atomic uint64_t last_hb_ms;
	_Atomic uint32_t deaths;
	_Atomic uint64_t dead_at_ms; /* last verdict, 0 = none since the last connect */
	char last_death[32];         /* guarded by lock */
	_Atomic uint32_t probe_rtt_ms, probes_sent, probes_answered;
	atomic_bool answers_shown, answers_hidden; /* a probe was answered (output on / off) */
	_Atomic uint32_t tcp_rtt_ms, tcp_rto_ms, unacked_ms, dead_after_ms;
	_Atomic uint64_t last_tick_ms;

	/* attempts: written by the protocol thread, read by the watchdog */
	atomic_bool attempt_active;
	_Atomic uint64_t attempt_start_ms;
	_Atomic uint64_t stage_start_ms;
	_Atomic int stage;         /* derived stage seen by the watchdog */
	_Atomic int wrapper_stage; /* STAGE_TCP / STAGE_TLS while inside those wrappers */
	atomic_bool in_prompt;
	_Atomic uint64_t prompt_start_ms;
	atomic_bool attempt_timed_out;
	_Atomic uint64_t timed_out_at_ms;
	atomic_bool aborted;
	atomic_bool reached_server; /* this attempt's TCP connect succeeded */
	_Atomic uint32_t attempt, attempts_total, attempt_timeouts;

	/* protocol thread only */
	uint64_t probe_sent_ms;   /* outstanding probe, 0 = none */
	uint64_t first_probe_ms;  /* first probe of the current silence */
	uint32_t unanswered;      /* probes of this silence that timed out */
	uint64_t udp_in_prev;
	uint64_t k_rx_prev, k_tx_new_prev;
	uint32_t k_sb_prev;
	uint64_t unacked_since_ms; /* 0 = everything acknowledged */
	int probe_kind;            /* 0 none, 1 refresh rect */
	bool trace;
};

/* ---- helpers ---------------------------------------------------------------------------- */

static uint64_t now_ms(void)
{
	/* CLOCK_MONOTONIC keeps counting during sleep on macOS: a wake shows the real silence,
	 * but verdicts also need fresh probe evidence (never the silence alone). */
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static naru_liveness* lv_of(naru_session* s)
{
	return s ? s->live : NULL;
}

static naru_liveness* lv_of_context(rdpContext* context)
{
	return lv_of(naru_from_context(context));
}

static uint32_t clamp_u32(uint64_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : (uint32_t)v);
}

static void lv_status(naru_session* s, const char* msg)
{
	if (s->cb.status_message)
		s->cb.status_message(s->cb.user, msg);
}

static void lv_trace(naru_liveness* L, const char* fmt, ...) __attribute__((format(printf, 2, 3)));
static void lv_trace(naru_liveness* L, const char* fmt, ...)
{
	if (!L->trace)
		return;
	char buf[256];
	va_list ap;
	va_start(ap, fmt);
	(void)vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fprintf(stderr, "[liveness %" PRIu64 "] %s\n", now_ms() % 1000000ull, buf);
}

static void note_rx(naru_liveness* L, uint64_t now)
{
	atomic_store_explicit(&L->last_rx_ms, now, memory_order_relaxed);
}

/* ---- socket registry (lock held) ------------------------------------------------------- */

static void fd_register(naru_liveness* L, int fd)
{
	lv_fd e = { 0 };
	e.fd = fd;
	e.local_len = sizeof(e.local);
	e.peer_len = sizeof(e.peer);
	if (getsockname(fd, (struct sockaddr*)&e.local, &e.local_len) != 0)
		e.local_len = 0;
	if (getpeername(fd, (struct sockaddr*)&e.peer, &e.peer_len) != 0)
		e.peer_len = 0;
	pthread_mutex_lock(&L->lock);
	int slot = -1;
	for (int i = 0; i < L->nfds; i++)
		if (L->fds[i].fd == fd)
			slot = i; /* a number reused after a close we did not see */
	if (slot < 0)
	{
		if (L->nfds == LV_MAX_FDS)
		{
			memmove(&L->fds[0], &L->fds[1], sizeof(lv_fd) * (LV_MAX_FDS - 1));
			L->nfds--;
		}
		slot = L->nfds++;
	}
	L->fds[slot] = e;
	pthread_mutex_unlock(&L->lock);
}

static void fd_clear(naru_liveness* L)
{
	pthread_mutex_lock(&L->lock);
	L->nfds = 0;
	pthread_mutex_unlock(&L->lock);
}

/* lock held: still the socket we registered (same local and peer address)? */
static bool fd_same(const lv_fd* e)
{
	struct sockaddr_storage a, b;
	socklen_t al = sizeof(a), bl = sizeof(b);
	if (getsockname(e->fd, (struct sockaddr*)&a, &al) != 0 || al != e->local_len ||
	    memcmp(&a, &e->local, al) != 0)
		return false;
	if (getpeername(e->fd, (struct sockaddr*)&b, &bl) != 0)
		return e->peer_len == 0 ? true : false; /* not connected (yet / any more) */
	return bl == e->peer_len && memcmp(&b, &e->peer, bl) == 0;
}

/* Any thread. Shuts the registered sockets down; FreeRDP keeps the descriptors and closes
 * them in its own teardown (TransportDisconnect, wrapped: clears the registry first, under the
 * same lock, so a descriptor number can not be reused under us). Returns how many. */
static int fd_shutdown_all(naru_liveness* L)
{
	int n = 0;
	pthread_mutex_lock(&L->lock);
	for (int i = 0; i < L->nfds; i++)
	{
		if (fd_same(&L->fds[i]) && shutdown(L->fds[i].fd, SHUT_RDWR) == 0)
			n++;
	}
	pthread_mutex_unlock(&L->lock);
	return n;
}

/* lock held by caller? no: takes it. Reads TCP_CONNECTION_INFO of the newest socket. */
static bool fd_tcp_info(naru_liveness* L, struct tcp_connection_info* ti)
{
	bool ok = false;
	pthread_mutex_lock(&L->lock);
	if (L->nfds > 0)
	{
		socklen_t len = sizeof(*ti);
		ok = getsockopt(L->fds[L->nfds - 1].fd, IPPROTO_TCP, TCP_CONNECTION_INFO, ti, &len) == 0;
	}
	pthread_mutex_unlock(&L->lock);
	return ok;
}

/* ---- transport I/O wrappers ------------------------------------------------------------ */

static int lv_tcp_connect(rdpContext* context, rdpSettings* settings, const char* hostname,
                          int port, DWORD timeout)
{
	naru_liveness* L = lv_of_context(context);
	if (!L || !L->orig.TCPConnect)
		return -1;
	if (timeout == 0 || timeout > LV_TCP_CONNECT_MS)
		timeout = LV_TCP_CONNECT_MS;
	const int prev = atomic_exchange(&L->wrapper_stage, STAGE_TCP);
	const int fd = L->orig.TCPConnect(context, settings, hostname, port, timeout);
	atomic_store(&L->wrapper_stage, prev);
	if (fd >= 0)
	{
		atomic_store(&L->reached_server, true);
		/* a path that swallows data while ours is outstanding: the kernel gives up after
		 * LV_RXT_DROP_S instead of macOS's minutes (keepalive, 5/2/3 s, is FreeRDP's) */
		int v = LV_RXT_DROP_S;
		if (setsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &v, sizeof(v)) != 0)
			WLog_WARN(TAG, "TCP_RXT_CONNDROPTIME: %s", strerror(errno));
		fd_register(L, fd);
		note_rx(L, now_ms());
	}
	return fd;
}

static BOOL lv_tls_connect(rdpTransport* transport)
{
	naru_liveness* L = lv_of_context(transport_get_context(transport));
	if (!L || !L->orig.TLSConnect)
		return FALSE;
	const int prev = atomic_exchange(&L->wrapper_stage, STAGE_TLS);
	const BOOL rc = L->orig.TLSConnect(transport);
	atomic_store(&L->wrapper_stage, prev);
	return rc;
}

static BOOL lv_transport_disconnect(rdpTransport* transport)
{
	naru_liveness* L = lv_of_context(transport_get_context(transport));
	if (!L || !L->orig.TransportDisconnect)
		return FALSE;
	fd_clear(L); /* before FreeRDP closes them */
	return L->orig.TransportDisconnect(transport);
}

static SSIZE_T lv_read_bytes(rdpTransport* transport, BYTE* data, size_t bytes)
{
	naru_liveness* L = lv_of_context(transport_get_context(transport));
	if (!L || !L->orig.ReadBytes)
		return -1;
	const SSIZE_T rc = L->orig.ReadBytes(transport, data, bytes);
	if (rc > 0)
	{
		note_rx(L, now_ms());
		atomic_fetch_add_explicit(&L->rx_bytes, (uint64_t)rc, memory_order_relaxed);
	}
	return rc;
}

static BOOL lv_server_heartbeat(freerdp* instance, BYTE period, BYTE count1, BYTE count2)
{
	naru_liveness* L = lv_of_context(instance ? instance->context : NULL);
	if (!L)
		return TRUE;
	const uint64_t now = now_ms();
	note_rx(L, now);
	atomic_store(&L->hb_period_s, period);
	atomic_store(&L->hb_count1, count1);
	atomic_store(&L->hb_count2, count2);
	atomic_store(&L->last_hb_ms, now);
	const uint32_t n = atomic_fetch_add(&L->heartbeats, 1) + 1;
	if (n <= 3 || L->trace)
		WLog_INFO(TAG, "Heartbeat PDU #%" PRIu32 ": period %u s, count1 %u, count2 %u", n,
		          (unsigned)period, (unsigned)count1, (unsigned)count2);
	lv_trace(L, "heartbeat #%u period=%u c1=%u c2=%u", n, period, count1, count2);
	return TRUE;
}

/* ---- switch ----------------------------------------------------------------------------- */

/* OFF by default until verified (orchestrator, 2026-12-17 21:2x): with it off the engine
 * behaves exactly as before (FreeRDP's client_auto_reconnect_ex, no watchdog, no probes, no
 * I/O wrappers). On with NARU_LIVENESS=1 in the environment or
 * `defaults write <app bundle id> NaruLiveness -bool YES`; NARU_LIVENESS=0 forces it off. */
static pthread_once_t g_lv_once = PTHREAD_ONCE_INIT;
static bool g_lv_enabled = false;

static void lv_read_switch(void)
{
	const char* e = getenv("NARU_LIVENESS");
	if (e && e[0])
	{
		g_lv_enabled = e[0] != '0';
		return;
	}
	Boolean valid = false;
	const Boolean v = CFPreferencesGetAppBooleanValue(CFSTR("NaruLiveness"),
	                                                  kCFPreferencesCurrentApplication, &valid);
	g_lv_enabled = valid && v;
}

bool naru_liveness_is_enabled(void)
{
	pthread_once(&g_lv_once, lv_read_switch);
	return g_lv_enabled;
}

/* ---- lifecycle -------------------------------------------------------------------------- */

static void* lv_watchdog_main(void* arg);

bool naru_liveness_init(naru_session* s)
{
	naru_liveness* L = calloc(1, sizeof(*L));
	if (!L)
		return false;
	L->s = s;
	pthread_mutex_init(&L->lock, NULL);
	pthread_mutex_init(&L->attempt_lock, NULL);
	pthread_cond_init(&L->cond, NULL);
	L->poke = CreateEventA(NULL, TRUE, FALSE, NULL);
	const char* t = getenv("NARU_LIVENESS_TRACE");
	L->trace = t && t[0] && t[0] != '0';
	const char* p = getenv("NARU_LIVENESS_PROBE");
	L->probe_kind = (p && strcmp(p, "none") == 0) ? 0 : 1;
	atomic_store(&L->state, NARU_LIVENESS_IDLE);
	s->live = L;
	return L->poke != NULL;
}

void naru_liveness_start(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L || L->thread_started || !naru_liveness_is_enabled())
		return;
	L->stop = false;
	if (pthread_create(&L->thread, NULL, lv_watchdog_main, L) == 0)
		L->thread_started = true;
}

void naru_liveness_destroy(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L)
		return;
	if (L->thread_started)
	{
		pthread_mutex_lock(&L->lock);
		L->stop = true;
		pthread_cond_signal(&L->cond);
		pthread_mutex_unlock(&L->lock);
		pthread_join(L->thread, NULL);
		L->thread_started = false;
	}
	if (L->poke)
		(void)CloseHandle(L->poke);
	pthread_cond_destroy(&L->cond);
	pthread_mutex_destroy(&L->attempt_lock);
	pthread_mutex_destroy(&L->lock);
	s->live = NULL;
	free(L);
}

void naru_liveness_pre_connect(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	rdpContext* ctx = s->context;
	if (!L || !ctx || !naru_liveness_is_enabled())
		return;
	if (!L->io_installed)
	{
		const rdpTransportIo* cur = freerdp_get_io_callbacks(ctx);
		if (cur)
		{
			L->orig = *cur;
			rdpTransportIo io = *cur;
			io.TCPConnect = lv_tcp_connect;
			io.TLSConnect = cur->TLSConnect ? lv_tls_connect : NULL;
			io.TransportDisconnect = lv_transport_disconnect;
			io.ReadBytes = cur->ReadBytes ? lv_read_bytes : NULL;
			if (freerdp_set_io_callbacks(ctx, &io))
				L->io_installed = true;
			else
				WLog_WARN(TAG, "could not install the transport I/O wrappers");
		}
	}
	if (ctx->instance && ctx->instance->heartbeat)
		ctx->instance->heartbeat->ServerHeartbeat = lv_server_heartbeat;
	const UINT32 t = freerdp_settings_get_uint32(ctx->settings, FreeRDP_TcpConnectTimeout);
	if (t == 0 || t > LV_TCP_CONNECT_MS)
		(void)freerdp_settings_set_uint32(ctx->settings, FreeRDP_TcpConnectTimeout,
		                                  LV_TCP_CONNECT_MS);
}

/* ---- attempts ---------------------------------------------------------------------------- */

void naru_liveness_attempt_begin(naru_session* s, bool reconnect)
{
	naru_liveness* L = lv_of(s);
	if (!L || !naru_liveness_is_enabled())
		return;
	const uint64_t now = now_ms();
	atomic_store(&L->attempt_timed_out, false);
	atomic_store(&L->aborted, false);
	atomic_store(&L->reached_server, false);
	atomic_store(&L->timed_out_at_ms, 0);
	atomic_store(&L->stage, STAGE_NONE);
	atomic_store(&L->stage_start_ms, now);
	atomic_store(&L->attempt_start_ms, now);
	if (reconnect)
	{
		atomic_fetch_add(&L->attempt, 1);
		atomic_fetch_add(&L->attempts_total, 1);
	}
	atomic_store(&L->state, NARU_LIVENESS_CONNECTING);
	atomic_store(&L->attempt_active, true);
}

bool naru_liveness_attempt_end(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L)
		return false;
	/* after this no deadline abort can arrive (the watchdog aborts under attempt_lock) */
	pthread_mutex_lock(&L->attempt_lock);
	atomic_store(&L->attempt_active, false);
	pthread_mutex_unlock(&L->attempt_lock);
	atomic_store(&L->stage, STAGE_NONE);
	return atomic_load(&L->attempt_timed_out);
}

void naru_liveness_prompt(naru_session* s, bool active)
{
	naru_liveness* L = lv_of(s);
	if (!L)
		return;
	const uint64_t now = now_ms();
	if (active)
	{
		atomic_store(&L->prompt_start_ms, now);
		atomic_store(&L->in_prompt, true);
		return;
	}
	/* the time the user spent deciding does not count against the attempt */
	const uint64_t spent = now - atomic_load(&L->prompt_start_ms);
	atomic_fetch_add(&L->attempt_start_ms, spent);
	atomic_fetch_add(&L->stage_start_ms, spent);
	atomic_store(&L->in_prompt, false);
}

static const char* stage_name(int st)
{
	switch (st)
	{
		case STAGE_TCP:
			return "tcp";
		case STAGE_TLS:
			return "tls";
		case STAGE_NLA:
			return "nla";
		case STAGE_RDP:
			return "rdp";
		default:
			return "";
	}
}

static uint32_t stage_limit(int st)
{
	switch (st)
	{
		case STAGE_TCP:
			return LV_STAGE_TCP_MS;
		case STAGE_TLS:
			return LV_STAGE_TLS_MS;
		case STAGE_NLA:
			return LV_STAGE_NLA_MS;
		default:
			return LV_STAGE_RDP_MS;
	}
}

/* watchdog thread */
static void lv_watch_attempt(naru_liveness* L, uint64_t now)
{
	naru_session* s = L->s;
	if (atomic_load(&L->in_prompt))
		return;
	if (atomic_load(&L->attempt_timed_out))
	{
		/* the shutdown did not end it (no socket yet: DNS, or a layer we do not see) */
		if (!atomic_load(&L->aborted) &&
		    now - atomic_load(&L->timed_out_at_ms) >= LV_ABORT_GRACE_MS)
		{
			atomic_store(&L->aborted, true);
			WLog_WARN(TAG, "attempt still running %u ms after its deadline: aborting it",
			          LV_ABORT_GRACE_MS);
			(void)freerdp_abort_connect_context(s->context);
		}
		return;
	}
	int st = atomic_load(&L->wrapper_stage);
	if (st == STAGE_NONE)
	{
		const CONNECTION_STATE cs = freerdp_get_state(s->context);
		if (cs == CONNECTION_STATE_NLA)
			st = STAGE_NLA;
		else if (cs <= CONNECTION_STATE_NEGO)
			st = STAGE_TCP; /* resolving / connecting before the wrapper ran */
		else
			st = STAGE_RDP;
	}
	if (st != atomic_load(&L->stage))
	{
		atomic_store(&L->stage, st);
		atomic_store(&L->stage_start_ms, now);
		lv_trace(L, "attempt stage %s at +%" PRIu64 " ms", stage_name(st),
		         now - atomic_load(&L->attempt_start_ms));
	}
	const uint64_t in_attempt = now - atomic_load(&L->attempt_start_ms);
	const uint64_t in_stage = now - atomic_load(&L->stage_start_ms);
	if (in_attempt < LV_ATTEMPT_MS && in_stage < stage_limit(st))
		return;
	atomic_store(&L->timed_out_at_ms, now);
	atomic_store(&L->attempt_timed_out, true);
	atomic_fetch_add(&L->attempt_timeouts, 1);
	const int n = fd_shutdown_all(L);
	WLog_WARN(TAG, "attempt deadline: stage %s ran %" PRIu64 " ms (attempt %" PRIu64
	               " ms); %d socket(s) shut down",
	          stage_name(st), in_stage, in_attempt, n);
	if (n == 0)
	{
		atomic_store(&L->aborted, true);
		(void)freerdp_abort_connect_context(s->context);
	}
}

static void* lv_watchdog_main(void* arg)
{
	naru_liveness* L = arg;
	pthread_setname_np("naru.liveness");
	pthread_mutex_lock(&L->lock);
	while (!L->stop)
	{
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_nsec += 200 * 1000000L;
		if (ts.tv_nsec >= 1000000000L)
		{
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		(void)pthread_cond_timedwait(&L->cond, &L->lock, &ts);
		if (L->stop)
			break;
		pthread_mutex_unlock(&L->lock);

		const uint64_t now = now_ms();
		naru_session* s = L->s;
		if (atomic_load(&s->user_abort))
		{
			/* nothing to supervise */
		}
		else if (atomic_load(&L->attempt_active))
		{
			pthread_mutex_lock(&L->attempt_lock);
			if (atomic_load(&L->attempt_active))
				lv_watch_attempt(L, now);
			pthread_mutex_unlock(&L->attempt_lock);
		}
		else if (atomic_load(&s->connected))
		{
			/* backstop: the protocol thread is stuck somewhere (no tick for 3 s) while the
			 * link is silent well past the threshold: free it the same way */
			const uint64_t tick = atomic_load(&L->last_tick_ms);
			const uint64_t rx = atomic_load(&L->last_rx_ms);
			const uint32_t dead = atomic_load(&L->dead_after_ms);
			if (tick && now - tick > 3000 && rx && now - rx > (uint64_t)dead + 4000 &&
			    atomic_load(&L->dead_at_ms) == 0)
			{
				atomic_store(&L->dead_at_ms, now);
				const int n = fd_shutdown_all(L);
				WLog_WARN(TAG, "protocol thread silent %" PRIu64 " ms and no data for %" PRIu64
				               " ms: %d socket(s) shut down",
				          now - tick, now - rx, n);
			}
		}
		pthread_mutex_lock(&L->lock);
	}
	pthread_mutex_unlock(&L->lock);
	return NULL;
}

/* ---- connected: detection ---------------------------------------------------------------- */

void naru_liveness_connected(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L)
		return;
	const uint64_t now = now_ms();
	note_rx(L, now);
	L->probe_sent_ms = 0;
	L->first_probe_ms = 0;
	L->unanswered = 0;
	L->unacked_since_ms = 0;
	L->k_rx_prev = L->k_tx_new_prev = 0;
	L->k_sb_prev = 0;
	atomic_store(&L->dead_at_ms, 0);
	atomic_store(&L->attempt, 0);
	atomic_store(&L->unacked_ms, 0);
	atomic_store(&L->last_tick_ms, now);
	atomic_store(&L->state, NARU_LIVENESS_OK);
	(void)ResetEvent(L->poke);
}

uint32_t naru_liveness_wait_ms(naru_session* s)
{
	(void)s;
	return naru_liveness_is_enabled() ? LV_TICK_MS : INFINITE;
}

static bool lv_send_probe(naru_liveness* L)
{
	rdpContext* ctx = L->s->context;
	if (L->probe_kind == 0 || !ctx || !ctx->update || !ctx->update->RefreshRect ||
	    !freerdp_is_active_state(ctx))
		return false;
	const RECTANGLE_16 area = { 0, 0, 1, 1 };
	return ctx->update->RefreshRect(ctx, 1, &area) ? true : false;
}

static void lv_declare_dead(naru_liveness* L, const char* why, uint64_t now, uint64_t silence)
{
	pthread_mutex_lock(&L->lock);
	snprintf(L->last_death, sizeof(L->last_death), "%s", why);
	pthread_mutex_unlock(&L->lock);
	atomic_store(&L->dead_at_ms, now);
	atomic_fetch_add(&L->deaths, 1);
	atomic_store(&L->state, NARU_LIVENESS_DEAD);
	const int n = fd_shutdown_all(L);
	WLog_WARN(TAG,
	          "link declared dead (%s): silent %" PRIu64 " ms, probes %u unanswered, unacked %u ms, "
	          "rtt %u ms; %d socket(s) shut down",
	          why, silence, L->unanswered, atomic_load(&L->unacked_ms), atomic_load(&L->tcp_rtt_ms), n);
}

bool naru_liveness_tick(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L || !naru_liveness_is_enabled() || !atomic_load(&s->connected) ||
	    atomic_load(&s->user_abort))
		return false;
	if (atomic_load(&L->dead_at_ms) != 0)
		return true; /* the watchdog backstop already ended it */
	rdpContext* ctx = s->context;
	const uint64_t now = now_ms();
	atomic_store(&L->last_tick_ms, now);

	/* ---- evidence of life ---- */
#if defined(FREERDP_HAVE_CONNECTION_INFO)
	{
		UINT64 in = 0, out = 0;
		if (freerdp_multitransport_get_bytes(ctx, &in, &out))
		{
			if (in != L->udp_in_prev)
				note_rx(L, now);
			L->udp_in_prev = in;
		}
	}
#endif
	struct tcp_connection_info ti;
	memset(&ti, 0, sizeof(ti));
	const bool have_ti = fd_tcp_info(L, &ti);
	if (have_ti)
	{
		if (ti.tcpi_rxbytes != L->k_rx_prev)
		{
			if (L->k_rx_prev != 0)
				note_rx(L, now);
			L->k_rx_prev = ti.tcpi_rxbytes;
		}
		atomic_store(&L->tcp_rtt_ms, ti.tcpi_srtt);
		atomic_store(&L->tcp_rto_ms, ti.tcpi_rto);
		/* acknowledged progress: nothing outstanding, the buffer drained, or new data left
		 * (needs an open window, i.e. acknowledgements) */
		const uint64_t tx_new = ti.tcpi_txbytes - ti.tcpi_txretransmitbytes;
		const bool progress = ti.tcpi_snd_sbbytes == 0 || ti.tcpi_snd_sbbytes < L->k_sb_prev ||
		                      tx_new != L->k_tx_new_prev;
		if (progress)
			L->unacked_since_ms = 0;
		else if (L->unacked_since_ms == 0)
			L->unacked_since_ms = now;
		L->k_sb_prev = ti.tcpi_snd_sbbytes;
		L->k_tx_new_prev = tx_new;
	}
	const uint32_t unacked = L->unacked_since_ms ? (uint32_t)(now - L->unacked_since_ms) : 0;
	atomic_store(&L->unacked_ms, unacked);

	const uint64_t last_rx = atomic_load(&L->last_rx_ms);
	const uint64_t silence = now > last_rx ? now - last_rx : 0;

	/* ---- thresholds ---- */
	uint32_t rtt = have_ti ? ti.tcpi_srtt : 0;
	if (ctx && ctx->autodetect && ctx->autodetect->netCharAverageRTT > rtt)
		rtt = ctx->autodetect->netCharAverageRTT;
	const bool accel = now < atomic_load(&L->accel_until_ms);
	const uint32_t probe_after = accel ? 500 : LV_PROBE_AFTER_MS;
	const uint32_t probe_timeout = accel ? clamp_u32(3ull * rtt + 500, 1000, 6000)
	                                     : clamp_u32(4ull * rtt + 1000, 2000, 8000);
	uint32_t dead_after = accel ? 2 * probe_timeout
	                            : (uint32_t)MAX(LV_DEAD_MIN_MS, probe_after + 2 * probe_timeout + 500);
	const uint32_t hb = atomic_load(&L->hb_period_s);
	/* never before a heartbeat could be late: Windows 11 sends one every second (gaps measured
	 * up to 2.1 s on an idle desktop), so even the accelerated verdict waits 3 periods */
	if (hb && !accel)
		dead_after = MAX(dead_after, hb * 1000u + probe_timeout);
	else if (hb)
		dead_after = MAX(dead_after, 3u * hb * 1000u);
	const uint32_t rto = have_ti ? ti.tcpi_rto : 1000;
	const uint32_t kernel_dead_after =
	    accel ? clamp_u32(MAX(4ull * rtt + 1000, 2ull * rto), 2500, 8000)
	          : (uint32_t)MAX(dead_after, 3u * rto);
	atomic_store(&L->dead_after_ms, dead_after);

	/* ---- probes ---- */
	rdpGdi* gdi = ctx ? ctx->gdi : NULL;
	const bool hidden = gdi && gdi->suppressOutput;
	if (L->probe_sent_ms)
	{
		if (last_rx > L->probe_sent_ms)
		{
			const uint32_t r = (uint32_t)(last_rx - L->probe_sent_ms);
			atomic_store(&L->probe_rtt_ms, r);
			atomic_fetch_add(&L->probes_answered, 1);
			if (r <= probe_timeout)
				atomic_store(hidden ? &L->answers_hidden : &L->answers_shown, true);
			lv_trace(L, "probe answered after %u ms", r);
			L->probe_sent_ms = 0;
			L->unanswered = 0;
			L->first_probe_ms = 0;
		}
		else if (now - L->probe_sent_ms >= probe_timeout)
		{
			L->unanswered++;
			lv_trace(L, "probe unanswered (%u), silent %" PRIu64 " ms, unacked %u ms",
			         L->unanswered, silence, unacked);
			L->probe_sent_ms = 0;
		}
	}
	if (silence < probe_after)
	{
		L->unanswered = 0;
		L->first_probe_ms = 0;
	}
	const bool forced = atomic_exchange(&L->force_probe, false);
	if (forced)
	{
		L->unanswered = 0;
		L->first_probe_ms = 0;
		L->probe_sent_ms = 0;
	}
	if ((silence >= probe_after || forced) && L->probe_sent_ms == 0)
	{
		if (lv_send_probe(L))
		{
			L->probe_sent_ms = now;
			if (L->first_probe_ms == 0)
				L->first_probe_ms = now;
			atomic_fetch_add(&L->probes_sent, 1);
			lv_trace(L, "probe sent: silent %" PRIu64 " ms, timeout %u, dead after %u%s", silence,
			         probe_timeout, dead_after, accel ? " (accelerated)" : "");
		}
	}

	/* ---- verdict ---- */
	const bool evidence = atomic_load(hidden ? &L->answers_hidden : &L->answers_shown) || hb != 0;
	if (unacked >= kernel_dead_after)
	{
		lv_declare_dead(L, "unacknowledged", now, silence);
		return true;
	}
	if (evidence && L->unanswered >= 2 && silence >= dead_after &&
	    now - L->first_probe_ms >= 2ull * probe_timeout)
	{
		lv_declare_dead(L, "probes unanswered", now, silence);
		return true;
	}
	int st = NARU_LIVENESS_OK;
	if (L->unanswered > 0 || unacked > 1000)
		st = NARU_LIVENESS_SUSPECT;
	else if (silence >= probe_after && silence >= 1000)
		st = NARU_LIVENESS_QUIET;
	atomic_store(&L->state, st);
	return false;
}

bool naru_liveness_first_connect_lost(naru_session* s, bool timed_out)
{
	naru_liveness* L = lv_of(s);
	if (!L || !naru_liveness_is_enabled())
		return false;
	if (timed_out)
		return true;
	if (!atomic_load(&L->reached_server))
		return false; /* refused / unreachable / unknown host: tell the user, do not retry */
	switch (freerdp_get_last_error(s->context))
	{
		case FREERDP_ERROR_CONNECT_ACTIVATION_TIMEOUT:
		case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED:
		case FREERDP_ERROR_CONNECT_FAILED:
			return true; /* the server was there and the link went silent mid-handshake */
		default:
			return false;
	}
}

bool naru_liveness_network_cause(naru_session* s)
{
	naru_liveness* L = lv_of(s);
	if (!L)
		return false;
	if (atomic_load(&L->dead_at_ms) != 0)
		return true;
	const uint64_t ev = atomic_load(&L->last_net_event_ms);
	return ev && now_ms() - ev < LV_NET_CAUSE_MS;
}

/* ---- network events ---------------------------------------------------------------------- */

void naru_session_network_event(naru_session* s, naru_net_event event)
{
	naru_liveness* L = lv_of(s);
	if (!L || !naru_liveness_is_enabled())
		return;
	const uint64_t now = now_ms();
	const char* name = "?";
	switch (event)
	{
		case NARU_NET_PATH_UP:
			name = "path up";
			atomic_store(&L->net, 1);
			break;
		case NARU_NET_PATH_DOWN:
			name = "path down";
			atomic_store(&L->net, 2);
			break;
		case NARU_NET_PATH_CHANGED:
			name = "path changed";
			if (atomic_load(&L->net) != 2)
				atomic_store(&L->net, 1);
			break;
		case NARU_NET_WILL_SLEEP:
			name = "will sleep";
			break;
		case NARU_NET_DID_WAKE:
			name = "did wake";
			break;
		default:
			return;
	}
	WLog_INFO(TAG, "network event: %s", name);
	lv_trace(L, "network event: %s", name);
	if (event == NARU_NET_WILL_SLEEP)
		return; /* the session stays on the server; the wake decides */
	atomic_store(&L->last_net_event_ms, now);
	atomic_store(&L->accel_until_ms, now + LV_ACCEL_MS);
	atomic_store(&L->force_probe, true);
	if (event != NARU_NET_PATH_DOWN)
		(void)SetEvent(L->poke); /* a waiting reconnect tries now */
	if (s->cmd.event)
		(void)SetEvent(s->cmd.event); /* the protocol thread ticks now */
}

/* ---- reconnect loop ---------------------------------------------------------------------- */

static bool credentials_rejected(UINT32 err)
{
	switch (err)
	{
		case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
		case FREERDP_ERROR_CONNECT_CLIENT_REVOKED:
		case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
		case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
		case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION:
		case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
		case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
		case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
			return true;
		default:
			return false;
	}
}

static uint32_t backoff_ms(uint32_t failed)
{
	if (failed <= 2)
		return 500;
	if (failed <= 5)
		return 2000;
	if (failed <= 10)
		return 5000;
	return 10000;
}

/* Waits up to ms; returns early (true) on a network event; false on timeout or user abort. */
static bool lv_wait(naru_session* s, uint32_t ms)
{
	naru_liveness* L = s->live;
	const uint64_t end = now_ms() + ms;
	while (!atomic_load(&s->user_abort))
	{
		const uint64_t now = now_ms();
		if (now >= end)
			return false;
		const uint64_t left = end - now;
		if (WaitForSingleObject(L->poke, (DWORD)MIN(left, 100)) == WAIT_OBJECT_0)
		{
			(void)ResetEvent(L->poke);
			return true;
		}
	}
	return false;
}

bool naru_liveness_reconnect(naru_session* s, bool* network_failure)
{
	naru_liveness* L = lv_of(s);
	rdpContext* ctx = s->context;
	freerdp* instance = ctx->instance;
	rdpSettings* settings = ctx->settings;
	*network_failure = false;
	if (!L)
		return false;

	/* same entry conditions as FreeRDP's client_auto_reconnect_ex */
	const UINT32 ei = freerdp_error_info(instance);
	if (ei != ERRINFO_SUCCESS && ei != ERRINFO_GRAPHICS_SUBSYSTEM_FAILED)
	{
		WLog_INFO(TAG, "no reconnect: the server ended the session (%s)",
		          freerdp_get_error_info_string(ei));
		return false;
	}
	if (!freerdp_settings_get_bool(settings, FreeRDP_AutoReconnectionEnabled))
		return false;
	{
		const UINT32 err = freerdp_get_last_error(ctx);
		if (credentials_rejected(err))
			return false;
		if (err == FREERDP_ERROR_CONNECT_CANCELLED && atomic_load(&s->user_abort))
			return false;
	}
	const UINT32 max_retries = freerdp_settings_get_uint32(settings, FreeRDP_AutoReconnectMaxRetries);

	uint32_t failed = 0;      /* failed attempts (any) */
	uint32_t failed_up = 0;   /* ... while the network was not known to be down */
	uint64_t failing_up_ms = 0;
	uint64_t mark = now_ms();
	bool skip_wait = true;    /* the first attempt goes at once */
	atomic_store(&L->attempt, 0);

	while (!atomic_load(&s->user_abort))
	{
		/* no network: wait for it, use up nothing, never give up */
		if (atomic_load(&L->net) == 2)
		{
			atomic_store(&L->state, NARU_LIVENESS_WAITING_NETWORK);
			lv_status(s, "Waiting for the network…");
			WLog_INFO(TAG, "reconnect: waiting for the network");
			while (atomic_load(&L->net) == 2 && !atomic_load(&s->user_abort))
				(void)lv_wait(s, 1000);
			if (atomic_load(&s->user_abort))
				break;
			mark = now_ms();
			skip_wait = true;
		}
		if (!skip_wait)
		{
			const uint32_t d = backoff_ms(failed);
			atomic_store(&L->state, NARU_LIVENESS_BACKOFF);
			char msg[128];
			(void)snprintf(msg, sizeof(msg), "Reconnecting — next attempt in %u s",
			               (unsigned)((d + 999) / 1000));
			if (d >= 2000)
				lv_status(s, msg);
			if (lv_wait(s, d))
				WLog_INFO(TAG, "reconnect: network event, trying now");
			if (atomic_load(&s->user_abort))
				break;
			if (atomic_load(&L->net) == 2)
				continue;
		}
		skip_wait = false;

		const uint32_t n = atomic_load(&L->attempt) + 1;
		char msg[128];
		(void)snprintf(msg, sizeof(msg), "Reconnecting — attempt %u", (unsigned)n);
		lv_status(s, msg);
		/* a deadline abort left CONNECT_CANCELLED, which freerdp_reconnect refuses */
		if (freerdp_get_last_error(ctx) == FREERDP_ERROR_CONNECT_CANCELLED)
			freerdp_set_last_error(ctx, FREERDP_ERROR_SUCCESS);
		instance->CurrentReconnectCount++;
		const uint64_t t0 = now_ms();
		naru_liveness_attempt_begin(s, true);
		const BOOL ok = freerdp_reconnect(instance);
		const bool timed_out = naru_liveness_attempt_end(s);
		const uint64_t t1 = now_ms();
		if (ok && atomic_load(&L->aborted))
		{
			/* the deadline abort crossed a late success: the abort event is set, so this
			 * connection would end at once — take it down with the next attempt instead */
			WLog_WARN(TAG, "attempt %u finished after its deadline abort; retrying", n);
		}
		else if (ok)
		{
			WLog_INFO(TAG, "reconnected on attempt %u (%" PRIu64 " ms)", n, t1 - t0);
			instance->CurrentReconnectCount = 0;
			return !atomic_load(&s->user_abort);
		}
		if (atomic_load(&s->user_abort))
			break;
		const UINT32 err = freerdp_get_last_error(ctx);
		WLog_INFO(TAG, "reconnect attempt %u failed after %" PRIu64 " ms: %s%s", n, t1 - t0,
		          freerdp_get_last_error_name(err), timed_out ? " (deadline)" : "");
		if (credentials_rejected(err))
		{
			WLog_WARN(TAG, "reconnect stopped: the credentials do not work (%s)",
			          freerdp_get_last_error_name(err));
			return false;
		}
		if (err == FREERDP_ERROR_CONNECT_CANCELLED && !timed_out && !atomic_load(&L->aborted))
			return false; /* someone else cancelled */
		failed++;
		if (atomic_load(&L->net) != 2)
		{
			failed_up++;
			failing_up_ms += t1 - mark;
		}
		mark = t1;
		if (failed_up >= (max_retries ? max_retries : 1) && failing_up_ms >= LV_GIVEUP_MS)
		{
			WLog_WARN(TAG, "giving up after %u attempts and %" PRIu64 " s with the network up",
			          failed_up, failing_up_ms / 1000);
			*network_failure = true;
			return false;
		}
		/* the time spent waiting counts towards the give-up period too */
	}
	return false;
}

/* ---- stats / info ------------------------------------------------------------------------ */

void naru_liveness_fill_stats(naru_session* s, naru_stats* out)
{
	naru_liveness* L = lv_of(s);
	if (!L || !out)
		return;
	const uint64_t rx = atomic_load(&L->last_rx_ms);
	const uint64_t now = now_ms();
	out->last_rx_ms_ago = rx ? clamp_u32(now - rx, 0, UINT32_MAX) : 0;
	out->probe_rtt_ms = atomic_load(&L->probe_rtt_ms);
	out->liveness_state = (uint32_t)atomic_load(&L->state);
}

bool naru_session_get_liveness(naru_session* s, naru_liveness_info* out)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	naru_liveness* L = lv_of(s);
	if (!L)
		return false;
	const uint64_t now = now_ms();
	const uint64_t rx = atomic_load(&L->last_rx_ms);
	out->state = (naru_liveness_state)atomic_load(&L->state);
	out->last_rx_ms_ago = rx ? clamp_u32(now - rx, 0, UINT32_MAX) : 0;
	out->probe_rtt_ms = atomic_load(&L->probe_rtt_ms);
	out->tcp_rtt_ms = atomic_load(&L->tcp_rtt_ms);
	out->dead_after_ms = atomic_load(&L->dead_after_ms);
	out->heartbeat_period_s = atomic_load(&L->hb_period_s);
	out->heartbeats = atomic_load(&L->heartbeats);
	out->probes_sent = atomic_load(&L->probes_sent);
	out->probes_answered = atomic_load(&L->probes_answered);
	out->server_answers_probes = atomic_load(&L->answers_shown) || atomic_load(&L->answers_hidden);
	out->unacked_ms = atomic_load(&L->unacked_ms);
	out->deaths = atomic_load(&L->deaths);
	out->attempt = atomic_load(&L->attempt);
	out->attempt_timeouts = atomic_load(&L->attempt_timeouts);
	out->attempts_total = atomic_load(&L->attempts_total);
	out->network = atomic_load(&L->net);
	if (atomic_load(&L->attempt_active))
	{
		out->attempt_elapsed_ms = clamp_u32(now - atomic_load(&L->attempt_start_ms), 0, UINT32_MAX);
		snprintf(out->stage, sizeof(out->stage), "%s", stage_name(atomic_load(&L->stage)));
	}
	pthread_mutex_lock(&L->lock);
	snprintf(out->last_death, sizeof(out->last_death), "%s", L->last_death);
	pthread_mutex_unlock(&L->lock);
	return true;
}
