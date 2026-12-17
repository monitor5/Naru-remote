/* decbench: client-side H.264 decode cost and output equivalence for Naru's engine.
 *
 *   decbench gen DIR W H FRAMES     encode full-motion AVC420 / AVC444v1 / AVC444v2 streams with
 *                                   FreeRDP's own encoder (VideoToolbox), every frame changes
 *   decbench dec DIR W H MODE REP   decode them through avc420_decompress / avc444_decompress
 *                                   (exactly what gdi/gfx.c calls) into a BGRX surface; MODE 0 =
 *                                   one full-frame rect, 1 = several odd-sized rects (different
 *                                   for the auxiliary view); prints one FNV hash per frame (first
 *                                   repetition) and the per-frame wall / process-CPU cost.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>
#include <unistd.h>

#include <winpr/wtypes.h>
#include <freerdp/codec/color.h>
#include <freerdp/codec/h264.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/primitives.h>

static double now_ms(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

static double cpu_ms(void)
{
	struct rusage ru;
	getrusage(RUSAGE_SELF, &ru);
	return (ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1e3 +
	       (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e3;
}

static void gen_frame(BYTE* p, UINT32 w, UINT32 h, UINT32 t)
{
	for (UINT32 y = 0; y < h; y++)
		for (UINT32 x = 0; x < w; x++)
		{
			BYTE* q = &p[(1ull * y * w + x) * 4];
			const UINT32 xx = x + 7 * t, yy = y + 3 * t;
			q[2] = (BYTE)((xx * 255) / (w + 64) + ((yy / 32) & 1) * 40);
			q[1] = (BYTE)((yy * 255) / (h + 64));
			q[0] = (BYTE)(((xx ^ yy) & 0x3F) * 3);
			q[3] = 0xFF;
			/* 1-px chroma stripes band */
			if ((y > h / 2) && (y < h / 2 + 40))
			{
				q[2] = (x & 1) ? 0 : 255;
				q[1] = 0;
				q[0] = (x & 1) ? 255 : 0;
			}
		}
}

static UINT64 fnv(const BYTE* d, size_t n)
{
	UINT64 h = 1469598103934665603ull;
	for (size_t i = 0; i < n; i++)
	{
		h ^= d[i];
		h *= 1099511628211ull;
	}
	return h;
}

static void wr(FILE* f, const void* d, size_t n)
{
	if (fwrite(d, 1, n, f) != n)
		exit(3);
}

static void gen(const char* dir, UINT32 w, UINT32 h, UINT32 frames)
{
	char path[1024];
	BYTE* src = malloc(4ull * w * h);
	const RECTANGLE_16 rect = { 0, 0, (UINT16)w, (UINT16)h };
	for (int kind = 0; kind < 3; kind++)
	{
		H264_CONTEXT* enc = h264_context_new(TRUE);
		if (!enc || !h264_context_reset(enc, w, h))
			exit(1);
		(void)h264_context_set_option(enc, H264_CONTEXT_OPTION_BITRATE, 20000000);
		(void)h264_context_set_option(enc, H264_CONTEXT_OPTION_FRAMERATE, 60);
		snprintf(path, sizeof(path), "%s/%s_%ux%u.bin", dir,
		         kind == 0 ? "avc420" : (kind == 1 ? "avc444v1" : "avc444v2"), w, h);
		FILE* f = fopen(path, "wb");
		wr(f, &w, 4);
		wr(f, &h, 4);
		for (UINT32 i = 0; i < frames; i++)
		{
			gen_frame(src, w, h, i);
			if (kind == 0)
			{
				BYTE* d = NULL;
				UINT32 n = 0;
				RDPGFX_H264_METABLOCK m = { 0 };
				const INT32 rc =
				    avc420_compress(enc, src, PIXEL_FORMAT_BGRX32, w * 4, w, h, &rect, &d, &n, &m);
				if (rc < 0)
					exit(4);
				if (rc == 0)
					n = 0;
				wr(f, &n, 4);
				if (n)
					wr(f, d, n);
				free_h264_metablock(&m);
			}
			else
			{
				BYTE op = 0;
				BYTE *d1 = NULL, *d2 = NULL;
				UINT32 n1 = 0, n2 = 0;
				RDPGFX_H264_METABLOCK m1 = { 0 }, m2 = { 0 };
				const INT32 rc = avc444_compress(enc, src, PIXEL_FORMAT_BGRX32, w * 4, w, h,
				                                 (BYTE)kind, &rect, &op, &d1, &n1, &d2, &n2, &m1, &m2);
				if (rc < 0)
					exit(5);
				if (rc == 0)
					n1 = n2 = 0;
				if (op == 2)
					n1 = 0;
				if (op == 1)
					n2 = 0;
				const UINT32 o = op;
				wr(f, &o, 4);
				wr(f, &n1, 4);
				if (n1)
					wr(f, d1, n1);
				wr(f, &n2, 4);
				if (n2)
					wr(f, d2, n2);
				free_h264_metablock(&m1);
				free_h264_metablock(&m2);
			}
		}
		fclose(f);
		h264_context_free(enc);
	}
	free(src);
	printf("written %ux%u x %u frames to %s\n", w, h, frames, dir);
}

typedef struct
{
	UINT32 op, n1, n2;
	BYTE *d1, *d2;
} AU;

static int cmpd(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return x < y ? -1 : x > y;
}

/* several non-overlapping, odd-sized rects covering most of the frame */
static UINT32 rects_for(UINT32 w, UINT32 h, int aux, RECTANGLE_16* r)
{
	if (!aux)
	{
		const UINT16 a = (UINT16)(w / 3 + 1), b = (UINT16)(h / 2 - 7), c = (UINT16)(h - 3);
		r[0] = (RECTANGLE_16){ 0, 0, a, b };
		r[1] = (RECTANGLE_16){ a, 1, (UINT16)(w - 5), b };
		r[2] = (RECTANGLE_16){ 3, b, (UINT16)(w - 1), c };
		return 3;
	}
	const UINT16 a = (UINT16)(w / 2 + 3), b = (UINT16)(h / 3 + 5);
	r[0] = (RECTANGLE_16){ 1, 2, a, (UINT16)h };
	r[1] = (RECTANGLE_16){ a, 0, (UINT16)w, b };
	r[2] = (RECTANGLE_16){ (UINT16)(a + 16), (UINT16)(b + 33), (UINT16)(w - 2), (UINT16)(h - 1) };
	return 3;
}

static void dec(const char* dir, UINT32 w, UINT32 h, int mode, int rep)
{
	char path[1024];
	const char* names[] = { "avc420", "avc444v1", "avc444v2" };
	for (int k = 0; k < 3; k++)
	{
		snprintf(path, sizeof(path), "%s/%s_%ux%u.bin", dir, names[k], w, h);
		FILE* f = fopen(path, "rb");
		if (!f)
		{
			printf("missing %s\n", path);
			exit(2);
		}
		UINT32 fw = 0, fh = 0;
		fread(&fw, 4, 1, f);
		fread(&fh, 4, 1, f);
		AU* aus = calloc(10000, sizeof(AU));
		UINT32 n = 0;
		for (;; n++)
		{
			if (k == 0)
			{
				if (fread(&aus[n].n1, 4, 1, f) != 1)
					break;
				aus[n].d1 = malloc(aus[n].n1 + 1);
				fread(aus[n].d1, 1, aus[n].n1, f);
			}
			else
			{
				if (fread(&aus[n].op, 4, 1, f) != 1)
					break;
				fread(&aus[n].n1, 4, 1, f);
				aus[n].d1 = malloc(aus[n].n1 + 1);
				fread(aus[n].d1, 1, aus[n].n1, f);
				fread(&aus[n].n2, 4, 1, f);
				aus[n].d2 = malloc(aus[n].n2 + 1);
				fread(aus[n].d2, 1, aus[n].n2, f);
			}
		}
		fclose(f);

		static RECTANGLE_16 mr[20000], ar[20000];
		UINT32 nm = 1, na = 1;
		mr[0] = ar[0] = (RECTANGLE_16){ 0, 0, (UINT16)w, (UINT16)h };
		if (mode == 1)
		{
			nm = rects_for(w, h, 0, mr);
			na = rects_for(w, h, 1, ar);
		}
		if (mode == 2)
		{
			/* a server's tile grid: 64x64 tiles (main), 48x40 tiles (aux), partial at the edges */
			nm = na = 0;
			for (UINT32 y = 0; y < h; y += 64)
				for (UINT32 x = 0; x < w; x += 64)
					mr[nm++] = (RECTANGLE_16){ (UINT16)x, (UINT16)y, (UINT16)MIN(w, x + 64),
						                       (UINT16)MIN(h, y + 64) };
			for (UINT32 y = 0; y < h; y += 40)
				for (UINT32 x = 0; x < w; x += 48)
					ar[na++] = (RECTANGLE_16){ (UINT16)x, (UINT16)y, (UINT16)MIN(w, x + 48),
						                       (UINT16)MIN(h, y + 40) };
		}
		/* gdi/gfx.c surface layout: 16-aligned width/height, scanline + 64 */
		const UINT32 sw = (w + 15) & ~15u, sh = (h + 15) & ~15u;
		const UINT32 stride = sw * 4 + 64;
		BYTE* dst = calloc(stride, sh + 4);
		double* t = calloc((size_t)n * rep, sizeof(double));
		UINT64 total = 0;
		double cpu0 = 0, wall0 = 0;
		printf("%s %ux%u mode %d:", names[k], w, h, mode);
		for (int r = 0; r < rep; r++)
		{
			H264_CONTEXT* ctx = h264_context_new(FALSE);
			if (!ctx || !h264_context_reset(ctx, w, h))
				exit(1);
			memset(dst, 0xFF, (size_t)stride * (sh + 4));
			if (r == 1)
			{
				cpu0 = cpu_ms();
				wall0 = now_ms();
			}
			for (UINT32 i = 0; i < n; i++)
			{
				const double t0 = now_ms();
				INT32 rc;
				if (k == 0)
					rc = avc420_decompress(ctx, aus[i].d1, aus[i].n1, dst, PIXEL_FORMAT_BGRX32,
					                       stride, sw, sh, mr, nm);
				else
					rc = avc444_decompress(ctx, (BYTE)aus[i].op, mr, nm,
					                       aus[i].n1 ? aus[i].d1 : NULL, aus[i].n1, ar, na,
					                       aus[i].n2 ? aus[i].d2 : NULL, aus[i].n2, dst,
					                       PIXEL_FORMAT_BGRX32, stride, sw, sh,
					                       k == 1 ? RDPGFX_CODECID_AVC444 : RDPGFX_CODECID_AVC444v2);
				t[(size_t)r * n + i] = now_ms() - t0;
				if (getenv("DECBENCH_PACE_MS"))
					usleep((useconds_t)(atof(getenv("DECBENCH_PACE_MS")) * 1000));
				if (rc < 0)
					printf(" [rc %d at %u]", rc, i);
				/* at most DECBENCH_DUMP_FRAMES (default 8) frames: a 4K frame is 33 MB */
				if (r == 0 && getenv("DECBENCH_DUMP") &&
				    i < (UINT32)(getenv("DECBENCH_DUMP_FRAMES") ? atoi(getenv("DECBENCH_DUMP_FRAMES"))
				                                                 : 8))
				{
					char dp[1200];
					snprintf(dp, sizeof(dp), "%s/%s_%u.raw", getenv("DECBENCH_DUMP"), names[k], i);
					FILE* df = fopen(dp, "wb");
					if (df)
					{
						fwrite(dst, 1, (size_t)stride * sh, df);
						fclose(df);
					}
				}
				if (r == 0)
				{
					const UINT64 hv = fnv(dst, (size_t)stride * sh);
					total ^= hv + i;
					if (i < 4 || i == n - 1)
						printf(" %016llx", (unsigned long long)hv);
				}
			}
			h264_context_free(ctx);
		}
		const double cpu = cpu_ms() - cpu0, wall = now_ms() - wall0;
		const size_t m = (size_t)n * (rep - 1);
		qsort(t + n, m, sizeof(double), cmpd);
		printf("\n  all-frames-hash %016llx | %u frames x %d reps: wall p50 %.2f p95 %.2f ms/frame, "
		       "process CPU %.2f ms/frame, wall mean %.2f ms/frame\n",
		       (unsigned long long)total, n, rep - 1, t[n + m / 2], t[n + (m * 95) / 100],
		       cpu / (double)m, wall / (double)m);
		free(t);
		free(dst);
		for (UINT32 i = 0; i < n; i++)
		{
			free(aus[i].d1);
			free(aus[i].d2);
		}
		free(aus);
	}
}

/* formula: FreeRDP's YUV->RGB (the arithmetic the CPU path and the Metal kernels share) against
 * the ideal full-range BT.709 matrix, over every Y'CbCr triple (16.7 M). Prints the max per-channel
 * difference and the share of exact matches, for the optimized (NEON) and the generic primitives,
 * and whether the two agree bit for bit. Exit status 1 if the max difference exceeds 1 level. */
static int formula(void)
{
	const UINT32 W = 4096, H = 4096;
	BYTE* p[3] = { malloc((size_t)W * H), malloc((size_t)W * H), malloc((size_t)W * H) };
	BYTE* out[2] = { malloc((size_t)W * H * 4), malloc((size_t)W * H * 4) };
	for (UINT32 i = 0; i < W * H; i++)
	{
		p[0][i] = (BYTE)(i & 0xFF);
		p[1][i] = (BYTE)((i >> 8) & 0xFF);
		p[2][i] = (BYTE)((i >> 16) & 0xFF);
	}
	const BYTE* src[3] = { p[0], p[1], p[2] };
	const UINT32 steps[3] = { W, W, W };
	const prim_size_t roi = { W, H };
	primitives_t* prims[2] = { primitives_get(), primitives_get_generic() };
	int bad = 0;
	for (int k = 0; k < 2; k++)
	{
		if (prims[k]->I444ToRGB_8u(src, steps, out[k], W * 4, PIXEL_FORMAT_BGRX32, &roi) != 0)
		{
			printf("formula: primitive %d failed\n", k);
			return 2;
		}
		int maxd[3] = { 0, 0, 0 };
		UINT64 exact = 0;
		for (UINT32 i = 0; i < W * H; i++)
		{
			const double Y = p[0][i], U = p[1][i] - 128.0, V = p[2][i] - 128.0;
			const double ref[3] = { Y + 1.8556 * U, Y - 0.187324 * U - 0.468124 * V,
				                    Y + 1.5748 * V }; /* B, G, R */
			int same = 1;
			for (int c = 0; c < 3; c++)
			{
				double r = ref[c] < 0 ? 0 : (ref[c] > 255 ? 255 : ref[c]);
				const int d = abs((int)out[k][4ull * i + c] - (int)(r + 0.5));
				if (d > maxd[c])
					maxd[c] = d;
				if (d)
					same = 0;
			}
			exact += (UINT64)same;
		}
		printf("formula %s: max |diff| vs ideal full-range BT.709  B %d  G %d  R %d levels, exact "
		       "%.2f %%\n",
		       k == 0 ? "optimized" : "generic", maxd[0], maxd[1], maxd[2],
		       100.0 * (double)exact / (double)(W * H));
		if (maxd[0] > 1 || maxd[1] > 1 || maxd[2] > 1)
			bad = 1;
	}
	const int agree = memcmp(out[0], out[1], (size_t)W * H * 4) == 0;
	printf("formula optimized == generic: %s\n", agree ? "bit-exact" : "DIFFERENT");
	return bad || !agree;
}

int main(int argc, char** argv)
{
	if (argc >= 2 && !strcmp(argv[1], "formula"))
		return formula();
	if (argc >= 6 && !strcmp(argv[1], "gen"))
		gen(argv[2], (UINT32)atoi(argv[3]), (UINT32)atoi(argv[4]), (UINT32)atoi(argv[5]));
	else if (argc >= 7 && !strcmp(argv[1], "dec"))
		dec(argv[2], (UINT32)atoi(argv[3]), (UINT32)atoi(argv[4]), atoi(argv[5]), atoi(argv[6]));
	else
		return 2;
	return 0;
}
