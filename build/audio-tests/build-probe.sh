#!/bin/bash
# Builds naru-probe against a staged engine without touching Frameworks/ or the main .build:
#   build-probe.sh <xcframework> <work dir> [extra swift build args, e.g. -Xswiftc -sanitize=address]
# The package (Package.swift + Sources snapshot) is copied to <work dir>/pkg; the probe ends up in
# <work dir>/pkg/.build/debug/naru-probe.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
XC="$(cd "$1" && pwd -P)"; WORK="$2"; shift 2
mkdir -p "$WORK/pkg/Frameworks"
rsync -a --delete "$ROOT/Sources/" "$WORK/pkg/Sources/"
cp "$ROOT/Package.swift" "$WORK/pkg/"
# FACADE_DIR: a modified copy of Sources/NaruRDP to test instead (e.g. stats/NaruRDP)
[ -n "${FACADE_DIR:-}" ] && rsync -a --delete "$FACADE_DIR/" "$WORK/pkg/Sources/NaruRDP/"
# test copy only: naru-remote log level from $NARU_LOG (1 = errors, 3 = info)
sed -i '' 's/^naru_set_log_level(1)$/naru_set_log_level(Int32(ProcessInfo.processInfo.environment["NARU_LOG"] ?? "1") ?? 1)/' \
  "$WORK/pkg/Sources/naru-remote/main.swift" 2>/dev/null || true
rm -rf "$WORK/pkg/Frameworks/FreeRDP.xcframework"
cp -R "$XC" "$WORK/pkg/Frameworks/FreeRDP.xcframework"
cd "$WORK/pkg" && swift build --product "${PRODUCT:-naru-probe}" "$@" 2>&1 | grep -E "error|warning: unre|Compiling naru|Build complete" | tail -5
ls -la ".build/debug/${PRODUCT:-naru-probe}"
