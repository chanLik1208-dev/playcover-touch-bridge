// Minimal Mac Catalyst app used by tests/run_headless_catalyst_test.sh: one window whose layer is a CAMetalLayer,
// rendered from a CADisplayLink like an iOS game. It prints once per second (after an optional warm-up):
//   frames/s, UIApplication.applicationState and the UIScene activation state,
// and every scene lifecycle notification as it happens. It contains no game code. It exits after argv[1] seconds.
// Build target: arm64-apple-ios15.0-macabi (same as TouchBridge.m), run directly, with the dylib in DYLD_INSERT_LIBRARIES.
//
// PROBE_KEYBOARD=1 (tests/run_keyboard_catalyst_test.sh): also shows two UITextFields, a plain one ("hi", email keyboard,
// Go key) and a secure one, and reads commands on stdin: "focus plain" | "focus secure" | "resign" | "dump" |
// "expect-secure <text>" | "quit". The secure field's text is never printed (only its length / a match flag).
// PROBE_RESIZE=1 (tests/run_viewport_catalyst_test.sh): the view follows the window and the Metal layer's drawableSize follows the view
// (like a Resizable PlayCover game), the scene allows any size from 200x150 up, and stdin takes "dump-window" (prints the UIWindow bounds,
// the layer's drawableSize, the scale and the number of frames drawn at the current drawable size) and "quit".
// A stand-in PTFakeMetaTouch class answers TouchBridge's "is the PlayTools touch API there" check (a real game has the real one).
//
// PROBE_GAMEPAD=1 (tests/run_gamepad_catalyst_test.sh): behaves like a game that watches GCController connect / disconnect and polls
// +[GCController controllers] / +current (looked up by name; built with -DPROBE_GC it also links GameController, like a game that does).
// stdin: "gp" (prints controllers count, current, connect/disconnect counts, a few element values of the first controller),
// "haptic" (UIImpactFeedbackGenerator medium + light(0.7) + UINotificationFeedbackGenerator success + UISelectionFeedbackGenerator) and "quit".
#import <UIKit/UIKit.h>
#import <objc/message.h>
#ifdef PROBE_MIC
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#endif
#ifdef PROBE_GC
#import <GameController/GameController.h>
#endif
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdatomic.h>

@interface PTFakeMetaTouch : NSObject @end
@implementation PTFakeMetaTouch
+ (NSInteger)fakeTouchId:(NSInteger)tid AtPoint:(CGPoint)p withTouchPhase:(UITouchPhase)phase inWindow:(UIWindow *)w onView:(UIView *)v { return tid < 0 ? 0 : tid; }
@end

static _Atomic long gFrames, gCalls;
static UITextField *gPlain, *gSecure;
static int gPlainReturns, gPlainExit, gPlainPrimary, gSecureReturns;
static double gSeconds = 8;
static int gGpConnects, gGpDisconnects;

@interface ProbeView : UIView @end
@implementation ProbeView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

@interface ProbeController : UIViewController <UITextFieldDelegate> { id<MTLCommandQueue> _queue; CADisplayLink *_link; }
@end
@implementation ProbeController
- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == gPlain) gPlainReturns++; else gSecureReturns++;
    return YES;
}
- (void)addKeyboardFields {
    gPlain = [[UITextField alloc] initWithFrame:CGRectMake(10, 10, 280, 30)];
    gPlain.borderStyle = UITextBorderStyleRoundedRect; gPlain.text = @"hi"; gPlain.delegate = self;
    gPlain.keyboardType = UIKeyboardTypeEmailAddress; gPlain.returnKeyType = UIReturnKeyGo;
    [gPlain addAction:[UIAction actionWithHandler:^(UIAction *a) { gPlainExit++; }] forControlEvents:UIControlEventEditingDidEndOnExit];
    [gPlain addAction:[UIAction actionWithHandler:^(UIAction *a) { gPlainPrimary++; }] forControlEvents:UIControlEventPrimaryActionTriggered];
    gSecure = [[UITextField alloc] initWithFrame:CGRectMake(10, 50, 280, 30)];
    gSecure.borderStyle = UITextBorderStyleRoundedRect; gSecure.secureTextEntry = YES; gSecure.delegate = self;
    [self.view addSubview:gPlain]; [self.view addSubview:gSecure];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!getenv("PROBE_RESIZE")) return;
    CGFloat scale = self.view.window.screen.scale ?: 2;
    ((CAMetalLayer *)self.view.layer).drawableSize = CGSizeMake(round(self.view.bounds.size.width * scale), round(self.view.bounds.size.height * scale));
}
- (void)loadView {
    ProbeView *v = [[ProbeView alloc] initWithFrame:CGRectMake(0, 0, 320, 180)];
    CAMetalLayer *l = (CAMetalLayer *)v.layer;
    l.device = MTLCreateSystemDefaultDevice();
    l.pixelFormat = MTLPixelFormatBGRA8Unorm;
    l.drawableSize = CGSizeMake(1280, 720);
    if (getenv("PROBE_RESIZE")) v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _queue = [l.device newCommandQueue];
    self.view = v;
}
- (void)viewDidAppear:(BOOL)animated {
    if (getenv("PROBE_KEYBOARD")) [self addKeyboardFields];
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick:(CADisplayLink *)link {
    atomic_fetch_add(&gCalls, 1);
    CAMetalLayer *l = (CAMetalLayer *)self.view.layer;
    @autoreleasepool {
        id<CAMetalDrawable> d = [l nextDrawable];
        if (!d) return;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        long n = atomic_load(&gCalls);
        rp.colorAttachments[0].clearColor = MTLClearColorMake((n / 20) % 2, (n / 20 + 1) % 2, 0.3, 1);
        id<MTLCommandBuffer> cb = [_queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        [cb presentDrawable:d];
        [cb commit];
        atomic_fetch_add(&gFrames, 1);
    }
}
@end

static const char *sceneName(UISceneActivationState s) {
    switch (s) { case UISceneActivationStateUnattached: return "unattached"; case UISceneActivationStateForegroundActive: return "foregroundActive";
                 case UISceneActivationStateForegroundInactive: return "foregroundInactive"; case UISceneActivationStateBackground: return "background"; }
    return "?";
}
static const char *appName(UIApplicationState s) {
    return s == UIApplicationStateActive ? "active" : s == UIApplicationStateInactive ? "inactive" : "background";
}

static UIWindow *gWindow;

@interface ProbeScene : UIResponder <UIWindowSceneDelegate> @property (nonatomic, strong) UIWindow *window; @end
@implementation ProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UIWindowScene *ws = (UIWindowScene *)scene;
    self.window = gWindow = [[UIWindow alloc] initWithWindowScene:ws];
    if (getenv("PROBE_RESIZE")) {
        ws.sizeRestrictions.minimumSize = CGSizeMake(200, 150);
        ws.sizeRestrictions.maximumSize = CGSizeMake(8000, 8000);
    }
    self.window.rootViewController = [ProbeController new];
    [self.window makeKeyAndVisible];
    for (NSString *name in @[UISceneWillEnterForegroundNotification, UISceneDidActivateNotification, UISceneWillDeactivateNotification, UISceneDidEnterBackgroundNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            printf("[probe] %s\n", [[n.name stringByReplacingOccurrencesOfString:@"Notification" withString:@""] UTF8String]); fflush(stdout);
        }];
    }
    if (getenv("PROBE_GAMEPAD")) {
        [NSNotificationCenter.defaultCenter addObserverForName:@"GCControllerDidConnectNotification" object:nil queue:nil usingBlock:^(NSNotification *n) { gGpConnects++; }];
        [NSNotificationCenter.defaultCenter addObserverForName:@"GCControllerDidDisconnectNotification" object:nil queue:nil usingBlock:^(NSNotification *n) { gGpDisconnects++; }];
    }
    __block long lastFrames = 0, lastCalls = 0; __block int second = 0;
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        long f = atomic_load(&gFrames), c = atomic_load(&gCalls);
        printf("[probe] t=%ds displayLink %ld/s drawn %ld/s app=%s scene=%s\n", ++second, c - lastCalls, f - lastFrames,
               appName(UIApplication.sharedApplication.applicationState), sceneName(ws.activationState));
        fflush(stdout);
        lastFrames = f; lastCalls = c;
        if (second >= gSeconds) exit(0);
    }];
}
@end

#ifdef PROBE_MIC
// PROBE_MIC=1 (tests/run_mic_catalyst_test.sh): a game that links AVFoundation / AudioToolbox like a voice-chat game would. "mictap" installs a tap on the
// AVAudioEngine input node (the hook wraps it; the block never fires without a started engine), "render" calls AudioUnitRender through this image's own
// GOT (the rebinding must have replaced it; the call fails on a NULL unit, which the wrapper must pass through untouched).
static AVAudioEngine *gEngine;

// Game-audio tone (tests/run_audio_catalyst_test.sh): "tone unit <rioc|def > <f32p|f32|s16> <rate> <amp>" plays a 440 Hz sine through an output AudioUnit render callback
// set through THIS image's own AudioUnitSetProperty (so the rebound symbol sees it, like a game's), "tone engine <amp>" through an AVAudioEngine source node,
// "tone stop" stops it, "tonestate" prints how many render calls happened. The tone is quiet (the test passes a small amp) but it is real output.
static AudioUnit gToneUnit;
static double gTonePhase, gToneRate = 48000, gToneAmp = 0.05;
static int gToneFormat;   // 0 float32 non-interleaved stereo, 1 float32 interleaved stereo, 2 int16 interleaved stereo
static _Atomic long gToneCalls;
static OSStatus toneRender(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    atomic_fetch_add(&gToneCalls, 1);
    for (UInt32 i = 0; i < frames; i++) {
        float v = (float)(gToneAmp * sin(gTonePhase)); gTonePhase += 2 * M_PI * 440 / gToneRate; if (gTonePhase > 2 * M_PI) gTonePhase -= 2 * M_PI;
        if (gToneFormat == 0) { ((float *)io->mBuffers[0].mData)[i] = v; ((float *)io->mBuffers[1].mData)[i] = v; }
        else if (gToneFormat == 1) { ((float *)io->mBuffers[0].mData)[i * 2] = v; ((float *)io->mBuffers[0].mData)[i * 2 + 1] = v; }
        else { ((int16_t *)io->mBuffers[0].mData)[i * 2] = (int16_t)(v * 32767); ((int16_t *)io->mBuffers[0].mData)[i * 2 + 1] = (int16_t)(v * 32767); }
    }
    return noErr;
}
static void toneCommand(NSArray<NSString *> *p) {
    if ([p[1] isEqual:@"unit"] && p.count >= 6) {
        OSType sub = [p[2] hasPrefix:@"rioc"] ? 'rioc' : 'def ';
        NSString *f = p[3];
        gToneFormat = [f isEqual:@"f32p"] ? 0 : ([f isEqual:@"f32"] ? 1 : 2);
        gToneRate = p[4].doubleValue; gToneAmp = p[5].doubleValue;
        AudioComponentDescription d = {kAudioUnitType_Output, sub, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent c = AudioComponentFindNext(NULL, &d);
        OSStatus st = c ? AudioComponentInstanceNew(c, &gToneUnit) : -1;
        AudioStreamBasicDescription a = {.mSampleRate = gToneRate, .mFormatID = kAudioFormatLinearPCM, .mChannelsPerFrame = 2};
        if (gToneFormat == 0) { a.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked; a.mBitsPerChannel = 32; a.mBytesPerFrame = 4; }
        else if (gToneFormat == 1) { a.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked; a.mBitsPerChannel = 32; a.mBytesPerFrame = 8; }
        else { a.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked; a.mBitsPerChannel = 16; a.mBytesPerFrame = 4; }
        a.mFramesPerPacket = 1; a.mBytesPerPacket = a.mBytesPerFrame;
        OSStatus s1 = st == noErr ? AudioUnitSetProperty(gToneUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &a, sizeof a) : st;
        AURenderCallbackStruct cb = {toneRender, NULL};
        OSStatus s2 = st == noErr ? AudioUnitSetProperty(gToneUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) : st;
        OSStatus s3 = st == noErr ? AudioUnitInitialize(gToneUnit) : st;
        OSStatus s4 = st == noErr ? AudioOutputUnitStart(gToneUnit) : st;
        printf("[probe] tone unit %s new=%d fmt=%d cb=%d init=%d start=%d\n", p[2].UTF8String, (int)st, (int)s1, (int)s2, (int)s3, (int)s4);
    } else if ([p[1] isEqual:@"engine"]) {
        gToneAmp = p.count > 2 ? p[2].doubleValue : 0.05;
        @try {
            gEngine = [AVAudioEngine new];
            AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
            gToneRate = 44100; gToneFormat = 0;
            AVAudioSourceNode *node = [[AVAudioSourceNode alloc] initWithFormat:fmt renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *ts, AVAudioFrameCount frames, AudioBufferList *io) {
                return toneRender(NULL, NULL, ts, 0, frames, io);
            }];
            [gEngine attachNode:node];
            [gEngine connect:node to:gEngine.mainMixerNode format:fmt];
            NSError *err = nil;
            BOOL ok = [gEngine startAndReturnError:&err];
            printf("[probe] tone engine started=%d %s\n", ok, err.localizedDescription.UTF8String ?: "");
        } @catch (NSException *e) { printf("[probe] tone engine failed %s\n", e.reason.UTF8String); }
    } else if ([p[1] isEqual:@"stop"]) {
        if (gToneUnit) { AudioOutputUnitStop(gToneUnit); gToneUnit = NULL; }
        [gEngine stop];
        printf("[probe] tone stopped\n");
    }
}

static void micProbeCommand(NSString *cmd) {
    NSArray<NSString *> *tp = [cmd componentsSeparatedByString:@" "];
    if ([tp.firstObject isEqual:@"tone"] && tp.count >= 2) { toneCommand(tp); return; }
    if ([cmd isEqual:@"tonestate"]) { printf("[probe] tonestate calls=%ld\n", atomic_load(&gToneCalls)); return; }
    if ([cmd isEqual:@"mictap"]) {
        @try {
            gEngine = [AVAudioEngine new];
            [gEngine.inputNode installTapOnBus:0 bufferSize:1024 format:nil block:^(AVAudioPCMBuffer *b, AVAudioTime *t) {}];
            printf("[probe] mictap installed\n");
        } @catch (NSException *e) { printf("[probe] mictap failed %s\n", e.reason.UTF8String); }
    } else if ([cmd isEqual:@"render"]) {
        AudioUnitRenderActionFlags flags = 0; AudioTimeStamp ts = {0};
        float data[512]; AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{1, sizeof data, data}}};
        OSStatus status = AudioUnitRender(NULL, &flags, &ts, 1, 512, &list);
        printf("[probe] render status=%d\n", (int)status);
    }
}
#endif

static void handleCommand(NSString *line) {
    NSArray<NSString *> *p = [line componentsSeparatedByString:@" "];
    NSString *cmd = p.firstObject, *arg = p.count > 1 ? [[p subarrayWithRange:NSMakeRange(1, p.count - 1)] componentsJoinedByString:@" "] : @"";
    if ([cmd isEqual:@"focus"]) {
        UITextField *f = [arg isEqual:@"secure"] ? gSecure : gPlain;
        BOOL ok = [f becomeFirstResponder];
        f.selectedTextRange = [f textRangeFromPosition:f.endOfDocument toPosition:f.endOfDocument];   // Mac text fields select everything on focus; a game's field has a caret at the end
        printf("[probe] focus %s ok=%d first=%d\n", arg.UTF8String, ok, f.isFirstResponder);
    } else if ([cmd isEqual:@"resign"]) {
        [gPlain resignFirstResponder]; [gSecure resignFirstResponder];
        printf("[probe] resigned\n");
    } else if ([cmd isEqual:@"dump"]) {
        printf("[probe] dump plain=%s returns=%d exit=%d primary=%d secureLen=%lu secureReturns=%d\n", gPlain.text.UTF8String, gPlainReturns, gPlainExit, gPlainPrimary, (unsigned long)gSecure.text.length, gSecureReturns);
    } else if ([cmd isEqual:@"expect-secure"]) {
        printf("[probe] secure_matches=%d\n", [gSecure.text isEqualToString:arg]);
    } else if ([cmd isEqual:@"dump-window"]) {
        CAMetalLayer *l = (CAMetalLayer *)gWindow.rootViewController.view.layer;
        printf("[probe] dump-window uiw=%.1f uih=%.1f scale=%.1f drawablew=%.0f drawableh=%.0f\n", gWindow.bounds.size.width, gWindow.bounds.size.height,
               gWindow.screen.scale, l.drawableSize.width, l.drawableSize.height);
    } else if ([cmd isEqual:@"gp"]) {
        Class gc = NSClassFromString(@"GCController");
        NSArray *list = gc ? ((id (*)(id, SEL))objc_msgSend)(gc, NSSelectorFromString(@"controllers")) : nil;
        id current = gc ? ((id (*)(id, SEL))objc_msgSend)(gc, NSSelectorFromString(@"current")) : nil;
        id pad = list.firstObject, gp = pad ? ((id (*)(id, SEL))objc_msgSend)(pad, NSSelectorFromString(@"extendedGamepad")) : nil;
        float a = 0, lx = 0, rt = 0; BOOL aPressed = NO;
        if (gp) {
            id ba = ((id (*)(id, SEL))objc_msgSend)(gp, NSSelectorFromString(@"buttonA"));
            a = ((float (*)(id, SEL))objc_msgSend)(ba, NSSelectorFromString(@"value"));
            aPressed = ((BOOL (*)(id, SEL))objc_msgSend)(ba, NSSelectorFromString(@"isPressed"));
            id ls = ((id (*)(id, SEL))objc_msgSend)(gp, NSSelectorFromString(@"leftThumbstick"));
            id lxa = ((id (*)(id, SEL))objc_msgSend)(ls, NSSelectorFromString(@"xAxis"));
            lx = ((float (*)(id, SEL))objc_msgSend)(lxa, NSSelectorFromString(@"value"));
            id rtb = ((id (*)(id, SEL))objc_msgSend)(gp, NSSelectorFromString(@"rightTrigger"));
            rt = ((float (*)(id, SEL))objc_msgSend)(rtb, NSSelectorFromString(@"value"));
        }
        printf("[probe] gp class=%d controllers=%lu current=%d connects=%d disconnects=%d A=%.2f pressed=%d lx=%.2f rt=%.2f\n", gc != nil, (unsigned long)list.count,
               current != nil, gGpConnects, gGpDisconnects, a, aPressed, lx, rt);
    } else if ([cmd isEqual:@"haptic"]) {
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurredWithIntensity:0.7];
        [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
        [[UISelectionFeedbackGenerator new] selectionChanged];
        printf("[probe] haptic fired\n");
    } else if ([cmd isEqual:@"quit"]) {
        exit(0);
    }
#ifdef PROBE_MIC
    micProbeCommand(line);
#endif
    fflush(stdout);
}

static void startCommandReader(void) {
    NSThread *t = [[NSThread alloc] initWithBlock:^{
        char buf[1024];
        while (fgets(buf, sizeof buf, stdin)) {
            NSString *line = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
            dispatch_async(dispatch_get_main_queue(), ^{ handleCommand(line); });
        }
    }];
    [t start];
}

int main(int argc, char **argv) {
    if (getenv("PROBE_KEYBOARD") || getenv("PROBE_RESIZE") || getenv("PROBE_GAMEPAD") || getenv("PROBE_MIC")) startCommandReader();
#ifdef PROBE_GC
    if (getenv("PROBE_GAMEPAD")) (void)[GCController class];   // a game that links GameController
#endif
    if (argc > 1) gSeconds = atof(argv[1]);
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, nil); }
}
