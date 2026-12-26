#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <CoreText/CoreText.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <fcntl.h>
#import <os/lock.h>
#import <stdatomic.h>
#import "master.h"

static NSDictionary *master;
static void prepareMaster(BOOL sameClips);

// Main-thread bridge. Track references are stable sample IDs (milliseconds).
static NSURL *folder;
static NSMutableArray *tracks, *samples, *history;
static AVAudioEngine *engine;
static double origin, anchor;
static uint64_t take;
static BOOL playing, loopOn;
// `opened` is false when the day could not be read, so nothing may overwrite it.
static BOOL opened;
static uint64_t openDay;
// The status chosen for each day, by index into `statuses()`. Zero follows the date.
static uint64_t chosenStatus[32];
static double loopA, loopB;
// The day's tempo, and how many beats make a bar.
static double bpm = 120;
static uint64_t beats = 4;
// Each clip has a number of its own for as long as it exists, which agents know it by.
static uint64_t nextClip;
// The file holding the day's artwork, beside the takes, and a pipe that wakes the interface.
static NSString *artName;
static int artPipe[2] = {-1, -1};
// How deep in the history each step taken by an agent is.
static NSMutableIndexSet *agentSteps;
static NSString *const manifest = @"session.plist";
static void loadSong(void);
static NSArray<NSNumber *> *hitSeconds(NSURL *url);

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
    return [@{@"master": master ?: masterDefaults(), @"tracks": tracks, @"samples": samples, @"status": statuses()[chosenStatus[openDay]],
        @"bpm": @(bpm), @"beats": @(beats), @"art": artName ?: @"",
        @"loop": @{@"start":@(loopA), @"end":@(loopB), @"on":@(loopOn)}}
        writeToURL:[folder URLByAppendingPathComponent:manifest] atomically:YES];
}
// A clip plays `length` seconds of its sample from `offset`. Without them it plays all of it.
static const double MIN_CLIP = 0.05;
static double fullOf(NSDictionary *t) { return [samples[[t[@"sample"] unsignedIntegerValue]][@"duration"] doubleValue]; }
static double offsetOf(NSDictionary *t) { return [t[@"offset"] doubleValue]; }
static double lengthOf(NSDictionary *t) { return t[@"length"] ? [t[@"length"] doubleValue] : fullOf(t); }
static NSUInteger laneOf(NSDictionary *t) { return [t[@"lane"] unsignedIntegerValue]; }
static NSDictionary *with(NSDictionary *t, NSDictionary *changes) {
    NSMutableDictionary *copy = [t mutableCopy];
    [copy addEntriesFromDictionary:changes];
    return copy;
}
// Close the gaps left when a lane loses its last clip.
static void closeGaps(NSMutableArray *clips) {
    NSMutableIndexSet *used = [NSMutableIndexSet new];
    for (NSDictionary *t in clips) [used addIndex:laneOf(t)];
    for (NSUInteger i=0; i<clips.count; i++)
        clips[i] = with(clips[i], @{@"lane":@([used countOfIndexesInRange:NSMakeRange(0, laneOf(clips[i]))])});
}
static void compact(void) { closeGaps(tracks); }
// Takes keep their numbers when others are removed. The list is in order of number.
static NSUInteger takeNumber(NSUInteger i) { return [samples[i][@"number"] unsignedIntegerValue]; }
static NSNumber *nextTake(void) { return @([samples.lastObject[@"number"] unsignedIntegerValue] + 1); }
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
// Mix settings live on the clips so undo, split and layer renumbering keep them together.
static double gainOf(NSDictionary *t) { return t[@"gain"] ? [t[@"gain"] doubleValue] : 0.0; }
static double fadeInOf(NSDictionary *t) { return t[@"fadeIn"] ? [t[@"fadeIn"] doubleValue] : 0.0; }
static double fadeOutOf(NSDictionary *t) { return t[@"fadeOut"] ? [t[@"fadeOut"] doubleValue] : 0.0; }
static double stretchOf(NSDictionary *t) { return t[@"stretch"] ? MAX(1.0/16.0, MIN(16.0, [t[@"stretch"] doubleValue])) : 1.0; }
static BOOL soloOf(NSDictionary *t) { return [t[@"solo"] boolValue]; }
static double laneGain(NSUInteger lane, NSUInteger except, double fallback) {
    for (NSUInteger i=0; i<tracks.count; i++)
        if (i != except && laneOf(tracks[i]) == lane) return gainOf(tracks[i]);
    return fallback;
}
static BOOL laneSolo(NSUInteger lane, NSUInteger except, BOOL fallback) {
    for (NSUInteger i=0; i<tracks.count; i++)
        if (i != except && laneOf(tracks[i]) == lane) return soloOf(tracks[i]);
    return fallback;
}
static BOOL anySoloIn(NSArray *list) {
    for (NSDictionary *t in list) if (soloOf(t)) return YES;
    return NO;
}
static BOOL clipAudible(NSDictionary *t, BOOL soloed) {
    return ![t[@"mute"] boolValue] && (!soloed || soloOf(t));
}
// Two clips are continuous when they meet on the same layer, sample and offset.
static BOOL continues(NSDictionary *a, NSDictionary *b) {
    if (laneOf(a) != laneOf(b) || [a[@"sample"] unsignedIntegerValue] != [b[@"sample"] unsignedIntegerValue]) return NO;
    if (fabs(stretchOf(a) - stretchOf(b)) > 1e-4) return NO;
    double end = [a[@"start"] doubleValue] + lengthOf(a), offset = offsetOf(a) + lengthOf(a) / stretchOf(a);
    return fabs([b[@"start"] doubleValue] - end) < 0.5 / 44100 && fabs(offsetOf(b) - offset) < 0.5 / 44100;
}
static BOOL continuesFromAny(NSArray *list, NSUInteger i) {
    for (NSUInteger k=0; k<list.count; k++) if (k != i && continues(list[k], list[i])) return YES;
    return NO;
}
static BOOL continuesToAny(NSArray *list, NSUInteger i) {
    for (NSUInteger k=0; k<list.count; k++) if (k != i && continues(list[i], list[k])) return YES;
    return NO;
}
// All session assets share one parent. JAM_SESSIONS isolates test runs from preferences.
static NSString *const libraryKey = @"SessionLibraryPath";
static NSString *defaultLibrary(void) { return [@"~/Music/jamjamjam" stringByExpandingTildeInPath]; }
static NSString *libraryPath(void) {
    NSString *override = NSProcessInfo.processInfo.environment[@"JAM_SESSIONS"];
    if (override.length) return override;
    return [NSUserDefaults.standardUserDefaults stringForKey:libraryKey] ?: defaultLibrary();
}
static NSURL *libraryDay(NSString *root, uint64_t day) {
    NSString *name = [NSString stringWithFormat:@"2027-01-%02llu", day];
    return [[NSURL fileURLWithPath:root isDirectory:YES] URLByAppendingPathComponent:name isDirectory:YES];
}
static NSURL *dayURL(uint64_t day) { return libraryDay(libraryPath(), day); }

// Validate before replacing the preference. Never create a missing custom root:
// it may be on a disconnected drive.
static BOOL prepareLibrary(NSString *root, uint64_t day) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *dir = libraryDay(root, day);
    BOOL createRoot = [root isEqual:defaultLibrary()] || NSProcessInfo.processInfo.environment[@"JAM_SESSIONS"].length;
    if (createRoot && ![fm createDirectoryAtURL:dir.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    BOOL directory = NO;
    if (![fm fileExistsAtPath:root isDirectory:&directory] || !directory || ![fm isReadableFileAtPath:root]) return NO;
    if (![fm fileExistsAtPath:dir.path] && ![fm createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:nil error:nil]) return NO;
    return [fm fileExistsAtPath:dir.path isDirectory:&directory] && directory &&
        [fm isReadableFileAtPath:dir.path] && [fm isWritableFileAtPath:dir.path];
}

static BOOL selectLibrary(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!path.isAbsolutePath || NSProcessInfo.processInfo.environment[@"JAM_SESSIONS"].length ||
        [fm fileExistsAtPath:[path stringByAppendingPathComponent:manifest]] || !prepareLibrary(path, openDay)) return NO;
    NSURL *session = [libraryDay(path, openDay) URLByAppendingPathComponent:manifest];
    if ([fm fileExistsAtPath:session.path] && ![NSDictionary dictionaryWithContentsOfURL:session]) return NO;
    if ([path isEqual:defaultLibrary()]) [NSUserDefaults.standardUserDefaults removeObjectForKey:libraryKey];
    else [NSUserDefaults.standardUserDefaults setObject:path forKey:libraryKey];
    return YES;
}

uint64_t jam_library_settings(void) {
    NSString *current = libraryPath();
    NSAlert *settings = [NSAlert new];
    settings.messageText = @"Session folder";
    if (NSProcessInfo.processInfo.environment[@"JAM_SESSIONS"].length) {
        settings.informativeText = [NSString stringWithFormat:@"%@\n\nJAM_SESSIONS sets the folder for this run. Launch without it to change your saved folder.", current];
        [settings runModal];
        return 0;
    }
    settings.informativeText = [NSString stringWithFormat:@"%@\n\nChoose the parent folder for all days, including recordings, arrangements, artwork and Koala songs. Switching folders leaves existing files in place.", current];
    [settings addButtonWithTitle:@"Choose Folder…"];
    [settings addButtonWithTitle:@"Cancel"];
    if (![current isEqual:defaultLibrary()]) [settings addButtonWithTitle:@"Use Default"];
    NSModalResponse action = [settings runModal];
    NSString *path = nil;
    if (action == NSAlertFirstButtonReturn) {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseDirectories = YES;
        panel.canChooseFiles = NO;
        panel.canCreateDirectories = YES;
        panel.allowsMultipleSelection = NO;
        panel.prompt = @"Use Folder";
        panel.message = @"Choose the folder that contains the dated session folders, or create a new one.";
        panel.directoryURL = [NSURL fileURLWithPath:current isDirectory:YES];
        if ([panel runModal] != NSModalResponseOK) return 0;
        path = panel.URL.path;
    } else if (action == NSAlertThirdButtonReturn) {
        path = defaultLibrary();
    } else return 0;

    if (opened && [path isEqual:current]) return 0;
    if (!selectLibrary(path)) {
        BOOL insideDay = [NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:manifest]];
        NSAlert *error = [NSAlert new];
        error.messageText = @"Cannot use this session folder";
        error.informativeText = insideDay ? @"Select the parent of this day’s folder." :
            @"Check that you can read and write the folder and that the current day’s session is readable.";
        [error runModal];
        return 0;
    }
    return 1;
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
    if (!prepareLibrary(libraryPath(), day)) return 1;
    NSURL *url = [folder URLByAppendingPathComponent:manifest];
    NSDictionary *data = [NSDictionary dictionaryWithContentsOfURL:url];
    if (!data && [NSFileManager.defaultManager fileExistsAtPath:url.path]) return 1;
    master = masterPatch(masterDefaults(), data[@"master"], NULL) ?: masterDefaults();
    tracks = [data[@"tracks"] mutableCopy] ?: [NSMutableArray new];
    samples = [data[@"samples"] mutableCopy] ?: [NSMutableArray new];
    // Sessions saved before samples could be removed numbered them by their place.
    for (NSUInteger i=0; i<samples.count; i++)
        if (!samples[i][@"number"]) samples[i] = with(samples[i], @{@"number":@(i ? takeNumber(i - 1) + 1 : 1)});
    history = [NSMutableArray new];
    chosenStatus[day] = statusIn(data);
    bpm = data[@"bpm"] ? MIN(300, MAX(20, [data[@"bpm"] doubleValue])) : 120;
    beats = data[@"beats"] ? MIN(12, MAX(1, [data[@"beats"] unsignedIntegerValue])) : 4;
    loopA = [data[@"loop"][@"start"] doubleValue];
    loopB = [data[@"loop"][@"end"] doubleValue];
    loopOn = [data[@"loop"][@"on"] boolValue] && loopB > loopA;
    artName = [data[@"art"] isKindOfClass:NSString.class] && [data[@"art"] length] ? data[@"art"] : nil;
    if (artName && ![NSFileManager.defaultManager fileExistsAtPath:[folder URLByAppendingPathComponent:artName].path]) artName = nil;
    // Sessions saved before lanes existed had one clip per track.
    for (NSUInteger i=0; i<tracks.count; i++)
        if (!tracks[i][@"lane"]) tracks[i] = with(tracks[i], @{@"lane":@(i)});
    agentSteps = [NSMutableIndexSet new];
    nextClip = 1;
    for (NSDictionary *t in tracks) nextClip = MAX(nextClip, [t[@"id"] unsignedLongLongValue] + 1);
    for (NSUInteger i=0; i<tracks.count; i++)
        if (!tracks[i][@"id"]) tracks[i] = with(tracks[i], @{@"id":@(nextClip++)});
    opened = YES;
    prepareMaster(NO);
    loadSong();
    return 0;
}
// 0 beats per minute, 1 beats per bar.
double jam_tempo(uint64_t field) { return field == 0 ? bpm : beats; }
uint64_t jam_set_tempo(double perMinute, uint64_t perBar) {
    bpm = perMinute;
    beats = perBar;
    return save() ? 0 : 1;
}

// Blood has no pinch input. Add pinches up here, and nudge it with a key nobody types.
static double pinched = 1, pinchX;
void jam_watch_pinch(void) {
    static id watcher;
    if (watcher) return;
    watcher = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMagnify handler:^NSEvent *(NSEvent *event) {
        NSWindow *window = event.window ?: NSApp.mainWindow;
        // Koala has a window of its own.
        if (!window || [window.delegate isKindOfClass:NSClassFromString(@"KoalaCloser")]) return event;
        pinched *= MAX(0.2, 1 + event.magnification);
        pinchX = event.locationInWindow.x;
        [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:event.locationInWindow
            modifierFlags:NSEventModifierFlagControl|NSEventModifierFlagOption|NSEventModifierFlagShift
            timestamp:event.timestamp windowNumber:window.windowNumber context:nil characters:@"" charactersIgnoringModifiers:@""
            isARepeat:NO keyCode:111] atStart:NO]; // F12
        return nil;
    }];
}
// 0 how much the fingers have spread since last asked, 1 where they are in the window.
double jam_pinch(uint64_t field) {
    if (field == 1) return pinchX;
    double spread = pinched;
    pinched = 1;
    return spread;
}

// Make Departure Mono available to this process. It sits in the bundle, or in fonts/ when run from the project.
uint64_t jam_load_font(void) {
    NSString *name = @"DepartureMono-Regular";
    NSURL *url = [NSBundle.mainBundle URLForResource:name withExtension:@"otf"];
    if (!url) url = [NSURL fileURLWithPath:[NSString stringWithFormat:@"fonts/%@.otf", name]];
    return CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, NULL);
}
void jam_reveal(void) { [NSWorkspace.sharedWorkspace openURL:folder]; }

// --- Day artwork and file drops ---

static void artPipeReady(void) {
    if (artPipe[0] >= 0) return;
    if (pipe(artPipe)) { artPipe[0] = artPipe[1] = -1; return; }
    fcntl(artPipe[0], F_SETFL, O_NONBLOCK);
    fcntl(artPipe[1], F_SETFL, O_NONBLOCK);
}
uint64_t jam_art_bell(void) {
    artPipeReady();
    return (uint64_t)(int64_t)artPipe[0];
}
void jam_art_seen(void) {
    if (artPipe[0] < 0) return;
    char room[64];
    while (read(artPipe[0], room, sizeof room) > 0) {}
}
static void artChanged(void) {
    artPipeReady();
    if (artPipe[1] >= 0) write(artPipe[1], "!", 1);
}
static BOOL isImageURL(NSURL *url) {
    if (!url.isFileURL || !url.path.length) return NO;
    UTType *type = [UTType typeWithFilenameExtension:url.pathExtension.lowercaseString];
    if (!type) {
        id found = [url resourceValuesForKeys:@[NSURLContentTypeKey] error:nil][NSURLContentTypeKey];
        if ([found isKindOfClass:UTType.class]) type = found;
    }
    return type && [type conformsToType:UTTypeImage] && [NSFileManager.defaultManager isReadableFileAtPath:url.path];
}
static BOOL storeArtData(NSData *data, NSString *ext) {
    if (!opened || !folder || !data.length) return NO;
    UTType *type = [UTType typeWithFilenameExtension:ext.lowercaseString];
    if (!type || ![type conformsToType:UTTypeImage]) type = UTTypePNG;
    NSString *use = type.preferredFilenameExtension.lowercaseString ?: @"png";
    NSString *name = [NSString stringWithFormat:@"art.%@", use];
    NSURL *dest = [folder URLByAppendingPathComponent:name];
    if (![data writeToURL:dest atomically:YES]) return NO;
    NSString *old = artName;
    artName = name;
    if (!save()) { artName = old; return NO; }
    if (old && ![old isEqualToString:name]) {
        [NSFileManager.defaultManager removeItemAtURL:[folder URLByAppendingPathComponent:old] error:nil];
    }
    return YES;
}
// Commit the empty cover first. Only trash image copies named by storeArtData.
uint64_t jam_remove_art(void) {
    if (!opened || !folder) return 1;
    if (!artName) return 0;
    NSString *old = artName;
    artName = nil;
    if (!save()) { artName = old; return 1; }
    if (![old.stringByDeletingPathExtension isEqual:@"art"]) return 18;
    NSURL *copy = [folder URLByAppendingPathComponent:old];
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files fileExistsAtPath:copy.path]) return 0;
    if (![[files attributesOfItemAtPath:copy.path error:nil].fileType isEqual:NSFileTypeRegular] ||
        !isImageURL(copy) || ![files trashItemAtURL:copy resultingItemURL:nil error:nil]) return 18;
    return 0;
}
static BOOL adoptArtFile(NSURL *src) {
    NSData *data = [NSData dataWithContentsOfURL:src];
    return data ? storeArtData(data, src.pathExtension) : NO;
}
static BOOL adoptArtImage(NSImage *img) {
    if (!img) return NO;
    NSData *tiff = img.TIFFRepresentation;
    NSBitmapImageRep *rep = tiff ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
    NSData *png = rep ? [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] : nil;
    return png ? storeArtData(png, @"png") : NO;
}
static BOOL pasteboardHasImage(NSPasteboard *pb) {
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    for (NSURL *url in urls) if (isImageURL(url)) return YES;
    return [NSImage canInitWithPasteboard:pb];
}
static NSDragOperation dropEntered(id self, SEL _cmd, id<NSDraggingInfo> sender) {
    (void)self; (void)_cmd;
    return opened && pasteboardHasImage(sender.draggingPasteboard) ? NSDragOperationCopy : NSDragOperationNone;
}
static BOOL dropPrepare(id self, SEL _cmd, id<NSDraggingInfo> sender) {
    (void)self; (void)_cmd;
    return opened && pasteboardHasImage(sender.draggingPasteboard);
}
static BOOL dropPerform(id self, SEL _cmd, id<NSDraggingInfo> sender) {
    (void)self; (void)_cmd;
    if (!opened) return NO;
    @autoreleasepool {
        NSPasteboard *pb = sender.draggingPasteboard;
        NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
        for (NSURL *url in urls) if (isImageURL(url)) {
            BOOL ok = adoptArtFile(url);
            if (ok) artChanged();
            return ok;
        }
        NSImage *img = [[NSImage alloc] initWithPasteboard:pb];
        if (img) {
            BOOL ok = adoptArtImage(img);
            if (ok) artChanged();
            return ok;
        }
        return NO;
    }
}
static void addDropMethod(Class cls, SEL sel, IMP imp, const char *kind) {
    const char *types = [[NSString stringWithFormat:@"%s@:@", kind] UTF8String];
    if (!class_addMethod(cls, sel, imp, types)) class_replaceMethod(cls, sel, imp, types);
}
static void installDropWindow(NSWindow *win) {
    static const void *key = &key;
    if (!win || !win.contentView || objc_getAssociatedObject(win, key)) return;
    objc_setAssociatedObject(win, key, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSView *target = win.contentView;
    for (NSView *sub in win.contentView.subviews) {
        if ([NSStringFromClass(sub.class) containsString:@"Metal"]) { target = sub; break; }
    }
    [target registerForDraggedTypes:@[NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg", @"public.heic", @"public.image"]];
    Class cls = target.class;
    addDropMethod(cls, @selector(draggingEntered:), (IMP)dropEntered, @encode(NSDragOperation));
    addDropMethod(cls, @selector(draggingUpdated:), (IMP)dropEntered, @encode(NSDragOperation));
    addDropMethod(cls, @selector(prepareForDragOperation:), (IMP)dropPrepare, @encode(BOOL));
    addDropMethod(cls, @selector(performDragOperation:), (IMP)dropPerform, @encode(BOOL));
}
void jam_watch_drop(void) {
    static BOOL watching = NO;
    if (!watching) {
        watching = YES;
        void (^scan)(NSNotification *) = ^(NSNotification *note) { installDropWindow(note.object); };
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeMainNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:scan];
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:scan];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (NSWindow *w in NSApp.windows) installDropWindow(w);
        });
    }
    for (NSWindow *w in NSApp.windows) installDropWindow(w);
}
// Cover-crop the day's artwork into a fixed square of straight-alpha sRGB RGBA.
uint64_t jam_art_rgba(uint8_t *out, uint64_t cap) {
    static const int side = 256;
    if (!opened || !folder || !artName || !out || cap < (uint64_t)side * side * 4) return 0;
    NSURL *url = [folder URLByAppendingPathComponent:artName];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return 0;
    NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
        (id)kCGImageSourceCreateThumbnailWithTransform:@YES,
        (id)kCGImageSourceThumbnailMaxPixelSize:@(side * 2)};
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!img) return 0;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(out, side, side, 8, side * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) { CGImageRelease(img); return 0; }
    CGContextSetRGBFillColor(ctx, 7.0/255.0, 7.0/255.0, 10.0/255.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, side, side));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    size_t iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
    double scale = MAX((double)side / iw, (double)side / ih);
    double dw = iw * scale, dh = ih * scale;
    CGContextDrawImage(ctx, CGRectMake((side - dw) / 2.0, (side - dh) / 2.0, dw, dh), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    return 1;
}
uint64_t jam_count(uint64_t bin) { return bin == 0 ? tracks.count : bin == 1 ? samples.count : history.count; }
double jam_info(uint64_t i, uint64_t field) {
    if (field == 4) return [samples[i][@"duration"] doubleValue];
    if (field == 9) return takeNumber(i);
    NSDictionary *t = tracks[i];
    if (field == 0) return [t[@"start"] doubleValue];
    if (field == 1) return [t[@"sample"] doubleValue];
    if (field == 2) return [t[@"mute"] boolValue];
    if (field == 5) return laneOf(t);
    if (field == 6) return offsetOf(t);
    if (field == 8) return [t[@"id"] doubleValue];
    if (field == 10) return fadeInOf(t);
    if (field == 11) return fadeOutOf(t);
    if (field == 12) return gainOf(t);
    if (field == 13) return soloOf(t) ? 1.0 : 0.0;
    if (field == 14) return stretchOf(t);
    return lengthOf(t);
}
// Where the clip with this number is, or the number of clips if it is gone.
uint64_t jam_find(uint64_t number) {
    NSUInteger i = 0;
    while (i < tracks.count && [tracks[i][@"id"] unsignedLongLongValue] != number) i++;
    return i;
}
double jam_peak(uint64_t sample, uint64_t index) {
    NSData *data = samples[sample][@"peaks"];
    return index < data.length ? ((const uint8_t *)data.bytes)[index] / 255.0 : 0;
}
static NSDictionary *describe(NSNumber *number, NSURL *url) {
    AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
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
// Cut clip i in two at `at`. The second part joins the end of the list.
static void split(NSUInteger i, double at) {
    NSDictionary *t = tracks[i];
    double rate = [[AVAudioFile alloc] initForReading:file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]) error:nil].processingFormat.sampleRate ?: 44100;
    // On a whole frame, so that the parts meet exactly.
    double stretch = stretchOf(t);
    double start = [t[@"start"] doubleValue], first = llround((at - start)*rate)/rate, rest = lengthOf(t) - first;
    if (first < MIN_CLIP || rest < MIN_CLIP) return;
    // A fade belongs to an outside edge, so the cut between the parts has none.
    tracks[i] = with(t, @{@"offset":@(offsetOf(t)), @"length":@(first), @"fadeOut":@0});
    [tracks addObject:with(t, @{@"id":@(nextClip++), @"start":@(start + first), @"offset":@(offsetOf(t) + first / stretch), @"length":@(rest), @"fadeIn":@0})];
}
static void addClip(uint64_t sample, double at, NSUInteger lane) {
    [tracks addObject:@{@"id":@(nextClip++), @"sample":@(sample), @"start":@(at), @"lane":@(lane), @"mute":@(laneMuted(lane, NSNotFound, NO)),
        @"gain":@(laneGain(lane, NSNotFound, 0.0)), @"solo":@(laneSolo(lane, NSNotFound, NO))}];
}
// Note the arrangement as it is, to come back to.
static void rememberState(BOOL agent, NSDictionary *settings) {
    if (agent) [agentSteps addIndex:history.count];
    else [agentSteps removeIndex:history.count];
    [history addObject:@{@"tracks":[tracks copy], @"master":settings}];
}
static void remember(BOOL agent) {
    rememberState(agent,master);
}
// Recorded and imported takes are mono at RATE. Stream short blocks on a
// serial worker so UI stalls cannot starve playback. No file I/O on the
// render thread, and no mutable session data on the worker.
enum { RATE = 44100, CHUNK = 1024, AHEAD = 4, HISTORY = 16 };
typedef int64_t Frame;
@interface Voice : NSObject {
@public
    AVAudioFile *audio;
    NSURL *url;
    Frame start, end, offset, length;
    Frame fadeIn, fadeOut;
    double gain;
}
@end
// Every clip gets a few milliseconds of fade at a hard edge so cuts do not click.
static const Frame EDGE_FADE = 176;
static inline double clipGainAt(Voice *v, Frame pos) {
    double g = v->gain;
    if (v->fadeIn > 0 && pos < v->fadeIn) g *= (double)pos / (double)v->fadeIn;
    Frame tail = (v->end - v->start) - 1 - pos;
    if (v->fadeOut > 0 && tail < v->fadeOut) g *= (double)MAX(tail, 0) / (double)v->fadeOut;
    return g;
}
// Read the clip's sound for one chunk and return the frames to add, with gain and fades applied.
static Frame readVoice(Voice *v, AVAudioPCMBuffer *scratch, Frame base, Frame count, float *out) {
    Frame first = MAX(base, v->start), last = MIN(base + count, v->end);
    if (first >= last) return 0;
    Frame skip = v->offset + (first - v->start);
    if (v->audio.framePosition != skip) v->audio.framePosition = skip;
    if (![v->audio readIntoBuffer:scratch frameCount:(AVAudioFrameCount)(last-first) error:nil]
        || scratch.frameLength != last-first) return -1;
    float *src = scratch.floatChannelData[0];
    for (Frame j = 0; j < last-first; j++) {
        Frame pos = first - v->start + j;
        out[first-base + j] += src[j] * (float)clipGainAt(v, pos);
    }
    return last - first;
}
@implementation Voice
@end

typedef struct { Frame from, a, b; } Span;
static Frame frameAt(Span span, Frame delta) {
    Frame t = span.from + delta;
    return span.b > span.a && t >= span.b ? span.a + (t - span.b) % (span.b - span.a) : t;
}

@interface Playback : NSObject {
@public
    dispatch_queue_t worker;
    AVAudioPlayerNode *player;
    AVAudioPCMBuffer *scratch;
    NSArray<Voice *> *voices;
    NSData *masterAudio, *previousAudio;
    BOOL transitioning;
    Span next, history[HISTORY];
    Frame blocks;
    _Atomic bool failed;
}
- (void)enqueue;
@end
@implementation Playback
- (instancetype)init {
    if ((self = [super init])) {
        worker = dispatch_queue_create("jam.playback", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        player = [AVAudioPlayerNode new];
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
        scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:CHUNK];
    }
    return self;
}
- (void)enqueue {
    if (!player || failed) return;
    @try {
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:scratch.format frameCapacity:CHUNK];
        buffer.frameLength = CHUNK;
        float *out = buffer.floatChannelData[0];
        memset(out, 0, CHUNK * sizeof(float));
        history[blocks % HISTORY] = next;
        for (Frame i = 0; i < CHUNK;) {
            Frame from = frameAt(next, i), count = CHUNK - i;
            if (next.b > next.a) count = MIN(count, next.b - from);
            // Read the live mix only if one side of this transition needs it.
            if (!masterAudio || (transitioning && !previousAudio)) for (Voice *v in voices) {
                if (readVoice(v, scratch, from, count, out + i) < 0) { failed = true; return; }
            }
            // Crossfade edits and bypass over one block, including across a loop boundary.
            if (masterAudio || transitioning) {
                const float *before = previousAudio.bytes, *after = masterAudio.bytes;
                Frame oldEnd = previousAudio.length/sizeof(float), newEnd = masterAudio.length/sizeof(float);
                for (Frame j=0; j<count; j++) {
                    Frame pos = from+j;
                    float raw = out[i+j];
                    float value = after ? (pos < newEnd ? after[pos] : 0) : raw;
                    if (transitioning) {
                        float old = before ? (pos < oldEnd ? before[pos] : 0) : raw;
                        value = old + (value-old)*(float)(i+j+1)/CHUNK;
                    }
                    out[i+j] = value;
                }
            }
            i += count;
        }
        previousAudio = nil;
        transitioning = NO;
        next.from = frameAt(next, CHUNK);
        blocks++;
        [player scheduleBuffer:buffer completionCallbackType:AVAudioPlayerNodeCompletionDataRendered
            completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
                dispatch_async(self->worker, ^{ [self enqueue]; });
            }];
    } @catch (NSException *e) { failed = true; }
}
@end
static Playback *playback;
static NSArray *clipPlan(void);
static Frame planFrames(NSArray<NSDictionary *> *plan);
static BOOL addPlanToBuffer(NSArray<NSDictionary *> *plan, float *dst, Frame total);
static BOOL writeWavSamples(NSURL *to, const float *x, Frame n);

// Only immutable buffers cross from the analysis queue to the playback worker.
// Each edit invalidates queued work, including a render from a different library.
// The app already wakes on this pipe for main-thread updates from workers.
static int bell[2] = {-1, -1};
static NSData *preview;
static NSDictionary *masterMeters;
static atomic_ullong renderVersion;
static int masterState; // 0 bypass/empty, 1 preparing, 2 ready, 3 failed

static NSData *renderMaster(NSArray *plan, NSDictionary *settings, NSDictionary **meters) {
    Frame count = planFrames(plan);
    if (count <= 0 || count > 15*60*RATE) return nil;
    float *data = calloc(count, sizeof(float));
    if (!data) return nil;
    if (!addPlanToBuffer(plan,data,count) || !(*meters = processMaster(data,count,settings))) {
        free(data);
        return nil;
    }
    return [NSData dataWithBytesNoCopy:data length:count*sizeof(float) freeWhenDone:YES];
}

static void publishPreview(NSData *data) {
    preview = data;
    Playback *p = playback;
    if (p) dispatch_sync(p->worker, ^{
        if (p->masterAudio == data) return;
        if (!p->transitioning) p->previousAudio = p->masterAudio;
        p->masterAudio = data;
        p->transitioning = p->previousAudio != data;
    });
}

static void prepareMaster(BOOL sameClips) {
    uint64_t version = ++renderVersion;
    masterMeters = nil;
    masterState = 0;
    BOOL enabled = [master[@"enabled"] boolValue];
    if (!sameClips || !enabled) publishPreview(nil);
    if (!enabled) return;
    NSArray *plan = clipPlan();
    if (!plan.count) return;
    masterState = 1;
    NSDictionary *settings = master;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("jam.master", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(queue, ^{
        if (version != renderVersion) return;
        @autoreleasepool {
            NSDictionary *meters = nil;
            NSData *data = renderMaster(plan,settings,&meters);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (version != renderVersion) return;
                publishPreview(data);
                masterMeters = meters;
                masterState = data ? 2 : 3;
                if (bell[1] >= 0) write(bell[1], "!", 1);
            });
        }
    });
}

double jam_master_value(uint64_t field) {
    if (field < MasterFields) return [master[MasterKeys[field]] doubleValue];
    switch (field) {
        case MasterFields: return masterState;
        case MasterFields+1: return [masterMeters[@"lufs_integrated"] doubleValue];
        case MasterFields+2: return [masterMeters[@"true_peak_dbtp"] doubleValue];
        case MasterFields+3: return [masterMeters[@"compression_reduction_db"] doubleValue];
        case MasterFields+4: return [masterMeters[@"limiter_reduction_db"] doubleValue];
        default: return 0;
    }
}

static uint64_t changeMaster(NSDictionary *settings, BOOL agent) {
    if (!settings || !opened) return 1;
    if ([settings isEqual:master]) return 0;
    NSDictionary *old = master;
    master = settings;
    if (!save()) { master = old; return 1; }
    rememberState(agent,old);
    prepareMaster(YES);
    return 0;
}

uint64_t jam_master_set(uint64_t field, double value) {
    if (field == MasterFields) return changeMaster(masterDefaults(),NO);
    if (field >= MasterFields) return 1;
    NSNumber *v = field < MasterBass ? (value ? @YES : @NO) : @(value);
    return changeMaster(masterPatch(master,@{MasterKeys[field]:v},NULL),NO);
}

static BOOL writeMaster(NSArray *plan, NSDictionary *settings, NSURL *url) {
    NSDictionary *meters = nil;
    NSData *result = renderMaster(plan,settings,&meters);
    return result && writeWavSamples(url,result.bytes,result.length/sizeof(float));
}

// Reuse open files across edits. Only the worker touches their read cursors.
// --- Time-stretched sample cache ---

static NSURL *stretchFolder(void) {
    static NSURL *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"jamjamjam-stretch"] isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    });
    return dir;
}
static NSURL *stretchCacheFile(NSURL *source, double stretch) {
    NSString *name = [NSString stringWithFormat:@"%llx-%@-%.4f.wav", (unsigned long long)source.path.hash, source.lastPathComponent, round(stretch * 10000) / 10000];
    return [stretchFolder() URLByAppendingPathComponent:name];
}
// Render a pitch-preserving time-stretched copy of `source` to a temporary WAV.
static NSURL *makeStretched(NSURL *source, double stretch) {
    AVAudioFile *from = [[AVAudioFile alloc] initForReading:source error:nil];
    if (!from || from.length <= 0 || from.processingFormat.sampleRate != RATE || from.processingFormat.channelCount != 1) return nil;
    NSURL *dest = stretchCacheFile(source, stretch);
    if ([NSFileManager.defaultManager fileExistsAtPath:dest.path]) return dest;
    NSString *part = [dest.path stringByAppendingFormat:@".%d.part", getpid()];
    [NSFileManager.defaultManager removeItemAtPath:part error:nil];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
    AVAudioEngine *mixer = [AVAudioEngine new];
    AVAudioPlayerNode *player = [AVAudioPlayerNode new];
    AVAudioUnitTimePitch *pitch = [AVAudioUnitTimePitch new];
    pitch.rate = (float)(1.0 / stretch);
    @try {
        [mixer attachNode:player];
        [mixer attachNode:pitch];
        [mixer connect:player to:pitch format:format];
        [mixer connect:pitch to:mixer.mainMixerNode format:format];
        [mixer connect:mixer.mainMixerNode to:mixer.outputNode format:format];
        if (![mixer enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:format maximumFrameCount:4096 error:nil]) return nil;
        if (![mixer startAndReturnError:nil]) return nil;
        [player scheduleSegment:from startingFrame:0 frameCount:from.length atTime:nil completionHandler:nil];
        [player play];
        AVAudioFile *wav = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:part] settings:@{
            AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@(RATE), AVNumberOfChannelsKey:@1,
            AVLinearPCMBitDepthKey:@32, AVLinearPCMIsFloatKey:@YES, AVLinearPCMIsBigEndianKey:@NO}
            commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
        if (!wav) { [mixer stop]; return nil; }
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
        Frame target = llround((double)from.length * stretch), written = 0;
        BOOL ok = YES;
        while (written < target) {
            AVAudioFrameCount want = (AVAudioFrameCount)MIN(4096, target - written);
            if ([mixer renderOffline:want toBuffer:buf error:nil] != AVAudioEngineManualRenderingStatusSuccess || buf.frameLength == 0) { ok = NO; break; }
            if (buf.frameLength > want) buf.frameLength = want;
            if (![wav writeFromBuffer:buf error:nil]) { ok = NO; break; }
            written += buf.frameLength;
        }
        wav = nil;
        [mixer stop];
        if (!ok || written <= 0) { [NSFileManager.defaultManager removeItemAtPath:part error:nil]; return nil; }
        if (![NSFileManager.defaultManager moveItemAtURL:[NSURL fileURLWithPath:part] toURL:dest error:nil]) {
            [NSFileManager.defaultManager removeItemAtPath:part error:nil];
            return [NSFileManager.defaultManager fileExistsAtPath:dest.path] ? dest : nil;
        }
        return dest;
    } @catch (NSException *e) {
        [mixer stop];
        [NSFileManager.defaultManager removeItemAtPath:part error:nil];
        return nil;
    }
}
static NSURL *stretchedURL(NSURL *source, double stretch, BOOL *ok) {
    if (ok) *ok = YES;
    if (fabs(stretch - 1.0) < 1e-4) return source;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    [lock lock];
    NSURL *out = nil;
    @try {
        NSURL *dest = stretchCacheFile(source, stretch);
        if ([NSFileManager.defaultManager fileExistsAtPath:dest.path]) out = dest;
        else out = makeStretched(source, stretch);
    } @finally {
        [lock unlock];
    }
    if (!out && ok) *ok = NO;
    return out;
}

static BOOL updateVoices(void) {
    Playback *p = playback;
    if (!p) return YES;
    NSMutableDictionary<NSURL *, Voice *> *files = [NSMutableDictionary new];
    for (Voice *v in p->voices) files[v->url] = v;
    NSMutableArray *voices = [NSMutableArray new];
    BOOL soloed = anySoloIn(tracks);
    for (NSUInteger i=0; i<tracks.count; i++) {
        NSDictionary *t = tracks[i];
        if (!clipAudible(t, soloed)) continue;
        NSURL *source = file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]);
        double stretch = stretchOf(t);
        BOOL stretchOK = NO;
        NSURL *url = stretchedURL(source, stretch, &stretchOK);
        if (!url) return NO;
        Voice *v = [Voice new], *old = files[url];
        v->url = url;
        if (old) {
            v->audio = old->audio;
            v->length = old->length;
        } else {
            AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
            if (!audio || audio.processingFormat.sampleRate != RATE || audio.processingFormat.channelCount != 1) return NO;
            v->audio = audio;
            v->length = audio.length;
            files[url] = v;
        }
        double start = [t[@"start"] doubleValue];
        v->start = llround(start * RATE);
        v->offset = llround(offsetOf(t) * RATE * stretch);
        v->end = MIN(llround((start + lengthOf(t)) * RATE), v->start + v->length - v->offset);
        Frame span = MAX(v->end - v->start, 0);
        Frame fin = llround(fadeInOf(t) * RATE), fout = llround(fadeOutOf(t) * RATE);
        if (!continuesFromAny(tracks, i)) fin = MAX(fin, EDGE_FADE);
        if (!continuesToAny(tracks, i)) fout = MAX(fout, EDGE_FADE);
        v->fadeIn = MIN(fin, span);
        v->fadeOut = MIN(fout, span);
        v->gain = pow(10, gainOf(t) / 20);
        [voices addObject:v];
    }
    dispatch_sync(p->worker, ^{ p->voices = voices; });
    return YES;
}

static uint64_t saveEdit(void) {
    prepareMaster(NO);
    BOOL ok = updateVoices();
    if (!save()) return 1;
    return ok ? 0 : 5;
}

// 0 add sample i, 1 remove clip i, 2 toggle mute on `lane`, 3 move clip i, 4 undo, 5 copy clip i,
// 6 split clip i at `at` (or every clip there, if there is no clip i), 7 crop clip i to `length`
// seconds of its sample from `offset`.
uint64_t jam_edit(uint64_t op, uint64_t i, double at, uint64_t lane, double offset, double length) {
    if (op == 4) {
        if (!history.count) return 0;
        master = history.lastObject[@"master"];
        tracks = [history.lastObject[@"tracks"] mutableCopy];
        [history removeLastObject];
        return saveEdit();
    }
    remember(NO);
    at = MAX(0, at);
    if (op == 0) addClip(i, at, lane);
    else if (op == 1) [tracks removeObjectAtIndex:i];
    else if (op == 5) [tracks addObject:with(tracks[i], @{@"id":@(nextClip++), @"start":@(at), @"lane":@(lane), @"mute":@(laneMuted(lane, NSNotFound, NO))})];
    else if (op == 6) {
        NSUInteger count = tracks.count;
        if (i < count) split(i, at);
        else for (NSUInteger k=0; k<count; k++) split(k, at);
    } else if (op == 7) {
        double stretch = stretchOf(tracks[i]);
        offset = MAX(0, MIN(offset, fullOf(tracks[i]) - MIN_CLIP / stretch));
        length = MIN(MAX(length, MIN_CLIP), (fullOf(tracks[i]) - offset) * stretch);
        tracks[i] = with(tracks[i], @{@"start":@(at), @"offset":@(offset), @"length":@(length)});
    }
    else if (op == 3) {
        BOOL mute = laneMuted(lane, i, [tracks[i][@"mute"] boolValue]);
        double gain = laneGain(lane, i, gainOf(tracks[i]));
        BOOL solo = laneSolo(lane, i, soloOf(tracks[i]));
        tracks[i] = with(tracks[i], @{@"start":@(at), @"lane":@(lane), @"mute":@(mute), @"gain":@(gain), @"solo":@(solo)});
    } else {
        BOOL mute = !laneMuted(lane, NSNotFound, NO);
        for (NSUInteger k=0; k<tracks.count; k++) {
            if (laneOf(tracks[k]) != lane) continue;
            tracks[k] = with(tracks[k], @{@"mute":@(mute)});
        }
    }
    compact();
    return saveEdit();
}

// --- Mix and fades ---

// Set a clip's fades in seconds. They never touch the recording.
uint64_t jam_clip_fade(uint64_t i, double fadeIn, double fadeOut) {
    if (!opened || i >= tracks.count) return 0;
    NSDictionary *t = tracks[i];
    double len = lengthOf(t);
    fadeIn = round(MAX(0, MIN(fadeIn, len)) * 1000) / 1000;
    fadeOut = round(MAX(0, MIN(fadeOut, len)) * 1000) / 1000;
    if (fabs(fadeIn - fadeInOf(t)) < 1e-9 && fabs(fadeOut - fadeOutOf(t)) < 1e-9) return 0;
    remember(NO);
    tracks[i] = with(t, @{@"fadeIn":@(fadeIn), @"fadeOut":@(fadeOut)});
    return saveEdit();
}
// Set a layer's volume in decibels, from -60 (silent) to +6.
uint64_t jam_layer_gain(uint64_t lane, double db) {
    if (!opened) return 1;
    db = round(MAX(-60, MIN(6, db)) * 10) / 10;
    BOOL any = NO, changed = NO;
    for (NSDictionary *t in tracks) if (laneOf(t) == lane) {
        any = YES;
        if (fabs(gainOf(t) - db) > 1e-9) changed = YES;
    }
    if (!any || !changed) return 0;
    remember(NO);
    for (NSUInteger k=0; k<tracks.count; k++)
        if (laneOf(tracks[k]) == lane) tracks[k] = with(tracks[k], @{@"gain":@(db)});
    return saveEdit();
}
// Solo or unsolo a layer.
uint64_t jam_layer_solo(uint64_t lane, uint64_t on) {
    if (!opened) return 1;
    BOOL want = on != 0, any = NO, changed = NO;
    for (NSDictionary *t in tracks) if (laneOf(t) == lane) {
        any = YES;
        if (soloOf(t) != want) changed = YES;
    }
    if (!any || !changed) return 0;
    remember(NO);
    for (NSUInteger k=0; k<tracks.count; k++)
        if (laneOf(tracks[k]) == lane) tracks[k] = with(tracks[k], @{@"solo":@(want)});
    return saveEdit();
}
// Set a clip's time stretch (1 original, smaller shrinks, larger stretches), its timeline length and start.
uint64_t jam_clip_stretch(uint64_t i, double stretch, double length, double start) {
    if (!opened || i >= tracks.count) return 0;
    NSDictionary *t = tracks[i];
    double maxStretch = 16.0, minStretch = 1.0 / 16.0;
    stretch = round(MAX(minStretch, MIN(maxStretch, stretch)) * 10000) / 10000;
    (void)length;
    double source = lengthOf(t) / stretchOf(t);
    double full = fullOf(t), from = offsetOf(t), available = (full - from) * stretch;
    if (available < MIN_CLIP) return 0;
    length = MIN(MAX(source * stretch, MIN_CLIP), available);
    if (start < 0) start = [t[@"start"] doubleValue];
    if (fabs(stretch - stretchOf(t)) < 1e-9 && fabs(length - lengthOf(t)) < 1e-9 && fabs(start - [t[@"start"] doubleValue]) < 1e-9) return 0;
    if (fabs(stretch - stretchOf(t)) > 1e-9) {
        BOOL ok = NO;
        stretchedURL(file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]), stretch, &ok);
        if (!ok) return 17;
    }
    remember(NO);
    tracks[i] = with(t, @{@"stretch":@(stretch), @"length":@(length), @"start":@(start)});
    return saveEdit();
}

// Chop clip i in place. div 0 cuts at detected hits; otherwise every `div` sixteenths.
uint64_t jam_chop(uint64_t i, uint64_t div) {
    if (!opened || i >= tracks.count) return 0;
    NSDictionary *t = tracks[i];
    double stretch = stretchOf(t);
    double start = [t[@"start"] doubleValue], off = offsetOf(t), len = lengthOf(t), end = start + len;
    NSMutableArray<NSNumber *> *cuts = [NSMutableArray new];
    if (div == 0) {
        NSArray<NSNumber *> *hits = hitSeconds(file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]));
        for (NSNumber *h in hits) {
            double at = start + (h.doubleValue - off) * stretch;
            if (at >= end - MIN_CLIP) break;
            if (at > start + MIN_CLIP) [cuts addObject:@(at)];
        }
    } else {
        double step = 15.0 * (double)div / bpm;
        if (step <= 0) return 0;
        double at = (floor((start + 1e-7) / step) + 1) * step;
        while (at < end - MIN_CLIP && cuts.count < 128) {
            if (at > start + MIN_CLIP) [cuts addObject:@(at)];
            at += step;
        }
    }
    NSMutableArray<NSNumber *> *kept = [NSMutableArray new];
    double last = start;
    for (NSNumber *n in cuts) {
        double c = n.doubleValue;
        if (c < start + MIN_CLIP || c > end - MIN_CLIP || c - last < MIN_CLIP) continue;
        [kept addObject:@(c)];
        last = c;
        if (kept.count >= 128) break;
    }
    if (!kept.count) return 0;
    remember(NO);
    for (NSNumber *cut in kept.reverseObjectEnumerator) split(i, cut.doubleValue);
    return saveEdit();
}

// The clips without those of sample i, counting later samples one place sooner.
static NSMutableArray *without(NSArray *clips, NSUInteger i) {
    NSMutableArray *left = [NSMutableArray new];
    for (NSDictionary *t in clips) {
        NSUInteger k = [t[@"sample"] unsignedIntegerValue];
        if (k != i) [left addObject:k > i ? with(t, @{@"sample":@(k - 1)}) : t];
    }
    closeGaps(left);
    return left;
}
// Remove sample i and its clips, from the history too, and put its WAV in the Trash.
// 16 means it is gone from the day but its WAV could not be moved.
uint64_t jam_remove_sample(uint64_t i) {
    if (!opened || i >= samples.count) return 0;
    NSMutableArray *hadSamples = samples, *hadTracks = tracks;
    NSURL *wav = file(samples[i][@"id"]);
    samples = [samples mutableCopy];
    [samples removeObjectAtIndex:i];
    tracks = without(tracks, i);
    if (!save()) {
        samples = hadSamples;
        tracks = hadTracks;
        return 1;
    }
    // Leave out steps that now change nothing, going back from the latest.
    NSMutableArray *steps = [NSMutableArray new];
    NSMutableArray<NSNumber *> *byAgent = [NSMutableArray new];
    NSArray *after = tracks;
    NSDictionary *afterMaster = master;
    for (NSUInteger k=history.count; k-- > 0;) {
        NSArray *step = without(history[k][@"tracks"], i);
        NSDictionary *priorMaster = history[k][@"master"];
        if ([step isEqual:after] && [priorMaster isEqual:afterMaster]) continue;
        [steps insertObject:@{@"tracks":step, @"master":priorMaster} atIndex:0];
        afterMaster = priorMaster;
        [byAgent insertObject:@([agentSteps containsIndex:k]) atIndex:0];
        after = step;
    }
    history = steps;
    agentSteps = [NSMutableIndexSet new];
    for (NSUInteger k=0; k<steps.count; k++) if (byAgent[k].boolValue) [agentSteps addIndex:k];
    prepareMaster(NO);
    BOOL ok = updateVoices();
    NSFileManager *files = NSFileManager.defaultManager;
    if ([files fileExistsAtPath:wav.path] && ![files trashItemAtURL:wav resultingItemURL:nil error:nil]) return 16;
    return ok ? 0 : 5;
}

// --- Inputs ---

static NSString *const inputKey = @"input", *const inputNameKey = @"inputName";
// Each entry is @[uid, name]. The first is the system default, with an empty uid.
static NSArray<NSArray<NSString *> *> *inputs;
// Stands in for a device uid when recording what Koala plays.
static NSString *const koalaInput = @"jamjamjam.koala";
static const AudioComponentDescription koalaKind = {kAudioUnitType_MusicDevice, 'KoaM', 'ElfA', 0, 0};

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
    if (AudioComponentFindNext(NULL, &koalaKind)) [found addObject:@[koalaInput, @"Koala Sampler"]];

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
static BOOL fromKoala(void) { return [chosen() isEqual:koalaInput]; }
uint64_t jam_from_koala(void) { return fromKoala(); }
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

static AudioQueueRef tape;
// Set while a take comes from Koala instead of `tape`. The lock covers the take's file.
static BOOL tapped;
static os_unfair_lock tapLock = OS_UNFAIR_LOCK_INIT;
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
// --- Koala ---

// The Koala Sampler plugin runs in a process of its own and plays through its own engine,
// so it keeps sounding while the transport stops and starts. Everything here is on the main
// thread except `tap`.
enum { OFF, OPENING, ON, NOT_OPENED, CRASHED };
static NSString *const songName = @"koala.plist";
static uint64_t koala;
static AVAudioEngine *koalaEngine;
static AVAudioUnit *koalaUnit;
static NSWindow *koalaWindow;
static NSTimer *koalaTimer;
static id koalaWatcher;
// `blank` is Koala with nothing in it. `settled` is the content last loaded or saved.
static NSDictionary *blank;
static NSArray *settled;
// The day's saved song could not be read, so nothing may overwrite it.
static BOOL songBad;
// Host time up to which Koala's sound has arrived.
static _Atomic double tapEnd;

static uint32_t little(const uint8_t *p, int n) {
    uint32_t value = 0;
    while (n--) value = value << 8 | p[n];
    return value;
}
// What a saved state holds, leaving out details that change by themselves such as file dates
// and free disk space. The state has a zip of settings, listed by checksum, and the samples.
static NSArray *content(NSDictionary *state) {
    NSData *zip = state[@"zipData"];
    if (![zip isKindOfClass:NSData.class] || zip.length < 22) return nil;
    const uint8_t *bytes = zip.bytes;
    NSUInteger end = zip.length - 22;
    while (end && little(bytes + end, 4) != 0x06054b50) end--;
    if (!end) return nil;
    NSMutableDictionary *entries = [NSMutableDictionary new];
    NSUInteger at = little(bytes + end + 16, 4);
    for (uint32_t left = little(bytes + end + 10, 2); left; left--) {
        if (at + 46 > end || little(bytes + at, 4) != 0x02014b50) return nil;
        NSUInteger length = little(bytes + at + 28, 2);
        if (at + 46 + length > end) return nil;
        NSString *name = [[NSString alloc] initWithBytes:bytes + at + 46 length:length encoding:NSUTF8StringEncoding];
        if (name && ![name isEqual:@"song.json"] && ![name isEqual:@"editor.json"]) entries[name] = @(little(bytes + at + 16, 4));
        at += 46 + length + little(bytes + at + 30, 2) + little(bytes + at + 32, 2);
    }
    return @[entries, state[@"samples"] ?: @[]];
}
// Save Koala's song beside the open day's takes if it has changed.
static BOOL keepSong(void) {
    if (koala != ON || !opened || songBad) return YES;
    NSDictionary *state = koalaUnit.AUAudioUnit.fullState;
    NSArray *now = content(state);
    if (!now) return NO;
    if ([now isEqual:settled]) return YES;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (![data writeToURL:[folder URLByAppendingPathComponent:songName] options:NSDataWritingAtomic error:nil]) return NO;
    settled = now;
    return YES;
}
// Put the open day's song in Koala, or an empty one.
static void loadSong(void) {
    songBad = NO;
    if (koala != ON) return;
    NSURL *url = [folder URLByAppendingPathComponent:songName];
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:url];
    if (!content(state)) {
        songBad = [NSFileManager.defaultManager fileExistsAtPath:url.path];
        state = blank;
    }
    if (![content(state) isEqual:settled]) koalaUnit.AUAudioUnit.fullState = state;
    settled = content(koalaUnit.AUAudioUnit.fullState);
}
static void tap(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    double now = NSProcessInfo.processInfo.systemUptime;
    double begin = when.hostTimeValid ? [AVAudioTime secondsForHostTime:when.hostTime] : now - (double)buffer.frameLength/RATE;
    const float *left = buffer.floatChannelData[0], *right = buffer.floatChannelData[buffer.format.channelCount - 1];
    os_unfair_lock_lock(&tapLock);
    if (tapped) {
        double go = goAt;
        for (UInt32 at=0; at<buffer.frameLength; at+=CHUNK) {
            int16_t mono[CHUNK];
            UInt32 frames = MIN(CHUNK, buffer.frameLength - at);
            float top = 0;
            for (UInt32 i=0; i<frames; i++) {
                float x = MAX(-1, MIN(1, (left[at+i] + right[at+i])/2));
                top = MAX(top, fabsf(x));
                mono[i] = lrintf(x*32767);
            }
            loudness = MAX(top, loudness*0.8f);
            if (go > 0) keep(mono, frames, begin + (double)at/RATE, go);
        }
        lastHeard = now;
        tapEnd = begin + (double)buffer.frameLength/RATE;
    }
    os_unfair_lock_unlock(&tapLock);
}
// Let go of Koala without saving.
static void dropKoala(uint64_t why) {
    koala = why;
    [koalaTimer invalidate];
    koalaTimer = nil;
    if (koalaWatcher) [NSNotificationCenter.defaultCenter removeObserver:koalaWatcher];
    koalaWatcher = nil;
    koalaWindow.delegate = nil;
    [koalaWindow orderOut:nil];
    koalaWindow.contentViewController = nil;
    koalaWindow = nil;
    @try { [koalaEngine stop]; } @catch (NSException *e) {}
    koalaEngine = nil;
    koalaUnit = nil;
    blank = nil;
    settled = nil;
}
// Save the song and close Koala.
uint64_t jam_koala_off(void) {
    if (!keepSong()) return 1;
    dropKoala(OFF);
    return 0;
}
uint64_t jam_koala_keep(void) { return keepSong() ? 0 : 1; }
uint64_t jam_koala(void) {
    // Nothing announces that Koala's process has died, but asking it anything then fails.
    Float64 latency = 0;
    UInt32 size = sizeof latency;
    if (koala == ON && AudioUnitGetProperty(koalaUnit.audioUnit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size)) dropKoala(CRASHED);
    return koala;
}
uint64_t jam_koala_found(void) { return AudioComponentFindNext(NULL, &koalaKind) != NULL; }
uint64_t jam_koala_bad(void) { return koala == ON && songBad; }

@interface KoalaCloser : NSObject <NSWindowDelegate>
@end
@implementation KoalaCloser
// Closing the window turns Koala off, unless that would cost a take or the song.
- (BOOL)windowShouldClose:(NSWindow *)window {
    if (tapped || !keepSong()) { NSBeep(); return NO; }
    dropKoala(OFF);
    return NO;
}
@end
static KoalaCloser *closer;

static void showKoala(NSViewController *view, NSWindow *beside) {
    koalaWindow = [NSWindow windowWithContentViewController:view];
    koalaWindow.styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    koalaWindow.releasedWhenClosed = NO;
    koalaWindow.title = @"Koala Sampler";
    closer = closer ?: [KoalaCloser new];
    koalaWindow.delegate = closer;
    [koalaWindow center];
    NSRect room = (beside.screen ?: NSScreen.mainScreen).visibleFrame, frame = koalaWindow.frame;
    if (beside) {
        // Beside the main window if there is room, otherwise over its right edge.
        frame.origin.x = MIN(NSMaxX(beside.frame) + 8, NSMaxX(room) - frame.size.width);
        frame.origin.y = MAX(NSMaxY(beside.frame) - frame.size.height, NSMinY(room));
        [koalaWindow setFrameOrigin:frame.origin];
    }
    [koalaWindow makeKeyAndOrderFront:nil];
}
static BOOL wireKoala(void) {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:2];
    @try {
        koalaEngine = [AVAudioEngine new];
        [koalaEngine attachNode:koalaUnit];
        [koalaEngine connect:koalaUnit to:koalaEngine.mainMixerNode format:format];
        [koalaUnit installTapOnBus:0 bufferSize:CHUNK format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) { tap(buffer, when); }];
        return [koalaEngine startAndReturnError:nil];
    } @catch (NSException *e) { return NO; }
}
static void watchKoala(void) {
    // Headphones came or went. A take in progress ends there, since the sound has a gap.
    koalaWatcher = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:koalaEngine queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        os_unfair_lock_lock(&tapLock);
        if (tapped) lastHeard = 0;
        os_unfair_lock_unlock(&tapLock);
        if (!tapped) [koalaEngine startAndReturnError:nil];
    }];
    // A crash then costs a minute at most. Saving can stutter, so not during playback.
    koalaTimer = [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *timer) { if (!playing) keepSong(); }];
}
// Open Koala, or bring its window forward.
void jam_koala_show(void) {
    if (koala == OPENING) return;
    if (koala == ON) {
        [koalaWindow deminiaturize:nil];
        [koalaWindow makeKeyAndOrderFront:nil];
        return;
    }
    koala = OPENING;
    NSWindow *beside = NSApp.mainWindow;
    [AVAudioUnit instantiateWithComponentDescription:koalaKind options:kAudioComponentInstantiation_LoadOutOfProcess completionHandler:^(AVAudioUnit *unit, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Quitting may have come first.
            if (koala != OPENING) return;
            koalaUnit = unit;
            if (!unit || !wireKoala()) { dropKoala(NOT_OPENED); return; }
            [unit.AUAudioUnit requestViewControllerWithCompletionHandler:^(NSViewController *view) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (koala != OPENING || koalaUnit != unit) return;
                    blank = unit.AUAudioUnit.fullState;
                    settled = content(blank);
                    if (!view || !settled) { dropKoala(NOT_OPENED); return; }
                    koala = ON;
                    watchKoala();
                    if (opened) loadSong();
                    showKoala(view, beside);
                });
            }];
        });
    }];
}

// --- Takes ---

static void closeTape(void) {
    if (tapped) {
        // Sound arrives in batches, so let the one being played now come in.
        double now = NSProcessInfo.processInfo.systemUptime;
        while (tapEnd < now && NSProcessInfo.processInfo.systemUptime < now + 0.25) usleep(5000);
        os_unfair_lock_lock(&tapLock);
        tapped = NO;
        os_unfair_lock_unlock(&tapLock);
        // It stays stopped after an output change until the take is over.
        if (koala == ON && !koalaEngine.isRunning) [koalaEngine startAndReturnError:nil];
    }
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
static uint64_t awaitSound(BOOL ok) {
    double give_up = NSProcessInfo.processInfo.systemUptime + 3;
    while (ok && lastHeard == 0) {
        if (NSProcessInfo.processInfo.systemUptime > give_up) ok = NO;
        else usleep(5000);
    }
    if (ok) return 0;
    scrapTape();
    return 4;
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
    if (fromKoala()) {
        if (koala != ON) { jam_koala_show(); return 10; }
        if (!koalaEngine.isRunning && ![koalaEngine startAndReturnError:nil]) return 4;
        if (AudioFileCreateWithURL((__bridge CFURLRef)file(@(take)), kAudioFileWAVEType, &format, kAudioFileFlags_EraseFile, &tapeFile)) return 4;
        os_unfair_lock_lock(&tapLock);
        tapped = YES;
        os_unfair_lock_unlock(&tapLock);
        return awaitSound(YES);
    }
    if (AudioQueueNewInput(&format, heard, NULL, NULL, NULL, 0, &tape)) { tape = NULL; return 4; }
    CFStringRef device = (__bridge CFStringRef)uid;
    BOOL ok = (!uid.length || !AudioQueueSetProperty(tape, kAudioQueueProperty_CurrentDevice, &device, sizeof device))
        && !AudioFileCreateWithURL((__bridge CFURLRef)file(@(take)), kAudioFileWAVEType, &format, kAudioFileFlags_EraseFile, &tapeFile);
    for (int i=0; ok && i<8; i++) {
        AudioQueueBufferRef buffer;
        ok = !AudioQueueAllocateBuffer(tape, CHUNK*2, &buffer) && !AudioQueueEnqueueBuffer(tape, buffer, 0, NULL);
    }
    return awaitSound(ok && !AudioQueueStart(tape, NULL));
}
double jam_level(void) { return loudness; }
// Whether the input is still delivering; it stops when unplugged.
uint64_t jam_hearing(void) { return !(tape || tapped) || NSProcessInfo.processInfo.systemUptime - lastHeard < 1; }

// --- Transport ---

double jam_time(void) {
    if (!playing) return origin;
    double elapsed = MAX(0, NSProcessInfo.processInfo.systemUptime - anchor);
    Playback *p = playback;
    if (!p || tape || tapped) return origin + elapsed;
    // Report the audible block with its original loop settings, even if
    // upcoming blocks have already been assigned a different region.
    Frame frame = llround(elapsed * RATE);
    __block Frame head;
    dispatch_sync(p->worker, ^{
        Frame block = MIN(p->blocks - 1, frame / CHUNK);
        block = MAX(block, p->blocks - HISTORY);
        head = frameAt(p->history[block % HISTORY], MAX(0, frame - block * CHUNK));
    });
    return (double)head / RATE;
}
// A device change can be retried; a failed file read needs user attention.
uint64_t jam_alive(void) {
    if (!playing || !engine) return 1;
    return playback->failed ? 2 : engine.isRunning;
}

static void updateLoop(void) {
    Playback *p = playback;
    if (!p || tape || tapped) return;
    Frame a = llround(loopA * RATE), b = loopOn ? llround(loopB * RATE) : 0;
    dispatch_sync(p->worker, ^{
        p->next.a = a;
        p->next.b = b;
        if (b > a && p->next.from >= b) p->next.from = a;
    });
}

// Hear a sample by itself, apart from the timeline.
static AVAudioPlayer *listener;
void jam_hush(void) {
    [listener stop];
    listener = nil;
}
uint64_t jam_listen(uint64_t i) {
    jam_hush();
    listener = [[AVAudioPlayer alloc] initWithContentsOfURL:file(samples[i][@"id"]) error:nil];
    return [listener play] ? 0 : 5;
}
uint64_t jam_listening(void) { return listener.playing; }

double jam_loop_info(uint64_t field) { return field == 0 ? loopA : field == 1 ? loopB : loopOn; }
uint64_t jam_loop(double a, double b, uint64_t on) {
    loopA = MAX(0, a);
    loopB = MAX(loopA, b);
    loopOn = on && loopB > loopA;
    updateLoop();
    return save() ? 0 : 1;
}
static void silence(void) {
    Playback *p = playback;
    if (p) dispatch_sync(p->worker, ^{
        AVAudioPlayerNode *node = p->player;
        p->player = nil; // Ignore completions delivered by stop.
        [node stop];
    });
    [engine stop];
    engine = nil;
    playback = nil;
}
uint64_t jam_stop(void) {
    playing = NO;
    silence();
    if (!tape && !tapped) return 0;
    closeTape();
    NSDictionary *sample = describe(@(take), file(@(take)));
    if (!sample) {
        if (!written) [NSFileManager.defaultManager removeItemAtURL:file(@(take)) error:nil];
        return 4;
    }
    [samples addObject:with(sample, @{@"number":nextTake()})];
    NSUInteger lane = 0;
    for (NSDictionary *t in tracks) lane = MAX(lane, laneOf(t)+1);
    uint64_t result = jam_edit(0, samples.count-1, origin, lane, 0, 0);
    return tapeFailed ? 4 : result;
}
uint64_t jam_start(double at, uint64_t record) {
    // Koala needs no microphone access.
    if (record && !fromKoala()) {
        if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) return 6;
        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (auth == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {}];
            return 2;
        }
        if (auth != AVAuthorizationStatusAuthorized) return 3;
    }
    if (record) {
        take = NSDate.date.timeIntervalSince1970 * 1000;
        uint64_t problem = openTape();
        if (problem) return problem;
    }
    origin = at;
    @try {
        if (tracks.count) {
            engine = [AVAudioEngine new];
            Playback *p = playback = [Playback new];
            p->masterAudio = preview;
            p->next.from = llround(at * RATE);
            updateLoop();
            [engine attachNode:p->player];
            [engine connect:p->player to:engine.mainMixerNode format:p->scratch.format];
            if (!updateVoices() || ![engine startAndReturnError:nil]) { scrapTape(); silence(); return 5; }
            dispatch_sync(p->worker, ^{
                for (int i = 0; i < AHEAD; i++) [p enqueue];
            });
            if (p->failed) { scrapTape(); silence(); return 5; }
        }
        anchor = NSProcessInfo.processInfo.systemUptime + 0.1;
        if (tape || tapped) goAt = anchor;
        if (playback) [playback->player playAtTime:[AVAudioTime timeWithHostTime:[AVAudioTime hostTimeForSeconds:anchor]]];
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

// Mix `clips` (planned with url, start, offset, length, fades, gain and seam flags) from zero to the end of the last one.
// Reports the loudest sample, and writes a WAV when `out` is given.
static BOOL render(NSArray<NSDictionary *> *clips, float gain, NSURL *out, float *peak) {
    @try {
        if (!clips.count) return NO;
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
        NSMutableArray<Voice *> *voices = [NSMutableArray new];
        Frame length = 0;
        for (NSDictionary *plan in clips) {
            double stretch = plan[@"stretch"] ? [plan[@"stretch"] doubleValue] : 1.0;
            BOOL stretchOK = NO;
            NSURL *url = stretchedURL(plan[@"url"], stretch, &stretchOK);
            if (!url) return NO;
            AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
            if (!audio || audio.processingFormat.sampleRate != RATE || audio.processingFormat.channelCount != 1) return NO;
            Voice *v = [Voice new];
            v->audio = audio;
            v->start = llround([plan[@"start"] doubleValue] * RATE);
            v->offset = llround([plan[@"offset"] doubleValue] * RATE * stretch);
            v->end = MIN(llround(([plan[@"start"] doubleValue] + [plan[@"length"] doubleValue]) * RATE), v->start + audio.length - v->offset);
            if (v->end <= v->start) continue;
            Frame span = v->end - v->start;
            Frame fin = llround([plan[@"fadeIn"] doubleValue] * RATE), fout = llround([plan[@"fadeOut"] doubleValue] * RATE);
            if (![plan[@"skipIn"] boolValue]) fin = MAX(fin, EDGE_FADE);
            if (![plan[@"skipOut"] boolValue]) fout = MAX(fout, EDGE_FADE);
            v->fadeIn = MIN(fin, span);
            v->fadeOut = MIN(fout, span);
            v->gain = pow(10, [plan[@"gainDb"] doubleValue] / 20);
            length = MAX(length, v->end);
            [voices addObject:v];
        }
        if (length <= 0) return NO;
        AVAudioFile *wav = nil;
        if (out) {
            wav = [[AVAudioFile alloc] initForWriting:out settings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@44100,
                AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@24, AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO}
                commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
            if (!wav) return NO;
        }
        AVAudioPCMBuffer *mixed = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
        AVAudioPCMBuffer *scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
        for (Frame base = 0; base < length; base += 4096) {
            Frame n = MIN(4096, length - base);
            mixed.frameLength = n;
            float *dst = mixed.floatChannelData[0];
            memset(dst, 0, n * sizeof(float));
            for (Voice *v in voices) {
                if (v->end <= base || v->start >= base + n) continue;
                if (readVoice(v, scratch, base, n, dst) < 0) return NO;
            }
            for (Frame j=0; j<n; j++) {
                *peak = MAX(*peak, fabsf(dst[j]));
                dst[j] *= gain;
            }
            if (wav && ![wav writeFromBuffer:mixed error:nil]) return NO;
        }
        wav = nil;
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}
extern BOOL writeVisualizer(NSURL *wav, NSURL *movie, NSUInteger day, NSURL *art);
static BOOL mixdown(NSArray<NSDictionary *> *clips, NSURL *to, NSUInteger videoDay, NSURL *art, NSDictionary *settings) {
    // Written beside the destination first, so a failure leaves any older file alone.
    NSURL *temp = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:to create:YES error:nil];
    if (!temp) return NO;
    NSURL *part = [temp URLByAppendingPathComponent:@"mix.wav"];
    float peak = 0, same = 0;
    BOOL ok = NO;
    @autoreleasepool {
        // Layers can add up to more than a file can hold. Turn the whole mix down if so.
        ok = [settings[@"enabled"] boolValue] ? writeMaster(clips,settings,part) :
            render(clips, 1, nil, &peak) && render(clips, peak > 0.999f ? 0.999f/peak : 1, part, &same);
    }
    if (ok && videoDay) {
        NSURL *movie = [temp URLByAppendingPathComponent:@"visualizer.mp4"];
        ok = writeVisualizer(part, movie, videoDay, art);
        part = movie;
    }
    ok = ok && rename(part.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
    [NSFileManager.defaultManager removeItemAtURL:temp error:nil];
    return ok;
}
// A snapshot of every audible clip, safe to render off the main thread.
static NSArray *clipPlan(void) {
    BOOL soloed = anySoloIn(tracks);
    NSMutableArray *clips = [NSMutableArray new];
    for (NSUInteger i=0; i<tracks.count; i++) {
        NSDictionary *t = tracks[i];
        if (!clipAudible(t, soloed)) continue;
        [clips addObject:@{@"url":file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]),
            @"start":@([t[@"start"] doubleValue]), @"offset":@(offsetOf(t)), @"length":@(lengthOf(t)),
            @"fadeIn":@(fadeInOf(t)), @"fadeOut":@(fadeOutOf(t)), @"gainDb":@(gainOf(t)),
            @"stretch":@(stretchOf(t)), @"skipIn":@(continuesFromAny(tracks, i)), @"skipOut":@(continuesToAny(tracks, i)),
            @"layer":@(laneOf(t) + 1)}];
    }
    return clips;
}
// 0 idle or cancelled, 1 choosing a file, 2 writing, 3 done, 4 failed.
static atomic_ullong exporting;
uint64_t jam_exporting(void) { return exporting; }
// Ask where to save the day, then mix its unmuted clips there in the background.
void jam_export(uint64_t video) {
    if (exporting == 1 || exporting == 2) return;
    NSArray *clips = clipPlan();
    if (!clips.count) { exporting = 0; return; }
    exporting = 1;
    NSSavePanel *panel = [NSSavePanel savePanel];
    NSUInteger day = openDay;
    NSDictionary *settings = master;
    NSURL *art = video && artName ? [folder URLByAppendingPathComponent:artName] : nil;
    panel.nameFieldStringValue = [NSString stringWithFormat:@"jamjamjam 2027-01-%02lu.%@", day, video ? @"mp4" : @"wav"];
    panel.allowedContentTypes = @[video ? UTTypeMPEG4Movie : UTTypeWAV];
    panel.canCreateDirectories = YES;
    void (^chosen)(NSModalResponse) = ^(NSModalResponse answer) {
        if (answer != NSModalResponseOK) { exporting = 0; return; }
        NSURL *to = panel.URL;
        exporting = 2;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ exporting = mixdown(clips, to, video ? day : 0, art, settings) ? 3 : 4; });
    };
    if (NSApp.mainWindow) [panel beginSheetModalForWindow:NSApp.mainWindow completionHandler:chosen];
    else [panel beginWithCompletionHandler:chosen];
}

// --- Agents ---

// Tools for agents that connect to server.m. A call arrives on a thread of its own, waits here
// for the interface to take it, and changes the open day the way the controls do.
extern BOOL jam_serve(void);
extern void jam_serve_stop(void);
extern BOOL jam_serving(void);
extern NSString *jam_address(void);

// What the interface does with a call: nothing more, change the clips, catch up, loop, play or stop.
enum { NO_CALL, ANSWERED, REARRANGE, CATCH_UP, LOOP, PLAY, STOP };
enum { WAITING, TAKEN, GIVEN_UP };
static const double LATEST = 6*3600;
static const NSUInteger MOST_CLIPS = 128;

@interface AgentCall : NSObject {
@public
    NSString *name, *text;
    NSDictionary *args;
    dispatch_semaphore_t done;
    BOOL failed;
    int state; // Guarded by `calls`.
    // A sound file on its way in, or the sample to listen to.
    NSURL *url;
    NSDictionary *sample;
    // The mix snapshot and options for measure_mix and export_mix.
    NSArray *plan;
    NSDictionary *options;
}
@end
@implementation AgentCall
@end

static NSMutableArray<AgentCall *> *calls;
static AgentCall *call;
// What `call` would change the clips to, what they were, and how to say it.
static NSMutableArray *planned;
static NSArray *earlier;
static NSString *did;
static BOOL undoing;
static double callNumbers[3];

// --- What agents are told ---

static double tidy(double x) { return round(x*1e6)/1e6; }
static NSString *barAt(double t) {
    // Rounded to a thousandth of a beat, which is finer than anyone hears.
    long long n = llround(t*bpm/60*1000), beat = n/1000, part = n%1000;
    NSString *text = [NSString stringWithFormat:@"%lld:%lld", beat/(long long)beats + 1, beat%(long long)beats + 1];
    if (!part) return text;
    text = [text stringByAppendingFormat:@".%03lld", part];
    while ([text hasSuffix:@"0"]) text = [text substringToIndex:text.length - 1];
    return text;
}
static NSDictionary *moment(double t) { return @{@"seconds":@(tidy(t)), @"bar":barAt(t)}; }
static NSDictionary *clipFacts(NSDictionary *t) {
    double from = offsetOf(t);
    return @{@"clip":t[@"id"], @"sample":@(takeNumber([t[@"sample"] unsignedIntegerValue])), @"layer":@(laneOf(t) + 1),
        @"start":moment([t[@"start"] doubleValue]), @"length":@(tidy(lengthOf(t))), @"from":@(tidy(from)), @"to":@(tidy(from + lengthOf(t) / stretchOf(t))),
        @"stretch":@(tidy(stretchOf(t))), @"fade_in":@(tidy(fadeInOf(t))), @"fade_out":@(tidy(fadeOutOf(t))),
        @"gain_db":@(tidy(gainOf(t))), @"solo":@(soloOf(t))};
}
static NSString *say(NSDictionary *facts) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:facts options:NSJSONWritingSortedKeys|NSJSONWritingWithoutEscapingSlashes error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
static NSString *takeName(NSUInteger i) { return [NSString stringWithFormat:@"TAKE %02lu", takeNumber(i)]; }
static NSUInteger laneCount(void) {
    NSUInteger n = 0;
    for (NSDictionary *t in tracks) n = MAX(n, laneOf(t) + 1);
    return n;
}
static NSDictionary *dayFacts(uint64_t status, uint64_t sel, double head, BOOL recording) {
    NSMutableArray *layers = [NSMutableArray new], *bin = [NSMutableArray new];
    double end = 0;
    for (NSUInteger lane=0; lane<laneCount(); lane++) {
        NSMutableArray *clips = [NSMutableArray new];
        for (NSDictionary *t in tracks) if (laneOf(t) == lane) {
            [clips addObject:clipFacts(t)];
            end = MAX(end, [t[@"start"] doubleValue] + lengthOf(t));
        }
        [clips sortUsingComparator:^(NSDictionary *a, NSDictionary *b) { return [a[@"start"][@"seconds"] compare:b[@"start"][@"seconds"]]; }];
        [layers addObject:@{@"layer":@(lane + 1), @"muted":@(laneMuted(lane, NSNotFound, NO)), @"gain_db":@(tidy(laneGain(lane, NSNotFound, 0.0))), @"solo":@(laneSolo(lane, NSNotFound, NO)), @"clips":clips}];
    }
    for (NSUInteger i=0; i<samples.count; i++) {
        NSUInteger used = 0;
        for (NSDictionary *t in tracks) used += [t[@"sample"] unsignedIntegerValue] == i;
        [bin addObject:@{@"sample":@(takeNumber(i)), @"name":takeName(i), @"length":@(tidy([samples[i][@"duration"] doubleValue])), @"clips":@(used)}];
    }
    return @{@"day":@(openDay), @"date":[NSString stringWithFormat:@"2027-01-%02llu", openDay],
        @"status":@{@"now":status < statuses().count ? statuses()[status] : @"", @"chosen_by":chosenStatus[openDay] ? @"user or agent" : @"date"},
        @"tempo":@{@"bpm":@(bpm), @"beats_per_bar":@(beats)}, @"end":moment(end),
        @"transport":@{@"state":recording ? @"recording" : playing ? @"playing" : @"stopped", @"playhead":moment(head)},
        @"loop":@{@"on":@(loopOn), @"start":moment(loopA), @"end":moment(loopB)},
        @"master":master, @"master_status":@[@"bypassed_or_empty",@"preparing",@"ready",@"failed"][masterState],
        @"master_meters":masterMeters ?: NSNull.null,
        @"selected_clip":sel < tracks.count ? tracks[sel][@"id"] : NSNull.null, @"layers":layers, @"samples":bin, @"art":artName ?: NSNull.null};
}

// --- What agents say ---

static NSString *number(id value, double *out) {
    if (![value isKindOfClass:NSNumber.class] || !isfinite([value doubleValue])) return @"is not a number";
    *out = [value doubleValue];
    return nil;
}
// A place on the timeline: seconds, or bar:beat counted from 1.
static NSString *position(id value, double *out) {
    double t = 0;
    if ([value isKindOfClass:NSNumber.class]) t = [value doubleValue];
    else if ([value isKindOfClass:NSString.class]) {
        NSArray<NSString *> *parts = [value componentsSeparatedByString:@":"];
        double read[2] = {0, 0};
        BOOL ok = parts.count <= 2;
        for (NSUInteger i=0; ok && i<parts.count; i++) {
            NSScanner *scanner = [NSScanner scannerWithString:parts[i]];
            ok = [scanner scanDouble:&read[i]] && scanner.isAtEnd;
        }
        if (ok && parts.count == 2) {
            ok = read[0] >= 1 && read[0] == floor(read[0]) && read[1] >= 1 && read[1] < beats + 1;
            t = ((read[0] - 1)*beats + read[1] - 1)*60/bpm;
        } else t = read[0];
        if (!ok) return [NSString stringWithFormat:@"\"%@\" is not a position. Use seconds such as \"4.5\", or bar:beat such as \"3:1\", with beats from 1 up to %llu", value, beats];
    } else return @"is not a position. Use seconds such as \"4.5\", or bar:beat such as \"3:1\"";
    if (!isfinite(t) || t < 0 || t > LATEST) return @"is outside the day, which runs from 0 to 6 hours";
    *out = t;
    return nil;
}
static NSString *listed(id value, NSString *what, NSUInteger most) {
    if (![value isKindOfClass:NSArray.class] || ![value count]) return [NSString stringWithFormat:@"`%@` must be a list with something in it.", what];
    return [value count] > most ? [NSString stringWithFormat:@"`%@` holds at most %lu.", what, most] : nil;
}
static NSString *clipIn(id value, NSUInteger *i) {
    double n = 0;
    if (!number(value, &n) && n >= 1 && n < 1e15) {
        *i = jam_find(n);
        if (*i < tracks.count) return nil;
    }
    return [NSString stringWithFormat:@"There is no clip %@. Read the day again; it may have been removed.", value];
}
static NSString *sampleIn(id value, NSUInteger *i) {
    double n = 0;
    *i = samples.count;
    if (!number(value, &n)) for (*i=0; *i<samples.count && takeNumber(*i) != n;) ++*i;
    if (*i == samples.count) return [NSString stringWithFormat:@"There is no sample %@. Read the day again; it may have been removed.", value];
    if ([NSFileManager.defaultManager isReadableFileAtPath:file(samples[*i][@"id"]).path]) return nil;
    return [NSString stringWithFormat:@"The WAV file of %@ is missing from the day's folder.", takeName(*i)];
}
// A layer counted from 1. Numbers past the last make new layers.
static NSString *layerIn(id value, NSUInteger last, NSUInteger *lane) {
    double n = 0;
    if (number(value, &n) || n < 1 || n > last || n != floor(n)) return [NSString stringWithFormat:@"`layer` must be a whole number from 1 to %lu.", last];
    *lane = n - 1;
    return nil;
}
static NSString *plural(NSUInteger n, NSString *what) { return [NSString stringWithFormat:@"%lu %@%@", n, what, n == 1 ? @"" : @"s"]; }

// --- The tools ---

// Each of these works on `tracks` as if it were the real thing; `plan` puts the original back.
static NSString *placeClips(NSDictionary *args) {
    NSString *wrong = listed(args[@"clips"], @"clips", 64);
    if (wrong) return wrong;
    NSUInteger had = tracks.count, layers = laneCount(), fresh = layers;
    for (NSDictionary *item in args[@"clips"]) {
        if (![item isKindOfClass:NSDictionary.class]) return @"Each of `clips` must be an object.";
        NSUInteger i = 0, lane = fresh;
        if ((wrong = sampleIn(item[@"sample"], &i))) return wrong;
        if (item[@"layer"]) { if ((wrong = layerIn(item[@"layer"], layers + 16, &lane))) return wrong; }
        // Without a layer, each entry gets a new one below everything so far.
        fresh = MAX(fresh, lane + 1);
        double full = [samples[i][@"duration"] doubleValue], from = 0, to = full;
        if (item[@"from"] && (wrong = number(item[@"from"], &from))) return [@"`from` " stringByAppendingFormat:@"%@.", wrong];
        if (item[@"to"] && (wrong = number(item[@"to"], &to))) return [@"`to` " stringByAppendingFormat:@"%@.", wrong];
        // Lengths are given to a millionth, so the end may be a hair past the sample's own.
        if (to > full && to < full + 0.001) to = full;
        if (from < 0 || to > full || to - from < MIN_CLIP) return [NSString stringWithFormat:@"`from` and `to` are seconds within %@, which is %g long, at least %g apart.", takeName(i), tidy(full), MIN_CLIP];
        id spots = [item[@"at"] isKindOfClass:NSArray.class] ? item[@"at"] : item[@"at"] ? @[item[@"at"]] : nil;
        if ((wrong = listed(spots, @"at", MOST_CLIPS))) return wrong;
        for (id spot in spots) {
            double at = 0;
            if ((wrong = position(spot, &at))) return [NSString stringWithFormat:@"`at` %@.", wrong];
            if (tracks.count >= MOST_CLIPS) return [NSString stringWithFormat:@"A day takes at most %lu clips from agents.", MOST_CLIPS];
            addClip(i, at, lane);
            if (item[@"from"] || item[@"to"]) tracks[tracks.count - 1] = with(tracks.lastObject, @{@"offset":@(from), @"length":@(to - from)});
        }
    }
    did = [NSString stringWithFormat:@"Placed %@.", plural(tracks.count - had, @"clip")];
    return nil;
}
static NSString *moveClips(NSDictionary *args) {
    NSString *wrong = listed(args[@"moves"], @"moves", MOST_CLIPS);
    if (wrong) return wrong;
    NSUInteger layers = laneCount();
    for (NSDictionary *item in args[@"moves"]) {
        if (![item isKindOfClass:NSDictionary.class]) return @"Each of `moves` must be an object.";
        NSUInteger i = 0;
        if ((wrong = clipIn(item[@"clip"], &i))) return wrong;
        double at = [tracks[i][@"start"] doubleValue];
        NSUInteger lane = laneOf(tracks[i]);
        BOOL mute = [tracks[i][@"mute"] boolValue];
        if (!item[@"at"] && !item[@"layer"]) return @"Each of `moves` needs `at`, `layer` or both.";
        if (item[@"at"] && (wrong = position(item[@"at"], &at))) return [NSString stringWithFormat:@"`at` %@.", wrong];
        if (item[@"layer"]) {
            if ((wrong = layerIn(item[@"layer"], layers + 16, &lane))) return wrong;
            mute = laneMuted(lane, i, mute);
        }
        tracks[i] = with(tracks[i], @{@"start":@(at), @"lane":@(lane), @"mute":@(mute)});
    }
    did = [NSString stringWithFormat:@"Moved %@.", plural([args[@"moves"] count], @"clip")];
    return nil;
}
static NSString *cropClip(NSDictionary *args) {
    NSUInteger i = 0;
    NSString *wrong = clipIn(args[@"clip"], &i);
    if (wrong) return wrong;
    NSDictionary *t = tracks[i];
    double stretch = stretchOf(t);
    double start = [t[@"start"] doubleValue], a = start, b = start + lengthOf(t);
    if (!args[@"start"] && !args[@"end"]) return @"Give `start`, `end` or both.";
    if (args[@"start"] && (wrong = position(args[@"start"], &a))) return [NSString stringWithFormat:@"`start` %@.", wrong];
    if (args[@"end"] && (wrong = position(args[@"end"], &b))) return [NSString stringWithFormat:@"`end` %@.", wrong];
    // The sound there is on the timeline, cropped or not.
    double first = start - offsetOf(t) * stretch, last = first + fullOf(t) * stretch;
    a = MAX(a, MAX(0, first));
    b = MIN(b, last);
    if (b - a < MIN_CLIP) return [NSString stringWithFormat:@"That leaves nothing. The sound of this clip runs from %g to %g seconds on the timeline.", tidy(MAX(0, first)), tidy(last)];
    tracks[i] = with(t, @{@"start":@(a), @"offset":@(MAX(0, offsetOf(t) + (a - start) / stretch)), @"length":@(b - a)});
    did = [NSString stringWithFormat:@"Cropped a clip of %@.", takeName([t[@"sample"] unsignedIntegerValue])];
    return nil;
}
static NSString *splitClip(NSDictionary *args) {
    NSUInteger i = 0, had = tracks.count;
    NSString *wrong = clipIn(args[@"clip"], &i) ?: listed(args[@"at"], @"at", MOST_CLIPS);
    if (wrong) return wrong;
    NSMutableArray<NSNumber *> *cuts = [NSMutableArray new];
    for (id spot in args[@"at"]) {
        double at = 0;
        if ((wrong = position(spot, &at))) return [NSString stringWithFormat:@"`at` %@.", wrong];
        [cuts addObject:@(at)];
    }
    if (had + cuts.count > MOST_CLIPS) return [NSString stringWithFormat:@"A day takes at most %lu clips from agents.", MOST_CLIPS];
    // From the last cut back, so the clip itself keeps shrinking towards its start.
    [cuts sortUsingComparator:^(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
    for (NSNumber *cut in cuts) {
        NSUInteger count = tracks.count;
        split(i, cut.doubleValue);
        if (tracks.count == count) return [NSString stringWithFormat:@"%g seconds is not inside the clip, or leaves a part shorter than %g seconds. Nothing was split.", tidy(cut.doubleValue), MIN_CLIP];
    }
    did = [NSString stringWithFormat:@"Split a clip of %@ into %lu.", takeName([tracks[i][@"sample"] unsignedIntegerValue]), tracks.count - had + 1];
    return nil;
}
static NSString *layerGain(NSDictionary *args) {
    NSUInteger lane = 0;
    NSString *wrong = nil;
    if (!tracks.count) return @"There are no layers yet.";
    if ((wrong = layerIn(args[@"layer"], laneCount(), &lane))) return wrong;
    double db = 0;
    if (![args[@"gain_db"] isKindOfClass:NSNumber.class] || number(args[@"gain_db"], &db)) return @"`gain_db` must be a number from -60 to 6.";
    db = round(MAX(-60, MIN(6, db)) * 10) / 10;
    for (NSUInteger k=0; k<tracks.count; k++) if (laneOf(tracks[k]) == lane) tracks[k] = with(tracks[k], @{@"gain":@(db)});
    did = [NSString stringWithFormat:@"Set layer %lu volume to %g dB.", lane + 1, db];
    return nil;
}
static NSString *layerSolo(NSDictionary *args) {
    NSUInteger lane = 0;
    NSString *wrong = nil;
    if (!tracks.count) return @"There are no layers yet.";
    if ((wrong = layerIn(args[@"layer"], laneCount(), &lane))) return wrong;
    if (![args[@"soloed"] isKindOfClass:NSNumber.class]) return @"`soloed` must be true or false.";
    BOOL solo = [args[@"soloed"] boolValue];
    for (NSUInteger k=0; k<tracks.count; k++) if (laneOf(tracks[k]) == lane) tracks[k] = with(tracks[k], @{@"solo":@(solo)});
    did = [NSString stringWithFormat:@"%@ layer %lu.", solo ? @"Soloed" : @"Unsoloed", lane + 1];
    return nil;
}
static NSString *clipFade(NSDictionary *args) {
    NSUInteger i = 0;
    NSString *wrong = clipIn(args[@"clip"], &i);
    if (wrong) return wrong;
    if (!args[@"fade_in"] && !args[@"fade_out"]) return @"Give `fade_in`, `fade_out` or both, in seconds.";
    NSDictionary *t = tracks[i];
    double len = lengthOf(t), fin = fadeInOf(t), fout = fadeOutOf(t), value = 0;
    if (args[@"fade_in"]) {
        if (number(args[@"fade_in"], &value) || value < 0 || value > len) return [NSString stringWithFormat:@"`fade_in` must be from 0 to %g seconds.", tidy(len)];
        fin = value;
    }
    if (args[@"fade_out"]) {
        if (number(args[@"fade_out"], &value) || value < 0 || value > len) return [NSString stringWithFormat:@"`fade_out` must be from 0 to %g seconds.", tidy(len)];
        fout = value;
    }
    tracks[i] = with(t, @{@"fadeIn":@(fin), @"fadeOut":@(fout)});
    did = [NSString stringWithFormat:@"Set a clip of %@ to fade in %g s and out %g s.", takeName([t[@"sample"] unsignedIntegerValue]), fin, fout];
    return nil;
}
static NSString *stretchClip(NSDictionary *args) {
    NSUInteger i = 0;
    NSString *wrong = clipIn(args[@"clip"], &i);
    if (wrong) return wrong;
    NSDictionary *t = tracks[i];
    double source = lengthOf(t) / stretchOf(t), factor = stretchOf(t), start = [t[@"start"] doubleValue];
    BOOL loop = NO;
    if (args[@"loop"]) {
        if (![args[@"loop"] isKindOfClass:NSNumber.class]) return @"`loop` must be true or false.";
        loop = [args[@"loop"] boolValue];
    }
    if (!loop && !args[@"bars"] && !args[@"stretch"]) return @"Give `bars`, `stretch` or `loop`: true.";
    if (source <= 0) return @"This clip has no sound to stretch.";
    if (loop) {
        if (loopB <= loopA) return @"There is no loop region set.";
        factor = (loopB - loopA) / source;
        start = loopA;
    } else if (args[@"bars"]) {
        double bars = 0;
        if (![args[@"bars"] isKindOfClass:NSNumber.class] || number(args[@"bars"], &bars) || bars < 1 || bars > 64 || bars != floor(bars)) return @"`bars` must be a whole number from 1 to 64.";
        factor = bars * beats * 60.0 / bpm / source;
    } else if (args[@"stretch"]) {
        double value = 0;
        if (![args[@"stretch"] isKindOfClass:NSNumber.class] || number(args[@"stretch"], &value) || value < 0.0625 || value > 16) return @"`stretch` must be a number from 0.0625 to 16 (1 is original).";
        factor = value;
    }
    factor = round(MAX(1.0 / 16, MIN(16.0, factor)) * 10000) / 10000;
    double length = source * factor;
    if (length < MIN_CLIP) return @"That would make the clip too short.";
    if (fabs(factor - stretchOf(t)) > 1e-9) {
        BOOL ok = NO;
        stretchedURL(file(samples[[t[@"sample"] unsignedIntegerValue]][@"id"]), factor, &ok);
        if (!ok) return @"That sample could not be time-stretched.";
    }
    tracks[i] = with(t, @{@"stretch":@(factor), @"length":@(length), @"start":@(start)});
    did = [NSString stringWithFormat:@"Stretched a clip of %@ to %.2fx.", takeName([t[@"sample"] unsignedIntegerValue]), factor];
    return nil;
}
static NSString *deleteClips(NSDictionary *args) {
    NSString *wrong = listed(args[@"clips"], @"clips", MOST_CLIPS);
    if (wrong) return wrong;
    NSMutableIndexSet *gone = [NSMutableIndexSet new];
    for (id value in args[@"clips"]) {
        NSUInteger i = 0;
        if ((wrong = clipIn(value, &i))) return wrong;
        [gone addIndex:i];
    }
    [tracks removeObjectsAtIndexes:gone];
    did = [NSString stringWithFormat:@"Removed %@.", plural(gone.count, @"clip")];
    return nil;
}
// Try a change on a copy of the clips. Nothing happens to the real ones until `jam_agent_apply`.
static uint64_t plan(NSString *(^change)(void), NSString **wrong) {
    NSMutableArray *real = tracks;
    earlier = [real copy];
    tracks = [real mutableCopy];
    *wrong = change();
    if (!*wrong) compact();
    planned = tracks;
    tracks = real;
    return REARRANGE;
}
static uint64_t begin(uint64_t busy, uint64_t status, uint64_t sel, double head, NSString **wrong) {
    NSString *name = call->name;
    NSDictionary *args = call->args;
    if (!opened) { *wrong = @"The open day cannot be read. The user has to sort that out in jamjamjam."; return 0; }
    if ([name isEqual:@"get_day"]) { did = say(dayFacts(status, sel, head, busy == 1)); return ANSWERED; }

    double day = 0;
    if (number(args[@"day"], &day)) { *wrong = @"`day` is missing. Pass the `day` you got from get_day."; return 0; }
    if (day != openDay) { *wrong = [NSString stringWithFormat:@"January %llu is open now, not day %g. Read it with get_day first.", openDay, day]; return 0; }
    if ([name isEqual:@"inspect_sample"]) {
        NSUInteger i = 0;
        if ((*wrong = sampleIn(args[@"sample"], &i))) return 0;
        call->url = file(samples[i][@"id"]);
        did = @"";
        return ANSWERED;
    }
    if (busy == 1) *wrong = @"A recording is in progress. Leave the day alone until the user has finished it.";
    if (busy == 2) *wrong = @"The user is moving something right now. Try again in a few seconds.";
    if (busy == 3) *wrong = @"The user is exporting the day. Try again when that is done.";
    if (*wrong) return 0;

    if ([name isEqual:@"set_master"]) {
        if (args.count < 2) { *wrong = @"Give at least one master setting."; return 0; }
        NSDictionary *next = masterPatch(master,args,wrong);
        if (!next) return 0;
        if (changeMaster(next, YES)) { *wrong = @"Could not save the master settings."; return 0; }
        did = [master[@"enabled"] boolValue] ? @"Updated the day’s master." : @"Master bypassed.";
        return CATCH_UP;
    }
    if ([name isEqual:@"measure_mix"] || [name isEqual:@"export_mix"]) {
        call->options = master;
        call->plan = clipPlan();
        if (!call->plan.count) { *wrong = @"There is nothing audible in the arrangement yet."; return 0; }
        if ([name isEqual:@"measure_mix"]) { did = @""; return ANSWERED; }
        id path = args[@"path"];
        NSString *full = [path isKindOfClass:NSString.class] ? [(NSString *)path stringByExpandingTildeInPath] : nil;
        if (!full.length || !full.isAbsolutePath || ![[full.pathExtension lowercaseString] isEqualToString:@"wav"]) {
            *wrong = @"`path` must be the full path of a .wav file on this Mac.";
            return 0;
        }
        NSMutableDictionary *opts = [NSMutableDictionary new];
        opts[@"path"] = full;
        opts[@"master"] = master;
        double value = 0;
        if (args[@"target_lufs"]) {
            if ([args[@"target_lufs"] isKindOfClass:NSNumber.class] && !number(args[@"target_lufs"], &value) && isfinite(value) && value >= -50 && value <= 0) opts[@"target_lufs"] = @(value);
            else { *wrong = @"`target_lufs` must be a number from -50 to 0. Streaming targets are around -14."; return 0; }
        }
        if (args[@"ceiling_db"]) {
            if ([args[@"ceiling_db"] isKindOfClass:NSNumber.class] && !number(args[@"ceiling_db"], &value) && isfinite(value) && value >= -24 && value <= 0) opts[@"ceiling_db"] = @(value);
            else { *wrong = @"`ceiling_db` must be a number from -24 to 0."; return 0; }
        }
        call->options = opts;
        did = @"";
        return ANSWERED;
    }
    if ([name isEqual:@"place_clips"]) return plan(^{ return placeClips(args); }, wrong);
    if ([name isEqual:@"move_clips"]) return plan(^{ return moveClips(args); }, wrong);
    if ([name isEqual:@"crop_clip"]) return plan(^{ return cropClip(args); }, wrong);
    if ([name isEqual:@"split_clip"]) return plan(^{ return splitClip(args); }, wrong);
    if ([name isEqual:@"delete_clips"]) return plan(^{ return deleteClips(args); }, wrong);
    if ([name isEqual:@"set_layer_gain"]) return plan(^{ return layerGain(args); }, wrong);
    if ([name isEqual:@"set_layer_solo"]) return plan(^{ return layerSolo(args); }, wrong);
    if ([name isEqual:@"set_clip_fade"]) return plan(^{ return clipFade(args); }, wrong);
    if ([name isEqual:@"stretch_clip"]) return plan(^{ return stretchClip(args); }, wrong);
    if ([name isEqual:@"undo"]) {
        if (!history.count || ![agentSteps containsIndex:history.count - 1]) { *wrong = @"The last clip or master change was not made by an agent, so it is the user's to undo."; return 0; }
        earlier = [tracks copy];
        planned = [history.lastObject[@"tracks"] mutableCopy];
        undoing = YES;
        did = @"Undid the last agent change.";
        return REARRANGE;
    }
    if ([name isEqual:@"mute_layer"]) {
        NSUInteger lane = 0;
        if (!tracks.count) { *wrong = @"There are no layers yet."; return 0; }
        if ((*wrong = layerIn(args[@"layer"], laneCount(), &lane))) return 0;
        if (![args[@"muted"] isKindOfClass:NSNumber.class]) { *wrong = @"`muted` must be true or false."; return 0; }
        BOOL mute = [args[@"muted"] boolValue];
        did = [NSString stringWithFormat:@"%@ layer %lu.", mute ? @"Muted" : @"Unmuted", lane + 1];
        if (laneMuted(lane, NSNotFound, NO) == mute) { did = say(@{@"done":[NSString stringWithFormat:@"Layer %lu already was.", lane + 1]}); return ANSWERED; }
        earlier = [tracks copy];
        NSUInteger step = history.count;
        // Updates the running mix, so playback goes on.
        if (jam_edit(2, 0, 0, lane, 0, 0)) *wrong = @"The day could not be saved.";
        [agentSteps addIndex:step];
        return CATCH_UP;
    }
    if ([name isEqual:@"set_tempo"]) {
        double rate = bpm, count = beats;
        if (!args[@"bpm"] && !args[@"beats_per_bar"]) { *wrong = @"Give `bpm`, `beats_per_bar` or both."; return 0; }
        if (args[@"bpm"] && (number(args[@"bpm"], &rate) || rate < 20 || rate > 300)) { *wrong = @"`bpm` must be from 20 to 300."; return 0; }
        if (args[@"beats_per_bar"] && (number(args[@"beats_per_bar"], &count) || count < 2 || count > 7 || count != floor(count))) { *wrong = @"`beats_per_bar` must be a whole number from 2 to 7."; return 0; }
        rate = round(rate*10)/10;
        did = [NSString stringWithFormat:@"Set the tempo to %g in %g/4. It was %g in %llu/4.", rate, count, bpm, beats];
        if (jam_set_tempo(rate, count)) *wrong = @"The day could not be saved.";
        return CATCH_UP;
    }
    if ([name isEqual:@"set_status"]) {
        NSUInteger i = [args[@"status"] isEqual:@"automatic"] ? 0 : [args[@"status"] isKindOfClass:NSString.class] && [args[@"status"] length] ? [statuses() indexOfObject:args[@"status"]] : NSNotFound;
        if (i == NSNotFound) { *wrong = @"`status` must be automatic, upcoming, current, in-progress, done or past-due."; return 0; }
        NSString *was = chosenStatus[openDay] ? statuses()[chosenStatus[openDay]] : @"automatic";
        did = [NSString stringWithFormat:@"Set the status to %@. It was %@.", args[@"status"], was];
        if (jam_set_status(i)) *wrong = @"The day could not be saved.";
        return CATCH_UP;
    }
    if ([name isEqual:@"set_loop"]) {
        double a = loopA, b = loopB;
        NSString *bad = nil;
        if (args[@"start"] && (bad = position(args[@"start"], &a))) { *wrong = [NSString stringWithFormat:@"`start` %@.", bad]; return 0; }
        if (args[@"end"] && (bad = position(args[@"end"], &b))) { *wrong = [NSString stringWithFormat:@"`end` %@.", bad]; return 0; }
        if (args[@"on"] && ![args[@"on"] isKindOfClass:NSNumber.class]) { *wrong = @"`on` must be true or false."; return 0; }
        BOOL on = args[@"on"] ? [args[@"on"] boolValue] : YES;
        if ((on || args[@"start"] || args[@"end"]) && b - a < 0.1) { *wrong = @"`end` must be at least 0.1 seconds after `start`."; return 0; }
        callNumbers[0] = a; callNumbers[1] = b; callNumbers[2] = on;
        did = on ? [NSString stringWithFormat:@"Looping from %@ to %@.", barAt(a), barAt(b)] : @"Turned the loop off.";
        return LOOP;
    }
    if ([name isEqual:@"play"]) {
        if (masterState == 1) { *wrong = @"Master preview is preparing. Try play again when ready."; return 0; }
        if (masterState == 3) { *wrong = @"Master failed. Check the samples and 15 minute limit or bypass it."; return 0; }
        if (!tracks.count) { *wrong = @"There is nothing to play yet."; return 0; }
        double at = head;
        NSString *bad = args[@"at"] ? position(args[@"at"], &at) : nil;
        if (bad) { *wrong = [NSString stringWithFormat:@"`at` %@.", bad]; return 0; }
        callNumbers[0] = at;
        did = @"Playing.";
        return PLAY;
    }
    if ([name isEqual:@"stop"]) { did = @"Stopped."; return STOP; }
    if ([name isEqual:@"import_sample"]) {
        uint64_t number = NSDate.date.timeIntervalSince1970*1000;
        while ([NSFileManager.defaultManager fileExistsAtPath:file(@(number)).path]) number++;
        if (![NSFileManager.defaultManager moveItemAtURL:call->url toURL:file(@(number)) error:nil]) { *wrong = @"The sample could not be saved."; return 0; }
        [samples addObject:with(call->sample, @{@"id":@(number), @"number":nextTake()})];
        if (!save()) {
            [samples removeLastObject];
            [NSFileManager.defaultManager removeItemAtURL:file(@(number)) error:nil];
            *wrong = @"The day could not be saved.";
        }
        did = [NSString stringWithFormat:@"Added %@ to the samples.", takeName(samples.count - 1)];
        return CATCH_UP;
    }
    *wrong = @"There is no such tool.";
    return 0;
}

static void finish(NSString *text, BOOL failed) {
    call->text = text;
    call->failed = failed;
    dispatch_semaphore_signal(call->done);
    call = nil;
    planned = nil;
    earlier = nil;
    undoing = NO;
}
// Becomes readable when a call is waiting.
uint64_t jam_agent_bell(void) {
    if (bell[0] < 0) {
        calls = [NSMutableArray new];
        if (pipe(bell)) return 0;
        fcntl(bell[0], F_SETFL, O_NONBLOCK);
        fcntl(bell[1], F_SETFL, O_NONBLOCK);
    }
    return bell[0];
}
// Take the next call and say what it needs, telling it what only the interface knows. `busy` is
// 1 recording, 2 something held by the pointer, 3 exporting.
uint64_t jam_agent_next(uint64_t busy, uint64_t status, uint64_t sel, double head) {
    char used[64];
    while (read(bell[0], used, sizeof used) > 0) {}
    @synchronized (calls) {
        while (!call && calls.count) {
            if (calls[0]->state == WAITING) { call = calls[0]; call->state = TAKEN; }
            [calls removeObjectAtIndex:0];
        }
    }
    if (!call) return NO_CALL;
    NSString *wrong = nil;
    uint64_t next = begin(busy, status, sel, head, &wrong);
    if (!wrong && next != ANSWERED) return next;
    // A failed save still has to be shown as it is.
    BOOL changed = wrong && next == CATCH_UP;
    if (wrong) { finish(wrong, YES); did = nil; }
    else finish(did, NO);
    if (changed) return CATCH_UP;
    did = nil;
    return ANSWERED;
}
double jam_agent_number(uint64_t i) { return callNumbers[i]; }
uint64_t jam_agent_apply(void) {
    if (undoing) { master = history.lastObject[@"master"]; [history removeLastObject]; } else remember(YES);
    tracks = planned;
    return saveEdit();
}
// Tell the agent how it went, `error` being the interface's own error number.
void jam_agent_done(uint64_t error) {
    if (!call) return;
    if (error) {
        finish(error == 1 ? @"The day could not be saved." : @"The sound could not be played. Check the day's WAV files and the audio output.", YES);
        return;
    }
    NSMutableDictionary *facts = [@{@"done":did} mutableCopy];
    if ([call->name isEqual:@"set_master"] || undoing) facts[@"master"] = master;
    if (earlier) {
        NSMutableDictionary *was = [NSMutableDictionary new];
        for (NSDictionary *t in earlier) was[t[@"id"]] = t;
        NSMutableArray *changed = [NSMutableArray new];
        for (NSDictionary *t in tracks) {
            if (![was[t[@"id"]] isEqual:t]) [changed addObject:clipFacts(t)];
            [was removeObjectForKey:t[@"id"]];
        }
        if (changed.count) facts[@"clips_now"] = changed;
        if (was.count) facts[@"clips_removed"] = was.allKeys;
    }
    finish(say(facts), NO);
}
// What the last call did, as UTF-8, or nothing if it changed nothing.
uint64_t jam_agent_did(uint8_t *out, uint64_t cap) {
    NSData *text = [did ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger n = MIN(cap, text.length);
    memcpy(out, text.bytes, n);
    return n;
}

// Whether agents may connect: 0 off, 1 on, 2 the port is taken. Ask for 0 off, 1 on, or 2 as
// it was last time. JAM_PORT turns it on for that run only.
uint64_t jam_agents(uint64_t want) {
    static NSString *const key = @"agents";
    BOOL trial = NSProcessInfo.processInfo.environment[@"JAM_PORT"] != nil;
    if (want == 2) want = trial || [NSUserDefaults.standardUserDefaults boolForKey:key];
    else if (!trial) [NSUserDefaults.standardUserDefaults setBool:want forKey:key];
    if (!want) { jam_serve_stop(); return 0; }
    jam_agent_bell();
    return jam_serve() ? 1 : 2;
}
// Copy what an agent needs to connect: 0 the address, 1 the command for Claude Code.
void jam_agent_copy(uint64_t what) {
    NSString *text = what ? [NSString stringWithFormat:@"claude mcp add --transport http --scope user jamjamjam %@", jam_address()] : jam_address();
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
}

// --- Sound for agents, off the main thread ---

// Convert any sound file macOS can read to a mono take in a temporary file.
static NSURL *convert(NSString *path, NSString **wrong) {
    AVAudioFile *from = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] error:nil];
    if (!from || from.length <= 0) { *wrong = @"That file cannot be read as sound."; return nil; }
    AVAudioFormat *in = from.processingFormat;
    if (from.length/in.sampleRate > 1200) { *wrong = @"That file is longer than 20 minutes."; return nil; }
    AVAudioFormat *single = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:in.sampleRate channels:1];
    AVAudioFormat *out = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:single toFormat:out];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".wav"]]];
    AVAudioFile *to = [[AVAudioFile alloc] initForWriting:url settings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@(RATE),
        AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@16, AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO}
        commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
    AVAudioPCMBuffer *source = [[AVAudioPCMBuffer alloc] initWithPCMFormat:in frameCapacity:8192];
    AVAudioPCMBuffer *mono = [[AVAudioPCMBuffer alloc] initWithPCMFormat:single frameCapacity:8192];
    AVAudioPCMBuffer *ready = [[AVAudioPCMBuffer alloc] initWithPCMFormat:out frameCapacity:8192];
    BOOL ok = converter && to;
    __block BOOL broken = NO;
    while (ok) {
        AVAudioConverterOutputStatus state = [converter convertToBuffer:ready error:nil withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount want, AVAudioConverterInputStatus *status) {
            if (from.framePosition >= from.length) { *status = AVAudioConverterInputStatus_EndOfStream; return nil; }
            if (![from readIntoBuffer:source error:nil] || !source.frameLength) { broken = YES; *status = AVAudioConverterInputStatus_EndOfStream; return nil; }
            for (AVAudioFrameCount i=0; i<source.frameLength; i++) {
                float sum = 0;
                for (AVAudioChannelCount c=0; c<in.channelCount; c++) sum += source.floatChannelData[c][i];
                mono.floatChannelData[0][i] = sum/in.channelCount;
            }
            mono.frameLength = source.frameLength;
            *status = AVAudioConverterInputStatus_HaveData;
            return mono;
        }];
        if (state == AVAudioConverterOutputStatus_Error || broken) ok = NO;
        else if (ready.frameLength && ![to writeFromBuffer:ready error:nil]) ok = NO;
        if (state == AVAudioConverterOutputStatus_EndOfStream) break;
    }
    to = nil;
    if (ok) return url;
    [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    *wrong = @"That file could not be converted.";
    return nil;
}
static double decibels(double x) { return round(20*log10(MAX(x, 1e-5))*10)/10; }
// How loud a sample is, where its sound begins and ends, and where notes or hits start.
static NSString *hear(NSURL *url) {
    AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
    double rate = audio.processingFormat.sampleRate;
    if (!audio || audio.length <= 0) return nil;
    NSUInteger hop = rate*0.005, count = (audio.length + hop - 1)/hop;
    NSMutableData *room = [NSMutableData dataWithLength:count*sizeof(double)];
    double *power = room.mutableBytes, peak = 0, total = 0;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:audio.processingFormat frameCapacity:65536];
    for (int64_t at=0; at < audio.length && [audio readIntoBuffer:buf error:nil] && buf.frameLength; at += buf.frameLength)
        for (AVAudioFrameCount i=0; i<buf.frameLength; i++) {
            double x = buf.floatChannelData[0][i];
            peak = MAX(peak, fabs(x));
            total += x*x;
            power[(at + i)/hop] += x*x;
        }
    double loudest = 0;
    for (NSUInteger k=0; k<count; k++) { power[k] = sqrt(power[k]/hop); loudest = MAX(loudest, power[k]); }
    // Anything 40 dB under the loudest moment counts as silence.
    double floor = MAX(loudest/100, 1e-4);
    NSUInteger first = 0, last = count;
    while (first < count && power[first] < floor) first++;
    while (last > first && power[last - 1] < floor) last--;
    NSMutableArray *hits = [NSMutableArray new];
    NSUInteger free = 0;
    for (NSUInteger k=first; k<last; k++) {
        // A hit is a jump to twice the level of the 30 ms before it, 60 ms or more after the last.
        double before = 0, now = MAX(power[k], k + 1 < count ? power[k + 1] : 0);
        for (NSUInteger j=k > 6 ? k - 6 : 0; j<k; j++) before = MAX(before, power[j]);
        if (k < free || now < floor*3 || (k && now < before*2)) continue;
        double top = 0;
        for (NSUInteger j=k; j<MIN(count, k + 10); j++) top = MAX(top, power[j]);
        [hits addObject:@{@"at":@(tidy(MIN(k*hop/rate, audio.length/rate))), @"level_db":@(decibels(top))}];
        free = k + 12;
        if (hits.count == 200) break;
    }
    return say(@{@"length":@(tidy(audio.length/rate)), @"peak_db":@(decibels(peak)), @"average_db":@(decibels(sqrt(total/audio.length))),
        @"silent":@(loudest < 1e-4), @"sound_starts":@(tidy(first*hop/rate)), @"sound_ends":@(tidy(MIN(last*hop, (NSUInteger)audio.length)/rate)), @"hits":hits});
}

// Times within a sample where its hits or notes begin.
static NSArray<NSNumber *> *hitSeconds(NSURL *url) {
    AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
    if (!audio || audio.length <= 0) return @[];
    double rate = audio.processingFormat.sampleRate;
    NSUInteger hop = rate * 0.005, count = (audio.length + hop - 1) / hop;
    NSMutableData *room = [NSMutableData dataWithLength:count * sizeof(double)];
    double *power = room.mutableBytes;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:audio.processingFormat frameCapacity:65536];
    for (int64_t at = 0; at < audio.length && [audio readIntoBuffer:buf error:nil] && buf.frameLength; at += buf.frameLength)
        for (AVAudioFrameCount i=0; i<buf.frameLength; i++) {
            double x = buf.floatChannelData[0][i];
            power[(at + i) / hop] += x * x;
        }
    double loudest = 0;
    for (NSUInteger k=0; k<count; k++) { power[k] = sqrt(power[k] / hop); loudest = MAX(loudest, power[k]); }
    double floor = MAX(loudest / 100, 1e-4);
    NSUInteger first = 0, last = count;
    while (first < count && power[first] < floor) first++;
    while (last > first && power[last - 1] < floor) last--;
    NSMutableArray<NSNumber *> *hits = [NSMutableArray new];
    NSUInteger free = 0;
    for (NSUInteger k=first; k<last; k++) {
        double before = 0, now = MAX(power[k], k + 1 < count ? power[k + 1] : 0);
        for (NSUInteger j = k > 6 ? k - 6 : 0; j < k; j++) before = MAX(before, power[j]);
        if (k < free || now < floor * 3 || (k && now < before * 2)) continue;
        [hits addObject:@(k * hop / rate)];
        free = k + 12;
        if (hits.count == 200) break;
    }
    return hits;
}

// --- Mix measurement and mastering, off the main thread ---

static Frame planFrames(NSArray<NSDictionary *> *plan) {
    Frame total = 0;
    for (NSDictionary *p in plan)
        total = MAX(total, llround(([p[@"start"] doubleValue] + [p[@"length"] doubleValue]) * RATE));
    return total;
}
// Mix a snapshot into a float buffer from zero, using the same voices and fades as playback.
static BOOL addPlanToBuffer(NSArray<NSDictionary *> *plan, float *dst, Frame total) {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
    AVAudioPCMBuffer *scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
    for (NSDictionary *p in plan) {
        double stretch = p[@"stretch"] ? [p[@"stretch"] doubleValue] : 1.0;
        BOOL stretchOK = NO;
        NSURL *url = stretchedURL(p[@"url"], stretch, &stretchOK);
        if (!url) return NO;
        AVAudioFile *audio = [[AVAudioFile alloc] initForReading:url error:nil];
        if (!audio || audio.processingFormat.sampleRate != RATE || audio.processingFormat.channelCount != 1) return NO;
        Voice *v = [Voice new];
        v->audio = audio;
        v->start = llround([p[@"start"] doubleValue] * RATE);
        v->offset = llround([p[@"offset"] doubleValue] * RATE * stretch);
        v->end = MIN(llround(([p[@"start"] doubleValue] + [p[@"length"] doubleValue]) * RATE), v->start + audio.length - v->offset);
        if (v->end <= v->start) continue;
        Frame span = v->end - v->start;
        Frame fin = llround([p[@"fadeIn"] doubleValue] * RATE), fout = llround([p[@"fadeOut"] doubleValue] * RATE);
        if (![p[@"skipIn"] boolValue]) fin = MAX(fin, EDGE_FADE);
        if (![p[@"skipOut"] boolValue]) fout = MAX(fout, EDGE_FADE);
        v->fadeIn = MIN(fin, span);
        v->fadeOut = MIN(fout, span);
        v->gain = pow(10, [p[@"gainDb"] doubleValue] / 20);
        for (Frame pos=0; pos<span; pos+=4096) {
            Frame n = MIN(4096, span - pos);
            if (v->start + pos + n > total) return NO;
            audio.framePosition = v->offset + pos;
            scratch.frameLength = 0;
            if (![audio readIntoBuffer:scratch frameCount:(AVAudioFrameCount)n error:nil] || scratch.frameLength != n) return NO;
            float *src = scratch.floatChannelData[0], *out = dst + v->start + pos;
            for (Frame j=0; j<n; j++) out[j] += src[j] * (float)clipGainAt(v, pos + j);
        }
    }
    return YES;
}
// Integrated loudness (ITU-R BS.1770-4) for a mono signal at RATE, with -70 LUFS absolute
// and -10 LU relative gating.
double integratedLufs(const float *x, Frame n) {
    if (n <= 0) return -120.0;
    double K = tan(M_PI * 1681.974450955533 / RATE), G = 3.999843853973347, Q = 0.7071752369554196;
    double Vh = pow(10.0, G / 20.0), Vb = pow(Vh, 0.4996667741545416);
    double a0 = 1.0 + K / Q + K * K;
    double b0 = (Vh + Vb * K / Q + K * K) / a0, b1 = 2.0 * (K * K - Vh) / a0, b2 = (Vh - Vb * K / Q + K * K) / a0;
    double sa1 = 2.0 * (K * K - 1.0) / a0, sa2 = (1.0 - K / Q + K * K) / a0;
    K = tan(M_PI * 38.13547087602444 / RATE); Q = 0.5003270373238773;
    a0 = 1.0 + K / Q + K * K;
    double ha1 = 2.0 * (K * K - 1.0) / a0, ha2 = (1.0 - K / Q + K * K) / a0;
    double sx1 = 0, sx2 = 0, sy1 = 0, sy2 = 0, hx1 = 0, hx2 = 0, hy1 = 0, hy2 = 0;
    Frame hop = RATE / 10, block = RATE * 2 / 5;
    NSUInteger full = (NSUInteger)(n / hop);
    double *energy = full ? calloc(full, sizeof(double)) : NULL;
    if (full && !energy) return -120.0;
    double all = 0, sum = 0;
    NSUInteger h = 0, inHop = 0;
    for (Frame i=0; i<n; i++) {
        double in = x[i];
        double s = b0 * in + b1 * sx1 + b2 * sx2 - sa1 * sy1 - sa2 * sy2;
        sx2 = sx1; sx1 = in; sy2 = sy1; sy1 = s;
        double out = s - 2.0 * hx1 + hx2 - ha1 * hy1 - ha2 * hy2;
        hx2 = hx1; hx1 = s; hy2 = hy1; hy1 = out;
        double sq = out * out;
        all += sq;
        sum += sq;
        if (++inHop == (NSUInteger)hop) {
            if (h < full) energy[h] = sum / (double)hop;
            h++;
            sum = 0;
            inHop = 0;
        }
    }
    double lufs = -120.0;
    if (n < block) {
        double ms = all / (double)n;
        if (ms > 0) lufs = -0.691 + 10.0 * log10(ms);
    } else if (full >= 4) {
        NSUInteger blocks = full - 3;
        double *loud = calloc(blocks, sizeof(double));
        if (!loud) { free(energy); return -120.0; }
        double power = 0;
        NSUInteger count = 0;
        for (NSUInteger b=0; b<blocks; b++) {
            loud[b] = (energy[b] + energy[b+1] + energy[b+2] + energy[b+3]) / 4.0;
            if (loud[b] > 0 && -0.691 + 10.0 * log10(loud[b]) >= -70.0) { power += loud[b]; count++; }
        }
        if (count && power > 0) {
            double relative = -0.691 + 10.0 * log10(power / count) - 10.0;
            double gated = 0;
            NSUInteger kept = 0;
            for (NSUInteger b=0; b<blocks; b++) {
                if (loud[b] > 0) {
                    double l = -0.691 + 10.0 * log10(loud[b]);
                    if (l >= -70.0 && l >= relative) { gated += loud[b]; kept++; }
                }
            }
            if (kept && gated > 0) lufs = -0.691 + 10.0 * log10(gated / kept);
        }
        free(loud);
    }
    free(energy);
    return lufs;
}
static void analyzeBuffer(const float *x, Frame n, double *peakDb, double *rmsDb, double *lufs) {
    double peak = 0, sum = 0;
    for (Frame i=0; i<n; i++) { double v = x[i]; peak = MAX(peak, fabs(v)); sum += v * v; }
    *peakDb = peak > 0 ? 20.0 * log10(peak) : -120.0;
    *rmsDb = sum > 0 ? 10.0 * log10(sum / (double)n) : -120.0;
    if (lufs) *lufs = integratedLufs(x, n);
}
// A gentle lookahead peak limiter. Attack ramps over 5 ms; release recovers over 50 ms.
static Frame limitBuffer(float *x, Frame n, double ceiling) {
    if (ceiling <= 0 || n <= 0) return 0;
    float *env = malloc((size_t)n * sizeof(float));
    if (!env) return 0;
    for (Frame i=0; i<n; i++) {
        double a = fabs(x[i]);
        env[i] = a > ceiling ? (float)(ceiling / a) : 1.0f;
    }
    const double attack = 1.0 / (RATE * 0.005), release = 1.0 / (RATE * 0.05);
    for (Frame i=n-1; i>0; i--) {
        double allowed = env[i] + attack;
        if (allowed > 1.0) allowed = 1.0;
        if (env[i-1] > allowed) env[i-1] = (float)allowed;
    }
    double g = 1.0;
    Frame touched = 0;
    for (Frame i=0; i<n; i++) {
        double want = env[i];
        if (want < g) g = want;
        else { g += release; if (g > want) g = want; if (g > 1.0) g = 1.0; }
        if (g < 0.99999) touched++;
        x[i] = (float)(x[i] * g);
    }
    free(env);
    return touched;
}
static BOOL writeWavSamples(NSURL *to, const float *x, Frame n) {
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:1];
    AVAudioFile *wav = [[AVAudioFile alloc] initForWriting:to settings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@(RATE),
        AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@24, AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO}
        commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
    if (!wav) return NO;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
    for (Frame base=0; base<n; base+=4096) {
        Frame count = MIN(4096, n - base);
        buf.frameLength = (AVAudioFrameCount)count;
        memcpy(buf.floatChannelData[0], x + base, (size_t)count * sizeof(float));
        if (![wav writeFromBuffer:buf error:nil]) return NO;
    }
    return YES;
}
static BOOL writeWavAtomically(NSString *path, const float *x, Frame n) {
    NSURL *to = [NSURL fileURLWithPath:path];
    NSURL *parent = to.URLByDeletingLastPathComponent;
    if (![NSFileManager.defaultManager createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    NSURL *temp = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:to create:YES error:nil];
    if (!temp) return NO;
    NSURL *part = [temp URLByAppendingPathComponent:@"master.wav"];
    BOOL ok = writeWavSamples(part, x, n) && rename(part.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
    [NSFileManager.defaultManager removeItemAtURL:temp error:nil];
    return ok;
}
static NSString *measureReply(NSArray<NSDictionary *> *plan, NSDictionary *settings, NSString **wrong) {
    Frame total = planFrames(plan);
    if (total <= 0) { *wrong = @"There is nothing audible to measure."; return nil; }
    if (total > 20 * 60 * RATE) { *wrong = @"The mix is longer than 20 minutes, too long to measure here."; return nil; }
    float *buf = calloc((size_t)total, sizeof(float));
    if (!buf) { *wrong = @"Not enough memory to measure the mix."; return nil; }
    if (!addPlanToBuffer(plan, buf, total)) { free(buf); *wrong = @"A sample in the mix could not be read."; return nil; }
    double peak, rms, lufs;
    analyzeBuffer(buf, total, &peak, &rms, &lufs);
    double rawTruePeak = truePeak(buf,total);
    NSDictionary *processed = nil;
    if ([settings[@"enabled"] boolValue]) {
        if (total > 15*60*RATE || !(processed = processMaster(buf,total,settings))) {
            free(buf); *wrong = @"Cannot master this mix. Check memory and the 15 minute limit."; return nil;
        }
    }
    free(buf);
    NSMutableArray<NSNumber *> *nums = [NSMutableArray new];
    for (NSDictionary *p in plan) {
        NSNumber *ln = p[@"layer"] ?: @0;
        if (![nums containsObject:ln]) [nums addObject:ln];
    }
    [nums sortUsingComparator:^(NSNumber *a, NSNumber *b) { return [a compare:b]; }];
    NSMutableArray *layers = [NSMutableArray new];
    for (NSNumber *ln in nums) {
        NSMutableArray *sub = [NSMutableArray new];
        for (NSDictionary *p in plan) if ([p[@"layer"] isEqualToNumber:ln]) [sub addObject:p];
        float *layerBuf = calloc((size_t)total, sizeof(float));
        double lp = -120, lr = -120, ll = -120;
        if (layerBuf) {
            if (addPlanToBuffer(sub, layerBuf, total)) analyzeBuffer(layerBuf, total, &lp, &lr, &ll);
            free(layerBuf);
        }
        [layers addObject:@{@"layer":ln, @"peak_db":@(tidy(lp)), @"rms_db":@(tidy(lr)), @"lufs_integrated":@(tidy(ll))}];
    }
    return say(@{@"duration_seconds":@(tidy((double)total / RATE)), @"peak_db":@(tidy(peak)), @"rms_db":@(tidy(rms)),
        @"lufs_integrated":@(tidy(lufs)), @"true_peak_dbtp":@(rawTruePeak), @"master":settings, @"mastered":processed ?: NSNull.null, @"silent":peak <= -119.999 ? @YES : @NO, @"layers":layers});
}
static NSString *exportReply(NSArray<NSDictionary *> *plan, NSDictionary *options, NSString **wrong) {
    Frame total = planFrames(plan);
    if (total <= 0) { *wrong = @"There is nothing audible to export."; return nil; }
    if (total > 15 * 60 * RATE) { *wrong = @"The mix is longer than 15 minutes, too long to master here."; return nil; }
    float *buf = calloc((size_t)total, sizeof(float));
    if (!buf) { *wrong = @"Not enough memory to master the mix."; return nil; }
    if (!addPlanToBuffer(plan, buf, total)) { free(buf); *wrong = @"A sample in the mix could not be read."; return nil; }
    // Export overrides are applied to a private copy, never a second processing pass.
    if ([options[@"master"][@"enabled"] boolValue]) {
        NSMutableDictionary *settings = [options[@"master"] mutableCopy];
        if (options[@"target_lufs"]) {
            settings[@"target_lufs"] = options[@"target_lufs"];
            settings[@"normalize"] = @YES;
        }
        if (options[@"ceiling_db"]) settings[@"ceiling_dbtp"] = options[@"ceiling_db"];
        NSDictionary *meters = processMaster(buf,total,settings);
        if (!meters || !writeWavAtomically(options[@"path"],buf,total)) {
            free(buf); *wrong = @"The mastered WAV could not be rendered or saved."; return nil;
        }
        double peak, rms;
        analyzeBuffer(buf,total,&peak,&rms,NULL);
        free(buf);
        return say(with(meters,@{@"exported":options[@"path"], @"duration_seconds":@(tidy((double)total/RATE)),
            @"sample_rate":@(RATE), @"bit_depth":@24, @"channels":@1, @"peak_db":@(tidy(peak)),
            @"rms_db":@(tidy(rms)), @"master":settings, @"ceiling_db":settings[@"ceiling_dbtp"],
            @"target_lufs":[settings[@"normalize"] boolValue] ? settings[@"target_lufs"] : NSNull.null}));
    }
    double rawPeak, rawRms, rawLufs;
    analyzeBuffer(buf, total, &rawPeak, &rawRms, &rawLufs);
    BOOL hasTarget = options[@"target_lufs"] != nil;
    BOOL hasCeiling = options[@"ceiling_db"] != nil || hasTarget;
    double target = hasTarget ? [options[@"target_lufs"] doubleValue] : 0;
    double ceilingDb = options[@"ceiling_db"] ? [options[@"ceiling_db"] doubleValue] : -1.0;
    double gainDb = 0;
    if (hasTarget) {
        if (rawLufs <= -119.0) { free(buf); *wrong = @"The mix is silent, so there is nothing to master."; return nil; }
        gainDb = target - rawLufs;
        if (gainDb > 24.0) gainDb = 24.0;
    } else if (rawPeak > 0.999) {
        gainDb = 20.0 * log10(0.999 / rawPeak);
    }
    double gain = pow(10.0, gainDb / 20.0);
    for (Frame i=0; i<total; i++) buf[i] = (float)(buf[i] * gain);
    Frame touched = 0;
    if (hasCeiling) touched = limitBuffer(buf, total, pow(10.0, ceilingDb / 20.0));
    double finPeak, finRms, finLufs;
    analyzeBuffer(buf, total, &finPeak, &finRms, &finLufs);
    if (!writeWavAtomically(options[@"path"], buf, total)) {
        free(buf);
        *wrong = @"The WAV could not be written there. Check the folder path and free space.";
        return nil;
    }
    free(buf);
    return say(@{@"exported":options[@"path"], @"duration_seconds":@(tidy((double)total / RATE)), @"sample_rate":@(RATE), @"bit_depth":@24,
        @"channels":@1, @"gain_db":@(tidy(gainDb)), @"limited_samples":@((unsigned long long)touched),
        @"lufs_integrated":@(tidy(finLufs)), @"peak_db":@(tidy(finPeak)), @"rms_db":@(tidy(finRms)),
        @"target_lufs": hasTarget ? @(tidy(target)) : NSNull.null, @"ceiling_db": hasCeiling ? @(tidy(ceilingDb)) : NSNull.null});
}

// Called by server.m on the caller's own thread.
NSString *jam_tool(NSString *name, NSDictionary *args, BOOL *failed) {
    extern NSArray *jam_tools(void);
    if (![[jam_tools() valueForKey:@"name"] containsObject:name]) return nil;
    AgentCall *mine = [AgentCall new];
    mine->name = name;
    mine->args = args;
    mine->done = dispatch_semaphore_create(0);
    *failed = YES;
    if ([name isEqual:@"import_sample"]) {
        NSString *path = args[@"path"], *wrong = nil;
        if (![path isKindOfClass:NSString.class] || !path.stringByExpandingTildeInPath.isAbsolutePath) return @"`path` must be the full path of a sound file.";
        mine->url = convert(path.stringByExpandingTildeInPath, &wrong);
        if (!mine->url) return wrong;
        mine->sample = describe(@0, mine->url);
        if (!mine->sample) return @"That file has no sound in it.";
    }
    @synchronized (calls) { [calls addObject:mine]; }
    write(bell[1], "!", 1);
    if (dispatch_semaphore_wait(mine->done, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC))) {
        BOOL late = NO;
        @synchronized (calls) { if (mine->state == WAITING) { mine->state = GIVEN_UP; late = YES; } }
        if (late) mine->text = @"jamjamjam did not answer, so nothing was changed. Try again.";
        // It has begun, so it will finish.
        else dispatch_semaphore_wait(mine->done, DISPATCH_TIME_FOREVER);
        if (late) mine->failed = YES;
    }
    *failed = mine->failed;
    if ([name isEqual:@"import_sample"]) [NSFileManager.defaultManager removeItemAtURL:mine->url error:nil];
    if ([name isEqual:@"inspect_sample"] && !mine->failed) {
        NSString *heard = hear(mine->url);
        *failed = !heard;
        return heard ?: @"The WAV file of that sample cannot be read.";
    }
    if (( [name isEqual:@"measure_mix"] || [name isEqual:@"export_mix"] ) && !mine->failed) {
        NSString *wrong = nil;
        NSString *out = [name isEqual:@"measure_mix"] ? measureReply(mine->plan, mine->options, &wrong) : exportReply(mine->plan, mine->options, &wrong);
        *failed = out == nil;
        return out ?: (wrong ?: @"That could not be done.");
    }
    return mine->text;
}

NSString *jam_tool_guide(void) {
    return @"jamjamjam is a small multitrack audio journal with one session per day of January 2027. The user is working in its window; "
        "you are there to help, so do what was asked and leave the rest of the arrangement alone. Tools act on the day the user has open. "
        "Start with get_day, and read it again if some time has passed, since the user edits too. Pass its `day` to the other tools: they refuse if the user has moved to another day.\n"
        "A sample is a recording. A clip plays part or all of one, at a place on a layer. The app labels samples TAKE 01, TAKE 02 and so on, and layers LAYER 1, LAYER 2; use the same words with the user. "
        "Positions on the timeline are seconds (\"4.5\") or bar:beat (\"3:1\" is the first beat of bar 3, \"3:2.5\" is halfway through its second beat). Prefer bar:beat when working to the tempo. "
        "Edits never alter recordings. Each edit to clips is one step the user can undo with Command-Z. "
        "You can stretch clips to the tempo with stretch_clip, balance the mix with set_layer_gain, set_layer_solo and set_clip_fade, read master settings in get_day, update them with set_master, compare raw and mastered levels with measure_mix, and render it to a WAV on this Mac with export_mix (optionally loudness-normalized to a LUFS target with a peak ceiling). "
        "You cannot record, delete samples or change the open day; ask the user to do that in the app.";
}
static NSDictionary *tool(NSString *name, NSString *title, NSString *about, NSDictionary *fields, NSArray *needed, BOOL reads, BOOL destroys) {
    NSMutableDictionary *all = [fields mutableCopy];
    if (![name isEqual:@"get_day"]) {
        all[@"day"] = @{@"type":@"integer", @"description":@"The day from get_day."};
        needed = [@[@"day"] arrayByAddingObjectsFromArray:needed];
    }
    return @{@"name":name, @"title":title, @"description":about,
        @"inputSchema":@{@"type":@"object", @"properties":all, @"required":needed, @"additionalProperties":@NO},
        @"annotations":@{@"title":title, @"readOnlyHint":@(reads), @"destructiveHint":@(destroys), @"openWorldHint":@NO}};
}
NSArray *jam_tools(void) {
    static NSArray *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *(^place)(NSString *) = ^(NSString *about) { return @{@"type":@"string", @"description":[about stringByAppendingString:@" Seconds or bar:beat."]}; };
        NSDictionary *(^whole)(NSString *) = ^(NSString *about) { return @{@"type":@"integer", @"description":about}; };
        NSDictionary *(^list)(NSDictionary *, NSString *) = ^(NSDictionary *item, NSString *about) { return @{@"type":@"array", @"minItems":@1, @"items":item, @"description":about}; };
        NSDictionary *(^object)(NSDictionary *, NSArray *) = ^(NSDictionary *fields, NSArray *needed) { return @{@"type":@"object", @"properties":fields, @"required":needed, @"additionalProperties":@NO}; };
        NSDictionary *spot = @{@"type":@"string"};
        all = @[
            tool(@"get_day", @"Read the open day", @"Read the day the user has open: tempo, layers and their clips, samples, loop, playhead and the clip the user has selected. Start here.", @{}, @[], YES, NO),
            tool(@"inspect_sample", @"Listen to a sample", @"Measure a sample: loudness, where its sound starts and ends, and the time of each hit or note in seconds from its start (at most 10 ms early, never late). Use it to trim silence, or to chop a take and put its hits on the beat.",
                @{@"sample":whole(@"The sample's number.")}, @[@"sample"], YES, NO),
            tool(@"import_sample", @"Import a sound file", @"Copy a sound file on this Mac into the day's samples, as mono. It is not placed on the timeline. Only the user can delete samples, so import only what is wanted.",
                @{@"path":@{@"type":@"string", @"description":@"Full path of a WAV, AIFF, MP3, M4A or other sound file."}}, @[@"path"], NO, NO),
            tool(@"place_clips", @"Place clips", @"Put samples, or parts of them, on the timeline. One call can lay out a whole pattern and is one undo step. To copy a clip, use its sample, from and to.",
                @{@"clips":list(object(@{@"sample":whole(@"The sample's number."), @"at":list(spot, @"Every place to put it, each in seconds or bar:beat."),
                    @"from":@{@"type":@"number", @"description":@"Where in the sample to begin, in seconds. Its start if left out."}, @"to":@{@"type":@"number", @"description":@"Where in the sample to end, in seconds. Its end if left out."},
                    @"layer":whole(@"Layer number. A number past the last makes a new layer, as does leaving this out.")}, @[@"sample", @"at"]), @"What to place.")}, @[@"clips"], NO, NO),
            tool(@"move_clips", @"Move clips", @"Move clips in time, to other layers, or both. One undo step. Empty layers close up afterwards.",
                @{@"moves":list(object(@{@"clip":whole(@"The clip's number."), @"at":place(@"Its new start."), @"layer":whole(@"Its new layer. A number past the last makes a new one.")}, @[@"clip"]), @"The moves.")}, @[@"moves"], NO, NO),
            tool(@"crop_clip", @"Crop a clip", @"Set where a clip starts and ends on the timeline without shifting its sound. It can also be opened back out as far as its sample goes.",
                @{@"clip":whole(@"The clip's number."), @"start":place(@"New start on the timeline."), @"end":place(@"New end on the timeline.")}, @[@"clip"], NO, NO),
            tool(@"split_clip", @"Split a clip", @"Cut a clip in place. The first part keeps the clip's number.",
                @{@"clip":whole(@"The clip's number."), @"at":list(spot, @"Every place on the timeline to cut, each in seconds or bar:beat.")}, @[@"clip", @"at"], NO, NO),
            tool(@"delete_clips", @"Remove clips", @"Take clips off the timeline. Their samples stay.", @{@"clips":list(@{@"type":@"integer"}, @"Clip numbers.")}, @[@"clips"], NO, YES),
            tool(@"mute_layer", @"Mute a layer", @"Mute or unmute a whole layer.", @{@"layer":whole(@"Layer number."), @"muted":@{@"type":@"boolean"}}, @[@"layer", @"muted"], NO, NO),
            tool(@"set_layer_gain", @"Set a layer's volume", @"Set one layer's volume in decibels, from -60 (almost silent) to +6 (0 is unchanged). Every clip on the layer shares it, and soloed layers silence the rest. One undo step.",
                @{@"layer":whole(@"Layer number."), @"gain_db":@{@"type":@"number", @"description":@"-60 to 6 dB."}}, @[@"layer", @"gain_db"], NO, NO),
            tool(@"set_layer_solo", @"Solo a layer", @"Solo or unsolo a whole layer. While any layer is soloed, only soloed layers are heard unless muted. One undo step.",
                @{@"layer":whole(@"Layer number."), @"soloed":@{@"type":@"boolean"}}, @[@"layer", @"soloed"], NO, NO),
            tool(@"set_clip_fade", @"Fade a clip", @"Set a clip's fade in or fade out in seconds. Fades never alter the recording. Leave a field out to keep it; 0 clears it. One undo step.",
                @{@"clip":whole(@"The clip's number."), @"fade_in":@{@"type":@"number", @"description":@"Seconds at the clip's start."}, @"fade_out":@{@"type":@"number", @"description":@"Seconds at the clip's end."}}, @[@"clip"], NO, NO),
            tool(@"stretch_clip", @"Stretch a clip to tempo", @"Time-stretch a clip without changing its pitch. Give `bars` to fit its whole content to a number of bars at the current tempo, `stretch` as a factor (0.0625 to 16; 1 is original, smaller shrinks, larger stretches), or `loop`: true to fit to the loop region and move its start there. One undo step.",
                @{@"clip":whole(@"The clip's number."), @"bars":whole(@"Bars to fit, 1 to 64."), @"stretch":@{@"type":@"number", @"description":@"Time factor 0.0625 to 16; 1 is unchanged."}, @"loop":@{@"type":@"boolean", @"description":@"Fit to the current loop region."}}, @[@"clip"], NO, NO),
            tool(@"set_master", @"Set the day’s master", @"Update only supplied fields. Set enabled=true to hear processing in playback and WAV/MP4 exports; false bypasses without resetting. Bass/mid/treble in dB, compression 0–100%, normalize to target_lufs, gain_db trims after normalization, ceiling_dbtp controls the true-peak limiter. One undo step. Use measure_mix to verify.", masterSchema(), @[], NO, NO),
            tool(@"measure_mix", @"Measure the mix", @"Compare the raw mix (top level) with mastered output (mastered, when enabled): integrated loudness in LUFS (BS.1770), sample peak and RMS in dBFS, silence, and each layer's peak, RMS and loudness. Read get_day first. Read-only.",
                @{}, @[], YES, NO),
            tool(@"export_mix", @"Master and export a WAV", @"Render the audible arrangement to a 24-bit 44.1 kHz mono WAV at a full path. Matches the app's saved master or raw mix when bypassed. Optional target_lufs and ceiling_db override this export only; ceiling is true peak with the master enabled, sample peak otherwise. Not an undo step.",
                @{@"path":@{@"type":@"string", @"description":@"Full path of the .wav file to write."}, @"target_lufs":@{@"type":@"number", @"description":@"Loudness target from -50 to 0 LUFS, e.g. -14. Leave out for a raw export."}, @"ceiling_db":@{@"type":@"number", @"description":@"Sample-peak ceiling from -24 to 0 dBFS. Defaults to -1 when target_lufs is given."}}, @[@"path"], NO, NO),
            tool(@"set_tempo", @"Set the tempo", @"Set the day's tempo or bar length. This moves the grid, not the clips, and does not stretch sound. Not an undo step.",
                @{@"bpm":@{@"type":@"number", @"description":@"20 to 300."}, @"beats_per_bar":whole(@"2 to 7.")}, @[], NO, NO),
            tool(@"set_loop", @"Set the loop", @"Set the loop region and switch it on or off. What is left out stays as it is, and the loop comes on.",
                @{@"start":place(@"Loop start."), @"end":place(@"Loop end."), @"on":@{@"type":@"boolean"}}, @[], NO, NO),
            tool(@"set_status", @"Set the day's status", @"Set the status shown on the calendar. Automatic follows the date.",
                @{@"status":@{@"type":@"string", @"enum":@[@"automatic", @"upcoming", @"current", @"in-progress", @"done", @"past-due"]}}, @[@"status"], NO, NO),
            tool(@"play", @"Play", @"Play the day out loud for the user, from the playhead or a given place.", @{@"at":place(@"Where to start.")}, @[], NO, NO),
            tool(@"stop", @"Stop", @"Stop playback where it is. This never stops a recording.", @{}, @[], NO, NO),
            tool(@"undo", @"Undo an agent change", @"Undo the last clip or master change, if an agent made it. The user's own changes are left for them to undo.", @{}, @[], NO, NO)];
    });
    return all;
}
