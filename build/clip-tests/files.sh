#!/bin/bash
# Remote -> local files through the GENERAL pasteboard (FreeRDP's helper is hard-wired to it).
# The user's general pasteboard is saved first and restored on exit.
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
ROOT="$HERE/root"
PORT=${PORT:-34002}
HB=${1:-./harness/harness}
unset NARU_CLIP_PASTEBOARD
PBT=./harness/pbtool
mkdir -p out; rm -rf out/gsave out/fsrc out/fdst; mkdir -p out/fsrc out/fdst
# the user's pasteboard goes to a private temp dir that is deleted after the restore
SAVE=$(mktemp -d); $PBT general types > "$SAVE.types"
$PBT general save "$SAVE/g" >/dev/null || { echo "cannot save general pasteboard"; exit 1; }
restore() {
  $PBT general restore "$SAVE/g" >/dev/null; $PBT general types > "$SAVE.after"
  if cmp -s "$SAVE.types" "$SAVE.after"; then echo "  general pasteboard restored: all $(wc -l < "$SAVE.types" | tr -d ' ') types"
  else echo "  general pasteboard restored, types differ:"; diff "$SAVE.types" "$SAVE.after" | sed 's/^/    /'; fi
  rm -rf "$SAVE" "$SAVE.types" "$SAVE.after"
}
trap restore EXIT
head -c 5000000 /dev/urandom > out/fsrc/big.bin
printf '파일 내용 😀\n' > "out/fsrc/한글이름.txt"
rm -f fs.fifo fh.fifo; mkfifo fs.fifo fh.fifo
./server/clip-server --port $PORT --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" < fs.fifo > out/f-srv.log 2> out/f-srv-err.log &
SRV=$!; exec 3> fs.fifo; sleep 0.5
$HB $PORT < fh.fifo > out/f-h.log 2> out/f-h-err.log &
HAR=$!; exec 4> fh.fifo
echo connect >&4
i=0; while ! grep -q CLIENT_FORMAT_LIST out/f-srv.log && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
echo "announce-files out/fsrc/big.bin out/fsrc/한글이름.txt" >&3
sleep 1.5
grep -E "DATA_REQUEST|ERROR" out/f-srv.log
echo "general types: $($PBT general types | tr '\n' ' ')"
$PBT general read-files > out/f-paths.txt; cat out/f-paths.txt
P1=$(sed -n 1p out/f-paths.txt); P2=$(sed -n 2p out/f-paths.txt)
echo "placeholder sizes before read: $(stat -f %z "$P1" "$P2" 2>/dev/null | tr '\n' ' ')"
$PBT general coord-read "$P1" out/fdst/1.bin
$PBT general coord-read "$P2" out/fdst/2.txt
cmp -s out/fdst/1.bin out/fsrc/big.bin && echo "PASS r2l file 1 (5 MB) via file coordination" || echo "FAIL r2l file 1"
cmp -s out/fdst/2.txt "out/fsrc/한글이름.txt" && echo "PASS r2l file 2 (Korean name)" || echo "FAIL r2l file 2"
python3 -c "import sys,unicodedata,os;sys.exit(unicodedata.normalize('NFC',os.path.basename(sys.argv[1]))!='한글이름.txt')" "$P2" && echo "PASS placeholder name (NFC-equal)" || echo "FAIL name: $(basename "$P2")"
grep -c FILECONTENTS_REQUEST out/f-srv.log | sed 's/^/FileContents requests: /'
echo disconnect >&4; sleep 1
echo "general types after disconnect: $($PBT general types | tr '\n' ' ')"
echo quit >&4; exec 4>&-; sleep 1; kill -0 $HAR 2>/dev/null && { echo "FAIL harness did not quit"; kill $HAR; }
echo quit >&3; exec 3>&-; sleep 0.5; kill -0 $SRV 2>/dev/null && kill $SRV
grep -E "naru.clipboard|cliprdr" out/f-h-err.log | sed 's/.*\] - //' | head
