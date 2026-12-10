#!/bin/sh
# Builds tests/frametap_test.m for macOS (host arch, not injected) and runs it for several drawable formats
# (H.264), then HEVC, then a runtime h264 -> hevc -> h264 switch.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
xcrun clang -DFT_PORT=${FT_TEST_PORT:-19482} -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -o build/frametap_test tests/frametap_test.m \
  -framework Foundation -framework CoreGraphics -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
status=0
for fmt in bgra srgb bgr10a2; do
  ./build/frametap_test $fmt h264 || status=1
done
./build/frametap_test bgra hevc || status=1     # HEVC Main from the first config
./build/frametap_test bgra switch || status=1   # h264 -> hevc -> h264 at runtime
exit $status
