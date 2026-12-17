#!/bin/bash
# runs the debug naru-probe under `leaks --atExit` (used by local-e2e.sh via PROBE=)
HERE="$(cd "$(dirname "$0")" && pwd)"
exec leaks --atExit -- "$HERE/probe-dbg/pkg/.build/debug/naru-probe" "$@"
