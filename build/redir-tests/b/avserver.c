/**
 * drive-server: minimal RDP test server with a hand-written server side of the
 * rdpdr static channel (MS-RDPEFS), driven by TAB-separated commands on stdin.
 * Events/results go to stdout as "EV ..." lines.
 *
 * Connection skeleton derived from FreeRDP server/Sample/sfreerdp.c (Apache License 2.0,
 * Copyright 2011 Marc-Andre Moreau, 2011 Vic Lee, 2014 Norbert Federa) via
 * build/clip-tests/server/clip-server.c.
 *
 * Only one client session is driven at a time (the most recent one).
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
#include <time.h>

#include <winpr/winpr.h>
#include <winpr/crt.h>
#include <winpr/assert.h>
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/string.h>
#include <winpr/winsock.h>
#include <winpr/wlog.h>
#include <winpr/stream.h>
#include <winpr/wtsapi.h>

#include <freerdp/freerdp.h>
#include <freerdp/listener.h>
#include <freerdp/constants.h>
#include <freerdp/settings.h>
#include <freerdp/codec/rfx.h>
#include <freerdp/codec/nsc.h>
#include <freerdp/channels/wtsvc.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/rdpdr.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/utils/helpers.h>
#include <math.h>
#include <freerdp/server/rdpsnd.h>
#include <freerdp/server/audin.h>
#include <freerdp/server/rdpecam-enumerator.h>
#include <freerdp/server/server-common.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/codec/audio.h>

#define MAX_SESSIONS 32
#define MAX_DEVICES 64
#define MAX_PENDING 1024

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
	fputs("drive-server: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	fflush(stderr);
	pthread_mutex_unlock(&g_outlock);
}

static double now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ------------------------------------------------------------------------- */

typedef struct
{
	UINT32 type;
	UINT32 id;
	char dos[9];
	BYTE* data;
	UINT32 datalen;
	BOOL removed;
} Device;

typedef struct
{
	BOOL used;
	BOOL done;
	UINT32 cid;
	UINT32 status;
	BYTE* out;
	size_t outlen;
} Pending;

typedef struct
{
	rdpContext _p;
	HANDLE vcm;
	HANDLE stopEvent;
	HANDLE chan;
	HANDLE rdpdrThread;
	RFX_CONTEXT* rfx;
	NSC_CONTEXT* nsc;
	wStream* s;
	BOOL connected;
	UINT32 frame_id;
	RdpsndServerContext* snd;
	audin_server_context* audin;
	CamDevEnumServerContext* cam;
	BOOL dvcReadyHandled;
	BOOL activated;
} PeerCtx;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static PeerCtx* g_cur = NULL;
static UINT64 g_gen = 0;
static PeerCtx* g_sessions[MAX_SESSIONS];
static int g_nsessions = 0;
static BOOL g_quitting = FALSE;
static HANDLE g_quitEvent = NULL;
static Device g_dev[MAX_DEVICES];
static int g_ndev = 0;
static Pending g_pend[MAX_PENDING];
static UINT32 g_next_cid = 1;
static UINT32 g_client_id = 0x1234;
static BOOL g_ready = FALSE; /* client capability received */
static int g_irp_timeout_ms = 30000;
static BOOL g_quiet_announce = FALSE;

static void hexdump_str(const BYTE* p, size_t n, char* out, size_t outsz)
{
	size_t o = 0;
	for (size_t i = 0; i < n && o + 3 < outsz; i++)
		o += (size_t)snprintf(out + o, outsz - o, "%02x", p[i]);
	out[o] = 0;
}

static char* utf16_to_utf8(const BYTE* p, size_t bytes)
{
	size_t n = bytes / 2;
	while (n > 0 && p[2 * (n - 1)] == 0 && p[2 * (n - 1) + 1] == 0)
		n--;
	if (n == 0)
		return _strdup("");
	WCHAR* w = calloc(n + 1, sizeof(WCHAR));
	memcpy(w, p, n * 2);
	char* r = ConvertWCharNToUtf8Alloc(w, n, NULL);
	free(w);
	return r ? r : _strdup("<bad-utf16>");
}

/* ------------------------------------------------------------------------- */
/* channel I/O                                                               */

static BOOL chan_send(PeerCtx* ctx, wStream* s)
{
	ULONG written = 0;
	const size_t len = Stream_GetPosition(s);
	BOOL ok = WTSVirtualChannelWrite(ctx->chan, (PCHAR)Stream_Buffer(s), (ULONG)len, &written);
	if (!ok)
		errlog("WTSVirtualChannelWrite failed");
	return ok;
}

static void send_server_announce(PeerCtx* ctx)
{
	wStream* s = Stream_New(NULL, 16);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_SERVER_ANNOUNCE);
	Stream_Write_UINT16(s, 1);
	Stream_Write_UINT16(s, 0x000D);
	Stream_Write_UINT32(s, g_client_id);
	chan_send(ctx, s);
	Stream_Free(s, TRUE);
}

static void send_caps_and_confirm(PeerCtx* ctx)
{
	wStream* s = Stream_New(NULL, 256);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_SERVER_CAPABILITY);
	Stream_Write_UINT16(s, 5);
	Stream_Write_UINT16(s, 0);
	/* general */
	Stream_Write_UINT16(s, CAP_GENERAL_TYPE);
	Stream_Write_UINT16(s, 44);
	Stream_Write_UINT32(s, GENERAL_CAPABILITY_VERSION_02);
	Stream_Write_UINT32(s, 0);      /* osType */
	Stream_Write_UINT32(s, 0);      /* osVersion */
	Stream_Write_UINT16(s, 1);      /* protocolMajor */
	Stream_Write_UINT16(s, 0x000D); /* protocolMinor */
	Stream_Write_UINT32(s, 0xFFFF); /* ioCode1 */
	Stream_Write_UINT32(s, 0);      /* ioCode2 */
	Stream_Write_UINT32(s, RDPDR_DEVICE_REMOVE_PDUS | RDPDR_CLIENT_DISPLAY_NAME_PDU |
	                           RDPDR_USER_LOGGEDON_PDU);
	Stream_Write_UINT32(s, ENABLE_ASYNCIO);
	Stream_Write_UINT32(s, 0);
	Stream_Write_UINT32(s, 0);
	/* printer, port, drive, smartcard */
	Stream_Write_UINT16(s, CAP_PRINTER_TYPE);
	Stream_Write_UINT16(s, 8);
	Stream_Write_UINT32(s, PRINT_CAPABILITY_VERSION_01);
	Stream_Write_UINT16(s, CAP_PORT_TYPE);
	Stream_Write_UINT16(s, 8);
	Stream_Write_UINT32(s, PORT_CAPABILITY_VERSION_01);
	Stream_Write_UINT16(s, CAP_DRIVE_TYPE);
	Stream_Write_UINT16(s, 8);
	Stream_Write_UINT32(s, DRIVE_CAPABILITY_VERSION_02);
	Stream_Write_UINT16(s, CAP_SMARTCARD_TYPE);
	Stream_Write_UINT16(s, 8);
	Stream_Write_UINT32(s, SMARTCARD_CAPABILITY_VERSION_01);
	chan_send(ctx, s);

	Stream_SetPosition(s, 0);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_CLIENTID_CONFIRM);
	Stream_Write_UINT16(s, 1);
	Stream_Write_UINT16(s, 0x000D);
	Stream_Write_UINT32(s, g_client_id);
	chan_send(ctx, s);
	Stream_Free(s, TRUE);
}

static void send_user_logged_on(PeerCtx* ctx)
{
	wStream* s = Stream_New(NULL, 8);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_USER_LOGGEDON);
	chan_send(ctx, s);
	Stream_Free(s, TRUE);
}

static void send_device_reply(PeerCtx* ctx, UINT32 id, UINT32 status)
{
	wStream* s = Stream_New(NULL, 16);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_DEVICE_REPLY);
	Stream_Write_UINT32(s, id);
	Stream_Write_UINT32(s, status);
	chan_send(ctx, s);
	Stream_Free(s, TRUE);
}

static const char* dtype(UINT32 t)
{
	switch (t)
	{
		case RDPDR_DTYP_SERIAL:
			return "serial";
		case RDPDR_DTYP_PARALLEL:
			return "parallel";
		case RDPDR_DTYP_PRINT:
			return "printer";
		case RDPDR_DTYP_FILESYSTEM:
			return "drive";
		case RDPDR_DTYP_SMARTCARD:
			return "smartcard";
		default:
			return "?";
	}
}

static void print_device(const Device* d, const char* what)
{
	char hex[1024];
	hexdump_str(d->data, d->datalen > 400 ? 400 : d->datalen, hex, sizeof(hex));
	/* printer data: flags(4) codepage(4) pnplen(4) driverlen(4) namelen(4) cachelen(4) ... */
	if (d->type == RDPDR_DTYP_PRINT && d->datalen >= 24)
	{
		const BYTE* p = d->data;
		UINT32 flags = p[0] | p[1] << 8 | p[2] << 16 | (UINT32)p[3] << 24;
		UINT32 pnp = p[8] | p[9] << 8;
		UINT32 drv = p[12] | p[13] << 8;
		UINT32 nam = p[16] | p[17] << 8;
		char* sdrv = NULL;
		char* snam = NULL;
		if (24ull + pnp + drv + nam <= d->datalen)
		{
			sdrv = utf16_to_utf8(p + 24 + pnp, drv);
			snam = utf16_to_utf8(p + 24 + pnp + drv, nam);
		}
		ev("%s\t%s\tid=%u\tdos=%s\tflags=0x%x%s\tdriver=%s\tname=%s", what, dtype(d->type), d->id,
		   d->dos, flags, (flags & 0x2) ? "(DEFAULT)" : "", sdrv ? sdrv : "?", snam ? snam : "?");
		free(sdrv);
		free(snam);
		return;
	}
	ev("%s\t%s\tid=%u\tdos=%s\tdatalen=%u\tdata=%s", what, dtype(d->type), d->id, d->dos,
	   d->datalen, hex);
}

static void handle_announce(PeerCtx* ctx, wStream* s)
{
	if (!Stream_CheckAndLogRequiredLength("ds", s, 4))
		return;
	UINT32 count = Stream_Get_UINT32(s);
	for (UINT32 i = 0; i < count; i++)
	{
		if (Stream_GetRemainingLength(s) < 20)
			break;
		Device d = { 0 };
		d.type = Stream_Get_UINT32(s);
		d.id = Stream_Get_UINT32(s);
		Stream_Read(s, d.dos, 8);
		d.dos[8] = 0;
		d.datalen = Stream_Get_UINT32(s);
		if (Stream_GetRemainingLength(s) < d.datalen)
			break;
		d.data = malloc(d.datalen + 1);
		Stream_Read(s, d.data, d.datalen);
		pthread_mutex_lock(&g_lock);
		int slot = -1;
		for (int k = 0; k < g_ndev; k++)
			if (g_dev[k].id == d.id)
				slot = k;
		if (slot < 0 && g_ndev < MAX_DEVICES)
			slot = g_ndev++;
		if (slot >= 0)
		{
			free(g_dev[slot].data);
			g_dev[slot] = d;
		}
		pthread_mutex_unlock(&g_lock);
		print_device(&d, "ANNOUNCE");
		send_device_reply(ctx, d.id, 0);
	}
}

static void handle_remove(wStream* s)
{
	if (!Stream_CheckAndLogRequiredLength("ds", s, 4))
		return;
	UINT32 count = Stream_Get_UINT32(s);
	for (UINT32 i = 0; i < count && Stream_GetRemainingLength(s) >= 4; i++)
	{
		UINT32 id = Stream_Get_UINT32(s);
		pthread_mutex_lock(&g_lock);
		for (int k = 0; k < g_ndev; k++)
			if (g_dev[k].id == id)
				g_dev[k].removed = TRUE;
		pthread_mutex_unlock(&g_lock);
		ev("REMOVE\tid=%u", id);
	}
}

static void handle_completion(wStream* s)
{
	if (Stream_GetRemainingLength(s) < 12)
		return;
	UINT32 devid = Stream_Get_UINT32(s);
	UINT32 cid = Stream_Get_UINT32(s);
	UINT32 status = Stream_Get_UINT32(s);
	WINPR_UNUSED(devid);
	pthread_mutex_lock(&g_lock);
	BOOL found = FALSE;
	for (int i = 0; i < MAX_PENDING; i++)
	{
		Pending* p = &g_pend[i];
		if (p->used && !p->done && p->cid == cid)
		{
			p->status = status;
			p->outlen = Stream_GetRemainingLength(s);
			p->out = malloc(p->outlen + 1);
			memcpy(p->out, Stream_Pointer(s), p->outlen);
			p->done = TRUE;
			found = TRUE;
			break;
		}
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
	if (!found)
		ev("STRAY-COMPLETION\tcid=%u\tstatus=0x%08x", cid, status);
}

static void handle_pdu(PeerCtx* ctx, wStream* s)
{
	if (Stream_GetRemainingLength(s) < 4)
		return;
	UINT16 comp = Stream_Get_UINT16(s);
	UINT16 pid = Stream_Get_UINT16(s);
	if (comp != RDPDR_CTYP_CORE)
	{
		ev("PDU\tcomponent=0x%04x\tpacket=0x%04x\tlen=%zu", comp, pid,
		   Stream_GetRemainingLength(s));
		return;
	}
	switch (pid)
	{
		case PAKID_CORE_CLIENTID_CONFIRM: /* client announce reply */
		{
			UINT16 maj = 0, min = 0;
			UINT32 id = 0;
			if (Stream_GetRemainingLength(s) >= 8)
			{
				maj = Stream_Get_UINT16(s);
				min = Stream_Get_UINT16(s);
				id = Stream_Get_UINT32(s);
			}
			ev("CLIENT-ANNOUNCE-REPLY\tversion=%u.%u\tclientId=0x%x", maj, min, id);
			break;
		}
		case PAKID_CORE_CLIENT_NAME:
		{
			UINT32 uni = 0, cp = 0, len = 0;
			if (Stream_GetRemainingLength(s) >= 12)
			{
				uni = Stream_Get_UINT32(s);
				cp = Stream_Get_UINT32(s);
				len = Stream_Get_UINT32(s);
			}
			char* name = NULL;
			if (Stream_GetRemainingLength(s) >= len)
				name = uni ? utf16_to_utf8(Stream_Pointer(s), len)
				           : strndup((const char*)Stream_Pointer(s), len);
			ev("CLIENT-NAME\tunicode=%u\tname=%s", uni, name ? name : "?");
			free(name);
			send_caps_and_confirm(ctx);
			break;
		}
		case PAKID_CORE_CLIENT_CAPABILITY:
		{
			UINT16 n = 0;
			if (Stream_GetRemainingLength(s) >= 4)
			{
				n = Stream_Get_UINT16(s);
				Stream_Seek(s, 2);
			}
			char caps[512] = { 0 };
			size_t o = 0;
			for (UINT16 i = 0; i < n && Stream_GetRemainingLength(s) >= 8; i++)
			{
				UINT16 t = Stream_Get_UINT16(s);
				UINT16 l = Stream_Get_UINT16(s);
				UINT32 v = Stream_Get_UINT32(s);
				o += (size_t)snprintf(caps + o, sizeof(caps) - o, " type%u/v%u", t, v);
				if (l >= 8 && Stream_GetRemainingLength(s) >= l - 8u)
					Stream_Seek(s, l - 8u);
			}
			ev("CLIENT-CAPS\t%s", caps);
			pthread_mutex_lock(&g_lock);
			g_ready = TRUE;
			pthread_mutex_unlock(&g_lock);
			send_user_logged_on(ctx);
			break;
		}
		case PAKID_CORE_DEVICELIST_ANNOUNCE:
			handle_announce(ctx, s);
			break;
		case PAKID_CORE_DEVICELIST_REMOVE:
			handle_remove(s);
			break;
		case PAKID_CORE_DEVICE_IOCOMPLETION:
			handle_completion(s);
			break;
		default:
			ev("PDU\tcore\tpacket=0x%04x\tlen=%zu", pid, Stream_GetRemainingLength(s));
			break;
	}
}

static DWORD WINAPI rdpdr_thread(LPVOID arg)
{
	PeerCtx* ctx = arg;
	void* buffer = NULL;
	DWORD bytes = 0;
	HANDLE ev_h = NULL;
	if (WTSVirtualChannelQuery(ctx->chan, WTSVirtualEventHandle, &buffer, &bytes) &&
	    bytes == sizeof(HANDLE))
		ev_h = *(HANDLE*)buffer;
	WTSFreeMemory(buffer);
	if (!ev_h)
	{
		errlog("no channel event handle");
		return 0;
	}
	send_server_announce(ctx);
	size_t cap = 1 << 20;
	BYTE* buf = malloc(cap);
	while (1)
	{
		HANDLE hs[2] = { ev_h, ctx->stopEvent };
		DWORD w = WaitForMultipleObjects(2, hs, FALSE, INFINITE);
		if (w != WAIT_OBJECT_0)
			break;
		while (1)
		{
			ULONG need = 0;
			if (!WTSVirtualChannelRead(ctx->chan, 0, NULL, 0, &need))
				break;
			if (need == 0)
				break;
			if (need > cap)
			{
				cap = need;
				buf = realloc(buf, cap);
			}
			ULONG got = 0;
			if (!WTSVirtualChannelRead(ctx->chan, 0, (PCHAR)buf, need, &got))
				break;
			wStream sbuf;
			wStream* s = Stream_StaticConstInit(&sbuf, buf, got);
			handle_pdu(ctx, s);
		}
	}
	free(buf);
	return 0;
}

/* ------------------------------------------------------------------------- */
/* IRP helper                                                                */

/* sends an IRP; params = bytes after the 24-byte DR_DEVICE_IOREQUEST header.
 * returns slot index or -1 */
static int irp_send(UINT32 dev, UINT32 fid, UINT32 major, UINT32 minor, const BYTE* params,
                    size_t plen)
{
	pthread_mutex_lock(&g_lock);
	PeerCtx* ctx = g_cur;
	int slot = -1;
	for (int i = 0; i < MAX_PENDING; i++)
		if (!g_pend[i].used)
		{
			slot = i;
			break;
		}
	if (!ctx || !ctx->chan || slot < 0)
	{
		pthread_mutex_unlock(&g_lock);
		return -1;
	}
	Pending* p = &g_pend[slot];
	memset(p, 0, sizeof(*p));
	p->used = TRUE;
	p->cid = g_next_cid++;
	const UINT32 cid = p->cid;
	pthread_mutex_unlock(&g_lock);

	wStream* s = Stream_New(NULL, 24 + plen);
	Stream_Write_UINT16(s, RDPDR_CTYP_CORE);
	Stream_Write_UINT16(s, PAKID_CORE_DEVICE_IOREQUEST);
	Stream_Write_UINT32(s, dev);
	Stream_Write_UINT32(s, fid);
	Stream_Write_UINT32(s, cid);
	Stream_Write_UINT32(s, major);
	Stream_Write_UINT32(s, minor);
	if (plen)
		Stream_Write(s, params, plen);
	BOOL ok = chan_send(ctx, s);
	Stream_Free(s, TRUE);
	if (!ok)
	{
		pthread_mutex_lock(&g_lock);
		p->used = FALSE;
		pthread_mutex_unlock(&g_lock);
		return -1;
	}
	return slot;
}

/* waits for slot; returns FALSE on timeout. Caller frees *out. */
static BOOL irp_wait(int slot, int timeout_ms, UINT32* status, BYTE** out, size_t* outlen)
{
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_sec += timeout_ms / 1000;
	ts.tv_nsec += (timeout_ms % 1000) * 1000000L;
	if (ts.tv_nsec >= 1000000000L)
	{
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&g_lock);
	Pending* p = &g_pend[slot];
	while (!p->done)
	{
		if (pthread_cond_timedwait(&g_cond, &g_lock, &ts) == ETIMEDOUT)
			break;
	}
	BOOL done = p->done;
	if (done)
	{
		*status = p->status;
		if (out)
			*out = p->out;
		else
			free(p->out);
		if (outlen)
			*outlen = p->outlen;
		p->used = FALSE;
	}
	else
	{
		/* leave the slot used but mark as abandoned by clearing cid match: keep it so a
		 * late completion is still consumed; mark done=FALSE, used stays TRUE */
	}
	pthread_mutex_unlock(&g_lock);
	return done;
}

static BOOL irp(UINT32 dev, UINT32 fid, UINT32 major, UINT32 minor, const BYTE* params,
                size_t plen, UINT32* status, BYTE** out, size_t* outlen)
{
	int slot = irp_send(dev, fid, major, minor, params, plen);
	if (slot < 0)
		return FALSE;
	return irp_wait(slot, g_irp_timeout_ms, status, out, outlen);
}

static WCHAR* path_w(const char* utf8, size_t* bytes_incl_nul)
{
	size_t n = 0;
	WCHAR* w = ConvertUtf8ToWCharAlloc(utf8, &n);
	if (!w)
		return NULL;
	for (size_t i = 0; i < n; i++)
		if (w[i] == '/')
			w[i] = '\\';
	*bytes_incl_nul = (n + 1) * 2;
	return w;
}

/* returns status; *fid, *info on success */
static UINT32 do_create(UINT32 dev, const char* path, UINT32 access, UINT32 disp, UINT32 opts,
                        UINT32 attrs, UINT32 share, UINT64 alloc, UINT32* fid, BYTE* info)
{
	size_t pb = 0;
	WCHAR* w = path_w(path, &pb);
	if (!w)
		return 0xFFFFFFFF;
	wStream* s = Stream_New(NULL, 32 + pb);
	Stream_Write_UINT32(s, access);
	Stream_Write_UINT64(s, alloc);
	Stream_Write_UINT32(s, attrs);
	Stream_Write_UINT32(s, share);
	Stream_Write_UINT32(s, disp);
	Stream_Write_UINT32(s, opts);
	Stream_Write_UINT32(s, (UINT32)pb);
	Stream_Write(s, w, pb);
	free(w);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	BOOL ok = irp(dev, 0, IRP_MJ_CREATE, 0, Stream_Buffer(s), Stream_GetPosition(s), &st, &out,
	              &ol);
	Stream_Free(s, TRUE);
	if (!ok)
		return 0xEEEEEEEE; /* timeout */
	if (ol >= 5)
	{
		*fid = out[0] | out[1] << 8 | out[2] << 16 | (UINT32)out[3] << 24;
		if (info)
			*info = out[4];
	}
	free(out);
	return st;
}

static UINT32 do_close(UINT32 dev, UINT32 fid)
{
	BYTE pad[32] = { 0 };
	UINT32 st = 0;
	if (!irp(dev, fid, IRP_MJ_CLOSE, 0, pad, sizeof(pad), &st, NULL, NULL))
		return 0xEEEEEEEE;
	return st;
}

static void read_params(BYTE* p, UINT32 len, UINT64 off)
{
	memset(p, 0, 32);
	memcpy(p, &len, 4);
	memcpy(p + 4, &off, 8);
}

/* query directory: one entry. returns status, output buffer (after Length field) */
static UINT32 do_qdir(UINT32 dev, UINT32 fid, UINT32 cls, BOOL initial, const char* pattern,
                      BYTE** buf, size_t* blen)
{
	size_t pb = 0;
	WCHAR* w = NULL;
	if (initial && pattern)
		w = path_w(pattern, &pb);
	wStream* s = Stream_New(NULL, 32 + pb);
	Stream_Write_UINT32(s, cls);
	Stream_Write_UINT8(s, initial ? 1 : 0);
	Stream_Write_UINT32(s, (UINT32)pb);
	Stream_Zero(s, 23);
	if (pb)
		Stream_Write(s, w, pb);
	free(w);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	BOOL ok = irp(dev, fid, IRP_MJ_DIRECTORY_CONTROL, IRP_MN_QUERY_DIRECTORY, Stream_Buffer(s),
	              Stream_GetPosition(s), &st, &out, &ol);
	Stream_Free(s, TRUE);
	if (!ok)
		return 0xEEEEEEEE;
	*buf = NULL;
	*blen = 0;
	if (ol >= 4)
	{
		UINT32 l = out[0] | out[1] << 8 | out[2] << 16 | (UINT32)out[3] << 24;
		if (l <= ol - 4)
		{
			*buf = malloc(l + 1);
			memcpy(*buf, out + 4, l);
			*blen = l;
		}
	}
	free(out);
	return st;
}

static UINT32 rd32(const BYTE* p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (UINT32)p[3] << 24;
}
static UINT64 rd64(const BYTE* p)
{
	return rd32(p) | ((UINT64)rd32(p + 4) << 32);
}

/* print a directory entry (FileBothDirectoryInformation=3, FileDirectoryInformation=1,
 * FileFullDirectoryInformation=2, FileNamesInformation=12) */
static void print_entry(UINT32 cls, const BYTE* b, size_t n, BOOL quiet)
{
	size_t nameoff = 0, namelen = 0;
	UINT64 size = 0;
	UINT32 attr = 0;
	UINT64 mtime = 0;
	switch (cls)
	{
		case 1:
			if (n < 64)
				return;
			namelen = rd32(b + 60);
			nameoff = 64;
			break;
		case 2:
			if (n < 68)
				return;
			namelen = rd32(b + 60);
			nameoff = 68;
			break;
		case 3:
			if (n < 93)
				return;
			namelen = rd32(b + 60);
			nameoff = 93;
			break;
		case 12:
			if (n < 12)
				return;
			namelen = rd32(b + 8);
			nameoff = 12;
			break;
		default:
			return;
	}
	if (cls != 12)
	{
		mtime = rd64(b + 24);
		size = rd64(b + 40);
		attr = rd32(b + 56);
	}
	if (nameoff + namelen > n)
	{
		ev("ENT-BAD\tlen=%zu\tnamelen=%zu", n, namelen);
		return;
	}
	if (quiet)
		return;
	char* u = utf16_to_utf8(b + nameoff, namelen);
	char hex[1200];
	hexdump_str(b + nameoff, namelen > 590 ? 590 : namelen, hex, sizeof(hex));
	ev("ENT\t%s\t%s\tattr=0x%x\tsize=%llu\tmtime=%llu", u, hex, attr, (unsigned long long)size,
	   (unsigned long long)mtime);
	free(u);
}

/* ------------------------------------------------------------------------- */
/* commands                                                                  */

static int split_tabs(char* line, char** argv, int max)
{
	int n = 0;
	char* p = line;
	while (n < max)
	{
		argv[n++] = p;
		char* t = strchr(p, '\t');
		if (!t)
			break;
		*t = 0;
		p = t + 1;
	}
	return n;
}

static UINT32 num(const char* s)
{
	return (UINT32)strtoul(s, NULL, 0);
}
static UINT64 num64(const char* s)
{
	return strtoull(s, NULL, 0);
}

static BOOL hex_decode(const char* h, BYTE** out, size_t* n)
{
	size_t l = strlen(h);
	*out = malloc(l / 2 + 1);
	*n = l / 2;
	for (size_t i = 0; i < l / 2; i++)
	{
		unsigned v;
		if (sscanf(h + 2 * i, "%2x", &v) != 1)
			return FALSE;
		(*out)[i] = (BYTE)v;
	}
	return TRUE;
}

/* common Windows-ish access masks */
#define ACC_READ 0x00120089  /* FILE_GENERIC_READ */
#define ACC_WRITE 0x0012019F /* FILE_GENERIC_READ|WRITE */
#define ACC_DIR 0x00100081   /* SYNCHRONIZE|FILE_READ_ATTRIBUTES|FILE_LIST_DIRECTORY */
#define ACC_DELETE 0x00110080
#define SHARE_ALL 7

static void cmd_ls(int argc, char** argv)
{
	/* ls dev dir [pattern] [class] [quiet] */
	UINT32 dev = num(argv[1]);
	const char* dir = argv[2];
	const char* pat = argc > 3 && argv[3][0] ? argv[3] : "*";
	UINT32 cls = argc > 4 ? num(argv[4]) : 3;
	BOOL quiet = argc > 5 && atoi(argv[5]);
	UINT32 fid = 0;
	double t0 = now_s();
	UINT32 st = do_create(dev, dir, ACC_DIR, FILE_OPEN, FILE_DIRECTORY_FILE, 0, SHARE_ALL, 0,
	                      &fid, NULL);
	if (st != 0)
	{
		ev("LS-OPEN\tstatus=0x%08x", st);
		return;
	}
	char full[4096];
	snprintf(full, sizeof(full), "%s%s%s", dir,
	         (dir[0] && dir[strlen(dir) - 1] != '\\' && dir[strlen(dir) - 1] != '/') ? "\\" : "",
	         pat);
	int count = 0;
	BOOL first = TRUE;
	while (1)
	{
		BYTE* b = NULL;
		size_t bl = 0;
		st = do_qdir(dev, fid, cls, first, full, &b, &bl);
		first = FALSE;
		if (st != 0)
		{
			free(b);
			break;
		}
		print_entry(cls, b, bl, quiet);
		free(b);
		count++;
	}
	UINT32 cst = do_close(dev, fid);
	ev("LS-END\tcount=%d\tfinal=0x%08x\tclose=0x%08x\tsecs=%.3f", count, st, cst, now_s() - t0);
}

static void cmd_stat(int argc, char** argv)
{
	/* stat dev path */
	UINT32 dev = num(argv[1]);
	UINT32 fid = 0;
	UINT32 st = do_create(dev, argv[2], 0x00100080 /* READ_ATTRIBUTES|SYNC */, FILE_OPEN, 0, 0,
	                      SHARE_ALL, 0, &fid, NULL);
	if (st != 0)
	{
		ev("STAT\tstatus=0x%08x", st);
		return;
	}
	UINT32 classes[] = { 4 /*basic*/, 5 /*standard*/, 35 /*attrtag*/ };
	char line[2048] = { 0 };
	size_t o = 0;
	UINT32 attr = 0;
	UINT64 eof = 0;
	UINT8 isdir = 0;
	for (size_t i = 0; i < 3; i++)
	{
		BYTE prm[32] = { 0 };
		memcpy(prm, &classes[i], 4);
		UINT32 s2 = 0;
		BYTE* out = NULL;
		size_t ol = 0;
		if (!irp(dev, fid, IRP_MJ_QUERY_INFORMATION, 0, prm, 32, &s2, &out, &ol))
		{
			ev("STAT\ttimeout");
			return;
		}
		if (s2 == 0 && ol >= 4)
		{
			const BYTE* b = out + 4;
			if (classes[i] == 4 && ol >= 40)
				attr = rd32(b + 32);
			if (classes[i] == 5 && ol >= 26)
			{
				eof = rd64(b + 8);
				isdir = b[21];
			}
		}
		o += (size_t)snprintf(line + o, sizeof(line) - o, "\tq%u=0x%08x", classes[i], s2);
		free(out);
	}
	UINT32 cst = do_close(dev, fid);
	ev("STAT\tstatus=0\tattr=0x%x\tsize=%llu\tdir=%u%s\tclose=0x%08x", attr,
	   (unsigned long long)eof, isdir, line, cst);
}

static void cmd_vol(int argc, char** argv)
{
	UINT32 dev = num(argv[1]);
	UINT32 fid = 0;
	UINT32 st = do_create(dev, argc > 2 ? argv[2] : "\\", ACC_DIR, FILE_OPEN,
	                      FILE_DIRECTORY_FILE, 0, SHARE_ALL, 0, &fid, NULL);
	if (st)
	{
		ev("VOL\topen=0x%08x", st);
		return;
	}
	UINT32 classes[] = { 1, 3, 5, 7, 4 };
	for (size_t i = 0; i < ARRAYSIZE(classes); i++)
	{
		BYTE prm[32] = { 0 };
		memcpy(prm, &classes[i], 4);
		UINT32 s2 = 0;
		BYTE* out = NULL;
		size_t ol = 0;
		if (!irp(dev, fid, IRP_MJ_QUERY_VOLUME_INFORMATION, 0, prm, 32, &s2, &out, &ol))
		{
			ev("VOL\ttimeout");
			break;
		}
		const BYTE* b = out + 4;
		size_t bl = ol >= 4 ? rd32(out) : 0;
		if (bl > ol - 4)
			bl = 0;
		char hex[600];
		hexdump_str(b, bl > 290 ? 290 : bl, hex, sizeof(hex));
		switch (classes[i])
		{
			case 1:
				if (bl >= 17)
				{
					char* lab = utf16_to_utf8(b + 18 - 1, rd32(b + 12));
					ev("VOL\tclass=1\tstatus=0x%08x\tserial=0x%08x\tlabel=%s", s2, rd32(b + 8), lab);
					free(lab);
				}
				else
					ev("VOL\tclass=1\tstatus=0x%08x\traw=%s", s2, hex);
				break;
			case 3:
				if (bl >= 24)
					ev("VOL\tclass=3\tstatus=0x%08x\ttotal=%llu\tavail=%llu\tspc=%u\tbps=%u\ttotalGB=%.2f\tfreeGB=%.2f",
					   s2, (unsigned long long)rd64(b), (unsigned long long)rd64(b + 8),
					   rd32(b + 16), rd32(b + 20),
					   rd64(b) * (double)rd32(b + 16) * rd32(b + 20) / 1e9,
					   rd64(b + 8) * (double)rd32(b + 16) * rd32(b + 20) / 1e9);
				else
					ev("VOL\tclass=3\tstatus=0x%08x\traw=%s", s2, hex);
				break;
			case 5:
				if (bl >= 12)
				{
					char* fs = utf16_to_utf8(b + 12, rd32(b + 8));
					ev("VOL\tclass=5\tstatus=0x%08x\tflags=0x%x\tmaxname=%u\tfs=%s", s2, rd32(b),
					   rd32(b + 4), fs);
					free(fs);
				}
				else
					ev("VOL\tclass=5\tstatus=0x%08x\traw=%s", s2, hex);
				break;
			case 7:
				if (bl >= 32)
					ev("VOL\tclass=7\tstatus=0x%08x\ttotal=%llu\tcaller=%llu\tavail=%llu\tspc=%u\tbps=%u",
					   s2, (unsigned long long)rd64(b), (unsigned long long)rd64(b + 8),
					   (unsigned long long)rd64(b + 16), rd32(b + 24), rd32(b + 28));
				else
					ev("VOL\tclass=7\tstatus=0x%08x\traw=%s", s2, hex);
				break;
			default:
				ev("VOL\tclass=%u\tstatus=0x%08x\traw=%s", classes[i], s2, hex);
				break;
		}
		free(out);
	}
	do_close(dev, fid);
}

static void cmd_open(int argc, char** argv)
{
	/* open dev path access disp opts [attrs share alloc] */
	if (argc < 6)
	{
		ev("ERROR usage");
		return;
	}
	UINT32 fid = 0;
	BYTE info = 0;
	UINT32 st = do_create(num(argv[1]), argv[2], num(argv[3]), num(argv[4]), num(argv[5]),
	                      argc > 6 ? num(argv[6]) : 0x80, argc > 7 ? num(argv[7]) : SHARE_ALL,
	                      argc > 8 ? num64(argv[8]) : 0, &fid, &info);
	ev("OPEN\tstatus=0x%08x\tfid=%u\tinfo=%u", st, fid, info);
}

static void cmd_close(int argc, char** argv)
{
	ev("CLOSE\tstatus=0x%08x", do_close(num(argv[1]), num(argv[2])));
}

static void cmd_read(int argc, char** argv)
{
	/* read dev fid offset len */
	BYTE prm[32];
	read_params(prm, num(argv[4]), num64(argv[3]));
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	if (!irp(num(argv[1]), num(argv[2]), IRP_MJ_READ, 0, prm, 32, &st, &out, &ol))
	{
		ev("READ\ttimeout");
		return;
	}
	UINT32 l = ol >= 4 ? rd32(out) : 0;
	char hex[300];
	hexdump_str(out + 4, l > 128 ? 128 : l, hex, sizeof(hex));
	ev("READ\tstatus=0x%08x\tlen=%u\tdata=%s", st, l, hex);
	free(out);
}

static UINT32 write_at(UINT32 dev, UINT32 fid, UINT64 off, const BYTE* data, UINT32 n,
                       UINT32* written)
{
	BYTE* prm = malloc(32 + n);
	read_params(prm, n, off);
	memcpy(prm + 32, data, n);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	BOOL ok = irp(dev, fid, IRP_MJ_WRITE, 0, prm, 32 + n, &st, &out, &ol);
	free(prm);
	if (!ok)
		return 0xEEEEEEEE;
	*written = ol >= 4 ? rd32(out) : 0;
	free(out);
	return st;
}

static void cmd_write(int argc, char** argv)
{
	/* write dev fid offset hex */
	BYTE* d = NULL;
	size_t n = 0;
	if (!hex_decode(argv[4], &d, &n))
	{
		ev("ERROR hex");
		free(d);
		return;
	}
	UINT32 w = 0;
	UINT32 st = write_at(num(argv[1]), num(argv[2]), num64(argv[3]), d, (UINT32)n, &w);
	ev("WRITE\tstatus=0x%08x\twritten=%u", st, w);
	free(d);
}

static void cmd_qinfo(int argc, char** argv)
{
	BYTE prm[32] = { 0 };
	UINT32 cls = num(argv[3]);
	memcpy(prm, &cls, 4);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	if (!irp(num(argv[1]), num(argv[2]), IRP_MJ_QUERY_INFORMATION, 0, prm, 32, &st, &out, &ol))
	{
		ev("QINFO\ttimeout");
		return;
	}
	char hex[600];
	hexdump_str(out, ol > 290 ? 290 : ol, hex, sizeof(hex));
	ev("QINFO\tstatus=0x%08x\traw=%s", st, hex);
	free(out);
}

static UINT32 set_info(UINT32 dev, UINT32 fid, UINT32 cls, const BYTE* buf, UINT32 n)
{
	BYTE* prm = calloc(1, 32 + n);
	memcpy(prm, &cls, 4);
	memcpy(prm + 4, &n, 4);
	memcpy(prm + 32, buf, n);
	UINT32 st = 0;
	BOOL ok = irp(dev, fid, IRP_MJ_SET_INFORMATION, 0, prm, 32 + n, &st, NULL, NULL);
	free(prm);
	return ok ? st : 0xEEEEEEEE;
}

static void cmd_setinfo(int argc, char** argv)
{
	BYTE* d = NULL;
	size_t n = 0;
	hex_decode(argc > 4 ? argv[4] : "", &d, &n);
	ev("SETINFO\tstatus=0x%08x", set_info(num(argv[1]), num(argv[2]), num(argv[3]), d, (UINT32)n));
	free(d);
}

static void cmd_rename(int argc, char** argv)
{
	/* rename dev fid newpath replace */
	size_t pb = 0;
	WCHAR* w = path_w(argv[3], &pb);
	pb -= 2; /* Windows sends the name without NUL; FileNameLength excludes it */
	BYTE* buf = calloc(1, 6 + pb);
	buf[0] = argc > 4 ? (BYTE)num(argv[4]) : 0;
	UINT32 l = (UINT32)pb;
	memcpy(buf + 2, &l, 4);
	memcpy(buf + 6, w, pb);
	free(w);
	ev("RENAME\tstatus=0x%08x",
	   set_info(num(argv[1]), num(argv[2]), 10 /*FileRenameInformation*/, buf, (UINT32)(6 + pb)));
	free(buf);
}

static void cmd_qdir(int argc, char** argv)
{
	/* qdir dev fid class initial pattern */
	BYTE* b = NULL;
	size_t bl = 0;
	UINT32 cls = num(argv[3]);
	UINT32 st = do_qdir(num(argv[1]), num(argv[2]), cls, num(argv[4]) != 0,
	                    argc > 5 ? argv[5] : NULL, &b, &bl);
	ev("QDIR\tstatus=0x%08x\tlen=%zu", st, bl);
	if (st == 0)
		print_entry(cls, b, bl, FALSE);
	free(b);
}

static void cmd_ioctl(int argc, char** argv)
{
	BYTE prm[32] = { 0 };
	UINT32 outlen = 1024, inlen = 0, code = num(argv[3]);
	memcpy(prm, &outlen, 4);
	memcpy(prm + 4, &inlen, 4);
	memcpy(prm + 8, &code, 4);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	if (!irp(num(argv[1]), num(argv[2]), IRP_MJ_DEVICE_CONTROL, 0, prm, 32, &st, &out, &ol))
	{
		ev("IOCTL\ttimeout");
		return;
	}
	char hex[300];
	hexdump_str(out, ol > 128 ? 128 : ol, hex, sizeof(hex));
	ev("IOCTL\tstatus=0x%08x\traw=%s", st, hex);
	free(out);
}

static void cmd_notify(int argc, char** argv)
{
	/* notify dev fid watchtree filter timeout_ms */
	BYTE prm[32] = { 0 };
	prm[0] = (BYTE)num(argv[3]);
	UINT32 filter = num(argv[4]);
	memcpy(prm + 1, &filter, 4);
	int slot = irp_send(num(argv[1]), num(argv[2]), IRP_MJ_DIRECTORY_CONTROL,
	                    IRP_MN_NOTIFY_CHANGE_DIRECTORY, prm, 32);
	if (slot < 0)
	{
		ev("NOTIFY\tsend-failed");
		return;
	}
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	if (!irp_wait(slot, (int)num(argv[5]), &st, &out, &ol))
	{
		ev("NOTIFY\tpending-after-timeout");
		return;
	}
	char hex[600];
	hexdump_str(out, ol > 290 ? 290 : ol, hex, sizeof(hex));
	ev("NOTIFY\tstatus=0x%08x\traw=%s", st, hex);
	free(out);
}

/* put dev remotepath localfile chunk depth : upload */
static void cmd_put(int argc, char** argv)
{
	UINT32 dev = num(argv[1]);
	const char* rpath = argv[2];
	FILE* f = fopen(argv[3], "rb");
	UINT32 chunk = argc > 4 ? num(argv[4]) : 65536;
	int depth = argc > 5 ? atoi(argv[5]) : 1;
	if (depth < 1)
		depth = 1;
	if (depth > 64)
		depth = 64;
	if (!f)
	{
		ev("PUT\tlocal-open-failed");
		return;
	}
	UINT32 fid = 0;
	double t0 = now_s();
	UINT32 st = do_create(dev, rpath, ACC_WRITE, FILE_OVERWRITE_IF, FILE_NON_DIRECTORY_FILE, 0x80,
	                      0, 0, &fid, NULL);
	if (st)
	{
		ev("PUT\topen=0x%08x", st);
		fclose(f);
		return;
	}
	UINT64 off = 0, total = 0;
	int slots[64];
	UINT32 lens[64];
	int inflight = 0, head = 0;
	BYTE* data = malloc(chunk);
	BYTE* prm = malloc(32 + chunk);
	UINT32 err = 0;
	BOOL eof = FALSE;
	while (!err && (!eof || inflight > 0))
	{
		while (!eof && inflight < depth)
		{
			size_t n = fread(data, 1, chunk, f);
			if (n == 0)
			{
				eof = TRUE;
				break;
			}
			read_params(prm, (UINT32)n, off);
			memcpy(prm + 32, data, n);
			int idx = (head + inflight) % 64;
			slots[idx] = irp_send(dev, fid, IRP_MJ_WRITE, 0, prm, 32 + n);
			lens[idx] = (UINT32)n;
			if (slots[idx] < 0)
			{
				err = 0xDDDDDDDD;
				break;
			}
			inflight++;
			off += n;
		}
		if (inflight == 0)
			break;
		UINT32 s2 = 0;
		BYTE* out = NULL;
		size_t ol = 0;
		if (!irp_wait(slots[head], g_irp_timeout_ms, &s2, &out, &ol))
		{
			err = 0xEEEEEEEE;
			break;
		}
		UINT32 w = ol >= 4 ? rd32(out) : 0;
		free(out);
		if (s2 || w != lens[head])
			err = s2 ? s2 : 0xCCCCCCCC;
		total += w;
		head = (head + 1) % 64;
		inflight--;
	}
	free(data);
	free(prm);
	fclose(f);
	UINT32 cst = do_close(dev, fid);
	double dt = now_s() - t0;
	ev("PUT\tstatus=0x%08x\tbytes=%llu\tsecs=%.3f\tMBps=%.1f\tclose=0x%08x", err,
	   (unsigned long long)total, dt, total / 1e6 / dt, cst);
}

/* get dev remotepath localfile chunk depth : download */
static void cmd_get(int argc, char** argv)
{
	UINT32 dev = num(argv[1]);
	UINT32 chunk = argc > 4 ? num(argv[4]) : 65536;
	int depth = argc > 5 ? atoi(argv[5]) : 1;
	if (depth < 1)
		depth = 1;
	if (depth > 64)
		depth = 64;
	FILE* f = strcmp(argv[3], "-") ? fopen(argv[3], "wb") : NULL;
	UINT32 fid = 0;
	double t0 = now_s();
	UINT32 st = do_create(dev, argv[2], ACC_READ, FILE_OPEN, FILE_NON_DIRECTORY_FILE, 0x80,
	                      SHARE_ALL, 0, &fid, NULL);
	if (st)
	{
		ev("GET\topen=0x%08x", st);
		if (f)
			fclose(f);
		return;
	}
	UINT64 next = 0, total = 0;
	int slots[64];
	int inflight = 0, head = 0;
	UINT32 err = 0;
	BOOL eof = FALSE;
	while (!err && (!eof || inflight > 0))
	{
		while (!eof && inflight < depth)
		{
			BYTE prm[32];
			read_params(prm, chunk, next);
			int idx = (head + inflight) % 64;
			slots[idx] = irp_send(dev, fid, IRP_MJ_READ, 0, prm, 32);
			if (slots[idx] < 0)
			{
				err = 0xDDDDDDDD;
				break;
			}
			inflight++;
			next += chunk;
		}
		if (inflight == 0)
			break;
		UINT32 s2 = 0;
		BYTE* out = NULL;
		size_t ol = 0;
		if (!irp_wait(slots[head], g_irp_timeout_ms, &s2, &out, &ol))
		{
			err = 0xEEEEEEEE;
			break;
		}
		UINT32 l = ol >= 4 ? rd32(out) : 0;
		if (s2)
			err = s2;
		else
		{
			if (f && l)
				fwrite(out + 4, 1, l, f);
			total += l;
			if (l < chunk)
				eof = TRUE;
		}
		free(out);
		head = (head + 1) % 64;
		inflight--;
	}
	if (f)
		fclose(f);
	UINT32 cst = do_close(dev, fid);
	double dt = now_s() - t0;
	ev("GET\tstatus=0x%08x\tbytes=%llu\tsecs=%.3f\tMBps=%.1f\tclose=0x%08x", err,
	   (unsigned long long)total, dt, total / 1e6 / dt, cst);
}


/* ioctlx dev fid code inhex outlen : device control with an input buffer, timed */
static void cmd_ioctlx(int argc, char** argv)
{
	BYTE* in = NULL;
	size_t inlen = 0;
	if (!hex_decode(argc > 4 ? argv[4] : "", &in, &inlen))
	{
		ev("IOCTLX\tbad-hex");
		free(in);
		return;
	}
	UINT32 outlen = argc > 5 ? num(argv[5]) : 2048, il = (UINT32)inlen, code = num(argv[3]);
	BYTE* prm = calloc(1, 32 + inlen);
	memcpy(prm, &outlen, 4);
	memcpy(prm + 4, &il, 4);
	memcpy(prm + 8, &code, 4);
	if (inlen)
		memcpy(prm + 32, in, inlen);
	free(in);
	UINT32 st = 0;
	BYTE* out = NULL;
	size_t ol = 0;
	double t0 = now_s();
	BOOL ok = irp(num(argv[1]), num(argv[2]), IRP_MJ_DEVICE_CONTROL, 0, prm, 32 + inlen, &st, &out, &ol);
	free(prm);
	if (!ok)
	{
		ev("IOCTLX\ttimeout");
		return;
	}
	char hex[1200];
	hexdump_str(out, ol > 590 ? 590 : ol, hex, sizeof(hex));
	ev("IOCTLX\tstatus=0x%08x\tms=%.1f\traw=%s", st, (now_s() - t0) * 1000, hex);
	free(out);
}

static void cmd_devices(void)
{
	pthread_mutex_lock(&g_lock);
	int n = g_ndev;
	Device copy[MAX_DEVICES];
	memcpy(copy, g_dev, sizeof(Device) * (size_t)n);
	pthread_mutex_unlock(&g_lock);
	for (int i = 0; i < n; i++)
		if (!copy[i].removed)
			print_device(&copy[i], "DEVICE");
	ev("DEVICES-END\tcount=%d", n);
}

static void cmd_wait_devices(int argc, char** argv)
{
	/* waitdev N timeout_ms : wait until N devices announced */
	int want = atoi(argv[1]);
	int tmo = argc > 2 ? atoi(argv[2]) : 20000;
	double end = now_s() + tmo / 1000.0;
	while (now_s() < end)
	{
		pthread_mutex_lock(&g_lock);
		int n = 0;
		for (int i = 0; i < g_ndev; i++)
			if (!g_dev[i].removed)
				n++;
		pthread_mutex_unlock(&g_lock);
		if (n >= want)
		{
			ev("WAITDEV\tok\t%d", n);
			return;
		}
		usleep(50000);
	}
	ev("WAITDEV\ttimeout");
}

static void cmd_disconnect(void)
{
	pthread_mutex_lock(&g_lock);
	if (g_cur)
		SetEvent(g_cur->stopEvent);
	pthread_mutex_unlock(&g_lock);
	ev("DISCONNECT-REQUESTED");
}

static void run_command(char* line);
static void cmd_play(int argc, char** argv);
static void cmd_snd_close(void);
static void cmd_audin_stats(void);

typedef struct
{
	char* line;
} ParArg;

static void* par_thread(void* a)
{
	ParArg* p = a;
	run_command(p->line);
	free(p->line);
	free(p);
	return NULL;
}

static void run_command(char* line)
{
	char* argv[16] = { 0 };
	char* copy = _strdup(line);
	int argc = split_tabs(copy, argv, 16);
	const char* c = argv[0];
	if (!strcmp(c, "devices"))
		cmd_devices();
	else if (!strcmp(c, "waitdev"))
		cmd_wait_devices(argc, argv);
	else if (!strcmp(c, "ls") && argc >= 3)
		cmd_ls(argc, argv);
	else if (!strcmp(c, "stat") && argc >= 3)
		cmd_stat(argc, argv);
	else if (!strcmp(c, "vol") && argc >= 2)
		cmd_vol(argc, argv);
	else if (!strcmp(c, "open"))
		cmd_open(argc, argv);
	else if (!strcmp(c, "close") && argc >= 3)
		cmd_close(argc, argv);
	else if (!strcmp(c, "read") && argc >= 5)
		cmd_read(argc, argv);
	else if (!strcmp(c, "write") && argc >= 5)
		cmd_write(argc, argv);
	else if (!strcmp(c, "qinfo") && argc >= 4)
		cmd_qinfo(argc, argv);
	else if (!strcmp(c, "setinfo") && argc >= 4)
		cmd_setinfo(argc, argv);
	else if (!strcmp(c, "rename") && argc >= 4)
		cmd_rename(argc, argv);
	else if (!strcmp(c, "qdir") && argc >= 5)
		cmd_qdir(argc, argv);
	else if (!strcmp(c, "ioctlx") && argc >= 4)
		cmd_ioctlx(argc, argv);
	else if (!strcmp(c, "ioctl") && argc >= 4)
		cmd_ioctl(argc, argv);
	else if (!strcmp(c, "notify") && argc >= 6)
		cmd_notify(argc, argv);
	else if (!strcmp(c, "put") && argc >= 4)
		cmd_put(argc, argv);
	else if (!strcmp(c, "get") && argc >= 4)
		cmd_get(argc, argv);
	else if (!strcmp(c, "timeout") && argc >= 2)
		g_irp_timeout_ms = atoi(argv[1]);
	else if (!strcmp(c, "sleep") && argc >= 2)
		usleep((useconds_t)atoi(argv[1]) * 1000);
	else if (!strcmp(c, "echo"))
		ev("ECHO\t%s", argc > 1 ? argv[1] : "");
	else if (!strcmp(c, "play") && argc >= 2)
		cmd_play(argc, argv);
	else if (!strcmp(c, "sndclose"))
		cmd_snd_close();
	else if (!strcmp(c, "audinstats"))
		cmd_audin_stats();
	else if (!strcmp(c, "disconnect"))
		cmd_disconnect();
	else if (!strcmp(c, "par") && argc >= 3)
	{
		/* par N <command with tabs> */
		int n = atoi(argv[1]);
		const char* rest = strchr(line, '\t');
		rest = rest ? strchr(rest + 1, '\t') : NULL;
		pthread_t th[256];
		if (n > 256)
			n = 256;
		double t0 = now_s();
		for (int i = 0; i < n && rest; i++)
		{
			ParArg* a = malloc(sizeof(*a));
			a->line = _strdup(rest + 1);
			/* every %d in the command is replaced by the index */
			char buf[4096];
			size_t o = 0;
			for (const char* q = a->line; *q && o < sizeof(buf) - 16; q++)
			{
				if (q[0] == '%' && q[1] == 'd')
				{
					o += (size_t)snprintf(buf + o, sizeof(buf) - o, "%d", i);
					q++;
				}
				else
					buf[o++] = *q;
			}
			buf[o] = 0;
			free(a->line);
			a->line = _strdup(buf);
			pthread_create(&th[i], NULL, par_thread, a);
		}
		for (int i = 0; i < n && rest; i++)
			pthread_join(th[i], NULL);
		ev("PAR-END\tn=%d\tsecs=%.3f", n, now_s() - t0);
	}
	else
		ev("ERROR unknown-command\t%s", c);
	free(copy);
}

static void* stdin_thread(void* arg)
{
	WINPR_UNUSED(arg);
	char* line = NULL;
	size_t cap = 0;
	ssize_t n;
	while ((n = getline(&line, &cap, stdin)) > 0)
	{
		while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r'))
			line[--n] = 0;
		if (n == 0 || line[0] == '#')
			continue;
		if (!strcmp(line, "quit"))
			break;
		run_command(line);
		ev("DONE");
	}
	free(line);
	(void)SetEvent(g_quitEvent);
	return NULL;
}

/* ------------------------------------------------------------------------- */
/* minimal graphics + peer (from clip-server)                                */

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
	if (!rfx || w == 0 || h == 0 || w > 8192 || h > 8192)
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
	RFX_RECT r = { .x = 0, .y = 0, .width = (UINT16)w, .height = (UINT16)h };
	if (!rfx_context_reset(ctx->rfx, w, h))
		goto out;
	rfx_context_set_pixel_format(ctx->rfx, fmt);
	if (!rfx_compose_message(ctx->rfx, s, &r, 1, rgb, w, h, 3 * w))
		goto out;
	cmd.bmp.codecID = (UINT16)freerdp_settings_get_uint32(settings, FreeRDP_RemoteFxCodecId);
	cmd.cmdType = CMDTYPE_STREAM_SURFACE_BITS;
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
		update->SurfaceFrameMarker(update->context, &fm);
	}
	update->SurfaceBits(update->context, &cmd);
	{
		SURFACE_FRAME_MARKER fm = { .frameAction = SURFACECMD_FRAMEACTION_END,
			                        .frameId = ctx->frame_id++ };
		update->SurfaceFrameMarker(update->context, &fm);
	}
out:
	free(rgb);
}


/* ------------------------------------------------------------------------- */
/* audio output (rdpsnd), audio input (audin), camera enumeration (rdpecam)   */

static double g_t0 = 0;
static volatile int g_snd_selected = -1;
static volatile UINT64 g_audin_bytes = 0;
static volatile UINT32 g_audin_packets = 0;

static const char* fmt_str(const AUDIO_FORMAT* f, char* buf, size_t n)
{
	snprintf(buf, n, "%s/%uch/%uHz/%ubit", audio_format_get_tag_string(f->wFormatTag), f->nChannels,
	         f->nSamplesPerSec, f->wBitsPerSample);
	return buf;
}

static void snd_activated(RdpsndServerContext* context)
{
	char b[128];
	rdpsnd_server_context_lock(context);
	ev("SND-ACTIVATED\tclientVersion=%u\tnum_client_formats=%u\tvolume=0x%08x\tflags=0x%x\tquality=%u",
	   context->clientVersion, context->num_client_formats, context->initialVolume,
	   context->capsFlags, context->qualityMode);
	for (UINT16 i = 0; i < context->num_client_formats; i++)
		ev("SND-CLIENT-FORMAT\t%u\t%s", i, fmt_str(&context->client_formats[i], b, sizeof(b)));
	int sel = -1;
	for (UINT16 i = 0; i < context->num_client_formats && sel < 0; i++)
	{
		const AUDIO_FORMAT* f = &context->client_formats[i];
		if (f->wFormatTag == WAVE_FORMAT_PCM && f->nChannels == 2 && f->nSamplesPerSec == 44100 &&
		    f->wBitsPerSample == 16)
			sel = i;
	}
	if (sel >= 0)
	{
		UINT rc = context->SelectFormat(context, (UINT16)sel);
		ev("SND-SELECT\t%d\trc=%u", sel, rc);
		if (rc == 0)
			g_snd_selected = sel;
	}
	else
		ev("SND-SELECT\tnone");
	rdpsnd_server_context_unlock(context);
}

static UINT snd_confirm(RdpsndServerContext* context, BYTE block, UINT16 ts)
{
	WINPR_UNUSED(context);
	ev("SND-CONFIRM\tblock=%u\twTimeStamp=%u\tnow_ms=%u", block, ts,
	   (unsigned)((UINT64)(now_s() * 1000) & 0xFFFF));
	return CHANNEL_RC_OK;
}

static AUDIO_FORMAT g_snd_formats[4];

static BOOL snd_init(PeerCtx* ctx)
{
	if (!WTSVirtualChannelManagerIsChannelJoined(ctx->vcm, RDPSND_CHANNEL_NAME))
	{
		ev("SND\tno-rdpsnd-static-channel");
		return TRUE;
	}
	RdpsndServerContext* snd = rdpsnd_server_context_new(ctx->vcm);
	if (!snd)
		return FALSE;
	snd->rdpcontext = &ctx->_p;
	snd->data = ctx;
	/* Windows-like list (AAC, ADPCM, ..., PCM), as FreeRDP's sample server offers */
	{
		/* Windows-like offer: compressed formats first, PCM variants last */
		const AUDIO_FORMAT offer[] = {
			{ WAVE_FORMAT_AAC_MS, 2, 44100, 24000, 4, 16, 0, NULL },
			{ 0x704F /* OPUS */, 2, 48000, 16000, 4, 16, 0, NULL },
			{ WAVE_FORMAT_ADPCM, 2, 44100, 44359, 2048, 4, 0, NULL },
			{ WAVE_FORMAT_DVI_ADPCM, 2, 44100, 44251, 2048, 4, 0, NULL },
			{ WAVE_FORMAT_ALAW, 2, 22050, 44100, 2, 8, 0, NULL },
			{ WAVE_FORMAT_GSM610, 1, 44100, 8957, 65, 0, 0, NULL },
			{ WAVE_FORMAT_PCM, 2, 48000, 192000, 4, 16, 0, NULL },
			{ WAVE_FORMAT_PCM, 2, 44100, 176400, 4, 16, 0, NULL },
			{ WAVE_FORMAT_PCM, 1, 44100, 88200, 2, 16, 0, NULL },
			{ WAVE_FORMAT_PCM, 2, 22050, 88200, 4, 16, 0, NULL },
			{ WAVE_FORMAT_PCM, 2, 44100, 88200, 2, 8, 0, NULL },
		};
		snd->server_formats = audio_formats_new(ARRAYSIZE(offer));
		for (size_t i = 0; i < ARRAYSIZE(offer); i++)
			(void)audio_format_copy(&offer[i], &snd->server_formats[i]);
		snd->num_server_formats = ARRAYSIZE(offer);
	}
	snd->src_format = NULL;
	for (size_t i = 0; i < snd->num_server_formats; i++)
		if (snd->server_formats[i].wFormatTag == WAVE_FORMAT_PCM &&
		    snd->server_formats[i].nChannels == 2 && snd->server_formats[i].nSamplesPerSec == 44100)
			snd->src_format = &snd->server_formats[i];
	if (!snd->src_format && snd->num_server_formats)
		snd->src_format = &snd->server_formats[0];
	snd->latency = 50;
	snd->Activated = snd_activated;
	snd->ConfirmBlock = snd_confirm;
	if (snd->Initialize(snd, TRUE) != CHANNEL_RC_OK)
	{
		ev("SND\tinitialize-failed");
		rdpsnd_server_context_free(snd);
		return FALSE;
	}
	ctx->snd = snd;
	ev("SND\tinitialized\tserver_formats=%zu", snd->num_server_formats);
	return TRUE;
}

/* play ms amplitude(0..327 max) : 44.1 kHz stereo s16, 440 Hz; amplitude 0 = silence */
static void cmd_play(int argc, char** argv)
{
	pthread_mutex_lock(&g_lock);
	PeerCtx* ctx = g_cur;
	pthread_mutex_unlock(&g_lock);
	if (!ctx || !ctx->snd || g_snd_selected < 0)
	{
		ev("PLAY\tnot-ready");
		return;
	}
	int ms = atoi(argv[1]);
	if (ms > 300)
		ms = 300;
	int amp = argc > 2 ? atoi(argv[2]) : 0;
	if (amp > 327)
		amp = 327; /* <= 1 % of full scale */
	const size_t frames_total = (size_t)(44100 * ms / 1000);
	const size_t chunk = 4410; /* 100 ms blocks */
	INT16* buf = calloc(chunk * 2, sizeof(INT16));
	size_t sent = 0;
	UINT rc = 0;
	int blocks = 0;
	while (sent < frames_total && rc == 0)
	{
		size_t n = frames_total - sent < chunk ? frames_total - sent : chunk;
		for (size_t i = 0; i < n; i++)
		{
			INT16 v = (INT16)(amp * sin(2 * M_PI * 440.0 * (double)(sent + i) / 44100.0));
			buf[2 * i] = v;
			buf[2 * i + 1] = v;
		}
		rdpsnd_server_context_lock(ctx->snd);
		rc = ctx->snd->SendSamples(ctx->snd, buf, n,
		                           (UINT16)((UINT64)(now_s() * 1000) & 0xFFFF));
		rdpsnd_server_context_unlock(ctx->snd);
		sent += n;
		blocks++;
	}
	free(buf);
	ev("PLAY\tframes=%zu\tamp=%d\tsendcalls=%d\trc=%u", sent, amp, blocks, rc);
}

static void cmd_snd_close(void)
{
	pthread_mutex_lock(&g_lock);
	PeerCtx* ctx = g_cur;
	pthread_mutex_unlock(&g_lock);
	if (ctx && ctx->snd)
	{
		rdpsnd_server_context_lock(ctx->snd);
		UINT rc = ctx->snd->Close(ctx->snd);
		rdpsnd_server_context_unlock(ctx->snd);
		ev("SND-CLOSE\trc=%u", rc);
	}
}

/* audin */
static psAudinServerFormats g_audin_default_formats = NULL;
static psAudinServerOpenReply g_audin_default_openreply = NULL;

static UINT audin_rx_version(audin_server_context* c, const SNDIN_VERSION* v)
{
	ev("AUDIN-VERSION\t%u", v->Version);
	/* default behaviour: send our formats */
	SNDIN_FORMATS f = { 0 };
	size_t n = 0;
	AUDIO_FORMAT* list = NULL;
	n = server_audin_get_formats(&list);
	f.NumFormats = (UINT32)n;
	f.SoundFormats = list;
	UINT rc = c->SendFormats(c, &f);
	audio_formats_free(list, n);
	return rc;
}

static UINT audin_rx_formats(audin_server_context* c, const SNDIN_FORMATS* f)
{
	char b[128];
	ev("AUDIN-CLIENT-FORMATS\tcount=%u", f->NumFormats);
	for (UINT32 i = 0; i < f->NumFormats; i++)
		ev("AUDIN-CLIENT-FORMAT\t%u\t%s", i, fmt_str(&f->SoundFormats[i], b, sizeof(b)));
	return g_audin_default_formats ? g_audin_default_formats(c, f) : CHANNEL_RC_OK;
}

static UINT audin_rx_openreply(audin_server_context* c, const SNDIN_OPEN_REPLY* r)
{
	ev("AUDIN-OPEN-REPLY\tresult=0x%08x", r->Result);
	return g_audin_default_openreply ? g_audin_default_openreply(c, r) : CHANNEL_RC_OK;
}

static UINT audin_rx_data(audin_server_context* c, const SNDIN_DATA* d)
{
	WINPR_UNUSED(c);
	/* privacy: count only, the samples are discarded */
	g_audin_packets++;
	g_audin_bytes += Stream_GetRemainingLength(d->Data);
	return CHANNEL_RC_OK;
}

static UINT audin_rx_fc(audin_server_context* c, const SNDIN_FORMATCHANGE* fc)
{
	ev("AUDIN-FORMAT-CHANGE\t%u", fc->NewFormat);
	return CHANNEL_RC_OK;
}

/* camera enumerator */
static UINT cam_rx_version(CamDevEnumServerContext* c, const CAM_SELECT_VERSION_REQUEST* r)
{
	ev("CAM-SELECT-VERSION-REQUEST\tversion=%u", r->Header.Version);
	CAM_SELECT_VERSION_RESPONSE resp = { 0 };
	resp.Header.Version = r->Header.Version;
	resp.Header.MessageId = CAM_MSG_ID_SelectVersionResponse;
	return c->SelectVersionResponse(c, &resp);
}

static UINT cam_rx_added(CamDevEnumServerContext* c, const CAM_DEVICE_ADDED_NOTIFICATION* n)
{
	WINPR_UNUSED(c);
	char* name = n->DeviceName ? ConvertWCharToUtf8Alloc(n->DeviceName, NULL) : NULL;
	ev("CAM-DEVICE-ADDED\tname=%s\tchannel=%s", name ? name : "?",
	   n->VirtualChannelName ? n->VirtualChannelName : "?");
	free(name);
	return CHANNEL_RC_OK;
}

static UINT cam_rx_removed(CamDevEnumServerContext* c, const CAM_DEVICE_REMOVED_NOTIFICATION* n)
{
	WINPR_UNUSED(c);
	ev("CAM-DEVICE-REMOVED\tchannel=%s", n->VirtualChannelName ? n->VirtualChannelName : "?");
	return CHANNEL_RC_OK;
}

static void dvc_ready(PeerCtx* ctx)
{
	if (getenv("AV_AUDIN"))
	{
		audin_server_context* a = audin_server_context_new(ctx->vcm);
		if (a)
		{
			a->rdpcontext = &ctx->_p;
			if (!audin_server_set_formats(a, -1, NULL))
				ev("AUDIN\tset-formats-failed");
			g_audin_default_formats = a->ReceiveFormats;
			g_audin_default_openreply = a->OpenReply;
			a->ReceiveVersion = audin_rx_version;
			a->ReceiveFormats = audin_rx_formats;
			a->OpenReply = audin_rx_openreply;
			a->Data = audin_rx_data;
			a->ReceiveFormatChange = audin_rx_fc;
			BOOL ok = a->Open(a);
			ev("AUDIN\topen=%d", ok);
			ctx->audin = a;
		}
	}
	if (getenv("AV_CAM"))
	{
		CamDevEnumServerContext* c = cam_dev_enum_server_context_new(ctx->vcm);
		if (c)
		{
			c->rdpcontext = &ctx->_p;
			c->SelectVersionRequest = cam_rx_version;
			c->DeviceAddedNotification = cam_rx_added;
			c->DeviceRemovedNotification = cam_rx_removed;
			UINT rc = c->Initialize(c, FALSE);
			UINT rc2 = rc ? rc : c->Open(c);
			ev("CAM\tinit=%u\topen=%u", rc, rc2);
			ctx->cam = c;
		}
	}
}

static void cmd_audin_stats(void)
{
	ev("AUDIN-STATS\tpackets=%u\tbytes=%llu", g_audin_packets, (unsigned long long)g_audin_bytes);
}

static void peer_context_free(freerdp_peer* client, rdpContext* c)
{
	PeerCtx* ctx = (PeerCtx*)c;
	WINPR_UNUSED(client);
	if (!ctx)
		return;
	if (ctx->snd)
	{
		ctx->snd->Stop(ctx->snd);
		rdpsnd_server_context_free(ctx->snd);
		ctx->snd = NULL;
	}
	if (ctx->audin)
	{
		(void)ctx->audin->Close(ctx->audin);
		audin_server_context_free(ctx->audin);
		ctx->audin = NULL;
	}
	if (ctx->cam)
	{
		(void)ctx->cam->Close(ctx->cam);
		cam_dev_enum_server_context_free(ctx->cam);
		ctx->cam = NULL;
	}
	if (ctx->rdpdrThread)
	{
		SetEvent(ctx->stopEvent);
		WaitForSingleObject(ctx->rdpdrThread, INFINITE);
		CloseHandle(ctx->rdpdrThread);
		ctx->rdpdrThread = NULL;
	}
	if (ctx->chan)
		WTSVirtualChannelClose(ctx->chan);
	ctx->chan = NULL;
	Stream_Free(ctx->s, TRUE);
	rfx_context_free(ctx->rfx);
	nsc_context_free(ctx->nsc);
	if (ctx->stopEvent)
		(void)CloseHandle(ctx->stopEvent);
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
	ev("CONNECTED");
	ev("CLIENT-INFO\tAudioPlayback=%d\tRemoteConsoleAudio=%d\tAudioCapture=%d\tDeviceRedirection=%d",
	   freerdp_settings_get_bool(client->context->settings, FreeRDP_AudioPlayback),
	   freerdp_settings_get_bool(client->context->settings, FreeRDP_RemoteConsoleAudio),
	   freerdp_settings_get_bool(client->context->settings, FreeRDP_AudioCapture),
	   freerdp_settings_get_bool(client->context->settings, FreeRDP_DeviceRedirection));
	snd_init(ctx);
	if (!WTSVirtualChannelManagerIsChannelJoined(ctx->vcm, RDPDR_SVC_CHANNEL_NAME))
	{
		ev("ERROR no-rdpdr-channel");
		return TRUE;
	}
	pthread_mutex_lock(&g_lock);
	for (int i = 0; i < g_ndev; i++)
		free(g_dev[i].data);
	g_ndev = 0;
	g_ready = FALSE;
	g_cur = ctx;
	g_gen++;
	ctx->connected = TRUE;
	pthread_mutex_unlock(&g_lock);
	{
		DWORD* sid = NULL;
		DWORD br = 0;
		DWORD sessionId = 0;
		if (WTSQuerySessionInformationA(ctx->vcm, WTS_CURRENT_SESSION, WTSSessionId,
		                                (LPSTR*)&sid, &br) && sid)
		{
			sessionId = *sid;
			WTSFreeMemory(sid);
		}
		ctx->chan = WTSVirtualChannelOpenEx(sessionId, RDPDR_SVC_CHANNEL_NAME, 0);
	}
	if (!ctx->chan)
	{
		ev("ERROR rdpdr-open-failed");
		return TRUE;
	}
	ctx->rdpdrThread = CreateThread(NULL, 0, rdpdr_thread, ctx, 0, NULL);
	return TRUE;
}

static BOOL peer_activate(freerdp_peer* client)
{
	((PeerCtx*)client->context)->activated = TRUE;
	draw_blank(client);
	return TRUE;
}

static BOOL in_sync(rdpInput* i, UINT32 f)
{
	return TRUE;
}
static BOOL in_kbd(rdpInput* i, UINT16 f, UINT8 c)
{
	return TRUE;
}
static BOOL in_ukbd(rdpInput* i, UINT16 f, UINT16 c)
{
	return TRUE;
}
static BOOL in_mouse(rdpInput* i, UINT16 f, UINT16 x, UINT16 y)
{
	return TRUE;
}
static BOOL in_relmouse(rdpInput* i, UINT16 f, INT16 x, INT16 y)
{
	return TRUE;
}
static BOOL up_refresh(rdpContext* c, BYTE n, const RECTANGLE_16* a)
{
	return TRUE;
}
static BOOL up_suppress(rdpContext* c, BYTE allow, const RECTANGLE_16* a)
{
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
		freerdp_peer_free(client);
		return 0;
	}
	ctx = (PeerCtx*)client->context;
	rdpSettings* settings = client->context->settings;
	{
		rdpPrivateKey* key = freerdp_key_new_from_file_enc(info->key, NULL);
		if (!key || !freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerRsaKey, key, 1))
			goto fail;
		rdpCertificate* cert = freerdp_certificate_new_from_file(info->cert);
		if (!cert ||
		    !freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerCertificate, cert, 1))
			goto fail;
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
			(void)WTSVirtualChannelManagerCheckFileDescriptor(ctx->vcm);
			freerdp_set_error_info(client->context->rdp, ERRINFO_LOGOFF_BY_USER);
			client->Close(client);
			break;
		}
		if (client->CheckFileDescriptor(client) != TRUE)
			break;
		{
			static int lastState = -1;
			const BOOL joined = WTSVirtualChannelManagerIsChannelJoined(ctx->vcm, DRDYNVC_SVC_CHANNEL_NAME);
			const int stt = joined ? (int)WTSVirtualChannelManagerGetDrdynvcState(ctx->vcm) : -2;
			if (stt != lastState)
			{
				ev("DRDYNVC-STATE\t%d", stt);
				lastState = stt;
			}
		}
		if (!ctx->dvcReadyHandled && WTSVirtualChannelManagerIsChannelJoined(ctx->vcm, DRDYNVC_SVC_CHANNEL_NAME) &&
		    WTSVirtualChannelManagerGetDrdynvcState(ctx->vcm) == DRDYNVC_STATE_READY)
		{
			ctx->dvcReadyHandled = TRUE;
			ev("DRDYNVC-READY");
			dvc_ready(ctx);
		}
		if (ctx->cam)
			(void)ctx->cam->Poll(ctx->cam);
		/* drdynvc is opened only after activation (as the shadow server does): a caps request
		 * sent earlier is not answered by the client */
		if (WTSVirtualChannelManagerCheckFileDescriptorEx(ctx->vcm, ctx->activated) != TRUE)
			break;
	}
	client->Disconnect(client);
fail:
	if (registered)
		session_register(ctx, FALSE);
	{
		const BOOL was = ctx && ctx->connected;
		freerdp_peer_context_free(client);
		freerdp_peer_free(client);
		if (was)
			ev("DISCONNECTED");
	}
	return 0;
}

static BOOL peer_accepted(freerdp_listener* instance, freerdp_peer* client)
{
	client->ContextExtra = instance->info;
	HANDLE t = CreateThread(NULL, 0, peer_mainloop, client, 0, NULL);
	if (!t)
		return FALSE;
	(void)CloseHandle(t);
	return TRUE;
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
		{
			(void)fprintf(stderr, "Usage: %s --port N --cert C --key K\n", argv[0]);
			return 2;
		}
	}
	if (port < 34600 || port > 65535 || !info.cert || !info.key)
	{
		(void)fprintf(stderr, "port must be >= 34600\n");
		return 2;
	}
	{
		wLog* root = WLog_GetRoot();
		wLogAppender* a = WLog_GetLogAppender(root);
		if (a)
			(void)WLog_ConfigureAppender(a, "outputstream", (void*)"stderr");
	}
	if (!freerdp_setApplicationDetails("FreeRDP", "NaruAVServer", 3))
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
		return 1;
	}
	ev("LISTENING %ld", port);
	pthread_t st;
	pthread_create(&st, NULL, stdin_thread, NULL);
	pthread_detach(st);
	while (1)
	{
		HANDLE handles[33] = { 0 };
		DWORD count = instance->GetEventHandles(instance, handles, 32);
		if (count == 0)
			break;
		handles[count++] = g_quitEvent;
		if (WaitForMultipleObjects(count, handles, FALSE, INFINITE) == WAIT_FAILED)
			break;
		if (WaitForSingleObject(g_quitEvent, 0) == WAIT_OBJECT_0)
			break;
		if (instance->CheckFileDescriptor(instance) != TRUE)
			break;
	}
	pthread_mutex_lock(&g_lock);
	g_quitting = TRUE;
	for (int i = 0; i < g_nsessions; i++)
		(void)SetEvent(g_sessions[i]->stopEvent);
	pthread_mutex_unlock(&g_lock);
	for (int tries = 0; tries < 30; tries++)
	{
		pthread_mutex_lock(&g_lock);
		int n = g_nsessions;
		pthread_mutex_unlock(&g_lock);
		if (!n)
			break;
		usleep(100 * 1000);
	}
	instance->Close(instance);
	freerdp_listener_free(instance);
	ev("QUIT");
	fflush(stdout);
	_exit(0);
}
