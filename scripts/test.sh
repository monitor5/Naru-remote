#!/bin/bash
# One entry point for Naru's tests. Prints one PASS/FAIL/SKIP line per suite and a total.
#   scripts/test.sh              swift build + swift test (Tests/*) + loopback suites that need no screen
#   scripts/test.sh --onscreen   also the on-screen harnesses (screen must be unlocked; small windows)
#   scripts/test.sh --unit       only swift build + swift test
# Suites live in Tools/harness/<name>/run.sh (last line "PASS|FAIL <name> …"); logs and build output go
# to .build-harness/ (git-ignored). Local servers only, ports 35200–35299; never the real Windows host.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
LOGS="$ROOT/.build-harness/test-logs"; mkdir -p "$LOGS"
ONSCREEN=0; UNIT_ONLY=0
for a in "$@"; do case "$a" in --onscreen) ONSCREEN=1;; --unit) UNIT_ONLY=1;; *) echo "usage: $0 [--onscreen|--unit]"; exit 2;; esac; done

pass=0; fail=0; skip=0; lines=()
report() { # status name detail
  lines+=("$(printf '%-4s %-22s %s' "$1" "$2" "$3")"); echo "${lines[${#lines[@]}-1]}"
  case "$1" in PASS) pass=$((pass+1));; FAIL) fail=$((fail+1));; *) skip=$((skip+1));; esac
}
locked() { [ "$("$ROOT/scripts/screen-locked.sh" 2>/dev/null)" != "0" ]; }
suite() { # name, needs-screen(0|1), command…
  local name=$1 screen=$2; shift 2
  if [ "$screen" = 1 ] && locked; then report SKIP "$name" "screen locked"; return; fi
  local log="$LOGS/$name.log" t0=$SECONDS
  "$@" > "$log" 2>&1; local rc=$?
  local last; last=$(grep -E '^(PASS|FAIL) ' "$log" | tail -1)
  if [ $rc = 0 ] && [[ "$last" == PASS* ]]; then report PASS "$name" "${last#PASS } ($((SECONDS-t0)) s)"
  else report FAIL "$name" "${last:-exit $rc} ($((SECONDS-t0)) s, log $log)"; fi
}

# 1. build + unit tests (all Tests/* targets of the root package)
t0=$SECONDS
if swift build > "$LOGS/swift-build.log" 2>&1; then report PASS "swift build" "($((SECONDS-t0)) s)"
else report FAIL "swift build" "log $LOGS/swift-build.log"; fi
t0=$SECONDS
swift test > "$LOGS/swift-test.log" 2>&1; rc=$?
# one "Executed" line per test bundle follows its "Test Suite '<X>.xctest' passed|failed" line
sum=$(python3 - "$LOGS/swift-test.log" <<'PY'
import re, sys
n = s = f = 0; after = False
for line in open(sys.argv[1], errors="replace"):
    if re.search(r"Test Suite '.*\.xctest' (passed|failed)", line): after = True; continue
    m = after and re.search(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?", line)
    if m: n += int(m[1]); s += int(m[2] or 0); f += int(m[3]); after = False
print(f"{n} tests, {s} skipped, {f} failures")
PY
)
if [ $rc = 0 ]; then report PASS "swift test" "$sum ($((SECONDS-t0)) s)"
else report FAIL "swift test" "$sum ($((SECONDS-t0)) s, log $LOGS/swift-test.log)"; fi

# 2. loopback suites (local servers, no visible window)
if [ $UNIT_ONLY = 0 ]; then
  suite clip        0 bash Tools/harness/clip/run.sh
  suite hostsetup   0 bash Tools/harness/hostsetup/run.sh
  suite interp      0 bash Tools/harness/interp/run.sh
  suite uploadbench 0 bash Tools/harness/uploadbench/run.sh
  # HDRPresent makes alpha-0.02, never-focused windows: run only while the screen is unlocked
  suite hdr-present 1 bash Tools/harness/hdr-present/run.sh
fi

# 3. on-screen harnesses (opt-in)
if [ $ONSCREEN = 1 ]; then
  suite hostsetup-onscreen 1 bash Tools/harness/hostsetup/run.sh --onscreen
  suite interp-onscreen    1 bash Tools/harness/interp/run.sh --onscreen
  suite hdr-onscreen       1 bash Tools/harness/hdr-present/run.sh --onscreen
  suite multimon-onscreen  1 bash Tools/harness/multimon-onscreen/run.sh --onscreen
  suite chrome-shots       1 bash Tools/harness/chrome-shots/run.sh --onscreen
fi

echo "----"
echo "TOTAL: $pass passed, $fail failed, $skip skipped   (logs: $LOGS)"
[ $fail = 0 ]
