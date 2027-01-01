#!/bin/bash
# Builds clip-server against the static FreeRDP server build (flags taken from
# build/freerdp-server/build.ninja, sfreerdp-server target).
# Output: $WORK/bin/clip-server. Needs build/freerdp-server (static server build of
# vendor/FreeRDP) and Homebrew openssl@3 + json-c.
set -eu
. "$(dirname "$0")/../env.sh"
HERE="$CLIP/server"
B="$ROOT/build/freerdp-server"
V="$ROOT/vendor/FreeRDP"
SDK="$(xcrun --show-sdk-path)"

cc -std=gnu11 -O1 -g -arch arm64 -fsigned-char -Wall -Wno-unused-parameter \
  -DFREERDP_EXPORTS -DNONAMELESSUNION -DWINPR_DEFINE_ATTR_NODISCARD \
  -DWITH_OPENSSL -DWITH_VERBOSE_WINPR_ASSERT -D_DARWIN_C_SOURCE -D_POSIX_C_SOURCE=200809L \
  -I"$V/winpr/include" -I"$B/winpr/include" -I"$B" -I"$B/include" -I"$V/include" \
  -isystem /opt/homebrew/opt/openssl@3/include \
  -o "$BINDIR/clip-server" "$HERE/clip-server.c" "$HERE/pdu_tracker_fix.c" \
  "$B/server/common/libfreerdp-server3.a" \
  "$B/libfreerdp/libfreerdp3.a" \
  "$B/winpr/libwinpr/libwinpr3.a" \
  -Wl,-rpath,/opt/homebrew/opt/json-c/lib /opt/homebrew/opt/json-c/lib/libjson-c.5.5.0.dylib \
  -framework IOKit -framework Foundation -lm "$SDK/usr/lib/libz.tbd" \
  -framework Carbon -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  /opt/homebrew/opt/openssl@3/lib/libssl.a /opt/homebrew/opt/openssl@3/lib/libcrypto.a \
  -framework CoreFoundation
echo "built $BINDIR/clip-server"
