#!/bin/bash
# Builds UploadBench (release, testable) into .build-harness/uploadbench and runs it: one RESULT line per
# rectangle pattern; passes when every pattern has mismatched_rows=0. Headless, no network.
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"; OUT="$ROOT/.build-harness/uploadbench"
swift build -c release -Xswiftc -enable-testing --package-path "$H" --scratch-path "$OUT" > "$OUT.build.log" 2>&1 \
  || { grep -E "error" "$OUT.build.log" | head -5; echo "FAIL uploadbench build"; exit 1; }
res=$("$OUT/release/UploadBench" 2>&1); echo "$res"
total=$(echo "$res" | grep -c '^RESULT'); ok=$(echo "$res" | grep '^RESULT' | grep -c 'mismatched_rows=0$')
[ "$total" -gt 0 ] && [ "$ok" = "$total" ] && { echo "PASS uploadbench $ok/$total"; exit 0; }
echo "FAIL uploadbench $ok/$total"; exit 1
