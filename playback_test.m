// clang -fobjc-arc playback_test.m server.m movie.m master.m -framework CoreVideo -framework CoreMedia -framework CoreGraphics -framework ImageIO -framework AppKit -framework AVFoundation -framework AudioToolbox -framework CoreAudio -framework CoreAudioKit -framework CoreText -framework UniformTypeIdentifiers -o "$TMPDIR/playback-test" && "$TMPDIR/playback-test"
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

// A quarter-rate wave with peaks halfway between samples defeats a sample limiter.
static void testMasterDSP(void) {
    float x[4096];
    for (int i=0; i<4096; i++) x[i]=(i%4 < 2 ? .75f : -.75f);
    assert(truePeak(x,4096)>0);
    NSDictionary *manual = masterPatch(masterDefaults(),@{@"normalize":@NO,@"ceiling_dbtp":@(-2)},NULL);
    NSDictionary *levels = processMaster(x,4096,manual);
    assert([levels[@"limited_samples"] integerValue]>0 && truePeak(x,4096)<=-2);
    memset(x,0,sizeof x);
    levels = processMaster(x,4096,masterDefaults());
    assert([levels[@"lufs_integrated"] doubleValue] == -120 && x[0]==0);
    for (int i=0;i<4096;i++) x[i]=.05*sin(2*M_PI*1000*i/RATE);
    levels = processMaster(x,4096,masterDefaults());
    assert(fabs([levels[@"lufs_integrated"] doubleValue]+14)<.1);
    assert(!masterPatch(masterDefaults(),@{@"gain_db":@YES},NULL));
    assert(!masterPatch(masterDefaults(),@{@"compression":@101},NULL));
    assert(!masterPatch(masterDefaults(),@{@"enabled":@1},NULL));
    assert(!masterPatch(masterDefaults(),@{@"unknown":@0},NULL));
}

static void testMasterSession(NSURL *session) {
    agentSteps = [NSMutableIndexSet new];
    NSUInteger before = history.count;
    assert(!jam_master_set(MasterBass,2));
    assert(!jam_master_set(MasterNormalize,0));
    assert(!jam_master_set(MasterEnabled,1));
    assert(jam_master_value(MasterEnabled)==1 && jam_master_value(MasterNormalize)==0);
    assert(history.count==before+3 && ![agentSteps containsIndex:before+2]);
    NSDictionary *stored = [NSDictionary dictionaryWithContentsOfURL:session][@"master"];
    assert([masterPatch(masterDefaults(),stored,NULL) isEqual:master]);
    assert(!jam_master_set(MasterEnabled,1) && history.count==before+3);
    assert(!jam_master_set(MasterFields,0) && [master isEqual:masterDefaults()]);
    for (int i=0; i<4; i++) assert(!jam_edit(4,0,0,0,0,0));
    assert([master isEqual:masterDefaults()] && history.count==before);

    NSDictionary *settings = masterPatch(master,@{@"enabled":@YES,@"compression":@40,@"mid_db":@1},NULL);
    NSDictionary *meters=nil;
    NSArray *plan=clipPlan();
    NSData *rendered=renderMaster(plan,settings,&meters);
    assert(rendered && [meters[@"compression_reduction_db"] doubleValue]>0);
    // The slow ramp is mostly DC. The ceiling takes priority over an unreachable target.
    assert([meters[@"true_peak_dbtp"] doubleValue] <= -1.5);
    assert([meters[@"limiter_reduction_db"] doubleValue] > 0);
    NSURL *wav=[folder URLByAppendingPathComponent:@"desktop.wav"];
    NSURL *agent=[folder URLByAppendingPathComponent:@"agent.wav"];
    assert(mixdown(plan,wav,0,nil,settings));
    NSString *error=nil;
    assert(exportReply(plan,@{@"path":agent.path,@"master":settings},&error) && !error);
    AVAudioPCMBuffer *buf=[[AVAudioPCMBuffer alloc] initWithPCMFormat:
        [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1] frameCapacity:4096];
    for (NSURL *url in @[wav,agent]) {
        AVAudioFile *audio=[[AVAudioFile alloc] initForReading:url error:nil];
        assert(audio.length*sizeof(float)==rendered.length);
        while (audio.framePosition < audio.length) {
            Frame base=audio.framePosition;
            assert([audio readIntoBuffer:buf error:nil] && buf.frameLength);
            for (Frame i=0;i<buf.frameLength;i++)
                assert(fabs(buf.floatChannelData[0][i]-((const float *)rendered.bytes)[base+i])<1e-6);
        }
    }
    // An agent master change must be an independently undoable step.
    assert(!changeMaster(settings,YES));
    assert([agentSteps containsIndex:history.count-1]);
    assert(!jam_edit(4,0,0,0,0,0));
    assert([master isEqual:masterDefaults()]);
}
int main(void) {
    @autoreleasepool {
        folder = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:nil]);
        opened = YES;
        master = masterDefaults();
        testMasterDSP();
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
                // The clip starts at zero; playback fades in its exposed edge.
                float expected = ramp(i) * (i < EDGE_FADE ? (float)i / EDGE_FADE : 1);
                if (fabsf(out.floatChannelData[0][j] - expected) > 1e-6) {
                    fprintf(stderr, "frame %d: got %f, expected %f\n", i, out.floatChannelData[0][j], expected);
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
        // Verify that the playback worker reads the master at the current playhead.
        NSDictionary *meters=nil;
        NSData *previewMix=renderMaster(clipPlan(),masterPatch(master,@{@"enabled":@YES,
            @"normalize":@NO,@"gain_db":@(-6)},NULL),&meters);
        assert(previewMix);
        Frame start=p->next.from;
        publishPreview(previewMix);
        for (int i=0;i<AHEAD+2;i++) {
            assert([engine renderOffline:CHUNK toBuffer:out error:nil] == AVAudioEngineManualRenderingStatusSuccess);
            assert(!dispatch_semaphore_wait(p->ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
        }
        for (int i=0;i<CHUNK;i++)
            assert(fabs(out.floatChannelData[0][i]-((const float *)previewMix.bytes)[start+CHUNK+i]) < 1e-6);
        silence();
        publishPreview(nil);
        // A stale artwork reference must clear without deleting another session file.
        artName = @"1.wav";
        assert(save());
        assert(jam_remove_art() == 18);
        assert(!artName && [NSFileManager.defaultManager fileExistsAtPath:file(@1).path]);
        NSURL *session = [folder URLByAppendingPathComponent:manifest];
        assert([[NSDictionary dictionaryWithContentsOfURL:session][@"art"] isEqual:@""]);
        assert(jam_remove_art() == 0);
        testMasterSession(session);
        // Exercise the save panel's worker, including a partial last video frame.
        NSMutableDictionary *clip = [clipPlan().firstObject mutableCopy];
        clip[@"length"] = @0.375;
        NSURL *movie = [folder URLByAppendingPathComponent:@"test.mp4"];
        NSDictionary *videoMaster = masterPatch(master,@{@"enabled":@YES,@"normalize":@NO,@"gain_db":@(-12)},NULL);
        assert(mixdown(@[clip], movie, 1, nil, videoMaster));
        NSData *saved = [NSData dataWithContentsOfURL:movie];
        assert(saved.length > 0);
        AVAudioFile *sound = [[AVAudioFile alloc] initForReading:movie error:nil];
        assert(sound && fabs((double)sound.length/sound.processingFormat.sampleRate - .375) < .05);
        AVAudioPCMBuffer *decoded = [[AVAudioPCMBuffer alloc] initWithPCMFormat:sound.processingFormat frameCapacity:sound.length];
        assert([sound readIntoBuffer:decoded error:nil]);
        double peak, rms;
        analyzeBuffer(decoded.floatChannelData[0],decoded.frameLength,&peak,&rms,NULL);
        // A raw ramp is about -10 dBFS RMS. Allow for AAC padding and filtering.
        assert(rms > -26 && rms < -19);
        // A failed replacement must leave the previous movie intact.
        clip[@"url"] = file(@99);
        assert(!mixdown(@[clip], movie, 1, nil, master));
        assert([saved isEqualToData:[NSData dataWithContentsOfURL:movie]]);
        assert([NSFileManager.defaultManager removeItemAtURL:folder error:nil]);
    }
}
