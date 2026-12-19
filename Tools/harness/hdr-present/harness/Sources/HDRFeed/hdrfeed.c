#include "hdrfeed.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/codec/hevc.h>
#include <freerdp/codec/color.h>
#include <freerdp/gdi/gfx.h>

#include "naru_internal.h"
#include "naru_colour.h"

struct hdrfeed
{
	naru_session* s;
	rdpContext ctx;
	rdpGdi gdi;
	gdiGfxSurface surface;
	RdpgfxClientContext gfx;
	FREERDP_HEVC_CONTEXT* hevc;
	uint8_t* surf;
	uint8_t* fb;
	uint32_t w, h, W, H, ox, oy;
	uint8_t** aus;
	uint32_t* sizes;
	size_t n;
};

static gdiGfxSurface* g_surface;
static void* get_surface(RdpgfxClientContext* ctx, UINT16 id)
{
	(void)ctx;
	(void)id;
	return g_surface;
}

hdrfeed* hdrfeed_open(const char* path, uint32_t w, uint32_t h, uint32_t W, uint32_t H, uint32_t ox, uint32_t oy)
{
	FILE* fp = fopen(path, "rb");
	if (!fp)
		return NULL;
	hdrfeed* f = calloc(1, sizeof(*f));
	uint32_t len = 0;
	while (fread(&len, 4, 1, fp) == 1)
	{
		f->aus = realloc(f->aus, (f->n + 1) * sizeof(uint8_t*));
		f->sizes = realloc(f->sizes, (f->n + 1) * sizeof(uint32_t));
		f->aus[f->n] = malloc(len);
		if (fread(f->aus[f->n], 1, len, fp) != len)
			break;
		f->sizes[f->n++] = len;
	}
	fclose(fp);
	f->w = w;
	f->h = h;
	f->W = W;
	f->H = H;
	f->ox = ox;
	f->oy = oy;
	f->surf = calloc(4ull * w, h);
	f->fb = calloc(4ull * W, H);
	f->hevc = freerdp_hevc_context_new(FALSE);
	if (!f->hevc || !freerdp_hevc_context_set_option(f->hevc, FREERDP_HEVC_CONTEXT_OPTION_HW_ACCEL, 1) ||
	    !freerdp_hevc_context_reset(f->hevc, w, h))
	{
		hdrfeed_close(f);
		return NULL;
	}
	f->s = calloc(1, sizeof(naru_session));
	f->gdi.width = W;
	f->gdi.height = H;
	f->ctx.gdi = &f->gdi;
	f->s->context = &f->ctx;
	f->surface.surfaceId = 1;
	f->surface.width = f->surface.mappedWidth = f->surface.outputTargetWidth = w;
	f->surface.height = f->surface.mappedHeight = f->surface.outputTargetHeight = h;
	f->surface.outputMapped = TRUE;
	f->surface.outputOriginX = ox;
	f->surface.outputOriginY = oy;
	f->surface.data = f->surf;
	f->surface.scanline = 4 * w;
	f->surface.hevc = f->hevc;
	f->gfx.GetSurfaceData = get_surface;
	return f;
}

size_t hdrfeed_frames(const hdrfeed* f)
{
	return f ? f->n : 0;
}

bool hdrfeed_decode(hdrfeed* f, size_t i)
{
	if (!f || i >= f->n)
		return false;
	RECTANGLE_16 full = { 0, 0, (UINT16)f->w, (UINT16)f->h };
	const INT32 rc = freerdp_hevc_decompress(f->hevc, f->aus[i], f->sizes[i], f->surf, PIXEL_FORMAT_BGRX32, 4 * f->w,
	                                         f->w, f->h, &full, 1);
	if (rc < 0)
		return false;
	/* gdi: the surface goes to the output 1:1 */
	for (uint32_t y = 0; y < f->h; y++)
		memcpy(f->fb + (size_t)(y + f->oy) * 4 * f->W + 4ull * f->ox, f->surf + (size_t)y * 4 * f->w, 4ull * f->w);
	RDPGFX_SURFACE_COMMAND cmd = { 0 };
	cmd.surfaceId = 1;
	cmd.codecId = RDPGFX_CODECID_HEVC420;
	cmd.right = f->w;
	cmd.bottom = f->h;
	g_surface = &f->surface;
	naru_colour_surface_command(f->s, &f->gfx, &cmd, CHANNEL_RC_OK);
	return true;
}

void* hdrfeed_session(hdrfeed* f)
{
	return f ? f->s : NULL;
}

uint8_t* hdrfeed_framebuffer(hdrfeed* f)
{
	return f ? f->fb : NULL;
}

uint32_t hdrfeed_stride(const hdrfeed* f)
{
	return f ? 4 * f->W : 0;
}

void hdrfeed_close(hdrfeed* f)
{
	if (!f)
		return;
	if (f->s)
	{
		naru_colour_session_free(f->s);
		free(f->s);
	}
	if (f->hevc)
		freerdp_hevc_context_free(f->hevc);
	for (size_t i = 0; i < f->n; i++)
		free(f->aus[i]);
	free(f->aus);
	free(f->sizes);
	free(f->surf);
	free(f->fb);
	free(f);
}
