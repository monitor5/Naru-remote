/* mmclient: minimal FreeRDP 3 client for Naru's multi-monitor verification.
 *
 * Connects with an N-monitor layout in the GCC conference data (TS_UD_CS_MONITOR +
 * TS_UD_CS_MONITOR_EX), then sends further layouts over Display Control
 * (DISPLAYCONTROL_MONITOR_LAYOUT_PDU), and logs what the server makes of it: the Monitor Layout
 * PDU echo, GFX ResetGraphics (size + monitorDefArray), MapSurfaceToOutput origins, the gdi
 * framebuffer size after DesktopResize, and the union of dirty rects per phase.
 *
 * usage: mmclient <port> <seconds> <layout0> [<t>:<layout> ...]
 *   layout := mon[;mon...]   mon := WxH@X,Y[*][/scale]   ('*' = primary; X,Y relative to primary)
 *   e.g. mmclient 34500 12 '1920x1080@0,0*;1920x1080@1920,0' '4:1280x720@0,0*;1280x720@-1280,0;1280x720@1280,0'
 */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/event.h>
#include <winpr/synch.h>

#define MAXMON 16

typedef struct
{
	rdpClientContext common;
	DispClientContext* disp;
	BOOL caps;
	UINT32 capMax, capA, capB;
	RdpgfxClientContext* gfx;
	pDesktopResize origResize;
	UINT (*origReset)(RdpgfxClientContext*, const RDPGFX_RESET_GRAPHICS_PDU*);
	UINT (*origMap)(RdpgfxClientContext*, const RDPGFX_MAP_SURFACE_TO_OUTPUT_PDU*);
	UINT (*origCreate)(RdpgfxClientContext*, const RDPGFX_CREATE_SURFACE_PDU*);
	/* dirty-rect union for the current phase */
	int phase;
	uint64_t frames;
	int64_t ux0, uy0, ux1, uy1;
} mmContext;

static double t0;
static double now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9 - t0;
}
#define LOG(...)                                 \
	do                                           \
	{                                            \
		printf("[%6.3f] ", now());               \
		printf(__VA_ARGS__);                     \
		printf("\n");                            \
		fflush(stdout);                          \
	} while (0)

typedef struct
{
	int n;
	rdpMonitor m[MAXMON];
} layout_t;

static BOOL parse_layout(const char* spec, layout_t* out)
{
	memset(out, 0, sizeof(*out));
	char* dup = strdup(spec);
	char* save = NULL;
	for (char* tok = strtok_r(dup, ";", &save); tok && out->n < MAXMON; tok = strtok_r(NULL, ";", &save))
	{
		rdpMonitor* m = &out->m[out->n];
		int w = 0, h = 0, x = 0, y = 0;
		if (sscanf(tok, "%dx%d@%d,%d", &w, &h, &x, &y) != 4)
		{
			free(dup);
			return FALSE;
		}
		m->width = w;
		m->height = h;
		m->x = x;
		m->y = y;
		m->is_primary = strchr(tok, '*') != NULL;
		m->orig_screen = (UINT32)out->n;
		const char* sl = strchr(tok, '/');
		UINT32 scale = sl ? (UINT32)atoi(sl + 1) : 100;
		m->attributes.desktopScaleFactor = scale;
		m->attributes.deviceScaleFactor = scale >= 200 ? 180 : 100;
		m->attributes.orientation = 0;
		m->attributes.physicalWidth = (UINT32)(w * 100.0 / scale / 96.0 * 25.4);
		m->attributes.physicalHeight = (UINT32)(h * 100.0 / scale / 96.0 * 25.4);
		out->n++;
	}
	free(dup);
	return out->n > 0;
}

static void bbox(const layout_t* l, int* x, int* y, int* w, int* h)
{
	int x0 = INT32_MAX, y0 = INT32_MAX, x1 = INT32_MIN, y1 = INT32_MIN;
	for (int i = 0; i < l->n; i++)
	{
		const rdpMonitor* m = &l->m[i];
		if (m->x < x0) x0 = m->x;
		if (m->y < y0) y0 = m->y;
		if (m->x + m->width > x1) x1 = m->x + m->width;
		if (m->y + m->height > y1) y1 = m->y + m->height;
	}
	*x = x0; *y = y0; *w = x1 - x0; *h = y1 - y0;
}

static void phase_report(mmContext* mc, const char* why)
{
	rdpGdi* gdi = mc->common.context.gdi;
	if (mc->frames)
		LOG("phase %d (%s): %" PRIu64 " paints, dirty union x=%" PRId64 "..%" PRId64 " y=%" PRId64 "..%" PRId64
		    " (framebuffer %dx%d)",
		    mc->phase, why, mc->frames, mc->ux0, mc->ux1, mc->uy0, mc->uy1, gdi ? gdi->width : -1,
		    gdi ? gdi->height : -1);
	else
		LOG("phase %d (%s): no paints", mc->phase, why);
	mc->phase++;
	mc->frames = 0;
	mc->ux0 = mc->uy0 = INT64_MAX;
	mc->ux1 = mc->uy1 = INT64_MIN;
}

/* ---- callbacks ------------------------------------------------------------------- */

static BOOL mm_begin_paint(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	if (gdi && gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd)
	{
		gdi->primary->hdc->hwnd->invalid->null = TRUE;
		gdi->primary->hdc->hwnd->ninvalid = 0;
	}
	return TRUE;
}

static BOOL mm_end_paint(rdpContext* context)
{
	mmContext* mc = (mmContext*)context;
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (hwnd->invalid->null)
		return TRUE;
	mc->frames++;
	for (INT32 i = 0; i < hwnd->ninvalid; i++)
	{
		const GDI_RGN* r = &hwnd->cinvalid[i];
		if (r->x < mc->ux0) mc->ux0 = r->x;
		if (r->y < mc->uy0) mc->uy0 = r->y;
		if (r->x + r->w > mc->ux1) mc->ux1 = r->x + r->w;
		if (r->y + r->h > mc->uy1) mc->uy1 = r->y + r->h;
	}
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

static BOOL mm_desktop_resize(rdpContext* context)
{
	rdpSettings* s = context->settings;
	const UINT32 w = freerdp_settings_get_uint32(s, FreeRDP_DesktopWidth);
	const UINT32 h = freerdp_settings_get_uint32(s, FreeRDP_DesktopHeight);
	const BOOL ok = gdi_resize(context->gdi, w, h);
	LOG("DesktopResize -> %" PRIu32 "x%" PRIu32 " gdi=%dx%d stride=%" PRIu32 " (%s)", w, h, context->gdi->width,
	    context->gdi->height, context->gdi->stride, ok ? "ok" : "FAILED");
	return ok;
}

static BOOL mm_remote_monitors(rdpContext* context, UINT32 count, const MONITOR_DEF* m)
{
	(void)context;
	LOG("server Monitor Layout PDU: %" PRIu32 " monitor(s)", count);
	for (UINT32 i = 0; i < count; i++)
		LOG("   [%u] left=%d top=%d right=%d bottom=%d flags=0x%x  (%dx%d)", i, m[i].left, m[i].top, m[i].right,
		    m[i].bottom, m[i].flags, m[i].right - m[i].left + 1, m[i].bottom - m[i].top + 1);
	return TRUE;
}

static UINT mm_gfx_reset(RdpgfxClientContext* gfx, const RDPGFX_RESET_GRAPHICS_PDU* pdu)
{
	mmContext* mc = (mmContext*)((rdpGdi*)gfx->custom)->context;
	LOG("GFX ResetGraphics %" PRIu32 "x%" PRIu32 ", %" PRIu32 " monitor(s)", pdu->width, pdu->height, pdu->monitorCount);
	for (UINT32 i = 0; i < pdu->monitorCount; i++)
	{
		const MONITOR_DEF* m = &pdu->monitorDefArray[i];
		LOG("   [%u] left=%d top=%d right=%d bottom=%d flags=0x%x", i, m->left, m->top, m->right, m->bottom, m->flags);
	}
	return mc->origReset(gfx, pdu);
}

static UINT mm_gfx_create(RdpgfxClientContext* gfx, const RDPGFX_CREATE_SURFACE_PDU* pdu)
{
	mmContext* mc = (mmContext*)((rdpGdi*)gfx->custom)->context;
	LOG("GFX CreateSurface id=%u %ux%u", pdu->surfaceId, pdu->width, pdu->height);
	return mc->origCreate(gfx, pdu);
}

static UINT mm_gfx_map(RdpgfxClientContext* gfx, const RDPGFX_MAP_SURFACE_TO_OUTPUT_PDU* pdu)
{
	mmContext* mc = (mmContext*)((rdpGdi*)gfx->custom)->context;
	LOG("GFX MapSurfaceToOutput id=%u origin=(%" PRIu32 ",%" PRIu32 ")", pdu->surfaceId, pdu->outputOriginX,
	    pdu->outputOriginY);
	return mc->origMap(gfx, pdu);
}

static UINT mm_disp_caps(DispClientContext* disp, UINT32 maxNumMonitors, UINT32 a, UINT32 b)
{
	mmContext* mc = (mmContext*)disp->custom;
	mc->caps = TRUE;
	mc->capMax = maxNumMonitors;
	mc->capA = a;
	mc->capB = b;
	LOG("Display Control caps: MaxNumMonitors=%" PRIu32 " AreaFactorA=%" PRIu32 " B=%" PRIu32 " -> max area %" PRIu64,
	    maxNumMonitors, a, b, (uint64_t)maxNumMonitors * a * b);
	return CHANNEL_RC_OK;
}

static void mm_channel_connected(void* ctx, const ChannelConnectedEventArgs* e)
{
	mmContext* mc = (mmContext*)ctx;
	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		mc->disp = (DispClientContext*)e->pInterface;
		mc->disp->custom = mc;
		mc->disp->DisplayControlCaps = mm_disp_caps;
		LOG("disp channel connected");
		return;
	}
	freerdp_client_OnChannelConnectedEventHandler(ctx, e);
	if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
	{
		RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
		mc->gfx = gfx;
		mc->origReset = gfx->ResetGraphics;
		gfx->ResetGraphics = mm_gfx_reset;
		mc->origMap = gfx->MapSurfaceToOutput;
		gfx->MapSurfaceToOutput = mm_gfx_map;
		mc->origCreate = gfx->CreateSurface;
		gfx->CreateSurface = mm_gfx_create;
		LOG("rdpgfx channel connected");
	}
}

static void mm_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e)
{
	mmContext* mc = (mmContext*)ctx;
	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		mc->disp = NULL;
		return;
	}
	freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
}

static BOOL mm_pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	PubSub_SubscribeChannelConnected(context->pubSub, mm_channel_connected);
	PubSub_SubscribeChannelDisconnected(context->pubSub, mm_channel_disconnected);
	context->update->RemoteMonitors = mm_remote_monitors;
	return TRUE;
}

static BOOL mm_post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;
	context->update->BeginPaint = mm_begin_paint;
	context->update->EndPaint = mm_end_paint;
	context->update->DesktopResize = mm_desktop_resize;
	LOG("connected: gdi framebuffer %dx%d, GFX=%d, SupportMonitorLayoutPdu=%d, MonitorCount=%" PRIu32,
	    context->gdi->width, context->gdi->height,
	    freerdp_settings_get_bool(context->settings, FreeRDP_SupportGraphicsPipeline),
	    freerdp_settings_get_bool(context->settings, FreeRDP_SupportMonitorLayoutPdu),
	    freerdp_settings_get_uint32(context->settings, FreeRDP_MonitorCount));
	return TRUE;
}

static void mm_post_disconnect(freerdp* instance)
{
	gdi_free(instance);
}

static DWORD mm_verify_cert(freerdp* instance, const char* host, UINT16 port, const char* cn, const char* subject,
                            const char* issuer, const char* fp, DWORD flags)
{
	(void)instance; (void)host; (void)port; (void)cn; (void)subject; (void)issuer; (void)fp; (void)flags;
	return 2; /* accept for this session */
}

static BOOL mm_client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = mm_pre_connect;
	instance->PostConnect = mm_post_connect;
	instance->PostDisconnect = mm_post_disconnect;
	instance->VerifyCertificateEx = mm_verify_cert;
	return TRUE;
}

static BOOL send_layout(mmContext* mc, const layout_t* l)
{
	DISPLAY_CONTROL_MONITOR_LAYOUT d[MAXMON];
	memset(d, 0, sizeof(d));
	int n = l->n;
	if (mc->capMax && (UINT32)n > mc->capMax)
		n = (int)mc->capMax; /* FreeRDP's disp client would otherwise write a wrong PDU length */
	for (int i = 0; i < n; i++)
	{
		const rdpMonitor* m = &l->m[i];
		d[i].Flags = m->is_primary ? DISPLAY_CONTROL_MONITOR_PRIMARY : 0;
		d[i].Left = m->x;
		d[i].Top = m->y;
		d[i].Width = (UINT32)m->width;
		d[i].Height = (UINT32)m->height;
		d[i].PhysicalWidth = m->attributes.physicalWidth;
		d[i].PhysicalHeight = m->attributes.physicalHeight;
		d[i].Orientation = 0;
		d[i].DesktopScaleFactor = m->attributes.desktopScaleFactor;
		d[i].DeviceScaleFactor = m->attributes.deviceScaleFactor;
	}
	const UINT rc = mc->disp->SendMonitorLayout(mc->disp, (UINT32)n, d);
	int bx, by, bw, bh;
	bbox(l, &bx, &by, &bw, &bh);
	LOG("sent Display Control layout: %d monitor(s), union (%d,%d) %dx%d -> rc=%u", n, bx, by, bw, bh, rc);
	return rc == CHANNEL_RC_OK;
}

int main(int argc, char** argv)
{
	t0 = 0;
	t0 = now();
	if (argc < 4)
	{
		fprintf(stderr, "usage: %s port seconds layout0 [t:layout ...]\n", argv[0]);
		return 2;
	}
	const int port = atoi(argv[1]);
	const double seconds = atof(argv[2]);
	layout_t l0;
	if (!parse_layout(argv[3], &l0))
		return 2;
	int nsteps = 0;
	double stepAt[8];
	layout_t steps[8];
	for (int i = 4; i < argc && nsteps < 8; i++)
	{
		char* colon = strchr(argv[i], ':');
		if (!colon || !parse_layout(colon + 1, &steps[nsteps]))
			return 2;
		stepAt[nsteps++] = atof(argv[i]);
	}

	RDP_CLIENT_ENTRY_POINTS ep = { 0 };
	ep.Version = 1;
	ep.Size = sizeof(ep);
	ep.ContextSize = sizeof(mmContext);
	ep.ClientNew = mm_client_new;
	rdpContext* context = freerdp_client_context_new(&ep);
	if (!context)
		return 1;
	mmContext* mc = (mmContext*)context;
	mc->ux0 = mc->uy0 = INT64_MAX;
	mc->ux1 = mc->uy1 = INT64_MIN;
	rdpSettings* s = context->settings;

	char v[64];
	snprintf(v, sizeof(v), "/v:127.0.0.1:%d", port);
	char* args[] = { "mmclient", v, "/cert:ignore", "/u:bench", "/p:bench", "/gfx", "+dynamic-resolution", "/multitransport:tcp-only",
		             "-clipboard", "/audio-mode:2", "/log-level:WARN" };
	const int nargs = (int)(sizeof(args) / sizeof(args[0]));
	for (int i = 0; i < nargs; i++)
		args[i] = strdup(args[i]); /* the parser writes into argv */
	if (freerdp_client_settings_parse_command_line(s, nargs, args, FALSE) < 0)
		return 1;

	/* The multi-monitor part: what naru_session_set_monitors() would do before connect. */
	int bx, by, bw, bh;
	bbox(&l0, &bx, &by, &bw, &bh);
	if (!freerdp_settings_set_monitor_def_array_sorted(s, l0.m, (size_t)l0.n))
	{
		LOG("set_monitor_def_array_sorted FAILED");
		return 1;
	}
	(void)freerdp_settings_set_bool(s, FreeRDP_UseMultimon, l0.n > 1);
	(void)freerdp_settings_set_bool(s, FreeRDP_ForceMultimon, FALSE);
	(void)freerdp_settings_set_bool(s, FreeRDP_SpanMonitors, FALSE);
	(void)freerdp_settings_set_bool(s, FreeRDP_HasMonitorAttributes, TRUE);
	(void)freerdp_settings_set_bool(s, FreeRDP_SupportMonitorLayoutPdu, l0.n > 1);
	(void)freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, (UINT32)bw);
	(void)freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, (UINT32)bh);
	(void)freerdp_settings_set_uint32(s, FreeRDP_DesktopScaleFactor, l0.m[0].attributes.desktopScaleFactor);
	(void)freerdp_settings_set_uint32(s, FreeRDP_DeviceScaleFactor, l0.m[0].attributes.deviceScaleFactor);
	LOG("connect layout: %d monitor(s), union (%d,%d) %dx%d; sorted MonitorDefArray:", l0.n, bx, by, bw, bh);
	for (UINT32 i = 0; i < freerdp_settings_get_uint32(s, FreeRDP_MonitorCount); i++)
	{
		const rdpMonitor* m = freerdp_settings_get_pointer_array(s, FreeRDP_MonitorDefArray, i);
		LOG("   [%u] x=%d y=%d %dx%d primary=%u scale=%u", i, m->x, m->y, m->width, m->height, m->is_primary,
		    m->attributes.desktopScaleFactor);
	}

	if (freerdp_client_start(context) != 0 || !freerdp_connect(context->instance))
	{
		LOG("connect failed: 0x%08" PRIx32, freerdp_get_last_error(context));
		return 1;
	}

	int next = 0;
	while (now() < seconds && !freerdp_shall_disconnect_context(context))
	{
		HANDLE handles[MAXIMUM_WAIT_OBJECTS];
		const DWORD n = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
		if (n == 0)
			break;
		(void)WaitForMultipleObjects(n, handles, FALSE, 50);
		if (!freerdp_check_event_handles(context))
		{
			LOG("check_event_handles failed");
			break;
		}
		if (next < nsteps && now() >= stepAt[next])
		{
			phase_report(mc, "before layout change");
			if (!mc->disp || !mc->caps)
				LOG("no Display Control (disp=%p caps=%d): cannot send layout %d", (void*)mc->disp, mc->caps, next);
			else
				send_layout(mc, &steps[next]);
			next++;
		}
	}
	phase_report(mc, "end");
	freerdp_disconnect(context->instance);
	freerdp_client_stop(context);
	freerdp_client_context_free(context);
	LOG("done");
	return 0;
}
