/*
 * NaruRDP — a small C facade over FreeRDP 3 for the Naru macOS client.
 *
 * Threading model
 *  - Every session owns one protocol thread. All callbacks in naru_callbacks are
 *    invoked on that thread unless stated otherwise.
 *  - Input / resize / disconnect functions may be called from any thread.
 *  - naru_session_free() must not be called from inside a callback.
 */
#ifndef NARU_RDP_H
#define NARU_RDP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C"
{
#endif

	typedef struct naru_session naru_session;

	typedef enum
	{
		NARU_STATE_IDLE = 0,
		NARU_STATE_CONNECTING = 1,
		NARU_STATE_CONNECTED = 2,
		NARU_STATE_RECONNECTING = 3,
		NARU_STATE_DISCONNECTED = 4
	} naru_state;

	typedef struct
	{
		int32_t x;
		int32_t y;
		int32_t w;
		int32_t h;
	} naru_rect;

	/* Why the session ended. Strings stay valid only for the duration of the callback. */
	typedef struct
	{
		uint32_t error_code;     /* FreeRDP last error (0 == none) */
		const char* error_name;  /* e.g. "FREERDP_ERROR_AUTHENTICATION_FAILED" */
		const char* error_text;  /* human readable description of error_code */
		uint32_t error_info;     /* server ERRINFO_* code (0 == none) */
		const char* info_text;   /* human readable description of error_info */
		bool by_user;            /* the local user asked for the disconnect */
		bool unstable;           /* gave up: the connection kept being closed right after every
		                          * automatic reconnect (e.g. another client signing in to the
		                          * same account and both sides reconnecting) */
		/* ---- appended (liveness, docs/handoff/liveness.md) ---- */
		bool network_failure;    /* ended because the server could not be reached (link
		                          * declared dead / reconnect attempts failed or timed out for
		                          * the give-up period) — not a server decision, not the user.
		                          * The app may reconnect by itself once the network changes. */
	} naru_disconnect_info;

	typedef struct
	{
		const char* host;
		uint16_t port;
		const char* common_name;
		const char* subject;
		const char* issuer;
		const char* fingerprint; /* SHA-256, colon separated hex */
		uint32_t flags;          /* FreeRDP VERIFY_CERT_FLAG_* */
		bool changed;            /* a different certificate was trusted before */
		const char* old_subject;
		const char* old_issuer;
		const char* old_fingerprint;
	} naru_certificate;

	typedef enum
	{
		NARU_CERT_REJECT = 0,
		NARU_CERT_TRUST_ALWAYS = 1,
		NARU_CERT_TRUST_ONCE = 2
	} naru_cert_decision;

	typedef enum
	{
		NARU_AUTH_SERVER = 0,  /* NLA / TLS / RDP security credentials */
		NARU_AUTH_GATEWAY = 1, /* RD Gateway credentials */
		NARU_AUTH_SMARTCARD_PIN = 2,
		NARU_AUTH_OTHER = 3
	} naru_auth_kind;

	/* Buffers the authenticate callback fills in (NUL terminated UTF-8). */
	typedef struct
	{
		naru_auth_kind kind;
		char username[512];
		char domain[256];
		char password[512];
	} naru_credentials;

	typedef struct
	{
		void* user;

		/* Connection state transitions. `info` is non-NULL only for NARU_STATE_DISCONNECTED. */
		void (*state_changed)(void* user, naru_state state, const naru_disconnect_info* info);

		/* The remote desktop was (re)allocated. `pixels` is BGRX (B,G,R,unused), `stride`
		 * bytes per row, and stays valid until the next desktop_resized call or until the
		 * session reports NARU_STATE_DISCONNECTED. */
		void (*desktop_resized)(void* user, const uint8_t* pixels, uint32_t width,
		                        uint32_t height, uint32_t stride);

		/* A frame finished; `rects` lists the changed areas of the framebuffer. The
		 * framebuffer is not modified until the callback returns. */
		void (*frame_updated)(void* user, const naru_rect* rects, uint32_t count);

		/* Remote cursor. `bgra` is straight-alpha BGRA, valid only during the call. */
		void (*pointer_set)(void* user, const uint8_t* bgra, uint32_t width, uint32_t height,
		                    uint32_t hot_x, uint32_t hot_y);
		void (*pointer_hidden)(void* user);
		void (*pointer_default)(void* user);

		/* Blocks the protocol thread until the user decided. */
		naru_cert_decision (*verify_certificate)(void* user, const naru_certificate* cert);

		/* Blocks the protocol thread. `creds` is pre-filled with what is already known.
		 * Return false to cancel the connection. */
		bool (*authenticate)(void* user, naru_credentials* creds);

		/* Remote keyboard LED state changed (NARU_LED_* bits). */
		void (*keyboard_indicators)(void* user, uint32_t leds);

		/* Free form status line (e.g. reconnect attempt 3/20). May be NULL. */
		void (*status_message)(void* user, const char* message);
	} naru_callbacks;

#define NARU_LED_SCROLL_LOCK 0x1
#define NARU_LED_NUM_LOCK 0x2
#define NARU_LED_CAPS_LOCK 0x4
#define NARU_LED_KANA_LOCK 0x8

	/* ---- lifecycle ------------------------------------------------------------------ */

	naru_session* naru_session_new(const naru_callbacks* callbacks);

	/* Applies FreeRDP command line style options ("/v:host", "/gfx:AVC444", "+clipboard",
	 * "/drive:Home,/Users/me" ...; see `xfreerdp /help`). May be called more than once
	 * before connecting. Returns false and fills `error` on a bad option. */
	bool naru_session_apply_args(naru_session* session, int argc, const char* const* argv,
	                             char* error, size_t error_size);

	/* Loads a .rdp file. */
	bool naru_session_load_rdp_file(naru_session* session, const char* path);

	/* Sets a FreeRDP setting by key name ("FreeRDP_ServerHostname", ...). Values are
	 * parsed according to the key type ("true"/"false", decimal numbers, strings). */
	bool naru_session_set(naru_session* session, const char* key, const char* value);

	/* Returns a malloc'ed copy of a string setting, or NULL. Caller frees. */
	char* naru_session_copy_string(naru_session* session, const char* key);

	/* Credentials are passed separately from args so they never need escaping. NULL
	 * leaves a field untouched. */
	void naru_session_set_credentials(naru_session* session, const char* username,
	                                  const char* domain, const char* password);
	void naru_session_set_gateway_credentials(naru_session* session, const char* username,
	                                          const char* domain, const char* password);

	/* Initial desktop size in pixels and scale factors in percent (100..500 for
	 * desktop_scale; 100, 140 or 180 for device_scale). */
	void naru_session_set_display(naru_session* session, uint32_t width, uint32_t height,
	                              uint32_t desktop_scale, uint32_t device_scale);

	/* Starts the protocol thread. Returns false if it could not be started. */
	bool naru_session_connect(naru_session* session);

	/* Asks the session to end. Returns immediately; NARU_STATE_DISCONNECTED follows. */
	void naru_session_disconnect(naru_session* session);

	/* Disconnects if needed, joins the protocol thread and frees everything. */
	void naru_session_free(naru_session* session);

	naru_state naru_session_state(const naru_session* session);

	/* ---- display -------------------------------------------------------------------- */

	/* True once the server announced Display Control (dynamic resolution) support. */
	bool naru_session_can_resize(const naru_session* session);

	/* Requests a new remote desktop size. Width is rounded down to an even number and
	 * both are clamped to what the protocol allows. Returns false if not supported (not
	 * connected, or no Display Control caps yet); true means the layout was queued for the
	 * protocol thread (only the latest queued layout is sent). */
	bool naru_session_resize(naru_session* session, uint32_t width, uint32_t height,
	                         uint32_t desktop_scale, uint32_t device_scale);

	/* Pauses / resumes server graphics updates (e.g. window minimised or hidden). Any thread,
	 * any state: the wish is recorded and the protocol thread applies it while connected,
	 * including again after an auto-reconnect. */
	void naru_session_set_output_suppressed(naru_session* session, bool suppressed);

	/* ---- input ---------------------------------------------------------------------- */

	/* Translates a macOS virtual key code (NSEvent.keyCode) into an RDP scancode
	 * (bit 8 = extended, bit 9 = extended1). Returns 0 when there is no mapping. */
	uint32_t naru_scancode_from_mac_keycode(uint16_t keycode);

	/* All input functions only queue the event: the protocol thread sends it (in order).
	 * Events are dropped while the session is not NARU_STATE_CONNECTED. */
	void naru_send_scancode(naru_session* session, uint32_t rdp_scancode, bool down, bool repeat);
	void naru_send_unicode(naru_session* session, uint16_t utf16_unit, bool down);

	/* Pause/Break. Pause has no make/break pair on a PC keyboard (it sends E1 1D 45 E1 9D C5
	 * on press, nothing on release); this sends what mstsc sends. */
	void naru_send_pause(naru_session* session);

	/* Pseudo scancode for naru_send_scancode (extended1 bit 0x200 | 0x1D, as Windows names
	 * Pause): down sends naru_send_pause(), up and repeats are ignored. Lets key mappers
	 * that only emit scancodes treat Pause like any other key. Ctrl+Pause (Break) is the
	 * ordinary extended scancode 0x146. */
#define NARU_SCANCODE_PAUSE 0x21Du

	typedef enum
	{
		NARU_BUTTON_LEFT = 0,
		NARU_BUTTON_RIGHT = 1,
		NARU_BUTTON_MIDDLE = 2,
		NARU_BUTTON_BACK = 3,
		NARU_BUTTON_FORWARD = 4
	} naru_button;

	void naru_send_mouse_move(naru_session* session, int32_t x, int32_t y);
	void naru_send_mouse_button(naru_session* session, naru_button button, bool down, int32_t x,
	                            int32_t y);
	/* delta in wheel units where 120 == one notch; positive == up / right. */
	void naru_send_mouse_wheel(naru_session* session, int32_t delta, bool horizontal, int32_t x,
	                           int32_t y);

	/* Call when the session view gains keyboard focus: syncs lock keys (NARU_LED_*). */
	void naru_send_focus_in(naru_session* session, uint32_t leds);

	/* Input still held on the server across engine sessions. The engine remembers what the
	 * server was told is held (keys, buttons) and releases it after its own auto-reconnect.
	 * When the app replaces the engine session instead (quiet reconnect, display-mode switch,
	 * network retry: a new naru_session to the same Windows session), that knowledge is handed
	 * over: copy it from the old session after naru_session_disconnect, give it to the new one
	 * before naru_session_connect; the new session releases it right after it connects, before
	 * any new input. */
	typedef struct naru_held_input naru_held_input;

	/* What the server was told is held and was not released. Call after
	 * naru_session_disconnect (queued input is dropped then; nothing more goes out). NULL when
	 * nothing is held. Free with naru_held_input_free. */
	naru_held_input* naru_session_copy_held_input(naru_session* session);

	/* Before naru_session_connect: the session starts out believing `held` is down and sends
	 * the releases once connected. Does not take ownership. NULL: no-op. */
	void naru_session_inherit_held_input(naru_session* session, const naru_held_input* held);

	void naru_held_input_free(naru_held_input* held);

	/* ---- clipboard ------------------------------------------------------------------ */

	/* Tell the session the local pasteboard changed (call from the main thread, e.g. on
	 * a changeCount poll or when the session window becomes key). */
	void naru_clipboard_local_changed(naru_session* session);

	/* ---- statistics ----------------------------------------------------------------- */

	/* naru_stats.transport_flags */
#define NARU_TRANSPORT_UDP_PENDING 0x01u  /* a UDP tunnel is being set up */
#define NARU_TRANSPORT_UDP_READY 0x02u    /* a UDP tunnel is up (reliable or lossy) */
#define NARU_TRANSPORT_UDP_LOSSY 0x04u    /* ... and it is the lossy (FEC-L) kind */
#define NARU_TRANSPORT_UDP_GRAPHICS 0x08u /* measured: graphics arrive over the tunnel */
#define NARU_TRANSPORT_GATEWAY 0x10u      /* main connection through an RD Gateway */
#define NARU_TRANSPORT_PROXY 0x20u        /* main connection through an HTTP/SOCKS proxy */

	/* What the engine really negotiated / is doing, for a HUD. Strings are NUL terminated
	 * UTF-8; an empty string means "not known". Refreshed on the protocol thread about twice a
	 * second (and once right after connecting), so values lag by up to ~0.5 s. Rates are over
	 * the last refresh interval. See docs/handoff/engine.md for where each value comes from. */
	typedef struct
	{
		/* "TCP", "UDP + TCP" (graphics measured to arrive over the UDP tunnel), "TCP + UDP
		 * tunnel" (tunnel up, graphics not (yet) seen on it), "TCP (UDP pending)", "TCP via
		 * gateway", "TCP via proxy (HTTP)"; "UDP lossy" instead of "UDP" for an FEC-L tunnel;
		 * with FreeRDP patch 0003 also the version, e.g. "UDP (RDP-UDP2) + TCP" and the
		 * gateway kind. Mirrors transport_flags. */
		char transport[48];
		/* Codec that carried most bytes during the last refresh interval (unchanged while the
		 * screen is idle): "H.264 AVC444v2", "H.264 AVC444", "H.264 AVC420", "HEVC 4:4:4",
		 * "HEVC 4:2:0", "Progressive", "RemoteFX", "ClearCodec", "Planar", "Uncompressed",
		 * "Bitmap (legacy)", "RemoteFX (legacy)", "NSCodec (legacy)", "Uncompressed (legacy)".
		 * Empty until the first graphics update. */
		char graphics[48];
		bool graphics_pipeline;     /* the server confirmed RDPGFX capabilities */
		bool hardware_decode;       /* H.264/HEVC decoder is VideoToolbox hardware */
		bool hardware_decode_known; /* an H.264/HEVC frame has been decoded */
		uint32_t desktop_width, desktop_height; /* current remote framebuffer size */
		uint32_t desktop_scale; /* percent, as last requested by the client (the server does
		                         * not echo it); 0 if never set */
		uint32_t rtt_ms;         /* server's auto-detect average RTT; 0 if not reported */
		uint32_t bandwidth_kbps; /* server's auto-detect bandwidth; 0 if not reported */
		uint64_t bytes_in, bytes_out; /* RDP PDU bytes on the main (TCP/TLS) connection since
		                               * the session started (FreeRDP keeps counting across
		                               * auto-reconnects), without TLS/gateway overhead.
		                               * Data carried by the UDP tunnel is NOT included. */
		uint64_t udp_bytes_in, udp_bytes_out; /* dynamic-channel bytes carried by the UDP
		                                       * tunnel (without RDP-UDP/TLS overhead); only
		                                       * with FreeRDP patch 0003, else always 0 */
		bool udp_bytes_known; /* udp_bytes_* are real (patch 0003 present) */
		uint64_t frames_decoded; /* GFX EndFrame count, or legacy paint cycles (no GFX) */
		uint32_t gfx_caps_version; /* RDPGFX_CAPVERSION_* the server confirmed, 0 if none */
		char security[48]; /* "NLA (CredSSP) + TLS", "TLS", "RDP standard (128-bit)"; the TLS
		                    * version ("TLS 1.3") only with FreeRDP patch 0003 */
		char audio[48];    /* negotiated sound format, e.g. "AAC 96 kbit/s 44.1 kHz stereo",
		                    * "PCM 44.1 kHz stereo", " + mic AAC" while the microphone is open;
		                    * empty before the first sound or without FreeRDP patch 0009 */
		char server[64];   /* host[:port] actually connected (after redirection) */

		/* ---- added in the second revision ---- */
		uint32_t transport_flags;  /* NARU_TRANSPORT_* */
		uint32_t reconnects;       /* successful auto-reconnects of this session */
		double fps;                /* frames_decoded per second */
		double decode_ms;          /* average decode time per frame (time spent in FreeRDP's
		                            * surface / bitmap callbacks, incl. H.264 decode), 0 if idle */
		uint32_t in_kbps, out_kbps; /* main connection bitrate (bytes_in / bytes_out), plus the
		                             * tunnel when udp_bytes_known */
		uint32_t graphics_kbps;    /* graphics payload bitrate (codec bytes, any transport) */
		uint64_t graphics_bytes;   /* graphics payload bytes since the session started */

		/* ---- added in the third revision: codec failures (codec-verification.md) ---- */
		uint64_t codec_failures;        /* video commands (H.264/HEVC/AV1) whose decode failed
		                                 * and were dropped; needs FreeRDP patch 0015 (else only
		                                 * commands that returned an error are seen) */
		uint32_t codec_failures_run;    /* consecutive failures now; 0 after a decoded frame.
		                                 * The picture is stale while this is > 0 */
		uint32_t codec_failures_run_max; /* longest run this session */
		uint32_t last_failed_codec;     /* RDPGFX codecId of the last failure (0x10 HEVC420,
		                                 * 0x12 HEVC444, 0x0B AVC420, 0x0E/0x0F AVC444, 0x01
		                                 * AV1), 0 = none */
		uint32_t gfx_channel_closed;    /* the graphics channel closed while the session stayed
		                                 * connected: the picture is frozen until a reconnect */
		uint32_t refresh_requests;      /* Refresh Rect PDUs sent to recover from failures */

		/* ---- added in the fourth revision: frame acknowledgements (frame-ack.md) ---- */
		uint32_t frame_ack_policy;   /* 0 off (FreeRDP's own), 1 ack, 2 early, 3 suspend, 4 auto */
		uint32_t frame_ack_mode;     /* NARU_FRAMEACK_MODE_* now */
		uint32_t frame_ack_switches; /* mode changes this connection */
		uint32_t frame_queue_ms;     /* queueing delay of the last frame (network + client
		                              * channel queue), from the server's frame timestamps:
		                              * one-way delay above its 10-20 s minimum; 0 if unknown */

		/* ---- added in the fifth revision: link liveness (naru_liveness.c, liveness.md) ---- */
		uint32_t last_rx_ms_ago; /* time since the server last sent anything (TCP or UDP) */
		uint32_t probe_rtt_ms;   /* last answered liveness probe, 0 = none answered */
		uint32_t liveness_state; /* naru_liveness_state */

		/* ---- added in the sixth revision: input safety (naru_input.c, liveness.md) ---- */
		uint32_t input_queue_len;   /* events waiting for the protocol thread now */
		uint32_t input_queue_max;   /* highest occupancy this session (capacity 2048) */
		uint32_t input_wait_max_ms; /* longest wait from queueing to sending */
		uint64_t input_dropped;     /* events dropped when full (moves / presses, never a release) */
		uint64_t input_evicted;     /* queued moves / presses pushed out to keep a release */
		uint32_t input_resyncs;     /* times the held keys / buttons were released after a
		                             * reconnect, a discard or an overflow */
	} naru_stats;

	/* naru_stats.frame_ack_mode */
#define NARU_FRAMEACK_MODE_ENGINE 0u    /* FreeRDP acknowledges every frame (policy off) */
#define NARU_FRAMEACK_MODE_ACK 1u       /* Naru acknowledges every frame */
#define NARU_FRAMEACK_MODE_SUSPENDED 2u /* acknowledgements suspended: the server is not paced */

	/* Thread-safe snapshot. Returns false (and zeroes *out) when the session is not
	 * connected. Cheap (one uncontended mutex + memcpy); fine to call a few times per second
	 * from any thread. */
	bool naru_session_get_stats(naru_session* session, naru_stats* out);

	/* ---- monitors ---- (multi-monitor; naru_monitors.c, docs/handoff/multimon.md §4) -- */

	/* A remote desktop spanning several remote monitors. Coordinates are remote desktop
	 * pixels with the primary's top-left at (0,0), y down; other monitors may be negative.
	 * The framebuffer handed out by desktop_resized is the bounding box of all monitors:
	 * framebuffer pixel (0,0) == remote (origin_x, origin_y) of naru_monitor_report.
	 * Single-window sessions keep using naru_session_set_display / naru_session_resize. */
#define NARU_MAX_MONITORS 16
#define NARU_MONITOR_PRIMARY 0x1u

	typedef struct
	{
		int32_t left, top;      /* remote desktop coordinates (primary at 0,0) */
		uint32_t width, height; /* pixels: width even, both 200..8192 */
		uint32_t flags;         /* NARU_MONITOR_PRIMARY on exactly one */
		uint32_t physical_width_mm, physical_height_mm; /* 0 = unknown */
		uint32_t orientation;   /* 0, 90, 180 or 270 (Naru sends 0) */
		uint32_t desktop_scale; /* percent, 100..500 */
		uint32_t device_scale;  /* 100, 140 or 180 */
	} naru_monitor;

	typedef enum
	{
		NARU_LAYOUT_OK = 0,
		NARU_LAYOUT_INVALID_ARGS = 1,       /* NULL, count 0 or > NARU_MAX_MONITORS, orientation */
		NARU_LAYOUT_NO_PRIMARY = 2,         /* not exactly one NARU_MONITOR_PRIMARY */
		NARU_LAYOUT_PRIMARY_NOT_ORIGIN = 3, /* the primary is not at (0,0) */
		NARU_LAYOUT_BAD_SIZE = 4,           /* odd width, or a side outside 200..8192 */
		NARU_LAYOUT_OVERLAP = 5,
		NARU_LAYOUT_GAP = 6,          /* not one group of monitors sharing edges */
		NARU_LAYOUT_TOO_LARGE = 7,    /* bounding box wider / taller than 32766 */
		NARU_LAYOUT_BAD_SCALE = 8,    /* desktop_scale outside 100..500, device not 100/140/180 */
		NARU_LAYOUT_WRONG_STATE = 9,  /* set_monitors after connect; set_monitor_layout while
		                               * not connected */
		NARU_LAYOUT_UNSUPPORTED = 10  /* no Display Control (caps not received) */
	} naru_layout_status;

	const char* naru_layout_status_string(naru_layout_status status);

	/* Pure check (no session): what FreeRDP and the protocol require of a layout. */
	naru_layout_status naru_monitors_validate(const naru_monitor* monitors, uint32_t count);

	/* Before naru_session_connect (and after naru_session_set_display / apply_args). count 1
	 * is naru_session_set_display(width, height, scales) and switches multi-monitor off again;
	 * count >= 2 announces the layout in the connection data (TS_UD_CS_MONITOR + _EX with
	 * physical size, orientation and scales per monitor), sets the initial desktop to the
	 * bounding box (not clamped to 8192) and the session scale to the primary's. Nothing is
	 * changed unless NARU_LAYOUT_OK is returned. */
	naru_layout_status naru_session_set_monitors(naru_session* session,
	                                             const naru_monitor* monitors, uint32_t count);

	/* Live layout change over Display Control (the whole layout). Any thread. Validated as
	 * above, then queued: only the newest queued layout (or naru_session_resize) is sent, by
	 * the protocol thread, at most one every 100 ms (a burst ends with the newest one sent).
	 * The protocol thread keeps the primary and then adds monitors that touch the kept ones
	 * while within the server's MaxNumMonitors and area budget (MaxNumMonitors * A * B) —
	 * see naru_monitor_report.sent. A queued layout survives an auto-reconnect and is sent
	 * when the new Display Control channel is ready; a sent layout also becomes the
	 * connection data for a later reconnect. */
	naru_layout_status naru_session_set_monitor_layout(naru_session* session,
	                                                   const naru_monitor* monitors,
	                                                   uint32_t count);

	typedef struct
	{
		bool available;               /* Display Control caps received on this connection */
		uint32_t max_monitors;        /* server MaxNumMonitors */
		uint32_t max_area_factor_a;   /* total area limit = max_monitors * a * b */
		uint32_t max_area_factor_b;
	} naru_display_caps;

	/* Any thread. False (and *out zeroed) until the caps arrived. */
	bool naru_session_get_display_caps(naru_session* session, naru_display_caps* out);

	/* Where the reported monitor list came from, in order of trust. */
	typedef enum
	{
		NARU_MONITORS_FROM_NONE = 0,           /* no desktop yet */
		NARU_MONITORS_FROM_RESET_GRAPHICS = 1, /* GFX ResetGraphics monitorDefArray */
		NARU_MONITORS_FROM_LAYOUT_PDU = 2,     /* server Monitor Layout PDU (connect only) */
		NARU_MONITORS_FROM_REQUEST = 3,        /* the desktop equals the sent layout's bounding
		                                        * box but the server listed no monitors */
		NARU_MONITORS_FROM_DESKTOP = 4         /* one monitor = the whole desktop */
	} naru_monitors_source;

	/* Did the server do what was asked? Judged on the real desktop size (multimon.md §6),
	 * never on a server monitor list alone (servers echo the client's list). */
	typedef enum
	{
		NARU_VERDICT_PENDING = 0,   /* nothing requested through this API, or no desktop */
		NARU_VERDICT_HONOURED = 1,  /* desktop == bounding box of the sent layout and the
		                             * server's list (if any) has as many monitors */
		NARU_VERDICT_SINGLE = 2,    /* desktop == the size of one sent monitor (the primary
		                             * if several match): the server kept one monitor */
		NARU_VERDICT_MISMATCH = 3   /* anything else (treat as single, log it) */
	} naru_monitor_verdict;

	/* Pure. `requested`: the layout that was sent; `reported`: a server list whose bounding
	 * box equals the desktop (pass 0 / NULL if there is none). */
	naru_monitor_verdict naru_monitors_evaluate(const naru_monitor* requested,
	                                            uint32_t requested_count,
	                                            uint32_t desktop_width, uint32_t desktop_height,
	                                            const naru_monitor* reported,
	                                            uint32_t reported_count);

	typedef struct
	{
		uint64_t generation;     /* +1 per report */
		uint32_t desktop_width;  /* the real framebuffer (same as desktop_resized) */
		uint32_t desktop_height;
		int32_t origin_x;        /* remote coordinates of framebuffer pixel (0,0) */
		int32_t origin_y;
		/* What to show: primary first, remote coordinates (primary at 0,0); framebuffer rect
		 * of monitor i = (left - origin_x, top - origin_y, width, height). Scales and physical
		 * size are copied from the sent monitor with the same rectangle (0 if none). */
		uint32_t count;
		naru_monitor monitors[NARU_MAX_MONITORS];
		naru_monitors_source source;
		naru_monitor_verdict verdict;
		bool awaiting_server; /* a layout was sent and no desktop change arrived since; the
		                       * verdict may still change (a server that ignores a layout
		                       * never answers: give up after ~3 s) */
		uint32_t requested_count; /* the caller's last layout (set_monitors / set_monitor_layout
		                           * / naru_session_resize), 0 = never */
		naru_monitor requested[NARU_MAX_MONITORS];
		uint32_t sent_count;      /* after MaxNumMonitors / area truncation */
		naru_monitor sent[NARU_MAX_MONITORS];
		/* Raw server lists, as received (diagnostics). */
		uint32_t reset_graphics_count; /* newest ResetGraphics since the last send */
		naru_monitor reset_graphics[NARU_MAX_MONITORS];
		uint32_t layout_pdu_count;     /* Monitor Layout PDU of this connection */
		naru_monitor layout_pdu[NARU_MAX_MONITORS];
		uint32_t layouts_sent, layouts_coalesced, layouts_truncated;
	} naru_monitor_report;

	/* Any thread. False (zeroed) before the first desktop of a connection. */
	bool naru_session_get_monitor_report(naru_session* session, naru_monitor_report* out);

	/* Called (protocol or GFX channel thread, like desktop_resized) after every desktop
	 * change, ResetGraphics, Monitor Layout PDU and sent layout. `report` is valid during the
	 * call only. Set before connecting (any thread; NULL removes it). It is a separate setter,
	 * not a naru_callbacks field, so the callbacks struct keeps its layout. */
	typedef void (*naru_monitor_report_fn)(void* user, const naru_monitor_report* report);
	void naru_session_set_monitor_callback(naru_session* session, naru_monitor_report_fn fn,
	                                       void* user);

	/* ---- colour / HDR ---- (naru_colour.c, docs/handoff/hdr.md) ------------------------ */
	/* BEGIN colour section (colour-engine agent; additive only) */

	/* How the engine turns the video stream into the 8-bit sRGB framebuffer
	 * (FreeRDP patch 0011, H264_COLOUR_PATH). */
	typedef enum
	{
		NARU_COLOUR_PATH_NONE = 0,       /* no H.264/HEVC picture decoded yet */
		NARU_COLOUR_PATH_RDP = 1,        /* MS-RDPEGFX full-range BT.709 8-bit (every Windows
		                                  * stream; the stream's own colour labels are not used) */
		NARU_COLOUR_PATH_SDR_GAMUT = 2,  /* 10-bit wide-gamut SDR, gamut mapped to sRGB */
		NARU_COLOUR_PATH_HDR_TONEMAP = 3 /* PQ / HLG, tone mapped to SDR */
	} naru_colour_path;

	typedef struct
	{
		bool known;          /* an H.264/HEVC picture has been decoded (and the engine has
		                      * patch 0011); everything below is 0 otherwise */
		uint8_t bit_depth;   /* 8 or 10 */
		uint8_t chroma;      /* 1 = 4:2:0, 3 = 4:4:4 */
		bool full_range;     /* the stream's video_full_range_flag, as signalled */
		uint8_t primaries;   /* ITU-T H.273 code points as signalled (2 = unspecified): */
		uint8_t transfer;    /*   primaries 1 BT.709, 9 BT.2020, 12 P3; transfer 1 BT.709, */
		uint8_t matrix;      /*   16 PQ, 18 HLG; matrix 0 identity, 1 BT.709, 9 BT.2020 */
		bool hdr;            /* transfer is PQ or HLG */
		naru_colour_path path;
		bool hdr_output;     /* the HDR plane is being produced (see below) */
		/* For a HUD, e.g. "8-bit BT.709 SDR", "10-bit BT.2020 SDR → sRGB",
		 * "10-bit BT.2020 PQ → SDR (tone-mapped)", "10-bit BT.2020 PQ (HDR)". UTF-8. */
		char summary[64];
	} naru_colour_info;

	/* Any thread. False (zeroed) when nothing is known yet. */
	bool naru_session_get_colour_info(naru_session* session, naru_colour_info* out);

	/* The profile's HDR setting. AUTO: an HDR stream is shown as HDR where a view can (once the
	 * renderer asks for the HDR plane with naru_session_set_hdr_output) and as accurate SDR
	 * elsewhere. OFF: always SDR; the HDR plane is never produced. SDR streams are unaffected.
	 * Any thread, any time; default AUTO. */
	typedef enum
	{
		NARU_HDR_AUTO = 0,
		NARU_HDR_OFF = 1
	} naru_hdr_mode;
	void naru_session_set_hdr_mode(naru_session* session, naru_hdr_mode mode);

	/* The renderer: at least one view of this session is on a display with EDR headroom > 1
	 * and wants HDR content. With mode AUTO the engine then also produces the HDR plane for
	 * HDR / wide-gamut HEVC streams (costs a desktop-sized 8-byte-per-pixel buffer and a CPU
	 * conversion per decoded HDR frame, nothing for SDR streams). false frees the plane. Any
	 * thread. */
	void naru_session_set_hdr_output(naru_session* session, bool wanted);

	/* The HDR plane: desktop (framebuffer) sized, `stride` 32-bit words per row, two words per
	 * pixel (MTLPixelFormatRG32Uint): [0] PQ-encoded BT.2020 R'G'B' 10:10:10:2 (R bits 0-9,
	 * G 10-19, B 20-29; bits 30-31 == 3 where HDR content was written, 0 elsewhere), [1] the
	 * BGRX value the engine wrote into the SDR framebuffer at that pixel. A pixel shows HDR
	 * only while word [0] has bits 30-31 == 3 AND the SDR framebuffer still holds word [1]
	 * (anything else that drew there since, e.g. a window over the video, wins). See the
	 * composite kernel in hdr.md 3.3. */
	typedef struct
	{
		const uint32_t* texels; /* valid until naru_session_unlock_hdr_plane */
		uint32_t width, height; /* == the framebuffer of desktop_resized */
		uint32_t stride;        /* 32-bit words per row (>= 2 * width) */
		uint64_t generation;    /* +1 per change of the plane (content or size) */
		naru_rect dirty;        /* union of the areas written since the last clear */
		bool active;            /* an HDR stream wrote into it since it was (re)allocated */
	} naru_hdr_plane;

	/* Locks the plane (the GFX thread waits while it is locked: keep it short, e.g. one
	 * texture upload of the dirty rectangle). False (not locked, *out zeroed) when there is no
	 * plane. clear_dirty resets the dirty rectangle. */
	bool naru_session_lock_hdr_plane(naru_session* session, naru_hdr_plane* out,
	                                 bool clear_dirty);
	void naru_session_unlock_hdr_plane(naru_session* session);

	/* END colour section */

	/* ---- drives during a session ---- (naru_drives.c; docs/handoff/hostsetup-runtime.md) */

	/* Shares a Mac folder as a drive while the session runs (rdpdr device announce) and
	 * removes it again. Used by the remote PC setup helper for its exchange folder. The rdpdr
	 * channel must be loaded (it is when DeviceRedirection was on at connect; set it with
	 * naru_session_set(s, "FreeRDP_DeviceRedirection", "TRUE") before connecting).
	 * Names: ASCII letters, digits, '-' and '_', 1..NARU_SHARE_NAME_MAX characters (Windows
	 * shows \\tsclient\<name>). A shared folder stays shared across auto-reconnects (it is
	 * announced again on the new channel) until unshared or the session is freed.
	 * The work is done on the protocol thread; these calls wait up to timeout_ms for it
	 * (0 = do not wait: NARU_SHARE_PENDING, then poll naru_session_shared_folder_state).
	 * Call from the thread that owns the handle (not from a callback). */
#define NARU_SHARE_NAME_MAX 32
	typedef enum
	{
		NARU_SHARE_OK = 0,      /* announced (share) / removed (unshare) */
		NARU_SHARE_PENDING = 1, /* recorded; not applied yet (no channel yet, settling, timeout) */
		NARU_SHARE_INVALID = 2, /* bad name, missing folder, or the name is shared elsewhere */
		NARU_SHARE_FAILED = 3   /* the channel refused it, or it was withdrawn meanwhile */
	} naru_share_status;

	typedef enum
	{
		NARU_SHARE_STATE_NONE = 0,     /* not shared */
		NARU_SHARE_STATE_PENDING = 1,  /* wanted, not announced on the current channel */
		NARU_SHARE_STATE_ANNOUNCED = 2 /* announced to the server */
	} naru_share_state;

	naru_share_status naru_session_share_folder(naru_session* session, const char* name,
	                                            const char* path, uint32_t timeout_ms);
	naru_share_status naru_session_unshare_folder(naru_session* session, const char* name,
	                                              uint32_t timeout_ms);
	naru_share_state naru_session_shared_folder_state(naru_session* session, const char* name);
	/* The rdpdr channel is connected (devices can be announced). */
	bool naru_session_device_channel_ready(naru_session* session);

	/* Unicode keyboard events reach the server: the client asked for them (FreeRDP setting
	 * UnicodeInput) and the server advertised INPUT_FLAG_UNICODE. False when not connected.
	 * naru_send_unicode is silently dropped by the engine otherwise. */
	bool naru_session_unicode_input(naru_session* session);

	/* ---- link liveness (naru_liveness.c, docs/handoff/liveness.md) ------------------ */

	typedef enum
	{
		NARU_LIVENESS_IDLE = 0,            /* no connection yet / ended */
		NARU_LIVENESS_CONNECTING = 1,      /* a connect or reconnect attempt is running */
		NARU_LIVENESS_OK = 2,              /* the server sent something recently */
		NARU_LIVENESS_QUIET = 3,           /* silence; probing */
		NARU_LIVENESS_SUSPECT = 4,         /* probes unanswered / data unacknowledged */
		NARU_LIVENESS_DEAD = 5,            /* link declared dead, transport torn down */
		NARU_LIVENESS_WAITING_NETWORK = 6, /* reconnect paused: the Mac has no network */
		NARU_LIVENESS_BACKOFF = 7          /* reconnect: waiting before the next attempt */
	} naru_liveness_state;

	typedef struct
	{
		naru_liveness_state state;
		uint32_t last_rx_ms_ago;     /* since the server last sent anything; 0 if never */
		uint32_t probe_rtt_ms;       /* last answered probe, 0 = none */
		uint32_t tcp_rtt_ms;         /* kernel smoothed RTT of the main TCP connection */
		uint32_t dead_after_ms;      /* current silence threshold (adapts to RTT / events) */
		uint32_t heartbeat_period_s; /* server Heartbeat PDU period, 0 = none received */
		uint32_t heartbeats;         /* Heartbeat PDUs received */
		uint32_t probes_sent, probes_answered;
		bool server_answers_probes;  /* a probe on a silent link was answered at least once */
		uint32_t unacked_ms;         /* our data unacknowledged by the server's TCP for this long */
		uint32_t deaths;             /* links declared dead (this engine session) */
		uint32_t attempt;            /* current / last reconnect attempt, 0 = none */
		uint32_t attempt_elapsed_ms; /* of the running attempt, 0 if none */
		uint32_t attempt_timeouts;   /* attempts aborted by their deadline */
		uint32_t attempts_total;     /* reconnect attempts started */
		int32_t network;             /* 0 unknown, 1 up, 2 down (naru_session_network_event) */
		char stage[16];              /* running attempt's stage: "tcp", "tls", "nla", "rdp" */
		char last_death[32];         /* why the link was last declared dead */
	} naru_liveness_info;

	/* Any thread, any state. */
	bool naru_session_get_liveness(naru_session* session, naru_liveness_info* out);

	/* The liveness machinery is OFF by default until verified: NARU_LIVENESS=1 in the
	 * environment or the user default NaruLiveness = YES turns it on (read once per process).
	 * Off: FreeRDP's own auto-reconnect, no watchdog / probes / deadlines, network events
	 * ignored — the engine behaves as before. */
	bool naru_liveness_is_enabled(void);

	typedef enum
	{
		NARU_NET_PATH_UP = 1,      /* the Mac has a usable network path (again) */
		NARU_NET_PATH_DOWN = 2,    /* no usable path: reconnects wait instead of failing */
		NARU_NET_PATH_CHANGED = 3, /* interface / route / address changed while up */
		NARU_NET_WILL_SLEEP = 4,
		NARU_NET_DID_WAKE = 5
	} naru_net_event;

	/* Network / power hints from the app (NWPathMonitor, NSWorkspace). Any thread, never
	 * blocks. Connected: CHANGED / WAKE / DOWN probe the link at once with short thresholds;
	 * reconnecting: UP / CHANGED / WAKE start the next attempt now, DOWN pauses attempts
	 * ("waiting for network", attempts are not used up and the engine does not give up). */
	void naru_session_network_event(naru_session* session, naru_net_event event);

	/* ---- misc ----------------------------------------------------------------------- */

	/* FreeRDP version string, e.g. "3.34.2". */
	const char* naru_freerdp_version(void);

	/* 0 = off, 1 = errors, 2 = warnings, 3 = info, 4 = debug, 5 = trace. Global. */
	void naru_set_log_level(int level);

	/* Directory for engine state (trusted server certificates, …). Global; applies to
	 * sessions created afterwards. Default: FreeRDP's own (~/.config/Naru). */
	void naru_set_config_path(const char* path);

#ifdef __cplusplus
}
#endif

#endif /* NARU_RDP_H */
