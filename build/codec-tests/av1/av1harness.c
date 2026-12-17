/* AV1 decode harness (codec-verification.md): libaom encodes synthetic desktop-like frames,
 * FreeRDP's freerdp_av1_* (dav1d) decodes them exactly as gdi_SurfaceCommand_AV1 does.
 *   av1harness quality <w> <h> <444:0|1> <frames>   PSNR / colour patches / decode ms
 *   av1harness fuzz <iterations> <seed>             mutated TUs + recovery at clean key frames
 *   av1harness big                                  sequence header far larger than the surface
 * Build: mk.sh (ASan + UBSan on av1.c / av1_videotoolbox.c / this file). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <aom/aom_encoder.h>
#include <aom/aomcx.h>
#include <freerdp/codec/av1.h>
#include <freerdp/codec/color.h>

typedef struct { unsigned char* data; size_t size; int key; } TU;

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

/* 12 flat patches + gradient + 1-px coloured columns + moving bar */
static const unsigned char PATCH[12][3] = { {255,255,255},{0,0,0},{128,128,128},{255,0,0},{0,255,0},{0,0,255},
  {255,255,0},{0,255,255},{255,0,255},{64,64,64},{200,120,40},{30,90,200} };
static void make_rgb(unsigned char* rgb, int w, int h, int t)
{
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			unsigned char* p = &rgb[(y * w + x) * 3];
			p[0] = (unsigned char)(x * 255 / (w ? w : 1)); p[1] = (unsigned char)(y * 255 / (h ? h : 1)); p[2] = 160;
			if (y > h / 2 && y < h / 2 + 24) { int c = (x / 1) % 3; p[0] = c == 0 ? 255 : 0; p[1] = 0; p[2] = c == 1 ? 255 : 0; }
			int bx = (t * 8) % (w > 40 ? w - 40 : 1); if (x >= bx && x < bx + 40 && y < h / 6) { p[0] = p[1] = p[2] = 20; }
		}
	int pw = w / 8, ph = h / 8;
	for (int i = 0; i < 12; i++) {
		int ox = (i % 6) * pw + pw / 4, oy = h - (2 - i / 6) * ph - ph / 2 ;
		for (int y = oy; y < oy + ph / 2 && y < h; y++) for (int x = ox; x < ox + pw / 2 && x < w; x++) if (y >= 0) memcpy(&rgb[(y * w + x) * 3], PATCH[i], 3);
	}
}
/* full-range BT.709 (what FreeRDP's AV1 encoder and decoder assume) */
static unsigned char clip(double v) { return v < 0 ? 0 : v > 255 ? 255 : (unsigned char)lrint(v); }
static void rgb_to_yuv(const unsigned char* rgb, int w, int h, int i444, aom_image_t* img)
{
	for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
		const unsigned char* p = &rgb[(y * w + x) * 3];
		double r = p[0], g = p[1], b = p[2];
		double Y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
		img->planes[0][y * img->stride[0] + x] = clip(Y);
		if (i444) { img->planes[1][y * img->stride[1] + x] = clip((b - Y) / 1.8556 + 128); img->planes[2][y * img->stride[2] + x] = clip((r - Y) / 1.5748 + 128); }
	}
	if (!i444) for (int y = 0; y < (h + 1) / 2; y++) for (int x = 0; x < (w + 1) / 2; x++) {
		double cb = 0, cr = 0; int n = 0;
		for (int dy = 0; dy < 2; dy++) for (int dx = 0; dx < 2; dx++) { int xx = 2*x+dx, yy = 2*y+dy; if (xx >= w || yy >= h) continue;
			const unsigned char* p = &rgb[(yy * w + xx) * 3]; double Y = 0.2126*p[0]+0.7152*p[1]+0.0722*p[2]; cb += (p[2]-Y)/1.8556+128; cr += (p[0]-Y)/1.5748+128; n++; }
		img->planes[1][y * img->stride[1] + x] = clip(cb / n); img->planes[2][y * img->stride[2] + x] = clip(cr / n);
	}
}

static int encode(int w, int h, int i444, int frames, TU** out, unsigned char** rgbs)
{
	aom_codec_ctx_t ctx; aom_codec_enc_cfg_t cfg;
	if (aom_codec_enc_config_default(aom_codec_av1_cx(), &cfg, AOM_USAGE_REALTIME)) return -1;
	cfg.g_w = w; cfg.g_h = h; cfg.g_profile = i444 ? 1 : 0; cfg.rc_end_usage = AOM_Q; cfg.g_lag_in_frames = 0;
	cfg.kf_max_dist = 30; cfg.g_threads = 4;
	if (aom_codec_enc_init(&ctx, aom_codec_av1_cx(), &cfg, 0)) { fprintf(stderr, "enc init\n"); return -1; }
	aom_codec_control(&ctx, AOME_SET_CQ_LEVEL, 20); aom_codec_control(&ctx, AOME_SET_CPUUSED, 9);
	aom_codec_control(&ctx, AV1E_SET_COLOR_RANGE, AOM_CR_FULL_RANGE);
	aom_codec_control(&ctx, AV1E_SET_MATRIX_COEFFICIENTS, AOM_CICP_MC_BT_709);
	aom_image_t* img = aom_img_alloc(NULL, i444 ? AOM_IMG_FMT_I444 : AOM_IMG_FMT_I420, w, h, 32);
	TU* tus = calloc(frames, sizeof(TU)); int n = 0;
	for (int f = 0; f < frames; f++) {
		rgbs[f] = malloc((size_t)w * h * 3); make_rgb(rgbs[f], w, h, f); rgb_to_yuv(rgbs[f], w, h, i444, img);
		if (aom_codec_encode(&ctx, img, f, 1, 0)) { fprintf(stderr, "encode\n"); return -1; }
		const aom_codec_cx_pkt_t* pkt; aom_codec_iter_t it = NULL;
		while ((pkt = aom_codec_get_cx_data(&ctx, &it)))
			if (pkt->kind == AOM_CODEC_CX_FRAME_PKT) {
				tus[n].data = malloc(pkt->data.frame.sz); memcpy(tus[n].data, pkt->data.frame.buf, pkt->data.frame.sz);
				tus[n].size = pkt->data.frame.sz; tus[n].key = (pkt->data.frame.flags & AOM_FRAME_IS_KEY) != 0; n++; }
	}
	aom_img_free(img); aom_codec_destroy(&ctx); *out = tus; return n;
}

static FREERDP_AV1_CONTEXT* newdec(int w, int h)
{
	FREERDP_AV1_CONTEXT* d = freerdp_av1_context_new(FALSE);
	if (!d || !freerdp_av1_context_reset(d, w, h)) { fprintf(stderr, "decoder context failed\n"); exit(2); }
	return d;
}
static int dec(FREERDP_AV1_CONTEXT* d, const TU* t, unsigned char* dst, int w, int h)
{
	RECTANGLE_16 r = { 0, 0, (UINT16)w, (UINT16)h };
	return freerdp_av1_decompress(d, t->data, (UINT32)t->size, dst, PIXEL_FORMAT_BGRX32, w * 4, w, h, &r, 1);
}

static int quality(int w, int h, int i444, int frames)
{
	TU* tus; unsigned char** rgbs = calloc(frames, sizeof(*rgbs));
	int n = encode(w, h, i444, frames, &tus, rgbs); if (n <= 0) return 1;
	FREERDP_AV1_CONTEXT* d = newdec(w, h);
	unsigned char* dst = calloc((size_t)w * h, 4); int fails = 0; double minpsnr = 1e9, ms = 0; int worst = 0;
	for (int f = 0; f < n; f++) {
		double t0 = now_ms(); int rc = dec(d, &tus[f], dst, w, h); ms += now_ms() - t0;
		if (rc < 0) { fails++; continue; }
		double se = 0; for (int i = 0; i < w * h; i++) for (int c = 0; c < 3; c++) { double e = (double)dst[i*4+2-c] - rgbs[f][i*3+c]; se += e*e; }
		double psnr = 10 * log10(255.0*255 / (se / (w*h*3.0) + 1e-9)); if (psnr < minpsnr) minpsnr = psnr;
		int pw = w / 8, ph = h / 8;
		for (int i = 0; i < 12; i++) { int ox = (i % 6) * pw + pw / 4 + pw / 8, oy = h - (2 - i / 6) * ph - ph / 2 + ph / 8;
			if (ox < 0 || oy < 0 || ox >= w || oy >= h) continue;
			const unsigned char* p = &dst[(oy * w + ox) * 4]; for (int c = 0; c < 3; c++) { int e = abs((int)p[2-c] - PATCH[i][c]); if (e > worst) worst = e; } }
	}
	printf("quality %dx%d %s: %d TUs, %d decode failures, min PSNR %.2f dB, worst patch error %d levels, decode %.2f ms/frame\n",
	       w, h, i444 ? "4:4:4" : "4:2:0", n, fails, minpsnr, worst, ms / n);
	freerdp_av1_context_free(d);
	return fails ? 1 : 0;
}

static int fuzz(int iters, unsigned seed)
{
	int w = 320, h = 184, frames = 40; TU* tus; unsigned char* rgbs[40];
	int n = encode(w, h, 0, frames, &tus, rgbs); if (n <= 0) return 1;
	srand(seed); unsigned char* dst = calloc((size_t)w * h, 4);
	FREERDP_AV1_CONTEXT* d = newdec(w, h);
	int accepted = 0, recovered = 0, checks = 0;
	for (int it = 0; it < iters; it++) {
		const TU* src = &tus[rand() % n]; TU m; m.size = src->size; m.data = malloc(src->size + 64); memcpy(m.data, src->data, src->size);
		switch (rand() % 6) {
			case 0: for (int k = 0; k < 1 + rand() % 8; k++) m.data[rand() % m.size] ^= (unsigned char)(1 << (rand() % 8)); break;
			case 1: m.size = rand() % (m.size + 1); break;                            /* truncated */
			case 2: for (size_t k = 0; k < m.size; k++) m.data[k] = (unsigned char)rand(); break; /* junk */
			case 3: if (m.size > 2) m.data[1] = 0xff; break;                          /* lying obu_size (leb128) */
			case 4: m.size = 0; break;                                                /* zero length */
			case 5: if (m.size > 0) m.data[0] = (unsigned char)((rand() % 16) << 3 | 0x02); break; /* other OBU type */
		}
		if (dec(d, &m, dst, w, h) >= 0) accepted++;
		free(m.data);
		if (it % 50 == 49) { /* recovery: the stream from its first key frame decodes again */
			checks++; int ok = 1;
			for (int f = 0; f < 3 && f < n; f++) if (dec(d, &tus[f], dst, w, h) < 0) ok = 0;
			if (ok) recovered++;
		}
	}
	printf("fuzz %d mutated TUs: %d accepted, recovery at key frame %d/%d\n", iters, accepted, recovered, checks);
	freerdp_av1_context_free(d);
	return recovered == checks ? 0 : 1;
}

static int big(void)
{
	TU* tus; unsigned char* rgbs[1];
	int n = encode(4096, 4096, 0, 1, &tus, rgbs); if (n <= 0) return 1;
	unsigned char* dst = calloc(640 * 360, 4);
	FREERDP_AV1_CONTEXT* d = newdec(640, 360);
	const int rc = dec(d, &tus[0], dst, 640, 360);
	printf("big: 4096x4096 key frame into a 640x360 surface: rc %d (%s)\n", rc, rc < 0 ? "refused" : "decoded, output bounded to the surface");
	freerdp_av1_context_free(d);
	return 0;
}

int main(int argc, char** argv)
{
	if (argc >= 6 && !strcmp(argv[1], "quality")) return quality(atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), atoi(argv[5]));
	if (argc >= 4 && !strcmp(argv[1], "fuzz")) return fuzz(atoi(argv[2]), (unsigned)atoi(argv[3]));
	if (argc >= 2 && !strcmp(argv[1], "big")) return big();
	fprintf(stderr, "usage: see header\n"); return 2;
}
