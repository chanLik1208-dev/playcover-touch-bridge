#!/bin/sh
# Real Mac Catalyst process (tests/catalyst_probe.m, PROBE_GAMEPAD=1) with the real dylib from host.py's build path, for BOTH modes
# (minimal and full): launches, stays alive >= 5 s, stays dormant until asked, then gamepad passthrough + haptics (tests/gamepad_probe_test.py).
# Private ports 19490 (native) / 19491 (video); never 19469-19472. The game window is headless (alpha 0). The probe is built twice: without and with
# GameController linked (a game that links it vs. one that does not: the dylib then loads it itself, lazily).
set -e
cd "$(dirname "$0")/.."
mkdir -p build
SDK=$(xcrun --sdk macosx --show-sdk-path)
for variant in plain gc; do
  extra=""; [ $variant = gc ] && extra="-DPROBE_GC -framework GameController"
  xcrun clang -fobjc-arc -Wall -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
    -framework UIKit -framework Foundation -framework Metal -framework QuartzCore $extra -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist \
    tests/catalyst_probe.m -o build/gp_probe_$variant
  rm -rf build/GpProbe_$variant.app; mkdir -p build/GpProbe_$variant.app/Contents/MacOS
  cp tests/catalyst_probe.plist build/GpProbe_$variant.app/Contents/Info.plist
  /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" build/GpProbe_$variant.app/Contents/Info.plist
  cp build/gp_probe_$variant build/GpProbe_$variant.app/Contents/MacOS/catalyst_probe
  codesign --force --sign - build/GpProbe_$variant.app >/dev/null 2>&1
done
status=0
for mode in minimal full; do
  # The dylib comes from host.py's own build path; the runtime copy goes to build/runtime, not the PlayCover container.
  PLAYTOUCH_INJECT=$mode python3 -I -c "
import sys; sys.path.insert(0, '.')
import host
host.BUILD.mkdir(exist_ok=True); host.RUNTIME = host.BUILD / 'runtime'; host.RUNTIME.mkdir(exist_ok=True)
host.build_dylib()
print(host.BUILD / host.DYLIB_NAME)" 2>&1 | grep -v "replacing existing signature" > build/gp_dylib_path.txt || true
  DYLIB=$(tail -1 build/gp_dylib_path.txt)
  for variant in plain gc; do
    echo "== $mode dylib, probe: $variant"
    python3 -I tests/gamepad_probe_test.py "$DYLIB" "$PWD/build/GpProbe_$variant.app/Contents/MacOS/catalyst_probe" 19490 || status=1
  done
done
[ $status = 0 ] && echo "ALL: PASS" || echo "ALL: FAIL"
exit $status
