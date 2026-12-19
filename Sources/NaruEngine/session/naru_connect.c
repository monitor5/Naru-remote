/*
 * Connection callbacks (pre / post connect, authentication, certificates, retry dialog,
 * keepalive) and the FreeRDP client entry points.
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
#include "naru_liveness.h" /* liveness (docs/handoff/liveness.md) */

static void copy_str(char* dst, size_t cap, const char* src)
{
	if (!dst || cap == 0)
		return;
	if (!src)
		src = "";
	strncpy(dst, src, cap - 1);
	dst[cap - 1] = '\0';
}

/* ------------------------------------------------------------------------------------ */
/* connection callbacks                                                                 */
/* ------------------------------------------------------------------------------------ */

static BOOL naru_pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	rdpSettings* settings = context->settings;

	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
		return FALSE;
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH))
		return FALSE;

	if (PubSub_SubscribeChannelConnected(context->pubSub, naru_on_channel_connected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, naru_on_channel_disconnected) < 0)
		return FALSE;
#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
	if (PubSub_SubscribeAudioFormatChanged(context->pubSub, naru_on_audio_format) < 0)
		return FALSE;
#endif
	naru_monitors_pre_connect(naru_from_context(context)); /* monitors: RemoteMonitors */
	naru_codec_pre_connect(naru_from_context(context));    /* codec: AV1 policy (naru_codec.c) */
	naru_liveness_pre_connect(naru_from_context(context)); /* liveness: I/O wrappers, heartbeat */
	return TRUE;
}

static BOOL naru_post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	naru_session* s = naru_from_context(context);

	if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;

	naru_register_pointer(context->graphics);

	context->update->BeginPaint = naru_begin_paint;
	context->update->EndPaint = naru_end_paint;
	context->update->DesktopResize = naru_desktop_resize;
	context->update->PlaySound = naru_play_sound;
	context->update->SetKeyboardIndicators = naru_set_keyboard_indicators;
	context->update->SetKeyboardImeStatus = naru_set_keyboard_ime_status;

	naru_announce_desktop(s);
	naru_stats_post_connect(s); /* stats: wraps SurfaceBits/BitmapUpdate, starts timer */
	return TRUE;
}

static void naru_post_disconnect(freerdp* instance)
{
	if (!instance || !instance->context)
		return;
	rdpContext* context = instance->context;
	naru_session* s = naru_from_context(context);

	atomic_store(&s->connected, false);
	naru_stats_post_disconnect(s); /* stats */
	PubSub_UnsubscribeChannelConnected(context->pubSub, naru_on_channel_connected);
	PubSub_UnsubscribeChannelDisconnected(context->pubSub, naru_on_channel_disconnected);
	gdi_free(instance);
	s->announced_fb = NULL; /* the next buffer is new even if malloc reuses the address */
}

static BOOL naru_authenticate(freerdp* instance, char** username, char** password, char** domain,
                              rdp_auth_reason reason)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.authenticate)
		return FALSE;

	naru_credentials* creds = (naru_credentials*)calloc(1, sizeof(naru_credentials));
	if (!creds)
		return FALSE;

	switch (reason)
	{
		case GW_AUTH_HTTP:
		case GW_AUTH_RDG:
		case GW_AUTH_RPC:
			creds->kind = NARU_AUTH_GATEWAY;
			break;
		case AUTH_SMARTCARD_PIN:
			creds->kind = NARU_AUTH_SMARTCARD_PIN;
			break;
		case AUTH_NLA:
		case AUTH_TLS:
		case AUTH_RDP:
		case AUTH_RDSTLS:
			creds->kind = NARU_AUTH_SERVER;
			break;
		default:
			creds->kind = NARU_AUTH_OTHER;
			break;
	}
	copy_str(creds->username, sizeof(creds->username), username ? *username : NULL);
	copy_str(creds->domain, sizeof(creds->domain), domain ? *domain : NULL);

	naru_liveness_prompt(s, true); /* liveness: no attempt deadline while the user decides */
	bool ok = s->cb.authenticate(s->cb.user, creds);
	naru_liveness_prompt(s, false);
	if (atomic_load(&s->user_abort))
		ok = false; /* the session was closed while the prompt was up */
	if (ok)
	{
		if (username)
		{
			free(*username);
			*username = _strdup(creds->username);
		}
		if (domain)
		{
			free(*domain);
			*domain = creds->domain[0] ? _strdup(creds->domain) : NULL;
		}
		if (password)
		{
			free(*password);
			*password = _strdup(creds->password);
		}
	}
	memset(creds, 0, sizeof(*creds));
	free(creds);
	return ok ? TRUE : FALSE;
}

static DWORD naru_verify_certificate(freerdp* instance, const char* host, UINT16 port,
                                     const char* common_name, const char* subject,
                                     const char* issuer, const char* fingerprint, DWORD flags)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.verify_certificate)
		return 0;
	naru_certificate cert = { 0 };
	cert.host = host;
	cert.port = port;
	cert.common_name = common_name;
	cert.subject = subject;
	cert.issuer = issuer;
	cert.fingerprint = fingerprint;
	cert.flags = flags;
	cert.changed = false;
	naru_liveness_prompt(s, true); /* liveness */
	const DWORD d = (DWORD)s->cb.verify_certificate(s->cb.user, &cert);
	naru_liveness_prompt(s, false);
	return atomic_load(&s->user_abort) ? 0 : d; /* closed while the prompt was up: reject */
}

static DWORD naru_verify_changed_certificate(freerdp* instance, const char* host, UINT16 port,
                                             const char* common_name, const char* subject,
                                             const char* issuer, const char* new_fingerprint,
                                             const char* old_subject, const char* old_issuer,
                                             const char* old_fingerprint, DWORD flags)
{
	naru_session* s = naru_from_context(instance->context);
	if (!s->cb.verify_certificate)
		return 0;
	naru_certificate cert = { 0 };
	cert.host = host;
	cert.port = port;
	cert.common_name = common_name;
	cert.subject = subject;
	cert.issuer = issuer;
	cert.fingerprint = new_fingerprint;
	cert.flags = flags;
	cert.changed = true;
	cert.old_subject = old_subject;
	cert.old_issuer = old_issuer;
	cert.old_fingerprint = old_fingerprint;
	naru_liveness_prompt(s, true); /* liveness */
	const DWORD d = (DWORD)s->cb.verify_certificate(s->cb.user, &cert);
	naru_liveness_prompt(s, false);
	return atomic_load(&s->user_abort) ? 0 : d;
}

static int naru_logon_error_info(freerdp* instance, UINT32 data, UINT32 type)
{
	naru_session* s = naru_from_context(instance->context);
	const char* str_data = freerdp_get_logon_error_info_data(data);
	const char* str_type = freerdp_get_logon_error_info_type(type);
	char msg[256];
	snprintf(msg, sizeof(msg), "%s (%s)", str_type ? str_type : "", str_data ? str_data : "");
	naru_status(s, msg);
	return 1;
}

/* Called by FreeRDP before every reconnect attempt; returns the delay before the next. */
static SSIZE_T naru_retry_dialog(freerdp* instance, const char* what, size_t current,
                                 void* userarg)
{
	naru_session* s = naru_from_context(instance->context);
	(void)userarg;
	if (atomic_load(&s->user_abort))
		return -1;

	const UINT32 max =
	    freerdp_settings_get_uint32(instance->context->settings, FreeRDP_AutoReconnectMaxRetries);
	char msg[160];
	snprintf(msg, sizeof(msg), "Reconnecting (%s) — attempt %zu of %u", what ? what : "connection",
	         current + 1, (unsigned)max);
	naru_status(s, msg);

	/* quick first retries, then back off to 5 s */
	if (current < 2)
		return 500;
	if (current < 5)
		return 2000;
	return 5000;
}

/* FreeRDP's auto-reconnect (used while the liveness switch is off). */
BOOL naru_reconnect_keepalive(freerdp* instance)
{
	naru_session* s = naru_from_context(instance->context);
	if (atomic_load(&s->user_abort))
	{
		freerdp_abort_connect_context(instance->context);
		return FALSE;
	}
	return TRUE;
}

/* ------------------------------------------------------------------------------------ */
/* client entry points                                                                  */
/* ------------------------------------------------------------------------------------ */

BOOL naru_client_global_init(void)
{
	return TRUE;
}

void naru_client_global_uninit(void)
{
}

BOOL naru_client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = naru_pre_connect;
	instance->PostConnect = naru_post_connect;
	instance->PostDisconnect = naru_post_disconnect;
	instance->AuthenticateEx = naru_authenticate;
	instance->VerifyCertificateEx = naru_verify_certificate;
	instance->VerifyChangedCertificateEx = naru_verify_changed_certificate;
	instance->LogonErrorInfo = naru_logon_error_info;
	instance->RetryDialog = naru_retry_dialog;
	instance->GetAccessToken = client_failsafe_get_access_token;
	naru_stats_client_new(instance); /* stats: counts drdynvc bytes on the main connection */
	return TRUE;
}

void naru_client_free(freerdp* instance, rdpContext* context)
{
	(void)instance;
	(void)context;
}

int naru_client_start(rdpContext* context)
{
	(void)context;
	return 0;
}

int naru_client_stop(rdpContext* context)
{
	(void)context;
	return 0;
}
