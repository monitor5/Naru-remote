#!/bin/bash
# Test-only copy of the facade file that holds the reconnect-storm guard, with the guard disabled
# (NARU_RECONNECT_MIN_LIFE_MS 0) so that 50 back-to-back auto-reconnects can be exercised.
# (The link-down hook this script used to add has been in the product since it landed: checked.)
# Output: $WORK/gen/<file>_hook.c, and $WORK/gen/hook-base = <file> (build.sh links the copy
# instead of <file>.o).
set -euo pipefail
. "$(dirname "$0")/../env.sh"
mkdir -p "$WORK/gen"
ROOT="$ROOT" WORK="$WORK" python3 - <<'PY'
import os, re, glob
src = os.environ["ROOT"] + "/Sources/NaruEngine"
files = sorted(glob.glob(src + "/*/*.c"))
assert any("naru_clipboard_link_down(s->clipboard)" in open(f).read() for f in files), "link-down hook missing"
hits = [f for f in files if re.search(r"#define NARU_RECONNECT_MIN_LIFE_MS \d+", open(f).read())]
assert len(hits) == 1, "reconnect storm guard not found"
s, n = re.subn(r"#define NARU_RECONNECT_MIN_LIFE_MS \d+", "#define NARU_RECONNECT_MIN_LIFE_MS 0", open(hits[0]).read())
base = os.path.basename(hits[0])[:-2]
open(os.environ["WORK"] + "/gen/" + base + "_hook.c", "w").write(s)
open(os.environ["WORK"] + "/gen/hook-base", "w").write(base + "\n")
PY
echo generated
