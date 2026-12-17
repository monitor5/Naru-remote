/* tilebench: client-side Progressive / RemoteFX decode cost and output equivalence (patch 0014).
 *
 *   tilebench gen DIR W H FRAMES        encode a full-motion pattern with FreeRDP's own encoders:
 *                                       DIR/prog.bin (progressive_compress, every tile changes),
 *                                       DIR/rfx.bin (rfx_compose_message, one full-frame rect),
 *                                       DIR/progsmall.bin / rfxsmall.bin (desktop-like: 3 small
 *                                       changed areas per frame).
 *   tilebench dec DIR W H KIND REP [st] decode DIR/KIND.bin through progressive_decompress /
 *                                       rfx_process_message (what gdi/gfx.c calls) into a BGRX
 *                                       surface; prints one FNV hash per frame (first repetition)
 *                                       and the per-frame wall / process-CPU cost. "st" = context
 *                                       created with THREADING_FLAGS_DISABLE_THREADS.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>

#include <winpr/wtypes.h>
#include <winpr/stream.h>
#include <freerdp/settings_types.h>
#include <freerdp/codec/color.h>
#include <freerdp/codec/region.h>
#include <freerdp/codec/rfx.h>
#include <freerdp/codec/progressive.h>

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
			if (((x / 9 + y / 13 + t) % 11) == 0) /* text-like high-frequency speckle */
			{
				q[0] ^= 0xFF;
				q[1] ^= 0xFF;
				q[2] ^= 0xFF;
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

/* small: 3 changed areas per frame (a caret-sized one, a text line, a 300x200 window part) */
static UINT32 small_rects(UINT32 w, UINT32 h, UINT32 t, RECTANGLE_16* r)
{
	const UINT16 a = (UINT16)((t * 37) % (w - 400));
	const UINT16 b = (UINT16)((t * 23) % (h - 300));
	r[0] = (RECTANGLE_16){ a, b, (UINT16)(a + 2), (UINT16)(b + 18) };
	r[1] = (RECTANGLE_16){ 40, (UINT16)(b + 30), (UINT16)(40 + 700 < w ? 740 : w), (UINT16)(b + 48) };
	r[2] = (RECTANGLE_16){ (UINT16)(a + 50), (UINT16)(b + 60), (UINT16)(a + 350), (UINT16)(b + 260) };
	return 3;
}

static int gen(const char* dir, UINT32 w, UINT32 h, UINT32 frames)
{
	char path[1024];
	BYTE* src = calloc(1, 4ull * w * h);
	for (int small = 0; small < 2; small++)
	{
		/* progressive */
		PROGRESSIVE_CONTEXT* pc = progressive_context_new(TRUE);
		snprintf(path, sizeof(path), "%s/prog%s.bin", dir, small ? "small" : "");
		FILE* f = fopen(path, "wb");
		if (!pc || !f)
			return 2;
		for (UINT32 t = 0; t < frames; t++)
		{
			gen_frame(src, w, h, t);
			REGION16 inv;
			region16_init(&inv);
			if (small && t > 0)
			{
				RECTANGLE_16 r[3];
				const UINT32 n = small_rects(w, h, t, r);
				for (UINT32 i = 0; i < n; i++)
					(void)region16_union_rect(&inv, &inv, &r[i]);
			}
			else
			{
				const RECTANGLE_16 full = { 0, 0, (UINT16)w, (UINT16)h };
				(void)region16_union_rect(&inv, &inv, &full);
			}
			BYTE* out = NULL;
			UINT32 outSize = 0;
			const int rc = progressive_compress(pc, src, 4 * w * h, PIXEL_FORMAT_BGRX32, w, h,
			                                    4 * w, &inv, &out, &outSize);
			region16_uninit(&inv);
			if (rc < 0)
			{
				fprintf(stderr, "progressive_compress %d\n", rc);
				return 2;
			}
			wr(f, &outSize, 4);
			wr(f, out, outSize);
		}
		fclose(f);
		progressive_context_free(pc);

		/* RemoteFX */
		RFX_CONTEXT* rc = rfx_context_new(TRUE);
		snprintf(path, sizeof(path), "%s/rfx%s.bin", dir, small ? "small" : "");
		f = fopen(path, "wb");
		if (!rc || !f || !rfx_context_reset(rc, w, h))
			return 2;
		rfx_context_set_pixel_format(rc, PIXEL_FORMAT_BGRX32);
		wStream* s = Stream_New(NULL, 4ull * w * h);
		for (UINT32 t = 0; t < frames; t++)
		{
			gen_frame(src, w, h, t);
			RFX_RECT rr[3];
			size_t n = 1;
			if (small && t > 0)
			{
				RECTANGLE_16 r[3];
				n = small_rects(w, h, t, r);
				for (size_t i = 0; i < n; i++)
					rr[i] = (RFX_RECT){ r[i].left, r[i].top, (UINT16)(r[i].right - r[i].left),
						                (UINT16)(r[i].bottom - r[i].top) };
			}
			else
				rr[0] = (RFX_RECT){ 0, 0, (UINT16)w, (UINT16)h };
			Stream_SetPosition(s, 0);
			if (!rfx_compose_message(rc, s, rr, n, src, w, h, 4 * w))
			{
				fprintf(stderr, "rfx_compose_message failed\n");
				return 2;
			}
			const UINT32 len = (UINT32)Stream_GetPosition(s);
			wr(f, &len, 4);
			wr(f, Stream_Buffer(s), len);
		}
		Stream_Free(s, TRUE);
		fclose(f);
		rfx_context_free(rc);
	}
	free(src);
	return 0;
}

static int cmpd(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return (x > y) - (x < y);
}

static int dec(const char* dir, UINT32 w, UINT32 h, const char* kind, int rep, BOOL st)
{
	char path[1024];
	snprintf(path, sizeof(path), "%s/%s.bin", dir, kind);
	FILE* f = fopen(path, "rb");
	if (!f)
		return 2;
	fseek(f, 0, SEEK_END);
	const long sz = ftell(f);
	fseek(f, 0, SEEK_SET);
	BYTE* all = malloc((size_t)sz);
	if (fread(all, 1, (size_t)sz, f) != (size_t)sz)
		return 2;
	fclose(f);
	const BOOL prog = (strncmp(kind, "prog", 4) == 0);
	const UINT32 flags = st ? THREADING_FLAGS_DISABLE_THREADS : 0;
	const UINT32 stride = 4 * w;
	BYTE* dst = calloc(1, 1ull * stride * h);

	size_t nframes = 0;
	for (long o = 0; o < sz; nframes++)
		o += 4 + *(UINT32*)(all + o);
	double* wall = calloc(nframes * (size_t)rep, sizeof(double));
	double* cpu = calloc(nframes * (size_t)rep, sizeof(double));
	size_t k = 0;

	for (int r = 0; r < rep; r++)
	{
		PROGRESSIVE_CONTEXT* pc = NULL;
		RFX_CONTEXT* rc = NULL;
		if (prog)
		{
			pc = progressive_context_new_ex(FALSE, flags);
			if (!pc || progressive_create_surface_context(pc, 0, w, h) < 0)
				return 2;
		}
		else
		{
			rc = rfx_context_new_ex(FALSE, flags);
			if (!rc || !rfx_context_reset(rc, w, h))
				return 2;
			rfx_context_set_pixel_format(rc, PIXEL_FORMAT_BGRX32);
		}
		memset(dst, 0, 1ull * stride * h);
		long o = 0;
		for (UINT32 fi = 0; o < sz; fi++)
		{
			const UINT32 len = *(UINT32*)(all + o);
			const BYTE* data = all + o + 4;
			o += 4 + len;
			REGION16 inv;
			region16_init(&inv);
			const double w0 = now_ms(), c0 = cpu_ms();
			BOOL ok;
			if (prog)
				ok = progressive_decompress(pc, data, len, dst, PIXEL_FORMAT_BGRX32, stride, 0, 0,
				                            &inv, 0, fi) >= 0;
			else
				ok = rfx_process_message(rc, data, len, 0, 0, dst, PIXEL_FORMAT_BGRX32, stride, h,
				                         &inv);
			const double w1 = now_ms(), c1 = cpu_ms();
			region16_uninit(&inv);
			if (!ok)
			{
				fprintf(stderr, "decode failed frame %u\n", fi);
				return 4;
			}
			if (r == 0)
				printf("frame %u %016llx\n", fi, (unsigned long long)fnv(dst, 1ull * stride * h));
			if (fi > 0) /* frame 0 = full first frame */
			{
				wall[k] = w1 - w0;
				cpu[k] = c1 - c0;
				k++;
			}
		}
		progressive_context_free(pc);
		rfx_context_free(rc);
	}
	double wsum = 0, csum = 0;
	for (size_t i = 0; i < k; i++)
	{
		wsum += wall[i];
		csum += cpu[i];
	}
	qsort(wall, k, sizeof(double), cmpd);
	printf("RESULT %s %ux%u %s frames=%zu wall_p50=%.3f wall_mean=%.3f cpu_mean=%.3f ms\n", kind, w,
	       h, st ? "st" : "mt", k, wall[k / 2], wsum / (double)k, csum / (double)k);
	return 0;
}

int main(int argc, char** argv)
{
	if (argc >= 6 && strcmp(argv[1], "gen") == 0)
		return gen(argv[2], (UINT32)atoi(argv[3]), (UINT32)atoi(argv[4]), (UINT32)atoi(argv[5]));
	if (argc >= 7 && strcmp(argv[1], "dec") == 0)
		return dec(argv[2], (UINT32)atoi(argv[3]), (UINT32)atoi(argv[4]), argv[5], atoi(argv[6]),
		           argc > 7 && strcmp(argv[7], "st") == 0);
	fprintf(stderr, "usage: see header\n");
	return 1;
}
