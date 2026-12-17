/*
 * Clipboard image conversions (see naru_clip_image.h): ImageIO + CoreGraphics only.
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <stdlib.h>
#include <string.h>

#include "naru_clip_convert.h"
#include "naru_clip_image.h"

static const uint8_t kPngSignature[8] = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

bool naru_is_png(const uint8_t* data, size_t len)
{
	return data && len >= sizeof(kPngSignature) &&
	       memcmp(data, kPngSignature, sizeof(kPngSignature)) == 0;
}

static uint8_t* copy_out(CFDataRef cf, size_t max_bytes, size_t* out_len)
{
	if (!cf)
		return NULL;
	const size_t n = (size_t)CFDataGetLength(cf);
	if (n == 0 || n > max_bytes)
		return NULL;
	uint8_t* out = malloc(n);
	if (!out)
		return NULL;
	memcpy(out, CFDataGetBytePtr(cf), n);
	if (out_len)
		*out_len = n;
	return out;
}

/* First image of `data`, or NULL. Refuses images above NARU_IMAGE_MAX_PIXELS before
 * decoding them. Returns a +1 reference. */
static CGImageRef create_first_image(const uint8_t* data, size_t len)
{
	if (!data || len == 0 || len > (size_t)LONG_MAX)
		return NULL;
	CFDataRef cf = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)len,
	                                           kCFAllocatorNull);
	if (!cf)
		return NULL;
	CGImageRef image = NULL;
	CGImageSourceRef src = CGImageSourceCreateWithData(cf, NULL);
	if (src && CGImageSourceGetCount(src) > 0)
	{
		NSDictionary* props =
		    CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
		NSNumber* pw = props[(__bridge NSString*)kCGImagePropertyPixelWidth];
		NSNumber* ph = props[(__bridge NSString*)kCGImagePropertyPixelHeight];
		bool ok = true;
		if (pw && ph)
		{
			const unsigned long long px =
			    pw.unsignedLongLongValue * (unsigned long long)ph.unsignedLongLongValue;
			ok = pw.unsignedLongLongValue > 0 && ph.unsignedLongLongValue > 0 &&
			     pw.unsignedLongLongValue <= UINT32_MAX && ph.unsignedLongLongValue <= UINT32_MAX &&
			     px <= NARU_IMAGE_MAX_PIXELS;
		}
		if (ok)
			image = CGImageSourceCreateImageAtIndex(src, 0, NULL);
		if (image && (uint64_t)CGImageGetWidth(image) * CGImageGetHeight(image) >
		                 NARU_IMAGE_MAX_PIXELS)
		{
			CGImageRelease(image);
			image = NULL;
		}
	}
	if (src)
		CFRelease(src);
	CFRelease(cf);
	return image;
}

/* Encodes `image` with ImageIO. `type` is a UTI string ("public.png", "public.tiff"). */
static uint8_t* encode_image(CGImageRef image, CFStringRef type, CFDictionaryRef props,
                             size_t max_bytes, size_t* out_len)
{
	CFMutableDataRef out = CFDataCreateMutable(kCFAllocatorDefault, 0);
	if (!out)
		return NULL;
	uint8_t* result = NULL;
	CGImageDestinationRef dst = CGImageDestinationCreateWithData(out, type, 1, NULL);
	if (dst)
	{
		CGImageDestinationAddImage(dst, image, props);
		if (CGImageDestinationFinalize(dst))
			result = copy_out(out, max_bytes, out_len);
		CFRelease(dst);
	}
	CFRelease(out);
	return result;
}

static CFDictionaryRef tiff_properties(void)
{
	/* LZW keeps clipboard TIFFs reasonably small; every TIFF reader handles it. */
	NSDictionary* d = @{
		(__bridge NSString*)kCGImagePropertyTIFFDictionary :
		    @{(__bridge NSString*)kCGImagePropertyTIFFCompression : @5}
	};
	return (__bridge_retained CFDictionaryRef)d;
}

static uint8_t* image_data_to(const uint8_t* data, size_t len, bool tiff, size_t max_bytes,
                              size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	@autoreleasepool
	{
		CGImageRef image = create_first_image(data, len);
		if (!image)
			return NULL;
		CFDictionaryRef props = tiff ? tiff_properties() : NULL;
		uint8_t* out = encode_image(image, tiff ? CFSTR("public.tiff") : CFSTR("public.png"),
		                            props, max_bytes, out_len);
		if (props)
			CFRelease(props);
		CGImageRelease(image);
		return out;
	}
}

uint8_t* naru_image_to_png(const uint8_t* data, size_t len, size_t max_bytes, size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	if (naru_is_png(data, len))
	{
		if (len > max_bytes)
			return NULL;
		uint8_t* out = malloc(len);
		if (!out)
			return NULL;
		memcpy(out, data, len);
		if (out_len)
			*out_len = len;
		return out;
	}
	return image_data_to(data, len, false, max_bytes, out_len);
}

uint8_t* naru_image_to_tiff(const uint8_t* data, size_t len, size_t max_bytes, size_t* out_len)
{
	return image_data_to(data, len, true, max_bytes, out_len);
}

uint8_t* naru_image_to_dib(const uint8_t* data, size_t len, size_t max_bytes, size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	@autoreleasepool
	{
		CGImageRef image = create_first_image(data, len);
		if (!image)
			return NULL;
		const size_t w = CGImageGetWidth(image);
		const size_t h = CGImageGetHeight(image);
		const uint64_t dib_size = 40 + (uint64_t)((w * 24 + 31) / 32) * 4 * h;
		if (w == 0 || h == 0 || dib_size > max_bytes)
		{
			CGImageRelease(image);
			return NULL;
		}

		uint8_t* out = NULL;
		const size_t stride = w * 4;
		uint8_t* pixels = malloc(stride * h);
		CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		CGContextRef ctx =
		    (pixels && srgb)
		        ? CGBitmapContextCreate(pixels, w, h, 8, stride, srgb,
		                                kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big)
		        : NULL;
		if (ctx)
		{
			const CGRect r = CGRectMake(0, 0, (CGFloat)w, (CGFloat)h);
			CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
			CGContextFillRect(ctx, r);
			CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
			CGContextDrawImage(ctx, r, image);
			CGContextFlush(ctx);
			size_t n = 0;
			out = naru_dib_encode_rgb24(pixels, (uint32_t)w, (uint32_t)h, stride, &n);
			if (out && n > max_bytes)
			{
				free(out);
				out = NULL;
			}
			else if (out && out_len)
				*out_len = n;
			CGContextRelease(ctx);
		}
		if (srgb)
			CGColorSpaceRelease(srgb);
		free(pixels);
		CGImageRelease(image);
		return out;
	}
}

static void release_pixels(void* info, const void* data, size_t size)
{
	(void)info;
	(void)size;
	free((void*)data);
}

/* Straight-alpha (or opaque) sRGB CGImage that takes ownership of `img->rgba`. */
static CGImageRef create_cgimage(naru_image* img)
{
	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	if (!srgb)
		return NULL;
	const size_t stride = (size_t)img->width * 4;
	CGDataProviderRef provider =
	    CGDataProviderCreateWithData(NULL, img->rgba, stride * img->height, release_pixels);
	if (!provider)
	{
		CGColorSpaceRelease(srgb);
		return NULL;
	}
	img->rgba = NULL; /* owned by the provider now */
	const CGBitmapInfo info = (img->has_alpha ? kCGImageAlphaLast : kCGImageAlphaNoneSkipLast) |
	                          kCGBitmapByteOrder32Big;
	CGImageRef image = CGImageCreate(img->width, img->height, 8, 32, stride, srgb, info,
	                                 provider, NULL, false, kCGRenderingIntentDefault);
	CGDataProviderRelease(provider);
	CGColorSpaceRelease(srgb);
	return image;
}

static uint8_t* dib_to(const uint8_t* dib, size_t len, bool tiff, size_t max_bytes,
                       size_t* out_len)
{
	if (out_len)
		*out_len = 0;
	naru_image img;
	if (naru_dib_decode(dib, len, &img) != NARU_DIB_OK)
		return NULL;
	@autoreleasepool
	{
		CGImageRef image = create_cgimage(&img);
		naru_image_free(&img);
		if (!image)
			return NULL;
		CFDictionaryRef props = tiff ? tiff_properties() : NULL;
		uint8_t* out = encode_image(image, tiff ? CFSTR("public.tiff") : CFSTR("public.png"),
		                            props, max_bytes, out_len);
		if (props)
			CFRelease(props);
		CGImageRelease(image);
		return out;
	}
}

uint8_t* naru_dib_to_png(const uint8_t* dib, size_t len, size_t max_bytes, size_t* out_len)
{
	return dib_to(dib, len, false, max_bytes, out_len);
}

uint8_t* naru_dib_to_tiff(const uint8_t* dib, size_t len, size_t max_bytes, size_t* out_len)
{
	return dib_to(dib, len, true, max_bytes, out_len);
}
