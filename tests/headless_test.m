// Standalone harness for Headless.m (+ FrameTap.m). NOT injected anywhere: a plain macOS AppKit program that
// creates an NSWindow whose layer is a CAMetalLayer, renders to it from a display link (what iOS games do),
// applies the same headless routine as the dylib (#include "../Headless.m") and measures:
//   * CGWindowListCopyWindowInfo: is the window listed, kCGWindowAlpha, kCGWindowIsOnscreen, layer
//   * NSWindow.occlusionState over time (percentage of samples that said "visible")
//   * display-link callbacks per second and drawables actually presented per second (3 s default)
//   * FrameTap packets per second on the loopback stream while the window is headless
//
//   sh tests/run_headless_test.sh            (check mode: default routine, with and without a cover window)
//   build/headless_test --matrix-line --alpha 0.01 --level 0 --cover     (one experiment, one result line)
//
// The window is only visible in the explicit control scenarios (--visible); every other scenario applies the
// headless routine before the window is ordered in.
#define PLAYTOUCH_FULL 1
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <spawn.h>
#include <signal.h>
#include <sys/wait.h>
#include <mach-o/dyld.h>
extern char **environ;
#include "../Headless.m"
#include "../FrameTap.m"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL: " __VA_ARGS__); printf("\n"); } else { printf("ok:   " __VA_ARGS__); printf("\n"); } } while (0)

static CAMetalLayer *gMetal;
static id<MTLCommandQueue> gQueue;
static _Atomic long gTicks, gDrawn, gNoDrawable;
static NSWindow *gWindow;

@interface Ticker : NSObject
- (void)tick:(CADisplayLink *)link;
@end
@implementation Ticker
- (void)tick:(CADisplayLink *)link {
    atomic_fetch_add(&gTicks, 1);
    @autoreleasepool {
        id<CAMetalDrawable> d = [gMetal nextDrawable];
        if (!d) { atomic_fetch_add(&gNoDrawable, 1); return; }
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        long n = atomic_load(&gTicks);
        rp.colorAttachments[0].clearColor = MTLClearColorMake((n / 20) % 2, (n / 20 + 1) % 2, 0.3, 1);
        id<MTLCommandBuffer> cb = [gQueue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        [cb presentDrawable:d];
        [cb commit];
        atomic_fetch_add(&gDrawn, 1);
    }
}
@end

static NSWindow *makeWindow(NSRect frame, BOOL metal, NSColor *colour) {
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered defer:NO];
    w.releasedWhenClosed = NO;
    NSView *view = [[NSView alloc] initWithFrame:((NSView *)w.contentView).bounds];
    if (metal) {
        gMetal = [CAMetalLayer layer];
        gMetal.device = MTLCreateSystemDefaultDevice();
        gMetal.pixelFormat = MTLPixelFormatBGRA8Unorm;
        gMetal.drawableSize = CGSizeMake(1280, 720);
        gMetal.framebufferOnly = YES;
        view.layer = gMetal;
        view.wantsLayer = YES;
    } else {
        view.wantsLayer = YES;
        view.layer.backgroundColor = colour.CGColor;
    }
    w.contentView = view;
    return w;
}

static NSDictionary *cgInfo(NSWindow *w) {
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)w.windowNumber));
    for (NSDictionary *d in list) if ([d[(id)kCGWindowNumber] intValue] == w.windowNumber) return d;
    return nil;
}
static NSDictionary *cgInfoOnScreenOnly(NSWindow *w) {
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *d in list) if ([d[(id)kCGWindowNumber] intValue] == w.windowNumber) return d;
    return nil;
}

static void pump(double seconds, void (^each)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([end timeIntervalSinceNow] > 0) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:0.01] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        if (each) each();
    }
}

// FrameTap client: counts packets (config/key/delta) on a background thread.
static _Atomic long gPackets, gKeys;
static _Atomic bool gClientStop;
static BOOL readFull(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n) { ssize_t r = recv(fd, p, n, 0); if (r <= 0) return NO; p += r; n -= r; }
    return YES;
}
static void startClient(const char *token) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {.sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(FT_PORT)};
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
        for (int i = 0; i < 50 && connect(fd, (void *)&a, sizeof(a)); i++) usleep(100000);
        NSString *auth = [NSString stringWithFormat:@"{\"token\":\"%s\"}\n{\"fps\":60,\"bitrate\":3000000,\"maxWidth\":640}\n", token];
        send(fd, auth.UTF8String, auth.length, 0);
        struct timeval tv = {.tv_sec = 1};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        while (!atomic_load(&gClientStop)) {
            uint32_t len;
            if (!readFull(fd, &len, 4)) continue;
            len = ntohl(len);
            if (len < 9 || len > FT_MAX_PACKET) break;
            uint8_t *body = malloc(len);
            if (!readFull(fd, body, len)) { free(body); break; }
            if (body[0] == 1 || body[0] == 2) atomic_fetch_add(&gPackets, 1);
            if (body[0] == 1) atomic_fetch_add(&gKeys, 1);
            free(body);
        }
        close(fd);
    });
}

typedef struct { double tickFps, drawnFps, visiblePct; long noDrawable; } Result;

static Result measure(double seconds) {
    long t0 = atomic_load(&gTicks), d0 = atomic_load(&gDrawn), n0 = atomic_load(&gNoDrawable);
    __block long samples = 0, visible = 0;
    pump(seconds, ^{
        samples++;
        if ((unsigned long)gWindow.occlusionState & NSWindowOcclusionStateVisible) visible++;
    });
    Result r = {(atomic_load(&gTicks) - t0) / seconds, (atomic_load(&gDrawn) - d0) / seconds, samples ? 100.0 * visible / samples : 0, atomic_load(&gNoDrawable) - n0};
    return r;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL visibleControl = NO, cover = NO, matrix = NO, check = NO, noFrameTap = NO;
        double secs = 3;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--visible")) visibleControl = YES;
            else if (!strcmp(argv[i], "--cover")) cover = YES;
            else if (!strcmp(argv[i], "--matrix-line")) matrix = YES;
            else if (!strcmp(argv[i], "--check")) check = YES;
            else if (!strcmp(argv[i], "--no-frametap")) noFrameTap = YES;
            else if (!strcmp(argv[i], "--alpha") && i + 1 < argc) htAlpha = atof(argv[++i]);
            else if (!strcmp(argv[i], "--level") && i + 1 < argc) { ++i; htLevel = strcmp(argv[i], "own") ? atol(argv[i]) : LONG_MIN; }
            else if (!strcmp(argv[i], "--policy") && i + 1 < argc) htPolicy = atol(argv[++i]);
            else if (!strcmp(argv[i], "--behavior") && i + 1 < argc) htBehavior = strtoul(argv[++i], NULL, 0);
            else if (!strcmp(argv[i], "--secs") && i + 1 < argc) secs = atof(argv[++i]);
        }
        if (argc > 2 && !strcmp(argv[1], "--cover-process")) {   // helper: opaque borderless window, accessory (no focus steal)
            double x, y, w, h; sscanf(argv[2], "%lf,%lf,%lf,%lf", &x, &y, &w, &h);   // x,y from the top left like the window server
            y = NSScreen.screens[0].frame.size.height - y - h;
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]; [NSApp finishLaunching];
            NSWindow *c = [[NSWindow alloc] initWithContentRect:NSMakeRect(x, y, w, h) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            c.backgroundColor = NSColor.darkGrayColor; c.opaque = YES; c.releasedWhenClosed = NO;
            [c orderFront:nil];
            pump(20, nil);
            return 0;
        }
        if (argc > 1 && !strcmp(argv[1], "--screen")) {   // helper for tests/run_viewport_catalyst_test.sh: main screen visible area, top-left origin like the window server
            NSScreen *main = NSScreen.screens.firstObject;
            NSRect f = main.frame, v = main.visibleFrame;
            printf("screen frame %.0fx%.0f visible %.0f,%.0f %.0fx%.0f\n", f.size.width, f.size.height, v.origin.x - f.origin.x, f.origin.y + f.size.height - (v.origin.y + v.size.height), v.size.width, v.size.height);
            return 0;
        }
        if (argc > 2 && !strcmp(argv[1], "--list-windows")) {   // helper for the Catalyst test: windows of a pid as seen by the window server
            int pid = atoi(argv[2]);
            NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
            for (NSDictionary *d in list) if ([d[(id)kCGWindowOwnerPID] intValue] == pid) {
                NSDictionary *b = d[(id)kCGWindowBounds];
                printf("window %s: kCGWindowAlpha %.2f onscreen %s layer %s bounds %.0f,%.0f %.0fx%.0f\n", [[d[(id)kCGWindowNumber] description] UTF8String], [d[(id)kCGWindowAlpha] doubleValue],
                       [d[(id)kCGWindowIsOnscreen] boolValue] ? "yes" : "no", [[d[(id)kCGWindowLayer] description] UTF8String], [b[@"X"] doubleValue], [b[@"Y"] doubleValue], [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]);
            }
            return 0;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];   // like a normal Catalyst app before the routine
        [NSApp finishLaunching];
        const char *token = "0123456789abcdef0123456789abcdef0123";
        if (!noFrameTap) ftStart(token);
        double screenFps = (double)NSScreen.mainScreen.maximumFramesPerSecond;

        if (!visibleControl) htHeadlessStart();   // before the window exists, like the dylib constructor
        gQueue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        gWindow = makeWindow(NSMakeRect(40, 60, 320, 180), YES, nil);
        Ticker *ticker = [Ticker new];
        CADisplayLink *link = [(NSView *)gWindow.contentView displayLinkWithTarget:ticker selector:@selector(tick:)];
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        // Flash detector: poll the window server from another thread (every ~1 ms) from before the window is ordered in
        // until 0.4 s after, remembering the highest alpha it was ever listed with.
        __block _Atomic int sampling = 1;
        __block double maxSeenAlpha = 0; __block long seenSamples = 0;
        CGWindowID wid = (CGWindowID)gWindow.windowNumber;
        dispatch_semaphore_t sampled = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            while (atomic_load(&sampling)) {
                NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
                for (NSDictionary *d in list) if ([d[(id)kCGWindowNumber] intValue] == (int)wid && [d[(id)kCGWindowIsOnscreen] boolValue]) {
                    seenSamples++; maxSeenAlpha = MAX(maxSeenAlpha, [d[(id)kCGWindowAlpha] doubleValue]);
                }
                usleep(1000);
            }
            dispatch_semaphore_signal(sampled);
        });
        usleep(20000);
        [gWindow orderFront:nil];   // headless: htHookOrder applies the routine right before this takes effect
        pump(0.4, nil);
        atomic_store(&sampling, 0);
        dispatch_semaphore_wait(sampled, DISPATCH_TIME_FOREVER);
        double firstAlpha = maxSeenAlpha;
        pid_t coverPid = 0;
        if (cover) {   // an opaque window of ANOTHER process (another "app") exactly on top of it
            char exe[4096]; uint32_t size = sizeof(exe); _NSGetExecutablePath(exe, &size);
            NSRect f = gWindow.frame;
            char geo[128]; snprintf(geo, sizeof(geo), "%.0f,%.0f,%.0f,%.0f", f.origin.x - 4, NSScreen.screens[0].frame.size.height - f.origin.y - f.size.height - 4, f.size.width + 8, f.size.height + 8);
            char *args[] = {exe, "--cover-process", geo, NULL};
            posix_spawn(&coverPid, exe, NULL, NULL, args, environ);
        }
        pump(0.5, nil);
        if (!noFrameTap) startClient(token);
        pump(0.7, nil);   // let the stream connect and the encoder start

        long p0 = atomic_load(&gPackets);
        Result r = measure(secs);
        double packetFps = (atomic_load(&gPackets) - p0) / secs;
        NSDictionary *info = cgInfo(gWindow), *onScreen = cgInfoOnScreenOnly(gWindow);
        double cgAlpha = [info[(id)kCGWindowAlpha] doubleValue];
        long occl = (long)gWindow.occlusionState;

        if (matrix) {
            printf("alpha=%-5.2f level=%-5s cover=%d | displayLink %.1f/s (screen %.0f) drawn %.1f/s noDrawable %ld | visible %.0f%% occl=%ld | cgAlpha=%s onScreenList=%s frametap %.1f pkt/s\n",
                   htAlpha, htLevel == LONG_MIN ? "own" : [NSString stringWithFormat:@"%ld", htLevel].UTF8String, cover,
                   r.tickFps, screenFps, r.drawnFps, r.noDrawable, r.visiblePct, occl,
                   info ? [NSString stringWithFormat:@"%.2f", cgAlpha].UTF8String : "(not listed)", onScreen ? "yes" : "no", packetFps);
        } else {
            printf("== %s%s, alpha %.2f ==\n", visibleControl ? "visible control" : "headless", cover ? " + cover window" : "", visibleControl ? 1.0 : htAlpha);
            printf("flash detector: highest on-screen alpha seen while ordering in = %.2f (%ld samples on screen)\n", firstAlpha, seenSamples);
            printf("CGWindowList after %.1f s: %s, kCGWindowAlpha %.2f, kCGWindowIsOnscreen %s, layer %s\n", secs, info ? "listed" : "not listed", cgAlpha,
                   [info[(id)kCGWindowIsOnscreen] boolValue] ? "yes" : "no", [[info[(id)kCGWindowLayer] description] UTF8String]);
            printf("occlusionState visible in %.0f%% of samples (last value %ld; 2 = visible)\n", r.visiblePct, occl);
            printf("display link %.1f callbacks/s (screen max %.0f), drawables presented %.1f/s, nextDrawable==nil %ld times\n", r.tickFps, screenFps, r.drawnFps, r.noDrawable);
            printf("FrameTap: %.1f video packets/s over %.1f s (keyframes so far %ld)\n", packetFps, secs, atomic_load(&gKeys));
        }

        if (check) {
            BOOL hidden = !visibleControl;
            CHECK(!hidden || firstAlpha == 0.0, "window never on screen with alpha > 0 while being ordered in (max seen %.2f)", firstAlpha);
            CHECK(!hidden || (cgAlpha == htAlpha && (!onScreen || [onScreen[(id)kCGWindowAlpha] doubleValue] == htAlpha)),
                  "CGWindowList reports kCGWindowAlpha %.2f (on-screen list entry: %s)", cgAlpha, onScreen ? "present with that alpha" : "absent");
            CHECK(!hidden || gWindow.ignoresMouseEvents, "ignoresMouseEvents");
            CHECK(!hidden || !gWindow.hasShadow, "hasShadow off");
            CHECK(!hidden || NSApp.activationPolicy == NSApplicationActivationPolicyAccessory, "activation policy accessory (no Dock icon / Cmd-Tab)");
            CHECK(!hidden || (gWindow.collectionBehavior & NSWindowCollectionBehaviorTransient && gWindow.collectionBehavior & NSWindowCollectionBehaviorIgnoresCycle
                              && gWindow.collectionBehavior & NSWindowCollectionBehaviorFullScreenNone), "collectionBehavior transient|ignoresCycle|fullScreenNone (0x%lx)", (unsigned long)gWindow.collectionBehavior);
            CHECK(!hidden || (gWindow.isVisible && !gWindow.isMiniaturized && !NSApp.isHidden), "window still counts as visible, not minimized, app not hidden");
            CHECK(!hidden || htActivity != nil, "NSProcessInfo activity held");
            CHECK(r.visiblePct > 95, "occlusionState visible in %.0f%% of samples", r.visiblePct);
            CHECK(r.tickFps > 0.85 * screenFps, "display link keeps full rate: %.1f/s of %.0f", r.tickFps, screenFps);
            CHECK(r.drawnFps > 0.85 * screenFps, "drawables presented at full rate: %.1f/s", r.drawnFps);
            CHECK(noFrameTap || packetFps > 40, "FrameTap still produces frames: %.1f packets/s (60 fps target)", packetFps);
            if (hidden) {   // a window that appears later (second game window / dialog) is treated the same
                NSWindow *later = makeWindow(NSMakeRect(700, 80, 200, 120), NO, NSColor.systemBlueColor);
                [later orderFront:nil];
                NSDictionary *li = cgInfo(later);
                CHECK(li == nil || [li[(id)kCGWindowAlpha] doubleValue] == 0.0, "window created later is headless at once (alpha %.2f)", [li[(id)kCGWindowAlpha] doubleValue]);
                pump(1.3, nil);
                CHECK(later.alphaValue == htAlpha && later.ignoresMouseEvents, "window created later is headless after the 1 s sweep");
                [later orderOut:nil];
            }
            printf(failures ? "RESULT: FAIL (%d)\n" : "RESULT: PASS\n", failures);
        }
        // clean up: stop everything before exiting
        atomic_store(&gClientStop, true);
        [link invalidate];
        if (coverPid) { kill(coverPid, SIGTERM); int st; waitpid(coverPid, &st, 0); }
        [gWindow orderOut:nil];
        pump(0.2, nil);
    }
    return failures ? 1 : 0;
}
