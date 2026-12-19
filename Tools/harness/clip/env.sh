# Shared paths for the clipboard loopback harness (source from bash).
# CLIP = this folder, ROOT = repo root, WORK = all build output and scratch (git-ignored).
CLIP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$CLIP/../../.." && pwd)"
WORK="${CLIP_WORK:-$ROOT/.build-harness/clip}"
BINDIR="$WORK/bin"
CERT="$ROOT/build/testserver/naru-test.crt"
KEY="$ROOT/build/testserver/naru-test.key"
mkdir -p "$WORK" "$BINDIR"
