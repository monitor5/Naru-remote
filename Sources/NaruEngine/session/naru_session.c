/*
 * Session lifecycle on top of FreeRDP 3: new / connect / disconnect / free / state, process-wide
 * init, config path, version and log level. The rest of the former naru_session.c lives in
 * naru_gdi.c, naru_cmdq.c, naru_connect.c, naru_thread.c, naru_options.c (session/),
 * naru_channels.c (channels/), naru_input_api.c (input/) and naru_clipboard_api.c (clipboard/).
 * Structure follows FreeRDP's client/Sample and client/SDL (Apache-2.0).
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
#include "naru_colour.h" /* colour (hdr.md) */
#include "naru_drives.h" /* host setup: folder hot-add */
#include "naru_liveness.h" /* liveness (docs/handoff/liveness.md) */
#include "naru_input.h"    /* input safety: ring policy, sent state */

/* ------------------------------------------------------------------------------------ */
/* helpers                                                                              */
/* ------------------------------------------------------------------------------------ */

void naru_set_state(naru_session* s, naru_state state, const naru_disconnect_info* info)
{
	atomic_store(&s->state, (int)state);
	/* never re-enable input after the user asked to disconnect */
	atomic_store(&s->connected, state == NARU_STATE_CONNECTED && !atomic_load(&s->user_abort));
	if (s->cb.state_changed)
		s->cb.state_changed(s->cb.user, state, info);
}

void naru_status(naru_session* s, const char* message)
{
	if (s->cb.status_message)
		s->cb.status_message(s->cb.user, message);
}

static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_config_lock = PTHREAD_MUTEX_INITIALIZER;
static char* g_config_path = NULL;

static void naru_global_init(void)
{
	/* Config (known hosts, …) lives in ~/Library/… or ~/.config under "naru". */
	(void)freerdp_setApplicationDetails("Naru", "Naru", 1);
	WLog_SetLogLevel(WLog_GetRoot(), WLOG_WARN);
	naru_register_image_scaler();
}

/* ------------------------------------------------------------------------------------ */
/* public API: lifecycle                                                                */
/* ------------------------------------------------------------------------------------ */

naru_session* naru_session_new(const naru_callbacks* callbacks)
{
	pthread_once(&g_once, naru_global_init);

	naru_session* s = (naru_session*)calloc(1, sizeof(naru_session));
	if (!s)
		return NULL;
	if (callbacks)
		s->cb = *callbacks;
	pthread_mutex_init(&s->disp_lock, NULL);
	pthread_mutex_init(&s->clip_lock, NULL);
	naru_stats_init(s); /* stats */
	const bool live_ok = naru_liveness_init(s); /* liveness */
	s->input_sent = naru_input_sent_new(); /* input safety */
	naru_monitors_init(s); /* monitors */
	atomic_store(&s->state, (int)NARU_STATE_IDLE);
	const bool cmd_ok = naru_cmd_init(&s->cmd) && live_ok && s->input_sent;

	RDP_CLIENT_ENTRY_POINTS ep = { 0 };
	ep.Version = RDP_CLIENT_INTERFACE_VERSION;
	ep.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	ep.GlobalInit = naru_client_global_init;
	ep.GlobalUninit = naru_client_global_uninit;
	ep.ContextSize = sizeof(naru_context);
	ep.ClientNew = naru_client_new;
	ep.ClientFree = naru_client_free;
	ep.ClientStart = naru_client_start;
	ep.ClientStop = naru_client_stop;

	s->context = cmd_ok ? freerdp_client_context_new(&ep) : NULL;
	if (!s->context)
	{
		naru_cmd_destroy(&s->cmd);
		pthread_mutex_destroy(&s->disp_lock);
		pthread_mutex_destroy(&s->clip_lock);
		naru_stats_destroy(s); /* stats */
		naru_monitors_destroy(s); /* monitors */
		naru_liveness_destroy(s); /* liveness */
		naru_input_sent_free(s->input_sent); /* input safety */
		free(s);
		return NULL;
	}
	((naru_context*)s->context)->session = s;

	/* Sensible defaults; args / naru_session_set can override all of them. */
	rdpSettings* settings = s->context->settings;
	(void)freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_AutoReconnectMaxRetries, 20);

	pthread_mutex_lock(&g_config_lock);
	if (g_config_path)
		(void)freerdp_settings_set_string(settings, FreeRDP_ConfigPath, g_config_path);
	pthread_mutex_unlock(&g_config_lock);
	return s;
}

bool naru_session_connect(naru_session* s)
{
	if (!s || s->thread_started)
		return false;
	if (freerdp_client_start(s->context) != 0)
		return false;
	atomic_store(&s->user_abort, false);
	naru_liveness_start(s); /* liveness: watchdog thread */
	if (pthread_create(&s->thread, NULL, naru_thread_main, s) != 0)
	{
		(void)freerdp_client_stop(s->context);
		return false;
	}
	s->thread_started = true;
	return true;
}

void naru_session_disconnect(naru_session* s)
{
	if (!s)
		return;
	atomic_store(&s->user_abort, true);
	/* input safety: queued input never goes out now (a push checks `connected` under the lock,
	 * the drain pops under it). What the server was told is held stays in the sent state, for
	 * naru_session_copy_held_input: a release still queued here (the view's focus-lost releases
	 * right before a quiet reconnect) is sent by the next session instead. */
	pthread_mutex_lock(&s->cmd.lock);
	atomic_store(&s->connected, false);
	s->cmd.head = s->cmd.count = 0;
	s->cmd.resync_wanted = false;
	pthread_mutex_unlock(&s->cmd.lock);
	if (s->thread_started)
		freerdp_abort_connect_context(s->context);
	naru_cmd_wake(&s->cmd);
}

void naru_session_free(naru_session* s)
{
	if (!s)
		return;
	naru_session_disconnect(s);
	if (s->thread_started)
	{
		pthread_join(s->thread, NULL);
		s->thread_started = false;
		(void)freerdp_client_stop(s->context);
	}
	naru_liveness_destroy(s); /* liveness: joins the watchdog (it uses the context) */
	freerdp_client_context_free(s->context);
	s->context = NULL;
	free(s->pointer_buf);
	naru_input_sent_free(s->input_sent); /* input safety */
	naru_cmd_destroy(&s->cmd);
	pthread_mutex_destroy(&s->disp_lock);
	pthread_mutex_destroy(&s->clip_lock);
	naru_stats_destroy(s); /* stats */
	naru_monitors_destroy(s); /* monitors */
	naru_colour_session_free(s); /* colour (naru_colour.c) */
	naru_drives_session_free(s); /* host setup */
	free(s);
}

naru_state naru_session_state(const naru_session* s)
{
	return s ? (naru_state)atomic_load(&s->state) : NARU_STATE_IDLE;
}

/* ------------------------------------------------------------------------------------ */
/* public API: misc                                                                     */
/* ------------------------------------------------------------------------------------ */

void naru_set_config_path(const char* path)
{
	pthread_mutex_lock(&g_config_lock);
	free(g_config_path);
	g_config_path = (path && path[0]) ? strdup(path) : NULL;
	pthread_mutex_unlock(&g_config_lock);
}

const char* naru_freerdp_version(void)
{
	return FREERDP_VERSION_FULL;
}

void naru_set_log_level(int level)
{
	pthread_once(&g_once, naru_global_init);
	DWORD wl = WLOG_OFF;
	switch (level)
	{
		case 1:
			wl = WLOG_ERROR;
			break;
		case 2:
			wl = WLOG_WARN;
			break;
		case 3:
			wl = WLOG_INFO;
			break;
		case 4:
			wl = WLOG_DEBUG;
			break;
		case 5:
			wl = WLOG_TRACE;
			break;
		default:
			wl = level <= 0 ? WLOG_OFF : WLOG_TRACE;
			break;
	}
	WLog_SetLogLevel(WLog_GetRoot(), wl);
}
