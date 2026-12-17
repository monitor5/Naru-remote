#!/bin/sh
set -e
R="$(cd "$(dirname "$0")/../../.." && pwd)"; H="$R/Frameworks/FreeRDP.xcframework/macos-arm64/Headers"
cc -std=gnu11 -g -O1 -fsanitize=address,undefined -Wall -Wextra -Wno-unused-parameter -I"$H" -I"$R/Sources/NaruRDP/include" -I"$R/Sources/NaruRDP" \
  -o "$(dirname "$0")/input-test" "$(dirname "$0")/test.c" "$R/Sources/NaruRDP/naru_input.c"
"$(dirname "$0")/input-test"
