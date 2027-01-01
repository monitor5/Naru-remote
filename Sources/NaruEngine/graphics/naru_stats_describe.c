/*
 * Statistics strings: transport (and the UDP verdict), audio, security, server.
 * Split out of naru_stats.c (docs/refactor/architecture.md 4.3); threads and data flow are
 * described at the top of naru_stats.c.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <winpr/sysinfo.h>
#include <freerdp/config.h>
#include <freerdp/log.h>
#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/autodetect.h>
#include <freerdp/multitransport.h>
#include <freerdp/timer.h>
#include <freerdp/codec/audio.h>
#include <freerdp/update.h>
#include <freerdp/constants.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/codec/h264.h>
#include <freerdp/codec/hevc.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client/rdpgfx.h>

#include "naru_internal.h"
#include "naru_stats_internal.h"

/* [MS-RDPBCGR] 2.2.1.1.1 RDP_NEG_REQ requestedProtocols / selectedProtocol values. */
#define NARU_PROTOCOL_RDP 0x00000000u
#define NARU_PROTOCOL_SSL 0x00000001u
#define NARU_PROTOCOL_HYBRID 0x00000002u
#define NARU_PROTOCOL_RDSTLS 0x00000004u
#define NARU_PROTOCOL_HYBRID_EX 0x00000008u
#define NARU_PROTOCOL_RDSAAD 0x00000010u

uint32_t naru_stats_tunnel_flags(rdpContext* ctx)
{
	const rdpSettings* st = ctx->settings;
	if (!freerdp_settings_get_bool(st, FreeRDP_SupportMultitransport))
		return 0;
	/* Takes the multitransport lock; NONE when the context has no multitransport. */
	const FreeRDP_MultitransportTunnelState r =
	    freerdp_multitransport_get_tunnel_state(ctx, TUNNELTYPE_UDPFECR);
	const FreeRDP_MultitransportTunnelState l =
	    freerdp_multitransport_get_tunnel_state(ctx, TUNNELTYPE_UDPFECL);
	if (r == FREERDP_MULTITRANSPORT_TUNNEL_READY)
		return NARU_TRANSPORT_UDP_READY;
	if (l == FREERDP_MULTITRANSPORT_TUNNEL_READY)
		return NARU_TRANSPORT_UDP_READY | NARU_TRANSPORT_UDP_LOSSY;
	if (r == FREERDP_MULTITRANSPORT_TUNNEL_PENDING || l == FREERDP_MULTITRANSPORT_TUNNEL_PENDING)
		return NARU_TRANSPORT_UDP_PENDING;
	return 0;
}

/* Frames in one refresh interval before we judge where graphics arrive. */
#define NARU_STATS_VERDICT_MIN_FRAMES 3u

/* A READY tunnel only says that dynamic channels MAY use it: the server moves them (Soft-Sync)
 * or not, and legacy (non-GFX) graphics never use it. RDPGFX is a dynamic channel, so when it
 * travels over TCP every frame adds bytes to the drdynvc static channel of the main connection
 * (StartFrame + EndFrame + commands: well over 8 bytes per frame even after ZGFX). When it
 * travels over the tunnel, drdynvc on TCP stays (almost) silent. Patch 0003's tunnel counters
 * are not needed for this, and the payload size of the graphics does not matter (ZGFX shrinks a
 * synthetic progressive test pattern 40x, so comparing payload with TCP bytes is useless).
 * Too few frames in the interval leave the previous verdict standing. */
void naru_stats_update_udp_verdict(naru_stats_state* ss, uint32_t tflags, bool gfx, uint64_t frames_d,
                               uint64_t dvc_tcp_d)
{
	if (!(tflags & NARU_TRANSPORT_UDP_READY))
	{
		ss->udp_verdict = UDP_VERDICT_NONE;
		return;
	}
	if (frames_d < NARU_STATS_VERDICT_MIN_FRAMES)
		return;
	if (!gfx)
		ss->udp_verdict = UDP_VERDICT_TCP; /* legacy graphics: main connection only */
	else if (dvc_tcp_d < frames_d)
		ss->udp_verdict = UDP_VERDICT_GRAPHICS;
	else if (dvc_tcp_d >= frames_d * 8)
		ss->udp_verdict = UDP_VERDICT_TCP;
}

void naru_stats_describe_transport(rdpContext* ctx, uint32_t tflags, int verdict, char* out,
                               size_t cap)
{
	const rdpSettings* st = ctx->settings;

	if (tflags & NARU_TRANSPORT_GATEWAY)
	{
		const char* kind = NULL;
#if defined(FREERDP_HAVE_CONNECTION_INFO)
		kind = freerdp_get_gateway_transport(ctx);
#else
		/* Without the accessor, name it only when the settings leave a single choice. */
		const char* url = freerdp_settings_get_string(st, FreeRDP_GatewayUrl);
		const BOOL http = freerdp_settings_get_bool(st, FreeRDP_GatewayHttpTransport);
		const BOOL rpc = freerdp_settings_get_bool(st, FreeRDP_GatewayRpcTransport);
		if (url && url[0])
			kind = NULL; /* WebSocket first, then HTTP / RPC fallback */
		else if (http && !rpc)
			kind = "HTTP";
		else if (rpc && !http)
			kind = "RPC";
#endif
		if (kind)
			(void)snprintf(out, cap, "TCP via gateway (%s)", kind);
		else
			put(out, cap, "TCP via gateway");
		return;
	}

	if (tflags & NARU_TRANSPORT_PROXY)
	{
		const UINT32 proxyType = freerdp_settings_get_uint32(st, FreeRDP_ProxyType);
		(void)snprintf(out, cap, "TCP via proxy (%s)",
		               proxyType == PROXY_TYPE_SOCKS ? "SOCKS5" : "HTTP");
		return;
	}

	if (tflags & NARU_TRANSPORT_UDP_READY)
	{
		const char* udp = (tflags & NARU_TRANSPORT_UDP_LOSSY) ? "UDP lossy" : "UDP";
		char ver[24] = "";
#if defined(FREERDP_HAVE_CONNECTION_INFO)
		{
			const UINT16 v = freerdp_multitransport_get_udp_version(
			    ctx, (tflags & NARU_TRANSPORT_UDP_LOSSY) ? TUNNELTYPE_UDPFECL : TUNNELTYPE_UDPFECR);
			if (v == 0x0101) /* RDPUDP_PROTOCOL_VERSION_3: [MS-RDPEUDP2] packets */
				put(ver, sizeof(ver), " (RDP-UDP2)");
			else if (v == 0x0001 || v == 0x0002)
				(void)snprintf(ver, sizeof(ver), " (RDP-UDP v%u)", (unsigned)v);
		}
#endif
		if (verdict == UDP_VERDICT_GRAPHICS)
			(void)snprintf(out, cap, "%s%s + TCP", udp, ver);
		else
			(void)snprintf(out, cap, "TCP + %s tunnel%s", udp, ver);
		return;
	}
	if (tflags & NARU_TRANSPORT_UDP_PENDING)
	{
		put(out, cap, "TCP (UDP pending)");
		return;
	}
	put(out, cap, "TCP");
}

static int audio_part(uint64_t v, char* out, size_t cap)
{
	const unsigned tag = (unsigned)(v >> 48);
	const unsigned ch = (unsigned)((v >> 40) & 0xFF);
	const unsigned rate = (unsigned)((v >> 16) & 0xFFFFFF);
	const unsigned kbit = (unsigned)(v & 0xFFFF);
	const char* name = NULL;
	switch (tag)
	{
		case WAVE_FORMAT_PCM: name = "PCM"; break;
		case WAVE_FORMAT_AAC_MS: name = "AAC"; break;
		case WAVE_FORMAT_ADPCM: name = "ADPCM"; break;
		case WAVE_FORMAT_DVI_ADPCM: name = "IMA ADPCM"; break;
		case WAVE_FORMAT_ALAW: name = "A-law"; break;
		case WAVE_FORMAT_MULAW: name = "mu-law"; break;
		case WAVE_FORMAT_GSM610: name = "GSM"; break;
		case WAVE_FORMAT_OPUS: name = "Opus"; break;
		default: break;
	}
	char tagbuf[8];
	if (!name)
	{
		(void)snprintf(tagbuf, sizeof(tagbuf), "0x%04x", tag);
		name = tagbuf;
	}
	const char* chs = (ch == 1) ? "mono" : (ch == 2) ? "stereo" : "ch";
	if (tag == WAVE_FORMAT_PCM)
		return snprintf(out, cap, "%s %u.%u kHz %s", name, rate / 1000, (rate % 1000) / 100, chs);
	return snprintf(out, cap, "%s %u kbit/s %u.%u kHz %s", name, kbit, rate / 1000,
	                (rate % 1000) / 100, chs);
}

/* "AAC 96 kbit/s 44.1 kHz stereo", "+ mic …" when the microphone is open */
void naru_stats_describe_audio(naru_stats_state* ss, char* out, size_t cap)
{
	const uint64_t o = atomic_load_explicit(&ss->audio_out, memory_order_relaxed);
	const uint64_t i = atomic_load_explicit(&ss->audio_in, memory_order_relaxed);
	out[0] = '\0';
	int n = 0;
	if (o)
		n = audio_part(o, out, cap);
	if (i && (n >= 0) && ((size_t)n + 8 < cap))
	{
		const unsigned tag = (unsigned)(i >> 48);
		(void)snprintf(out + n, cap - (size_t)n, "%smic %s", n ? " + " : "",
		               tag == WAVE_FORMAT_AAC_MS ? "AAC" : tag == WAVE_FORMAT_PCM ? "PCM" : "other");
	}
}

#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
/* channel threads */
void naru_stats_audio_format(naru_session* s, const AudioFormatChangedEventArgs* e)
{
	const uint64_t kbit = (8ull * e->nAvgBytesPerSec + 500) / 1000;
	const uint64_t v = ((uint64_t)e->wFormatTag << 48) | ((uint64_t)(e->nChannels & 0xFF) << 40) |
	                   ((uint64_t)(e->nSamplesPerSec & 0xFFFFFF) << 16) | (kbit & 0xFFFF);
	atomic_store_explicit(e->capture ? &s->stats.audio_in : &s->stats.audio_out, v,
	                      memory_order_relaxed);
}
#endif

void naru_stats_describe_security(rdpContext* ctx, char* out, size_t cap)
{
	const rdpSettings* st = ctx->settings;
	const UINT32 sel = freerdp_settings_get_uint32(st, FreeRDP_SelectedProtocol);

	const char* tls = "TLS";
	char tlsbuf[24];
#if defined(FREERDP_HAVE_CONNECTION_INFO)
	{
		/* OpenSSL names: "TLSv1.3", "TLSv1.2", … -> "TLS 1.3" */
		const char* v = freerdp_get_tls_version(ctx);
		if (v && strncmp(v, "TLSv", 4) == 0)
		{
			(void)snprintf(tlsbuf, sizeof(tlsbuf), "TLS %s", v + 4);
			tls = tlsbuf;
		}
	}
#else
	(void)tlsbuf;
#endif

	switch (sel)
	{
		case NARU_PROTOCOL_RDP:
		{
			const UINT32 m = freerdp_settings_get_uint32(st, FreeRDP_EncryptionMethods);
			const char* bits = NULL;
			if (m & ENCRYPTION_METHOD_FIPS)
				bits = "FIPS";
			else if (m & ENCRYPTION_METHOD_128BIT)
				bits = "128-bit";
			else if (m & ENCRYPTION_METHOD_56BIT)
				bits = "56-bit";
			else if (m & ENCRYPTION_METHOD_40BIT)
				bits = "40-bit";
			if (bits)
				(void)snprintf(out, cap, "RDP standard (%s)", bits);
			else
				put(out, cap, "RDP standard (no encryption)");
			return;
		}
		case NARU_PROTOCOL_SSL:
			put(out, cap, tls);
			return;
		case NARU_PROTOCOL_HYBRID:
			(void)snprintf(out, cap, "NLA (CredSSP) + %s", tls);
			return;
		case NARU_PROTOCOL_HYBRID_EX:
			(void)snprintf(out, cap, "NLA (CredSSP, EUA) + %s", tls);
			return;
		case NARU_PROTOCOL_RDSTLS:
			(void)snprintf(out, cap, "RDSTLS + %s", tls);
			return;
		case NARU_PROTOCOL_RDSAAD:
			(void)snprintf(out, cap, "Entra ID (RDSAAD) + %s", tls);
			return;
		default:
			(void)snprintf(out, cap, "protocol 0x%x", (unsigned)sel);
			return;
	}
}

void naru_stats_describe_server(rdpContext* ctx, char* out, size_t cap)
{
	const rdpSettings* st = ctx->settings;
	const char* host = freerdp_settings_get_string(st, FreeRDP_ServerHostname);
	const UINT32 port = freerdp_settings_get_uint32(st, FreeRDP_ServerPort);
	if (!host || !host[0])
	{
		out[0] = '\0';
		return;
	}
	const bool v6 = strchr(host, ':') != NULL;
	if (port && port != 3389)
		(void)snprintf(out, cap, v6 ? "[%s]:%u" : "%s:%u", host, (unsigned)port);
	else
		put(out, cap, host);
}
