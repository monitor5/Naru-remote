/*
 * Naru patch 0009 (colour metadata, HDR -> SDR) tests. Test-only; not part of the app.
 * Streams are made here with VideoToolbox (HEVC Main / Main10 / Main 4:4:4) and decoded through
 * FreeRDP's real entry points (freerdp_hevc_context_new / _reset / _decompress, as
 * gdi_SurfaceCommand_HEVC calls them). The post-decode path (GPU or CPU) is chosen with
 * FREERDP_H264_METAL=1|0 in the environment.
 *
 *   colourtest sdrhash W H        8-bit HEVC variants (Windows-like): per-stream output hash
 *                                 (A/B against another engine: must be identical) + colour info
 *   colourtest hdr W H            HDR / wide-gamut suite: accuracy against an independent float64
 *                                 reference, CIEDE2000 at patch centres, banding with and without
 *                                 dither, the HDR-plane output (h264_context_convert_hdr)
 *   colourtest render W H         offscreen HDR composite (renderer spec, hdr.md 3.3) vs reference
 *   colourtest cost W H N         decode + post-decode cost per frame: SDR 8-bit vs PQ 10-bit
 *   colourtest edge W H           odd rectangles through the HDR paths, HDR plane clipping (ASan)
 *   colourtest facade W H         (built with NARU_FACADE_TEST + naru_colour.c) the facade's colour
 *                                 info and HDR plane with a fake RDPGFX surface
 *   colourtest leak N             N create/decode/free cycles of every stream kind (for `leaks`)
 *
 * Build: run.sh (links against a FreeRDP xcframework or a build dir).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <freerdp/codec/hevc.h>
#include <freerdp/codec/h264.h>
#include <freerdp/codec/color.h>
#if defined(NARU_FACADE_TEST)
#include <freerdp/gdi/gfx.h>
#include "naru_colour.h"
#endif

#if defined(H264_COLOUR_VALID)
#define HAVE_COLOUR 1
#else
#define HAVE_COLOUR 0
#endif

static int g_fail = 0;
#define CHECK(c, ...)                   \
	do                                  \
	{                                   \
		if (!(c))                       \
		{                               \
			printf("FAIL: " __VA_ARGS__); \
			printf("\n");               \
			g_fail++;                   \
		}                               \
	} while (0)

static double now_ms(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

/* ------------------------------------------------------------------------------------------ */
/* reference colour maths, double precision, written independently of h264_colour.c           */
/* ------------------------------------------------------------------------------------------ */

static double pq_eotf(double e) /* signal -> nits */
{
	const double m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096,
	             c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32;
	const double p = pow(fmax(e, 0), 1 / m2);
	return 10000 * pow(fmax(p - c1, 0) / (c2 - c3 * p), 1 / m1);
}

static double pq_oetf(double nits) /* nits -> signal */
{
	const double m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096,
	             c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32;
	const double y = pow(fmin(fmax(nits / 10000, 0), 1), m1);
	return pow((c1 + c2 * y) / (1 + c3 * y), m2);
}

static const double hlg_a = 0.17883277, hlg_b = 0.28466892, hlg_c = 0.55991073;
static double hlg_oetf(double e)
{
	return e <= 1.0 / 12 ? sqrt(3 * e) : hlg_a * log(12 * e - hlg_b) + hlg_c;
}
static double hlg_ioetf(double v)
{
	return v <= 0.5 ? v * v / 3 : (exp((v - hlg_c) / hlg_a) + hlg_b) / 12;
}

static double srgb_dec(double v)
{
	return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4);
}
static double srgb_enc(double l)
{
	return l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055;
}

/* RGB -> XYZ from xy chromaticities (D65) */
static void rgb2xyz(const double xy[6], double M[9])
{
	const double xw = 0.3127, yw = 0.3290;
	double P[9];
	for (int i = 0; i < 3; i++)
	{
		const double x = xy[2 * i], y = xy[2 * i + 1];
		P[0 + i] = x / y;
		P[3 + i] = 1;
		P[6 + i] = (1 - x - y) / y;
	}
	const double W[3] = { xw / yw, 1, (1 - xw - yw) / yw };
	/* solve P S = W (Cramer) */
	const double det = P[0] * (P[4] * P[8] - P[5] * P[7]) - P[1] * (P[3] * P[8] - P[5] * P[6]) +
	                   P[2] * (P[3] * P[7] - P[4] * P[6]);
	double S[3];
	for (int c = 0; c < 3; c++)
	{
		double Q[9];
		memcpy(Q, P, sizeof(Q));
		for (int r = 0; r < 3; r++)
			Q[3 * r + c] = W[r];
		S[c] = (Q[0] * (Q[4] * Q[8] - Q[5] * Q[7]) - Q[1] * (Q[3] * Q[8] - Q[5] * Q[6]) +
		        Q[2] * (Q[3] * Q[7] - Q[4] * Q[6])) /
		       det;
	}
	for (int r = 0; r < 3; r++)
		for (int c = 0; c < 3; c++)
			M[3 * r + c] = P[3 * r + c] * S[c];
}
static void inv3(const double m[9], double o[9])
{
	const double d = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) +
	                 m[2] * (m[3] * m[7] - m[4] * m[6]);
	o[0] = (m[4] * m[8] - m[5] * m[7]) / d;
	o[1] = (m[2] * m[7] - m[1] * m[8]) / d;
	o[2] = (m[1] * m[5] - m[2] * m[4]) / d;
	o[3] = (m[5] * m[6] - m[3] * m[8]) / d;
	o[4] = (m[0] * m[8] - m[2] * m[6]) / d;
	o[5] = (m[2] * m[3] - m[0] * m[5]) / d;
	o[6] = (m[3] * m[7] - m[4] * m[6]) / d;
	o[7] = (m[1] * m[6] - m[0] * m[7]) / d;
	o[8] = (m[0] * m[4] - m[1] * m[3]) / d;
}
static void mul3(const double a[9], const double b[9], double o[9])
{
	for (int r = 0; r < 3; r++)
		for (int c = 0; c < 3; c++)
			o[3 * r + c] = a[3 * r] * b[c] + a[3 * r + 1] * b[3 + c] + a[3 * r + 2] * b[6 + c];
}
static void apply3(const double m[9], const double v[3], double o[3])
{
	const double a = v[0], b = v[1], c = v[2];
	o[0] = m[0] * a + m[1] * b + m[2] * c;
	o[1] = m[3] * a + m[4] * b + m[5] * c;
	o[2] = m[6] * a + m[7] * b + m[8] * c;
}
static const double XY709[6] = { 0.64, 0.33, 0.30, 0.60, 0.15, 0.06 };
static const double XY2020[6] = { 0.708, 0.292, 0.170, 0.797, 0.131, 0.046 };
static const double XYP3[6] = { 0.680, 0.320, 0.265, 0.690, 0.150, 0.060 };
static double M_2020_709[9], M_P3_709[9], M_709_2020[9], M_P3_2020[9], M_709_XYZ[9];
static void init_matrices(void)
{
	double a[9], b[9], c[9], ia[9], ib[9];
	rgb2xyz(XY709, a);
	rgb2xyz(XY2020, b);
	rgb2xyz(XYP3, c);
	memcpy(M_709_XYZ, a, sizeof(a));
	inv3(a, ia);
	inv3(b, ib);
	mul3(ia, b, M_2020_709);
	mul3(ia, c, M_P3_709);
	mul3(ib, a, M_709_2020);
	mul3(ib, c, M_P3_2020);
}

/* The documented SDR conversion (hdr.md 3.1): relative to 203 nits, identity up to 0.9, extended
 * Reinhard on max(R,G,B) to 1.0 at 1000 nits. */
#define REF_WHITE 203.0
#define REF_KNEE 0.9
#define REF_PEAK (1000.0 / REF_WHITE)
static void ref_tonemap(double rgb[3])
{
	const double m = fmax(rgb[0], fmax(rgb[1], rgb[2]));
	if (m <= REF_KNEE)
		return;
	double v = 1;
	if (m < REF_PEAK)
	{
		const double w = (REF_PEAK - REF_KNEE) / (1 - REF_KNEE);
		const double u = (m - REF_KNEE) / (1 - REF_KNEE);
		v = REF_KNEE + (1 - REF_KNEE) * u * (1 + u / (w * w)) / (1 + u);
	}
	for (int i = 0; i < 3; i++)
		rgb[i] *= v / m;
}

enum
{
	TF_SDR,
	TF_PQ,
	TF_HLG
};
enum
{
	PR_709,
	PR_2020,
	PR_P3
};

typedef struct
{
	int tf, prim, full, chroma444;
	double kr, kb;
} REFSPEC;

/* display light, source primaries, relative to reference white, from R'G'B' signal */
static void ref_linear(const REFSPEC* s, const double e[3], double l[3])
{
	for (int i = 0; i < 3; i++)
	{
		const double v = fmin(fmax(e[i], 0), 1);
		l[i] = s->tf == TF_PQ ? pq_eotf(v) / REF_WHITE : s->tf == TF_HLG ? hlg_ioetf(v) : srgb_dec(v);
	}
	if (s->tf == TF_HLG)
	{
		const double ys = 0.2627 * l[0] + 0.6780 * l[1] + 0.0593 * l[2];
		const double k = ys > 0 ? 1000.0 * pow(ys, 0.2) / REF_WHITE : 0;
		for (int i = 0; i < 3; i++)
			l[i] *= k;
	}
}

static void ref_rgbsignal(const REFSPEC* s, int Y, int Cb, int Cr, double e[3])
{
	double y, cb, cr;
	if (s->full)
	{
		y = Y / 1023.0;
		cb = (Cb - 512) / 1023.0;
		cr = (Cr - 512) / 1023.0;
	}
	else
	{
		y = (Y - 64) / 876.0;
		cb = (Cb - 512) / 896.0;
		cr = (Cr - 512) / 896.0;
	}
	const double kg = 1 - s->kr - s->kb;
	e[0] = y + 2 * (1 - s->kr) * cr;
	e[2] = y + 2 * (1 - s->kb) * cb;
	e[1] = (y - s->kr * e[0] - s->kb * e[2]) / kg;
}

/* 10-bit codes -> sRGB code values (unrounded, 0..255) */
static void ref_srgb(const REFSPEC* s, int Y, int Cb, int Cr, double out[3])
{
	double e[3], l[3], o[3];
	ref_rgbsignal(s, Y, Cb, Cr, e);
	ref_linear(s, e, l);
	apply3(s->prim == PR_2020 ? M_2020_709 : s->prim == PR_P3 ? M_P3_709 : (double[9]){ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
	       l, o);
	for (int i = 0; i < 3; i++)
		o[i] = fmax(o[i], 0);
	if (s->tf != TF_SDR)
		ref_tonemap(o);
	for (int i = 0; i < 3; i++)
		out[i] = 255.0 * srgb_enc(fmin(fmax(o[i], 0), 1));
}

/* 10-bit codes -> PQ BT.2020 10-bit codes (the HDR plane) */
__attribute__((unused)) static void ref_pq(const REFSPEC* s, int Y, int Cb, int Cr, double out[3])
{
	double e[3], l[3], o[3];
	ref_rgbsignal(s, Y, Cb, Cr, e);
	if (s->tf == TF_PQ && s->prim == PR_2020)
	{
		for (int i = 0; i < 3; i++)
			out[i] = 1023 * fmin(fmax(e[i], 0), 1);
		return;
	}
	ref_linear(s, e, l);
	apply3(s->prim == PR_2020 ? (double[9]){ 1, 0, 0, 0, 1, 0, 0, 0, 1 } : s->prim == PR_P3 ? M_P3_2020 : M_709_2020, l, o);
	for (int i = 0; i < 3; i++)
		out[i] = 1023 * pq_oetf(o[i] * REF_WHITE);
}

/* CIEDE2000 between two sRGB 8-bit colours */
static void srgb2lab(const double c[3], double lab[3])
{
	double l[3], xyz[3];
	for (int i = 0; i < 3; i++)
		l[i] = srgb_dec(c[i] / 255.0);
	apply3(M_709_XYZ, l, xyz);
	const double wn[3] = { 0.95047, 1.0, 1.08883 };
	double f[3];
	for (int i = 0; i < 3; i++)
	{
		const double t = xyz[i] / wn[i];
		f[i] = t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116;
	}
	lab[0] = 116 * f[1] - 16;
	lab[1] = 500 * (f[0] - f[1]);
	lab[2] = 200 * (f[1] - f[2]);
}
static double de2000(const double c1[3], const double c2[3])
{
	double a[3], b[3];
	srgb2lab(c1, a);
	srgb2lab(c2, b);
	const double C1 = hypot(a[1], a[2]), C2 = hypot(b[1], b[2]), Cm = (C1 + C2) / 2;
	const double G = 0.5 * (1 - sqrt(pow(Cm, 7) / (pow(Cm, 7) + pow(25, 7))));
	const double a1 = (1 + G) * a[1], a2 = (1 + G) * b[1];
	const double C1p = hypot(a1, a[2]), C2p = hypot(a2, b[2]);
	double h1 = atan2(a[2], a1), h2 = atan2(b[2], a2);
	if (h1 < 0)
		h1 += 2 * M_PI;
	if (h2 < 0)
		h2 += 2 * M_PI;
	const double dL = b[0] - a[0], dC = C2p - C1p;
	double dh = h2 - h1;
	if (C1p * C2p == 0)
		dh = 0;
	else if (dh > M_PI)
		dh -= 2 * M_PI;
	else if (dh < -M_PI)
		dh += 2 * M_PI;
	const double dH = 2 * sqrt(C1p * C2p) * sin(dh / 2);
	const double Lm = (a[0] + b[0]) / 2, Cmp = (C1p + C2p) / 2;
	double hm = h1 + h2;
	if (C1p * C2p != 0)
	{
		if (fabs(h1 - h2) > M_PI)
			hm += (hm < 2 * M_PI) ? 2 * M_PI : -2 * M_PI;
		hm /= 2;
	}
	const double T = 1 - 0.17 * cos(hm - M_PI / 6) + 0.24 * cos(2 * hm) + 0.32 * cos(3 * hm + M_PI / 30) -
	                 0.20 * cos(4 * hm - 63 * M_PI / 180);
	const double dth = 30 * M_PI / 180 * exp(-pow((hm * 180 / M_PI - 275) / 25, 2));
	const double Rc = 2 * sqrt(pow(Cmp, 7) / (pow(Cmp, 7) + pow(25, 7)));
	const double Sl = 1 + 0.015 * pow(Lm - 50, 2) / sqrt(20 + pow(Lm - 50, 2));
	const double Sc = 1 + 0.045 * Cmp, Sh = 1 + 0.015 * Cmp * T;
	const double Rt = -sin(2 * dth) * Rc;
	return sqrt(pow(dL / Sl, 2) + pow(dC / Sc, 2) + pow(dH / Sh, 2) + Rt * (dC / Sc) * (dH / Sh));
}

/* ------------------------------------------------------------------------------------------ */
/* test content                                                                               */
/* ------------------------------------------------------------------------------------------ */

typedef struct
{
	const char* name;
	double rgb[3]; /* linear, BT.2020 primaries, nits (HDR), or sRGB 8-bit codes (SDR) */
} PATCH;

/* the 20 hdrproto patches (linear BT.2020, nits) */
static const PATCH kHdrPatches[20] = {
	{ "grey 0", { 0, 0, 0 } },
	{ "grey 1", { 1, 1, 1 } },
	{ "grey 10", { 10, 10, 10 } },
	{ "grey 100", { 100, 100, 100 } },
	{ "grey 203", { 203, 203, 203 } },
	{ "grey 400", { 400, 400, 400 } },
	{ "grey 1000", { 1000, 1000, 1000 } },
	{ "grey 2000", { 2000, 2000, 2000 } },
	{ "grey 4000", { 4000, 4000, 4000 } },
	{ "grey 10000", { 10000, 10000, 10000 } },
	{ "2020 red 100", { 100, 0, 0 } },
	{ "2020 green 100", { 0, 100, 0 } },
	{ "2020 blue 100", { 0, 0, 100 } },
	{ "sRGB red 100", { 62.74, 6.91, 1.64 } },
	{ "P3 red 100", { 75.39, 4.57, 0 } },
	{ "sRGB green 100", { 32.93, 91.95, 8.80 } },
	{ "2020 red 1000", { 1000, 0, 0 } },
	{ "yellow 1000", { 1000, 1000, 0 } },
	{ "white 203", { 203, 203, 203 } },
	{ "white 600", { 600, 600, 600 } },
};

/* SDR desktop colours (sRGB codes) for the wide-gamut SDR stream */
static const PATCH kSdrPatches[20] = {
	{ "black", { 0, 0, 0 } },         { "grey 32", { 32, 32, 32 } },
	{ "grey 64", { 64, 64, 64 } },    { "grey 128", { 128, 128, 128 } },
	{ "grey 192", { 192, 192, 192 } }, { "white", { 255, 255, 255 } },
	{ "red", { 255, 0, 0 } },         { "green", { 0, 255, 0 } },
	{ "blue", { 0, 0, 255 } },        { "cyan", { 0, 255, 255 } },
	{ "magenta", { 255, 0, 255 } },   { "yellow", { 255, 255, 0 } },
	{ "accent blue", { 0, 120, 212 } }, { "orange", { 255, 140, 0 } },
	{ "teal", { 0, 128, 128 } },      { "skin", { 224, 172, 138 } },
	{ "navy", { 31, 41, 92 } },       { "olive", { 128, 128, 0 } },
	{ "pink", { 255, 192, 203 } },    { "dark red", { 120, 20, 20 } },
};

enum
{
	K_SDR8,     /* 8-bit BT.709 full-range desktop (Windows) */
	K_HDR_PQ,   /* 10-bit PQ BT.2020 */
	K_HDR_HLG,  /* 10-bit HLG BT.2020 */
	K_SDR_2020, /* 10-bit SDR BT.2020 (sRGB content) */
	K_PQ8       /* 8-bit PQ BT.2020 */
};

typedef struct
{
	int kind;
	UINT32 w, h;
	int t; /* frame index: moves the ramps a little */
} CONTENT;

/* region layout: rows 0..h/4 HDR patches 0-9, h/4..h/2 patches 10-19, then PQ / signal ramp,
 * then an sRGB ramp mapped to 0..203 nits, then a dark band */
static void content_linear(const CONTENT* c, UINT32 x, UINT32 y, double out[3], int* patch)
{
	*patch = -1;
	const UINT32 band = c->h / 4, cw = c->w / 10;
	if (y < 2 * band)
	{
		const UINT32 i = (y / band) * 10 + MIN(x / cw, 9);
		*patch = (int)i;
		const PATCH* p = (c->kind == K_SDR_2020) ? &kSdrPatches[i] : &kHdrPatches[i];
		memcpy(out, p->rgb, sizeof(double) * 3);
		return;
	}
	const double fx = (double)((x + (UINT32)c->t) % c->w) / (c->w - 1);
	if (c->kind == K_SDR_2020)
	{
		const double v = (y < 3 * band) ? 255 * fx : 255 * (1 - fx) * 0.5;
		out[0] = out[1] = out[2] = v;
		if (y >= 3 * band)
			out[0] = 255 * fx;
		return;
	}
	double n;
	if (y < 3 * band) /* PQ signal ramp 0..0.8 (0..~1500 nits) */
		n = pq_eotf(0.8 * fx);
	else if (y < 3 * band + band / 2) /* sRGB grey ramp to 203 nits */
		n = srgb_dec(fx) * 203;
	else
		n = 5;
	out[0] = out[1] = out[2] = n;
}

/* intended linear (2020 nits / sRGB codes) -> 10-bit Y'CbCr codes of the stream kind */
static void encode_ycc(int kind, const double in[3], double ycc[3], BOOL full)
{
	double e[3];
	if (kind == K_HDR_PQ || kind == K_PQ8)
	{
		for (int i = 0; i < 3; i++)
			e[i] = pq_oetf(in[i]);
	}
	else if (kind == K_HDR_HLG)
	{
		/* inverse OOTF (Lw 1000, gamma 1.2) then OETF; > 1000 nits clips */
		double d[3];
		for (int i = 0; i < 3; i++)
			d[i] = fmin(in[i], 1000.0) / 1000.0;
		const double yd = 0.2627 * d[0] + 0.6780 * d[1] + 0.0593 * d[2];
		const double ys = yd > 0 ? pow(yd, 1 / 1.2) : 0;
		const double k = ys > 0 ? 1.0 / pow(ys, 0.2) : 0;
		for (int i = 0; i < 3; i++)
			e[i] = hlg_oetf(fmin(d[i] * k, 1));
	}
	else /* K_SDR_2020: sRGB codes -> linear 709 -> 2020 -> sRGB curve */
	{
		double l[3], o[3];
		for (int i = 0; i < 3; i++)
			l[i] = srgb_dec(in[i] / 255.0);
		apply3(M_709_2020, l, o);
		for (int i = 0; i < 3; i++)
			e[i] = srgb_enc(fmin(fmax(o[i], 0), 1));
	}
	const double kr = 0.2627, kb = 0.0593;
	const double y = kr * e[0] + (1 - kr - kb) * e[1] + kb * e[2];
	const double cb = (e[2] - y) / (2 * (1 - kb)), cr = (e[0] - y) / (2 * (1 - kr));
	if (full)
	{
		ycc[0] = 1023 * y;
		ycc[1] = 512 + 1023 * cb;
		ycc[2] = 512 + 1023 * cr;
	}
	else
	{
		ycc[0] = 64 + 876 * y;
		ycc[1] = 512 + 896 * cb;
		ycc[2] = 512 + 896 * cr;
	}
}

/* the intended SDR result of a content pixel (sRGB codes), for CIEDE2000 */
static void intended_srgb(int kind, const double in[3], double out[3])
{
	if (kind == K_SDR_2020)
	{
		memcpy(out, in, sizeof(double) * 3);
		return;
	}
	double l[3], o[3];
	for (int i = 0; i < 3; i++)
		l[i] = (kind == K_HDR_HLG ? fmin(in[i], 1000.0) : in[i]) / REF_WHITE;
	apply3(M_2020_709, l, o);
	for (int i = 0; i < 3; i++)
		o[i] = fmax(o[i], 0);
	ref_tonemap(o);
	for (int i = 0; i < 3; i++)
		out[i] = 255.0 * srgb_enc(fmin(o[i], 1));
}

/* SDR desktop frame (BGRX) for the 8-bit streams */
static void sdr_frame(BYTE* bgrx, UINT32 w, UINT32 h, UINT32 t)
{
	for (UINT32 y = 0; y < h; y++)
		for (UINT32 x = 0; x < w; x++)
		{
			BYTE* p = &bgrx[(1ull * y * w + x) * 4];
			BYTE r = (BYTE)((x + t) * 255 / w), g = (BYTE)(y * 255 / h), b = (BYTE)((x + y + 3 * t) & 0xFF);
			if (y < h / 4) /* the 20 SDR colours */
			{
				const PATCH* q = &kSdrPatches[MIN(20 * x / w, 19)];
				r = (BYTE)q->rgb[0];
				g = (BYTE)q->rgb[1];
				b = (BYTE)q->rgb[2];
			}
			else if ((y / 8 + x / 8 + t) % 7 == 0) /* text-like high frequency */
				r = g = b = ((x ^ y) & 1) ? 0 : 255;
			p[0] = b;
			p[1] = g;
			p[2] = r;
			p[3] = 0xFF;
		}
}

/* ------------------------------------------------------------------------------------------ */
/* encoder: VideoToolbox -> Annex B access units                                              */
/* ------------------------------------------------------------------------------------------ */

typedef struct
{
	BYTE* data;
	size_t size;
} AU;

typedef struct
{
	VTCompressionSessionRef s;
	AU* aus;
	size_t n, cap;
	BOOL matrix0, failed;
} ENC;

static void au_append(AU* a, const void* d, size_t n)
{
	a->data = realloc(a->data, a->size + n);
	memcpy(a->data + a->size, d, n);
	a->size += n;
}

static UINT32 bits25(const BYTE* d, size_t b)
{
	UINT32 v = 0;
	for (int k = 0; k < 25; k++)
		v = (v << 1) | ((d[(b + k) / 8] >> (7 - (b + k) % 8)) & 1);
	return v;
}

/* Windows-style: matrix_coeffs 1 -> 0 in the SPS VUI (as hevc.md's harness) */
static BOOL patch_matrix0(BYTE* sps, size_t len)
{
	int found = 0;
	size_t hit = 0;
	for (size_t b = 16; b + 25 <= len * 8; b++)
	{
		const UINT32 v = bits25(sps, b);
		if ((v >> 24) != 1 || (v & 0xFF) != 1)
			continue;
		const UINT32 p = (v >> 16) & 0xFF, t = (v >> 8) & 0xFF;
		if ((p == 1 || p == 2) && (t == 1 || t == 2))
		{
			found++;
			hit = b + 24;
		}
	}
	if (found != 1)
		return FALSE;
	sps[hit / 8] &= (BYTE) ~(1 << (7 - hit % 8));
	for (size_t i = 0; i + 2 < len; i++)
		if (sps[i] == 0 && sps[i + 1] == 0 && sps[i + 2] < 3)
			return FALSE;
	return TRUE;
}

static void enc_cb(void* ref, void* fr, OSStatus st, VTEncodeInfoFlags fl, CMSampleBufferRef sb)
{
	(void)fr;
	(void)fl;
	ENC* e = ref;
	static const BYTE sc[4] = { 0, 0, 0, 1 };
	if (st != noErr || !sb)
	{
		e->failed = TRUE;
		return;
	}
	if (e->n == e->cap)
	{
		e->cap = e->cap ? 2 * e->cap : 16;
		e->aus = realloc(e->aus, e->cap * sizeof(AU));
	}
	AU* a = &e->aus[e->n++];
	memset(a, 0, sizeof(*a));
	BOOL key = TRUE;
	CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
	if (att && CFArrayGetCount(att) > 0)
	{
		const void* ns = NULL;
		if (CFDictionaryGetValueIfPresent(CFArrayGetValueAtIndex(att, 0), kCMSampleAttachmentKey_NotSync, &ns) &&
		    CFBooleanGetValue(ns))
			key = FALSE;
	}
	if (key)
	{
		CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(sb);
		size_t n = 0;
		int hl = 0;
		CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, 0, NULL, NULL, &n, &hl);
		for (size_t i = 0; i < n; i++)
		{
			const uint8_t* ps = NULL;
			size_t pl = 0;
			CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, i, &ps, &pl, NULL, NULL);
			BYTE* copy = malloc(pl);
			memcpy(copy, ps, pl);
			if (e->matrix0 && ((copy[0] >> 1) & 0x3F) == 33 && !patch_matrix0(copy, pl))
				e->failed = TRUE;
			au_append(a, sc, 4);
			au_append(a, copy, pl);
			free(copy);
		}
	}
	CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
	const size_t len = CMBlockBufferGetDataLength(bb);
	BYTE* d = malloc(len);
	CMBlockBufferCopyDataBytes(bb, 0, len, d);
	for (size_t off = 0; off + 4 <= len;)
	{
		const size_t l = ((size_t)d[off] << 24) | ((size_t)d[off + 1] << 16) | ((size_t)d[off + 2] << 8) | d[off + 3];
		off += 4;
		au_append(a, sc, 4);
		au_append(a, d + off, l);
		off += l;
	}
	free(d);
}

typedef struct
{
	const char* name;
	int kind;
	CFStringRef profile;
	OSType pf; /* encoder source format */
	CFStringRef prim, tf, mtx;
	BOOL matrix0;
	REFSPEC ref; /* how the engine should interpret it (HDR kinds) */
	int expectPath;
} STREAM;

static void setprop(VTCompressionSessionRef s, CFStringRef k, CFTypeRef v)
{
	if (v)
		VTSessionSetProperty(s, k, v);
}

static BOOL is10(OSType pf)
{
	return pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
	       pf == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange || pf == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange;
}
static BOOL is444(OSType pf)
{
	return pf == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange || pf == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ||
	       pf == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange || pf == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange;
}
static BOOL isFull(OSType pf)
{
	return pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || pf == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange ||
	       pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange || pf == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange;
}

/* fill an encoder source buffer with frame t of the stream */
static void fill(const STREAM* st, CVPixelBufferRef pb, UINT32 w, UINT32 h, int t)
{
	CVPixelBufferLockBaseAddress(pb, 0);
	const OSType pf = CVPixelBufferGetPixelFormatType(pb);
	BYTE* yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
	BYTE* cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
	const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
	const BOOL deep = is10(pf), full = isFull(pf), f444 = is444(pf);
	const int sub = f444 ? 1 : 2;
	if (st->kind == K_SDR8)
	{
		/* full-range BT.709 samples whatever the buffer type says (Windows) */
		BYTE* bgrx = malloc(4ull * w * h);
		sdr_frame(bgrx, w, h, (UINT32)t);
		for (UINT32 y = 0; y < h; y += (UINT32)sub)
			for (UINT32 x = 0; x < w; x += (UINT32)sub)
			{
				double sb = 0, sr = 0;
				for (int dy = 0; dy < sub; dy++)
					for (int dx = 0; dx < sub; dx++)
					{
						const BYTE* p = &bgrx[(1ull * (y + dy) * w + x + dx) * 4];
						const double Y = 0.2126 * p[2] + 0.7152 * p[1] + 0.0722 * p[0];
						yp[(y + dy) * ys + x + dx] = (BYTE)lround(fmin(fmax(Y, 0), 255));
						sb += (p[0] - Y) / 1.8556 + 128;
						sr += (p[2] - Y) / 1.5748 + 128;
					}
				const double n = sub * sub;
				cp[(y / sub) * cs + 2 * (x / sub)] = (BYTE)lround(fmin(fmax(sb / n, 0), 255));
				cp[(y / sub) * cs + 2 * (x / sub) + 1] = (BYTE)lround(fmin(fmax(sr / n, 0), 255));
			}
		free(bgrx);
		CVPixelBufferUnlockBaseAddress(pb, 0);
		return;
	}
	CONTENT c = { st->kind, w, h, t };
	for (UINT32 y = 0; y < h; y += (UINT32)sub)
		for (UINT32 x = 0; x < w; x += (UINT32)sub)
		{
			double sb = 0, sr = 0;
			for (int dy = 0; dy < sub; dy++)
				for (int dx = 0; dx < sub; dx++)
				{
					double lin[3], ycc[3];
					int patch;
					content_linear(&c, x + (UINT32)dx, y + (UINT32)dy, lin, &patch);
					encode_ycc(st->kind, lin, ycc, full);
					if (deep)
						((UINT16*)(yp + (y + dy) * ys))[x + dx] = (UINT16)(lround(fmin(fmax(ycc[0], 0), 1023)) << 6);
					else
						yp[(y + dy) * ys + x + dx] = (BYTE)lround(fmin(fmax(ycc[0] / 4, 0), 255));
					sb += ycc[1];
					sr += ycc[2];
				}
			const double n = sub * sub;
			const size_t ci = (y / (UINT32)sub) * cs;
			const UINT32 cx = x / (UINT32)sub;
			if (deep)
			{
				((UINT16*)(cp + ci))[2 * cx] = (UINT16)(lround(fmin(fmax(sb / n, 0), 1023)) << 6);
				((UINT16*)(cp + ci))[2 * cx + 1] = (UINT16)(lround(fmin(fmax(sr / n, 0), 1023)) << 6);
			}
			else
			{
				cp[ci + 2 * cx] = (BYTE)lround(fmin(fmax(sb / n / 4, 0), 255));
				cp[ci + 2 * cx + 1] = (BYTE)lround(fmin(fmax(sr / n / 4, 0), 255));
			}
		}
	CVPixelBufferUnlockBaseAddress(pb, 0);
}

static BOOL encode(const STREAM* st, UINT32 w, UINT32 h, int frames, ENC* e)
{
	memset(e, 0, sizeof(*e));
	e->matrix0 = st->matrix0;
	NSDictionary* src = @{ (id)kCVPixelBufferPixelFormatTypeKey : @(st->pf), (id)kCVPixelBufferIOSurfacePropertiesKey : @{} };
	OSStatus s = VTCompressionSessionCreate(NULL, (int32_t)w, (int32_t)h, kCMVideoCodecType_HEVC, NULL,
	                                        (__bridge CFDictionaryRef)src, NULL, enc_cb, e, &e->s);
	if (s != noErr)
		return FALSE;
	if (VTSessionSetProperty(e->s, kVTCompressionPropertyKey_ProfileLevel, st->profile) != noErr)
	{
		printf("  (%s: profile not accepted by this encoder)\n", st->name);
		VTCompressionSessionInvalidate(e->s);
		CFRelease(e->s);
		e->s = NULL;
		return FALSE;
	}
	VTSessionSetProperty(e->s, kVTCompressionPropertyKey_RealTime, kCFBooleanFalse);
	VTSessionSetProperty(e->s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
	VTSessionSetProperty(e->s, kVTCompressionPropertyKey_Quality, (__bridge CFTypeRef) @0.95);
	VTSessionSetProperty(e->s, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef) @1000);
	setprop(e->s, kVTCompressionPropertyKey_ColorPrimaries, st->prim);
	setprop(e->s, kVTCompressionPropertyKey_TransferFunction, st->tf);
	setprop(e->s, kVTCompressionPropertyKey_YCbCrMatrix, st->mtx);
	VTCompressionSessionPrepareToEncodeFrames(e->s);
	for (int t = 0; t < frames && !e->failed; t++)
	{
		CVPixelBufferRef pb = NULL;
		if (CVPixelBufferPoolCreatePixelBuffer(NULL, VTCompressionSessionGetPixelBufferPool(e->s), &pb) != kCVReturnSuccess)
			return FALSE;
		if (st->prim)
			CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, st->prim, kCVAttachmentMode_ShouldPropagate);
		if (st->tf)
			CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, st->tf, kCVAttachmentMode_ShouldPropagate);
		if (st->mtx)
			CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, st->mtx, kCVAttachmentMode_ShouldPropagate);
		fill(st, pb, w, h, t * 7);
		NSDictionary* opts = t == 0 ? @{ (id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES } : nil;
		VTCompressionSessionEncodeFrame(e->s, pb, CMTimeMake(t, 30), CMTimeMake(1, 30), (__bridge CFDictionaryRef)opts, NULL, NULL);
		VTCompressionSessionCompleteFrames(e->s, kCMTimeInvalid);
		CVPixelBufferRelease(pb);
	}
	VTCompressionSessionInvalidate(e->s);
	CFRelease(e->s);
	e->s = NULL;
	return !e->failed && e->n == (size_t)frames;
}

/* With COLOURTEST_STREAMS=<dir>: streams are encoded once and reused (the VideoToolbox encoder is
 * not deterministic run to run; an A/B of two engines must decode the same bytes). */
static BOOL encode_cached(const STREAM* st, size_t index, UINT32 w, UINT32 h, int frames, ENC* e)
{
	const char* dir = getenv("COLOURTEST_STREAMS");
	char path[1024];
	if (dir)
	{
		snprintf(path, sizeof(path), "%s/sdr%zu_%ux%u_%d.bin", dir, index, w, h, frames);
		FILE* f = fopen(path, "rb");
		if (f)
		{
			memset(e, 0, sizeof(*e));
			UINT32 n = 0;
			BOOL ok = fread(&n, 4, 1, f) == 1 && n == (UINT32)frames;
			e->aus = calloc(n, sizeof(AU));
			for (UINT32 i = 0; ok && i < n; i++)
			{
				UINT32 len = 0;
				ok = fread(&len, 4, 1, f) == 1 && (e->aus[i].data = malloc(len)) && fread(e->aus[i].data, 1, len, f) == len;
				e->aus[i].size = len;
				e->n = i + 1;
			}
			fclose(f);
			if (ok)
				return TRUE;
			for (size_t i = 0; i < e->n; i++)
				free(e->aus[i].data);
			free(e->aus);
		}
	}
	if (!encode(st, w, h, frames, e))
		return FALSE;
	if (dir)
	{
		FILE* f = fopen(path, "wb");
		if (f)
		{
			const UINT32 n = (UINT32)e->n;
			fwrite(&n, 4, 1, f);
			for (size_t i = 0; i < e->n; i++)
			{
				const UINT32 len = (UINT32)e->aus[i].size;
				fwrite(&len, 4, 1, f);
				fwrite(e->aus[i].data, 1, len, f);
			}
			fclose(f);
		}
	}
	return TRUE;
}

static void enc_free(ENC* e)
{
	for (size_t i = 0; i < e->n; i++)
		free(e->aus[i].data);
	free(e->aus);
	memset(e, 0, sizeof(*e));
}

/* ------------------------------------------------------------------------------------------ */
/* reference decode: the same access units, VideoToolbox to the 10-bit format the engine uses   */
/* ------------------------------------------------------------------------------------------ */

typedef struct
{
	CVPixelBufferRef last;
} REFDEC;

static void refdec_cb(void* r, void* f, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime a, CMTime b)
{
	(void)r;
	(void)fl;
	(void)a;
	(void)b;
	REFDEC* d = f;
	if (st == noErr && img)
	{
		if (d->last)
			CVPixelBufferRelease(d->last);
		d->last = CVPixelBufferRetain(img);
	}
}

/* decode every AU, keep the picture of AU `upto` (10-bit, same pixel format the engine asks) */
static CVPixelBufferRef ref_decode(const ENC* e, size_t upto, OSType pf)
{
	/* parameter sets from AU 0 */
	const BYTE* ps[3] = { 0 };
	size_t pl[3] = { 0 }, n = 0;
	const AU* a0 = &e->aus[0];
	size_t starts[64], ns = 0;
	for (size_t i = 0; i + 4 <= a0->size && ns < 64; i++)
		if (a0->data[i] == 0 && a0->data[i + 1] == 0 && a0->data[i + 2] == 0 && a0->data[i + 3] == 1)
			starts[ns++] = i + 4;
	for (size_t k = 0; k < ns && n < 3; k++)
	{
		const int type = (a0->data[starts[k]] >> 1) & 0x3F;
		if (type >= 32 && type <= 34)
		{
			ps[n] = &a0->data[starts[k]];
			pl[n] = ((k + 1 < ns) ? starts[k + 1] - 4 : a0->size) - starts[k];
			n++;
		}
	}
	CMVideoFormatDescriptionRef fmt = NULL;
	if (n != 3 || CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, ps, pl, 4, NULL, &fmt) != noErr)
		return NULL;
	VTDecompressionSessionRef s = NULL;
	NSDictionary* attrs = @{ (id)kCVPixelBufferPixelFormatTypeKey : @(pf) };
	VTDecompressionOutputCallbackRecord cb = { refdec_cb, NULL };
	if (VTDecompressionSessionCreate(NULL, fmt, NULL, (__bridge CFDictionaryRef)attrs, &cb, &s) != noErr)
	{
		CFRelease(fmt);
		return NULL;
	}
	REFDEC d = { 0 };
	for (size_t i = 0; i <= upto; i++)
	{
		/* Annex B -> length-prefixed, slices / SEI only */
		const AU* a = &e->aus[i];
		BYTE* buf = malloc(a->size + 64);
		size_t o = 0;
		size_t st2[256], m = 0;
		for (size_t j = 0; j + 4 <= a->size && m < 256; j++)
			if (a->data[j] == 0 && a->data[j + 1] == 0 && a->data[j + 2] == 0 && a->data[j + 3] == 1)
				st2[m++] = j + 4;
		for (size_t k = 0; k < m; k++)
		{
			const size_t len = ((k + 1 < m) ? st2[k + 1] - 4 : a->size) - st2[k];
			const int type = (a->data[st2[k]] >> 1) & 0x3F;
			if (type >= 32 && type <= 34)
				continue;
			buf[o++] = (BYTE)(len >> 24);
			buf[o++] = (BYTE)(len >> 16);
			buf[o++] = (BYTE)(len >> 8);
			buf[o++] = (BYTE)len;
			memcpy(buf + o, a->data + st2[k], len);
			o += len;
		}
		CMBlockBufferRef bb = NULL;
		CMBlockBufferCreateWithMemoryBlock(NULL, buf, o, kCFAllocatorMalloc, NULL, 0, o, 0, &bb);
		CMSampleBufferRef sb = NULL;
		CMSampleBufferCreateReady(NULL, bb, fmt, 1, 0, NULL, 1, &o, &sb);
		VTDecompressionSessionDecodeFrame(s, sb, 0, &d, NULL);
		CFRelease(sb);
		CFRelease(bb);
	}
	VTDecompressionSessionInvalidate(s);
	CFRelease(s);
	CFRelease(fmt);
	return d.last;
}

/* ------------------------------------------------------------------------------------------ */
/* FreeRDP decode                                                                              */
/* ------------------------------------------------------------------------------------------ */

typedef struct
{
	FREERDP_HEVC_CONTEXT* hevc;
	UINT32 w, h, stride;
	BYTE* out;
} DEC;

static BOOL dec_open(DEC* d, UINT32 w, UINT32 h, BOOL p444)
{
	memset(d, 0, sizeof(*d));
	d->w = w;
	d->h = h;
	d->stride = w * 4;
	d->out = calloc(1, 4ull * w * h);
	d->hevc = freerdp_hevc_context_new(FALSE);
	if (!d->hevc || !freerdp_hevc_context_set_option(d->hevc, FREERDP_HEVC_CONTEXT_OPTION_HW_ACCEL, 1) ||
	    !freerdp_hevc_context_reset(d->hevc, w, h))
		return FALSE;
	if (p444 && (!freerdp_hevc_context_set_option(d->hevc, FREERDP_HEVC_CONTEXT_OPTION_PROFILE, 1) ||
	             !freerdp_hevc_context_reset(d->hevc, w, h)))
		return FALSE;
	return TRUE;
}

static INT32 dec_au(DEC* d, const AU* a, const RECTANGLE_16* rects, UINT32 n)
{
	RECTANGLE_16 full = { 0, 0, (UINT16)d->w, (UINT16)d->h };
	return freerdp_hevc_decompress(d->hevc, a->data, (UINT32)a->size, d->out, PIXEL_FORMAT_BGRX32,
	                               d->stride, d->w, d->h, rects ? rects : &full, rects ? n : 1);
}

static void dec_close(DEC* d)
{
	freerdp_hevc_context_free(d->hevc);
	free(d->out);
	memset(d, 0, sizeof(*d));
}

static UINT64 fnv(UINT64 h, const BYTE* p, size_t n)
{
	for (size_t i = 0; i < n; i++)
		h = (h ^ p[i]) * 1099511628211ull;
	return h;
}

static void print_colour(DEC* d)
{
#if HAVE_COLOUR
	const UINT32 c = freerdp_hevc_context_get_option(d->hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR);
	const UINT32 p = freerdp_hevc_context_get_option(d->hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR_PATH);
	printf(" colour{%u-bit chroma %u %s primaries %u transfer %u matrix %u, path %u}", H264_COLOUR_BIT_DEPTH(c),
	       H264_COLOUR_CHROMA(c), H264_COLOUR_FULL_RANGE(c) ? "full" : "video", H264_COLOUR_PRIMARIES(c),
	       H264_COLOUR_TRANSFER(c), H264_COLOUR_MATRIX(c), p);
#else
	(void)d;
#endif
}

/* ------------------------------------------------------------------------------------------ */
/* streams                                                                                     */
/* ------------------------------------------------------------------------------------------ */

#define P709 kCVImageBufferColorPrimaries_ITU_R_709_2
#define T709 kCVImageBufferTransferFunction_ITU_R_709_2
#define M709 kCVImageBufferYCbCrMatrix_ITU_R_709_2
#define P2020 kCVImageBufferColorPrimaries_ITU_R_2020
#define M2020 kCVImageBufferYCbCrMatrix_ITU_R_2020
#define TPQ kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
#define THLG kCVImageBufferTransferFunction_ITU_R_2100_HLG
#define MAIN kVTProfileLevel_HEVC_Main_AutoLevel
#define MAIN10 kVTProfileLevel_HEVC_Main10_AutoLevel

static STREAM sdr_streams[8];
static STREAM hdr_streams[8];
static size_t n_sdr, n_hdr;

static void init_streams(void)
{
	const REFSPEC r2020 = { 0 };
	(void)r2020;
	STREAM s[] = {
		{ "sdr420 full 709", K_SDR8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, P709, T709, M709, FALSE, { 0 }, 1 },
		{ "sdr420 vflag (Windows)", K_SDR8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, P709, T709, M709, FALSE, { 0 }, 1 },
		{ "sdr444 full 709", K_SDR8, CFSTR("HEVC_Main444_AutoLevel"), kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, P709, T709, M709, FALSE, { 0 }, 1 },
		{ "sdr444 Windows (vflag, matrix 0)", K_SDR8, CFSTR("HEVC_Main444_AutoLevel"), kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, P709, T709, M709, TRUE, { 0 }, 1 },
		{ "sdr420 tagged BT.601", K_SDR8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVImageBufferColorPrimaries_SMPTE_C, T709, kCVImageBufferYCbCrMatrix_ITU_R_601_4, FALSE, { 0 }, 1 },
		{ "sdr420 tagged BT.2020 8-bit", K_SDR8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, P2020, T709, M2020, FALSE, { 0 }, 1 },
		{ "sdr420 untagged", K_SDR8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, NULL, NULL, NULL, FALSE, { 0 }, 1 },
	};
	n_sdr = sizeof(s) / sizeof(s[0]);
	memcpy(sdr_streams, s, sizeof(s));
	STREAM h[] = {
		{ "PQ BT.2020 10-bit 4:2:0", K_HDR_PQ, MAIN10, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, P2020, TPQ, M2020, FALSE,
		  { TF_PQ, PR_2020, 0, 0, 0.2627, 0.0593 }, 3 },
		{ "HLG BT.2020 10-bit 4:2:0", K_HDR_HLG, MAIN10, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, P2020, THLG, M2020, FALSE,
		  { TF_HLG, PR_2020, 0, 0, 0.2627, 0.0593 }, 3 },
		{ "SDR BT.2020 10-bit 4:2:0", K_SDR_2020, MAIN10, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, P2020, T709, M2020, FALSE,
		  { TF_SDR, PR_2020, 0, 0, 0.2627, 0.0593 }, 2 },
		{ "PQ BT.2020 8-bit 4:2:0", K_PQ8, MAIN, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, P2020, TPQ, M2020, FALSE,
		  { TF_PQ, PR_2020, 0, 0, 0.2627, 0.0593 }, 3 },
		{ "PQ BT.2020 10-bit 4:4:4", K_HDR_PQ, CFSTR("HEVC_Main444_10_AutoLevel"), kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, P2020, TPQ,
		  M2020, FALSE, { TF_PQ, PR_2020, 0, 1, 0.2627, 0.0593 }, 3 },
		/* VideoToolbox cannot encode Main 4:4:4 10 here; an 8-bit 4:4:4 PQ stream takes the same
		 * 10-bit 4:4:4 decode and conversion path in the engine */
		{ "PQ BT.2020 8-bit 4:4:4", K_PQ8, CFSTR("HEVC_Main444_AutoLevel"), kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, P2020, TPQ,
		  M2020, FALSE, { TF_PQ, PR_2020, 0, 1, 0.2627, 0.0593 }, 3 },
	};
	n_hdr = sizeof(h) / sizeof(h[0]);
	memcpy(hdr_streams, h, sizeof(h));
}

/* ------------------------------------------------------------------------------------------ */
/* sdrhash                                                                                     */
/* ------------------------------------------------------------------------------------------ */

static void run_sdrhash(UINT32 w, UINT32 h)
{
	const char* g = getenv("FREERDP_H264_METAL");
	printf("== sdrhash %ux%u (post-decode %s)\n", w, h, g && !strcmp(g, "0") ? "CPU" : "GPU");
	for (size_t i = 0; i < n_sdr; i++)
	{
		const STREAM* st = &sdr_streams[i];
		ENC e;
		if (!encode_cached(st, i, w, h, 10, &e))
		{
			printf("%-36s encode failed\n", st->name);
			g_fail++;
			continue;
		}
		DEC d;
		if (!dec_open(&d, w, h, is444(st->pf)))
		{
			printf("%-36s decoder failed\n", st->name);
			g_fail++;
			enc_free(&e);
			continue;
		}
		UINT64 hash = 1469598103934665603ull, hash4 = hash;
		int ok = 0;
		/* frames alternately full frame and a few odd rectangles (as servers send) */
		const RECTANGLE_16 rr[3] = { { 1, 3, (UINT16)(w / 3 + 1), (UINT16)(h / 2 + 1) },
			                         { (UINT16)(w / 2), 0, (UINT16)(w - 3), (UINT16)(h / 4) },
			                         { 0, (UINT16)(h - 64), 64, (UINT16)h } };
		for (size_t f = 0; f < e.n; f++)
		{
			const BOOL useRects = (f % 2) && !(getenv("RECTS") && !strcmp(getenv("RECTS"), "0"));
			const INT32 rc = dec_au(&d, &e.aus[f], useRects ? rr : NULL, 3);
			if (rc >= 0)
				ok++;
			hash4 = fnv(hash4, d.out, 4ull * w * h);
			for (size_t px = 0; px < 1ull * w * h; px++) /* B, G, R: X is undefined in BGRX */
				hash = fnv(hash, &d.out[4 * px], 3);
		}
		if (getenv("DUMP") && i == 0)
		{
			/* debugging aid: the last frame of the first stream, raw BGRX */
			FILE* fp = fopen(getenv("DUMP"), "wb");
			if (fp)
			{
				fwrite(d.out, 4, (size_t)w * h, fp);
				fclose(fp);
			}
		}
		printf("%-36s frames %d/%zu hash %016llx bgrx-hash %016llx", st->name, ok, e.n, (unsigned long long)hash,
		       (unsigned long long)hash4);
		print_colour(&d);
		printf("\n");
		CHECK(ok == (int)e.n, "%s: decode failures", st->name);
#if HAVE_COLOUR
		CHECK(freerdp_hevc_context_get_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR_PATH) == 1,
		      "%s: not on the RDP convention path", st->name);
#endif
		dec_close(&d);
		enc_free(&e);
	}
}

/* ------------------------------------------------------------------------------------------ */
/* hdr suite                                                                                   */
/* ------------------------------------------------------------------------------------------ */

static void ycc_at(CVPixelBufferRef pb, BOOL p444, UINT32 x, UINT32 y, int* Y, int* Cb, int* Cr)
{
	const UINT16* yp = (const UINT16*)((const BYTE*)CVPixelBufferGetBaseAddressOfPlane(pb, 0) + y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0));
	const UINT32 cy = p444 ? y : y / 2, cx = p444 ? x : x / 2;
	const UINT16* cp = (const UINT16*)((const BYTE*)CVPixelBufferGetBaseAddressOfPlane(pb, 1) + cy * CVPixelBufferGetBytesPerRowOfPlane(pb, 1));
	*Y = yp[x] >> 6;
	*Cb = cp[2 * cx] >> 6;
	*Cr = cp[2 * cx + 1] >> 6;
}

static OSType engine_format(const STREAM* st)
{
	const BOOL p444 = is444(st->pf);
	if (st->ref.full)
		return p444 ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
	return p444 ? kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
}

static void run_hdr(UINT32 w, UINT32 h)
{
	const char* g = getenv("FREERDP_H264_METAL");
	const char* dth = getenv("FREERDP_H264_COLOUR_DITHER");
	const BOOL dither = !(dth && !strcmp(dth, "0"));
	printf("== hdr %ux%u (post-decode %s, dither %s)\n", w, h, g && !strcmp(g, "0") ? "CPU" : "GPU", dither ? "on" : "off");
	for (size_t i = 0; i < n_hdr; i++)
	{
		const STREAM* st = &hdr_streams[i];
		const BOOL p444 = is444(st->pf);
		ENC e;
		if (!encode(st, w, h, 3, &e))
		{
			printf("%s: not encodable here, skipped\n", st->name);
			enc_free(&e);
			continue;
		}
		DEC d;
		if (!dec_open(&d, w, h, p444))
		{
			printf("%s: decoder failed\n", st->name);
			g_fail++;
			continue;
		}
#if HAVE_COLOUR
		CHECK(freerdp_hevc_context_set_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 1), "HDR_OUTPUT");
#endif
		INT32 rc = 0;
		for (size_t f = 0; f < e.n; f++)
			rc = dec_au(&d, &e.aus[f], NULL, 0);
		printf("-- %s: rc %d", st->name, rc);
		print_colour(&d);
		printf("\n");
		CHECK(rc >= 0, "%s decode", st->name);
#if HAVE_COLOUR
		CHECK((int)freerdp_hevc_context_get_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR_PATH) == st->expectPath,
		      "%s: path %u, expected %d", st->name, freerdp_hevc_context_get_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_COLOUR_PATH),
		      st->expectPath);
#endif
		CVPixelBufferRef ref = ref_decode(&e, e.n - 1, engine_format(st));
		if (!ref)
		{
			printf("   reference decode failed\n");
			g_fail++;
			dec_close(&d);
			enc_free(&e);
			continue;
		}
		CVPixelBufferLockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
		/* 1. every pixel against the reference conversion of the same decoded samples */
		int maxd = 0;
		size_t ndiff = 0, n = 0;
		double sumd = 0;
		double maxde = 0;
		for (UINT32 y = 0; y < h; y++)
			for (UINT32 x = 0; x < w; x++)
			{
				int Y, Cb, Cr;
				ycc_at(ref, p444, x, y, &Y, &Cb, &Cr);
				double o[3];
				ref_srgb(&st->ref, Y, Cb, Cr, o);
				const BYTE* p = &d.out[(1ull * y * w + x) * 4];
				const double got[3] = { p[2], p[1], p[0] };
				for (int k = 0; k < 3; k++)
				{
					const int dd = abs((int)got[k] - (int)lround(o[k]));
					maxd = MAX(maxd, dd);
					ndiff += dd != 0;
					sumd += fabs(got[k] - o[k]);
				}
				n += 3;
				if ((x % 4) == 0 && (y % 4) == 0)
					maxde = fmax(maxde, de2000(o, got));
			}
		printf("   vs float64 reference (same decoded samples): max |code diff| %d, %.3f %% of samples differ, mean |err| %.3f codes, max dE00 %.2f\n",
		       maxd, 100.0 * (double)ndiff / (double)n, sumd / (double)n, maxde);
		CHECK(maxd <= (dither ? 1 : 1), "%s: code diff %d", st->name, maxd);
		/* 2. patch centres against the intended colour (end to end, incl. encoding) */
		const UINT32 band = h / 4, cw = w / 10;
		double worst = 0;
		const char* worstName = "";
		printf("   patch centres (intended -> shown sRGB, dE00):\n");
		for (int pi = 0; pi < 20; pi++)
		{
			const UINT32 cx0 = (UINT32)(pi % 10) * cw + cw / 2, cy0 = (UINT32)(pi / 10) * band + band / 2;
			double acc[3] = { 0 };
			for (int dy = -2; dy < 2; dy++)
				for (int dx = -2; dx < 2; dx++)
				{
					const BYTE* p = &d.out[(1ull * (cy0 + dy) * w + cx0 + dx) * 4];
					acc[0] += p[2] / 16.0;
					acc[1] += p[1] / 16.0;
					acc[2] += p[0] / 16.0;
				}
			const PATCH* P = (st->kind == K_SDR_2020) ? &kSdrPatches[pi] : &kHdrPatches[pi];
			double want[3];
			intended_srgb(st->kind, P->rgb, want);
			const double de = de2000(want, acc);
			if (de > worst)
			{
				worst = de;
				worstName = P->name;
			}
			if (pi < 20 && (getenv("VERBOSE") || pi % 1 == 0))
				printf("     %-15s (%5.1f,%5.1f,%5.1f) -> (%5.1f,%5.1f,%5.1f) dE %.2f\n", P->name, want[0], want[1], want[2], acc[0], acc[1],
				       acc[2], de);
		}
		printf("   worst patch dE00 %.2f (%s)\n", worst, worstName);
		/* 3. banding on the ramp rows: 8x8 box average of output vs of the unrounded reference */
		if (st->kind != K_SDR_2020)
		{
			double rms = 0, mx = 0;
			size_t m = 0;
			const UINT32 y0 = 2 * band + 8;
			for (UINT32 by = y0; by + 8 <= 3 * band - 8; by += 8)
				for (UINT32 bx = 0; bx + 8 <= w; bx += 8)
				{
					double sg = 0, sr = 0;
					for (UINT32 y = by; y < by + 8; y++)
						for (UINT32 x = bx; x < bx + 8; x++)
						{
							int Y, Cb, Cr;
							ycc_at(ref, p444, x, y, &Y, &Cb, &Cr);
							double o[3];
							ref_srgb(&st->ref, Y, Cb, Cr, o);
							sr += o[1];
							sg += d.out[(1ull * y * w + x) * 4 + 1];
						}
					const double err = fabs(sg - sr) / 64;
					rms += err * err;
					mx = fmax(mx, err);
					m++;
				}
			printf("   ramp banding (8x8 low-pass error, green): rms %.3f max %.3f codes\n", sqrt(rms / (double)m), mx);
		}
#if HAVE_COLOUR
		/* 4. the HDR plane (h264_context_convert_hdr), interleaved like the facade's (step 2) */
		UINT32* plane = calloc(2ull * w * h, sizeof(UINT32));
		const BOOL conv = freerdp_hevc_context_convert_hdr(d.hevc, plane, 2 * w, 0, 0, w, h, d.out, d.stride);
		int pmax = 0;
		size_t pdiff = 0;
		for (UINT32 y = 0; conv && y < h; y++)
			for (UINT32 x = 0; x < w; x++)
			{
				int Y, Cb, Cr;
				ycc_at(ref, p444, x, y, &Y, &Cb, &Cr);
				double o[3];
				ref_pq(&st->ref, Y, Cb, Cr, o);
				const UINT32 v = plane[(1ull * y * w + x) * 2];
				const int got[3] = { (int)(v & 1023), (int)((v >> 10) & 1023), (int)((v >> 20) & 1023) };
				for (int k = 0; k < 3; k++)
				{
					const int dd = abs(got[k] - (int)lround(o[k]));
					pmax = MAX(pmax, dd);
					pdiff += dd != 0;
				}
				if ((v >> 30) != 3 || plane[(1ull * y * w + x) * 2 + 1] != ((const UINT32*)d.out)[1ull * y * w + x])
					pmax = 9999; /* not written, or the SDR word is not the surface's pixel */
			}
		printf("   HDR plane (PQ BT.2020 10-bit): convert %s, max |code diff| %d, %.3f %% differ\n", conv ? "ok" : "FAILED", pmax,
		       100.0 * (double)pdiff / (3.0 * w * h));
		CHECK(conv && pmax <= 1, "%s: HDR plane diff %d", st->name, pmax);
		free(plane);
#endif
		CVPixelBufferUnlockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
		CVPixelBufferRelease(ref);
		dec_close(&d);
		enc_free(&e);
	}
}

/* ------------------------------------------------------------------------------------------ */
/* render: the HDR composite of hdr.md 3.3, offscreen                                          */
/* ------------------------------------------------------------------------------------------ */

/* The composite kernel the renderer step is to use (hdr.md 3.3): per desktop pixel, the HDR
 * plane where it is valid (alpha 3) and the SDR framebuffer still holds the value the decoder
 * wrote there; else the SDR pixel as PQ BT.2020 with SDR white at 203 nits. Output: a desktop
 * texture in RGB10A2 (PQ), presented in a CAMetalLayer with colorspace itur_2100_PQ. */
static NSString* const kCompositeSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "static inline float pq_oetf(float nits) {\n"
    "  const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;\n"
    "  const float y = pow(clamp(nits / 10000.0f, 0.0f, 1.0f), m1);\n"
    "  return pow((c1 + c2 * y) / (1.0f + c3 * y), m2);\n"
    "}\n"
    "static inline float srgb_dec(float v) { return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f); }\n"
    "kernel void hdrComposite(texture2d<float, access::read> sdr [[texture(0)]],\n"
    "                         texture2d<uint, access::read> hdr [[texture(1)]],\n"
    "                         texture2d<float, access::write> out [[texture(2)]],\n"
    "                         constant float& sdrWhiteNits [[buffer(0)]],\n"
    "                         uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= out.get_width() || p.y >= out.get_height()) return;\n"
    "  const float4 s = sdr.read(p);                       /* bgra8Unorm: .rgb = R, G, B */\n"
    "  const uint2 h = hdr.read(p).rg;                      /* rg32Uint: PQ word, expected BGRX */\n"
    "  const uint bgrx = uint(rint(s.b * 255.0f)) | (uint(rint(s.g * 255.0f)) << 8) | (uint(rint(s.r * 255.0f)) << 16);\n"
    "  if ((h.x >> 30) == 3u && (h.y & 0xFFFFFFu) == bgrx) {\n"
    "    out.write(float4(float(h.x & 1023u), float((h.x >> 10) & 1023u), float((h.x >> 20) & 1023u), 1023.0f) / 1023.0f, p);\n"
    "    return;\n"
    "  }\n"
    "  const float3 l = float3(srgb_dec(s.r), srgb_dec(s.g), srgb_dec(s.b));\n"
    "  const float3x3 m709to2020 = float3x3(float3(0.627403896f, 0.069097289f, 0.016391439f),\n"
    "                                       float3(0.329283038f, 0.919540395f, 0.088013308f),\n"
    "                                       float3(0.043313066f, 0.011362316f, 0.895595253f));\n"
    "  const float3 n = (m709to2020 * l) * sdrWhiteNits;\n"
    "  out.write(float4(pq_oetf(n.r), pq_oetf(n.g), pq_oetf(n.b), 1.0f), p);\n"
    "}\n";

static void run_render(UINT32 w, UINT32 h)
{
#if HAVE_COLOUR
	printf("== render (offscreen HDR composite) %ux%u\n", w, h);
	const STREAM* st = &hdr_streams[0]; /* PQ 4:2:0 */
	ENC e;
	if (!encode(st, w, h, 2, &e))
	{
		g_fail++;
		return;
	}
	DEC d;
	if (!dec_open(&d, w, h, FALSE) || !freerdp_hevc_context_set_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 1))
	{
		g_fail++;
		return;
	}
	for (size_t f = 0; f < e.n; f++)
		(void)dec_au(&d, &e.aus[f], NULL, 0);
	/* the facade's plane: [PQ word, expected BGRX] per pixel */
	UINT32* plane = calloc(2ull * w * h, sizeof(UINT32));
	CHECK(freerdp_hevc_context_convert_hdr(d.hevc, plane, 2 * w, 0, 0, w, h, d.out, d.stride), "convert_hdr");
	/* the right half of the SDR framebuffer is "overwritten" by SDR content afterwards */
	BYTE* sdr = malloc(4ull * w * h);
	memcpy(sdr, d.out, 4ull * w * h);
	for (UINT32 y = 0; y < h; y++)
		for (UINT32 x = w / 2; x < w; x++)
		{
			BYTE* p = &sdr[(1ull * y * w + x) * 4];
			p[0] = (BYTE)(x * 7);
			p[1] = (BYTE)(y * 3);
			p[2] = (BYTE)(x + y);
		}
	@autoreleasepool
	{
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		NSError* err = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:kCompositeSource options:nil error:&err];
		id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"hdrComposite"] error:&err];
		CHECK(pso != nil, "composite pipeline: %s", err.localizedDescription.UTF8String);
		MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
		td.storageMode = MTLStorageModeShared;
		id<MTLTexture> tS = [dev newTextureWithDescriptor:td];
		[tS replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:sdr bytesPerRow:4 * w];
		td.pixelFormat = MTLPixelFormatRG32Uint;
		id<MTLTexture> tH = [dev newTextureWithDescriptor:td];
		[tH replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:plane bytesPerRow:8 * w];
		td.pixelFormat = MTLPixelFormatRGB10A2Unorm;
		td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
		id<MTLTexture> tO = [dev newTextureWithDescriptor:td];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
		[enc setComputePipelineState:pso];
		[enc setTexture:tS atIndex:0];
		[enc setTexture:tH atIndex:1];
		[enc setTexture:tO atIndex:2];
		const float white = 203.0f;
		[enc setBytes:&white length:4 atIndex:0];
		[enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
		[enc endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		UINT32* outw = malloc(4ull * w * h);
		[tO getBytes:outw bytesPerRow:4 * w fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
		int maxH = 0, maxS = 0;
		size_t nH = 0, nS = 0;
		for (UINT32 y = 0; y < h; y++)
			for (UINT32 x = 0; x < w; x++)
			{
				const UINT32 v = outw[1ull * y * w + x];
				const int got[3] = { (int)(v & 1023), (int)((v >> 10) & 1023), (int)((v >> 20) & 1023) };
				if (x < w / 2)
				{
					const UINT32 pv = plane[(1ull * y * w + x) * 2];
					const int want[3] = { (int)(pv & 1023), (int)((pv >> 10) & 1023), (int)((pv >> 20) & 1023) };
					for (int k = 0; k < 3; k++)
						maxH = MAX(maxH, abs(got[k] - want[k]));
					nH++;
				}
				else
				{
					const BYTE* p = &sdr[(1ull * y * w + x) * 4];
					double l[3] = { srgb_dec(p[2] / 255.0), srgb_dec(p[1] / 255.0), srgb_dec(p[0] / 255.0) }, o[3];
					apply3(M_709_2020, l, o);
					for (int k = 0; k < 3; k++)
						maxS = MAX(maxS, abs(got[k] - (int)lround(1023 * pq_oetf(o[k] * 203.0))));
					nS++;
				}
			}
		printf("   HDR-plane pixels (left half, %zu): max |PQ code diff| %d (want 0)\n", nH, maxH);
		printf("   SDR pixels re-encoded to PQ (right half, %zu): max |PQ code diff| %d vs float64\n", nS, maxS);
		printf("   SDR white (255,255,255) -> PQ code %d (= 203 nits; 100-nit SDR white would be %d)\n",
		       (int)lround(1023 * pq_oetf(203)), (int)lround(1023 * pq_oetf(100)));
		CHECK(maxH == 0 && maxS <= 1, "composite");
		free(outw);
	}
	free(sdr);
	free(plane);
	dec_close(&d);
	enc_free(&e);
#else
	(void)w;
	(void)h;
	printf("render: engine without colour support, skipped\n");
#endif
}

/* ------------------------------------------------------------------------------------------ */
/* cost                                                                                        */
/* ------------------------------------------------------------------------------------------ */

static int cmpd(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return (x > y) - (x < y);
}

static void run_cost(UINT32 w, UINT32 h, int frames)
{
	const char* g = getenv("FREERDP_H264_METAL");
	printf("== cost %ux%u, %d frames (post-decode %s)\n", w, h, frames, g && !strcmp(g, "0") ? "CPU" : "GPU");
	const STREAM* list[] = { &sdr_streams[1], &sdr_streams[3], &hdr_streams[0], &hdr_streams[4] };
	for (size_t i = 0; i < sizeof(list) / sizeof(list[0]); i++)
	{
		const STREAM* st = list[i];
		ENC e;
		if (!encode(st, w, h, frames, &e))
		{
			printf("%-36s not encodable, skipped\n", st->name);
			enc_free(&e);
			continue;
		}
		DEC d;
		if (!dec_open(&d, w, h, is444(st->pf)))
			continue;
		double* t = calloc((size_t)frames, sizeof(double));
		for (int f = 0; f < frames; f++)
		{
			const double t0 = now_ms();
			(void)dec_au(&d, &e.aus[f], NULL, 0);
			t[f] = now_ms() - t0;
		}
		qsort(t + 2, (size_t)frames - 2, sizeof(double), cmpd);
		const int m = frames - 2;
		printf("%-36s decode+convert ms/frame: p50 %.2f p95 %.2f (first %.1f)\n", st->name, t[2 + m / 2], t[2 + (m * 95) / 100], t[0]);
		free(t);
		dec_close(&d);
		enc_free(&e);
	}
}

/* odd rectangles through the HDR path (CPU and GPU), HDR plane clipping */
static void run_edge(UINT32 w, UINT32 h)
{
	printf("== edge %ux%u\n", w, h);
	for (size_t i = 0; i < n_hdr; i++)
	{
		const STREAM* st = &hdr_streams[i];
		ENC e;
		if (!encode(st, w, h, 4, &e))
		{
			enc_free(&e);
			continue;
		}
		DEC d;
		if (!dec_open(&d, w, h, is444(st->pf)))
		{
			g_fail++;
			continue;
		}
#if HAVE_COLOUR
		(void)freerdp_hevc_context_set_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 1);
#endif
		const RECTANGLE_16 rr[5] = { { 1, 3, (UINT16)(w / 3 + 1), (UINT16)(h / 2 + 1) },
			                         { (UINT16)(w / 2), 0, (UINT16)(w - 3), (UINT16)(h / 4) },
			                         { 0, (UINT16)(h - 7), 13, (UINT16)h },
			                         { (UINT16)(w - 1), (UINT16)(h - 1), (UINT16)w, (UINT16)h },
			                         { 5, 5, 6, 6 } };
		int bad = 0;
		for (size_t f = 0; f < e.n; f++)
			bad += dec_au(&d, &e.aus[f], (f % 2) ? rr : NULL, 5) < 0;
#if HAVE_COLOUR
		/* destination smaller than the picture, negative and positive offsets */
		const UINT32 pw = w / 2 + 3, ph = h / 2 + 1;
		UINT32* plane = calloc(2ull * pw * ph, sizeof(UINT32));
		const BOOL a = freerdp_hevc_context_convert_hdr(d.hevc, plane, 2 * pw, -5, -3, pw, ph, d.out, d.stride);
		const BOOL b = freerdp_hevc_context_convert_hdr(d.hevc, plane, 2 * pw, (INT32)pw - 4, (INT32)ph - 2, pw, ph, d.out, d.stride);
		const BOOL c = freerdp_hevc_context_convert_hdr(d.hevc, plane, 2 * pw, (INT32)pw + 10, 0, pw, ph, NULL, 0);
		free(plane);
		printf("%-28s decode failures %d, plane clip calls %d %d %d\n", st->name, bad, a, b, c);
		CHECK(bad == 0 && a && b && c, "%s edge", st->name);
#else
		printf("%-28s decode failures %d\n", st->name, bad);
#endif
		dec_close(&d);
		enc_free(&e);
	}
}

#if defined(NARU_FACADE_TEST)
/* The facade (Sources/NaruEngine/naru_colour.c, linked in) with a fake RDPGFX surface around a real
 * decoder context: colour info, HDR plane production / placement / freeing. */
static gdiGfxSurface* g_fake_surface;
static void* fake_get_surface(RdpgfxClientContext* ctx, UINT16 id)
{
	(void)ctx;
	(void)id;
	return g_fake_surface;
}

static void run_facade(UINT32 w, UINT32 h)
{
	printf("== facade %ux%u\n", w, h);
	const UINT32 ox = 16, oy = 8, W = w + 32, H = h + 16; /* surface at (16,8) of a larger desktop */
	const STREAM* list[] = { &hdr_streams[0], &sdr_streams[0], &hdr_streams[2] };
	for (size_t i = 0; i < 3; i++)
	{
		const STREAM* st = list[i];
		ENC e;
		if (!encode(st, w, h, 3, &e))
		{
			g_fail++;
			continue;
		}
		DEC d;
		if (!dec_open(&d, w, h, FALSE))
		{
			g_fail++;
			continue;
		}
		naru_session* s = calloc(1, sizeof(naru_session));
		rdpContext ctx = { 0 };
		rdpGdi gdi = { 0 };
		gdi.width = W;
		gdi.height = H;
		ctx.gdi = &gdi;
		s->context = &ctx;
		gdiGfxSurface surface = { 0 };
		surface.surfaceId = 1;
		surface.width = surface.mappedWidth = surface.outputTargetWidth = w;
		surface.height = surface.mappedHeight = surface.outputTargetHeight = h;
		surface.outputMapped = TRUE;
		surface.outputOriginX = ox;
		surface.outputOriginY = oy;
		surface.data = d.out;
		surface.scanline = d.stride;
		surface.hevc = d.hevc;
		g_fake_surface = &surface;
		RdpgfxClientContext gfx = { 0 };
		gfx.GetSurfaceData = fake_get_surface;
		naru_session_set_hdr_output(s, true);
		RDPGFX_SURFACE_COMMAND cmd = { 0 };
		cmd.surfaceId = 1;
		cmd.codecId = RDPGFX_CODECID_HEVC420;
		cmd.right = w;
		cmd.bottom = h;
		for (size_t f = 0; f < e.n; f++)
		{
			(void)dec_au(&d, &e.aus[f], NULL, 0);
			naru_colour_surface_command(s, &gfx, &cmd, CHANNEL_RC_OK);
		}
		naru_colour_info info;
		const bool known = naru_session_get_colour_info(s, &info);
		naru_hdr_plane plane;
		const bool locked = naru_session_lock_hdr_plane(s, &plane, true);
		int bad = 0;
		if (locked)
		{
			for (UINT32 y = 0; y < h; y++)
				for (UINT32 x = 0; x < w; x++)
				{
					const uint32_t* t = &plane.texels[(size_t)(y + oy) * plane.stride + 2 * (x + ox)];
					bad += ((t[0] >> 30) != 3) || (t[1] != ((const UINT32*)d.out)[(size_t)y * w + x]);
				}
			bad += plane.texels[0] != 0; /* outside the surface: untouched */
			naru_session_unlock_hdr_plane(s);
		}
		printf("%-28s known %d path %d summary \"%s\" hdr_output %d | plane %s %ux%u dirty (%d,%d %dx%d) active %d, %d bad texels\n",
		       st->name, known, info.path, info.summary, info.hdr_output, locked ? "yes" : "no", plane.width, plane.height,
		       plane.dirty.x, plane.dirty.y, plane.dirty.w, plane.dirty.h, plane.active, bad);
		if (st->expectPath >= 2)
			CHECK(known && locked && plane.width == W && plane.height == H && bad == 0 && plane.dirty.x == (int)ox &&
			          plane.dirty.w == (int)w && info.hdr_output,
			      "%s facade plane", st->name);
		else
			CHECK(known && info.path == 1 && !strcmp(info.summary, "8-bit BT.709 SDR"), "%s facade SDR", st->name);
		/* off: the plane goes away and the summary says SDR */
		naru_session_set_hdr_mode(s, NARU_HDR_OFF);
		naru_colour_surface_command(s, &gfx, &cmd, CHANNEL_RC_OK);
		const bool still = naru_session_lock_hdr_plane(s, &plane, false);
		if (still)
			naru_session_unlock_hdr_plane(s);
		(void)naru_session_get_colour_info(s, &info);
		printf("%-28s after OFF: plane %s, summary \"%s\"\n", "", still ? "STILL THERE" : "freed", info.summary);
		CHECK(!still && !info.hdr_output, "%s off", st->name);
		naru_colour_session_free(s);
		free(s);
		dec_close(&d);
		enc_free(&e);
	}
}
#endif

static void run_leak(int n)
{
	printf("== leak %d cycles\n", n);
	for (int c = 0; c < n; c++)
	{
		const STREAM* list[] = { &sdr_streams[0], &sdr_streams[3], &hdr_streams[0], &hdr_streams[1] };
		for (size_t i = 0; i < 4; i++)
		{
			ENC e;
			if (!encode(list[i], 256, 128, 2, &e))
			{
				enc_free(&e);
				continue;
			}
			DEC d;
			if (dec_open(&d, 256, 128, is444(list[i]->pf)))
			{
#if HAVE_COLOUR
				(void)freerdp_hevc_context_set_option(d.hevc, FREERDP_HEVC_CONTEXT_OPTION_HDR_OUTPUT, 1);
#endif
				for (size_t f = 0; f < e.n; f++)
					(void)dec_au(&d, &e.aus[f], NULL, 0);
#if HAVE_COLOUR
				UINT32* plane = calloc(2 * 256 * 128, 4);
				(void)freerdp_hevc_context_convert_hdr(d.hevc, plane, 512, 0, 0, 256, 128, d.out, d.stride);
				free(plane);
#endif
			}
			dec_close(&d);
			enc_free(&e);
		}
	}
	printf("leak cycles done\n");
}

/* dump DIR W H: synthetic HDR streams + independent float64 references for the renderer test
 * (build/hdr-tests/present). Per stream <i>: s<i>.aus = frames as [u32 length][Annex-B bytes],
 * s<i>.ref = float32 R'G'B' PQ BT.2020 code values (0..1023, unrounded) per pixel of the last
 * frame (ref_pq on this program's own VideoToolbox decode of the same bytes), s<i>.txt = name,
 * size, expected colour path and the 20 patch rectangles (content_linear layout). */
static void run_dump(const char* dir, UINT32 w, UINT32 h)
{
	const size_t which[] = { 0, 1, 2 }; /* PQ 10-bit, HLG 10-bit, SDR BT.2020 10-bit (4:2:0) */
	for (size_t k = 0; k < sizeof(which) / sizeof(which[0]); k++)
	{
		const STREAM* st = &hdr_streams[which[k]];
		ENC e;
		if (!encode(st, w, h, 3, &e))
		{
			g_fail++;
			continue;
		}
		char path[1024];
		(void)snprintf(path, sizeof(path), "%s/s%zu.aus", dir, k);
		FILE* f = fopen(path, "wb");
		for (size_t i = 0; f && i < e.n; i++)
		{
			const uint32_t n = (uint32_t)e.aus[i].size;
			(void)fwrite(&n, 4, 1, f);
			(void)fwrite(e.aus[i].data, 1, n, f);
		}
		if (f)
			(void)fclose(f);
		CVPixelBufferRef ref = ref_decode(&e, e.n - 1, engine_format(st));
		if (!ref)
		{
			g_fail++;
			enc_free(&e);
			continue;
		}
		CVPixelBufferLockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
		float* out = malloc(12ull * w * h);
		for (UINT32 y = 0; y < h; y++)
			for (UINT32 x = 0; x < w; x++)
			{
				int Y, Cb, Cr;
				ycc_at(ref, is444(st->pf), x, y, &Y, &Cb, &Cr);
				double o[3];
				ref_pq(&st->ref, Y, Cb, Cr, o);
				for (int c = 0; c < 3; c++)
					out[(1ull * y * w + x) * 3 + c] = (float)o[c];
			}
		CVPixelBufferUnlockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
		CVPixelBufferRelease(ref);
		(void)snprintf(path, sizeof(path), "%s/s%zu.ref", dir, k);
		f = fopen(path, "wb");
		if (f)
		{
			(void)fwrite(out, 12, 1ull * w * h, f);
			(void)fclose(f);
		}
		free(out);
		(void)snprintf(path, sizeof(path), "%s/s%zu.txt", dir, k);
		f = fopen(path, "w");
		if (f)
		{
			const PATCH* patches = st->kind == K_SDR_2020 ? kSdrPatches : kHdrPatches;
			fprintf(f, "name %s\nsize %u %u\npath %d\nframes %zu\n", st->name, w, h, st->expectPath, e.n);
			const UINT32 band = h / 4, cw = w / 10;
			for (int i = 0; i < 20; i++)
				fprintf(f, "patch %d %u %u %u %u %s\n", i, (i % 10) * cw, (i / 10) * band, (i % 10 + 1) * cw,
				        (i / 10 + 1) * band, patches[i].name);
			(void)fclose(f);
		}
		printf("dumped %s (%zu frames)\n", st->name, e.n);
		enc_free(&e);
	}
}

int main(int argc, char** argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	init_matrices();
	init_streams();
	if (argc < 2)
	{
		printf("usage: colourtest sdrhash|hdr|render W H | cost W H N | leak N\n");
		return 2;
	}
	if (!strcmp(argv[1], "dump"))
	{
		if (argc < 5)
			return 2;
		@autoreleasepool
		{
			run_dump(argv[2], (UINT32)atoi(argv[3]), (UINT32)atoi(argv[4]));
		}
		printf("dump: %d failure(s)\n", g_fail);
		return g_fail ? 1 : 0;
	}
	const UINT32 w = argc > 2 ? (UINT32)atoi(argv[2]) : 1280, h = argc > 3 ? (UINT32)atoi(argv[3]) : 720;
	@autoreleasepool
	{
		if (!strcmp(argv[1], "sdrhash"))
			run_sdrhash(w, h);
		else if (!strcmp(argv[1], "hdr"))
			run_hdr(w, h);
		else if (!strcmp(argv[1], "render"))
			run_render(w, h);
		else if (!strcmp(argv[1], "cost"))
			run_cost(w, h, argc > 4 ? atoi(argv[4]) : 30);
#if defined(NARU_FACADE_TEST)
		else if (!strcmp(argv[1], "facade"))
			run_facade(w, h);
#endif
		else if (!strcmp(argv[1], "edge"))
			run_edge(w, h);
		else if (!strcmp(argv[1], "leak"))
			run_leak(argc > 2 ? atoi(argv[2]) : 10);
	}
	printf("%s: %d failure(s)\n", argv[1], g_fail);
	return g_fail ? 1 : 0;
}
