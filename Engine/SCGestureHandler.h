#import <Foundation/Foundation.h>

@interface SCEngineGestureHandler : NSObject

+ (instancetype)sc_engine_sharedHandler;
- (void)sc_engine_pressVolumeUpWithActions:(id)actions;
- (void)sc_engine_pressVolumeDownWithActions:(id)actions;

- (void)sc_engine_releaseVolumeUp;
- (void)sc_engine_releaseVolumeDown;
@property (nonatomic, assign) BOOL pressUpTrackingAvailable;

@end
