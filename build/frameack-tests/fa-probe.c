/* fa-probe: headless, input-free client for the frame-ack tests on the real host
 * (build/frameack-tests/winhost-frameack.sh). Prints one stats line per second.
 *   fa-probe SECONDS USER -- FreeRDP options...   (password from env FA_PASS, never printed) */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "NaruRDP.h"

static volatile int g_state = 0;
static void on_state(void* u, naru_state st, const naru_disconnect_info* m) { (void)u; (void)m; g_state = st; printf("state: %d\n", st); fflush(stdout); }
static naru_cert_decision on_cert(void* u, const naru_certificate* c) { (void)u; (void)c; return NARU_CERT_TRUST_ONCE; }

int main(int argc, char** argv)
{
	if (argc < 4) return 2;
	const int secs = atoi(argv[1]);
	const char* user = argv[2];
	int i = 3;
	if (strcmp(argv[i], "--") == 0) i++;
	naru_callbacks cb = { 0 };
	cb.state_changed = on_state;
	cb.verify_certificate = on_cert;
	naru_session* s = naru_session_new(&cb);
	char err[256] = { 0 };
	if (!naru_session_apply_args(s, argc - i, (const char* const*)&argv[i], err, sizeof(err)))
	{
		fprintf(stderr, "bad args %s\n", err);
		return 2;
	}
	naru_session_set_credentials(s, user, NULL, getenv("FA_PASS"));
	naru_session_set_display(s, 1920, 1080, 100, 100);
	if (!naru_session_connect(s)) return 1;
	for (int t = 1; t <= secs; t++)
	{
		sleep(1);
		naru_stats st;
		if (naru_session_get_stats(s, &st))
			printf("[%3d] stats: %s %s rtt=%ums bw=%ukbps fps=%.1f dec=%.2fms gfx=%ukbps frames=%llu "
			       "fack=%u/%u sw=%u q=%ums\n",
			       t, st.transport, st.graphics, st.rtt_ms, st.bandwidth_kbps, st.fps, st.decode_ms,
			       st.graphics_kbps, (unsigned long long)st.frames_decoded, st.frame_ack_policy,
			       st.frame_ack_mode, st.frame_ack_switches, st.frame_queue_ms);
		fflush(stdout);
	}
	naru_session_disconnect(s);
	sleep(1);
	naru_session_free(s);
	return 0;
}
