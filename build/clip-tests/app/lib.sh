# Shared helpers for the app/ test scripts (bash). Source after setting HERE (build/clip-tests).
ROOT="$HERE/root"
PBT="harness/pbtool"  # relative: the project path has a space
OUT="out/app"; mkdir -p "$OUT"   # relative: the project path has a space
PASS=0; FAIL=0
ok() { echo "PASS $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL $*"; FAIL=$((FAIL+1)); }
# srv_start <tag> <port> <fd>: clip-server whose stdin is the fifo opened on fd <fd> (bash 3.2:
# fixed fd numbers, tag A uses 5, B 6)
srv_start() {
  local tag=$1 port=$2 fd=$3
  rm -f "$OUT/$tag.fifo"; mkfifo "$OUT/$tag.fifo"
  "$HERE/server/clip-server" --port $port --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" \
    < "$OUT/$tag.fifo" > "$OUT/$tag.log" 2> "$OUT/$tag-err.log" &
  eval "SRVPID_$tag=$!; SRVFD_$tag=$fd"
  eval "exec $fd> \"\$OUT/$tag.fifo\""
  sleep 0.4
}
srv() { local tag=$1; shift; local fd; eval "fd=\$SRVFD_$tag"; echo "$*" >&$fd; }
srv_stop() { local tag=$1 fd pid; eval "fd=\$SRVFD_$tag; pid=\$SRVPID_$tag"; echo quit >&$fd; eval "exec $fd>&-"; sleep 0.3; kill $pid 2>/dev/null; wait $pid 2>/dev/null; }
# app_start <binary> [env...]
app_start() {
  rm -f "$OUT/app.fifo"; mkfifo "$OUT/app.fifo"
  "$@" < "$OUT/app.fifo" > "$OUT/app.log" 2> "$OUT/app-err.log" &
  APPPID=$!
  exec 4> "$OUT/app.fifo"
  waitfor "A READY" 1 "$OUT/app.log"
}
app() { echo "$*" >&4; }
app_stop() { app quit; exec 4>&-; local i=0; while kill -0 $APPPID 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; kill -0 $APPPID 2>/dev/null && { bad "appclient did not quit"; kill -9 $APPPID; }; wait $APPPID 2>/dev/null; }
cnt() { grep -c -- "$1" "$2" 2>/dev/null || true; }
# waitfor <pattern> <n> <file> [deciseconds]
waitfor() { local i=0; while [ "$(cnt "$1" "$3")" -lt "$2" ] && [ $i -lt ${4:-100} ]; do sleep 0.1; i=$((i+1)); done; [ "$(cnt "$1" "$3")" -ge "$2" ]; }
# stall <label>: prints and returns the last STALL line
stall() { local n; n=$(cnt "A STALL" "$OUT/app.log"); app stall "$1"; waitfor "A STALL" $((n+1)) "$OUT/app.log" 50; grep "A STALL" "$OUT/app.log" | tail -1; }
ms_of() { sed -E "s/.*$1=([0-9]+)ms.*/\1/"; }
now() { python3 -c 'import time;print(int(time.time()*1000))'; }
