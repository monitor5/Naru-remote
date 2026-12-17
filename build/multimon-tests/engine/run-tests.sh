#!/bin/bash
# Pure unit tests of naru_monitors.c (validation, MaxNumMonitors/area fit, verdict), with ASan+UBSan.
set -e
cd "$(dirname "$0")"
clang -std=gnu17 -Wall -Wextra -Wno-unused-function -fsanitize=address,undefined -g \
  -I ../../../Sources/NaruRDP/include test_monitors.c -o test_monitors
./test_monitors
