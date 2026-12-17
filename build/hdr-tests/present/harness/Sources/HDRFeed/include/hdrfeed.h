#ifndef HDRFEED_H
#define HDRFEED_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* One synthetic HEVC stream fed through the engine's decoder (freerdp_hevc_decompress, as gdi's
 * SurfaceCommand handler does) and the facade's colour hook (naru_colour_surface_command, as the
 * RDPGFX wrapper does) for a fake session whose desktop is desk_w x desk_h with the video surface
 * at (ox, oy). The desktop framebuffer is BGRX like gdi's; the decoded surface is copied into it
 * 1:1 like an unscaled SurfaceToOutput mapping. */
typedef struct hdrfeed hdrfeed;

hdrfeed* hdrfeed_open(const char* aus_path, uint32_t w, uint32_t h, uint32_t desk_w, uint32_t desk_h,
                      uint32_t ox, uint32_t oy);
size_t hdrfeed_frames(const hdrfeed* f);
/* decodes frame i (0 = IDR) and runs the colour hook; false on a decode error */
bool hdrfeed_decode(hdrfeed* f, size_t i);
/* the fake naru_session* (for naru_session_* / MetalRenderer.upload hdrSession) */
void* hdrfeed_session(hdrfeed* f);
uint8_t* hdrfeed_framebuffer(hdrfeed* f);
uint32_t hdrfeed_stride(const hdrfeed* f);
void hdrfeed_close(hdrfeed* f);

#endif
