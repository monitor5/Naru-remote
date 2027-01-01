#!/bin/bash
# App path across auto-reconnects (server `drop` = socket closed without logoff, the client
# auto-reconnects and the cliprdr channel detaches / attaches again).
# usage: app/reconnect.sh [appclient-binary] [N reconnects with pending providers, default 50]
. "$(dirname "$0")/../env.sh"; cd "$WORK"
. "$CLIP/app/lib.sh"
BIN=${1:-$BINDIR/appclient}; N=${2:-50}
PB=naru-clip-rc-$$
export NARU_CLIP_PASTEBOARD=$PB NARU_CLIP_PREFETCH=${NARU_CLIP_PREFETCH:-never}
PORT=${PORT:-35213}
srv_start A $PORT 5
app_start $BIN
connected() { cnt "A STATE S 2" "$OUT/app.log"; }
reconnect() { # drop the connection and wait for the auto-reconnect (+ the new MonitorReady list)
  local c l; c=$(connected); l=$(cnt CLIENT_FORMAT_LIST "$OUT/A.log")
  srv A drop
  waitfor "A STATE S 2" $((c+1)) "$OUT/app.log" 150 && waitfor CLIENT_FORMAT_LIST $((l+1)) "$OUT/A.log" 50
}
request() { # request <fmt> <out>
  local n; n=$(cnt DATA_RESPONSE "$OUT/A.log"); rm -f "$2"
  srv A "request $1 $2"; waitfor DATA_RESPONSE $((n+1)) "$OUT/A.log" 50
}
echo "== $BIN"
"$PBT" $PB clear
app new S $PORT +clipboard +auto-reconnect /auto-reconnect-max-retries:20; app connect S; app key S
waitfor CLIENT_FORMAT_LIST 1 "$OUT/A.log" || bad "no initial format list"

# R1: copy on the Mac -> reconnect -> paste on the remote side
"$PBT" $PB write-text t/ko.txt; sleep 0.7
reconnect && ok "R1 auto-reconnected" || bad "R1 no reconnect"
grep CLIENT_FORMAT_LIST "$OUT/A.log" | tail -1 | grep -q " 1 13:" && ok "R1 Mac text re-announced after reconnect" || bad "R1 list after reconnect: $(grep CLIENT_FORMAT_LIST "$OUT/A.log" | tail -1)"
request 13 "$OUT/r1.bin"; cmp -s "$OUT/r1.bin" t/ko.u16 && ok "R1 remote paste after reconnect = Mac text" || bad "R1 remote paste"

# R2: copy on the remote side -> reconnect -> paste on the Mac
srv A "announce text=t/ko.u16"; sleep 0.8
r=$("$PBT" $PB read-text "$OUT/r2a.txt" | tail -1); echo "  before reconnect: $r"
cmp -s "$OUT/r2a.txt" t/ko.txt && ok "R2 remote text pasted before reconnect" || bad "R2 paste before"
srv A "announce text=t/ko.u16 html=t/frag.cfhtml"; sleep 0.8
c=$(connected); srv A drop; sleep 0.05
t0=$(now); r=$("$PBT" $PB read-text "$OUT/r2b.txt" | tail -1); t1=$(now)
echo "  during reconnect: $r ($(($t1-$t0)) ms wall)"
[ $(($t1-$t0)) -lt 1300 ] && ok "R2 paste during reconnect returns at once or within the 1 s budget" || bad "R2 paste during reconnect took $(($t1-$t0)) ms"
waitfor "A STATE S 2" $((c+1)) "$OUT/app.log" 150 || bad "R2 no reconnect"
sleep 0.5
t0=$(now); r=$("$PBT" $PB read-text "$OUT/r2c.txt" | tail -1); t1=$(now)
echo "  after reconnect, before the server re-announced: $r ($(($t1-$t0)) ms); types: $("$PBT" $PB types | tr '\n' ' ')"
[ $(($t1-$t0)) -lt 300 ] && ok "R2 dead generation's promise answers fast after reconnect" || bad "R2 slow ($(($t1-$t0)) ms)"
srv A "announce text=t/ko.u16"; sleep 0.8
"$PBT" $PB read-text "$OUT/r2d.txt" >/dev/null; cmp -s "$OUT/r2d.txt" t/ko.txt && ok "R2 remote text pasted after reconnect + new server list" || bad "R2 paste after reconnect"

# R3/R4: N reconnects, each with a promise waiting on a muted server (image: 15 s budget)
app stall-reset
maxms=0; slow=0; fails=0
for i in $(seq 1 $N); do
  srv A "mute on"; srv A "announce png=t/img.png text=t/ko.u16"; sleep 0.35
  ( t0=$(now); "$PBT" $PB read-png /dev/null >/dev/null; t1=$(now); echo $(($t1-$t0)) > "$OUT/rd.ms" ) &
  RD=$!
  sleep 0.3
  c=$(connected); srv A drop
  wait $RD; ms=$(cat "$OUT/rd.ms"); [ $ms -gt $maxms ] && maxms=$ms
  [ $ms -gt 1500 ] && slow=$((slow+1))
  srv A "mute off"
  waitfor "A STATE S 2" $((c+1)) "$OUT/app.log" 150 || { fails=$((fails+1)); echo "  reconnect $i failed"; break; }
  sleep 0.2
done
echo "  $N reconnects: slowest waiting paste returned after $maxms ms (incl. 300 ms before the drop)"
[ $fails = 0 ] && ok "R4 $N auto-reconnects with a pending provider each" || bad "R4 reconnects failed"
[ $slow = 0 ] && ok "R4 every pending paste returned within 1.5 s of being issued" || bad "R4 $slow slow pastes"
echo "  $(stall reconnects)"
echo "  threads=$(ps -M -p $APPPID | tail -n +2 | wc -l | tr -d ' ') fds=$(lsof -p $APPPID 2>/dev/null | wc -l | tr -d ' ') rssKB=$(ps -o rss= -p $APPPID | tr -d ' ')"
if [ "${LEAKS:-0}" = 1 ]; then
  app free S; waitfor "A FREED S" 1 "$OUT/app.log" 100 || { bad "free hung"; sample $APPPID 3 -file "$OUT/hang.txt" >/dev/null 2>&1; }; sleep 2
  leaks $APPPID > "$OUT/rc-leaks.txt" 2>&1; echo "  leaks: $(grep -E 'Process [0-9]+: [0-9]+ leaks? for' "$OUT/rc-leaks.txt")"
fi
app_stop; srv_stop A
"$PBT" $PB clear
grep -c "ThreadSanitizer\|AddressSanitizer" "$OUT/app-err.log" | sed 's/^/  sanitizer reports: /'
echo "== $PASS passed, $FAIL failed"
