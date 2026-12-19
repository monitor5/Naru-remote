/*
 * The protocol thread: connect, event loop, reconnects and the disconnect reason.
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

/* ------------------------------------------------------------------------------------ */
/* protocol thread                                                                      */
/* ------------------------------------------------------------------------------------ */

/* A reconnected session that dies within this time counts towards a reconnect storm. */
#define NARU_RECONNECT_MIN_LIFE_MS 10000
/* This many short-lived reconnects in a row end the session (reported as `unstable`). */
#define NARU_RECONNECT_STORM_LIMIT 4

void* naru_thread_main(void* arg)
{
	naru_session* s = (naru_session*)arg;
	rdpContext* context = s->context;
	freerdp* instance = context->instance;

	bool unstable = false; /* gave up after a reconnect storm */

	pthread_setname_np("naru.rdp");
	naru_set_state(s, NARU_STATE_CONNECTING, NULL);

	bool lost = false;            /* the link is gone: reconnect (liveness) */
	bool network_failure = false; /* gave up because the server could not be reached */

	naru_liveness_attempt_begin(s, false); /* liveness: connect deadline */
	const BOOL first_ok = freerdp_connect(instance);
	const bool first_timed_out = naru_liveness_attempt_end(s);
	if (!first_ok || (first_timed_out && freerdp_shall_disconnect_context(context)))
	{
		/* liveness: a first connect that died of the network mid-handshake (deadline, or the
		 * server answered TCP and then went silent) ends as network_failure; the app retries
		 * with a fresh engine session (freerdp_reconnect after a failed freerdp_connect comes
		 * back without PostConnect / graphics — measured, liveness.md). */
		network_failure = !atomic_load(&s->user_abort) && naru_liveness_first_connect_lost(s, first_timed_out);
		goto out;
	}
	else
	{
		if (atomic_load(&s->user_abort))
			goto out; /* cancelled while the last connect step ran */
		naru_set_state(s, NARU_STATE_CONNECTED, NULL);
		naru_liveness_connected(s); /* liveness */
		naru_cmd_drain(s); /* a suppress-output wish from before the connection */
	}

	/* Reconnect-storm guard: a connection that dies again shortly after an auto-reconnect
	 * (typically another client logging in to the same Windows account and both sides
	 * reconnecting, each kicking the other) must not flap forever. Back off, then give up.
	 * A link that died of the network (liveness verdict, attempt deadline, network event) is
	 * not a storm: it never counts (liveness.md). */
	UINT64 connected_at = GetTickCount64();
	bool reconnected_once = false;
	unsigned short_lived = 0;

	for (;;)
	{
		if (!lost)
		{
			if (freerdp_shall_disconnect_context(context))
				break;
			HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
			DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles) - 1);
			if (count == 0)
				break;
			handles[count++] = s->cmd.event;

			/* finite: the liveness tick runs at least every naru_liveness_wait_ms */
			const DWORD status =
			    WaitForMultipleObjects(count, handles, FALSE, naru_liveness_wait_ms(s));
			if (status == WAIT_FAILED)
				break;

			if (!freerdp_check_event_handles(context))
				lost = true;
			else if (naru_liveness_tick(s)) /* liveness: sockets already shut down */
				lost = true;
			if (!lost)
			{
				if (atomic_load(&s->user_abort))
					break;
				naru_cmd_drain(s);
				continue;
			}
		}
		lost = false;
		if (atomic_load(&s->user_abort))
			break;

		const bool network_cause = naru_liveness_network_cause(s); /* liveness */
		if (!network_cause && reconnected_once &&
		    (GetTickCount64() - connected_at) < NARU_RECONNECT_MIN_LIFE_MS)
			short_lived++;
		else
			short_lived = 0;
		if (short_lived >= NARU_RECONNECT_STORM_LIMIT)
		{
			unstable = true;
			break;
		}

		naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
		pthread_mutex_lock(&s->clip_lock); /* clipboard: unblock pastes waiting on the server */
		if (s->clipboard)
			naru_clipboard_link_down(s->clipboard);
		pthread_mutex_unlock(&s->clip_lock);
		naru_cmd_clear_input(s);
		if (short_lived > 0)
		{
			/* 2 s, 4 s, 8 s … before trying again; stay cancellable. */
			UINT32 wait_ms = 2000u << (short_lived - 1);
			if (wait_ms > 15000u)
				wait_ms = 15000u;
			char msg[160];
			(void)snprintf(msg, sizeof(msg),
			               "The connection was closed again right after reconnecting — "
			               "retrying in %u s",
			               (unsigned)(wait_ms / 1000u));
			naru_status(s, msg);
			for (UINT32 waited = 0; waited < wait_ms && !atomic_load(&s->user_abort);
			     waited += 100)
				Sleep(100);
			if (atomic_load(&s->user_abort))
				break;
		}
		/* liveness: our loop (per-attempt deadlines, waits for the network, time-based
		 * give-up) instead of client_auto_reconnect_ex */
		const bool reconnected =
		    naru_liveness_is_enabled()
		        ? naru_liveness_reconnect(s, &network_failure)
		        : client_auto_reconnect_ex(instance, naru_reconnect_keepalive) != FALSE;
		if (reconnected && !atomic_load(&s->user_abort))
		{
			reconnected_once = true;
			connected_at = GetTickCount64();
			/* gdi survives the reconnect, but the new server connection starts with
			 * output on: make gdi agree, then re-apply the UI's wish. */
			if (context->gdi)
				context->gdi->suppressOutput = FALSE;
			naru_stats_note_reconnect(s); /* stats */
			naru_cmd_clear_input(s);
			naru_set_state(s, NARU_STATE_CONNECTED, NULL);
			naru_liveness_connected(s); /* liveness */
			naru_cmd_drain(s);
			continue;
		}
		break;
	}

out:
	/* Read the reason before freerdp_disconnect() resets anything. */
	{
		naru_disconnect_info info = { 0 };
		info.by_user = atomic_load(&s->user_abort);
		info.unstable = unstable;
		info.network_failure = network_failure && !info.by_user; /* liveness */
		info.error_code = freerdp_get_last_error(context);
		info.error_info = freerdp_error_info(instance);
		if (info.by_user && info.error_code == FREERDP_ERROR_CONNECT_CANCELLED)
			info.error_code = FREERDP_ERROR_SUCCESS;
		/* liveness: an attempt our deadline aborted is not a cancel */
		if (network_failure && info.error_code == FREERDP_ERROR_CONNECT_CANCELLED)
			info.error_code = FREERDP_ERROR_CONNECT_FAILED;
		if (info.error_code != FREERDP_ERROR_SUCCESS)
		{
			info.error_name = freerdp_get_last_error_name(info.error_code);
			info.error_text = freerdp_get_last_error_string(info.error_code);
		}
		if (info.error_info != 0)
			info.info_text = freerdp_get_error_info_string(info.error_info);

		atomic_store(&s->connected, false);
		freerdp_disconnect(instance);
		naru_set_state(s, NARU_STATE_DISCONNECTED, &info);
	}
	return NULL;
}
