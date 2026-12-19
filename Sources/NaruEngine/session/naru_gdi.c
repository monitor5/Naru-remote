/*
 * Graphics, pointer and keyboard-indicator callbacks (protocol / GFX thread).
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
#include "naru_input.h"

/* ------------------------------------------------------------------------------------ */
/* graphics                                                                             */
/* ------------------------------------------------------------------------------------ */

void naru_announce_desktop(naru_session* s)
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

BOOL naru_begin_paint(rdpContext* context)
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

BOOL naru_end_paint(rdpContext* context)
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

BOOL naru_desktop_resize(rdpContext* context)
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

BOOL naru_play_sound(rdpContext* context, const PLAY_SOUND_UPDATE* play_sound)
{
	(void)context;
	(void)play_sound;
	return TRUE;
}

BOOL naru_set_keyboard_indicators(rdpContext* context, UINT16 led_flags)
{
	naru_session* s = naru_from_context(context);
	if (s->cb.keyboard_indicators)
		s->cb.keyboard_indicators(s->cb.user, led_flags);
	return TRUE;
}

BOOL naru_set_keyboard_ime_status(rdpContext* context, UINT16 imeId, UINT32 imeState,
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

void naru_register_pointer(rdpGraphics* graphics)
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
