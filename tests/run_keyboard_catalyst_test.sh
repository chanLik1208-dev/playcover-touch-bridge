#!/bin/sh
# Remote keyboard end to end inside a REAL Mac Catalyst process: builds tests/catalyst_probe.m (PROBE_KEYBOARD=1 shows a
# plain and a secure UITextField), builds TouchBridge.dylib (minimal, no FrameTap) with host.py's own build path, injects it
# like host.py does and drives it through host.native() on the PRIVATE port 19491 (PLAYTOUCH_NATIVE_PORT; a running
# bridge on 19470-19472 is never touched). Checks status.keyboard, text insert / backspace / submit, validation, secure fields.
# A small probe window is shown for a few seconds. Run: sh tests/run_keyboard_catalyst_test.sh
set -e
cd "$(dirname "$0")/.."
mkdir -p build/kbtest
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -fobjc-arc -Wall -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist \
  tests/catalyst_probe.m -o build/kbtest/catalyst_probe
APP=build/kbtest/Probe.app
rm -rf $APP; mkdir -p $APP/Contents/MacOS
cp tests/catalyst_probe.plist $APP/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" $APP/Contents/Info.plist
cp build/kbtest/catalyst_probe $APP/Contents/MacOS/catalyst_probe
codesign --force --sign - $APP >/dev/null 2>&1
exec python3 -I tests/keyboard_probe_test.py "$PWD"
