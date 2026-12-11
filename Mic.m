#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>

// Microphone passthrough (iPhone -> game, INSIDE the game). The phone's mic audio (16 kHz mono int16) arrives on a loopback port from
// host.py; the game's own audio-input paths get it instead of the Mac's microphone (silence when nothing arrives).
//
// SAFETY RULE (same as Gamepad.m): nothing in this file runs from the dylib constructor. The first {"op":"mic","on":true} request (main thread,
// after launch) starts the listener thread and installs the hooks, once, each wrapped in @try and skipped when the class / symbol is missing.
// Nothing is linked: AVFoundation / AudioToolbox are only used through the runtime (NSClassFromString, dlsym) and their headers.
//
// Hooked paths (op reply "hooks" lists the ones that were actually installed):
//   AVAudioNode.installTapOnBus:bufferSize:format:block:   on AVAudioInputNode only: the PCM buffer handed to the game's tap block is overwritten
//   AudioUnitRender                                        symbol rebinding (fishhook style) in the game's own images, input element 1 (RemoteIO /
//                                                          VoiceProcessingIO / HAL input): the AudioBufferList is overwritten after the real call
// Not hooked: AudioQueue input, AVCaptureSession audio, taps installed BEFORE the first "mic on" (the client enables the mic before the game
// starts listening, or the game re-installs its tap). Both limits are reported, not worked around.
//
// Wire format on the mic port: first line {"token":"..."}\n, then packets [u32 BE length][length bytes of int16 LE mono 16 kHz PCM].

static const double kMicRate = 16000;
static const size_t kRingSize = 1 << 15;   // samples (2 s)

static _Atomic uint64_t gMicWrite, gMicRead;
static float gMicRing[1 << 15];
static _Atomic bool gMicActive;            // the client wants the mic fed to the game
static _Atomic uint64_t gMicLastRx;        // CLOCK_UPTIME_RAW ns of the last packet
static _Atomic uint64_t gMicBytes, gMicRenderCalls, gMicRenderPatched, gMicTapPatched, gMicTapInstalls;
static double gMicFrac;                    // resampler position inside the next input sample (audio thread only)
static BOOL gMicHooksTried;
static NSMutableArray<NSString *> *gMicHookNames;
static BOOL gMicListening;

static uint64_t micNow(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// ---------------------------------------------------------------- ring + resampler (lock-free: one writer thread, one reader)
static void micPush(const int16_t *samples, size_t count) {
    uint64_t w = atomic_load(&gMicWrite), r = atomic_load(&gMicRead);
    if (w - r + count > kRingSize) return;   // full (nobody is reading): drop the new data
    for (size_t i = 0; i < count; i++) gMicRing[(w + i) & (kRingSize - 1)] = samples[i] / 32768.0f;
    atomic_store(&gMicWrite, w + count);
    atomic_store(&gMicLastRx, micNow());
}

// `frames` mono samples at `rate`: linear interpolation from the 16 kHz stream; zeros when the stream is silent / late. Returns whether real audio was written.
static BOOL micFill(float *dst, size_t frames, double rate) {
    memset(dst, 0, frames * sizeof(float));
    if (!atomic_load(&gMicActive) || rate < 8000 || rate > 192000) return NO;
    if (micNow() - atomic_load(&gMicLastRx) > 500000000ull) return NO;
    uint64_t r = atomic_load(&gMicRead), w = atomic_load(&gMicWrite);
    if (w - r > 2400) { r = w - 960; gMicFrac = 0; }   // more than 150 ms queued (reader was idle): keep only the newest 60 ms
    double step = kMicRate / rate, pos = gMicFrac;
    BOOL wrote = NO;
    for (size_t i = 0; i < frames; i++) {
        uint64_t index = r + (uint64_t)pos;
        if (index + 1 >= w) break;   // underrun: the rest stays silent
        double f = pos - floor(pos);
        dst[i] = (float)(gMicRing[index & (kRingSize - 1)] * (1 - f) + gMicRing[(index + 1) & (kRingSize - 1)] * f);
        pos += step;
        wrote = YES;
    }
    uint64_t used = (uint64_t)pos;
    atomic_store(&gMicRead, r + used);
    gMicFrac = pos - floor(pos);
    return wrote;
}

// ---------------------------------------------------------------- AVAudioEngine tap
static void micFillPCMBuffer(AVAudioPCMBuffer *buffer) {
    AVAudioFormat *format = buffer.format;
    AVAudioFrameCount frames = buffer.frameLength;
    if (!format || frames == 0 || frames > 16384) return;
    float tmp[16384];
    micFill(tmp, frames, format.sampleRate);
    AVAudioChannelCount channels = format.channelCount;
    float *const *floats = buffer.floatChannelData;
    if (floats) {
        BOOL interleaved = format.interleaved;
        for (AVAudioChannelCount c = 0; c < channels; c++) {
            if (interleaved) { for (AVAudioFrameCount i = 0; i < frames; i++) floats[0][i * channels + c] = tmp[i]; }
            else memcpy(floats[c], tmp, frames * sizeof(float));
        }
        return;
    }
    int16_t *const *ints = buffer.int16ChannelData;
    if (ints) {
        BOOL interleaved = format.interleaved;
        for (AVAudioChannelCount c = 0; c < channels; c++)
            for (AVAudioFrameCount i = 0; i < frames; i++) {
                float v = tmp[i] * 32767.0f; v = v > 32767 ? 32767 : (v < -32768 ? -32768 : v);
                ints[interleaved ? 0 : c][interleaved ? i * channels + c : i] = (int16_t)v;
            }
    }
}

static BOOL micHookTap(void) {
    @try {
        Class node = NSClassFromString(@"AVAudioNode"), input = NSClassFromString(@"AVAudioInputNode");
        SEL sel = NSSelectorFromString(@"installTapOnBus:bufferSize:format:block:");
        Method m = node ? class_getInstanceMethod(node, sel) : NULL;
        if (!m || !input) return NO;
        IMP original = method_getImplementation(m);
        IMP replacement = imp_implementationWithBlock(^(id self, NSUInteger bus, uint32_t size, id format, void (^block)(id, id)) {
            void (^use)(id, id) = block;
            @try {
                if (block && [self isKindOfClass:input]) {
                    atomic_fetch_add(&gMicTapInstalls, 1);
                    use = ^(id buffer, id when) {
                        if (atomic_load(&gMicActive)) { @try { micFillPCMBuffer(buffer); atomic_fetch_add(&gMicTapPatched, 1); } @catch (NSException *e) {} }
                        block(buffer, when);
                    };
                }
            } @catch (NSException *e) { use = block; }
            ((void (*)(id, SEL, NSUInteger, uint32_t, id, id))original)(self, sel, bus, size, format, use);
        });
        if (!replacement) return NO;
        if (!class_addMethod(node, sel, replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// ---------------------------------------------------------------- AudioUnitRender (symbol rebinding in the game's images)
typedef OSStatus (*RenderFn)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
typedef OSStatus (*GetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
static RenderFn gRealRender;
static GetPropFn gGetProp;
static struct { AudioUnit unit; AudioStreamBasicDescription asbd; BOOL ok; } gFormats[8];
static int gFormatCount;

static BOOL micUnitFormat(AudioUnit unit, AudioStreamBasicDescription *out) {
    for (int i = 0; i < gFormatCount; i++) if (gFormats[i].unit == unit) { *out = gFormats[i].asbd; return gFormats[i].ok; }
    AudioStreamBasicDescription asbd = {0};
    UInt32 size = sizeof(asbd);
    BOOL ok = gGetProp && gGetProp(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, &size) == noErr && asbd.mChannelsPerFrame > 0;
    if (gFormatCount < 8) { gFormats[gFormatCount].unit = unit; gFormats[gFormatCount].asbd = asbd; gFormats[gFormatCount].ok = ok; gFormatCount++; }
    *out = asbd;
    return ok;
}

static void micOverwrite(AudioUnit unit, UInt32 frames, AudioBufferList *io) {
    if (!io || frames == 0 || frames > 8192 || io->mNumberBuffers == 0) return;
    AudioStreamBasicDescription f;
    BOOL known = micUnitFormat(unit, &f);
    double rate = known && f.mSampleRate > 0 ? f.mSampleRate : 48000;
    BOOL planar = known ? (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 : io->mNumberBuffers > 1;
    UInt32 channels = known ? f.mChannelsPerFrame : (planar ? io->mNumberBuffers : io->mBuffers[0].mNumberChannels);
    BOOL isFloat = known ? (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 : (io->mBuffers[0].mDataByteSize / frames / (planar ? 1 : channels) == 4);
    UInt32 bits = known && f.mBitsPerChannel ? f.mBitsPerChannel : (isFloat ? 32 : 16);
    if (channels == 0 || channels > 8 || (isFloat && bits != 32) || (!isFloat && bits != 16)) return;
    float tmp[8192];
    micFill(tmp, frames, rate);
    for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
        AudioBuffer *buf = &io->mBuffers[b];
        if (!buf->mData) continue;
        UInt32 per = planar ? 1 : channels;
        if (buf->mDataByteSize < frames * per * (bits / 8)) continue;
        for (UInt32 i = 0; i < frames; i++)
            for (UInt32 c = 0; c < per; c++) {
                if (isFloat) ((float *)buf->mData)[i * per + c] = tmp[i];
                else { float v = tmp[i] * 32767.0f; ((int16_t *)buf->mData)[i * per + c] = (int16_t)(v > 32767 ? 32767 : (v < -32768 ? -32768 : v)); }
            }
    }
}

static OSStatus micRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    OSStatus status = gRealRender(unit, flags, ts, bus, frames, io);
    if (status == noErr && bus == 1 && atomic_load(&gMicActive)) {
        atomic_fetch_add(&gMicRenderCalls, 1);
        @try { micOverwrite(unit, frames, io); atomic_fetch_add(&gMicRenderPatched, 1); } @catch (NSException *e) {}
    }
    return status;
}

// ---- shared symbol rebinding (fishhook style) for the game's own images. Mic.m and AudioTap.m register the symbols they want replaced; one
// dyld add-image callback applies the whole table to every image (existing ones when it is registered, later ones as they load). A symbol
// registered after that walks the already-loaded images itself. Idempotent: a slot that already holds the replacement is left alone.
#define PT_MAX_REBINDS 8
static struct { const char *name; void *replacement; _Atomic int count; } gRebinds[PT_MAX_REBINDS];
static _Atomic int gRebindCount;
static BOOL gRebindRegistered;
static pthread_mutex_t gRebindLock = PTHREAD_MUTEX_INITIALIZER;

static void ptRebindImage(const struct mach_header *header, intptr_t slide) {
    @try {
        int tableSize = atomic_load(&gRebindCount);
        if (!header || header->magic != MH_MAGIC_64 || tableSize == 0) return;
        Dl_info info;
        if (dladdr(header, &info) && info.dli_fname) {
            const char *path = info.dli_fname;
            if (!strncmp(path, "/System/", 8) || !strncmp(path, "/usr/", 5) || !strncmp(path, "/Library/Apple", 14) || strstr(path, "TouchBridge")) return;   // system images / ourselves
        }
        const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
        const struct load_command *lc = (const void *)(mh + 1);
        const struct symtab_command *symtab = NULL;
        const struct dysymtab_command *dysymtab = NULL;
        const struct segment_command_64 *linkedit = NULL;
        for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
            if (lc->cmd == LC_SYMTAB) symtab = (const void *)lc;
            else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const void *)lc;
            else if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, SEG_LINKEDIT)) linkedit = (const void *)lc;
        }
        if (!symtab || !dysymtab || !linkedit || !dysymtab->nindirectsyms) return;
        uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
        const struct nlist_64 *syms = (const void *)(base + symtab->symoff);
        const char *strings = (const char *)(base + symtab->stroff);
        const uint32_t *indirect = (const void *)(base + dysymtab->indirectsymoff);
        lc = (const void *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
            if (lc->cmd != LC_SEGMENT_64) continue;
            const struct segment_command_64 *seg = (const void *)lc;
            if (strcmp(seg->segname, "__DATA") && strcmp(seg->segname, "__DATA_CONST")) continue;
            const struct section_64 *sec = (const void *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++, sec++) {
                uint32_t type = sec->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                void **slots = (void **)((uintptr_t)slide + sec->addr);
                size_t count = sec->size / sizeof(void *);
                for (size_t k = 0; k < count; k++) {
                    uint32_t symIndex = indirect[sec->reserved1 + k];
                    if (symIndex == INDIRECT_SYMBOL_ABS || symIndex == INDIRECT_SYMBOL_LOCAL || symIndex == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
                    const char *name = strings + syms[symIndex].n_un.n_strx;
                    for (int j = 0; j < tableSize; j++) {
                        if (strcmp(name, gRebinds[j].name) != 0 || slots[k] == gRebinds[j].replacement) continue;
                        uintptr_t page = (uintptr_t)&slots[k] & ~(uintptr_t)(vm_page_size - 1);
                        BOOL isConst = !strcmp(seg->segname, "__DATA_CONST");
                        if (isConst && vm_protect(mach_task_self(), page, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) continue;
                        slots[k] = gRebinds[j].replacement;
                        if (isConst) vm_protect(mach_task_self(), page, vm_page_size, 0, VM_PROT_READ);
                        atomic_fetch_add(&gRebinds[j].count, 1);
                    }
                }
            }
        }
    } @catch (NSException *e) {}
}

// Registers `name` (with its leading underscore) -> `replacement` and applies it. Returns the table index (for ptRebindCount) or -1 when full.
int ptRebindSymbol(const char *name, void *replacement) {
    pthread_mutex_lock(&gRebindLock);
    int index = atomic_load(&gRebindCount);
    if (index >= PT_MAX_REBINDS) { pthread_mutex_unlock(&gRebindLock); return -1; }
    gRebinds[index].name = name;
    gRebinds[index].replacement = replacement;
    atomic_store(&gRebindCount, index + 1);
    if (!gRebindRegistered) {
        gRebindRegistered = YES;
        _dyld_register_func_for_add_image(ptRebindImage);   // existing images now, images loaded later when they arrive
    } else {
        for (uint32_t i = 0; i < _dyld_image_count(); i++) ptRebindImage(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
    }
    pthread_mutex_unlock(&gRebindLock);
    return index;
}

int ptRebindCount(int index) { return index >= 0 && index < PT_MAX_REBINDS ? atomic_load(&gRebinds[index].count) : 0; }

static int gMicRebindIndex = -1;

static BOOL micHookAudioUnit(void) {
    gRealRender = (RenderFn)dlsym(RTLD_DEFAULT, "AudioUnitRender");
    gGetProp = (GetPropFn)dlsym(RTLD_DEFAULT, "AudioUnitGetProperty");
    if (!gRealRender || !gGetProp) return NO;   // the game does not use AudioToolbox units
    gMicRebindIndex = ptRebindSymbol("_AudioUnitRender", (void *)micRender);
    return gMicRebindIndex >= 0;
}

// ---------------------------------------------------------------- loopback listener (started by the first "mic on")
static void micListener(void) {
    int port = 19474;   // PLAYTOUCH_MIC_PORT lets tests use a private port
    const char *override = getenv("PLAYTOUCH_MIC_PORT");
    if (override && atoi(override) >= 1024 && atoi(override) <= 65535) port = atoi(override);
    const char *secret = getenv("PLAYTOUCH_TOKEN");
    if (!secret || strlen(secret) < 32) return;
    int yes = 1;
    struct sockaddr_in addr = {.sin_len = sizeof(addr), .sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    int server = socket(AF_INET, SOCK_STREAM, 0);
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (server < 0 || bind(server, (void *)&addr, sizeof(addr)) || listen(server, 2)) { if (server >= 0) close(server); gMicListening = NO; return; }
    for (;;) {
        int client = accept(server, NULL, NULL);
        if (client < 0) { if (errno == EINTR || errno == ECONNABORTED) continue; break; }
        struct timeval timeout = {.tv_sec = 5};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        char line[300]; size_t used = 0; BOOL ok = NO;
        while (used < sizeof(line) - 1) {
            char c; if (recv(client, &c, 1, 0) != 1) break;
            if (c == '\n') { line[used] = 0; ok = YES; break; }
            line[used++] = c;
        }
        if (ok) {
            id json = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:used] options:0 error:nil];
            ok = [json isKindOfClass:NSDictionary.class] && [json[@"token"] isKindOfClass:NSString.class] && strcmp([json[@"token"] UTF8String], secret) == 0;
        }
        while (ok) {
            uint8_t header[4];
            size_t got = 0;
            while (got < 4) { ssize_t n = recv(client, header + got, 4 - got, 0); if (n <= 0) { ok = NO; break; } got += n; }
            if (!ok) break;
            uint32_t length = ((uint32_t)header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
            if (length == 0 || length > 8192 || (length & 1)) break;
            int16_t samples[4096];
            got = 0;
            while (got < length) { ssize_t n = recv(client, (char *)samples + got, length - got, 0); if (n <= 0) { ok = NO; break; } got += n; }
            if (!ok) break;
            for (size_t i = 0; i < length / 2; i++) samples[i] = (int16_t)OSSwapLittleToHostInt16((uint16_t)samples[i]);
            micPush(samples, length / 2);
            atomic_fetch_add(&gMicBytes, length);
        }
        close(client);
    }
    close(server);
    gMicListening = NO;
}

// {"op":"mic","on":true|false}. "on" arms the hooks (first time only) and the listener; "off" makes the game hear silence again.
// {"op":"mic","read":N}: diagnostics - pulls N frames at 48 kHz through the same resampler and reports their RMS (what a game's input callback would get).
NSDictionary *ptMicHandle(NSDictionary *req) {
    id on = req[@"on"];
    if (![on isKindOfClass:NSNumber.class]) {
        if ([req[@"read"] isKindOfClass:NSNumber.class]) {
            NSInteger n = MAX(1, MIN(8192, [req[@"read"] integerValue]));
            float tmp[8192];
            BOOL real = micFill(tmp, n, 48000);
            double sum = 0; for (NSInteger i = 0; i < n; i++) sum += tmp[i] * tmp[i];
            return @{@"ok": @YES, @"rms": @(sqrt(sum / n)), @"real": @(real)};
        }
        return @{@"error": @"Invalid mic request"};
    }
    if (![on boolValue]) {
        atomic_store(&gMicActive, false);
        return @{@"ok": @YES, @"active": @NO};
    }
    if (!UIApplication.sharedApplication) return @{@"error": @"Game not ready"};
    @try {
        if (!gMicHooksTried) {
            gMicHooksTried = YES;
            gMicHookNames = [NSMutableArray array];
            if (micHookTap()) [gMicHookNames addObject:@"AVAudioNode.installTap"];
            if (micHookAudioUnit()) [gMicHookNames addObject:@"AudioUnitRender"];
        }
        if (!gMicListening) {
            gMicListening = YES;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ micListener(); });
        }
        atomic_store(&gMicActive, true);
    } @catch (NSException *e) {
        return @{@"error": @"Microphone hooks failed"};
    }
    return @{@"ok": @YES, @"active": @YES, @"hooks": gMicHookNames ?: @[]};
}

// Extra reply fields (empty until a client has enabled the mic).
NSDictionary *ptMicInfo(void) {
    if (!gMicHooksTried) return @{};
    return @{@"mic": @{@"active": @(atomic_load(&gMicActive)), @"hooks": gMicHookNames ?: @[], @"rxBytes": @(atomic_load(&gMicBytes)),
                       @"tapInstalls": @(atomic_load(&gMicTapInstalls)), @"tapPatched": @(atomic_load(&gMicTapPatched)),
                       @"renderCalls": @(atomic_load(&gMicRenderCalls)), @"renderPatched": @(atomic_load(&gMicRenderPatched)),
                       @"rebound": @(ptRebindCount(gMicRebindIndex))}};
}
