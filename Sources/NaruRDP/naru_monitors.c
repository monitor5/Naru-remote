/*
 * Multi-monitor sessions: the layout in the connection data, live layouts over Display
 * Control, and what the server really applied. Design: build/handoff/multimon.md §4.
 *
 * The first part (validation, truncation, evaluation) is pure and is compiled on its own by
 * the unit tests in build/multimon-tests/engine (-DNARU_MONITORS_PURE_ONLY).
 *
 * Threading (same rules as naru_session.c, build/handoff/engine.md):
 *  - set_monitors writes settings before the protocol thread exists;
 *  - set_monitor_layout only copies into s->mon.pending under s->cmd.lock and wakes the
 *    protocol thread, which sends it in naru_monitors_drain() under disp_lock;
 *  - the reported state (s->mon, under s->mon.lock) is written from the protocol thread and
 *    the GFX channel thread; the report callback runs without any of our locks held.
 * Lock order: cmd.lock -> mon.lock; disp_lock and mon.lock are never held together.
 */
#include <stdlib.h>
#include <string.h>

#include "NaruRDP.h"

#define NARU_MIN_SIDE 200u
#define NARU_MAX_SIDE 8192u
#define NARU_MAX_DESKTOP 32766

/* ------------------------------------------------------------------------------------ */
/* pure helpers                                                                         */
/* ------------------------------------------------------------------------------------ */

typedef struct
{
	int64_t x0, y0, x1, y1;
} naru_box;

static naru_box mon_box(const naru_monitor* m)
{
	naru_box b = { m->left, m->top, (int64_t)m->left + m->width, (int64_t)m->top + m->height };
	return b;
}

static naru_box mons_union(const naru_monitor* m, uint32_t n)
{
	naru_box u = { 0, 0, 0, 0 };
	for (uint32_t i = 0; i < n; i++)
	{
		const naru_box b = mon_box(&m[i]);
		if (i == 0)
		{
			u = b;
			continue;
		}
		if (b.x0 < u.x0)
			u.x0 = b.x0;
		if (b.y0 < u.y0)
			u.y0 = b.y0;
		if (b.x1 > u.x1)
			u.x1 = b.x1;
		if (b.y1 > u.y1)
			u.y1 = b.y1;
	}
	return u;
}

static bool boxes_overlap(naru_box a, naru_box b)
{
	return a.x0 < b.x1 && b.x0 < a.x1 && a.y0 < b.y1 && b.y0 < a.y1;
}

/* share an edge segment of at least one pixel (corners do not count) */
static bool boxes_touch(naru_box a, naru_box b)
{
	const bool vertical_edge = (a.x1 == b.x0 || b.x1 == a.x0) && a.y0 < b.y1 && b.y0 < a.y1;
	const bool horizontal_edge = (a.y1 == b.y0 || b.y1 == a.y0) && a.x0 < b.x1 && b.x0 < a.x1;
	return vertical_edge || horizontal_edge;
}

static bool mons_connected(const naru_monitor* m, uint32_t n)
{
	if (n <= 1)
		return true;
	bool seen[NARU_MAX_MONITORS] = { false };
	uint32_t stack[NARU_MAX_MONITORS];
	uint32_t sp = 0;
	uint32_t count = 1;
	seen[0] = true;
	stack[sp++] = 0;
	while (sp > 0)
	{
		const uint32_t i = stack[--sp];
		for (uint32_t j = 0; j < n; j++)
		{
			if (!seen[j] && boxes_touch(mon_box(&m[i]), mon_box(&m[j])))
			{
				seen[j] = true;
				stack[sp++] = j;
				count++;
			}
		}
	}
	return count == n;
}

const char* naru_layout_status_string(naru_layout_status status)
{
	switch (status)
	{
		case NARU_LAYOUT_OK:
			return "ok";
		case NARU_LAYOUT_INVALID_ARGS:
			return "invalid arguments";
		case NARU_LAYOUT_NO_PRIMARY:
			return "not exactly one primary monitor";
		case NARU_LAYOUT_PRIMARY_NOT_ORIGIN:
			return "primary monitor not at (0,0)";
		case NARU_LAYOUT_BAD_SIZE:
			return "monitor size out of range (even width, 200..8192)";
		case NARU_LAYOUT_OVERLAP:
			return "monitors overlap";
		case NARU_LAYOUT_GAP:
			return "monitors do not form one touching group";
		case NARU_LAYOUT_TOO_LARGE:
			return "virtual desktop larger than 32766";
		case NARU_LAYOUT_BAD_SCALE:
			return "scale factor out of range";
		case NARU_LAYOUT_WRONG_STATE:
			return "not possible in this session state";
		case NARU_LAYOUT_UNSUPPORTED:
			return "server has no Display Control";
		default:
			return "unknown";
	}
}

naru_layout_status naru_monitors_validate(const naru_monitor* m, uint32_t n)
{
	if (!m || n == 0 || n > NARU_MAX_MONITORS)
		return NARU_LAYOUT_INVALID_ARGS;
	uint32_t primaries = 0;
	for (uint32_t i = 0; i < n; i++)
	{
		const naru_monitor* c = &m[i];
		if (c->orientation != 0 && c->orientation != 90 && c->orientation != 180 &&
		    c->orientation != 270)
			return NARU_LAYOUT_INVALID_ARGS;
		if ((c->width & 1u) || c->width < NARU_MIN_SIDE || c->width > NARU_MAX_SIDE ||
		    c->height < NARU_MIN_SIDE || c->height > NARU_MAX_SIDE)
			return NARU_LAYOUT_BAD_SIZE;
		if (c->desktop_scale < 100 || c->desktop_scale > 500 ||
		    (c->device_scale != 100 && c->device_scale != 140 && c->device_scale != 180))
			return NARU_LAYOUT_BAD_SCALE;
		if (c->flags & NARU_MONITOR_PRIMARY)
			primaries++;
	}
	if (primaries != 1)
		return NARU_LAYOUT_NO_PRIMARY;
	for (uint32_t i = 0; i < n; i++)
		if ((m[i].flags & NARU_MONITOR_PRIMARY) && (m[i].left != 0 || m[i].top != 0))
			return NARU_LAYOUT_PRIMARY_NOT_ORIGIN;
	for (uint32_t i = 0; i < n; i++)
		for (uint32_t j = i + 1; j < n; j++)
			if (boxes_overlap(mon_box(&m[i]), mon_box(&m[j])))
				return NARU_LAYOUT_OVERLAP;
	if (!mons_connected(m, n))
		return NARU_LAYOUT_GAP;
	const naru_box u = mons_union(m, n);
	if (u.x1 - u.x0 > NARU_MAX_DESKTOP || u.y1 - u.y0 > NARU_MAX_DESKTOP)
		return NARU_LAYOUT_TOO_LARGE;
	return NARU_LAYOUT_OK;
}

/* Copy with the primary first (order of the others kept). */
static uint32_t mons_primary_first(const naru_monitor* in, uint32_t n, naru_monitor* out)
{
	uint32_t k = 0;
	for (uint32_t i = 0; i < n; i++)
		if (in[i].flags & NARU_MONITOR_PRIMARY)
			out[k++] = in[i];
	for (uint32_t i = 0; i < n; i++)
		if (!(in[i].flags & NARU_MONITOR_PRIMARY))
			out[k++] = in[i];
	return k;
}

/* What fits the server: the primary (in[0]) and then, in order, every monitor that touches
 * the kept ones while the count stays <= max_monitors and the total area <= budget
 * (0 = no budget). Repeats until nothing more fits, so a monitor touching only a later one
 * is still taken. Returns the kept count. Pure; exported to the tests via the header-less
 * prototype in build/multimon-tests/engine. */
uint32_t naru_monitors_fit(const naru_monitor* in, uint32_t n, uint32_t max_monitors,
                           uint64_t area_budget, naru_monitor* out);
uint32_t naru_monitors_fit(const naru_monitor* in, uint32_t n, uint32_t max_monitors,
                           uint64_t area_budget, naru_monitor* out)
{
	if (n == 0 || max_monitors == 0)
		return 0;
	bool used[NARU_MAX_MONITORS] = { false };
	uint32_t k = 0;
	uint64_t area = 0;
	out[k++] = in[0];
	used[0] = true;
	area += (uint64_t)in[0].width * in[0].height;
	bool progress = true;
	while (progress && k < max_monitors)
	{
		progress = false;
		for (uint32_t i = 1; i < n && k < max_monitors; i++)
		{
			if (used[i])
				continue;
			const uint64_t a = (uint64_t)in[i].width * in[i].height;
			if (area_budget && area + a > area_budget)
				continue;
			bool touches = false;
			for (uint32_t j = 0; j < k && !touches; j++)
				touches = boxes_touch(mon_box(&in[i]), mon_box(&out[j]));
			if (!touches)
				continue;
			out[k++] = in[i];
			used[i] = true;
			area += a;
			progress = true;
		}
	}
	return k;
}

naru_monitor_verdict naru_monitors_evaluate(const naru_monitor* req, uint32_t n, uint32_t dw,
                                            uint32_t dh, const naru_monitor* reported,
                                            uint32_t m)
{
	if (!req || n == 0 || dw == 0 || dh == 0)
		return NARU_VERDICT_PENDING;
	if (!reported)
		m = 0;
	const naru_box u = mons_union(req, n);
	if (u.x1 - u.x0 == (int64_t)dw && u.y1 - u.y0 == (int64_t)dh)
	{
		if (n == 1 || m == 0 || m == n)
			return NARU_VERDICT_HONOURED;
		return NARU_VERDICT_MISMATCH; /* e.g. one big "spanned" monitor */
	}
	if (n >= 2)
	{
		for (uint32_t i = 0; i < n; i++)
			if (req[i].width == dw && req[i].height == dh)
				return NARU_VERDICT_SINGLE;
	}
	return NARU_VERDICT_MISMATCH;
}

#ifndef NARU_MONITORS_PURE_ONLY

/* ------------------------------------------------------------------------------------ */
/* engine part                                                                          */
/* ------------------------------------------------------------------------------------ */

#include <inttypes.h>
#include <time.h>

#include <winpr/synch.h>
#include <winpr/wlog.h>

#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/update.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/timer.h>

#include "naru_internal.h"

#define TAG CLIENT_TAG("naru.monitors")

/* at most one layout PDU per interval; a later one waits (and the newest wins) */
#define NARU_LAYOUT_MIN_INTERVAL_NS (100ull * 1000000ull)

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

void naru_monitors_init(naru_session* s)
{
	memset(&s->mon, 0, sizeof(s->mon));
	pthread_mutex_init(&s->mon.lock, NULL);
}

void naru_monitors_destroy(naru_session* s)
{
	pthread_mutex_destroy(&s->mon.lock);
}

void naru_session_set_monitor_callback(naru_session* s, naru_monitor_report_fn fn, void* user)
{
	if (!s)
		return;
	pthread_mutex_lock(&s->mon.lock);
	s->mon.fn = fn;
	s->mon.user = user;
	pthread_mutex_unlock(&s->mon.lock);
}

/* ---- report ---------------------------------------------------------------------------- */

static bool list_matches_desktop(const naru_monitor* m, uint32_t n, uint32_t w, uint32_t h)
{
	if (n == 0 || w == 0)
		return false;
	const naru_box u = mons_union(m, n);
	return u.x1 - u.x0 == (int64_t)w && u.y1 - u.y0 == (int64_t)h;
}

/* mon.lock held */
static void build_report(naru_session* s, naru_monitor_report* r)
{
	naru_monitor_state* st = &s->mon;
	memset(r, 0, sizeof(*r));
	r->generation = st->generation;
	r->desktop_width = st->desktop_w;
	r->desktop_height = st->desktop_h;
	r->awaiting_server = st->awaiting;
	r->requested_count = st->requested_count;
	memcpy(r->requested, st->requested, sizeof(r->requested));
	r->sent_count = st->sent_count;
	memcpy(r->sent, st->sent, sizeof(r->sent));
	r->reset_graphics_count = st->rg_count;
	memcpy(r->reset_graphics, st->rg, sizeof(r->reset_graphics));
	r->layout_pdu_count = st->pdu_count;
	memcpy(r->layout_pdu, st->pdu, sizeof(r->layout_pdu));
	r->layouts_sent = st->sends;
	r->layouts_coalesced = st->coalesced;
	r->layouts_truncated = st->truncated;

	const uint32_t w = st->desktop_w;
	const uint32_t h = st->desktop_h;
	const naru_monitor* list = NULL;
	uint32_t n = 0;
	bool trusted_list = false;
	if (w == 0 || h == 0)
		r->source = NARU_MONITORS_FROM_NONE;
	else if (list_matches_desktop(st->rg, st->rg_count, w, h))
	{
		r->source = NARU_MONITORS_FROM_RESET_GRAPHICS;
		list = st->rg;
		n = st->rg_count;
		trusted_list = true;
	}
	else if (list_matches_desktop(st->pdu, st->pdu_count, w, h))
	{
		r->source = NARU_MONITORS_FROM_LAYOUT_PDU;
		list = st->pdu;
		n = st->pdu_count;
		trusted_list = true;
	}
	else if (list_matches_desktop(st->sent, st->sent_count, w, h))
	{
		r->source = NARU_MONITORS_FROM_REQUEST;
		list = st->sent;
		n = st->sent_count;
	}
	else
		r->source = NARU_MONITORS_FROM_DESKTOP;

	if (r->source == NARU_MONITORS_FROM_DESKTOP)
	{
		r->count = 1;
		r->monitors[0].width = w;
		r->monitors[0].height = h;
		r->monitors[0].flags = NARU_MONITOR_PRIMARY;
		/* the scales of the sent monitor with this size, if any */
		for (uint32_t i = 0; i < st->sent_count; i++)
			if (st->sent[i].width == w && st->sent[i].height == h)
			{
				naru_monitor m = st->sent[i];
				m.left = m.top = 0;
				m.flags = NARU_MONITOR_PRIMARY;
				r->monitors[0] = m;
				break;
			}
	}
	else if (list)
	{
		naru_monitor tmp[NARU_MAX_MONITORS];
		n = mons_primary_first(list, n, tmp);
		/* no primary flag in the server's list: the one at (0,0), else the first */
		if (!(tmp[0].flags & NARU_MONITOR_PRIMARY))
		{
			for (uint32_t i = 0; i < n; i++)
				if (tmp[i].left == 0 && tmp[i].top == 0)
				{
					const naru_monitor t = tmp[0];
					tmp[0] = tmp[i];
					tmp[i] = t;
					break;
				}
			tmp[0].flags |= NARU_MONITOR_PRIMARY;
		}
		/* rebase: primary at (0,0), whatever base the server used */
		const int32_t bx = tmp[0].left;
		const int32_t by = tmp[0].top;
		for (uint32_t i = 0; i < n; i++)
		{
			tmp[i].left -= bx;
			tmp[i].top -= by;
			if (i > 0)
				tmp[i].flags &= ~NARU_MONITOR_PRIMARY;
			if (tmp[i].desktop_scale == 0)
			{
				for (uint32_t j = 0; j < st->sent_count; j++)
				{
					const naru_monitor* sm = &st->sent[j];
					if (sm->left == tmp[i].left && sm->top == tmp[i].top &&
					    sm->width == tmp[i].width && sm->height == tmp[i].height)
					{
						tmp[i].physical_width_mm = sm->physical_width_mm;
						tmp[i].physical_height_mm = sm->physical_height_mm;
						tmp[i].orientation = sm->orientation;
						tmp[i].desktop_scale = sm->desktop_scale;
						tmp[i].device_scale = sm->device_scale;
						break;
					}
				}
			}
		}
		r->count = n;
		memcpy(r->monitors, tmp, sizeof(naru_monitor) * n);
	}
	if (r->count > 0)
	{
		const naru_box u = mons_union(r->monitors, r->count);
		r->origin_x = (int32_t)u.x0;
		r->origin_y = (int32_t)u.y0;
	}
	r->verdict = naru_monitors_evaluate(st->sent, st->sent_count, w, h,
	                                    trusted_list ? list : NULL, trusted_list ? n : 0);
}

static void emit(naru_session* s)
{
	naru_monitor_report* r = (naru_monitor_report*)calloc(1, sizeof(*r));
	if (!r)
		return;
	pthread_mutex_lock(&s->mon.lock);
	s->mon.generation++;
	build_report(s, r);
	const naru_monitor_report_fn fn = s->mon.fn;
	void* user = s->mon.user;
	pthread_mutex_unlock(&s->mon.lock);
	WLog_DBG(TAG, "report %" PRIu64 ": desktop %" PRIu32 "x%" PRIu32 ", %" PRIu32
	              " monitor(s) from source %d, verdict %d",
	         r->generation, r->desktop_width, r->desktop_height, r->count, (int)r->source,
	         (int)r->verdict);
	if (fn)
		fn(user, r);
	free(r);
}

bool naru_session_get_monitor_report(naru_session* s, naru_monitor_report* out)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	if (!s)
		return false;
	pthread_mutex_lock(&s->mon.lock);
	const bool have = s->mon.desktop_w > 0;
	if (have)
		build_report(s, out);
	pthread_mutex_unlock(&s->mon.lock);
	return have;
}

static void from_monitor_defs(const MONITOR_DEF* defs, uint32_t count, naru_monitor* out,
                              uint32_t* out_count)
{
	if (count > NARU_MAX_MONITORS)
		count = NARU_MAX_MONITORS;
	uint32_t k = 0;
	for (uint32_t i = 0; i < count && defs; i++)
	{
		const MONITOR_DEF* d = &defs[i];
		if (d->right < d->left || d->bottom < d->top)
			continue;
		naru_monitor m = { 0 };
		m.left = d->left;
		m.top = d->top;
		m.width = (uint32_t)((int64_t)d->right - d->left + 1);
		m.height = (uint32_t)((int64_t)d->bottom - d->top + 1);
		m.flags = (d->flags & MONITOR_PRIMARY) ? NARU_MONITOR_PRIMARY : 0;
		out[k++] = m;
	}
	*out_count = k;
}

/* ---- hooks: connection data and server reports ------------------------------------------ */

static BOOL naru_monitors_remote_monitors(rdpContext* context, UINT32 count,
                                          const MONITOR_DEF* monitors)
{
	naru_session* s = naru_from_context(context);
	if (!s)
		return TRUE;
	pthread_mutex_lock(&s->mon.lock);
	from_monitor_defs(monitors, count, s->mon.pdu, &s->mon.pdu_count);
	const bool have_desktop = s->mon.desktop_w > 0;
	pthread_mutex_unlock(&s->mon.lock);
	WLog_INFO(TAG, "server Monitor Layout PDU: %" PRIu32 " monitor(s)", count);
	if (have_desktop)
		emit(s);
	return TRUE;
}

void naru_monitors_pre_connect(naru_session* s)
{
	if (!s || !s->context || !s->context->update)
		return;
	s->context->update->RemoteMonitors = naru_monitors_remote_monitors;
	/* a new connection: forget what the previous one reported */
	pthread_mutex_lock(&s->mon.lock);
	s->mon.pdu_count = 0;
	s->mon.rg_count = 0;
	s->mon.desktop_w = s->mon.desktop_h = 0;
	pthread_mutex_unlock(&s->mon.lock);
}

static _Atomic(pcRdpgfxResetGraphics) g_orig_reset_graphics = NULL;

static UINT naru_monitors_reset_graphics(RdpgfxClientContext* gfx,
                                         const RDPGFX_RESET_GRAPHICS_PDU* pdu)
{
	rdpGdi* gdi = gfx ? (rdpGdi*)gfx->custom : NULL;
	naru_session* s = gdi ? naru_from_context(gdi->context) : NULL;
	if (s && pdu)
	{
		/* before the original: it resizes gdi and calls DesktopResize, whose report must
		 * already see these monitors */
		pthread_mutex_lock(&s->mon.lock);
		from_monitor_defs(pdu->monitorDefArray, pdu->monitorCount, s->mon.rg, &s->mon.rg_count);
		pthread_mutex_unlock(&s->mon.lock);
		WLog_INFO(TAG, "ResetGraphics %" PRIu32 "x%" PRIu32 " with %" PRIu32 " monitor(s)",
		          pdu->width, pdu->height, pdu->monitorCount);
	}
	const pcRdpgfxResetGraphics orig = atomic_load(&g_orig_reset_graphics);
	return orig ? orig(gfx, pdu) : CHANNEL_RC_OK;
}

void naru_monitors_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e)
{
	(void)s;
	if (!e || strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) != 0)
		return;
	RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
	if (!gfx || !gfx->ResetGraphics || gfx->ResetGraphics == naru_monitors_reset_graphics)
		return;
	/* gdi's handler is the same function for every session */
	atomic_store(&g_orig_reset_graphics, gfx->ResetGraphics);
	gfx->ResetGraphics = naru_monitors_reset_graphics;
}

void naru_monitors_desktop_changed(naru_session* s, uint32_t width, uint32_t height)
{
	if (!s)
		return;
	pthread_mutex_lock(&s->mon.lock);
	s->mon.desktop_w = width;
	s->mon.desktop_h = height;
	s->mon.awaiting = false;
	pthread_mutex_unlock(&s->mon.lock);
	emit(s);
}

void naru_monitors_note_caps(naru_session* s, uint32_t max_monitors, uint32_t area_a,
                             uint32_t area_b)
{
	if (!s)
		return;
	pthread_mutex_lock(&s->disp_lock);
	s->mon.area_a = area_a;
	s->mon.area_b = area_b;
	pthread_mutex_unlock(&s->disp_lock);
	WLog_INFO(TAG, "Display Control caps: MaxNumMonitors %" PRIu32 ", area factors %" PRIu32
	               " x %" PRIu32,
	          max_monitors, area_a, area_b);
	/* a layout queued while the channel was not ready goes out now */
	pthread_mutex_lock(&s->cmd.lock);
	if (s->mon.pending_count > 0 && s->cmd.event)
		(void)SetEvent(s->cmd.event);
	pthread_mutex_unlock(&s->cmd.lock);
}

bool naru_session_get_display_caps(naru_session* s, naru_display_caps* out)
{
	if (!out)
		return false;
	memset(out, 0, sizeof(*out));
	if (!s)
		return false;
	pthread_mutex_lock(&s->disp_lock);
	if (s->disp && s->disp_caps_received)
	{
		out->available = true;
		out->max_monitors = s->disp_max_monitors;
		out->max_area_factor_a = s->mon.area_a;
		out->max_area_factor_b = s->mon.area_b;
	}
	pthread_mutex_unlock(&s->disp_lock);
	return out->available;
}

/* ---- settings (connection data) --------------------------------------------------------- */

/* count >= 2: the monitor blocks of the connection data. Caller guarantees a valid layout. */
static bool settings_set_multi(rdpSettings* settings, const naru_monitor* m, uint32_t n,
                               bool set_desktop)
{
	rdpMonitor rm[NARU_MAX_MONITORS];
	memset(rm, 0, sizeof(rm));
	for (uint32_t i = 0; i < n; i++)
	{
		rm[i].x = m[i].left;
		rm[i].y = m[i].top;
		rm[i].width = (INT32)m[i].width;
		rm[i].height = (INT32)m[i].height;
		rm[i].is_primary = (m[i].flags & NARU_MONITOR_PRIMARY) ? TRUE : FALSE;
		rm[i].orig_screen = i;
		rm[i].attributes.physicalWidth = m[i].physical_width_mm;
		rm[i].attributes.physicalHeight = m[i].physical_height_mm;
		rm[i].attributes.orientation = m[i].orientation;
		rm[i].attributes.desktopScaleFactor = m[i].desktop_scale;
		rm[i].attributes.deviceScaleFactor = m[i].device_scale;
	}
	if (!freerdp_settings_set_monitor_def_array_sorted(settings, rm, n))
		return false;
	bool ok = freerdp_settings_set_bool(settings, FreeRDP_UseMultimon, TRUE) &&
	          freerdp_settings_set_bool(settings, FreeRDP_SpanMonitors, FALSE) &&
	          freerdp_settings_set_bool(settings, FreeRDP_ForceMultimon, FALSE) &&
	          freerdp_settings_set_bool(settings, FreeRDP_HasMonitorAttributes, TRUE) &&
	          freerdp_settings_set_bool(settings, FreeRDP_SupportMonitorLayoutPdu, TRUE);
	if (ok && set_desktop)
	{
		const naru_box u = mons_union(m, n);
		const naru_monitor* p = &m[0]; /* primary first */
		for (uint32_t i = 0; i < n; i++)
			if (m[i].flags & NARU_MONITOR_PRIMARY)
				p = &m[i];
		ok = freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, (UINT32)(u.x1 - u.x0)) &&
		     freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight,
		                                 (UINT32)(u.y1 - u.y0)) &&
		     freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, p->desktop_scale) &&
		     freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, p->device_scale);
	}
	return ok;
}

/* back to one monitor: FreeRDP builds it from DesktopWidth/Height at connect */
static bool settings_set_single(rdpSettings* settings)
{
	return freerdp_settings_set_monitor_def_array_sorted(settings, NULL, 0) &&
	       freerdp_settings_set_bool(settings, FreeRDP_UseMultimon, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_SupportMonitorLayoutPdu, FALSE);
}

naru_layout_status naru_session_set_monitors(naru_session* s, const naru_monitor* monitors,
                                             uint32_t count)
{
	if (!s)
		return NARU_LAYOUT_INVALID_ARGS;
	const naru_layout_status st = naru_monitors_validate(monitors, count);
	if (st != NARU_LAYOUT_OK)
		return st;
	if (s->thread_started)
		return NARU_LAYOUT_WRONG_STATE;

	naru_monitor sorted[NARU_MAX_MONITORS];
	const uint32_t n = mons_primary_first(monitors, count, sorted);
	rdpSettings* settings = s->context->settings;
	if (n == 1)
	{
		naru_session_set_display(s, sorted[0].width, sorted[0].height, sorted[0].desktop_scale,
		                         sorted[0].device_scale);
		if (!settings_set_single(settings))
			return NARU_LAYOUT_INVALID_ARGS;
	}
	else if (!settings_set_multi(settings, sorted, n, true))
		return NARU_LAYOUT_INVALID_ARGS;

	pthread_mutex_lock(&s->mon.lock);
	memcpy(s->mon.requested, sorted, sizeof(naru_monitor) * n);
	s->mon.requested_count = n;
	memcpy(s->mon.sent, sorted, sizeof(naru_monitor) * n);
	s->mon.sent_count = n;
	pthread_mutex_unlock(&s->mon.lock);
	return NARU_LAYOUT_OK;
}

/* ---- live layouts ------------------------------------------------------------------------ */

naru_layout_status naru_session_set_monitor_layout(naru_session* s, const naru_monitor* monitors,
                                                   uint32_t count)
{
	if (!s)
		return NARU_LAYOUT_INVALID_ARGS;
	const naru_layout_status st = naru_monitors_validate(monitors, count);
	if (st != NARU_LAYOUT_OK)
		return st;
	if (!atomic_load(&s->connected))
		return NARU_LAYOUT_WRONG_STATE;
	pthread_mutex_lock(&s->disp_lock);
	const bool can = s->disp && s->disp_caps_received;
	pthread_mutex_unlock(&s->disp_lock);
	if (!can)
		return NARU_LAYOUT_UNSUPPORTED;

	naru_monitor sorted[NARU_MAX_MONITORS];
	const uint32_t n = mons_primary_first(monitors, count, sorted);

	naru_cmd_queue* q = &s->cmd;
	pthread_mutex_lock(&q->lock);
	q->layout_pending = false; /* newer than a queued naru_session_resize */
	memcpy(s->mon.pending, sorted, sizeof(naru_monitor) * n);
	const bool replaced = s->mon.pending_count > 0;
	s->mon.pending_count = n;
	pthread_mutex_lock(&s->mon.lock);
	memcpy(s->mon.requested, sorted, sizeof(naru_monitor) * n);
	s->mon.requested_count = n;
	if (replaced)
		s->mon.coalesced++;
	pthread_mutex_unlock(&s->mon.lock);
	if (q->event)
		(void)SetEvent(q->event);
	pthread_mutex_unlock(&q->lock);
	return NARU_LAYOUT_OK;
}

void naru_monitors_note_resize_locked(naru_session* s, const DISPLAY_CONTROL_MONITOR_LAYOUT* l)
{
	if (!s || !l)
		return;
	const bool replaced = s->mon.pending_count > 0;
	s->mon.pending_count = 0; /* the resize is newer */
	naru_monitor m = { 0 };
	m.width = l->Width;
	m.height = l->Height;
	m.flags = NARU_MONITOR_PRIMARY;
	m.physical_width_mm = l->PhysicalWidth;
	m.physical_height_mm = l->PhysicalHeight;
	m.desktop_scale = l->DesktopScaleFactor;
	m.device_scale = l->DeviceScaleFactor;
	pthread_mutex_lock(&s->mon.lock);
	s->mon.requested[0] = m;
	s->mon.requested_count = 1;
	s->mon.sent[0] = m;
	s->mon.sent_count = 1;
	if (replaced)
		s->mon.coalesced++;
	pthread_mutex_unlock(&s->mon.lock);
}

void naru_monitors_note_single_sent(naru_session* s)
{
	s->mon.last_send_ns = now_ns();
	pthread_mutex_lock(&s->mon.lock);
	s->mon.awaiting = true;
	pthread_mutex_unlock(&s->mon.lock);
}

bool naru_monitors_reactivation_expected(naru_session* s)
{
	pthread_mutex_lock(&s->mon.lock);
	const bool awaiting = s->mon.awaiting;
	pthread_mutex_unlock(&s->mon.lock);
	return awaiting && s->mon.last_send_ns && now_ns() - s->mon.last_send_ns < 2000000000ull;
}

static uint64_t naru_monitors_retry(rdpContext* context, void* userdata, FreeRDP_TimerID id,
                                    uint64_t timestamp, uint64_t interval)
{
	(void)context;
	(void)id;
	(void)timestamp;
	(void)interval;
	naru_session* s = (naru_session*)userdata;
	s->mon.retry_armed_ns = 0;
	if (atomic_load(&s->connected))
		naru_monitors_drain(s);
	return 0; /* one shot */
}

static void to_disp_layout(const naru_monitor* m, DISPLAY_CONTROL_MONITOR_LAYOUT* l)
{
	memset(l, 0, sizeof(*l));
	l->Flags = (m->flags & NARU_MONITOR_PRIMARY) ? DISPLAY_CONTROL_MONITOR_PRIMARY : 0;
	l->Left = m->left;
	l->Top = m->top;
	l->Width = m->width;
	l->Height = m->height;
	l->PhysicalWidth = m->physical_width_mm;
	l->PhysicalHeight = m->physical_height_mm;
	l->Orientation = m->orientation;
	l->DesktopScaleFactor = m->desktop_scale;
	l->DeviceScaleFactor = m->device_scale;
}

void naru_monitors_drain(naru_session* s)
{
	naru_cmd_queue* q = &s->cmd;
	naru_monitor want[NARU_MAX_MONITORS];
	uint32_t n = 0;

	/* not during a deactivation-reactivation (also from the retry timer): kept pending, the
	 * next naru_cmd_drain after the reactivation sends it */
	if (!freerdp_is_active_state(s->context))
		return;

	pthread_mutex_lock(&q->lock);
	if (s->mon.pending_count == 0)
	{
		pthread_mutex_unlock(&q->lock);
		return;
	}
	const uint64_t now = now_ns();
	if (s->mon.last_send_ns && now - s->mon.last_send_ns < NARU_LAYOUT_MIN_INTERVAL_NS)
	{
		pthread_mutex_unlock(&q->lock);
		/* too soon after the last one: come back when the interval is over */
		if (s->mon.retry_armed_ns == 0 || now - s->mon.retry_armed_ns > 1000000000ull)
		{
			const uint64_t wait = NARU_LAYOUT_MIN_INTERVAL_NS - (now - s->mon.last_send_ns);
			if (freerdp_timer_add(s->context, wait, naru_monitors_retry, s, true) != 0)
				s->mon.retry_armed_ns = now;
		}
		return;
	}
	n = s->mon.pending_count;
	memcpy(want, s->mon.pending, sizeof(naru_monitor) * n);
	s->mon.pending_count = 0;
	pthread_mutex_unlock(&q->lock);

	naru_monitor fit[NARU_MAX_MONITORS];
	uint32_t k = 0;
	bool ok = false;
	uint32_t max = 0;
	pthread_mutex_lock(&s->disp_lock);
	if (s->disp && s->disp_caps_received && s->disp->SendMonitorLayout)
	{
		max = s->disp_max_monitors ? s->disp_max_monitors : 1;
		if (max > NARU_MAX_MONITORS)
			max = NARU_MAX_MONITORS;
		const uint64_t budget = (s->mon.area_a && s->mon.area_b)
		                            ? (uint64_t)max * s->mon.area_a * s->mon.area_b
		                            : 0;
		/* MaxNumMonitors clamp here, not in FreeRDP: its disp client computes the PDU length
		 * from the unclamped count (patches/0007 fixes that; this keeps the primary too) */
		k = naru_monitors_fit(want, n, max, budget, fit);
		DISPLAY_CONTROL_MONITOR_LAYOUT layouts[NARU_MAX_MONITORS];
		for (uint32_t i = 0; i < k; i++)
			to_disp_layout(&fit[i], &layouts[i]);
		ok = k > 0 && s->disp->SendMonitorLayout(s->disp, k, layouts) == CHANNEL_RC_OK;
	}
	pthread_mutex_unlock(&s->disp_lock);

	if (max == 0)
	{
		/* no Display Control right now (reconnecting): keep it unless something newer came */
		pthread_mutex_lock(&q->lock);
		if (s->mon.pending_count == 0)
		{
			memcpy(s->mon.pending, want, sizeof(naru_monitor) * n);
			s->mon.pending_count = n;
		}
		pthread_mutex_unlock(&q->lock);
		return;
	}
	s->mon.last_send_ns = now_ns();
	if (!ok)
	{
		WLog_WARN(TAG, "sending a %" PRIu32 "-monitor layout failed", k);
		return;
	}
	if (k < n)
		WLog_WARN(TAG, "layout of %" PRIu32 " monitors cut to %" PRIu32
		               " (server MaxNumMonitors %" PRIu32 " / area budget)",
		          n, k, max);

	pthread_mutex_lock(&s->mon.lock);
	memcpy(s->mon.sent, fit, sizeof(naru_monitor) * k);
	s->mon.sent_count = k;
	s->mon.awaiting = true;
	s->mon.rg_count = 0; /* the next ResetGraphics answers this layout */
	s->mon.sends++;
	if (k < n)
		s->mon.truncated++;
	pthread_mutex_unlock(&s->mon.lock);

	naru_stats_note_scale(s, fit[0].desktop_scale); /* stats */

	/* a later reconnect announces this layout (normal reconnects reuse context->settings;
	 * only the protocol thread and GCC read the monitor array) */
	rdpSettings* settings = s->context->settings;
	if (k > 1)
		(void)settings_set_multi(settings, fit, k, false);
	else
		(void)settings_set_single(settings);
	emit(s);
}

#endif /* NARU_MONITORS_PURE_ONLY */
