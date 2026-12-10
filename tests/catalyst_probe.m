// Minimal Mac Catalyst app used by tests/run_headless_catalyst_test.sh: one window whose layer is a CAMetalLayer,
// rendered from a CADisplayLink like an iOS game. It prints once per second (after an optional warm-up):
//   frames/s, UIApplication.applicationState and the UIScene activation state,
// and every scene lifecycle notification as it happens. It contains no game code. It exits after argv[1] seconds.
// Build target: arm64-apple-ios15.0-macabi (same as TouchBridge.m), run directly, with the dylib in DYLD_INSERT_LIBRARIES.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdatomic.h>

static _Atomic long gFrames, gCalls;
static double gSeconds = 8;

@interface ProbeView : UIView @end
@implementation ProbeView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

@interface ProbeController : UIViewController { id<MTLCommandQueue> _queue; CADisplayLink *_link; }
@end
@implementation ProbeController
- (void)loadView {
    ProbeView *v = [[ProbeView alloc] initWithFrame:CGRectMake(0, 0, 320, 180)];
    CAMetalLayer *l = (CAMetalLayer *)v.layer;
    l.device = MTLCreateSystemDefaultDevice();
    l.pixelFormat = MTLPixelFormatBGRA8Unorm;
    l.drawableSize = CGSizeMake(1280, 720);
    _queue = [l.device newCommandQueue];
    self.view = v;
}
- (void)viewDidAppear:(BOOL)animated {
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
    self.window.rootViewController = [ProbeController new];
    [self.window makeKeyAndVisible];
    for (NSString *name in @[UISceneWillEnterForegroundNotification, UISceneDidActivateNotification, UISceneWillDeactivateNotification, UISceneDidEnterBackgroundNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            printf("[probe] %s\n", [[n.name stringByReplacingOccurrencesOfString:@"Notification" withString:@""] UTF8String]); fflush(stdout);
        }];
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

int main(int argc, char **argv) {
    if (argc > 1) gSeconds = atof(argv[1]);
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, nil); }
}
