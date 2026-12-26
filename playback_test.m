// clang -fobjc-arc playback_test.m server.m -framework AppKit -framework AVFoundation -framework AudioToolbox -framework CoreAudio -framework CoreAudioKit -framework CoreText -framework UniformTypeIdentifiers -o "$TMPDIR/playback-test" && "$TMPDIR/playback-test"
#import "audio.m"
#include <assert.h>

// Offline rendering can outrun AVFoundation's completion queue. Wait for
// each refill before advancing the simulated device by another block.
@interface TestPlayback : Playback {
@public
    dispatch_semaphore_t ready;
}
@end
@implementation TestPlayback
- (void)enqueue {
    [super enqueue];
    dispatch_semaphore_signal(ready);
}
@end

// A repeating ramp reveals a dropped, silenced or repeated frame. Its period
// is exactly the loop length, deliberately not a multiple of the block size.
static float ramp(int i) { return (1 + i % 4410) / 8192.f; }

int main(void) {
    @autoreleasepool {
        folder = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:nil]);
        opened = YES;
        TestPlayback *p = [TestPlayback new];
        playback = p;
        p->ready = dispatch_semaphore_create(0);
        AVAudioFormat *format = p->scratch.format;
        AVAudioPCMBuffer *source = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:RATE*3];
        source.frameLength = source.frameCapacity;
        for (int i = 0; i < source.frameLength; i++) source.floatChannelData[0][i] = ramp(i);
        AVAudioFile *wav = [[AVAudioFile alloc] initForWriting:file(@1) settings:format.settings error:nil];
        assert([wav writeFromBuffer:source error:nil]);
        wav = nil;
        samples = [@[@{@"id":@1, @"duration":@3}] mutableCopy];
        tracks = [NSMutableArray new];
        history = [NSMutableArray new];
        addClip(0, 0, 0);
        assert(updateVoices());

        engine = [AVAudioEngine new];
        assert([engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:format maximumFrameCount:CHUNK error:nil]);
        [engine attachNode:p->player];
        [engine connect:p->player to:engine.mainMixerNode format:format];
        [engine connect:engine.mainMixerNode to:engine.outputNode format:format];
        assert([engine startAndReturnError:nil]);
        for (int i = 0; i < AHEAD; i++) {
            [p enqueue];
            dispatch_semaphore_wait(p->ready, DISPATCH_TIME_FOREVER);
        }
        [p->player play];
        AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:CHUNK];
        for (int block = 0; block < 80; block++) {
            if (block == 1) assert(!jam_loop(0.1, 0.2, 1));
            if (block == 15) assert(!jam_edit(6, 0, 0.15, 0, 0, 0));
            if (block == 23) assert(!jam_edit(4, 0, 0, 0, 0, 0));
            if (block == 28) assert(!jam_loop(0.1, 0.2, 0));
            if (block == 40) assert(!jam_loop(0.5, 0.6, 1));
            if (block == 60) assert(!jam_loop(0.5, 0.6, 0));
            assert([engine renderOffline:CHUNK toBuffer:out error:nil] == AVAudioEngineManualRenderingStatusSuccess);
            assert(out.frameLength == CHUNK);
            for (int j = 0; j < CHUNK; j++) {
                int i = block * CHUNK + j;
                if (fabsf(out.floatChannelData[0][j] - ramp(i)) > 1e-6) {
                    fprintf(stderr, "frame %d: got %f, expected %f\n", i, out.floatChannelData[0][j], ramp(i));
                    return 1;
                }
            }
            assert(!dispatch_semaphore_wait(p->ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
            assert(!p->failed);
            if (block == 20) assert(p->next.from >= 4410 && p->next.from < 8820);
            if (block == 39) assert(p->next.from > 8820);
            if (block == 55) assert(p->next.from >= 22050 && p->next.from < 26460);
            if (block == 79) assert(p->next.from > 26460);
        }
        silence();
        assert([NSFileManager.defaultManager removeItemAtURL:folder error:nil]);
    }
}