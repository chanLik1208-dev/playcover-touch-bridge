// Viewport.m - adapt the game window to the client's screen (full mode only).
//
// Compiled only into TouchBridgeFull.dylib (-DPLAYTOUCH_FULL). TouchBridge.m calls ptViewportApply() for the op
//   {"op":"viewport","w":<px>,"h":<px>}
// and ptDisplayApply() for {"op":"display","x","y","w","h"} / {"op":"display","off":true} (move the window onto the host's 120 Hz virtual display and back)
// and ptViewportInfo() to put the window / drawable / encoder sizes into every status reply.
//
// The game uses PlayCover's "Resizable" resolution, so its render size follows the window. This file resizes the game's NSWindow
// so the CONTENT aspect equals the client's aspect (the phone then shows the picture without letterboxing):
//   * the content area is as large as the window's screen visibleFrame allows while keeping the aspect (frame computed with
//     frameRectForContentRect:, centred in the visibleFrame; AppKit may still shrink it, then we accept what we got),
//   * contentAspectRatio is set as well, so the window keeps the aspect,
//   * at most one resize per 300 ms (a later request inside the window is applied by a trailing timer, the latest one wins),
//     and only if the requested aspect differs from the window's current content aspect by more than 1 %.
// Active only when PLAYTOUCH_HEADLESS=1 (nobody sits in front of the window) or PLAYTOUCH_ADAPT=1 (explicit opt-in for a
// visible window); otherwise the reply says applied=false and the window is never touched.
//
// UIKit-on-Mac code cannot import AppKit, so everything goes through objc_msgSend (same technique as Headless.m). Every
// function runs on the main thread (TouchBridge.m dispatches the request there). The struct-returning msgSend casts are
// valid because the dylib is arm64-only (no objc_msgSend_stret).

#ifdef PLAYTOUCH_FULL
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <math.h>

extern NSDictionary *ftSizeInfo(void);   // FrameTap.m
extern void ftSetClientWidth(int w);     // FrameTap.m

#define VP_MIN_PX 200
#define VP_MAX_PX 8192
#define VP_MAX_ASPECT 3.0           // 3:1 ... 1:3
#define VP_DEBOUNCE 0.3             // seconds between two resizes
#define VP_ASPECT_TOLERANCE 0.01    // relative

static int gVpLaunchHz;   // PLAYTOUCH_DISPLAY said the game was launched with a 120 Hz virtual display (0 = no); reported in every status reply
static BOOL gVpOnVirtual, gVpSaved;   // the window sits on the 120 Hz virtual display (op "display"); its previous frame is kept for the way back
static CGRect gVpSavedFrame;
static NSTimeInterval gVpLastApply = -1000;
static BOOL gVpTrailing;
static int gVpWantW, gVpWantH;

static id     vpGetId(id o, const char *s)               { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static BOOL   vpGetBool(id o, const char *s)             { return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static CGRect vpGetRect(id o, const char *s)             { return ((CGRect (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static CGRect vpRectFor(id o, const char *s, CGRect r)   { return ((CGRect (*)(id, SEL, CGRect))objc_msgSend)(o, sel_registerName(s), r); }

static id vpApp(void) {
    void **slot = (void **)dlsym(RTLD_DEFAULT, "NSApp");
    return slot ? (__bridge id)*slot : nil;
}

static BOOL vpEnabled(void) {
    const char *adapt = getenv("PLAYTOUCH_ADAPT"), *headless = getenv("PLAYTOUCH_HEADLESS");
    return (adapt && !strcmp(adapt, "1")) || (headless && !strcmp(headless, "1"));
}

// The game window = the visible NSWindow with the largest frame (Catalyst processes can own small helper windows).
static id vpGameWindow(void) {
    id app = vpApp();
    Class windowClass = NSClassFromString(@"NSWindow");
    if (!app || !windowClass) return nil;
    id best = nil;
    double bestArea = 0;
    for (id w in vpGetId(app, "windows")) {
        if (![w isKindOfClass:windowClass] || !vpGetBool(w, "isVisible") || !vpGetId(w, "contentView")) continue;
        CGSize s = vpGetRect(w, "frame").size;
        if (s.width * s.height > bestArea) { bestArea = s.width * s.height; best = w; }
    }
    return best;
}

// What the game draws into: the content view (a Catalyst window uses a full-size content view, so this includes the title bar
// area; contentLayoutRect would leave it out and give the wrong aspect, measured against the UIWindow bounds).
static CGSize vpContentSize(id w) { return vpGetRect(vpGetId(w, "contentView"), "bounds").size; }

static NSDictionary *vpSize(double w, double h) { return @{@"w": @((long)lround(w)), @"h": @((long)lround(h))}; }

// Window content size in points + the sizes FrameTap sees. Merged into every status reply by TouchBridge.m.
NSDictionary *ptViewportInfo(void) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    id w = vpGameWindow();
    if (w) {
        CGSize c = vpContentSize(w);
        info[@"window"] = vpSize(c.width, c.height);
        double scale = ((double (*)(id, SEL))objc_msgSend)(w, sel_registerName("backingScaleFactor"));
        info[@"windowPx"] = vpSize(c.width * scale, c.height * scale);
        info[@"backingScale"] = @(scale);
    }
    id screen = w ? vpGetId(w, "screen") : nil;   // the display the window is on decides the CADisplayLink rate
    if (screen) {
        SEL maxSel = sel_registerName("maximumFramesPerSecond");
        NSInteger maxFps = [screen respondsToSelector:maxSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(screen, maxSel) : 0;
        id number = [vpGetId(screen, "deviceDescription") objectForKey:@"NSScreenNumber"];
        info[@"screen"] = @{@"maxFps": @(maxFps), @"displayID": number ?: @0, @"virtual": @(gVpOnVirtual)};
    }
    [info addEntriesFromDictionary:ftSizeInfo()];
    info[@"adapt"] = @(vpEnabled());
    info[@"launchDisplayHz"] = @(gVpLaunchHz);
    return info;
}

// Resizes the window; returns the reason it did nothing, or nil when it resized.
static NSString *vpResize(int pw, int ph) {
    id win = vpGameWindow();
    if (!win) return @"no game window yet";
    if (gVpOnVirtual) return @"on virtual display";   // the window fills the virtual display; the host restarts that for a new aspect
    double aspect = (double)pw / ph;
    CGSize current = vpContentSize(win);
    if (current.width > 0 && current.height > 0 && fabs(aspect / (current.width / current.height) - 1) <= VP_ASPECT_TOLERANCE) return @"aspect unchanged";

    id screen = vpGetId(win, "screen");
    if (!screen) { Class sc = NSClassFromString(@"NSScreen"); screen = sc ? vpGetId(sc, "mainScreen") : nil; }
    if (!screen) return @"no screen";
    CGRect visible = vpGetRect(screen, "visibleFrame");
    // What the window adds around the content (frameRectForContentRect: knows the style mask: title bar, full-size content view).
    CGRect probe = vpRectFor(win, "frameRectForContentRect:", CGRectMake(0, 0, 100, 100));
    double chromeW = probe.size.width - 100, chromeH = probe.size.height - 100;   // 0 for a full-size content view, the title bar otherwise
    double availW = visible.size.width - chromeW, availH = visible.size.height - chromeH;
    if (availW < 100 || availH < 100) return @"screen too small";
    double cw = floor(MIN(availW, availH * aspect)), ch = round(cw / aspect);
    if (ch > availH) { ch = floor(availH); cw = round(ch * aspect); }
    CGRect content = CGRectMake(0, 0, cw, ch);
    CGRect nf = vpRectFor(win, "frameRectForContentRect:", content);
    nf.origin.x = floor(visible.origin.x + (visible.size.width - nf.size.width) / 2);
    nf.origin.y = floor(visible.origin.y + (visible.size.height - nf.size.height) / 2);
    ((void (*)(id, SEL, CGSize))objc_msgSend)(win, sel_registerName("setContentAspectRatio:"), CGSizeMake(cw, ch));
    ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(win, sel_registerName("setFrame:display:"), nf, YES);
    return nil;
}

static NSDictionary *vpReply(int w, int h, BOOL applied, NSString *reason, BOOL pending) {
    NSMutableDictionary *r = [@{@"ok": @YES, @"viewport": @{@"w": @(w), @"h": @(h), @"applied": @(applied)}} mutableCopy];
    if (reason) r[@"reason"] = reason;
    if (pending) r[@"pending"] = @YES;
    [r addEntriesFromDictionary:ptViewportInfo()];
    return r;
}

static NSInteger vpInt(id v, BOOL *ok) {
    if (![v isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID()) { *ok = NO; return 0; }
    double d = [v doubleValue];
    if (!isfinite(d) || d != floor(d)) { *ok = NO; return 0; }
    return (NSInteger)d;
}

NSDictionary *ptViewportApply(NSDictionary *req) {
    BOOL ok = YES;
    NSInteger w = vpInt(req[@"w"], &ok), h = vpInt(req[@"h"], &ok);
    if (!ok || w < VP_MIN_PX || w > VP_MAX_PX || h < VP_MIN_PX || h > VP_MAX_PX || (double)w / h > VP_MAX_ASPECT || (double)h / w > VP_MAX_ASPECT)
        return @{@"error": @"Invalid viewport"};
    ftSetClientWidth((int)w);   // FrameTap never encodes wider than the client shows (also when the window is not adapted)
    if (!vpEnabled()) return vpReply((int)w, (int)h, NO, @"disabled (needs PLAYTOUCH_HEADLESS=1 or PLAYTOUCH_ADAPT=1)", NO);
    gVpWantW = (int)w; gVpWantH = (int)h;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime, wait = VP_DEBOUNCE - (now - gVpLastApply);
    if (wait > 0) {   // inside the debounce window: remember the newest request, a single trailing timer applies it
        if (!gVpTrailing) {
            gVpTrailing = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC) + 5 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                gVpTrailing = NO;
                if (vpEnabled() && !vpResize(gVpWantW, gVpWantH)) gVpLastApply = NSProcessInfo.processInfo.systemUptime;
            });
        }
        return vpReply((int)w, (int)h, NO, @"debounced", YES);
    }
    NSString *reason = vpResize((int)w, (int)h);
    if (!reason) gVpLastApply = now;
    return vpReply((int)w, (int)h, reason == nil, reason, NO);
}

// Moves the window onto a display rect (CG global coordinates, top-left origin) and makes it fill it; remembers the old frame once.
static void vpMoveToDisplay(id win, NSInteger x, NSInteger y, NSInteger w, NSInteger h) {
    if (!gVpSaved) { gVpSavedFrame = vpGetRect(win, "frame"); gVpSaved = YES; }
    double primaryHeight = CGDisplayBounds(CGMainDisplayID()).size.height;   // NSWindow y runs up from the main display's bottom edge
    CGRect content = CGRectMake((double)x, primaryHeight - (double)(y + h), (double)w, (double)h);
    ((void (*)(id, SEL, CGSize))objc_msgSend)(win, sel_registerName("setContentAspectRatio:"), CGSizeMake(w, h));
    ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(win, sel_registerName("setFrame:display:"), vpRectFor(win, "frameRectForContentRect:", content), YES);
    gVpOnVirtual = YES;
}

// {"op":"display","x":..,"y":..,"w":..,"h":..} moves the window onto a display (CG global coordinates, top-left origin) and makes it fill it;
// {"op":"display","off":true} moves it back to where it was. In-process NSWindow setFrame, no Accessibility permission.
NSDictionary *ptDisplayApply(NSDictionary *req) {
    if (!vpEnabled()) return @{@"error": @"display needs PLAYTOUCH_HEADLESS=1 or PLAYTOUCH_ADAPT=1"};
    id win = vpGameWindow();
    if (!win) return @{@"error": @"no game window yet"};
    if ([req[@"off"] isEqual:@YES]) {
        if (gVpSaved) ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(win, sel_registerName("setFrame:display:"), gVpSavedFrame, YES);
        gVpOnVirtual = gVpSaved = NO;
    } else {
        BOOL ok = YES;
        NSInteger x = vpInt(req[@"x"], &ok), y = vpInt(req[@"y"], &ok), w = vpInt(req[@"w"], &ok), h = vpInt(req[@"h"], &ok);
        if (!ok || w < VP_MIN_PX || w > VP_MAX_PX || h < VP_MIN_PX || h > VP_MAX_PX || llabs((long long)x) > 100000 || llabs((long long)y) > 100000) return @{@"error": @"Invalid display"};
        vpMoveToDisplay(win, x, y, w, h);
    }
    NSMutableDictionary *r = [@{@"ok": @YES, @"display": @{@"virtual": @(gVpOnVirtual)}} mutableCopy];
    [r addEntriesFromDictionary:ptViewportInfo()];
    return r;
}

// ---- launch-time 120 Hz: PLAYTOUCH_DISPLAY="x,y,w,h,hz" (host.py created the virtual display BEFORE starting the game) ----
// A Unity game reads the screen's maximum frame rate once at launch, so (1) the first game window is moved onto the virtual display as
// soon as it exists, and (2) UIScreen.maximumFramesPerSecond answers hz and every CADisplayLink the game creates is allowed to run at hz.
typedef struct { float minimum, maximum, preferred; } VpFrameRateRange;   // same layout as CAFrameRateRange
static CGRect gVpLaunchRect;
static BOOL gVpLaunchMoved, gVpLinkLogged;
static id (*vpOrigClassLink)(id, SEL, id, SEL), (*vpOrigScreenLink)(id, SEL, id, SEL);

static NSInteger vpHookMaxFps(id self, SEL _cmd) { return gVpLaunchHz; }

static id vpAllowHz(id link) {
    if (!link) return link;
    SEL rangeSel = sel_registerName("setPreferredFrameRateRange:"), fpsSel = sel_registerName("setPreferredFramesPerSecond:");
    if ([link respondsToSelector:rangeSel]) ((void (*)(id, SEL, VpFrameRateRange))objc_msgSend)(link, rangeSel, (VpFrameRateRange){30, (float)gVpLaunchHz, (float)gVpLaunchHz});
    if ([link respondsToSelector:fpsSel]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(link, fpsSel, gVpLaunchHz);
    if (!gVpLinkLogged) { gVpLinkLogged = YES; fprintf(stderr, "[PlayTouch] CADisplayLink created by the game: allowed up to %d fps\n", gVpLaunchHz); }
    return link;
}
static id vpHookClassLink(id self, SEL _cmd, id target, SEL sel) { return vpAllowHz(vpOrigClassLink(self, _cmd, target, sel)); }
static id vpHookScreenLink(id self, SEL _cmd, id target, SEL sel) { return vpAllowHz(vpOrigScreenLink(self, _cmd, target, sel)); }

static void vpLaunchTryMove(void) {
    if (gVpLaunchMoved || !vpEnabled()) return;
    id win = vpGameWindow();
    if (!win) return;
    gVpLaunchMoved = YES;
    vpMoveToDisplay(win, (NSInteger)gVpLaunchRect.origin.x, (NSInteger)gVpLaunchRect.origin.y, (NSInteger)gVpLaunchRect.size.width, (NSInteger)gVpLaunchRect.size.height);
    fprintf(stderr, "[PlayTouch] first game window moved onto the %dHz virtual display\n", gVpLaunchHz);
}

__attribute__((constructor)) static void vpLaunchDisplayInit(void) {
    const char *token = getenv("PLAYTOUCH_TOKEN"), *spec = getenv("PLAYTOUCH_DISPLAY");
    if (!token || strlen(token) < 32 || !spec) return;   // same gate as TouchBridge.m
    long x, y, w, h; int hz;
    if (sscanf(spec, "%ld,%ld,%ld,%ld,%d", &x, &y, &w, &h, &hz) != 5 || hz < 120 || hz > 480 || w < VP_MIN_PX || w > VP_MAX_PX || h < VP_MIN_PX || h > VP_MAX_PX) return;
    gVpLaunchHz = hz;
    gVpLaunchRect = CGRectMake((double)x, (double)y, (double)w, (double)h);
    Method m = class_getInstanceMethod(NSClassFromString(@"UIScreen"), sel_registerName("maximumFramesPerSecond"));
    if (m) { method_setImplementation(m, (IMP)vpHookMaxFps); fprintf(stderr, "[PlayTouch] UIScreen.maximumFramesPerSecond now answers %d\n", hz); }
    else fprintf(stderr, "[PlayTouch] UIScreen.maximumFramesPerSecond not found\n");
    Method cm = class_getClassMethod(NSClassFromString(@"CADisplayLink"), sel_registerName("displayLinkWithTarget:selector:"));
    if (cm) { vpOrigClassLink = (void *)method_getImplementation(cm); method_setImplementation(cm, (IMP)vpHookClassLink); }
    Method sm = class_getInstanceMethod(NSClassFromString(@"UIScreen"), sel_registerName("displayLinkWithTarget:selector:"));
    if (sm) { vpOrigScreenLink = (void *)method_getImplementation(sm); method_setImplementation(sm, (IMP)vpHookScreenLink); }
    dispatch_async(dispatch_get_main_queue(), ^{   // by now NSApp exists; move the window as early as possible, before the first frames
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[@"NSWindowDidBecomeKeyNotification", @"NSWindowDidBecomeMainNotification", @"NSWindowDidUpdateNotification", @"NSWindowDidExposeNotification"])
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { vpLaunchTryMove(); }];
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 60;
        [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) {
            vpLaunchTryMove();
            if (gVpLaunchMoved || NSProcessInfo.processInfo.systemUptime > deadline) [t invalidate];
        }];
        vpLaunchTryMove();
    });
}
#endif
