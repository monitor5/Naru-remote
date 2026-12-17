/*
 * Colour description of the video stream and the HDR plane (build/handoff/hdr.md).
 *
 * Threads and data flow
 *  - The RDPGFX SurfaceCommand wrapper in naru_stats.c calls naru_colour_surface_command on
 *    the GFX channel thread after gdi decoded a command. For H.264/HEVC it reads the decoder's
 *    colour description (FreeRDP patch 0011: H264_CONTEXT_OPTION_COLOUR / _COLOUR_PATH) into
 *    relaxed atomics, and when HDR output is on (profile AUTO + the renderer asked for it) it
 *    has the decoder convert the picture into the HDR plane under the plane lock.
 *  - naru_session_get_colour_info / _set_hdr_* / _lock_hdr_plane: any thread.
 *  - State lives in a small table keyed by session (no field in naru_session, so
 *    naru_internal.h stays untouched); entries are created on first use and removed by
 *    naru_colour_session_free.
 * Without patch 0011 in the engine everything compiles to "not known" and no plane.
 */
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/config.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/codec/h264.h>
#include <freerdp/codec/hevc.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client/rdpgfx.h>

#include "naru_colour.h"

#if defined(H264_COLOUR_VALID) /* FreeRDP patch 0011 */
#define NARU_HAVE_COLOUR 1
#endif

typedef struct naru_colour_state
{
	struct naru_colour_state* next;
	naru_session* session;

	/* GFX thread writes, any thread reads */
	_Atomic uint32_t colour; /* H264_CONTEXT_OPTION_COLOUR, 0 = unknown */
	_Atomic uint32_t path;   /* H264_COLOUR_PATH */

	/* any thread */
	atomic_int mode;       /* naru_hdr_mode */
	atomic_bool wanted;    /* the renderer asked for the HDR plane */

	/* the HDR plane, guarded by lock */
	pthread_mutex_t lock;
	uint32_t* plane;
	uint32_t width, height;
	uint64_t generation;
	bool dirty_set;
	int32_t dl, dt, dr, db; /* dirty rectangle, exclusive right / bottom */
	bool active;
	bool producing; /* plane filled by the last HDR frame */
} naru_colour_state;

static pthread_mutex_t g_table_lock = PTHREAD_MUTEX_INITIALIZER;
static naru_colour_state* g_table;

static naru_colour_state* state_find(naru_session* s, bool create)
{
	if (!s)
		return NULL;
	pthread_mutex_lock(&g_table_lock);
	naru_colour_state* c = g_table;
	while (c && c->session != s)
		c = c->next;
	if (!c && create)
	{
		c = calloc(1, sizeof(*c));
		if (c)
		{
			c->session = s;
			pthread_mutex_init(&c->lock, NULL);
			atomic_init(&c->mode, NARU_HDR_AUTO);
			c->next = g_table;
			g_table = c;
		}
	}
	pthread_mutex_unlock(&g_table_lock);
	return c;
}

void naru_colour_session_free(naru_session* s)
{
	pthread_mutex_lock(&g_table_lock);
	naru_colour_state** pp = &g_table;
	naru_colour_state* c = NULL;
	while (*pp)
	{
		if ((*pp)->session == s)
		{
			c = *pp;
			*pp = c->next;
			break;
		}
		pp = &(*pp)->next;
	}
	pthread_mutex_unlock(&g_table_lock);
	if (!c)
		return;
	pthread_mutex_destroy(&c->lock);
	free(c->plane);
	free(c);
}

/* plane lock held */
static void plane_free_locked(naru_colour_state* c)
{
	if (!c->plane)
		return;
	free(c->plane);
	c->plane = NULL;
	c->width = c->height = 0;
	c->active = false;
	c->dirty_set = false;
	c->generation++;
}

void naru_colour_channel_reset(naru_session* s)
{
	naru_colour_state* c = state_find(s, false);
	if (!c)
		return;
	atomic_store_explicit(&c->colour, 0, memory_order_relaxed);
	atomic_store_explicit(&c->path, 0, memory_order_relaxed);
	pthread_mutex_lock(&c->lock);
	plane_free_locked(c);
	pthread_mutex_unlock(&c->lock);
}

static bool output_effective(naru_colour_state* c)
{
	return atomic_load_explicit(&c->wanted, memory_order_relaxed) &&
	       atomic_load_explicit(&c->mode, memory_order_relaxed) == NARU_HDR_AUTO;
}

void naru_session_set_hdr_mode(naru_session* session, naru_hdr_mode mode)
{
	naru_colour_state* c = state_find(session, true);
	if (!c)
		return;
	atomic_store_explicit(&c->mode, mode == NARU_HDR_OFF ? NARU_HDR_OFF : NARU_HDR_AUTO,
	                      memory_order_relaxed);
	if (!output_effective(c))
	{
		pthread_mutex_lock(&c->lock);
		plane_free_locked(c);
		pthread_mutex_unlock(&c->lock);
	}
}

void naru_session_set_hdr_output(naru_session* session, bool wanted)
{
	naru_colour_state* c = state_find(session, true);
	if (!c)
		return;
	atomic_store_explicit(&c->wanted, wanted, memory_order_relaxed);
	if (!output_effective(c))
	{
		pthread_mutex_lock(&c->lock);
		plane_free_locked(c);
		pthread_mutex_unlock(&c->lock);
	}
}

#if defined(NARU_HAVE_COLOUR)

static bool is_avc(UINT32 codecId)
{
	return codecId == RDPGFX_CODECID_AVC420 || codecId == RDPGFX_CODECID_AVC444 ||
	       codecId == RDPGFX_CODECID_AVC444v2;
}

/* plane lock held: the plane covers the current desktop */
static bool plane_ensure_locked(naru_colour_state* c, uint32_t w, uint32_t h)
{
	if (c->plane && c->width == w && c->height == h)
		return true;
	plane_free_locked(c);
	if (w == 0 || h == 0 || w > 16384 || h > 16384)
		return false;
	c->plane = calloc(2ull * w * h, sizeof(uint32_t));
	if (!c->plane)
		return false;
	c->width = w;
	c->height = h;
	c->generation++;
	return true;
}

static void hdr_plane_write(naru_colour_state* c, naru_session* s, gdiGfxSurface* surface,
                            const RDPGFX_SURFACE_COMMAND* cmd)
{
	rdpContext* ctx = s->context;
	rdpGdi* gdi = ctx ? ctx->gdi : NULL;
	if (!gdi || !surface->hevc || !surface->outputMapped || !surface->data)
		return;
	/* gdi copies an unscaled surface 1:1; a scaled one (SurfaceToScaledOutput) stays SDR */
	if (surface->outputTargetWidth != surface->mappedWidth ||
	    surface->outputTargetHeight != surface->mappedHeight)
		return;
	(void)freerdp_hevc_context_set_option(surface->hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 1);
	const uint32_t W = gdi->width, H = gdi->height;
	const int32_t dx = (int32_t)surface->outputOriginX, dy = (int32_t)surface->outputOriginY;
	pthread_mutex_lock(&c->lock);
	if (output_effective(c) && plane_ensure_locked(c, W, H))
	{
		const uint32_t cw = (uint32_t)MIN((uint64_t)W, (uint64_t)dx + surface->mappedWidth);
		const uint32_t ch = (uint32_t)MIN((uint64_t)H, (uint64_t)dy + surface->mappedHeight);
		if (freerdp_hevc_context_convert_hdr(surface->hevc, c->plane, 2 * W, dx, dy, cw, ch,
		                                     surface->data, surface->scanline))
		{
			/* the command's rectangle covers the regions converted */
			const int32_t l = MAX(0, dx + (int32_t)cmd->left), t = MAX(0, dy + (int32_t)cmd->top);
			const int32_t r = MIN((int32_t)cw, dx + (int32_t)cmd->right);
			const int32_t b = MIN((int32_t)ch, dy + (int32_t)cmd->bottom);
			if (l < r && t < b)
			{
				if (!c->dirty_set)
				{
					c->dl = l;
					c->dt = t;
					c->dr = r;
					c->db = b;
					c->dirty_set = true;
				}
				else
				{
					c->dl = MIN(c->dl, l);
					c->dt = MIN(c->dt, t);
					c->dr = MAX(c->dr, r);
					c->db = MAX(c->db, b);
				}
			}
			c->active = true;
			c->producing = true;
			c->generation++;
		}
	}
	pthread_mutex_unlock(&c->lock);
}

void naru_colour_surface_command(naru_session* s, RdpgfxClientContext* gfx,
                                 const RDPGFX_SURFACE_COMMAND* cmd, UINT rc)
{
	if (!s || !gfx || !cmd || rc != CHANNEL_RC_OK || !gfx->GetSurfaceData)
		return;
	const bool hevc = cmd->codecId == RDPGFX_CODECID_HEVC420 || cmd->codecId == RDPGFX_CODECID_HEVC444;
	if (!hevc && !is_avc(cmd->codecId))
		return;
	naru_colour_state* c = state_find(s, true);
	if (!c)
		return;
	/* the surface table is the channel's; surfaces are created / deleted on this thread */
	gdiGfxSurface* surface = (gdiGfxSurface*)gfx->GetSurfaceData(gfx, (UINT16)cmd->surfaceId);
	if (!surface)
		return;
	UINT32 colour = 0, path = 0;
	if (hevc && surface->hevc)
	{
		colour = freerdp_hevc_context_get_option(surface->hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR);
		path = freerdp_hevc_context_get_option(surface->hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR_PATH);
	}
	else if (!hevc && surface->h264)
	{
		colour = h264_context_get_option(surface->h264, H264_CONTEXT_OPTION_COLOUR);
		path = h264_context_get_option(surface->h264, H264_CONTEXT_OPTION_COLOUR_PATH);
	}
	if (!H264_COLOUR_VALID(colour))
		return;
	atomic_store_explicit(&c->colour, colour, memory_order_relaxed);
	atomic_store_explicit(&c->path, path, memory_order_relaxed);
	if (hevc && path >= H264_COLOUR_PATH_SDR_GAMUT && output_effective(c))
		hdr_plane_write(c, s, surface, cmd);
	else if (hevc && surface->hevc)
	{
		(void)freerdp_hevc_context_set_option(surface->hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 0);
		pthread_mutex_lock(&c->lock);
		c->producing = false;
		pthread_mutex_unlock(&c->lock);
	}
}

#else /* engine without patch 0011 */

void naru_colour_surface_command(naru_session* s, RdpgfxClientContext* gfx,
                                 const RDPGFX_SURFACE_COMMAND* cmd, UINT rc)
{
	(void)s;
	(void)gfx;
	(void)cmd;
	(void)rc;
}

#endif

static const char* primaries_name(uint8_t p)
{
	switch (p)
	{
		case 1:
			return "BT.709";
		case 5:
		case 6:
			return "BT.601";
		case 9:
			return "BT.2020";
		case 11:
			return "DCI-P3";
		case 12:
			return "P3";
		default:
			return NULL;
	}
}

bool naru_session_get_colour_info(naru_session* session, naru_colour_info* out)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	naru_colour_state* c = state_find(session, false);
	if (!c)
		return false;
#if defined(NARU_HAVE_COLOUR)
	const uint32_t v = atomic_load_explicit(&c->colour, memory_order_relaxed);
	const uint32_t path = atomic_load_explicit(&c->path, memory_order_relaxed);
	if (!H264_COLOUR_VALID(v))
		return false;
	out->known = true;
	out->bit_depth = (uint8_t)H264_COLOUR_BIT_DEPTH(v);
	out->chroma = (uint8_t)H264_COLOUR_CHROMA(v);
	out->full_range = H264_COLOUR_FULL_RANGE(v) != 0;
	out->primaries = (uint8_t)H264_COLOUR_PRIMARIES(v);
	out->transfer = (uint8_t)H264_COLOUR_TRANSFER(v);
	out->matrix = (uint8_t)H264_COLOUR_MATRIX(v);
	out->hdr = out->transfer == 16 || out->transfer == 18;
	out->path = (naru_colour_path)path;
	pthread_mutex_lock(&c->lock);
	out->hdr_output = c->plane && c->producing;
	pthread_mutex_unlock(&c->lock);
	const char* prim = primaries_name(out->primaries);
	const char* tf = out->transfer == 16 ? "PQ" : out->transfer == 18 ? "HLG" : "SDR";
	switch (out->path)
	{
		case NARU_COLOUR_PATH_RDP:
			/* what is shown: the protocol's colourimetry, whatever the stream labels say */
			(void)snprintf(out->summary, sizeof(out->summary), "%u-bit BT.709 SDR",
			               (unsigned)out->bit_depth);
			break;
		case NARU_COLOUR_PATH_SDR_GAMUT:
			(void)snprintf(out->summary, sizeof(out->summary),
			               out->hdr_output ? "%u-bit %s SDR (wide gamut)" : "%u-bit %s SDR → sRGB",
			               (unsigned)out->bit_depth, prim ? prim : "wide-gamut");
			break;
		case NARU_COLOUR_PATH_HDR_TONEMAP:
			if (out->hdr_output)
				(void)snprintf(out->summary, sizeof(out->summary), "%u-bit %s %s (HDR)",
				               (unsigned)out->bit_depth, prim ? prim : "", tf);
			else
				(void)snprintf(out->summary, sizeof(out->summary),
				               "%u-bit %s %s → SDR (tone-mapped)", (unsigned)out->bit_depth,
				               prim ? prim : "", tf);
			break;
		default:
			break;
	}
	return true;
#else
	return false;
#endif
}

bool naru_session_lock_hdr_plane(naru_session* session, naru_hdr_plane* out, bool clear_dirty)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	naru_colour_state* c = state_find(session, false);
	if (!c)
		return false;
	pthread_mutex_lock(&c->lock);
	if (!c->plane)
	{
		pthread_mutex_unlock(&c->lock);
		return false;
	}
	out->texels = c->plane;
	out->width = c->width;
	out->height = c->height;
	out->stride = 2 * c->width;
	out->generation = c->generation;
	out->active = c->active;
	if (c->dirty_set)
		out->dirty = (naru_rect){ c->dl, c->dt, c->dr - c->dl, c->db - c->dt };
	if (clear_dirty)
		c->dirty_set = false;
	return true; /* stays locked */
}

void naru_session_unlock_hdr_plane(naru_session* session)
{
	naru_colour_state* c = state_find(session, false);
	if (c)
		pthread_mutex_unlock(&c->lock);
}
