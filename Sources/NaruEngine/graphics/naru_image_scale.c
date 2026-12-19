/* Image scaling for FreeRDP with Accelerate (vImage).
 *
 * Our FreeRDP build has neither swscale nor cairo, so freerdp_image_scaling_supported() is
 * FALSE unless a scaler is registered — and without it the RDPGFX client never offers the
 * 10.5/10.6 and 11.x capability sets (scaled surface-to-output mapping, HEVC). Once registered,
 * FreeRDP routes EVERY freerdp_image_scale() call here (gdi/gfx.c output and scaled output,
 * gdi/video.c), most of them same-size copies, so that case stays a plain
 * freerdp_image_copy_no_overlap() exactly as FreeRDP's own implementation does it.
 *
 * Scaling: vImageScale_ARGB8888 (Lanczos 3, edges clamped to the source rectangle) on 4 bytes
 * per pixel in whatever channel order the buffers have. 15/16/24 bit buffers are converted
 * to and from BGRA32 around it; 8 bit (palette) and 1 bit formats are refused.
 * The vImage call itself lives in naru_vimage.c (Accelerate and WinPR headers clash). */
#include <stdlib.h>

#include <freerdp/codec/color.h>

#include "naru_internal.h"
#include "naru_vimage.h"

#define TAG CLIENT_TAG("naru.scale")

static BOOL naru_step(UINT32* step, UINT32 x, UINT32 width, UINT32 bpp)
{
	const UINT64 need = (1ull * x + width) * bpp;
	if (need > UINT32_MAX)
		return FALSE;
	if (*step == 0)
		*step = (UINT32)need;
	return *step >= need;
}

static BOOL naru_image_scale(BYTE* WINPR_RESTRICT pDstData, DWORD DstFormat, UINT32 nDstStep,
                             UINT32 nXDst, UINT32 nYDst, UINT32 nDstWidth, UINT32 nDstHeight,
                             const BYTE* WINPR_RESTRICT pSrcData, DWORD SrcFormat, UINT32 nSrcStep,
                             UINT32 nXSrc, UINT32 nYSrc, UINT32 nSrcWidth, UINT32 nSrcHeight,
                             void* userdata)
{
	(void)userdata;

	const UINT32 srcBpp = FreeRDPGetBytesPerPixel(SrcFormat);
	const UINT32 dstBpp = FreeRDPGetBytesPerPixel(DstFormat);
	/* 15/16/24/32 bit; no palette (8 bit) or monochrome */
	if (!pDstData || !pSrcData || (srcBpp < 2) || (dstBpp < 2))
		return FALSE;
	if (!naru_step(&nDstStep, nXDst, nDstWidth, dstBpp) ||
	    !naru_step(&nSrcStep, nXSrc, nSrcWidth, srcBpp))
		return FALSE;

	/* direct copy is much faster than scaling (and what FreeRDP does itself) */
	if ((nDstWidth == nSrcWidth) && (nDstHeight == nSrcHeight))
		return freerdp_image_copy_no_overlap(pDstData, DstFormat, nDstStep, nXDst, nYDst,
		                                     nDstWidth, nDstHeight, pSrcData, SrcFormat, nSrcStep,
		                                     nXSrc, nYSrc, NULL, FREERDP_FLIP_NONE);
	if ((nDstWidth == 0) || (nDstHeight == 0))
		return TRUE;
	if ((nSrcWidth == 0) || (nSrcHeight == 0))
		return FALSE;

	BOOL rc = FALSE;
	BYTE* srcTmp = NULL;
	BYTE* dstTmp = NULL;

	/* vImage works on 4 bytes per pixel: the source's own 32 bit format, else BGRA32 */
	const DWORD work = (srcBpp == 4) ? SrcFormat : PIXEL_FORMAT_BGRA32;
	const BYTE* src = NULL;
	size_t srcRowBytes = 0;
	if (srcBpp == 4)
	{
		src = &pSrcData[1ull * nYSrc * nSrcStep + 4ull * nXSrc];
		srcRowBytes = nSrcStep;
	}
	else
	{
		srcRowBytes = 4ull * nSrcWidth;
		srcTmp = malloc(srcRowBytes * nSrcHeight);
		if (!srcTmp)
			goto fail;
		if (!freerdp_image_copy_no_overlap(srcTmp, work, (UINT32)srcRowBytes, 0, 0, nSrcWidth,
		                                   nSrcHeight, pSrcData, SrcFormat, nSrcStep, nXSrc, nYSrc,
		                                   NULL, FREERDP_FLIP_NONE))
			goto fail;
		src = srcTmp;
	}

	/* straight into the destination if it has the same channel layout (the 4th byte is
	 * carried over as freerdp_image_copy does it between X and A formats) */
	const BOOL direct = (dstBpp == 4) && FreeRDPAreColorFormatsEqualNoAlpha(DstFormat, work);
	BYTE* dst = NULL;
	size_t dstRowBytes = 0;
	if (direct)
	{
		dst = &pDstData[1ull * nYDst * nDstStep + 4ull * nXDst];
		dstRowBytes = nDstStep;
	}
	else
	{
		dstRowBytes = 4ull * nDstWidth;
		dstTmp = malloc(dstRowBytes * nDstHeight);
		if (!dstTmp)
			goto fail;
		dst = dstTmp;
	}

	const long err = naru_vimage_scale32(src, nSrcWidth, nSrcHeight, srcRowBytes, dst, nDstWidth,
	                                     nDstHeight, dstRowBytes);
	if (err != 0)
	{
		WLog_WARN(TAG,
		          "vImageScale_ARGB8888 %" PRIu32 "x%" PRIu32 " -> %" PRIu32 "x%" PRIu32
		          " failed: %ld",
		          nSrcWidth, nSrcHeight, nDstWidth, nDstHeight, err);
		goto fail;
	}

	if (direct)
		rc = TRUE;
	else
		rc = freerdp_image_copy_no_overlap(pDstData, DstFormat, nDstStep, nXDst, nYDst, nDstWidth,
		                                   nDstHeight, dstTmp, work, (UINT32)dstRowBytes, 0, 0,
		                                   NULL, FREERDP_FLIP_NONE);
fail:
	free(srcTmp);
	free(dstTmp);
	return rc;
}

void naru_register_image_scaler(void)
{
	if (!freerdp_set_image_scaling_function(naru_image_scale, NULL))
		WLog_WARN(TAG, "registering the image scaler failed");
}
