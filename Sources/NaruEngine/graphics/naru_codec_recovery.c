/*
 * Codec failure recovery: the Refresh Rect the stats timer sends after decode failures
 * (docs/handoff/codec-verification.md). Called from naru_stats_refresh, every refresh, as before.
 * Split out of naru_stats.c (docs/refactor/architecture.md 4.3); threads and data flow are
 * described at the top of naru_stats.c.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <winpr/sysinfo.h>
#include <freerdp/config.h>
#include <freerdp/log.h>
#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/autodetect.h>
#include <freerdp/multitransport.h>
#include <freerdp/timer.h>
#include <freerdp/codec/audio.h>
#include <freerdp/update.h>
#include <freerdp/constants.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/codec/h264.h>
#include <freerdp/codec/hevc.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client/rdpgfx.h>

#include "naru_internal.h"
#include "naru_stats_internal.h"

/* at most one Refresh Rect per NARU_REFRESH_MIN_MS, NARU_REFRESH_PER_RUN per failure run */
#define NARU_REFRESH_MIN_MS 1000u
#define NARU_REFRESH_PER_RUN 3u

/* Protocol thread (stats timer and refresh). */
void send_refresh_if_wanted(naru_session* s)
{
	naru_stats_state* ss = &s->stats;
	if (atomic_load_explicit(&ss->codec_failures_run, memory_order_relaxed) == 0)
		ss->refresh_in_run = 0;
	if (!atomic_load_explicit(&ss->refresh_wanted, memory_order_relaxed))
		return;
	/* Windows 11 (HEVC) answered neither Refresh Rect nor a Suppress Output toggle with a key
	 * frame (codec-verification.md): after NARU_REFRESH_PER_RUN tries it is the app's turn
	 * (reconnect); keep the line quiet. */
	if (ss->refresh_in_run >= NARU_REFRESH_PER_RUN)
	{
		atomic_store_explicit(&ss->refresh_wanted, false, memory_order_relaxed);
		return;
	}
	rdpContext* ctx = s->context;
	if (!ctx || !ctx->update || !ctx->update->RefreshRect || !atomic_load(&s->connected) ||
	    !freerdp_is_active_state(ctx))
		return;
	const uint64_t now = GetTickCount64();
	if (ss->last_refresh_ms && now - ss->last_refresh_ms < NARU_REFRESH_MIN_MS)
		return;
	atomic_store_explicit(&ss->refresh_wanted, false, memory_order_relaxed);
	const uint32_t w = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopWidth);
	const uint32_t h = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopHeight);
	const RECTANGLE_16 area = { 0, 0, (UINT16)MIN(w, UINT16_MAX), (UINT16)MIN(h, UINT16_MAX) };
	ss->last_refresh_ms = now;
	ss->refresh_in_run++;
	if (ctx->update->RefreshRect(ctx, 1, &area))
	{
		atomic_fetch_add_explicit(&ss->refresh_requests, 1, memory_order_relaxed);
		WLog_DBG("com.naru.stats", "decode failure: Refresh Rect %" PRIu32 "x%" PRIu32 " sent", w, h);
	}
}
