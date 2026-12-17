#!/bin/sh
# Build the HDR prototypes (test-only; not part of the app). Usage: sh build.sh [outdir]
set -e
D=$(cd "$(dirname "$0")" && pwd); O=${1:-$D/bin}; mkdir -p "$O"
swiftc -O "$D/hdrproto.swift" -o "$O/hdrproto"
swiftc -O "$D/srgbproto.swift" -o "$O/srgbproto"
swiftc -O "$D/screens.swift" -o "$O/screens"
clang -fobjc-arc -framework Foundation -framework VideoToolbox "$D/interp_probe.m" -o "$O/interp_probe"
echo "built into $O: hdrproto [--no-window] [--present linear|pq] [--ref 203] [--seconds 4], srgbproto, screens, interp_probe"
