/*
 * Session lifecycle, graphics, pointer and input plumbing on top of FreeRDP 3.
 * Structure follows FreeRDP's client/Sample and client/SDL (Apache-2.0).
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
#include "naru_colour.h" /* colour (hdr.md) */
#include "naru_drives.h" /* host setup: folder hot-add */
#include "naru_liveness.h" /* liveness (build/handoff/liveness.md) */
#include "naru_input.h"    /* input safety: ring policy, sent state */

#define TAG CLIENT_TAG("naru")

/* ------------------------------------------------------------------------------------ */
/* helpers                                                                              */
/* ------------------------------------------------------------------------------------ */

static void naru_set_state(naru_session* s, naru_state state, const naru_disconnect_info* info)
{
	atomic_store(&s->state, (int)state);
	/* never re-enable input after the user asked to disconnect */
	atomic_store(&s->connected, state == NARU_STATE_CONNECTED && !atomic_load(&s->user_abort));
	if (s->cb.state_changed)
		s->cb.state_changed(s->cb.user, state, info);
}

static void naru_status(naru_session* s, const char* message)
{
	if (s->cb.status_message)
		s->cb.status_message(s->cb.user, message);
}

static void copy_str(char* dst, size_t cap, const char* src)
{
	if (!dst || cap == 0)
		return;
	if (!src)
		src = "";
	strncpy(dst, src, cap - 1);
	dst[cap - 1] = '\0';
}

/* ------------------------------------------------------------------------------------ */
/* graphics                                                                             */
/* ------------------------------------------------------------------------------------ */

static void naru_announce_desktop(naru_session* s)
{
	rdpGdi* gdi = s->context->gdi;
	if (!gdi || !gdi->primary_buffer)
		return;
	/* A newly allocated framebuffer is not black (FreeRDP leaves it bright); nothing has
	 * been painted into it yet, so clear it — otherwise a client that shows it before the
	 * first update flashes. A buffer that merely gets announced again keeps its picture. */
	if (gdi->primary_buffer != s->announced_fb || gdi->width != s->announced_w ||
	    gdi->height != s->announced_h)
	{
		memset(gdi->primary_buffer, 0, (size_t)gdi->stride * (size_t)gdi->height);
		s->announced_fb = gdi->primary_buffer;
		s->announced_w = gdi->width;
		s->announced_h = gdi->height;
	}
	naru_stats_note_desktop(s, (uint32_t)gdi->width, (uint32_t)gdi->height); /* stats */
	if (s->cb.desktop_resized)
		s->cb.desktop_resized(s->cb.user, gdi->primary_buffer, (uint32_t)gdi->width,
		                      (uint32_t)gdi->height, gdi->stride);
	naru_monitors_desktop_changed(s, (uint32_t)gdi->width, (uint32_t)gdi->height); /* monitors */
	atomic_store(&s->cmd.desktop_changed_ms, GetTickCount64()); /* suppress pacing */
}

static BOOL naru_begin_paint(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (hwnd->invalid)
		hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

static BOOL naru_end_paint(rdpContext* context)
{
	naru_session* s = naru_from_context(context);
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;

	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (gdi->suppressOutput || !hwnd->invalid || hwnd->invalid->null)
		return TRUE;
	naru_stats_note_paint(s); /* stats: a paint cycle that changed pixels */

	const INT32 n = hwnd->ninvalid;
	if (n < 1 || !s->cb.frame_updated)
		return TRUE;

	naru_rect stack_rects[64];
	naru_rect* rects = stack_rects;
	if (n > 64)
	{
		rects = (naru_rect*)malloc(sizeof(naru_rect) * (size_t)n);
		if (!rects)
			return FALSE;
	}

	uint32_t count = 0;
	for (INT32 i = 0; i < n; i++)
	{
		const GDI_RGN* r = &hwnd->cinvalid[i];
		INT32 x = r->x, y = r->y, w = r->w, h = r->h;
		if (x < 0)
		{
			w += x;
			x = 0;
		}
		if (y < 0)
		{
			h += y;
			y = 0;
		}
		if (x + w > gdi->width)
			w = gdi->width - x;
		if (y + h > gdi->height)
			h = gdi->height - y;
		if (w <= 0 || h <= 0)
			continue;
		rects[count].x = x;
		rects[count].y = y;
		rects[count].w = w;
		rects[count].h = h;
		count++;
	}

	if (count > 0)
		s->cb.frame_updated(s->cb.user, rects, count);

	if (rects != stack_rects)
		free(rects);

	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

static BOOL naru_desktop_resize(rdpContext* context)
{
	naru_session* s = naru_from_context(context);
	rdpSettings* settings = context->settings;
	rdpGdi* gdi = context->gdi;
	if (!gdi)
		return FALSE;

	if (!gdi_resize(gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
	                freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight)))
		return FALSE;

	naru_announce_desktop(s);
	return TRUE;
}

static BOOL naru_play_sound(rdpContext* context, const PLAY_SOUND_UPDATE* play_sound)
{
	(void)context;
	(void)play_sound;
	return TRUE;
}

static BOOL naru_set_keyboard_indicators(rdpContext* context, UINT16 led_flags)
{
	naru_session* s = naru_from_context(context);
	if (s->cb.keyboard_indicators)
		s->cb.keyboard_indicators(s->cb.user, led_flags);
	return TRUE;
}

static BOOL naru_set_keyboard_ime_status(rdpContext* context, UINT16 imeId, UINT32 imeState,
                                         UINT32 imeConvMode)
{
	(void)context;
	(void)imeId;
	(void)imeState;
	(void)imeConvMode;
	return TRUE;
}

/* ------------------------------------------------------------------------------------ */
/* pointer                                                                              */
/* ------------------------------------------------------------------------------------ */

static BOOL naru_pointer_new(rdpContext* context, rdpPointer* pointer)
{
	(void)context;
	(void)pointer;
	return TRUE;
}

static void naru_pointer_free(rdpContext* context, rdpPointer* pointer)
{
	(void)context;
	(void)pointer;
}

static BOOL naru_pointer_set(rdpContext* context, rdpPointer* pointer)
{
	naru_session* s = naru_from_context(context);
	if (!s->cb.pointer_set || !context->gdi)
		return TRUE;

	const uint32_t w = pointer->width;
	const uint32_t h = pointer->height;
	if (w == 0 || h == 0 || w > 1024 || h > 1024)
	{
		if (s->cb.pointer_hidden)
			s->cb.pointer_hidden(s->cb.user);
		return TRUE;
	}

	const size_t need = (size_t)w * h * 4;
	if (need > s->pointer_cap)
	{
		uint8_t* nb = (uint8_t*)realloc(s->pointer_buf, need);
		if (!nb)
			return FALSE;
		s->pointer_buf = nb;
		s->pointer_cap = need;
	}
	memset(s->pointer_buf, 0, need);

	if (!freerdp_image_copy_from_pointer_data(s->pointer_buf, PIXEL_FORMAT_BGRA32, w * 4, 0, 0, w,
	                                          h, pointer->xorMaskData, pointer->lengthXorMask,
	                                          pointer->andMaskData, pointer->lengthAndMask,
	                                          pointer->xorBpp, &context->gdi->palette))
		return FALSE;

	s->cb.pointer_set(s->cb.user, s->pointer_buf, w, h, pointer->xPos, pointer->yPos);
	return TRUE;
}

static BOOL naru_pointer_set_null(rdpContext* context)
{
	naru_session* s = naru_from_context(context);
	if (s->cb.pointer_hidden)
		s->cb.pointer_hidden(s->cb.user);
	return TRUE;
}

static BOOL naru_pointer_set_default(rdpContext* context)
{
	naru_session* s = naru_from_context(context);
	if (s->cb.pointer_default)
		s->cb.pointer_default(s->cb.user);
	return TRUE;
}

static BOOL naru_pointer_set_position(rdpContext* context, UINT32 x, UINT32 y)
{
	(void)context;
	(void)x;
	(void)y;
	return TRUE;
}

static void naru_register_pointer(rdpGraphics* graphics)
{
	rdpPointer pointer = { 0 };
	pointer.size = sizeof(rdpPointer);
	pointer.New = naru_pointer_new;
	pointer.Free = naru_pointer_free;
	pointer.Set = naru_pointer_set;
	pointer.SetNull = naru_pointer_set_null;
	pointer.SetDefault = naru_pointer_set_default;
	pointer.SetPosition = naru_pointer_set_position;
	graphics_register_pointer(graphics, &pointer);
}

/* ------------------------------------------------------------------------------------ */
/* channels                                                                             */
/* ------------------------------------------------------------------------------------ */

static UINT naru_disp_caps(DispClientContext* disp, UINT32 maxNumMonitors,
                           UINT32 maxMonitorAreaFactorA, UINT32 maxMonitorAreaFactorB)
{
	naru_session* s = (naru_session*)disp->custom;
	(void)maxMonitorAreaFactorA;
	(void)maxMonitorAreaFactorB;
	if (!s)
		return CHANNEL_RC_OK;
	pthread_mutex_lock(&s->disp_lock);
	s->disp_caps_received = true;
	s->disp_max_monitors = maxNumMonitors;
	pthread_mutex_unlock(&s->disp_lock);
	naru_monitors_note_caps(s, maxNumMonitors, maxMonitorAreaFactorA, maxMonitorAreaFactorB); /* monitors */
	return CHANNEL_RC_OK;
}

#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
static void naru_on_audio_format(void* ctx, const AudioFormatChangedEventArgs* e)
{
	naru_stats_audio_format(naru_from_context((rdpContext*)ctx), e);
}
#endif

static void naru_on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	naru_session* s = naru_from_context(context);

	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		DispClientContext* disp = (DispClientContext*)e->pInterface;
		pthread_mutex_lock(&s->disp_lock);
		s->disp = disp;
		s->disp_caps_received = false;
		disp->custom = s;
		disp->DisplayControlCaps = naru_disp_caps;
		pthread_mutex_unlock(&s->disp_lock);
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		naru_clipboard* clip = naru_clipboard_attach(s, (CliprdrClientContext*)e->pInterface);
		pthread_mutex_lock(&s->clip_lock);
		s->clipboard = clip;
		pthread_mutex_unlock(&s->clip_lock);
	}
	else
	{
		freerdp_client_OnChannelConnectedEventHandler(ctx, e);
		naru_stats_channel_connected(s, e); /* stats: wraps RDPGFX callbacks */
		naru_monitors_channel_connected(s, e); /* monitors: wraps ResetGraphics */
		naru_frameack_channel_connected(s, e); /* frame acks (naru_frameack.c) */
		naru_drives_channel_connected(s, e); /* host setup: rdpdr context */
	}
}

static void naru_on_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	naru_session* s = naru_from_context(context);

	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		pthread_mutex_lock(&s->disp_lock);
		s->disp = NULL;
		s->disp_caps_received = false;
		pthread_mutex_unlock(&s->disp_lock);
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		pthread_mutex_lock(&s->clip_lock);
		naru_clipboard* clip = s->clipboard;
		s->clipboard = NULL;
		pthread_mutex_unlock(&s->clip_lock);
		if (clip)
			naru_clipboard_detach(clip, (CliprdrClientContext*)e->pInterface);
	}
	else
	{
		naru_stats_channel_disconnected(s, e); /* stats */
		naru_drives_channel_disconnected(s, e); /* host setup */
		freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
	}
}

/* ------------------------------------------------------------------------------------ */
/* main thread -> protocol thread requests                                              */
/* ------------------------------------------------------------------------------------ */

/* Input, resize and suppress-output calls arrive on the UI thread. Sending them there would
 * race with the protocol thread, which frees and re-creates the transport, settings copies,
 * gdi and channels on auto-reconnect and teardown. So they are queued here and sent by the
 * protocol thread between freerdp_check_event_handles() calls, only while connected. */

static bool naru_cmd_init(naru_cmd_queue* q)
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

static void naru_cmd_destroy(naru_cmd_queue* q)
{
	if (q->event)
		(void)CloseHandle(q->event);
	q->event = NULL;
	pthread_mutex_destroy(&q->lock);
}

static void naru_cmd_wake(naru_cmd_queue* q)
{
	if (q->event)
		(void)SetEvent(q->event);
}

static void naru_cmd_push(naru_session* s, const naru_cmd* c)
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
static void naru_cmd_clear_input(naru_session* s)
{
	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	naru_ring_discard(q); /* input safety: and release what the server believes is held */
	pthread_mutex_unlock(&q->lock);
}

/* NARU_INPUT_TRACE=1: every mouse button as it is queued ("q") and as it goes out ("tx"). */
static bool naru_input_trace(void)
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
static void naru_cmd_drain(naru_session* s)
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
		 * an overflow or a discard may have lost the ups), then the new input */
		if (resync && input && naru_input_sent_any_down(s->input_sent))
		{
			naru_cmd rel[NARU_INPUT_RELEASE_MAX];
			uint32_t total = 0;
			for (int pass = 0; pass < 32 && naru_input_sent_any_down(s->input_sent); pass++)
			{
				const uint32_t r = naru_input_sent_releases(s->input_sent, rel, ARRAYSIZE(rel));
				for (uint32_t i = 0; i < r; i++)
				{
					naru_cmd_send_one(input, &rel[i]);
					naru_input_sent_note(s->input_sent, &rel[i]);
				}
				total += r;
			}
			pthread_mutex_lock(&q->lock);
			q->resyncs++;
			pthread_mutex_unlock(&q->lock);
			WLog_INFO(TAG, "input resync: %" PRIu32 " release(s) sent", total);
		}
		for (uint32_t i = 0; i < n && input; i++)
		{
			naru_cmd_send_one(input, &batch[i]);
			naru_input_sent_note(s->input_sent, &batch[i]); /* input safety */
		}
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

/* ------------------------------------------------------------------------------------ */
/* connection callbacks                                                                 */
/* ------------------------------------------------------------------------------------ */

static BOOL naru_pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	rdpSettings* settings = context->settings;

	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
		return FALSE;
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH))
		return FALSE;

	if (PubSub_SubscribeChannelConnected(context->pubSub, naru_on_channel_connected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, naru_on_channel_disconnected) < 0)
		return FALSE;
#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
	if (PubSub_SubscribeAudioFormatChanged(context->pubSub, naru_on_audio_format) < 0)
		return FALSE;
#endif
	naru_monitors_pre_connect(naru_from_context(context)); /* monitors: RemoteMonitors */
	naru_codec_pre_connect(naru_from_context(context));    /* codec: AV1 policy (naru_codec.c) */
	naru_liveness_pre_connect(naru_from_context(context)); /* liveness: I/O wrappers, heartbeat */
	return TRUE;
}

static BOOL naru_post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	naru_session* s = naru_from_context(context);

	if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;

	naru_register_pointer(context->graphics);

	context->update->BeginPaint = naru_begin_paint;
	context->update->EndPaint = naru_end_paint;
	context->update->DesktopResize = naru_desktop_resize;
	context->update->PlaySound = naru_play_sound;
	context->update->SetKeyboardIndicators = naru_set_keyboard_indicators;
	context->update->SetKeyboardImeStatus = naru_set_keyboard_ime_status;

	naru_announce_desktop(s);
	naru_stats_post_connect(s); /* stats: wraps SurfaceBits/BitmapUpdate, starts timer */
	return TRUE;
}

static void naru_post_disconnect(freerdp* instance)
{
	if (!instance || !instance->context)
		return;
	rdpContext* context = instance->context;
	naru_session* s = naru_from_context(context);

	atomic_store(&s->connected, false);
	naru_stats_post_disconnect(s); /* stats */
	PubSub_UnsubscribeChannelConnected(context->pubSub, naru_on_channel_connected);
	PubSub_UnsubscribeChannelDisconnected(context->pubSub, naru_on_channel_disconnected);
	gdi_free(instance);
	s->announced_fb = NULL; /* the next buffer is new even if malloc reuses the address */
}

static BOOL naru_authenticate(freerdp* instance, char** username, char** password, char** domain,
                              rdp_auth_reason reason)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.authenticate)
		return FALSE;

	naru_credentials* creds = (naru_credentials*)calloc(1, sizeof(naru_credentials));
	if (!creds)
		return FALSE;

	switch (reason)
	{
		case GW_AUTH_HTTP:
		case GW_AUTH_RDG:
		case GW_AUTH_RPC:
			creds->kind = NARU_AUTH_GATEWAY;
			break;
		case AUTH_SMARTCARD_PIN:
			creds->kind = NARU_AUTH_SMARTCARD_PIN;
			break;
		case AUTH_NLA:
		case AUTH_TLS:
		case AUTH_RDP:
		case AUTH_RDSTLS:
			creds->kind = NARU_AUTH_SERVER;
			break;
		default:
			creds->kind = NARU_AUTH_OTHER;
			break;
	}
	copy_str(creds->username, sizeof(creds->username), username ? *username : NULL);
	copy_str(creds->domain, sizeof(creds->domain), domain ? *domain : NULL);

	naru_liveness_prompt(s, true); /* liveness: no attempt deadline while the user decides */
	bool ok = s->cb.authenticate(s->cb.user, creds);
	naru_liveness_prompt(s, false);
	if (atomic_load(&s->user_abort))
		ok = false; /* the session was closed while the prompt was up */
	if (ok)
	{
		if (username)
		{
			free(*username);
			*username = _strdup(creds->username);
		}
		if (domain)
		{
			free(*domain);
			*domain = creds->domain[0] ? _strdup(creds->domain) : NULL;
		}
		if (password)
		{
			free(*password);
			*password = _strdup(creds->password);
		}
	}
	memset(creds, 0, sizeof(*creds));
	free(creds);
	return ok ? TRUE : FALSE;
}

static DWORD naru_verify_certificate(freerdp* instance, const char* host, UINT16 port,
                                     const char* common_name, const char* subject,
                                     const char* issuer, const char* fingerprint, DWORD flags)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.verify_certificate)
		return 0;
	naru_certificate cert = { 0 };
	cert.host = host;
	cert.port = port;
	cert.common_name = common_name;
	cert.subject = subject;
	cert.issuer = issuer;
	cert.fingerprint = fingerprint;
	cert.flags = flags;
	cert.changed = false;
	naru_liveness_prompt(s, true); /* liveness */
	const DWORD d = (DWORD)s->cb.verify_certificate(s->cb.user, &cert);
	naru_liveness_prompt(s, false);
	return atomic_load(&s->user_abort) ? 0 : d; /* closed while the prompt was up: reject */
}

static DWORD naru_verify_changed_certificate(freerdp* instance, const char* host, UINT16 port,
                                             const char* common_name, const char* subject,
                                             const char* issuer, const char* new_fingerprint,
                                             const char* old_subject, const char* old_issuer,
                                             const char* old_fingerprint, DWORD flags)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.verify_certificate)
		return 0;
	naru_certificate cert = { 0 };
	cert.host = host;
	cert.port = port;
	cert.common_name = common_name;
	cert.subject = subject;
	cert.issuer = issuer;
	cert.fingerprint = new_fingerprint;
	cert.flags = flags;
	cert.changed = true;
	cert.old_subject = old_subject;
	cert.old_issuer = old_issuer;
	cert.old_fingerprint = old_fingerprint;
	naru_liveness_prompt(s, true); /* liveness */
	const DWORD d = (DWORD)s->cb.verify_certificate(s->cb.user, &cert);
	naru_liveness_prompt(s, false);
	return atomic_load(&s->user_abort) ? 0 : d;
}

static int naru_logon_error_info(freerdp* instance, UINT32 data, UINT32 type)
{
	naru_session* s = naru_from_context(instance->context);
	const char* str_data = freerdp_get_logon_error_info_data(data);
	const char* str_type = freerdp_get_logon_error_info_type(type);
	char msg[256];
	snprintf(msg, sizeof(msg), "%s (%s)", str_type ? str_type : "", str_data ? str_data : "");
	naru_status(s, msg);
	return 1;
}

/* Called by FreeRDP before every reconnect attempt; returns the delay before the next. */
static SSIZE_T naru_retry_dialog(freerdp* instance, const char* what, size_t current,
                                 void* userarg)
{
	naru_session* s = naru_from_context(instance->context);
	(void)userarg;
	if (atomic_load(&s->user_abort))
		return -1;

	const UINT32 max =
	    freerdp_settings_get_uint32(instance->context->settings, FreeRDP_AutoReconnectMaxRetries);
	char msg[160];
	snprintf(msg, sizeof(msg), "Reconnecting (%s) — attempt %zu of %u", what ? what : "connection",
	         current + 1, (unsigned)max);
	naru_status(s, msg);

	/* quick first retries, then back off to 5 s */
	if (current < 2)
		return 500;
	if (current < 5)
		return 2000;
	return 5000;
}

/* FreeRDP's auto-reconnect (used while the liveness switch is off). */
static BOOL naru_reconnect_keepalive(freerdp* instance)
{
	naru_session* s = naru_from_context(instance->context);
	if (atomic_load(&s->user_abort))
	{
		freerdp_abort_connect_context(instance->context);
		return FALSE;
	}
	return TRUE;
}

/* ------------------------------------------------------------------------------------ */
/* client entry points                                                                  */
/* ------------------------------------------------------------------------------------ */

static BOOL naru_client_global_init(void)
{
	return TRUE;
}

static void naru_client_global_uninit(void)
{
}

static BOOL naru_client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = naru_pre_connect;
	instance->PostConnect = naru_post_connect;
	instance->PostDisconnect = naru_post_disconnect;
	instance->AuthenticateEx = naru_authenticate;
	instance->VerifyCertificateEx = naru_verify_certificate;
	instance->VerifyChangedCertificateEx = naru_verify_changed_certificate;
	instance->LogonErrorInfo = naru_logon_error_info;
	instance->RetryDialog = naru_retry_dialog;
	instance->GetAccessToken = client_failsafe_get_access_token;
	naru_stats_client_new(instance); /* stats: counts drdynvc bytes on the main connection */
	return TRUE;
}

static void naru_client_free(freerdp* instance, rdpContext* context)
{
	(void)instance;
	(void)context;
}

static int naru_client_start(rdpContext* context)
{
	(void)context;
	return 0;
}

static int naru_client_stop(rdpContext* context)
{
	(void)context;
	return 0;
}

static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_config_lock = PTHREAD_MUTEX_INITIALIZER;
static char* g_config_path = NULL;

static void naru_global_init(void)
{
	/* Config (known hosts, …) lives in ~/Library/… or ~/.config under "naru". */
	(void)freerdp_setApplicationDetails("Naru", "Naru", 1);
	WLog_SetLogLevel(WLog_GetRoot(), WLOG_WARN);
	naru_register_image_scaler();
}

/* ------------------------------------------------------------------------------------ */
/* protocol thread                                                                      */
/* ------------------------------------------------------------------------------------ */

/* A reconnected session that dies within this time counts towards a reconnect storm. */
#define NARU_RECONNECT_MIN_LIFE_MS 10000
/* This many short-lived reconnects in a row end the session (reported as `unstable`). */
#define NARU_RECONNECT_STORM_LIMIT 4

static void* naru_thread_main(void* arg)
{
	naru_session* s = (naru_session*)arg;
	rdpContext* context = s->context;
	freerdp* instance = context->instance;

	bool unstable = false; /* gave up after a reconnect storm */

	pthread_setname_np("naru.rdp");
	naru_set_state(s, NARU_STATE_CONNECTING, NULL);

	bool lost = false;            /* the link is gone: reconnect (liveness) */
	bool network_failure = false; /* gave up because the server could not be reached */

	naru_liveness_attempt_begin(s, false); /* liveness: connect deadline */
	const BOOL first_ok = freerdp_connect(instance);
	const bool first_timed_out = naru_liveness_attempt_end(s);
	if (!first_ok || (first_timed_out && freerdp_shall_disconnect_context(context)))
	{
		/* liveness: a first connect that died of the network mid-handshake (deadline, or the
		 * server answered TCP and then went silent) ends as network_failure; the app retries
		 * with a fresh engine session (freerdp_reconnect after a failed freerdp_connect comes
		 * back without PostConnect / graphics — measured, liveness.md). */
		network_failure = !atomic_load(&s->user_abort) && naru_liveness_first_connect_lost(s, first_timed_out);
		goto out;
	}
	else
	{
		if (atomic_load(&s->user_abort))
			goto out; /* cancelled while the last connect step ran */
		naru_set_state(s, NARU_STATE_CONNECTED, NULL);
		naru_liveness_connected(s); /* liveness */
		naru_cmd_drain(s); /* a suppress-output wish from before the connection */
	}

	/* Reconnect-storm guard: a connection that dies again shortly after an auto-reconnect
	 * (typically another client logging in to the same Windows account and both sides
	 * reconnecting, each kicking the other) must not flap forever. Back off, then give up.
	 * A link that died of the network (liveness verdict, attempt deadline, network event) is
	 * not a storm: it never counts (liveness.md). */
	UINT64 connected_at = GetTickCount64();
	bool reconnected_once = false;
	unsigned short_lived = 0;

	for (;;)
	{
		if (!lost)
		{
			if (freerdp_shall_disconnect_context(context))
				break;
			HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
			DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles) - 1);
			if (count == 0)
				break;
			handles[count++] = s->cmd.event;

			/* finite: the liveness tick runs at least every naru_liveness_wait_ms */
			const DWORD status =
			    WaitForMultipleObjects(count, handles, FALSE, naru_liveness_wait_ms(s));
			if (status == WAIT_FAILED)
				break;

			if (!freerdp_check_event_handles(context))
				lost = true;
			else if (naru_liveness_tick(s)) /* liveness: sockets already shut down */
				lost = true;
			if (!lost)
			{
				if (atomic_load(&s->user_abort))
					break;
				naru_cmd_drain(s);
				continue;
			}
		}
		lost = false;
		if (atomic_load(&s->user_abort))
			break;

		const bool network_cause = naru_liveness_network_cause(s); /* liveness */
		if (!network_cause && reconnected_once &&
		    (GetTickCount64() - connected_at) < NARU_RECONNECT_MIN_LIFE_MS)
			short_lived++;
		else
			short_lived = 0;
		if (short_lived >= NARU_RECONNECT_STORM_LIMIT)
		{
			unstable = true;
			break;
		}

		naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
		pthread_mutex_lock(&s->clip_lock); /* clipboard: unblock pastes waiting on the server */
		if (s->clipboard)
			naru_clipboard_link_down(s->clipboard);
		pthread_mutex_unlock(&s->clip_lock);
		naru_cmd_clear_input(s);
		if (short_lived > 0)
		{
			/* 2 s, 4 s, 8 s … before trying again; stay cancellable. */
			UINT32 wait_ms = 2000u << (short_lived - 1);
			if (wait_ms > 15000u)
				wait_ms = 15000u;
			char msg[160];
			(void)snprintf(msg, sizeof(msg),
			               "The connection was closed again right after reconnecting — "
			               "retrying in %u s",
			               (unsigned)(wait_ms / 1000u));
			naru_status(s, msg);
			for (UINT32 waited = 0; waited < wait_ms && !atomic_load(&s->user_abort);
			     waited += 100)
				Sleep(100);
			if (atomic_load(&s->user_abort))
				break;
		}
		/* liveness: our loop (per-attempt deadlines, waits for the network, time-based
		 * give-up) instead of client_auto_reconnect_ex */
		const bool reconnected =
		    naru_liveness_is_enabled()
		        ? naru_liveness_reconnect(s, &network_failure)
		        : client_auto_reconnect_ex(instance, naru_reconnect_keepalive) != FALSE;
		if (reconnected && !atomic_load(&s->user_abort))
		{
			reconnected_once = true;
			connected_at = GetTickCount64();
			/* gdi survives the reconnect, but the new server connection starts with
			 * output on: make gdi agree, then re-apply the UI's wish. */
			if (context->gdi)
				context->gdi->suppressOutput = FALSE;
			naru_stats_note_reconnect(s); /* stats */
			naru_cmd_clear_input(s);
			naru_set_state(s, NARU_STATE_CONNECTED, NULL);
			naru_liveness_connected(s); /* liveness */
			naru_cmd_drain(s);
			continue;
		}
		break;
	}

out:
	/* Read the reason before freerdp_disconnect() resets anything. */
	{
		naru_disconnect_info info = { 0 };
		info.by_user = atomic_load(&s->user_abort);
		info.unstable = unstable;
		info.network_failure = network_failure && !info.by_user; /* liveness */
		info.error_code = freerdp_get_last_error(context);
		info.error_info = freerdp_error_info(instance);
		if (info.by_user && info.error_code == FREERDP_ERROR_CONNECT_CANCELLED)
			info.error_code = FREERDP_ERROR_SUCCESS;
		/* liveness: an attempt our deadline aborted is not a cancel */
		if (network_failure && info.error_code == FREERDP_ERROR_CONNECT_CANCELLED)
			info.error_code = FREERDP_ERROR_CONNECT_FAILED;
		if (info.error_code != FREERDP_ERROR_SUCCESS)
		{
			info.error_name = freerdp_get_last_error_name(info.error_code);
			info.error_text = freerdp_get_last_error_string(info.error_code);
		}
		if (info.error_info != 0)
			info.info_text = freerdp_get_error_info_string(info.error_info);

		atomic_store(&s->connected, false);
		freerdp_disconnect(instance);
		naru_set_state(s, NARU_STATE_DISCONNECTED, &info);
	}
	return NULL;
}

/* ------------------------------------------------------------------------------------ */
/* public API: lifecycle                                                                */
/* ------------------------------------------------------------------------------------ */

naru_session* naru_session_new(const naru_callbacks* callbacks)
{
	pthread_once(&g_once, naru_global_init);

	naru_session* s = (naru_session*)calloc(1, sizeof(naru_session));
	if (!s)
		return NULL;
	if (callbacks)
		s->cb = *callbacks;
	pthread_mutex_init(&s->disp_lock, NULL);
	pthread_mutex_init(&s->clip_lock, NULL);
	naru_stats_init(s); /* stats */
	const bool live_ok = naru_liveness_init(s); /* liveness */
	s->input_sent = naru_input_sent_new(); /* input safety */
	naru_monitors_init(s); /* monitors */
	atomic_store(&s->state, (int)NARU_STATE_IDLE);
	const bool cmd_ok = naru_cmd_init(&s->cmd) && live_ok && s->input_sent;

	RDP_CLIENT_ENTRY_POINTS ep = { 0 };
	ep.Version = RDP_CLIENT_INTERFACE_VERSION;
	ep.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	ep.GlobalInit = naru_client_global_init;
	ep.GlobalUninit = naru_client_global_uninit;
	ep.ContextSize = sizeof(naru_context);
	ep.ClientNew = naru_client_new;
	ep.ClientFree = naru_client_free;
	ep.ClientStart = naru_client_start;
	ep.ClientStop = naru_client_stop;

	s->context = cmd_ok ? freerdp_client_context_new(&ep) : NULL;
	if (!s->context)
	{
		naru_cmd_destroy(&s->cmd);
		pthread_mutex_destroy(&s->disp_lock);
		pthread_mutex_destroy(&s->clip_lock);
		naru_stats_destroy(s); /* stats */
		naru_monitors_destroy(s); /* monitors */
		naru_liveness_destroy(s); /* liveness */
		naru_input_sent_free(s->input_sent); /* input safety */
		free(s);
		return NULL;
	}
	((naru_context*)s->context)->session = s;

	/* Sensible defaults; args / naru_session_set can override all of them. */
	rdpSettings* settings = s->context->settings;
	(void)freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_AutoReconnectMaxRetries, 20);

	pthread_mutex_lock(&g_config_lock);
	if (g_config_path)
		(void)freerdp_settings_set_string(settings, FreeRDP_ConfigPath, g_config_path);
	pthread_mutex_unlock(&g_config_lock);
	return s;
}

bool naru_session_apply_args(naru_session* s, int argc, const char* const* argv, char* error,
                             size_t error_size)
{
	if (error && error_size)
		error[0] = '\0';
	if (!s || argc < 0)
		return false;

	char** full = (char**)calloc((size_t)argc + 2, sizeof(char*));
	if (!full)
		return false;
	full[0] = _strdup("naru");
	int n = 1;
	for (int i = 0; i < argc; i++)
	{
		/* Naru's own options (naru_codec.c) are not FreeRDP's: taken out here */
		if (naru_codec_take_arg(s, argv[i]))
			continue;
		if (naru_frameack_take_arg(s, argv[i])) /* frame acks (naru_frameack.c) */
			continue;
		full[n++] = _strdup(argv[i] ? argv[i] : "");
	}

	const int status =
	    freerdp_client_settings_parse_command_line(s->context->settings, n, full, FALSE);

	for (int i = 0; i < n; i++)
		free(full[i]);
	free(full);

	if (status != 0)
	{
		if (error && error_size)
			snprintf(error, error_size, "invalid connection option (status %d)", status);
		return false;
	}
	naru_codec_apply_policy(s); /* codec: true AVC420 (naru_codec.c) */
	return true;
}

bool naru_session_load_rdp_file(naru_session* s, const char* path)
{
	if (!s || !path)
		return false;
	return freerdp_client_settings_parse_connection_file(s->context->settings, path) == 0;
}

bool naru_session_set(naru_session* s, const char* key, const char* value)
{
	if (!s || !key || !value)
		return false;
	if (freerdp_settings_get_key_for_name(key) < 0)
		return false;
	return freerdp_settings_set_value_for_name(s->context->settings, key, value) ? true : false;
}

char* naru_session_copy_string(naru_session* s, const char* key)
{
	if (!s || !key)
		return NULL;
	const SSIZE_T id = freerdp_settings_get_key_for_name(key);
	if (id < 0)
		return NULL;
	if (freerdp_settings_get_type_for_key(id) != RDP_SETTINGS_TYPE_STRING)
		return NULL;
	const char* v =
	    freerdp_settings_get_string(s->context->settings, (FreeRDP_Settings_Keys_String)id);
	return v ? strdup(v) : NULL;
}

void naru_session_set_credentials(naru_session* s, const char* username, const char* domain,
                                  const char* password)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	if (username)
		(void)freerdp_settings_set_string(settings, FreeRDP_Username, username);
	if (domain)
		(void)freerdp_settings_set_string(settings, FreeRDP_Domain, domain);
	if (password)
		(void)freerdp_settings_set_string(settings, FreeRDP_Password, password);
}

void naru_session_set_gateway_credentials(naru_session* s, const char* username,
                                          const char* domain, const char* password)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	(void)freerdp_settings_set_bool(settings, FreeRDP_GatewayUseSameCredentials, FALSE);
	if (username)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayUsername, username);
	if (domain)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayDomain, domain);
	if (password)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayPassword, password);
}

static uint32_t clamp_u32(uint32_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static uint32_t normalize_device_scale(uint32_t v)
{
	if (v >= 180)
		return 180;
	if (v >= 140)
		return 140;
	return 100;
}

void naru_session_set_display(naru_session* s, uint32_t width, uint32_t height,
                              uint32_t desktop_scale, uint32_t device_scale)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	width = clamp_u32(width & ~1u, 200, 8192);
	height = clamp_u32(height, 200, 8192);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, width);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, height);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor,
	                                  clamp_u32(desktop_scale, 100, 500));
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor,
	                                  normalize_device_scale(device_scale));
}

bool naru_session_connect(naru_session* s)
{
	if (!s || s->thread_started)
		return false;
	if (freerdp_client_start(s->context) != 0)
		return false;
	atomic_store(&s->user_abort, false);
	naru_liveness_start(s); /* liveness: watchdog thread */
	if (pthread_create(&s->thread, NULL, naru_thread_main, s) != 0)
	{
		(void)freerdp_client_stop(s->context);
		return false;
	}
	s->thread_started = true;
	return true;
}

void naru_session_disconnect(naru_session* s)
{
	if (!s)
		return;
	atomic_store(&s->user_abort, true);
	atomic_store(&s->connected, false);
	if (s->thread_started)
		freerdp_abort_connect_context(s->context);
	naru_cmd_wake(&s->cmd);
}

void naru_session_free(naru_session* s)
{
	if (!s)
		return;
	naru_session_disconnect(s);
	if (s->thread_started)
	{
		pthread_join(s->thread, NULL);
		s->thread_started = false;
		(void)freerdp_client_stop(s->context);
	}
	naru_liveness_destroy(s); /* liveness: joins the watchdog (it uses the context) */
	freerdp_client_context_free(s->context);
	s->context = NULL;
	free(s->pointer_buf);
	naru_input_sent_free(s->input_sent); /* input safety */
	naru_cmd_destroy(&s->cmd);
	pthread_mutex_destroy(&s->disp_lock);
	pthread_mutex_destroy(&s->clip_lock);
	naru_stats_destroy(s); /* stats */
	naru_monitors_destroy(s); /* monitors */
	naru_colour_session_free(s); /* colour (naru_colour.c) */
	naru_drives_session_free(s); /* host setup */
	free(s);
}

naru_state naru_session_state(const naru_session* s)
{
	return s ? (naru_state)atomic_load(&s->state) : NARU_STATE_IDLE;
}

/* ------------------------------------------------------------------------------------ */
/* public API: display                                                                  */
/* ------------------------------------------------------------------------------------ */

bool naru_session_can_resize(const naru_session* cs)
{
	naru_session* s = (naru_session*)cs;
	if (!s)
		return false;
	pthread_mutex_lock(&s->disp_lock);
	const bool ok = s->disp != NULL && s->disp_caps_received;
	pthread_mutex_unlock(&s->disp_lock);
	return ok;
}

bool naru_session_resize(naru_session* s, uint32_t width, uint32_t height, uint32_t desktop_scale,
                         uint32_t device_scale)
{
	if (!s || !atomic_load(&s->connected))
		return false;

	width = clamp_u32(width & ~1u, 200, 8192);
	height = clamp_u32(height, 200, 8192);

	DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
	layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
	layout.Left = 0;
	layout.Top = 0;
	layout.Width = width;
	layout.Height = height;
	layout.Orientation = ORIENTATION_LANDSCAPE;
	layout.DesktopScaleFactor = clamp_u32(desktop_scale, 100, 500);
	layout.DeviceScaleFactor = normalize_device_scale(device_scale);
	/* Physical size in mm, assuming 96 dpi at 100 %. */
	layout.PhysicalWidth = (UINT32)((double)width * 100.0 / layout.DesktopScaleFactor / 96.0 * 25.4);
	layout.PhysicalHeight =
	    (UINT32)((double)height * 100.0 / layout.DesktopScaleFactor / 96.0 * 25.4);

	pthread_mutex_lock(&s->disp_lock);
	const bool can = s->disp && s->disp_caps_received;
	pthread_mutex_unlock(&s->disp_lock);
	if (!can)
		return false;

	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	naru_monitors_note_resize_locked(s, &layout); /* monitors: newer than a queued layout */
	q->layout = layout; /* only the latest layout matters */
	q->layout_pending = true;
	naru_cmd_wake(q);
	pthread_mutex_unlock(&q->lock);
	return true;
}

void naru_session_set_output_suppressed(naru_session* s, bool suppressed)
{
	if (!s)
		return;
	/* Recorded in any state; the protocol thread applies it while connected (also after an
	 * auto-reconnect). Never touches FreeRDP here. */
	if (atomic_exchange(&s->cmd.want_suppress, suppressed ? 1 : 0) != (suppressed ? 1 : 0))
		atomic_store(&s->cmd.want_suppress_changed_ms, GetTickCount64());
	naru_cmd_wake(&s->cmd);
}

/* ------------------------------------------------------------------------------------ */
/* public API: input                                                                    */
/* ------------------------------------------------------------------------------------ */

uint32_t naru_scancode_from_mac_keycode(uint16_t keycode)
{
	const DWORD vk = GetVirtualKeyCodeFromKeycode(keycode, WINPR_KEYCODE_TYPE_APPLE);
	if (vk == 0 /* VK_NONE */)
		return 0;
	return GetVirtualScanCodeFromVirtualKeyCode(vk, WINPR_KBD_TYPE_IBM_ENHANCED);
}

void naru_send_scancode(naru_session* s, uint32_t rdp_scancode, bool down, bool repeat)
{
	if (rdp_scancode == 0)
		return;
	if (rdp_scancode == NARU_SCANCODE_PAUSE)
	{
		if (down && !repeat)
			naru_send_pause(s);
		return; /* Pause has no break code */
	}
	const naru_cmd c = {
		.type = NARU_CMD_SCANCODE, .down = down, .repeat = repeat, .code = rdp_scancode
	};
	naru_cmd_push(s, &c);
}

void naru_send_pause(naru_session* s)
{
	const naru_cmd c = { .type = NARU_CMD_PAUSE };
	naru_cmd_push(s, &c);
}

void naru_send_unicode(naru_session* s, uint16_t utf16_unit, bool down)
{
	const naru_cmd c = { .type = NARU_CMD_UNICODE,
		                 .flags = down ? 0 : KBD_FLAGS_RELEASE,
		                 .code = utf16_unit };
	naru_cmd_push(s, &c);
}

static UINT16 clamp_coord(int32_t v)
{
	if (v < 0)
		return 0;
	if (v > 0xFFFF)
		return 0xFFFF;
	return (UINT16)v;
}

static void push_mouse(naru_session* s, uint8_t type, UINT16 flags, UINT16 x, UINT16 y)
{
	const naru_cmd c = { .type = type, .flags = flags, .x = x, .y = y };
	if (type == NARU_CMD_MOUSE && flags != PTR_FLAGS_MOVE && naru_input_trace())
		fprintf(stderr, "naru-input q  flags=0x%04x %u,%u t=%llu connected=%d\n", flags, x, y,
		        (unsigned long long)GetTickCount64(), s ? (int)atomic_load(&s->connected) : -1);
	naru_cmd_push(s, &c);
}

void naru_send_mouse_move(naru_session* s, int32_t x, int32_t y)
{
	push_mouse(s, NARU_CMD_MOUSE, PTR_FLAGS_MOVE, clamp_coord(x), clamp_coord(y));
}

void naru_send_mouse_button(naru_session* s, naru_button button, bool down, int32_t x, int32_t y)
{
	const UINT16 cx = clamp_coord(x);
	const UINT16 cy = clamp_coord(y);
	UINT16 flags = 0;
	switch (button)
	{
		case NARU_BUTTON_LEFT:
			flags = PTR_FLAGS_BUTTON1;
			break;
		case NARU_BUTTON_RIGHT:
			flags = PTR_FLAGS_BUTTON2;
			break;
		case NARU_BUTTON_MIDDLE:
			flags = PTR_FLAGS_BUTTON3;
			break;
		case NARU_BUTTON_BACK:
			push_mouse(s, NARU_CMD_XMOUSE,
			           (UINT16)(PTR_XFLAGS_BUTTON1 | (down ? PTR_XFLAGS_DOWN : 0)), cx, cy);
			return;
		case NARU_BUTTON_FORWARD:
			push_mouse(s, NARU_CMD_XMOUSE,
			           (UINT16)(PTR_XFLAGS_BUTTON2 | (down ? PTR_XFLAGS_DOWN : 0)), cx, cy);
			return;
		default:
			return;
	}
	if (down)
		flags |= PTR_FLAGS_DOWN;
	push_mouse(s, NARU_CMD_MOUSE, flags, cx, cy);
}

void naru_send_mouse_wheel(naru_session* s, int32_t delta, bool horizontal, int32_t x, int32_t y)
{
	if (delta == 0)
		return;

	const UINT16 cx = clamp_coord(x);
	const UINT16 cy = clamp_coord(y);
	const bool negative = delta < 0;
	int64_t remaining = negative ? -(int64_t)delta : (int64_t)delta;

	/* The rotation field is 9 bit two's complement: send in chunks of at most 255. */
	while (remaining > 0)
	{
		const int64_t step = remaining > 0xFF ? 0xFF : remaining;
		UINT16 flags = horizontal ? PTR_FLAGS_HWHEEL : PTR_FLAGS_WHEEL;
		if (negative)
			flags |= PTR_FLAGS_WHEEL_NEGATIVE | (UINT16)((0x100 - step) & 0xFF);
		else
			flags |= (UINT16)step;
		push_mouse(s, NARU_CMD_MOUSE, flags, cx, cy);
		remaining -= step;
	}
}

void naru_send_focus_in(naru_session* s, uint32_t leds)
{
	const naru_cmd c = { .type = NARU_CMD_FOCUS, .flags = (UINT16)(leds & 0xF) };
	naru_cmd_push(s, &c);
}

/* ------------------------------------------------------------------------------------ */
/* public API: clipboard / misc                                                         */
/* ------------------------------------------------------------------------------------ */

void naru_clipboard_local_changed(naru_session* s)
{
	if (!s)
		return;
	pthread_mutex_lock(&s->clip_lock);
	if (s->clipboard)
		naru_clipboard_notify_local_change(s->clipboard);
	pthread_mutex_unlock(&s->clip_lock);
}

void naru_set_config_path(const char* path)
{
	pthread_mutex_lock(&g_config_lock);
	free(g_config_path);
	g_config_path = (path && path[0]) ? strdup(path) : NULL;
	pthread_mutex_unlock(&g_config_lock);
}

const char* naru_freerdp_version(void)
{
	return FREERDP_VERSION_FULL;
}

void naru_set_log_level(int level)
{
	pthread_once(&g_once, naru_global_init);
	DWORD wl = WLOG_OFF;
	switch (level)
	{
		case 1:
			wl = WLOG_ERROR;
			break;
		case 2:
			wl = WLOG_WARN;
			break;
		case 3:
			wl = WLOG_INFO;
			break;
		case 4:
			wl = WLOG_DEBUG;
			break;
		case 5:
			wl = WLOG_TRACE;
			break;
		default:
			wl = level <= 0 ? WLOG_OFF : WLOG_TRACE;
			break;
	}
	WLog_SetLogLevel(WLog_GetRoot(), wl);
}
