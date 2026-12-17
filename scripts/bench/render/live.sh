#!/bin/bash
# live.sh <codec> <size> <fps> <outdir> [port] [extra server opts]: test server + livebench on the 120 Hz screen
R="/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote"
CODEC=$1; SIZE=$2; FPS=$3; OUT=$4; PORT=${5:-34412}; shift 5; mkdir -p "$OUT"
"$R/scripts/test-gfx-server.sh" $PORT --codec $CODEC --size $SIZE --fps $FPS --motion full --logfile "$OUT/server.log" "$@" > "$OUT/server.out" 2>&1 &
SP=$!
for i in $(seq 50); do nc -z 127.0.0.1 $PORT 2>/dev/null && break; sleep 0.2; done
W=${SIZE%x*}; H=${SIZE#*x}
LIVE_SIZE=$SIZE WLOG_APPENDER=FILE WLOG_FILEAPPENDER_OUTPUT_FILE_PATH="$OUT" WLOG_FILEAPPENDER_OUTPUT_FILE_NAME=client.log \
  /private/tmp/claude-501/s/040464070820/scratchpad/perf/render/livebench 12 fast -- /v:127.0.0.1:$PORT /bpp:32 "/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on" /network:auto /multitransport:tcp-only 2>"$OUT/live.err" | tee "$OUT/live.txt"
kill $SP; wait $SP 2>/dev/null
grep "stats:" "$OUT/server.log" | tail -1 | sed 's/.*] - //'
