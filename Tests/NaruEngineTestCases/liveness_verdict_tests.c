/* Unit tests of the liveness verdict (Sources/NaruEngine/session/naru_liveness_verdict.c), the
 * pure decision part of naru_liveness_tick: thresholds, probe bookkeeping and the verdict of
 * docs/handoff/liveness.md 3.2-3.3. Table-driven cases, then a differential check against a
 * transcription of the decision code as it was inside naru_liveness_tick before the extraction
 * (naru_liveness.c:788-883 at 32808a8). Run by Tests/NaruEngineTests. */
#include <stdio.h>
#include <string.h>
#include "naru_liveness_verdict.h"
#include "NaruEngineTestCases.h"

static int fails = 0, checks = 0;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

#define T0 1000000ull /* an arbitrary "now" far from 0 */

static naru_lv_inputs base(void)
{
	naru_lv_inputs in;
	memset(&in, 0, sizeof(in));
	in.now_ms = T0;
	in.last_rx_ms = T0;
	in.have_tcp_info = true;
	in.tcp_srtt_ms = 0;
	in.tcp_rto_ms = 200;
	return in;
}

static naru_lv_outputs run(const naru_lv_inputs* in)
{
	naru_lv_outputs o;
	memset(&o, 0xA5, sizeof(o)); /* every field must be written */
	naru_liveness_verdict(in, &o);
	return o;
}

/* ---- thresholds (liveness.md 3.2, 3.3) ------------------------------------------------- */
typedef struct
{
	const char* name;
	bool accel, have_ti;
	uint32_t srtt, rto, autodetect, hb;
	uint32_t probe_after, probe_timeout, dead_after, kernel_dead_after;
} thr_case;

static const thr_case thr[] = {
	/* normal: probe after 3 s, timeout clamp(4 RTT + 1 s, 2..8 s), dead after max(8 s, 3 s + 2 timeouts + 0.5 s) */
	{ "lan", false, true, 0, 200, 0, 0, 3000, 2000, 8000, 8000 },
	{ "rtt 100", false, true, 100, 300, 0, 0, 3000, 2000, 8000, 8000 },
	{ "rtt 600", false, true, 600, 800, 0, 0, 3000, 3400, 10300, 10300 },
	{ "autodetect rtt wins", false, true, 600, 800, 650, 0, 3000, 3600, 10700, 10700 },
	{ "kernel rtt wins", false, true, 650, 800, 600, 0, 3000, 3600, 10700, 10700 },
	{ "rtt 2 s: timeout cap 8 s", false, true, 2000, 2500, 0, 0, 3000, 8000, 19500, 19500 },
	{ "big rto: kernel 3 rto", false, true, 100, 4000, 0, 0, 3000, 2000, 8000, 12000 },
	{ "no tcp info: rto 1 s", false, false, 999, 999, 0, 0, 3000, 2000, 8000, 8000 },
	/* heartbeat: at least period + timeout */
	{ "hb 1 s", false, true, 0, 200, 0, 1, 3000, 2000, 8000, 8000 },
	{ "hb 10 s", false, true, 0, 200, 0, 10, 3000, 2000, 12000, 12000 },
	/* accelerated (after a network event): probe after 0.5 s, timeout clamp(3 RTT + 0.5 s, 1..6 s),
	 * dead after 2 timeouts but 3 heartbeat periods, kernel clamp(max(4 RTT + 1 s, 2 rto), 2.5..8 s) */
	{ "accel lan", true, true, 0, 200, 0, 0, 500, 1000, 2000, 2500 },
	{ "accel rtt 600", true, true, 600, 800, 0, 0, 500, 2300, 4600, 3400 },
	{ "accel rtt 2 s", true, true, 2000, 2500, 0, 0, 500, 6000, 12000, 8000 },
	{ "accel hb 1 s", true, true, 0, 200, 0, 1, 500, 1000, 3000, 2500 },
	{ "accel no tcp info", true, false, 0, 0, 0, 0, 500, 1000, 2000, 2500 },
};

static void test_thresholds(void)
{
	for (size_t i = 0; i < sizeof(thr) / sizeof(thr[0]); i++)
	{
		const thr_case* c = &thr[i];
		naru_lv_inputs in = base();
		in.accel_until_ms = c->accel ? T0 + 1 : T0; /* accel while now < accel_until */
		in.have_tcp_info = c->have_ti;
		in.tcp_srtt_ms = c->srtt;
		in.tcp_rto_ms = c->rto;
		in.autodetect_rtt_ms = c->autodetect;
		in.hb_period_s = c->hb;
		const naru_lv_outputs o = run(&in);
		checks++;
		if (o.accel != c->accel || o.probe_after_ms != c->probe_after ||
		    o.probe_timeout_ms != c->probe_timeout || o.dead_after_ms != c->dead_after ||
		    o.kernel_dead_after_ms != c->kernel_dead_after)
		{
			fails++;
			printf("FAIL thresholds %s: accel %d after %u timeout %u dead %u kernel %u\n", c->name,
			       o.accel, o.probe_after_ms, o.probe_timeout_ms, o.dead_after_ms,
			       o.kernel_dead_after_ms);
		}
	}
}

/* ---- probes, states, verdicts ------------------------------------------------------------ */
typedef struct
{
	const char* name;
	/* inputs (normal thresholds, LAN: probe after 3 s, timeout 2 s, dead after 8 s, kernel 8 s) */
	uint64_t silence, probe_age, first_probe_age; /* ages before now, 0 = none */
	uint32_t unanswered, unacked, hb;
	bool hidden, shown_ans, hidden_ans, forced;
	int64_t rx_after_probe; /* >0: last rx this long after the probe went out (answer) */
	/* expected */
	int event;
	bool mark, send;
	uint32_t unanswered_out;
	bool first_kept; /* first_probe_ms unchanged (else 0) */
	naru_lv_verdict verdict;
	naru_liveness_state state;
} step_case;

static const step_case steps[] = {
	/* quiet link, fresh data */
	{ "fresh", 0, 0, 0, 0, 0, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	{ "silent 2.9 s", 2999, 0, 0, 0, 0, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	{ "silent 3 s: quiet, probe", 3000, 0, 0, 0, 0, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, true, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_QUIET },
	{ "probe outstanding: no second", 4000, 1000, 1000, 0, 0, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, true, NARU_LV_ALIVE, NARU_LIVENESS_QUIET },
	/* answers */
	{ "answered in time", 100, 600, 600, 1, 0, 0, false, false, false, false, 500, NARU_LV_PROBE_ANSWERED, true, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	{ "answered late: no mark", 3500, 6000, 6000, 0, 0, 0, false, false, false, false, 2500, NARU_LV_PROBE_ANSWERED, false, true, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_QUIET },
	{ "answered while hidden", 100, 600, 600, 0, 0, 0, true, false, false, false, 500, NARU_LV_PROBE_ANSWERED, true, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	/* timeouts */
	{ "probe timed out: suspect, probe again", 5000, 2000, 2000, 0, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 1, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "1.9 s: not yet timed out", 4900, 1999, 1999, 0, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, true, NARU_LV_ALIVE, NARU_LIVENESS_QUIET },
	/* (b) application verdict: evidence + 2 unanswered + silence >= dead_after + 2 timeouts since the first probe */
	{ "dead: probes unanswered", 8000, 2000, 4000, 1, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 2, true, NARU_LV_DEAD_PROBES, NARU_LIVENESS_OK },
	{ "7.9 s silent: not yet", 7999, 2000, 4000, 1, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 2, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "first probe 3.9 s ago: not yet", 9000, 2000, 3999, 1, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 2, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "no evidence: never dead by (b)", 60000, 2000, 50000, 20, 0, 0, false, false, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 21, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "hidden needs hidden answers", 60000, 2000, 50000, 20, 0, 0, true, true, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 21, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "hidden with hidden answers", 60000, 2000, 50000, 20, 0, 0, true, false, true, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 21, true, NARU_LV_DEAD_PROBES, NARU_LIVENESS_OK },
	{ "heartbeat is evidence", 60000, 2000, 50000, 20, 0, 1, false, false, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 21, true, NARU_LV_DEAD_PROBES, NARU_LIVENESS_OK },
	{ "hb 10 s: dead after 12 s", 11999, 2000, 8000, 3, 0, 10, false, false, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 4, true, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "hb 10 s at 12 s: dead", 12000, 2000, 8000, 3, 0, 10, false, false, false, false, 0, NARU_LV_PROBE_TIMED_OUT, false, true, 4, true, NARU_LV_DEAD_PROBES, NARU_LIVENESS_OK },
	/* (a) kernel verdict */
	{ "unacked 7.9 s: suspect", 0, 0, 0, 0, 7999, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	{ "unacked 8 s: dead", 0, 0, 0, 0, 8000, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_DEAD_UNACKNOWLEDGED, NARU_LIVENESS_OK },
	{ "unacked 1 s: ok", 0, 0, 0, 0, 1000, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	{ "unacked 1.001 s: suspect", 0, 0, 0, 0, 1001, 0, false, false, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_SUSPECT },
	/* resets */
	{ "data again resets the count", 100, 0, 9000, 3, 0, 0, false, true, false, false, 0, NARU_LV_PROBE_NONE, false, false, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
	{ "forced: reset and probe at once", 100, 50, 9000, 3, 0, 0, false, true, false, true, 0, NARU_LV_PROBE_NONE, false, true, 0, false, NARU_LV_ALIVE, NARU_LIVENESS_OK },
};

static void test_steps(void)
{
	for (size_t i = 0; i < sizeof(steps) / sizeof(steps[0]); i++)
	{
		const step_case* c = &steps[i];
		naru_lv_inputs in = base();
		in.last_rx_ms = T0 - c->silence;
		in.probe_sent_ms = c->probe_age ? T0 - c->probe_age : 0;
		in.first_probe_ms = c->first_probe_age ? T0 - c->first_probe_age : 0;
		if (c->rx_after_probe > 0)
			in.last_rx_ms = in.probe_sent_ms + (uint64_t)c->rx_after_probe;
		in.unanswered = c->unanswered;
		in.unacked_ms = c->unacked;
		in.hb_period_s = c->hb;
		in.hidden = c->hidden;
		in.answers_shown = c->shown_ans;
		in.answers_hidden = c->hidden_ans;
		in.forced = c->forced;
		const naru_lv_outputs o = run(&in);
		const uint64_t first_exp = c->first_kept ? in.first_probe_ms : 0;
		const bool alive = c->verdict == NARU_LV_ALIVE;
		checks++;
		if ((int)o.probe_event != c->event || o.mark_answers != c->mark || o.send_probe != c->send ||
		    o.unanswered != c->unanswered_out || o.first_probe_ms != first_exp || o.verdict != c->verdict ||
		    (alive && o.state != c->state) ||
		    (c->event == NARU_LV_PROBE_ANSWERED && o.probe_rtt_ms != (uint32_t)c->rx_after_probe) ||
		    (c->event != NARU_LV_PROBE_NONE && o.probe_sent_ms != 0))
		{
			fails++;
			printf("FAIL step %s: event %d mark %d send %d unanswered %u first %llu verdict %d state %d\n",
			       c->name, (int)o.probe_event, o.mark_answers, o.send_probe, o.unanswered,
			       (unsigned long long)o.first_probe_ms, (int)o.verdict, (int)o.state);
		}
	}
	/* silence is 0 when the last rx is in the future (clock read before an rx note) */
	naru_lv_inputs in = base();
	in.last_rx_ms = T0 + 50;
	CHECK(run(&in).silence_ms == 0);
	/* accelerated: QUIET needs at least 1 s of silence even though probes start at 0.5 s */
	in = base();
	in.accel_until_ms = T0 + 10;
	in.last_rx_ms = T0 - 999;
	naru_lv_outputs o = run(&in);
	CHECK(o.state == NARU_LIVENESS_OK && o.send_probe);
	in.last_rx_ms = T0 - 1000;
	CHECK(run(&in).state == NARU_LIVENESS_QUIET);
}

/* ---- differential: the decision as it was inside naru_liveness_tick ------------------------ */
/* A transcription of naru_liveness.c:788-883 (32808a8): L-> fields are locals, atomics plain,
 * the probe send is `send_ok`, side effects are recorded. */
typedef struct
{
	uint64_t probe_sent_ms, first_probe_ms;
	uint32_t unanswered, probe_rtt_ms, probes_answered, probes_sent, dead_after_ms;
	bool answers_shown, answers_hidden;
	int dead; /* 0, 1 unacknowledged, 2 probes */
	int state;
} ref_l;

#define RMAX(a, b) ((a) > (b) ? (a) : (b))
static uint32_t rclamp(uint64_t v, uint32_t lo, uint32_t hi) { return v < lo ? lo : (v > hi ? hi : (uint32_t)v); }

static void ref_tick(ref_l* L, const naru_lv_inputs* in, bool send_ok)
{
	const uint64_t now = in->now_ms;
	const uint32_t unacked = in->unacked_ms;
	const bool have_ti = in->have_tcp_info;
	const uint64_t last_rx = in->last_rx_ms;
	const uint64_t silence = now > last_rx ? now - last_rx : 0;
	uint32_t rtt = have_ti ? in->tcp_srtt_ms : 0;
	if (in->autodetect_rtt_ms > rtt)
		rtt = in->autodetect_rtt_ms;
	const bool accel = now < in->accel_until_ms;
	const uint32_t probe_after = accel ? 500 : 3000u;
	const uint32_t probe_timeout = accel ? rclamp(3ull * rtt + 500, 1000, 6000) : rclamp(4ull * rtt + 1000, 2000, 8000);
	uint32_t dead_after = accel ? 2 * probe_timeout : (uint32_t)RMAX(8000u, probe_after + 2 * probe_timeout + 500);
	const uint32_t hb = in->hb_period_s;
	if (hb && !accel)
		dead_after = RMAX(dead_after, hb * 1000u + probe_timeout);
	else if (hb)
		dead_after = RMAX(dead_after, 3u * hb * 1000u);
	const uint32_t rto = have_ti ? in->tcp_rto_ms : 1000;
	const uint32_t kernel_dead_after = accel ? rclamp(RMAX(4ull * rtt + 1000, 2ull * rto), 2500, 8000) : (uint32_t)RMAX(dead_after, 3u * rto);
	L->dead_after_ms = dead_after;
	const bool hidden = in->hidden;
	if (L->probe_sent_ms)
	{
		if (last_rx > L->probe_sent_ms)
		{
			const uint32_t r = (uint32_t)(last_rx - L->probe_sent_ms);
			L->probe_rtt_ms = r;
			L->probes_answered++;
			if (r <= probe_timeout)
				*(hidden ? &L->answers_hidden : &L->answers_shown) = true;
			L->probe_sent_ms = 0;
			L->unanswered = 0;
			L->first_probe_ms = 0;
		}
		else if (now - L->probe_sent_ms >= probe_timeout)
		{
			L->unanswered++;
			L->probe_sent_ms = 0;
		}
	}
	if (silence < probe_after)
	{
		L->unanswered = 0;
		L->first_probe_ms = 0;
	}
	const bool forced = in->forced;
	if (forced)
	{
		L->unanswered = 0;
		L->first_probe_ms = 0;
		L->probe_sent_ms = 0;
	}
	if ((silence >= probe_after || forced) && L->probe_sent_ms == 0)
	{
		if (send_ok)
		{
			L->probe_sent_ms = now;
			if (L->first_probe_ms == 0)
				L->first_probe_ms = now;
			L->probes_sent++;
		}
	}
	const bool evidence = (hidden ? L->answers_hidden : L->answers_shown) || hb != 0;
	if (unacked >= kernel_dead_after)
	{
		L->dead = 1;
		return;
	}
	if (evidence && L->unanswered >= 2 && silence >= dead_after && now - L->first_probe_ms >= 2ull * probe_timeout)
	{
		L->dead = 2;
		return;
	}
	int st = NARU_LIVENESS_OK;
	if (L->unanswered > 0 || unacked > 1000)
		st = NARU_LIVENESS_SUSPECT;
	else if (silence >= probe_after && silence >= 1000)
		st = NARU_LIVENESS_QUIET;
	L->state = st;
}

/* The same tick through naru_liveness_verdict, applied the way naru_liveness_tick applies it. */
static void new_tick(ref_l* L, naru_lv_inputs in, bool send_ok)
{
	in.probe_sent_ms = L->probe_sent_ms;
	in.first_probe_ms = L->first_probe_ms;
	in.unanswered = L->unanswered;
	in.answers_shown = L->answers_shown;
	in.answers_hidden = L->answers_hidden;
	naru_lv_outputs v;
	naru_liveness_verdict(&in, &v);
	L->dead_after_ms = v.dead_after_ms;
	if (v.probe_event == NARU_LV_PROBE_ANSWERED)
	{
		L->probe_rtt_ms = v.probe_rtt_ms;
		L->probes_answered++;
		if (v.mark_answers)
			*(in.hidden ? &L->answers_hidden : &L->answers_shown) = true;
	}
	L->probe_sent_ms = v.probe_sent_ms;
	L->first_probe_ms = v.first_probe_ms;
	L->unanswered = v.unanswered;
	if (v.send_probe && send_ok)
	{
		L->probe_sent_ms = in.now_ms;
		if (L->first_probe_ms == 0)
			L->first_probe_ms = in.now_ms;
		L->probes_sent++;
	}
	if (v.verdict == NARU_LV_DEAD_UNACKNOWLEDGED)
		L->dead = 1;
	else if (v.verdict == NARU_LV_DEAD_PROBES)
		L->dead = 2;
	else
		L->state = v.state;
}

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(uint32_t n)
{
	rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
	return n ? (uint32_t)(rng % n) : 0;
}

/* Simulated sessions: a tick every 250 ms with random links, outages, heartbeats, network events
 * and probe sends that fail sometimes; both versions must stay identical at every tick. */
static void test_differential(void)
{
	int mismatches = 0;
	long ticks = 0;
	int ended[3] = { 0, 0, 0 }; /* alive, dead (a), dead (b) */
	for (int session = 0; session < 400; session++)
	{
		ref_l a, b;
		memset(&a, 0, sizeof(a));
		memset(&b, 0, sizeof(b));
		uint64_t now = 5000000ull + rnd(1000000);
		uint64_t last_rx = now, accel_until = 0, unacked_since = 0;
		const uint32_t rtt = rnd(4) == 0 ? rnd(3000) : rnd(150);
		const uint32_t hb = rnd(3) == 0 ? 0 : (rnd(4) == 0 ? 1 + rnd(20) : 1);
		const bool answers_probes = rnd(2);
		bool hidden = false;
		int outage = 0; /* ticks left */
		for (int t = 0; t < 600 && !a.dead && !b.dead; t++, ticks++)
		{
			now += 250 + rnd(40);
			if (outage == 0 && rnd(60) == 0)
				outage = 1 + (int)rnd(80);
			const bool down = outage > 0;
			if (outage > 0)
				outage--;
			if (!down)
			{
				/* traffic: heartbeats, pictures, probe answers */
				if ((hb && rnd(4 * hb) == 0) || rnd(6) == 0 || (answers_probes && a.probe_sent_ms && rnd(2)))
					last_rx = now - rnd(200);
				unacked_since = 0;
			}
			else if (unacked_since == 0 && rnd(3) == 0)
				unacked_since = now - rnd(300);
			if (rnd(200) == 0)
				accel_until = now + 15000;
			if (rnd(100) == 0)
				hidden = !hidden;
			naru_lv_inputs in;
			memset(&in, 0, sizeof(in));
			in.now_ms = now;
			in.last_rx_ms = last_rx;
			in.accel_until_ms = accel_until;
			in.unacked_ms = unacked_since ? (uint32_t)(now - unacked_since) : 0;
			in.have_tcp_info = rnd(10) != 0;
			in.tcp_srtt_ms = rtt + rnd(20);
			in.tcp_rto_ms = 200 + rtt * 2 + rnd(100);
			in.autodetect_rtt_ms = rnd(3) == 0 ? rtt + rnd(50) : 0;
			in.hb_period_s = hb;
			in.hidden = hidden;
			in.forced = rnd(150) == 0;
			const bool send_ok = rnd(8) != 0;
			ref_tick(&a, &in, send_ok);
			new_tick(&b, in, send_ok);
			if (memcmp(&a, &b, sizeof(a)) != 0)
			{
				if (mismatches++ < 5)
					printf("FAIL differential session %d tick %d: ref dead %d state %d unanswered %u "
					       "first %llu sent %llu / new dead %d state %d unanswered %u first %llu sent %llu\n",
					       session, t, a.dead, a.state, a.unanswered, (unsigned long long)a.first_probe_ms,
					       (unsigned long long)a.probe_sent_ms, b.dead, b.state, b.unanswered,
					       (unsigned long long)b.first_probe_ms, (unsigned long long)b.probe_sent_ms);
				b = a; /* keep going from the same state */
			}
		}
		ended[a.dead]++;
	}
	checks++;
	if (mismatches)
		fails++;
	checks++;
	if (ticks < 50000 || ended[0] == 0 || ended[1] == 0 || ended[2] == 0) /* it really ran, all ends */
	{
		fails++;
		printf("FAIL differential: %ld ticks, sessions alive %d, dead (a) %d, dead (b) %d\n", ticks,
		       ended[0], ended[1], ended[2]);
	}
}

int naru_test_liveness_verdict(int* out_checks)
{
	fails = 0; checks = 0;
	test_thresholds();
	test_steps();
	test_differential();
	*out_checks = checks;
	return fails;
}
