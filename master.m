#import "master.h"
#include <math.h>

NSString *const MasterKeys[] = {@"enabled", @"normalize", @"bass_db", @"mid_db", @"treble_db",
    @"compression", @"gain_db", @"target_lufs", @"ceiling_dbtp"};
static const double low[]  = {0, 0, -12, -12, -12,   0, -24, -30, -12};
static const double high[] = {1, 1,  12,  12,  12, 100,  24,  -8,   0};

NSDictionary *masterDefaults(void) {
    return @{@"enabled":@NO, @"normalize":@YES, @"bass_db":@0, @"mid_db":@0, @"treble_db":@0,
             @"compression":@0, @"gain_db":@0, @"target_lufs":@(-14), @"ceiling_dbtp":@(-1.5)};
}

NSDictionary *masterSchema(void) {
    NSMutableDictionary *fields = [NSMutableDictionary new];
    for (int i=0; i<MasterFields; i++) {
        fields[MasterKeys[i]] = i < MasterBass ? @{@"type":@"boolean"} :
            @{@"type":@"number", @"minimum":@(low[i]), @"maximum":@(high[i])};
    }
    return fields;
}

NSDictionary *masterPatch(NSDictionary *current, NSDictionary *changes, NSString **error) {
    if (![changes isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *next = [current mutableCopy];
    for (NSString *key in changes) {
        if ([key isEqual:@"day"]) continue;
        int i = 0;
        while (i < MasterFields && ![MasterKeys[i] isEqual:key]) i++;
        id value = changes[key];
        BOOL numeric = [value isKindOfClass:NSNumber.class];
        BOOL boolean = numeric && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
        if (i == MasterFields || !numeric || boolean != (i < MasterBass) || !isfinite([value doubleValue]) ||
            [value doubleValue] < low[i] || [value doubleValue] > high[i]) {
            if (error) *error = i == MasterFields ? @"Unknown master setting." : i < MasterBass ?
                [NSString stringWithFormat:@"%@ must be true or false.",key] :
                [NSString stringWithFormat:@"%@ must be between %g and %g.",key,low[i],high[i]];
            return nil;
        }
        next[key] = value;
    }
    return [next copy];
}

static double db(double a) { return a > 1e-6 ? 20*log10(a) : -120; }
static double linear(double d) { return pow(10,d/20); }

// RBJ low shelf, bell (Q=0.8), high shelf. Reset state at the beginning of the song.
static void equalize(float *x, int64_t n, int band, double hz, double gain) {
    if (gain == 0) return;
    double A = pow(10,gain/40), w = 2*M_PI*hz/44100, c = cos(w);
    double b0,b1,b2,a0,a1,a2;
    if (!band) {
        double alpha = sin(w)/1.6;
        b0 = 1+alpha*A; b1 = -2*c; b2 = 1-alpha*A;
        a0 = 1+alpha/A; a1 = b1; a2 = 1-alpha/A;
    } else {
        double p = A+1, m = A-1, r = sqrt(2*A)*sin(w);
        b0 = A*(p+band*m*c+r); b1 = -2*A*(band*m+p*c); b2 = A*(p+band*m*c-r);
        a0 = p-band*m*c+r; a1 = 2*(band*m-p*c); a2 = p-band*m*c-r;
    }
    double z1=0,z2=0;
    for (int64_t i=0; i<n; i++) {
        double in=x[i], out=(b0*in+z1)/a0;
        z1=b1*in-a1*out+z2;
        z2=b2*in-a2*out;
        x[i]=out;
    }
}

// 12 ms attack, 120 ms release, -20 dBFS threshold. Amount blends 1:1 to 4:1.
static double compressMix(float *x, int64_t n, double amount) {
    if (!amount) return 0;
    double attack=exp(-1/(44100*.012)), release=exp(-1/(44100*.120));
    double env=0, minimum=1;
    for (int64_t i=0; i<n; i++) {
        double v=fabs(x[i]), k=v>env ? attack : release;
        env = k*env+(1-k)*v;
        double gain = env>.1 ? pow(10*env,-.75*amount/100) : 1;
        minimum = fmin(minimum,gain);
        x[i] *= gain;
    }
    return -db(minimum);
}

// Four phases: original samples and three Blackman-windowed sinc interpolators.
// Inspect the filter tails too; short clips can peak outside their sample centers.
enum { Radius = 12 };
static double scanPeaks(const float *x, int64_t n, float *envelope) {
    static float kernel[3][2*Radius];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int p=0;p<3;p++) {
            double sum=0;
            for (int j=0;j<2*Radius;j++) {
                double t=M_PI*(j-Radius+1-(p+1)*.25);
                double window=.42+.5*cos(t/Radius)+.08*cos(2*t/Radius);
                kernel[p][j]=window*sin(t)/t;
                sum+=kernel[p][j];
            }
            for (int j=0;j<2*Radius;j++) kernel[p][j]/=sum;
        }
    });
    double peak=0;
    for (int64_t i=-Radius;i<n+Radius;i++) {
        float a=0,b=0,c=0;
        int64_t start=i-Radius+1;
        int first=(int)MAX(0,-start), last=(int)MIN(2*Radius,n-start);
        for (int j=first;j<last;j++) {
            float v=x[start+j];
            a+=v*kernel[0][j]; b+=v*kernel[1][j]; c+=v*kernel[2][j];
        }
        double v=fmax(fabs(a),fmax(fabs(b),fabs(c)));
        if (i>=0 && i<n) v=fmax(v,fabs(x[i]));
        peak=fmax(peak,v);
        if (envelope && v>1e-8) {
            int64_t at=MAX(0,MIN(i,n-1));
            envelope[at]=fmax(envelope[at],v);
        }
    }
    return peak;
}

double truePeak(const float *x, int64_t n) { return db(scanPeaks(x,n,NULL)); }

NSDictionary *processMaster(float *x, int64_t n, NSDictionary *settings) {
    if (!x || n<=0) return nil;
    equalize(x,n,-1,160,[settings[@"bass_db"] doubleValue]);
    equalize(x,n,0,1200,[settings[@"mid_db"] doubleValue]);
    equalize(x,n,1,6500,[settings[@"treble_db"] doubleValue]);
    double reduction=compressMix(x,n,[settings[@"compression"] doubleValue]);
    double trim=[settings[@"gain_db"] doubleValue], gain=trim;
    // Reserve 0.2 dB for reconstruction differences between meters.
    double ceiling=linear([settings[@"ceiling_dbtp"] doubleValue]-.2);
    double target=[settings[@"target_lufs"] doubleValue];
    double initial=integratedLufs(x,n);
    BOOL normalize=[settings[@"normalize"] boolValue] && initial > -119;
    if (normalize) gain+=fmin(24,target-initial);
    float *env=malloc(n*sizeof(float)), *out=malloc(n*sizeof(float));
    if (!env || !out) { free(env); free(out); return nil; }
    // Compute the interpolated maxima once. Accumulate the limiter envelope
    // into out, then overwrite it with the limited samples on the forward pass.
    memset(env,0,n*sizeof(float));
    scanPeaks(x,n,env);
    double loudness=initial, minGain=1, peak=0;
    int64_t touched=0;
    // Recheck loudness after limiting, with a bounded correction for transient-heavy mixes.
    for (int pass=0;pass<3;pass++) {
        double scale=linear(gain);
        for (int64_t i=0;i<n;i++) out[i]=env[i]*scale>ceiling ? ceiling/(env[i]*scale) : 1;
        for (int64_t i=n-1;i>0;i--) out[i-1]=fmin(out[i-1],out[i]+1/(44100*.005));
        double g=1;
        minGain=1; touched=0;
        for (int64_t i=0;i<n;i++) {
            g=fmin(out[i],g+1/(44100*.065));
            minGain=fmin(minGain,g);
            if (g<.99999) touched++;
            out[i]=x[i]*scale*g;
        }
        loudness=integratedLufs(out,n);
        double delta=target+trim-loudness;
        if (!normalize || pass==2 || fabs(delta)<.15 || gain>=trim+24 || minGain<.25) break;
        gain=fmin(trim+24,gain+fmax(-2,fmin(2,delta)));
    }
    // Modulating gain changes the interpolated peaks. Verify the actual output.
    peak=scanPeaks(out,n,NULL);
    double safety=peak>ceiling ? ceiling/peak : 1;
    for (int64_t i=0;i<n;i++) x[i]=out[i]*safety;
    free(env); free(out);
    return @{@"lufs_integrated":@(loudness+db(safety)), @"true_peak_dbtp":@(db(peak*safety)),
             @"gain_db":@(gain), @"compression_reduction_db":@(reduction),
             @"limiter_reduction_db":@(-db(minGain*safety)), @"limited_samples":@(touched)};
}