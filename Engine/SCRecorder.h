#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SCEngineRecorder : NSObject

@property (atomic, assign) BOOL sc_engine_isVideoRecording;

+ (instancetype)sc_engine_sharedRecorder;

- (void)sc_engine_toggleVideo;

- (void)sc_engine_switchCamera;

- (void)sc_engine_capturePhoto;

- (void)sc_engine_abortAll;

- (void)sc_engine_restoreRingerIfInterrupted;

@end

NS_ASSUME_NONNULL_END
