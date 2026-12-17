# Regression on the user's first GUI run of the day (2026-12-17 21:10–21:35) — found, fixed, verified live

Symptoms (user, real Windows host, Naru.app from the live tree): the button never comes up (windows follow the
pointer, text gets selected), clicks land in the wrong place, Retina "comes undone" a few seconds after connecting.

## Causes (both proven on the real host)
1. **Mouse-up swallowed by the faded-out connection overlay.** `setOverlay(.hidden)` fades `overlayHost` to alpha 0 and
   hides it in the animation's completion handler; on this run the overlay stayed un-hidden at alpha 0, and the
   `NSHostingView<OverlayView>` took every left-mouse-up (trace: `ev UP … hit=NSHostingView<OverlayView>`, the view's
   `mouseUp` never ran, the facade queued DOWN only). Fix: `OverlayHostingView.hitTest` returns nil unless the card is
   really showing (not hidden, alpha > 0.01, phase != hidden), and the end state is also settled by a 0.4 s
   fallback. After the fix: 7 downs / 7 ups paired in live use, `hit=MetalDesktopView`.
   Why the completion handler did not run is NOT known (not reproduced in isolation).
2. **Adaptive Retina demoted a perfect link.** With UDP off (the new default) Windows' auto-detect "bandwidth" over TCP
   on a quiet desktop is only what it happened to send: 0.5 → 4.4 → 12.9 Mbit/s on a LAN that reports 345 Mbit/s over
   UDP (rtt 1–3 ms, decode 2.3 ms). `bw < 10 Mbit/s` counted as a slow link → after 3 ticks (6 s) the desktop was resized
   2560×1600 → 1280×800 @100 % (log: `Naru: resize 1280×800 @100% (remote 2560×1600)`). Fix:
   `RDPSession.trustedBandwidth` — a reported figure below 25 Mbit/s counts only when the stream actually fills at
   least half of it; otherwise "unknown". Same value feeds the bar's link-grade dot. After the fix: no resize, the
   remote stays 2560 wide.
Ruled out with evidence: the present agent's renderer edits (instrumentation only), agents' real-host probes kicking
the user's session (last one ended 21:09:34, the user connected 21:10:41), the liveness watchdog (now default off).

## Process failure (orchestrator)
The 21:08 package was built from the tree while three agents were editing it, with unverified features on by
default (liveness watchdog; later frame-ACK `auto`). Rule from now on: every unverified behaviour change sits behind
a default-off switch (`NARU_LIVENESS` / `NaruLiveness`, `NARU_FRAMEACK` + `NARU_FRAMEACK_DEFAULT_POLICY`,
`NARU_PRESENT_*`), and a package for the user is built only after the orchestrator has driven that exact build
(connect, click, drag, type, resize) on the real host.

## Debug aid kept
`NARU_INPUT_TRACE=1` (stderr): every left-button event with window / hit view / first responder (MetalDesktopView),
and every mouse button as it is queued and sent (naru_session.c).

## Still open
- No automated test covers "the overlay is up/hidden → who gets mouse events"; `trustedBandwidth` has no unit test yet.
- `inputSession` is nil while the state is not `.connected`, so a button-up during a reconnect is dropped (the sent
  state resync is with the liveness agent).
- HUD "Link … rx N ms ago" kept counting while frames arrived (liveness stats with the watchdog off) — cosmetic, check.
