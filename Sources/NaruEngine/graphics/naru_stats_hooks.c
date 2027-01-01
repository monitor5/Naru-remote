/*
 * Statistics hooks: legacy graphics, main-connection channel data and RDPGFX wrappers, codec
 * failure accounting and the test corruption hook (graphics / drdynvc / protocol threads).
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

#include "naru_colour.h" /* colour (hdr.md) */
#include "naru_internal.h"
#include "naru_stats_internal.h"

/* Re-read the decoder's hardware flag every n-th video surface command (it can change when
 * the decoder is re-created, e.g. after a resize). */
#define NARU_STATS_HW_CHECK_EVERY 64u

static void add_bytes(naru_session* s, int slot, uint64_t n)
{
	/* +1 so that an empty command still counts as "this codec was used" */
	atomic_fetch_add_explicit(&s->stats.codec_bytes[slot], n + 1, memory_order_relaxed);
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
_Atomic(pSurfaceBits) g_orig_surface_bits = NULL;
_Atomic(pBitmapUpdate) g_orig_bitmap_update = NULL;
static _Atomic(pcRdpgfxSurfaceCommand) g_orig_gfx_surface_command = NULL;
static _Atomic(pcRdpgfxEndFrame) g_orig_gfx_end_frame = NULL;

BOOL naru_stats_surface_bits(rdpContext* context, const SURFACE_BITS_COMMAND* cmd)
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

BOOL naru_stats_bitmap_update(rdpContext* context, const BITMAP_UPDATE* bitmap)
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

/* ---- codec failures (docs/handoff/codec-verification.md) ----------------------------
 * gdi drops a video command whose decode failed ("ignoring update") and keeps going: the
 * rectangle stays stale until the server's next key frame, which a P-frame encoder may not
 * send for a long time. FreeRDP patch 0015 counts those drops in rdpGdi; here each command is
 * classified, runs of failures are counted, and the protocol thread asks the server to repaint
 * (Refresh Rect, full desktop, at most once per NARU_REFRESH_MIN_MS). The counters are in
 * naru_stats so the app can escalate (reconnect, other codec) when a run does not end. */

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
	add_bytes(s, naru_stats_gfx_slot(cmd->codecId), cmd->length);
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
