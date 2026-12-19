/* Private to the NaruEngine target: a plain C bridge to vImage.
 *
 * Kept apart from FreeRDP/WinPR headers: Accelerate pulls in CoreFoundation, whose COM types
 * (REFIID, S_OK, ...) clash with WinPR's. This header uses standard C types only. */
#ifndef NARU_VIMAGE_H
#define NARU_VIMAGE_H

#include <stddef.h>

/* Scales a 4 bytes per pixel image of any channel order (vImageScale_ARGB8888, Lanczos 3,
 * edges clamped to the source). Source and destination must not overlap.
 * Returns 0 on success, else the (negative) vImage error code. */
long naru_vimage_scale32(const void* src, size_t srcWidth, size_t srcHeight, size_t srcRowBytes,
                         void* dst, size_t dstWidth, size_t dstHeight, size_t dstRowBytes);

#endif /* NARU_VIMAGE_H */
