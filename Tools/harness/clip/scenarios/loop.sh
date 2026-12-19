#!/bin/bash
# Loopback test: clip-server <-> harness (NaruRDP) on a named pasteboard.
# usage: loop.sh [harness-binary]
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
ROOT="$HERE/root"
PORT=${PORT:-34000}
HB=${1:-./harness/harness}
PB=naru-clip-test-$$
export NARU_CLIP_PASTEBOARD=$PB
PBT=./harness/pbtool
rm -rf out; mkdir -p out
rm -f s.fifo h.fifo; mkfifo s.fifo h.fifo
./server/clip-server --port $PORT --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" < s.fifo > out/srv.log 2> out/srv-err.log &
SRV=$!
exec 3> s.fifo
sleep 0.5
$HB $PORT ${HARNESS_ARG:-} < h.fifo > out/h.log 2> out/h-err.log &
HAR=$!
exec 4> h.fifo
PASS=0; FAIL=0
ok() { echo "PASS $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL $*"; FAIL=$((FAIL+1)); }
# wait until pattern occurs at least N times in file
waitn() { local pat="$1" n="$2" f="${3:-out/srv.log}" i=0; while [ "$(grep -c -- "$pat" "$f")" -lt "$n" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; [ "$(grep -c -- "$pat" "$f")" -ge "$n" ]; }
cnt() { grep -c -- "$1" "${2:-out/srv.log}"; }

# 1. local text present before connecting -> initial announcement
$PBT $PB write-text t/ko.txt
echo connect >&4
waitn "CLIENT_FORMAT_LIST" 1 || bad "no initial format list"
grep "CLIENT_FORMAT_LIST" out/srv.log | tail -1
grep -q "CLIENT_FORMAT_LIST 1 13:" out/srv.log && ok "initial list = CF_UNICODETEXT" || bad "initial list"
n=$(cnt "DATA_RESPONSE")
echo "request 13 out/l2r_text.bin" >&3; waitn "DATA_RESPONSE" $((n+1))
cmp -s out/l2r_text.bin t/ko.u16 && ok "local->remote Korean/emoji text (CRLF, NUL)" || { bad "l2r text"; xxd out/l2r_text.bin | head -5; }

# 2. local PNG -> remote CF_DIB + PNG
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-png t/img.png
waitn CLIENT_FORMAT_LIST $((L+1)) && grep CLIENT_FORMAT_LIST out/srv.log | tail -1
grep CLIENT_FORMAT_LIST out/srv.log | tail -1 | grep -q "8:,.*:PNG" && ok "image list = CF_DIB + PNG" || bad "image list"
n=$(cnt "DATA_RESPONSE"); echo "request 8 out/l2r.dib" >&3; waitn DATA_RESPONSE $((n+1))
n=$(cnt "DATA_RESPONSE"); echo "request PNG out/l2r.png" >&3; waitn DATA_RESPONSE $((n+1))
python3 - <<'EOF' && ok "l2r DIB = composited picture" || bad "l2r DIB"
import struct
d=open("out/l2r.dib","rb").read(); s=open("t/img.dib","rb").read()
hs,w,h,pl,bpp=struct.unpack("<IiiHH",d[:16])
assert (hs,w,h,bpp)==(40,37,23,24),(hs,w,h,bpp)
# pixels with alpha 255 (x<30) must match exactly; alpha 128 composited over white
stride=(37*3+3)&~3
for y in range(23):
  for x in range(37):
    a=d[40+y*stride+x*3:40+y*stride+x*3+3]; b=s[40+y*stride+x*3:40+y*stride+x*3+3]
    if x<30: assert a==b,(x,y,a,b)
    else:
      for i in range(3): assert abs(a[i]-((b[i]*128+255*127)//255))<=2,(x,y,a,b)
EOF
cmp -s out/l2r.png t/img.png && ok "l2r PNG passthrough" || bad "l2r PNG"

# 3. local HTML
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-html t/frag.html
waitn CLIENT_FORMAT_LIST $((L+1)); grep CLIENT_FORMAT_LIST out/srv.log | tail -1
n=$(cnt "DATA_RESPONSE"); echo 'request "HTML Format" out/l2r.cfhtml' >&3; waitn DATA_RESPONSE $((n+1))
python3 - <<'EOF' && ok "l2r CF_HTML offsets/fragment" || bad "l2r CF_HTML"
d=open("out/l2r.cfhtml","rb").read()
hdr=dict(l.split(":",1) for l in d[:d.index(b"<")].decode().split("\r\n") if ":" in l)
sf,ef=int(hdr["StartFragment"]),int(hdr["EndFragment"])
frag=d[sf:ef].decode()
assert "<b>굵게</b>" in frag and "😀" in frag, frag
assert d.endswith(b"\0")
EOF

# 3b. local HTML as UTF-16 with BOM
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-html-data t/u16.html
waitn CLIENT_FORMAT_LIST $((L+1))
n=$(cnt "DATA_RESPONSE"); echo 'request "HTML Format" out/l2r16.cfhtml' >&3; waitn DATA_RESPONSE $((n+1))
grep -q "<b>굵게 UTF16</b>" out/l2r16.cfhtml && ok "l2r UTF-16 HTML -> UTF-8 CF_HTML" || bad "l2r utf16 html"

# 4. local RTF
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-rtf t/doc.rtf
waitn CLIENT_FORMAT_LIST $((L+1)); grep CLIENT_FORMAT_LIST out/srv.log | tail -1
n=$(cnt "DATA_RESPONSE"); echo 'request "Rich Text Format" out/l2r.rtf' >&3; waitn DATA_RESPONSE $((n+1))
cmp -s out/l2r.rtf t/doc.rtf0 && ok "l2r RTF" || bad "l2r RTF"

# 5. transient content is not announced
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-transient-text t/ko.txt; sleep 1
[ "$(cnt CLIENT_FORMAT_LIST)" -eq "$L" ] && ok "transient not announced" || bad "transient announced"

# 6. remote text + HTML -> local
echo "announce text=t/ko.u16 html=t/frag.cfhtml" >&3
waitn "FORMAT_LIST_RESPONSE ok" 1
sleep 0.5
$PBT $PB types
$PBT $PB read-text out/r2l.txt
cmp -s out/r2l.txt t/ko.txt && ok "remote->local Korean/emoji text" || { bad "r2l text"; cat out/r2l.txt; }
$PBT $PB read-html out/r2l.html
grep -q "<meta charset='utf-8'><b>굵게</b> <i>italic</i> 😀" out/r2l.html && ok "r2l HTML fragment + charset" || { bad "r2l html"; cat out/r2l.html; }
# our own write must not be re-announced
sleep 0.6
L=$(cnt CLIENT_FORMAT_LIST)
sleep 0.6
[ "$(cnt CLIENT_FORMAT_LIST)" -eq "$L" ] && ok "own offer not echoed back" || bad "echo"

# 7. remote PNG + DIB -> local PNG / TIFF
echo "announce png=t/img.png dib=t/img.dib" >&3; sleep 0.8
$PBT $PB read-png out/r2l.png && cmp -s out/r2l.png t/img.png && ok "r2l PNG (server PNG passthrough)" || bad "r2l png"
$PBT $PB read-tiff out/r2l.tiff && head -c 2 out/r2l.tiff | grep -q "MM\|II" && ok "r2l TIFF" || bad "r2l tiff"
# 8. remote DIB only
echo "announce dib=t/img.dib" >&3; sleep 0.8
$PBT $PB read-png out/r2l2.png && sips -g pixelWidth -g pixelHeight out/r2l2.png | grep -q "pixelWidth: 37" && ok "r2l DIB -> PNG" || bad "r2l dib->png"
# 9. remote RTF
echo "announce rtf=t/doc.rtf0 text=t/ko.u16" >&3; sleep 0.8
$PBT $PB read-rtf out/r2l.rtf && cmp -s out/r2l.rtf t/doc.rtf && ok "r2l RTF (trailing NUL stripped)" || bad "r2l rtf"
# 10. server muted (never answers) -> paste times out, no hang
echo "mute on" >&3; echo "announce text=t/ko.u16" >&3; sleep 0.8
$PBT $PB read-text out/r2l_mute.txt; echo "  (expected: none after ~1000ms: main-thread text budget)"
echo "mute off" >&3
# 11. local change after a server offer wins
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-text t/ko.txt; sleep 0.8
[ "$(cnt CLIENT_FORMAT_LIST)" -gt "$L" ] && ok "local copy after remote offer announced" || bad "local after remote"

# 12. local files -> remote (FileGroupDescriptorW + FileContents served by FreeRDP)
mkdir -p out/src/dir\ 한글; head -c 3000000 /dev/urandom > out/src/big.bin; echo "작은 파일" > "out/src/dir 한글/small 파일.txt"
L=$(cnt CLIENT_FORMAT_LIST)
$PBT $PB write-files "$PWD/out/src/big.bin" "$PWD/out/src/dir 한글"
waitn CLIENT_FORMAT_LIST $((L+1)); grep CLIENT_FORMAT_LIST out/srv.log | tail -1
mkdir -p out/fetched
echo "fetch-files out/fetched" >&3; waitn FETCH_FILES_DONE 1
grep "EV FILE \|FETCH_FILES_DONE" out/srv.log
cmp -s out/fetched/big.bin out/src/big.bin && ok "l2r file contents (3 MB)" || bad "l2r file"
ls -R out/fetched | head

echo disconnect >&4
waitn "H STATE 4" 1 out/h.log && ok "disconnected" || bad "disconnect"
sleep 0.5
$PBT $PB types | grep -q . && echo "  pasteboard types after disconnect: $($PBT $PB types | tr '\n' ' ')"
echo quit >&4; exec 4>&-
sleep 1; kill -0 $HAR 2>/dev/null && { bad "harness still running"; kill $HAR; }
echo quit >&3; exec 3>&-; sleep 0.5; kill -0 $SRV 2>/dev/null && kill $SRV
$PBT $PB clear
echo "== $PASS passed, $FAIL failed"
