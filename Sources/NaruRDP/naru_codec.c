/*
 * Codec policy that the command line cannot express (build/handoff/codec-verification.md).
 *
 * "/gfx:AVC420:on,AVC444:off" alone does NOT give a 4:2:0 session: in the RDPGFX 10.x / 11.x
 * capability sets a client can only disable AVC as a whole (RDPGFX_CAPS_FLAG_AVC_DISABLED), so
 * with AVC420 on FreeRDP leaves AVC enabled there and Windows picks AVC444v2 (measured on the
 * real host). Only the 8.1 capability set has an "AVC420 only" flag. So when H.264 4:2:0 is
 * asked for without AVC444 and without HEVC (and no explicit /gfx:mask:), the capability sets
 * above 8.1 are filtered out.
 */
#include <inttypes.h>
#include <string.h>

#include <freerdp/config.h>
#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/log.h>

#include "naru_internal.h"

#define TAG "com.naru.codec"

/* Bit positions of FreeRDP_GfxCapsFilter follow the capability list in
 * channels/rdpgfx/client/rdpgfx_main.c (rdpgfx_is_capability_filtered): the FreeRDP AV1 / AV2
 * versions first when built, then 8.0, 8.1, 10.0 … A set bit filters that version out. */
static uint32_t caps_filter_keep_8x(void)
{
	unsigned first8 = 0;
#if defined(WITH_GFX_AV1)
	first8++;
#endif
#if defined(WITH_GFX_AV2)
	first8++;
#endif
	/* keep everything below 8.0 (AV1/AV2, only offered when asked for) plus 8.0 and 8.1 */
	const unsigned keep = first8 + 2;
	return ~((1u << keep) - 1u);
}

void naru_codec_apply_policy(naru_session* s)
{
	if (!s || !s->context || !s->context->settings)
		return;
	rdpSettings* st = s->context->settings;
	if (!freerdp_settings_get_bool(st, FreeRDP_SupportGraphicsPipeline))
		return;
	if (freerdp_settings_get_uint32(st, FreeRDP_GfxCapsFilter) != 0)
		return; /* the caller chose capability sets itself */
	const bool avc420 = freerdp_settings_get_bool(st, FreeRDP_GfxH264);
	const bool avc444 = freerdp_settings_get_bool(st, FreeRDP_GfxAVC444) ||
	                    freerdp_settings_get_bool(st, FreeRDP_GfxAVC444v2);
	bool hevc = false;
#if defined(WITH_GFX_AZURE)
	hevc = freerdp_settings_get_bool(st, FreeRDP_GfxCodecHEVC);
#endif
	bool av1 = false;
#if defined(WITH_GFX_AV1)
	av1 = freerdp_settings_get_bool(st, FreeRDP_GfxCodecAV1);
#endif
	if (!avc420 || avc444 || hevc || av1)
		return;
	const uint32_t filter = caps_filter_keep_8x();
	if (freerdp_settings_set_uint32(st, FreeRDP_GfxCapsFilter, filter))
		WLog_INFO(TAG, "H.264 4:2:0 only: offering RDPGFX 8.0/8.1 (caps filter 0x%08" PRIx32 ")",
		          filter);
}

/* ---- AV1 ---------------------------------------------------------------------------------
 * Only FreeRDP-based servers send AV1 (RDPGFX capability set FRDP_1, which Windows ignores).
 * "/naru-av1:" (from the app; FreeRDP's own "/gfx:AV1:on" does not exist in an engine built
 * without AV1, so the app cannot spell it):
 *   off  - never offered (default)
 *   auto - offered when it will not stutter: with a VideoToolbox AV1 hardware decoder (M3 and
 *          later), or in software (dav1d) for desktops up to NARU_AV1_SW_MAX_PIXELS. Above that
 *          a server offering AV1 next to H.264/HEVC is left to the hardware codecs. Measured on
 *          an M1 Max (codec-verification.md): dav1d 4 threads, full-motion 1080p 7.7-8.1 ms,
 *          2560x1440 8.3-8.7 ms, 3008x1692 9.6-9.9 ms, 3840x2160 11-13 ms, 5120x2880 14-20 ms
 *          per frame, versus HEVC hardware 2.1 ms (1080p) / 5.0 ms (4K).
 *   on   - always offered (when the engine has AV1).
 * The server picks: offering AV1 changes nothing for a server that does not know FRDP_1. */
#define NARU_AV1_SW_MAX_PIXELS (2560u * 1600u)

#if defined(WITH_GFX_AV1) && defined(__APPLE__)
#include <VideoToolbox/VideoToolbox.h>
static bool av1_hardware_decoder(void)
{
	static int cached = -1;
	if (cached < 0)
		cached = VTIsHardwareDecodeSupported('av01') ? 1 : 0;
	return cached == 1;
}
#endif

bool naru_codec_take_arg(naru_session* s, const char* arg)
{
	static const char prefix[] = "/naru-av1:";
	if (!s || !arg || strncmp(arg, prefix, sizeof(prefix) - 1) != 0)
		return false;
	const char* v = arg + sizeof(prefix) - 1;
	s->av1_policy = (strcmp(v, "on") == 0) ? 2 : (strcmp(v, "auto") == 0) ? 1 : 0;
	return true;
}

void naru_codec_pre_connect(naru_session* s)
{
	if (!s || !s->context || !s->context->settings)
		return;
#if defined(WITH_GFX_AV1)
	rdpSettings* st = s->context->settings;
	bool offer = false;
	const char* why = "off";
	if (s->av1_policy == 2)
	{
		offer = true;
		why = "on";
	}
	else if (s->av1_policy == 1)
	{
		const uint64_t px = (uint64_t)freerdp_settings_get_uint32(st, FreeRDP_DesktopWidth) *
		                    freerdp_settings_get_uint32(st, FreeRDP_DesktopHeight);
#if defined(__APPLE__)
		if (av1_hardware_decoder())
		{
			offer = true;
			why = "auto: hardware decoder";
		}
		else
#endif
		    if (px <= NARU_AV1_SW_MAX_PIXELS)
		{
			offer = true;
			why = "auto: software, desktop small enough";
		}
		else
			why = "auto: software decoder too slow at this size";
	}
	(void)freerdp_settings_set_bool(st, FreeRDP_GfxCodecAV1, offer);
	if (offer)
		(void)freerdp_settings_set_uint32(st, FreeRDP_GfxCodecAV1Profile, 1); /* 4:4:4 allowed */
	WLog_INFO(TAG, "AV1 %s (%s)", offer ? "offered" : "not offered", why);
#else
	if (s->av1_policy == 2)
		WLog_WARN(TAG, "AV1 asked for, but this engine is built without AV1");
#endif
}
