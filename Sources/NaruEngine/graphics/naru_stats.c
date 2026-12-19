/*
 * Engine statistics for the HUD: what FreeRDP really negotiated / is doing. This file: the
 * refresh, its timer, lifecycle and naru_session_get_stats. The rest is in naru_stats_codecs.c,
 * naru_stats_hooks.c, naru_stats_describe.c and naru_codec_recovery.c.
 *
 * Threads and data flow
 *  - Graphics callbacks (legacy SurfaceBits / BitmapUpdate on the protocol thread, RDPGFX
 *    SurfaceCommand / EndFrame on the drdynvc thread) only do relaxed atomic adds/stores
 *    into s->stats (no locks, no allocations, no syscalls).
 *  - A FreeRDP main-loop timer (freerdp_timer_add(..., mainloop = true)) runs on the
 *    protocol thread every NARU_STATS_INTERVAL_MS. Only there do we read FreeRDP state that
 *    the protocol thread owns (settings, autodetect, transport counters, tunnel state), build
 *    a naru_stats and publish it under s->stats.lock.
 *  - naru_session_get_stats() copies that snapshot under the same lock, from any thread.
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

#include "naru_liveness.h" /* liveness */
#include "naru_input.h"    /* input safety */
#include "naru_internal.h"
#include "naru_colour.h" /* colour (hdr.md) */
#include "naru_stats_internal.h"

#define NARU_STATS_INTERVAL_MS 500u

/* ------------------------------------------------------------------------------------ */
/* refresh — protocol thread                                                            */
/* ------------------------------------------------------------------------------------ */

/* Counter delta that survives a counter restart (FreeRDP's byte counters start over when a
 * reconnect re-creates the transport). */
static uint64_t delta(uint64_t cur, uint64_t* prev)
{
	const uint64_t d = cur >= *prev ? cur - *prev : cur;
	*prev = cur;
	return d;
}

static uint32_t kbps(uint64_t bytes, uint64_t ns)
{
	if (ns == 0)
		return 0;
	const double v = (double)bytes * 8.0 / ((double)ns / 1e9) / 1000.0;
	return v > 4e9 ? UINT32_MAX : (uint32_t)(v + 0.5);
}

static void naru_stats_refresh(naru_session* s)
{
	rdpContext* ctx = s->context;
	if (!ctx || !ctx->settings)
		return;
	const rdpSettings* st = ctx->settings;
	naru_stats_state* ss = &s->stats;
	naru_stats o;
	memset(&o, 0, sizeof(o));

	const uint64_t now = now_ns();
	const uint64_t dt = ss->prev_time_ns ? now - ss->prev_time_ns : 0;
	ss->prev_time_ns = now;

	/* ---- transport flags ---- */
	uint32_t tflags = 0;
	if (freerdp_settings_get_bool(st, FreeRDP_GatewayEnabled))
		tflags |= NARU_TRANSPORT_GATEWAY;
	else
	{
		const char* proxy = freerdp_settings_get_string(st, FreeRDP_ProxyHostname);
		if (freerdp_settings_get_uint32(st, FreeRDP_ProxyType) != PROXY_TYPE_NONE && proxy &&
		    proxy[0])
			tflags |= NARU_TRANSPORT_PROXY;
		else
			tflags |= naru_stats_tunnel_flags(ctx); /* the client declines UDP behind a gateway / proxy */
	}

	/* ---- byte counters ---- */
	/* inBytes is counted on this thread; outBytes also by FreeRDP's channel threads (under its
	 * write lock, which we can not take): an aligned 64-bit load, at worst one write behind. */
	UINT64 in = 0, out = 0;
	if (ctx->rdp && freerdp_get_stats(ctx->rdp, &in, &out, NULL, NULL))
	{
		o.bytes_in = in;
		o.bytes_out = out;
	}
	uint64_t uin = 0, uout = 0;
#if defined(FREERDP_HAVE_CONNECTION_INFO)
	{
		UINT64 a = 0, b = 0;
		if (freerdp_multitransport_get_bytes(ctx, &a, &b))
		{
			uin = a;
			uout = b;
			o.udp_bytes_in = a;
			o.udp_bytes_out = b;
			o.udp_bytes_known = true;
		}
	}
#endif
	const uint64_t tcp_in_d = delta(o.bytes_in, &ss->prev_tcp_in);
	const uint64_t tcp_out_d = delta(o.bytes_out, &ss->prev_tcp_out);
	const uint64_t udp_in_d = delta(uin, &ss->prev_udp_in);
	const uint64_t udp_out_d = delta(uout, &ss->prev_udp_out);
	const uint64_t dvc_tcp_d =
	    delta(atomic_load_explicit(&ss->dvc_tcp_bytes, memory_order_relaxed), &ss->prev_dvc_tcp);

	/* ---- graphics: the codec that carried most bytes since the last refresh (sticky when
	 * idle) ---- */
	const uint32_t caps = atomic_load_explicit(&ss->gfx_caps_version, memory_order_relaxed);
	if (atomic_exchange_explicit(&ss->gfx_restarted, false, memory_order_relaxed))
		ss->current_codec = -1;
	uint64_t gfx_d = 0;
	{
		uint64_t best = 0;
		int best_slot = -1;
		for (int i = 0; i < NARU_STATS_CODEC_SLOTS; i++)
		{
			const uint64_t cur = atomic_load_explicit(&ss->codec_bytes[i], memory_order_relaxed);
			const uint64_t d = cur - ss->prev_codec_bytes[i];
			ss->prev_codec_bytes[i] = cur;
			o.graphics_bytes += cur;
			gfx_d += d;
			/* Alpha only carries pointer / transparency data: never the headline codec */
			if (d > best && i != 0x0C)
			{
				best = d;
				best_slot = i;
			}
		}
		if (best_slot >= 0)
			ss->current_codec = best_slot;
		if (ss->current_codec >= 0)
			put(o.graphics, sizeof(o.graphics), naru_stats_slot_name(ss->current_codec, caps));
	}
	o.graphics_pipeline = caps != 0;
	o.gfx_caps_version = caps;

	const int hw = atomic_load_explicit(&ss->hw_decode, memory_order_relaxed);
	o.hardware_decode_known = hw >= 0;
	o.hardware_decode = hw > 0;

	o.desktop_width = atomic_load_explicit(&ss->desktop_width, memory_order_relaxed);
	o.desktop_height = atomic_load_explicit(&ss->desktop_height, memory_order_relaxed);
	o.desktop_scale = atomic_load_explicit(&ss->desktop_scale, memory_order_relaxed);
	if (o.desktop_scale == 0)
		o.desktop_scale = freerdp_settings_get_uint32(st, FreeRDP_DesktopScaleFactor);

	/* Written on this thread when the server's Network Characteristics Result arrives
	 * (main connection or tunnel, both are processed here). */
	const rdpAutoDetect* ad = ctx->autodetect;
	if (ad)
	{
		o.rtt_ms = ad->netCharAverageRTT;
		o.bandwidth_kbps = ad->netCharBandwidth;
	}
	naru_frameack_refresh(s, &o); /* frame acks (naru_frameack.c) */

	/* ---- frames, rates ---- */
	o.frames_decoded = caps != 0
	                       ? atomic_load_explicit(&ss->gfx_frames, memory_order_relaxed)
	                       : atomic_load_explicit(&ss->paint_frames, memory_order_relaxed);
	const uint64_t frames_d = delta(o.frames_decoded, &ss->prev_frames);

	naru_stats_update_udp_verdict(ss, tflags, caps != 0, frames_d, dvc_tcp_d);
	if (ss->udp_verdict == UDP_VERDICT_GRAPHICS)
		tflags |= NARU_TRANSPORT_UDP_GRAPHICS;
	o.transport_flags = tflags;
	naru_stats_describe_transport(ctx, tflags, ss->udp_verdict, o.transport, sizeof(o.transport));
	naru_stats_describe_security(ctx, o.security, sizeof(o.security));
	naru_stats_describe_server(ctx, o.server, sizeof(o.server));
	const uint64_t dec_d =
	    delta(atomic_load_explicit(&ss->decode_ns, memory_order_relaxed), &ss->prev_decode_ns);
	if (dt > 0)
	{
		o.fps = (double)frames_d / ((double)dt / 1e9);
		o.in_kbps = kbps(tcp_in_d + udp_in_d, dt);
		o.out_kbps = kbps(tcp_out_d + udp_out_d, dt);
		o.graphics_kbps = kbps(gfx_d, dt);
	}
	if (frames_d > 0)
		o.decode_ms = (double)dec_d / (double)frames_d / 1e6;
	o.reconnects = atomic_load_explicit(&ss->reconnects, memory_order_relaxed);
	naru_stats_describe_audio(ss, o.audio, sizeof(o.audio));
	send_refresh_if_wanted(s);
	o.codec_failures = atomic_load_explicit(&ss->codec_failures, memory_order_relaxed);
	o.codec_failures_run = atomic_load_explicit(&ss->codec_failures_run, memory_order_relaxed);
	o.codec_failures_run_max =
	    atomic_load_explicit(&ss->codec_failures_run_max, memory_order_relaxed);
	o.last_failed_codec = atomic_load_explicit(&ss->last_failed_codec, memory_order_relaxed);
	o.gfx_channel_closed = atomic_load_explicit(&ss->gfx_channel_closed, memory_order_relaxed);
	o.refresh_requests = atomic_load_explicit(&ss->refresh_requests, memory_order_relaxed);

	pthread_mutex_lock(&ss->lock);
	ss->snapshot = o;
	pthread_mutex_unlock(&ss->lock);
}

static uint64_t naru_stats_timer(rdpContext* context, void* userdata, FreeRDP_TimerID id,
                                 uint64_t timestamp, uint64_t interval)
{
	(void)context;
	(void)id;
	(void)timestamp;
	naru_stats_refresh((naru_session*)userdata);
	return interval;
}

/* ------------------------------------------------------------------------------------ */
/* lifecycle                                                                            */
/* ------------------------------------------------------------------------------------ */

void naru_stats_init(naru_session* s)
{
	naru_stats_state* ss = &s->stats;
	pthread_mutex_init(&ss->lock, NULL);
	memset(&ss->snapshot, 0, sizeof(ss->snapshot));
	ss->timer = 0;
	ss->current_codec = -1;
	memset(ss->prev_codec_bytes, 0, sizeof(ss->prev_codec_bytes));
	for (int i = 0; i < NARU_STATS_CODEC_SLOTS; i++)
		atomic_init(&ss->codec_bytes[i], 0);
	atomic_init(&ss->gfx_frames, 0);
	atomic_init(&ss->paint_frames, 0);
	atomic_init(&ss->gfx_caps_version, 0);
	atomic_init(&ss->hw_decode, -1);
	atomic_init(&ss->hw_check_countdown, 0);
	atomic_init(&ss->gfx_restarted, false);
	atomic_init(&ss->desktop_width, 0);
	atomic_init(&ss->desktop_height, 0);
	atomic_init(&ss->desktop_scale, 0);
	atomic_init(&ss->decode_ns, 0);
	atomic_init(&ss->dvc_tcp_bytes, 0);
	atomic_init(&ss->reconnects, 0);
	atomic_init(&ss->codec_failures, 0);
	atomic_init(&ss->codec_failures_run, 0);
	atomic_init(&ss->codec_failures_run_max, 0);
	atomic_init(&ss->last_failed_codec, 0);
	atomic_init(&ss->gfx_channel_closed, 0);
	atomic_init(&ss->refresh_requests, 0);
	atomic_init(&ss->refresh_wanted, false);
	ss->last_refresh_ms = 0;
	ss->refresh_in_run = 0;
	ss->prev_time_ns = 0;
	ss->prev_frames = ss->prev_decode_ns = 0;
	ss->prev_tcp_in = ss->prev_tcp_out = ss->prev_udp_in = ss->prev_udp_out = 0;
	ss->prev_dvc_tcp = 0;
	ss->udp_verdict = 0;
}

void naru_stats_destroy(naru_session* s)
{
	pthread_mutex_destroy(&s->stats.lock);
}

void naru_stats_post_connect(naru_session* s)
{
	rdpContext* ctx = s->context;
	rdpUpdate* update = ctx->update;

	if (update->SurfaceBits && update->SurfaceBits != naru_stats_surface_bits)
	{
		atomic_store_explicit(&g_orig_surface_bits, update->SurfaceBits, memory_order_relaxed);
		update->SurfaceBits = naru_stats_surface_bits;
	}
	if (update->BitmapUpdate && update->BitmapUpdate != naru_stats_bitmap_update)
	{
		atomic_store_explicit(&g_orig_bitmap_update, update->BitmapUpdate, memory_order_relaxed);
		update->BitmapUpdate = naru_stats_bitmap_update;
	}

	if (s->stats.timer == 0)
		s->stats.timer = freerdp_timer_add(ctx, (uint64_t)NARU_STATS_INTERVAL_MS * 1000000ull,
		                                   naru_stats_timer, s, true);
	naru_stats_refresh(s);
}

void naru_stats_post_disconnect(naru_session* s)
{
	if (s->stats.timer)
	{
		(void)freerdp_timer_remove(s->context, s->stats.timer);
		s->stats.timer = 0;
	}
	pthread_mutex_lock(&s->stats.lock);
	memset(&s->stats.snapshot, 0, sizeof(s->stats.snapshot));
	pthread_mutex_unlock(&s->stats.lock);
}

/* ------------------------------------------------------------------------------------ */
/* public API                                                                           */
/* ------------------------------------------------------------------------------------ */

bool naru_session_get_stats(naru_session* s, naru_stats* out)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	if (!s || !atomic_load(&s->connected))
		return false;
	pthread_mutex_lock(&s->stats.lock);
	*out = s->stats.snapshot;
	pthread_mutex_unlock(&s->stats.lock);
	naru_liveness_fill_stats(s, out); /* liveness */
	naru_input_fill_stats(&s->cmd, out); /* input safety */
	return true;
}
