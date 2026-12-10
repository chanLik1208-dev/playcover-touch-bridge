// Headless.m - make the game window invisible on the Mac while the game keeps rendering at full rate.
//
// Compiled only into TouchBridgeFull.dylib (PLAYTOUCH_INJECT=full, -DPLAYTOUCH_FULL) and active only when
// PLAYTOUCH_TOKEN is present AND PLAYTOUCH_HEADLESS=1 (host.py sets it; default on in full mode).
//
// What it does (all on the main thread, all idempotent):
//   * every NSWindow of the process: alphaValue = htAlpha, ignoresMouseEvents, no shadow, not in the Window menu,
//     collectionBehavior = Transient | IgnoresCycle | FullScreenNone | CanJoinAllSpaces (no Expose / Cmd-` /
//     full-screen Space, and the window is on every Space so switching Spaces does not occlude it),
//     canHide = NO, hidesOnDeactivate = NO, window level 101 (above every normal window, so nothing can occlude it)
//   * NSApp activation policy = accessory (no Dock icon, no Cmd-Tab entry)
//   * NSProcessInfo activity (user initiated + latency critical) for the whole session: no App Nap, no timer coalescing
//   * re-applied when windows appear: before a window is ordered in (swizzle of -[NSWindow orderWindow:relativeTo:],
//     so there is no visible flash), on NSWindowDidBecomeKey/Main/Update notifications and by a 1 s timer
//   * NOT done on purpose: minimize, -[NSApplication hide:], orderOut: (they all make UIKit/AppKit treat the window as
//     not visible and iOS games then pause rendering)
//
// The game is a Mac Catalyst process: UIKit cannot import AppKit, so every AppKit call goes through objc_msgSend
// and NSClassFromString / dlsym("NSApp"). The same file is #included by tests/headless_test.m, which is a plain macOS
// AppKit program (AppKit is then loaded normally and the same runtime calls work).

#ifdef PLAYTOUCH_FULL
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#define HTLOG(...) do { fprintf(stderr, "[PlayTouch] Headless: " __VA_ARGS__); fputc('\n', stderr); } while (0)

// ---- tunables (the test harness overrides these before htHeadlessStart) -----------------------
// Measured (tests/run_headless_test.sh matrix): alpha 0.0 and 0.01 behave the same, an alpha 0 window is still
// reported as visible by occlusionState, so no tiny non-zero alpha is needed.
static double htAlpha = 0.0;
// NSWindow.level to force; LONG_MIN = leave the window's own level alone. Measured: with the window's own level,
// another app's opaque window on top flips occlusionState to "not visible" (alpha makes no difference); from
// NSStatusWindowLevel (25) up nothing can cover it, so it stays "visible". 101 = NSPopUpMenuWindowLevel.
static long htLevel = 101;
// NSApplicationActivationPolicyAccessory = 1, Regular = 0; -1 = do not touch.
static long htPolicy = 1;
// Transient(1<<3) | IgnoresCycle(1<<6) | FullScreenNone(1<<9) | CanJoinAllSpaces(1<<0)
static unsigned long htBehavior = (1UL << 3) | (1UL << 6) | (1UL << 9) | (1UL << 0);

static BOOL htOn;
static long htWindowsTouched;
static id htActivity;                          // keeps the NSProcessInfo activity alive
static void (*htOrigOrder)(id, SEL, NSInteger, NSInteger);

// ---- tiny typed objc_msgSend wrappers ---------------------------------------------------------
static id    htGetId(id o, const char *s)               { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static BOOL  htGetBool(id o, const char *s)             { return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static long  htGetLong(id o, const char *s)             { return ((long (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static double htGetDouble(id o, const char *s)          { return ((double (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static void  htSetBool(id o, const char *s, BOOL v)     { ((void (*)(id, SEL, BOOL))objc_msgSend)(o, sel_registerName(s), v); }
static void  htSetLong(id o, const char *s, long v)     { ((void (*)(id, SEL, long))objc_msgSend)(o, sel_registerName(s), v); }
static void  htSetDouble(id o, const char *s, double v) { ((void (*)(id, SEL, double))objc_msgSend)(o, sel_registerName(s), v); }

// NSApp without ever creating it: UIKit-on-Mac builds its own NSApplication subclass, and a premature
// +[NSApplication sharedApplication] from us would break that. dlsym returns the AppKit global, nil until it exists.
static id htApp(void) {
    void **slot = (void **)dlsym(RTLD_DEFAULT, "NSApp");
    return slot ? (__bridge id)*slot : nil;
}

static BOOL htIsWindow(id w) {
    Class windowClass = NSClassFromString(@"NSWindow");
    return windowClass && [w isKindOfClass:windowClass];
}

// Brings one window to the headless state. Only writes properties that differ (no needless window server traffic).
static void htApplyWindow(id w) {
    if (!htOn || !htIsWindow(w)) return;
    BOOL changed = NO;
    if (htGetDouble(w, "alphaValue") != htAlpha)            { htSetDouble(w, "setAlphaValue:", htAlpha); changed = YES; }
    if (!htGetBool(w, "ignoresMouseEvents"))                { htSetBool(w, "setIgnoresMouseEvents:", YES); changed = YES; }
    if (htGetBool(w, "hasShadow"))                          { htSetBool(w, "setHasShadow:", NO); changed = YES; }
    if (!htGetBool(w, "isExcludedFromWindowsMenu"))         { htSetBool(w, "setExcludedFromWindowsMenu:", YES); changed = YES; }
    if (htGetBool(w, "canHide"))                            { htSetBool(w, "setCanHide:", NO); changed = YES; }
    if (htGetBool(w, "hidesOnDeactivate"))                  { htSetBool(w, "setHidesOnDeactivate:", NO); changed = YES; }
    if ((unsigned long)htGetLong(w, "collectionBehavior") != htBehavior) { htSetLong(w, "setCollectionBehavior:", (long)htBehavior); changed = YES; }
    if (htLevel != LONG_MIN && htGetLong(w, "level") != htLevel) { htSetLong(w, "setLevel:", htLevel); changed = YES; }
    if (changed) htWindowsTouched++;
}

static void htApplyAll(void) {
    id app = htApp();
    if (!app) return;
    if (htPolicy >= 0 && htGetLong(app, "activationPolicy") != htPolicy) htSetLong(app, "setActivationPolicy:", htPolicy);
    for (id w in htGetId(app, "windows")) htApplyWindow(w);
}

// Runs just before AppKit puts a window on screen, so it never appears even for one frame.
static void htHookOrder(id self, SEL cmd, NSInteger mode, NSInteger other) {
    if (mode != 0) htApplyWindow(self);   // 0 = NSWindowOut
    htOrigOrder(self, cmd, mode, other);
}

// For logs and for tests: one NSDictionary per window, plain values only (no titles / content).
static NSArray<NSDictionary *> *htDescribeWindows(void) {
    NSMutableArray *out = [NSMutableArray array];
    id app = htApp();
    if (!app) return out;
    for (id w in htGetId(app, "windows")) {
        if (!htIsWindow(w)) continue;
        [out addObject:@{@"class": NSStringFromClass([w class]), @"number": @(htGetLong(w, "windowNumber")),
                         @"alpha": @(htGetDouble(w, "alphaValue")), @"visible": @(htGetBool(w, "isVisible")),
                         @"occlusionState": @(htGetLong(w, "occlusionState")),   // bit 1 (value 2) = NSWindowOcclusionStateVisible
                         @"level": @(htGetLong(w, "level"))}];
    }
    return out;
}

// Call on the main thread (the dylib does it from the main queue). Safe to call twice.
static void htHeadlessStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        htOn = YES;
        htActivity = [[NSProcessInfo processInfo] beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical)
                                                                    reason:@"PlayTouch headless game session"];
        Class windowClass = NSClassFromString(@"NSWindow");
        Method order = windowClass ? class_getInstanceMethod(windowClass, sel_registerName("orderWindow:relativeTo:")) : NULL;
        if (order) { htOrigOrder = (void *)method_getImplementation(order); method_setImplementation(order, (IMP)htHookOrder); }
        else HTLOG("orderWindow:relativeTo: not found; relying on notifications and the 1 s timer");
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[@"NSWindowDidBecomeKeyNotification", @"NSWindowDidBecomeMainNotification", @"NSWindowDidUpdateNotification"]) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { htApplyWindow(n.object); }];
        }
        [nc addObserverForName:@"NSWindowDidChangeOcclusionStateNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            HTLOG("occlusion state of window %ld is now %ld (2 = visible)", htGetLong(n.object, "windowNumber"), htGetLong(n.object, "occlusionState"));
        }];
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { htApplyAll(); }];
        htApplyAll();
        HTLOG("on (alpha %.2f, policy %ld, %lu window(s) known)", htAlpha, htPolicy, (unsigned long)htDescribeWindows().count);
    });
}

__attribute__((constructor)) static void htConstructor(void) {
    const char *token = getenv("PLAYTOUCH_TOKEN"), *flag = getenv("PLAYTOUCH_HEADLESS");
    if (!token || strlen(token) < 32 || !flag || strcmp(flag, "1")) return;   // same gate as TouchBridge.m / FrameTap.m
    // Constructors run before UIApplicationMain: wait for the main run loop, by then NSApp and the first window exist.
    dispatch_async(dispatch_get_main_queue(), ^{ htHeadlessStart(); });
}
#endif
