#!/bin/sh
# Exercise the actual GameController bridge without Wine or a title.
# With --live, squeeze L2/R2 for a light pulse and press Options to end.
set -eu
cd "$(dirname "$0")/../../.."
mkdir -p target
/usr/bin/clang -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -Wall -Werror \
    tools/metal/bridge/test-dualsense.m -framework AppKit -framework QuartzCore \
    -framework CoreHaptics -framework GameController -o target/test-dualsense
if [ "${1:-}" = --live ]; then
    exec target/test-dualsense --live
fi
/usr/bin/arch -arm64 target/test-dualsense
/usr/bin/arch -x86_64 target/test-dualsense
