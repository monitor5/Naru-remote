#!/bin/bash
# Starts FreeRDP's sample server on 127.0.0.1 for local testing (test pattern only,
# accepts any credentials). Usage: scripts/test-server.sh [port] [extra args, e.g. --udp]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${1:-33890}"; shift || true
BIN="$ROOT/build/freerdp-server/server/Sample/sfreerdp-server"
DIR="$ROOT/build/testserver"
mkdir -p "$DIR"
if [ ! -f "$DIR/naru-test.crt" ]; then
  (cd "$DIR" && "$ROOT/build/freerdp-server/winpr/tools/makecert-cli/winpr-makecert" -rdp -silent -path . -n naru-test)
fi
# The server loads ./test_icon.* from its working directory.
cp -n "$ROOT"/vendor/FreeRDP/server/Sample/test_icon.* "$DIR"/ 2>/dev/null || true
cd "$DIR"
SFREERDP_BIND=127.0.0.1 exec "$BIN" --cert="$DIR/naru-test.crt" --key="$DIR/naru-test.key" --port="$PORT" "$@"
