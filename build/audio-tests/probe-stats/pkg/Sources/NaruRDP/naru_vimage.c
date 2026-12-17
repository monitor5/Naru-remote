/* The Accelerate side of naru_image_scale.c — see naru_vimage.h. No FreeRDP/WinPR headers. */
#include <Accelerate/Accelerate.h>

#include "naru_vimage.h"

long naru_vimage_scale32(const void* src, size_t srcWidth, size_t srcHeight, size_t srcRowBytes,
                         void* dst, size_t dstWidth, size_t dstHeight, size_t dstRowBytes)
{
	const vImage_Buffer in = { .data = (void*)src,
		                       .height = srcHeight,
		                       .width = srcWidth,
		                       .rowBytes = srcRowBytes };
	const vImage_Buffer out = { .data = dst,
		                        .height = dstHeight,
		                        .width = dstWidth,
		                        .rowBytes = dstRowBytes };
	return (long)vImageScale_ARGB8888(&in, &out, NULL, kvImageNoFlags);
}
