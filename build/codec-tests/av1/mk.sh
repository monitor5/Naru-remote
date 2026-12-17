#!/bin/bash
# Builds av1harness with ASan+UBSan: this file + av1.c + av1_videotoolbox.c instrumented,
# the rest from the staged AV1 engine (build/freerdp-codec-av1*), libaom (encoder) from build/deps/aom.
set -euo pipefail
R="$(cd "$(dirname "$0")/../../.." && pwd)"; D="$(cd "$(dirname "$0")" && pwd)"
B="$R/build/freerdp-codec-av1"; S="$B-src"
INC="-I$S/winpr/include -I$B/winpr/include -I$B -I$B/include -I$S/include -I$R/build/deps/include -I$R/build/deps/aom/include -I$S/libfreerdp/codec"
DEF="-DFREERDP_EXPORTS -DWITH_AV1_VIDEOTOOLBOX -DWITH_DAV1D -D_DARWIN_C_SOURCE -D_POSIX_C_SOURCE=200809L -DWINPR_DEFINE_ATTR_NODISCARD"
SAN="-fsanitize=address,undefined -fno-omit-frame-pointer -g -O1"
mkdir -p "$D/obj"
for f in av1 av1_videotoolbox; do cc -std=gnu11 $SAN $DEF $INC -c "$S/libfreerdp/codec/$f.c" -o "$D/obj/$f.o"; done
cc -std=gnu11 $SAN $INC -c "$D/av1harness.c" -o "$D/obj/av1harness.o"
cc $SAN -o "$D/av1harness" "$D/obj/av1harness.o" "$D/obj/av1.o" "$D/obj/av1_videotoolbox.o" \
  "$B-stage/libFreeRDPAll.a" "$R/build/deps/aom/lib/libaom.a" \
  -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework IOSurface \
  -framework Metal -framework Foundation -framework Security -framework AudioToolbox -framework CoreAudio \
  -framework AppKit -framework IOKit -framework SystemConfiguration -lz -lc++ 2>&1 | grep -v "duplicate symbol\|ld: warning" || true
ls -l "$D/av1harness"
