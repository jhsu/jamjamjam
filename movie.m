// Native version of the jamday animation. Layout uses a 540-point square at 2x.
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

enum { Side = 1080, FPS = 30, Rate = 44100, Hop = Rate/FPS, Bars = 120 };
enum { Ink = 0x09090f, Grid = 0x212639, Paper = 0xf2efe6, Pink = 0xfc89ca,
       Mint = 0x36e1af, Blue = 0x75a4ff, Gold = 0xffc65b, Grey = 0xa2a5ba };
static const int colors[] = { Blue, Pink, Mint };

typedef struct { float band[3]; } Level;
typedef struct {
    int64_t samples;
    float peaks[Bars];
    Level *levels;
    CGImageRef cover;
    NSString *__strong date;
} Scene;

// One envelope per video frame. Keep only this summary in memory during encoding.
static BOOL analyze(AVAudioFile *file, Scene *scene, AVAudioPCMBuffer *pcm) {
    float low = 0, mid = 0;
    Level env = {};
    const float gain[] = {.53, .85, 1.8};
    for (int64_t base = 0; base < scene->samples; base += Hop) {
        unsigned count = MIN(Hop, scene->samples-base);
        if (![file readIntoBuffer:pcm frameCount:count error:nil] || pcm.frameLength != count) return NO;
        float *data = pcm.floatChannelData[0], power[3] = {};
        for (unsigned i = 0; i < count; i++) {
            float s = data[i];
            int bar = (base+i)*Bars/scene->samples;
            scene->peaks[bar] = fmaxf(scene->peaks[bar], fabsf(s));
            low += .025f*(s-low);
            mid += .32f*(s-mid);
            power[0] += low*low;
            power[1] += (mid-low)*(mid-low);
            power[2] += (s-mid)*(s-mid);
        }
        for (int k = 0; k < 3; k++) {
            float a = fminf(1, sqrtf(power[k])*gain[k]);
            env.band[k] = fmaxf(.88f*env.band[k], .53f*env.band[k]+.47f*a);
        }
        scene->levels[base/Hop] = env;
    }
    file.framePosition = 0;
    return YES;
}

static CGImageRef artwork(NSURL *url) {
    if (!url) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return NULL;
    NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
        (id)kCGImageSourceCreateThumbnailWithTransform:@YES,
        (id)kCGImageSourceThumbnailMaxPixelSize:@1024};
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(source);
    if (!image) return NULL;
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image), d = MIN(w,h);
    CGImageRef crop = CGImageCreateWithImageInRect(image, CGRectMake((w-d)/2,(h-d)/2,d,d));
    CGImageRelease(image);
    return crop;
}

static void fill(CGContextRef c, int rgb) {
    CGContextSetRGBFillColor(c, (rgb>>16)/255., ((rgb>>8)&255)/255., (rgb&255)/255., 1);
}
static void box(CGContextRef c, double x, double y, double w, double h, int rgb) {
    fill(c,rgb);
    CGContextFillRect(c,CGRectMake(x,y,w,h));
}
static void label(CGContextRef c, NSString *text, double x, double baseline, double size, int rgb) {
    CTFontRef font = CTFontCreateWithName(CFSTR("DepartureMono-Regular"), size, NULL);
    NSDictionary *attrs = @{(id)kCTFontAttributeName:(__bridge id)font,
        (id)kCTForegroundColorFromContextAttributeName:@YES};
    NSAttributedString *s = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)s);
    fill(c,rgb);
    CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1,-1));
    CGContextSetTextPosition(c,x,baseline);
    CTLineDraw(line,c);
    CFRelease(line);
    CFRelease(font);
}
static NSString *stamp(int64_t samples) {
    long cs = samples*100/Rate;
    return [NSString stringWithFormat:@"%02ld:%02ld.%02ld",cs/6000,cs/100%60,cs%100];
}

static void jar(CGContextRef c, int n, int64_t frame, double a, BOOL small) {
    static const char sprite[][21] = {
        "..WWWWWWWWWWWWWWWW..",
        ".WccWWccWWccWWccWWcW",
        ".WddccddccddccddccdW",
        ".WccWWccWWccWWccWWcW",
        "..WWWWWWWWWWWWWWWW..",
        "...WbbbbbbbbbbbbW...",
        "..WbWWbbbbbbbbbbbW..",
        ".WbWbbbbbcccbbbbbbW.",
        "WbWbccccccccccccccbW",
        "WbcccllcccccccccccdW",
        "WblcccccccccccccccdW",
        "WblcccccccccccccccdW",
        "WbccccccccccccccccdW",
        "WbccccccccccccccccdW",
        "WbccccccccccccccccdW",
        "WbccccccccccccccccdW",
        "WblcccccccccccccccdW",
        "WbcccccccccccccccddW",
        ".WddddddddddddddddW.",
        "..WWWWWWWWWWWWWWWW.."
    };
    static const int shade[] = {0x263354,0x502b41,0x154538};
    static const int shine[] = {0xbad1ff,0xffcde9,0xa5f6de};
    double wave = sin(frame*5.29/FPS+n*2.095);
    double lift = floor(a*a*32+6+wave*6);
    CGContextSaveGState(c);
    CGContextTranslateCTM(c,114+n*156,small ? 366 : 336);
    if (small) CGContextScaleCTM(c,.6,.6);
    double w = 84-lift*.65;
    box(c,-w/2,5,w,4,shade[n]);
    CGContextTranslateCTM(c,0,-lift);
    double dx = round(wave*5);
    for (int j=0; j<20; j++) {
        for (int i=0; i<20;) {
            int start = i;
            char k = sprite[j][i++];
            while (i<20 && sprite[j][i]==k) i++;
            if (k=='.') continue;
            int rgb = k=='W' ? Paper : k=='c' ? colors[n] : k=='d' ? shade[n] : k=='l' ? shine[n] : Ink;
            box(c,dx-50+start*5,-115+j*5,(i-start)*5,5,rgb);
        }
    }
    for (int dir=-1; dir<=1; dir+=2) {
        double eye = dx+dir*20, leg = dir*22, step = fmax(0,dir*wave*10);
        BOOL blink = frame%91 >= 87-n;
        box(c,eye-5,-60,10,blink ? 4 : 14,Ink);
        if (!blink) box(c,eye-4,-59,4,4,Paper);
        box(c,eye-6+dir*6,-42,12,4,shine[n]);
        box(c,leg-3,-15,6,15-step,Paper);
        box(c,leg-9+dir*5,-step-4,18,8,Paper);
        box(c,dx+dir*54-5,-49,10,5,Paper);
        box(c,dx+dir*62-5,dir*wave+a>.3 ? -59 : -45,10,12,Paper);
    }
    double mouth = 5+floor(a*3)*4;
    box(c,dx-8,-48,16,mouth,Ink);
    if (mouth<=9) {
        box(c,dx-11,-51,4,6,Ink);
        box(c,dx+7,-51,4,6,Ink);
    } else box(c,dx-4,mouth-51,8,3,Pink);
    CGContextRestoreGState(c);
}

static void draw(CGContextRef c, Scene *s, int64_t f) {
    double t = (double)f/FPS, p = (double)(f*Hop)/s->samples;
    float *a = s->levels[f].band;
    CGContextTranslateCTM(c,0,Side);
    CGContextScaleCTM(c,2,-2);
    CGContextSetShouldAntialias(c,false);
    box(c,0,0,540,540,Ink);
    for (int i=0;i<21;i++) box(c,30+i*24,88,1,313,Grid);
    for (int i=0;i<14;i++) box(c,30,88+i*24,480,1,Grid);
    for (int i=0;i<5;i++) {
        double h = 6+((i*3+1)%5)*4+10*a[i%3];
        box(c,30+i*6,45-h/2,4,h,Mint);
    }
    label(c,@"jamjamjam",71,55,33,Paper);
    label(c,s->date,329,50,16.5,Paper);
    for (int i=0;i<16;i++) {
        double x = 46+i*29.5+7*sin(t*2+i);
        double y = s->cover ? 120+(i*47)%142 : 115+(i*47)%53;
        y += 9*sin(t*3+i*1.5);
        if (s->cover && fabs(x-270)<112) continue;
        int color = i%4 ? colors[i%3] : Gold;
        if (i%3==1) {
            box(c,x,y,10,7,color);
            box(c,x+7,y-15,3,16,color);
            box(c,x+10,y-15,7,5,color);
        } else {
            double r = 3+3*sin(i+t*4)+4*a[i%3];
            box(c,x-r,y-1.5,2*r+1,3,color);
            box(c,x-1.5,y-r,3,2*r+1,color);
        }
    }
    if (s->cover) {
        double r = 76+round(5*a[0]);
        CGContextSaveGState(c);
        CGContextTranslateCTM(c,270,180);
        CGContextScaleCTM(c,1,-1);
        box(c,-r,-r-10,2*r+10,2*r+10,Blue);
        box(c,-r-5,-r-5,2*r+10,2*r+10,Paper);
        box(c,-r-3,-r-3,2*r+6,2*r+6,Ink);
        CGContextDrawImage(c,CGRectMake(-r,-r,2*r,2*r),s->cover);
        CGContextRestoreGState(c);
    }
    for (int i=0;i<3;i++) jar(c,i,f,a[i],s->cover!=NULL);
    for (int i=0;i<80;i++) {
        int n = i/27;
        double level = s->levels[MAX(0,f-i%10)].band[n];
        double h = 3+floor(level*(6+4.5*sin(i*.51+t*4)))*(s->cover ? 2 : 4);
        box(c,31+i*6,400-h,4,h,colors[n]);
    }
    box(c,30,421,480,44,Grid);
    for (int i=0;i<Bars;i++) {
        double h = 1+17*sqrt(fmin(1,s->peaks[i]*1.9));
        box(c,31+i*4,443-h,2.5,2*h,i<p*Bars ? Mint : Blue);
    }
    box(c,29+p*480,416,2,54,Paper);
    box(c,25+p*480,416,10,5,Paper);
    for (int i=0;i<4;i++) box(c,31+i*4,486+i*2,4,16-i*4,Mint);
    label(c,@"PLAY",58,500,16.5,Mint);
    NSString *time = [NSString stringWithFormat:@"%@ / %@",stamp(f*Hop),stamp(s->samples)];
    label(c,time,510-time.length*10.5,500,16.5,Grey);
}

static BOOL appendFrame(AVAssetWriterInputPixelBufferAdaptor *adaptor, Scene *scene, int64_t frame) {
    CVPixelBufferRef pixels = NULL;
    if (!adaptor.pixelBufferPool || CVPixelBufferPoolCreatePixelBuffer(NULL,adaptor.pixelBufferPool,&pixels)) return NO;
    if (CVPixelBufferLockBaseAddress(pixels,0)) {
        CVPixelBufferRelease(pixels);
        return NO;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pixels),Side,Side,8,
        CVPixelBufferGetBytesPerRow(pixels),space,kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    if (ctx) {
        draw(ctx,scene,frame);
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pixels,0);
    BOOL ok = ctx && [adaptor appendPixelBuffer:pixels withPresentationTime:CMTimeMake(frame,FPS)];
    CVPixelBufferRelease(pixels);
    return ok;
}

static BOOL appendSound(AVAssetWriterInput *input, AVAudioFile *file, AVAudioPCMBuffer *pcm) {
    int64_t start = file.framePosition;
    unsigned count = MIN(pcm.frameCapacity,file.length-start);
    if (![file readIntoBuffer:pcm frameCount:count error:nil] || pcm.frameLength != count) return NO;
    CMSampleTimingInfo timing = {CMTimeMake(1,Rate),CMTimeMake(start,Rate),kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    size_t bytes = sizeof(float);
    if (CMSampleBufferCreate(NULL,NULL,false,NULL,NULL,pcm.format.formatDescription,count,
                             1,&timing,1,&bytes,&sample)) return NO;
    BOOL ok = !CMSampleBufferSetDataBufferFromAudioBufferList(sample,NULL,NULL,0,pcm.audioBufferList)
           && !CMSampleBufferSetDataReady(sample) && [input appendSampleBuffer:sample];
    CFRelease(sample);
    return ok;
}

static BOOL encode(AVAssetWriter *writer, Scene *scene, AVAudioFile *file, AVAudioPCMBuffer *pcm) {
    AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
        outputSettings:@{AVVideoCodecKey:AVVideoCodecTypeH264, AVVideoWidthKey:@(Side), AVVideoHeightKey:@(Side),
            AVVideoCompressionPropertiesKey:@{AVVideoAverageBitRateKey:@6000000,AVVideoExpectedSourceFrameRateKey:@(FPS),
                AVVideoMaxKeyFrameIntervalKey:@60,AVVideoAllowFrameReorderingKey:@NO}}];
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:@{
            (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey:@(Side), (id)kCVPixelBufferHeightKey:@(Side),
            (id)kCVPixelBufferCGBitmapContextCompatibilityKey:@YES}];
    AVAssetWriterInput *audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
        outputSettings:@{AVFormatIDKey:@(kAudioFormatMPEG4AAC),AVSampleRateKey:@(Rate),
                         AVNumberOfChannelsKey:@1,AVEncoderBitRateKey:@128000}];
    if (![writer canAddInput:video]) return NO;
    [writer addInput:video];
    if (![writer canAddInput:audio]) return NO;
    [writer addInput:audio];
    writer.shouldOptimizeForNetworkUse = YES;
    if (![writer startWriting]) return NO;
    [writer startSessionAtSourceTime:kCMTimeZero];

    // Feed both tracks on the export worker. Either encoder can apply backpressure.
    int64_t frame = 0, frames = (scene->samples+Hop-1)/Hop;
    double lastProgress = NSProcessInfo.processInfo.systemUptime;
    while (frame < frames || file.framePosition < scene->samples) @autoreleasepool {
        if (writer.status != AVAssetWriterStatusWriting) return NO;
        BOOL progress = NO;
        if (frame < frames && video.readyForMoreMediaData) {
            if (!appendFrame(adaptor,scene,frame)) return NO;
            if (++frame == frames) [video markAsFinished];
            progress = YES;
        }
        if (file.framePosition < scene->samples && audio.readyForMoreMediaData) {
            if (!appendSound(audio,file,pcm)) return NO;
            if (file.framePosition == scene->samples) [audio markAsFinished];
            progress = YES;
        }
        if (progress) lastProgress = NSProcessInfo.processInfo.systemUptime;
        else if (NSProcessInfo.processInfo.systemUptime-lastProgress > 30) return NO;
        else [NSThread sleepForTimeInterval:.002];
    }
    [writer endSessionAtSourceTime:CMTimeMake(scene->samples,Rate)];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return writer.status == AVAssetWriterStatusCompleted;
}

// Input is always the app's 44.1 kHz mono mixdown. The caller publishes only a completed movie.
BOOL writeVisualizer(NSURL *wav, NSURL *movie, NSUInteger day, NSURL *art) {
    Scene scene = {};
    AVAssetWriter *writer = nil;
    @try {
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:wav error:nil];
        if (file.length <= 0 || file.processingFormat.sampleRate != Rate || file.processingFormat.channelCount != 1) return NO;
        scene.samples = file.length;
        scene.levels = calloc((scene.samples+Hop-1)/Hop,sizeof(Level));
        AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:Hop];
        if (!pcm || !scene.levels || !analyze(file,&scene,pcm)) return NO;
        scene.cover = artwork(art);
        NSArray *days = @[@"FRI",@"SAT",@"SUN",@"MON",@"TUE",@"WED",@"THU"];
        NSString *date = [NSString stringWithFormat:@"%@  JAN %02lu  2027",days[(day-1)%7],day];
        scene.date = date;
        writer = [[AVAssetWriter alloc] initWithURL:movie fileType:AVFileTypeMPEG4 error:nil];
        return writer && encode(writer,&scene,file,pcm);
    } @catch (NSException *e) {
        NSLog(@"Visualizer export: %@",e.reason);
        return NO;
    } @finally {
        if (writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
        if (writer.error) NSLog(@"Visualizer export: %@",writer.error);
        if (scene.cover) CGImageRelease(scene.cover);
        free(scene.levels);
    }
}