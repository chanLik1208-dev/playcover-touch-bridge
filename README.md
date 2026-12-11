<p align="center">
  <a href="https://github.com/PlayCover/PlayCover"><img src="site/assets/playcover-logo.png" width="88" height="88" align="middle" alt="PlayCover logo"></a>
  &nbsp;&nbsp; × &nbsp;&nbsp;
  <a href="https://hematenergi.github.io/playcover-touch-bridge/"><img src="site/favicon.svg" width="88" height="88" align="middle" alt="PlayCover Touch Bridge logo"></a>
</p>

<h1 align="center">PlayCover Touch Bridge</h1>

<p align="center">Use your Android touchscreen to control PlayCover games on Mac, with independent multitouch and game video over USB.</p>

<p align="center">
  <a href="https://hematenergi.github.io/playcover-touch-bridge/">Website</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#compatibility">Compatibility</a> ·
  <a href="https://github.com/hematenergi/playcover-touch-bridge/issues">Report an issue</a>
</p>

![Honkai: Star Rail running on Mac with numbered touch markers from Android](site/assets/multitouch.webp)

Each finger reaches [PlayTools](https://github.com/PlayCover/PlayTools) as a separate touch inside the iOS game. Hold a virtual stick with one finger and move the camera with another. Android Chrome displays the game and sends touch input; there is no Android app to install.

An independent community project for [PlayCover](https://github.com/PlayCover/PlayCover), developed and tested with **Honkai: Star Rail**. The current launcher targets HSR; other games need adaptation.

## Compatibility

| Component | Tested with |
| --- | --- |
| Mac | Apple Silicon |
| PlayCover | 3.1.0 with PlayTools |
| Game | Honkai: Star Rail (global iOS) |
| Phone | Samsung Galaxy A54, Android Chrome |

You also need **Python 3, ADB and Xcode command-line tools** on the Mac, a USB connection, USB debugging authorized on the phone, and macOS Screen Recording permission for the capture helper or launching terminal. The game must already be installed in PlayCover.

Other Android devices and PlayCover versions have not been verified. To adapt the launcher for another game, see [SKILL.md](SKILL.md).

## Quick start

1. Get the project:

   ```sh
   git clone https://github.com/hematenergi/playcover-touch-bridge.git
   cd playcover-touch-bridge
   ```

2. Connect the phone by USB and authorize USB debugging.
3. Quit HSR if it is already open. The bridge must launch the game with its temporary touch module.
4. Double-click **Start.command** in the project folder, or run `./Start.command` in Terminal. Keep the Terminal window open.
5. Chrome opens on the phone automatically. Tap **Fullscreen**, turn the phone to landscape, and touch the game picture.

**Stop:** press **Ctrl+C** in the bridge Terminal. To play normally again, quit the game and reopen it through PlayCover. **Release touches** on the phone releases all held contacts.

## Stream and touch controls

### Video

Tap **Stream** on the phone to change settings without restarting the game.

| Preset | FPS | Width | JPEG quality |
| --- | --- | --- | --- |
| Responsive | 60 | 640 px | 35% |
| Balanced (default) | 60 | 960 px | 45% |
| Sharp | 30 | 1280 px | 70% |

Custom settings support 30/45/60 FPS, widths of 640/960/1280/1600 px, and JPEG quality of 20–90%. Tap **Apply** to save them for the next launch. These settings affect the video feed, not the game’s graphics settings. The FPS counter shows frames drawn by the phone browser, not the selected target.

### Toolbar

Drag the **⠿** handle to move the toolbar. **↔ / ↕** switches its orientation; the default is vertical at the left edge. The handle also supports arrow keys, and the toolbar stays inside the viewport after rotation or fullscreen changes.

Under **Stream → Toolbar**, choose the layout, normal opacity, faded opacity, and two-second auto-fade. Touch the toolbar to wake it; reset its position to return it to the left edge. These preferences save immediately in the phone’s local storage, separately from video settings.

### Mac touch markers

Enable **Touch markers on Mac** in **Stream** to see numbered contacts over the foreground game window. The transparent overlay follows the window and ignores mouse input. Markers hide when fingers lift, input expires, or another Mac app takes focus.

## How it works

The bridge captures the Mac game window and sends JPEG frames to Android Chrome. The phone sends independent touch contacts back to PlayTools’ touch API, allowing simultaneous UIKit touches rather than a fixed keyboard or pointer mapping.

The launcher injects a temporary module using `DYLD_INSERT_LIBRARIES`. It does not patch the installed game binary, PlayTools framework, or existing keymaps.

The host listens on Mac loopback ports **19470** and **19471**. ADB reverse provides USB access, and requests require a random session token. Closing the phone page or losing its heartbeat releases held touches, with a fallback timeout of about **3–4 seconds**.

## Injection level: `PLAYTOUCH_INJECT`

One switch decides what is loaded into the game process (and therefore how video is captured):

| Value | Injected dylib | Video | Extra permission |
| --- | --- | --- | --- |
| `minimal` (default) | `TouchBridge.dylib`: touch input only, no `sendEvent:` hook | ScreenCaptureKit helper (`Capture.swift`), JPEG | Screen Recording |
| `full` | `TouchBridgeFull.dylib` = touch + `FrameTap.m` + `Headless.m` | H.264 taken from the game's own Metal output, decoded by WebCodecs on the phone | none |

```sh
PLAYTOUCH_INJECT=full ./Start.command
```

The two dylibs are separate builds, so in `minimal` mode no FrameTap code is loaded at all. In `minimal` mode `/health` omits `deliveredEvents` and `maxSimultaneousTouches` (they come from the diagnostic hook that only the full build has). The active mode is printed at startup.

**Full mode details.** `FrameTap.m` swizzles `-[CAMetalLayer nextDrawable]`, `presentDrawable:*` / `commit` on the concrete command buffer class and `present*` on the drawable class. It adds one scale/convert pass to the game's own command buffer and hands the result to a VideoToolbox H.264 encoder. It only works while a phone is watching, never blocks the render thread (frames are dropped instead), and sets `framebufferOnly = NO` on the layer while streaming (restored afterwards; this can cost some GPU time). The stream is served at `/stream` (token header required) and settings map to encoder fps, max width and bitrate (quality 20-90 = 2-9 Mbit/s); the touch-marker option does not apply. WebCodecs only exists in secure contexts, so full mode serves HTTPS with a self-signed certificate (`PLAYTOUCH_TLS=0` turns that off, but then Safari has no `VideoDecoder`). The first visit needs "Show Details > visit this website" in Safari. If the browser has no WebCodecs, the page shows a notice and falls back to the JPEG capture helper.

### Video codec: H.264 or HEVC (full mode)

`codec` is part of the stream settings (`"h264"` default, or `"hevc"`): the **Stream** panel has a *Video codec* selector in full mode, `POST /settings` accepts `codec` (a client that omits it keeps the current codec), it is validated, persisted in `build/stream-settings.json` and forwarded to FrameTap as `{"codec":"h264"|"hevc"}`. Switching recreates the encoder session (HEVC Main, real-time, no frame reordering) and the next frame is a keyframe preceded by a new config packet; viewers need no reconnect.

The packet format is unchanged except for the **config packet (type 0)**: its payload now starts with a 1-byte codec id (`1` = H.264, `2` = HEVC) followed by the Annex-B parameter sets with 4-byte start codes (H.264: SPS+PPS, HEVC: VPS+SPS+PPS). Older streams had no codec byte; since an Annex-B payload always starts with `0x00`, a first byte of `0` means "legacy H.264". Clients (index.html, the iOS app) accept both. In the browser HEVC is decoded with WebCodecs using an `hvc1.*` codec string and an hvcC description built from the VPS/SPS/PPS; if the browser cannot decode HEVC the page says so and stays on H.264 (the host is switched back).

### Headless (full mode): game window invisible on the Mac

`PLAYTOUCH_HEADLESS` (default `1`, only meaningful with `PLAYTOUCH_INJECT=full`; `PLAYTOUCH_HEADLESS=0` shows the window normally):

```sh
PLAYTOUCH_INJECT=full ./Start.command        # headless
PLAYTOUCH_HEADLESS=0 PLAYTOUCH_INJECT=full ./Start.command   # window visible as before
```

`Headless.m` is compiled into `TouchBridgeFull.dylib` only (behind `PLAYTOUCH_FULL`) and starts only when `PLAYTOUCH_TOKEN` is set **and** `PLAYTOUCH_HEADLESS=1` is in the game's environment (host.py sets it). In `minimal` mode host.py prints a note (only if you set the variable yourself) and carries on normally.

What it does, in the game process (AppKit is reached through `objc_msgSend`, because UIKit-on-Mac code cannot import it):

- every `NSWindow`: `alphaValue = 0`, `ignoresMouseEvents`, no shadow, excluded from the Window menu, `collectionBehavior = transient | ignoresCycle | fullScreenNone | canJoinAllSpaces`, `canHide = NO`, `hidesOnDeactivate = NO`, window level 101;
- `NSApp` activation policy `accessory`: no Dock icon, no Cmd-Tab entry (menu bar disappears too);
- one `NSProcessInfo` activity (`UserInitiated | LatencyCritical`) for the whole session: no App Nap, no timer coalescing;
- re-applied to new windows *before* they are ordered in (swizzle of `-[NSWindow orderWindow:relativeTo:]`, so there is no flash), on become-key/main/update notifications, and every second.

It never minimizes, hides the app or calls `orderOut:`, because then the window really is "not visible" and iOS games pause rendering.

**Why level 101 and alpha 0.** Measured with `sh tests/run_headless_test.sh matrix` (60 Hz display, Metal layer drawn from a display link, another process's opaque window on top): `alphaValue` 0 and 0.01 behave the same, and an alpha 0 window still counts as visible to `occlusionState`. What flips it to "not visible" is another app's opaque window covering it at the same level (0% visible samples, regardless of alpha). From `NSStatusWindowLevel` (25) upward nothing can cover it, so it stays visible (100% of samples). Hence level 101 (popup-menu level; mouse events pass through anyway) and alpha 0.

**Measured results** (MacBook Air M5, macOS 27.2.1, 3 s windows, display 60 Hz):

| Check | Result |
| --- | --- |
| `kCGWindowAlpha` of the window in `CGWindowListCopyWindowInfo` | 0.00 (still listed as on-screen, layer 101, invisible); never above 0 while being ordered in (polled every ~1 ms) |
| `occlusionState` visible, alone / with another process's opaque window on top | 100% / 100% (without level 101: 100% / 0%) |
| Display-link callbacks, drawables presented | 60.0-60.3 / s each (visible control window: 60.0-60.3 / s) |
| FrameTap H.264 packets while headless | 60.0-60.3 / s |
| Real Mac Catalyst process (`tests/catalyst_probe.m`, dylib injected like host.py does) | window alpha 0.00 layer 101; activation policy `Foreground` -> `UIElement`; display link 60/s every second; `UIApplication` stays `active`, `UIScene` stays `foregroundActive`, no background notification, also with another process's opaque window on top and with Finder in front |

How UIKit behaves: in these tests occlusion did **not** change the UIScene state or the display-link rate, even for a plain visible window with another process's opaque window placed over it, so on this macOS version the iOS "backgrounded" pause is not triggered by occlusion; the level 101 / activity measures are protection against it, not something that was seen to fail. The probe is started directly (like host.py starts the game), not through LaunchServices; activation behaviour of a game started some other way, a Space/Stage Manager switch, display sleep and a lock screen were not tested. Display sleep or a lock screen will most likely stall the game (not verified): keep the display awake while streaming, for example with `caffeinate -d`.

Not in scope: the window cannot be used with the mouse any more (that is the point; use the phone), and anything that needs a visible window on the Mac (first-run dialogs, logins) needs `PLAYTOUCH_HEADLESS=0` once.

Tests: `sh tests/run_frametap_test.sh` (FrameTap + encoder + packet format for H.264, HEVC and a runtime codec switch, no game needed; uses private port 19482 so it also runs while a real bridge is up), `python3 tests/host_relay_test.py` (host relay with a fake game), `sh tests/run_headless_test.sh` (headless routine + FrameTap on a macOS Metal window, with and without another process's window on top; `matrix` prints the experiment table; briefly shows a visible control window) and `sh tests/run_headless_catalyst_test.sh [inactive]` (the same dylib injected into a real Mac Catalyst probe app; `inactive` temporarily puts Finder in front and restores your front app).

### Adaptive viewport (full mode): the stream follows the phone's screen

The game uses PlayCover's "Resizable" resolution, so its render size follows the window size. Without help a 4:3 window shows letterboxed on a 19.5:9 phone, and a headless window cannot be resized by hand. Clients therefore report their screen and the Mac resizes the game window to the same aspect:

- **Op** `{"op":"viewport","w":<px>,"h":<px>}` via `POST /input` (same token / origin / size checks). `host.py` accepts integers 200..8192 per side with aspect between 1:3 and 3:1 (else 400) and forwards only `w`/`h`. Reply: `{"ok":true,"viewport":{"w":..,"h":..,"applied":bool},"reason":..,"window":{..},"drawable":{..},"encoded":{..}}`. `reason` says why nothing happened (`aspect unchanged`, `debounced` + `pending`, `disabled ...`, `no game window yet`). In `minimal` mode the game answers `{"error":"viewport needs full mode"}`; `host.py` turns that into a 200 `{"ok":false,"ignored":true,...}` and clients ignore it.
- **Who sends it.** `index.html`: page area (`innerWidth` x `innerHeight`, landscape order) times `devicePixelRatio`, on connect, after every reconnect and on resize / rotation (250 ms debounce, deduplicated); it does not measure `#stage`, whose size follows the video. iOS app: the play view's bounds times the screen scale, safe area ignored (we draw fullscreen), same rule (`Viewport.pixels`, same test vectors as `viewportPx`: `ios/tests/viewport_vectors.json`).
- **What the game process does** (`Viewport.m`, full build only): resizes the game's `NSWindow` so the content view's aspect equals the client's (content view = what the game draws into; a Catalyst window uses a full-size content view, so the title bar area is included, measured against the UIWindow bounds). The content is as large as the window's screen `visibleFrame` allows, frame computed with `frameRectForContentRect:` and centred; `contentAspectRatio` is set too. At most one resize per 300 ms (a later request is applied by a trailing timer, the newest wins) and only when the aspect differs from the current one by more than 1 %. If AppKit shrinks the window further, that result is accepted.
- **When it is active:** only with `PLAYTOUCH_HEADLESS=1` (the default in full mode: nobody sits in front of the window) or with `PLAYTOUCH_ADAPT=1` for a visible window (a visible window otherwise belongs to you and is never touched: reply `applied:false`, `disabled`).
- **Video.** FrameTap follows the drawable: when the scaled output size changes it recreates the encoder session at the new size and sends a new config packet + keyframe (frames of the old size still in flight are dropped, so the old session is not re-created). The browser (WebCodecs, `paint()` reads the frame size) and the iOS app (`VideoAssembler` -> `AVSampleBufferDisplayLayer`, content rect from the new format) reconfigure on every config packet; touch mapping uses the new size.
- **Status** (`/health`, every `/input` reply, full mode): `window` = game window content size in points, `drawable` = the game's Metal layer in pixels (only known while somebody watches), `encoded` = stream size. Shown in the browser's Stream dialog and in the iPhone app's overlay (`Mac 1470x676 - stream 640x294`).
- `PLAYTOUCH_VIDEO_PORT` / `PLAYTOUCH_NATIVE_PORT` (1024-65535) override FrameTap's / the touch bridge's loopback port (tests only; `host.py` always uses 19472 / 19471).

Tests (private ports 19497 / 19498, never the running game's 19469-19472): `sh tests/run_viewport_catalyst_test.sh` (real dylib in a Mac Catalyst probe whose Metal drawable follows the window: UIWindow bounds, drawableSize, window-server frame inside the screen's visible area, FrameTap's next config read from the H.264 SPS, debounce, validation, disabled / `PLAYTOUCH_ADAPT=1` / minimal build; flashes two short visible probe windows), `python3 tests/host_relay_test.py` (op passthrough), `sh ios/tests/run_ios_tests.sh` (`Viewport.pixels` + `viewportPx` vectors, status sizes, `PlaySession` sends viewport and coalesces quick changes, resolution change mid-stream through the assembler).

Not verified: with the real game (PlayTools may impose its own window size limits), with several displays, and over long sessions.

### Game audio, microphone and adaptive quality (iPhone app; audio also in the web client where AAC-ELD decodes)

- **Game audio to the phone** (default `PLAYTOUCH_AUDIO=hook`, captured INSIDE the game, no permission prompt): `AudioTap.m` (in both dylibs) rebinds `AudioUnitSetProperty` / `AudioOutputUnitStart` right after launch and wraps the render callback of the game's output AudioUnit (RemoteIO / DefaultOutput / VoiceProcessingIO; the path Unity / FMOD use), and hooks `-[AVAudioEngine startAndReturnError:]` to tap the node that feeds the engine's output. It is dormant (callbacks only pass through) until the first `GET /audio` listener: `host.py` then sends `{"op":"audio","on":true}`, the game encodes AAC-ELD 48 kHz stereo (128 kbit/s) in-process and serves it on its loopback port (`PLAYTOUCH_AUDIO_PORT`, default 19473, same token handshake and packets as before), which `host.py` relays at `GET /audio`; the last listener leaving sends `on:false`. `/stats` `audio.source` names the hook path that delivered samples (`AudioUnit:RemoteIO`, `AVAudioEngine`, ...). Limits: a callback the game set before the hook existed is wrapped only when its unit is (re)started; AudioQueue / OpenAL that do not sit on a covered unit are not captured. `PLAYTOUCH_AUDIO=sck` keeps the old outside-the-game path (`build/audio` from `Audio.swift`, ScreenCaptureKit, needs Screen Recording). The phone plays it through a ~40 ms jitter buffer, aligned to the video latency when the clock is synced. Toggle "Sound" (on by default). "Mute Mac" mutes the Mac's output while you play on the phone (in hook mode the capture is before the Mac's volume, so muting does not silence the phone); it is a 15 s lease that the client renews, so it is restored when you turn it off, the phone disconnects, or `host.py` exits.
- **Microphone to the game** (inside the game, opt-in): toggle "Microphone" (off by default, never remembered; iOS asks for permission when it is first turned on). 16 kHz mono PCM goes up one chunked `POST /mic` to `host.py`, which forwards it to the game's loopback port (`PLAYTOUCH_MIC_PORT`, default 19474). `Mic.m` is dormant until the first mic data, then hooks `AVAudioInputNode` taps and `AudioUnitRender` (input element) and feeds those the phone's audio (silence when nothing arrives). Not covered: AudioQueue input, `AVCaptureSession`, and taps the game installed before the mic was turned on. Use headphones, or the game hears itself through the phone's speaker.
- **Adaptive quality** (full mode, default "Auto" for bitrate and width): once a second the client looks at RTT, received bitrate vs target, late/dropped frames and the capture-to-display latency trend. On congestion the bitrate drops x0.7 (min 3 Mbit/s), then the width one step; after 10 healthy seconds the bitrate rises x1.15 (width follows when the bitrate suits it), capped at 50 Mbit/s and the phone's native width. Choosing a fixed bitrate or width turns it off. The debug line shows `auto: 18 Mbps 2560px — reason`. The controller's values are sent as `POST /settings` with `"auto": true`: applied immediately, not saved.

### Debug overlay: latency, protocol and Mac-side numbers

A small monospace, semi-transparent overlay (`pointer-events: none` / not user-interactive: touches pass through to the game) in `index.html` (toolbar button **Debug: off / line / full**) and in the iPhone app (panel button **Debug info**, top right). The choice is remembered (localStorage / UserDefaults); refresh about 2 times per second. Collection is cheap and the extra requests (ping every 500 ms, Mac stats every 1 s in the full view, a stats upload every 2 s) only run while the overlay is on.

- **Shown:** transport (`HTTPS chunked /stream` in full mode, `HTTP(S) JPEG long-poll` in minimal), codec, stream size, game render (drawable) size, target fps; received fps, shown fps, bitrate in kbps (bytes received per second), keyframes received, frames late/dropped on the client (decoder queue overflow, frame replaced before it was drawn, display not ready), decoder errors; network RTT (median of the last 10 `/ping` round trips, best one in brackets); touch RTT (`POST /input` touch batch send -> response, median and p95 of the last 50); capture->display latency (median / p95 of the last 100 frames); from the Mac: encoder time per frame, capture->send time, encoder fps, frames skipped because the pipeline was busy, delta frames dropped because the sockets were backed up.
- **Latency is an estimate.** The game clock is `CLOCK_UPTIME_RAW` in microseconds (the clock of the packet pts: capture time = `ptsBaseUs` + pts). `GET /ping` returns `{"ok":true,"nowUs":<game clock>,"ptsBaseUs":<game clock at pts 0>}`; the client does an NTP-style exchange: `offset = server - (t0 + t1) / 2` from the sample with the lowest RTT of the last 10 (game clock = phone clock + offset, error bound +-RTT/2, shown in the overlay). Latency = `display time + offset - (ptsBase + pts)`; display time is when the frame is drawn (browser `paint`) or handed to `AVSampleBufferDisplayLayer` (app), so the real photon latency is one display refresh or so later. Samples below 0 or above 10 s (clock not synced yet, stream restarted so `ptsBase` changed) are not used.
- **Mac side** (`FrameTap.m`): `encoderMs` = `VTCompressionSessionEncodeFrame` submit -> output callback, `captureToSendMs` = capture (pts) -> packet handed to the client sockets, `encoderFps`, `skippedBusy`, `droppedBackpressure`, `framesEncoded`, `keyframes`; avg / p95 / max over the last 5 s. `ping` and `stats` are two more ops of the touch bridge's loopback socket, answered on its socket thread (not the main queue), token-checked; the minimal build answers `ping` (clock only, `ptsBaseUs` 0) and `stats` without encoder numbers.
- **Endpoints** (token header, same Host / Origin rules): `GET /ping`, `GET /stats` = `{"inject","uptimeS","settings","host":{"viewers","relayFps","relayKbps","packets","keyframes","streamError"},"game":{<the numbers above>},"clients":{"web-ab12cd":{<what that overlay measured>,"ageMs":..}}}`, and `POST /stats {"id":"web-ab12cd","stats":{...}}` which the overlays use to upload their snapshot (id <= 32 chars of `[A-Za-z0-9_-]`, at most 8 clients kept, entries older than 30 s are dropped). From a laptop: `curl -k -H "X-PlayTouch-Token: $TOKEN" https://<mac>:19470/stats | python3 -m json.tool`.

Measured locally (MacBook Air M5, FrameTap rendering solid colours at 30 fps / 320 px, no real game): encoder avg **2.5 ms**, p95 **3.4 ms**; capture->send avg **3.4 ms**, p95 **4.5 ms**; Mac Catalyst probe with the real dylib: encoder avg 2.8 ms, ping round trip 0.23 ms through the touch bridge. Phone, host and game on the same Mac (one clock, so these are real values; over Wi-Fi the estimate carries +-RTT/2): capture->display median **5-8 ms**, p95 **9-22 ms** in the browser (headless Chrome, WebCodecs) and the Swift client, ping RTT **1-2 ms**.

Tests: `sh tests/run_frametap_test.sh` (encoder numbers, `ptsBase` / `nowUs` on one clock), `python3 tests/host_relay_test.py` (`/ping`, `/stats` auth, origin, validation, client cap), `sh tests/run_viewport_catalyst_test.sh` (real dylib: ping/stats ops on the socket thread, clock = `CLOCK_UPTIME_RAW`, wrong token refused), `sh ios/tests/run_ios_tests.sh` (the maths: median, p95, rolling window, NTP offset, latency, with the same vectors `ios/tests/stats_vectors.json` run by `node ios/tests/stats_check.mjs` against `index.html`; live: `PlaySession` against the real FrameTap behind the real host.py), `node tests/debug_overlay_browser_test.mjs` (headless Chrome with WebCodecs, ports 19487-19489: the overlay's numbers, pass-through, persistence, `GET /stats`).

## Native iPhone app (`ios/PlayTouch`)

A native client for the same HTTP interface (UIKit + a SwiftUI connect screen, Apple frameworks only, iOS 17+, landscape, bundle id `local.playtouch.remote`). Scan the QR code printed by `host.py` (or paste the URL); the address and token are kept in the Keychain behind Face ID (`biometryCurrentSet`), the server certificate's SHA-256 is pinned on first use (trust-on-first-use). Full mode: `/stream` packets -> `AVSampleBufferDisplayLayer` (DisplayImmediately); minimal mode: `/frame` JPEG long-poll. Up to 10 fingers with stable ids, one batched `POST /input` in flight at a time, moves coalesced per display-link frame. The small `...` handle (top-left) opens fps / release touches / reconnect / codec / disconnect.

```sh
xcodebuild -project ios/PlayTouch/PlayTouch.xcodeproj -scheme PlayTouch -destination 'id=<device udid>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <device udid> <path to PlayTouch.app>
sh ios/tests/run_ios_tests.sh      # parser / Annex-B / codec round trips + live test against the real host.py and FrameTap on macOS
```

## Game library on the iPhone (`daemon.py`)

`daemon.py` is the always-on Mac side: the PlayTouch app lists the games installed in PlayCover, you tap one, and remote play starts. No per-game QR code.

```sh
./Daemon.command            # double-click or run it; keep the window open in the background (no autostart)
python3 daemon.py --pair    # prints a QR code + URL and writes build/pair-qr.png; scan it once in the app ("Scan QR code")
```

- **Transport.** HTTPS on LAN port **19469** with the same self-signed certificate files as `host.py` (`build/tls.*`), so the app's trust-on-first-use pin covers both ports (the app copies the daemon pin to the game port). If the Mac's LAN address changes the daemon exits; start Daemon.command again (a new certificate is created for the new address), then pair again.
- **Pairing secret.** `build/daemon.json` (0600), sent as `X-PlayTouch-Pair` (constant-time compare). The app keeps host + secret in the Face-ID-protected Keychain item. `python3 daemon.py --pair --rotate` makes a new secret at once, without a restart; old pairings stop working. Five failed attempts from one address lock that address out for a minute (429). The log has no secrets or session tokens; `build/host-daemon.log` (host.py output with the session URL) is 0600 and wiped once the URL has been read.
- **Endpoints** (all need the header): `GET /games` (`bundleId, name, version, iconURL` for every `*.app` in PlayCover's Applications folder), `GET /icon/<bundleId>` (largest declared icon PNG; iOS CgBI PNGs are converted with `sips` and cached in `build/icons`; ids are looked up in the folder listing, nothing is built from the path), `GET /session`, `POST /start {bundleId, inject, headless, codec[, restart]}`, `POST /stop`.
- **Start.** Spawns `host.py` as a child with `PLAYTOUCH_APP / _INJECT / _HEADLESS / _CODEC / _HOST` (`PLAYTOUCH_CODEC` is new in `host.py`: it overrides the codec from `stream-settings.json` for that run, full mode only), waits until it prints its URL and returns `{running, bundleId, url, token, inject, headless, codec}`. One game at a time: starting another one stops the current one first; the same game with the same video mode returns the running session (`reused: true`) unless `restart` is set. If host.py refuses (the game was already opened outside the bridge) you get `409` with its message and that game is left alone.
- **Stop.** `host.py` gets SIGTERM (SIGKILL after 5 s), then the game process it launched gets SIGTERM.
- **Adopt.** A `host.py` that is already running (`build/session.json` token + it answers `/settings` on 19470) is adopted, whether started by hand or before a daemon restart; stopping or restarting the daemon never touches it (`AbandonProcessGroup` in the plist). Only `/stop` (or `/start` of another game) ends it. The game is found by its executable path.
- **App.** After pairing the app opens a grid of icons + names (pull to refresh, "Running" badge on the current game). Tap a game for the options sheet (video mode simple/full, hide the window, H.264/HEVC; remembered per game), then it starts and connects by itself. The `...` panel has **Back to game library** (disconnect only, the game keeps running) and **End game** (`POST /stop`). The old manual QR/URL connect is under the library's `...` menu and on the connect screen. Strings are Traditional Chinese (Taiwan) with English fallback.
- **macOS permissions (not verified).** The daemon reads another app's container (`~/Library/Containers/io.playcover.PlayCover`); macOS may ask once to let python access it. `minimal` mode needs Screen Recording for the python binary that runs the daemon. `full` mode needs neither.

Tests: `python3 tests/daemon_test.py [--swift build/ios_tests]` (daemon on private port 19495 with a temp fake PlayCover folder, a fake icon with CgBI PNG, tests/fake_host.py; auth, rate limit, `/games`, `/icon` incl. traversal, start/stop/reuse, adopt, daemon restart; with `--swift` also the app's `DaemonAPI`), included in `sh ios/tests/run_ios_tests.sh`.

## Remote keyboard (both injection levels)

When the game focuses a text field (login, chat, naming), the phone can type into it. `TouchBridge.m` (minimal and full build, no extra swizzle) finds the current first responder with a responder-chain probe (`sendAction:to:nil` + one category method) and with `UITextField/UITextView` begin/end-editing and `UIKeyboardWillShow/Hide` notifications. Unity's hidden `UITextField`/`UITextView` is a normal `UIKeyInput` first responder, so it is covered.

- `status` (also in `/health` and every `/input` reply) now carries `keyboard: {active, text, secure, keyboardType, returnKeyType, shown}`. `text` is cut to 256 UTF-16 units at a character boundary and is always empty for secure fields; nothing logs it.
- New op `{"op":"text","insert":"...","backspace":N,"submit":bool}` through `POST /input` (same token / origin / 16000-byte checks). Order: `deleteBackward` N times, `insertText:`, then submit (`textFieldShouldReturn:` + `EditingDidEndOnExit` for a `UITextField`, `insertText:"\n"` for a text view). `insert` <= 512 UTF-16 units, `backspace` 0..512; host.py validates and forwards only these keys. With no focused field the reply is `400 {"error":"No text field is focused"}`.
- `index.html`: when `keyboard.active` turns true a bar appears with a prominent "輸入文字" button (iOS Safari only opens its keyboard from a tap); the input is prefilled (not for secure fields, which use `type=password`), every edit becomes a diff (`kbDiff`: one backspace per removed character, then an insert), Enter submits, the bar hides when the field closes. IME composition is sent when it ends.
- iOS app: a hidden `UITextField` becomes first responder by itself, keyboard type / return key / secure entry are mapped from the status, a preview bar sits above the keyboard (the keyboard overlays the picture, touches keep working), a small keyboard button re-opens it after you hide it.
- Caveats: edits apply at the game field's caret (the diff assumes it is at the end); text longer than 256 units is only mirrored up to 256; the phone resyncs from the game's text after you stop typing for 1.5 s.

Tests (private ports only): `python3 tests/host_relay_test.py` (text passthrough), `sh tests/run_keyboard_catalyst_test.sh` (real dylib in a Mac Catalyst probe with a plain and a secure `UITextField`, port 19491 via `PLAYTOUCH_NATIVE_PORT`), `node tests/keyboard_browser_test.mjs` (headless Chrome + fake game field, ports 19485/19486), `sh ios/tests/run_ios_tests.sh` (diff logic in Swift and node, `PlaySession.sendText` against a fake field).

## Limits and measured results

- **HSR-specific launcher.** The current game path is `~/Library/Containers/io.playcover.PlayCover/Applications/com.HoYoverse.hkrpgoversea.app`.
- **JPEG video, no audio forwarding.** Stream targets go up to 60 FPS. Actual performance depends on the game, Mac, and phone.
- **Restart after changing the game window’s orientation or aspect ratio.** Cropping uses its current aspect ratio and the Mac window’s title bar height.
- **Verified in use:** independent touch IDs, simultaneous UIKit touches, live video and working control on Galaxy A54, live resolution/quality changes, and numbered Mac touch markers. Not every mini game has been tested.
- **Observed video rate:** around 48–54 decoded FPS on the connected Galaxy A54 with a 60 FPS target, while switching between 640 px / 35% and 960 px / 45%. End-to-end latency and long-session stability have not been instrumented.

<details>
<summary>Video renderer notes</summary>

The browser requests the latest available frame after decoding the previous one, skipping older frames instead of accumulating an MJPEG playback queue. Frames use a native image element; the earlier desynchronized canvas could retain an old visible surface while its pixels and FPS counter updated.

Visual synchronization was checked against a contemporaneous server frame during the mini game. A retained browser frame cursor also recovers when the host’s frame counter resets.

</details>

## Development and removal

`TouchBridge.m` receives touches inside the game. `Capture.swift` captures window frames. `host.py` serves the browser UI in `index.html`.

**Do not share `build/session.json`: it contains the local session token.** Game output and capture diagnostics stay under `build/`.

<details>
<summary>Transport and toolbar checks</summary>

Run `python3 self_check.py` while the bridge is active for transport and authentication checks. It does not send game touches.

For the toolbar check, unlock the phone and show the bridge in Android Chrome, then run:

```sh
adb forward tcp:19472 localabstract:chrome_devtools_remote
node ui_check.mjs
adb forward --remove tcp:19472
```

The toolbar check requires Node 22+. It exercises touch dragging, input isolation, orientation, fade, opacity, viewport bounds, and persistence, then restores the original toolbar preferences. Remove the debug forwarding when finished, including if the check fails.

</details>

To remove the bridge, stop it, quit HSR, then delete the project folder and `~/Library/Containers/io.playcover.PlayCover/TouchBridge/`. Nothing auto-starts.

## Credits and feedback

Built by [Dany Arkham / hematenergi](https://github.com/hematenergi), also the author of [Fragment](https://github.com/hematenergi/fragment). Licensed under [MIT](LICENSE).

Built for [PlayCover](https://github.com/PlayCover/PlayCover), using [PlayTools](https://github.com/PlayCover/PlayTools) for touch input. This project is not an official PlayCover release.

[Report an issue](https://github.com/hematenergi/playcover-touch-bridge/issues) with your Mac and macOS version, PlayCover version, game, Android model, and what happened. Reports from other games are welcome; start with [SKILL.md](SKILL.md) when adapting the bridge.
