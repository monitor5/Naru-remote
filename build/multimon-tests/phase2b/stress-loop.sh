#!/bin/bash
# 24 TSan cycles of the engine stress (fresh naru-probe per cycle, --hammer-all + layouts + a
# 300-layout flood); the FreeRDP shadow test server is restarted when it crashed (its RFX encoder
# segfaults under this load — a test-server bug).
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
L="$ROOT/build/multimon-tests/phase2b"
cd "$ROOT"
: > "$L/stress-loop.log"
for i in $(seq 1 24); do
  if ! lsof -nP -iTCP:34010 -sTCP:LISTEN >/dev/null; then
    echo "cycle $i: (re)starting test server" >> "$L/stress-loop.log"
    build/multimon-tests/engine/mm-server.sh 34010 --log WARN > "$L/server-34010-$i.log" 2>&1 &
    sleep 2
  fi
  .build-mm2-tsan/debug/naru-probe --trust --user bench --password bench --seconds 4 --hammer-all --no-stats \
    --monitors '1920x1080@0,0*:100;1600x900@1920,0:100' \
    --layout-at 1 '1920x1080@0,0*:100;1280x1024@-1280,0:100;1600x900@1920,0:100' \
    --layout-at 2 '1024x768@0,0*:100;1024x768@1024,0:100' --flood-at 2.5 300 \
    --layout-at 3 '1920x1080@0,0*:100' -- /v:127.0.0.1:34010 /gfx +dynamic-resolution -clipboard /audio-mode:none > "$L/cyc.log" 2>&1
  echo "cycle $i: exit=$? tsan=$(grep -c 'WARNING: ThreadSanitizer' "$L/cyc.log") reconnects=$(grep -c 'state: reconnecting' "$L/cyc.log") $(grep -E '^disconnect:' "$L/cyc.log" | cut -c1-70) | $(grep 'threads at exit' "$L/cyc.log")" >> "$L/stress-loop.log"
done
echo done >> "$L/stress-loop.log"
