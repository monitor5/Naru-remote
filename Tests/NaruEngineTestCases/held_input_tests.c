/* Input held across engine sessions (architecture.md §6 latent bug 2): a button or key the server
 * was told is down must end released when the app replaces the engine session (quiet reconnect,
 * display-mode switch, network retry) instead of the engine reconnecting by itself. The
 * protocol thread is simulated: pop + note as naru_cmd_drain does. No network.
 * Run by Tests/NaruEngineTests. */
#include <stdio.h>
#include <string.h>
#include <freerdp/input.h>
#include "naru_internal.h"
#include "naru_input.h"
#include "NaruEngineTestCases.h"

static int fails = 0, checks = 0;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

/* what the protocol thread of a connected session does with queued input */
static void drain(naru_session* s)
{
	naru_cmd batch[64];
	pthread_mutex_lock(&s->cmd.lock);
	const uint32_t n = naru_ring_pop(&s->cmd, batch, 64, 0);
	for (uint32_t i = 0; i < n; i++)
		naru_input_sent_note(s->input_sent, &batch[i]);
	pthread_mutex_unlock(&s->cmd.lock);
}

static bool has(const naru_cmd* rel, uint32_t n, uint8_t type, uint16_t flags, uint32_t code)
{
	for (uint32_t i = 0; i < n; i++)
		if (rel[i].type == type && rel[i].flags == flags && rel[i].code == code)
			return true;
	return false;
}

int naru_test_held_input(int* out_checks)
{
	fails = 0; checks = 0;

	/* the old engine session: connected, a drag started (button down) with Ctrl held, both sent */
	naru_session* old = naru_session_new(NULL);
	CHECK(old != NULL);
	if (!old) { *out_checks = checks; return fails; }
	atomic_store(&old->connected, true);
	naru_send_focus_in(old, 0x4);
	naru_send_scancode(old, 0x1D, true, false);
	naru_send_mouse_button(old, NARU_BUTTON_LEFT, true, 100, 200);
	naru_send_mouse_button(old, NARU_BUTTON_BACK, true, 100, 200);
	drain(old);
	CHECK(naru_input_sent_any_down(old->input_sent));
	/* the window lost focus right before the quiet reconnect: the Ctrl up is queued, not sent */
	naru_send_scancode(old, 0x1D, false, false);
	naru_send_scancode(old, 0x1E, true, false); /* a press that never went out */
	CHECK(old->cmd.count == 2);

	/* the app closes the old session: nothing queued may go out any more */
	naru_session_disconnect(old);
	CHECK(old->cmd.count == 0);
	naru_send_mouse_button(old, NARU_BUTTON_LEFT, false, 1, 1); /* refused: not connected */
	CHECK(old->cmd.count == 0);
	naru_held_input* held = naru_session_copy_held_input(old);
	CHECK(held != NULL);
	naru_session_free(old);

	/* the new engine session (same Windows session) starts out releasing it */
	naru_session* fresh = naru_session_new(NULL);
	CHECK(fresh != NULL);
	if (!fresh) { naru_held_input_free(held); *out_checks = checks; return fails; }
	CHECK(!fresh->cmd.resync_wanted && !naru_input_sent_any_down(fresh->input_sent));
	naru_session_inherit_held_input(fresh, held);
	naru_held_input_free(held);
	CHECK(fresh->cmd.resync_wanted);
	CHECK(naru_input_sent_any_down(fresh->input_sent));
	naru_cmd rel[NARU_INPUT_RELEASE_MAX];
	const uint32_t n = naru_input_sent_releases(fresh->input_sent, rel, NARU_INPUT_RELEASE_MAX);
	CHECK(n == 3); /* Ctrl up, button 1 up, xbutton 1 up; no focus-in (the view sends its own) */
	CHECK(has(rel, n, NARU_CMD_SCANCODE, 0, 0x1D));
	CHECK(has(rel, n, NARU_CMD_MOUSE, PTR_FLAGS_BUTTON1, 0));
	CHECK(has(rel, n, NARU_CMD_XMOUSE, PTR_XFLAGS_BUTTON1, 0));
	CHECK(!has(rel, n, NARU_CMD_SCANCODE, 0, 0x1E));
	for (uint32_t i = 0; i < n; i++)
		if (rel[i].type == NARU_CMD_MOUSE)
			CHECK(rel[i].x == 100 && rel[i].y == 200); /* released where it was pressed */

	/* nothing held: no copy; inheriting NULL is a no-op */
	naru_session* idle = naru_session_new(NULL);
	CHECK(idle != NULL);
	if (idle)
	{
		naru_session_disconnect(idle);
		CHECK(naru_session_copy_held_input(idle) == NULL);
		naru_session_inherit_held_input(idle, NULL);
		CHECK(!idle->cmd.resync_wanted);
		naru_session_free(idle);
	}
	/* a copy of the fresh session (not connected yet, nothing released) still carries it: a
	 * connect that fails hands it on to the next attempt */
	naru_session_disconnect(fresh);
	naru_held_input* again = naru_session_copy_held_input(fresh);
	CHECK(again != NULL);
	naru_held_input_free(again);
	naru_session_free(fresh);

	printf("held input: %d checks, %d failures\n", checks, fails);
	*out_checks = checks;
	return fails;
}
