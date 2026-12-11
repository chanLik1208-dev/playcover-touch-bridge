#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>

// Game audio -> iPhone, captured INSIDE the game (no ScreenCaptureKit, so no Screen Recording permission). The game's own audio output is copied
// after it has rendered, encoded in-process to AAC-ELD (48 kHz stereo, 128 kbit/s; AAC-LC if ELD is missing) and served on the loopback audio port
// (PLAYTOUCH_AUDIO_PORT, default 19473) with the same token handshake and the same packets as Audio.swift, so host.py / the clients need no protocol change.
//
// SAFETY RULE (same as Gamepad.m / Mic.m): nothing in this file runs from the dylib constructor. ptAudioEarlyInstall() is called from the main-queue block
// TouchBridge.m already schedules right after launch; it only installs the cheap hooks below, and the tap stays DORMANT (callbacks pass straight through, no
// copy, no thread, no socket, no encoder) until the first {"op":"audio","on":true}. Everything is wrapped in @try and done once; AudioToolbox is used through
// dlsym only (nothing is linked), AVFoundation through the runtime.
//
// Capture paths (info "source" lists the ones that actually delivered audio):
//   AudioUnit:<RemoteIO|DefaultOutput|VoiceProcessingIO|...>  AudioUnitSetProperty / AudioOutputUnitStart are rebound in the game's own images (shared rebinder in
//        Mic.m). When the game sets kAudioUnitProperty_SetRenderCallback on an OUTPUT unit (input scope, element 0) the callback is replaced by a wrapper that
//        calls the game's callback and then copies the rendered ioData (float32 / int16 / int32, interleaved or not, mono or stereo, any rate -> 48 kHz stereo).
//        Callbacks set before the hook existed are wrapped when the unit is started (the callback is read back with AudioUnitGetProperty), best effort.
//        This is the path Unity / FMOD use.
//   AVAudioEngine  -[AVAudioEngine startAndReturnError:] is hooked to remember the game's engines; once audio is on, a tap goes on the node that feeds the
//        engine's output node (never a new mixer: the game's graph is not changed). A tap the game installs on that node later replaces ours.
// Not covered: AudioQueue output, OpenAL (these usually sit on a RemoteIO / engine that IS covered), units whose callback was set before the hook AND are
// never restarted.
//
// Timeline: one source ring per unit / engine (lock-free, one producer = the audio thread, one consumer = the worker thread); the worker sums the rings and
// pushes the mix to the encoder with pts = playout time on CLOCK_UPTIME_RAW (AudioTimeStamp host time, the clock of FrameTap's ftNow()).
//
// Packets: [u32 BE length][u8 type][u64 BE pts][payload]; type 0 config (JSON, pts 0), type 1 audio: [u8 n]{[u16 BE size][AAC frame]} x n (n = 2).

extern int ptRebindSymbol(const char *name, void *replacement);   // Mic.m
extern int ptRebindCount(int index);

enum { kMaxSrc = 8, kRingFrames = 1 << 15, kMaxBlock = 8192, kMixFrames = 2048 };

typedef struct PTSrc {
    _Atomic int used;
    int kind;                       // 1 = AudioUnit render callback, 2 = AVAudioEngine tap
    void *key;                      // the AudioUnit / the engine
    OSType subtype;
    AURenderCallback orig;
    void *origRef;
    AudioStreamBasicDescription fmt;
    BOOL haveFmt, fmtQueried;
    double t, rate;                 // resampler state (audio thread only)
    float prev[2];
    _Atomic uint64_t w, r;          // ring positions, in frames
    _Atomic uint64_t tailNs;        // playout time (CLOCK_UPTIME_RAW) of the END of the data written
    _Atomic uint64_t lastNs;        // when the producer last wrote
    _Atomic uint64_t blocks, framesIn, drops;
} PTSrc;

static PTSrc gSrc[kMaxSrc];
static float gRing[kMaxSrc][kRingFrames * 2];     // interleaved stereo 48 kHz (BSS: untouched pages cost nothing until a source captures)
static os_unfair_lock gSlotLock = OS_UNFAIR_LOCK_INIT;

static _Atomic bool gActive;
static _Atomic uint64_t gPassThrough, gLateWraps, gPackets, gBytes;
static BOOL gHooksInstalled, gEverOn, gStarted;
static NSMutableArray<NSString *> *gHookNames;
static int gSetRebind = -1, gStartRebind = -1;
static _Atomic bool gClientConnected;
static NSString *gCodec = @"";
static NSString *gLastError = @"";

static struct {
    OSStatus (*setProp)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
    OSStatus (*getProp)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
    OSStatus (*start)(AudioUnit);
    AudioComponent (*getComponent)(AudioComponentInstance);
    OSStatus (*getDescription)(AudioComponent, AudioComponentDescription *);
} AU;

static uint64_t atNow(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static uint64_t atHostToNs(uint64_t host) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return host * tb.numer / tb.denom;
}

static NSString *atSubtypeName(OSType t) {
    switch (t) {
        case 'rioc': return @"RemoteIO";
        case 'def ': return @"DefaultOutput";
        case 'vpio': return @"VoiceProcessingIO";
        case 'ahal': return @"HALOutput";
        case 'sys ': return @"SystemOutput";
        default: {
            char c[5] = {(char)(t >> 24), (char)(t >> 16), (char)(t >> 8), (char)t, 0};
            for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) c[i] = '?';
            return [NSString stringWithUTF8String:c];
        }
    }
}

static NSString *atSourceName(const PTSrc *s) {
    return s->kind == 2 ? @"AVAudioEngine" : [@"AudioUnit:" stringByAppendingString:atSubtypeName(s->subtype)];
}

// ---------------------------------------------------------------- source slots
static PTSrc *atSlot(void *key, int kind, BOOL create) {
    PTSrc *found = NULL;
    os_unfair_lock_lock(&gSlotLock);
    for (int i = 0; i < kMaxSrc && !found; i++) if (atomic_load(&gSrc[i].used) && gSrc[i].kind == kind && gSrc[i].key == key) found = &gSrc[i];
    for (int i = 0; i < kMaxSrc && !found && create; i++) {
        if (atomic_load(&gSrc[i].used)) continue;
        PTSrc *s = &gSrc[i];
        s->kind = kind; s->key = key; s->subtype = 0; s->orig = NULL; s->origRef = NULL;
        memset(&s->fmt, 0, sizeof(s->fmt));
        s->haveFmt = s->fmtQueried = NO; s->t = 0; s->rate = 0; s->prev[0] = s->prev[1] = 0;
        atomic_store(&s->w, 0); atomic_store(&s->r, 0); atomic_store(&s->tailNs, 0); atomic_store(&s->lastNs, 0);
        atomic_store(&s->blocks, 0); atomic_store(&s->framesIn, 0); atomic_store(&s->drops, 0);
        atomic_store(&s->used, 1);
        found = s;
    }
    os_unfair_lock_unlock(&gSlotLock);
    return found;
}

static void atFree(PTSrc *s) {
    os_unfair_lock_lock(&gSlotLock);
    atomic_store(&s->used, 0);
    os_unfair_lock_unlock(&gSlotLock);
}

// ---------------------------------------------------------------- capture (audio thread): any PCM -> 48 kHz stereo float -> source ring
static void atCapture(PTSrc *s, const AudioBufferList *io, UInt32 frames, BOOL silent, uint64_t startNs) {
    if (!io || io->mNumberBuffers == 0 || frames == 0 || frames > kMaxBlock) return;
    AudioStreamBasicDescription f = s->fmt;
    BOOL known = s->haveFmt && f.mFormatID == kAudioFormatLinearPCM && f.mChannelsPerFrame > 0 && f.mSampleRate >= 8000 && f.mSampleRate <= 192000;
    if (!known && s->kind == 1 && !s->fmtQueried && AU.getProp) {   // the game never set a format: ask the unit once what it takes
        s->fmtQueried = YES;
        AudioStreamBasicDescription q = {0};
        UInt32 size = sizeof(q);
        if (AU.getProp((AudioUnit)s->key, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &q, &size) == noErr && q.mFormatID == kAudioFormatLinearPCM && q.mChannelsPerFrame > 0) {
            s->fmt = q; s->haveFmt = YES; f = q; known = q.mSampleRate >= 8000 && q.mSampleRate <= 192000;
        }
    }
    double rate = known ? f.mSampleRate : 48000;
    float tmp[kMaxBlock * 2];   // interleaved stereo at the source rate
    if (silent) {
        memset(tmp, 0, (size_t)frames * 2 * sizeof(float));
    } else {
        BOOL planar = known ? (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 : io->mNumberBuffers > 1;
        UInt32 channels = known ? f.mChannelsPerFrame : (planar ? io->mNumberBuffers : io->mBuffers[0].mNumberChannels);
        if (channels == 0 || channels > 16) return;
        BOOL isFloat = known ? (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 : (io->mBuffers[0].mDataByteSize / frames / (planar ? 1 : channels)) == 4;
        UInt32 bits = known && f.mBitsPerChannel ? f.mBitsPerChannel : (isFloat ? 32 : 16);
        if ((isFloat && bits != 32) || (!isFloat && bits != 16 && bits != 32)) return;
        float scale32 = known && ((f.mFormatFlags >> kLinearPCMFormatFlagsSampleFractionShift) & 0x3F) == 24 ? 1.0f / 16777216.0f : 1.0f / 2147483648.0f;
        UInt32 bytes = bits / 8;
        const char *a, *b; size_t stride;
        if (planar) {
            const AudioBuffer *c0 = &io->mBuffers[0], *c1 = &io->mBuffers[io->mNumberBuffers > 1 ? 1 : 0];
            if (!c0->mData || !c1->mData || c0->mDataByteSize < frames * bytes || c1->mDataByteSize < frames * bytes) return;
            a = c0->mData; b = c1->mData; stride = 1;
        } else {
            const AudioBuffer *c0 = &io->mBuffers[0];
            if (!c0->mData || c0->mDataByteSize < frames * channels * bytes) return;
            a = c0->mData; b = channels > 1 ? a + bytes : a; stride = channels;
        }
        for (UInt32 i = 0; i < frames; i++) {
            float l, r;
            if (isFloat) { l = ((const float *)a)[i * stride]; r = ((const float *)b)[i * stride]; }
            else if (bits == 16) { l = ((const int16_t *)a)[i * stride] * (1.0f / 32768.0f); r = ((const int16_t *)b)[i * stride] * (1.0f / 32768.0f); }
            else { l = ((const int32_t *)a)[i * stride] * scale32; r = ((const int32_t *)b)[i * stride] * scale32; }
            tmp[i * 2] = l == l ? l : 0; tmp[i * 2 + 1] = r == r ? r : 0;
        }
    }
    uint64_t w = atomic_load(&s->w), r = atomic_load(&s->r);
    size_t room = (size_t)(frames * 48000.0 / rate) + 4;
    if (w - r + room > kRingFrames) { atomic_fetch_add(&s->drops, 1); return; }   // nobody is reading: drop this block, keep what is queued
    float *ring = gRing[s - gSrc];
    size_t out = 0;
    if (rate == 48000) {
        for (UInt32 i = 0; i < frames; i++, out++) { size_t p = ((w + out) & (kRingFrames - 1)) * 2; ring[p] = tmp[i * 2]; ring[p + 1] = tmp[i * 2 + 1]; }
        s->t = 0; s->rate = rate;
    } else {
        if (rate != s->rate) { s->t = 0; s->rate = rate; s->prev[0] = tmp[0]; s->prev[1] = tmp[1]; }
        double step = rate / 48000.0, t = s->t;
        while (t < (double)frames - 1) {   // linear interpolation; y[-1] is the last sample of the previous block
            long i0 = (long)floor(t);
            double fr = t - (double)i0;
            float a0 = i0 < 0 ? s->prev[0] : tmp[i0 * 2], a1 = i0 < 0 ? s->prev[1] : tmp[i0 * 2 + 1], b0 = tmp[(i0 + 1) * 2], b1 = tmp[(i0 + 1) * 2 + 1];
            size_t p = ((w + out) & (kRingFrames - 1)) * 2;
            ring[p] = (float)(a0 * (1 - fr) + b0 * fr); ring[p + 1] = (float)(a1 * (1 - fr) + b1 * fr);
            out++; t += step;
        }
        s->t = t - frames; s->prev[0] = tmp[(frames - 1) * 2]; s->prev[1] = tmp[(frames - 1) * 2 + 1];
    }
    atomic_store(&s->tailNs, startNs + (uint64_t)(out * 1e9 / 48000));
    atomic_store(&s->lastNs, atNow());
    atomic_fetch_add(&s->blocks, 1);
    atomic_fetch_add(&s->framesIn, frames);
    atomic_store(&s->w, w + out);
}

// ---------------------------------------------------------------- AudioUnit hooks
static OSStatus atTapRender(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    PTSrc *s = ref;
    OSStatus status = s->orig(s->origRef, flags, ts, bus, frames, io);
    if (!atomic_load(&gActive)) { atomic_fetch_add(&gPassThrough, 1); return status; }
    if (status == noErr) {
        @try {
            uint64_t start = ts && (ts->mFlags & kAudioTimeStampHostTimeValid) && ts->mHostTime ? atHostToNs(ts->mHostTime) : atNow();
            uint64_t now = atNow();
            if (start + 2000000000ull < now || start > now + 2000000000ull) start = now;   // not on our clock: use the time of the call
            atCapture(s, io, frames, flags && (*flags & kAudioUnitRenderAction_OutputIsSilence), start);
        } @catch (NSException *e) {}
    }
    return status;
}

static BOOL atIsOutputUnit(AudioUnit unit, OSType *subtype) {
    if (!AU.getComponent || !AU.getDescription) return NO;
    AudioComponent component = AU.getComponent(unit);
    AudioComponentDescription d;
    if (!component || AU.getDescription(component, &d) != noErr) return NO;
    if (subtype) *subtype = d.componentSubType;
    return d.componentType == kAudioUnitType_Output && d.componentSubType != kAudioUnitSubType_GenericOutput;   // GenericOutput is offline rendering, not playback
}

// The game's callback -> our wrapper (filled into `out`). NO = leave the property alone.
static BOOL atWrap(AudioUnit unit, const AURenderCallbackStruct *in, AURenderCallbackStruct *out) {
    @try {
        OSType subtype = 0;
        if (!atIsOutputUnit(unit, &subtype)) return NO;
        PTSrc *s = atSlot(unit, 1, in->inputProc != NULL);
        if (!in->inputProc) { if (s) { s->orig = NULL; atFree(s); } return NO; }
        if (!s || in->inputProc == atTapRender) return NO;
        s->subtype = subtype; s->origRef = in->inputProcRefCon; s->orig = in->inputProc;
        out->inputProc = atTapRender; out->inputProcRefCon = s;
        return YES;
    } @catch (NSException *e) { return NO; }
}

static OSStatus atSetProp(AudioUnit unit, AudioUnitPropertyID pid, AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size) {
    if (data && element == 0) {
        if (pid == kAudioUnitProperty_SetRenderCallback && scope == kAudioUnitScope_Input && size == sizeof(AURenderCallbackStruct)) {
            AURenderCallbackStruct wrapped;
            if (atWrap(unit, (const AURenderCallbackStruct *)data, &wrapped)) return AU.setProp(unit, pid, scope, element, &wrapped, size);
        } else if (pid == kAudioUnitProperty_StreamFormat && (scope == kAudioUnitScope_Input || scope == kAudioUnitScope_Global) && size == sizeof(AudioStreamBasicDescription)) {
            OSStatus status = AU.setProp(unit, pid, scope, element, data, size);
            if (status == noErr) {
                @try {
                    OSType subtype = 0;
                    if (atIsOutputUnit(unit, &subtype)) {
                        PTSrc *s = atSlot(unit, 1, YES);
                        if (s) { s->subtype = subtype; s->fmt = *(const AudioStreamBasicDescription *)data; s->haveFmt = YES; }
                    }
                } @catch (NSException *e) {}
            }
            return status;
        }
    }
    return AU.setProp(unit, pid, scope, element, data, size);
}

static OSStatus atStart(AudioUnit unit) {
    @try {   // a callback set before our hook existed: read it back and wrap it now (before the unit runs)
        PTSrc *known = atSlot(unit, 1, NO);
        if ((!known || !known->orig) && AU.getProp && atIsOutputUnit(unit, NULL)) {
            AURenderCallbackStruct cb = {0};
            UInt32 size = sizeof(cb);
            if (AU.getProp(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, &size) == noErr && cb.inputProc && cb.inputProc != atTapRender) {
                AURenderCallbackStruct wrapped;
                if (atWrap(unit, &cb, &wrapped)) {
                    if (AU.setProp(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &wrapped, sizeof(wrapped)) == noErr) atomic_fetch_add(&gLateWraps, 1);
                    else { PTSrc *s = atSlot(unit, 1, NO); if (s) { s->orig = NULL; atFree(s); } }
                }
            }
        }
    } @catch (NSException *e) {}
    return AU.start(unit);
}

// ---------------------------------------------------------------- AVAudioEngine
static NSHashTable *gEngines;                     // weak: engines the game started
static NSMutableArray *gTaps;                     // @{engine, node, slot}: taps we installed
static BOOL gEngineHooked, gTapGuardHooked, gInstallingOwnTap;

static void atEngineAttach(AVAudioEngine *engine) {
    @try {
        if (!atomic_load(&gActive) || !engine.running) return;
        for (NSDictionary *t in gTaps) if (t[@"engine"] == engine) return;
        AVAudioNode *source = [engine inputConnectionPointForNode:engine.outputNode inputBus:0].node;
        if (!source) return;   // nothing connected to the output (yet): the next start tries again
        PTSrc *slot = atSlot((__bridge void *)engine, 2, YES);
        if (!slot) return;
        slot->subtype = 0;
        gInstallingOwnTap = YES;
        @try {
            [source installTapOnBus:0 bufferSize:1024 format:nil block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                if (!atomic_load(&gActive)) return;
                @try {
                    const AudioStreamBasicDescription *d = buffer.format.streamDescription;
                    if (d) { slot->fmt = *d; slot->haveFmt = YES; }
                    uint64_t now = atNow(), start = when.isHostTimeValid ? atHostToNs(when.hostTime) : now;
                    if (start + 2000000000ull < now || start > now + 2000000000ull) start = now;
                    atCapture(slot, buffer.audioBufferList, buffer.frameLength, NO, start);
                } @catch (NSException *e) {}
            }];
            [gTaps addObject:@{@"engine": engine, @"node": source, @"slot": [NSValue valueWithPointer:slot]}];
        } @catch (NSException *e) {   // the game already has a tap on that node
            atFree(slot);
        }
        gInstallingOwnTap = NO;
    } @catch (NSException *e) { gInstallingOwnTap = NO; }
}

static void atEngineDetachAll(void) {
    for (NSDictionary *t in gTaps) {
        @try { [(AVAudioNode *)t[@"node"] removeTapOnBus:0]; } @catch (NSException *e) {}
        PTSrc *slot = [t[@"slot"] pointerValue];
        if (slot) atFree(slot);
    }
    [gTaps removeAllObjects];
}

static void atEngineAttachAll(void) {
    for (AVAudioEngine *engine in gEngines.allObjects) atEngineAttach(engine);
}

static BOOL atHookEngine(void) {
    if (gEngineHooked) return YES;
    @try {
        Class cls = NSClassFromString(@"AVAudioEngine");
        SEL sel = NSSelectorFromString(@"startAndReturnError:");
        Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (!m) return NO;
        gEngines = [NSHashTable weakObjectsHashTable];
        gTaps = [NSMutableArray array];
        IMP original = method_getImplementation(m);
        IMP replacement = imp_implementationWithBlock(^BOOL(id self, NSError **error) {
            BOOL ok = ((BOOL (*)(id, SEL, NSError **))original)(self, sel, error);
            if (ok) {
                __weak id weak = self;
                dispatch_async(dispatch_get_main_queue(), ^{
                    id engine = weak;
                    if (!engine) return;
                    @try { [gEngines addObject:engine]; if (atomic_load(&gActive)) atEngineAttach(engine); } @catch (NSException *e) {}
                });
            }
            return ok;
        });
        if (!replacement) return NO;
        if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
        gEngineHooked = YES;
        return YES;
    } @catch (NSException *e) { return NO; }
}

// When the game installs its own tap on a node we tapped: remove ours first (a second tap on one bus raises inside the game).
static void atHookTapGuard(void) {
    if (gTapGuardHooked) return;
    @try {
        Class node = NSClassFromString(@"AVAudioNode");
        SEL sel = NSSelectorFromString(@"installTapOnBus:bufferSize:format:block:");
        Method m = node ? class_getInstanceMethod(node, sel) : NULL;
        if (!m) return;
        IMP original = method_getImplementation(m);
        IMP replacement = imp_implementationWithBlock(^(id self, NSUInteger bus, uint32_t size, id format, id block) {
            @try {
                if (!gInstallingOwnTap && bus == 0) {
                    for (NSDictionary *t in [gTaps copy]) {
                        if (t[@"node"] != self) continue;
                        @try { [(AVAudioNode *)self removeTapOnBus:0]; } @catch (NSException *e) {}
                        PTSrc *slot = [t[@"slot"] pointerValue];
                        if (slot) atFree(slot);
                        [gTaps removeObject:t];
                    }
                }
            } @catch (NSException *e) {}
            ((void (*)(id, SEL, NSUInteger, uint32_t, id, id))original)(self, sel, bus, size, format, block);
        });
        if (!replacement) return;
        if (!class_addMethod(node, sel, replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
        gTapGuardHooked = YES;
    } @catch (NSException *e) {}
}

// ---------------------------------------------------------------- encoder (AudioConverter, AAC-ELD 48 kHz stereo 128 kbit/s)
static struct {
    OSStatus (*create)(const AudioStreamBasicDescription *, const AudioStreamBasicDescription *, AudioConverterRef *);
    OSStatus (*setProp)(AudioConverterRef, AudioConverterPropertyID, UInt32, const void *);
    OSStatus (*getProp)(AudioConverterRef, AudioConverterPropertyID, UInt32 *, void *);
    OSStatus (*getInfo)(AudioConverterRef, AudioConverterPropertyID, UInt32 *, Boolean *);
    OSStatus (*fill)(AudioConverterRef, AudioConverterComplexInputDataProc, void *, UInt32 *, AudioBufferList *, AudioStreamPacketDescription *);
} AC;

static AudioConverterRef gConv;
static int gFrameSamples = 512;
static NSData *gCookie;
static float gFifo[2 * 8192];
static int gFifoFrames;
static double gAnchorUs;
static uint64_t gConsumed;
static uint8_t gPend[2][2048];
static int gPendLen[2], gPendCount;
static uint64_t gPendPts[2];
static pthread_mutex_t gClientLock = PTHREAD_MUTEX_INITIALIZER;
static int gClient = -1;

static NSData *atExtractASC(NSData *cookie) {   // the ES_Descriptor Core Audio calls the magic cookie -> the raw AudioSpecificConfig inside it
    const uint8_t *b = cookie.bytes; size_t n = cookie.length, i = 0;
    while (i < n) {
        uint8_t tag = b[i++];
        size_t len = 0; BOOL ok = NO;
        for (int k = 0; k < 4 && i < n; k++) { uint8_t v = b[i++]; len = (len << 7) | (v & 0x7F); if (!(v & 0x80)) { ok = YES; break; } }
        if (!ok) break;
        if (tag == 0x03) i += 3;
        else if (tag == 0x04) i += 13;
        else if (tag == 0x05) return i + len <= n ? [NSData dataWithBytes:b + i length:len] : [NSData data];
        else i += len;
    }
    return cookie;
}

static BOOL atEncoderInit(void) {
    if (gConv) return YES;
    if (!dlsym(RTLD_DEFAULT, "AudioConverterNew")) dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW);
    AC.create = dlsym(RTLD_DEFAULT, "AudioConverterNew"); AC.setProp = dlsym(RTLD_DEFAULT, "AudioConverterSetProperty");
    AC.getProp = dlsym(RTLD_DEFAULT, "AudioConverterGetProperty"); AC.getInfo = dlsym(RTLD_DEFAULT, "AudioConverterGetPropertyInfo");
    AC.fill = dlsym(RTLD_DEFAULT, "AudioConverterFillComplexBuffer");
    if (!AC.create || !AC.setProp || !AC.getProp || !AC.getInfo || !AC.fill) return NO;
    AudioStreamBasicDescription in = {.mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32};
    AudioConverterRef made = NULL;
    const UInt32 formats[2] = {kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC};
    for (int i = 0; i < 2 && !made; i++) {
        AudioStreamBasicDescription out = {.mSampleRate = 48000, .mFormatID = formats[i], .mChannelsPerFrame = 2};
        if (AC.create(&in, &out, &made) == noErr && made) gCodec = i == 0 ? @"aace" : @"aac"; else made = NULL;
    }
    if (!made) return NO;
    UInt32 bitrate = 128000;
    AC.setProp(made, kAudioConverterEncodeBitRate, sizeof(bitrate), &bitrate);
    AudioStreamBasicDescription d = {0};
    UInt32 size = sizeof(d);
    if (AC.getProp(made, kAudioConverterCurrentOutputStreamDescription, &size, &d) == noErr && d.mFramesPerPacket > 0 && d.mFramesPerPacket <= 2048) gFrameSamples = (int)d.mFramesPerPacket;
    UInt32 cookieSize = 0;
    if (AC.getInfo(made, kAudioConverterCompressionMagicCookie, &cookieSize, NULL) == noErr && cookieSize > 0) {
        NSMutableData *cookie = [NSMutableData dataWithLength:cookieSize];
        if (AC.getProp(made, kAudioConverterCompressionMagicCookie, &cookieSize, cookie.mutableBytes) == noErr) gCookie = [cookie subdataWithRange:NSMakeRange(0, cookieSize)];
    }
    gConv = made;
    return YES;
}

static size_t atMakePacket(uint8_t *out, uint8_t type, uint64_t ptsUs, const uint8_t *payload, size_t length) {
    uint32_t len = (uint32_t)(9 + length);
    for (int i = 0; i < 4; i++) out[i] = (uint8_t)(len >> (24 - 8 * i));
    out[4] = type;
    for (int i = 0; i < 8; i++) out[5 + i] = (uint8_t)(ptsUs >> (56 - 8 * i));
    memcpy(out + 13, payload, length);
    return 13 + length;
}

static BOOL atSendAll(int fd, const uint8_t *data, size_t n) {
    size_t sent = 0;
    while (sent < n) { ssize_t k = send(fd, data + sent, n - sent, 0); if (k <= 0) return NO; sent += k; }
    return YES;
}

static NSData *atConfigPacket(void) {
    NSDictionary *json = @{@"codec": gCodec, @"sampleRate": @48000, @"channels": @2, @"frameSamples": @(gFrameSamples), @"bitrate": @128000,
                           @"asc": [atExtractASC(gCookie ?: [NSData data]) base64EncodedStringWithOptions:0], @"cookie": [(gCookie ?: [NSData data]) base64EncodedStringWithOptions:0]};
    NSData *body = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil] ?: [NSData data];
    NSMutableData *packet = [NSMutableData dataWithLength:13 + body.length];
    atMakePacket(packet.mutableBytes, 0, 0, body.bytes, body.length);
    return packet;
}

static void atSendPacket(const uint8_t *packet, size_t length) {
    pthread_mutex_lock(&gClientLock);
    if (gClient >= 0) {
        if (atSendAll(gClient, packet, length)) { atomic_fetch_add(&gPackets, 1); atomic_fetch_add(&gBytes, length); }
        else { close(gClient); gClient = -1; atomic_store(&gClientConnected, false); }
    }
    pthread_mutex_unlock(&gClientLock);
}

static void atFlush(void) {
    if (gPendCount == 0) return;
    uint8_t payload[1 + 2 * (2 + 2048)], packet[13 + sizeof(payload)];
    size_t used = 0;
    payload[used++] = (uint8_t)gPendCount;
    for (int i = 0; i < gPendCount; i++) {
        payload[used++] = (uint8_t)(gPendLen[i] >> 8); payload[used++] = (uint8_t)gPendLen[i];
        memcpy(payload + used, gPend[i], gPendLen[i]); used += gPendLen[i];
    }
    size_t n = atMakePacket(packet, 1, gPendPts[0], payload, used);
    gPendCount = 0;
    atSendPacket(packet, n);
}

typedef struct { float *pointer; UInt32 frames; } ATFeed;

static OSStatus atFeedProc(AudioConverterRef conv, UInt32 *ioPackets, AudioBufferList *ioData, AudioStreamPacketDescription **desc, void *user) {
    ATFeed *feed = user;
    if (!feed->pointer || feed->frames == 0) { *ioPackets = 0; return 1; }   // 1 = "no more input right now"
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 2;
    ioData->mBuffers[0].mDataByteSize = feed->frames * 8;
    ioData->mBuffers[0].mData = feed->pointer;
    *ioPackets = feed->frames;
    feed->pointer = NULL; feed->frames = 0;
    return noErr;
}

static void atEncoderReset(void) { gFifoFrames = 0; gPendCount = 0; gConsumed = 0; }

// Interleaved stereo float, `ptsUs` = playout time of the first frame. A gap of more than 30 ms re-anchors the timeline (same rule as Audio.swift).
static void atEncoderPush(const float *stereo, int frames, double ptsUs) {
    if (!gConv || frames <= 0) return;
    double expected = gAnchorUs + (double)(gConsumed + gFifoFrames) / 48000 * 1e6;
    if (gFifoFrames == 0 || fabs(ptsUs - expected) > 30000) { gFifoFrames = 0; gAnchorUs = ptsUs; gConsumed = 0; }
    if (gFifoFrames + frames > 8192) return;   // cannot happen with the block sizes used; never overflow
    memcpy(gFifo + gFifoFrames * 2, stereo, (size_t)frames * 8);
    gFifoFrames += frames;
    int head = 0;
    while (gFifoFrames - head >= gFrameSamples) {
        ATFeed feed = {gFifo + head * 2, (UInt32)gFrameSamples};
        uint8_t out[2048];
        AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{.mNumberChannels = 2, .mDataByteSize = sizeof(out), .mData = out}}};
        AudioStreamPacketDescription desc = {0};
        UInt32 packets = 1;
        OSStatus status = AC.fill(gConv, atFeedProc, &feed, &packets, &list, &desc);
        head += gFrameSamples;
        gConsumed += gFrameSamples;
        if (packets != 1 || (status != noErr && status != 1)) continue;
        size_t start = (size_t)desc.mStartOffset, length = desc.mDataByteSize ? desc.mDataByteSize : list.mBuffers[0].mDataByteSize;
        if (length == 0 || start + length > sizeof(out) || length > sizeof(gPend[0])) continue;
        gPendLen[gPendCount] = (int)length;
        memcpy(gPend[gPendCount], out + start, length);
        gPendPts[gPendCount] = (uint64_t)fmax(0, gAnchorUs + (double)(gConsumed - gFrameSamples) / 48000 * 1e6);
        if (++gPendCount == 2) atFlush();
    }
    if (head > 0) { memmove(gFifo, gFifo + head * 2, (size_t)(gFifoFrames - head) * 8); gFifoFrames -= head; }
}

// ---------------------------------------------------------------- worker: drains the source rings, mixes, encodes
static void *atWorker(void *unused) {
    pthread_setname_np("playtouch.audiotap");
    static float mix[kMixFrames * 2];
    BOOL wasActive = NO, anchored = NO;
    double anchorNs = 0; uint64_t consumed = 0;
    for (;;) {
        usleep(atomic_load(&gActive) ? 5000 : 40000);
        if (!atomic_load(&gActive)) { wasActive = NO; continue; }
        uint64_t now = atNow();
        if (!wasActive) {   // (re)started: forget everything queued while off
            for (int i = 0; i < kMaxSrc; i++) atomic_store(&gSrc[i].r, atomic_load(&gSrc[i].w));
            atEncoderReset(); anchored = NO; wasActive = YES;
        }
        uint64_t avail[kMaxSrc] = {0}, most = 0; int primary = -1;
        for (int i = 0; i < kMaxSrc; i++) {
            PTSrc *s = &gSrc[i];
            if (!atomic_load(&s->used)) continue;
            uint64_t w = atomic_load(&s->w), r = atomic_load(&s->r);
            if (now - atomic_load(&s->lastNs) > 300000000ull && w > r) { atomic_store(&s->r, w); continue; }   // stale: that source went quiet
            avail[i] = w - r;
            if (avail[i] > most) { most = avail[i]; primary = i; }
        }
        if (primary < 0) continue;
        uint64_t tail = atomic_load(&gSrc[primary].tailNs);
        uint64_t n = most > kMixFrames ? kMixFrames : most;
        memset(mix, 0, n * 2 * sizeof(float));
        for (int i = 0; i < kMaxSrc; i++) {
            if (!avail[i]) continue;
            PTSrc *s = &gSrc[i];
            uint64_t r = atomic_load(&s->r), m = avail[i] < n ? avail[i] : n;
            const float *ring = gRing[i];
            for (uint64_t k = 0; k < m; k++) {
                size_t p = ((r + k) & (kRingFrames - 1)) * 2;
                mix[k * 2] += ring[p]; mix[k * 2 + 1] += ring[p + 1];
            }
            atomic_store(&s->r, r + m);
        }
        for (uint64_t k = 0; k < n * 2; k++) mix[k] = mix[k] > 1 ? 1 : (mix[k] < -1 ? -1 : mix[k]);
        double estimate = (double)tail - (double)most * 1e9 / 48000;   // playout time of the first drained frame
        if (!anchored || fabs(estimate - (anchorNs + (double)consumed * 1e9 / 48000)) > 100e6) { anchored = YES; anchorNs = estimate; consumed = 0; }
        double ptsUs = (anchorNs + (double)consumed * 1e9 / 48000) / 1000;
        consumed += n;
        if (atomic_load(&gClientConnected)) atEncoderPush(mix, (int)n, ptsUs);
        else atEncoderReset();
    }
    return NULL;
}

// ---------------------------------------------------------------- loopback server (one client at a time: host.py)
static int gServer = -1;

static void *atListener(void *unused) {
    pthread_setname_np("playtouch.audioport");
    const char *secret = getenv("PLAYTOUCH_TOKEN");
    int yes = 1;
    for (;;) {
        int client = accept(gServer, NULL, NULL);
        if (client < 0) { if (errno == EINTR || errno == ECONNABORTED) continue; break; }
        struct timeval timeout = {.tv_sec = 2}, sendTimeout = {.tv_usec = 300000};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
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
        if (!ok) { close(client); continue; }
        NSData *hello = atConfigPacket();
        pthread_mutex_lock(&gClientLock);
        if (gClient >= 0) close(gClient);
        gClient = -1;
        if (atSendAll(client, hello.bytes, hello.length)) { gClient = client; atomic_store(&gClientConnected, true); }
        else close(client);
        pthread_mutex_unlock(&gClientLock);
    }
    return NULL;
}

static BOOL atListen(void) {
    int port = 19473;   // PLAYTOUCH_AUDIO_PORT lets tests use a private port
    const char *override = getenv("PLAYTOUCH_AUDIO_PORT");
    if (override && atoi(override) >= 1024 && atoi(override) <= 65535) port = atoi(override);
    const char *secret = getenv("PLAYTOUCH_TOKEN");
    if (!secret || strlen(secret) < 32) return NO;
    int yes = 1;
    struct sockaddr_in addr = {.sin_len = sizeof(addr), .sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    int server = socket(AF_INET, SOCK_STREAM, 0);
    if (server < 0) return NO;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (bind(server, (void *)&addr, sizeof(addr)) || listen(server, 2)) { close(server); return NO; }
    gServer = server;
    pthread_t thread;
    pthread_create(&thread, NULL, atListener, NULL);
    pthread_detach(thread);
    return YES;
}

// ---------------------------------------------------------------- entry points
static void atInstallHooks(void) {
    if (gHooksInstalled) return;
    gHooksInstalled = YES;
    gHookNames = [NSMutableArray array];
    @try {
        AU.setProp = dlsym(RTLD_DEFAULT, "AudioUnitSetProperty"); AU.getProp = dlsym(RTLD_DEFAULT, "AudioUnitGetProperty");
        AU.start = dlsym(RTLD_DEFAULT, "AudioOutputUnitStart");
        AU.getComponent = dlsym(RTLD_DEFAULT, "AudioComponentInstanceGetComponent"); AU.getDescription = dlsym(RTLD_DEFAULT, "AudioComponentGetDescription");
        if (AU.setProp && AU.start && AU.getComponent && AU.getDescription) {   // only a game that uses AudioToolbox has these symbols loaded
            gSetRebind = ptRebindSymbol("_AudioUnitSetProperty", (void *)atSetProp);
            gStartRebind = ptRebindSymbol("_AudioOutputUnitStart", (void *)atStart);
            if (gSetRebind >= 0) [gHookNames addObject:@"AudioUnitSetProperty"];
            if (gStartRebind >= 0) [gHookNames addObject:@"AudioOutputUnitStart"];
        }
    } @catch (NSException *e) {}
    if (atHookEngine()) [gHookNames addObject:@"AVAudioEngine.start"];
}

// Called from the main-queue block TouchBridge.m schedules after launch (never from the constructor). PLAYTOUCH_AUDIO=sck leaves the game untouched.
void ptAudioEarlyInstall(void) {
    const char *mode = getenv("PLAYTOUCH_AUDIO");
    if (mode && !strcmp(mode, "sck")) return;
    atInstallHooks();
}

// {"op":"audio","on":true|false}
NSDictionary *ptAudioHandle(NSDictionary *req) {
    id on = req[@"on"];
    if (![on isKindOfClass:NSNumber.class]) return @{@"error": @"Invalid audio request"};
    if (![on boolValue]) {
        atomic_store(&gActive, false);
        @try { atEngineDetachAll(); } @catch (NSException *e) {}
        return @{@"ok": @YES, @"active": @NO};
    }
    if (!UIApplication.sharedApplication) return @{@"error": @"Game not ready"};
    @try {
        atInstallHooks();   // normally done at launch already; this covers PLAYTOUCH_AUDIO=sck switched later / hooks that had no class yet
        if (!gEngineHooked && atHookEngine()) [gHookNames addObject:@"AVAudioEngine.start"];
        if (!gStarted) {
            if (!atEncoderInit()) { gLastError = @"No AAC encoder"; return @{@"error": gLastError}; }
            if (!atListen()) { gLastError = @"Cannot listen on the audio port"; return @{@"error": gLastError}; }
            pthread_t worker;
            pthread_create(&worker, NULL, atWorker, NULL);
            pthread_detach(worker);
            gStarted = YES;
        }
        gEverOn = YES;
        if (gEngineHooked) atHookTapGuard();
        atomic_store(&gActive, true);
        atEngineAttachAll();
    } @catch (NSException *e) {
        return @{@"error": @"Audio capture failed to start"};
    }
    return @{@"ok": @YES, @"active": @YES, @"hooks": gHookNames ?: @[], @"codec": gCodec};
}

// Extra reply fields (empty until a client has turned audio on once).
NSDictionary *ptAudioInfo(void) {
    if (!gEverOn) return @{};
    NSMutableArray *names = [NSMutableArray array], *sources = [NSMutableArray array];
    for (int i = 0; i < kMaxSrc; i++) {
        PTSrc *s = &gSrc[i];
        if (!atomic_load(&s->used)) continue;
        uint64_t blocks = atomic_load(&s->blocks);
        NSString *name = atSourceName(s);
        if (blocks > 0 && ![names containsObject:name]) [names addObject:name];
        [sources addObject:@{@"name": name, @"blocks": @(blocks), @"frames": @(atomic_load(&s->framesIn)), @"drops": @(atomic_load(&s->drops)),
                             @"wrapped": @(s->orig != NULL), @"rate": @(s->haveFmt ? s->fmt.mSampleRate : 0)}];
    }
    return @{@"audio": @{@"active": @(atomic_load(&gActive)), @"source": [names componentsJoinedByString:@"+"], @"sources": sources,
                         @"hooks": gHookNames ?: @[], @"codec": gCodec, @"client": @(atomic_load(&gClientConnected)),
                         @"packets": @(atomic_load(&gPackets)), @"bytes": @(atomic_load(&gBytes)), @"passThrough": @(atomic_load(&gPassThrough)),
                         @"lateWraps": @(atomic_load(&gLateWraps)), @"rebound": @(ptRebindCount(gSetRebind)), @"error": gLastError}};
}
