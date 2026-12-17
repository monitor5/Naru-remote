/*
 * Plain-C seam between the two halves of the clipboard bridge:
 *  - naru_clipboard.c: the FreeRDP / cliprdr half (protocol state, server requests, cache);
 *  - naru_pasteboard.m: the AppKit half (NSPasteboard reads, lazy promises, main thread).
 *
 * No Apple or WinPR types here.
 */
#ifndef NARU_PASTEBOARD_H
#define NARU_PASTEBOARD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct naru_clipboard naru_clipboard;
typedef struct naru_pb naru_pb;

/* What a pasteboard holds, as far as the bridge is concerned. */
enum
{
	NARU_KIND_TEXT = 0x01,
	NARU_KIND_HTML = 0x02,
	NARU_KIND_RTF = 0x04,
	NARU_KIND_IMAGE = 0x08,
	NARU_KIND_FILES = 0x10
};

/* Pasteboard representations the AppKit half may ask the core for (remote -> local). */
typedef enum
{
	NARU_PBT_STRING = 0, /* UTF-8 text */
	NARU_PBT_HTML = 1,   /* UTF-8 HTML with a charset declaration */
	NARU_PBT_RTF = 2,
	NARU_PBT_PNG = 3,
	NARU_PBT_TIFF = 4
} naru_pb_type;

typedef struct
{
	uint32_t kinds;   /* NARU_KIND_* */
	long change;      /* NSPasteboard changeCount */
	bool owned;       /* holds data this bridge wrote (the server's own clipboard) */
	bool transient;   /* org.nspasteboard.TransientType: do not announce */
} naru_pb_snap;


/* ---- AppKit half (naru_pasteboard.m) ---------------------------------------------- */

/* Uses [NSPasteboard generalPasteboard], or the named pasteboard given in the environment
 * variable NARU_CLIP_PASTEBOARD (test hook). `core` is not retained: the core owns the pb. */
naru_pb* naru_pb_create(naru_clipboard* core);
/* Final release, any thread. */
void naru_pb_destroy(naru_pb* pb);

/* Cheap, any thread: types + changeCount only, never reads data. */
void naru_pb_snapshot(naru_pb* pb, naru_pb_snap* snap);

/* Reads local data for the server (worker thread). Returns malloc'ed bytes or NULL.
 *   TEXT: UTF-8 (no terminator counted), HTML: UTF-8, RTF: raw bytes,
 *   IMAGE: raw bytes of the best image type on offer (PNG > TIFF > any public.image),
 *   FILES: text/uri-list ("file:///...\r\n" per item). */
uint8_t* naru_pb_read(naru_pb* pb, uint32_t kind, size_t max_bytes, size_t* len);

/* Remote -> local: asynchronously (main queue) replaces the pasteboard with a lazy offer of
 * `kinds`, provided the core still wants generation `gen` by then. */
void naru_pb_offer(naru_pb* pb, uint32_t kinds, uint64_t gen);

/* Remote -> local files: asynchronously (main queue) calls naru_clip_offer_files_main();
 * FreeRDP's file helper writes the general pasteboard itself. */
void naru_pb_offer_files(naru_pb* pb, uint64_t gen);

/* The channel went away: asynchronously drops the current provider and clears the
 * pasteboard if it still holds our offer. */
void naru_pb_detach(naru_pb* pb);

/* true when pb is [NSPasteboard generalPasteboard]. */
bool naru_pb_is_general(const naru_pb* pb);


/* ---- core callbacks used by the AppKit half (naru_clipboard.c) --------------------- */

void naru_clip_retain(naru_clipboard* core);
void naru_clip_release(naru_clipboard* core);

/* Main thread, right before writing an offer: generation still current, channel alive and
 * the local pasteboard was not announced to the server in the meantime. */
bool naru_clip_offer_wanted(naru_clipboard* core, uint64_t gen);

/* Remote -> local data for a lazy promise (normally on the main thread). Blocks until the
 * server answered or a timeout passed. Returns malloc'ed bytes or NULL. */
uint8_t* naru_clip_provide(naru_clipboard* core, uint64_t gen, naru_pb_type type, size_t* len);

/* Main thread: hands the prefetched file list of generation `gen` to FreeRDP's file helper.
 * NARU_OFFER_DONE if the helper wrote the (general) pasteboard. Never blocks: BUSY when
 * another thread is inside the file helper. */
bool naru_clip_offer_files_main(naru_clipboard* core, uint64_t gen);

/* true while the calling thread reads the local pasteboard on behalf of `core` (so a
 * provider of this very core must not ask the server for its own data). */
bool naru_clip_is_reading_thread(const naru_clipboard* core);

#endif /* NARU_PASTEBOARD_H */
