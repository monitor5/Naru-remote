#!/bin/bash
# Connect / free cycles with clipboard traffic racing the teardown.
# usage: cycles.sh <harness-binary> [N] [leaks]
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
ROOT="$HERE/root"
PORT=${PORT:-34001}
HB=${1:-./harness/harness}; N=${2:-30}
PB=naru-clip-cyc-$$
export NARU_CLIP_PASTEBOARD=$PB
PBT=./harness/pbtool
mkdir -p out; rm -f cs.fifo ch.fifo; mkfifo cs.fifo ch.fifo
./server/clip-server --port $PORT --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" < cs.fifo > out/cyc-srv.log 2> out/cyc-srv-err.log &
SRV=$!; exec 3> cs.fifo; sleep 0.5
$HB $PORT < ch.fifo > out/cyc-h.log 2> out/cyc-h-err.log &
HAR=$!; exec 4> ch.fifo
$PBT $PB write-text t/ko.txt
# background noise: server re-announces, local side pastes and copies
( for i in $(seq 1 400); do echo "announce text=t/ko.u16 png=t/img.png" >&3; sleep 0.05; echo "request 13 out/cyc-x.bin" >&3; sleep 0.05; echo "request 8 out/cyc-y.bin" >&3; sleep 0.05; done ) &
NOISE1=$!
( for i in $(seq 1 300); do $PBT $PB read-text /dev/null >/dev/null; $PBT $PB read-png /dev/null >/dev/null; [ $((i % 5)) = 0 ] && $PBT $PB write-png t/img.png; done ) &
NOISE2=$!
echo "cycle $N" >&4
i=0; while ! grep -q "CYCLE $N\$" out/cyc-h.log && [ $i -lt 1200 ]; do sleep 0.1; i=$((i+1)); done
grep -q "CYCLE $N\$" out/cyc-h.log && echo "PASS $N cycles completed" || echo "FAIL cycles stuck: $(tail -3 out/cyc-h.log | tr '\n' ' ')"
kill $NOISE1 $NOISE2 2>/dev/null; wait $NOISE1 $NOISE2 2>/dev/null
echo "threads=$(ps -M -p $HAR | tail -n +2 | wc -l | tr -d ' ') fds=$(lsof -p $HAR 2>/dev/null | wc -l | tr -d ' ') rssKB=$(ps -o rss= -p $HAR | tr -d ' ')"
if [ "${3:-}" = leaks ]; then
  sleep 2
  leaks $HAR > out/cyc-leaks.txt 2>&1; echo "leaks: $(grep -E 'leaks for|Process [0-9]+: [0-9]+ leak' out/cyc-leaks.txt | head -2)"
fi
echo quit >&4; exec 4>&-
sleep 2; kill -0 $HAR 2>/dev/null && { echo "FAIL harness did not quit"; kill $HAR; }
echo quit >&3; exec 3>&-; sleep 0.5; kill -0 $SRV 2>/dev/null && kill $SRV
$PBT $PB clear
echo "server: CONNECTED=$(grep -c 'EV CONNECTED' out/cyc-srv.log) DISCONNECTED=$(grep -c 'EV DISCONNECTED' out/cyc-srv.log) FORMAT_LISTS=$(grep -c CLIENT_FORMAT_LIST out/cyc-srv.log) DATA_RESP=$(grep -c 'DATA_RESPONSE ok' out/cyc-srv.log)"
grep -c "AddressSanitizer" out/cyc-h-err.log | sed 's/^/asan reports: /'
grep -E "naru.clipboard" out/cyc-h-err.log | sed 's/.*\] - //' | sort | uniq -c | head
