/*
 * Colour description / HDR plane (naru_colour.c): hooks for naru_stats.c and naru_session.c.
 * Private to the facade. build/handoff/hdr.md.
 */
#ifndef NARU_COLOUR_H
#define NARU_COLOUR_H

#include <freerdp/client/rdpgfx.h>

#include "naru_internal.h"

/* naru_stats.c, RDPGFX SurfaceCommand wrapper, after gdi's handler ran (GFX channel thread):
 * reads the decoder's colour description and, when HDR output is on, fills the HDR plane. */
void naru_colour_surface_command(naru_session* s, RdpgfxClientContext* gfx,
                                 const RDPGFX_SURFACE_COMMAND* cmd, UINT rc);

/* naru_stats.c: a (re)connected RDPGFX channel: the old decoders are gone. */
void naru_colour_channel_reset(naru_session* s);

/* naru_session.c, naru_session_free (no thread of the session runs any more). */
void naru_colour_session_free(naru_session* s);

#endif /* NARU_COLOUR_H */
