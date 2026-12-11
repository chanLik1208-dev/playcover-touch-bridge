#!/bin/sh
# iOS client tests on macOS (no device, no simulator):
#   1. unit + codec round trips (real VideoToolbox H.264 / HEVC encode -> FrameTap packet format -> PacketParser -> VideoAssembler -> decode)
#   2. index.html's HEVC hvcC / codec-string builder against VideoToolbox's own output (needs node)
#   3. live: the real FrameTap.m (Metal, Annex-B packets) behind the real host.py (HTTPS, self-signed cert, TLS pinning),
#      driven by PlayTouchAPI / StreamReceiver / PlaySession from the app's Core sources; also the JPEG (minimal) path.
# 3b. remote keyboard: PlaySession.sendText / status.keyboard against a fake game text field behind the real host.py; index.html kbDiff via node.
# 4: daemon.py + DaemonAPI (library client): tests/daemon_test.py.
# Uses private ports 19482 (FrameTap), 19483 (HTTPS), 19484 (HTTP) so a running bridge is not disturbed.
set -e
cd "$(dirname "$0")/../.."
ROOT=$(pwd)
mkdir -p build
TOKEN=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
xcrun swiftc -parse-as-library -swift-version 5 -O -o build/ios_tests ios/tests/Tests.swift ios/PlayTouch/PlayTouch/Core/*.swift
xcrun clang -DFT_PORT=19482 -fobjc-arc -Wno-unused-function -Wno-unused-variable -o build/frametap_server tests/frametap_server.m \
  -framework Foundation -framework CoreGraphics -framework Metal -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface
status=0
./build/ios_tests dump-configs build/ios_configs.json || status=1
if command -v node >/dev/null; then
  node ios/tests/hvcc_check.mjs build/ios_configs.json || status=1
else
  echo "skip: node not found, index.html hvcC check not run"
fi
if command -v node >/dev/null; then node ios/tests/viewport_check.mjs || status=1; fi   # index.html viewportPx (same vectors as Viewport.pixels)
if command -v node >/dev/null; then node ios/tests/stats_check.mjs || status=1; fi   # index.html rolling stats / clock sync / latency (same vectors as StatMath, ClockSync)
if command -v node >/dev/null; then node ios/tests/textdiff_check.mjs || status=1; fi
if command -v node >/dev/null; then node ios/tests/adaptive_check.mjs || status=1; fi   # index.html adaptive-quality controller (same vectors as AutoQuality.swift)   # index.html remote-keyboard diff (same vectors as TextDiff)

# game audio: Audio.swift's encoder (selftest = a sine through the same AAC-ELD path as the live capture) -> the app's PacketParser + AACDecoder
xcrun swiftc -parse-as-library -O -target arm64-apple-macos14.0 Audio.swift -o build/audio 2>/dev/null && ./build/audio selftest 1 > build/audio_selftest.bin && ./build/ios_tests audio-decode build/audio_selftest.bin || status=1

./build/frametap_server $TOKEN 40 build/frametap_stats.json 2>build/frametap_server.log &
FT=$!
FT_STATS_FILE=build/frametap_stats.json python3 ios/tests/live_host.py full 19483 19482 $TOKEN build/ios_record_full.json >build/ios_host_full.log 2>&1 &
HF=$!
if command -v ffmpeg >/dev/null; then
  ffmpeg -loglevel error -y -f lavfi -i testsrc=size=640x360 -frames:v 1 build/ios_test.jpg
  python3 ios/tests/live_host.py minimal 19484 build/ios_test.jpg $TOKEN build/ios_record_min.json >build/ios_host_min.log 2>&1 &
  HM=$!
fi
sleep 3
./build/ios_tests live-full "https://127.0.0.1:19483/#$TOKEN" || status=1
if [ -n "$HM" ]; then ./build/ios_tests live-minimal "http://127.0.0.1:19484/#$TOKEN" || status=1; fi
kill $HF $FT $HM 2>/dev/null || true
sleep 0.5
python3 - <<'PY' || status=1
import json, sys
ok = True
def check(c, m):
    global ok
    print(('ok:   ' if c else 'FAIL: ') + m)
    ok = ok and c
full = json.load(open('build/ios_record_full.json'))
touch = [r for r in full if r['op'] == 'touch']
events = [e for r in touch for e in r['events']]
check(full and full[0]['op'] == 'reset', 'host saw reset first (like index.html on load)')
check([e['phase'] for e in events if e['id'] == 3] == ['down', 'cancel'], 'finger 3: down, cancel reached host')
check([e['phase'] for e in events if e['id'] == 0][0] == 'down' and [e['phase'] for e in events if e['id'] == 0][-1] == 'up', 'finger 0: down ... up in order')
moves = [e for e in events if e['id'] == 0 and e['phase'] == 'move']
check(len(moves) == 1 and abs(moves[0]['x'] - 0.15) < 1e-9, 'five queued moves coalesced into one (latest position)')
check(all(set(e) == {'id', 'phase', 'x', 'y'} for e in events), 'event JSON has exactly id/phase/x/y')
check(any(r['op'] in ('status', 'keepalive') for r in full), 'status polling reached host')
check(full[-1]['op'] == 'reset', 'host saw reset on pause/shutdown')
check([r['viewport'] for r in full if r['op'] == 'viewport'] == [{'w': 2622, 'h': 1206}, {'w': 1170, 'h': 540}], 'host saw the viewport once connected (2622x1206) and, after two quick changes, only the last one (1170x540)')
texts = [r['text'] for r in full if r['op'] == 'text']
check(texts == [{'insert': 'ey', 'backspace': 1, 'submit': False}, {'insert': '', 'backspace': 0, 'submit': True}, {'insert': 'late', 'backspace': 0, 'submit': False}], 'host saw the text ops in order, normalized (hi -> hey: backspace 1 + insert "ey"; submit; late)')
mn = json.load(open('build/ios_record_min.json')) if __import__('os').path.exists('build/ios_record_min.json') else []
if mn:
    check([e['phase'] for r in mn if r['op'] == 'touch' for e in r['events']] == ['down', 'up'], 'minimal: touch down/up reached host')
sys.exit(0 if ok else 1)
PY
# 4. daemon.py (game library) with a fake PlayCover folder + fake host.py, plus the Swift DaemonAPI against it (private ports 19495/19496, temp dirs)
python3 tests/daemon_test.py --swift build/ios_tests || status=1
exit $status
