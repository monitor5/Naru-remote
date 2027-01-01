#!/bin/bash
# Remote -> local FILES with two sessions in one process. Uses the GENERAL pasteboard (FreeRDP's
# file helper is hard-wired to it): the user's pasteboard is saved first (to a private temp
# dir, deleted afterwards) and restored on exit; the script prints which types came back.
# usage: app/files2.sh [appclient-binary]
. "$(dirname "$0")/../env.sh"; cd "$WORK"
. "$CLIP/app/lib.sh"
BIN=${1:-$BINDIR/appclient}
unset NARU_CLIP_PASTEBOARD; export NARU_CLIP_PREFETCH=never
PA=${PORT:-35217}; PB2=$((PA+1))
SAVE=$(mktemp -d)
"$PBT" general types > "$SAVE.types"
"$PBT" general save "$SAVE/g" >/dev/null || { echo "cannot save the general pasteboard"; exit 1; }
restore() {
  "$PBT" general restore "$SAVE/g" >/dev/null
  "$PBT" general types > "$SAVE.after"
  if cmp -s "$SAVE.types" "$SAVE.after"; then echo "  general pasteboard restored: all $(wc -l < "$SAVE.types" | tr -d ' ') types"
  else echo "  general pasteboard restored, types differ:"; diff "$SAVE.types" "$SAVE.after" | sed 's/^/    /'; fi
  rm -rf "$SAVE" "$SAVE.types" "$SAVE.after"
}
trap restore EXIT
rm -rf out/app/fa out/app/fb out/app/fd; mkdir -p out/app/fa out/app/fb out/app/fd
head -c 2000000 /dev/urandom > out/app/fa/a-file.bin
head -c 1500000 /dev/urandom > out/app/fb/b-파일.bin
srv_start A $PA 5; srv_start B $PB2 6
app_start $BIN
echo "== $BIN"
fcr() { cnt FILECONTENTS_REQUEST out/app/$1.log; }
app new SA $PA; app connect SA; app key SA
waitfor CLIENT_FORMAT_LIST 1 out/app/A.log || bad "A list"
# F1 session A offers a file
srv A "announce-files out/app/fa/a-file.bin"; sleep 1.2
PA1=$("$PBT" general read-files | head -1); echo "  A placeholder: ${PA1##*/T/}"
[ -n "$PA1" ] && ok "F1 A's file offered" || bad "F1 no placeholder"
# F2 another session connects and goes away: FreeRDP's uninit/free wipes every offer;
#    the owner (A) must offer its files again
app new SB $PB2; app connect SB; waitfor CLIENT_FORMAT_LIST 1 out/app/B.log || bad "B list"
app free SB; waitfor "A FREED SB" 1 out/app/app.log 100; sleep 0.8
PA2=$("$PBT" general read-files | head -1); echo "  after B's teardown: ${PA2##*/T/}"
[ -n "$PA2" ] && [ -e "$PA2" ] && ok "F2 A's files still on the pasteboard after B's teardown" || bad "F2 placeholder gone"
n=$(fcr A); "$PBT" general coord-read "$PA2" out/app/fd/a2.bin >/dev/null
cmp -s out/app/fd/a2.bin out/app/fa/a-file.bin && [ $(fcr A) -gt $n ] && ok "F2 A's file downloads byte-exact from A" || bad "F2 download"
# F3 session B offers its file: B owns the pasteboard; A's server is never asked for it
app new SB2 $PB2; app connect SB2; waitfor CLIENT_FORMAT_LIST 2 out/app/B.log || bad "B2 list"
srv B "announce-files out/app/fb/b-파일.bin"; sleep 1.2
PB1=$("$PBT" general read-files | head -1); echo "  B placeholder: ${PB1##*/T/}"
na=$(fcr A); nb=$(fcr B)
"$PBT" general coord-read "$PB1" out/app/fd/b1.bin >/dev/null
cmp -s out/app/fd/b1.bin out/app/fb/b-파일.bin && ok "F3 B's file downloads byte-exact" || bad "F3 download"
[ $(fcr A) -eq $na ] && [ $(fcr B) -gt $nb ] && ok "F3 only B's server served it (no cross-wiring)" || bad "F3 requests A $na->$(fcr A) B $nb->$(fcr B)"
# F4 the non-owner A goes away: B's offer survives (re-offered)
app free SA; waitfor "A FREED SA" 1 out/app/app.log 100; sleep 0.8
PB2P=$("$PBT" general read-files | head -1)
nb=$(fcr B); "$PBT" general coord-read "$PB2P" out/app/fd/b2.bin >/dev/null
cmp -s out/app/fd/b2.bin out/app/fb/b-파일.bin && ok "F4 B's files still paste after A's teardown (byte-exact; $(($(fcr B)-nb)) new FileContents requests: 0 = the placeholder kept its download)" || bad "F4 ($PB2P)"
# F5 the owner goes away: nothing of ours is left on the pasteboard
app free SB2; waitfor "A FREED SB2" 1 out/app/app.log 100; sleep 0.8
t=$("$PBT" general types | tr '\n' ' ')
echo "$t" | grep -q "file-url" && bad "F5 placeholders left: $t" || ok "F5 owner freed: offer withdrawn"
app_stop; srv_stop A; srv_stop B
grep -E "re-offering|could not offer" out/app/app-err.log | sed 's/.*\] - //' | sort | uniq -c
grep -c "ThreadSanitizer\|AddressSanitizer" out/app/app-err.log | sed 's/^/  sanitizer reports: /'
echo "== $PASS passed, $FAIL failed"
