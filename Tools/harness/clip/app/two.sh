#!/bin/bash
# Two sessions in one process (named pasteboard): key-window rule, last server list owns the
# Mac pasteboard, cross-session copy, no cross-wiring under rapid alternation.
# usage: app/two.sh [appclient-binary] [rounds, default 20]
. "$(dirname "$0")/../env.sh"; cd "$WORK"
. "$CLIP/app/lib.sh"
BIN=${1:-$BINDIR/appclient}; ROUNDS=${2:-20}
PB=naru-clip-two-$$
export NARU_CLIP_PASTEBOARD=$PB NARU_CLIP_PREFETCH=${NARU_CLIP_PREFETCH:-auto}
PA=${PORT:-35215}; PB2=$((PA+1))
srv_start A $PA 5; srv_start B $PB2 6
app_start $BIN
echo "== $BIN"
"$PBT" $PB clear
app new SA $PA; app new SB $PB2
app connect SA; app connect SB
waitfor CLIENT_FORMAT_LIST 1 out/app/A.log && waitfor CLIENT_FORMAT_LIST 1 out/app/B.log || bad "initial lists"
request() { # request <tag> <fmt> <out>
  local n; n=$(cnt DATA_RESPONSE out/app/$1.log); rm -f "$3"
  srv $1 "request $2 $3"; waitfor DATA_RESPONSE $((n+1)) out/app/$1.log 60
}
lists() { cnt CLIENT_FORMAT_LIST out/app/$1.log; }

# T1 only the key session follows Mac copies
app key SA; sleep 0.5
la=$(lists A); lb=$(lists B)
"$PBT" $PB write-text t/mac.txt; sleep 1
[ $(lists A) -gt $la ] && [ $(lists B) -eq $lb ] && ok "T1 Mac copy announced to the key session only" || bad "T1 lists A $la->$(lists A) B $lb->$(lists B)"
request A 13 out/app/t1.bin; cmp -s out/app/t1.bin t/mac.u16 && ok "T1 key session pastes the Mac text" || bad "T1 data"
# T2 the other window becoming key announces it (SessionWindowController.notifyClipboard)
app key SB; sleep 0.6
[ $(lists B) -gt $lb ] && ok "T2 becoming key announces the Mac clipboard" || bad "T2"
request B 13 out/app/t2.bin; cmp -s out/app/t2.bin t/mac.u16 && ok "T2 data" || bad "T2 data"
# T3/T4 last server list owns the Mac pasteboard
srv A "announce text=t/a.u16"; sleep 0.8
"$PBT" $PB read-text out/app/t3.txt >/dev/null; cmp -s out/app/t3.txt t/a.txt && ok "T3 session A's copy pastes on the Mac" || bad "T3"
srv B "announce text=t/b.u16"; sleep 0.8
"$PBT" $PB read-text out/app/t4.txt >/dev/null; cmp -s out/app/t4.txt t/b.txt && ok "T4 then session B's copy replaces it" || bad "T4"
# T5 cross-session copy: B's data pasted into A (A's worker reads B's promise off the main thread)
app key SA; sleep 0.7
request A 13 out/app/t5.bin; cmp -s out/app/t5.bin t/b.u16 && ok "T5 copy in session B -> paste in session A" || bad "T5 $(xxd out/app/t5.bin | head -2)"
# T6 rapid alternation: the Mac always pastes the newest list, the other server is never asked
bad6=0
for i in $(seq 1 $ROUNDS); do
  if [ $((i % 2)) = 1 ]; then W=A; O=B; else W=B; O=A; fi
  w=$(echo $W | tr AB ab)
  ro=$(cnt "DATA_REQUEST" out/app/$O.log)
  srv $W "announce text=t/$w.u16"; sleep 0.45
  "$PBT" $PB read-text out/app/t6.txt >/dev/null
  cmp -s out/app/t6.txt t/$w.txt || { bad6=$((bad6+1)); echo "  round $i: got '$(cat out/app/t6.txt)'"; }
  [ $(cnt "DATA_REQUEST" out/app/$O.log) -eq $ro ] || { bad6=$((bad6+1)); echo "  round $i: server $O was asked"; }
done
[ $bad6 = 0 ] && ok "T6 $ROUNDS alternating copies: always the newest session's data, no cross-wiring" || bad "T6 $bad6 errors"
# T7 the non-owner goes away: the owner's promise survives
srv B "announce text=t/b.u16"; sleep 0.8
app free SA; waitfor "A FREED SA" 1 out/app/app.log 100
"$PBT" $PB read-text out/app/t7.txt >/dev/null; cmp -s out/app/t7.txt t/b.txt && ok "T7 freeing the other session keeps the owner's offer" || bad "T7"
app free SB; waitfor "A FREED SB" 1 out/app/app.log 100
sleep 0.5
[ -z "$("$PBT" $PB types)" ] && ok "T8 owner freed: its promise is withdrawn" || bad "T8 types left: $("$PBT" $PB types | tr '\n' ' ')"
app_stop; srv_stop A; srv_stop B
"$PBT" $PB clear
grep -c "ThreadSanitizer\|AddressSanitizer" out/app/app-err.log | sed 's/^/  sanitizer reports: /'
echo "== $PASS passed, $FAIL failed"
