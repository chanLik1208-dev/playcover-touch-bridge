#!/bin/sh
# Builds tests/headless_test.m (plain macOS AppKit program, nothing is injected) and runs the headless checks:
# once plain, once with an opaque "other app" window covering the game window.
# Add `matrix` to print the experiment table that chose the defaults in Headless.m (takes ~1 minute, flashes a
# visible control window for a few seconds).
set -e
cd "$(dirname "$0")/.."
mkdir -p build
xcrun clang -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -o build/headless_test tests/headless_test.m \
  -framework AppKit -framework Foundation -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
if [ "$1" = "matrix" ]; then
  ./build/headless_test --matrix-line --visible
  ./build/headless_test --matrix-line --visible --cover
  for alpha in 0 0.01; do
    for level in own 0 25 101; do
      for cover in "" --cover; do
        lv="--level $level"
        ./build/headless_test --matrix-line --alpha $alpha $lv $cover
      done
    done
  done
  exit 0
fi
status=0
./build/headless_test --check || status=1
./build/headless_test --check --cover || status=1
exit $status
