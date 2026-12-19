/*
 * Clipboard bridge, FreeRDP half: MS-RDPECLIP (cliprdr) <-> naru_pasteboard.m.
 *
 * Threads
 *   P  protocol thread: attach / detach (ChannelConnected / ChannelDisconnected),
 *      naru_clipboard_link_down (right before an auto-reconnect).
 *   C  cliprdr channel thread: every Server* callback. Never blocks.
 *   M  main thread: lazy pasteboard promises (another app pastes), pasteboard writes, the
 *      file helper offer. M never blocks on a lock that can be held long: it waits for the
 *      server only inside fetch(), which pumps the run loop (naru_pb_main_pump: private
 *      common mode, events dispatched) so the session keeps drawing and taking input.
 *   W  private serial queues per session: read_q (server data requests), notify_q (format
 *      list announcements), offer_q (remote file list), prefetch_q (eager text fetch).
 *
 * Waiting for the server (fetch): one FormatDataRequest in flight per session (responses
 * carry no id). Budgets: main thread text/HTML/RTF 1 s, images 15 s (events keep flowing);
 * other threads 5 s / 30 s; prefetch 15 s. A waiter that gives up leaves the request in
 * flight, its answer lands in the per-generation cache, and the provider puts a fresh promise
 * on the pasteboard so the next paste is served from the cache (AppKit never asks the same
 * item twice). A request unanswered for 3 s marks the server stalled (main-thread text
 * pastes answer from the cache only); one unanswered for 10 s is abandoned when another
 * format is wanted. Detach, link_down and a new server format list wake every waiter at once.
 *
 * Prefetch (policy in naru_pasteboard.m): CF_UNICODETEXT when a server list arrives while
 * Naru is active (or was within 5 s) and when Naru resigns active; HTML / RTF only if the
 * text was <= 256 KB and came within 500 ms. Never images or files (mstsc-style laziness).
 *
 * Locks (order: file_lock -> g_files_mutex -> lock; g_pb_mutex in naru_pasteboard.m is a
 * leaf taken only around NSPasteboard calls)
 *   lock           short sections only (state, cache, every send). Never held while
 *                  waiting for the server (except inside cond waits) or across AppKit.
 *   file_lock      calls into this session's CliprdrFileContext vs detach's uninit/free.
 *   g_files_mutex  process-wide: FreeRDP's Apple file helper keeps offers, download queue
 *                  and download directory in statics, and uninit/free of ANY context
 *                  removes all of them. Serialises offer / uninit / free across sessions.
 *   M only try-locks file_lock and g_files_mutex (an offer retries every 50 ms), because
 *   detach holds them while FreeRDP waits for a running download.
 *   detach sets `detached` under lock first thing, so after it nobody sends or touches the
 *   file context; it never waits for M.
 *
 * Ownership of the Mac pasteboard (several sessions in one process): the session whose
 * server format list arrived last owns it (its promise is the one on the pasteboard; the
 * previous owner's provider is simply dropped by AppKit). Only the key session window polls
 * changeCount and announces Mac copies (Swift layer). A session reads another session's
 * promise like any app (on its read_q, off the main thread), which is how copy in session B
 * -> paste in session A works. Files: g_file_owner is the session whose files FreeRDP's
 * helper offers; when another session tears down its file context (which wipes the helper's
 * statics) the owner offers its files again if the pasteboard still shows them. With the
 * proposed FreeRDP patch (FREERDP_CLIPRDR_FILE_APPLE_PER_CONTEXT) the helper keeps state per
 * context and that re-offer is compiled out.
 *
 * Lifetime: refcounted. The session holds one reference from attach to detach; every
 * queued job, every pasteboard provider and every main-queue block holds one more.
 */
#include <dispatch/dispatch.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <winpr/clipboard.h>
#include <winpr/wlog.h>

#include <freerdp/channels/cliprdr.h>
#include <freerdp/client/client_cliprdr_file.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/settings.h>
#include <freerdp/utils/cliprdr_utils.h>

#include "naru_clip_convert.h"
#include "naru_clip_image.h"
#include "naru_internal.h"
#include "naru_pasteboard.h"

#define TAG "com.naru.clipboard"

/* Format ids we announce for registered (named) formats. Any id >= 0xC000 will do. */
#define NARU_ID_HTML 0xC0F0u
#define NARU_ID_RTF 0xC0F1u
#define NARU_ID_PNG 0xC0F2u
#define NARU_ID_FGD 0xC0F3u

#define NAME_HTML "HTML Format"
#define NAME_RTF "Rich Text Format"
#define NAME_PNG "PNG"
#define NAME_FGD "FileGroupDescriptorW"

#define MAX_PAYLOAD (256u * 1024u * 1024u) /* largest clipboard payload either way */

/* How long a paste may wait for the server (see wait_budget()). The main thread pumps its
 * run loop meanwhile (the session keeps drawing); image waits also dispatch events. */
#define MAIN_WAIT_TEXT_MS 1000u   /* text / HTML / RTF pasted into another app */
#define MAIN_WAIT_IMAGE_MS 15000u /* images: events keep flowing, so no beachball */
#define BG_WAIT_TEXT_MS 5000u     /* a reader on another thread (e.g. a second session) */
#define BG_WAIT_IMAGE_MS 30000u
#define PREFETCH_WAIT_MS 15000u
#define FILELIST_WAIT_MS 30000u
#define STALL_MS 3000u    /* a request unanswered this long: the server is stalled, main-thread
                             text pastes answer from the cache only */
#define ABANDON_MS 60000u       /* forget an unanswered request after this long */
#define ABANDON_OTHER_MS 10000u /* ... or after this long when a different format is wanted */

/* Eager prefetch (policy in naru_pasteboard.m): CF_UNICODETEXT always; HTML and RTF only
 * when the text was at most this big and arrived this fast (their size is unknown before
 * they are fetched, and a request on the wire can not be cancelled). */
#define PREFETCH_RICH_MAX_TEXT (256u * 1024u)
#define PREFETCH_RICH_MAX_MS 500u

#define CACHE_SLOTS 8

typedef enum
{
	WAIT_TEXT,
	WAIT_IMAGE,
	WAIT_PREFETCH,
	WAIT_FILELIST
} wait_kind;

typedef struct
{
	uint32_t fmt;
	bool ok;
	uint8_t* data;
	size_t len;
} cache_entry;

struct naru_clipboard
{
	atomic_int refs;

	pthread_mutex_t lock;
	pthread_cond_t cond;
	pthread_mutex_t file_lock;
	atomic_bool detached;

	/* ---- guarded by lock ---- */
	CliprdrClientContext* cliprdr; /* NULL after detach */
	bool ready;                    /* Monitor Ready seen, caps sent */
	bool link_down;                /* the session is auto-reconnecting: nothing will answer */
	long announced_change;         /* changeCount of the last local list sent, -1 none */
	uint32_t announced_kinds;      /* NARU_KIND_* of that list: the only data the server gets */

	uint64_t generation;      /* bumped by every server format list */
	uint64_t local_announce_gen; /* generation when we last announced local data */
	uint32_t srv_kinds;       /* NARU_KIND_* the server offers (after the mask) */
	uint32_t srv_text, srv_html, srv_rtf, srv_png, srv_dib, srv_fgd; /* 0 = absent */

	cache_entry cache[CACHE_SLOTS]; /* responses for `generation` (negative ones too) */
	size_t cache_count;
	uint8_t* filelist; /* prefetched FileGroupDescriptorW of filelist_gen */
	size_t filelist_len;
	uint64_t filelist_gen;

	bool inflight; /* one FormatDataRequest at a time: responses carry no id */
	uint32_t inflight_fmt;
	uint64_t inflight_gen;
	uint64_t inflight_sent;
	uint32_t skip_responses; /* abandoned requests whose late answers must be ignored */
	uint64_t prefetch_gen;   /* newest generation a prefetch was queued for */

	/* ---- immutable after attach ---- */
	uint32_t mask; /* FreeRDP_ClipboardFeatureMask */
	CliprdrFileContext* file; /* file_lock; NULL after detach */
	wClipboard* system;       /* file_lock: uri-list -> FILEDESCRIPTORW */
	naru_pb* pb;
	dispatch_queue_t read_q;
	dispatch_queue_t notify_q;
	dispatch_queue_t offer_q;
	dispatch_queue_t prefetch_q;
	wLog* log;
};

static _Thread_local const naru_clipboard* t_reading = NULL;
static _Thread_local bool t_fetch_pending = false; /* last fetch gave up, request in flight */

/* FreeRDP's Apple file helper (client_cliprdr_file_apple.m) keeps its offer, download queue
 * and download directory in process-wide statics: cliprdr_file_context_uninit() / _free() of
 * ANY session removes the offer and the downloaded files of every session. g_files_mutex
 * serialises the calls that touch those statics (offer, uninit, free); g_file_owner is the
 * session whose files the helper offers now. When another session tears its file context
 * down, the owner offers its files again (only if the pasteboard still shows them).
 * Lock order: c->file_lock, then g_files_mutex, then c->lock. The main thread only ever
 * try-locks the first two. */
static pthread_mutex_t g_files_mutex = PTHREAD_MUTEX_INITIALIZER;
static naru_clipboard* g_file_owner = NULL; /* not retained; cleared by its own detach */
static uint64_t g_file_owner_gen = 0;

static uint64_t now_ms(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull;
}

/* ---- lifetime -------------------------------------------------------------------- */

static void cache_clear(naru_clipboard* c)
{
	for (size_t i = 0; i < c->cache_count; i++)
		free(c->cache[i].data);
	memset(c->cache, 0, sizeof(c->cache));
	c->cache_count = 0;
	free(c->filelist);
	c->filelist = NULL;
	c->filelist_len = 0;
	c->filelist_gen = 0;
}

static void clip_free(naru_clipboard* c)
{
	naru_pb_destroy(c->pb);
	if (c->read_q)
		dispatch_release(c->read_q);
	if (c->notify_q)
		dispatch_release(c->notify_q);
	if (c->offer_q)
		dispatch_release(c->offer_q);
	if (c->prefetch_q)
		dispatch_release(c->prefetch_q);
	if (c->file) /* only if attach failed half way */
	{
		pthread_mutex_lock(&g_files_mutex);
		cliprdr_file_context_free(c->file);
		pthread_mutex_unlock(&g_files_mutex);
	}
	if (c->system)
		ClipboardDestroy(c->system);
	cache_clear(c);
	pthread_cond_destroy(&c->cond);
	pthread_mutex_destroy(&c->file_lock);
	pthread_mutex_destroy(&c->lock);
	free(c);
}

void naru_clip_retain(naru_clipboard* c)
{
	atomic_fetch_add_explicit(&c->refs, 1, memory_order_relaxed);
}

void naru_clip_release(naru_clipboard* c)
{
	if (c && atomic_fetch_sub_explicit(&c->refs, 1, memory_order_acq_rel) == 1)
		clip_free(c);
}

bool naru_clip_is_reading_thread(const naru_clipboard* c)
{
	return c && t_reading == c;
}

static naru_clipboard* from_ctx(CliprdrClientContext* ctx)
{
	if (!ctx || !ctx->custom)
		return NULL;
	return (naru_clipboard*)cliprdr_file_context_get_context((CliprdrFileContext*)ctx->custom);
}

/* ---- sends (lock held) ----------------------------------------------------------- */

static bool can_send_locked(const naru_clipboard* c)
{
	return c->cliprdr && !atomic_load(&c->detached);
}

static void send_data_response_locked(naru_clipboard* c, const uint8_t* data, size_t len)
{
	if (!can_send_locked(c))
		return;
	if (len > MAX_PAYLOAD)
		data = NULL;
	CLIPRDR_FORMAT_DATA_RESPONSE r = { 0 };
	r.common.msgType = CB_FORMAT_DATA_RESPONSE;
	r.common.msgFlags = data ? CB_RESPONSE_OK : CB_RESPONSE_FAIL;
	r.common.dataLen = data ? (UINT32)len : 0;
	r.requestedFormatData = data;
	const UINT rc = c->cliprdr->ClientFormatDataResponse(c->cliprdr, &r);
	if (rc != CHANNEL_RC_OK)
		WLog_Print(c->log, WLOG_WARN, "ClientFormatDataResponse failed: %" PRIu32, rc);
}

static void send_data_response(naru_clipboard* c, const uint8_t* data, size_t len)
{
	pthread_mutex_lock(&c->lock);
	send_data_response_locked(c, data, len);
	pthread_mutex_unlock(&c->lock);
}

/* ---- server -> client data (fetch + cache) --------------------------------------- */

static cache_entry* cache_find_locked(naru_clipboard* c, uint32_t fmt)
{
	for (size_t i = 0; i < c->cache_count; i++)
	{
		if (c->cache[i].fmt == fmt)
			return &c->cache[i];
	}
	return NULL;
}

/* Takes ownership of `data`. */
static void cache_put_locked(naru_clipboard* c, uint32_t fmt, bool ok, uint8_t* data, size_t len)
{
	cache_entry* e = cache_find_locked(c, fmt);
	if (!e)
	{
		if (c->cache_count == CACHE_SLOTS)
		{
			free(c->cache[0].data);
			memmove(&c->cache[0], &c->cache[1], sizeof(cache_entry) * (CACHE_SLOTS - 1));
			c->cache_count--;
		}
		e = &c->cache[c->cache_count++];
	}
	else
		free(e->data);
	e->fmt = fmt;
	e->ok = ok && data;
	e->data = e->ok ? data : NULL;
	e->len = e->ok ? len : 0;
	if (!e->ok)
		free(data);
}

static unsigned wait_budget(wait_kind kind, bool on_main)
{
	switch (kind)
	{
		case WAIT_TEXT:
			return on_main ? MAIN_WAIT_TEXT_MS : BG_WAIT_TEXT_MS;
		case WAIT_IMAGE:
			return on_main ? MAIN_WAIT_IMAGE_MS : BG_WAIT_IMAGE_MS;
		case WAIT_PREFETCH:
			return PREFETCH_WAIT_MS;
		case WAIT_FILELIST:
		default:
			return FILELIST_WAIT_MS;
	}
}

/* Waits (never on C) until the server answered a request for `fmt` of generation `gen`, the
 * budget of `kind` ran out, the generation moved or the channel went away. A request that
 * outlives its waiter stays in flight: its answer lands in the cache, so the next paste of
 * the same data is instant. On the main thread the run loop is pumped while waiting (see
 * naru_pb_main_pump); a re-entrant main-thread paste answers from the cache only.
 * Returns a malloc'ed copy (with one extra NUL byte after `len`) or NULL. */
static uint8_t* fetch(naru_clipboard* c, uint32_t fmt, uint64_t gen, wait_kind kind, size_t* len)
{
	*len = 0;
	if (!fmt)
		return NULL;

	const bool on_main = pthread_main_np() != 0;
	uint8_t* out = NULL;
	t_fetch_pending = false;
	const uint64_t start = now_ms();
	const uint64_t deadline = start + wait_budget(kind, on_main);
	pthread_mutex_lock(&c->lock);
	for (;;)
	{
		if (atomic_load(&c->detached) || !c->cliprdr || !c->ready || c->link_down ||
		    gen != c->generation)
			break;

		const cache_entry* e = cache_find_locked(c, fmt);
		if (e)
		{
			if (e->ok && (out = malloc(e->len + 1)))
			{
				memcpy(out, e->data, e->len);
				out[e->len] = 0;
				*len = e->len;
			}
			break;
		}

		const uint64_t now = now_ms();
		if (c->inflight && (now - c->inflight_sent > ABANDON_MS ||
		                    (c->inflight_fmt != fmt && now - c->inflight_sent > ABANDON_OTHER_MS)))
		{
			WLog_Print(c->log, WLOG_WARN, "abandoning unanswered request for 0x%08" PRIx32,
			           c->inflight_fmt);
			c->inflight = false;
			c->skip_responses++;
		}
		/* Stalled server (unanswered for STALL_MS, e.g. the link died and auto-reconnect has
		 * not noticed yet): a main-thread text paste must not spend UI time on it. */
		if (on_main && kind == WAIT_TEXT && c->inflight && now - c->inflight_sent > STALL_MS)
		{
			WLog_Print(c->log, WLOG_DEBUG, "server stalled, paste answered from the cache only");
			t_fetch_pending = true;
			break;
		}
		if (!c->inflight)
		{
			const CLIPRDR_FORMAT_DATA_REQUEST req = {
				.common = { .msgType = CB_FORMAT_DATA_REQUEST, .msgFlags = 0, .dataLen = 4 },
				.requestedFormatId = fmt
			};
			const UINT rc = c->cliprdr->ClientFormatDataRequest(c->cliprdr, &req);
			if (rc != CHANNEL_RC_OK)
			{
				WLog_Print(c->log, WLOG_WARN, "ClientFormatDataRequest failed: %" PRIu32, rc);
				break;
			}
			c->inflight = true;
			c->inflight_fmt = fmt;
			c->inflight_gen = gen;
			c->inflight_sent = now;
		}
		if (now >= deadline)
		{
			WLog_Print(c->log, WLOG_WARN,
			           "no answer for server format 0x%08" PRIx32 " after %" PRIu64
			           " ms (still in flight)",
			           fmt, now - start);
			t_fetch_pending = c->inflight;
			break;
		}
		uint64_t wait = deadline - now;
		if (on_main)
		{
			/* Short slices: the answer is noticed within ~5 ms. */
			pthread_mutex_unlock(&c->lock);
			const bool pumped = naru_pb_main_pump((unsigned)(wait < 5 ? wait : 5), true);
			pthread_mutex_lock(&c->lock);
			if (!pumped)
			{
				t_fetch_pending = c->inflight; /* re-entrant paste on the main thread: cache only */
				break;
			}
			continue;
		}
		const struct timespec rel = { .tv_sec = (time_t)(wait / 1000),
			                          .tv_nsec = (long)((wait % 1000) * 1000000) };
		pthread_cond_timedwait_relative_np(&c->cond, &c->lock, &rel);
	}
	pthread_mutex_unlock(&c->lock);
	return out;
}

static UINT on_server_format_data_response(CliprdrClientContext* ctx,
                                           const CLIPRDR_FORMAT_DATA_RESPONSE* resp)
{
	naru_clipboard* c = from_ctx(ctx);
	if (!c || !resp)
		return CHANNEL_RC_OK;

	const bool ok = (resp->common.msgFlags & CB_RESPONSE_OK) && resp->requestedFormatData;
	const size_t len = ok ? resp->common.dataLen : 0;
	uint8_t* copy = NULL;
	if (ok && len <= MAX_PAYLOAD)
	{
		/* copied before taking the lock: it can be large */
		copy = malloc(len ? len : 1);
		if (copy && len)
			memcpy(copy, resp->requestedFormatData, len);
	}
	else if (ok)
		WLog_Print(c->log, WLOG_WARN, "server clipboard data too large (%zu bytes)", len);

	pthread_mutex_lock(&c->lock);
	if (c->skip_responses > 0)
	{
		c->skip_responses--;
		free(copy);
	}
	else if (c->inflight)
	{
		c->inflight = false;
		if (c->inflight_gen == c->generation)
			cache_put_locked(c, c->inflight_fmt, copy != NULL, copy, len);
		else
			free(copy);
	}
	else
		free(copy);
	pthread_cond_broadcast(&c->cond);
	pthread_mutex_unlock(&c->lock);
	return CHANNEL_RC_OK;
}

static uint32_t server_id_for(naru_clipboard* c, uint64_t gen, naru_pb_type type,
                              uint32_t* alt)
{
	uint32_t id = 0;
	*alt = 0;
	pthread_mutex_lock(&c->lock);
	if (gen == c->generation)
	{
		switch (type)
		{
			case NARU_PBT_STRING:
				id = c->srv_text;
				break;
			case NARU_PBT_HTML:
				id = c->srv_html;
				break;
			case NARU_PBT_RTF:
				id = c->srv_rtf;
				break;
			case NARU_PBT_PNG:
			case NARU_PBT_TIFF:
				id = c->srv_png ? c->srv_png : c->srv_dib;
				*alt = c->srv_png ? c->srv_dib : 0;
				break;
		}
	}
	pthread_mutex_unlock(&c->lock);
	return id;
}

uint8_t* naru_clip_provide(naru_clipboard* c, uint64_t gen, naru_pb_type type, size_t* out_len,
                           bool* pending)
{
	*out_len = 0;
	*pending = false;
	if (!c)
		return NULL;
	uint32_t alt = 0;
	const uint32_t id = server_id_for(c, gen, type, &alt);
	if (!id)
		return NULL;

	const wait_kind kind =
	    (type == NARU_PBT_PNG || type == NARU_PBT_TIFF) ? WAIT_IMAGE : WAIT_TEXT;
	const uint64_t t0 = now_ms();
	size_t len = 0;
	uint8_t* raw = fetch(c, id, gen, kind, &len);
	*pending = !raw && t_fetch_pending;
	uint8_t* out = NULL;

	switch (type)
	{
		case NARU_PBT_STRING:
			if (raw)
				out = (uint8_t*)((id == CF_UNICODETEXT) ? naru_cf_unicodetext_to_utf8(raw, len, out_len)
				                                        : naru_cf_text_to_utf8(raw, len, out_len));
			break;

		case NARU_PBT_HTML:
			if (raw)
			{
				size_t hlen = 0;
				char* html = naru_cf_html_to_html(raw, len, &hlen);
				/* NSAttributedString assumes Latin-1 without a charset (Chromium does the
				 * same) */
				static const char meta[] = "<meta charset='utf-8'>";
				if (html && (out = malloc(sizeof(meta) - 1 + hlen + 1)))
				{
					memcpy(out, meta, sizeof(meta) - 1);
					memcpy(out + sizeof(meta) - 1, html, hlen + 1);
					*out_len = sizeof(meta) - 1 + hlen;
				}
				free(html);
			}
			break;

		case NARU_PBT_RTF:
			if (raw)
			{
				while (len > 0 && raw[len - 1] == 0)
					len--;
				if (len > 0)
				{
					out = raw;
					raw = NULL;
					*out_len = len;
				}
			}
			break;

		case NARU_PBT_PNG:
		case NARU_PBT_TIFF:
		{
			const bool png = (type == NARU_PBT_PNG);
			for (int attempt = 0; attempt < 2 && !out; attempt++)
			{
				const uint32_t fid = attempt ? alt : id;
				if (attempt)
				{
					/* the alternative only if the first answer came quickly (refused or not
					 * convertible), never a second full wait */
					free(raw);
					raw = (alt && now_ms() - t0 < 1000) ? fetch(c, alt, gen, kind, &len) : NULL;
				}
				if (!raw)
					continue;
				if (fid == CF_DIB || fid == CF_DIBV5)
					out = png ? naru_dib_to_png(raw, len, MAX_PAYLOAD, out_len)
					          : naru_dib_to_tiff(raw, len, MAX_PAYLOAD, out_len);
				else if (png && naru_is_png(raw, len))
				{
					out = raw;
					raw = NULL;
					*out_len = len;
				}
				else /* "PNG" that is not, or TIFF wanted: let ImageIO convert */
					out = png ? naru_image_to_png(raw, len, MAX_PAYLOAD, out_len)
					          : naru_image_to_tiff(raw, len, MAX_PAYLOAD, out_len);
			}
			break;
		}
	}
	free(raw);
	if (!out)
		*out_len = 0;
	return out;
}

/* ---- server format list (remote -> local) ---------------------------------------- */

static bool name_is(const CLIPRDR_FORMAT* f, const char* name)
{
	return f->formatName && strcmp(f->formatName, name) == 0;
}

bool naru_clip_offer_wanted(naru_clipboard* c, uint64_t gen)
{
	pthread_mutex_lock(&c->lock);
	const bool ok = !atomic_load(&c->detached) && c->cliprdr && gen == c->generation &&
	                c->local_announce_gen < gen;
	pthread_mutex_unlock(&c->lock);
	return ok;
}

typedef struct
{
	naru_clipboard* core;
	uint64_t gen;
	uint32_t kinds;
	uint32_t fmt;
} job;

static job* job_new(naru_clipboard* c)
{
	job* j = calloc(1, sizeof(*j));
	if (!j)
		return NULL;
	naru_clip_retain(c);
	j->core = c;
	return j;
}

static void job_free(job* j)
{
	naru_clip_release(j->core);
	free(j);
}

static void filelist_job(void* arg)
{
	job* j = arg;
	naru_clipboard* c = j->core;
	uint32_t fgd = 0;
	pthread_mutex_lock(&c->lock);
	if (j->gen == c->generation)
		fgd = c->srv_fgd;
	pthread_mutex_unlock(&c->lock);

	size_t len = 0;
	uint8_t* list = fetch(c, fgd, j->gen, WAIT_FILELIST, &len);
	bool have = false;
	pthread_mutex_lock(&c->lock);
	if (list && j->gen == c->generation)
	{
		free(c->filelist);
		c->filelist = list;
		c->filelist_len = len;
		c->filelist_gen = j->gen;
		list = NULL;
		have = true;
	}
	pthread_mutex_unlock(&c->lock);
	free(list);

	if (have)
		naru_pb_offer_files(c->pb, j->gen);
	else if (j->kinds & ~(uint32_t)NARU_KIND_FILES)
		naru_pb_offer(c->pb, j->kinds & ~(uint32_t)NARU_KIND_FILES, j->gen);
	job_free(j);
}

typedef struct
{
	const uint8_t* data;
	size_t len;
} filelist_view;

static const void* filelist_fkt(void* userdata, const char* mime_type, size_t* size)
{
	const filelist_view* v = userdata;
	*size = 0;
	if (!v || !mime_type || strcmp(mime_type, NAME_FGD) != 0)
		return NULL;
	*size = v->len;
	return v->data;
}

naru_offer_result naru_clip_offer_files_main(naru_clipboard* c, uint64_t gen)
{
	/* Main thread: never wait here. file_lock / g_files_mutex can be held for as long as a
	 * running download takes (detach waits for FreeRDP's download queue). */
	if (pthread_mutex_trylock(&c->file_lock) != 0)
		return NARU_OFFER_BUSY;
	if (pthread_mutex_trylock(&g_files_mutex) != 0)
	{
		pthread_mutex_unlock(&c->file_lock);
		return NARU_OFFER_BUSY;
	}
	bool rc = false;
	if (!atomic_load(&c->detached) && c->file)
	{
		/* Our own copy: a new server format list may free c->filelist meanwhile, and the
		 * helper reads it synchronously only. */
		uint8_t* copy = NULL;
		size_t len = 0;
		pthread_mutex_lock(&c->lock);
		if (gen == c->generation && c->filelist_gen == gen && c->filelist &&
		    (copy = malloc(c->filelist_len ? c->filelist_len : 1)))
		{
			memcpy(copy, c->filelist, c->filelist_len);
			len = c->filelist_len;
		}
		pthread_mutex_unlock(&c->lock);
		if (copy)
		{
			filelist_view v = { copy, len };
			const char* mimes[] = { "text/uri-list" };
			rc = cliprdr_file_context_set_local_clipboard_data(c->file, filelist_fkt, &v, mimes,
			                                                   1);
			if (rc)
			{
				g_file_owner = c;
				g_file_owner_gen = gen;
			}
			else
				WLog_Print(c->log, WLOG_WARN, "could not offer the server's files");
			free(copy);
		}
	}
	pthread_mutex_unlock(&g_files_mutex);
	pthread_mutex_unlock(&c->file_lock);
	return rc ? NARU_OFFER_DONE : NARU_OFFER_FAILED;
}

/* ---- eager prefetch of server text ----------------------------------------------- */

static bool prefetch_one(naru_clipboard* c, uint64_t gen, uint32_t fmt, size_t* len,
                         uint64_t* ms)
{
	const uint64_t t0 = now_ms();
	uint8_t* data = fetch(c, fmt, gen, WAIT_PREFETCH, len);
	*ms = now_ms() - t0;
	const bool ok = data != NULL;
	free(data); /* it is in the cache now */
	return ok;
}

static void prefetch_job(void* arg)
{
	job* j = arg;
	naru_clipboard* c = j->core;
	uint32_t text = 0, html = 0, rtf = 0;
	pthread_mutex_lock(&c->lock);
	if (j->gen == c->generation)
	{
		text = c->srv_text;
		html = c->srv_html;
		rtf = c->srv_rtf;
	}
	pthread_mutex_unlock(&c->lock);

	size_t len = 0;
	uint64_t ms = 0;
	if (text && prefetch_one(c, j->gen, text, &len, &ms))
	{
		WLog_Print(c->log, WLOG_DEBUG, "prefetched text: %zu bytes in %" PRIu64 " ms", len, ms);
		if (len <= PREFETCH_RICH_MAX_TEXT && ms <= PREFETCH_RICH_MAX_MS)
		{
			if (html && prefetch_one(c, j->gen, html, &len, &ms))
				WLog_Print(c->log, WLOG_DEBUG, "prefetched HTML: %zu bytes in %" PRIu64 " ms",
				           len, ms);
			if (rtf && prefetch_one(c, j->gen, rtf, &len, &ms))
				WLog_Print(c->log, WLOG_DEBUG, "prefetched RTF: %zu bytes in %" PRIu64 " ms",
				           len, ms);
		}
	}
	job_free(j);
}

void naru_clip_prefetch(naru_clipboard* c, uint64_t gen)
{
	if (!c)
		return;
	pthread_mutex_lock(&c->lock);
	const bool go = !atomic_load(&c->detached) && c->cliprdr && gen == c->generation &&
	                c->prefetch_gen < gen && (c->srv_kinds & NARU_KIND_TEXT);
	if (go)
		c->prefetch_gen = gen;
	pthread_mutex_unlock(&c->lock);
	if (!go)
		return;
	job* j = job_new(c);
	if (!j)
		return;
	j->gen = gen;
	dispatch_async_f(c->prefetch_q, j, prefetch_job);
}

static UINT send_format_list_response(naru_clipboard* c, bool ok)
{
	UINT rc = CHANNEL_RC_OK;
	pthread_mutex_lock(&c->lock);
	if (can_send_locked(c))
	{
		const CLIPRDR_FORMAT_LIST_RESPONSE r = {
			.common = { .msgType = CB_FORMAT_LIST_RESPONSE,
			            .msgFlags = ok ? CB_RESPONSE_OK : CB_RESPONSE_FAIL,
			            .dataLen = 0 }
		};
		rc = c->cliprdr->ClientFormatListResponse(c->cliprdr, &r);
	}
	pthread_mutex_unlock(&c->lock);
	return rc;
}

static UINT on_server_format_list(CliprdrClientContext* ctx, const CLIPRDR_FORMAT_LIST* list)
{
	naru_clipboard* c = from_ctx(ctx);
	if (!c || !list)
		return CHANNEL_RC_OK;

	uint32_t text = 0, html = 0, rtf = 0, png = 0, dib = 0, fgd = 0;
	for (UINT32 i = 0; i < list->numFormats; i++)
	{
		const CLIPRDR_FORMAT* f = &list->formats[i];
		switch (f->formatId)
		{
			case CF_UNICODETEXT:
				text = CF_UNICODETEXT;
				break;
			case CF_TEXT:
				if (text != CF_UNICODETEXT)
					text = CF_TEXT;
				break;
			case CF_DIB:
				dib = CF_DIB;
				break;
			case CF_DIBV5:
				if (!dib)
					dib = CF_DIBV5;
				break;
			default:
				if (name_is(f, NAME_HTML))
					html = f->formatId;
				else if (name_is(f, NAME_RTF))
					rtf = f->formatId;
				else if (name_is(f, NAME_PNG) || name_is(f, "image/png"))
					png = f->formatId;
				else if (name_is(f, NAME_FGD))
					fgd = f->formatId;
				break;
		}
	}

	uint32_t kinds = 0;
	if (c->mask & CLIPRDR_FLAG_REMOTE_TO_LOCAL)
	{
		kinds |= text ? NARU_KIND_TEXT : 0;
		kinds |= html ? NARU_KIND_HTML : 0;
		kinds |= rtf ? NARU_KIND_RTF : 0;
		kinds |= (png || dib) ? NARU_KIND_IMAGE : 0;
	}
	if ((c->mask & CLIPRDR_FLAG_REMOTE_TO_LOCAL_FILES) && fgd && naru_pb_is_general(c->pb))
		kinds |= NARU_KIND_FILES;

	pthread_mutex_lock(&c->file_lock);
	if (!atomic_load(&c->detached) && c->file)
	{
		if (cliprdr_file_context_notify_new_server_format_list(c->file) != CHANNEL_RC_OK)
			WLog_Print(c->log, WLOG_WARN, "file context: new server format list failed");
		cliprdr_file_context_clear(c->file);
	}
	pthread_mutex_unlock(&c->file_lock);

	pthread_mutex_lock(&c->lock);
	c->generation++;
	const uint64_t gen = c->generation;
	cache_clear(c);
	c->srv_kinds = kinds;
	c->srv_text = text;
	c->srv_html = html;
	c->srv_rtf = rtf;
	c->srv_png = png;
	c->srv_dib = dib;
	c->srv_fgd = fgd;
	pthread_cond_broadcast(&c->cond); /* waiters for the old generation give up */
	pthread_mutex_unlock(&c->lock);

	const UINT rc = send_format_list_response(c, true);
	if (rc != CHANNEL_RC_OK)
		WLog_Print(c->log, WLOG_WARN, "ClientFormatListResponse failed: %" PRIu32, rc);

	WLog_Print(c->log, WLOG_DEBUG, "server format list: %" PRIu32 " formats, kinds 0x%02" PRIx32,
	           list->numFormats, kinds);
	if (!kinds)
		return CHANNEL_RC_OK; /* an empty server clipboard leaves the local one alone */

	if (kinds & NARU_KIND_FILES)
	{
		job* j = job_new(c);
		if (j)
		{
			j->gen = gen;
			j->kinds = kinds;
			dispatch_async_f(c->offer_q, j, filelist_job);
		}
	}
	else
	{
		naru_pb_offer(c->pb, kinds, gen);
		if ((kinds & NARU_KIND_TEXT) && naru_pb_prefetch_wanted())
			naru_clip_prefetch(c, gen);
	}
	return CHANNEL_RC_OK;
}

/* ---- local -> server --------------------------------------------------------------- */

static uint32_t announce_kinds(const naru_clipboard* c, uint32_t kinds)
{
	if ((kinds & NARU_KIND_FILES) && (c->mask & CLIPRDR_FLAG_LOCAL_TO_REMOTE_FILES))
		return NARU_KIND_FILES; /* Finder's names / icons next to files only confuse Windows */
	kinds &= ~(uint32_t)NARU_KIND_FILES;
	if (!(c->mask & CLIPRDR_FLAG_LOCAL_TO_REMOTE))
		kinds = 0;
	return kinds;
}

static void announce(naru_clipboard* c, bool force)
{
	naru_pb_snap snap;
	naru_pb_snapshot(c->pb, &snap);

	pthread_mutex_lock(&c->lock);
	const bool skip = atomic_load(&c->detached) || !c->ready ||
	                  (!force && (snap.owned || snap.transient || snap.change == c->announced_change));
	pthread_mutex_unlock(&c->lock);
	if (skip)
		return;

	/* The forced announcement after Monitor Ready (connect, auto-reconnect) sends what was
	 * copied before the session existed, and Windows reads the text at once. A password
	 * manager's copy (ConcealedType) is not sent then: the user copies it again while the
	 * session is in front if it is meant for the remote side. */
	const bool hide = snap.owned || snap.transient || (force && snap.concealed);
	uint32_t kinds = hide ? 0 : announce_kinds(c, snap.kinds);

	pthread_mutex_lock(&c->file_lock);
	if (!atomic_load(&c->detached) && c->file)
	{
		if (cliprdr_file_context_notify_new_client_format_list(c->file) != CHANNEL_RC_OK)
			WLog_Print(c->log, WLOG_WARN, "file context: new client format list failed");
	}
	pthread_mutex_unlock(&c->file_lock);

	CLIPRDR_FORMAT formats[6];
	UINT32 n = 0;
	memset(formats, 0, sizeof(formats));
	if (kinds & NARU_KIND_TEXT)
		formats[n++].formatId = CF_UNICODETEXT;
	if (kinds & NARU_KIND_HTML)
	{
		formats[n].formatId = NARU_ID_HTML;
		formats[n++].formatName = NAME_HTML;
	}
	if (kinds & NARU_KIND_RTF)
	{
		formats[n].formatId = NARU_ID_RTF;
		formats[n++].formatName = NAME_RTF;
	}
	if (kinds & NARU_KIND_IMAGE)
	{
		formats[n++].formatId = CF_DIB;
		formats[n].formatId = NARU_ID_PNG;
		formats[n++].formatName = NAME_PNG;
	}
	if (kinds & NARU_KIND_FILES)
	{
		formats[n].formatId = NARU_ID_FGD;
		formats[n++].formatName = NAME_FGD;
	}

	pthread_mutex_lock(&c->lock);
	if (can_send_locked(c) && c->ready && (force || snap.change != c->announced_change))
	{
		CLIPRDR_FORMAT_LIST list = { 0 };
		list.common.msgType = CB_FORMAT_LIST;
		list.numFormats = n;
		list.formats = formats;
		const UINT rc = c->cliprdr->ClientFormatList(c->cliprdr, &list);
		if (rc == CHANNEL_RC_OK)
		{
			c->announced_change = snap.change;
			c->announced_kinds = kinds;
			if (kinds)
				c->local_announce_gen = c->generation; /* drops a pending remote offer */
		}
		else
			WLog_Print(c->log, WLOG_WARN, "ClientFormatList failed: %" PRIu32, rc);
		WLog_Print(c->log, WLOG_DEBUG, "announced %" PRIu32 " local formats (change %ld)", n,
		           snap.change);
	}
	pthread_mutex_unlock(&c->lock);
}

static void announce_job(void* arg)
{
	job* j = arg;
	announce(j->core, j->kinds != 0);
	job_free(j);
}

static void queue_announce(naru_clipboard* c, bool force)
{
	job* j = job_new(c);
	if (!j)
		return;
	j->kinds = force ? 1 : 0;
	dispatch_async_f(c->notify_q, j, announce_job);
}

static UINT on_server_format_list_response(CliprdrClientContext* ctx,
                                           const CLIPRDR_FORMAT_LIST_RESPONSE* resp)
{
	naru_clipboard* c = from_ctx(ctx);
	if (!c || !resp)
		return CHANNEL_RC_OK;
	if (resp->common.msgFlags & CB_RESPONSE_FAIL)
	{
		WLog_Print(c->log, WLOG_WARN, "server rejected our format list");
		pthread_mutex_lock(&c->lock);
		c->announced_change = -1; /* the next local change notification retries */
		pthread_mutex_unlock(&c->lock);
	}
	return CHANNEL_RC_OK;
}

/* Local data for the server, converted to the requested wire format. */
static uint8_t* local_data_for(naru_clipboard* c, uint32_t fmt, size_t* out_len)
{
	*out_len = 0;
	naru_pb_snap snap;
	naru_pb_snapshot(c->pb, &snap);
	if (snap.owned)
	{
		/* The pasteboard holds the server's own data (its request crossed our offer). */
		WLog_Print(c->log, WLOG_DEBUG, "pasteboard holds server data, failing request");
		return NULL;
	}

	/* Only what was announced, from the pasteboard contents that were announced: a server
	 * must not read a concealed copy (or anything copied later) by asking for a format we
	 * did not offer. */
	uint32_t need = 0;
	switch (fmt)
	{
		case CF_UNICODETEXT:
			need = NARU_KIND_TEXT;
			break;
		case NARU_ID_HTML:
			need = NARU_KIND_HTML;
			break;
		case NARU_ID_RTF:
			need = NARU_KIND_RTF;
			break;
		case CF_DIB:
		case NARU_ID_PNG:
			need = NARU_KIND_IMAGE;
			break;
		case NARU_ID_FGD:
			need = NARU_KIND_FILES;
			break;
		default:
			break;
	}
	pthread_mutex_lock(&c->lock);
	const bool allowed = need && (c->announced_kinds & need) && snap.change == c->announced_change;
	pthread_mutex_unlock(&c->lock);
	if (!allowed)
	{
		WLog_Print(c->log, WLOG_DEBUG,
		           "request for 0x%08" PRIx32 " does not match our announced list, failing", fmt);
		return NULL;
	}

	size_t len = 0;
	uint8_t* src = NULL;
	uint8_t* out = NULL;
	switch (fmt)
	{
		case CF_UNICODETEXT:
			if ((src = naru_pb_read(c->pb, NARU_KIND_TEXT, MAX_PAYLOAD / 2, &len)))
				out = naru_utf8_to_cf_unicodetext((const char*)src, len, out_len);
			break;
		case NARU_ID_HTML:
			if ((src = naru_pb_read(c->pb, NARU_KIND_HTML, MAX_PAYLOAD / 2, &len)))
				out = naru_html_to_cf_html((const char*)src, len, out_len);
			break;
		case NARU_ID_RTF:
			if ((src = naru_pb_read(c->pb, NARU_KIND_RTF, MAX_PAYLOAD - 1, &len)) &&
			    (out = malloc(len + 1)))
			{
				memcpy(out, src, len);
				out[len] = 0;
				*out_len = len + 1;
			}
			break;
		case CF_DIB:
			if ((src = naru_pb_read(c->pb, NARU_KIND_IMAGE, MAX_PAYLOAD, &len)))
				out = naru_image_to_dib(src, len, MAX_PAYLOAD, out_len);
			break;
		case NARU_ID_PNG:
			if ((src = naru_pb_read(c->pb, NARU_KIND_IMAGE, MAX_PAYLOAD, &len)))
				out = naru_image_to_png(src, len, MAX_PAYLOAD, out_len);
			break;
		case NARU_ID_FGD:
		{
			if (!(src = naru_pb_read(c->pb, NARU_KIND_FILES, MAX_PAYLOAD, &len)))
				break;
			pthread_mutex_lock(&c->file_lock);
			if (!atomic_load(&c->detached) && c->file &&
			    cliprdr_file_context_update_client_data(c->file, (const char*)src, len))
			{
				ClipboardLock(c->system);
				const UINT32 uri = ClipboardRegisterFormat(c->system, "text/uri-list");
				const UINT32 fgd = ClipboardRegisterFormat(c->system, NAME_FGD);
				UINT32 dlen = 0;
				FILEDESCRIPTORW* desc = NULL;
				if (ClipboardSetData(c->system, uri, src, (UINT32)len))
					desc = ClipboardGetData(c->system, fgd, &dlen);
				ClipboardEmpty(c->system);
				ClipboardUnlock(c->system);
				if (desc)
				{
					BYTE* ser = NULL;
					UINT32 slen = 0;
					const UINT32 flags = cliprdr_file_context_remote_get_flags(c->file);
					if (cliprdr_serialize_file_list_ex(flags, desc,
					                                   dlen / sizeof(FILEDESCRIPTORW), &ser,
					                                   &slen) == CHANNEL_RC_OK)
					{
						out = ser;
						*out_len = slen;
					}
					else
						free(ser);
					free(desc);
				}
			}
			pthread_mutex_unlock(&c->file_lock);
			break;
		}
		default:
			break;
	}
	free(src);
	if (!out)
		*out_len = 0;
	return out;
}

static void read_job(void* arg)
{
	job* j = arg;
	naru_clipboard* c = j->core;
	size_t len = 0;
	t_reading = c;
	uint8_t* data = atomic_load(&c->detached) ? NULL : local_data_for(c, j->fmt, &len);
	t_reading = NULL;
	if (!data)
		WLog_Print(c->log, WLOG_DEBUG, "no local data for format 0x%08" PRIx32, j->fmt);
	send_data_response(c, data, len);
	free(data);
	job_free(j);
}

static UINT on_server_format_data_request(CliprdrClientContext* ctx,
                                          const CLIPRDR_FORMAT_DATA_REQUEST* req)
{
	naru_clipboard* c = from_ctx(ctx);
	if (!c || !req)
		return CHANNEL_RC_OK;
	const uint32_t fmt = req->requestedFormatId;
	const uint32_t need =
	    (fmt == NARU_ID_FGD) ? CLIPRDR_FLAG_LOCAL_TO_REMOTE_FILES : CLIPRDR_FLAG_LOCAL_TO_REMOTE;
	job* j = (c->mask & need) ? job_new(c) : NULL;
	if (!j)
	{
		send_data_response(c, NULL, 0);
		return CHANNEL_RC_OK;
	}
	j->fmt = fmt;
	dispatch_async_f(c->read_q, j, read_job);
	return CHANNEL_RC_OK;
}

/* ---- capabilities / monitor ready ------------------------------------------------ */

static UINT on_server_capabilities(CliprdrClientContext* ctx, const CLIPRDR_CAPABILITIES* caps)
{
	naru_clipboard* c = from_ctx(ctx);
	if (!c || !caps)
		return CHANNEL_RC_OK;
	UINT32 flags = 0;
	const BYTE* p = (const BYTE*)caps->capabilitySets;
	for (UINT32 i = 0; p && i < caps->cCapabilitiesSets; i++)
	{
		const CLIPRDR_CAPABILITY_SET* set = (const CLIPRDR_CAPABILITY_SET*)p;
		if (set->capabilitySetType == CB_CAPSTYPE_GENERAL)
			flags = ((const CLIPRDR_GENERAL_CAPABILITY_SET*)set)->generalFlags;
		if (set->capabilitySetLength == 0)
			break;
		p += set->capabilitySetLength;
	}
	pthread_mutex_lock(&c->file_lock);
	if (c->file)
		(void)cliprdr_file_context_remote_set_flags(c->file, flags);
	pthread_mutex_unlock(&c->file_lock);
	return CHANNEL_RC_OK;
}

static UINT on_monitor_ready(CliprdrClientContext* ctx, const CLIPRDR_MONITOR_READY* ready)
{
	(void)ready;
	naru_clipboard* c = from_ctx(ctx);
	if (!c)
		return CHANNEL_RC_OK;

	UINT32 file_flags = 0;
	pthread_mutex_lock(&c->file_lock);
	if (c->file)
		file_flags = cliprdr_file_context_current_flags(c->file);
	pthread_mutex_unlock(&c->file_lock);

	CLIPRDR_GENERAL_CAPABILITY_SET general = {
		.capabilitySetType = CB_CAPSTYPE_GENERAL,
		.capabilitySetLength = 12,
		.version = CB_CAPS_VERSION_2,
		.generalFlags = CB_USE_LONG_FORMAT_NAMES | file_flags
	};
	CLIPRDR_CAPABILITIES caps = { 0 };
	caps.cCapabilitiesSets = 1;
	caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&general;

	pthread_mutex_lock(&c->lock);
	if (can_send_locked(c))
	{
		const UINT rc = c->cliprdr->ClientCapabilities(c->cliprdr, &caps);
		if (rc != CHANNEL_RC_OK)
			WLog_Print(c->log, WLOG_WARN, "ClientCapabilities failed: %" PRIu32, rc);
		c->ready = true;
		c->link_down = false;
		c->announced_change = -1;
	}
	pthread_mutex_unlock(&c->lock);

	/* [MS-RDPECLIP] 1.3.2.1: the client announces its clipboard after Monitor Ready (an
	 * empty list if there is nothing to offer). */
	queue_announce(c, true);
	return CHANNEL_RC_OK;
}

/* ---- entry points (naru_internal.h) --------------------------------------------- */

naru_clipboard* naru_clipboard_attach(naru_session* session, CliprdrClientContext* cliprdr)
{
	(void)session;
	if (!cliprdr)
		return NULL;

	naru_clipboard* c = calloc(1, sizeof(*c));
	if (!c)
		return NULL;
	atomic_init(&c->refs, 1);
	atomic_init(&c->detached, false);
	pthread_mutex_init(&c->lock, NULL);
	pthread_mutex_init(&c->file_lock, NULL);
	pthread_cond_init(&c->cond, NULL);
	c->log = WLog_Get(TAG);
	c->announced_change = -1;

	rdpSettings* settings = cliprdr->rdpcontext ? cliprdr->rdpcontext->settings : NULL;
	c->mask = settings ? freerdp_settings_get_uint32(settings, FreeRDP_ClipboardFeatureMask)
	                   : CLIPRDR_FLAG_DEFAULT_MASK;

	c->system = ClipboardCreate();
	c->file = cliprdr_file_context_new(c);
	c->read_q = dispatch_queue_create("naru.clipboard.read", DISPATCH_QUEUE_SERIAL);
	c->notify_q = dispatch_queue_create("naru.clipboard.notify", DISPATCH_QUEUE_SERIAL);
	c->offer_q = dispatch_queue_create("naru.clipboard.offer", DISPATCH_QUEUE_SERIAL);
	c->prefetch_q = dispatch_queue_create("naru.clipboard.prefetch", DISPATCH_QUEUE_SERIAL);
	c->pb = naru_pb_create(c);
	if (!c->system || !c->file || !c->read_q || !c->notify_q || !c->offer_q || !c->prefetch_q ||
	    !c->pb)
	{
		WLog_Print(c->log, WLOG_ERROR, "clipboard bridge: out of resources");
		clip_free(c);
		return NULL;
	}

	const bool files =
	    (c->mask & (CLIPRDR_FLAG_LOCAL_TO_REMOTE_FILES | CLIPRDR_FLAG_REMOTE_TO_LOCAL_FILES)) != 0;
	(void)cliprdr_file_context_set_locally_available(c->file, files);

	c->cliprdr = cliprdr;
	cliprdr->MonitorReady = on_monitor_ready;
	cliprdr->ServerCapabilities = on_server_capabilities;
	cliprdr->ServerFormatList = on_server_format_list;
	cliprdr->ServerFormatListResponse = on_server_format_list_response;
	cliprdr->ServerFormatDataRequest = on_server_format_data_request;
	cliprdr->ServerFormatDataResponse = on_server_format_data_response;
	/* sets cliprdr->custom = c->file and the file contents / lock callbacks */
	if (!cliprdr_file_context_init(c->file, cliprdr))
	{
		WLog_Print(c->log, WLOG_ERROR, "cliprdr_file_context_init failed");
		cliprdr->custom = NULL;
		c->cliprdr = NULL;
		clip_free(c);
		return NULL;
	}
	WLog_Print(c->log, WLOG_DEBUG, "clipboard bridge attached (mask 0x%02" PRIx32 ")", c->mask);
	return c;
}

void naru_clipboard_detach(naru_clipboard* c, CliprdrClientContext* cliprdr)
{
	if (!c)
		return;

	pthread_mutex_lock(&c->lock);
	atomic_store(&c->detached, true);
	c->cliprdr = NULL;
	c->ready = false;
	pthread_cond_broadcast(&c->cond); /* every waiter gives up at once */
	pthread_mutex_unlock(&c->lock);

	naru_pb_detach(c->pb); /* async, main queue */

	/* uninit / free wait for FreeRDP's (process-wide) download queue: as long as a running
	 * download of any session takes. Nobody waits for this thread meanwhile; the main thread
	 * only try-locks. */
	naru_clipboard* owner = NULL;
	uint64_t owner_gen = 0;
	pthread_mutex_lock(&c->file_lock);
	pthread_mutex_lock(&g_files_mutex);
	CliprdrFileContext* file = c->file;
	c->file = NULL;
	if (file)
	{
		if (cliprdr)
			(void)cliprdr_file_context_uninit(file, cliprdr);
		cliprdr_file_context_free(file);
	}
	if (g_file_owner == c)
		g_file_owner = NULL;
#if !defined(FREERDP_CLIPRDR_FILE_APPLE_PER_CONTEXT)
	/* Engine without the proposed per-context file helper patch: uninit/free removed the
	 * offer of every session. */
	else if (g_file_owner && file)
	{
		/* That also removed the owner's offer and placeholders: it offers them again. */
		owner = g_file_owner;
		owner_gen = g_file_owner_gen;
		naru_clip_retain(owner);
	}
#endif
	pthread_mutex_unlock(&g_files_mutex);
	pthread_mutex_unlock(&c->file_lock);
	if (owner)
	{
		WLog_Print(c->log, WLOG_DEBUG, "re-offering the files of the owning session");
		naru_pb_reoffer_files(owner->pb, owner_gen);
		naru_clip_release(owner);
	}

	if (cliprdr)
		cliprdr->custom = NULL;
	WLog_Print(c->log, WLOG_DEBUG, "clipboard bridge detached");
	naru_clip_release(c);
}

/* Protocol thread, session clip_lock held (naru_session.c, right before an auto-reconnect).
 * The channel stays attached until FreeRDP's reconnect really starts (after its first retry
 * delay), but nothing will answer on it: every waiting paste gives up now and new ones
 * answer from the cache only, until the channel is detached or Monitor Ready comes again. */
void naru_clipboard_link_down(naru_clipboard* c)
{
	if (!c)
		return;
	pthread_mutex_lock(&c->lock);
	c->link_down = true;
	pthread_cond_broadcast(&c->cond);
	pthread_mutex_unlock(&c->lock);
	WLog_Print(c->log, WLOG_DEBUG, "link down: pastes answer from the cache only");
}

void naru_clipboard_notify_local_change(naru_clipboard* c)
{
	/* main thread, with the session's clip_lock held: only queue the work */
	if (c && !atomic_load(&c->detached))
		queue_announce(c, false);
}
