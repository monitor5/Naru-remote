// Unit tests for naru_clip_convert.c and naru_clip_image.m. Exit code 0 = all pass.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "naru_clip_convert.h"
#include "naru_clip_image.h"
#include "NaruEngineTestCases.h"

static int g_fail = 0, g_pass = 0;

static void check(bool ok, const char* fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	printf("%s ", ok ? "PASS" : "FAIL");
	vprintf(fmt, ap);
	printf("\n");
	va_end(ap);
	if (ok)
		g_pass++;
	else
		g_fail++;
}

static void dump(const char* label, const uint8_t* p, size_t n)
{
	printf("    %s (%zu):", label, n);
	for (size_t i = 0; i < n && i < 96; i++)
		printf(" %02X", p[i]);
	printf("\n");
}

static bool bytes_eq(const char* name, const uint8_t* got, size_t gn, const uint8_t* exp, size_t en)
{
	const bool ok = got && gn == en && memcmp(got, exp, en) == 0;
	check(ok, "%s", name);
	if (!ok)
	{
		if (got)
			dump("got", got, gn);
		dump("exp", exp, en);
	}
	return ok;
}

/* ---- text ------------------------------------------------------------------------ */

static void u16le(const uint16_t* units, size_t n, uint8_t* out)
{
	for (size_t i = 0; i < n; i++)
	{
		out[2 * i] = (uint8_t)units[i];
		out[2 * i + 1] = (uint8_t)(units[i] >> 8);
	}
}

static void to_win(const char* name, const char* in, size_t inlen, const uint16_t* exp, size_t en)
{
	uint8_t expb[512];
	u16le(exp, en, expb);
	size_t n = 0;
	uint8_t* out = naru_utf8_to_cf_unicodetext(in, inlen, &n);
	bytes_eq(name, out, n, expb, en * 2);
	free(out);
}

static void from_win_units(const char* name, const uint16_t* units, size_t un, const char* exp)
{
	uint8_t b[512];
	u16le(units, un, b);
	size_t n = 0;
	char* out = naru_cf_unicodetext_to_utf8(b, un * 2, &n);
	bytes_eq(name, (uint8_t*)out, n, (const uint8_t*)exp, strlen(exp));
	check(out && out[n] == 0, "%s: NUL terminated", name);
	free(out);
}

static void test_text(void)
{
	printf("== text ==\n");
	{
		const char* s = "안녕하세요 세계";
		const uint16_t e[] = { 0xC548, 0xB155, 0xD558, 0xC138, 0xC694, 0x20, 0xC138, 0xACC4, 0 };
		to_win("utf8->utf16 Korean", s, strlen(s), e, 9);
		from_win_units("utf16->utf8 Korean", e, 9, s);
	}
	{
		const char* s = "😀👩‍💻x";
		const uint16_t e[] = { 0xD83D, 0xDE00, 0xD83D, 0xDC69, 0x200D, 0xD83D, 0xDCBB, 'x', 0 };
		to_win("utf8->utf16 emoji + ZWJ (surrogate pairs)", s, strlen(s), e, 9);
		from_win_units("utf16->utf8 emoji + ZWJ", e, 9, s);
	}
	{
		const char* s = "a\nb\r\nc\rd\n";
		const uint16_t e[] = { 'a', 13, 10, 'b', 13, 10, 'c', 13, 10, 'd', 13, 10, 0 };
		to_win("utf8->utf16 LF / CRLF / lone CR -> CRLF", s, strlen(s), e, 13);
	}
	{
		const char s[] = "ab\0cd";
		const uint16_t e[] = { 'a', 'b', 0 };
		to_win("utf8->utf16 stops at embedded NUL", s, 5, e, 3);
	}
	{
		const uint16_t e[] = { 0 };
		to_win("utf8->utf16 empty", "", 0, e, 1);
		to_win("utf8->utf16 NULL,0", NULL, 0, e, 1);
	}
	{
		const char* s = "a\xFF" "b\xC0\xAF" "c\xED\xA0\x80" "d\xF4\x90\x80\x80" "e\xE2\x82";
		const uint16_t e[] = { 'a', 0xFFFD, 'b', 0xFFFD, 0xFFFD, 'c', 0xFFFD, 0xFFFD, 0xFFFD, 'd',
			                   0xFFFD, 0xFFFD, 0xFFFD, 0xFFFD, 'e', 0xFFFD, 0 };
		to_win("utf8->utf16 invalid UTF-8 -> U+FFFD (bad byte, overlong, surrogate, >10FFFF, "
		       "truncated)",
		       s, strlen(s), e, 17);
	}
	{
		const char* s = "\xE2\x82" "A";
		const uint16_t e[] = { 0xFFFD, 'A', 0 };
		to_win("utf8->utf16 truncated sequence does not swallow next char", s, strlen(s), e, 3);
	}
	{
		const uint16_t u[] = { 'a', 13, 10, 'b', 13, 'c', 10, 'd', 0 };
		from_win_units("utf16->utf8 CRLF->LF, lone CR and LF kept", u, 9, "a\nb\rc\nd");
	}
	{
		const uint16_t u[] = { 0xD800, 'x', 0xDC00, 'y', 0xD83D };
		from_win_units("utf16->utf8 unpaired surrogates -> U+FFFD", u, 5,
		               "\xEF\xBF\xBDx\xEF\xBF\xBDy\xEF\xBF\xBD");
	}
	{
		const uint16_t u[] = { 0xFEFF, 'h', 'i', 0, 'z' };
		from_win_units("utf16->utf8 BOM dropped, stops at NUL", u, 5, "hi");
	}
	{
		/* no terminator at all, and an odd trailing byte after it */
		const uint16_t u[] = { 0xD55C, 0xAE00, 0xD83D, 0xDE00 };
		from_win_units("utf16->utf8 Korean + emoji, missing NUL", u, 4, "한글😀");
		uint8_t b[16];
		u16le(u, 4, b);
		b[8] = 0x41;
		size_t n = 0;
		char* o = naru_cf_unicodetext_to_utf8(b, 9, &n);
		check(o && n == strlen("한글😀") && !memcmp(o, "한글😀", n) && o[n] == 0,
		      "utf16->utf8 missing NUL + odd byte count");
		free(o);
		/* surrogate pair cut by the odd byte count: high surrogate alone -> U+FFFD */
		o = naru_cf_unicodetext_to_utf8(b, 7, &n);
		check(o && n == strlen("한글") + 3 && !memcmp(o + n - 3, "\xEF\xBF\xBD", 3),
		      "utf16->utf8 pair cut by odd length -> U+FFFD");
		free(o);
	}
	{
		const uint16_t u[] = { 0 };
		from_win_units("utf16->utf8 empty", u, 1, "");
		size_t n = 7;
		char* o = naru_cf_unicodetext_to_utf8(NULL, 0, &n);
		check(o && n == 0 && o[0] == 0, "utf16->utf8 NULL,0 -> empty string");
		free(o);
	}
	{
		const uint8_t b[] = { 'h', 0, 'i', 0, 'x' };
		size_t n = 0;
		char* o = naru_cf_unicodetext_to_utf8(b, 5, &n);
		bytes_eq("utf16->utf8 odd byte count ignores trailing byte", (uint8_t*)o, n,
		         (const uint8_t*)"hi", 2);
		free(o);
	}
	{
		const char* s = "줄1\r\n줄2\n🎉 끝\r";
		size_t wb = 0, n = 0;
		uint8_t* w = naru_utf8_to_cf_unicodetext(s, strlen(s), &wb);
		char* back = naru_cf_unicodetext_to_utf8(w, wb, &n);
		bytes_eq("utf8->utf16->utf8 round trip normalises to LF", (uint8_t*)back, n,
		         (const uint8_t*)"줄1\n줄2\n🎉 끝\n", strlen("줄1\n줄2\n🎉 끝\n"));
		free(w);
		free(back);
	}
	{
		const uint8_t b[] = { 0x80, 0x81, 0x93, 0xE9, 0x9F, '\r', '\n', 'x', '\r', 'y', 0, 'z' };
		size_t n = 0;
		char* o = naru_cf_text_to_utf8(b, sizeof(b), &n);
		const char* e = "€\xEF\xBF\xBD“éŸ\nx\ry";
		bytes_eq("CF_TEXT cp1252 0x80-0x9F, undefined -> FFFD, CRLF -> LF, stops at NUL",
		         (uint8_t*)o, n, (const uint8_t*)e, strlen(e));
		free(o);
	}
}

/* ---- HTML ------------------------------------------------------------------------ */

static long hdr_val(const uint8_t* d, const char* key)
{
	const char* p = strstr((const char*)d, key);
	return p ? strtol(p + strlen(key), NULL, 10) : -999;
}

static void parse_eq(const char* name, const char* cf, size_t n, const char* exp)
{
	size_t on = 0;
	char* o = naru_cf_html_to_html((const uint8_t*)cf, n, &on);
	bytes_eq(name, (uint8_t*)o, on, (const uint8_t*)exp, strlen(exp));
	free(o);
}

/* Builds a CF_HTML the way Windows producers do, filling in byte offsets. `tmpl` uses
 * %S %E %s %e as 10-wide placeholders for StartHTML, EndHTML, StartFragment, EndFragment
 * and {html} / {frag} markers. Returns malloc'ed data + trailing NUL. */
static char* make_cf_html(const char* header_tmpl, const char* doc_before, const char* frag,
                          const char* doc_after, size_t* out_len)
{
	char hdr[1024];
	snprintf(hdr, sizeof(hdr), header_tmpl, 0L, 0L, 0L, 0L);
	const size_t hl = strlen(hdr);
	const long sh = (long)hl;
	const long sf = sh + (long)strlen(doc_before);
	const long ef = sf + (long)strlen(frag);
	const long eh = ef + (long)strlen(doc_after);
	snprintf(hdr, sizeof(hdr), header_tmpl, sh, eh, sf, ef);
	const size_t total = (size_t)eh + 1;
	char* out = malloc(total);
	snprintf(out, total, "%s%s%s%s", hdr, doc_before, frag, doc_after);
	*out_len = total;
	return out;
}

static void test_html(void)
{
	printf("== html ==\n");
	const char* frag = "<p style=\"color:red\">안녕하세요 <b>세계</b> 😀👩‍💻 &amp; café</p>";
	size_t n = 0;
	uint8_t* cf = naru_html_to_cf_html(frag, strlen(frag), &n);
	check(cf != NULL, "generate CF_HTML");
	if (cf)
	{
		printf("    header: %.*s", 105, (const char*)cf);
		check(memcmp(cf, "Version:0.9\r\nStartHTML:0000000105\r\nEndHTML:", 43) == 0,
		      "header starts with Version:0.9 / StartHTML:0000000105");
		const long sh = hdr_val(cf, "StartHTML:"), eh = hdr_val(cf, "EndHTML:");
		const long sf = hdr_val(cf, "StartFragment:"), ef = hdr_val(cf, "EndFragment:");
		check(sh == 105 && memcmp(cf + sh, "<html>", 6) == 0, "StartHTML -> \"<html>\"");
		check(sf >= 20 && memcmp(cf + sf - 20, "<!--StartFragment-->", 20) == 0,
		      "StartFragment points right after <!--StartFragment-->");
		check(ef > sf && memcmp(cf + ef, "<!--EndFragment-->", 18) == 0,
		      "EndFragment points at <!--EndFragment-->");
		check((size_t)(ef - sf) == strlen(frag) && memcmp(cf + sf, frag, strlen(frag)) == 0,
		      "bytes [StartFragment,EndFragment) == fragment (UTF-8 byte offsets, %zu bytes)",
		      strlen(frag));
		check((size_t)eh == n - 1 && memcmp(cf + eh - 7, "</html>", 7) == 0 && cf[n - 1] == 0,
		      "EndHTML points after </html>, one NUL follows (not counted)");
		check(strstr((char*)cf, "StartFragment:0000000") != NULL &&
		          strstr((char*)cf, "EndHTML:0000000") != NULL,
		      "offsets are 10-digit zero padded");
		parse_eq("parse own output -> identical fragment", (char*)cf, n, frag);
		parse_eq("parse own output without trailing NUL", (char*)cf, n - 1, frag);
	}
	free(cf);

	{
		const char* in = "\xEF\xBB\xBF<b>x</b>";
		uint8_t* c = naru_html_to_cf_html(in, strlen(in), &n);
		parse_eq("generator strips leading UTF-8 BOM", (char*)c, n, "<b>x</b>");
		free(c);
		const char* full = "<html><body><i>doc</i></body></html>";
		c = naru_html_to_cf_html(full, strlen(full), &n);
		parse_eq("full document wrapped as fragment, round trips", (char*)c, n, full);
		free(c);
		c = naru_html_to_cf_html("", 0, &n);
		parse_eq("empty fragment", (char*)c, n, "");
		free(c);
	}

	/* Chrome on Windows */
	{
		const char* f = "<span style=\"color: rgb(32, 33, 36);\">한국어 텍스트 🇰🇷 복사</span>";
		char* d = make_cf_html("Version:0.9\r\nStartHTML:%010ld\r\nEndHTML:%010ld\r\n"
		                       "StartFragment:%010ld\r\nEndFragment:%010ld\r\n"
		                       "SourceURL:https://ko.wikipedia.org/wiki/%%ED%%95%%9C\r\n",
		                       "<html>\r\n<body>\r\n<!--StartFragment-->", f,
		                       "<!--EndFragment-->\r\n</body>\r\n</html>", &n);
		parse_eq("Chrome sample with SourceURL", d, n, f);
		free(d);
	}
	/* Word style: Version:1.0, StartSelection, head with meta, offsets in other order */
	{
		const char* f = "<p class=MsoNormal><span lang=KO>회의록 – 2026년 12월</span><o:p></o:p></p>";
		char* d = make_cf_html(
		    "Version:1.0\r\nStartHTML:%010ld\r\nEndHTML:%010ld\r\nStartFragment:%010ld\r\n"
		    "EndFragment:%010ld\r\nStartSelection:0000000000\r\nEndSelection:0000000000\r\n",
		    "<html xmlns:o=\"urn:schemas-microsoft-com:office:office\">\r\n<head>\r\n"
		    "<meta http-equiv=Content-Type content=\"text/html; charset=utf-8\">\r\n"
		    "<style>p.MsoNormal{margin:0cm;}</style>\r\n</head>\r\n<body lang=KO>\r\n"
		    "<!--StartFragment-->",
		    f, "<!--EndFragment-->\r\n</body>\r\n</html>", &n);
		parse_eq("Word-style sample with <head>", d, n, f);
		free(d);
	}
	/* LF-only header, keys in a different order */
	{
		const char* f = "<b>줄바꿈 LF 🙂</b>";
		char* d = make_cf_html("Version:0.9\nStartHTML:%010ld\nEndHTML:%010ld\n"
		                       "StartFragment:%010ld\nEndFragment:%010ld\n",
		                       "<html><body><!--StartFragment-->", f,
		                       "<!--EndFragment--></body></html>", &n);
		parse_eq("LF-only header", d, n, f);
		free(d);
	}
	/* Bogus offsets -> fall back to the comments */
	{
		const char* d = "Version:0.9\r\nStartHTML:0000000000\r\nEndHTML:0000009999\r\n"
		                "StartFragment:0000005000\r\nEndFragment:0000009000\r\n"
		                "<html><body><!--StartFragment--><i>깨진 오프셋 ✅</i><!--EndFragment--></body></html>";
		parse_eq("bogus offsets fall back to fragment comments", d, strlen(d) + 1,
		         "<i>깨진 오프셋 ✅</i>");
		const char* d2 = "Version:0.9\r\nStartHTML:-1\r\nEndHTML:-1\r\nStartFragment:-1\r\n"
		                 "EndFragment:-1\r\n<html><body><!--startfragment -->X<!-- EndFragment --></body></html>";
		parse_eq("-1 offsets, case-insensitive comments", d2, strlen(d2), "X");
		const char* d3 = "Version:0.9\r\nStartFragment:0000000010\r\nEndFragment:0000000005\r\n"
		                 "<html><body><!--StartFragment-->Y<!--EndFragment--></body></html>";
		parse_eq("start > end, missing StartHTML/EndHTML", d3, strlen(d3), "Y");
	}
	/* Only StartHTML/EndHTML valid, no comments */
	{
		const char* body = "<html><body>도큐먼트</body></html>";
		char hdr[256];
		snprintf(hdr, sizeof(hdr),
		         "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:-1\r\n"
		         "EndFragment:-1\r\n",
		         0, 0);
		const int hl = (int)strlen(hdr);
		snprintf(hdr, sizeof(hdr),
		         "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:-1\r\n"
		         "EndFragment:-1\r\n",
		         hl, hl + (int)strlen(body));
		char buf[512];
		snprintf(buf, sizeof(buf), "%s%s", hdr, body);
		parse_eq("fallback to StartHTML/EndHTML", buf, strlen(buf), body);
	}
	parse_eq("no header at all -> everything", "<p>plain</p>", 12, "<p>plain</p>");
	parse_eq("header only, no offsets -> everything after header",
	         "Version:0.9\r\nSourceURL:about:blank\r\n<p>z</p>\0\0", 46, "<p>z</p>");
	parse_eq("empty input", "", 0, "");
	{
		const char* d = "Version:0.9\r\nStartFragment:0000099999";
		size_t on = 0;
		char* o = naru_cf_html_to_html((const uint8_t*)d, strlen(d), &on);
		check(o != NULL, "truncated header does not crash (got %zu bytes)", on);
		free(o);
	}
}

/* ---- images ---------------------------------------------------------------------- */

static NSData* encode_cg(CGImageRef img, CFStringRef type)
{
	NSMutableData* d = [NSMutableData data];
	CGImageDestinationRef dst =
	    CGImageDestinationCreateWithData((__bridge CFMutableDataRef)d, type, 1, NULL);
	CGImageDestinationAddImage(dst, img, NULL);
	CGImageDestinationFinalize(dst);
	CFRelease(dst);
	return d;
}

/* PNG (or other type) from straight RGBA. */
static NSData* make_image(uint32_t w, uint32_t h, const uint8_t* rgba, bool alpha, CFStringRef type)
{
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	NSData* px = [NSData dataWithBytes:rgba length:(size_t)w * h * 4];
	CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)px);
	CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
	                               (alpha ? kCGImageAlphaLast : kCGImageAlphaNoneSkipLast) |
	                                   kCGBitmapByteOrder32Big,
	                               prov, NULL, false, kCGRenderingIntentDefault);
	NSData* out = encode_cg(img, type);
	CGImageRelease(img);
	CGDataProviderRelease(prov);
	CGColorSpaceRelease(cs);
	return out;
}

/* Decodes with ImageIO into straight RGBA (malloc'ed). Reads the decoded bitmap directly
 * when it is 8-bit RGBA/RGBX (no premultiplied rendering), else converts. */
static uint8_t* decode_image(const uint8_t* data, size_t len, uint32_t* w, uint32_t* h,
                             const char** how)
{
	NSData* d = [NSData dataWithBytes:data length:len];
	CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
	if (!src)
		return NULL;
	CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
	CFRelease(src);
	if (!img)
		return NULL;
	*w = (uint32_t)CGImageGetWidth(img);
	*h = (uint32_t)CGImageGetHeight(img);
	uint8_t* out = malloc((size_t)*w * *h * 4);
	const CGImageAlphaInfo ai = CGImageGetAlphaInfo(img);
	const CGBitmapInfo bo = CGImageGetBitmapInfo(img) & kCGBitmapByteOrderMask;
	const size_t bpc = CGImageGetBitsPerComponent(img), bpp = CGImageGetBitsPerPixel(img);
	const bool big = bo == kCGBitmapByteOrderDefault || bo == kCGBitmapByteOrder32Big;
	const bool fp = (CGImageGetBitmapInfo(img) & kCGBitmapFloatComponents) != 0;
	CFDataRef raw = CGDataProviderCopyData(CGImageGetDataProvider(img));
	const uint8_t* r = CFDataGetBytePtr(raw);
	const size_t stride = CGImageGetBytesPerRow(img);
	if (bpc == 8 && !fp && big && (bpp == 32 || bpp == 24) &&
	    (ai == kCGImageAlphaLast || ai == kCGImageAlphaPremultipliedLast ||
	     ai == kCGImageAlphaNoneSkipLast || ai == kCGImageAlphaNone))
	{
		const size_t comps = bpp / 8;
		for (uint32_t y = 0; y < *h; y++)
			for (uint32_t x = 0; x < *w; x++)
			{
				const uint8_t* s = r + y * stride + x * comps;
				uint8_t* o = out + ((size_t)y * *w + x) * 4;
				uint8_t a = (comps == 4 && (ai == kCGImageAlphaLast ||
				                            ai == kCGImageAlphaPremultipliedLast))
				                ? s[3]
				                : 255;
				for (int c = 0; c < 3; c++)
				{
					unsigned v = s[c];
					if (ai == kCGImageAlphaPremultipliedLast && a > 0)
						v = (v * 255 + a / 2) / a;
					o[c] = (uint8_t)(v > 255 ? 255 : v);
				}
				o[3] = a;
			}
		*how = ai == kCGImageAlphaPremultipliedLast ? "raw premultiplied RGBA" : "raw RGBA";
	}
	else
	{
		/* render 16-bit premultiplied, then un-premultiply */
		CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		uint16_t* tmp = calloc((size_t)*w * *h * 4, 2);
		CGContextRef ctx = CGBitmapContextCreate(tmp, *w, *h, 16, *w * 8, cs,
		                                         kCGImageAlphaPremultipliedLast |
		                                             kCGBitmapByteOrder16Little);
		CGContextSetBlendMode(ctx, kCGBlendModeCopy);
		CGContextDrawImage(ctx, CGRectMake(0, 0, *w, *h), img);
		for (size_t i = 0; i < (size_t)*w * *h; i++)
		{
			const double a = tmp[4 * i + 3] / 65535.0;
			for (int c = 0; c < 3; c++)
			{
				double v = a > 0 ? tmp[4 * i + c] / 65535.0 / a : 0;
				out[4 * i + c] = (uint8_t)(v * 255 + 0.5 > 255 ? 255 : v * 255 + 0.5);
			}
			out[4 * i + 3] = (uint8_t)(a * 255 + 0.5);
		}
		CGContextRelease(ctx);
		CGColorSpaceRelease(cs);
		free(tmp);
		*how = "rendered 16-bit";
	}
	CFRelease(raw);
	CGImageRelease(img);
	return out;
}

/* Compares straight RGBA: alpha within `atol`, colour within `ctol` when alpha > 0. */
static bool rgba_close(const uint8_t* got, const uint8_t* exp, size_t pixels, int ctol, int atol,
                       int* maxdiff)
{
	int md = 0;
	bool ok = true;
	for (size_t i = 0; i < pixels; i++)
	{
		const int da = abs(got[4 * i + 3] - exp[4 * i + 3]);
		if (da > md)
			md = da;
		if (da > atol)
			ok = false;
		if (exp[4 * i + 3] == 0)
			continue;
		for (int c = 0; c < 3; c++)
		{
			int dc = abs(got[4 * i + c] - exp[4 * i + c]);
			if (ctol < 0) /* compare premultiplied values */
				dc = abs((got[4 * i + c] * exp[4 * i + 3] + 127) / 255 -
				         (exp[4 * i + c] * exp[4 * i + 3] + 127) / 255);
			const int lim = ctol < 0 ? -ctol : ctol;
			if (dc > md)
				md = dc;
			if (dc > lim)
			{
				if (ok)
					printf("    pixel %zu c%d got %d exp %d (a=%d)\n", i, c, got[4 * i + c],
					       exp[4 * i + c], exp[4 * i + 3]);
				ok = false;
			}
		}
	}
	if (maxdiff)
		*maxdiff = md;
	return ok;
}

static void fill_pattern(uint8_t* rgba, uint32_t w, uint32_t h, unsigned seed, bool alpha)
{
	srand(seed);
	for (size_t i = 0; i < (size_t)w * h; i++)
	{
		rgba[4 * i + 0] = (uint8_t)rand();
		rgba[4 * i + 1] = (uint8_t)rand();
		rgba[4 * i + 2] = (uint8_t)rand();
		rgba[4 * i + 3] = alpha ? (uint8_t)rand() : 255;
	}
}

/* Checks that encoded image data (PNG/TIFF) decodes to `exp`. */
static void check_decodes_to(const char* name, const uint8_t* data, size_t len, uint32_t w,
                             uint32_t h, const uint8_t* exp, int ctol, int atol)
{
	if (!data)
	{
		check(false, "%s: no output", name);
		return;
	}
	uint32_t dw = 0, dh = 0;
	const char* how = "";
	uint8_t* px = decode_image(data, len, &dw, &dh, &how);
	int md = 0;
	const bool ok = px && dw == w && dh == h && rgba_close(px, exp, (size_t)w * h, ctol, atol, &md);
	check(ok, "%s (%ux%u, %s, max diff %d, tol %s colour ±%d alpha ±%d)", name, dw, dh, how, md,
	      ctol < 0 ? "premultiplied" : "straight", ctol < 0 ? -ctol : ctol, atol);
	free(px);
}

static void put16(uint8_t* p, uint16_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
}
static void put32(uint8_t* p, uint32_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
	p[2] = (uint8_t)(v >> 16);
	p[3] = (uint8_t)(v >> 24);
}

/* Writes a BITMAPINFOHEADER-compatible header of `hsize` bytes. */
static void dib_header(uint8_t* d, uint32_t hsize, int32_t w, int32_t h, uint16_t bpp,
                       uint32_t comp, uint32_t size_image, uint32_t clr_used)
{
	memset(d, 0, hsize);
	put32(d, hsize);
	put32(d + 4, (uint32_t)w);
	put32(d + 8, (uint32_t)h);
	put16(d + 12, 1);
	put16(d + 14, bpp);
	put32(d + 16, comp);
	put32(d + 20, size_image);
	put32(d + 24, 2835);
	put32(d + 28, 2835);
	put32(d + 32, clr_used);
	if (hsize >= 108)
		put32(d + 56, 0x73524742); /* 'sRGB' */
}

/* Builds a 32 bpp DIB from straight RGBA. kind: 0 = 40-byte BI_BITFIELDS + 3 masks
 * (no alpha), 1 = 40-byte BI_ALPHABITFIELDS + 4 masks, 2 = V5 BI_BITFIELDS with alpha mask,
 * 3 = V5 + 12 duplicated mask bytes (quirk), 4 = 40-byte BI_RGB, 5 = V4 BI_BITFIELDS. */
static uint8_t* make_dib32(const uint8_t* rgba, uint32_t w, uint32_t h, int kind, bool top_down,
                           size_t* out_len)
{
	const uint32_t hsize = (kind == 2 || kind == 3) ? 124 : (kind == 5 ? 108 : 40);
	const size_t extra = kind == 0 ? 12 : kind == 1 ? 16 : kind == 3 ? 12 : 0;
	const size_t img = (size_t)w * h * 4;
	const size_t total = hsize + extra + img;
	uint8_t* d = calloc(1, total);
	const uint32_t comp = kind == 4 ? 0 : kind == 1 ? 6 : 3;
	dib_header(d, hsize, (int32_t)w, top_down ? -(int32_t)h : (int32_t)h, 32, comp,
	           (uint32_t)img, 0);
	const uint32_t m[4] = { 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000 };
	if (hsize > 40)
		for (int k = 0; k < 4; k++)
			put32(d + 40 + 4 * k, m[k]);
	for (size_t k = 0; k < extra / 4; k++)
		put32(d + hsize + 4 * k, m[k]);
	uint8_t* px = d + hsize + extra;
	for (uint32_t y = 0; y < h; y++)
	{
		const uint32_t row = top_down ? y : h - 1 - y;
		for (uint32_t x = 0; x < w; x++)
		{
			const uint8_t* s = rgba + ((size_t)y * w + x) * 4;
			uint8_t* o = px + ((size_t)row * w + x) * 4;
			o[0] = s[2];
			o[1] = s[1];
			o[2] = s[0];
			o[3] = s[3];
		}
	}
	*out_len = total;
	return d;
}

/* 24 bpp BI_RGB DIB from RGBA (alpha ignored). */
static uint8_t* make_dib24(const uint8_t* rgba, uint32_t w, uint32_t h, bool top_down, size_t* out_len)
{
	const size_t stride = ((w * 24 + 31) / 32) * 4;
	const size_t total = 40 + stride * h;
	uint8_t* d = calloc(1, total);
	dib_header(d, 40, (int32_t)w, top_down ? -(int32_t)h : (int32_t)h, 24, 0, 0, 0);
	for (uint32_t y = 0; y < h; y++)
	{
		const uint32_t row = top_down ? y : h - 1 - y;
		for (uint32_t x = 0; x < w; x++)
		{
			const uint8_t* s = rgba + ((size_t)y * w + x) * 4;
			uint8_t* o = d + 40 + row * stride + x * 3;
			o[0] = s[2];
			o[1] = s[1];
			o[2] = s[0];
		}
		for (size_t p = w * 3; p < stride; p++)
			d[40 + row * stride + p] = 0xEE; /* garbage padding must be ignored */
	}
	*out_len = total;
	return d;
}

static void opaque(uint8_t* rgba, size_t pixels)
{
	for (size_t i = 0; i < pixels; i++)
		rgba[4 * i + 3] = 255;
}

static bool decode_eq(const char* name, const uint8_t* dib, size_t n, const uint8_t* exp,
                      uint32_t w, uint32_t h, bool exp_alpha)
{
	naru_image img;
	const naru_dib_status st = naru_dib_decode(dib, n, &img);
	const bool ok = st == NARU_DIB_OK && img.width == w && img.height == h &&
	                img.has_alpha == exp_alpha && memcmp(img.rgba, exp, (size_t)w * h * 4) == 0;
	check(ok, "%s (status %d, %ux%u, has_alpha %d)", name, st, img.width, img.height,
	      img.has_alpha);
	if (!ok && st == NARU_DIB_OK)
	{
		dump("got", img.rgba, (size_t)img.width * img.height * 4);
		dump("exp", exp, (size_t)w * h * 4);
	}
	naru_image_free(&img);
	return ok;
}

static void test_png_dib_roundtrip(uint32_t w, uint32_t h, unsigned seed)
{
	uint8_t* rgba = malloc((size_t)w * h * 4);
	fill_pattern(rgba, w, h, seed, false);
	NSData* png = make_image(w, h, rgba, false, CFSTR("public.png"));
	size_t n = 0;
	uint8_t* dib = naru_image_to_dib(png.bytes, png.length, SIZE_MAX, &n);
	const size_t stride = ((w * 24 + 31) / 32) * 4;
	check(dib && n == 40 + stride * h, "PNG %ux%u -> DIB size %zu (row padding %zu)", w, h, n, stride);
	if (dib)
	{
		check(dib[0] == 40 && *(uint32_t*)(dib + 4) == w && *(int32_t*)(dib + 8) == (int32_t)h &&
		          *(uint16_t*)(dib + 14) == 24 && *(uint32_t*)(dib + 16) == 0 &&
		          *(uint32_t*)(dib + 20) == stride * h,
		      "  DIB header: 40 bytes, %ux%u bottom-up, 24 bpp, BI_RGB, biSizeImage", w, h);
		check(naru_dib_pixel_offset(dib, n) == 40, "  pixel offset 40");
		char name[96];
		snprintf(name, sizeof(name), "  DIB decodes to the PNG pixels exactly (%ux%u)", w, h);
		decode_eq(name, dib, n, rgba, w, h, false);
		size_t pn = 0;
		uint8_t* png2 = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check(naru_is_png(png2, pn), "  DIB -> PNG has PNG signature");
		check_decodes_to("  PNG -> DIB -> PNG pixels", png2, pn, w, h, rgba, 0, 0);
		free(png2);
		size_t tn = 0;
		uint8_t* tiff = naru_dib_to_tiff(dib, n, SIZE_MAX, &tn);
		check(tiff && tn > 8 && (memcmp(tiff, "MM\0*", 4) == 0 || memcmp(tiff, "II*\0", 4) == 0),
		      "  DIB -> TIFF has TIFF signature");
		check_decodes_to("  DIB -> TIFF pixels", tiff, tn, w, h, rgba, 0, 0);
		free(tiff);
	}
	free(dib);
	free(rgba);
}

static void test_images(void)
{
	printf("== images: PNG <-> DIB ==\n");
	test_png_dib_roundtrip(1, 1, 1);
	test_png_dib_roundtrip(3, 2, 2);
	test_png_dib_roundtrip(5, 3, 3);
	test_png_dib_roundtrip(64, 33, 4);

	/* PNG with alpha -> DIB: composite over white */
	{
		const uint8_t rgba[] = { 255, 0, 0, 128, 0, 0, 255, 0, 10, 200, 30, 255, 0, 0, 0, 64 };
		NSData* png = make_image(2, 2, rgba, true, CFSTR("public.png"));
		size_t n = 0;
		uint8_t* dib = naru_image_to_dib(png.bytes, png.length, SIZE_MAX, &n);
		naru_image img = { 0 };
		const bool ok = dib && naru_dib_decode(dib, n, &img) == NARU_DIB_OK;
		if (ok)
		{
			const uint8_t* p = img.rgba;
			printf("    composited: (%d,%d,%d) (%d,%d,%d) (%d,%d,%d) (%d,%d,%d)\n", p[0], p[1], p[2],
			       p[4], p[5], p[6], p[8], p[9], p[10], p[12], p[13], p[14]);
			/* red @ 128/255 over white: 255, 255*(1-128/255) = 127 */
			check(p[0] == 255 && abs(p[1] - 127) <= 1 && abs(p[2] - 127) <= 1,
			      "PNG alpha 128 red over white -> (255,127,127) ±1");
			check(p[4] == 255 && p[5] == 255 && p[6] == 255, "fully transparent -> white");
			check(p[8] == 10 && p[9] == 200 && p[10] == 30, "opaque pixel unchanged");
			check(abs(p[12] - 191) <= 1 && abs(p[13] - 191) <= 1 && abs(p[14] - 191) <= 1,
			      "black @ 64 over white -> 191 ±1");
			check(!img.has_alpha, "DIB output is opaque");
		}
		else
			check(false, "PNG with alpha -> DIB");
		naru_image_free(&img);
		free(dib);

		size_t pn = 0;
		uint8_t* same = naru_image_to_png(png.bytes, png.length, SIZE_MAX, &pn);
		check(same && pn == png.length && memcmp(same, png.bytes, pn) == 0,
		      "naru_image_to_png(PNG) returns an identical copy");
		free(same);
		check(naru_image_to_png(png.bytes, png.length, png.length - 1, &pn) == NULL,
		      "naru_image_to_png respects max_bytes");
		check(naru_image_to_dib(png.bytes, png.length, 40 + 8 * 2 - 1, &pn) == NULL,
		      "naru_image_to_dib respects max_bytes (needs 56)");
		uint8_t* exact = naru_image_to_dib(png.bytes, png.length, 40 + 8 * 2, &pn);
		check(exact && pn == 56, "naru_image_to_dib with max_bytes == size succeeds");
		free(exact);

		size_t tn = 0;
		uint8_t* tiff = naru_image_to_tiff(png.bytes, png.length, SIZE_MAX, &tn);
		check_decodes_to("PNG with alpha -> TIFF keeps alpha", tiff, tn, 2, 2, rgba, 1, 0);
		NSData* t = tiff ? [NSData dataWithBytes:tiff length:tn] : nil;
		free(tiff);
		if (t)
		{
			uint8_t* p2 = naru_image_to_png(t.bytes, t.length, SIZE_MAX, &pn);
			check_decodes_to("TIFF -> PNG keeps alpha", p2, pn, 2, 2, rgba, 1, 0);
			free(p2);
		}
	}
	/* JPEG and GIF input */
	{
		uint8_t rgba[16 * 16 * 4];
		for (int i = 0; i < 256; i++)
		{
			rgba[4 * i] = 200;
			rgba[4 * i + 1] = 60;
			rgba[4 * i + 2] = 20;
			rgba[4 * i + 3] = 255;
		}
		NSData* jpg = make_image(16, 16, rgba, false, CFSTR("public.jpeg"));
		size_t n = 0;
		uint8_t* dib = naru_image_to_dib(jpg.bytes, jpg.length, SIZE_MAX, &n);
		naru_image img = { 0 };
		bool ok = dib && naru_dib_decode(dib, n, &img) == NARU_DIB_OK && img.width == 16;
		ok = ok && rgba_close(img.rgba, rgba, 256, 6, 0, NULL);
		check(ok, "JPEG -> DIB (colour within ±6)");
		naru_image_free(&img);
		free(dib);
		uint8_t* png = naru_image_to_png(jpg.bytes, jpg.length, SIZE_MAX, &n);
		check_decodes_to("JPEG -> PNG", png, n, 16, 16, rgba, 6, 0);
		free(png);
		NSData* gif = make_image(16, 16, rgba, false, CFSTR("com.compuserve.gif"));
		dib = naru_image_to_dib(gif.bytes, gif.length, SIZE_MAX, &n);
		check(dib && n == 40 + 48 * 16, "GIF -> DIB");
		free(dib);
	}

	printf("== images: DIB variants ==\n");
	/* semi-transparent pixels with colour */
	const uint32_t W = 3, H = 2;
	const uint8_t argba[] = {
		200, 100, 50, 0x80, 10, 20, 30, 0xFF, 255, 255, 255, 0x40, //
		0, 128, 255, 0xC0, 77, 66, 55, 0x00, 1, 2, 3, 0xFE,        //
	};
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 0, false, &n);
		uint8_t exp[sizeof(argba)];
		memcpy(exp, argba, sizeof(exp));
		opaque(exp, W * H);
		decode_eq("32bpp 40-byte BI_BITFIELDS (3 masks, no alpha mask) -> opaque", dib, n, exp, W,
		          H, false);
		check(naru_dib_pixel_offset(dib, n) == 52, "  pixel offset 40 + 12");
		free(dib);
	}
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 1, false, &n);
		decode_eq("32bpp 40-byte BI_ALPHABITFIELDS (4 masks) keeps straight alpha", dib, n, argba,
		          W, H, true);
		check(naru_dib_pixel_offset(dib, n) == 56, "  pixel offset 40 + 16");
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check_decodes_to("  -> PNG straight alpha", png, pn, W, H, argba, 1, 0);
		free(png);
		free(dib);
	}
	for (int td = 0; td < 2; td++)
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 2, td, &n);
		char name[128];
		snprintf(name, sizeof(name), "CF_DIBV5 BI_BITFIELDS with alpha mask, %s",
		         td ? "top-down" : "bottom-up");
		decode_eq(name, dib, n, argba, W, H, true);
		check(naru_dib_pixel_offset(dib, n) == 124, "  pixel offset 124");
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check_decodes_to("  -> PNG straight alpha", png, pn, W, H, argba, 1, 0);
		free(png);
		uint8_t* tiff = naru_dib_to_tiff(dib, n, SIZE_MAX, &pn);
		check_decodes_to("  -> TIFF alpha", tiff, pn, W, H, argba, 1, 0);
		free(tiff);
		check(naru_dib_to_png(dib, n, 20, &pn) == NULL, "  naru_dib_to_png respects max_bytes");
		free(dib);
	}
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 5, false, &n);
		decode_eq("CF_DIBV4 (108) BI_BITFIELDS with alpha", dib, n, argba, W, H, true);
		free(dib);
	}
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 3, false, &n);
		decode_eq("CF_DIBV5 + 12 duplicated mask bytes (Windows quirk)", dib, n, argba, W, H, true);
		check(naru_dib_pixel_offset(dib, n) == 136, "  pixel offset 124 + 12");
		/* biSizeImage = 0 still detected through the duplicated masks */
		put32(dib + 20, 0);
		decode_eq("  quirk with biSizeImage 0", dib, n, argba, W, H, true);
		/* masks after header differ but total length is exactly header + 12 + pixels */
		put32(dib + 124, 0x12345678);
		decode_eq("  quirk detected by length when duplicated masks differ", dib, n, argba, W, H,
		          true);
		free(dib);
	}
	/* a big semi-transparent image through PNG */
	{
		const uint32_t bw = 37, bh = 29;
		uint8_t* rgba = malloc(bw * bh * 4);
		fill_pattern(rgba, bw, bh, 99, true);
		size_t n = 0;
		uint8_t* dib = make_dib32(rgba, bw, bh, 2, false, &n);
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check_decodes_to("37x29 random straight alpha (all alpha values) DIBV5 -> PNG", png, pn, bw,
		                 bh, rgba, 1, 0);
		uint8_t* tiff = naru_dib_to_tiff(dib, n, SIZE_MAX, &pn);
		/* ImageIO stores TIFF alpha associated (premultiplied, 8 bit), so low-alpha colours
		 * are quantised: compare premultiplied colour instead. */
		check_decodes_to("37x29 random straight alpha DIBV5 -> TIFF", tiff, pn, bw, bh, rgba, -1, 0);
		free(tiff);
		free(png);
		free(dib);
		free(rgba);
	}
	{
		size_t n = 0;
		uint8_t* dib = make_dib32(argba, W, H, 4, false, &n);
		uint8_t exp[sizeof(argba)];
		memcpy(exp, argba, sizeof(exp));
		opaque(exp, W * H);
		decode_eq("32bpp BI_RGB with non-zero alpha bytes -> alpha ignored, opaque", dib, n, exp,
		          W, H, false);
		for (uint32_t i = 0; i < W * H; i++)
			dib[40 + 4 * i + 3] = 0;
		decode_eq("32bpp BI_RGB with all alpha 0 -> opaque", dib, n, exp, W, H, false);
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check_decodes_to("  -> PNG opaque", png, pn, W, H, exp, 0, 0);
		free(png);
		free(dib);
	}
	{
		uint8_t z[sizeof(argba)];
		memcpy(z, argba, sizeof(z));
		for (uint32_t i = 0; i < W * H; i++)
			z[4 * i + 3] = 0;
		size_t n = 0;
		uint8_t* dib = make_dib32(z, W, H, 2, false, &n);
		opaque(z, W * H);
		decode_eq("CF_DIBV5 alpha mask but all alpha 0 -> opaque", dib, n, z, W, H, false);
		free(dib);
		uint8_t o[sizeof(argba)];
		memcpy(o, argba, sizeof(o));
		opaque(o, W * H);
		dib = make_dib32(o, W, H, 2, false, &n);
		decode_eq("CF_DIBV5 all alpha 0xFF -> has_alpha false", dib, n, o, W, H, false);
		free(dib);
	}
	for (int td = 0; td < 2; td++)
	{
		const uint32_t w5 = 5, h3 = 3;
		uint8_t rgba[5 * 3 * 4];
		fill_pattern(rgba, w5, h3, 7, false);
		size_t n = 0;
		uint8_t* dib = make_dib24(rgba, w5, h3, td, &n);
		char name[96];
		snprintf(name, sizeof(name), "24bpp 5x3 %s (stride 16, garbage padding)",
		         td ? "top-down (negative height)" : "bottom-up");
		decode_eq(name, dib, n, rgba, w5, h3, false);
		/* last row padding missing is tolerated, one more byte is not */
		decode_eq("  without last-row padding", dib, n - 1, rgba, w5, h3, false);
		naru_image img;
		check(naru_dib_decode(dib, n - 2, &img) == NARU_DIB_INVALID, "  truncated pixel -> INVALID");
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(dib, n, SIZE_MAX, &pn);
		check_decodes_to("  -> PNG", png, pn, w5, h3, rgba, 0, 0);
		free(png);
		free(dib);
	}
	/* 8-bit paletted, clrUsed 3, width 5 (stride 8) */
	{
		uint8_t d[40 + 3 * 4 + 8 * 2];
		dib_header(d, 40, 5, 2, 8, 0, 0, 3);
		const uint8_t pal[12] = { 0, 0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 0 }; /* red, green, blue */
		memcpy(d + 40, pal, 12);
		const uint8_t bottom[8] = { 0, 1, 2, 1, 0, 9, 9, 9 };
		const uint8_t top[8] = { 2, 2, 1, 0, 7 /* out of range -> black */, 0, 0, 0 };
		memcpy(d + 52, bottom, 8);
		memcpy(d + 60, top, 8);
		const uint8_t exp[] = {
			0, 0, 255, 255, 0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 0, 0, 0, 255,
			255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255,
		};
		decode_eq("8bpp paletted, biClrUsed 3, out-of-range index -> black", d, sizeof(d), exp, 5,
		          2, false);
		check(naru_dib_pixel_offset(d, sizeof(d)) == 52, "  pixel offset 40 + 3*4");
		size_t pn = 0;
		uint8_t* png = naru_dib_to_png(d, sizeof(d), SIZE_MAX, &pn);
		check_decodes_to("  -> PNG", png, pn, 5, 2, exp, 0, 0);
		free(png);
	}
	/* 4-bit, biClrUsed 0 -> 16 entries; width 3 */
	{
		uint8_t d[40 + 64 + 4];
		dib_header(d, 40, 3, 1, 4, 0, 0, 0);
		memset(d + 40, 0, 64);
		d[40 + 4 * 15 + 0] = 0x11; /* entry 15: B=0x11 G=0x22 R=0x33 */
		d[40 + 4 * 15 + 1] = 0x22;
		d[40 + 4 * 15 + 2] = 0x33;
		d[40 + 4 * 1 + 2] = 0xFF; /* entry 1 red */
		d[104] = 0xF1;
		d[105] = 0x00;
		d[106] = d[107] = 0xAB;
		const uint8_t exp[] = { 0x33, 0x22, 0x11, 255, 255, 0, 0, 255, 0, 0, 0, 255 };
		decode_eq("4bpp, biClrUsed 0 = 16 entries, nibble order", d, sizeof(d), exp, 3, 1, false);
		check(naru_dib_pixel_offset(d, sizeof(d)) == 104, "  pixel offset 40 + 64");
	}
	/* 1-bit, width 10 (2 bytes + 2 padding) bottom-up */
	{
		uint8_t d[40 + 8 + 8];
		dib_header(d, 40, 10, 2, 1, 0, 0, 0);
		const uint8_t pal[8] = { 0, 0, 0, 0, 255, 255, 255, 0 };
		memcpy(d + 40, pal, 8);
		const uint8_t rows[8] = { 0xA0, 0x40, 0, 0, /* bottom: 1010000001 */
			                      0xFF, 0xC0, 0, 0 /* top: all white */ };
		memcpy(d + 48, rows, 8);
		uint8_t exp[2 * 10 * 4];
		for (int i = 0; i < 10; i++)
		{
			memset(exp + 4 * i, 255, 4);
			const bool on = i == 0 || i == 2 || i == 9;
			memset(exp + 40 + 4 * i, on ? 255 : 0, 3);
			exp[40 + 4 * i + 3] = 255;
		}
		decode_eq("1bpp width 10, MSB first", d, sizeof(d), exp, 10, 2, false);
	}
	/* BITMAPCOREHEADER, 8 bpp, 3-byte palette */
	{
		uint8_t d[12 + 256 * 3 + 4];
		memset(d, 0, sizeof(d));
		put32(d, 12);
		put16(d + 4, 2);
		put16(d + 6, 1);
		put16(d + 8, 1);
		put16(d + 10, 8);
		d[12 + 3 * 5 + 0] = 0x10; /* entry 5: B G R */
		d[12 + 3 * 5 + 1] = 0x20;
		d[12 + 3 * 5 + 2] = 0x30;
		d[12 + 768] = 5;
		d[12 + 769] = 0;
		const uint8_t exp[] = { 0x30, 0x20, 0x10, 255, 0, 0, 0, 255 };
		decode_eq("BITMAPCOREHEADER 8bpp, RGBTRIPLE palette", d, sizeof(d), exp, 2, 1, false);
		check(naru_dib_pixel_offset(d, sizeof(d)) == 12 + 768, "  pixel offset 12 + 256*3");
	}
	/* 16 bpp 565 BI_BITFIELDS, 3x1 + 555 BI_RGB */
	{
		uint8_t d[40 + 12 + 8];
		dib_header(d, 40, 3, 1, 16, 3, 0, 0);
		put32(d + 40, 0xF800);
		put32(d + 44, 0x07E0);
		put32(d + 48, 0x001F);
		put16(d + 52, 0xF800);
		put16(d + 54, 0x07E0 | 0x001F);
		put16(d + 56, 0x8410);
		const uint8_t exp[] = { 255, 0, 0, 255, 0, 255, 255, 255, 132, 130, 132, 255 };
		decode_eq("16bpp 565 BI_BITFIELDS (scaled to 8 bit)", d, sizeof(d), exp, 3, 1, false);
		uint8_t e[40 + 4];
		dib_header(e, 40, 2, 1, 16, 0, 0, 0);
		put16(e + 40, 0x7C00);
		put16(e + 42, 0x03FF);
		const uint8_t exp2[] = { 255, 0, 0, 255, 0, 255, 255, 255 };
		decode_eq("16bpp BI_RGB = 555", e, sizeof(e), exp2, 2, 1, false);
	}
	/* encode_rgb24 */
	{
		const uint8_t px[] = { 1, 2, 3, 9, 4, 5, 6, 9, 0xAA, 0xAA, /* stride 10 */
			                   7, 8, 9, 9, 10, 11, 12, 9, 0xAA, 0xAA };
		size_t n = 0;
		uint8_t* d = naru_dib_encode_rgb24(px, 2, 2, 10, &n);
		const uint8_t exp_px[] = { 9, 8, 7, 12, 11, 10, 0, 0, 3, 2, 1, 6, 5, 4, 0, 0 };
		check(d && n == 56 && *(uint32_t*)(d + 20) == 16 && *(uint32_t*)(d + 24) == 2835,
		      "encode_rgb24 2x2: size 56, biSizeImage 16, 2835 px/m");
		if (d)
			bytes_eq("encode_rgb24 bottom-up BGR rows with padding", d + 40, n - 40, exp_px, 16);
		free(d);
		check(naru_dib_encode_rgb24(px, 3, 2, 10, &n) == NULL, "encode_rgb24 rejects stride < w*4");
		check(naru_dib_encode_rgb24(px, 0, 2, 10, &n) == NULL, "encode_rgb24 rejects width 0");
	}
}

static void expect_status(const char* name, const uint8_t* d, size_t n, naru_dib_status want)
{
	naru_image img;
	const naru_dib_status st = naru_dib_decode(d, n, &img);
	check(st == want && img.rgba == NULL, "%s -> status %d (want %d)", name, st, want);
	naru_image_free(&img);
	size_t pn = 0;
	uint8_t* p = naru_dib_to_png(d, n, SIZE_MAX, &pn);
	if (p)
		check(false, "  %s: dib_to_png must fail", name);
	free(p);
}

static void test_malformed(void)
{
	printf("== malformed ==\n");
	uint8_t d[40 + 1024 + 64];
	expect_status("NULL", NULL, 0, NARU_DIB_INVALID);
	expect_status("3 bytes", (const uint8_t*)"\x28\0\0", 3, NARU_DIB_INVALID);
	dib_header(d, 40, 4, 4, 24, 0, 0, 0);
	expect_status("header only (no pixels)", d, 40, NARU_DIB_INVALID);
	expect_status("header truncated", d, 39, NARU_DIB_INVALID);
	put32(d, 41);
	expect_status("biSize 41", d, sizeof(d), NARU_DIB_INVALID);
	put32(d, 0xFFFFFFFF);
	expect_status("biSize 0xFFFFFFFF", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 0, 4, 24, 0, 0, 0);
	expect_status("width 0", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, -4, 4, 24, 0, 0, 0);
	expect_status("negative width", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 4, 0, 24, 0, 0, 0);
	expect_status("height 0", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 4, INT32_MIN, 24, 0, 0, 0);
	expect_status("height INT32_MIN", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 4, 4, 7, 0, 0, 0);
	expect_status("7 bpp", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	dib_header(d, 40, 4, 4, 0, 0, 0, 0);
	expect_status("0 bpp BI_RGB", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 4, 4, 8, 1, 0, 0);
	expect_status("BI_RLE8", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	check(naru_dib_pixel_offset(d, sizeof(d)) == 40 + 1024, "  RLE8 pixel offset still 40+1024");
	dib_header(d, 40, 4, 4, 4, 2, 0, 0);
	expect_status("BI_RLE4", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	dib_header(d, 40, 4, 4, 0, 4, 0, 0);
	expect_status("BI_JPEG", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	dib_header(d, 40, 4, 4, 0, 5, 0, 0);
	expect_status("BI_PNG", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	check(naru_dib_pixel_offset(d, sizeof(d)) == 40, "  BI_PNG pixel offset 40");
	dib_header(d, 40, 4, 4, 32, 11, 0, 0);
	expect_status("BI_CMYK", d, sizeof(d), NARU_DIB_UNSUPPORTED);
	dib_header(d, 40, 4, 4, 24, 3, 0, 0);
	expect_status("BI_BITFIELDS with 24 bpp", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 100000, 100000, 24, 0, 0, 0);
	expect_status("100000x100000", d, sizeof(d), NARU_DIB_TOO_LARGE);
	dib_header(d, 40, INT32_MAX, -INT32_MAX, 32, 0, 0, 0);
	expect_status("INT32_MAX x INT32_MAX", d, sizeof(d), NARU_DIB_TOO_LARGE);
	dib_header(d, 40, 8193, 8192, 32, 0, 0, 0);
	expect_status("8193x8192 (> NARU_IMAGE_MAX_PIXELS)", d, sizeof(d), NARU_DIB_TOO_LARGE);
	dib_header(d, 40, 8192, 8192, 32, 0, 0, 0);
	expect_status("8192x8192 within limit but truncated", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 2, 2, 8, 0, 0, 300);
	expect_status("palette (300 entries) truncated", d, sizeof(d), NARU_DIB_INVALID);
	dib_header(d, 40, 2, 2, 8, 0, 0, 0xFFFFFFFF);
	expect_status("biClrUsed 0xFFFFFFFF", d, sizeof(d), NARU_DIB_INVALID);
	check(naru_dib_pixel_offset(d, sizeof(d)) == 0, "  pixel offset 0 for invalid header");
	dib_header(d, 40, 2, 2, 32, 3, 0, 0);
	expect_status("BI_BITFIELDS masks truncated", d, 48, NARU_DIB_INVALID);
	dib_header(d, 124, 2, 2, 32, 3, 0, 0);
	expect_status("V5 truncated pixels", d, 124 + 15, NARU_DIB_INVALID);
	expect_status("V5 header cut", d, 100, NARU_DIB_INVALID);

	/* image data that ImageIO can not read */
	size_t n = 0;
	check(naru_image_to_dib((const uint8_t*)"not an image at all", 19, SIZE_MAX, &n) == NULL,
	      "naru_image_to_dib(garbage) -> NULL");
	check(naru_image_to_tiff((const uint8_t*)"not an image at all", 19, SIZE_MAX, &n) == NULL,
	      "naru_image_to_tiff(garbage) -> NULL");
	check(naru_image_to_dib(NULL, 0, SIZE_MAX, &n) == NULL, "naru_image_to_dib(NULL) -> NULL");
	check(!naru_is_png((const uint8_t*)"\x89PNG", 4) && !naru_is_png(NULL, 0), "naru_is_png short");

	/* truncated real PNG */
	{
		uint8_t rgba[8 * 8 * 4];
		fill_pattern(rgba, 8, 8, 5, true);
		NSData* png = make_image(8, 8, rgba, true, CFSTR("public.png"));
		int nulls = 0;
		for (size_t cut = 8; cut < png.length; cut += 7)
		{
			uint8_t* r = naru_image_to_dib(png.bytes, cut, SIZE_MAX, &n);
			nulls += r == NULL;
			free(r);
			r = naru_image_to_tiff(png.bytes, cut, SIZE_MAX, &n);
			free(r);
		}
		check(true, "truncated PNGs survive image_to_dib/tiff (%d of %zu cuts -> NULL)", nulls,
		      (png.length - 8) / 7 + 1);
	}

	/* mutation fuzz of valid DIBs */
	{
		uint8_t rgba[7 * 5 * 4];
		fill_pattern(rgba, 7, 5, 11, true);
		size_t n1, n2, n3;
		uint8_t* seeds[3] = { make_dib32(rgba, 7, 5, 3, false, &n1),
			                  make_dib24(rgba, 7, 5, false, &n2), NULL };
		uint8_t pal8[40 + 1024 + 40];
		dib_header(pal8, 40, 7, 5, 8, 0, 0, 0);
		for (size_t i = 40; i < sizeof(pal8); i++)
			pal8[i] = (uint8_t)(i * 31);
		seeds[2] = pal8;
		n3 = sizeof(pal8);
		const size_t lens[3] = { n1, n2, n3 };
		srand(1234);
		int ok = 0, iters = 0;
		for (int s = 0; s < 3; s++)
			for (int it = 0; it < 4000; it++, iters++)
			{
				const size_t len = (size_t)(rand() % 4 == 0 ? rand() % (int)(lens[s] + 1) : lens[s]);
				uint8_t* m = malloc(len ? len : 1);
				memcpy(m, seeds[s], len);
				const int flips = 1 + rand() % 4;
				for (int f = 0; f < flips && len; f++)
				{
					size_t pos = (size_t)rand() % (len < 64 ? len : 64); /* mostly header */
					if (rand() % 3 == 0)
						pos = (size_t)rand() % len;
					m[pos] = (uint8_t)rand();
				}
				naru_image img;
				if (naru_dib_decode(m, len, &img) == NARU_DIB_OK)
					ok++;
				naru_image_free(&img);
				(void)naru_dib_pixel_offset(m, len);
				if (it % 50 == 0)
				{
					size_t pn = 0;
					free(naru_dib_to_png(m, len, SIZE_MAX, &pn));
				}
				free(m);
			}
		check(true, "fuzz: %d mutated DIBs decoded without crash (%d decoded OK)", iters, ok);
		free(seeds[0]);
		free(seeds[1]);
	}
	/* fuzz text/html converters with random bytes */
	{
		srand(77);
		for (int it = 0; it < 20000; it++)
		{
			uint8_t b[64];
			const size_t len = (size_t)(rand() % 64);
			for (size_t i = 0; i < len; i++)
				b[i] = (uint8_t)(rand() % 4 == 0 ? "<!-SFE:\r\n0"[rand() % 11] : rand());
			size_t on;
			free(naru_utf8_to_cf_unicodetext((char*)b, len, &on));
			free(naru_cf_unicodetext_to_utf8(b, len, &on));
			free(naru_cf_text_to_utf8(b, len, &on));
			free(naru_html_to_cf_html((char*)b, len, &on));
			free(naru_cf_html_to_html(b, len, &on));
		}
		check(true, "fuzz: 20000 random buffers through text / HTML converters");
	}
}

int naru_test_clip_convert(int* out_checks)
{
	g_fail = 0; g_pass = 0;
	@autoreleasepool
	{
		test_text();
		test_html();
		test_images();
		test_malformed();
	}
	printf("\n%d passed, %d failed\n", g_pass, g_fail);
	*out_checks = g_pass + g_fail;
	return g_fail;
}
