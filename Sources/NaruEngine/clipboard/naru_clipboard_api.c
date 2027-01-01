/*
 * Public clipboard API: the local pasteboard changed.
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

/* ------------------------------------------------------------------------------------ */
/* public API: clipboard                                                                */
/* ------------------------------------------------------------------------------------ */

void naru_clipboard_local_changed(naru_session* s)
{
	if (!s)
		return;
	pthread_mutex_lock(&s->clip_lock);
	if (s->clipboard)
		naru_clipboard_notify_local_change(s->clipboard);
	pthread_mutex_unlock(&s->clip_lock);
}
