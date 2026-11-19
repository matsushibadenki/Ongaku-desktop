#import <AVFoundation/AVFoundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface OngakuWarmShaperAudioUnit : AUAudioUnit
+ (nullable AVAudioUnitEffect *)makeNode;
- (void)setDrive:(float)drive;
- (void)setAntialias:(BOOL)enabled;
@end
NS_ASSUME_NONNULL_END
