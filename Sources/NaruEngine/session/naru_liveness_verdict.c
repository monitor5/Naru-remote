/*
 * Liveness verdict (the decision part of naru_liveness_tick, moved here unchanged): thresholds,
 * probe bookkeeping and the dead / suspect / quiet / ok verdict. See naru_liveness_verdict.h
 * and docs/handoff/liveness.md 3.2–3.3.
 */
#include "naru_liveness_verdict.h"

#define LV_PROBE_AFTER_MS 3000u      /* silence before the first probe */
#define LV_DEAD_MIN_MS 8000u         /* app verdict never before this much silence */

#define LV_MAX(a, b) ((a) > (b) ? (a) : (b))

static uint32_t clamp_u32(uint64_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : (uint32_t)v);
}

void naru_liveness_verdict(const naru_lv_inputs* in, naru_lv_outputs* out)
{
	const uint64_t now = in->now_ms;
	const uint64_t last_rx = in->last_rx_ms;
	const uint32_t unacked = in->unacked_ms;
	const uint64_t silence = now > last_rx ? now - last_rx : 0;
	uint64_t probe_sent_ms = in->probe_sent_ms;
	uint64_t first_probe_ms = in->first_probe_ms;
	uint32_t unanswered = in->unanswered;
	bool answers_shown = in->answers_shown, answers_hidden = in->answers_hidden;

	out->probe_event = NARU_LV_PROBE_NONE;
	out->probe_rtt_ms = 0;
	out->mark_answers = false;
	out->send_probe = false;

	/* ---- thresholds ---- */
	uint32_t rtt = in->have_tcp_info ? in->tcp_srtt_ms : 0;
	if (in->autodetect_rtt_ms > rtt)
		rtt = in->autodetect_rtt_ms;
	const bool accel = now < in->accel_until_ms;
	const uint32_t probe_after = accel ? 500 : LV_PROBE_AFTER_MS;
	const uint32_t probe_timeout = accel ? clamp_u32(3ull * rtt + 500, 1000, 6000)
	                                     : clamp_u32(4ull * rtt + 1000, 2000, 8000);
	uint32_t dead_after = accel ? 2 * probe_timeout
	                            : (uint32_t)LV_MAX(LV_DEAD_MIN_MS, probe_after + 2 * probe_timeout + 500);
	const uint32_t hb = in->hb_period_s;
	/* never before a heartbeat could be late: Windows 11 sends one every second (gaps measured
	 * up to 2.1 s on an idle desktop), so even the accelerated verdict waits 3 periods */
	if (hb && !accel)
		dead_after = LV_MAX(dead_after, hb * 1000u + probe_timeout);
	else if (hb)
		dead_after = LV_MAX(dead_after, 3u * hb * 1000u);
	const uint32_t rto = in->have_tcp_info ? in->tcp_rto_ms : 1000;
	const uint32_t kernel_dead_after =
	    accel ? clamp_u32(LV_MAX(4ull * rtt + 1000, 2ull * rto), 2500, 8000)
	          : (uint32_t)LV_MAX(dead_after, 3u * rto);

	/* ---- probes ---- */
	const bool hidden = in->hidden;
	if (probe_sent_ms)
	{
		if (last_rx > probe_sent_ms)
		{
			const uint32_t r = (uint32_t)(last_rx - probe_sent_ms);
			out->probe_event = NARU_LV_PROBE_ANSWERED;
			out->probe_rtt_ms = r;
			if (r <= probe_timeout)
			{
				out->mark_answers = true;
				if (hidden)
					answers_hidden = true;
				else
					answers_shown = true;
			}
			probe_sent_ms = 0;
			unanswered = 0;
			first_probe_ms = 0;
		}
		else if (now - probe_sent_ms >= probe_timeout)
		{
			unanswered++;
			out->probe_event = NARU_LV_PROBE_TIMED_OUT;
			probe_sent_ms = 0;
		}
	}
	if (silence < probe_after)
	{
		unanswered = 0;
		first_probe_ms = 0;
	}
	const bool forced = in->forced;
	if (forced)
	{
		unanswered = 0;
		first_probe_ms = 0;
		probe_sent_ms = 0;
	}
	out->send_probe = (silence >= probe_after || forced) && probe_sent_ms == 0;

	out->accel = accel;
	out->silence_ms = silence;
	out->probe_after_ms = probe_after;
	out->probe_timeout_ms = probe_timeout;
	out->dead_after_ms = dead_after;
	out->kernel_dead_after_ms = kernel_dead_after;
	out->probe_sent_ms = probe_sent_ms;
	out->first_probe_ms = first_probe_ms;
	out->unanswered = unanswered;

	/* ---- verdict ----
	 * A probe sent this tick does not change it: first_probe_ms is only 0 here while
	 * unanswered is 0 too, so (b) cannot hold either way. */
	const bool evidence = (hidden ? answers_hidden : answers_shown) || hb != 0;
	out->state = NARU_LIVENESS_OK;
	if (unacked >= kernel_dead_after)
	{
		out->verdict = NARU_LV_DEAD_UNACKNOWLEDGED;
		return;
	}
	if (evidence && unanswered >= 2 && silence >= dead_after &&
	    now - first_probe_ms >= 2ull * probe_timeout)
	{
		out->verdict = NARU_LV_DEAD_PROBES;
		return;
	}
	out->verdict = NARU_LV_ALIVE;
	naru_liveness_state st = NARU_LIVENESS_OK;
	if (unanswered > 0 || unacked > 1000)
		st = NARU_LIVENESS_SUSPECT;
	else if (silence >= probe_after && silence >= 1000)
		st = NARU_LIVENESS_QUIET;
	out->state = st;
}
