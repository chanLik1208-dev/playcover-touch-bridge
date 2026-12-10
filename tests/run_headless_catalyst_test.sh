#!/bin/sh
# End-to-end Headless.m test inside a REAL Mac Catalyst process: builds tests/catalyst_probe.m (a tiny UIKit app with a
# CAMetalLayer rendered from a CADisplayLink, no game code), builds TouchBridgeFull.dylib with host.py's own build path,
# injects it exactly like host.py does (DYLD_INSERT_LIBRARIES + PLAYTOUCH_TOKEN + PLAYTOUCH_HEADLESS=1) and reports
# per scenario: window server view (kCGWindowAlpha / layer), display-link rate, UIApplication / UIScene state.
#
#   sh tests/run_headless_catalyst_test.sh             baseline, headless, headless + another app's window on top
#   sh tests/run_headless_catalyst_test.sh inactive    also: another app (Finder) in front; the previous front app is restored
#
# The only visible things: the baseline window and a dark grey cover window, a few seconds each.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -fobjc-arc -Wall -o build/headless_test tests/headless_test.m \
  -framework AppKit -framework Foundation -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
xcrun clang -fobjc-arc -Wall -target arm64-apple-ios15.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore -Wl,-sectcreate,__TEXT,__info_plist,tests/catalyst_probe.plist \
  tests/catalyst_probe.m -o build/catalyst_probe
# Catalyst needs a bundle (bundle id + scene manifest).
rm -rf build/Probe.app; mkdir -p build/Probe.app/Contents/MacOS
cp tests/catalyst_probe.plist build/Probe.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :LSMinimumSystemVersion string 14.0" -c "Add :NSPrincipalClass string UIApplication" build/Probe.app/Contents/Info.plist
cp build/catalyst_probe build/Probe.app/Contents/MacOS/catalyst_probe
codesign --force --sign - build/Probe.app >/dev/null 2>&1
# The dylib comes from host.py's build path (full mode). The runtime copy goes to build/runtime, not the PlayCover container.
PLAYTOUCH_INJECT=full python3 -I -c "
import sys; sys.path.insert(0, '.')
import host
host.BUILD.mkdir(exist_ok=True); host.RUNTIME = host.BUILD / 'runtime'; host.RUNTIME.mkdir(exist_ok=True)
host.build_dylib()" 2>&1 | grep -v "replacing existing signature" || true
DYLIB="$PWD/build/TouchBridgeFull.dylib"
TOKEN=0123456789abcdef0123456789abcdef0123
OUT=build/probe.out
status=0

# scenario NAME INJECT(0|1) COVER(0|1) INACTIVE(0|1)
scenario() {
  name=$1; inject=$2; cover=$3; inactive=$4
  if [ "$inject" = 1 ]; then
    env DYLD_INSERT_LIBRARIES="$DYLIB" PLAYTOUCH_TOKEN=$TOKEN PLAYTOUCH_HEADLESS=1 build/Probe.app/Contents/MacOS/catalyst_probe 10 >$OUT 2>/dev/null &
  else
    build/Probe.app/Contents/MacOS/catalyst_probe 10 >$OUT 2>/dev/null &
  fi
  pid=$!
  cover_pid=""; prev=""
  sleep 2.5
  windows=$(build/headless_test --list-windows $pid)
  if [ "$cover" = 1 ]; then   # opaque window of another process exactly over the probe window (bounds from the window server)
    geo=$(echo "$windows" | awk '/bounds/ { n = split($0, a, "bounds "); split(a[2], b, /[ ,x]/); printf "%d,%d,%d,%d", b[1] - 10, b[2] - 10, b[3] + 20, b[4] + 20; exit }')
    build/headless_test --cover-process "$geo" & cover_pid=$!
  fi
  if [ "$inactive" = 1 ]; then
    prev=$(lsappinfo info -only bundleid "$(lsappinfo front)" | sed -n 's/.*bundleID="\([^"]*\)".*/\1/p')
    open -b com.apple.finder; sleep 1
  fi
  sleep 3
  windows=$(build/headless_test --list-windows $pid)
  wait $pid || true
  [ -n "$cover_pid" ] && { kill $cover_pid 2>/dev/null; wait $cover_pid 2>/dev/null || true; }
  [ -n "$prev" ] && open -b "$prev"
  echo "== $name"
  echo "$windows" | sed 's/^/   /'
  awk '/ t=/ { split($2, t, "="); n = t[2] + 0; if (n >= 3) { for (i = 1; i <= NF; i++) if ($i == "displayLink") { split($(i+1), f, "/"); if (min == "" || f[1] < min) min = f[1]; sum += f[1]; cnt++ } }
         for (i = 1; i <= NF; i++) { if ($i ~ /^app=/) states[$i] = 1; if ($i ~ /^scene=/) states[$i] = 1 } }
       /UIScene/ { events = events " " $2 }
       END { printf "   display link t>=3 s: min %s/s, mean %.1f/s over %d s\n   states seen:", min, cnt ? sum / cnt : 0, cnt; for (s in states) printf " %s", s; printf "\n   scene events:%s\n", events }' $OUT
  MIN=$(awk '/ t=/ { split($2, t, "="); if (t[2] + 0 >= 3) for (i = 1; i <= NF; i++) if ($i == "displayLink") { split($(i+1), f, "/"); if (m == "" || f[1] < m) m = f[1] } } END { print m + 0 }' $OUT)
  if [ "$inject" = 1 ]; then
    bad=$(echo "$windows" | awk '{ for (i = 1; i <= NF; i++) if ($i == "kCGWindowAlpha" && $(i+1) + 0 > 0) c++ } END { print c + 0 }')
    shown=$(echo "$windows" | grep -c "kCGWindowAlpha" || true)
    if [ "$bad" != 0 ] || [ "$shown" = 0 ]; then echo "   FAIL: window not listed with alpha 0"; status=1; else echo "   ok: every window of the process has kCGWindowAlpha 0.00"; fi
    if [ "$MIN" -lt 50 ]; then echo "   FAIL: display link dropped below 50/s"; status=1; else echo "   ok: display link never below 50/s"; fi
    if grep -q "background" $OUT; then echo "   FAIL: UIKit reported background"; status=1; else echo "   ok: UIApplication / UIScene never background"; fi
  fi
}

scenario "baseline: not injected" 0 0 0
scenario "headless" 1 0 0
scenario "headless + another process's opaque window on top" 1 1 0
scenario "(info) baseline + another process's opaque window on top" 0 1 0
if [ "$1" = inactive ]; then scenario "headless + another app (Finder) in front" 1 0 1; fi
rm -f $OUT
[ $status = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $status
