#!/bin/zsh
H=/private/tmp/claude-501/s/040464070820/scratchpad/interp/pkg/.build/release/interp-harness
run() { $H timing "$@" 2>/dev/null }
for sz in "1920 1080" "2560 1440" "2560 1600" "3840 2160"; do
  for sc in movingWindow scrollingText video; do
    for f in 15 24 30; do run ${=sz} $sc $f 60 auto 4; done
    run ${=sz} $sc 30 120 auto 4
  done
done
run 1920 1080 movingWindow 30 60 off 4
run 3840 2160 movingWindow 30 60 off 4
run 1920 1080 caret 30 60 auto 4
run 3840 2160 caret 30 60 auto 4
run 1920 1080 sceneCut 30 60 auto 4
run 1920 1080 movingWindow 60 60 auto 4
run 1920 1080 movingWindow 60 120 auto 4
run 1920 1080 movingWindow 30 60 auto 4 0.3
run 1920 1080 movingWindow 30 60 3 4
run 1920 1080 movingWindow 15 60 4 4
