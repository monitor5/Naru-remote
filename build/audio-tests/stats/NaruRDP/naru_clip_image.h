/*
 * Clipboard image conversions backed by ImageIO / CoreGraphics. Plain C interface (no
 * Apple types) so WinPR C files can include it.
 *
 * Every function returns a malloc'ed buffer the caller free()s, or NULL on failure
 * (undecodable input, out of memory, or output larger than `max_bytes`).
 */
#ifndef NARU_CLIP_IMAGE_H
#define NARU_CLIP_IMAGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C"
{
#endif

	/* Any image ImageIO reads (PNG, TIFF, JPEG, HEIC, GIF, BMP, ...) -> CF_DIB:
	 * BITMAPINFOHEADER + 24 bit BI_RGB bottom-up rows, converted to sRGB and composited
	 * over white. Uses the first image of the source. */
	uint8_t* naru_image_to_dib(const uint8_t* data, size_t len, size_t max_bytes,
	                           size_t* out_len);

	/* Any image -> PNG (keeps alpha). PNG input is returned as an unchanged copy. */
	uint8_t* naru_image_to_png(const uint8_t* data, size_t len, size_t max_bytes,
	                           size_t* out_len);

	/* Any image -> TIFF (keeps alpha). */
	uint8_t* naru_image_to_tiff(const uint8_t* data, size_t len, size_t max_bytes,
	                            size_t* out_len);

	/* CF_DIB / CF_DIBV5 (no BITMAPFILEHEADER) -> PNG / TIFF in sRGB, via naru_dib_decode().
	 * Alpha is kept only when the decoder reports has_alpha; otherwise the output is
	 * opaque. */
	uint8_t* naru_dib_to_png(const uint8_t* dib, size_t len, size_t max_bytes, size_t* out_len);
	uint8_t* naru_dib_to_tiff(const uint8_t* dib, size_t len, size_t max_bytes,
	                          size_t* out_len);

	/* true when `data` starts with the 8 byte PNG signature. */
	bool naru_is_png(const uint8_t* data, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* NARU_CLIP_IMAGE_H */
