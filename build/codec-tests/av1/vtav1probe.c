/* Is there any VideoToolbox AV1 decoder on this Mac (hardware or Apple software)?
 * 1) VTIsHardwareDecodeSupported('av01'); 2) a real 1280x720 AV1 key frame (libaom) with an av1C
 * format description: VTDecompressionSessionCreate with no decoder specification (Apple picks,
 * software allowed), then with hardware required, and a decode of the frame. */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <VideoToolbox/VideoToolbox.h>
#include <aom/aom_encoder.h>
#include <aom/aomcx.h>

static void out(void* a, void* b, OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime t, CMTime d)
{ (void)a;(void)b;(void)f;(void)t;(void)d; printf("  output callback: status %d, image %s\n", (int)st, img ? "yes" : "no"); }

int main(void)
{
	printf("VTIsHardwareDecodeSupported(av01) = %d\n", VTIsHardwareDecodeSupported('av01'));
	aom_codec_ctx_t ctx; aom_codec_enc_cfg_t cfg; aom_codec_enc_config_default(aom_codec_av1_cx(), &cfg, AOM_USAGE_REALTIME);
	int w = 1280, h = 720; cfg.g_w = w; cfg.g_h = h; cfg.g_lag_in_frames = 0;
	aom_codec_enc_init(&ctx, aom_codec_av1_cx(), &cfg, 0); aom_codec_control(&ctx, AOME_SET_CPUUSED, 9);
	aom_image_t* img = aom_img_alloc(NULL, AOM_IMG_FMT_I420, w, h, 32);
	for (int i = 0; i < 3; i++) memset(img->planes[i], 100 + i * 20, (size_t)img->stride[i] * (i ? h / 2 : h));
	aom_codec_encode(&ctx, img, 0, 1, 0);
	const aom_codec_cx_pkt_t* pkt; aom_codec_iter_t it = NULL; unsigned char* tu = NULL; size_t tusz = 0;
	while ((pkt = aom_codec_get_cx_data(&ctx, &it))) if (pkt->kind == AOM_CODEC_CX_FRAME_PKT) { tu = malloc(pkt->data.frame.sz); memcpy(tu, pkt->data.frame.buf, pkt->data.frame.sz); tusz = pkt->data.frame.sz; }
	/* find the sequence header OBU (type 1) */
	size_t pos = 0, seqStart = 0, seqLen = 0;
	while (pos < tusz) { size_t start = pos; unsigned char hd = tu[pos++]; int type = (hd >> 3) & 15; if (hd & 4) pos++;
		unsigned long long sz = 0; int sh = 0; unsigned char b; do { b = tu[pos++]; sz |= (unsigned long long)(b & 0x7f) << sh; sh += 7; } while (b & 0x80);
		pos += sz; if (type == 1) { seqStart = start; seqLen = pos - start; } }
	printf("key frame TU %zu bytes, sequence header OBU %zu bytes\n", tusz, seqLen);
	unsigned char* av1c = malloc(4 + seqLen); av1c[0] = 0x81; av1c[1] = 0x08; av1c[2] = 0x0c; av1c[3] = 0; /* profile 0 level 4.0? seq_level_idx 8, 8-bit 4:2:0 */
	memcpy(av1c + 4, tu + seqStart, seqLen);
	CFDataRef rec = CFDataCreate(NULL, av1c, (CFIndex)(4 + seqLen));
	const void* k1[] = { CFSTR("av1C") }; const void* v1[] = { rec };
	CFDictionaryRef atoms = CFDictionaryCreate(NULL, k1, v1, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	const void* k2[] = { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms }; const void* v2[] = { atoms };
	CFDictionaryRef ext = CFDictionaryCreate(NULL, k2, v2, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CMVideoFormatDescriptionRef fmt = NULL;
	OSStatus st = CMVideoFormatDescriptionCreate(NULL, 'av01', w, h, ext, &fmt);
	printf("CMVideoFormatDescriptionCreate(av01): %d\n", (int)st);
	for (int mode = 0; mode < 3; mode++) {
		CFDictionaryRef spec = NULL;
		if (mode == 1) { const void* k[] = { kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder }; const void* v[] = { kCFBooleanTrue }; spec = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); }
		if (mode == 2) { const void* k[] = { kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder }; const void* v[] = { kCFBooleanFalse }; spec = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); }
		VTDecompressionSessionRef s = NULL; VTDecompressionOutputCallbackRecord cb = { out, NULL };
		st = VTDecompressionSessionCreate(NULL, fmt, spec, NULL, &cb, &s);
		printf("session (%s): %d\n", mode == 0 ? "no specification" : mode == 1 ? "hardware required" : "software only", (int)st);
		if (st == noErr) {
			CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
			CMBlockBufferCreateWithMemoryBlock(NULL, tu, tusz, kCFAllocatorNull, NULL, 0, tusz, 0, &bb);
			CMSampleBufferCreateReady(NULL, bb, fmt, 1, 0, NULL, 1, &tusz, &sb);
			VTDecodeInfoFlags fl = 0; st = VTDecompressionSessionDecodeFrame(s, sb, 0, NULL, &fl);
			VTDecompressionSessionWaitForAsynchronousFrames(s);
			printf("  decode: %d\n", (int)st);
			VTDecompressionSessionInvalidate(s); CFRelease(s);
		}
	}
	return 0;
}
