#!/bin/bash
# FreeRDP_ClipboardFeatureMask (direction-to / files-to) is respected.
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
ROOT="$HERE/root"
PORT=${PORT:-34003}
HB=${1:-./harness/harness}
PB=naru-clip-mask-$$
export NARU_CLIP_PASTEBOARD=$PB
PBT=./harness/pbtool
mkdir -p out
PASS=0; FAIL=0
ok() { echo "PASS $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL $*"; FAIL=$((FAIL+1)); }
waitn() { local pat="$1" n="$2" f="${3:-out/m-srv.log}" i=0; while [ "$(grep -c -- "$pat" "$f")" -lt "$n" ] && [ $i -lt 60 ]; do sleep 0.1; i=$((i+1)); done; }
start() {
  rm -f ms.fifo mh.fifo; mkfifo ms.fifo mh.fifo
  ./server/clip-server --port $PORT --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" < ms.fifo > out/m-srv.log 2> /dev/null &
  SRV=$!; exec 3> ms.fifo; sleep 0.4
  $HB $PORT "$1" < mh.fifo > out/m-h.log 2> out/m-h-err.log &
  HAR=$!; exec 4> mh.fifo
  echo connect >&4; waitn CLIENT_FORMAT_LIST 1
}
stop() {
  echo quit >&4; exec 4>&-; sleep 0.8; kill -0 $HAR 2>/dev/null && { bad "harness hang"; kill $HAR; }
  echo quit >&3; exec 3>&-; sleep 0.3; kill -0 $SRV 2>/dev/null && kill $SRV
}

echo "== direction-to:local (remote -> local only)"
$PBT $PB write-text t/ko.txt
start "/clipboard:direction-to:local"
grep CLIENT_CAPS out/m-srv.log
grep -q "CLIENT_FORMAT_LIST 0" out/m-srv.log && ok "local text not announced" || { bad "announced"; grep CLIENT_FORMAT_LIST out/m-srv.log; }
echo "announce text=t/ko.u16" >&3; sleep 0.8
$PBT $PB read-text out/m1.txt >/dev/null; cmp -s out/m1.txt t/ko.txt && ok "remote text still pasted" || bad "r2l blocked"
stop

echo "== direction-to:remote (local -> remote only)"
$PBT $PB write-text t/ko.txt
start "/clipboard:direction-to:remote"
grep -q "CLIENT_FORMAT_LIST 1 13:" out/m-srv.log && ok "local text announced" || bad "not announced"
echo "request 13 out/m2.bin" >&3; waitn DATA_RESPONSE 1; cmp -s out/m2.bin t/ko.u16 && ok "l2r text served" || bad "l2r"
C=$($PBT $PB count)
echo "announce text=t/doc.rtf0" >&3; sleep 0.8
[ "$($PBT $PB count)" = "$C" ] && ok "remote list does not touch the local pasteboard" || bad "local pasteboard replaced"
stop

echo "== files-to:off"
mkdir -p out/msrc; echo hi > out/msrc/a.txt
$PBT $PB write-files "$PWD/out/msrc/a.txt"
start "/clipboard:files-to:off"
grep CLIENT_CAPS out/m-srv.log
grep CLIENT_CAPS out/m-srv.log | grep -q "flags=0x00000002$" && ok "no file stream caps advertised" || bad "caps"
grep CLIENT_FORMAT_LIST out/m-srv.log | grep -q FileGroupDescriptorW && bad "files announced" || ok "files not announced"
stop

echo "== files-to:all (default) caps"
start "+clipboard"
grep CLIENT_CAPS out/m-srv.log
grep CLIENT_FORMAT_LIST out/m-srv.log | grep -q FileGroupDescriptorW && ok "files announced by default" || bad "files default"
stop
$PBT $PB clear
echo "== $PASS passed, $FAIL failed"
