#!/bin/sh
# Adaptive viewport end to end inside a REAL Mac Catalyst process: builds tests/catalyst_probe.m (PROBE_RESIZE=1: the Metal layer's
# drawableSize follows the window like a Resizable PlayCover game), builds TouchBridgeFull.dylib (and TouchBridge.dylib for the
# minimal check) with host.py's own build path into build/vptest, injects it like host.py does and drives the op
# {"op":"viewport","w":..,"h":..} through host.native() on PRIVATE ports 19497 (touch bridge, PLAYTOUCH_NATIVE_PORT) and 19498
# (FrameTap, PLAYTOUCH_VIDEO_PORT). A running bridge on 19469-19472 is never touched, nor is the dylib in the PlayCover container.
# Checks that the window content aspect follows the client's aspect (UIWindow bounds, CAMetalLayer drawableSize, window-server
# frame inside the screen's visible area), debounce, validation, and that FrameTap's next config packet carries the new aspect.
# A probe window flashes for a few seconds in the two non-headless scenarios. Run: sh tests/run_viewport_catalyst_test.sh
set -e
cd "$(dirname "$0")/.."
mkdir -p build/vptest
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -fobjc-arc -Wall -o build/vptest/headless_test tests/headless_test.m \
  -framework AppKit -framework Foundation -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
xcrun clang -fobjc-arc -Wall -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist \
  tests/catalyst_probe.m -o build/vptest/catalyst_probe
APP=build/vptest/Probe.app
rm -rf $APP; mkdir -p $APP/Contents/MacOS
cp tests/catalyst_probe.plist $APP/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" $APP/Contents/Info.plist
cp build/vptest/catalyst_probe $APP/Contents/MacOS/catalyst_probe
codesign --force --sign - $APP >/dev/null 2>&1
exec python3 -I tests/viewport_probe_test.py "$PWD"
