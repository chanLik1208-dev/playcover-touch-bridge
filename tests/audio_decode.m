// Test helper for tests/audio_probe_test.py: decodes the loopback audio port's packets ([u32 BE length][u8 type][u64 BE pts][payload], config first)
// from a file with the real Core Audio AAC decoder and prints one JSON line: frames, rms and zero-crossing frequency of the middle of the left channel, and
// whether the right channel equals it. Usage: audio_decode FILE
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

typedef struct { const uint8_t *data; UInt32 size; AudioStreamPacketDescription desc; BOOL used; } Feed;
static OSStatus feedProc(AudioConverterRef c, UInt32 *n, AudioBufferList *io, AudioStreamPacketDescription **d, void *u) {
    Feed *f = u;
    if (f->used) { *n = 0; return 1; }
    f->used = YES; *n = 1;
    io->mNumberBuffers = 1; io->mBuffers[0].mNumberChannels = 2; io->mBuffers[0].mDataByteSize = f->size; io->mBuffers[0].mData = (void *)f->data;
    f->desc = (AudioStreamPacketDescription){0, 0, f->size};
    if (d) *d = &f->desc;
    return noErr;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSData *file = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        const uint8_t *b = file.bytes; size_t n = file.length, i = 0;
        AudioConverterRef conv = NULL;
        NSMutableData *pcm = [NSMutableData data];
        int packets = 0; BOOL ptsOK = YES; uint64_t last = 0, first = 0; NSString *codec = @"";
        while (i + 13 <= n) {
            uint32_t len = (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];
            if (len < 9 || i + 4 + len > n) break;
            uint8_t type = b[i + 4]; uint64_t pts = 0;
            for (int k = 0; k < 8; k++) pts = (pts << 8) | b[i + 5 + k];
            const uint8_t *payload = b + i + 13; size_t plen = len - 9;
            if (type == 0) {
                NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:payload length:plen] options:0 error:nil];
                codec = cfg[@"codec"];
                AudioStreamBasicDescription in = {.mSampleRate = 48000, .mFormatID = [codec isEqual:@"aace"] ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC, .mChannelsPerFrame = 2, .mFramesPerPacket = [cfg[@"frameSamples"] intValue]};
                AudioStreamBasicDescription out = {.mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32};
                if (AudioConverterNew(&in, &out, &conv) != noErr) { printf("{\"error\":\"decoder\"}\n"); return 1; }
                NSData *cookie = [[NSData alloc] initWithBase64EncodedString:cfg[@"cookie"] options:0];
                AudioConverterSetProperty(conv, kAudioConverterDecompressionMagicCookie, (UInt32)cookie.length, cookie.bytes);
            } else if (type == 1 && conv) {
                if (last && pts <= last) ptsOK = NO;
                if (!first) first = pts;
                last = pts; packets++;
                size_t p = 1;
                for (int f = 0; f < payload[0] && p + 2 <= plen; f++) {
                    uint32_t size = (payload[p] << 8) | payload[p + 1]; p += 2;
                    if (p + size > plen) break;
                    Feed feed = {payload + p, size};
                    float out[4096 * 2]; UInt32 frames = 2048;
                    AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{2, sizeof out, out}}};
                    OSStatus st = AudioConverterFillComplexBuffer(conv, feedProc, &feed, &frames, &list, NULL);
                    if ((st == noErr || st == 1) && frames) [pcm appendBytes:out length:frames * 8];
                    p += size;
                }
            }
            i += 4 + len;
        }
        const float *x = pcm.bytes; size_t frames = pcm.length / 8;
        size_t from = frames / 4, to = frames * 3 / 4;   // skip the encoder's start-up and the tail
        double sum = 0; int crossings = 0; BOOL same = YES;
        for (size_t k = from; k < to; k++) {
            sum += x[k * 2] * x[k * 2];
            if (k > from && x[(k - 1) * 2] < 0 && x[k * 2] >= 0) crossings++;
            if (fabsf(x[k * 2] - x[k * 2 + 1]) > 0.01f) same = NO;
        }
        double secs = (double)(to - from) / 48000;
        printf("{\"codec\":\"%s\",\"packets\":%d,\"frames\":%zu,\"rms\":%.5f,\"hz\":%.1f,\"stereoSame\":%s,\"ptsIncreasing\":%s,\"firstPtsUs\":%llu}\n", codec.UTF8String, packets, frames,
               to > from ? sqrt(sum / (to - from)) : 0, secs > 0 ? crossings / secs : 0, same ? "true" : "false", ptsOK ? "true" : "false", first);
    }
    return 0;
}
