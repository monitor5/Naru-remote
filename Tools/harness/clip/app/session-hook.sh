#!/bin/bash
# Test-only copy of naru_session.c with the proposed link-down hook applied (the shared file
# itself is not edited), and with the reconnect-storm guard disabled (NARU_RECONNECT_MIN_LIFE_MS
# 0) so that 50 back-to-back auto-reconnects can be exercised. Output: app/gen/naru_session_hook.c
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p gen
python3 - <<'PY'
s=open("../root/Sources/NaruRDP/naru_session.c").read()
old="""			naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
"""
new="""			naru_set_state(s, NARU_STATE_RECONNECTING, NULL);
			pthread_mutex_lock(&s->clip_lock); /* proposed hook */
			if (s->clipboard)
				naru_clipboard_link_down(s->clipboard);
			pthread_mutex_unlock(&s->clip_lock);
"""
assert s.count(old)==1, "hook anchor not found"
s=s.replace(old,new)
s=s.replace('#include "naru_internal.h"','#include "naru_internal.h"\nvoid naru_clipboard_link_down(naru_clipboard* clipboard);',1)
import re
s=re.sub(r"#define NARU_RECONNECT_MIN_LIFE_MS \d+","#define NARU_RECONNECT_MIN_LIFE_MS 0",s)
open("gen/naru_session_hook.c","w").write(s)
PY
echo generated
