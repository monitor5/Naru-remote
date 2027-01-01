/*
 * naru-bench — measuring client for the Naru test bench (scripts/test-gfx-server.sh).
 *
 * Built by scripts/run-bench.sh against Sources/NaruEngine (the app's own FreeRDP facade) and the
 * app's FreeRDP.xcframework, so it exercises exactly the engine the app ships.
 *
 *   naru-bench [--seconds N] [--warmup S] [--size WxH] [--resize WxH] [--resize-at S]
 *              [--input-probe] [--png out.png] [--json out.json] [--timeline out.csv]
 *              [--log N] [--user U] [--password P] -- /v:127.0.0.1:PORT [FreeRDP options]
 *
 * It reads the machine-readable rows the test pattern burns into every frame (frame number,
 * render time, input echo; layout in server/shadow/Sample/sample_shadow.c of the test-bench
 * patch) from the client framebuffer in the frame_updated callback, and reports delivered fps,
 * drops / duplicates / reordering by frame number, inter-arrival jitter, render-to-callback
 * latency, input round-trip latency, client CPU time per frame, colour / chroma accuracy of the
 * last frame, and resize timing. Clock: CLOCK_UPTIME_RAW, shared with the server on this Mac.
 */
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#include "NaruRDP.h"

#define MAXREC 200000
#define CELL 16

static uint64_t now_us(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000ull;
}

static double thread_cpu_s(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1e9;
}

static double cpu_s(void)
{
	struct rusage ru;
	getrusage(RUSAGE_SELF, &ru);
	return (double)ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec +
	       ru.ru_stime.tv_usec / 1e6;
}

typedef struct
{
	uint64_t t;    /* arrival, us */
	uint32_t f;    /* frame number */
	uint32_t lat;  /* render -> callback, us */
} rec;

static struct
{
	pthread_mutex_t lock;
	const uint8_t* px;
	uint32_t w, h, stride;
	uint64_t t0; /* connect call */
	uint64_t t_connected, t_first_frame, t_first_valid;
	int reconnects;
	int disconnected;
	char disconnect[512];
	uint64_t t_disconnected;

	/* frames */
	rec* recs;
	size_t nrec;
	uint64_t callbacks, invalid, dup_callbacks;
	uint64_t dirty_px; /* sum of the rect areas frame_updated reported */
	uint64_t dirty_start, dirty_end;
	uint32_t last_f;
	int have_last;
	uint64_t reorders;

	/* window */
	uint64_t win_start, win_end;
	double cpu_start, cpu_end;
	size_t rec_start, rec_end;
	uint64_t cb_start, cb_end;

	/* input probe */
	uint32_t pending_pointer;
	uint64_t pending_pointer_t;
	uint32_t pending_keys;
	uint64_t pending_keys_t;
	double in_lat[4096];
	size_t n_in_lat;
	double key_lat[1024];
	size_t n_key_lat;
	int in_lost;
	uint32_t seen_keys;

	/* resize */
	uint32_t rs_w, rs_h;
	uint64_t t_resize_sent, t_resize_desktop, t_resize_first;

	/* what an app that copies only the reported dirty rects would show */
	uint8_t* mirror;
	size_t mirror_size;
	double overhead_s; /* CPU this tool spends in the frame callback (mirror copy, decoding) */
	double overhead_start, overhead_end;

	/* snapshot */
	int want_snapshot;
	uint8_t* snap_mirror;
	uint8_t* snap;
	uint32_t snap_w, snap_h, snap_stride;

	FILE* timeline;
} g = { .lock = PTHREAD_MUTEX_INITIALIZER };

static naru_session* g_session;

static void logf_(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char* fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "[%7.3f] ", (double)(now_us() - g.t0) / 1e6);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
}

static int cell(const uint8_t* px, uint32_t stride, uint32_t row, uint32_t bit)
{
	const uint8_t* p = px + (size_t)(row * CELL + CELL / 2) * stride + (size_t)(bit * CELL + CELL / 2) * 4;
	return ((int)p[0] + p[1] + p[2]) > 3 * 128;
}

static uint32_t read_row(const uint8_t* px, uint32_t stride, uint32_t row)
{
	uint32_t v = 0;
	for (uint32_t b = 0; b < 32; b++)
		v = (v << 1) | (uint32_t)cell(px, stride, row, b);
	return v;
}

static void on_state(void* user, naru_state state, const naru_disconnect_info* info)
{
	(void)user;
	const uint64_t t = now_us();
	pthread_mutex_lock(&g.lock);
	const char* name = "idle";
	switch (state)
	{
		case NARU_STATE_CONNECTING:
			name = "connecting";
			break;
		case NARU_STATE_CONNECTED:
			name = "connected";
			if (!g.t_connected)
				g.t_connected = t;
			break;
		case NARU_STATE_RECONNECTING:
			name = "reconnecting";
			g.reconnects++;
			break;
		case NARU_STATE_DISCONNECTED:
			name = "disconnected";
			g.disconnected = 1;
			g.t_disconnected = t;
			g.px = NULL;
			if (info)
				snprintf(g.disconnect, sizeof(g.disconnect), "error=0x%x %s %s | info=0x%x %s | byUser=%d",
				         info->error_code, info->error_name ? info->error_name : "",
				         info->error_text ? info->error_text : "", info->error_info,
				         info->info_text ? info->info_text : "", info->by_user);
			break;
		default:
			break;
	}
	if (g.timeline)
		fprintf(g.timeline, "%.6f,state,%s,,\n", (double)(t - g.t0) / 1e6, name);
	pthread_mutex_unlock(&g.lock);
	logf_("state: %s%s%s", name, (state == NARU_STATE_DISCONNECTED) ? " — " : "",
	      (state == NARU_STATE_DISCONNECTED) ? g.disconnect : "");
}

static void on_desktop(void* user, const uint8_t* pixels, uint32_t w, uint32_t h, uint32_t stride)
{
	(void)user;
	const uint64_t t = now_us();
	pthread_mutex_lock(&g.lock);
	g.px = pixels;
	g.w = w;
	g.h = h;
	g.stride = stride;
	free(g.mirror);
	g.mirror_size = (size_t)stride * h;
	g.mirror = calloc(1, g.mirror_size);
	if (g.t_resize_sent && !g.t_resize_desktop && (w == g.rs_w) && (h == g.rs_h))
		g.t_resize_desktop = t;
	if (g.timeline)
		fprintf(g.timeline, "%.6f,desktop,%ux%u,,\n", (double)(t - g.t0) / 1e6, w, h);
	pthread_mutex_unlock(&g.lock);
	logf_("desktop: %ux%u stride %u", w, h, stride);
}

static void on_frame(void* user, const naru_rect* rects, uint32_t count)
{
	(void)user;
	const uint64_t t = now_us();
	const double c0 = thread_cpu_s();
	pthread_mutex_lock(&g.lock);
	g.callbacks++;
	if (g.px && g.mirror && rects)
	{
		for (uint32_t k = 0; k < count; k++)
		{
			const naru_rect r = rects[k];
			g.dirty_px += (uint64_t)r.w * (uint64_t)r.h;
			for (int32_t y = r.y; y < r.y + r.h; y++)
			{
				const size_t off = (size_t)y * g.stride + (size_t)r.x * 4;
				if (off + (size_t)r.w * 4 <= g.mirror_size)
					memcpy(g.mirror + off, g.px + off, (size_t)r.w * 4);
			}
		}
	}
	if (!g.t_first_frame)
		g.t_first_frame = t;
	if (!g.px || (g.w < 32 * CELL) || (g.h < 6 * CELL))
	{
		g.overhead_s += thread_cpu_s() - c0;
		pthread_mutex_unlock(&g.lock);
		return;
	}
	const uint32_t A = read_row(g.px, g.stride, 0);
	const uint32_t B = read_row(g.px, g.stride, 1);
	const uint32_t C = read_row(g.px, g.stride, 2);
	const uint32_t D = read_row(g.px, g.stride, 3);
	const uint32_t E = read_row(g.px, g.stride, 4);
	const uint32_t F = read_row(g.px, g.stride, 5);
	if ((A ^ B ^ 0x5A5AA5A5u) != C)
	{
		g.invalid++;
	}
	else
	{
		if (!g.t_first_valid)
			g.t_first_valid = t;
		if (g.have_last && (A == g.last_f))
			g.dup_callbacks++;
		else
		{
			if (g.have_last && (A < g.last_f))
				g.reorders++;
			const uint32_t lat = (uint32_t)t - B;
			if (g.nrec < MAXREC)
				g.recs[g.nrec++] = (rec){ t, A, lat };
			if (g.timeline)
				fprintf(g.timeline, "%.6f,frame,%u,%.3f,%ux%u\n", (double)(t - g.t0) / 1e6, A,
				        lat / 1000.0, g.w, g.h);
			g.last_f = A;
			g.have_last = 1;
			if (g.t_resize_sent && !g.t_resize_first && (g.w == g.rs_w) && (g.h == g.rs_h))
				g.t_resize_first = t;
		}
	}
	if ((D ^ E ^ 0xA5A55A5Au) == F)
	{
		if (g.pending_pointer_t && (D == g.pending_pointer))
		{
			if (g.n_in_lat < 4096)
				g.in_lat[g.n_in_lat++] = (double)(t - g.pending_pointer_t) / 1000.0;
			g.pending_pointer_t = 0;
		}
		const uint32_t keys = E >> 16;
		if (g.pending_keys_t && (keys == g.pending_keys))
		{
			if (g.n_key_lat < 1024)
				g.key_lat[g.n_key_lat++] = (double)(t - g.pending_keys_t) / 1000.0;
			g.pending_keys_t = 0;
		}
		g.seen_keys = keys;
	}
	if (g.want_snapshot)
	{
		const size_t n = (size_t)g.stride * g.h;
		free(g.snap);
		g.snap = malloc(n);
		if (g.snap)
		{
			memcpy(g.snap, g.px, n);
			free(g.snap_mirror);
			g.snap_mirror = (g.mirror && g.mirror_size == n) ? malloc(n) : NULL;
			if (g.snap_mirror)
				memcpy(g.snap_mirror, g.mirror, n);
			g.snap_w = g.w;
			g.snap_h = g.h;
			g.snap_stride = g.stride;
		}
		g.want_snapshot = 0;
	}
	g.overhead_s += thread_cpu_s() - c0;
	pthread_mutex_unlock(&g.lock);
}

static void on_pointer_set(void* u, const uint8_t* b, uint32_t w, uint32_t h, uint32_t x, uint32_t y)
{
	(void)u, (void)b, (void)w, (void)h, (void)x, (void)y;
}
static void on_void(void* u)
{
	(void)u;
}
static naru_cert_decision on_cert(void* u, const naru_certificate* c)
{
	(void)u;
	(void)c;
	return NARU_CERT_TRUST_ONCE;
}
static const char* g_password = "t";
static bool on_auth(void* u, naru_credentials* creds)
{
	(void)u;
	strlcpy(creds->password, g_password, sizeof(creds->password));
	return true;
}
static void on_leds(void* u, uint32_t l)
{
	(void)u, (void)l;
}
static void on_status(void* u, const char* m)
{
	(void)u;
	logf_("status: %s", m ? m : "");
}

static int cmp_d(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return (x > y) - (x < y);
}

static double pct(const double* v, size_t n, double p)
{
	if (!n)
		return 0;
	size_t i = (size_t)(p / 100.0 * (double)(n - 1) + 0.5);
	if (i >= n)
		i = n - 1;
	return v[i];
}

static int write_png(const char* path, const uint8_t* px, uint32_t w, uint32_t h, uint32_t stride)
{
	uint8_t* copy = malloc((size_t)stride * h);
	if (!copy)
		return 0;
	memcpy(copy, px, (size_t)stride * h);
	for (size_t i = 3; i < (size_t)stride * h; i += 4)
		copy[i] = 255;
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, copy, (size_t)stride * h, NULL);
	CGImageRef img = CGImageCreate(w, h, 8, 32, stride, cs,
	                               kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, prov,
	                               NULL, false, kCGRenderingIntentDefault);
	CFStringRef s = CFStringCreateWithCString(NULL, path, kCFStringEncodingUTF8);
	CFURLRef url = CFURLCreateWithFileSystemPath(NULL, s, kCFURLPOSIXPathStyle, false);
	CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
	int ok = 0;
	if (dst)
	{
		CGImageDestinationAddImage(dst, img, NULL);
		ok = CGImageDestinationFinalize(dst);
		CFRelease(dst);
	}
	CFRelease(url);
	CFRelease(s);
	CGImageRelease(img);
	CGDataProviderRelease(prov);
	CGColorSpaceRelease(cs);
	free(copy);
	return ok;
}

static const int patches[8][3] = { { 255, 0, 0 },     { 0, 255, 0 }, { 0, 0, 255 },     { 255, 255, 255 },
	                               { 0, 0, 0 },       { 128, 128, 128 }, { 255, 255, 0 }, { 200, 100, 50 } };

static void px_rgb(const uint8_t* px, uint32_t stride, uint32_t x, uint32_t y, int* r, int* gg, int* b)
{
	const uint8_t* p = px + (size_t)y * stride + (size_t)x * 4;
	*b = p[0];
	*gg = p[1];
	*r = p[2];
}

/* fraction of pixels within tol per channel of the expected colour */
static double chroma_score(const uint8_t* px, uint32_t stride, int checker, int tol, double* mean_err)
{
	size_t ok = 0, n = 0;
	double err = 0;
	for (uint32_t y = (checker ? 64 : 0) + 4; y < (checker ? 128 : 64) - 4; y++)
	{
		for (uint32_t x = 4; x < 252; x++)
		{
			int er, eg, eb;
			if (!checker)
			{
				er = (x & 1) ? 0 : 255;
				eg = 0;
				eb = (x & 1) ? 255 : 0;
			}
			else
			{
				const int green = (x + y) & 1;
				er = green ? 0 : 255;
				eg = green ? 255 : 0;
				eb = 0;
			}
			int r, gg, b;
			px_rgb(px, stride, 576 + x, y, &r, &gg, &b);
			const int d = abs(r - er) > abs(gg - eg) ? abs(r - er) : abs(gg - eg);
			const int dd = d > abs(b - eb) ? d : abs(b - eb);
			err += dd;
			if (dd <= tol)
				ok++;
			n++;
		}
	}
	*mean_err = n ? err / (double)n : 0;
	return n ? (double)ok / (double)n : 0;
}

static void* input_thread(void* arg)
{
	(void)arg;
	uint32_t seq = 0;
	uint32_t keys_sent = 0;
	while (!g.disconnected)
	{
		usleep(250000);
		pthread_mutex_lock(&g.lock);
		if (g.disconnected || !g.px)
		{
			pthread_mutex_unlock(&g.lock);
			continue;
		}
		const uint32_t w = g.w, h = g.h;
		if (g.pending_pointer_t && (now_us() - g.pending_pointer_t > 2000000))
		{
			g.in_lost++;
			g.pending_pointer_t = 0;
		}
		if (g.pending_keys_t && (now_us() - g.pending_keys_t > 2000000))
		{
			g.in_lost++;
			g.pending_keys_t = 0;
		}
		seq++;
		if (seq % 4 != 0)
		{
			if (!g.pending_pointer_t)
			{
				const uint32_t x = 32 + (seq * 37) % (w - 64);
				const uint32_t y = 200 + (seq * 13) % (h - 240);
				g.pending_pointer = (x << 16) | y;
				g.pending_pointer_t = now_us();
				pthread_mutex_unlock(&g.lock);
				naru_send_mouse_move(g_session, (int32_t)x, (int32_t)y);
				continue;
			}
		}
		else if (!g.pending_keys_t)
		{
			keys_sent = g.seen_keys + 1;
			g.pending_keys = keys_sent & 0xFFFF;
			g.pending_keys_t = now_us();
			pthread_mutex_unlock(&g.lock);
			const uint32_t a = naru_scancode_from_mac_keycode(0);
			naru_send_scancode(g_session, a, true, false);
			naru_send_scancode(g_session, a, false, false);
			continue;
		}
		pthread_mutex_unlock(&g.lock);
	}
	return NULL;
}

static int parse_size(const char* s, uint32_t* w, uint32_t* h)
{
	return s && (sscanf(s, "%ux%u", w, h) == 2);
}

int main(int argc, char** argv)
{
	double seconds = 10, warmup = 2, resize_at = -1;
	uint32_t W = 1920, H = 1080, RW = 0, RH = 0;
	const char *png = NULL, *json = NULL, *timeline = NULL, *user = "t";
	int log_level = 2, input_probe = 0;
	int i = 1;
	for (; i < argc; i++)
	{
		const char* a = argv[i];
		if (!strcmp(a, "--"))
		{
			i++;
			break;
		}
		else if (!strcmp(a, "--seconds") && i + 1 < argc)
			seconds = atof(argv[++i]);
		else if (!strcmp(a, "--warmup") && i + 1 < argc)
			warmup = atof(argv[++i]);
		else if (!strcmp(a, "--size") && i + 1 < argc)
			parse_size(argv[++i], &W, &H);
		else if (!strcmp(a, "--resize") && i + 1 < argc)
			parse_size(argv[++i], &RW, &RH);
		else if (!strcmp(a, "--resize-at") && i + 1 < argc)
			resize_at = atof(argv[++i]);
		else if (!strcmp(a, "--input-probe"))
			input_probe = 1;
		else if (!strcmp(a, "--png") && i + 1 < argc)
			png = argv[++i];
		else if (!strcmp(a, "--json") && i + 1 < argc)
			json = argv[++i];
		else if (!strcmp(a, "--timeline") && i + 1 < argc)
			timeline = argv[++i];
		else if (!strcmp(a, "--log") && i + 1 < argc)
			log_level = atoi(argv[++i]);
		else if (!strcmp(a, "--user") && i + 1 < argc)
			user = argv[++i];
		else if (!strcmp(a, "--password") && i + 1 < argc)
			g_password = argv[++i];
		else
			break;
	}
	if (i >= argc)
	{
		fprintf(stderr, "usage: naru-bench [options] -- /v:host:port [FreeRDP options]\n");
		return 2;
	}
	if (RW && resize_at < 0)
		resize_at = seconds / 2;

	g.recs = calloc(MAXREC, sizeof(rec));
	if (timeline)
	{
		g.timeline = fopen(timeline, "w");
		if (g.timeline)
			fprintf(g.timeline, "t_s,kind,value,latency_ms,size\n");
	}
	naru_set_log_level(log_level);
	{
		/* trusted certificates and the like stay inside the bench, not in ~/.config/Naru */
		const char* cfg = getenv("NARU_BENCH_CONFIG");
		if (cfg)
			naru_set_config_path(cfg);
	}

	naru_callbacks cb = { 0 };
	cb.state_changed = on_state;
	cb.desktop_resized = on_desktop;
	cb.frame_updated = on_frame;
	cb.pointer_set = on_pointer_set;
	cb.pointer_hidden = on_void;
	cb.pointer_default = on_void;
	cb.verify_certificate = on_cert;
	cb.authenticate = on_auth;
	cb.keyboard_indicators = on_leds;
	cb.status_message = on_status;

	naru_session* s = naru_session_new(&cb);
	if (!s)
		return 1;
	g_session = s;
	char err[256] = { 0 };
	if (!naru_session_apply_args(s, argc - i, (const char* const*)&argv[i], err, sizeof(err)))
	{
		fprintf(stderr, "bad arguments: %s\n", err);
		return 2;
	}
	naru_session_set_credentials(s, user, NULL, g_password);
	naru_session_set_display(s, W, H, 100, 100);

	g.t0 = now_us();
	if (!naru_session_connect(s))
		return 1;

	pthread_t in_thr;
	int in_started = 0;
	const uint64_t end_at = g.t0 + (uint64_t)(seconds * 1e6);
	int window_open = 0, resized = 0;
	while (now_us() < end_at && !g.disconnected)
	{
		usleep(5000);
		const uint64_t t = now_us();
		pthread_mutex_lock(&g.lock);
		const uint64_t first = g.t_first_valid;
		if (!window_open && first && (t >= first + (uint64_t)(warmup * 1e6)))
		{
			window_open = 1;
			g.win_start = t;
			g.cpu_start = cpu_s();
			g.overhead_start = g.overhead_s;
			g.rec_start = g.nrec;
			g.cb_start = g.callbacks;
			g.dirty_start = g.dirty_px;
		}
		pthread_mutex_unlock(&g.lock);
		if (window_open && input_probe && !in_started)
		{
			in_started = 1;
			pthread_create(&in_thr, NULL, input_thread, NULL);
		}
		if (RW && !resized && (t >= g.t0 + (uint64_t)(resize_at * 1e6)))
		{
			resized = 1;
			pthread_mutex_lock(&g.lock);
			g.rs_w = RW & ~1u;
			g.rs_h = RH;
			g.t_resize_sent = now_us();
			pthread_mutex_unlock(&g.lock);
			const bool can = naru_session_can_resize(s);
			const bool sent = naru_session_resize(s, RW, RH, 100, 100);
			logf_("resize to %ux%u: canResize=%d sent=%d", RW, RH, can, sent);
		}
	}
	pthread_mutex_lock(&g.lock);
	g.win_end = now_us();
	g.cpu_end = cpu_s();
	g.overhead_end = g.overhead_s;
	g.rec_end = g.nrec;
	g.cb_end = g.callbacks;
	g.dirty_end = g.dirty_px;
	g.want_snapshot = 1;
	pthread_mutex_unlock(&g.lock);
	for (int k = 0; k < 100 && g.want_snapshot && !g.disconnected; k++)
		usleep(10000);
	/* what the engine says it negotiated (Naru's own stats API, as the HUD would show it) */
	naru_stats st;
	const bool have_stats = naru_session_get_stats(s, &st);
	if (!have_stats)
		memset(&st, 0, sizeof(st));
	g.disconnected = g.disconnected ? g.disconnected : 0;
	naru_session_disconnect(s);
	for (int k = 0; k < 500 && !g.disconnected; k++)
		usleep(10000);
	g.disconnected = 1;
	if (in_started)
		pthread_join(in_thr, NULL);
	naru_session_free(s);

	/* ---- report ------------------------------------------------------------------- */
	pthread_mutex_lock(&g.lock);
	const size_t a = g.rec_start, b = g.rec_end;
	const size_t n = (b > a) ? b - a : 0;
	const double span = (double)(g.win_end - g.win_start) / 1e6;
	double fps = 0, rfps = 0, cpu_per_frame = 0, cpu_pct = 0;
	uint64_t drops = 0;
	double* ia = calloc(n + 1, sizeof(double));
	double* lat = calloc(n + 1, sizeof(double));
	size_t nia = 0, nlat = 0;
	for (size_t k = a; k < b; k++)
	{
		lat[nlat++] = g.recs[k].lat / 1000.0;
		if (k > a)
		{
			ia[nia++] = (double)(g.recs[k].t - g.recs[k - 1].t) / 1000.0;
			if (g.recs[k].f > g.recs[k - 1].f + 1)
				drops += g.recs[k].f - g.recs[k - 1].f - 1;
		}
	}
	if (n > 1)
	{
		fps = (double)(n - 1) / ((double)(g.recs[b - 1].t - g.recs[a].t) / 1e6);
		rfps = (double)(g.recs[b - 1].f - g.recs[a].f) / ((double)(g.recs[b - 1].t - g.recs[a].t) / 1e6);
	}
	if (span > 0)
		cpu_pct = (g.cpu_end - g.cpu_start) / span * 100.0;
	double net_per_frame = 0;
	if (n > 0)
	{
		cpu_per_frame = (g.cpu_end - g.cpu_start) * 1000.0 / (double)n;
		net_per_frame = ((g.cpu_end - g.cpu_start) - (g.overhead_end - g.overhead_start)) * 1000.0 / (double)n;
	}
	qsort(ia, nia, sizeof(double), cmp_d);
	qsort(lat, nlat, sizeof(double), cmp_d);
	qsort(g.in_lat, g.n_in_lat, sizeof(double), cmp_d);
	qsort(g.key_lat, g.n_key_lat, sizeof(double), cmp_d);
	const double frames_seen = (n > 1) ? (double)(g.recs[b - 1].f - g.recs[a].f + 1) : 0;
	const double drop_pct = frames_seen > 0 ? 100.0 * (double)drops / frames_seen : 0;

	printf("RESULT connect_ms=%.1f first_frame_ms=%.1f first_valid_ms=%.1f reconnects=%d\n",
	       g.t_connected ? (g.t_connected - g.t0) / 1000.0 : -1,
	       g.t_first_frame ? (g.t_first_frame - g.t0) / 1000.0 : -1,
	       g.t_first_valid ? (g.t_first_valid - g.t0) / 1000.0 : -1, g.reconnects);
	printf("RESULT window_s=%.2f frames=%zu fps=%.2f server_rendered_fps=%.2f drops=%llu drop_pct=%.2f "
	       "dup_callbacks=%llu reorders=%llu invalid=%llu callbacks=%llu\n",
	       span, n, fps, rfps, (unsigned long long)drops, drop_pct,
	       (unsigned long long)g.dup_callbacks, (unsigned long long)g.reorders,
	       (unsigned long long)g.invalid, (unsigned long long)(g.cb_end - g.cb_start));
	printf("RESULT interarrival_ms p50=%.2f p95=%.2f p99=%.2f max=%.2f\n", pct(ia, nia, 50),
	       pct(ia, nia, 95), pct(ia, nia, 99), nia ? ia[nia - 1] : 0);
	printf("RESULT latency_ms p50=%.2f p95=%.2f p99=%.2f max=%.2f\n", pct(lat, nlat, 50),
	       pct(lat, nlat, 95), pct(lat, nlat, 99), nlat ? lat[nlat - 1] : 0);
	printf("RESULT cpu_pct=%.1f cpu_ms_per_frame=%.3f engine_cpu_ms_per_frame=%.3f (bench callback overhead excluded)\n",
	       cpu_pct, cpu_per_frame, net_per_frame);
	if (input_probe)
		printf("RESULT input_pointer_ms n=%zu p50=%.2f p95=%.2f max=%.2f key_ms n=%zu p50=%.2f "
		       "p95=%.2f lost=%d\n",
		       g.n_in_lat, pct(g.in_lat, g.n_in_lat, 50), pct(g.in_lat, g.n_in_lat, 95),
		       g.n_in_lat ? g.in_lat[g.n_in_lat - 1] : 0, g.n_key_lat,
		       pct(g.key_lat, g.n_key_lat, 50), pct(g.key_lat, g.n_key_lat, 95), g.in_lost);
	if (RW)
		printf("RESULT resize_to=%ux%u desktop_ms=%.1f first_frame_ms=%.1f\n", g.rs_w, g.rs_h,
		       g.t_resize_desktop ? (g.t_resize_desktop - g.t_resize_sent) / 1000.0 : -1,
		       g.t_resize_first ? (g.t_resize_first - g.t_resize_sent) / 1000.0 : -1);

	double patch_err[8] = { 0 };
	double patch_got[8][3] = { { 0 } };
	double mirror_diff = -1;
	double patch_max = -1, stripes = -1, checker = -1, stripes_err = 0, checker_err = 0;
	if (g.snap && g.snap_w >= 1024)
	{
		patch_max = 0;
		for (int p = 0; p < 8; p++)
		{
			double sr = 0, sg = 0, sb = 0;
			int cnt = 0;
			for (uint32_t y = 112 + 16; y < 112 + 48; y++)
				for (uint32_t x = (uint32_t)p * 64 + 16; x < (uint32_t)p * 64 + 48; x++)
				{
					int r, gg, bb;
					px_rgb(g.snap, g.snap_stride, x, y, &r, &gg, &bb);
					sr += r, sg += gg, sb += bb, cnt++;
				}
			sr /= cnt, sg /= cnt, sb /= cnt;
			patch_got[p][0] = sr, patch_got[p][1] = sg, patch_got[p][2] = sb;
			double e = fabs(sr - patches[p][0]);
			e = fmax(e, fabs(sg - patches[p][1]));
			e = fmax(e, fabs(sb - patches[p][2]));
			patch_err[p] = e;
			patch_max = fmax(patch_max, e);
			printf("PATCH %d expected=%d,%d,%d got=%.1f,%.1f,%.1f maxdiff=%.1f\n", p, patches[p][0],
			       patches[p][1], patches[p][2], sr, sg, sb, e);
		}
		stripes = chroma_score(g.snap, g.snap_stride, 0, 48, &stripes_err);
		checker = chroma_score(g.snap, g.snap_stride, 1, 48, &checker_err);
		printf("RESULT patch_maxdiff=%.1f chroma_stripes_ok=%.3f (mean err %.1f) "
		       "chroma_checker_ok=%.3f (mean err %.1f)\n",
		       patch_max, stripes, stripes_err, checker, checker_err);
		if (g.snap_mirror)
		{
			size_t diff = 0;
			for (uint32_t y = 0; y < g.snap_h; y++)
				for (uint32_t x = 0; x < g.snap_w; x++)
				{
					const size_t o = (size_t)y * g.snap_stride + (size_t)x * 4;
					if (memcmp(g.snap + o, g.snap_mirror + o, 3) != 0)
						diff++;
				}
			printf("RESULT dirty_rect_mirror_diff_pixels=%zu\n", diff);
			mirror_diff = (double)diff;
		}
		if (png)
		{
			printf("%s %s\n", write_png(png, g.snap, g.snap_w, g.snap_h, g.snap_stride) ? "wrote" : "failed to write", png);
			if (g.snap_mirror && mirror_diff > 0)
			{
				char mp[1024];
				snprintf(mp, sizeof(mp), "%s.mirror.png", png);
				printf("%s %s\n", write_png(mp, g.snap_mirror, g.snap_w, g.snap_h, g.snap_stride) ? "wrote" : "failed to write", mp);
			}
		}
	}
	printf("RESULT disconnect=\"%s\"\n", g.disconnect);
	printf("STATS have=%d transport=\"%s\" graphics=\"%s\" gfx=%d caps=0x%08x hw=%d/%d %ux%u "
	       "rtt=%u bw=%u bytes_in=%llu udp_in=%llu (known=%d) frames_decoded=%llu security=\"%s\"\n",
	       have_stats, st.transport, st.graphics, st.graphics_pipeline, st.gfx_caps_version,
	       st.hardware_decode, st.hardware_decode_known, st.desktop_width, st.desktop_height,
	       st.rtt_ms, st.bandwidth_kbps, (unsigned long long)st.bytes_in,
	       (unsigned long long)st.udp_bytes_in, st.udp_bytes_known,
	       (unsigned long long)st.frames_decoded, st.security);
	if (json)
	{
		FILE* f = fopen(json, "w");
		if (f)
		{
			fprintf(f,
			        "{\"connect_ms\":%.1f,\"first_valid_ms\":%.1f,\"reconnects\":%d,\"window_s\":%.2f,"
			        "\"frames\":%zu,\"fps\":%.2f,\"server_rendered_fps\":%.2f,\"drops\":%llu,"
			        "\"drop_pct\":%.2f,\"dup_callbacks\":%llu,\"reorders\":%llu,\"invalid\":%llu,"
			        "\"ia_p50\":%.2f,\"ia_p95\":%.2f,\"ia_p99\":%.2f,\"ia_max\":%.2f,"
			        "\"lat_p50\":%.2f,\"lat_p95\":%.2f,\"lat_p99\":%.2f,\"lat_max\":%.2f,"
			        "\"cpu_pct\":%.1f,\"cpu_ms_per_frame\":%.3f,\"engine_cpu_ms_per_frame\":%.3f,"
			        "\"in_n\":%zu,\"in_p50\":%.2f,\"in_p95\":%.2f,\"key_n\":%zu,\"key_p50\":%.2f,\"in_lost\":%d,"
			        "\"resize_desktop_ms\":%.1f,\"resize_first_ms\":%.1f,"
			        "\"mirror_diff\":%.0f,\"patch_maxdiff\":%.1f,\"chroma_stripes_ok\":%.3f,\"chroma_checker_ok\":%.3f,"
			        "\"patches\":[[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f],"
			        "[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f],[%.1f,%.1f,%.1f]],"
			        "\"stripes_err\":%.1f,\"checker_err\":%.1f,"
			        "\"dirty_mpx_per_callback\":%.4f,"
			        "\"first_frame_ms\":%.1f,\"st_transport\":\"%s\",\"st_graphics\":\"%s\","
			        "\"st_hw_decode\":%d,\"st_caps\":%u,\"st_bytes_in\":%llu,\"st_udp_in\":%llu,"
			        "\"st_udp_known\":%d,\"st_rtt_ms\":%u,\"st_frames_decoded\":%llu,"
			        "\"disconnect\":\"%s\"}\n",
			        g.t_connected ? (g.t_connected - g.t0) / 1000.0 : -1,
			        g.t_first_valid ? (g.t_first_valid - g.t0) / 1000.0 : -1, g.reconnects, span, n,
			        fps, rfps, (unsigned long long)drops, drop_pct, (unsigned long long)g.dup_callbacks,
			        (unsigned long long)g.reorders, (unsigned long long)g.invalid, pct(ia, nia, 50),
			        pct(ia, nia, 95), pct(ia, nia, 99), nia ? ia[nia - 1] : 0, pct(lat, nlat, 50),
			        pct(lat, nlat, 95), pct(lat, nlat, 99), nlat ? lat[nlat - 1] : 0, cpu_pct,
			        cpu_per_frame, net_per_frame, g.n_in_lat, pct(g.in_lat, g.n_in_lat, 50),
			        pct(g.in_lat, g.n_in_lat, 95), g.n_key_lat, pct(g.key_lat, g.n_key_lat, 50),
			        g.in_lost, g.t_resize_desktop ? (g.t_resize_desktop - g.t_resize_sent) / 1000.0 : -1,
			        g.t_resize_first ? (g.t_resize_first - g.t_resize_sent) / 1000.0 : -1, mirror_diff, patch_max,
			        stripes, checker, patch_got[0][0], patch_got[0][1], patch_got[0][2],
			        patch_got[1][0], patch_got[1][1], patch_got[1][2], patch_got[2][0], patch_got[2][1],
			        patch_got[2][2], patch_got[3][0], patch_got[3][1], patch_got[3][2], patch_got[4][0],
			        patch_got[4][1], patch_got[4][2], patch_got[5][0], patch_got[5][1], patch_got[5][2],
			        patch_got[6][0], patch_got[6][1], patch_got[6][2], patch_got[7][0], patch_got[7][1],
			        patch_got[7][2], stripes_err, checker_err,
			        (g.cb_end > g.cb_start) ? (double)(g.dirty_end - g.dirty_start) / 1e6 / (double)(g.cb_end - g.cb_start) : 0.0,
			        g.t_first_frame ? (g.t_first_frame - g.t0) / 1000.0 : -1, st.transport,
			        st.graphics, st.hardware_decode_known ? (int)st.hardware_decode : -1,
			        st.gfx_caps_version, (unsigned long long)st.bytes_in,
			        (unsigned long long)st.udp_bytes_in, st.udp_bytes_known, st.rtt_ms,
			        (unsigned long long)st.frames_decoded, g.disconnect);
			fclose(f);
		}
	}
	if (g.timeline)
		fclose(g.timeline);
	pthread_mutex_unlock(&g.lock);
	return (n > 0) ? 0 : 1;
}
