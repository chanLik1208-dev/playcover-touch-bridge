#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <errno.h>
#include <sys/socket.h>
#include <unistd.h>
#include <math.h>
#include <time.h>

extern void ptHapticsEnable(void);                  // Gamepad.m (both builds): arms the lazy haptic hooks
extern NSArray *ptHapticsDrain(void);               // Gamepad.m: queued game haptics {kind,intensity,durationMs}
extern NSDictionary *ptPadApply(NSDictionary *req); // Gamepad.m: {"op":"pad","id":0,"state":{...}}
extern NSDictionary *ptMicHandle(NSDictionary *req);  // Mic.m: {"op":"mic","on":true|false}
extern NSDictionary *ptMicInfo(void);                // Mic.m: mic hooks / counters (empty until used)
extern void ptAudioEarlyInstall(void);                // AudioTap.m: cheap, dormant hooks (main queue after launch, never the constructor)
extern NSDictionary *ptAudioHandle(NSDictionary *req); // AudioTap.m: {"op":"audio","on":true|false}
extern NSDictionary *ptAudioInfo(void);               // AudioTap.m: capture source / counters (empty until audio was turned on once)
extern NSDictionary *ptGamepadInfo(void);           // Gamepad.m: pads / hapTotal / hapHooks (empty until used)

// Loaded only for this launch. The installed game and PlayTools stay unchanged.
static NSMutableDictionary *contacts;
static NSString *secret;
static NSTimeInterval lastInput;

#ifdef PLAYTOUCH_FULL
// Diagnostics only (deliveredEvents / maxSimultaneousTouches). Compiled into TouchBridgeFull.dylib only,
// so the minimal build does not swizzle -[UIApplication sendEvent:] at all.
static NSUInteger delivered, maxDelivered;
extern NSDictionary *ptDisplayApply(NSDictionary *req);    // Viewport.m: {"op":"display","x","y","w","h"} | {"op":"display","off":true}
extern NSDictionary *ptViewportApply(NSDictionary *req);   // Viewport.m: {"op":"viewport","w":px,"h":px}
extern NSDictionary *ptViewportInfo(void);                 // Viewport.m: window / drawable / encoder sizes for status replies
extern NSDictionary *ftClockInfo(void);                    // FrameTap.m: {nowUs, ptsBaseUs}
extern NSDictionary *ftStats(void);                        // FrameTap.m: encoder / sender statistics + clock
static void (*originalSendEvent)(id, SEL, UIEvent *);

static void observeEvent(id self, SEL cmd, UIEvent *event) {
    NSUInteger count = 0;
    for (UITouch *t in event.allTouches) {
        if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) count++;
    }
    if (count && contacts.count) {
        delivered++;
        maxDelivered = MAX(maxDelivered, count);
    }
    originalSendEvent(self, cmd, event);
}
#endif

// ---- Remote keyboard (no swizzles: notifications + a responder-chain probe) ----
// Unity (and most native UIKit games) take text through a hidden UITextField / UITextView. We find the current first
// responder by sending an action to nil: UIKit delivers it to the first responder, where this category method records
// `self`. That is a plain method addition, not a swizzle, so it is the same in the minimal and the full build.
static __weak UIResponder *gFoundResponder;
static __weak id gEditing;        // last text field/view that began editing (fallback if the responder probe misses)
static BOOL gKeyboardShown;       // UIKeyboardWillShow / WillHide (not posted when a hardware keyboard is attached)
static const NSUInteger kTextReportLimit = 256, kTextOpLimit = 512;

@interface UIResponder (PlayTouchFirstResponder)
- (void)ftFindFirstResponder:(id)sender;
@end
@implementation UIResponder (PlayTouchFirstResponder)
- (void)ftFindFirstResponder:(id)sender { gFoundResponder = self; }
@end

static BOOL isTextInput(UIResponder *r) {
    return r && r.isFirstResponder && [r conformsToProtocol:@protocol(UIKeyInput)];
}

static UIResponder<UIKeyInput> *focusedTextInput(void) {
    gFoundResponder = nil;
    [UIApplication.sharedApplication sendAction:@selector(ftFindFirstResponder:) to:nil from:nil forEvent:nil];
    UIResponder *r = gFoundResponder;
    gFoundResponder = nil;
    if (!isTextInput(r)) {
        r = gEditing;
        if (!isTextInput(r)) return nil;
    }
    return (UIResponder<UIKeyInput> *)r;
}

static NSString *currentText(UIResponder *r) {
    NSString *text = nil;
    if ([r isKindOfClass:UITextField.class]) text = ((UITextField *)r).text;
    else if ([r isKindOfClass:UITextView.class]) text = ((UITextView *)r).text;
    else if ([r conformsToProtocol:@protocol(UITextInput)]) {
        id<UITextInput> input = (id<UITextInput>)r;
        UITextRange *all = [input textRangeFromPosition:input.beginningOfDocument toPosition:input.endOfDocument];
        if (all) text = [input textInRange:all];
    }
    return text ?: @"";
}

// The text is never reported for secure fields, and nothing here logs it.
static NSDictionary *keyboardInfo(void) {
    UIResponder<UIKeyInput> *r = focusedTextInput();
    if (!r) return @{@"active": @NO, @"text": @"", @"secure": @NO, @"keyboardType": @0, @"returnKeyType": @0, @"shown": @(gKeyboardShown)};
    id<UITextInputTraits> traits = (id<UITextInputTraits>)r;
    BOOL secure = [r respondsToSelector:@selector(isSecureTextEntry)] && [traits isSecureTextEntry];
    NSInteger keyboardType = [r respondsToSelector:@selector(keyboardType)] ? [traits keyboardType] : 0;
    NSInteger returnKeyType = [r respondsToSelector:@selector(returnKeyType)] ? [traits returnKeyType] : 0;
    NSString *text = @"";
    if (!secure) {
        text = currentText(r);
        if (text.length > kTextReportLimit) {   // cut at a character boundary, at most 256 UTF-16 units
            NSRange last = [text rangeOfComposedCharacterSequenceAtIndex:kTextReportLimit - 1];
            text = [text substringToIndex:NSMaxRange(last) <= kTextReportLimit ? NSMaxRange(last) : last.location];
        }
    }
    return @{@"active": @YES, @"text": text, @"secure": @(secure), @"keyboardType": @(keyboardType), @"returnKeyType": @(returnKeyType), @"shown": @(gKeyboardShown)};
}

static void submitText(UIResponder<UIKeyInput> *r) {
    if ([r isKindOfClass:UITextField.class]) {
        UITextField *field = (UITextField *)r;
        id<UITextFieldDelegate> delegate = field.delegate;
        if ([delegate respondsToSelector:@selector(textFieldShouldReturn:)]) [delegate textFieldShouldReturn:field];
        // EditingDidEndOnExit also fires primaryActionTriggered by itself (measured in tests/keyboard_probe_test.py); sending both would run primary actions twice.
        [field sendActionsForControlEvents:UIControlEventEditingDidEndOnExit];
    } else {
        [r insertText:@"\n"];   // UITextView and other UIKeyInput responders: the return key is a newline
    }
}

// {"op":"text","insert":"...","backspace":N,"submit":bool}. Order: backspace, insert, submit. Returns an error reply or nil.
static NSDictionary *applyText(NSDictionary *req) {
    id insert = req[@"insert"], backspace = req[@"backspace"], submit = req[@"submit"];
    if ((insert && ![insert isKindOfClass:NSString.class]) || (backspace && ![backspace isKindOfClass:NSNumber.class]) || (submit && ![submit isKindOfClass:NSNumber.class])) return @{@"error": @"Invalid text request"};
    double back = [backspace doubleValue];
    if (back < 0 || back > kTextOpLimit || back != floor(back) || [insert length] > kTextOpLimit) return @{@"error": @"Text request out of range"};
    UIResponder<UIKeyInput> *r = focusedTextInput();
    if (!r) return @{@"error": @"No text field is focused"};
    for (NSInteger i = 0; i < (NSInteger)back; i++) [r deleteBackward];
    if ([insert length]) [r insertText:insert];
    if ([submit boolValue] && r.isFirstResponder) submitText(r);
    return nil;
}

static UIWindow *gameWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow && !w.hidden && w.rootViewController) return w;
        }
    }
    return nil;
}

static NSInteger inject(NSInteger tid, CGPoint p, UITouchPhase phase, UIWindow *w, UIView *v) {
    Class cls = NSClassFromString(@"PTFakeMetaTouch");
    SEL sel = NSSelectorFromString(@"fakeTouchId:AtPoint:withTouchPhase:inWindow:onView:");
    return ((NSInteger (*)(id, SEL, NSInteger, CGPoint, UITouchPhase, UIWindow *, UIView *))objc_msgSend)(cls, sel, tid, p, phase, w, v);
}

static void releaseAll(void) {
    for (NSDictionary *c in contacts.allValues) {
        inject([c[@"tid"] integerValue], CGPointFromString(c[@"point"]), UITouchPhaseCancelled, c[@"window"], c[@"view"]);
    }
    [contacts removeAllObjects];
}

// "ping" and "stats" are answered on the socket thread, without the main queue, so a busy main thread (a game frame) does not
// pollute the round-trip time the debug overlay measures. nowUs is the game's CLOCK_UPTIME_RAW in microseconds: the same clock FrameTap
// uses for packet pts (capture time = ptsBaseUs + pts), so clients can estimate end-to-end video latency after an NTP-style offset exchange.
static NSDictionary *handleOffMain(NSDictionary *req) {
    if (![req[@"token"] isEqual:secret]) return @{@"error": @"unauthorized"};
    NSMutableDictionary *reply = [@{@"ok": @YES} mutableCopy];
#ifdef PLAYTOUCH_FULL
    [reply addEntriesFromDictionary:[req[@"op"] isEqual:@"stats"] ? ftStats() : ftClockInfo()];
    if ([req[@"op"] isEqual:@"stats"]) {   // window size / scale need the main thread; skipped if it is busy
        __block NSDictionary *win = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{ win = ptViewportInfo(); dispatch_semaphore_signal(done); });
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) == 0) [reply addEntriesFromDictionary:win];
    }
#else
    reply[@"nowUs"] = @(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000);
    reply[@"ptsBaseUs"] = @0;
#endif
    [reply addEntriesFromDictionary:ptAudioInfo()];   // atomics only: safe off the main queue
    return reply;
}

static NSDictionary *handle(NSDictionary *req) {
    if (![req isKindOfClass:NSDictionary.class] || ![req[@"token"] isEqual:secret]) return @{@"error": @"unauthorized"};
    if ([req[@"op"] isEqual:@"viewport"]) {   // needs neither the touch API nor a game window
#ifdef PLAYTOUCH_FULL
        return ptViewportApply(req);
#else
        return @{@"error": @"viewport needs full mode"};
#endif
    }
    if ([req[@"op"] isEqual:@"display"]) {
#ifdef PLAYTOUCH_FULL
        return ptDisplayApply(req);
#else
        return @{@"error": @"display needs full mode"};
#endif
    }
    // Gamepad / haptics: dormant until a client asks. "hap":true opts a request into haptic delivery (and arms the hooks, lazily, after launch).
    BOOL wantsHaptics = [req[@"hap"] isKindOfClass:NSNumber.class] && [req[@"hap"] boolValue];
    if (wantsHaptics) ptHapticsEnable();
    if ([req[@"op"] isEqual:@"pad"]) {
        NSMutableDictionary *padReply = [ptPadApply(req) mutableCopy];
        if (!padReply[@"error"]) {
            [padReply addEntriesFromDictionary:ptGamepadInfo()];
            if (wantsHaptics) padReply[@"haptics"] = ptHapticsDrain();
        }
        return padReply;
    }
    if ([req[@"op"] isEqual:@"mic"]) return ptMicHandle(req);
    if ([req[@"op"] isEqual:@"audio"]) return ptAudioHandle(req);
    Class cls = NSClassFromString(@"PTFakeMetaTouch");
    SEL sel = NSSelectorFromString(@"fakeTouchId:AtPoint:withTouchPhase:inWindow:onView:");
    if (![cls respondsToSelector:sel]) return @{@"error": @"PlayTools touch API unavailable"};
    UIWindow *w = gameWindow();
    if ([req[@"op"] isEqual:@"keepalive"]) lastInput = NSProcessInfo.processInfo.systemUptime;
    if ([req[@"op"] isEqual:@"reset"]) releaseAll();
    if ([req[@"op"] isEqual:@"text"]) {
        NSDictionary *failure = applyText(req);
        if (failure) return failure;
    }
    if ([req[@"op"] isEqual:@"touch"]) {
        if (!w) return @{@"error": @"Game window not ready"};
        id events = req[@"events"];
        if (![events isKindOfClass:NSArray.class] || [events count] > 32) return @{@"error": @"Invalid batch"};
        // Validate the complete batch before changing any live contact.
        for (id e in events) {
            if (![e isKindOfClass:NSDictionary.class] || ![e[@"id"] isKindOfClass:NSNumber.class] || ![e[@"x"] isKindOfClass:NSNumber.class] || ![e[@"y"] isKindOfClass:NSNumber.class]) return @{@"error": @"Invalid contact"};
            double x = [e[@"x"] doubleValue], y = [e[@"y"] doubleValue];
            NSInteger cid = [e[@"id"] integerValue];
            if (cid < 0 || cid > 9 || !isfinite(x) || !isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1 || ![@[@"down", @"move", @"up", @"cancel"] containsObject:e[@"phase"]]) return @{@"error": @"Invalid contact range"};
        }
        lastInput = NSProcessInfo.processInfo.systemUptime;
        for (NSDictionary *e in events) {
            NSNumber *cid = e[@"id"];
            NSString *phase = e[@"phase"];
            NSMutableDictionary *c = contacts[cid];
            CGPoint p = CGPointMake([e[@"x"] doubleValue] * w.bounds.size.width, [e[@"y"] doubleValue] * w.bounds.size.height);
            if ([phase isEqual:@"down"]) {
                if (c) continue;
                UIView *view = [w hitTest:p withEvent:nil];
                if (!view) continue;
                NSInteger tid = inject(-1, p, UITouchPhaseBegan, w, view);
                if (tid >= 0) contacts[cid] = [@{@"tid": @(tid), @"point": NSStringFromCGPoint(p), @"window": w, @"view": view} mutableCopy];
            } else if (c) {
                UITouchPhase nativePhase = [phase isEqual:@"move"] ? UITouchPhaseMoved : ([phase isEqual:@"up"] ? UITouchPhaseEnded : UITouchPhaseCancelled);
                inject([c[@"tid"] integerValue], p, nativePhase, c[@"window"], c[@"view"]);
                c[@"point"] = NSStringFromCGPoint(p);
                if (nativePhase != UITouchPhaseMoved) [contacts removeObjectForKey:cid];
            }
        }
    }
    NSMutableArray *points = [NSMutableArray array];
    for (NSNumber *cid in contacts) [points addObject:@{@"id":cid, @"touchId":contacts[cid][@"tid"], @"point":contacts[cid][@"point"]}];
    NSMutableDictionary *reply = [@{@"ok":@YES, @"pid":@(getpid()), @"windowReady":@(w != nil), @"width":@(w.bounds.size.width), @"height":@(w.bounds.size.height), @"active":points, @"keyboard":keyboardInfo()} mutableCopy];
    [reply addEntriesFromDictionary:ptGamepadInfo()];
    [reply addEntriesFromDictionary:ptMicInfo()];
    [reply addEntriesFromDictionary:ptAudioInfo()];
    if (wantsHaptics) reply[@"haptics"] = ptHapticsDrain();
#ifdef PLAYTOUCH_FULL
    reply[@"deliveredEvents"] = @(delivered);
    reply[@"maxSimultaneousTouches"] = @(maxDelivered);
    [reply addEntriesFromDictionary:ptViewportInfo()];   // window (content points), drawable and encoded sizes, adapt flag
#endif
    return reply;
}

__attribute__((constructor)) static void startBridge(void) {
    const char *value = getenv("PLAYTOUCH_TOKEN");
    if (!value || strlen(value) < 32) return;
    secret = [[NSString alloc] initWithUTF8String:value];
    dispatch_async(dispatch_get_main_queue(), ^{
        contacts = [NSMutableDictionary dictionary];
        ptAudioEarlyInstall();   // game audio -> phone: rebinds AudioUnitSetProperty / hooks AVAudioEngine start; captures nothing until {"op":"audio","on":true}
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[UITextFieldTextDidBeginEditingNotification, UITextViewTextDidBeginEditingNotification]) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { gEditing = note.object; }];
        }
        for (NSNotificationName name in @[UITextFieldTextDidEndEditingNotification, UITextViewTextDidEndEditingNotification]) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { if (gEditing == note.object) gEditing = nil; }];
        }
        [nc addObserverForName:UIKeyboardWillShowNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { gKeyboardShown = YES; }];
        [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { gKeyboardShown = NO; }];
#ifdef PLAYTOUCH_FULL
        Method method = class_getInstanceMethod(UIApplication.class, @selector(sendEvent:));
        originalSendEvent = (void *)method_getImplementation(method);
        method_setImplementation(method, (IMP)observeEvent);
#endif
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            if (contacts.count && NSProcessInfo.processInfo.systemUptime - lastInput > 3) releaseAll();
        }];
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        int yes = 1;
        int port = 19471;   // PLAYTOUCH_NATIVE_PORT lets tests use a private port; host.py always uses the default
        const char *override = getenv("PLAYTOUCH_NATIVE_PORT");
        if (override && atoi(override) >= 1024 && atoi(override) <= 65535) port = atoi(override);
        struct sockaddr_in addr = {.sin_len=sizeof(addr), .sin_family=AF_INET, .sin_port=htons(port)};
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
        for (;;) {   // The listener is re-created if its descriptor disappears: in a Mac Catalyst app started from a shell it was closed during UIKit startup (accept: EBADF).
            int server = socket(AF_INET, SOCK_STREAM, 0);
            setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
            if (bind(server, (void *)&addr, sizeof(addr)) || listen(server, 4)) { close(server); return; }
            fprintf(stderr, "[PlayTouch] Native touch bridge listening on loopback:%d\n", port);
            int failure = 0;
            while (1) {
                int client = accept(server, NULL, NULL);
                if (client < 0) {
                    if (errno == EINTR || errno == ECONNABORTED) continue;
                    failure = errno;
                    break;
                }
                struct timeval timeout = {.tv_sec=2};
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
                @autoreleasepool {
                    char buf[16385]; size_t used = 0;
                    while (used < sizeof(buf)-1) {
                        ssize_t n = recv(client, buf+used, sizeof(buf)-1-used, 0);
                        if (n <= 0) break;
                        used += n;
                        if (memchr(buf, '\n', used)) break;
                    }
                    NSData *data = [NSData dataWithBytes:buf length:used];
                    id req = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    __block NSDictionary *reply;
                    if ([req isKindOfClass:NSDictionary.class] && ([req[@"op"] isEqual:@"ping"] || [req[@"op"] isEqual:@"stats"])) reply = handleOffMain(req);
                    else dispatch_sync(dispatch_get_main_queue(), ^{ reply = handle(req); });
                    if (![NSJSONSerialization isValidJSONObject:reply]) reply = @{@"error": @"Reply could not be encoded"};
                    NSData *out = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
                    const char *bytes = out.bytes; size_t sent = 0;
                    while (sent < out.length) { ssize_t n = send(client, bytes+sent, out.length-sent, 0); if (n <= 0) break; sent += n; }
                }
                close(client);
            }
            if (failure != EBADF && failure != ENOTSOCK) close(server);   // never close a descriptor number that may now belong to someone else
            sleep(1);
        }
    });
}
