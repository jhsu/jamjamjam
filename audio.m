#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreText/CoreText.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <stdatomic.h>

// Main-thread bridge. Track references are stable sample IDs (milliseconds).
static NSURL *folder;
static NSMutableArray *tracks, *samples, *players, *files, *history;
static AVAudioEngine *engine;
static double origin, anchor;
static uint64_t take;
static BOOL playing, looping, loopOn;
// `opened` is false when the day could not be read, so nothing may overwrite it.
static BOOL opened;
static uint64_t openDay;
// The status chosen for each day, by index into `statuses()`. Zero follows the date.
static uint64_t chosenStatus[32];
// `queued` is how many seconds of playback are scheduled while looping.
static double loopA, loopB, queued;
static NSString *const manifest = @"session.plist";

static NSURL *file(NSNumber *number) {
    return [folder URLByAppendingPathComponent:[number.stringValue stringByAppendingString:@".wav"]];
}
static NSArray<NSString *> *statuses(void) {
    return @[@"", @"upcoming", @"current", @"in-progress", @"done", @"past-due"];
}
static uint64_t statusIn(NSDictionary *data) {
    NSUInteger i = [statuses() indexOfObject:data[@"status"] ?: @""];
    return i == NSNotFound ? 0 : i;
}
static BOOL save(void) {
    if (!opened) return NO;
    return [@{@"tracks": tracks, @"samples": samples, @"status": statuses()[chosenStatus[openDay]],
        @"loop": @{@"start":@(loopA), @"end":@(loopB), @"on":@(loopOn)}}
        writeToURL:[folder URLByAppendingPathComponent:manifest] atomically:YES];
}
static NSUInteger laneOf(NSDictionary *t) { return [t[@"lane"] unsignedIntegerValue]; }
static NSDictionary *with(NSDictionary *t, NSDictionary *changes) {
    NSMutableDictionary *copy = [t mutableCopy];
    [copy addEntriesFromDictionary:changes];
    return copy;
}
// Close the gaps left when a lane loses its last clip.
static void compact(void) {
    NSMutableIndexSet *used = [NSMutableIndexSet new];
    for (NSDictionary *t in tracks) [used addIndex:laneOf(t)];
    for (NSUInteger i=0; i<tracks.count; i++)
        tracks[i] = with(tracks[i], @{@"lane":@([used countOfIndexesInRange:NSMakeRange(0, laneOf(tracks[i]))])});
}
// A lane is muted when every clip in it is. An empty lane reports `fallback`.
static BOOL laneMuted(NSUInteger lane, NSUInteger except, BOOL fallback) {
    BOOL any = NO;
    for (NSUInteger i=0; i<tracks.count; i++) {
        if (i == except || laneOf(tracks[i]) != lane) continue;
        if (![tracks[i][@"mute"] boolValue]) return NO;
        any = YES;
    }
    return any || fallback;
}
static NSURL *dayURL(uint64_t day) {
    NSString *path = [NSString stringWithFormat:@"~/Music/jamjamjam/2027-01-%02llu", day];
    NSString *root = NSProcessInfo.processInfo.environment[@"JAM_SESSIONS"];
    if (root.length) path = [root stringByAppendingPathComponent:path.lastPathComponent];
    return [NSURL fileURLWithPath:path.stringByExpandingTildeInPath isDirectory:YES];
}
uint64_t jam_days(void) {
    uint64_t mask = 0;
    for (int i=1; i<=31; i++) {
        NSDictionary *data = [NSDictionary dictionaryWithContentsOfURL:[dayURL(i) URLByAppendingPathComponent:manifest]];
        if ([data[@"samples"] count]) mask |= 1ULL << i;
        chosenStatus[i] = statusIn(data);
    }
    return mask;
}
// As of the last jam_days.
uint64_t jam_status(uint64_t day) { return day < 32 ? chosenStatus[day] : 0; }
uint64_t jam_set_status(uint64_t status) {
    if (!opened || status >= statuses().count) return 1;
    uint64_t was = chosenStatus[openDay];
    chosenStatus[openDay] = status;
    if (save()) return 0;
    chosenStatus[openDay] = was;
    return 1;
}
// Today as a day of January 2027: 0 before the month, 32 after it.
uint64_t jam_today(void) {
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    NSDateComponents *now = [calendar components:NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay fromDate:NSDate.date];
    if (now.year < 2027) return 0;
    return now.year == 2027 && now.month == 1 ? now.day : 32;
}
uint64_t jam_open(uint64_t day) {
    opened = NO;
    openDay = day;
    folder = dayURL(day);
    if (![NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil]) return 1;
    NSURL *url = [folder URLByAppendingPathComponent:manifest];
    NSDictionary *data = [NSDictionary dictionaryWithContentsOfURL:url];
    if (!data && [NSFileManager.defaultManager fileExistsAtPath:url.path]) return 1;
    tracks = [data[@"tracks"] mutableCopy] ?: [NSMutableArray new];
    samples = [data[@"samples"] mutableCopy] ?: [NSMutableArray new];
    history = [NSMutableArray new];
    chosenStatus[day] = statusIn(data);
    loopA = [data[@"loop"][@"start"] doubleValue];
    loopB = [data[@"loop"][@"end"] doubleValue];
    loopOn = [data[@"loop"][@"on"] boolValue] && loopB > loopA;
    // Sessions saved before lanes existed had one clip per track.
    for (NSUInteger i=0; i<tracks.count; i++)
        if (!tracks[i][@"lane"]) tracks[i] = with(tracks[i], @{@"lane":@(i)});
    opened = YES;
    return 0;
}
// Make Departure Mono available to this process. It sits in the bundle, or in fonts/ when run from the project.
uint64_t jam_load_font(void) {
    NSString *name = @"DepartureMono-Regular";
    NSURL *url = [NSBundle.mainBundle URLForResource:name withExtension:@"otf"];
    if (!url) url = [NSURL fileURLWithPath:[NSString stringWithFormat:@"fonts/%@.otf", name]];
    return CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, NULL);
}
void jam_reveal(void) { [NSWorkspace.sharedWorkspace openURL:folder]; }
uint64_t jam_count(uint64_t bin) { return bin == 0 ? tracks.count : bin == 1 ? samples.count : history.count; }
double jam_info(uint64_t i, uint64_t field) {
    if (field == 4) return [samples[i][@"duration"] doubleValue];
    NSDictionary *t = tracks[i];
    if (field == 0) return [t[@"start"] doubleValue];
    if (field == 1) return [t[@"sample"] doubleValue];
    if (field == 2) return [t[@"mute"] boolValue];
    if (field == 5) return laneOf(t);
    return [samples[[t[@"sample"] unsignedIntegerValue]][@"duration"] doubleValue];
}
double jam_peak(uint64_t sample, uint64_t index) {
    NSData *data = samples[sample][@"peaks"];
    return index < data.length ? ((const uint8_t *)data.bytes)[index] / 255.0 : 0;
}
static NSDictionary *describe(NSNumber *number) {
    AVAudioFile *audio = [[AVAudioFile alloc] initForReading:file(number) error:nil];
    if (!audio || audio.length <= 0) return nil;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:audio.processingFormat frameCapacity:8192];
    uint8_t peaks[512] = {};
    int64_t offset = 0, length = audio.length;
    while (offset < length && [audio readIntoBuffer:buf error:nil] && buf.frameLength) {
        for (int i=0; i<buf.frameLength; i++) {
            int j = (offset+i)*512/length;
            float level = sqrtf(fabsf(buf.floatChannelData[0][i]));
            if (j<512) peaks[j] = MAX(peaks[j], MIN(255, level*255));
        }
        offset += buf.frameLength;
    }
    return @{@"id":number, @"duration":@(length/audio.processingFormat.sampleRate),
             @"peaks":[NSData dataWithBytes:peaks length:sizeof peaks]};
}
// 0 add sample i, 1 remove clip i, 2 toggle mute on `lane`, 3 move clip i, 4 undo.
uint64_t jam_edit(uint64_t op, uint64_t i, double at, uint64_t lane) {
    if (op == 4) {
        if (!history.count) return 0;
        tracks = [history.lastObject mutableCopy];
        [history removeLastObject];
        return save() ? 0 : 1;
    }
    [history addObject:[tracks copy]];
    at = MAX(0, at);
    if (op == 0) {
        [tracks addObject:@{@"sample":@(i), @"start":@(at), @"lane":@(lane), @"mute":@(laneMuted(lane, NSNotFound, NO))}];
    } else if (op == 1) [tracks removeObjectAtIndex:i];
    else if (op == 3) {
        BOOL mute = laneMuted(lane, i, [tracks[i][@"mute"] boolValue]);
        tracks[i] = with(tracks[i], @{@"start":@(at), @"lane":@(lane), @"mute":@(mute)});
    } else {
        BOOL mute = !laneMuted(lane, NSNotFound, NO);
        for (NSUInteger k=0; k<tracks.count; k++) {
            if (laneOf(tracks[k]) != lane) continue;
            tracks[k] = with(tracks[k], @{@"mute":@(mute)});
            if (playing && k < players.count) [(AVAudioPlayerNode *)players[k] setVolume:mute ? 0 : 1];
        }
    }
    compact();
    return save() ? 0 : 1;
}
// Put the stretch `from`..`to` of the arrangement on the players, `when` seconds after they start.
static void schedule(double when, double from, double to) {
    for (NSUInteger i=0; i<players.count; i++) {
        AVAudioFile *audio = files[i];
        double rate = audio.processingFormat.sampleRate;
        double start = [tracks[i][@"start"] doubleValue];
        double a = MAX(from, start), b = MIN(to, start + audio.length/rate);
        if (b <= a) continue;
        // Round both ends the same way so back-to-back passes meet exactly.
        AVAudioFramePosition first = llround((when + a - from)*rate), last = llround((when + b - from)*rate);
        AVAudioFramePosition skip = MIN(llround((a - start)*rate), audio.length);
        AVAudioFramePosition count = MIN(last - first, audio.length - skip);
        if (count <= 0) continue;
        [(AVAudioPlayerNode *)players[i] scheduleSegment:audio startingFrame:skip frameCount:(AVAudioFrameCount)count
            atTime:[AVAudioTime timeWithSampleTime:first atRate:rate] completionHandler:nil];
    }
}
// Keep a few seconds of loop passes queued, so the seam never waits on the UI.
static void queue(double elapsed) {
    while (looping && queued < elapsed + 5) {
        schedule(queued, loopA, loopB);
        queued += loopB - loopA;
    }
}

// --- Inputs ---

static NSString *const inputKey = @"input", *const inputNameKey = @"inputName";
// Each entry is @[uid, name]. The first is the system default, with an empty uid.
static NSArray<NSArray<NSString *> *> *inputs;

static AudioObjectPropertyAddress property(AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){what, scope, kAudioObjectPropertyElementMain};
}
static NSString *deviceText(AudioDeviceID device, AudioObjectPropertySelector what) {
    AudioObjectPropertyAddress where = property(what, kAudioObjectPropertyScopeGlobal);
    CFStringRef text = NULL;
    UInt32 size = sizeof text;
    if (AudioObjectGetPropertyData(device, &where, 0, NULL, &size, &text) || !text) return nil;
    return CFBridgingRelease(text);
}
static BOOL canRecord(AudioDeviceID device) {
    AudioObjectPropertyAddress where = property(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
    UInt32 size = 0;
    return !AudioObjectGetPropertyDataSize(device, &where, 0, NULL, &size) && size > 0;
}
static NSArray *findInputs(void) {
    AudioObjectPropertyAddress where = property(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal);
    AudioDeviceID usual = 0;
    UInt32 size = sizeof usual;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &where, 0, NULL, &size, &usual);
    NSString *name = usual ? deviceText(usual, kAudioObjectPropertyName) : nil;
    NSMutableArray *found = [@[@[@"", name ? [NSString stringWithFormat:@"System default (%@)", name] : @"System default"]] mutableCopy];

    where = property(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &where, 0, NULL, &size) || !size) return found;
    NSMutableData *ids = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &where, 0, NULL, &size, ids.mutableBytes)) return found;
    const AudioDeviceID *devices = ids.bytes;
    for (UInt32 i=0; i<size/sizeof *devices; i++) {
        if (!canRecord(devices[i])) continue;
        NSString *uid = deviceText(devices[i], kAudioDevicePropertyDeviceUID);
        name = deviceText(devices[i], kAudioObjectPropertyName);
        // AVAudioEngine makes a private device of its own while it runs.
        if (uid.length && name.length && ![uid hasPrefix:@"CADefaultDeviceAggregate"]) [found addObject:@[uid, name]];
    }
    return found;
}
static NSString *chosen(void) { return [NSUserDefaults.standardUserDefaults stringForKey:inputKey] ?: @""; }
static NSUInteger placeOf(NSArray *list, NSString *uid) {
    return [list indexOfObjectPassingTest:^BOOL(NSArray *d, NSUInteger i, BOOL *stop) { return [d[0] isEqual:uid]; }];
}
// Look again at what is plugged in. A chosen input that is missing stays listed.
uint64_t jam_inputs(void) {
    NSArray *found = findInputs();
    if (placeOf(found, chosen()) == NSNotFound) {
        NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:inputNameKey] ?: @"Input";
        found = [found arrayByAddingObject:@[chosen(), [name stringByAppendingString:@" (not connected)"]]];
    }
    inputs = found;
    return inputs.count;
}
uint64_t jam_input(void) { return placeOf(inputs, chosen()); }
void jam_pick_input(uint64_t i) {
    if (i >= inputs.count || i == jam_input()) return;
    [NSUserDefaults.standardUserDefaults setObject:inputs[i][0] forKey:inputKey];
    [NSUserDefaults.standardUserDefaults setObject:inputs[i][1] forKey:inputNameKey];
}
// Copies an input's name as UTF-8 and returns its length.
uint64_t jam_input_name(uint64_t i, uint8_t *out, uint64_t cap) {
    if (i >= inputs.count) return 0;
    NSUInteger used = 0;
    NSString *name = inputs[i][1];
    [name getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0
        range:NSMakeRange(0, name.length) remainingRange:NULL];
    return used;
}

// --- Recording ---

enum { RATE = 44100, CHUNK = 1024 };
static AudioQueueRef tape;
static AudioFileID tapeFile;
// Written by the queue's thread. `goAt` is when the take begins, or 0 until that is known.
static _Atomic double goAt, lastHeard;
static _Atomic float loudness;
static _Atomic bool tapeFailed;
static int64_t written;

static void put(const int16_t *from, UInt32 frames) {
    if (!frames) return;
    UInt32 want = frames;
    if (AudioFileWritePackets(tapeFile, false, frames*2, NULL, written, &frames, from) || frames != want) tapeFailed = true;
    written += frames;
}
// Line the first sample up with `go`, then write everything after it.
static void keep(const int16_t *from, UInt32 frames, double begin, double go) {
    if (!written) {
        int64_t early = llround((go - begin)*RATE);
        if (early >= frames) return;
        if (early > 0) { from += early; frames -= early; }
        static const int16_t quiet[CHUNK];
        for (int64_t gap = -early; gap > 0; gap -= CHUNK) put(quiet, (UInt32)MIN(gap, CHUNK));
    }
    put(from, frames);
}
static void heard(void *user, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp *stamp,
                  UInt32 packets, const AudioStreamPacketDescription *unused) {
    UInt32 frames = buffer->mAudioDataByteSize/2;
    const int16_t *audio = buffer->mAudioData;
    double now = NSProcessInfo.processInfo.systemUptime, go = goAt;
    if (frames) {
        int top = 0;
        for (UInt32 i=0; i<frames; i++) top = MAX(top, abs(audio[i]));
        loudness = MAX(top/32768.f, loudness*0.8f);
        double begin = stamp->mFlags & kAudioTimeStampHostTimeValid ? [AVAudioTime secondsForHostTime:stamp->mHostTime] : now - (double)frames/RATE;
        if (go > 0) keep(audio, frames, begin, go);
        lastHeard = now;
    }
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}
static void closeTape(void) {
    if (tape) { AudioQueueStop(tape, true); AudioQueueDispose(tape, true); }
    if (tapeFile) AudioFileClose(tapeFile);
    tape = NULL;
    tapeFile = NULL;
    loudness = 0;
}
static void scrapTape(void) {
    if (!tape && !tapeFile) return;
    closeTape();
    [NSFileManager.defaultManager removeItemAtURL:file(@(take)) error:nil];
}
// Open the chosen input and wait until sound is really arriving. Bluetooth can take a second.
static uint64_t openTape(void) {
    NSString *uid = chosen();
    if (uid.length && placeOf(findInputs(), uid) == NSNotFound) return 8;
    goAt = lastHeard = 0;
    written = 0;
    tapeFailed = false;
    AudioStreamBasicDescription format = {.mSampleRate=RATE, .mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked, .mBytesPerPacket=2,
        .mFramesPerPacket=1, .mBytesPerFrame=2, .mChannelsPerFrame=1, .mBitsPerChannel=16};
    if (AudioQueueNewInput(&format, heard, NULL, NULL, NULL, 0, &tape)) { tape = NULL; return 4; }
    CFStringRef device = (__bridge CFStringRef)uid;
    BOOL ok = (!uid.length || !AudioQueueSetProperty(tape, kAudioQueueProperty_CurrentDevice, &device, sizeof device))
        && !AudioFileCreateWithURL((__bridge CFURLRef)file(@(take)), kAudioFileWAVEType, &format, kAudioFileFlags_EraseFile, &tapeFile);
    for (int i=0; ok && i<8; i++) {
        AudioQueueBufferRef buffer;
        ok = !AudioQueueAllocateBuffer(tape, CHUNK*2, &buffer) && !AudioQueueEnqueueBuffer(tape, buffer, 0, NULL);
    }
    ok = ok && !AudioQueueStart(tape, NULL);
    double give_up = NSProcessInfo.processInfo.systemUptime + 3;
    while (ok && lastHeard == 0) {
        if (NSProcessInfo.processInfo.systemUptime > give_up) ok = NO;
        else usleep(5000);
    }
    if (ok) return 0;
    scrapTape();
    return 4;
}
double jam_level(void) { return loudness; }
// Whether the input is still delivering; it stops when unplugged.
uint64_t jam_hearing(void) { return !tape || NSProcessInfo.processInfo.systemUptime - lastHeard < 1; }

// --- Transport ---

static double elapsed(void) { return MAX(0, NSProcessInfo.processInfo.systemUptime-anchor); }
double jam_time(void) {
    if (!playing) return origin;
    double t = origin + elapsed();
    if (!looping) return t;
    queue(elapsed());
    return t < loopB ? t : loopA + fmod(t - loopA, loopB - loopA);
}
// The engine stops itself when the output device changes.
uint64_t jam_alive(void) { return !playing || !engine || engine.isRunning; }
// 0 start, 1 end, 2 on.
double jam_loop_info(uint64_t field) { return field == 0 ? loopA : field == 1 ? loopB : loopOn; }
uint64_t jam_loop(double a, double b, uint64_t on) {
    loopA = MAX(0, a);
    loopB = MAX(loopA, b);
    loopOn = on && loopB > loopA;
    return save() ? 0 : 1;
}
static void silence(void) {
    for (AVAudioPlayerNode *p in players) [p stop];
    [engine stop];
    engine = nil;
    players = files = nil;
}
uint64_t jam_stop(void) {
    playing = NO;
    silence();
    if (!tape) return 0;
    closeTape();
    NSDictionary *sample = describe(@(take));
    if (!sample) {
        if (!written) [NSFileManager.defaultManager removeItemAtURL:file(@(take)) error:nil];
        return 4;
    }
    [samples addObject:sample];
    NSUInteger lane = 0;
    for (NSDictionary *t in tracks) lane = MAX(lane, laneOf(t)+1);
    uint64_t result = jam_edit(0, samples.count-1, origin, lane);
    return tapeFailed ? 4 : result;
}
uint64_t jam_start(double at, uint64_t record) {
    if (record) {
        if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) return 6;
        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (auth == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {}];
            return 2;
        }
        if (auth != AVAuthorizationStatusAuthorized) return 3;
        take = NSDate.date.timeIntervalSince1970 * 1000;
        uint64_t problem = openTape();
        if (problem) return problem;
    }
    origin = at;
    // Takes record straight through; only playback loops.
    looping = loopOn && !record && at < loopB;
    players = [NSMutableArray new];
    files = [NSMutableArray new];
    @try {
        if (tracks.count) engine = [AVAudioEngine new];
        for (NSDictionary *t in tracks) {
            AVAudioFile *audio = [[AVAudioFile alloc] initForReading:file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]) error:nil];
            if (!audio) { scrapTape(); silence(); return 5; }
            AVAudioPlayerNode *p = [AVAudioPlayerNode new];
            [engine attachNode:p];
            [engine connect:p to:engine.mainMixerNode format:audio.processingFormat];
            p.volume = [t[@"mute"] boolValue] ? 0 : 1;
            [players addObject:p];
            [files addObject:audio];
        }
        if (engine && ![engine startAndReturnError:nil]) { scrapTape(); silence(); return 5; }
        schedule(0, at, looping ? loopB : INFINITY);
        queued = loopB - at;
        queue(0);
        anchor = NSProcessInfo.processInfo.systemUptime + 0.1;
        if (tape) goAt = anchor;
        AVAudioTime *begin = [AVAudioTime timeWithHostTime:[AVAudioTime hostTimeForSeconds:anchor]];
        for (AVAudioPlayerNode *p in players) [p playAtTime:begin];
    } @catch (NSException *e) {
        scrapTape(); silence(); return 5;
    }
    playing = YES;
    return 0;
}
// 0 waiting, 1 granted, 2 denied.
uint64_t jam_permission(void) {
    AVAuthorizationStatus a = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    return a == AVAuthorizationStatusNotDetermined ? 0 : (a == AVAuthorizationStatusAuthorized ? 1 : 2);
}

// --- Export ---

// Play `clips` (each @[url, start]) through an offline engine from zero to the end of the last one.
// Reports the loudest sample, and writes a WAV when `out` is given.
static BOOL render(NSArray<NSArray *> *clips, float gain, NSURL *out, float *peak) {
    @try {
        AVAudioEngine *mixer = [AVAudioEngine new];
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
        if (![mixer enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:format maximumFrameCount:4096 error:nil]) return NO;
        [mixer connect:mixer.mainMixerNode to:mixer.outputNode format:format];
        NSMutableArray<AVAudioPlayerNode *> *voices = [NSMutableArray new];
        NSMutableArray<AVAudioFile *> *sources = [NSMutableArray new];
        AVAudioFramePosition length = 0;
        for (NSArray *clip in clips) {
            AVAudioFile *audio = [[AVAudioFile alloc] initForReading:clip[0] error:nil];
            if (!audio) return NO;
            AVAudioPlayerNode *voice = [AVAudioPlayerNode new];
            [mixer attachNode:voice];
            [mixer connect:voice to:mixer.mainMixerNode format:audio.processingFormat];
            [voices addObject:voice];
            [sources addObject:audio];
            length = MAX(length, llround(([clip[1] doubleValue] + audio.length/audio.processingFormat.sampleRate)*44100));
        }
        if (![mixer startAndReturnError:nil]) return NO;
        for (NSUInteger i=0; i<voices.count; i++) {
            double rate = sources[i].processingFormat.sampleRate;
            [voices[i] scheduleFile:sources[i] atTime:[AVAudioTime timeWithSampleTime:llround([clips[i][1] doubleValue]*rate) atRate:rate] completionHandler:nil];
            [voices[i] playAtTime:[AVAudioTime timeWithSampleTime:0 atRate:rate]];
        }
        AVAudioFile *wav = nil;
        if (out) {
            wav = [[AVAudioFile alloc] initForWriting:out settings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@44100,
                AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@24, AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO}
                commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
            if (!wav) return NO;
        }
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
        while (mixer.manualRenderingSampleTime < length) @autoreleasepool {
            AVAudioFrameCount n = (AVAudioFrameCount)MIN(4096, length - mixer.manualRenderingSampleTime);
            if ([mixer renderOffline:n toBuffer:buf error:nil] != AVAudioEngineManualRenderingStatusSuccess || !buf.frameLength) return NO;
            for (AVAudioFrameCount i=0; i<buf.frameLength; i++) {
                *peak = MAX(*peak, fabsf(buf.floatChannelData[0][i]));
                buf.floatChannelData[0][i] *= gain;
            }
            if (wav && ![wav writeFromBuffer:buf error:nil]) return NO;
        }
        [mixer stop];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}
static BOOL mixdown(NSArray<NSArray *> *clips, NSURL *to) {
    // Written beside the destination first, so a failure leaves any older file alone.
    NSURL *temp = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:to create:YES error:nil];
    if (!temp) return NO;
    NSURL *part = [temp URLByAppendingPathComponent:@"mix.wav"];
    float peak = 0, same = 0;
    BOOL ok = NO;
    @autoreleasepool {
        // Layers can add up to more than a file can hold. Turn the whole mix down if so.
        ok = render(clips, 1, nil, &peak) && render(clips, peak > 0.999f ? 0.999f/peak : 1, part, &same);
    }
    ok = ok && rename(part.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
    [NSFileManager.defaultManager removeItemAtURL:temp error:nil];
    return ok;
}
// 0 idle or cancelled, 1 choosing a file, 2 writing, 3 done, 4 failed.
static atomic_ullong exporting;
uint64_t jam_exporting(void) { return exporting; }
// Ask where to save the day, then mix its unmuted clips there in the background.
void jam_export(void) {
    if (exporting == 1 || exporting == 2) return;
    NSMutableArray *clips = [NSMutableArray new];
    for (NSDictionary *t in tracks)
        if (![t[@"mute"] boolValue]) [clips addObject:@[file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]), t[@"start"]]];
    if (!clips.count) { exporting = 0; return; }
    exporting = 1;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = [NSString stringWithFormat:@"jamjamjam 2027-01-%02llu.wav", openDay];
    panel.allowedContentTypes = @[UTTypeWAV];
    panel.canCreateDirectories = YES;
    void (^chosen)(NSModalResponse) = ^(NSModalResponse answer) {
        if (answer != NSModalResponseOK) { exporting = 0; return; }
        NSURL *to = panel.URL;
        exporting = 2;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ exporting = mixdown(clips, to) ? 3 : 4; });
    };
    if (NSApp.mainWindow) [panel beginSheetModalForWindow:NSApp.mainWindow completionHandler:chosen];
    else [panel beginWithCompletionHandler:chosen];
}
