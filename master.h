#import <Foundation/Foundation.h>

enum { MasterEnabled, MasterNormalize, MasterBass, MasterMid, MasterTreble, MasterCompression,
       MasterGain, MasterTarget, MasterCeiling, MasterFields };
extern NSString *const MasterKeys[MasterFields];
NSDictionary *masterDefaults(void);
NSDictionary *masterSchema(void);
NSDictionary *masterPatch(NSDictionary *current, NSDictionary *changes, NSString **error);
double integratedLufs(const float *x, int64_t n);
// Destructive only on a private, mono 44.1 kHz mix buffer.
NSDictionary *processMaster(float *x, int64_t n, NSDictionary *settings);
double truePeak(const float *x, int64_t n);