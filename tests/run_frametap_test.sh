#!/bin/sh
# Builds tests/frametap_test.m for macOS (host arch, not injected) and runs it for several drawable formats.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
xcrun clang -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -o build/frametap_test tests/frametap_test.m \
  -framework Foundation -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
status=0
for fmt in bgra srgb bgr10a2; do
  ./build/frametap_test $fmt || status=1
done
exit $status
