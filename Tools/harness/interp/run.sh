#!/bin/bash
# Frame interpolation, headless (docs/handoff/interpolation.md §3c/§3d/§7c/§7j). No window, no network.
#   run.sh             exact (bit-exactness of generated frames), cycles (no leak), resize
#   run.sh --onscreen  the AppKit `window` mode instead (real display link); screen must be unlocked
# Build output: <repo>/.build-harness/interp/. Last line: PASS/FAIL interp <passed>/<total>.
# Pass rules: every exact run has 0 changed pixels outside the dirty rects, 0 static pixels changed that are
# not shifted real content, 0 translated pixels that are not a real-pixel copy; movingWindow 1080p checks 36
# generated frames on the translation path; cycles leave 0 interpolators alive; resize interpolates at all 4 sizes.
# Generated-frame counts of scrollingText / video depend on machine load ("busy" skips) and are only printed.
# timing: 24/30/60 fps sources on simulated 60/120 Hz pulls, x4: every real frame that is due is shown.
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
OUT="$ROOT/.build-harness/interp"; mkdir -p "$OUT"
B="$OUT/release/interp-harness"
trap 'pkill -f "^$B" 2>/dev/null; true' EXIT INT TERM

if [[ " $* " == *" --onscreen "* ]]; then
  [ "$("$ROOT/scripts/screen-locked.sh")" = "0" ] || { echo "The screen is locked (or the lock state is unknown): not running."; echo "FAIL interp-onscreen screen locked"; exit 2; }
  swift build -c release --package-path "$H" --scratch-path "$OUT" 2>&1 | grep -E "error|Build complete" || { echo "FAIL interp-onscreen build"; exit 1; }
  "$B" window 30 auto 10 | tee "$OUT/window.log"; exit "${PIPESTATUS[0]}"
fi

t0=$SECONDS
swift build -c release --package-path "$H" --scratch-path "$OUT" > "$OUT/build.log" 2>&1 \
  || { grep error "$OUT/build.log" | head -5; echo "FAIL interp build"; exit 1; }
pass=0; total=0; failed=()
check() { total=$((total + 1)); if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"; else failed+=("$1"); echo "FAIL $1"; fi; }
LOG="$OUT/run.log"; : > "$LOG"
for c in "1920 1080 movingWindow 2" "3840 2160 movingWindow 2" "1920 1080 movingWindow 4" "1920 1080 scrollingText 2" \
         "2560 1600 scrollingText 2" "1920 1080 video 2" "1920 1080 consoleScroll 2" "1920 1080 consoleFlood 2"; do
  set -- $c
  line=$("$B" exact $c "$OUT/shots" 2>&1 | grep "^exact" | tail -1); echo "$line" >> "$LOG"
  echo "     $(echo "$line" | cut -d'|' -f1)"
  check "exact $3 $1x$2 x$4" '[[ "$line" == *"outside-rect ≠ real 0 "* && "$line" == *": ≠ real 0,"* && ( "$line" != *"not a real-pixel copy"* || "$line" == *"not a real-pixel copy 0 of"* ) ]]'
  if [ "$3 $1 $4" = "movingWindow 1920 2" ]; then
    check "exact movingWindow 1080p x2: 36 generated, all translated" '[[ "$line" == *"gen checked 36 (translated 36"* ]]'
  fi
  if [ "$3" = consoleScroll ] && [[ "$line" == *"in-place change"* ]]; then
    echo "KNOWN consoleScroll is classified as in-place change (doc §7c table: translation, 36 frames); pre-existing, same with the pre-move binary"
  fi
done
# Real frames on glass (simulated display link, real VideoToolbox): every real frame due must be shown under
# its own seq; a generated frame never takes its place (24 -> 60 lost 15 of 71 before the scheduler fix).
for c in "24 60" "30 60" "30 120" "60 120" "24 120"; do
  set -- $c
  line=$("$B" timing 1920 1080 movingWindow $1 $2 4 3 2>&1 | grep "real shown" | tail -1); echo "$line" >> "$LOG"
  rshown=$(echo "$line" | sed -nE 's/.*real shown ([0-9]+)\/([0-9]+).*/\1/p'); rdue=$(echo "$line" | sed -nE 's/.*real shown ([0-9]+)\/([0-9]+).*/\2/p')
  echo "     timing $1->$2 x4: real shown $rshown/$rdue, $(echo "$line" | grep -oE 'gen +[0-9]+ shown +[0-9]+')"
  check "timing $1->$2 x4: every real frame shown" '[ -n "$rdue" ] && [ "$rdue" -gt 0 ] && [ "$rshown" = "$rdue" ]'
done
cyc=$("$B" cycles 200 2>&1 | tee -a "$LOG")
echo "$cyc" | sed 's/^/     /'
check "cycles 200: 0 interpolators alive" '[[ "$cyc" == *"still alive after settle: 0 of 200"* ]]'
rs=$("$B" resize 2>&1 | tee -a "$LOG")
echo "$rs" | sed 's/^/     /'
check "resize: 4 sizes interpolated" '[ "$(echo "$rs" | grep -cE "pairs \+[1-9]")" = 4 ]'
echo "log: $LOG  ($((SECONDS - t0)) s)"
if [ ${#failed[@]} = 0 ]; then echo "PASS interp $pass/$total"; else echo "FAIL interp $pass/$total: ${failed[*]}"; exit 1; fi
