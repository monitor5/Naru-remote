#!/bin/bash
# One short session against the real Windows host: plays C:\Windows\Media\<wav> once through a
# self-closing PowerShell (Win+R), with the Mac output volume lowered for the duration.
#   LABEL=<name> win-e2e.sh [wav] [extra FreeRDP options…]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
WAV="${1:-tada.wav}"; shift || true
export LABEL="${LABEL:-e2e}"
VOL=$(osascript -e "output volume of (get volume settings)")
restore() { osascript -e "set volume output volume $VOL"; }
trap restore EXIT
osascript -e "set volume output volume ${TEST_VOLUME:-5}"
rm -f "$HERE/logs/$LABEL.log" "$HERE/logs/$LABEL.log.stderr"
NARU_LOG=${NARU_LOG:-3} "$HERE/remote-audio.sh" start ${SOUND_OPTS:-/sound:sys:mac} /audio-mode:redirect /kbd:unicode:on "$@" &
PID=$!
for i in $(seq 1 60); do [ -p "$HERE/remote.fifo" ] && grep -q "connected" "$HERE/logs/$LABEL.log" 2>/dev/null && break; sleep 0.5; done
# watchdog: never hold the user's desktop for more than ~60 s
( sleep 45; [ -p "$HERE/remote.fifo" ] && "$HERE/remote-audio.sh" cmd quit; sleep 15; pkill -f "probe-dbg/pkg/.build/debug/naru-remote" ) &
WD=$!
"$HERE/remote-audio.sh" cmd "wait ${PRE_WAIT:-3}" "key win+r" "wait 1.5" \
  "type powershell -w hidden -c \"(New-Object Media.SoundPlayer 'C:\\Windows\\Media\\$WAV').PlaySync()\"" \
  "key enter" "wait ${POST_WAIT:-6}" "stats" "quit"
wait $PID
kill $WD 2>/dev/null
source "$ROOT/build/winhost/winhost.env"
sed -i '' "s/$WIN_PASS/****/g" "$HERE/logs/$LABEL.log" "$HERE/logs/$LABEL.log.stderr" 2>/dev/null
grep -h "NARUDBG\|Opening device\|dsp.audiotoolbox\|same stream\|stats" "$HERE/logs/$LABEL.log" "$HERE/logs/$LABEL.log.stderr" | sed 's/^.*\] - //' | cut -c1-260
