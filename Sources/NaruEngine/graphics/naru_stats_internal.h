/* Private to the statistics files: naru_stats.c (refresh, timer, lifecycle), naru_stats_codecs.c,
 * naru_stats_hooks.c, naru_stats_describe.c, and naru_codec_recovery.c (architecture.md 4.3). */
#ifndef NARU_STATS_INTERNAL_H
#define NARU_STATS_INTERNAL_H

#include <stdio.h>
#include <time.h>

#include "naru_internal.h"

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

static inline uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static inline void put(char* dst, size_t cap, const char* src)
{
	(void)snprintf(dst, cap, "%s", src ? src : "");
}

/* ---- naru_stats_codecs.c ---- */
int naru_stats_gfx_slot(UINT32 codecId);
const char* naru_stats_slot_name(int slot, uint32_t caps_version);

/* ---- naru_stats_hooks.c: legacy graphics wrappers, installed by naru_stats_post_connect ---- */
/* gdi_init installs the same static gdi functions for every session, so one copy is enough.
 * Atomics because two sessions may store (the same value) concurrently. */
extern _Atomic(pSurfaceBits) g_orig_surface_bits;
extern _Atomic(pBitmapUpdate) g_orig_bitmap_update;
BOOL naru_stats_surface_bits(rdpContext* context, const SURFACE_BITS_COMMAND* cmd);
BOOL naru_stats_bitmap_update(rdpContext* context, const BITMAP_UPDATE* bitmap);

/* ---- naru_stats_describe.c ---- */
/* Where graphics arrive, decided from byte counts (see naru_stats_update_udp_verdict). */
enum
{
	UDP_VERDICT_NONE = 0,     /* no tunnel, or no evidence yet */
	UDP_VERDICT_GRAPHICS = 1, /* graphics arrive over the tunnel */
	UDP_VERDICT_TCP = 2       /* tunnel up, but graphics arrive over TCP */
};
uint32_t naru_stats_tunnel_flags(rdpContext* ctx);
void naru_stats_update_udp_verdict(naru_stats_state* ss, uint32_t tflags, bool gfx, uint64_t frames_d,
                        uint64_t dvc_tcp_d);
void naru_stats_describe_transport(rdpContext* ctx, uint32_t tflags, int verdict, char* out, size_t cap);
void naru_stats_describe_audio(naru_stats_state* ss, char* out, size_t cap);
void naru_stats_describe_security(rdpContext* ctx, char* out, size_t cap);
void naru_stats_describe_server(rdpContext* ctx, char* out, size_t cap);

/* ---- naru_codec_recovery.c: protocol thread (stats timer and refresh) ---- */
void send_refresh_if_wanted(naru_session* s);

#endif
