#!/bin/bash
exec /usr/bin/leaks --atExit -- "$(dirname "$0")/../../../.build/debug/naru-probe" "$@"
