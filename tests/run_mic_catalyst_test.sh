#!/bin/sh
# Real Mac Catalyst process (tests/catalyst_probe.m, PROBE_MIC=1, linking AVFoundation + AudioToolbox) with the real dylib from host.py's build path, for BOTH
# modes: launches, stays alive, stays dormant until the first "mic on", then the mic hooks + loopback mic port (tests/mic_probe_test.py).
# Private ports 19495 (native) / 19496 (video) / 19497 (mic); never 19469-19474. The probe is headless (alpha 0).
set -e
cd "$(dirname "$0")/.."
mkdir -p build
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -fobjc-arc -Wall -DPROBE_MIC -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore -framework AVFoundation -framework AudioToolbox \
  -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist tests/catalyst_probe.m -o build/mic_probe
rm -rf build/MicProbe.app; mkdir -p build/MicProbe.app/Contents/MacOS
cp tests/catalyst_probe.plist build/MicProbe.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" build/MicProbe.app/Contents/Info.plist
cp build/mic_probe build/MicProbe.app/Contents/MacOS/catalyst_probe
codesign --force --sign - build/MicProbe.app >/dev/null 2>&1
status=0
for mode in minimal full; do
  PLAYTOUCH_INJECT=$mode python3 -I -c "
import sys; sys.path.insert(0, '.')
import host
host.BUILD.mkdir(exist_ok=True); host.RUNTIME = host.BUILD / 'runtime'; host.RUNTIME.mkdir(exist_ok=True)
host.build_dylib()
print(host.BUILD / host.DYLIB_NAME)" 2>&1 | grep -v "replacing existing signature" > build/mic_dylib_path.txt || true
  DYLIB=$(tail -1 build/mic_dylib_path.txt)
  echo "== $mode dylib"
  python3 -I tests/mic_probe_test.py "$DYLIB" "$PWD/build/MicProbe.app/Contents/MacOS/catalyst_probe" 19495 19497 || status=1
done
[ $status = 0 ] && echo "ALL: PASS" || echo "ALL: FAIL"
exit $status
