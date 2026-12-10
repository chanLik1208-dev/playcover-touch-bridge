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
#include <mach/mach_time.h>
#import <QuartzCore/QuartzCore.h>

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
static NSArray *vpLinkInfo(void);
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
    if (gVpLaunchHz) info[@"displayLinks"] = vpLinkInfo();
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

// ---- display links ----
// Hypothesis: on Mac Catalyst a plain CADisplayLink is driven by the MAIN display (60 Hz panel), whatever display the window is on.
// So every link the game creates is replaced by (1) -[NSView displayLinkWithTarget:selector:] of the game window's content view (follows the
// view's screen), else (2) -[NSScreen displayLinkWithTarget:selector:] of the virtual display, else (3) a plain link that is rebound to (1)/(2)
// as soon as the window exists (the game holds a PTVpLink forwarding object meanwhile), else (4) when AppKit has no such API: a CVDisplayLink
// bound to the virtual display that drives the target on the main thread (PTVpLink supplies timestamp / targetTimestamp / duration).
// The target is always wrapped (PTVpTarget) so the real callback rate can be counted: logged every 5 s for 30 s and shown in the status reply.
static __thread BOOL tVpInternal;   // set while WE call AppKit's link factories (they may call the hooked UIKit ones internally)
static NSMutableArray *gVpStats;
static NSHashTable *gVpPending;     // PTVpLink objects still on a plain link, waiting for the window
static int gVpLinkSeq;

typedef int32_t (*VpCVCallback)(void *link, const void *now, const void *out, uint64_t flagsIn, uint64_t *flagsOut, void *ctx);
typedef struct { uint32_t version; int32_t videoTimeScale; int64_t videoTime; uint64_t hostTime; double rateScalar; int64_t videoRefreshPeriod; uint8_t smpte[24]; uint64_t flags, reserved; } VpCVTime;

static double vpHostSeconds(uint64_t host) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)host * tb.numer / tb.denom / 1e9;
}

@interface PTVpStat : NSObject { @public int idx; NSString *path, *desc; __weak id subject; int64_t count, last; double hz, lastT; BOOL dead; } @end
@implementation PTVpStat @end

@interface PTVpTarget : NSObject { @public id target; SEL sel; __weak id owner; PTVpStat *stat; }
- (void)ptTick:(id)link;
@end
@implementation PTVpTarget
- (void)ptTick:(id)link {
    __atomic_fetch_add(&stat->count, 1, __ATOMIC_RELAXED);
    id who = owner ?: link;   // a forwarding object keeps the game's own object identity
    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, who);
}
@end

@class PTVpLink;
@interface PTVpCVBox : NSObject { @public __weak PTVpLink *link; int pending; float pref; uint64_t n; double prevTarget; } @end
@implementation PTVpCVBox @end

static id vpVirtualScreen(void) {
    Class sc = NSClassFromString(@"NSScreen");
    CGDirectDisplayID want = 0; CGDirectDisplayID ids[16]; uint32_t n = 0;
    if (CGGetActiveDisplayList(16, ids, &n)) return nil;
    for (uint32_t i = 0; i < n; i++) {
        CGRect b = CGDisplayBounds(ids[i]);
        if (fabs(b.origin.x - gVpLaunchRect.origin.x) < 1 && fabs(b.origin.y - gVpLaunchRect.origin.y) < 1 && fabs(b.size.width - gVpLaunchRect.size.width) < 1 && fabs(b.size.height - gVpLaunchRect.size.height) < 1) want = ids[i];
    }
    if (!want || !sc) return nil;
    for (id screen in vpGetId(sc, "screens"))
        if ([[vpGetId(screen, "deviceDescription") objectForKey:@"NSScreenNumber"] unsignedIntValue] == want) return screen;
    return nil;
}
static CGDirectDisplayID vpVirtualDisplayID(void) {
    CGDirectDisplayID ids[16]; uint32_t n = 0;
    if (CGGetActiveDisplayList(16, ids, &n)) return 0;
    for (uint32_t i = 0; i < n; i++) {
        CGRect b = CGDisplayBounds(ids[i]);
        if (fabs(b.origin.x - gVpLaunchRect.origin.x) < 1 && fabs(b.origin.y - gVpLaunchRect.origin.y) < 1 && fabs(b.size.width - gVpLaunchRect.size.width) < 1 && fabs(b.size.height - gVpLaunchRect.size.height) < 1) return ids[i];
    }
    return 0;
}

static id vpAppKitLink(id owner, id target, SEL sel) {
    SEL s = sel_registerName("displayLinkWithTarget:selector:");
    if (!owner || ![owner respondsToSelector:s]) return nil;
    tVpInternal = YES;
    id l = ((id (*)(id, SEL, id, SEL))objc_msgSend)(owner, s, target, sel);
    tVpInternal = NO;
    return l;
}
static BOOL vpAppKitLinkAPI(void) {
    SEL s = sel_registerName("displayLinkWithTarget:selector:");
    return [NSClassFromString(@"NSView") instancesRespondToSelector:s] || [NSClassFromString(@"NSScreen") instancesRespondToSelector:s];
}
// Main thread only. Returns a link bound to the window's view / the virtual screen, or nil.
static id vpAcquireLink(id target, SEL sel, NSString **path) {
    if (!NSThread.isMainThread) return nil;
    const char *mode = getenv("PLAYTOUCH_LINKMODE");
    if (mode && !strcmp(mode, "cv")) return nil;   // test switch: force the CVDisplayLink path
    id win = vpGameWindow(), l = win ? vpAppKitLink(vpGetId(win, "contentView"), target, sel) : nil;
    if (l) { *path = @"NSView"; return l; }
    l = vpAppKitLink(vpVirtualScreen(), target, sel);
    if (l) *path = @"NSScreen(virtual)";
    return l;
}

@interface PTVpLink : NSObject {
@public
    id real; PTVpTarget *thunk; PTVpStat *stat;
    NSMutableArray *loops;   // [runloop, mode] pairs the game asked for
    BOOL paused, invalid, haveRange; VpFrameRateRange range; NSInteger fps;
    void *cv; PTVpCVBox *box; BOOL cvRunning;
    double ts, tts, dur;
}
- (void)cvTickTimestamp:(double)t target:(double)tt duration:(double)d box:(PTVpCVBox *)b;
- (BOOL)rebind;
- (BOOL)setupCV;
@end
static int32_t vpCVCallback(void *cv, const void *nowP, const void *outP, uint64_t fin, uint64_t *fout, void *ctx) {
    PTVpCVBox *box = (__bridge PTVpCVBox *)ctx;
    const VpCVTime *out = outP;
    PTVpLink *l = box->link;
    if (!l || out->videoRefreshPeriod <= 0 || out->videoTimeScale <= 0) return 0;
    double period = (double)out->videoRefreshPeriod / out->videoTimeScale, nominal = 1 / period;
    int div = box->pref > 0 ? MAX(1, (int)lround(nominal / box->pref)) : 1;
    if (box->n++ % (uint64_t)div) return 0;
    if (__atomic_exchange_n(&box->pending, 1, __ATOMIC_ACQ_REL)) return 0;   // previous tick not consumed yet: never queue a backlog
    double target = vpHostSeconds(out->hostTime), dur = period * div;
    dispatch_async(dispatch_get_main_queue(), ^{ [box->link cvTickTimestamp:target - dur target:target duration:dur box:box]; });
    return 0;
}

static int32_t (*vpCVCreateD)(CGDirectDisplayID, void **), (*vpCVSetCb)(void *, VpCVCallback, void *), (*vpCVStart)(void *), (*vpCVStop)(void *);
static void (*vpCVRelease)(void *);

@implementation PTVpLink
- (instancetype)init { if ((self = [super init])) loops = [NSMutableArray array]; return self; }
- (BOOL)setupCV {
    vpCVCreateD = dlsym(RTLD_DEFAULT, "CVDisplayLinkCreateWithCGDisplay"); vpCVSetCb = dlsym(RTLD_DEFAULT, "CVDisplayLinkSetOutputCallback");
    vpCVStart = dlsym(RTLD_DEFAULT, "CVDisplayLinkStart"); vpCVStop = dlsym(RTLD_DEFAULT, "CVDisplayLinkStop"); vpCVRelease = dlsym(RTLD_DEFAULT, "CVDisplayLinkRelease");
    CGDirectDisplayID d = vpVirtualDisplayID();
    if (!vpCVCreateD || !vpCVSetCb || !vpCVStart || !vpCVStop || !vpCVRelease || !d) return NO;
    box = [PTVpCVBox new]; box->link = self;
    if (vpCVCreateD(d, &cv) != 0 || !cv) { cv = NULL; return NO; }
    vpCVSetCb(cv, vpCVCallback, (__bridge void *)box);   // box is kept alive by self
    return YES;
}
- (void)updatePref { if (box) box->pref = haveRange && range.preferred > 0 ? range.preferred : (fps > 0 ? (float)fps : 0); }
- (void)cvTickTimestamp:(double)t target:(double)tt duration:(double)d box:(PTVpCVBox *)b {
    __atomic_store_n(&b->pending, 0, __ATOMIC_RELEASE);
    if (invalid || paused || !cvRunning) return;
    ts = t; tts = tt; dur = d;
    [thunk ptTick:self];
}
- (void)teardownCV {
    if (cv) { if (cvRunning) vpCVStop(cv); vpCVRelease(cv); cv = NULL; }
    cvRunning = NO;
}
// Called on the main thread: moves a plain link onto an AppKit link (same target / selector / settings / run loops).
- (BOOL)rebind {
    NSString *path = nil;
    id nl = vpAcquireLink(thunk, @selector(ptTick:), &path);
    if (!nl) return NO;
    SEL rs = sel_registerName("setPreferredFrameRateRange:"), fs = sel_registerName("setPreferredFramesPerSecond:");
    if (haveRange && [nl respondsToSelector:rs]) ((void (*)(id, SEL, VpFrameRateRange))objc_msgSend)(nl, rs, range);
    if (fps && [nl respondsToSelector:fs]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(nl, fs, fps);
    if (paused) ((void (*)(id, SEL, BOOL))objc_msgSend)(nl, sel_registerName("setPaused:"), YES);
    for (NSArray *p in loops) ((void (*)(id, SEL, id, id))objc_msgSend)(nl, sel_registerName("addToRunLoop:forMode:"), p[0], p[1]);
    id old = real;
    real = nl;
    [old invalidate];
    stat->path = path;
    fprintf(stderr, "[PlayTouch] display link #%d rebound to %s after the window appeared\n", stat->idx, path.UTF8String);
    return YES;
}
- (void)addToRunLoop:(NSRunLoop *)rl forMode:(NSRunLoopMode)m {
    [loops addObject:@[rl, m]];
    if (real) [real addToRunLoop:rl forMode:m];
    else if (cv && !cvRunning && !invalid) { cvRunning = YES; vpCVStart(cv); }   // the CV thread dispatches to the main queue whatever run loop was asked for
}
- (void)removeFromRunLoop:(NSRunLoop *)rl forMode:(NSRunLoopMode)m {
    for (NSArray *p in [loops copy]) if (p[0] == rl && [p[1] isEqual:m]) { [loops removeObject:p]; break; }
    if (real) [real removeFromRunLoop:rl forMode:m];
    else if (!loops.count) [self teardownCV];
}
- (void)invalidate { invalid = YES; stat->dead = YES; [loops removeAllObjects]; [real invalidate]; [self teardownCV]; }
- (void)setPaused:(BOOL)p { paused = p; if (real) [real setPaused:p]; }
- (BOOL)isPaused { return paused; }
- (void)setPreferredFrameRateRange:(VpFrameRateRange)r {
    range = r; haveRange = YES; [self updatePref];
    SEL s = sel_registerName("setPreferredFrameRateRange:");
    if (real && [real respondsToSelector:s]) ((void (*)(id, SEL, VpFrameRateRange))objc_msgSend)(real, s, r);
}
- (VpFrameRateRange)preferredFrameRateRange {
    SEL s = sel_registerName("preferredFrameRateRange");
    if (real && [real respondsToSelector:s]) return ((VpFrameRateRange (*)(id, SEL))objc_msgSend)(real, s);
    return haveRange ? range : (VpFrameRateRange){0, 0, 0};
}
- (void)setPreferredFramesPerSecond:(NSInteger)f {
    fps = f; [self updatePref];
    SEL s = sel_registerName("setPreferredFramesPerSecond:");
    if (real && [real respondsToSelector:s]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(real, s, f);
}
- (NSInteger)preferredFramesPerSecond { return fps; }
- (CFTimeInterval)timestamp { return real ? [(CADisplayLink *)real timestamp] : ts; }
- (CFTimeInterval)targetTimestamp { return real ? [(CADisplayLink *)real targetTimestamp] : tts; }
- (CFTimeInterval)duration { return real ? [(CADisplayLink *)real duration] : dur; }
- (id)forwardingTargetForSelector:(SEL)s { return [real respondsToSelector:s] ? real : nil; }
- (BOOL)respondsToSelector:(SEL)s { return [super respondsToSelector:s] || [real respondsToSelector:s] || [NSClassFromString(@"CADisplayLink") instancesRespondToSelector:s]; }
- (BOOL)isKindOfClass:(Class)c { return [super isKindOfClass:c] || [NSClassFromString(@"CADisplayLink") isSubclassOfClass:c]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    return [super methodSignatureForSelector:s] ?: [NSClassFromString(@"CADisplayLink") instanceMethodSignatureForSelector:s] ?: [NSMethodSignature signatureWithObjCTypes:"v@:"];
}
- (void)forwardInvocation:(NSInvocation *)inv {   // an API the game uses that we do not model: harmless zero result
    NSUInteger n = inv.methodSignature.methodReturnLength;
    if (n) { void *z = calloc(1, n); [inv setReturnValue:z]; free(z); }
}
- (void)dealloc { [self teardownCV]; }
@end

static NSArray *vpLinkInfo(void) {
    NSMutableArray *out = [NSMutableArray array];
    @synchronized (gVpStats ?: (id)NSNull.null) {
        for (PTVpStat *st in gVpStats) {
            id sub = st->subject;
            if (!sub || st->dead) continue;
            SEL rs = sel_registerName("preferredFrameRateRange"), fs = sel_registerName("preferredFramesPerSecond");
            float pref = 0;
            if ([sub respondsToSelector:rs]) pref = ((VpFrameRateRange (*)(id, SEL))objc_msgSend)(sub, rs).preferred;
            if (pref <= 0 && [sub respondsToSelector:fs]) pref = (float)((NSInteger (*)(id, SEL))objc_msgSend)(sub, fs);
            [out addObject:@{@"hz": @(round(st->hz * 10) / 10), @"preferred": @(pref), @"path": st->path ?: @"?"}];
        }
    }
    return out;
}

static void vpLinkSamplerStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __block int ticks = 0;
            dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 20 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(t, ^{
                ticks++;
                for (PTVpLink *w in gVpPending.allObjects) if (!w->invalid && [w rebind]) [gVpPending removeObject:w];
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                @synchronized (gVpStats) {
                    for (PTVpStat *st in gVpStats) {
                        int64_t c = __atomic_load_n(&st->count, __ATOMIC_RELAXED);
                        if (st->lastT > 0 && now > st->lastT) st->hz = (double)(c - st->last) / (now - st->lastT);
                        st->last = c; st->lastT = now;
                        id sub = st->subject;
                        if (ticks % 5 == 0 && ticks <= 30 && sub && !st->dead)
                            fprintf(stderr, "[PlayTouch] display link #%d [%s]: %.1f Hz (%s)\n", st->idx, st->path.UTF8String, st->hz, st->desc.UTF8String);
                    }
                }
            });
            dispatch_resume(t);
            static dispatch_source_t keep; keep = t;
        });
    });
}

static id vpAllowHz(id link) {
    if (!link) return link;
    SEL rangeSel = sel_registerName("setPreferredFrameRateRange:"), fpsSel = sel_registerName("setPreferredFramesPerSecond:");
    if ([link respondsToSelector:rangeSel]) ((void (*)(id, SEL, VpFrameRateRange))objc_msgSend)(link, rangeSel, (VpFrameRateRange){30, (float)gVpLaunchHz, (float)gVpLaunchHz});
    if ([link respondsToSelector:fpsSel]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(link, fpsSel, gVpLaunchHz);
    if (!gVpLinkLogged) { gVpLinkLogged = YES; fprintf(stderr, "[PlayTouch] CADisplayLink created by the game: allowed up to %d fps\n", gVpLaunchHz); }
    return link;
}

static id vpCreateLink(id (*orig)(id, SEL, id, SEL), id self, SEL cmd, id target, SEL sel) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gVpStats = [NSMutableArray array]; gVpPending = [NSHashTable weakObjectsHashTable]; });
    PTVpStat *st = [PTVpStat new];
    PTVpTarget *thunk = [PTVpTarget new];
    thunk->target = target; thunk->sel = sel; thunk->stat = st;
    @synchronized (gVpStats) { st->idx = ++gVpLinkSeq; st->desc = [NSString stringWithFormat:@"%@/%@", NSStringFromClass([target class]), NSStringFromSelector(sel)]; [gVpStats addObject:st]; }
    SEL tick = @selector(ptTick:);
    NSString *path = nil;
    id real = vpAcquireLink(thunk, tick, &path), result;
    if (real) {   // the game gets the AppKit link itself: identity, timestamp, paused ... all native
        st->path = path; st->subject = real; result = vpAllowHz(real);
    } else {
        PTVpLink *w = [PTVpLink new];
        w->thunk = thunk; w->stat = st; thunk->owner = w; st->subject = w;
        const char *mode = getenv("PLAYTOUCH_LINKMODE");
        BOOL wantCV = (mode && !strcmp(mode, "cv")) || !vpAppKitLinkAPI();
        if (wantCV && [w setupCV]) { st->path = @"CVDisplayLink"; }
        else {
            w->real = orig(self, cmd, thunk, tick);   // plain link for now (no window yet / not on the main thread); rebound later
            st->path = @"plain (pending rebind)";
            @synchronized (gVpPending) { [gVpPending addObject:w]; }
        }
        result = vpAllowHz(w);
    }
    fprintf(stderr, "[PlayTouch] display link #%d (%s) created via %s\n", st->idx, st->desc.UTF8String, st->path.UTF8String);
    vpLinkSamplerStart();
    return result;
}
static id vpHookClassLink(id self, SEL _cmd, id target, SEL sel) { return tVpInternal ? vpOrigClassLink(self, _cmd, target, sel) : vpCreateLink(vpOrigClassLink, self, _cmd, target, sel); }
static id vpHookScreenLink(id self, SEL _cmd, id target, SEL sel) { return tVpInternal ? vpOrigScreenLink(self, _cmd, target, sel) : vpCreateLink(vpOrigScreenLink, self, _cmd, target, sel); }

static void vpLaunchTryMove(void) {
    if (gVpLaunchMoved || !vpEnabled()) return;
    id win = vpGameWindow();
    if (!win) return;
    gVpLaunchMoved = YES;
    vpMoveToDisplay(win, (NSInteger)gVpLaunchRect.origin.x, (NSInteger)gVpLaunchRect.origin.y, (NSInteger)gVpLaunchRect.size.width, (NSInteger)gVpLaunchRect.size.height);
    fprintf(stderr, "[PlayTouch] first game window moved onto the %dHz virtual display\n", gVpLaunchHz);
    for (PTVpLink *w in gVpPending.allObjects) if (!w->invalid && [w rebind]) [gVpPending removeObject:w];   // links created before the window existed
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
