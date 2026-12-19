/*
 * Channel connect / disconnect events: Display Control, clipboard, audio formats, and the
 * hooks of stats, monitors, frame acks and drives.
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
#include "naru_drives.h" /* host setup: folder hot-add */

/* ------------------------------------------------------------------------------------ */
/* channels                                                                             */
/* ------------------------------------------------------------------------------------ */

static UINT naru_disp_caps(DispClientContext* disp, UINT32 maxNumMonitors,
                           UINT32 maxMonitorAreaFactorA, UINT32 maxMonitorAreaFactorB)
{
	naru_session* s = (naru_session*)disp->custom;
	(void)maxMonitorAreaFactorA;
	(void)maxMonitorAreaFactorB;
	if (!s)
		return CHANNEL_RC_OK;
	pthread_mutex_lock(&s->disp_lock);
	s->disp_caps_received = true;
	s->disp_max_monitors = maxNumMonitors;
	pthread_mutex_unlock(&s->disp_lock);
	naru_monitors_note_caps(s, maxNumMonitors, maxMonitorAreaFactorA, maxMonitorAreaFactorB); /* monitors */
	return CHANNEL_RC_OK;
}

#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
void naru_on_audio_format(void* ctx, const AudioFormatChangedEventArgs* e)
{
	naru_stats_audio_format(naru_from_context((rdpContext*)ctx), e);
}
#endif

void naru_on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	naru_session* s = naru_from_context(context);

	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		DispClientContext* disp = (DispClientContext*)e->pInterface;
		pthread_mutex_lock(&s->disp_lock);
		s->disp = disp;
		s->disp_caps_received = false;
		disp->custom = s;
		disp->DisplayControlCaps = naru_disp_caps;
		pthread_mutex_unlock(&s->disp_lock);
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		naru_clipboard* clip = naru_clipboard_attach(s, (CliprdrClientContext*)e->pInterface);
		pthread_mutex_lock(&s->clip_lock);
		s->clipboard = clip;
		pthread_mutex_unlock(&s->clip_lock);
	}
	else
	{
		freerdp_client_OnChannelConnectedEventHandler(ctx, e);
		naru_stats_channel_connected(s, e); /* stats: wraps RDPGFX callbacks */
		naru_monitors_channel_connected(s, e); /* monitors: wraps ResetGraphics */
		naru_frameack_channel_connected(s, e); /* frame acks (naru_frameack.c) */
		naru_drives_channel_connected(s, e); /* host setup: rdpdr context */
	}
}

void naru_on_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	naru_session* s = naru_from_context(context);

	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		pthread_mutex_lock(&s->disp_lock);
		s->disp = NULL;
		s->disp_caps_received = false;
		pthread_mutex_unlock(&s->disp_lock);
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		pthread_mutex_lock(&s->clip_lock);
		naru_clipboard* clip = s->clipboard;
		s->clipboard = NULL;
		pthread_mutex_unlock(&s->clip_lock);
		if (clip)
			naru_clipboard_detach(clip, (CliprdrClientContext*)e->pInterface);
	}
	else
	{
		naru_stats_channel_disconnected(s, e); /* stats */
		naru_drives_channel_disconnected(s, e); /* host setup */
		freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
	}
}
