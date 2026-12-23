#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SCEngineRecorder : NSObject

@property (atomic, assign) BOOL sc_engine_isVideoRecording;

+ (instancetype)sc_engine_sharedRecorder;

- (void)sc_engine_toggleVideo;

- (void)sc_engine_switchCamera;

- (void)sc_engine_capturePhoto;

- (void)sc_engine_abortAll;
- (void)sc_engine_restoreFormatForStabilizationOff;

- (void)sc_engine_restoreRingerIfInterrupted;

// 录像期间由控制中心调过来：设置手电筒档位（0 表示关）
- (BOOL)sc_engine_setRecordingTorchLevel:(float)level;

// 录像中切换手电筒，返回切换后是否亮着
- (BOOL)sc_engine_toggleRecordingTorch;

@end

NS_ASSUME_NONNULL_END
