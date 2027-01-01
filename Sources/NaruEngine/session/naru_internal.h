/* Private to the NaruEngine target. */
#ifndef NARU_INTERNAL_H
#define NARU_INTERNAL_H

#include <pthread.h>
#include <stdatomic.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/disp.h>
#include <freerdp/timer.h>

#include "NaruRDP.h"

typedef struct naru_clipboard naru_clipboard;

/* ---- engine statistics state (naru_stats.c) ------------------------------------------ */

#define NARU_STATS_CODEC_SLOTS 24

typedef struct
{
	/* Snapshot handed out by naru_session_get_stats(); guarded by lock. */
	pthread_mutex_t lock;
	naru_stats snapshot;

	/* Protocol thread only. */
	FreeRDP_TimerID timer;
	uint64_t prev_codec_bytes[NARU_STATS_CODEC_SLOTS];
	int current_codec; /* slot index, -1 before any graphics */
	uint64_t prev_time_ns;  /* time of the previous refresh, 0 = none yet */
	uint64_t prev_frames;
	uint64_t prev_decode_ns;
	uint64_t prev_tcp_in, prev_tcp_out;
	uint64_t prev_udp_in, prev_udp_out;
	uint64_t prev_dvc_tcp;
	int udp_verdict; /* naru_udp_verdict in naru_stats.c */

	/* Written from the protocol / channel threads, read in the refresh (relaxed atomics). */
	_Atomic uint64_t codec_bytes[NARU_STATS_CODEC_SLOTS];
	_Atomic uint64_t gfx_frames;
	_Atomic uint64_t paint_frames;
	_Atomic uint64_t decode_ns;   /* time spent in the decoding callbacks */
	_Atomic uint64_t dvc_tcp_bytes; /* drdynvc static channel bytes on the main connection */
	_Atomic uint32_t reconnects;  /* successful auto-reconnects */
	_Atomic uint32_t gfx_caps_version; /* 0 = no confirmed RDPGFX caps */
	atomic_int hw_decode;              /* -1 unknown, 0 software, 1 hardware */
	_Atomic uint32_t hw_check_countdown;
	atomic_bool gfx_restarted; /* a new RDPGFX channel: forget the old codec in the refresh */
	_Atomic uint32_t desktop_width;
	_Atomic uint32_t desktop_height;
	_Atomic uint32_t desktop_scale; /* last resize request, 0 = use settings */
	/* Negotiated audio formats (AudioFormatChanged, channel threads), 0 = none: wFormatTag << 48
	 * | nChannels << 40 | nSamplesPerSec << 16 | kbit/s */
	_Atomic uint64_t audio_out;
	_Atomic uint64_t audio_in;
	/* Codec failure handling (naru_stats.c, "codec failures"; codec-verification.md).
	 * Graphics / protocol thread writes, relaxed reads in the refresh. */
	_Atomic uint64_t codec_failures;          /* video commands whose decode failed */
	_Atomic uint32_t codec_failures_run;      /* consecutive failures, 0 after a good frame */
	_Atomic uint32_t codec_failures_run_max;  /* longest run this session */
	_Atomic uint32_t last_failed_codec;       /* RDPGFX codecId of the last failure, 0 = none */
	_Atomic uint32_t gfx_channel_closed;      /* RDPGFX closed while connected (frozen picture) */
	_Atomic uint32_t refresh_requests;        /* Refresh Rect PDUs sent after failures */
	atomic_bool refresh_wanted;               /* set by the graphics thread, sent by the timer */
	uint64_t last_refresh_ms;                 /* protocol thread only */
	uint32_t refresh_in_run;                  /* protocol thread only */
} naru_stats_state;

/* ---- main thread -> protocol thread requests (naru_session.c) ------------------------ */

typedef enum
{
	NARU_CMD_SCANCODE = 1,
	NARU_CMD_UNICODE,
	NARU_CMD_MOUSE,
	NARU_CMD_XMOUSE,
	NARU_CMD_FOCUS,
	NARU_CMD_PAUSE
} naru_cmd_type;

typedef struct
{
	uint8_t type; /* naru_cmd_type */
	bool down;
	bool repeat;
	uint16_t flags;
	uint16_t x, y;
	uint32_t code;
	uint64_t queued_ms; /* when it was queued (input safety stats, naru_input.c) */
} naru_cmd;

#define NARU_CMD_CAPACITY 2048u

typedef struct
{
	pthread_mutex_t lock;
	HANDLE event; /* manual reset; set while there is work for the protocol thread */
	naru_cmd ring[NARU_CMD_CAPACITY];
	uint32_t head;  /* index of the oldest entry */
	uint32_t count; /* entries in ring */
	uint32_t dropped;
	/* input safety (naru_input.c, liveness.md §input): under lock */
	uint32_t max_count;       /* highest occupancy seen */
	uint32_t wait_max_ms;     /* longest push → send wait */
	uint64_t dropped_total;   /* events dropped (moves first; never a release) */
	uint64_t evicted;         /* older presses / moves pushed out to keep a release */
	uint32_t resyncs;         /* "release everything" passes sent */
	bool resync_wanted;       /* send releases for what the server believes is down */
	bool layout_pending;
	DISPLAY_CONTROL_MONITOR_LAYOUT layout;
	/* Output suppression the UI wants: -1 = never set, 0 = show, 1 = suppress. */
	atomic_int want_suppress;
	/* Suppress Output pacing (naru_apply_suppress): when the wish last changed and when the
	 * desktop last changed (GetTickCount64 ms); a retry timer is armed (protocol thread). */
	_Atomic uint64_t want_suppress_changed_ms;
	_Atomic uint64_t desktop_changed_ms;
	uint64_t suppress_retry_due_ms; /* 0 = no retry timer pending */
} naru_cmd_queue;

/* ---- monitors state (naru_monitors.c) ----------------------------------------------- */

typedef struct
{
	pthread_mutex_t lock; /* guards the fields up to the next comment */
	naru_monitor_report_fn fn;
	void* user;
	naru_monitor requested[NARU_MAX_MONITORS];
	uint32_t requested_count;
	naru_monitor sent[NARU_MAX_MONITORS];
	uint32_t sent_count;
	bool awaiting;
	naru_monitor rg[NARU_MAX_MONITORS]; /* newest ResetGraphics since the last send */
	uint32_t rg_count;
	naru_monitor pdu[NARU_MAX_MONITORS]; /* Monitor Layout PDU of this connection */
	uint32_t pdu_count;
	uint32_t desktop_w, desktop_h;
	uint64_t generation;
	uint32_t sends, coalesced, truncated;

	/* guarded by session->cmd.lock */
	naru_monitor pending[NARU_MAX_MONITORS];
	uint32_t pending_count;

	/* guarded by session->disp_lock */
	uint32_t area_a, area_b;

	/* protocol thread only */
	uint64_t last_send_ns;
	uint64_t retry_armed_ns; /* 0 = no retry timer */
} naru_monitor_state;

/* ---- frame acknowledgement state (naru_frameack.c, docs/handoff/frame-ack.md) ------- */

/* policies ("/naru-frameack:off|ack|early|suspend|auto", env NARU_FRAMEACK) */
#define NARU_FRAMEACK_OFF 0
#define NARU_FRAMEACK_ACK 1
#define NARU_FRAMEACK_EARLY 2
#define NARU_FRAMEACK_SUSPEND 3
#define NARU_FRAMEACK_AUTO 4
#define NARU_FRAMEACK_DEFAULT_POLICY NARU_FRAMEACK_OFF /* orchestrator: stays off until verified on the real host */
#define NARU_FA_QRING 32

typedef struct
{
	/* set before connecting (apply_args) */
	int policy;
	bool policy_set;
	/* drdynvc thread (set in channel_connected, which precedes the channel's traffic) */
	int policy_eff;
	bool active, own_acks;
	uint32_t total_decoded, last_frame_id;
	bool have_frame_id;
	uint64_t frame_start_ms;
	int64_t base_cur, base_prev;
	uint64_t bucket_start_ms;
	uint32_t q_ring[NARU_FA_QRING];
	uint32_t q_head, q_n;
	uint64_t busy_ms, busy_window_start_ms;
	double busy_frac;
	uint64_t next_decision_ms, good_since_ms, backoff_until_ms, backoff_ms;
	uint32_t ts_valid, ts_invalid;
	uint32_t rtt_on, rtt_off, bw_min, q_on, q_off, test_slow_ms;
	/* protocol thread -> drdynvc thread */
	_Atomic uint32_t rtt_ms, bw_kbps;
	/* drdynvc thread -> stats */
	_Atomic uint32_t mode; /* NARU_FRAMEACK_MODE_* (NaruRDP.h) */
	_Atomic uint32_t policy_out, switches, q_last_ms, q_p90_ms;
} naru_frameack_state;

/* naru_session_apply_args: "/naru-frameack:<policy>", consumed */
bool naru_frameack_take_arg(naru_session* s, const char* arg);
/* after naru_stats_channel_connected: wraps OnOpen / StartFrame / EndFrame of RDPGFX */
void naru_frameack_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e);
/* stats refresh (protocol thread): link values in, frame_ack_* / frame_queue_ms out */
void naru_frameack_refresh(naru_session* s, naru_stats* o);

/* FreeRDP allocates this (ContextSize) — rdpClientContext must stay first. */
typedef struct
{
	rdpClientContext common;
	naru_session* session;
} naru_context;

struct naru_session
{
	naru_callbacks cb;
	rdpContext* context; /* really a naru_context */

	pthread_t thread;
	bool thread_started;

	_Atomic int state; /* naru_state */
	atomic_bool user_abort;
	atomic_bool connected; /* input may be sent */

	/* Display Control channel; guarded by disp_lock. */
	pthread_mutex_t disp_lock;
	DispClientContext* disp;
	bool disp_caps_received;
	uint32_t disp_max_monitors;

	/* Clipboard bridge (naru_clipboard.m). NULL while the channel is down. */
	pthread_mutex_t clip_lock;
	naru_clipboard* clipboard;

	/* Last framebuffer announced through desktop_resized (protocol thread only). */
	const uint8_t* announced_fb;
	int32_t announced_w;
	int32_t announced_h;

	/* Scratch buffer for pointer conversion (protocol thread only). */
	uint8_t* pointer_buf;
	size_t pointer_cap;

	/* Input / resize / suppress-output requests from other threads; the protocol thread
	 * is the only one that talks to FreeRDP (a reconnect or teardown frees what they use). */
	naru_cmd_queue cmd;
	/* What the server was last told is held down (protocol thread only; naru_input.c). */
	struct naru_input_sent* input_sent;

	/* Engine statistics (naru_stats.c). */
	naru_stats_state stats;

	/* Multi-monitor layout state (naru_monitors.c). */
	naru_monitor_state mon;

	/* AV1 policy from "/naru-av1:" (naru_codec.c): 0 off (default), 1 auto, 2 on. */
	int av1_policy;

	/* RDPGFX frame acknowledgement policy (naru_frameack.c). */
	naru_frameack_state frameack;

	/* Link liveness (naru_liveness.c / naru_liveness.h). */
	struct naru_liveness* live;
};

static inline naru_session* naru_from_context(rdpContext* context)
{
	return context ? ((naru_context*)context)->session : NULL;
}

/* ---- the session core, split over several files (architecture.md 4.1) --------------- */
/* These were static functions of one naru_session.c; names, threads and locking unchanged. */

/* naru_session.c: state changes and status text go to the callbacks. */
void naru_set_state(naru_session* s, naru_state state, const naru_disconnect_info* info);
void naru_status(naru_session* s, const char* message);

/* naru_gdi.c: graphics, pointer and keyboard-indicator callbacks (installed in PostConnect). */
void naru_announce_desktop(naru_session* s);
BOOL naru_begin_paint(rdpContext* context);
BOOL naru_end_paint(rdpContext* context);
BOOL naru_desktop_resize(rdpContext* context);
BOOL naru_play_sound(rdpContext* context, const PLAY_SOUND_UPDATE* play_sound);
BOOL naru_set_keyboard_indicators(rdpContext* context, UINT16 led_flags);
BOOL naru_set_keyboard_ime_status(rdpContext* context, UINT16 imeId, UINT32 imeState,
                                  UINT32 imeConvMode);
void naru_register_pointer(rdpGraphics* graphics);

/* channels/naru_channels.c: PubSub handlers (subscribed in PreConnect). */
void naru_on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e);
void naru_on_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e);
#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
void naru_on_audio_format(void* ctx, const AudioFormatChangedEventArgs* e);
#endif

/* naru_cmdq.c: the main thread -> protocol thread request queue. */
bool naru_cmd_init(naru_cmd_queue* q);
void naru_cmd_destroy(naru_cmd_queue* q);
void naru_cmd_wake(naru_cmd_queue* q);
void naru_cmd_push(naru_session* s, const naru_cmd* c);
void naru_cmd_clear_input(naru_session* s);
bool naru_input_trace(void); /* NARU_INPUT_TRACE=1 */
void naru_cmd_drain(naru_session* s); /* protocol thread, while connected */

/* naru_connect.c: FreeRDP client entry points and the keepalive of client_auto_reconnect_ex. */
BOOL naru_client_global_init(void);
void naru_client_global_uninit(void);
BOOL naru_client_new(freerdp* instance, rdpContext* context);
void naru_client_free(freerdp* instance, rdpContext* context);
int naru_client_start(rdpContext* context);
int naru_client_stop(rdpContext* context);
BOOL naru_reconnect_keepalive(freerdp* instance);

/* naru_thread.c: the protocol thread (pthread_create in naru_session_connect). */
void* naru_thread_main(void* arg);

/* ---- clipboard bridge, implemented in naru_clipboard.m ---------------------------- */

/* Called on the protocol thread when the cliprdr channel connects / disconnects.
 * attach returns a new bridge object that owns all pasteboard state; detach destroys it. */
naru_clipboard* naru_clipboard_attach(naru_session* session, CliprdrClientContext* cliprdr);
void naru_clipboard_detach(naru_clipboard* clipboard, CliprdrClientContext* cliprdr);

/* Called from naru_clipboard_local_changed() with clip_lock held. */
void naru_clipboard_notify_local_change(naru_clipboard* clipboard);

/* The connection dropped and an auto-reconnect is starting: fail pending remote fetches
 * now instead of letting a paste wait out its time limit. Called with clip_lock held. */
void naru_clipboard_link_down(naru_clipboard* clipboard);

/* ---- image scaling, implemented in naru_image_scale.c -------------------------------- */

/* Registers an Accelerate-based scaler with FreeRDP (our build has no swscale / cairo).
 * FreeRDP only offers the RDPGFX 10.7+/11.x capability sets — and with them HEVC — when
 * image scaling is available. Called once from global init, before any session exists. */
void naru_register_image_scaler(void);

/* ---- codec policy, implemented in naru_codec.c --------------------------------------- */

/* After the command line was parsed: settings it cannot express (true AVC420 = RDPGFX 8.1). */
void naru_codec_apply_policy(naru_session* s);
/* naru_session_apply_args: true if arg is Naru's own ("/naru-av1:off|auto|on"), consumed. */
bool naru_codec_take_arg(naru_session* s, const char* arg);
/* pre_connect: the AV1 decision (needs the connect-time desktop size). */
void naru_codec_pre_connect(naru_session* s);

/* ---- engine statistics, implemented in naru_stats.c ---------------------------------- */

/* naru_session_new / naru_session_free (any thread, no session running). */
void naru_stats_init(naru_session* s);
void naru_stats_destroy(naru_session* s);
/* ClientNew (instance created, any thread): wraps instance->ReceiveChannelData. */
void naru_stats_client_new(freerdp* instance);
/* PostConnect after gdi_init and our update callbacks (protocol thread): wraps the legacy
 * SurfaceBits / BitmapUpdate callbacks, starts the refresh timer, takes a first sample. */
void naru_stats_post_connect(naru_session* s);
/* PostDisconnect (protocol thread): stops the timer, clears the snapshot. */
void naru_stats_post_disconnect(naru_session* s);
/* Channel events, after FreeRDP's own handler ran (connected) / before it runs (disconnected).
 * Wraps / unwraps the RDPGFX callbacks that gdi_graphics_pipeline_init installed. */
void naru_stats_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e);
void naru_stats_channel_disconnected(naru_session* s, const ChannelDisconnectedEventArgs* e);
/* Hot-path notes: one relaxed atomic each. */
void naru_stats_note_paint(naru_session* s);
void naru_stats_note_desktop(naru_session* s, uint32_t width, uint32_t height);
void naru_stats_note_scale(naru_session* s, uint32_t desktop_scale);
void naru_stats_note_reconnect(naru_session* s);
#if defined(FREERDP_HAVE_AUDIO_FORMAT_EVENT)
void naru_stats_audio_format(naru_session* s, const AudioFormatChangedEventArgs* e);
#endif

/* ---- multi-monitor, implemented in naru_monitors.c ----------------------------------- */
/* Hooks called from naru_session.c (each marked "monitors" there). */
void naru_monitors_init(naru_session* s);    /* naru_session_new */
void naru_monitors_destroy(naru_session* s); /* naru_session_free */
/* PreConnect: installs update->RemoteMonitors (server Monitor Layout PDU). */
void naru_monitors_pre_connect(naru_session* s);
/* After FreeRDP's channel handler + stats: wraps RDPGFX ResetGraphics (chained). */
void naru_monitors_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e);
/* Display Control caps arrived (after disp_lock was released). */
void naru_monitors_note_caps(naru_session* s, uint32_t max_monitors, uint32_t area_a,
                             uint32_t area_b);
/* naru_announce_desktop, after desktop_resized (protocol or GFX thread). */
void naru_monitors_desktop_changed(naru_session* s, uint32_t width, uint32_t height);
/* naru_cmd_drain (protocol thread, connected): sends a queued layout. */
void naru_monitors_drain(naru_session* s);
/* naru_session_resize with cmd.lock held: a single-monitor resize replaces a queued layout
 * and becomes the requested layout. */
void naru_monitors_note_resize_locked(naru_session* s, const DISPLAY_CONTROL_MONITOR_LAYOUT* l);
/* protocol thread: a one-monitor layout (naru_session_resize) went out */
void naru_monitors_note_single_sent(naru_session* s);
/* protocol thread: a layout went out < 2 s ago and the server has not changed the desktop
 * yet — it is about to deactivate / reactivate the session (hold Suppress Output) */
bool naru_monitors_reactivation_expected(naru_session* s);

#endif /* NARU_INTERNAL_H */
