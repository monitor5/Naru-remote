#!/bin/bash
# Test-only copy of naru_session.c (link-down hook applied if the product lacks it; it has
# carried it since the hook landed), and with the reconnect-storm guard disabled (NARU_RECONNECT_MIN_LIFE_MS
# 0) so that 50 back-to-back auto-reconnects can be exercised. Output: $WORK/gen/naru_session_hook.c
set -euo pipefail
. "$(dirname "$0")/../env.sh"
mkdir -p "$WORK/gen"
ROOT="$ROOT" WORK="$WORK" python3 - <<'PY'
import os
s=open(os.environ["ROOT"]+"/Sources/NaruEngine/session/naru_session.c").read()
old="""			naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
"""
new="""			naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
			pthread_mutex_lock(&s->clip_lock); /* proposed hook */
			if (s->clipboard)
				naru_clipboard_link_down(s->clipboard);
			pthread_mutex_unlock(&s->clip_lock);
"""
if "naru_clipboard_link_down(s->clipboard)" not in s:  # the hook has landed in the product since
    assert s.count(old)==1, "hook anchor not found"
    s=s.replace(old,new)
    s=s.replace('#include "naru_internal.h"','#include "naru_internal.h"\nvoid naru_clipboard_link_down(naru_clipboard* clipboard);',1)
import re
s,n=re.subn(r"#define NARU_RECONNECT_MIN_LIFE_MS \d+","#define NARU_RECONNECT_MIN_LIFE_MS 0",s)
assert n==1, "reconnect storm guard not found"
open(os.environ["WORK"]+"/gen/naru_session_hook.c","w").write(s)
PY
echo generated
