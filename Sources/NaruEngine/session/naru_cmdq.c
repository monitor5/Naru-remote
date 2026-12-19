/*
 * Main thread -> protocol thread request queue: input ring, layout, Suppress Output pacing.
 * Split out of naru_session.c (docs/refactor/architecture.md 4.1); structure follows FreeRDP's
 * client/Sample and client/SDL (Apache-2.0).
 */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <winpr/crt.h>
#include <winpr/synch.h>
#include <winpr/sysinfo.h>
#include <winpr/wlog.h>
#include <winpr/input.h>

#include <freerdp/freerdp.h>
#include <freerdp/constants.h>
#include <freerdp/error.h>
#include <freerdp/input.h>
#include <freerdp/version.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/codec/color.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/file.h>
#include <freerdp/utils/helpers.h>


#include "naru_internal.h"
#include "naru_drives.h" /* host setup: folder share requests */
#include "naru_input.h"    /* input safety: ring policy, sent state */

#define TAG CLIENT_TAG("naru")

/* ------------------------------------------------------------------------------------ */
/* main thread -> protocol thread requests                                              */
/* ------------------------------------------------------------------------------------ */

/* Input, resize and suppress-output calls arrive on the UI thread. Sending them there would
 * race with the protocol thread, which frees and re-creates the transport, settings copies,
 * gdi and channels on auto-reconnect and teardown. So they are queued here and sent by the
 * protocol thread between freerdp_check_event_handles() calls, only while connected. */

bool naru_cmd_init(naru_cmd_queue* q)
{
	pthread_mutex_init(&q->lock, NULL);
	q->head = q->count = q->dropped = 0;
	q->layout_pending = false;
	atomic_init(&q->want_suppress, -1);
	atomic_init(&q->want_suppress_changed_ms, 0);
	atomic_init(&q->desktop_changed_ms, 0);
	q->suppress_retry_due_ms = 0;
	q->event = CreateEventA(NULL, TRUE, FALSE, NULL);
	return q->event != NULL;
}

void naru_cmd_destroy(naru_cmd_queue* q)
{
	if (q->event)
		(void)CloseHandle(q->event);
	q->event = NULL;
	pthread_mutex_destroy(&q->lock);
}

void naru_cmd_wake(naru_cmd_queue* q)
{
	if (q->event)
		(void)SetEvent(q->event);
}

void naru_cmd_push(naru_session* s, const naru_cmd* c)
{
	if (!s)
		return;
	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	if (!atomic_load(&s->connected))
	{
		/* not connected (connecting / reconnecting): nothing is queued for a connection that
		 * may never come; a release lost here is covered by the resync after the reconnect
		 * (the button-up the window drops while not connected, too) */
		if (naru_cmd_is_release(c))
			q->resync_wanted = true;
		pthread_mutex_unlock(&q->lock);
		return;
	}
	/* input safety (naru_input.c): moves coalesce; when full, moves then presses go first,
	 * never a release */
	if (naru_ring_push(q, c, GetTickCount64()))
		naru_cmd_wake(q);
	pthread_mutex_unlock(&q->lock);
}

/* Forget queued input (reconnect / disconnect): keys pressed for a connection that is gone
 * must not reach the next one. Layout and suppression wishes are kept. */
void naru_cmd_clear_input(naru_session* s)
{
	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	naru_ring_discard(q); /* input safety: and release what the server believes is held */
	pthread_mutex_unlock(&q->lock);
}

/* NARU_INPUT_TRACE=1: every mouse button as it is queued ("q") and as it goes out ("tx"). */
bool naru_input_trace(void)
{
	static int on = -1;
	if (on < 0)
		on = getenv("NARU_INPUT_TRACE") != NULL;
	return on > 0;
}

static void naru_cmd_send_one(rdpInput* input, const naru_cmd* c)
{
	if (c->type == NARU_CMD_MOUSE && c->flags != PTR_FLAGS_MOVE && naru_input_trace())
		fprintf(stderr, "naru-input tx flags=0x%04x %u,%u t=%llu\n", c->flags, c->x, c->y,
		        (unsigned long long)GetTickCount64());
	switch (c->type)
	{
		case NARU_CMD_SCANCODE:
			(void)freerdp_input_send_keyboard_event_ex(input, c->down, c->repeat, c->code);
			break;
		case NARU_CMD_UNICODE:
			(void)freerdp_input_send_unicode_keyboard_event(input, c->flags, (UINT16)c->code);
			break;
		case NARU_CMD_MOUSE:
			(void)freerdp_input_send_mouse_event(input, c->flags, c->x, c->y);
			break;
		case NARU_CMD_XMOUSE:
			(void)freerdp_input_send_extended_mouse_event(input, c->flags, c->x, c->y);
			break;
		case NARU_CMD_FOCUS:
			(void)freerdp_input_send_focus_in_event(input, c->flags);
			break;
		case NARU_CMD_PAUSE:
			(void)freerdp_input_send_keyboard_pause_event(input);
			break;
		default:
			break;
	}
}

/* Suppress Output pacing: a server re-activating the session (every desktop resize, also
 * ones it starts itself) aborts on a Suppress Output that crosses its Deactivate All in
 * flight. Such resizes come in bursts right after a desktop change, and the UI's wish flaps
 * (occlusion while windows move), so a change is sent only once the wish has been stable for
 * NARU_SUPPRESS_SETTLE_MS and the desktop for NARU_SUPPRESS_AFTER_DESKTOP_MS. */
#define NARU_SUPPRESS_SETTLE_MS 250u
#define NARU_SUPPRESS_AFTER_DESKTOP_MS 1000u

static void naru_apply_suppress(naru_session* s);

static uint64_t naru_suppress_retry(rdpContext* context, void* userdata, FreeRDP_TimerID id,
                                    uint64_t timestamp, uint64_t interval)
{
	(void)context;
	(void)id;
	(void)timestamp;
	(void)interval;
	naru_session* s = (naru_session*)userdata;
	s->cmd.suppress_retry_due_ms = 0;
	if (atomic_load(&s->connected) && freerdp_is_active_state(s->context))
		naru_apply_suppress(s);
	return 0; /* one shot */
}

/* Output suppression: brings the server in line with what the UI wants. gdi->suppressOutput
 * is what gdi believes the server was last told (protocol thread only). */
static void naru_apply_suppress(naru_session* s)
{
	rdpGdi* gdi = s->context->gdi;
	const int want = atomic_load(&s->cmd.want_suppress);
	if (!gdi || want < 0)
		return;
	/* a layout just went out: the server deactivates / reactivates any moment now, and a
	 * Suppress Output arriving in between ends the connection on some servers. Applied by the
	 * drain after the desktop change (or 2 s later if the server ignores the layout). */
	if ((want != 0) == (gdi->suppressOutput != FALSE))
		return;
	const uint64_t now = GetTickCount64();
	uint64_t ready = atomic_load(&s->cmd.want_suppress_changed_ms) + NARU_SUPPRESS_SETTLE_MS;
	const uint64_t desk = atomic_load(&s->cmd.desktop_changed_ms) + NARU_SUPPRESS_AFTER_DESKTOP_MS;
	if (desk > ready)
		ready = desk;
	if (naru_monitors_reactivation_expected(s) && ready < now + 200)
		ready = now + 200;
	if (now < ready)
	{
		/* come back then (a timer lost to a reconnect is re-armed once it is overdue) */
		if (s->cmd.suppress_retry_due_ms == 0 || now > s->cmd.suppress_retry_due_ms + 1000)
		{
			if (freerdp_timer_add(s->context, (ready - now) * 1000000ull, naru_suppress_retry, s, true) != 0)
				s->cmd.suppress_retry_due_ms = ready;
		}
		return;
	}
	(void)gdi_send_suppress_output(gdi, want ? TRUE : FALSE);
}

static void naru_apply_layout(naru_session* s, const DISPLAY_CONTROL_MONITOR_LAYOUT* layout)
{
	bool ok = false;
	pthread_mutex_lock(&s->disp_lock);
	if (s->disp && s->disp_caps_received && s->disp->SendMonitorLayout)
		ok = s->disp->SendMonitorLayout(s->disp, 1, (DISPLAY_CONTROL_MONITOR_LAYOUT*)layout) ==
		     CHANNEL_RC_OK;
	pthread_mutex_unlock(&s->disp_lock);
	if (ok)
	{
		naru_stats_note_scale(s, layout->DesktopScaleFactor); /* stats */
		naru_monitors_note_single_sent(s);                     /* monitors */
	}
}

/* Protocol thread, while connected. */
void naru_cmd_drain(naru_session* s)
{
	naru_cmd_queue* q = &s->cmd;
	naru_cmd batch[64];

	/* Deactivation-reactivation (Deactivate All … Font Map; every server desktop resize and
	 * so every layout change): nothing may go out now. A server aborts on Suppress Output
	 * before activation (FreeRDP's does: "suppress output from client before activation,
	 * aborting") and drops input (a lost key-up = a stuck key). Everything stays queued; the
	 * PDUs that complete the reactivation run this loop again, which drains then. */
	if (!freerdp_is_active_state(s->context))
	{
		pthread_mutex_lock(&q->lock);
		(void)ResetEvent(q->event); /* a push after this sets it again (and is kept) */
		pthread_mutex_unlock(&q->lock);
		return;
	}

	for (;;)
	{
		uint32_t n = 0;
		uint32_t dropped = 0;
		bool have_layout = false;
		DISPLAY_CONTROL_MONITOR_LAYOUT layout;

		pthread_mutex_lock(&q->lock);
		const bool resync = q->resync_wanted;
		q->resync_wanted = false;
		n = naru_ring_pop(q, batch, ARRAYSIZE(batch), GetTickCount64());
		/* input safety: noted as sent before it goes out, under the lock, so a copy of the
		 * sent state (naru_session_copy_held_input) never misses a press that may reach the
		 * server; an up noted but lost with the link is covered by the reconnect's resync as
		 * before (the send result was never checked) */
		if (!resync)
		{
			for (uint32_t i = 0; i < n; i++)
				naru_input_sent_note(s->input_sent, &batch[i]);
		}
		if (q->layout_pending)
		{
			layout = q->layout;
			q->layout_pending = false;
			have_layout = true;
		}
		dropped = q->dropped;
		q->dropped = 0;
		if (q->count == 0)
			(void)ResetEvent(q->event); /* under the lock: a push after this sets it again */
		pthread_mutex_unlock(&q->lock);

		if (dropped)
			WLog_WARN(TAG, "input queue full, dropped %" PRIu32 " event(s)", dropped);
		rdpInput* input = s->context->input;
		/* input safety: first release what the server believes is still held (a reconnect,
		 * an overflow, a discard or the session this one replaced may have lost the ups), then
		 * the new input */
		if (resync && input)
		{
			naru_cmd rel[NARU_INPUT_RELEASE_MAX];
			uint32_t total = 0;
			for (int pass = 0; pass < 32; pass++)
			{
				pthread_mutex_lock(&q->lock);
				uint32_t r = 0;
				if (naru_input_sent_any_down(s->input_sent))
				{
					r = naru_input_sent_releases(s->input_sent, rel, ARRAYSIZE(rel));
					for (uint32_t i = 0; i < r; i++)
						naru_input_sent_note(s->input_sent, &rel[i]);
				}
				pthread_mutex_unlock(&q->lock);
				if (r == 0)
					break;
				for (uint32_t i = 0; i < r; i++)
					naru_cmd_send_one(input, &rel[i]);
				total += r;
			}
			if (total)
			{
				pthread_mutex_lock(&q->lock);
				q->resyncs++;
				pthread_mutex_unlock(&q->lock);
				WLog_INFO(TAG, "input resync: %" PRIu32 " release(s) sent", total);
			}
		}
		if (resync)
		{
			/* the batch popped with the resync is noted after the releases (its presses
			 * would otherwise be released again) */
			pthread_mutex_lock(&q->lock);
			for (uint32_t i = 0; i < n; i++)
				naru_input_sent_note(s->input_sent, &batch[i]);
			pthread_mutex_unlock(&q->lock);
		}
		for (uint32_t i = 0; i < n && input; i++)
			naru_cmd_send_one(input, &batch[i]);
		if (have_layout)
			naru_apply_layout(s, &layout);
		if (n < ARRAYSIZE(batch))
			break;
	}
	/* after the ResetEvent: a wish stored before it is seen here, one stored after it set
	 * the event again */
	naru_monitors_drain(s); /* monitors: a queued multi-monitor layout */
	naru_drives_drain(s); /* host setup: folder share / unshare requests */
	naru_apply_suppress(s);
}
