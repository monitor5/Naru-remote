#!/bin/bash
# Regression baseline for refactors (about 4 minutes, 127.0.0.1 only, ports 35011/35012).
# Local pattern server 1080p60 AVC420 over TCP through the relay (scripts/bench/net/relay2.py);
# each row is one 12 s run of naru-probe. Columns: fps, frame arrival gap p50/p95/max and the
# number of gaps over 100 ms (freezes), decode time, memory, CPU, reconnects.
#   scripts/bench/quick-baseline.sh [label] [NARU_LIVENESS=1 in the environment for the outage rows]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT"
LABEL="${1:-$(git rev-parse --short HEAD 2>/dev/null || echo tree)}"
TMP="$(mktemp -d)"; PROBE="$ROOT/.build/debug/naru-probe"
swift build >/dev/null
scripts/test-gfx-server.sh 35011 --codec avc420 >"$TMP/srv.log" 2>&1 &
sleep 3; SRV="$(lsof -iTCP:35011 -sTCP:LISTEN -t | head -1)"
echo '{}' >"$TMP/ctl.json"
python3 scripts/bench/net/relay2.py 35012 35011 "$TMP/ctl.json" "$TMP/rstats.json" >"$TMP/relay.log" 2>&1 & RELAY=$!
trap 'kill "$SRV" "$RELAY" 2>/dev/null; rm -rf "$TMP"' EXIT
sleep 1
run() { # name ctl-json [json applied 5 s into the run] [json applied 8 s into the run]
  echo "$2" >"$TMP/ctl.json"; sleep 0.3
  local EV=""
  if [ -n "${3:-}" ]; then ( sleep 5; echo "$3" >"$TMP/ctl.json"; [ -n "${4:-}" ] && { sleep "${STALL_S:-3}"; echo "$4" >"$TMP/ctl.json"; } ) & EV=$!; fi
  /usr/bin/time -l -o "$TMP/$1.time" "$PROBE" --user test --password test --seconds 12 --trust -- /v:127.0.0.1:35012 /sec:tls \
    /gfx:AVC444:on,AVC420:on /network:auto /multitransport:tcp-only >"$TMP/$1.log" 2>&1 || true
  [ -n "$EV" ] && wait "$EV"   # only the event timer: a bare wait would also wait for the server and relay
  python3 - "$1" "$TMP/$1.log" "$TMP/$1.time" "$LABEL" <<'PY'
import re, sys
name, log, tm, label = sys.argv[1:]
t = open(log, errors="ignore").read(); m = open(tm).read()
fps = [float(x) for x in re.findall(r"fps=([\d.]+)", t)][3:]
dec = [float(x) for x in re.findall(r" dec=([\d.]+)ms", t)][3:]
g = re.search(r"gaps: n=(\d+) p50=([\d.]+) p95=([\d.]+) p99=([\d.]+) max=(\d+) ms over50=(\d+) over100=(\d+)", t)
rss = int(re.search(r"(\d+)\s+maximum resident set size", m)[1]) / 1e6
fp = int(re.search(r"(\d+)\s+peak memory footprint", m)[1]) / 1e6
u = re.search(r"([\d.]+) real\s+([\d.]+) user\s+([\d.]+) sys", m)
cpu = 100 * (float(u[2]) + float(u[3])) / float(u[1])
avg = lambda a: sum(a) / len(a) if a else 0
gap = "gap %s/%s/%s ms, >100ms %s" % (g[2], g[3], g[5], g[7]) if g else "gap -"
print("| %s | %s | %.1f | %s | %.2f | %.0f | %.0f | %.1f | %d |"
      % (label, name, avg(fps), gap, avg(dec), rss, fp, cpu, t.count("reconnecting")))
PY
}
echo "| build | link | fps | frame gap p50/p95/max, freezes | decode ms | RSS MB | footprint MB | CPU % | reconnects |"
echo "|---|---|---|---|---|---|---|---|---|"
run direct        '{}'
run rtt50         '{"tcp_delay_ms": 25}'
run rtt100        '{"tcp_delay_ms": 50}'
run rtt150        '{"tcp_delay_ms": 75}'
run jitter40      '{"tcp_delay_ms": 30, "tcp_jitter_ms": 40}'
run loss1         '{"tcp_delay_ms": 30, "tcp_loss": 0.01}'
run loss5         '{"tcp_delay_ms": 30, "tcp_loss": 0.05}'
run cap2mbit      '{"tcp_delay_ms": 30, "rate_kbps": 2000}'
STALL_S=0.15 run stall150ms    '{"tcp_delay_ms": 15}' '{"tcp_delay_ms": 15, "tcp_stall": true}' '{"tcp_delay_ms": 15}'
run outage3s      '{}' '{"tcp_stall": true}' '{}'
