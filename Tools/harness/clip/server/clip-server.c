/**
 * clip-server: minimal cliprdr-capable RDP test server (loopback testing).
 *
 * Derived from FreeRDP server/Sample/sfreerdp.c (Apache License 2.0,
 * Copyright 2011 Marc-Andre Moreau, 2011 Vic Lee, 2014 Norbert Federa).
 * Stripped to: TLS (no NLA) connection, one blank frame on activation, and a
 * cliprdr server driven by line commands on stdin, events on stdout ("EV ...").
 */

#include <freerdp/config.h>

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/time.h>

#include <winpr/winpr.h>
#include <winpr/crt.h>
#include <winpr/assert.h>
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/string.h>
#include <winpr/winsock.h>
#include <winpr/wlog.h>
#include <winpr/shell.h>
#include <winpr/file.h>

#include <freerdp/freerdp.h>
#include <freerdp/listener.h>
#include <freerdp/constants.h>
#include <freerdp/settings.h>
#include <freerdp/codec/rfx.h>
#include <freerdp/codec/nsc.h>
#include <freerdp/channels/wtsvc.h>
#include <freerdp/channels/channels.h>
#include <freerdp/utils/helpers.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/server/cliprdr.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>

#define MAX_SESSIONS 32
#define MAX_FMTS 16
#define WAIT_TIMEOUT_SEC 60

/* ------------------------------------------------------------------------- */
/* events                                                                    */

static pthread_mutex_t g_outlock = PTHREAD_MUTEX_INITIALIZER;

static void ev(const char* fmt, ...)
{
	va_list ap;
	pthread_mutex_lock(&g_outlock);
	fputs("EV ", stdout);
	va_start(ap, fmt);
	vfprintf(stdout, fmt, ap);
	va_end(ap);
	fputc('\n', stdout);
	fflush(stdout);
	pthread_mutex_unlock(&g_outlock);
}

static void errlog(const char* fmt, ...)
{
	va_list ap;
	pthread_mutex_lock(&g_outlock);
	fputs("clip-server: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	fflush(stderr);
	pthread_mutex_unlock(&g_outlock);
}

/* ------------------------------------------------------------------------- */
/* peer context                                                              */

typedef struct
{
	rdpContext _p;
	HANDLE vcm;
	HANDLE stopEvent;
	CliprdrServerContext* clip;
	RFX_CONTEXT* rfx;
	NSC_CONTEXT* nsc;
	wStream* s;
	BOOL connected; /* EV CONNECTED printed */
	BOOL drop;      /* `drop`: close the socket without a logoff (network loss, auto-reconnect) */
	UINT32 frame_id;
} PeerCtx;

/* ------------------------------------------------------------------------- */
/* shared state, all protected by g_lock                                     */

typedef struct
{
	UINT32 id;
	char name[64]; /* empty for standard formats */
	BYTE* data;
	UINT32 len;
} SrvFormat;

typedef struct
{
	char* path;
	UINT64 size;
} SrvFile;

enum
{
	PEND_NONE = 0,
	PEND_REQUEST = 1, /* `request` command, async */
	PEND_FETCH = 2    /* fetch-files worker waits */
};

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;

static PeerCtx* g_cur = NULL;        /* current client */
static UINT64 g_gen = 0;             /* bumped when current client changes */
static PeerCtx* g_sessions[MAX_SESSIONS];
static int g_nsessions = 0;
static BOOL g_quitting = FALSE;
static HANDLE g_quitEvent = NULL;

/* what the server announced */
static SrvFormat g_srvfmts[MAX_FMTS];
static UINT32 g_nsrvfmts = 0;
static SrvFile* g_files = NULL;
static UINT32 g_nfiles = 0;
static BOOL g_mute = FALSE;
static UINT32 g_delay_ms = 0; /* `delay N`: answer data requests N ms late (slow link) */

/* client's latest format list */
static CLIPRDR_FORMAT* g_clifmts = NULL;
static UINT32 g_nclifmts = 0;

/* pending format data request */
static int g_pend = PEND_NONE;
static char* g_pend_outfile = NULL;
static BOOL g_fd_have = FALSE;
static BOOL g_fd_ok = FALSE;
static BYTE* g_fd_data = NULL;
static UINT32 g_fd_len = 0;

/* pending file contents request (fetch worker) */
static BOOL g_fc_wait = FALSE;
static UINT32 g_fc_stream = 0;
static BOOL g_fc_have = FALSE;
static BOOL g_fc_ok = FALSE;
static BYTE* g_fc_data = NULL;
static UINT32 g_fc_len = 0;
static UINT32 g_next_stream = 1;

static BOOL g_fetch_running = FALSE;

#define ID_HTML 0xC101
#define ID_RTF 0xC102
#define ID_PNG 0xC103
#define ID_FGD 0xC104
#define ID_FC 0xC105

static const char* std_name(UINT32 id)
{
	switch (id)
	{
		case CF_TEXT:
			return "CF_TEXT";
		case CF_BITMAP:
			return "CF_BITMAP";
		case CF_OEMTEXT:
			return "CF_OEMTEXT";
		case CF_DIB:
			return "CF_DIB";
		case CF_UNICODETEXT:
			return "CF_UNICODETEXT";
		case CF_LOCALE:
			return "CF_LOCALE";
		case CF_DIBV5:
			return "CF_DIBV5";
		case CF_HDROP:
			return "CF_HDROP";
		default:
			return "std";
	}
}

static void clear_client_formats_locked(void)
{
	for (UINT32 i = 0; i < g_nclifmts; i++)
		free(g_clifmts[i].formatName);
	free(g_clifmts);
	g_clifmts = NULL;
	g_nclifmts = 0;
}

static void clear_server_formats_locked(void)
{
	for (UINT32 i = 0; i < g_nsrvfmts; i++)
		free(g_srvfmts[i].data);
	memset(g_srvfmts, 0, sizeof(g_srvfmts));
	g_nsrvfmts = 0;
	for (UINT32 i = 0; i < g_nfiles; i++)
		free(g_files[i].path);
	free(g_files);
	g_files = NULL;
	g_nfiles = 0;
}

/* ------------------------------------------------------------------------- */
/* cliprdr callbacks (cliprdr thread)                                        */

static BOOL is_current(CliprdrServerContext* c)
{
	return g_cur && (g_cur->clip == c);
}

static UINT cb_client_caps(CliprdrServerContext* context, const CLIPRDR_CAPABILITIES* caps)
{
	UINT32 flags = 0;
	size_t off = 0;
	WINPR_UNUSED(context);
	for (UINT32 i = 0; i < caps->cCapabilitiesSets; i++)
	{
		const CLIPRDR_CAPABILITY_SET* cs =
		    (const CLIPRDR_CAPABILITY_SET*)(((const BYTE*)caps->capabilitySets) + off);
		if (cs->capabilitySetType == CB_CAPSTYPE_GENERAL)
			flags = ((const CLIPRDR_GENERAL_CAPABILITY_SET*)cs)->generalFlags;
		off += cs->capabilitySetLength;
	}
	ev("CLIENT_CAPS flags=0x%08" PRIX32, flags);
	return CHANNEL_RC_OK;
}

static UINT cb_temp_dir(CliprdrServerContext* context, const CLIPRDR_TEMP_DIRECTORY* t)
{
	WINPR_UNUSED(context);
	ev("CLIENT_TEMP_DIR %s", t->szTempDir);
	return CHANNEL_RC_OK;
}

static UINT cb_client_format_list(CliprdrServerContext* context, const CLIPRDR_FORMAT_LIST* fl)
{
	pthread_mutex_lock(&g_lock);
	if (is_current(context))
	{
		clear_client_formats_locked();
		g_clifmts = calloc(fl->numFormats ? fl->numFormats : 1, sizeof(CLIPRDR_FORMAT));
		if (g_clifmts)
		{
			for (UINT32 i = 0; i < fl->numFormats; i++)
			{
				g_clifmts[i].formatId = fl->formats[i].formatId;
				g_clifmts[i].formatName =
				    fl->formats[i].formatName ? _strdup(fl->formats[i].formatName) : NULL;
			}
			g_nclifmts = fl->numFormats;
		}
	}
	pthread_mutex_unlock(&g_lock);

	/* build event line */
	size_t cap = 64;
	for (UINT32 i = 0; i < fl->numFormats; i++)
		cap += 16 + (fl->formats[i].formatName ? strlen(fl->formats[i].formatName) : 0);
	char* line = calloc(1, cap);
	if (line)
	{
		size_t pos = (size_t)snprintf(line, cap, "CLIENT_FORMAT_LIST %" PRIu32 " ", fl->numFormats);
		for (UINT32 i = 0; i < fl->numFormats && pos < cap; i++)
			pos += (size_t)snprintf(line + pos, cap - pos, "%s%" PRIu32 ":%s", i ? "," : "",
			                        fl->formats[i].formatId,
			                        fl->formats[i].formatName ? fl->formats[i].formatName : "");
		ev("%s", line);
		free(line);
	}

	CLIPRDR_FORMAT_LIST_RESPONSE resp = { .common = { .msgType = CB_FORMAT_LIST_RESPONSE,
		                                              .msgFlags = CB_RESPONSE_OK,
		                                              .dataLen = 0 } };
	const UINT rc = context->ServerFormatListResponse(context, &resp);
	if (rc)
		errlog("ServerFormatListResponse failed: %" PRIu32, rc);
	return CHANNEL_RC_OK;
}

static UINT cb_client_format_list_response(CliprdrServerContext* context,
                                           const CLIPRDR_FORMAT_LIST_RESPONSE* r)
{
	WINPR_UNUSED(context);
	ev("FORMAT_LIST_RESPONSE %s", (r->common.msgFlags & CB_RESPONSE_OK) ? "ok" : "fail");
	return CHANNEL_RC_OK;
}

static UINT cb_lock(CliprdrServerContext* context, const CLIPRDR_LOCK_CLIPBOARD_DATA* l)
{
	WINPR_UNUSED(context);
	ev("LOCK %" PRIu32, l->clipDataId);
	return CHANNEL_RC_OK;
}

static UINT cb_unlock(CliprdrServerContext* context, const CLIPRDR_UNLOCK_CLIPBOARD_DATA* l)
{
	WINPR_UNUSED(context);
	ev("UNLOCK %" PRIu32, l->clipDataId);
	return CHANNEL_RC_OK;
}

static UINT send_data_response(CliprdrServerContext* context, BOOL ok, const BYTE* data,
                               UINT32 len)
{
	CLIPRDR_FORMAT_DATA_RESPONSE r = { .common = { .msgType = CB_FORMAT_DATA_RESPONSE,
		                                           .msgFlags = ok ? CB_RESPONSE_OK
		                                                          : CB_RESPONSE_FAIL,
		                                           .dataLen = ok ? len : 0 },
		                               .requestedFormatData = ok ? data : NULL };
	return context->ServerFormatDataResponse(context, &r);
}

static UINT cb_client_data_request(CliprdrServerContext* context,
                                   const CLIPRDR_FORMAT_DATA_REQUEST* req)
{
	const UINT32 id = req->requestedFormatId;
	pthread_mutex_lock(&g_lock);
	const SrvFormat* f = NULL;
	for (UINT32 i = 0; i < g_nsrvfmts; i++)
		if (g_srvfmts[i].id == id)
			f = &g_srvfmts[i];
	ev("DATA_REQUEST %" PRIu32 " %s", id, (f && f->name[0]) ? f->name : std_name(id));
	const UINT32 delay = g_delay_ms;
	if (delay && !g_mute)
	{
		pthread_mutex_unlock(&g_lock);
		usleep(delay * 1000u);
		pthread_mutex_lock(&g_lock);
		f = NULL;
		for (UINT32 i = 0; i < g_nsrvfmts; i++)
			if (g_srvfmts[i].id == id)
				f = &g_srvfmts[i];
	}
	UINT rc = CHANNEL_RC_OK;
	if (!g_mute)
	{
		if (f && (f->data || f->len == 0) && f->id != ID_FC)
			rc = send_data_response(context, TRUE, f->data, f->len);
		else
			rc = send_data_response(context, FALSE, NULL, 0);
	}
	pthread_mutex_unlock(&g_lock);
	if (rc)
		errlog("ServerFormatDataResponse failed: %" PRIu32, rc);
	return CHANNEL_RC_OK;
}

static UINT cb_client_data_response(CliprdrServerContext* context,
                                    const CLIPRDR_FORMAT_DATA_RESPONSE* r)
{
	const BOOL ok = (r->common.msgFlags & CB_RESPONSE_OK) != 0;
	const UINT32 len = ok ? r->common.dataLen : 0;

	pthread_mutex_lock(&g_lock);
	if (!is_current(context))
	{
		pthread_mutex_unlock(&g_lock);
		return CHANNEL_RC_OK;
	}
	if (g_pend == PEND_REQUEST)
	{
		char* out = g_pend_outfile;
		g_pend_outfile = NULL;
		g_pend = PEND_NONE;
		pthread_mutex_unlock(&g_lock);
		if (!ok)
			ev("DATA_RESPONSE fail 0 -");
		else
		{
			FILE* fp = fopen(out, "wb");
			if (!fp || (len && fwrite(r->requestedFormatData, 1, len, fp) != len))
			{
				errlog("cannot write %s: %s", out, strerror(errno));
				ev("ERROR write-failed %s", out);
				ev("DATA_RESPONSE fail 0 -");
			}
			else
				ev("DATA_RESPONSE ok %" PRIu32 " %s", len, out);
			if (fp)
				fclose(fp);
		}
		free(out);
		return CHANNEL_RC_OK;
	}
	if (g_pend == PEND_FETCH)
	{
		free(g_fd_data);
		g_fd_data = NULL;
		g_fd_len = 0;
		if (ok && len)
		{
			g_fd_data = malloc(len);
			if (g_fd_data)
			{
				memcpy(g_fd_data, r->requestedFormatData, len);
				g_fd_len = len;
			}
		}
		g_fd_ok = ok && (len == 0 || g_fd_data);
		g_fd_have = TRUE;
		pthread_cond_broadcast(&g_cond);
		pthread_mutex_unlock(&g_lock);
		return CHANNEL_RC_OK;
	}
	pthread_mutex_unlock(&g_lock);
	ev("DATA_RESPONSE unsolicited %" PRIu32 " -", len);
	return CHANNEL_RC_OK;
}

static UINT send_fc_response(CliprdrServerContext* context, UINT32 streamId, BOOL ok,
                             const BYTE* data, UINT32 len)
{
	CLIPRDR_FILE_CONTENTS_RESPONSE r = { .common = { .msgType = CB_FILECONTENTS_RESPONSE,
		                                             .msgFlags = ok ? CB_RESPONSE_OK
		                                                            : CB_RESPONSE_FAIL,
		                                             .dataLen = 4 + (ok ? len : 0) },
		                                 .streamId = streamId,
		                                 .cbRequested = ok ? len : 0,
		                                 .requestedData = ok ? data : NULL };
	return context->ServerFileContentsResponse(context, &r);
}

static UINT cb_client_fc_request(CliprdrServerContext* context,
                                 const CLIPRDR_FILE_CONTENTS_REQUEST* req)
{
	const UINT64 offset = ((UINT64)req->nPositionHigh << 32) | req->nPositionLow;
	const BOOL isSize = (req->dwFlags & FILECONTENTS_SIZE) != 0;
	ev("FILECONTENTS_REQUEST %" PRIu32 " %s %" PRIu64 " %" PRIu32, req->listIndex,
	   isSize ? "size" : "range", offset, req->cbRequested);

	pthread_mutex_lock(&g_lock);
	const BOOL mute = g_mute;
	char* path = (req->listIndex < g_nfiles) ? _strdup(g_files[req->listIndex].path) : NULL;
	pthread_mutex_unlock(&g_lock);
	if (mute)
	{
		free(path);
		return CHANNEL_RC_OK;
	}

	UINT rc = 0;
	if (!path)
		rc = send_fc_response(context, req->streamId, FALSE, NULL, 0);
	else if (isSize)
	{
		struct stat st;
		if (stat(path, &st) != 0)
			rc = send_fc_response(context, req->streamId, FALSE, NULL, 0);
		else
		{
			BYTE b[8];
			const UINT64 sz = (UINT64)st.st_size;
			for (int i = 0; i < 8; i++)
				b[i] = (BYTE)(sz >> (8 * i));
			rc = send_fc_response(context, req->streamId, TRUE, b, 8);
		}
	}
	else
	{
		BYTE* buf = malloc(req->cbRequested ? req->cbRequested : 1);
		const int fd = open(path, O_RDONLY);
		ssize_t n = -1;
		if (buf && fd >= 0)
		{
			size_t got = 0;
			while (got < req->cbRequested)
			{
				const ssize_t k = pread(fd, buf + got, req->cbRequested - got, (off_t)(offset + got));
				if (k < 0 && errno == EINTR)
					continue;
				if (k <= 0)
					break;
				got += (size_t)k;
			}
			n = (ssize_t)got;
		}
		if (fd >= 0)
			close(fd);
		if (n < 0)
			rc = send_fc_response(context, req->streamId, FALSE, NULL, 0);
		else
			rc = send_fc_response(context, req->streamId, TRUE, buf, (UINT32)n);
		free(buf);
	}
	free(path);
	if (rc)
		errlog("ServerFileContentsResponse failed: %" PRIu32, rc);
	return CHANNEL_RC_OK;
}

static UINT cb_client_fc_response(CliprdrServerContext* context,
                                  const CLIPRDR_FILE_CONTENTS_RESPONSE* r)
{
	const BOOL ok = (r->common.msgFlags & CB_RESPONSE_OK) != 0;
	pthread_mutex_lock(&g_lock);
	if (is_current(context) && g_fc_wait && !g_fc_have && r->streamId == g_fc_stream)
	{
		free(g_fc_data);
		g_fc_data = NULL;
		g_fc_len = 0;
		if (ok && r->cbRequested)
		{
			g_fc_data = malloc(r->cbRequested);
			if (g_fc_data)
			{
				memcpy(g_fc_data, r->requestedData, r->cbRequested);
				g_fc_len = r->cbRequested;
			}
		}
		g_fc_ok = ok && (r->cbRequested == 0 || g_fc_data);
		g_fc_have = TRUE;
		pthread_cond_broadcast(&g_cond);
		pthread_mutex_unlock(&g_lock);
		return CHANNEL_RC_OK;
	}
	pthread_mutex_unlock(&g_lock);
	ev("ERROR unexpected-filecontents-response %" PRIu32, r->streamId);
	return CHANNEL_RC_OK;
}

static BOOL start_cliprdr(PeerCtx* ctx)
{
	if (!WTSVirtualChannelManagerIsChannelJoined(ctx->vcm, CLIPRDR_SVC_CHANNEL_NAME))
	{
		ev("ERROR no-cliprdr-channel");
		return TRUE; /* keep the connection anyway */
	}
	CliprdrServerContext* c = cliprdr_server_context_new(ctx->vcm);
	if (!c)
		return FALSE;
	c->rdpcontext = &ctx->_p;
	c->custom = ctx;
	c->autoInitializationSequence = TRUE;
	c->useLongFormatNames = TRUE;
	c->streamFileClipEnabled = TRUE;
	c->fileClipNoFilePaths = TRUE;
	c->canLockClipData = FALSE;
	c->hasHugeFileSupport = TRUE;
	c->ClientCapabilities = cb_client_caps;
	c->TempDirectory = cb_temp_dir;
	c->ClientFormatList = cb_client_format_list;
	c->ClientFormatListResponse = cb_client_format_list_response;
	c->ClientLockClipboardData = cb_lock;
	c->ClientUnlockClipboardData = cb_unlock;
	c->ClientFormatDataRequest = cb_client_data_request;
	c->ClientFormatDataResponse = cb_client_data_response;
	c->ClientFileContentsRequest = cb_client_fc_request;
	c->ClientFileContentsResponse = cb_client_fc_response;

	/* publish before Start so callbacks see is_current() */
	pthread_mutex_lock(&g_lock);
	ctx->clip = c;
	pthread_mutex_unlock(&g_lock);

	const UINT rc = c->Start(c);
	if (rc)
	{
		errlog("cliprdr Start failed: %" PRIu32, rc);
		pthread_mutex_lock(&g_lock);
		ctx->clip = NULL;
		pthread_mutex_unlock(&g_lock);
		cliprdr_server_context_free(c);
		return FALSE;
	}
	return TRUE;
}

/* ------------------------------------------------------------------------- */
/* minimal graphics (one blank frame)                                        */

static void draw_blank(freerdp_peer* client)
{
	PeerCtx* ctx = (PeerCtx*)client->context;
	rdpSettings* settings = client->context->settings;
	rdpUpdate* update = client->context->update;
	const UINT32 w = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	const UINT32 h = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
	const BOOL rfx = freerdp_settings_get_bool(settings, FreeRDP_RemoteFxCodec) &&
	                 (freerdp_settings_get_uint32(settings, FreeRDP_SurfaceCommandsSupported) &
	                  SURFCMDS_STREAM_SURFACE_BITS);
	const BOOL nsc = freerdp_settings_get_bool(settings, FreeRDP_NSCodec);
	if ((!rfx && !nsc) || w == 0 || h == 0 || w > 8192 || h > 8192)
		return;

	const UINT32 fmt = PIXEL_FORMAT_RGB24;
	const size_t size = 3ull * w * h;
	BYTE* rgb = malloc(size);
	if (!rgb)
		return;
	memset(rgb, 0x50, size);
	wStream* s = ctx->s;
	Stream_ResetPosition(s);

	SURFACE_BITS_COMMAND cmd = { 0 };
	BOOL ok = FALSE;
	if (rfx)
	{
		RFX_RECT r = { .x = 0, .y = 0, .width = (UINT16)w, .height = (UINT16)h };
		if (!rfx_context_reset(ctx->rfx, w, h))
			goto out;
		rfx_context_set_pixel_format(ctx->rfx, fmt);
		if (!rfx_compose_message(ctx->rfx, s, &r, 1, rgb, w, h, 3 * w))
			goto out;
		cmd.bmp.codecID = (UINT16)freerdp_settings_get_uint32(settings, FreeRDP_RemoteFxCodecId);
		cmd.cmdType = CMDTYPE_STREAM_SURFACE_BITS;
	}
	else
	{
		if (!nsc_context_set_parameters(ctx->nsc, NSC_COLOR_FORMAT, fmt))
			goto out;
		if (!nsc_compose_message(ctx->nsc, s, rgb, w, h, 3 * w))
			goto out;
		cmd.bmp.codecID = (UINT16)freerdp_settings_get_uint32(settings, FreeRDP_NSCodecId);
		cmd.cmdType = CMDTYPE_SET_SURFACE_BITS;
	}
	cmd.destLeft = 0;
	cmd.destTop = 0;
	cmd.destRight = w;
	cmd.destBottom = h;
	cmd.bmp.bpp = 32;
	cmd.bmp.width = (UINT16)w;
	cmd.bmp.height = (UINT16)h;
	cmd.bmp.bitmapDataLength = (UINT32)Stream_GetPosition(s);
	cmd.bmp.bitmapData = Stream_Buffer(s);

	{
		SURFACE_FRAME_MARKER fm = { .frameAction = SURFACECMD_FRAMEACTION_BEGIN,
			                        .frameId = ctx->frame_id };
		if (!update->SurfaceFrameMarker(update->context, &fm))
			goto out;
	}
	ok = update->SurfaceBits(update->context, &cmd);
	{
		SURFACE_FRAME_MARKER fm = { .frameAction = SURFACECMD_FRAMEACTION_END,
			                        .frameId = ctx->frame_id++ };
		if (!update->SurfaceFrameMarker(update->context, &fm))
			ok = FALSE;
	}
out:
	if (!ok)
		errlog("drawing the blank frame failed (ignored)");
	free(rgb);
}

/* ------------------------------------------------------------------------- */
/* peer                                                                      */

static void peer_context_free(freerdp_peer* client, rdpContext* c)
{
	PeerCtx* ctx = (PeerCtx*)c;
	WINPR_UNUSED(client);
	if (!ctx)
		return;
	if (ctx->clip)
	{
		CliprdrServerContext* clip = ctx->clip;
		pthread_mutex_lock(&g_lock);
		ctx->clip = NULL;
		pthread_mutex_unlock(&g_lock);
		cliprdr_server_context_free(clip); /* stops + joins the cliprdr thread */
	}
	Stream_Free(ctx->s, TRUE);
	ctx->s = NULL;
	rfx_context_free(ctx->rfx);
	ctx->rfx = NULL;
	nsc_context_free(ctx->nsc);
	ctx->nsc = NULL;
	if (ctx->stopEvent)
		(void)CloseHandle(ctx->stopEvent);
	ctx->stopEvent = NULL;
	if (ctx->vcm && ctx->vcm != INVALID_HANDLE_VALUE)
		WTSCloseServer(ctx->vcm);
	ctx->vcm = NULL;
}

static BOOL peer_context_new(freerdp_peer* client, rdpContext* c)
{
	PeerCtx* ctx = (PeerCtx*)c;
	if (!(ctx->rfx = rfx_context_new_ex(TRUE, freerdp_settings_get_uint32(
	                                              c->settings, FreeRDP_ThreadingFlags))))
		goto fail;
	if (!rfx_context_reset(ctx->rfx, 1024, 768))
		goto fail;
	if (!rfx_context_set_mode(ctx->rfx, RLGR3))
		goto fail;
	if (!(ctx->nsc = nsc_context_new()))
		goto fail;
	if (!(ctx->s = Stream_New(NULL, 65536)))
		goto fail;
	if (!(ctx->stopEvent = CreateEvent(NULL, TRUE, FALSE, NULL)))
		goto fail;
	ctx->vcm = WTSOpenServerA((LPSTR)client->context);
	if (!ctx->vcm || ctx->vcm == INVALID_HANDLE_VALUE)
		goto fail;
	return TRUE;
fail:
	peer_context_free(client, c);
	return FALSE;
}

static BOOL peer_post_connect(freerdp_peer* client)
{
	PeerCtx* ctx = (PeerCtx*)client->context;
	pthread_mutex_lock(&g_lock);
	g_cur = ctx;
	g_gen++;
	clear_client_formats_locked();
	free(g_pend_outfile);
	g_pend_outfile = NULL;
	g_pend = PEND_NONE;
	pthread_cond_broadcast(&g_cond);
	ctx->connected = TRUE;
	pthread_mutex_unlock(&g_lock);
	ev("CONNECTED");
	if (!start_cliprdr(ctx))
	{
		ev("ERROR cliprdr-start-failed");
		return FALSE;
	}
	return TRUE;
}

static BOOL peer_activate(freerdp_peer* client)
{
	draw_blank(client);
	return TRUE;
}

static BOOL in_sync(rdpInput* i, UINT32 f)
{
	WINPR_UNUSED(i);
	WINPR_UNUSED(f);
	return TRUE;
}
static BOOL in_kbd(rdpInput* i, UINT16 f, UINT8 c)
{
	WINPR_UNUSED(i);
	WINPR_UNUSED(f);
	WINPR_UNUSED(c);
	return TRUE;
}
static BOOL in_ukbd(rdpInput* i, UINT16 f, UINT16 c)
{
	WINPR_UNUSED(i);
	WINPR_UNUSED(f);
	WINPR_UNUSED(c);
	return TRUE;
}
static BOOL in_mouse(rdpInput* i, UINT16 f, UINT16 x, UINT16 y)
{
	WINPR_UNUSED(i);
	WINPR_UNUSED(f);
	WINPR_UNUSED(x);
	WINPR_UNUSED(y);
	return TRUE;
}
static BOOL in_relmouse(rdpInput* i, UINT16 f, INT16 x, INT16 y)
{
	WINPR_UNUSED(i);
	WINPR_UNUSED(f);
	WINPR_UNUSED(x);
	WINPR_UNUSED(y);
	return TRUE;
}
static BOOL up_refresh(rdpContext* c, BYTE n, const RECTANGLE_16* a)
{
	WINPR_UNUSED(c);
	WINPR_UNUSED(n);
	WINPR_UNUSED(a);
	return TRUE;
}
static BOOL up_suppress(rdpContext* c, BYTE allow, const RECTANGLE_16* a)
{
	WINPR_UNUSED(c);
	WINPR_UNUSED(allow);
	WINPR_UNUSED(a);
	return TRUE;
}

typedef struct
{
	const char* cert;
	const char* key;
} ServerInfo;

static void session_register(PeerCtx* ctx, BOOL add)
{
	pthread_mutex_lock(&g_lock);
	if (add)
	{
		if (g_nsessions < MAX_SESSIONS)
			g_sessions[g_nsessions++] = ctx;
	}
	else
	{
		for (int i = 0; i < g_nsessions; i++)
			if (g_sessions[i] == ctx)
			{
				g_sessions[i] = g_sessions[--g_nsessions];
				break;
			}
		if (g_cur == ctx)
		{
			g_cur = NULL;
			g_gen++;
			clear_client_formats_locked();
			if (g_pend == PEND_REQUEST)
			{
				free(g_pend_outfile);
				g_pend_outfile = NULL;
				g_pend = PEND_NONE;
			}
		}
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
}

static DWORD WINAPI peer_mainloop(LPVOID arg)
{
	freerdp_peer* client = (freerdp_peer*)arg;
	ServerInfo* info = client->ContextExtra;
	PeerCtx* ctx = NULL;
	BOOL registered = FALSE;

	client->ContextSize = sizeof(PeerCtx);
	client->ContextNew = peer_context_new;
	client->ContextFree = peer_context_free;
	if (!freerdp_peer_context_new(client))
	{
		errlog("peer context init failed");
		freerdp_peer_free(client);
		return 0;
	}
	ctx = (PeerCtx*)client->context;
	rdpSettings* settings = client->context->settings;

	{
		rdpPrivateKey* key = freerdp_key_new_from_file_enc(info->key, NULL);
		if (!key || !freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerRsaKey, key, 1))
		{
			errlog("failed to load key %s", info->key);
			goto fail;
		}
		rdpCertificate* cert = freerdp_certificate_new_from_file(info->cert);
		if (!cert ||
		    !freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerCertificate, cert, 1))
		{
			errlog("failed to load cert %s", info->cert);
			goto fail;
		}
	}
	if (!freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, FALSE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_ExtSecurity, FALSE) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_EncryptionLevel,
	                                 ENCRYPTION_LEVEL_CLIENT_COMPATIBLE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_SuppressOutput, TRUE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_RefreshRect, TRUE) ||
	    !freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, FALSE) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_MultifragMaxRequestSize, 0xFFFFFF))
		goto fail;

	client->PostConnect = peer_post_connect;
	client->Activate = peer_activate;
	client->context->input->SynchronizeEvent = in_sync;
	client->context->input->KeyboardEvent = in_kbd;
	client->context->input->UnicodeKeyboardEvent = in_ukbd;
	client->context->input->MouseEvent = in_mouse;
	client->context->input->ExtendedMouseEvent = in_mouse;
	client->context->input->RelMouseEvent = in_relmouse;
	client->context->update->RefreshRect = up_refresh;
	client->context->update->SuppressOutput = up_suppress;

	if (!client->Initialize(client))
		goto fail;

	session_register(ctx, TRUE);
	registered = TRUE;

	while (1)
	{
		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
		DWORD count = client->GetEventHandles(client, handles, 32);
		if (count == 0)
			break;
		handles[count++] = WTSVirtualChannelManagerGetEventHandle(ctx->vcm);
		handles[count++] = ctx->stopEvent;
		if (WaitForMultipleObjects(count, handles, FALSE, INFINITE) == WAIT_FAILED)
			break;
		if (WaitForSingleObject(ctx->stopEvent, 0) == WAIT_OBJECT_0)
		{
			/* server-initiated: flush channel queue, then a clean logoff
			 * (Set Error Info LOGOFF_BY_USER + Deactivate All + Disconnect Ultimatum)
			 * so the client does not auto-reconnect */
			if (ctx->drop)
				break;
			(void)WTSVirtualChannelManagerCheckFileDescriptor(ctx->vcm);
			freerdp_set_error_info(client->context->rdp, ERRINFO_LOGOFF_BY_USER);
			if (!client->Close(client))
				errlog("client Close failed");
			break;
		}
		if (client->CheckFileDescriptor(client) != TRUE)
			break;
		if (WTSVirtualChannelManagerCheckFileDescriptor(ctx->vcm) != TRUE)
			break;
	}

	client->Disconnect(client);
fail:
	if (registered)
		session_register(ctx, FALSE);
	{
		const BOOL wasConnected = ctx && ctx->connected;
		freerdp_peer_context_free(client); /* stops cliprdr, closes vcm */
		freerdp_peer_free(client);
		if (wasConnected)
			ev("DISCONNECTED");
	}
	return 0;
}

static BOOL peer_accepted(freerdp_listener* instance, freerdp_peer* client)
{
	client->ContextExtra = instance->info;
	pthread_mutex_lock(&g_lock);
	const BOOL q = g_quitting;
	pthread_mutex_unlock(&g_lock);
	if (q)
		return FALSE;
	HANDLE t = CreateThread(NULL, 0, peer_mainloop, client, 0, NULL);
	if (!t)
		return FALSE;
	(void)CloseHandle(t);
	return TRUE;
}

/* ------------------------------------------------------------------------- */
/* commands (stdin thread)                                                   */

static int tokenize(char* line, char** argv, int max)
{
	int n = 0;
	char* p = line;
	while (*p && n < max)
	{
		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
			p++;
		if (!*p)
			break;
		char* out = p;
		argv[n++] = p;
		BOOL q = FALSE;
		while (*p && (q || !(*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')))
		{
			if (*p == '"')
			{
				q = !q;
				p++;
				continue;
			}
			*out++ = *p++;
		}
		if (*p)
			p++;
		*out = 0;
	}
	return n;
}

static BOOL read_file(const char* path, BYTE** data, UINT32* len)
{
	FILE* fp = fopen(path, "rb");
	if (!fp)
		return FALSE;
	struct stat st;
	if (fstat(fileno(fp), &st) != 0 || st.st_size > 0x7FFFFFFF)
	{
		fclose(fp);
		return FALSE;
	}
	BYTE* b = malloc((size_t)st.st_size + 1);
	if (!b || fread(b, 1, (size_t)st.st_size, fp) != (size_t)st.st_size)
	{
		free(b);
		fclose(fp);
		return FALSE;
	}
	fclose(fp);
	*data = b;
	*len = (UINT32)st.st_size;
	return TRUE;
}

/* caller holds g_lock and g_cur && g_cur->clip */
static void send_server_format_list_locked(void)
{
	CLIPRDR_FORMAT fmts[MAX_FMTS];
	for (UINT32 i = 0; i < g_nsrvfmts; i++)
	{
		fmts[i].formatId = g_srvfmts[i].id;
		fmts[i].formatName = g_srvfmts[i].name[0] ? g_srvfmts[i].name : NULL;
	}
	CLIPRDR_FORMAT_LIST fl = { .common = { .msgType = CB_FORMAT_LIST, .msgFlags = 0 },
		                       .numFormats = g_nsrvfmts,
		                       .formats = fmts };
	const UINT rc = g_cur->clip->ServerFormatList(g_cur->clip, &fl);
	if (rc)
	{
		errlog("ServerFormatList failed: %" PRIu32, rc);
		ev("ERROR send-failed");
	}
}

static BOOL have_client_locked(void)
{
	return g_cur && g_cur->clip;
}

static void cmd_announce(int argc, char** argv)
{
	SrvFormat nf[MAX_FMTS];
	UINT32 n = 0;
	memset(nf, 0, sizeof(nf));
	for (int i = 1; i < argc && n < MAX_FMTS; i++)
	{
		char* eq = strchr(argv[i], '=');
		if (!eq)
		{
			ev("ERROR bad-arg %s", argv[i]);
			goto fail;
		}
		*eq = 0;
		const char* k = argv[i];
		const char* path = eq + 1;
		SrvFormat* f = &nf[n];
		if (!strcmp(k, "text"))
			f->id = CF_UNICODETEXT;
		else if (!strcmp(k, "dib"))
			f->id = CF_DIB;
		else if (!strcmp(k, "dibv5"))
			f->id = CF_DIBV5;
		else if (!strcmp(k, "html"))
		{
			f->id = ID_HTML;
			strcpy(f->name, "HTML Format");
		}
		else if (!strcmp(k, "rtf"))
		{
			f->id = ID_RTF;
			strcpy(f->name, "Rich Text Format");
		}
		else if (!strcmp(k, "png"))
		{
			f->id = ID_PNG;
			strcpy(f->name, "PNG");
		}
		else
		{
			ev("ERROR bad-format %s", k);
			goto fail;
		}
		if (!read_file(path, &f->data, &f->len))
		{
			ev("ERROR cannot-read %s", path);
			goto fail;
		}
		n++;
	}

	pthread_mutex_lock(&g_lock);
	if (!have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-client");
		goto fail;
	}
	clear_server_formats_locked();
	memcpy(g_srvfmts, nf, sizeof(nf));
	g_nsrvfmts = n;
	send_server_format_list_locked();
	pthread_mutex_unlock(&g_lock);
	return;
fail:
	for (UINT32 i = 0; i < MAX_FMTS; i++)
		free(nf[i].data);
}

static void cmd_announce_files(int argc, char** argv)
{
	const UINT32 n = (UINT32)(argc - 1);
	if (n == 0)
	{
		ev("ERROR usage announce-files <path>...");
		return;
	}
	FILEDESCRIPTORW* fd = calloc(n, sizeof(FILEDESCRIPTORW));
	SrvFile* files = calloc(n, sizeof(SrvFile));
	BYTE* ser = NULL;
	UINT32 serlen = 0;
	if (!fd || !files)
		goto fail;
	for (UINT32 i = 0; i < n; i++)
	{
		const char* p = argv[i + 1];
		struct stat st;
		if (stat(p, &st) != 0 || !S_ISREG(st.st_mode))
		{
			ev("ERROR not-a-file %s", p);
			goto fail;
		}
		files[i].path = _strdup(p);
		files[i].size = (UINT64)st.st_size;
		const char* base = strrchr(p, '/');
		base = base ? base + 1 : p;
		fd[i].dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_WRITESTIME | FD_PROGRESSUI;
		fd[i].dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
		const UINT64 ft = ((UINT64)st.st_mtime + 11644473600ULL) * 10000000ULL;
		fd[i].ftLastWriteTime.dwLowDateTime = (DWORD)(ft & 0xFFFFFFFF);
		fd[i].ftLastWriteTime.dwHighDateTime = (DWORD)(ft >> 32);
		fd[i].nFileSizeHigh = (DWORD)((UINT64)st.st_size >> 32);
		fd[i].nFileSizeLow = (DWORD)((UINT64)st.st_size & 0xFFFFFFFF);
		if (ConvertUtf8ToWChar(base, fd[i].cFileName, ARRAYSIZE(fd[i].cFileName)) < 0)
		{
			ev("ERROR bad-name %s", base);
			goto fail;
		}
	}
	if (cliprdr_serialize_file_list_ex(CB_STREAM_FILECLIP_ENABLED | CB_HUGE_FILE_SUPPORT_ENABLED,
	                                   fd, n, &ser, &serlen) != CHANNEL_RC_OK)
	{
		ev("ERROR serialize-failed");
		goto fail;
	}

	pthread_mutex_lock(&g_lock);
	if (!have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-client");
		goto fail;
	}
	clear_server_formats_locked();
	g_srvfmts[0].id = ID_FGD;
	strcpy(g_srvfmts[0].name, "FileGroupDescriptorW");
	g_srvfmts[0].data = ser;
	g_srvfmts[0].len = serlen;
	ser = NULL;
	g_srvfmts[1].id = ID_FC;
	strcpy(g_srvfmts[1].name, "FileContents");
	g_nsrvfmts = 2;
	g_files = files;
	g_nfiles = n;
	files = NULL;
	send_server_format_list_locked();
	pthread_mutex_unlock(&g_lock);
fail:
	if (files)
	{
		for (UINT32 i = 0; i < n; i++)
			free(files[i].path);
		free(files);
	}
	free(fd);
	free(ser);
}

/* caller holds g_lock; returns 0 if missing */
static BOOL find_client_format_locked(const char* spec, UINT32* id)
{
	char* end = NULL;
	const unsigned long v = strtoul(spec, &end, 10);
	const BOOL numeric = end && *end == 0 && end != spec;
	for (UINT32 i = 0; i < g_nclifmts; i++)
	{
		const CLIPRDR_FORMAT* f = &g_clifmts[i];
		if (numeric ? (f->formatId == v)
		            : (f->formatName && strcmp(f->formatName, spec) == 0))
		{
			*id = f->formatId;
			return TRUE;
		}
	}
	return FALSE;
}

static UINT send_data_request_locked(UINT32 id)
{
	CLIPRDR_FORMAT_DATA_REQUEST r = { .common = { .msgType = CB_FORMAT_DATA_REQUEST,
		                                          .msgFlags = 0,
		                                          .dataLen = 4 },
		                              .requestedFormatId = id };
	return g_cur->clip->ServerFormatDataRequest(g_cur->clip, &r);
}

static void cmd_request(int argc, char** argv)
{
	if (argc != 3)
	{
		ev("ERROR usage request <format> <outfile>");
		return;
	}
	pthread_mutex_lock(&g_lock);
	if (!have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-client");
		return;
	}
	UINT32 id = 0;
	const BOOL force = (argv[0][strlen(argv[0]) - 1] == '!'); /* `request!`: even if not offered */
	if (force && argv[1][0] >= '0' && argv[1][0] <= '9')
		id = (UINT32)strtoul(argv[1], NULL, 0);
	else if (!find_client_format_locked(argv[1], &id))
	{
		pthread_mutex_unlock(&g_lock);
		ev("DATA_RESPONSE missing 0 -");
		return;
	}
	if (g_pend == PEND_FETCH)
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR busy");
		return;
	}
	free(g_pend_outfile);
	g_pend_outfile = _strdup(argv[2]);
	g_pend = PEND_REQUEST;
	const UINT rc = send_data_request_locked(id);
	if (rc)
	{
		g_pend = PEND_NONE;
		free(g_pend_outfile);
		g_pend_outfile = NULL;
	}
	pthread_mutex_unlock(&g_lock);
	if (rc)
	{
		errlog("ServerFormatDataRequest failed: %" PRIu32, rc);
		ev("DATA_RESPONSE fail 0 -");
	}
}

/* --- fetch-files worker --- */

typedef struct
{
	char* outdir;
	UINT32 chunk;
} FetchArgs;

/* caller holds g_lock; waits for flag or generation change; returns FALSE on abort/timeout */
static BOOL wait_locked(BOOL* flag, UINT64 gen)
{
	struct timeval now;
	gettimeofday(&now, NULL);
	struct timespec dl = { .tv_sec = now.tv_sec + WAIT_TIMEOUT_SEC, .tv_nsec = now.tv_usec * 1000 };
	while (!*flag && g_gen == gen && !g_quitting)
	{
		if (pthread_cond_timedwait(&g_cond, &g_lock, &dl) == ETIMEDOUT)
			break;
	}
	return *flag && g_gen == gen;
}

/* sends a file contents request and waits; returns malloc'd data (caller frees) */
static BOOL fc_roundtrip(UINT64 gen, UINT32 index, UINT32 flags, UINT64 offset, UINT32 len,
                         BYTE** data, UINT32* outlen)
{
	*data = NULL;
	*outlen = 0;
	pthread_mutex_lock(&g_lock);
	if (g_gen != gen || !have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		return FALSE;
	}
	CLIPRDR_FILE_CONTENTS_REQUEST r = { .common = { .msgType = CB_FILECONTENTS_REQUEST,
		                                            .msgFlags = 0,
		                                            .dataLen = 24 },
		                                .streamId = g_next_stream++,
		                                .listIndex = index,
		                                .dwFlags = flags,
		                                .nPositionLow = (UINT32)(offset & 0xFFFFFFFF),
		                                .nPositionHigh = (UINT32)(offset >> 32),
		                                .cbRequested = len,
		                                .haveClipDataId = FALSE,
		                                .clipDataId = 0 };
	g_fc_wait = TRUE;
	g_fc_have = FALSE;
	g_fc_stream = r.streamId;
	const UINT rc = g_cur->clip->ServerFileContentsRequest(g_cur->clip, &r);
	BOOL ok = FALSE;
	if (rc)
		errlog("ServerFileContentsRequest failed: %" PRIu32, rc);
	else if (wait_locked(&g_fc_have, gen))
	{
		ok = g_fc_ok;
		*data = g_fc_data;
		*outlen = g_fc_len;
		g_fc_data = NULL;
		g_fc_len = 0;
	}
	else
		errlog("file contents request (stream %" PRIu32 ") timed out or aborted", r.streamId);
	g_fc_wait = FALSE;
	g_fc_have = FALSE;
	pthread_mutex_unlock(&g_lock);
	return ok;
}

static BOOL all_zero(const BYTE* b, size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (b[i])
			return FALSE;
	return TRUE;
}

static void* fetch_worker(void* arg)
{
	FetchArgs* fa = arg;
	UINT32 okcount = 0;
	BYTE* list = NULL;
	UINT32 listlen = 0;
	FILEDESCRIPTORW* fds = NULL;
	UINT32 nfds = 0;

	pthread_mutex_lock(&g_lock);
	const UINT64 gen = g_gen;
	UINT32 id = 0;
	if (!have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-client");
		goto done;
	}
	if (!find_client_format_locked("FileGroupDescriptorW", &id))
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-filegroupdescriptor");
		goto done;
	}
	g_pend = PEND_FETCH;
	g_fd_have = FALSE;
	BOOL ok = FALSE;
	if (send_data_request_locked(id) == CHANNEL_RC_OK && wait_locked(&g_fd_have, gen) && g_fd_ok)
	{
		ok = TRUE;
		list = g_fd_data;
		listlen = g_fd_len;
		g_fd_data = NULL;
		g_fd_len = 0;
	}
	g_pend = PEND_NONE;
	g_fd_have = FALSE;
	pthread_mutex_unlock(&g_lock);
	if (!ok)
	{
		ev("ERROR filegroupdescriptor-request-failed");
		goto done;
	}
	if (cliprdr_parse_file_list(list, listlen, &fds, &nfds) != CHANNEL_RC_OK)
	{
		ev("ERROR filegroupdescriptor-parse-failed");
		goto done;
	}

	for (UINT32 i = 0; i < nfds; i++)
	{
		const FILEDESCRIPTORW* d = &fds[i];
		if ((d->dwFlags & FD_ATTRIBUTES) && (d->dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
			continue;
		char name[1024] = { 0 };
		if (ConvertWCharNToUtf8(d->cFileName, ARRAYSIZE(d->cFileName), name, sizeof(name)) < 0)
			strcpy(name, "unnamed");
		const char* base = name;
		for (const char* p = name; *p; p++)
			if (*p == '\\' || *p == '/')
				base = p + 1;
		if (!*base || !strcmp(base, ".") || !strcmp(base, ".."))
			base = "unnamed";
		char safe[1024];
		snprintf(safe, sizeof(safe), "%s", base);
		for (char* p = safe; *p; p++)
			if (*p == '\n' || *p == '\r')
				*p = '_';

		const UINT64 descSize = (d->dwFlags & FD_FILESIZE)
		                            ? (((UINT64)d->nFileSizeHigh << 32) | d->nFileSizeLow)
		                            : 0;
		UINT64 size = descSize;
		BOOL fok = FALSE;
		int fd = -1;
		char path[4096];
		snprintf(path, sizeof(path), "%s/%s", fa->outdir, safe);

		BYTE* data = NULL;
		UINT32 dlen = 0;
		if (!fc_roundtrip(gen, i, FILECONTENTS_SIZE, 0, 8, &data, &dlen) || dlen < 8)
		{
			free(data);
			goto filedone;
		}
		size = 0;
		for (int b = 0; b < 8; b++)
			size |= ((UINT64)data[b]) << (8 * b);
		free(data);
		if ((d->dwFlags & FD_FILESIZE) && size != descSize)
			errlog("file %" PRIu32 ": SIZE %" PRIu64 " != descriptor %" PRIu64, i, size,
			       descSize);

		fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (fd < 0)
		{
			errlog("cannot create %s: %s", path, strerror(errno));
			goto filedone;
		}
		UINT64 off = 0;
		BOOL err = FALSE;
		while (off < size)
		{
			const UINT64 want64 = size - off;
			const UINT32 want = (UINT32)((want64 < fa->chunk) ? want64 : fa->chunk);
			if (!fc_roundtrip(gen, i, FILECONTENTS_RANGE, off, want, &data, &dlen) || dlen == 0 ||
			    dlen > want)
			{
				free(data);
				err = TRUE;
				break;
			}
			if (!all_zero(data, dlen))
			{
				size_t w = 0;
				while (w < dlen)
				{
					const ssize_t k = pwrite(fd, data + w, dlen - w, (off_t)(off + w));
					if (k < 0 && errno == EINTR)
						continue;
					if (k <= 0)
						break;
					w += (size_t)k;
				}
				if (w != dlen)
				{
					errlog("write %s failed: %s", path, strerror(errno));
					free(data);
					err = TRUE;
					break;
				}
			}
			free(data);
			off += dlen;
		}
		if (!err && ftruncate(fd, (off_t)size) == 0)
			fok = TRUE;
	filedone:
		if (fd >= 0)
			close(fd);
		ev("FILE %" PRIu32 " %s %" PRIu64 " %s", i, safe, size, fok ? "ok" : "fail");
		if (fok)
			okcount++;
	}
done:
	ev("FETCH_FILES_DONE %" PRIu32, okcount);
	free(fds);
	free(list);
	free(fa->outdir);
	free(fa);
	pthread_mutex_lock(&g_lock);
	g_fetch_running = FALSE;
	pthread_mutex_unlock(&g_lock);
	return NULL;
}

static void cmd_fetch_files(int argc, char** argv)
{
	if (argc < 2 || argc > 3)
	{
		ev("ERROR usage fetch-files <outdir> [chunk]");
		return;
	}
	UINT32 chunk = 1024 * 1024;
	if (argc == 3)
	{
		const unsigned long c = strtoul(argv[2], NULL, 10);
		if (c == 0 || c > 64ul * 1024 * 1024)
		{
			ev("ERROR bad-chunk %s", argv[2]);
			return;
		}
		chunk = (UINT32)c;
	}
	pthread_mutex_lock(&g_lock);
	if (!have_client_locked())
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR no-client");
		return;
	}
	if (g_fetch_running || g_pend != PEND_NONE)
	{
		pthread_mutex_unlock(&g_lock);
		ev("ERROR busy");
		return;
	}
	g_fetch_running = TRUE;
	pthread_mutex_unlock(&g_lock);

	FetchArgs* fa = calloc(1, sizeof(FetchArgs));
	pthread_t t;
	if (fa)
	{
		fa->outdir = _strdup(argv[1]);
		fa->chunk = chunk;
	}
	if (!fa || !fa->outdir || pthread_create(&t, NULL, fetch_worker, fa) != 0)
	{
		if (fa)
			free(fa->outdir);
		free(fa);
		pthread_mutex_lock(&g_lock);
		g_fetch_running = FALSE;
		pthread_mutex_unlock(&g_lock);
		ev("ERROR internal");
		return;
	}
	pthread_detach(t);
}

static void* stdin_thread(void* arg)
{
	WINPR_UNUSED(arg);
	size_t cap = 0;
	char* line = NULL;
	while (getline(&line, &cap, stdin) >= 0)
	{
		char* argv[512];
		const int argc = tokenize(line, argv, 512);
		if (argc == 0)
			continue;
		const char* c = argv[0];
		if (!strcmp(c, "quit"))
			break;
		else if (!strcmp(c, "announce"))
			cmd_announce(argc, argv);
		else if (!strcmp(c, "announce-files"))
			cmd_announce_files(argc, argv);
		else if (!strcmp(c, "request") || !strcmp(c, "request!"))
			cmd_request(argc, argv);
		else if (!strcmp(c, "fetch-files"))
			cmd_fetch_files(argc, argv);
		else if (!strcmp(c, "mute"))
		{
			if (argc != 2 || (strcmp(argv[1], "on") && strcmp(argv[1], "off")))
				ev("ERROR usage mute on|off");
			else
			{
				pthread_mutex_lock(&g_lock);
				g_mute = !strcmp(argv[1], "on");
				pthread_mutex_unlock(&g_lock);
			}
		}
		else if (!strcmp(c, "delay") && argc == 2)
		{
			pthread_mutex_lock(&g_lock);
			g_delay_ms = (UINT32)strtoul(argv[1], NULL, 10);
			pthread_mutex_unlock(&g_lock);
		}
		else if (!strcmp(c, "disconnect") || !strcmp(c, "drop"))
		{
			pthread_mutex_lock(&g_lock);
			const BOOL have = g_cur != NULL;
			if (have)
				g_cur->drop = !strcmp(c, "drop");
			if (have)
				(void)SetEvent(g_cur->stopEvent);
			pthread_mutex_unlock(&g_lock);
			if (!have)
				ev("ERROR no-client");
		}
		else
			ev("ERROR unknown-command %s", c);
	}
	free(line);
	(void)SetEvent(g_quitEvent);
	return NULL;
}

/* ------------------------------------------------------------------------- */

static int usage(const char* app)
{
	(void)fprintf(stderr, "Usage: %s --port N --cert C --key K\n", app);
	return 2;
}

int main(int argc, char* argv[])
{
	long port = 0;
	ServerInfo info = { 0 };
	WSADATA wsa;

	signal(SIGPIPE, SIG_IGN);
	setvbuf(stdout, NULL, _IOLBF, 0);

	for (int i = 1; i < argc; i++)
	{
		if (!strcmp(argv[i], "--port") && i + 1 < argc)
			port = strtol(argv[++i], NULL, 10);
		else if (!strcmp(argv[i], "--cert") && i + 1 < argc)
			info.cert = argv[++i];
		else if (!strcmp(argv[i], "--key") && i + 1 < argc)
			info.key = argv[++i];
		else
			return usage(argv[0]);
	}
	if (port < 1 || port > 65535 || !info.cert || !info.key)
		return usage(argv[0]);

	/* keep FreeRDP's own logging off stdout */
	{
		wLog* root = WLog_GetRoot();
		wLogAppender* a = WLog_GetLogAppender(root);
		if (a)
			(void)WLog_ConfigureAppender(a, "outputstream", (void*)"stderr");
	}

	if (!freerdp_setApplicationDetails("FreeRDP", "NaruClipServer", 3))
		return 1;
	if (!WTSRegisterWtsApiFunctionTable(FreeRDP_InitWtsApi()))
		return 1;
	if (!winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT))
		return 1;
	if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0)
		return 1;

	g_quitEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
	freerdp_listener* instance = freerdp_listener_new();
	if (!instance || !g_quitEvent)
		return 1;
	instance->info = &info;
	instance->PeerAccepted = peer_accepted;

	if (!instance->Open(instance, "127.0.0.1", (UINT16)port))
	{
		errlog("cannot listen on 127.0.0.1:%ld", port);
		freerdp_listener_free(instance);
		return 1;
	}
	ev("LISTENING %ld", port);

	pthread_t st;
	if (pthread_create(&st, NULL, stdin_thread, NULL) != 0)
		return 1;
	pthread_detach(st);

	while (1)
	{
		HANDLE handles[33] = { 0 };
		DWORD count = instance->GetEventHandles(instance, handles, 32);
		if (count == 0)
		{
			errlog("listener has no event handles");
			break;
		}
		handles[count++] = g_quitEvent;
		if (WaitForMultipleObjects(count, handles, FALSE, INFINITE) == WAIT_FAILED)
		{
			errlog("listener wait failed");
			break;
		}
		if (WaitForSingleObject(g_quitEvent, 0) == WAIT_OBJECT_0)
			break;
		if (instance->CheckFileDescriptor(instance) != TRUE)
		{
			errlog("listener CheckFileDescriptor failed");
			break;
		}
	}

	/* quit: stop all sessions and wait (bounded) for them to wind down */
	pthread_mutex_lock(&g_lock);
	g_quitting = TRUE;
	for (int i = 0; i < g_nsessions; i++)
		(void)SetEvent(g_sessions[i]->stopEvent);
	pthread_cond_broadcast(&g_cond);
	for (int tries = 0; tries < 50 && g_nsessions > 0; tries++)
	{
		pthread_mutex_unlock(&g_lock);
		usleep(100 * 1000);
		pthread_mutex_lock(&g_lock);
	}
	pthread_mutex_unlock(&g_lock);
	usleep(100 * 1000); /* let peer threads finish printing DISCONNECTED */

	instance->Close(instance);
	freerdp_listener_free(instance);
	ev("QUIT");
	fflush(stdout);
	_exit(0);
}
