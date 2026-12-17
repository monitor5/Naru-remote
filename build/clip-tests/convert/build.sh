#!/bin/bash
# Builds and runs the clipboard converter tests straight from the project sources.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../root"
SRC="$ROOT/Sources/NaruRDP"
cd "$HERE"
clang -std=gnu11 -g -O1 -Wall -Wextra -fobjc-arc -fsanitize=address,undefined -fno-sanitize-recover=undefined \
  -I "$SRC" "$SRC/naru_clip_convert.c" "$SRC/naru_clip_image.m" test_convert.m \
  -framework Foundation -framework ImageIO -framework CoreGraphics -framework UniformTypeIdentifiers \
  -o test_convert
ASAN_OPTIONS=detect_leaks=0 ./test_convert
