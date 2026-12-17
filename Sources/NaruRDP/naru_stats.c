/*
 * Engine statistics for the HUD: what FreeRDP really negotiated / is doing.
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

#define NARU_STATS_INTERVAL_MS 500u
/* Re-read the decoder's hardware flag every n-th video surface command (it can change when
 * the decoder is re-created, e.g. after a resize). */
#define NARU_STATS_HW_CHECK_EVERY 64u

/* [MS-RDPBCGR] 2.2.1.1.1 RDP_NEG_REQ requestedProtocols / selectedProtocol values. */
#define NARU_PROTOCOL_RDP 0x00000000u
#define NARU_PROTOCOL_SSL 0x00000001u
#define NARU_PROTOCOL_HYBRID 0x00000002u
#define NARU_PROTOCOL_RDSTLS 0x00000004u
#define NARU_PROTOCOL_HYBRID_EX 0x00000008u
#define NARU_PROTOCOL_RDSAAD 0x00000010u

/* ------------------------------------------------------------------------------------ */
/* codec slots                                                                          */
/* ------------------------------------------------------------------------------------ */

/* RDPGFX codec IDs ([MS-RDPEGFX] 2.2.1.4 plus FreeRDP's AV1 and the Azure HEVC ones) map 1:1
 * onto slots 0..0x12; legacy (non-GFX) paths use the slots after them. */
enum
{
	SLOT_GFX_FIRST = 0,
	SLOT_GFX_LAST = 0x12,
	SLOT_LEGACY_BITMAP = 0x13,
	SLOT_LEGACY_RFX = 0x14,
	SLOT_LEGACY_NSC = 0x15,
	SLOT_LEGACY_NONE = 0x16,
	SLOT_OTHER = 0x17
};
_Static_assert(SLOT_OTHER < NARU_STATS_CODEC_SLOTS, "codec slots");

static int gfx_slot(UINT32 codecId)
{
	return codecId <= SLOT_GFX_LAST ? (int)codecId : SLOT_OTHER;
}

static const char* slot_name(int slot, uint32_t caps_version)
{
	switch (slot)
	{
		case 0x00:
			return "Uncompressed";
		case 0x01: /* FreeRDP extension: AV1 or AV2 depending on the confirmed caps */
			return caps_version == 0x00020000u ? "AV2" : "AV1";
		case 0x03:
			return "RemoteFX";
		case 0x08:
			return "ClearCodec";
		case 0x09:
			return "Progressive";
		case 0x0A:
			return "Planar";
		case 0x0B:
			return "H.264 AVC420";
		case 0x0C:
			return "Alpha";
		case 0x0D:
			return "Progressive v2";
		case 0x0E:
			return "H.264 AVC444";
		case 0x0F:
			return "H.264 AVC444v2";
		case 0x10:
			return "HEVC 4:2:0";
		case 0x12: /* RDPGFX_CODECID_HEVC444 (was 0x11 here: HEVC 4:4:4 showed as "Other") */
			return "HEVC 4:4:4";
		case SLOT_LEGACY_BITMAP:
			return "Bitmap (legacy)";
		case SLOT_LEGACY_RFX:
			return "RemoteFX (legacy)";
		case SLOT_LEGACY_NSC:
			return "NSCodec (legacy)";
		case SLOT_LEGACY_NONE:
			return "Uncompressed (legacy)";
		default:
			return "Other";
	}
}

static void add_bytes(naru_session* s, int slot, uint64_t n)
{
	/* +1 so that an empty command still counts as "this codec was used" */
	atomic_fetch_add_explicit(&s->stats.codec_bytes[slot], n + 1, memory_order_relaxed);
}

static inline uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void add_decode_time(naru_session* s, uint64_t start)
{
	atomic_fetch_add_explicit(&s->stats.decode_ns, now_ns() - start, memory_order_relaxed);
}

/* ------------------------------------------------------------------------------------ */
/* legacy (non-GFX) graphics hooks — protocol thread                                    */
/* ------------------------------------------------------------------------------------ */

/* gdi_init installs the same static gdi functions for every session, so one copy is enough.
 * Atomics because two sessions may store (the same value) concurrently. */
static _Atomic(pSurfaceBits) g_orig_surface_bits = NULL;
static _Atomic(pBitmapUpdate) g_orig_bitmap_update = NULL;
static _Atomic(pcRdpgfxSurfaceCommand) g_orig_gfx_surface_command = NULL;
static _Atomic(pcRdpgfxEndFrame) g_orig_gfx_end_frame = NULL;

static BOOL naru_stats_surface_bits(rdpContext* context, const SURFACE_BITS_COMMAND* cmd)
{
	const pSurfaceBits orig = atomic_load_explicit(&g_orig_surface_bits, memory_order_relaxed);
	const uint64_t t0 = now_ns();
	const BOOL rc = orig ? orig(context, cmd) : TRUE;
	naru_session* s = naru_from_context(context);
	if (s && cmd)
	{
		add_decode_time(s, t0);
		int slot = SLOT_OTHER;
		switch (cmd->bmp.codecID)
		{
			case RDP_CODEC_ID_REMOTEFX:
			case RDP_CODEC_ID_IMAGE_REMOTEFX:
				slot = SLOT_LEGACY_RFX;
				break;
			case RDP_CODEC_ID_NSCODEC:
				slot = SLOT_LEGACY_NSC;
				break;
			case RDP_CODEC_ID_NONE:
				slot = SLOT_LEGACY_NONE;
				break;
			default:
				break;
		}
		add_bytes(s, slot, cmd->bmp.bitmapDataLength);
	}
	return rc;
}

static BOOL naru_stats_bitmap_update(rdpContext* context, const BITMAP_UPDATE* bitmap)
{
	const pBitmapUpdate orig = atomic_load_explicit(&g_orig_bitmap_update, memory_order_relaxed);
	const uint64_t t0 = now_ns();
	const BOOL rc = orig ? orig(context, bitmap) : TRUE;
	naru_session* s = naru_from_context(context);
	if (s && bitmap)
	{
		add_decode_time(s, t0);
		uint64_t n = 0;
		for (UINT32 i = 0; i < bitmap->number; i++)
			n += bitmap->rectangles[i].bitmapLength;
		add_bytes(s, SLOT_LEGACY_BITMAP, n);
	}
	return rc;
}

/* Static channel data of the main connection (protocol thread). Only counts the drdynvc
 * bytes, for the UDP verdict. FreeRDP installs freerdp_channels_data for every instance. */
static _Atomic(pReceiveChannelData) g_orig_receive_channel_data = NULL;

static BOOL naru_stats_receive_channel_data(freerdp* instance, UINT16 channelId,
                                            const BYTE* data, size_t size, UINT32 flags,
                                            size_t totalSize)
{
	const pReceiveChannelData orig =
	    atomic_load_explicit(&g_orig_receive_channel_data, memory_order_relaxed);
	naru_session* s = instance ? naru_from_context(instance->context) : NULL;
	if (s)
	{
		const char* name = freerdp_channels_get_name_by_id(instance, channelId);
		if (name && strcmp(name, DRDYNVC_SVC_CHANNEL_NAME) == 0)
			atomic_fetch_add_explicit(&s->stats.dvc_tcp_bytes, size, memory_order_relaxed);
	}
	return orig ? orig(instance, channelId, data, size, flags, totalSize) : FALSE;
}

void naru_stats_client_new(freerdp* instance)
{
	if (instance->ReceiveChannelData &&
	    instance->ReceiveChannelData != naru_stats_receive_channel_data)
	{
		atomic_store_explicit(&g_orig_receive_channel_data, instance->ReceiveChannelData,
		                      memory_order_relaxed);
		instance->ReceiveChannelData = naru_stats_receive_channel_data;
	}
}

/* ------------------------------------------------------------------------------------ */
/* RDPGFX hooks — drdynvc thread                                                        */
/* ------------------------------------------------------------------------------------ */

static naru_session* session_from_gfx(RdpgfxClientContext* gfx)
{
	rdpGdi* gdi = gfx ? (rdpGdi*)gfx->custom : NULL;
	return gdi ? naru_from_context(gdi->context) : NULL;
}

static void note_caps(naru_session* s, RdpgfxClientContext* gfx)
{
	/* ConfirmedCaps is written on this same thread when the caps confirm PDU arrives. */
	const uint32_t v = gfx->ConfirmedCaps.version;
	if (atomic_load_explicit(&s->stats.gfx_caps_version, memory_order_relaxed) != v)
		atomic_store_explicit(&s->stats.gfx_caps_version, v, memory_order_relaxed);
}

static void check_hw_decode(naru_session* s, RdpgfxClientContext* gfx,
                            const RDPGFX_SURFACE_COMMAND* cmd)
{
	if (!gfx->GetSurfaceData)
		return;
	/* the surface table is the plugin's, and surfaces are created / deleted on this thread */
	gdiGfxSurface* surface = (gdiGfxSurface*)gfx->GetSurfaceData(gfx, (UINT16)cmd->surfaceId);
	if (!surface)
		return;

	H264_CONTEXT* h264 = NULL;
	switch (cmd->codecId)
	{
		case RDPGFX_CODECID_AVC420:
		case RDPGFX_CODECID_AVC444:
		case RDPGFX_CODECID_AVC444v2:
			h264 = surface->h264;
			break;
#if defined(WITH_GFX_AZURE)
		case RDPGFX_CODECID_HEVC420:
		case RDPGFX_CODECID_HEVC444:
			if (surface->hevc)
			{
				const UINT32 hw = freerdp_hevc_context_get_option(
				    surface->hevc, FREERDP_HEVC_CONTEXT_OPTION_HW_ACCEL);
				atomic_store_explicit(&s->stats.hw_decode, hw ? 1 : 0, memory_order_relaxed);
			}
			return;
#endif
		default:
			return;
	}
	if (!h264)
		return;
	/* The VideoToolbox backend overwrites the requested value with
	 * kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder once its decompression
	 * session exists, i.e. after the first decoded frame (which this command was). */
	const UINT32 hw = h264_context_get_option(h264, H264_CONTEXT_OPTION_HW_ACCEL);
	atomic_store_explicit(&s->stats.hw_decode, hw ? 1 : 0, memory_order_relaxed);
}

static bool is_video_codec(UINT32 codecId)
{
	/* AVC420, AVC444, AVC444v2, HEVC420, HEVC444 (0x12), AV1 (0x01, FreeRDP extension) */
	return codecId == 0x0B || codecId == 0x0E || codecId == 0x0F || codecId == 0x10 ||
	       codecId == 0x12 || codecId == 0x01;
}

/* ---- codec failures (build/handoff/codec-verification.md) ----------------------------
 * gdi drops a video command whose decode failed ("ignoring update") and keeps going: the
 * rectangle stays stale until the server's next key frame, which a P-frame encoder may not
 * send for a long time. FreeRDP patch 0015 counts those drops in rdpGdi; here each command is
 * classified, runs of failures are counted, and the protocol thread asks the server to repaint
 * (Refresh Rect, full desktop, at most once per NARU_REFRESH_MIN_MS). The counters are in
 * naru_stats so the app can escalate (reconnect, other codec) when a run does not end. */
#define NARU_REFRESH_MIN_MS 1000u
#define NARU_REFRESH_PER_RUN 3u

/* Test hook: NARU_TEST_CORRUPT_VIDEO=<n> truncates every n-th AVC420 / HEVC / AV1 command to a few
 * bytes before gdi sees it (a client-side decode failure; nothing is sent to the server);
 * NARU_TEST_CORRUPT_VIDEO=@<n> only the n-th one. Read once per process; unset or 0 = off. */
static atomic_bool g_test_corrupt_once = false;
static int test_corrupt_every(void)
{
	static atomic_int every = -1;
	int v = atomic_load_explicit(&every, memory_order_relaxed);
	if (v < 0)
	{
		const char* env = getenv("NARU_TEST_CORRUPT_VIDEO");
		if (env && env[0] == '@')
		{
			atomic_store(&g_test_corrupt_once, true);
			env++;
		}
		v = env ? atoi(env) : 0;
		if (v < 0)
			v = 0;
		atomic_store_explicit(&every, v, memory_order_relaxed);
	}
	return v;
}

/* Returns the length field it shortened (restore afterwards), NULL if untouched. */
static UINT32* test_corrupt(const RDPGFX_SURFACE_COMMAND* cmd, UINT32* saved)
{
	static atomic_uint count = 0;
	const int every = test_corrupt_every();
	if (every <= 0 || !cmd->extra)
		return NULL;
	UINT32* len = NULL;
	/* AV1 (0x01) carries the same bitstream struct as AVC420 (gdi_SurfaceCommand_AV1) */
	if (cmd->codecId == RDPGFX_CODECID_AVC420 || cmd->codecId == 0x0001)
		len = &((RDPGFX_AVC420_BITMAP_STREAM*)cmd->extra)->length;
#if defined(WITH_GFX_AZURE)
	else if (cmd->codecId == RDPGFX_CODECID_HEVC420 || cmd->codecId == RDPGFX_CODECID_HEVC444)
		len = &((RDPGFX_HEVC_BITMAP_STREAM*)cmd->extra)->length;
#endif
	if (!len)
		return NULL;
	const unsigned k = atomic_fetch_add(&count, 1) + 1;
	if (atomic_load(&g_test_corrupt_once) ? k != (unsigned)every : k % (unsigned)every != 0)
		return NULL;
	*saved = *len;
	*len /= 2; /* cut mid-picture (6 bytes would leave Windows' leading AUD NAL intact) */
	return len;
}

static void note_video_result(naru_session* s, UINT32 codecId, bool failed)
{
	naru_stats_state* ss = &s->stats;
	if (!failed)
	{
		atomic_store_explicit(&ss->codec_failures_run, 0, memory_order_relaxed);
		return;
	}
	atomic_fetch_add_explicit(&ss->codec_failures, 1, memory_order_relaxed);
	atomic_store_explicit(&ss->last_failed_codec, codecId, memory_order_relaxed);
	const uint32_t run =
	    atomic_fetch_add_explicit(&ss->codec_failures_run, 1, memory_order_relaxed) + 1;
	if (run > atomic_load_explicit(&ss->codec_failures_run_max, memory_order_relaxed))
		atomic_store_explicit(&ss->codec_failures_run_max, run, memory_order_relaxed);
	atomic_store_explicit(&ss->refresh_wanted, true, memory_order_relaxed);
}

/* Protocol thread (stats timer and refresh). */
static void send_refresh_if_wanted(naru_session* s)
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

static UINT naru_stats_gfx_surface_command(RdpgfxClientContext* gfx,
                                           const RDPGFX_SURFACE_COMMAND* cmd)
{
	const pcRdpgfxSurfaceCommand orig =
	    atomic_load_explicit(&g_orig_gfx_surface_command, memory_order_relaxed);
	const uint64_t t0 = now_ns();
#if defined(FREERDP_GDI_HAVE_DECODE_ERRORS)
	const rdpGdi* gdi = gfx ? (const rdpGdi*)gfx->custom : NULL;
	const UINT64 errors0 = gdi ? gdi->codecDecodeErrors : 0;
#endif
	UINT32 saved_len = 0;
	UINT32* corrupted = cmd ? test_corrupt(cmd, &saved_len) : NULL;
	const UINT rc = orig ? orig(gfx, cmd) : CHANNEL_RC_OK;
	if (corrupted)
		*corrupted = saved_len;

	naru_session* s = session_from_gfx(gfx);
	if (!s || !cmd)
		return rc;
	add_decode_time(s, t0);
#if defined(FREERDP_GDI_HAVE_DECODE_ERRORS)
	if (is_video_codec(cmd->codecId) && gdi)
		note_video_result(s, cmd->codecId, rc != CHANNEL_RC_OK || gdi->codecDecodeErrors != errors0);
#else
	if (is_video_codec(cmd->codecId))
		note_video_result(s, cmd->codecId, rc != CHANNEL_RC_OK);
#endif

	note_caps(s, gfx);
	add_bytes(s, gfx_slot(cmd->codecId), cmd->length);
	naru_colour_surface_command(s, gfx, cmd, rc); /* colour (naru_colour.c) */

	if (rc == CHANNEL_RC_OK && is_video_codec(cmd->codecId))
	{
		const uint32_t left = atomic_load_explicit(&s->stats.hw_check_countdown,
		                                           memory_order_relaxed);
		if (left == 0)
		{
			check_hw_decode(s, gfx, cmd);
			atomic_store_explicit(&s->stats.hw_check_countdown, NARU_STATS_HW_CHECK_EVERY,
			                      memory_order_relaxed);
		}
		else
			atomic_store_explicit(&s->stats.hw_check_countdown, left - 1,
			                      memory_order_relaxed);
	}
	return rc;
}

static UINT naru_stats_gfx_end_frame(RdpgfxClientContext* gfx,
                                     const RDPGFX_END_FRAME_PDU* endFrame)
{
	const pcRdpgfxEndFrame orig =
	    atomic_load_explicit(&g_orig_gfx_end_frame, memory_order_relaxed);
	const UINT rc = orig ? orig(gfx, endFrame) : CHANNEL_RC_OK;
	naru_session* s = session_from_gfx(gfx);
	if (s)
	{
		note_caps(s, gfx);
		atomic_fetch_add_explicit(&s->stats.gfx_frames, 1, memory_order_relaxed);
	}
	return rc;
}

void naru_stats_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e)
{
	if (!s || !e || strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) != 0)
		return;
	RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
	if (!gfx)
		return;

	/* gdi_graphics_pipeline_init just (re)installed gdi's callbacks; never wrap ourselves. */
	if (gfx->SurfaceCommand && gfx->SurfaceCommand != naru_stats_gfx_surface_command)
	{
		atomic_store_explicit(&g_orig_gfx_surface_command, gfx->SurfaceCommand,
		                      memory_order_relaxed);
		gfx->SurfaceCommand = naru_stats_gfx_surface_command;
	}
	if (gfx->EndFrame && gfx->EndFrame != naru_stats_gfx_end_frame)
	{
		atomic_store_explicit(&g_orig_gfx_end_frame, gfx->EndFrame, memory_order_relaxed);
		gfx->EndFrame = naru_stats_gfx_end_frame;
	}
	/* A (re)connected channel starts over: the old decoder and codec are gone. */
	atomic_store_explicit(&s->stats.hw_decode, -1, memory_order_relaxed);
	atomic_store_explicit(&s->stats.hw_check_countdown, 0, memory_order_relaxed);
	atomic_store_explicit(&s->stats.gfx_restarted, true, memory_order_relaxed);
	naru_colour_channel_reset(s); /* colour (naru_colour.c) */
}

void naru_stats_channel_disconnected(naru_session* s, const ChannelDisconnectedEventArgs* e)
{
	if (!s || !e || strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) != 0)
		return;
	/* The context goes away with the channel; a reconnect brings a fresh one. */
	atomic_store_explicit(&s->stats.gfx_caps_version, 0, memory_order_relaxed);
	/* Closed while the session stays up (not a teardown / reconnect): a codec or protocol
	 * error closed it (rdpgfx_recv_pdu failure → dvcman_channel_close) and the picture is now
	 * frozen. The app should reconnect (codec-verification.md). */
	if (atomic_load(&s->connected) && !atomic_load(&s->user_abort) &&
	    freerdp_is_active_state(s->context))
	{
		atomic_fetch_add_explicit(&s->stats.gfx_channel_closed, 1, memory_order_relaxed);
		WLog_WARN("com.naru.stats", "graphics channel closed while connected: picture frozen");
	}
}

/* ------------------------------------------------------------------------------------ */
/* cheap notes from naru_session.c                                                      */
/* ------------------------------------------------------------------------------------ */

void naru_stats_note_paint(naru_session* s)
{
	if (s)
		atomic_fetch_add_explicit(&s->stats.paint_frames, 1, memory_order_relaxed);
}

void naru_stats_note_desktop(naru_session* s, uint32_t width, uint32_t height)
{
	if (!s)
		return;
	atomic_store_explicit(&s->stats.desktop_width, width, memory_order_relaxed);
	atomic_store_explicit(&s->stats.desktop_height, height, memory_order_relaxed);
}

void naru_stats_note_scale(naru_session* s, uint32_t desktop_scale)
{
	if (s)
		atomic_store_explicit(&s->stats.desktop_scale, desktop_scale, memory_order_relaxed);
}

void naru_stats_note_reconnect(naru_session* s)
{
	if (!s)
		return;
	atomic_fetch_add_explicit(&s->stats.reconnects, 1, memory_order_relaxed);
	/* new server connection: forget the old codec / decoder until graphics arrive again */
	atomic_store_explicit(&s->stats.hw_decode, -1, memory_order_relaxed);
	atomic_store_explicit(&s->stats.gfx_restarted, true, memory_order_relaxed);
}

/* ------------------------------------------------------------------------------------ */
/* refresh — protocol thread                                                            */
/* ------------------------------------------------------------------------------------ */

static void put(char* dst, size_t cap, const char* src)
{
	(void)snprintf(dst, cap, "%s", src ? src : "");
}

/* Where graphics arrive, decided from byte counts (see update_udp_verdict). */
enum
{
	UDP_VERDICT_NONE = 0,     /* no tunnel, or no evidence yet */
	UDP_VERDICT_GRAPHICS = 1, /* graphics arrive over the tunnel */
	UDP_VERDICT_TCP = 2       /* tunnel up, but graphics arrive over TCP */
};

static uint32_t tunnel_flags(rdpContext* ctx)
{
	const rdpSettings* st = ctx->settings;
	if (!freerdp_settings_get_bool(st, FreeRDP_SupportMultitransport))
		return 0;
	/* Takes the multitransport lock; NONE when the context has no multitransport. */
	const FreeRDP_MultitransportTunnelState r =
	    freerdp_multitransport_get_tunnel_state(ctx, TUNNELTYPE_UDPFECR);
	const FreeRDP_MultitransportTunnelState l =
	    freerdp_multitransport_get_tunnel_state(ctx, TUNNELTYPE_UDPFECL);
	if (r == FREERDP_MULTITRANSPORT_TUNNEL_READY)
		return NARU_TRANSPORT_UDP_READY;
	if (l == FREERDP_MULTITRANSPORT_TUNNEL_READY)
		return NARU_TRANSPORT_UDP_READY | NARU_TRANSPORT_UDP_LOSSY;
	if (r == FREERDP_MULTITRANSPORT_TUNNEL_PENDING || l == FREERDP_MULTITRANSPORT_TUNNEL_PENDING)
		return NARU_TRANSPORT_UDP_PENDING;
	return 0;
}

/* Frames in one refresh interval before we judge where graphics arrive. */
#define NARU_STATS_VERDICT_MIN_FRAMES 3u

/* A READY tunnel only says that dynamic channels MAY use it: the server moves them (Soft-Sync)
 * or not, and legacy (non-GFX) graphics never use it. RDPGFX is a dynamic channel, so when it
 * travels over TCP every frame adds bytes to the drdynvc static channel of the main connection
 * (StartFrame + EndFrame + commands: well over 8 bytes per frame even after ZGFX). When it
 * travels over the tunnel, drdynvc on TCP stays (almost) silent. Patch 0003's tunnel counters
 * are not needed for this, and the payload size of the graphics does not matter (ZGFX shrinks a
 * synthetic progressive test pattern 40x, so comparing payload with TCP bytes is useless).
 * Too few frames in the interval leave the previous verdict standing. */
static void update_udp_verdict(naru_stats_state* ss, uint32_t tflags, bool gfx, uint64_t frames_d,
                               uint64_t dvc_tcp_d)
{
	if (!(tflags & NARU_TRANSPORT_UDP_READY))
	{
		ss->udp_verdict = UDP_VERDICT_NONE;
		return;
	}
	if (frames_d < NARU_STATS_VERDICT_MIN_FRAMES)
		return;
	if (!gfx)
		ss->udp_verdict = UDP_VERDICT_TCP; /* legacy graphics: main connection only */
	else if (dvc_tcp_d < frames_d)
		ss->udp_verdict = UDP_VERDICT_GRAPHICS;
	else if (dvc_tcp_d >= frames_d * 8)
		ss->udp_verdict = UDP_VERDICT_TCP;
}

static void describe_transport(rdpContext* ctx, uint32_t tflags, int verdict, char* out,
                               size_t cap)
{
	const rdpSettings* st = ctx->settings;

	if (tflags & NARU_TRANSPORT_GATEWAY)
	{
		const char* kind = NULL;
#if defined(FREERDP_HAVE_CONNECTION_INFO)
		kind = freerdp_get_gateway_transport(ctx);
#else
		/* Without the accessor, name it only when the settings leave a single choice. */
		const char* url = freerdp_settings_get_string(st, FreeRDP_GatewayUrl);
		const BOOL http = freerdp_settings_get_bool(st, FreeRDP_GatewayHttpTransport);
		const BOOL rpc = freerdp_settings_get_bool(st, FreeRDP_GatewayRpcTransport);
		if (url && url[0])
			kind = NULL; /* WebSocket first, then HTTP / RPC fallback */
		else if (http && !rpc)
			kind = "HTTP";
		else if (rpc && !http)
			kind = "RPC";
#endif
		if (kind)
			(void)snprintf(out, cap, "TCP via gateway (%s)", kind);
		else
			put(out, cap, "TCP via gateway");
		return;
	}

	if (tflags & NARU_TRANSPORT_PROXY)
	{
		const UINT32 proxyType = freerdp_settings_get_uint32(st, FreeRDP_ProxyType);
		(void)snprintf(out, cap, "TCP via proxy (%s)",
		               proxyType == PROXY_TYPE_SOCKS ? "SOCKS5" : "HTTP");
		return;
	}

	if (tflags & NARU_TRANSPORT_UDP_READY)
	{
		const char* udp = (tflags & NARU_TRANSPORT_UDP_LOSSY) ? "UDP lossy" : "UDP";
		char ver[24] = "";
#if defined(FREERDP_HAVE_CONNECTION_INFO)
		{
			const UINT16 v = freerdp_multitransport_get_udp_version(
			    ctx, (tflags & NARU_TRANSPORT_UDP_LOSSY) ? TUNNELTYPE_UDPFECL : TUNNELTYPE_UDPFECR);
			if (v == 0x0101) /* RDPUDP_PROTOCOL_VERSION_3: [MS-RDPEUDP2] packets */
				put(ver, sizeof(ver), " (RDP-UDP2)");
			else if (v == 0x0001 || v == 0x0002)
				(void)snprintf(ver, sizeof(ver), " (RDP-UDP v%u)", (unsigned)v);
		}
#endif
		if (verdict == UDP_VERDICT_GRAPHICS)
			(void)snprintf(out, cap, "%s%s + TCP", udp, ver);
		else
			(void)snprintf(out, cap, "TCP + %s tunnel%s", udp, ver);
		return;
	}
	if (tflags & NARU_TRANSPORT_UDP_PENDING)
	{
		put(out, cap, "TCP (UDP pending)");
		return;
	}
	put(out, cap, "TCP");
}

static int audio_part(uint64_t v, char* out, size_t cap)
{
	const unsigned tag = (unsigned)(v >> 48);
	const unsigned ch = (unsigned)((v >> 40) & 0xFF);
	const unsigned rate = (unsigned)((v >> 16) & 0xFFFFFF);
	const unsigned kbit = (unsigned)(v & 0xFFFF);
	const char* name = NULL;
	switch (tag)
	{
		case WAVE_FORMAT_PCM: name = "PCM"; break;
		case WAVE_FORMAT_AAC_MS: name = "AAC"; break;
		case WAVE_FORMAT_ADPCM: name = "ADPCM"; break;
		case WAVE_FORMAT_DVI_ADPCM: name = "IMA ADPCM"; break;
		case WAVE_FORMAT_ALAW: name = "A-law"; break;
		case WAVE_FORMAT_MULAW: name = "mu-law"; break;
		case WAVE_FORMAT_GSM610: name = "GSM"; break;
		case WAVE_FORMAT_OPUS: name = "Opus"; break;
		default: break;
	}
	char tagbuf[8];
	if (!name)
	{
		(void)snprintf(tagbuf, sizeof(tagbuf), "0x%04x", tag);
		name = tagbuf;
	}
	const char* chs = (ch == 1) ? "mono" : (ch == 2) ? "stereo" : "ch";
	if (tag == WAVE_FORMAT_PCM)
		return snprintf(out, cap, "%s %u.%u kHz %s", name, rate / 1000, (rate % 1000) / 100, chs);
	return snprintf(out, cap, "%s %u kbit/s %u.%u kHz %s", name, kbit, rate / 1000,
	                (rate % 1000) / 100, chs);
}

/* "AAC 96 kbit/s 44.1 kHz stereo", "+ mic …" when the microphone is open */
static void describe_audio(naru_stats_state* ss, char* out, size_t cap)
{
	const uint64_t o = atomic_load_explicit(&ss->audio_out, memory_order_relaxed);
	const uint64_t i = atomic_load_explicit(&ss->audio_in, memory_order_relaxed);
	out[0] = '\0';
	int n = 0;
	if (o)
		n = audio_part(o, out, cap);
	if (i && (n >= 0) && ((size_t)n + 8 < cap))
	{
		const unsigned tag = (unsigned)(i >> 48);
		(void)snprintf(out + n, cap - (size_t)n, "%smic %s", n ? " + " : "",
		               tag == WAVE_FORMAT_AAC_MS ? "AAC" : tag == WAVE_FORMAT_PCM ? "PCM" : "other");
	}
}

#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
/* channel threads */
void naru_stats_audio_format(naru_session* s, const AudioFormatChangedEventArgs* e)
{
	const uint64_t kbit = (8ull * e->nAvgBytesPerSec + 500) / 1000;
	const uint64_t v = ((uint64_t)e->wFormatTag << 48) | ((uint64_t)(e->nChannels & 0xFF) << 40) |
	                   ((uint64_t)(e->nSamplesPerSec & 0xFFFFFF) << 16) | (kbit & 0xFFFF);
	atomic_store_explicit(e->capture ? &s->stats.audio_in : &s->stats.audio_out, v,
	                      memory_order_relaxed);
}
#endif

static void describe_security(rdpContext* ctx, char* out, size_t cap)
{
	const rdpSettings* st = ctx->settings;
	const UINT32 sel = freerdp_settings_get_uint32(st, FreeRDP_SelectedProtocol);

	const char* tls = "TLS";
	char tlsbuf[24];
#if defined(FREERDP_HAVE_CONNECTION_INFO)
	{
		/* OpenSSL names: "TLSv1.3", "TLSv1.2", … -> "TLS 1.3" */
		const char* v = freerdp_get_tls_version(ctx);
		if (v && strncmp(v, "TLSv", 4) == 0)
		{
			(void)snprintf(tlsbuf, sizeof(tlsbuf), "TLS %s", v + 4);
			tls = tlsbuf;
		}
	}
#else
	(void)tlsbuf;
#endif

	switch (sel)
	{
		case NARU_PROTOCOL_RDP:
		{
			const UINT32 m = freerdp_settings_get_uint32(st, FreeRDP_EncryptionMethods);
			const char* bits = NULL;
			if (m & ENCRYPTION_METHOD_FIPS)
				bits = "FIPS";
			else if (m & ENCRYPTION_METHOD_128BIT)
				bits = "128-bit";
			else if (m & ENCRYPTION_METHOD_56BIT)
				bits = "56-bit";
			else if (m & ENCRYPTION_METHOD_40BIT)
				bits = "40-bit";
			if (bits)
				(void)snprintf(out, cap, "RDP standard (%s)", bits);
			else
				put(out, cap, "RDP standard (no encryption)");
			return;
		}
		case NARU_PROTOCOL_SSL:
			put(out, cap, tls);
			return;
		case NARU_PROTOCOL_HYBRID:
			(void)snprintf(out, cap, "NLA (CredSSP) + %s", tls);
			return;
		case NARU_PROTOCOL_HYBRID_EX:
			(void)snprintf(out, cap, "NLA (CredSSP, EUA) + %s", tls);
			return;
		case NARU_PROTOCOL_RDSTLS:
			(void)snprintf(out, cap, "RDSTLS + %s", tls);
			return;
		case NARU_PROTOCOL_RDSAAD:
			(void)snprintf(out, cap, "Entra ID (RDSAAD) + %s", tls);
			return;
		default:
			(void)snprintf(out, cap, "protocol 0x%x", (unsigned)sel);
			return;
	}
}

static void describe_server(rdpContext* ctx, char* out, size_t cap)
{
	const rdpSettings* st = ctx->settings;
	const char* host = freerdp_settings_get_string(st, FreeRDP_ServerHostname);
	const UINT32 port = freerdp_settings_get_uint32(st, FreeRDP_ServerPort);
	if (!host || !host[0])
	{
		out[0] = '\0';
		return;
	}
	const bool v6 = strchr(host, ':') != NULL;
	if (port && port != 3389)
		(void)snprintf(out, cap, v6 ? "[%s]:%u" : "%s:%u", host, (unsigned)port);
	else
		put(out, cap, host);
}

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
			tflags |= tunnel_flags(ctx); /* the client declines UDP behind a gateway / proxy */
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
			put(o.graphics, sizeof(o.graphics), slot_name(ss->current_codec, caps));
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

	update_udp_verdict(ss, tflags, caps != 0, frames_d, dvc_tcp_d);
	if (ss->udp_verdict == UDP_VERDICT_GRAPHICS)
		tflags |= NARU_TRANSPORT_UDP_GRAPHICS;
	o.transport_flags = tflags;
	describe_transport(ctx, tflags, ss->udp_verdict, o.transport, sizeof(o.transport));
	describe_security(ctx, o.security, sizeof(o.security));
	describe_server(ctx, o.server, sizeof(o.server));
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
	describe_audio(ss, o.audio, sizeof(o.audio));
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
