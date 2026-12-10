// Runs the real FrameTap.m (no game, no injection) on a private loopback port: a Metal layer is drawn with solid colours
// (red, green, blue, grey, 25 frames each) at ~60 fps and FrameTap serves its H.264/HEVC packets exactly like inside a game.
// Used by ios/tests/run_ios_tests.sh as the "game" behind host.py. Usage: frametap_server <token> <seconds> [stats.json]
// With a stats file it rewrites ftStats() (encoder time, capture->send, ptsBaseUs ...) there every 200 ms, so the fake touch bridge
// of ios/tests/live_host.py can answer "ping" / "stats" like the real game: same clock (CLOCK_UPTIME_RAW) as the packet pts.
// Build: see ios/tests/run_ios_tests.sh (-DFT_PORT=<port>).
#include "../FrameTap.m"

static CAMetalLayer *gServerLayer;

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: frametap_server <token> <seconds>\n"); return 2; }
        ftStart(argv[1]);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        gServerLayer = [CAMetalLayer layer];
        gServerLayer.device = dev; gServerLayer.pixelFormat = MTLPixelFormatBGRA8Unorm; gServerLayer.drawableSize = CGSizeMake(1280, 720);
        gServerLayer.framebufferOnly = YES;
        id<MTLCommandQueue> q = [dev newCommandQueue];
        MTLClearColor colours[4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {0.7354, 0.7354, 0.7354, 1}};
        uint64_t end = ftNow() + (uint64_t)(atof(argv[2]) * 1e9), nextDump = 0;
        for (long frame = 0; ftNow() < end; frame++) {
            @autoreleasepool {
                id<CAMetalDrawable> d = [gServerLayer nextDrawable];
                if (!d) { usleep(2000); continue; }
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = d.texture;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[0].clearColor = colours[(frame / 25) % 4];
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
                [e endEncoding];
                [cb presentDrawable:d];
                [cb commit];
                if (frame % 2 == 0) [cb waitUntilScheduled];
            }
            if (argc > 3 && ftNow() >= nextDump) {
                nextDump = ftNow() + 200000000ull;
                NSData *json = [NSJSONSerialization dataWithJSONObject:ftStats() options:0 error:nil];
                NSString *tmp = [NSString stringWithFormat:@"%s.tmp", argv[3]];
                [json writeToFile:tmp atomically:NO];
                rename(tmp.UTF8String, argv[3]);
            }
            usleep(16000);
        }
    }
    return 0;
}
