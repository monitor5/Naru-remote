#!/bin/bash
# Every verification that needs the Mac's screen UNLOCKED, in one batch (≈ 6 minutes).
# Small, dimmed, never-activated windows — except two ≈5 s full-screen runs on both displays
# and one small bright HDR patch. Usage: scripts/onscreen-checks.sh [--with-real-host]
# (scripts/test.sh --onscreen runs the same harnesses plus the rest with one PASS/FAIL line each.)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
locked=$("$ROOT/scripts/screen-locked.sh")
[ "$locked" = "0" ] || { echo "The screen is locked: unlock it and run again."; exit 2; }
mkdir -p .build-harness/onscreen-logs
step() { echo; echo "=== $1"; shift; "$@" 2>&1 | tee ".build-harness/onscreen-logs/$(date +%H%M%S)-$(basename "$(dirname "$2")").log" | tail -40; }
step "multi-monitor windows (≈3.5 min)"      bash Tools/harness/multimon-onscreen/run.sh --onscreen
step "interpolation on glass (local)"          bash scripts/bench/render/interp-local.sh all
step "HDR presentation on the XDR panel (≈25 s)" bash Tools/harness/hdr-present/run.sh --onscreen
if [ "${1:-}" = "--with-real-host" ]; then
  step "real Windows: native-resolution switch in a session window" bash Tools/winhost/onscreen-realhost.sh
fi
echo; echo "logs: .build-harness/onscreen-logs/"
