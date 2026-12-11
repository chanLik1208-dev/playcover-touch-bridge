#!/bin/sh
# Real Mac Catalyst process (tests/catalyst_probe.m, PROBE_MIC=1: links AVFoundation + AudioToolbox, plays a tone like a game) with the real dylib from host.py's build
# path, for BOTH modes and every capture path: dormant until "audio on", then in-game capture -> AAC-ELD on the loopback audio port -> decoded and measured
# (tests/audio_probe_test.py, tests/audio_decode.m). Private ports 19501 (native) / 19502 (video) / 19503 (audio); never 19469-19474. The tone is quiet but real output.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -fobjc-arc -Wall -target arm64-apple-macos14.0 -isysroot "$SDK" -framework AudioToolbox -framework Foundation tests/audio_decode.m -o build/audio_decode
xcrun clang -fobjc-arc -Wall -DPROBE_MIC -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore -framework AVFoundation -framework AudioToolbox \
  -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist tests/catalyst_probe.m -o build/audio_probe
rm -rf build/AudioProbe.app; mkdir -p build/AudioProbe.app/Contents/MacOS
cp tests/catalyst_probe.plist build/AudioProbe.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" build/AudioProbe.app/Contents/Info.plist
cp build/audio_probe build/AudioProbe.app/Contents/MacOS/catalyst_probe
codesign --force --sign - build/AudioProbe.app >/dev/null 2>&1
status=0
for mode in minimal full; do
  PLAYTOUCH_INJECT=$mode python3 -I -c "
import sys; sys.path.insert(0, '.')
import host
host.BUILD.mkdir(exist_ok=True); host.RUNTIME = host.BUILD / 'runtime'; host.RUNTIME.mkdir(exist_ok=True)
host.build_dylib()
print(host.BUILD / host.DYLIB_NAME)" 2>&1 | grep -v "replacing existing signature" > build/audio_dylib_path.txt || true
  DYLIB=$(tail -1 build/audio_dylib_path.txt)
  for scenario in ${SCENARIOS:-unit-rioc unit-def unit-def16 engine}; do
    echo "== $mode dylib, $scenario"
    python3 -I tests/audio_probe_test.py "$DYLIB" "$PWD/build/AudioProbe.app/Contents/MacOS/catalyst_probe" "$PWD/build/audio_decode" "$scenario" 19501 19503 || status=1
  done
done
[ $status = 0 ] && echo "ALL: PASS" || echo "ALL: FAIL"
exit $status
