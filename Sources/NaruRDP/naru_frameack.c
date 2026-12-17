/*
 * RDPGFX frame acknowledgement policy (build/handoff/frame-ack.md).
 *
 * Why: a GFX server paces itself on RDPGFX_FRAME_ACKNOWLEDGE_PDUs. FreeRDP's shadow server lets
 * at most 8 frames go out unacknowledged (SHADOW_GFX_FRAMES_IN_FLIGHT), so its frame rate is
 * capped at about 8 / (RTT + server/client processing): 47.7 fps at RTT 150 ms on the bench,
 * 60 fps with the acknowledgements suspended. Windows' limit is not documented. Suspending the
 * acknowledgements (queueDepth = SUSPEND_FRAME_ACKNOWLEDGEMENT, MS-RDPEGFX 2.2.2.13) removes the
 * cap, but also the server's only back-pressure: on a link slower than the encoder the frames
 * then queue in TCP and the picture lags further and further behind.
 *
 * What this file does: it takes the acknowledgements over from rdpgfx (OnOpen's do_frame_acks
 * = FALSE) and sends them itself, through the channel's public FrameAcknowledge, from the
 * EndFrame callback. Policies ("/naru-frameack:<p>", env NARU_FRAMEACK overrides):
 *   off     - not touched: rdpgfx acknowledges after EndFrame, as before (also when FreeRDP's
 *             own "/gfx:frame-ack:off" is given).
 *   ack     - the same acknowledgement as rdpgfx, sent by us (A/B control for the others).
 *   early   - acknowledged before gdi's EndFrame work (surface -> primary copy, present).
 *   suspend - always suspended (= FreeRDP's frame-ack:off, but switchable).
 *   auto    - adaptive: normal acknowledgements; suspended only while
 *               the server-reported base RTT is high (>= NARU_FA_RTT_ON_MS), bandwidth is not
 *               known to be low, the measured queueing delay is low and the client keeps up;
 *             back to normal acknowledgements (and a back-off before trying again) as soon as
 *             the queueing delay or the client's own processing load rises.
 * Queueing delay: every RDPGFX_START_FRAME_PDU carries the server's UTC time of day in ms
 * (MS-RDPEGFX 2.2.2.11). (local UTC time when the drdynvc thread gets to the frame) - (server
 * time) is the one-way delay plus a constant clock offset; its rise above the running minimum
 * (two 10 s buckets) is the queueing delay in the network AND in the client's own channel queue.
 * Delay-based, like LEDBAT: it sees the TCP queue grow before the user does.
 *
 * Threads: OnOpen / StartFrame / EndFrame run on the drdynvc thread (one per connection);
 * naru_frameack_refresh runs on the protocol thread. Shared values are relaxed atomics.
 */
#include <inttypes.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <winpr/sysinfo.h>
#include <freerdp/config.h>
#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/log.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/autodetect.h>

#include "naru_internal.h"

#define TAG "com.naru.frameack"

/* Defaults of the adaptive policy; env overrides for experiments (frame-ack.md "how to rerun") */
#define NARU_FA_RTT_ON_MS 80u    /* suspend only at or above this server-reported RTT */
#define NARU_FA_RTT_OFF_MS 50u   /* ... and give it up below this one */
#define NARU_FA_BW_MIN_KBPS 8000u /* never suspend when the server measured less (0 = unknown) */
#define NARU_FA_Q_ON_MS 25u  /* queueing delay, p90 of the newest 32 frames, to allow suspending */
#define NARU_FA_Q_OFF_MS 40u /* ... and the lowest of the newest 12 frames above this ends it */
#define NARU_FA_BUSY_ON 0.50     /* client busy fraction (frame processing / wall) to allow */
#define NARU_FA_BUSY_OFF 0.80    /* ... and to end it */
#define NARU_FA_HOLD_MS 2000u    /* conditions must hold this long before suspending */
#define NARU_FA_BACKOFF_MS 20000u /* after a queueing / load exit; doubles up to the max */
#define NARU_FA_BACKOFF_MAX_MS 300000u
#define NARU_FA_DECIDE_MS 100u   /* decisions at most this often */
#define NARU_FA_BUCKET_MS 10000u /* base delay = min over the current and the previous bucket */

static unsigned env_u(const char* name, unsigned dflt)
{
	const char* v = getenv(name);
	if (!v || !*v)
		return dflt;
	char* end = NULL;
	const unsigned long x = strtoul(v, &end, 10);
	return (end && *end == '\0') ? (unsigned)x : dflt;
}

static int parse_policy(const char* v)
{
	if (!v)
		return -1;
	if (strcmp(v, "off") == 0)
		return NARU_FRAMEACK_OFF;
	if (strcmp(v, "ack") == 0)
		return NARU_FRAMEACK_ACK;
	if (strcmp(v, "early") == 0)
		return NARU_FRAMEACK_EARLY;
	if (strcmp(v, "suspend") == 0)
		return NARU_FRAMEACK_SUSPEND;
	if (strcmp(v, "auto") == 0)
		return NARU_FRAMEACK_AUTO;
	return -1;
}

bool naru_frameack_take_arg(naru_session* s, const char* arg)
{
	static const char prefix[] = "/naru-frameack:";
	if (!s || !arg || strncmp(arg, prefix, sizeof(prefix) - 1) != 0)
		return false;
	const int p = parse_policy(arg + sizeof(prefix) - 1);
	if (p >= 0)
		s->frameack.policy = p;
	else
		WLog_WARN(TAG, "unknown %s, ignored", arg);
	s->frameack.policy_set = true;
	return true;
}

static int effective_policy(naru_session* s)
{
	const int env = parse_policy(getenv("NARU_FRAMEACK"));
	if (env >= 0)
		return env;
	return s->frameack.policy_set ? s->frameack.policy : NARU_FRAMEACK_DEFAULT_POLICY;
}

/* ------------------------------------------------------------------------------------ */

static naru_session* session_from_gfx(RdpgfxClientContext* gfx)
{
	rdpGdi* gdi = gfx ? (rdpGdi*)gfx->custom : NULL;
	return gdi ? naru_from_context(gdi->context) : NULL;
}

static uint64_t now_ms(void)
{
	return GetTickCount64();
}

/* UTC milliseconds of the day, -1 when the clock cannot be read */
static int64_t utc_ms_of_day(void)
{
	struct timespec ts;
	if (clock_gettime(CLOCK_REALTIME, &ts) != 0)
		return -1;
	const int64_t ms = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
	return ms % 86400000;
}

/* MS-RDPEGFX 2.2.2.11: ms (10 bits) | s (6) | min (6) | h (10, from bit 22) */
static int64_t server_ms_of_day(uint32_t t)
{
	const uint32_t h = t >> 22, m = (t >> 16) & 0x3F, sec = (t >> 10) & 0x3F, ms = t & 0x3FF;
	if (h > 23 || m > 59 || sec > 59 || ms > 999)
		return -1;
	return (((int64_t)h * 60 + m) * 60 + sec) * 1000 + ms;
}

static void reset_delay(naru_frameack_state* fa)
{
	fa->base_cur = INT64_MAX;
	fa->base_prev = INT64_MAX;
	fa->bucket_start_ms = 0;
	fa->q_n = 0;
	fa->q_head = 0;
	fa->busy_ms = 0;
	fa->busy_window_start_ms = 0;
	fa->busy_frac = 0;
	fa->good_since_ms = 0;
	fa->ts_valid = 0;
	fa->ts_invalid = 0;
}

/* gfx thread: a StartFrame was taken from the channel queue */
static void note_start(naru_session* s, uint32_t timestamp)
{
	naru_frameack_state* fa = &s->frameack;
	const uint64_t now = now_ms();
	fa->frame_start_ms = now;
	const int64_t srv = server_ms_of_day(timestamp);
	const int64_t loc = utc_ms_of_day();
	/* Windows 11 (26300) sends 0 in every StartFrame (measured, frame-ack.md §4): no clock */
	if (timestamp == 0 || srv < 0 || loc < 0)
	{
		fa->ts_invalid++;
		return;
	}
	int64_t owd = loc - srv; /* + clock offset */
	if (owd > 43200000)
		owd -= 86400000;
	else if (owd < -43200000)
		owd += 86400000;

	if (fa->bucket_start_ms == 0 || now - fa->bucket_start_ms >= NARU_FA_BUCKET_MS)
	{
		/* a gap of two buckets (idle screen) forgets both */
		fa->base_prev = (fa->bucket_start_ms && now - fa->bucket_start_ms < 2 * NARU_FA_BUCKET_MS)
		                    ? fa->base_cur
		                    : INT64_MAX;
		fa->base_cur = INT64_MAX;
		fa->bucket_start_ms = now;
	}
	if (owd < fa->base_cur)
		fa->base_cur = owd;
	const int64_t base = fa->base_cur < fa->base_prev ? fa->base_cur : fa->base_prev;
	int64_t q = owd - base;
	if (q < 0)
		q = 0;
	if (q > 60000)
		q = 60000;
	fa->q_ring[fa->q_head] = (uint32_t)q;
	fa->q_head = (fa->q_head + 1) % NARU_FA_QRING;
	if (fa->q_n < NARU_FA_QRING)
		fa->q_n++;
	fa->ts_valid++;
	atomic_store_explicit(&fa->q_last_ms, (uint32_t)q, memory_order_relaxed);
	WLog_DBG(TAG, "start ts=0x%08" PRIx32 " srv=%" PRId64 " loc=%" PRId64 " owd=%" PRId64
	              " q=%" PRId64,
	         timestamp, srv, loc, owd, q);
}

/* lowest of the newest n samples: a queue that really builds lifts every sample, a single late
 * frame (encoder or scheduler hiccup) does not */
static uint32_t q_min_recent(const naru_frameack_state* fa, uint32_t n)
{
	if (fa->q_n == 0)
		return 0;
	if (n > fa->q_n)
		n = fa->q_n;
	uint32_t m = UINT32_MAX;
	for (uint32_t i = 0; i < n; i++)
	{
		const uint32_t v = fa->q_ring[(fa->q_head + NARU_FA_QRING - 1 - i) % NARU_FA_QRING];
		if (v < m)
			m = v;
	}
	return m;
}

static uint32_t q_p90(const naru_frameack_state* fa)
{
	if (fa->q_n == 0)
		return 0;
	uint32_t v[NARU_FA_QRING];
	const uint32_t n = fa->q_n;
	/* the newest n entries */
	for (uint32_t i = 0; i < n; i++)
		v[i] = fa->q_ring[(fa->q_head + NARU_FA_QRING - 1 - i) % NARU_FA_QRING];
	/* insertion sort, n <= 32 */
	for (uint32_t i = 1; i < n; i++)
	{
		const uint32_t x = v[i];
		uint32_t j = i;
		while (j > 0 && v[j - 1] > x)
		{
			v[j] = v[j - 1];
			j--;
		}
		v[j] = x;
	}
	return v[(n * 9) / 10 >= n ? n - 1 : (n * 9) / 10];
}

static UINT send_ack(RdpgfxClientContext* gfx, naru_frameack_state* fa, uint32_t frameId,
                     bool suspend)
{
	if (!gfx->FrameAcknowledge)
		return CHANNEL_RC_OK;
	RDPGFX_FRAME_ACKNOWLEDGE_PDU ack = { 0 };
	ack.frameId = frameId;
	ack.totalFramesDecoded = fa->total_decoded;
	/* MS-RDPEGFX 2.2.2.13: queueDepth counts unprocessed graphics BYTES buffered at the client.
	 * The drdynvc queue is not visible from here, so "unavailable" (0) is the truthful value. */
	ack.queueDepth = suspend ? SUSPEND_FRAME_ACKNOWLEDGEMENT : QUEUE_DEPTH_UNAVAILABLE;
	const UINT rc = gfx->FrameAcknowledge(gfx, &ack);
	if (rc != CHANNEL_RC_OK)
		WLog_WARN(TAG, "frame acknowledge %" PRIu32 " failed: %" PRIu32, frameId, rc);
	return rc;
}

static void set_mode(naru_frameack_state* fa, uint32_t mode, const char* why)
{
	if (atomic_load_explicit(&fa->mode, memory_order_relaxed) == mode)
		return;
	atomic_store_explicit(&fa->mode, mode, memory_order_relaxed);
	atomic_fetch_add_explicit(&fa->switches, 1, memory_order_relaxed);
	WLog_INFO(TAG, "frame acknowledgements %s (%s)",
	          mode == NARU_FRAMEACK_MODE_SUSPENDED ? "suspended" : "on", why);
}

/* gfx thread, once per EndFrame: what to send for this frame */
static bool decide_suspend(naru_frameack_state* fa, int policy)
{
	if (policy == NARU_FRAMEACK_SUSPEND)
		return true;
	if (policy != NARU_FRAMEACK_AUTO)
		return false;

	const bool suspended =
	    atomic_load_explicit(&fa->mode, memory_order_relaxed) == NARU_FRAMEACK_MODE_SUSPENDED;
	const uint64_t now = now_ms();
	if (now < fa->next_decision_ms)
		return suspended;
	fa->next_decision_ms = now + NARU_FA_DECIDE_MS;

	const uint32_t rtt = atomic_load_explicit(&fa->rtt_ms, memory_order_relaxed);
	const uint32_t bw = atomic_load_explicit(&fa->bw_kbps, memory_order_relaxed);
	const uint32_t q = q_p90(fa);
	const uint32_t qmin = q_min_recent(fa, 12);
	const double busy = fa->busy_frac;
	const bool clock_ok = fa->ts_valid >= 8 && fa->ts_invalid * 4 < fa->ts_valid;
	atomic_store_explicit(&fa->q_p90_ms, q, memory_order_relaxed);

	if (suspended)
	{
		const char* why = NULL;
		bool backoff = true;
		if (!clock_ok)
			why = "no usable server timestamps";
		else if (qmin > fa->q_off)
			why = "queueing delay rose";
		else if (busy > NARU_FA_BUSY_OFF)
			why = "client busy";
		else if (rtt < fa->rtt_off)
		{
			why = "RTT low";
			backoff = false;
		}
		if (why)
		{
			if (backoff)
			{
				fa->backoff_ms = fa->backoff_ms ? fa->backoff_ms * 2 : NARU_FA_BACKOFF_MS;
				if (fa->backoff_ms > NARU_FA_BACKOFF_MAX_MS)
					fa->backoff_ms = NARU_FA_BACKOFF_MAX_MS;
				fa->backoff_until_ms = now + fa->backoff_ms;
			}
			fa->good_since_ms = 0;
			WLog_INFO(TAG, "leaving suspend: %s (q90 %" PRIu32 " ms, qmin %" PRIu32
			               " ms, busy %.2f, rtt %" PRIu32 " ms, back-off %" PRIu64 " ms)",
			          why, q, qmin, busy, rtt, backoff ? fa->backoff_ms : 0);
			return false;
		}
		return true;
	}

	const bool good = clock_ok && rtt >= fa->rtt_on && (bw == 0 || bw >= fa->bw_min) &&
	                  q <= fa->q_on && busy <= NARU_FA_BUSY_ON && now >= fa->backoff_until_ms;
	if (!good)
	{
		fa->good_since_ms = 0;
		return false;
	}
	if (fa->good_since_ms == 0)
		fa->good_since_ms = now;
	if (now - fa->good_since_ms < NARU_FA_HOLD_MS)
		return false;
	WLog_INFO(TAG, "suspending: rtt %" PRIu32 " ms, bw %" PRIu32 " kbit/s, q90 %" PRIu32
	               " ms, busy %.2f",
	          rtt, bw, q, busy);
	return true;
}

/* ------------------------------------------------------------------------------------ */
/* RDPGFX hooks (drdynvc thread)                                                         */
/* ------------------------------------------------------------------------------------ */

/* gdi installs the same functions for every session: one copy, as naru_stats.c does */
static _Atomic(pcRdpgfxStartFrame) g_orig_start = NULL;
static _Atomic(pcRdpgfxEndFrame) g_orig_end = NULL;
static _Atomic(pcRdpgfxOnOpen) g_orig_open = NULL;

static UINT fa_on_open(RdpgfxClientContext* gfx, BOOL* do_caps_advertise, BOOL* do_frame_acks)
{
	const pcRdpgfxOnOpen orig = atomic_load_explicit(&g_orig_open, memory_order_relaxed);
	UINT rc = CHANNEL_RC_OK;
	if (orig)
		rc = orig(gfx, do_caps_advertise, do_frame_acks);
	naru_session* s = session_from_gfx(gfx);
	if (s && s->frameack.active && do_frame_acks && *do_frame_acks)
	{
		*do_frame_acks = FALSE; /* ours from now on (fa_end_frame) */
		s->frameack.own_acks = true;
	}
	return rc;
}

static UINT fa_start_frame(RdpgfxClientContext* gfx, const RDPGFX_START_FRAME_PDU* pdu)
{
	const pcRdpgfxStartFrame orig = atomic_load_explicit(&g_orig_start, memory_order_relaxed);
	naru_session* s = session_from_gfx(gfx);
	if (s && pdu && s->frameack.active)
	{
		naru_frameack_state* fa = &s->frameack;
		/* frame ids restart after a graphics reset (shadow: encoder reset): the server may have
		 * forgotten the suspension, so the next EndFrame states our mode again */
		if (fa->have_frame_id && pdu->frameId < fa->last_frame_id &&
		    atomic_load_explicit(&fa->mode, memory_order_relaxed) == NARU_FRAMEACK_MODE_SUSPENDED)
		{
			atomic_store_explicit(&fa->mode, NARU_FRAMEACK_MODE_ACK, memory_order_relaxed);
			fa->good_since_ms = 0;
			WLog_INFO(TAG, "frame ids restarted (%" PRIu32 " -> %" PRIu32 "): suspension restated",
			          fa->last_frame_id, pdu->frameId);
		}
		fa->last_frame_id = pdu->frameId;
		fa->have_frame_id = true;
		note_start(s, pdu->timestamp);
	}
	return orig ? orig(gfx, pdu) : CHANNEL_RC_OK;
}

static UINT fa_end_frame(RdpgfxClientContext* gfx, const RDPGFX_END_FRAME_PDU* pdu)
{
	const pcRdpgfxEndFrame orig = atomic_load_explicit(&g_orig_end, memory_order_relaxed);
	naru_session* s = session_from_gfx(gfx);
	if (!s || !pdu || !s->frameack.active || !s->frameack.own_acks)
		return orig ? orig(gfx, pdu) : CHANNEL_RC_OK;

	naru_frameack_state* fa = &s->frameack;
	const int policy = fa->policy_eff;
	fa->total_decoded++;

	if (policy == NARU_FRAMEACK_EARLY)
		(void)send_ack(gfx, fa, pdu->frameId, false);

	const UINT rc = orig ? orig(gfx, pdu) : CHANNEL_RC_OK;

	if (fa->test_slow_ms)
		usleep(fa->test_slow_ms * 1000u);

	/* client load: time from taking the StartFrame to here, over ~1 s windows */
	const uint64_t now = now_ms();
	if (fa->frame_start_ms && now >= fa->frame_start_ms)
		fa->busy_ms += now - fa->frame_start_ms;
	if (fa->busy_window_start_ms == 0)
		fa->busy_window_start_ms = now;
	else if (now - fa->busy_window_start_ms >= 1000)
	{
		fa->busy_frac = (double)fa->busy_ms / (double)(now - fa->busy_window_start_ms);
		fa->busy_ms = 0;
		fa->busy_window_start_ms = now;
	}

	if (policy == NARU_FRAMEACK_EARLY)
		return rc;

	const bool want_suspend = decide_suspend(fa, policy);
	const bool suspended =
	    atomic_load_explicit(&fa->mode, memory_order_relaxed) == NARU_FRAMEACK_MODE_SUSPENDED;
	if (want_suspend)
	{
		/* one SUSPEND acknowledgement; nothing after it (MS-RDPEGFX 2.2.2.13) */
		if (!suspended)
		{
			(void)send_ack(gfx, fa, pdu->frameId, true);
			set_mode(fa, NARU_FRAMEACK_MODE_SUSPENDED, policy == NARU_FRAMEACK_SUSPEND
			                                               ? "policy suspend"
			                                               : "adaptive");
		}
	}
	else
	{
		/* a normal acknowledgement; after a suspension it opts back in (2.2.2.13) */
		(void)send_ack(gfx, fa, pdu->frameId, false);
		if (suspended)
			set_mode(fa, NARU_FRAMEACK_MODE_ACK, "adaptive");
	}
	return rc;
}

void naru_frameack_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e)
{
	if (!s || !e || strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) != 0)
		return;
	RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
	if (!gfx)
		return;
	naru_frameack_state* fa = &s->frameack;

	int policy = effective_policy(s);
	/* FreeRDP's own "/gfx:frame-ack:off": leave rdpgfx alone, it suspends by itself */
	if (s->context && s->context->settings &&
	    freerdp_settings_get_bool(s->context->settings, FreeRDP_GfxSuspendFrameAck))
		policy = NARU_FRAMEACK_OFF;

	fa->policy_eff = policy;
	fa->active = policy != NARU_FRAMEACK_OFF;
	fa->own_acks = false;
	fa->have_frame_id = false;
	fa->total_decoded = 0;
	fa->next_decision_ms = 0;
	fa->frame_start_ms = 0;
	reset_delay(fa);
	fa->rtt_on = env_u("NARU_FRAMEACK_RTT_ON", NARU_FA_RTT_ON_MS);
	fa->rtt_off = env_u("NARU_FRAMEACK_RTT_OFF", NARU_FA_RTT_OFF_MS);
	fa->bw_min = env_u("NARU_FRAMEACK_BW_MIN", NARU_FA_BW_MIN_KBPS);
	fa->q_on = env_u("NARU_FRAMEACK_Q_ON", NARU_FA_Q_ON_MS);
	fa->q_off = env_u("NARU_FRAMEACK_Q_OFF", NARU_FA_Q_OFF_MS);
	fa->test_slow_ms = env_u("NARU_FRAMEACK_TEST_SLOW_MS", 0); /* bench only: slow client */
	atomic_store_explicit(&fa->mode,
	                      fa->active ? NARU_FRAMEACK_MODE_ACK : NARU_FRAMEACK_MODE_ENGINE,
	                      memory_order_relaxed);
	atomic_store_explicit(&fa->policy_out, (uint32_t)policy, memory_order_relaxed);
	if (!fa->active)
		return;

	if (gfx->OnOpen != fa_on_open)
	{
		atomic_store_explicit(&g_orig_open, gfx->OnOpen, memory_order_relaxed);
		gfx->OnOpen = fa_on_open;
	}
	if (gfx->StartFrame && gfx->StartFrame != fa_start_frame)
	{
		atomic_store_explicit(&g_orig_start, gfx->StartFrame, memory_order_relaxed);
		gfx->StartFrame = fa_start_frame;
	}
	/* after naru_stats wrapped EndFrame: we call its wrapper, which calls gdi */
	if (gfx->EndFrame && gfx->EndFrame != fa_end_frame)
	{
		atomic_store_explicit(&g_orig_end, gfx->EndFrame, memory_order_relaxed);
		gfx->EndFrame = fa_end_frame;
	}
	WLog_INFO(TAG, "frame acknowledgement policy %d", policy);
}

/* protocol thread, from the stats refresh */
void naru_frameack_refresh(naru_session* s, naru_stats* o)
{
	if (!s || !o)
		return;
	naru_frameack_state* fa = &s->frameack;
	/* the path's RTT, not RTT + queue: the server's base (lowest) RTT when it reports one. The
	 * average grows with the queue that suspending can build (10 Mbit/s full motion at RTT 50:
	 * average 84-89 ms, measured), so gating on it would suspend exactly when it should not. */
	uint32_t rtt = o->rtt_ms;
	const rdpAutoDetect* ad = s->context ? s->context->autodetect : NULL;
	if (ad && ad->netCharBaseRTT > 0 && ad->netCharBaseRTT < rtt)
		rtt = ad->netCharBaseRTT;
	atomic_store_explicit(&fa->rtt_ms, rtt, memory_order_relaxed);
	atomic_store_explicit(&fa->bw_kbps, o->bandwidth_kbps, memory_order_relaxed);
	o->frame_ack_policy = atomic_load_explicit(&fa->policy_out, memory_order_relaxed);
	o->frame_ack_mode = atomic_load_explicit(&fa->mode, memory_order_relaxed);
	o->frame_ack_switches = atomic_load_explicit(&fa->switches, memory_order_relaxed);
	o->frame_queue_ms = atomic_load_explicit(&fa->q_last_ms, memory_order_relaxed);
}
