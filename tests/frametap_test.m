// Standalone harness for FrameTap.m. NOT injected anywhere: it #includes FrameTap.m, renders solid-colour
// frames with Metal into a CAMetalLayer, connects to the loopback stream like host.py does, then decodes
// the packets with VideoToolbox and checks packet framing, NAL types, colours and live control lines.
//
//   sh tests/run_frametap_test.sh            (builds and runs for three drawable formats)
//
// Build for macOS (not macabi): FrameTap.m only uses Foundation/Metal/QuartzCore/VideoToolbox/CoreMedia/CoreVideo.
#include "../FrameTap.m"
#include <assert.h>

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL: " __VA_ARGS__); printf("\n"); } else { printf("ok:   " __VA_ARGS__); printf("\n"); } } while (0)

typedef struct { uint8_t type; uint64_t pts; NSData *payload; } Pkt;
static NSMutableArray<NSValue *> *gPkts;   // boxed index into a side array
static NSMutableArray *gPayloads, *gTypes, *gPtses;

static MTLPixelFormat gFmt;
static _Atomic bool gRenderStop;
static CAMetalLayer *gLayer;

static void render(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    BOOL srgb = gFmt == MTLPixelFormatBGRA8Unorm_sRGB;
    double grey = srgb ? 0.5 : 0.7354;   // both end up as stored byte ~188
    MTLClearColor colours[4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {grey, grey, grey, 1}};
    for (long frame = 0; !atomic_load(&gRenderStop); frame++) {
        @autoreleasepool {
            id<CAMetalDrawable> d = [gLayer nextDrawable];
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
        usleep(16000);
    }
}

static int connectClient(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(FT_PORT)};
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (connect(fd, (void *)&a, sizeof(a))) return -1;
    return fd;
}

static BOOL readFull(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n) { ssize_t r = recv(fd, p, n, 0); if (r <= 0) return NO; p += r; n -= r; }
    return YES;
}

// Read packets until `seconds` pass. Returns number read; stores into the global arrays.
static void readPackets(int fd, double seconds) {
    struct timeval tv = {.tv_sec = 1};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    uint64_t end = ftNow() + (uint64_t)(seconds * 1e9);
    while (ftNow() < end) {
        uint32_t len;
        if (!readFull(fd, &len, 4)) continue;
        len = ntohl(len);
        if (len < 9 || len > FT_MAX_PACKET) { failures++; printf("FAIL: bad packet length %u\n", len); return; }
        NSMutableData *body = [NSMutableData dataWithLength:len];
        if (!readFull(fd, body.mutableBytes, len)) return;
        const uint8_t *b = body.bytes;
        uint64_t pts; memcpy(&pts, b + 1, 8); pts = OSSwapBigToHostInt64(pts);
        [gTypes addObject:@(b[0])]; [gPtses addObject:@(pts)];
        [gPayloads addObject:[NSData dataWithBytes:b + 9 length:len - 9]];
    }
}

static NSArray<NSData *> *splitAnnexB(NSData *d) {
    NSMutableArray *nals = [NSMutableArray array];
    const uint8_t *p = d.bytes; size_t n = d.length, start = 0; BOOL have = NO;
    for (size_t i = 0; i + 3 < n + 0; ) {
        if (p[i] == 0 && p[i+1] == 0 && p[i+2] == 1) {
            if (have) { size_t e = i; if (e > start && p[e-1] == 0) e--; [nals addObject:[NSData dataWithBytes:p + start length:e - start]]; }
            start = i + 3; have = YES; i += 3;
        } else i++;
    }
    if (have) [nals addObject:[NSData dataWithBytes:p + start length:n - start]];
    return nals;
}

// ---- decoding ----
static NSMutableArray *gDecoded;   // @[@(w), @(h), @(r), @(g), @(b), @(ptsUs)] per frame
static void decodeOut(void *ref, void *frameRef, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    if (st != noErr || !img) return;
    CVPixelBufferRef pb = img;
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb);
    const uint8_t *base = CVPixelBufferGetBaseAddress(pb);
    const uint8_t *px = base + (h / 2) * bpr + (w / 2) * 4;   // BGRA
    [gDecoded addObject:@[@(w), @(h), @(px[2]), @(px[1]), @(px[0]), @(CMTimeConvertScale(pts, 1000000, kCMTimeRoundingMethod_Default).value)]];
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

static void decodeAll(void) {
    VTDecompressionSessionRef dec = NULL; CMVideoFormatDescriptionRef fd = NULL; BOOL gotKey = NO;
    for (NSUInteger i = 0; i < gTypes.count; i++) {
        int type = [gTypes[i] intValue]; NSData *pl = gPayloads[i];
        if (type == FTConfig) {
            NSArray *nals = splitAnnexB(pl);
            const uint8_t *ptrs[8]; size_t sizes[8]; int c = 0;
            for (NSData *n in nals) if (c < 8) { ptrs[c] = n.bytes; sizes[c] = n.length; c++; }
            CMVideoFormatDescriptionRef nfd = NULL;
            if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, c, ptrs, sizes, 4, &nfd) != noErr) continue;
            if (fd && CMFormatDescriptionEqual(fd, nfd)) { CFRelease(nfd); continue; }
            if (dec) { VTDecompressionSessionWaitForAsynchronousFrames(dec); VTDecompressionSessionInvalidate(dec); CFRelease(dec); dec = NULL; }
            if (fd) CFRelease(fd);
            fd = nfd; gotKey = NO;
            VTDecompressionOutputCallbackRecord cbr = {decodeOut, NULL};
            NSDictionary *out = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
            VTDecompressionSessionCreate(NULL, fd, NULL, (__bridge CFDictionaryRef)out, &cbr, &dec);
            continue;
        }
        if (!dec) continue;
        if (type == FTKey) gotKey = YES;
        if (!gotKey) continue;
        // Annex-B -> AVCC
        NSMutableData *avcc = [NSMutableData data];
        for (NSData *n in splitAnnexB(pl)) { uint32_t l = htonl((uint32_t)n.length); [avcc appendBytes:&l length:4]; [avcc appendData:n]; }
        CMBlockBufferRef bb = NULL;
        CMBlockBufferCreateWithMemoryBlock(NULL, NULL, avcc.length, NULL, NULL, 0, avcc.length, 0, &bb);
        CMBlockBufferReplaceDataBytes(avcc.bytes, bb, 0, avcc.length);
        CMSampleBufferRef sb = NULL; size_t sz = avcc.length;
        CMSampleTimingInfo ti = {kCMTimeInvalid, CMTimeMake([gPtses[i] longLongValue], 1000000), kCMTimeInvalid};
        CMSampleBufferCreateReady(NULL, bb, fd, 1, 1, &ti, 1, &sz, &sb);
        VTDecompressionSessionDecodeFrame(dec, sb, 0, NULL, NULL);
        CFRelease(sb); CFRelease(bb);
    }
    if (dec) { VTDecompressionSessionWaitForAsynchronousFrames(dec); VTDecompressionSessionInvalidate(dec); CFRelease(dec); }
    if (fd) CFRelease(fd);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *name = argc > 1 ? argv[1] : "bgra";
        gFmt = !strcmp(name, "srgb") ? MTLPixelFormatBGRA8Unorm_sRGB : !strcmp(name, "bgr10a2") ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
        printf("== drawable format: %s ==\n", name);
        const char *token = "0123456789abcdef0123456789abcdef0123";
        ftStart(token);
        gPayloads = [NSMutableArray array]; gTypes = [NSMutableArray array]; gPtses = [NSMutableArray array]; gDecoded = [NSMutableArray array];

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        gLayer = [CAMetalLayer layer];
        gLayer.device = dev; gLayer.pixelFormat = gFmt; gLayer.drawableSize = CGSizeMake(1280, 720);
        gLayer.framebufferOnly = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ render(); });
        usleep(300000);   // let the game "run" without a viewer first
        CHECK(gLayer.framebufferOnly == YES, "framebufferOnly untouched while nobody is connected");

        // bad token must be rejected
        int bad = connectClient();
        const char *badLine = "{\"token\":\"nope\"}\n"; send(bad, badLine, strlen(badLine), 0);
        char one; struct timeval tv = {.tv_sec = 2}; setsockopt(bad, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        CHECK(recv(bad, &one, 1, 0) <= 0, "wrong token gets no data");
        close(bad);

        int fd = connectClient();
        CHECK(fd >= 0, "connect to 19472");
        NSString *auth = [NSString stringWithFormat:@"{\"token\":\"%s\"}\n{\"fps\":60,\"bitrate\":3000000,\"maxWidth\":640}\n", token];
        send(fd, auth.UTF8String, auth.length, 0);
        readPackets(fd, 2.5);
        NSUInteger phase1 = gTypes.count;
        CHECK(gLayer.framebufferOnly == NO, "framebufferOnly switched to NO while streaming");

        // control: request a keyframe, then change size/fps
        NSUInteger beforeKeys = 0; for (NSNumber *t in gTypes) if (t.intValue == FTKey) beforeKeys++;
        const char *kf = "{\"keyframe\":true}\n"; send(fd, kf, strlen(kf), 0);
        readPackets(fd, 1.0);
        NSUInteger afterKeys = 0; for (NSNumber *t in gTypes) if (t.intValue == FTKey) afterKeys++;
        CHECK(afterKeys > beforeKeys, "keyframe request produced a keyframe (%lu -> %lu)", (unsigned long)beforeKeys, (unsigned long)afterKeys);
        const char *st = "{\"fps\":30,\"bitrate\":1000000,\"maxWidth\":320}\n"; send(fd, st, strlen(st), 0);
        readPackets(fd, 2.0);

        // pause: no more packets, framebufferOnly restored
        const char *off = "{\"active\":false}\n"; send(fd, off, strlen(off), 0);
        readPackets(fd, 0.6);   // drain what was already in flight
        NSUInteger n0 = gTypes.count;
        readPackets(fd, 0.8);
        CHECK(gTypes.count == n0, "no packets while inactive (%lu)", (unsigned long)(gTypes.count - n0));
        CHECK(gLayer.framebufferOnly == YES, "framebufferOnly restored after stop");
        const char *on = "{\"active\":true}\n"; send(fd, on, strlen(on), 0);
        readPackets(fd, 1.2);
        CHECK(gTypes.count > n0, "streaming resumes after active=true");
        close(fd);
        atomic_store(&gRenderStop, true);

        // ---- analyse
        NSUInteger cfg = 0, key = 0, delta = 0; BOOL monotonic = YES; uint64_t last = 0; BOOL nalOK = YES, firstIsConfig = [gTypes.firstObject intValue] == FTConfig;
        for (NSUInteger i = 0; i < gTypes.count; i++) {
            int t = [gTypes[i] intValue]; uint64_t p = [gPtses[i] unsignedLongLongValue];
            if (t == FTConfig) { cfg++; NSMutableSet *kinds = [NSMutableSet set]; for (NSData *n in splitAnnexB(gPayloads[i])) [kinds addObject:@(((const uint8_t *)n.bytes)[0] & 0x1f)];
                if (![kinds containsObject:@7] || ![kinds containsObject:@8]) nalOK = NO; continue; }
            if (p + 1000 < last && t != FTKey) monotonic = NO;
            last = p;
            int want = t == FTKey ? 5 : 1; BOOL found = NO;
            for (NSData *n in splitAnnexB(gPayloads[i])) { int nt = ((const uint8_t *)n.bytes)[0] & 0x1f; if (nt == want) found = YES; if (t == FTDelta && nt == 5) nalOK = NO; }
            if (!found) nalOK = NO;
            if (t == FTKey) key++; else if (t == FTDelta) delta++;
        }
        printf("packets: %lu total (config %lu, key %lu, delta %lu); first phase %lu\n", (unsigned long)gTypes.count, (unsigned long)cfg, (unsigned long)key, (unsigned long)delta, (unsigned long)phase1);
        CHECK(firstIsConfig, "first packet is a config packet");
        CHECK(cfg >= 1 && key >= 1 && delta >= 20, "has config, keyframes and delta frames");
        CHECK(nalOK, "config has SPS(7)+PPS(8); keyframes carry IDR(5); deltas carry non-IDR(1)");
        CHECK(monotonic, "pts non-decreasing");
        CHECK(phase1 > 60, "phase 1 (~2.5 s at 60 fps) delivered %lu packets", (unsigned long)phase1);

        decodeAll();
        BOOL r = NO, g = NO, b = NO, gr = NO, small = NO, wide = NO;
        for (NSArray *f in gDecoded) {
            int R = [f[2] intValue], G = [f[3] intValue], B = [f[4] intValue], W = [f[0] intValue];
            if (R > 200 && G < 70 && B < 70) r = YES;
            if (G > 200 && R < 70 && B < 70) g = YES;
            if (B > 200 && R < 70 && G < 70) b = YES;
            if (abs(R - 188) < 24 && abs(G - 188) < 24 && abs(B - 188) < 24) gr = YES;
            if (W == 640) wide = YES; if (W == 320) small = YES;
        }
        printf("decoded %lu frames\n", (unsigned long)gDecoded.count);
        CHECK(gDecoded.count > 40, "decoder produced frames");
        CHECK(r && g && b, "red, green and blue decode to the right channels (R=%d G=%d B=%d)", r, g, b);
        CHECK(gr, "mid grey decodes to ~188 (colour space / sRGB handling)");
        CHECK(wide && small, "maxWidth 640 then 320 applied live (saw 640:%d, 320:%d)", wide, small);
        printf(failures ? "RESULT: FAIL (%d)\n" : "RESULT: PASS\n", failures);
    }
    return failures ? 1 : 0;
}
