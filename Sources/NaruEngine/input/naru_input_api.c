/*
 * Public input API: scancodes, unicode, mouse, wheel, focus; queued for the protocol thread.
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
#include "naru_input.h"    /* input safety: ring policy, sent state */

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

/* ---- held input across engine sessions (NaruRDP.h) ----------------------------------- */

struct naru_held_input
{
	naru_input_sent* sent;
};

void naru_held_input_free(naru_held_input* held)
{
	if (!held)
		return;
	naru_input_sent_free(held->sent);
	free(held);
}

naru_held_input* naru_session_copy_held_input(naru_session* s)
{
	if (!s || !s->input_sent)
		return NULL;
	naru_held_input* held = calloc(1, sizeof(*held));
	if (held)
		held->sent = naru_input_sent_new();
	if (!held || !held->sent)
	{
		naru_held_input_free(held);
		return NULL;
	}
	/* the protocol thread notes what it sends under this lock (naru_cmd_drain) */
	pthread_mutex_lock(&s->cmd.lock);
	naru_input_sent_inherit(held->sent, s->input_sent);
	pthread_mutex_unlock(&s->cmd.lock);
	if (!naru_input_sent_any_down(held->sent))
	{
		naru_held_input_free(held);
		return NULL;
	}
	return held;
}

void naru_session_inherit_held_input(naru_session* s, const naru_held_input* held)
{
	if (!s || !s->input_sent || !held || !naru_input_sent_any_down(held->sent))
		return;
	pthread_mutex_lock(&s->cmd.lock);
	naru_input_sent_inherit(s->input_sent, held->sent);
	s->cmd.resync_wanted = true; /* the first drain after the connect releases it */
	pthread_mutex_unlock(&s->cmd.lock);
}
