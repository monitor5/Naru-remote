/*
 * Connection options (command line, .rdp file, settings by name, credentials, display) and the
 * display requests (resize, output suppression) that go through the command queue.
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

bool naru_session_apply_args(naru_session* s, int argc, const char* const* argv, char* error,
                             size_t error_size)
{
	if (error && error_size)
		error[0] = '\0';
	if (!s || argc < 0)
		return false;

	char** full = (char**)calloc((size_t)argc + 2, sizeof(char*));
	if (!full)
		return false;
	full[0] = _strdup("naru");
	int n = 1;
	for (int i = 0; i < argc; i++)
	{
		/* Naru's own options (naru_codec.c) are not FreeRDP's: taken out here */
		if (naru_codec_take_arg(s, argv[i]))
			continue;
		if (naru_frameack_take_arg(s, argv[i])) /* frame acks (naru_frameack.c) */
			continue;
		full[n++] = _strdup(argv[i] ? argv[i] : "");
	}

	const int status =
	    freerdp_client_settings_parse_command_line(s->context->settings, n, full, FALSE);

	for (int i = 0; i < n; i++)
		free(full[i]);
	free(full);

	if (status != 0)
	{
		if (error && error_size)
			snprintf(error, error_size, "invalid connection option (status %d)", status);
		return false;
	}
	naru_codec_apply_policy(s); /* codec: true AVC420 (naru_codec.c) */
	return true;
}

bool naru_session_load_rdp_file(naru_session* s, const char* path)
{
	if (!s || !path)
		return false;
	return freerdp_client_settings_parse_connection_file(s->context->settings, path) == 0;
}

bool naru_session_set(naru_session* s, const char* key, const char* value)
{
	if (!s || !key || !value)
		return false;
	if (freerdp_settings_get_key_for_name(key) < 0)
		return false;
	return freerdp_settings_set_value_for_name(s->context->settings, key, value) ? true : false;
}

char* naru_session_copy_string(naru_session* s, const char* key)
{
	if (!s || !key)
		return NULL;
	const SSIZE_T id = freerdp_settings_get_key_for_name(key);
	if (id < 0)
		return NULL;
	if (freerdp_settings_get_type_for_key(id) != RDP_SETTINGS_TYPE_STRING)
		return NULL;
	const char* v =
	    freerdp_settings_get_string(s->context->settings, (FreeRDP_Settings_Keys_String)id);
	return v ? strdup(v) : NULL;
}

void naru_session_set_credentials(naru_session* s, const char* username, const char* domain,
                                  const char* password)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	if (username)
		(void)freerdp_settings_set_string(settings, FreeRDP_Username, username);
	if (domain)
		(void)freerdp_settings_set_string(settings, FreeRDP_Domain, domain);
	if (password)
		(void)freerdp_settings_set_string(settings, FreeRDP_Password, password);
}

void naru_session_set_gateway_credentials(naru_session* s, const char* username,
                                          const char* domain, const char* password)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	(void)freerdp_settings_set_bool(settings, FreeRDP_GatewayUseSameCredentials, FALSE);
	if (username)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayUsername, username);
	if (domain)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayDomain, domain);
	if (password)
		(void)freerdp_settings_set_string(settings, FreeRDP_GatewayPassword, password);
}

static uint32_t clamp_u32(uint32_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static uint32_t normalize_device_scale(uint32_t v)
{
	if (v >= 180)
		return 180;
	if (v >= 140)
		return 140;
	return 100;
}

void naru_session_set_display(naru_session* s, uint32_t width, uint32_t height,
                              uint32_t desktop_scale, uint32_t device_scale)
{
	if (!s)
		return;
	rdpSettings* settings = s->context->settings;
	width = clamp_u32(width & ~1u, 200, 8192);
	height = clamp_u32(height, 200, 8192);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, width);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, height);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor,
	                                  clamp_u32(desktop_scale, 100, 500));
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor,
	                                  normalize_device_scale(device_scale));
}

/* ------------------------------------------------------------------------------------ */
/* public API: display                                                                  */
/* ------------------------------------------------------------------------------------ */

bool naru_session_can_resize(const naru_session* cs)
{
	naru_session* s = (naru_session*)cs;
	if (!s)
		return false;
	pthread_mutex_lock(&s->disp_lock);
	const bool ok = s->disp != NULL && s->disp_caps_received;
	pthread_mutex_unlock(&s->disp_lock);
	return ok;
}

bool naru_session_resize(naru_session* s, uint32_t width, uint32_t height, uint32_t desktop_scale,
                         uint32_t device_scale)
{
	if (!s || !atomic_load(&s->connected))
		return false;

	width = clamp_u32(width & ~1u, 200, 8192);
	height = clamp_u32(height, 200, 8192);

	DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
	layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
	layout.Left = 0;
	layout.Top = 0;
	layout.Width = width;
	layout.Height = height;
	layout.Orientation = ORIENTATION_LANDSCAPE;
	layout.DesktopScaleFactor = clamp_u32(desktop_scale, 100, 500);
	layout.DeviceScaleFactor = normalize_device_scale(device_scale);
	/* Physical size in mm, assuming 96 dpi at 100 %. */
	layout.PhysicalWidth = (UINT32)((double)width * 100.0 / layout.DesktopScaleFactor / 96.0 * 25.4);
	layout.PhysicalHeight =
	    (UINT32)((double)height * 100.0 / layout.DesktopScaleFactor / 96.0 * 25.4);

	pthread_mutex_lock(&s->disp_lock);
	const bool can = s->disp && s->disp_caps_received;
	pthread_mutex_unlock(&s->disp_lock);
	if (!can)
		return false;

	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	naru_monitors_note_resize_locked(s, &layout); /* monitors: newer than a queued layout */
	q->layout = layout; /* only the latest layout matters */
	q->layout_pending = true;
	naru_cmd_wake(q);
	pthread_mutex_unlock(&q->lock);
	return true;
}

void naru_session_set_output_suppressed(naru_session* s, bool suppressed)
{
	if (!s)
		return;
	/* Recorded in any state; the protocol thread applies it while connected (also after an
	 * auto-reconnect). Never touches FreeRDP here. */
	if (atomic_exchange(&s->cmd.want_suppress, suppressed ? 1 : 0) != (suppressed ? 1 : 0))
		atomic_store(&s->cmd.want_suppress_changed_ms, GetTickCount64());
	naru_cmd_wake(&s->cmd);
}
