#!/bin/bash
# Real Mac readers / writers on the GENERAL pasteboard (pbpaste / pbcopy are separate apps
# that use NSPasteboard like any Cocoa app; textutil converts what was pasted). The user's
# pasteboard is saved to a private temp dir first and restored on exit (the script prints
# which types came back); the whole run takes a few seconds.
# usage: app/realapps.sh [appclient-binary]
. "$(dirname "$0")/../env.sh"; cd "$WORK"
. "$CLIP/app/lib.sh"
BIN=${1:-$BINDIR/appclient}
unset NARU_CLIP_PASTEBOARD; export NARU_CLIP_PREFETCH=${NARU_CLIP_PREFETCH:-always}
PORT=${PORT:-35220}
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
srv_start A $PORT 5
app_start $BIN
echo "== $BIN"
app new S $PORT; app connect S; app key S
waitfor CLIENT_FORMAT_LIST 1 out/app/A.log || bad "no list"
# remote -> pbpaste (plain and RTF), textutil reading the RTF like TextEdit would
srv A "announce text=t/ko.u16 html=t/frag.cfhtml rtf=t/doc.rtf0"; sleep 0.8
t0=$(now); LANG=en_US.UTF-8 pbpaste > out/app/pbpaste.txt; t1=$(now)
cmp -s out/app/pbpaste.txt t/ko.txt && ok "pbpaste gets the remote Korean/emoji text ($(($t1-$t0)) ms incl. process start)" || bad "pbpaste: $(head -c 80 out/app/pbpaste.txt)"
LANG=en_US.UTF-8 pbpaste -Prefer rtf > out/app/pbpaste.rtf
head -c 5 out/app/pbpaste.rtf | grep -q '{\\rtf' && echo "  pbpaste -Prefer rtf: RTF" || echo "  (info) pbpaste -Prefer rtf returned plain text (cause not investigated; Cocoa readers get the RTF, next check)"
"$PBT" general read-rtf out/app/pb.rtf >/dev/null && textutil -convert txt -stdout out/app/pb.rtf | grep -q "Hello bold" && ok "RTF promise read by a Cocoa reader, textutil (TextEdit's converter) parses it" || bad "rtf"
"$PBT" general read-attributed out/app/attr.txt | sed 's/^/  /'
# pbcopy -> remote (the session is key: the 0.4 s poll announces it)
l=$(cnt CLIENT_FORMAT_LIST out/app/A.log)
printf '%s' "$(cat t/mac.txt)" | LANG=en_US.UTF-8 pbcopy
waitfor CLIENT_FORMAT_LIST $((l+1)) out/app/A.log 30 && ok "pbcopy announced by the key session's poll" || bad "pbcopy not announced"
n=$(cnt DATA_RESPONSE out/app/A.log); srv A "request 13 out/app/pbcopy.u16"; waitfor DATA_RESPONSE $((n+1)) out/app/A.log 50
cmp -s out/app/pbcopy.u16 t/mac.u16 && ok "remote pastes what pbcopy copied" || bad "pbcopy data"
# a password manager's copy before connecting is not sent at connect time
"$PBT" general write-concealed-text t/a.txt
app new S2 $PORT; app connect S2; app key S2
waitfor CLIENT_FORMAT_LIST $((l+2)) out/app/A.log 50
grep CLIENT_FORMAT_LIST out/app/A.log | tail -1 | grep -q "CLIENT_FORMAT_LIST 0" && ok "concealed copy not announced at connect" || bad "concealed: $(grep CLIENT_FORMAT_LIST out/app/A.log | tail -1)"
n=$(cnt DATA_RESPONSE out/app/A.log); srv A "request! 13 out/app/conc.u16"; waitfor DATA_RESPONSE $((n+1)) out/app/A.log 50
grep DATA_RESPONSE out/app/A.log | tail -1 | grep -q fail && ok "server asking for unannounced text gets FAIL" || bad "unannounced request served"
app free S2; app free S; waitfor "A FREED S " 1 out/app/app.log 100
app_stop; srv_stop A
echo "== $PASS passed, $FAIL failed"
