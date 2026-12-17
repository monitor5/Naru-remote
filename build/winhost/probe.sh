#!/bin/bash
# Runs naru-probe against the real Windows test host. One session at a time (Windows client
# editions have a single interactive session per user): takes build/winhost/LOCK.
#   build/winhost/probe.sh <label> [probe options…] -- [FreeRDP options…]
# Credentials come from winhost.env and are masked in the saved log. NO INPUT is sent unless
# you pass --input yourself (don't, unless the test needs it — it is the user's live desktop).
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$DIR/../.." && pwd)"
source "$DIR/winhost.env"
PROBE="${NARU_PROBE:-$ROOT/.build/debug/naru-probe}"
LABEL="$1"; shift
PRE=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do PRE+=("$1"); shift; done; [ $# -gt 0 ] && shift
LOCK="$DIR/LOCK"; tries=0
until mkdir "$LOCK" 2>/dev/null; do
  tries=$((tries+1)); [ $tries -gt 180 ] && { echo "winhost busy: $(cat "$LOCK/holder" 2>/dev/null)"; exit 75; }
  # stale lock (holder gone for > 5 min)
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then rm -rf "$LOCK"; continue; fi
  sleep 1
done
echo "$LABEL pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"; trap 'rm -rf "$LOCK"' EXIT
mkdir -p "$DIR/logs"; LOG="$DIR/logs/$LABEL.log"
"$PROBE" --user "$WIN_USER" --password "$WIN_PASS" --trust "${PRE[@]}" -- "/v:$WIN_HOST:$WIN_PORT" -auto-reconnect "$@" 2>&1 \
  | sed "s/$WIN_PASS/****/g" > "$LOG"
rc=${PIPESTATUS[0]}
grep -v "log_build_warn\|tls_print" "$LOG" | grep -E "state:|states:|desktop:|frames:|disconnect:|resize|stats:" | cut -c1-${COLS:-330}
exit $rc
