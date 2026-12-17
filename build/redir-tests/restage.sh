#!/bin/sh
# copy the staged engine into the scratch package and rebuild naru-probe
set -e
cd /private/tmp/claude-501/s/040464070820/scratchpad/redir/pkg
rm -rf Frameworks/FreeRDP.xcframework
cp -R "/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote/build/xcframework-redir/FreeRDP.xcframework" Frameworks/
swift build -c release --product naru-probe 2>&1 | grep -E "error|Build complete"
