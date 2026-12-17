/*
 * Clipboard payload converters (see naru_clip_convert.h). Pure C, no global state.
 *
 * The DIB layout handling follows the Windows SDK documentation and the behaviour of
 * FreeRDP's winpr/libwinpr/clipboard/synthetic.c and libfreerdp/codec/color.c
 * (Apache License 2.0); the code here is a fresh implementation.
 */
#include "naru_clip_convert.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ==== small helpers ================================================================= */

static uint16_t rd16(const uint8_t* p)
{
	return (uint16_t)(p[0] | (p[1] << 8));
}

static uint32_t rd32(const uint8_t* p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
	       ((uint32_t)p[3] << 24);
}

static void wr16(uint8_t* p, uint16_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
}

static void wr32(uint8_t* p, uint32_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
	p[2] = (uint8_t)(v >> 16);
	p[3] = (uint8_t)(v >> 24);
}

/* Appends `cp` as UTF-8; `out` must have room for 4 bytes. */
static size_t put_utf8(char* out, uint32_t cp)
{
	if (cp < 0x80)
	{
		out[0] = (char)cp;
		return 1;
	}
	if (cp < 0x800)
	{
		out[0] = (char)(0xC0 | (cp >> 6));
		out[1] = (char)(0x80 | (cp & 0x3F));
		return 2;
	}
	if (cp < 0x10000)
	{
		out[0] = (char)(0xE0 | (cp >> 12));
		out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
		out[2] = (char)(0x80 | (cp & 0x3F));
		return 3;
	}
	out[0] = (char)(0xF0 | (cp >> 18));
	out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
	out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
	out[3] = (char)(0x80 | (cp & 0x3F));
	return 4;
}

/* Decodes one UTF-8 sequence starting at s[*i] (n bytes total). Invalid input (bad lead
 * byte, truncated / overlong sequence, surrogate, > U+10FFFF) yields U+FFFD and consumes
 * the maximal valid prefix (at least one byte). */
static uint32_t get_utf8(const uint8_t* s, size_t n, size_t* i)
{
	const uint8_t b0 = s[*i];
	if (b0 < 0x80)
	{
		(*i)++;
		return b0;
	}

	size_t need;
	uint32_t cp;
	uint8_t lo = 0x80, hi = 0xBF; /* valid range of the second byte */
	if (b0 >= 0xC2 && b0 <= 0xDF)
	{
		need = 1;
		cp = b0 & 0x1F;
	}
	else if (b0 >= 0xE0 && b0 <= 0xEF)
	{
		need = 2;
		cp = b0 & 0x0F;
		if (b0 == 0xE0)
			lo = 0xA0; /* overlong */
		else if (b0 == 0xED)
			hi = 0x9F; /* surrogates */
	}
	else if (b0 >= 0xF0 && b0 <= 0xF4)
	{
		need = 3;
		cp = b0 & 0x07;
		if (b0 == 0xF0)
			lo = 0x90; /* overlong */
		else if (b0 == 0xF4)
			hi = 0x8F; /* > U+10FFFF */
	}
	else
	{
		(*i)++;
		return 0xFFFD;
	}

	size_t j = *i + 1;
	for (size_t k = 0; k < need; k++, j++)
	{
		if (j >= n)
		{
			*i = j;
			return 0xFFFD;
		}
		const uint8_t b = s[j];
		const uint8_t l = (k == 0) ? lo : 0x80;
		const uint8_t h = (k == 0) ? hi : 0xBF;
		if (b < l || b > h)
		{
			*i = j; /* do not swallow the offending byte */
			return 0xFFFD;
		}
		cp = (cp << 6) | (b & 0x3F);
	}
	*i = j;
	return cp;
}

/* ==== text ========================================================================== */

uint8_t* naru_utf8_to_cf_unicodetext(const char* utf8, size_t len, size_t* out_bytes)
{
	if (out_bytes)
		*out_bytes = 0;
	if (!utf8 && len)
		return NULL;

	const uint8_t* s = (const uint8_t*)utf8;
	const uint8_t* nul = len ? memchr(s, 0, len) : NULL;
	const size_t n = nul ? (size_t)(nul - s) : len;

	/* Every input byte yields at most two code units (LF -> CR LF, 4 bytes -> pair). */
	if (n > (SIZE_MAX / 4) - 2)
		return NULL;
	uint16_t* tmp = malloc((n * 2 + 1) * sizeof(uint16_t));
	if (!tmp)
		return NULL;

	size_t o = 0;
	size_t i = 0;
	while (i < n)
	{
		const uint32_t cp = get_utf8(s, n, &i);
		if (cp == '\r')
		{
			tmp[o++] = '\r';
			tmp[o++] = '\n';
			if (i < n && s[i] == '\n')
				i++;
		}
		else if (cp == '\n')
		{
			tmp[o++] = '\r';
			tmp[o++] = '\n';
		}
		else if (cp >= 0x10000)
		{
			const uint32_t v = cp - 0x10000;
			tmp[o++] = (uint16_t)(0xD800 | (v >> 10));
			tmp[o++] = (uint16_t)(0xDC00 | (v & 0x3FF));
		}
		else
			tmp[o++] = (uint16_t)cp;
	}
	tmp[o++] = 0;

	uint8_t* out = malloc(o * 2);
	if (!out)
	{
		free(tmp);
		return NULL;
	}
	for (size_t k = 0; k < o; k++)
		wr16(out + 2 * k, tmp[k]);
	free(tmp);
	if (out_bytes)
		*out_bytes = o * 2;
	return out;
}

char* naru_cf_unicodetext_to_utf8(const uint8_t* data, size_t bytes, size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	if (!data && bytes)
		return NULL;

	size_t units = bytes / 2;
	for (size_t k = 0; k < units; k++)
	{
		if (rd16(data + 2 * k) == 0)
		{
			units = k;
			break;
		}
	}
	if (units > (SIZE_MAX - 1) / 3)
		return NULL;

	/* One unit -> at most 3 bytes; a surrogate pair (2 units) -> 4 bytes. */
	char* out = malloc(units * 3 + 1);
	if (!out)
		return NULL;

	size_t o = 0;
	size_t k = 0;
	if (units > 0 && rd16(data) == 0xFEFF)
		k = 1;
	while (k < units)
	{
		uint32_t cp = rd16(data + 2 * k);
		k++;
		if (cp >= 0xD800 && cp <= 0xDBFF)
		{
			if (k < units)
			{
				const uint32_t lo = rd16(data + 2 * k);
				if (lo >= 0xDC00 && lo <= 0xDFFF)
				{
					cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
					k++;
				}
				else
					cp = 0xFFFD;
			}
			else
				cp = 0xFFFD;
		}
		else if (cp >= 0xDC00 && cp <= 0xDFFF)
			cp = 0xFFFD;
		else if (cp == '\r' && k < units && rd16(data + 2 * k) == '\n')
		{
			cp = '\n';
			k++;
		}
		o += put_utf8(out + o, cp);
	}
	out[o] = '\0';
	if (out_len)
		*out_len = o;
	return out;
}

/* Windows-1252 0x80..0x9F; 0xFFFD for the five undefined positions. */
static const uint16_t cp1252_80[32] = {
	0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160,
	0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD, 0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022,
	0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178
};

char* naru_cf_text_to_utf8(const uint8_t* data, size_t bytes, size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	if (!data && bytes)
		return NULL;

	const uint8_t* nul = bytes ? memchr(data, 0, bytes) : NULL;
	const size_t n = nul ? (size_t)(nul - data) : bytes;
	if (n > (SIZE_MAX - 1) / 3)
		return NULL;
	char* out = malloc(n * 3 + 1);
	if (!out)
		return NULL;

	size_t o = 0;
	for (size_t i = 0; i < n; i++)
	{
		uint32_t cp = data[i];
		if (cp == '\r' && i + 1 < n && data[i + 1] == '\n')
		{
			cp = '\n';
			i++;
		}
		else if (cp >= 0x80 && cp <= 0x9F)
			cp = cp1252_80[cp - 0x80];
		o += put_utf8(out + o, cp);
	}
	out[o] = '\0';
	if (out_len)
		*out_len = o;
	return out;
}

/* ==== HTML ========================================================================== */

static const char kHtmlPrefix[] = "<html>\r\n<body>\r\n<!--StartFragment-->";
static const char kHtmlSuffix[] = "<!--EndFragment-->\r\n</body>\r\n</html>";
#define CF_HTML_HEADER_LEN 105u /* see the format string below */

uint8_t* naru_html_to_cf_html(const char* html, size_t len, size_t* out_bytes)
{
	if (out_bytes)
		*out_bytes = 0;
	if (!html && len)
		return NULL;

	const uint8_t* s = (const uint8_t*)html;
	const uint8_t* nul = len ? memchr(s, 0, len) : NULL;
	size_t n = nul ? (size_t)(nul - s) : len;
	if (n >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF)
	{
		s += 3;
		n -= 3;
	}

	const size_t pre = sizeof(kHtmlPrefix) - 1;
	const size_t suf = sizeof(kHtmlSuffix) - 1;
	const size_t start_html = CF_HTML_HEADER_LEN;
	const size_t start_frag = start_html + pre;
	if (n > 9999999999ull - start_frag - suf || n > SIZE_MAX - start_frag - suf - 1)
		return NULL; /* offsets must fit in 10 digits */
	const size_t end_frag = start_frag + n;
	const size_t end_html = end_frag + suf;
	const size_t total = end_html + 1;

	uint8_t* out = malloc(total);
	if (!out)
		return NULL;
	char header[CF_HTML_HEADER_LEN + 1];
	const int hl = snprintf(header, sizeof(header),
	                        "Version:0.9\r\nStartHTML:%010zu\r\nEndHTML:%010zu\r\n"
	                        "StartFragment:%010zu\r\nEndFragment:%010zu\r\n",
	                        start_html, end_html, start_frag, end_frag);
	if (hl != (int)CF_HTML_HEADER_LEN)
	{
		free(out);
		return NULL;
	}
	memcpy(out, header, CF_HTML_HEADER_LEN);
	memcpy(out + start_html, kHtmlPrefix, pre);
	if (n)
		memcpy(out + start_frag, s, n);
	memcpy(out + end_frag, kHtmlSuffix, suf);
	out[end_html] = 0;
	if (out_bytes)
		*out_bytes = total;
	return out;
}

static int lower_ascii(int c)
{
	return (c >= 'A' && c <= 'Z') ? c + 32 : c;
}

/* Case-insensitive search for `needle` in s[from, n). Returns n when not found. */
static size_t find_ci(const uint8_t* s, size_t n, size_t from, const char* needle)
{
	const size_t m = strlen(needle);
	if (m == 0 || n < m)
		return n;
	for (size_t i = from; i + m <= n; i++)
	{
		size_t k = 0;
		while (k < m && lower_ascii(s[i + k]) == lower_ascii((unsigned char)needle[k]))
			k++;
		if (k == m)
			return i;
	}
	return n;
}

/* Finds the comment "<!--" [spaces] keyword ... "-->" at or after `from`. Returns the
 * offset of "<!--" (n when absent) and stores the offset just past "-->" in *after. */
static size_t find_marker(const uint8_t* s, size_t n, size_t from, const char* keyword,
                          size_t* after)
{
	const size_t kl = strlen(keyword);
	for (size_t i = find_ci(s, n, from, "<!--"); i < n; i = find_ci(s, n, i + 4, "<!--"))
	{
		size_t k = i + 4;
		while (k < n && (s[k] == ' ' || s[k] == '\t' || s[k] == '\r' || s[k] == '\n'))
			k++;
		if (n - k < kl)
			return n;
		size_t m = 0;
		while (m < kl && lower_ascii(s[k + m]) == lower_ascii((unsigned char)keyword[m]))
			m++;
		if (m != kl)
			continue;
		const size_t end = find_ci(s, n, k + kl, "-->");
		if (end >= n)
			return n;
		*after = end + 3;
		return i;
	}
	return n;
}

static bool key_is(const uint8_t* key, size_t klen, const char* name)
{
	const size_t m = strlen(name);
	if (klen != m)
		return false;
	for (size_t i = 0; i < m; i++)
		if (lower_ascii(key[i]) != lower_ascii((unsigned char)name[i]))
			return false;
	return true;
}

/* Parses a decimal header value; -1 for missing / negative / garbage. */
static long long parse_offset(const uint8_t* v, size_t vlen)
{
	size_t i = 0;
	while (i < vlen && (v[i] == ' ' || v[i] == '\t'))
		i++;
	if (i >= vlen || v[i] < '0' || v[i] > '9')
		return -1;
	long long r = 0;
	while (i < vlen && v[i] >= '0' && v[i] <= '9')
	{
		if (r > 99999999999LL)
			return -1;
		r = r * 10 + (v[i] - '0');
		i++;
	}
	return r;
}

char* naru_cf_html_to_html(const uint8_t* data, size_t bytes, size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	if (!data && bytes)
		return NULL;

	const uint8_t* nul = bytes ? memchr(data, 0, bytes) : NULL;
	const size_t n = nul ? (size_t)(nul - data) : bytes;

	/* Header: lines "Key:value" (key = ASCII letters) until the first other line. */
	long long start_html = -1, end_html = -1, start_frag = -1, end_frag = -1;
	size_t header_end = 0;
	size_t pos = 0;
	while (pos < n)
	{
		size_t k = pos;
		while (k < n && ((data[k] >= 'A' && data[k] <= 'Z') || (data[k] >= 'a' && data[k] <= 'z')))
			k++;
		if (k == pos || k >= n || data[k] != ':')
			break;
		size_t eol = k + 1;
		while (eol < n && data[eol] != '\r' && data[eol] != '\n')
			eol++;
		const uint8_t* key = data + pos;
		const size_t klen = k - pos;
		const uint8_t* val = data + k + 1;
		const size_t vlen = eol - (k + 1);
		if (key_is(key, klen, "StartHTML"))
			start_html = parse_offset(val, vlen);
		else if (key_is(key, klen, "EndHTML"))
			end_html = parse_offset(val, vlen);
		else if (key_is(key, klen, "StartFragment"))
			start_frag = parse_offset(val, vlen);
		else if (key_is(key, klen, "EndFragment"))
			end_frag = parse_offset(val, vlen);
		if (eol < n && data[eol] == '\r')
			eol++;
		if (eol < n && data[eol] == '\n')
			eol++;
		pos = eol;
		header_end = pos;
	}

	size_t a = header_end, b = n;
	const long long hn = (long long)header_end, nn = (long long)n;
	if (start_frag >= hn && start_frag <= end_frag && end_frag <= nn)
	{
		a = (size_t)start_frag;
		b = (size_t)end_frag;
	}
	else
	{
		size_t frag_start = n, dummy = n;
		const size_t c1 = find_marker(data, n, header_end, "StartFragment", &frag_start);
		const size_t c2 = (c1 < n) ? find_marker(data, n, frag_start, "EndFragment", &dummy) : n;
		if (c2 < n)
		{
			a = frag_start;
			b = c2;
		}
		else if (start_html >= hn && start_html <= end_html && end_html <= nn)
		{
			a = (size_t)start_html;
			b = (size_t)end_html;
		}
	}

	char* out = malloc(b - a + 1);
	if (!out)
		return NULL;
	if (b > a)
		memcpy(out, data + a, b - a);
	out[b - a] = '\0';
	if (out_len)
		*out_len = b - a;
	return out;
}

/* ==== DIB =========================================================================== */

#define BI_RGB 0u
#define BI_RLE8 1u
#define BI_RLE4 2u
#define BI_BITFIELDS 3u
#define BI_JPEG 4u
#define BI_PNG 5u
#define BI_ALPHABITFIELDS 6u

typedef struct
{
	uint32_t width;
	uint32_t height;
	bool top_down;
	uint16_t bpp;
	uint32_t compression;
	uint32_t masks[4]; /* R, G, B, A */
	bool alpha_mask;   /* masks[3] is meaningful */
	const uint8_t* palette;
	uint32_t palette_entries;
	uint32_t palette_entry_size;
	size_t stride;
	size_t offset; /* pixel array */
} dib_info;

/* Parses the header and locates the pixels. On NARU_DIB_UNSUPPORTED for a compressed
 * bitmap, `info->offset` is still valid. */
static naru_dib_status dib_parse(const uint8_t* dib, size_t bytes, dib_info* info)
{
	memset(info, 0, sizeof(*info));
	if (!dib || bytes < 4)
		return NARU_DIB_INVALID;
	const uint32_t hsize = rd32(dib);
	if (hsize > bytes)
		return NARU_DIB_INVALID;

	int64_t w, h;
	uint32_t clr_used = 0;
	uint32_t size_image = 0;
	if (hsize == 12)
	{
		w = rd16(dib + 4);
		h = rd16(dib + 6);
		info->bpp = rd16(dib + 10);
		info->compression = BI_RGB;
		info->palette_entry_size = 3;
	}
	else if (hsize == 40 || hsize == 52 || hsize == 56 || hsize == 64 || hsize == 108 ||
	         hsize == 124)
	{
		w = (int32_t)rd32(dib + 4);
		h = (int32_t)rd32(dib + 8);
		info->bpp = rd16(dib + 14);
		info->compression = rd32(dib + 16);
		size_image = rd32(dib + 20);
		clr_used = rd32(dib + 32);
		info->palette_entry_size = 4;
		if (hsize == 64)
		{
			/* OS/2 BITMAPINFOHEADER2: only plain BI_RGB shares the Windows meaning. */
			if (info->compression != BI_RGB)
				return NARU_DIB_UNSUPPORTED;
		}
	}
	else
		return NARU_DIB_INVALID;

	if (w <= 0 || h == 0 || h == INT32_MIN)
		return NARU_DIB_INVALID;
	info->top_down = h < 0;
	if (h < 0)
		h = -h;
	info->width = (uint32_t)w;
	info->height = (uint32_t)h;

	size_t off = hsize;
	const uint32_t comp = info->compression;
	const uint16_t bpp = info->bpp;

	/* Colour masks. */
	if (comp == BI_BITFIELDS || comp == BI_ALPHABITFIELDS)
	{
		if (bpp != 16 && bpp != 32)
			return NARU_DIB_INVALID;
		if (hsize == 40 || hsize == 64)
		{
			const size_t mbytes = (comp == BI_ALPHABITFIELDS) ? 16 : 12;
			if (bytes - off < mbytes)
				return NARU_DIB_INVALID;
			for (size_t k = 0; k < mbytes / 4; k++)
				info->masks[k] = rd32(dib + off + 4 * k);
			info->alpha_mask = comp == BI_ALPHABITFIELDS;
			off += mbytes;
		}
		else
		{
			for (size_t k = 0; k < 3; k++)
				info->masks[k] = rd32(dib + 40 + 4 * k);
			if (hsize >= 56)
			{
				info->masks[3] = rd32(dib + 52);
				info->alpha_mask = true;
			}
		}
		if (info->alpha_mask && info->masks[3] == 0)
			info->alpha_mask = false;
	}
	else if (comp == BI_RGB)
	{
		if (bpp == 16)
		{
			info->masks[0] = 0x7C00;
			info->masks[1] = 0x03E0;
			info->masks[2] = 0x001F;
		}
		else if (bpp == 32)
		{
			info->masks[0] = 0x00FF0000;
			info->masks[1] = 0x0000FF00;
			info->masks[2] = 0x000000FF;
		}
	}

	/* Colour table. */
	if (bpp <= 8 && (comp == BI_RGB || comp == BI_RLE8 || comp == BI_RLE4))
	{
		if (bpp != 1 && bpp != 4 && bpp != 8)
			return (bpp == 0) ? NARU_DIB_INVALID : NARU_DIB_UNSUPPORTED;
		/* More entries than 2^bpp still occupy bytes; the extra ones are never used. */
		const uint32_t entries = (clr_used == 0) ? (1u << bpp) : clr_used;
		if (entries > 65536)
			return NARU_DIB_INVALID;
		const size_t pbytes = (size_t)entries * info->palette_entry_size;
		if (bytes - off < pbytes)
			return NARU_DIB_INVALID;
		info->palette = dib + off;
		info->palette_entries = entries;
		off += pbytes;
	}

	if (comp == BI_RLE8 || comp == BI_RLE4 || comp == BI_JPEG || comp == BI_PNG)
	{
		info->offset = off;
		return NARU_DIB_UNSUPPORTED;
	}
	if (comp != BI_RGB && comp != BI_BITFIELDS && comp != BI_ALPHABITFIELDS)
		return NARU_DIB_UNSUPPORTED;
	if (bpp != 1 && bpp != 4 && bpp != 8 && bpp != 16 && bpp != 24 && bpp != 32)
		return (bpp == 0) ? NARU_DIB_INVALID : NARU_DIB_UNSUPPORTED;

	const uint64_t pixels = (uint64_t)info->width * info->height;
	if (pixels > NARU_IMAGE_MAX_PIXELS)
		return NARU_DIB_TOO_LARGE;

	const uint64_t stride = (((uint64_t)info->width * bpp + 31) / 32) * 4;
	const uint64_t row_bytes = ((uint64_t)info->width * bpp + 7) / 8;
	const uint64_t need = stride * (info->height - 1) + row_bytes; /* last row unpadded ok */
	const uint64_t full = stride * info->height;
	info->stride = (size_t)stride;

	/* 16..32 bpp may carry an optional "optimisation" colour table: skip it when the
	 * data is long enough to hold it. */
	if (bpp > 8 && clr_used != 0 && clr_used <= 65536)
	{
		const uint64_t table = (uint64_t)clr_used * 4;
		if ((uint64_t)(bytes - off) >= table + need)
			off += (size_t)table;
	}

	/* Quirk: CF_DIBV5 synthesised by Windows from a BI_BITFIELDS CF_DIB carries the three
	 * masks again right after the 124 (or 108) byte header. */
	if ((hsize == 108 || hsize == 124) && comp == BI_BITFIELDS)
	{
		const uint64_t avail = bytes - off;
		bool extra = false;
		if (avail >= 12 + need)
		{
			if (rd32(dib + off) == info->masks[0] && rd32(dib + off + 4) == info->masks[1] &&
			    rd32(dib + off + 8) == info->masks[2])
				extra = true;
			else if (avail == 12 + full || (size_image != 0 && avail == 12 + (uint64_t)size_image &&
			                                size_image >= need))
				extra = true;
		}
		if (extra)
			off += 12;
	}

	if ((uint64_t)(bytes - off) < need)
		return NARU_DIB_INVALID;
	info->offset = off;
	return NARU_DIB_OK;
}

size_t naru_dib_pixel_offset(const uint8_t* dib, size_t bytes)
{
	dib_info info;
	const naru_dib_status st = dib_parse(dib, bytes, &info);
	if (st == NARU_DIB_OK || (st == NARU_DIB_UNSUPPORTED && info.offset != 0))
		return info.offset;
	return 0;
}

typedef struct
{
	uint32_t mask;
	unsigned shift;
	unsigned bits;
} chan;

static chan make_chan(uint32_t mask)
{
	chan c = { mask, 0, 0 };
	if (!mask)
		return c;
	while (!((mask >> c.shift) & 1u))
		c.shift++;
	uint32_t m = mask >> c.shift;
	while (m)
	{
		c.bits++;
		m >>= 1;
	}
	return c;
}

static uint8_t chan_get(const chan* c, uint32_t px)
{
	if (!c->mask)
		return 0;
	const uint64_t v = (uint64_t)((px & c->mask) >> c->shift);
	if (c->bits >= 8)
		return (uint8_t)(v >> (c->bits - 8));
	const uint64_t maxv = (1ull << c->bits) - 1;
	return (uint8_t)((v * 255 + maxv / 2) / maxv);
}

naru_dib_status naru_dib_decode(const uint8_t* dib, size_t bytes, naru_image* out)
{
	if (!out)
		return NARU_DIB_INVALID;
	memset(out, 0, sizeof(*out));

	dib_info info;
	const naru_dib_status st = dib_parse(dib, bytes, &info);
	if (st != NARU_DIB_OK)
		return st;

	const uint32_t w = info.width, h = info.height;
	uint8_t* rgba = malloc((size_t)w * h * 4);
	if (!rgba)
		return NARU_DIB_NO_MEMORY;

	const chan cr = make_chan(info.masks[0]);
	const chan cg = make_chan(info.masks[1]);
	const chan cb = make_chan(info.masks[2]);
	const chan ca = make_chan(info.alpha_mask ? info.masks[3] : 0);
	bool any_alpha_nonzero = false;
	bool any_alpha_not_opaque = false;

	for (uint32_t y = 0; y < h; y++)
	{
		const uint32_t src_row = info.top_down ? y : (h - 1 - y);
		const uint8_t* src = dib + info.offset + (size_t)src_row * info.stride;
		uint8_t* dst = rgba + (size_t)y * w * 4;
		for (uint32_t x = 0; x < w; x++, dst += 4)
		{
			switch (info.bpp)
			{
				case 1:
				case 4:
				case 8:
				{
					const unsigned per = 8u / info.bpp;
					const uint8_t byte = src[x / per];
					const unsigned sh = 8u - info.bpp * (x % per + 1);
					const uint32_t idx = (byte >> sh) & ((1u << info.bpp) - 1);
					if (idx < info.palette_entries)
					{
						const uint8_t* e = info.palette + (size_t)idx * info.palette_entry_size;
						dst[0] = e[2];
						dst[1] = e[1];
						dst[2] = e[0];
					}
					else
						dst[0] = dst[1] = dst[2] = 0;
					dst[3] = 0xFF;
					break;
				}
				case 24:
				{
					const uint8_t* p = src + (size_t)x * 3;
					dst[0] = p[2];
					dst[1] = p[1];
					dst[2] = p[0];
					dst[3] = 0xFF;
					break;
				}
				case 16:
				case 32:
				{
					const uint32_t px = (info.bpp == 16) ? rd16(src + (size_t)x * 2)
					                                     : rd32(src + (size_t)x * 4);
					dst[0] = chan_get(&cr, px);
					dst[1] = chan_get(&cg, px);
					dst[2] = chan_get(&cb, px);
					if (ca.mask)
					{
						dst[3] = chan_get(&ca, px);
						if (dst[3] != 0)
							any_alpha_nonzero = true;
						if (dst[3] != 0xFF)
							any_alpha_not_opaque = true;
					}
					else
						dst[3] = 0xFF;
					break;
				}
				default:
					break;
			}
		}
	}

	bool has_alpha = ca.mask && any_alpha_not_opaque;
	if (ca.mask && !any_alpha_nonzero)
	{
		/* All-zero alpha: an application that does not know about alpha. */
		for (size_t k = 0; k < (size_t)w * h; k++)
			rgba[4 * k + 3] = 0xFF;
		has_alpha = false;
	}

	out->width = w;
	out->height = h;
	out->has_alpha = has_alpha;
	out->rgba = rgba;
	return NARU_DIB_OK;
}

uint8_t* naru_dib_encode_rgb24(const uint8_t* rgbx, uint32_t width, uint32_t height,
                               size_t stride, size_t* out_bytes)
{
	if (out_bytes)
		*out_bytes = 0;
	if (!rgbx || width == 0 || height == 0 || width > INT32_MAX || height > INT32_MAX)
		return NULL;
	if ((uint64_t)width * height > NARU_IMAGE_MAX_PIXELS || stride < (size_t)width * 4)
		return NULL;

	const size_t dst_stride = (((size_t)width * 24 + 31) / 32) * 4;
	const size_t image = dst_stride * height;
	if (image > UINT32_MAX - 40)
		return NULL;
	const size_t total = 40 + image;
	uint8_t* out = calloc(1, total);
	if (!out)
		return NULL;

	wr32(out + 0, 40);
	wr32(out + 4, width);
	wr32(out + 8, height); /* positive: bottom-up */
	wr16(out + 12, 1);
	wr16(out + 14, 24);
	wr32(out + 16, BI_RGB);
	wr32(out + 20, (uint32_t)image);
	wr32(out + 24, 2835); /* 72 dpi */
	wr32(out + 28, 2835);
	wr32(out + 32, 0);
	wr32(out + 36, 0);

	for (uint32_t y = 0; y < height; y++)
	{
		const uint8_t* src = rgbx + (size_t)y * stride;
		uint8_t* dst = out + 40 + (size_t)(height - 1 - y) * dst_stride;
		for (uint32_t x = 0; x < width; x++)
		{
			dst[3 * x + 0] = src[4 * x + 2];
			dst[3 * x + 1] = src[4 * x + 1];
			dst[3 * x + 2] = src[4 * x + 0];
		}
	}
	if (out_bytes)
		*out_bytes = total;
	return out;
}

void naru_image_free(naru_image* image)
{
	if (!image)
		return;
	free(image->rgba);
	image->rgba = NULL;
	image->width = image->height = 0;
	image->has_alpha = false;
}
