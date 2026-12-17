/*
 * naru_drives.c — sharing a Mac folder as a drive while a session runs (rdpdr hot-add).
 *
 * Used by the remote PC setup helper (build/handoff/hostsetup-runtime.md): its temporary
 * exchange folder is announced only while a setup flow runs and removed afterwards.
 *
 * Threading. FreeRDP's rdpdr client frees and re-creates its device manager on every channel
 * disconnect / connect (auto-reconnect, redirection, teardown), on the protocol thread. Calling
 * RdpdrRegisterDevice from another thread could race with that, so the UI thread only records
 * what it wants here; the protocol thread applies it in naru_drives_drain() (from the input
 * drain loop, active state only) and the waiting caller is woken. A folder that is wanted stays
 * wanted across reconnects: the drain announces it again on the new channel (a reconnect
 * starts with an empty device list). Removal is by name.
 *
 * State lives in a small list keyed by session (no field in naru_session, so naru_session.c
 * only needs hook calls); naru_drives_session_free() drops it.
 */
#include <errno.h>
#include <string.h>
#include <sys/stat.h>

#include <winpr/sysinfo.h>
#include <freerdp/channels/rdpdr.h>
#include <freerdp/client/rdpdr.h>
#include <freerdp/settings.h>

#include "naru_drives.h"

#define NARU_DRIVES_MAX 8
/* After an rdpdr (re)connect the channel's own thread creates its device manager; wait a moment
 * before adding devices so the announce does not overtake the channel's setup. */
#define NARU_DRIVES_SETTLE_MS 1000u

typedef struct
{
	bool used;
	bool want;       /* shared (true) or to be removed (false) */
	bool registered; /* announced on the current rdpdr channel */
	uint32_t id;     /* device id on the current channel (valid while registered) */
	uint32_t last_rc;
	char name[NARU_SHARE_NAME_MAX + 1];
	char path[1024];
} naru_drive_entry;

typedef struct naru_drives_state
{
	naru_session* s;
	RdpdrClientContext* rdpdr; /* protocol thread writes; read under g_lock */
	uint64_t rdpdr_since_ms;   /* when rdpdr connected */
	uint64_t rdpdr_generation; /* +1 per rdpdr connect */
	bool timer_armed;
	naru_drive_entry e[NARU_DRIVES_MAX];
	struct naru_drives_state* next;
} naru_drives_state;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static naru_drives_state* g_states = NULL;

/* g_lock held */
static naru_drives_state* find_state(naru_session* s, bool create)
{
	for (naru_drives_state* st = g_states; st; st = st->next)
		if (st->s == s)
			return st;
	if (!create)
		return NULL;
	naru_drives_state* st = (naru_drives_state*)calloc(1, sizeof(*st));
	if (!st)
		return NULL;
	st->s = s;
	st->next = g_states;
	g_states = st;
	return st;
}

/* g_lock held */
static naru_drive_entry* find_entry(naru_drives_state* st, const char* name)
{
	for (int i = 0; i < NARU_DRIVES_MAX; i++)
		if (st->e[i].used && strcmp(st->e[i].name, name) == 0)
			return &st->e[i];
	return NULL;
}

static bool valid_name(const char* name)
{
	const size_t n = name ? strlen(name) : 0;
	if (n == 0 || n > NARU_SHARE_NAME_MAX)
		return false;
	for (size_t i = 0; i < n; i++)
	{
		const char c = name[i];
		const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		                c == '-' || c == '_';
		if (!ok)
			return false;
	}
	return true;
}

static void wake_protocol_thread(naru_session* s)
{
	if (s->cmd.event)
		(void)SetEvent(s->cmd.event);
}

/* ---- public API (any thread but the protocol thread) --------------------------------- */

naru_share_status naru_session_share_folder(naru_session* s, const char* name, const char* path,
                                            uint32_t timeout_ms)
{
	if (!s || !valid_name(name) || !path || strlen(path) >= sizeof(((naru_drive_entry*)0)->path) ||
	    strchr(path, '"'))
		return NARU_SHARE_INVALID;
	struct stat sb;
	if (stat(path, &sb) != 0 || !S_ISDIR(sb.st_mode))
		return NARU_SHARE_INVALID;

	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, true);
	if (!st)
	{
		pthread_mutex_unlock(&g_lock);
		return NARU_SHARE_FAILED;
	}
	naru_drive_entry* e = find_entry(st, name);
	if (e && e->want && strcmp(e->path, path) != 0)
	{
		pthread_mutex_unlock(&g_lock);
		return NARU_SHARE_INVALID; /* same name, other folder: unshare first */
	}
	if (!e)
	{
		for (int i = 0; i < NARU_DRIVES_MAX && !e; i++)
			if (!st->e[i].used)
				e = &st->e[i];
		if (!e)
		{
			pthread_mutex_unlock(&g_lock);
			return NARU_SHARE_FAILED;
		}
		memset(e, 0, sizeof(*e));
		e->used = true;
		(void)strncpy(e->name, name, sizeof(e->name) - 1);
		(void)strncpy(e->path, path, sizeof(e->path) - 1);
	}
	e->want = true;
	e->last_rc = 0;
	wake_protocol_thread(s);

	naru_share_status result = NARU_SHARE_PENDING;
	const uint64_t deadline = GetTickCount64() + timeout_ms;
	for (;;)
	{
		st = find_state(s, false); /* may be gone (session freed) */
		e = st ? find_entry(st, name) : NULL;
		if (!e || !e->want)
		{
			result = NARU_SHARE_FAILED; /* removed meanwhile */
			break;
		}
		if (e->registered)
		{
			result = NARU_SHARE_OK;
			break;
		}
		if (e->last_rc != 0)
		{
			/* the channel refused it: forget the wish so it is not retried forever */
			e->want = false;
			result = NARU_SHARE_FAILED;
			wake_protocol_thread(s);
			break;
		}
		const uint64_t now = GetTickCount64();
		if (now >= deadline)
			break;
		const uint64_t left = deadline - now;
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_sec += (time_t)(left / 1000u);
		ts.tv_nsec += (long)((left % 1000u) * 1000000u);
		if (ts.tv_nsec >= 1000000000L)
		{
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		(void)pthread_cond_timedwait(&g_cond, &g_lock, &ts);
	}
	pthread_mutex_unlock(&g_lock);
	return result;
}

naru_share_status naru_session_unshare_folder(naru_session* s, const char* name,
                                              uint32_t timeout_ms)
{
	if (!s || !valid_name(name))
		return NARU_SHARE_INVALID;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, false);
	naru_drive_entry* e = st ? find_entry(st, name) : NULL;
	if (!e)
	{
		pthread_mutex_unlock(&g_lock);
		return NARU_SHARE_OK; /* not shared */
	}
	e->want = false;
	wake_protocol_thread(s);

	naru_share_status result = NARU_SHARE_PENDING;
	const uint64_t deadline = GetTickCount64() + timeout_ms;
	for (;;)
	{
		st = find_state(s, false);
		e = st ? find_entry(st, name) : NULL;
		if (!e)
		{
			result = NARU_SHARE_OK;
			break;
		}
		if (e->want)
		{
			result = NARU_SHARE_FAILED; /* shared again meanwhile */
			break;
		}
		/* No channel: nothing is announced, drop it here (the protocol thread may never run
		 * the drain again, e.g. while reconnecting or after the end). */
		if (!st->rdpdr || !e->registered)
		{
			e->used = false;
			result = NARU_SHARE_OK;
			break;
		}
		const uint64_t now = GetTickCount64();
		if (now >= deadline)
			break;
		const uint64_t left = deadline - now;
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_sec += (time_t)(left / 1000u);
		ts.tv_nsec += (long)((left % 1000u) * 1000000u);
		if (ts.tv_nsec >= 1000000000L)
		{
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		(void)pthread_cond_timedwait(&g_cond, &g_lock, &ts);
	}
	pthread_mutex_unlock(&g_lock);
	return result;
}

naru_share_state naru_session_shared_folder_state(naru_session* s, const char* name)
{
	if (!s || !name)
		return NARU_SHARE_STATE_NONE;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, false);
	naru_drive_entry* e = st ? find_entry(st, name) : NULL;
	naru_share_state r = NARU_SHARE_STATE_NONE;
	if (e && e->want)
		r = e->registered ? NARU_SHARE_STATE_ANNOUNCED : NARU_SHARE_STATE_PENDING;
	pthread_mutex_unlock(&g_lock);
	return r;
}

bool naru_session_device_channel_ready(naru_session* s)
{
	if (!s)
		return false;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, false);
	const bool ready = st && st->rdpdr != NULL;
	pthread_mutex_unlock(&g_lock);
	return ready;
}

bool naru_session_unicode_input(naru_session* s)
{
	if (!s || !atomic_load(&s->connected) || !s->context || !s->context->settings)
		return false;
	return freerdp_settings_get_bool(s->context->settings, FreeRDP_UnicodeInput) ? true : false;
}

/* ---- protocol thread hooks ------------------------------------------------------------- */

void naru_drives_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e)
{
	if (!s || !e || !e->name || strcmp(e->name, RDPDR_SVC_CHANNEL_NAME) != 0)
		return;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, true);
	if (st)
	{
		st->rdpdr = (RdpdrClientContext*)e->pInterface;
		st->rdpdr_since_ms = GetTickCount64();
		st->rdpdr_generation++;
		st->timer_armed = false;
		for (int i = 0; i < NARU_DRIVES_MAX; i++)
			st->e[i].registered = false; /* a new channel starts with an empty device list */
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
	wake_protocol_thread(s);
}

void naru_drives_channel_disconnected(naru_session* s, const ChannelDisconnectedEventArgs* e)
{
	if (!s || !e || !e->name || strcmp(e->name, RDPDR_SVC_CHANNEL_NAME) != 0)
		return;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, false);
	if (st)
	{
		st->rdpdr = NULL;
		st->timer_armed = false;
		for (int i = 0; i < NARU_DRIVES_MAX; i++)
		{
			st->e[i].registered = false;
			if (st->e[i].used && !st->e[i].want)
				st->e[i].used = false; /* removal done: the channel is gone */
		}
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
}

static uint64_t naru_drives_settle_timer(rdpContext* context, void* userdata, FreeRDP_TimerID id,
                                         uint64_t timestamp, uint64_t interval)
{
	(void)context;
	(void)id;
	(void)timestamp;
	(void)interval;
	naru_session* s = (naru_session*)userdata;
	pthread_mutex_lock(&g_lock);
	naru_drives_state* st = find_state(s, false);
	if (st)
		st->timer_armed = false;
	pthread_mutex_unlock(&g_lock);
	wake_protocol_thread(s); /* the loop runs the drain */
	return 0; /* one shot */
}

void naru_drives_drain(naru_session* s)
{
	if (!s || !s->context || !freerdp_is_active_state(s->context))
		return;

	for (int guard = 0; guard < NARU_DRIVES_MAX * 2; guard++)
	{
		/* pick one piece of work under the lock, do it without the lock */
		enum
		{
			NONE,
			ADD,
			REMOVE
		} work = NONE;
		RdpdrClientContext* rdpdr = NULL;
		char name[NARU_SHARE_NAME_MAX + 1] = { 0 };
		char path[1024] = { 0 };
		uint32_t id = 0;
		uint64_t generation = 0;

		pthread_mutex_lock(&g_lock);
		naru_drives_state* st = find_state(s, false);
		if (!st || !st->rdpdr || !st->rdpdr->RdpdrRegisterDevice || !st->rdpdr->RdpdrUnregisterDevice)
		{
			pthread_mutex_unlock(&g_lock);
			return;
		}
		const uint64_t now = GetTickCount64();
		const bool settled = now - st->rdpdr_since_ms >= NARU_DRIVES_SETTLE_MS;
		bool waiting = false;
		for (int i = 0; i < NARU_DRIVES_MAX && work == NONE; i++)
		{
			naru_drive_entry* e = &st->e[i];
			if (!e->used)
				continue;
			if (e->want && !e->registered && e->last_rc == 0)
			{
				if (!settled)
				{
					waiting = true;
					continue;
				}
				work = ADD;
			}
			else if (!e->want && e->registered)
				work = REMOVE;
			else if (!e->want)
			{
				e->used = false; /* never announced on this channel */
				pthread_cond_broadcast(&g_cond);
				continue;
			}
			else
				continue;
			memcpy(name, e->name, sizeof(name));
			memcpy(path, e->path, sizeof(path));
			id = e->id;
		}
		rdpdr = st->rdpdr;
		generation = st->rdpdr_generation;
		if (work == NONE && waiting && !st->timer_armed)
		{
			const uint64_t left = NARU_DRIVES_SETTLE_MS - (now - st->rdpdr_since_ms);
			if (freerdp_timer_add(s->context, (left + 10) * 1000000ull, naru_drives_settle_timer, s,
			                      true) != 0)
				st->timer_armed = true;
		}
		pthread_mutex_unlock(&g_lock);

		if (work == NONE)
			return;

		UINT rc = CHANNEL_RC_OK;
		uint32_t new_id = 0;
		if (work == ADD)
		{
			const char* args[] = { name, path };
			RDPDR_DEVICE* d = freerdp_device_new(RDPDR_DTYP_FILESYSTEM, ARRAYSIZE(args), args);
			if (!d)
				rc = CHANNEL_RC_NO_MEMORY;
			else
			{
				rc = rdpdr->RdpdrRegisterDevice(rdpdr, d, &new_id);
				freerdp_device_free(d);
			}
			if (rc != CHANNEL_RC_OK)
				WLog_WARN("com.naru.drives", "sharing \"%s\" failed: %" PRIu32, name, rc);
		}
		else
		{
			const uint32_t ids[] = { id };
			rc = rdpdr->RdpdrUnregisterDevice(rdpdr, 1, ids);
			if (rc != CHANNEL_RC_OK)
				WLog_WARN("com.naru.drives", "removing \"%s\" failed: %" PRIu32, name, rc);
		}

		pthread_mutex_lock(&g_lock);
		st = find_state(s, false);
		naru_drive_entry* e = st ? find_entry(st, name) : NULL;
		if (st && e && st->rdpdr_generation == generation)
		{
			if (work == ADD)
			{
				if (rc == CHANNEL_RC_OK)
				{
					e->registered = true;
					e->id = new_id;
					if (!e->want)
						; /* unshare arrived meanwhile: the next round removes it */
				}
				else
					e->last_rc = rc ? rc : 1;
			}
			else
			{
				e->registered = false;
				if (!e->want)
					e->used = false;
			}
		}
		pthread_cond_broadcast(&g_cond);
		pthread_mutex_unlock(&g_lock);
	}
}

void naru_drives_session_free(naru_session* s)
{
	pthread_mutex_lock(&g_lock);
	naru_drives_state** link = &g_states;
	while (*link)
	{
		if ((*link)->s == s)
		{
			naru_drives_state* dead = *link;
			*link = dead->next;
			free(dead);
			break;
		}
		link = &(*link)->next;
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
}
