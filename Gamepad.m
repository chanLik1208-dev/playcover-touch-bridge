#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <math.h>

// Gamepad passthrough (iPhone -> game) and haptics (game -> iPhone).
//
// SAFETY RULE: nothing in this file runs from the dylib constructor, and nothing is hooked until a client asks:
//   - the GameController swizzles are installed on the first {"op":"pad"} request (main thread, after UIApplication exists);
//   - the haptic hooks are installed on the first request that carries "hap":true (also main thread, after launch).
// A touch-only client on an older app therefore never causes a single swizzle here. Every install is wrapped in @try,
// is skipped when the class/method is missing, and is done at most once per (class, selector).

static const NSUInteger kPadSlots = 4;

static id msg0(id target, SEL sel) { return ((id (*)(id, SEL))objc_msgSend)(target, sel); }
static double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }

// ---------------------------------------------------------------- hook helpers
static NSMutableSet<NSString *> *gHooked;

// Replaces (or adds, when inherited) an instance method with `make(original)`. Returns NO when it cannot be done.
static BOOL hookMethod(Class cls, BOOL classMethod, SEL sel, id (^make)(IMP original)) {
    @try {
        if (!cls) return NO;
        Class target = classMethod ? object_getClass(cls) : cls;
        Method m = classMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
        if (!m) return NO;
        NSString *key = [NSString stringWithFormat:@"%p/%s", target, sel_getName(sel)];
        if (!gHooked) gHooked = [NSMutableSet set];
        if ([gHooked containsObject:key]) return YES;
        IMP original = method_getImplementation(m);
        IMP replacement = imp_implementationWithBlock(make(original));
        if (!replacement) return NO;
        if (!class_addMethod(target, sel, replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
        [gHooked addObject:key];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// ---------------------------------------------------------------- haptic queue
static NSObject *gHapLock;
static NSMutableArray<NSDictionary *> *gHapQueue;
static NSUInteger gHapTotal;
static NSUInteger gHapHooks;
static const void *kHapInfoKey = &kHapInfoKey, *kImpactStyleKey = &kImpactStyleKey, *kPadEngineKey = &kPadEngineKey;

static void recordHaptic(NSString *kind, double intensity, double ms) {
    NSObject *lock = gHapLock;
    if (!lock) return;
    NSDictionary *e = @{@"kind": kind, @"intensity": @(round(clampd(intensity, 0, 1) * 100) / 100), @"durationMs": @((int)clampd(ms, 0, 2000)),
                        @"t": @(NSProcessInfo.processInfo.systemUptime)};
    @synchronized (lock) {
        [gHapQueue addObject:e];
        while (gHapQueue.count > 64) [gHapQueue removeObjectAtIndex:0];
        gHapTotal++;
    }
}

// At most 16 events per reply; anything older than 1.5 s is dropped (a late buzz is worse than none).
NSArray *ptHapticsDrain(void) {
    NSObject *lock = gHapLock;
    if (!lock) return @[];
    NSMutableArray *out = [NSMutableArray array];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    @synchronized (lock) {
        for (NSDictionary *e in gHapQueue) {
            if (now - [e[@"t"] doubleValue] > 1.5 || out.count >= 16) continue;
            [out addObject:@{@"kind": e[@"kind"], @"intensity": e[@"intensity"], @"durationMs": e[@"durationMs"]}];
        }
        [gHapQueue removeAllObjects];
    }
    return out;
}

// ---------------------------------------------------------------- CoreHaptics pattern -> (intensity, duration)
static NSDictionary *summarizePattern(NSDictionary *dict) {
    double intensity = 0, endMs = 0;
    BOOL any = NO;
    @try {
        for (id item in [dict[@"Pattern"] isKindOfClass:NSArray.class] ? dict[@"Pattern"] : @[]) {
            NSDictionary *ev = [item isKindOfClass:NSDictionary.class] ? item[@"Event"] : nil;
            if (![ev isKindOfClass:NSDictionary.class]) continue;
            any = YES;
            double hi = 1;
            for (id p in [ev[@"EventParameters"] isKindOfClass:NSArray.class] ? ev[@"EventParameters"] : @[]) {
                if ([p isKindOfClass:NSDictionary.class] && [p[@"ParameterID"] isEqual:@"HapticIntensity"]) hi = [p[@"ParameterValue"] doubleValue];
            }
            intensity = MAX(intensity, hi);
            double start = [ev[@"Time"] doubleValue], dur = [ev[@"EventDuration"] doubleValue];
            endMs = MAX(endMs, (start + (dur > 0 ? dur : 0.05)) * 1000);
        }
    } @catch (NSException *e) {}
    return @{@"i": @(any ? intensity : 1), @"d": @(any ? endMs : 100)};
}

static NSDictionary *summarizeJSONData(NSData *data) {
    if (!data || data.length > 65536) return @{@"i": @1, @"d": @100};
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return summarizePattern([obj isKindOfClass:NSDictionary.class] ? obj : @{});
}

static void recordPattern(NSDictionary *info, BOOL fromPad) {
    recordHaptic(fromPad ? @"pad" : @"ch", [info[@"i"] doubleValue], [info[@"d"] doubleValue]);
}

// ---------------------------------------------------------------- haptic hooks
// UIKit's own generators call each other (selectionChanged -> selectionChangedAtLocation:): only the outermost call is recorded.
static __thread int gHapDepth;
static const double kImpactIntensity[] = {0.4, 0.6, 1.0, 0.3, 0.8};   // light, medium, heavy, soft, rigid
static double impactDefault(id generator) {
    NSNumber *style = objc_getAssociatedObject(generator, kImpactStyleKey);
    NSInteger s = style ? style.integerValue : 1;
    return s >= 0 && s <= 4 ? kImpactIntensity[s] : 0.6;
}

static void installUIKitHaptics(void) {
    Class impact = NSClassFromString(@"UIImpactFeedbackGenerator");
    if (hookMethod(impact, NO, @selector(initWithStyle:), ^id(IMP o) {
            return ^id(id self, NSInteger style) {
                id r = ((id (*)(id, SEL, NSInteger))o)(self, @selector(initWithStyle:), style);
                if (r) objc_setAssociatedObject(r, kImpactStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return r;
            };
        })) gHapHooks++;
    if (hookMethod(impact, NO, @selector(impactOccurred), ^id(IMP o) {
            return ^(id self) { if (!gHapDepth++) recordHaptic(@"impact", impactDefault(self), 30); ((void (*)(id, SEL))o)(self, @selector(impactOccurred)); gHapDepth--; };
        })) gHapHooks++;
    if (hookMethod(impact, NO, @selector(impactOccurredWithIntensity:), ^id(IMP o) {
            return ^(id self, CGFloat intensity) { if (!gHapDepth++) recordHaptic(@"impact", intensity, 30); ((void (*)(id, SEL, CGFloat))o)(self, @selector(impactOccurredWithIntensity:), intensity); gHapDepth--; };
        })) gHapHooks++;
    if (hookMethod(impact, NO, @selector(impactOccurredAtLocation:), ^id(IMP o) {
            return ^(id self, CGPoint at) { if (!gHapDepth++) recordHaptic(@"impact", impactDefault(self), 30); ((void (*)(id, SEL, CGPoint))o)(self, @selector(impactOccurredAtLocation:), at); gHapDepth--; };
        })) gHapHooks++;
    if (hookMethod(impact, NO, @selector(impactOccurredWithIntensity:atLocation:), ^id(IMP o) {
            return ^(id self, CGFloat intensity, CGPoint at) { if (!gHapDepth++) recordHaptic(@"impact", intensity, 30); ((void (*)(id, SEL, CGFloat, CGPoint))o)(self, @selector(impactOccurredWithIntensity:atLocation:), intensity, at); gHapDepth--; };
        })) gHapHooks++;
    if (hookMethod(NSClassFromString(@"UINotificationFeedbackGenerator"), NO, @selector(notificationOccurred:), ^id(IMP o) {
            return ^(id self, NSInteger type) {
                static NSString *const kinds[] = {@"success", @"warning", @"error"};
                static const double strength[] = {0.6, 0.8, 1.0};
                if (type >= 0 && type <= 2) recordHaptic(kinds[type], strength[type], 150);
                ((void (*)(id, SEL, NSInteger))o)(self, @selector(notificationOccurred:), type);
            };
        })) gHapHooks++;
    Class selection = NSClassFromString(@"UISelectionFeedbackGenerator");
    if (hookMethod(selection, NO, @selector(selectionChanged), ^id(IMP o) {
            return ^(id self) { if (!gHapDepth++) recordHaptic(@"selection", 0.4, 15); ((void (*)(id, SEL))o)(self, @selector(selectionChanged)); gHapDepth--; };
        })) gHapHooks++;
    if (hookMethod(selection, NO, @selector(selectionChangedAtLocation:), ^id(IMP o) {
            return ^(id self, CGPoint at) { if (!gHapDepth++) recordHaptic(@"selection", 0.4, 15); ((void (*)(id, SEL, CGPoint))o)(self, @selector(selectionChangedAtLocation:), at); gHapDepth--; };
        })) gHapHooks++;
}

// CHHapticEngine is only hooked once the game has loaded CoreHaptics (we never load it ourselves).
static BOOL gCHHooked;
static void installCoreHaptics(void) {
    if (gCHHooked) return;
    Class engine = NSClassFromString(@"CHHapticEngine");
    if (!engine) return;
    gCHHooked = YES;
    // Players are private classes: hook their start method the first time one is created, then look up the pattern summary we stored.
    void (^hookPlayer)(id) = ^(id player) {
        if (!player) return;
        if (hookMethod(object_getClass(player), NO, @selector(startAtTime:error:), ^id(IMP o) {
                return ^BOOL(id self, NSTimeInterval time, NSError **error) {
                    NSDictionary *info = objc_getAssociatedObject(self, kHapInfoKey);
                    if (info) recordPattern(info, [objc_getAssociatedObject(self, kPadEngineKey) boolValue]);
                    return ((BOOL (*)(id, SEL, NSTimeInterval, NSError **))o)(self, @selector(startAtTime:error:), time, error);
                };
            })) gHapHooks++;
    };
    for (NSString *name in @[@"createPlayerWithPattern:error:", @"createAdvancedPlayerWithPattern:error:"]) {
        SEL sel = NSSelectorFromString(name);
        if (hookMethod(engine, NO, sel, ^id(IMP o) {
                return ^id(id self, id pattern, NSError **error) {
                    id player = ((id (*)(id, SEL, id, NSError **))o)(self, sel, pattern, error);
                    @try {
                        if (player) {
                            SEL export = NSSelectorFromString(@"exportDictionaryAndReturnError:");
                            NSDictionary *dict = [pattern respondsToSelector:export] ? ((id (*)(id, SEL, NSError **))objc_msgSend)(pattern, export, NULL) : nil;
                            objc_setAssociatedObject(player, kHapInfoKey, summarizePattern(dict), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            objc_setAssociatedObject(player, kPadEngineKey, objc_getAssociatedObject(self, kPadEngineKey) ?: @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            hookPlayer(player);
                        }
                    } @catch (NSException *e) {}
                    return player;
                };
            })) gHapHooks++;
    }
    if (hookMethod(engine, NO, @selector(playPatternFromData:error:), ^id(IMP o) {
            return ^BOOL(id self, NSData *data, NSError **error) {
                recordPattern(summarizeJSONData(data), [objc_getAssociatedObject(self, kPadEngineKey) boolValue]);
                return ((BOOL (*)(id, SEL, id, NSError **))o)(self, @selector(playPatternFromData:error:), data, error);
            };
        })) gHapHooks++;
    if (hookMethod(engine, NO, @selector(playPatternFromURL:error:), ^id(IMP o) {
            return ^BOOL(id self, NSURL *url, NSError **error) {
                NSData *data = url.isFileURL ? [NSData dataWithContentsOfURL:url options:NSDataReadingMapped error:nil] : nil;
                recordPattern(summarizeJSONData(data), [objc_getAssociatedObject(self, kPadEngineKey) boolValue]);
                return ((BOOL (*)(id, SEL, id, NSError **))o)(self, @selector(playPatternFromURL:error:), url, error);
            };
        })) gHapHooks++;
    // An engine the game made from a controller's own haptics is reported as kind "pad" (the iPhone sends it to its controller if it has haptics).
    Class deviceHaptics = NSClassFromString(@"GCDeviceHaptics");
    if (hookMethod(deviceHaptics, NO, NSSelectorFromString(@"createEngineWithLocality:"), ^id(IMP o) {
            return ^id(id self, id locality) {
                id e = ((id (*)(id, SEL, id))o)(self, NSSelectorFromString(@"createEngineWithLocality:"), locality);
                if (e) objc_setAssociatedObject(e, kPadEngineKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return e;
            };
        })) gHapHooks++;
}

static BOOL gHapRequested, gUIKitHooked;
static void hapInstallLater(int attempt) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (attempt == 0 ? 0.05 : 2.0) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!UIApplication.sharedApplication) { if (attempt < 30) hapInstallLater(attempt + 1); return; }   // app has not finished launching
        if (!gUIKitHooked) { gUIKitHooked = YES; installUIKitHaptics(); }
        installCoreHaptics();
        if (!gCHHooked && attempt < 12) hapInstallLater(attempt + 1);   // the game may load CoreHaptics later
    });
}

// Main thread. First call arms everything; the hooks themselves go in on the next main-queue turn after launch.
void ptHapticsEnable(void) {
    if (gHapRequested) return;
    gHapRequested = YES;
    gHapQueue = [NSMutableArray array];
    gHapLock = [NSObject new];
    hapInstallLater(0);
}

// ---------------------------------------------------------------- virtual controllers
static id gPads[kPadSlots];
static NSTimeInterval gPadSeen[kPadSlots];
static BOOL gPadHooked;
static NSTimer *gPadTimer;
static os_unfair_lock gPadLock = OS_UNFAIR_LOCK_INIT;   // the game may call +controllers from any thread

static NSArray *padList(void) {
    NSMutableArray *list = [NSMutableArray array];
    os_unfair_lock_lock(&gPadLock);
    for (NSUInteger i = 0; i < kPadSlots; i++) if (gPads[i]) [list addObject:gPads[i]];
    os_unfair_lock_unlock(&gPadLock);
    return list;
}

static BOOL padInstallHooks(void) {
    if (gPadHooked) return YES;
    Class gc = NSClassFromString(@"GCController");
    if (!gc) {   // the game has not loaded GameController: load it, and only now
        dlopen("/System/iOSSupport/System/Library/Frameworks/GameController.framework/GameController", RTLD_LAZY);
        gc = NSClassFromString(@"GCController");
    }
    if (!gc) {
        dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_LAZY);
        gc = NSClassFromString(@"GCController");
    }
    if (!gc || ![gc respondsToSelector:NSSelectorFromString(@"controllerWithExtendedGamepad")]) return NO;
    BOOL a = hookMethod(gc, YES, NSSelectorFromString(@"controllers"), ^id(IMP o) {
        return ^id(id self) {
            NSArray *real = ((id (*)(id, SEL))o)(self, NSSelectorFromString(@"controllers"));
            NSMutableArray *merged = [real isKindOfClass:NSArray.class] ? [real mutableCopy] : [NSMutableArray array];
            for (id pad in padList()) if (![merged containsObject:pad]) [merged addObject:pad];
            return merged;
        };
    });
    BOOL b = hookMethod(gc, YES, NSSelectorFromString(@"current"), ^id(IMP o) {
        return ^id(id self) {
            NSArray *pads = padList();
            return pads.count ? pads.firstObject : ((id (*)(id, SEL))o)(self, NSSelectorFromString(@"current"));
        };
    });
    gPadHooked = a;   // `current` is a nicety: games that only watch notifications / controllers still work without it
    (void)b;
    return gPadHooked;
}

static void setButton(id gamepad, NSString *getter, double value) {
    id button = msg0(gamepad, NSSelectorFromString(getter));
    SEL set = @selector(setValue:);
    if (button && [button respondsToSelector:set]) ((void (*)(id, SEL, float))objc_msgSend)(button, set, (float)value);
}

static void setStick(id gamepad, NSString *getter, double x, double y) {
    id pad = msg0(gamepad, NSSelectorFromString(getter));
    SEL set = NSSelectorFromString(@"setValueForXAxis:yAxis:");
    if (pad && [pad respondsToSelector:set]) ((void (*)(id, SEL, float, float))objc_msgSend)(pad, set, (float)x, (float)y);
}

// Bits: 0 A, 1 B, 2 X, 3 Y, 4 L1, 5 R1, 6 L3, 7 R3, 8 menu, 9 options, 10 home, 11 up, 12 down, 13 left, 14 right.
static void padApplyValues(id controller, long bits, double lt, double rt, double lx, double ly, double rx, double ry) {
    id gp = msg0(controller, NSSelectorFromString(@"extendedGamepad"));
    if (!gp) return;
    static NSString *const names[] = {@"buttonA", @"buttonB", @"buttonX", @"buttonY", @"leftShoulder", @"rightShoulder", @"leftThumbstickButton",
                                     @"rightThumbstickButton", @"buttonMenu", @"buttonOptions", @"buttonHome"};
    for (int i = 0; i < 11; i++) setButton(gp, names[i], (bits >> i) & 1 ? 1 : 0);
    setButton(gp, @"leftTrigger", lt);
    setButton(gp, @"rightTrigger", rt);
    setStick(gp, @"leftThumbstick", lx, ly);
    setStick(gp, @"rightThumbstick", rx, ry);
    setStick(gp, @"dpad", ((bits >> 14) & 1) - ((bits >> 13) & 1), ((bits >> 11) & 1) - ((bits >> 12) & 1));
}

static void padDisconnect(NSUInteger slot) {
    id controller = gPads[slot];
    if (!controller) return;
    @try { padApplyValues(controller, 0, 0, 0, 0, 0, 0, 0); } @catch (NSException *e) {}
    os_unfair_lock_lock(&gPadLock);
    gPads[slot] = nil;
    os_unfair_lock_unlock(&gPadLock);
    [NSNotificationCenter.defaultCenter postNotificationName:@"GCControllerDidDisconnectNotification" object:controller];
}

static void padTick(void) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (NSUInteger i = 0; i < kPadSlots; i++) if (gPads[i] && now - gPadSeen[i] > 3) padDisconnect(i);
    if (!padList().count) { [gPadTimer invalidate]; gPadTimer = nil; }
}

static BOOL isNum(id v) { return [v isKindOfClass:NSNumber.class] && ![v isKindOfClass:NSClassFromString(@"__NSCFBoolean")] && isfinite([v doubleValue]); }

// Main thread. {"op":"pad","id":0..3,"state":{"c":0}} | {"c":1,"b":bits,"lt","rt","lx","ly","rx","ry"}
NSDictionary *ptPadApply(NSDictionary *req) {
    id idv = req[@"id"], state = req[@"state"];
    if (!isNum(idv) || ![state isKindOfClass:NSDictionary.class]) return @{@"error": @"Invalid pad"};
    NSInteger slot = [idv integerValue];
    if (slot < 0 || slot >= (NSInteger)kPadSlots) return @{@"error": @"Invalid pad id"};
    if ([state[@"c"] respondsToSelector:@selector(integerValue)] && [state[@"c"] integerValue] == 0) {
        padDisconnect(slot);
        return @{@"ok": @YES};
    }
    for (NSString *key in @[@"b", @"lt", @"rt", @"lx", @"ly", @"rx", @"ry"]) if (state[key] && !isNum(state[key])) return @{@"error": @"Invalid pad state"};
    if (!UIApplication.sharedApplication) return @{@"error": @"Game not ready"};
    @try {
        if (!padInstallHooks()) return @{@"error": @"GameController unavailable"};
        id controller = gPads[slot];
        BOOL isNew = controller == nil;
        if (isNew) {
            Class gc = NSClassFromString(@"GCController");
            controller = msg0(gc, NSSelectorFromString(@"controllerWithExtendedGamepad"));
            if (!controller) return @{@"error": @"Could not create a controller"};
            os_unfair_lock_lock(&gPadLock);
            gPads[slot] = controller;
            os_unfair_lock_unlock(&gPadLock);
        }
        long bits = (long)clampd([state[@"b"] doubleValue], 0, 32767);
        padApplyValues(controller, bits, clampd([state[@"lt"] doubleValue], 0, 1), clampd([state[@"rt"] doubleValue], 0, 1),
                       clampd([state[@"lx"] doubleValue], -1, 1), clampd([state[@"ly"] doubleValue], -1, 1),
                       clampd([state[@"rx"] doubleValue], -1, 1), clampd([state[@"ry"] doubleValue], -1, 1));
        gPadSeen[slot] = NSProcessInfo.processInfo.systemUptime;
        if (!gPadTimer) gPadTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { padTick(); }];
        if (isNew) {   // after the first values are in, so a handler that reads the state on connect sees a sane controller
            [NSNotificationCenter.defaultCenter postNotificationName:@"GCControllerDidConnectNotification" object:controller];
            [NSNotificationCenter.defaultCenter postNotificationName:@"GCControllerDidBecomeCurrentNotification" object:controller];
        }
    } @catch (NSException *e) {
        return @{@"error": @"Gamepad update failed"};
    }
    return @{@"ok": @YES};
}

// Extra reply fields (empty until a client has used pads / haptics).
NSDictionary *ptGamepadInfo(void) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (gPadHooked) info[@"pads"] = @(padList().count);
    if (gHapLock) {
        info[@"hapHooks"] = @(gHapHooks);
        NSObject *lock = gHapLock;
        @synchronized (lock) { info[@"hapTotal"] = @(gHapTotal); }
    }
    return info;
}
