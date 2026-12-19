#!/bin/bash
# UI stall while another process pastes remote data that the server is slow to deliver.
# usage: app/stall.sh [appclient-binary]   (app/appclient-orig = the bridge before hardening)
# Named pasteboard only. Ports 35211.
. "$(dirname "$0")/../env.sh"; cd "$WORK"
. "$CLIP/app/lib.sh"
BIN=${1:-$BINDIR/appclient}
PB=naru-clip-stall-$$
export NARU_CLIP_PASTEBOARD=$PB NARU_CLIP_PREFETCH=${NARU_CLIP_PREFETCH:-never}
PORT=${PORT:-35211}
srv_start A $PORT 5
app_start $BIN
echo "== $BIN (prefetch=$NARU_CLIP_PREFETCH)"

N=0
# measure <label> <announce> <pbtool op> <delay-ms> [mute] [second]: a fresh session per case
measure() {
  local label=$1 ann=$2 op=$3 delay=$4 n
  N=$((N+1))
  n=$(cnt CLIENT_FORMAT_LIST "$OUT/A.log")
  app new S$N $PORT; app connect S$N; app key S$N
  waitfor "CLIENT_FORMAT_LIST" $((n+1)) "$OUT/A.log" || bad "no initial format list"
  srv A "delay $delay"
  [ "${5:-}" = mute ] && srv A "mute on"
  srv A "announce $ann"
  sleep 0.8
  local reps=1; [ "${6:-}" = second ] && reps=2
  for i in $(seq 1 $reps); do
    app stall-reset; sleep 0.1
    local r; r=$("$PBT" $PB $op "$OUT/paste.bin" 2>&1 | tail -1)
    sleep 0.2
    echo "  $label #$i: reader: $r | $(stall x | sed 's/.*STALL x, //')"
    [ $reps = 2 ] && [ $i = 1 ] && { srv A "delay 0"; sleep $(( delay / 1000 + 1 )); }
  done
  srv A "delay 0"; srv A "mute off"
  app free S$N; waitfor "A FREED S$N" 1 "$OUT/app.log" 100 || bad "free S$N hung"
  sleep 0.3
}
measure "text, server answers after 3 s" "text=t/ko.u16 html=t/frag.cfhtml" read-text 3000 "" second
measure "text, server silent" "text=t/ko.u16" read-text 0 mute
measure "image, server answers after 4 s" "png=t/img.png" read-png 4000
measure "image, server silent" "png=t/img.png" read-png 0 mute
measure "rich text (NSTextView-like reader), answers after 300 ms" "text=t/ko.u16 html=t/frag.cfhtml rtf=t/doc.rtf0" read-attributed 300
app_stop; srv_stop A
"$PBT" $PB clear
