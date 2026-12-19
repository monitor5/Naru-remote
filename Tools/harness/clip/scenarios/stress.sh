#!/bin/bash
# Large images both ways; disconnect while a paste is waiting for a muted server.
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
ROOT="$HERE/root"
PORT=${PORT:-34004}
HB=${1:-./harness/harness}
PB=naru-clip-stress-$$
export NARU_CLIP_PASTEBOARD=$PB
PBT=./harness/pbtool
mkdir -p out
PASS=0; FAIL=0
ok() { echo "PASS $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL $*"; FAIL=$((FAIL+1)); }
waitn() { local pat="$1" n="$2" f="${3:-out/st-srv.log}" i=0; while [ "$(grep -c -- "$pat" "$f")" -lt "$n" ] && [ $i -lt ${4:-100} ]; do sleep 0.1; i=$((i+1)); done; }
cnt() { grep -c -- "$1" "${2:-out/st-srv.log}"; }
[ -f t/big.png ] || python3 - <<'EOF'
import zlib, struct, random
W,H=3840,2160
random.seed(1)
rows=[]
for y in range(H):
    r=bytearray(b"\0")
    for x in range(0,W):
        r+=bytes(((x*255)//W,(y*255)//H,(x^y)&255))
    rows.append(bytes(r))
raw=b"".join(rows)
def ch(t,d): return struct.pack(">I",len(d))+t+d+struct.pack(">I",zlib.crc32(t+d)&0xffffffff)
open("t/big.png","wb").write(b"\x89PNG\r\n\x1a\n"+ch(b"IHDR",struct.pack(">IIBBBBB",W,H,8,2,0,0,0))+ch(b"IDAT",zlib.compress(raw,1))+ch(b"IEND",b""))
stride=(W*3+3)&~3
out=bytearray(struct.pack("<IiiHHIIiiII",40,W,H,1,24,0,stride*H,2835,2835,0,0))
for y in range(H-1,-1,-1):
    row=rows[y][1:]
    bgr=bytearray(len(row))
    bgr[0::3]=row[2::3]; bgr[1::3]=row[1::3]; bgr[2::3]=row[0::3]
    out+=bgr+b"\0"*(stride-len(bgr))
open("t/big.dib","wb").write(out)
EOF
ls -la t/big.png t/big.dib | awk '{print $5, $9}'
rm -f ss.fifo sh.fifo; mkfifo ss.fifo sh.fifo
./server/clip-server --port $PORT --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" < ss.fifo > out/st-srv.log 2> /dev/null &
SRV=$!; exec 3> ss.fifo; sleep 0.4
$HB $PORT < sh.fifo > out/st-h.log 2> out/st-h-err.log &
HAR=$!; exec 4> sh.fifo
echo connect >&4; waitn CLIENT_FORMAT_LIST 1

# local 4K PNG -> remote DIB
L=$(cnt CLIENT_FORMAT_LIST); $PBT $PB write-png t/big.png; waitn CLIENT_FORMAT_LIST $((L+1))
t0=$(python3 -c 'import time;print(time.time())')
n=$(cnt DATA_RESPONSE); echo "request 8 out/st-l2r.dib" >&3; waitn DATA_RESPONSE $((n+1)) out/st-srv.log 300
t1=$(python3 -c 'import time;print(time.time())')
cmp -s out/st-l2r.dib t/big.dib && ok "l2r 3840x2160 PNG -> DIB exact ($(python3 -c "print(round(($t1-$t0)*1000))") ms)" || { bad "l2r big"; ls -la out/st-l2r.dib; }

# remote 4K DIB -> local PNG
echo "announce dib=t/big.dib" >&3; sleep 1
$PBT $PB read-png out/st-r2l.png && sips -g pixelWidth -g pixelHeight out/st-r2l.png | tr '\n' ' ' | grep -q "pixelWidth: 3840 *pixelHeight: 2160" && ok "r2l 24 MB DIB -> PNG" || bad "r2l big"
$PBT $PB read-tiff out/st-r2l.tiff >/dev/null && ok "r2l 24 MB DIB -> TIFF (cached DIB)" || bad "r2l big tiff"

# disconnect while a paste waits on a muted server
# (an image: its 15 s budget is what a drop has to cut short; text gives up after 1 s anyway)
echo "mute on" >&3; echo "announce png=t/img.png" >&3; sleep 0.8
( $PBT $PB read-png out/st-mute.png > out/st-mute.log ) &
RD=$!
sleep 1
t0=$(python3 -c 'import time;print(time.time())')
echo disconnect >&3   # server drops the session: detach runs on P
wait $RD; cat out/st-mute.log
grep -q "none" out/st-mute.log && ok "waiting paste returned empty" || bad "paste result"
ms=$(sed -E 's/.* ([0-9]+)ms/\1/' out/st-mute.log)
[ "$ms" -lt 2500 ] && ok "server disconnect woke the waiting paste (${ms} ms total, 1000 ms of it before the drop)" || bad "paste not woken by detach ($ms ms)"
echo free >&4; waitn "H FREED" 1 out/st-h.log 100
grep -q "H FREED" out/st-h.log && ok "session freed" || bad "free hung"
echo "mute off" >&3
echo quit >&4; exec 4>&-; sleep 1; kill -0 $HAR 2>/dev/null && { bad "harness hang"; kill $HAR; }
echo quit >&3; exec 3>&-; sleep 0.3; kill -0 $SRV 2>/dev/null && kill $SRV
$PBT $PB clear
echo "== $PASS passed, $FAIL failed"
