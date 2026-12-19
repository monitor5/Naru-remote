/* Private to the NaruEngine target: hooks of naru_drives.c (folder hot-add over rdpdr) that
 * naru_session.c calls. All on the protocol thread except naru_drives_session_free. */
#ifndef NARU_DRIVES_H
#define NARU_DRIVES_H

#include "naru_internal.h"

/* ChannelConnected / ChannelDisconnected (every channel; only "rdpdr" is looked at). */
void naru_drives_channel_connected(naru_session* s, const ChannelConnectedEventArgs* e);
void naru_drives_channel_disconnected(naru_session* s, const ChannelDisconnectedEventArgs* e);

/* Applies queued share / unshare requests (protocol thread, active state). */
void naru_drives_drain(naru_session* s);

/* naru_session_free, after the protocol thread was joined: forgets the session. */
void naru_drives_session_free(naru_session* s);

#endif /* NARU_DRIVES_H */
