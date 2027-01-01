/*
 * Clipboard payload converters. Pure C: no WinPR, no Apple headers, no global state, so
 * both halves of the clipboard bridge (and the unit tests) can use them.
 *
 * Every function returning a buffer returns malloc'ed memory the caller frees, or NULL.
 */
#ifndef NARU_CLIP_CONVERT_H
#define NARU_CLIP_CONVERT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C"
{
#endif

	/* ---- text --------------------------------------------------------------------- */

	/* UTF-8 (any line endings) -> CF_UNICODETEXT: UTF-16LE, CRLF line endings, one
	 * terminating NUL code unit. Invalid UTF-8 becomes U+FFFD. `out_bytes` includes the
	 * terminator. */
	uint8_t* naru_utf8_to_cf_unicodetext(const char* utf8, size_t len, size_t* out_bytes);

	/* CF_UNICODETEXT -> UTF-8 with LF line endings. Stops at the first NUL code unit,
	 * unpaired surrogates become U+FFFD. The result is NUL terminated; `out_len` does not
	 * count the terminator. */
	char* naru_cf_unicodetext_to_utf8(const uint8_t* data, size_t bytes, size_t* out_len);

	/* CF_TEXT (Windows-1252 assumed) -> UTF-8 with LF line endings; as above. */
	char* naru_cf_text_to_utf8(const uint8_t* data, size_t bytes, size_t* out_len);

	/* ---- HTML --------------------------------------------------------------------- */

	/* UTF-8 HTML fragment -> "HTML Format" (CF_HTML 0.9) with a terminating NUL.
	 * `out_bytes` includes the terminator. */
	uint8_t* naru_html_to_cf_html(const char* html, size_t len, size_t* out_bytes);

	/* "HTML Format" -> the UTF-8 fragment it describes (StartFragment/EndFragment, else
	 * the fragment comments, else StartHTML/EndHTML, else everything). NUL terminated;
	 * `out_len` does not count the terminator. */
	char* naru_cf_html_to_html(const uint8_t* data, size_t bytes, size_t* out_len);

	/* ---- images ------------------------------------------------------------------- */

	typedef struct
	{
		uint32_t width;
		uint32_t height;
		bool has_alpha;  /* false: every alpha byte is 0xFF */
		uint8_t* rgba;   /* width * height * 4, top-down, straight (non premultiplied) */
	} naru_image;

	typedef enum
	{
		NARU_DIB_OK = 0,
		NARU_DIB_INVALID = 1,     /* malformed or truncated */
		NARU_DIB_UNSUPPORTED = 2, /* valid but compressed (RLE / JPEG / PNG) or exotic */
		NARU_DIB_TOO_LARGE = 3,
		NARU_DIB_NO_MEMORY = 4
	} naru_dib_status;

	/* Largest decoded image accepted, in pixels (width * height). */
#define NARU_IMAGE_MAX_PIXELS (64u * 1024u * 1024u)

	/* CF_DIB / CF_DIBV5 (a BITMAPINFO without BITMAPFILEHEADER) -> RGBA. Handles 1, 4, 8,
	 * 16, 24 and 32 bit, BI_RGB and BI_BITFIELDS, bottom-up and top-down, V1..V5 headers.
	 * Alpha is only trusted when the bitmap declares an alpha mask and is not all zero. */
	naru_dib_status naru_dib_decode(const uint8_t* dib, size_t bytes, naru_image* out);

	/* Pixels (4 bytes each, top-down, R,G,B,x — the 4th byte is ignored) -> CF_DIB:
	 * BITMAPINFOHEADER + 24 bit BI_RGB bottom-up rows. `stride` is the source row length. */
	uint8_t* naru_dib_encode_rgb24(const uint8_t* rgbx, uint32_t width, uint32_t height,
	                               size_t stride, size_t* out_bytes);

	/* Where the pixel array of a DIB starts, for building a BITMAPFILEHEADER in front of
	 * it. Returns 0 when the header can not be parsed. */
	size_t naru_dib_pixel_offset(const uint8_t* dib, size_t bytes);

	void naru_image_free(naru_image* image);

#ifdef __cplusplus
}
#endif

#endif /* NARU_CLIP_CONVERT_H */
