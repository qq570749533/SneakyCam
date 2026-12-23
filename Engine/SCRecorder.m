#import "SCRecorder.h"
#import "SCDiag.h"

#import "SCPaths.h"
#import "SCConfig.h"
#import "SCCompat.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <CoreMedia/CoreMedia.h>
#import <Photos/Photos.h>
#import <UIKit/UIKit.h>

#import <objc/message.h>
#import <errno.h>
#import <math.h>
#import <signal.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const SCEngineStateFilePath = @"/var/mobile/Library/YinCamera.state.plist";

static void SCEngineFixOwnership(NSString *path) {
    if (path.length > 0) {
        @try {
            chown(path.fileSystemRepresentation, 501, 501);
        } @catch (NSException *exception) {
        }
    }
}

static AVCaptureVideoOrientation SCEngineCurrentVideoOrientation(void) {
    UIDeviceOrientation deviceOrientation = [UIDevice currentDevice].orientation;
    if (deviceOrientation >= UIDeviceOrientationPortrait &&
        deviceOrientation <= UIDeviceOrientationLandscapeRight) {
        return (AVCaptureVideoOrientation)deviceOrientation;
    }

    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] &&
            scene.activationState == UISceneActivationStateForegroundActive &&
            ((UIWindowScene *)scene).interfaceOrientation != UIInterfaceOrientationUnknown) {
            switch (((UIWindowScene *)scene).interfaceOrientation) {
                case UIInterfaceOrientationPortraitUpsideDown:
                    return AVCaptureVideoOrientationPortraitUpsideDown;
                case UIInterfaceOrientationLandscapeRight:
                    return AVCaptureVideoOrientationLandscapeLeft;
                case UIInterfaceOrientationLandscapeLeft:
                    return AVCaptureVideoOrientationLandscapeRight;
                default:
                    return AVCaptureVideoOrientationPortrait;
            }
        }
    }
    return AVCaptureVideoOrientationPortrait;
}

@interface SCEngineRecorder () <AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate, AVCaptureVideoDataOutputSampleBufferDelegate>

@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *videoInput;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCaptureMovieFileOutput *movieOutput;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorLight;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorMedium;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorHeavy;
@property (nonatomic, strong) CHHapticEngine *hapticEngine;
@property (nonatomic, assign) BOOL hapticEngineReady;
@property (nonatomic, assign) BOOL tearingDown;
@property (nonatomic, strong) NSURL *currentVideoURL;
@property (nonatomic, strong) NSMutableArray *videoSegments;
@property (nonatomic, strong) NSURL *currentSegmentURL;
@property (nonatomic, assign) BOOL videoFinalizing;
@property (nonatomic, strong) NSString *forcedPreset;
// 上次真正跑起来的档位（含当时的画质设置），设置一改就失效
@property (nonatomic, strong) NSString *stickyTierPreset;
@property (nonatomic, assign) NSInteger stickyTierQuality;
@property (nonatomic, assign) NSInteger stabCachedLongSide;
@property (nonatomic, assign) BOOL stabilizationPresetMode;
// 启动即被打断的重试次数，避免无限重试
@property (nonatomic, assign) NSInteger recordingAbortRetries;
// 录制中防抖采样计数（用于「本段到底防没防抖」的结论）
@property (nonatomic, assign) NSInteger photoSettleHits;
@property (nonatomic, assign) NSTimeInterval photoConvergeStart;
@property (nonatomic, assign) NSInteger stabSampleOK;
@property (nonatomic, assign) NSInteger stabSampleTotal;
@property (nonatomic, assign) NSInteger sessionCameraPosition;
@property (nonatomic, assign) BOOL pendingCameraSwitch;
@property (nonatomic, strong) AVCaptureSession *photoSession;
@property (nonatomic, strong) AVCapturePhotoOutput *photoOutput;
// 录像会话里预挂的照片输出，用于「录像中拍照」
@property (nonatomic, strong) AVCapturePhotoOutput *videoPhotoOutput;
@property (nonatomic, strong) AVCaptureStillImageOutput *videoStillOutput;
@property (nonatomic, assign) BOOL videoPhotoDisabled;
@property (nonatomic, strong) AVCaptureVideoDataOutput *videoFrameOutput;
@property (nonatomic, assign) BOOL snapshotRequested;
@property (nonatomic, assign) BOOL photoCaptureInFlight;
@property (nonatomic, assign) NSTimeInterval photoCaptureStartedAt;
@property (nonatomic, assign) BOOL torchWasOnBeforeRecord;
@property (nonatomic, assign) BOOL ringerMuted;
@property (nonatomic, assign) BOOL torchOnInRecording;
@property (nonatomic, assign) float savedRingerVolume;
@property (nonatomic, strong) AVCaptureDeviceInput *photoInput;
@property (nonatomic, strong) NSURL *currentPhotoURL;

- (void)sc_engine_applyVideoOrientationToOutput;
- (void)sc_engine_sessionInterruptionEnded:(NSNotification *)notification;
- (void)sc_engine_sessionWasInterrupted:(NSNotification *)notification;
- (void)sc_engine_resumeAfterInterruption:(NSInteger)attempt;
- (void)sc_engine_diagSessionNotification:(NSNotification *)notification;
- (SCEngineConfig *)sc_engine_config;
- (BOOL)sc_engine_cfgBool:(NSString *)key def:(BOOL)defaultValue;
- (NSInteger)sc_engine_cfgInt:(NSString *)key def:(NSInteger)defaultValue;
- (double)sc_engine_cfgDouble:(NSString *)key def:(double)defaultValue;
- (NSString *)sc_engine_cfgString:(NSString *)key def:(NSString *)defaultValue;
- (BOOL)sc_engine_ensureVideoPermission;
- (BOOL)sc_engine_ensureAudioPermission;
- (AVCaptureDevice *)sc_engine_videoDeviceForPosition:(AVCaptureDevicePosition)position ultraWide:(BOOL)ultraWide;
- (AVCaptureSessionPreset)sc_engine_presetFromQuality;
- (NSInteger)sc_engine_configuredFPS;
- (CGSize)sc_engine_targetVideoSize;
- (BOOL)sc_engine_format:(AVCaptureDeviceFormat *)format supportsFPS:(NSInteger)fps;
- (NSInteger)sc_engine_maxFPSForFormat:(AVCaptureDeviceFormat *)format;
- (AVCaptureDeviceFormat *)sc_engine_bestFormatForDevice:(AVCaptureDevice *)device;
- (NSInteger)sc_engine_bestFPSForFormat:(AVCaptureDeviceFormat *)format preferred:(NSInteger)preferred;
- (void)sc_engine_applyVideoFormat:(AVCaptureDeviceFormat *)format toDevice:(AVCaptureDevice *)device;
- (void)sc_engine_applyFrameDurations:(NSInteger)fps toDevice:(AVCaptureDevice *)device;
- (void)sc_engine_applyTorchToDevice:(AVCaptureDevice *)device;
- (void)sc_engine_disableTorchForDevice:(AVCaptureDevice *)device;
- (void)sc_engine_applyTorchForRecording;
- (BOOL)sc_engine_recordingTorchOn;
- (BOOL)sc_engine_activateAudioSessionForRecording:(BOOL)playAndRecord;
- (void)sc_engine_deactivateAudioSessionIfIdle;
- (BOOL)sc_engine_setupSessionWithMovieOutput:(BOOL)withMovieOutput recordAudio:(BOOL)recordAudio;
- (void)sc_engine_teardownSession;
- (NSString *)sc_engine_fileBaseNameForType:(NSString *)type;
- (NSURL *)sc_engine_outputURLForType:(NSString *)type ext:(NSString *)ext;
- (void)sc_engine_saveVideoToLibrary:(NSURL *)url completion:(void (^)(BOOL success))completion;
- (void)sc_engine_performSaveVideo:(NSURL *)url completion:(void (^)(BOOL success))completion;
- (void)sc_engine_saveToPhotosAndCleanup:(NSURL *)url cleanupURLs:(NSArray *)cleanupURLs;
- (void)sc_engine_savePhotoToLibrary:(NSURL *)url completion:(void (^)(BOOL success))completion;
- (void)sc_engine_performSavePhoto:(NSURL *)url completion:(void (^)(BOOL success))completion;
- (void)sc_engine_ensureHapticsAllowed;
- (BOOL)sc_engine_playCoreHapticWithIntensity:(double)intensity sharpness:(double)sharpness duration:(double)duration;
- (void)sc_engine_fireHapticForEvent:(NSString *)eventName;
- (void)sc_engine_broadcastState;
- (NSString *)sc_engine_tierNameForPreset:(NSString *)preset;
- (CGSize)sc_engine_sizeForPreset:(NSString *)preset;
- (void)sc_engine_continueRecordingAfterCameraSwitch;
- (void)sc_engine_cleanupPhotoSession;
- (void)sc_engine_firePhotoOutput:(AVCapturePhotoOutput *)photoOutput;
- (void)sc_engine_firePhotoOutput:(AVCapturePhotoOutput *)photoOutput attempt:(NSInteger)attempt;
- (void)sc_engine_recoverVideoPhotoOutput;
- (BOOL)sc_engine_attachFrameSnapshotOutput:(AVCaptureSession *)session;
- (void)sc_engine_saveSnapshotFromSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (id)sc_engine_videoCaptureOutput;
- (void)sc_engine_fireStillImageOutput:(AVCaptureStillImageOutput *)stillOutput;
- (void)sc_engine_innerCapturePhoto;
- (void)sc_engine_firePhotoAfterConvergence:(AVCapturePhotoOutput *)photoOutput
                                  device:(AVCaptureDevice *)device
                                 attempt:(NSInteger)attempt;
- (void)sc_engine_innerStartVideo;
- (void)sc_engine_innerStopVideo;
- (BOOL)sc_engine_ownsSession:(AVCaptureSession *)session;
- (void)sc_engine_finalizeVideoSegments;
- (void)sc_engine_applyVideoStabilizationToOutput:(AVCaptureMovieFileOutput *)output;
- (void)sc_engine_finalizeStabilizationAttempt:(NSInteger)attempt;
- (BOOL)sc_engine_negotiateStabilizationForConnection:(AVCaptureConnection *)connection;
- (AVCaptureDeviceFormat *)sc_engine_stabFormatForDevice:(AVCaptureDevice *)device
                                               longSide:(NSInteger)longSide
                                                    fps:(NSInteger)fps;
- (void)sc_engine_restabilizeAfterCameraSwitch:(NSInteger)attempt;
- (void)sc_engine_upgradePhotoOutputIfNeeded;
- (void)sc_engine_restoreFormatForStabilizationOff;
- (NSInteger)sc_engine_bestStabilizationModeForDevice:(AVCaptureDevice *)device;
- (NSString *)sc_engine_stabilizationModeName:(NSInteger)mode;
- (BOOL)sc_engine_negotiateStabilizationPresetForSession:(AVCaptureSession *)session
                                                  device:(AVCaptureDevice *)device;
- (void)sc_engine_muteRingerForRecording;
- (void)sc_engine_restoreRingerIfInterrupted;
- (void)sc_engine_restoreRingerAfterRecording;
- (float)sc_engine_ringerVolume;
- (BOOL)sc_engine_setRingerVolume:(float)volume;
- (AVCaptureDevice *)sc_engine_deviceForConnection:(AVCaptureConnection *)connection;
- (NSInteger)sc_engine_currentFPSForDevice:(AVCaptureDevice *)device;
- (BOOL)sc_engine_connection:(AVCaptureConnection *)connection
    supportsStabilization:(AVCaptureVideoStabilizationMode)mode;
- (BOOL)sc_engine_stabilizationEnabled;
- (void)sc_engine_writeStabilizationRawForConnection:(AVCaptureConnection *)connection;
- (NSInteger)sc_engine_currentStabilizationMode;
- (void)sc_engine_applyOutputMetadata:(AVCaptureMovieFileOutput *)output;
- (void)sc_engine_sampleStabilization;
- (void)sc_engine_refreshLiveDiagnostics;

@end

@implementation SCEngineRecorder

+ (instancetype)sc_engine_sharedRecorder {
    static SCEngineRecorder *sharedRecorder;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedRecorder = [[self alloc] init];
    });
    return sharedRecorder;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessionQueue = dispatch_queue_create("com.spark.SneakyCam.session", DISPATCH_QUEUE_SERIAL);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(sc_engine_sessionInterruptionEnded:)
                                                     name:AVCaptureSessionInterruptionEndedNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(sc_engine_sessionWasInterrupted:)
                                                     name:AVCaptureSessionWasInterruptedNotification
                                                   object:nil];
        
        for (NSNotificationName diagName in @[AVCaptureSessionWasInterruptedNotification,
                                              AVCaptureSessionInterruptionEndedNotification,
                                              AVCaptureSessionRuntimeErrorNotification,
                                              AVCaptureSessionDidStartRunningNotification,
                                              AVCaptureSessionDidStopRunningNotification]) {
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(sc_engine_diagSessionNotification:)
                                                         name:diagName
                                                       object:nil];
        }
        
        dispatch_async(_sessionQueue, ^{
            @try {
                NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:SCEngineStateFilePath];
                if ([state[@"video"] boolValue]) {
                    int owner = [state[@"videoOwner"] intValue];
                    if (owner < 1 || (kill(owner, 0) != 0 && errno == ESRCH)) {
                        NSMutableDictionary *mutableState = [state mutableCopy];
                        if (!mutableState) {
                            mutableState = [NSMutableDictionary dictionary];
                        }
                        mutableState[@"video"] = @NO;
                        mutableState[@"videoOwner"] = @0;
                        [mutableState writeToFile:SCEngineStateFilePath atomically:YES];
                        @try {
                            chmod(SCEngineStateFilePath.fileSystemRepresentation, 0666);
                        } @catch (NSException *exception) {
                        }
                    }
                }
            } @catch (NSException *exception) {
            }
        });
    }
    return self;
}

#pragma mark - 方向与中断恢复

- (void)sc_engine_applyVideoOrientationToOutput {
    for (AVCaptureConnection *connection in self.movieOutput.connections) {
        if (connection.isVideoOrientationSupported) {
            connection.videoOrientation = SCEngineCurrentVideoOrientation();
        }
    }
}

- (void)sc_engine_sessionWasInterrupted:(NSNotification *)notification {
    if (![self sc_engine_ownsSession:notification.object]) {
        return;
    }
    if (!self.sc_engine_isVideoRecording) {
        return;
    }
    NSDictionary *info = notification.userInfo;
    NSNumber *reason = info[AVCaptureSessionInterruptionReasonKey];
    SCDiagNote(@"videoInterrupt",
               [NSString stringWithFormat:@"录像被打断（原因 %@），恢复后会自动续录",
                reason ?: @"未知"]);
}

- (void)sc_engine_diagSessionNotification:(NSNotification *)notification {
    @try {
        NSError *error = notification.userInfo[AVCaptureSessionErrorKey];
        NSString *detail = error
            ? [NSString stringWithFormat:@"%ld %@", (long)error.code, error.localizedDescription ?: @""]
            : @"无错误对象";
        SCDiagNote(@"sessionEvent",
                   [NSString stringWithFormat:@"%@ %@", notification.name, detail]);
    } @catch (NSException *exception) {
    }
}

- (void)sc_engine_sessionInterruptionEnded:(NSNotification *)notification {
    if (![self sc_engine_ownsSession:notification.object]) {
        return;
    }
    dispatch_async(self.sessionQueue, ^{
        [self sc_engine_resumeAfterInterruption:0];
    });
}

- (void)sc_engine_resumeAfterInterruption:(NSInteger)attempt {
    if (!self.sc_engine_isVideoRecording) {
        return;
    }
    if (!self.session || !self.movieOutput) {
        // 会话/输出已经没了（启动阶段就被打断）：标志必须复位，否则控制中心一直显示「录像中」，
        // 下一次按键会被当成「停止」，表现就是「点了录像却没录上」
        self.sc_engine_isVideoRecording = NO;
        [self sc_engine_broadcastState];
        SCDiagNote(@"videoFail", @"录像启动被打断（会话已失效），状态已复位，可再按一次");
        return;
    }
    if (self.movieOutput.isRecording) {
        return;
    }
    if (!self.session.isRunning) {
        [self.session startRunning];
    }
    if (self.session.isRunning && self.movieOutput.connections.count > 0) {
        NSURL *segmentURL = [self sc_engine_outputURLForType:@"video" ext:@"mov"];
        self.currentSegmentURL = segmentURL;
        [self sc_engine_applyVideoOrientationToOutput];
        [self.movieOutput startRecordingToOutputFileURL:segmentURL recordingDelegate:self];
        [self sc_engine_broadcastState];
        SCDiagNote(@"videoInterrupt",
                   [NSString stringWithFormat:@"被打断后已自动续录（第 %ld 次尝试）", (long)(attempt + 1)]);
        return;
    }
    // 设备还被占用（例如系统手电筒正拿着摄像头），等它释放再续
    if (attempt < 10) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
                           [self sc_engine_resumeAfterInterruption:attempt + 1];
                       });
        return;
    }
    // 续不上就把这次录像正常收掉，绝不让「正在录像」的标志卡住（会连带拦掉系统手电筒）
    self.sc_engine_isVideoRecording = NO;
    self.torchOnInRecording = NO;
    self.torchWasOnBeforeRecord = NO;
    if (self.session) {
        [self sc_engine_teardownSession];
    }
    [self sc_engine_broadcastState];
    SCDiagNote(@"videoInterrupt", @"被打断后设备一直被占用，本段录像已停在打断处（可重开录像续拍）");
}

#pragma mark - 配置读取

- (SCEngineConfig *)sc_engine_config {
    return [SCEngineConfig sc_engine_shared];
}

- (BOOL)sc_engine_cfgBool:(NSString *)key def:(BOOL)defaultValue {
    return [[self sc_engine_config] sc_engine_boolForKey:key defaultValue:defaultValue];
}

- (NSInteger)sc_engine_cfgInt:(NSString *)key def:(NSInteger)defaultValue {
    return [[self sc_engine_config] sc_engine_integerForKey:key defaultValue:defaultValue];
}

- (double)sc_engine_cfgDouble:(NSString *)key def:(double)defaultValue {
    return [[self sc_engine_config] sc_engine_doubleForKey:key defaultValue:defaultValue];
}

- (NSString *)sc_engine_cfgString:(NSString *)key def:(NSString *)defaultValue {
    return [[self sc_engine_config] sc_engine_stringForKey:key defaultValue:defaultValue];
}

#pragma mark - 权限

- (BOOL)sc_engine_ensureVideoPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) {
        return YES;
    }
    if (status == AVAuthorizationStatusRestricted || status == AVAuthorizationStatusDenied) {
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                             completionHandler:^(BOOL grantedAccess) {
                                 granted = grantedAccess;
                                 dispatch_semaphore_signal(semaphore);
                             }];
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    return granted;
}

- (BOOL)sc_engine_ensureAudioPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusAuthorized) {
        return YES;
    }
    if (status == AVAuthorizationStatusRestricted || status == AVAuthorizationStatusDenied) {
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                             completionHandler:^(BOOL grantedAccess) {
                                 granted = grantedAccess;
                                 dispatch_semaphore_signal(semaphore);
                             }];
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    return granted;
}

#pragma mark - 设备与格式选择

- (AVCaptureDevice *)sc_engine_videoDeviceForPosition:(AVCaptureDevicePosition)position ultraWide:(BOOL)ultraWide {
    NSMutableArray *deviceTypes = [NSMutableArray array];
    if (position == AVCaptureDevicePositionBack) {
        if (ultraWide) {
            [deviceTypes addObject:AVCaptureDeviceTypeBuiltInUltraWideCamera];
        }
        [deviceTypes addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
        [deviceTypes addObject:AVCaptureDeviceTypeBuiltInTelephotoCamera];
    } else {
        [deviceTypes addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
    }

    AVCaptureDeviceDiscoverySession *discoverySession =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:deviceTypes
                                                               mediaType:AVMediaTypeVideo
                                                                position:position];
    
    for (AVCaptureDeviceType deviceType in deviceTypes) {
        for (AVCaptureDevice *device in discoverySession.devices) {
            if ([device.deviceType isEqualToString:deviceType]) {
                return device;
            }
        }
    }
    return discoverySession.devices.firstObject;
}

- (NSString *)sc_engine_qualityPreset {
    NSInteger quality = [self sc_engine_cfgInt:@"videoQuality" def:0];
    if (quality == 3) {
        return AVCaptureSessionPreset3840x2160;
    }
    if (quality == 2) {
        return AVCaptureSessionPreset640x480;
    }
    if (quality == 1) {
        return AVCaptureSessionPreset1280x720;
    }
    return AVCaptureSessionPreset1920x1080;
}

// 当前实际该用的档位：本次降级尝试 > 上次跑通的档位 > 设置里的画质
- (NSString *)sc_engine_effectivePreset {
    if (self.forcedPreset) {
        return self.forcedPreset;
    }
    if (self.stickyTierPreset &&
        self.stickyTierQuality == [self sc_engine_cfgInt:@"videoQuality" def:0]) {
        return self.stickyTierPreset;
    }
    return [self sc_engine_qualityPreset];
}

- (AVCaptureSessionPreset)sc_engine_presetFromQuality {
    return [self sc_engine_effectivePreset];
}

- (NSInteger)sc_engine_configuredFPS {
    NSInteger fps = [self sc_engine_cfgInt:@"videoFPS" def:30];
    switch (fps) {
        case 24:
        case 25:
        case 30:
        case 60:
        case 120:
        case 240:
            return fps;
        default:
            return 30;
    }
}

- (CGSize)sc_engine_targetVideoSize {
    return [self sc_engine_sizeForPreset:[self sc_engine_effectivePreset]];
}

- (NSString *)sc_engine_tierNameForPreset:(NSString *)preset {
    if ([preset isEqualToString:AVCaptureSessionPreset3840x2160]) return @"4K";
    if ([preset isEqualToString:AVCaptureSessionPreset1280x720]) return @"720p";
    if ([preset isEqualToString:AVCaptureSessionPreset640x480]) return @"480p";
    return @"1080p";
}

- (CGSize)sc_engine_sizeForPreset:(NSString *)preset {
    if ([preset isEqualToString:AVCaptureSessionPreset3840x2160]) return CGSizeMake(3840, 2160);
    if ([preset isEqualToString:AVCaptureSessionPreset1280x720]) return CGSizeMake(1280, 720);
    if ([preset isEqualToString:AVCaptureSessionPreset640x480]) return CGSizeMake(640, 480);
    return CGSizeMake(1920, 1080);
}

// 逐档尝试：从设定档位往下退，每档先带音频再不带音频，各只试一次，避免拖太久
- (BOOL)sc_engine_tryStartOnce:(double)waitSeconds {
    [self.session startRunning];
    if (self.session.isRunning) {
        return YES;
    }
    usleep((useconds_t)(waitSeconds * 1000000.0));
    [self.session startRunning];
    return self.session.isRunning;
}

- (BOOL)sc_engine_format:(AVCaptureDeviceFormat *)format supportsFPS:(NSInteger)fps {
    CMTime frameDuration = CMTimeMake(1, (int32_t)fps);
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        if (CMTimeCompare(frameDuration, range.minFrameDuration) >= 0 &&
            CMTimeCompare(frameDuration, range.maxFrameDuration) <= 0) {
            return YES;
        }
    }
    return NO;
}

- (NSInteger)sc_engine_maxFPSForFormat:(AVCaptureDeviceFormat *)format {
    NSInteger best = 0;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        double minSeconds = CMTimeGetSeconds(range.minFrameDuration);
        if (minSeconds > 0) {
            NSInteger fps = (NSInteger)llround(1.0 / minSeconds);
            if (fps > best) {
                best = fps;
            }
        }
    }
    return best;
}

- (AVCaptureDeviceFormat *)sc_engine_bestFormatForDevice:(AVCaptureDevice *)device {
    if (!device) {
        return nil;
    }
    NSInteger fps = [self sc_engine_configuredFPS];
    CGSize targetSize = [self sc_engine_targetVideoSize];
    double targetLongSide = MAX(targetSize.width, targetSize.height);
    double targetShortSide = MIN(targetSize.width, targetSize.height);
    double targetArea = targetLongSide * targetShortSide;

    AVCaptureDeviceFormat *exactFormat = nil;
    NSInteger exactFormatMaxFPS = 0;
    AVCaptureDeviceFormat *bestUnderTargetFormat = nil;
    double bestUnderTargetArea = -1;
    AVCaptureDeviceFormat *largestFormat = nil;
    double largestArea = -1;

    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dimensions.width <= 0 || dimensions.height <= 0) {
            continue;
        }
        double longSide = MAX(dimensions.width, dimensions.height);
        double shortSide = MIN(dimensions.width, dimensions.height);
        BOOL exactSize = fabs(longSide - targetLongSide) < 1.0 &&
                         fabs(shortSide - targetShortSide) < 1.0;
        BOOL supportsFPS = [self sc_engine_format:format supportsFPS:fps];
        if (exactSize && supportsFPS) {
            return format;
        }
        if (exactSize) {
            NSInteger maxFPS = [self sc_engine_maxFPSForFormat:format];
            if (!exactFormat || maxFPS > exactFormatMaxFPS) {
                exactFormat = format;
                exactFormatMaxFPS = maxFPS;
            }
        }
        if (supportsFPS) {
            double area = longSide * shortSide;
            if (area <= targetArea + 1.0 && area > bestUnderTargetArea) {
                bestUnderTargetArea = area;
                bestUnderTargetFormat = format;
            }
            if (area > largestArea) {
                largestArea = area;
                largestFormat = format;
            }
        }
    }

    if (exactFormat) {
        return exactFormat;
    }
    return bestUnderTargetFormat ?: largestFormat;
}

- (NSInteger)sc_engine_bestFPSForFormat:(AVCaptureDeviceFormat *)format preferred:(NSInteger)preferred {
    if ([self sc_engine_format:format supportsFPS:preferred]) {
        return preferred;
    }
    NSInteger bestBelow = 0;
    NSInteger bestAbove = 0;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        double minSeconds = CMTimeGetSeconds(range.minFrameDuration);
        double maxSeconds = CMTimeGetSeconds(range.maxFrameDuration);
        if (minSeconds > 0 && maxSeconds > 0) {
            NSInteger maxFPS = (NSInteger)(1.0 / minSeconds);
            NSInteger minFPS = (NSInteger)(1.0 / maxSeconds);
            if (maxFPS > bestBelow && maxFPS < preferred) {
                bestBelow = maxFPS;
            }
            if (minFPS > preferred && (bestAbove == 0 || minFPS < bestAbove)) {
                bestAbove = minFPS;
            }
        }
    }
    if (bestBelow >= 1) {
        return bestBelow;
    }
    if (bestAbove >= 1) {
        return bestAbove;
    }
    return 30;
}

- (AVCaptureDevice *)sc_engine_deviceForConnection:(AVCaptureConnection *)connection {
    @try {
        AVCaptureInputPort *port = connection.inputPorts.firstObject;
        id input = port ? [port valueForKey:@"input"] : nil;
        if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
            return [(AVCaptureDeviceInput *)input device];
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

- (NSInteger)sc_engine_currentFPSForDevice:(AVCaptureDevice *)device {
    CMTime duration = device.activeVideoMinFrameDuration;
    double seconds = CMTimeGetSeconds(duration);
    if (seconds > 0.0001) {
        return (NSInteger)llround(1.0 / seconds);
    }
    return [self sc_engine_maxFPSForFormat:device.activeFormat];
}

- (BOOL)sc_engine_connection:(AVCaptureConnection *)connection
    supportsStabilization:(AVCaptureVideoStabilizationMode)mode {
    if (![(id)connection respondsToSelector:@selector(isVideoStabilizationModeSupported:)]) {
        return mode == AVCaptureVideoStabilizationModeAuto;
    }
    return [(id)connection isVideoStabilizationModeSupported:mode];
}

- (void)sc_engine_finalizeStabilizationAttempt:(NSInteger)attempt {
    if (![self sc_engine_stabilizationEnabled]) {
        return;
    }
    AVCaptureMovieFileOutput *output = self.movieOutput;
    if (!output) {
        return;
    }
    // 必须取视频连接：movieOutput 还有音频连接，取第一个会拿到音频，
    // 它永远不支持防抖，于是 30 帧也会被误报成「实际未生效」
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    if (!connection) {
        if (attempt < 4) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           self.sessionQueue, ^{
                [self sc_engine_finalizeStabilizationAttempt:attempt + 1];
            });
        }
        return;
    }
    // 刚 commitConfiguration 时连接还没就绪，isVideoStabilizationSupported 会假报 NO，
    // 等会话跑起来再看，别把「还没准备好」当成「机型不支持」
    if (!connection.isVideoStabilizationSupported) {
        if (attempt < 5) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           self.sessionQueue, ^{
                [self sc_engine_finalizeStabilizationAttempt:attempt + 1];
            });
            return;
        }
        SCDiagNote(@"stabilization", @"此档位不支持防抖");
        return;
    }
    // 开了防抖就让它真正生效：当前档位拿不到电影级防抖时，自动换一个支持的格式/帧率
    if (!self.movieOutput.isRecording) {
        // 先补挂拍照输出：它会 commitConfiguration，而 commit 会清空连接的防抖设置，
        // 必须在设防抖之前做，否则刚设好就被重置，active 永远 Off
        [self sc_engine_upgradePhotoOutputIfNeeded];
        [self sc_engine_negotiateStabilizationForConnection:connection];
    }
    [self sc_engine_applyVideoStabilizationToOutput:output];
    AVCaptureVideoStabilizationMode active = connection.activeVideoStabilizationMode;
    if (active == AVCaptureVideoStabilizationModeOff && !self.movieOutput.isRecording) {
        // 上一次判定可能还没稳定，再强行协商一次再读
        if ([self sc_engine_negotiateStabilizationForConnection:connection]) {
            [self sc_engine_applyVideoStabilizationToOutput:output];
            active = connection.activeVideoStabilizationMode;
        }
    }
    if (active == AVCaptureVideoStabilizationModeOff && attempt < 3) {
        // 系统要几帧才真正接上防抖，再等一会儿重读
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            [self sc_engine_finalizeStabilizationAttempt:attempt + 1];
        });
        return;
    }
    [self sc_engine_writeStabilizationRawForConnection:connection];
    NSString *name = ((NSInteger)active) == 3 ? @"电影级扩展"
                     : (active == AVCaptureVideoStabilizationModeCinematic ? @"电影级"
                     : (active == AVCaptureVideoStabilizationModeStandard ? @"标准"
                     : (active == AVCaptureVideoStabilizationModeAuto ? @"自动" : @"未生效")));
    SCDiagNote(@"stabilizationActive", name);
}

- (NSInteger)sc_engine_bestStabilizationModeForDevice:(AVCaptureDevice *)device {
    if (!device) {
        return 0;
    }
    // 3=CinematicExtended（iPhone 14 动作模式）2=Cinematic 1=Standard
    AVCaptureDeviceFormat *format = device.activeFormat;
    if (![format respondsToSelector:@selector(isVideoStabilizationModeSupported:)]) {
        return 0;
    }
    NSInteger modes[] = {3, 2, 1};
    for (int i = 0; i < 3; i++) {
        NSInteger mode = modes[i];
        if ([(id)format isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)mode]) {
            return mode;
        }
    }
    return 0;
}

- (NSString *)sc_engine_stabilizationModeName:(NSInteger)mode {
    return mode == 3 ? @"电影级扩展" : (mode == 2 ? @"电影级" : (mode == 1 ? @"标准" : @"无"));
}

- (BOOL)sc_engine_negotiateStabilizationPresetForSession:(AVCaptureSession *)session
                                                  device:(AVCaptureDevice *)device {
    if (!session || !device || !self.movieOutput) {
        return NO;
    }
    NSArray<NSString *> *ladder = @[AVCaptureSessionPreset3840x2160,
                                    AVCaptureSessionPreset1920x1080,
                                    AVCaptureSessionPreset1280x720];
    NSString *preferred = self.forcedPreset ?: [self sc_engine_presetFromQuality];
    NSUInteger begin = 0;
    if (preferred) {
        NSUInteger index = [ladder indexOfObject:preferred];
        if (index != NSNotFound) {
            begin = index;
        }
    }
    for (NSUInteger i = begin; i < ladder.count; i++) {
        if (![session canSetSessionPreset:ladder[i]]) {
            continue;
        }
        session.sessionPreset = ladder[i];
        NSInteger mode = [self sc_engine_bestStabilizationModeForDevice:device];
        if (mode > 0) {
            SCDiagNote(@"stabilizationTier",
                       [NSString stringWithFormat:@"防抖优先：%@ / %@",
                        ladder[i], [self sc_engine_stabilizationModeName:mode]]);
            return YES;
        }
    }
    // 所有预设档位的格式都不给防抖：退回用户自定格式，至少保住画质/帧率
    self.stabilizationPresetMode = NO;
    if ([session canSetSessionPreset:AVCaptureSessionPresetInputPriority]) {
        session.sessionPreset = AVCaptureSessionPresetInputPriority;
    }
    AVCaptureDeviceFormat *best = [self sc_engine_bestFormatForDevice:device];
    if (best) {
        [self sc_engine_applyVideoFormat:best toDevice:device];
    }
    NSInteger mode = [self sc_engine_bestStabilizationModeForDevice:device];
    SCDiagNote(@"stabilizationTier",
               [NSString stringWithFormat:@"各档位都不支持防抖（当前格式支持：%@）",
                [self sc_engine_stabilizationModeName:mode]]);
    return NO;
}

- (void)sc_engine_restabilizeAfterCameraSwitch:(NSInteger)attempt {
    if (![self sc_engine_stabilizationEnabled]) {
        return;
    }
    AVCaptureConnection *connection = [self.movieOutput connectionWithMediaType:AVMediaTypeVideo];
    if (!connection || !connection.isVideoStabilizationSupported) {
        if (attempt < 4) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           self.sessionQueue, ^{
                [self sc_engine_restabilizeAfterCameraSwitch:attempt + 1];
            });
        }
        return;
    }
    if (![self sc_engine_connection:connection
             supportsStabilization:AVCaptureVideoStabilizationModeCinematic]) {
        [self sc_engine_negotiateStabilizationForConnection:connection];
    }
    [self sc_engine_applyVideoStabilizationToOutput:self.movieOutput];
    AVCaptureVideoStabilizationMode active = connection.activeVideoStabilizationMode;
    if (active == AVCaptureVideoStabilizationModeOff && attempt < 3) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            [self sc_engine_restabilizeAfterCameraSwitch:attempt + 1];
        });
        return;
    }
    NSString *name = active == AVCaptureVideoStabilizationModeCinematic ? @"电影级"
                     : (active == AVCaptureVideoStabilizationModeStandard ? @"标准"
                     : (active == AVCaptureVideoStabilizationModeAuto ? @"自动" : @"未生效"));
    SCDiagNote(@"stabilizationActive", name);
}

- (void)sc_engine_upgradePhotoOutputIfNeeded {
    if (![self sc_engine_cfgBool:@"photoDuringVideo" def:NO]) {
        return;
    }
    if (self.movieOutput.isRecording || self.videoPhotoOutput || !self.session) {
        return;
    }
    if (!self.videoStillOutput && !self.videoFrameOutput) {
        return;
    }
    AVCapturePhotoOutput *photoOutput = [[AVCapturePhotoOutput alloc] init];
    [self.session beginConfiguration];
    BOOL added = NO;
    @try {
        if ([self.session canAddOutput:photoOutput]) {
            [self.session addOutput:photoOutput];
            added = YES;
        }
    } @catch (NSException *exception) {
    }
    [self.session commitConfiguration];
    if (added) {
        self.videoPhotoOutput = photoOutput;
        SCDiagNote(@"photoDuringVideoAttach", @"降档后已重挂全分辨率拍照输出");
    }
}

- (void)sc_engine_restoreFormatForStabilizationOff {
    if ([self sc_engine_stabilizationEnabled]) {
        return;
    }
    // 关开关就要立刻见到效果：连接层关防抖在录制中也允许，先做这一步
    [self sc_engine_applyVideoStabilizationToOutput:self.movieOutput];
    self.stabilizationPresetMode = NO;
    if (self.movieOutput.isRecording) {
        // 正在录：画质/会话结构不动，等这段录完再按设置重挑
        SCDiagNote(@"stabilizationTier", @"已关防抖（录制中先不动画质，下段生效）");
        return;
    }
    dispatch_async(self.sessionQueue, ^{
        @try {
            AVCaptureDevice *device = self.videoInput.device;
            if (!device) {
                self.stabCachedLongSide = 0;
                return;
            }
            if ([self.session canSetSessionPreset:AVCaptureSessionPresetInputPriority]) {
                self.session.sessionPreset = AVCaptureSessionPresetInputPriority;
            }
            AVCaptureDeviceFormat *best = [self sc_engine_bestFormatForDevice:device];
            if (best && best != device.activeFormat) {
                [self sc_engine_applyVideoFormat:best toDevice:device];
                SCDiagNote(@"stabilizationTier", @"防抖已关闭，画质/帧率恢复按设置");
            }
            [self sc_engine_applyVideoStabilizationToOutput:self.movieOutput];
            self.stabCachedLongSide = 0;
        } @catch (NSException *exception) {
        }
    });
}

- (AVCaptureDeviceFormat *)sc_engine_stabFormatForDevice:(AVCaptureDevice *)device
                                               longSide:(NSInteger)longSide
                                                    fps:(NSInteger)fps {
    if (!device || longSide <= 0) {
        return nil;
    }
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (MAX(dims.width, dims.height) != longSide) {
            continue;
        }
        if (![self sc_engine_format:format supportsFPS:fps]) {
            continue;
        }
        return format;
    }
    return nil;
}

- (NSString *)sc_engine_stabTierNameForFormat:(AVCaptureDeviceFormat *)format {
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    NSInteger shortSide = MIN(dims.width, dims.height);
    return shortSide >= 2000 ? @"4K" : (shortSide >= 1000 ? @"1080p" : (shortSide >= 700 ? @"720p" : @"480p"));
}

- (BOOL)sc_engine_negotiateStabilizationForConnection:(AVCaptureConnection *)connection {
    if (!connection || ![self sc_engine_stabilizationEnabled]) {
        return NO;
    }
    if (!connection.isVideoStabilizationSupported) {
        return NO;
    }
    if ([self sc_engine_connection:connection
             supportsStabilization:AVCaptureVideoStabilizationModeCinematic]) {
        return YES;
    }
    if (self.stabilizationPresetMode) {
        // 当前由 session preset 决定格式，改 activeFormat 会和 preset 打架
        return NO;
    }
    AVCaptureDevice *device = [self sc_engine_deviceForConnection:connection];
    if (!device) {
        return NO;
    }
    // 候选档位：上次成功的档位优先，其次当前档位@30，再逐级降到 1080p / 720p。
    // 每级只试一次、总次数 ≤4、预算 0.6s——开录前不能被格式探测拖太久。
    NSMutableArray<NSNumber *> *tiers = [NSMutableArray array];
    if (self.stabCachedLongSide > 0) {
        [tiers addObject:@(self.stabCachedLongSide)];
    }
    CMVideoDimensions current = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription);
    NSInteger currentLong = MAX(current.width, current.height);
    for (NSNumber *value in @[@(currentLong), @(1920), @(1280)]) {
        NSInteger longSide = value.integerValue;
        if (longSide < 960) {
            continue;
        }
        BOOL duplicate = NO;
        for (NSNumber *existing in tiers) {
            if (existing.integerValue == longSide) {
                duplicate = YES;
                break;
            }
        }
        if (duplicate) {
            continue;
        }
        if (tiers.count >= 4) {
            break;
        }
        [tiers addObject:@(longSide)];
    }
    if (tiers.count == 0) {
        return NO;
    }

    NSError *lockError = nil;
    if (![device lockForConfiguration:&lockError]) {
        return NO;
    }
    AVCaptureDeviceFormat *original = device.activeFormat;
    NSInteger originalFPS = [self sc_engine_currentFPSForDevice:device];
    NSInteger tried = 0;
    BOOL ok = NO;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 0.6;
    @try {
        for (NSNumber *tierValue in tiers) {
            if (ok || tried >= 4 || CFAbsoluteTimeGetCurrent() > deadline) {
                break;
            }
            AVCaptureDeviceFormat *candidate = [self sc_engine_stabFormatForDevice:device
                                                                          longSide:tierValue.integerValue
                                                                               fps:30];
            if (!candidate) {
                continue;
            }
            device.activeFormat = candidate;
            [self sc_engine_applyFrameDurations:30 toDevice:device];
            tried++;
            if ([self sc_engine_connection:connection
                     supportsStabilization:AVCaptureVideoStabilizationModeCinematic]) {
                ok = YES;
                self.stabCachedLongSide = tierValue.integerValue;
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(candidate.formatDescription);
                NSString *tier = [self sc_engine_stabTierNameForFormat:candidate];
                SCDiagNote(@"stabilizationTier",
                           [NSString stringWithFormat:@"为保证防抖自动降到 %@@30", tier]);
                SCDiagNote(@"actualFormat", [NSString stringWithFormat:@"%@@30", tier]);
                SCDiagNote(@"actualFormatDetail",
                           [NSString stringWithFormat:@"%dx%d 上限%ld帧", dims.width, dims.height,
                            (long)[self sc_engine_maxFPSForFormat:candidate]]);
                break;
            }
        }
        if (!ok) {
            if (original) {
                device.activeFormat = original;
                if (originalFPS > 0) {
                    [self sc_engine_applyFrameDurations:originalFPS toDevice:device];
                }
            }
            self.stabCachedLongSide = 0;
        }
    } @catch (NSException *exception) {
    }
    [device unlockForConfiguration];
    return ok;
}

- (void)sc_engine_applyVideoStabilizationToOutput:(AVCaptureMovieFileOutput *)output {
    if (!output) {
        return;
    }
    if (![self sc_engine_stabilizationEnabled]) {
        // 开关关掉就彻底不接管：连接一律置 Off，避免残留上一段的防抖/降帧
        for (AVCaptureConnection *connection in output.connections) {
            @try {
                if ([connection respondsToSelector:@selector(setEnablesVideoStabilizationWhenAvailable:)]) {
                    [(id)connection setEnablesVideoStabilizationWhenAvailable:NO];
                }
                if ([connection respondsToSelector:@selector(setVideoStabilizationMode:)]) {
                    SEL legacy = @selector(setVideoStabilizationMode:);
                    NSMethodSignature *signature = [connection methodSignatureForSelector:legacy];
                    if (signature) {
                        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
                        [invocation setTarget:connection];
                        [invocation setSelector:legacy];
                        NSInteger off = 0;
                        [invocation setArgument:&off atIndex:2];
                        [invocation invoke];
                    }
                }
                if (connection.isVideoStabilizationSupported) {
                    connection.preferredVideoStabilizationMode = AVCaptureVideoStabilizationModeOff;
                }
            } @catch (NSException *exception) {
            }
        }
        // 关完再看一眼：录制中系统有可能把防抖挂回来，二次强制关掉
        if (output.isRecording) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           self.sessionQueue, ^{
                @try {
                    if ([self sc_engine_stabilizationEnabled]) {
                        return;
                    }
                    AVCaptureConnection *videoConn = [output connectionWithMediaType:AVMediaTypeVideo];
                    if (!videoConn) {
                        return;
                    }
                    if (videoConn.activeVideoStabilizationMode != AVCaptureVideoStabilizationModeOff) {
                        if (videoConn.isVideoStabilizationSupported) {
                            videoConn.preferredVideoStabilizationMode = AVCaptureVideoStabilizationModeOff;
                        }
                        SCDiagNote(@"stabilizationOffRetry", @"关闭后仍在防抖，已二次强制关闭");
                    }
                } @catch (NSException *exception) {
                }
            });
        }
        SCDiagNote(@"stabilization", @"已关闭");
        SCDiagNote(@"stabilizationActive", @"已关闭");
        SCDiagNote(@"stabilizationSupport", @"—");
        return;
    }
    for (AVCaptureConnection *connection in output.connections) {
        @try {
            if (!connection.isVideoStabilizationSupported) {
                continue;
            }
            BOOL cinematicOK = [self sc_engine_connection:connection
                                    supportsStabilization:AVCaptureVideoStabilizationModeCinematic];
            NSInteger fpsNow = 0;
            if (!cinematicOK && !self.movieOutput.isRecording) {
                // 电影级防抖在高帧率下常被硬件排除（4K60 / 1080p240 等）。
                // 用户开了防抖，就优先保住防抖：把帧率降到该格式仍支持电影级的那一档，
                // 而不是拿着高帧率跑一个没有防抖的画面。
                AVCaptureDevice *device = [self sc_engine_deviceForConnection:connection];
                if (device) {
                    fpsNow = [self sc_engine_currentFPSForDevice:device];
                    NSInteger originalFPS = fpsNow;
                    NSInteger candidates[] = {30, 24, 60, 120, 240};
                    NSError *lockError = nil;
                    if ([device lockForConfiguration:&lockError]) {
                        @try {
                            for (int i = 0; i < 5; i++) {
                                NSInteger candidate = candidates[i];
                                if (candidate >= fpsNow) {
                                    continue;
                                }
                                if (![self sc_engine_format:device.activeFormat supportsFPS:candidate]) {
                                    continue;
                                }
                                [self sc_engine_applyFrameDurations:candidate toDevice:device];
                                if ([self sc_engine_connection:connection
                                            supportsStabilization:AVCaptureVideoStabilizationModeCinematic]) {
                                    cinematicOK = YES;
                                    SCDiagNote(@"stabilizationDrop",
                                               [NSString stringWithFormat:@"%ld 帧不支持电影级防抖，已降到 %ld 帧保住防抖",
                                                (long)originalFPS, (long)candidate]);
                                    // 降帧后把「实际录像」一并刷新，避免面板还写着原来的帧率
                                    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(
                                        device.activeFormat.formatDescription);
                                    NSInteger shortSide = MIN(dims.width, dims.height);
                                    NSString *tier = shortSide >= 2000 ? @"4K"
                                                     : (shortSide >= 1000 ? @"1080p"
                                                     : (shortSide >= 700 ? @"720p" : @"480p"));
                                    SCDiagNote(@"actualFormat",
                                               [NSString stringWithFormat:@"%@@%ld", tier, (long)candidate]);
                                    fpsNow = candidate;
                                    break;
                                }
                            }
                        } @catch (NSException *exception) {
                        }
                        [device unlockForConfiguration];
                    }
                }
            }
            // 取设备（连接取不到就退回我们自己的 videoInput，避免拿到 nil 直接判「关」）
            AVCaptureDevice *pickDevice = [self sc_engine_deviceForConnection:connection];
            if (!pickDevice) {
                pickDevice = self.videoInput.device;
            }
            // 先问连接自己支不支持（3 电影级扩展 → 2 电影级 → 1 标准），再退回设备格式判断
            AVCaptureVideoStabilizationMode picked = AVCaptureVideoStabilizationModeOff;
            NSInteger connectionModes[] = {3, 2, 1};
            for (int i = 0; i < 3; i++) {
                NSInteger mode = connectionModes[i];
                if ([self sc_engine_connection:connection
                         supportsStabilization:(AVCaptureVideoStabilizationMode)mode]) {
                    picked = (AVCaptureVideoStabilizationMode)mode;
                    break;
                }
            }
            if (picked == AVCaptureVideoStabilizationModeOff) {
                NSInteger bestMode = [self sc_engine_bestStabilizationModeForDevice:pickDevice];
                picked = bestMode == 3 ? (AVCaptureVideoStabilizationMode)3
                       : (bestMode == 2 ? AVCaptureVideoStabilizationModeCinematic
                       : (bestMode == 1 ? AVCaptureVideoStabilizationModeStandard
                       : AVCaptureVideoStabilizationModeOff));
            }
            if (picked == AVCaptureVideoStabilizationModeOff) {
                // 开关是开的，就绝不写 Off：连接此时可能还没就绪、全报 false，
                // 交给系统 Auto 去选（真机实测 Auto 会自行落到电影级扩展）
                picked = AVCaptureVideoStabilizationModeAuto;
            }
            // 「可用即防抖」老开关一起打开，个别系统只看这个
            if ([connection respondsToSelector:@selector(setEnablesVideoStabilizationWhenAvailable:)]) {
                @try {
                    [(id)connection setEnablesVideoStabilizationWhenAvailable:
                        (picked != AVCaptureVideoStabilizationModeOff)];
                } @catch (NSException *exception) {
                }
            }
            connection.preferredVideoStabilizationMode = picked;
            // 老属性兜底：个别系统上 preferred 设了但 active 不跟，老 API 反而能挂上
            if (picked != AVCaptureVideoStabilizationModeOff &&
                connection.activeVideoStabilizationMode == AVCaptureVideoStabilizationModeOff &&
                [connection respondsToSelector:@selector(setVideoStabilizationMode:)]) {
                @try {
                    SEL legacy = @selector(setVideoStabilizationMode:);
                    NSMethodSignature *signature = [connection methodSignatureForSelector:legacy];
                    if (signature) {
                        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
                        [invocation setTarget:connection];
                        [invocation setSelector:legacy];
                        NSInteger mode = (NSInteger)picked;
                        [invocation setArgument:&mode atIndex:2];
                        [invocation invoke];
                    }
                } @catch (NSException *exception) {
                }
            }
            NSString *pickedName = ((NSInteger)picked) == 3 ? @"电影级扩展"
                                 : (picked == AVCaptureVideoStabilizationModeCinematic ? @"电影级"
                                 : (picked == AVCaptureVideoStabilizationModeAuto ? @"自动"
                                 : (picked == AVCaptureVideoStabilizationModeStandard ? @"标准" : @"关")));
            if (self.session.isRunning) {
                SCDiagNote(@"stabilization", [NSString stringWithFormat:@"请求生效 %@", pickedName]);
            }
        } @catch (NSException *exception) {
        }
    }
}

- (BOOL)sc_engine_stabilizationEnabled {
    // 直接读偏好文件，不走内存快照：设置页刚关掉开关时，快照可能还停在上一版，
    // 那就会出现「开关关了、画面还在防抖」这种看着像没生效的情况
    id value = SCReadPreferences()[@"VideoStabilizationEnabled"];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

- (void)sc_engine_writeStabilizationRawForConnection:(AVCaptureConnection *)connection {
    if (!connection) {
        SCDiagNote(@"stabilizationRaw", @"无视频连接");
        SCDiagNote(@"stabilizationSupport", @"—");
        return;
    }
    NSString *support = @"无";
    if ([self sc_engine_connection:connection supportsStabilization:(AVCaptureVideoStabilizationMode)3]) {
        support = @"电影级扩展";
    } else if ([self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeCinematic]) {
        support = @"电影级";
    } else if ([self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeStandard]) {
        support = @"标准";
    } else if ([self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeAuto]) {
        support = @"自动";
    }
    @try {
    {
        AVCaptureDevice *diagDevice = [self sc_engine_deviceForConnection:connection] ?: self.videoInput.device;
        AVCaptureDeviceFormat *diagFormat = diagDevice.activeFormat;
        BOOL f3 = NO, f2 = NO, f1 = NO;
        if ([diagFormat respondsToSelector:@selector(isVideoStabilizationModeSupported:)]) {
            f3 = [(id)diagFormat isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)3];
            f2 = [(id)diagFormat isVideoStabilizationModeSupported:AVCaptureVideoStabilizationModeCinematic];
            f1 = [(id)diagFormat isVideoStabilizationModeSupported:AVCaptureVideoStabilizationModeStandard];
        }
        SCDiagNote(@"stabilizationRaw",
                   [NSString stringWithFormat:@"conn=%@ fmt=%@ enable=%@ 格式3/2/1=%d/%d/%d 连接3/2/1/自动=%d/%d/%d/%d",
                    connection.isVideoStabilizationSupported ? @"支持" : @"否",
                    diagFormat ? @"有" : @"无",
                    connection.enablesVideoStabilizationWhenAvailable ? @"开" : @"关",
                    f3, f2, f1,
                    [self sc_engine_connection:connection supportsStabilization:(AVCaptureVideoStabilizationMode)3],
                    [self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeCinematic],
                    [self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeStandard],
                    [self sc_engine_connection:connection supportsStabilization:AVCaptureVideoStabilizationModeAuto]]);
    }
    } @catch (NSException *exception) {
    }
    SCDiagNote(@"stabilizationSupport", support);
}

- (void)sc_engine_refreshLiveDiagnostics {
    // 「打开诊断面板的这一刻」的真实状态：preferred 是我们请求的档、active 是系统真正接入的档
    BOOL wanted = [self sc_engine_stabilizationEnabled];
    SCDiagNote(@"stabilizationPref", wanted ? @"开" : @"关");
    AVCaptureMovieFileOutput *output = self.movieOutput;
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    if (!connection) {
        NSString *state = output ? (output.isRecording ? @"输出在录但取不到连接" : @"输出未在录制")
                                 : @"会话已拆（没有输出）";
        SCDiagNote(@"stabilizationLive",
                   [NSString stringWithFormat:@"标志=%@ 实际=%@ %@",
                    self.sc_engine_isVideoRecording ? @"录像中" : @"空闲",
                    self.sc_engine_isVideoRecording ? @"未录" : @"空闲",
                    state]);
        SCDiagNote(@"stabilizationRaw", state);
        return;
    }
    NSInteger pref = (NSInteger)connection.preferredVideoStabilizationMode;
    NSInteger act = (NSInteger)connection.activeVideoStabilizationMode;
    @try {
        SCDiagNote(@"stabilizationLive",
                   [NSString stringWithFormat:@"开关=%@ preferred=%@(%ld) active=%@ 旧开关=%@ 录制=%@",
                    wanted ? @"开" : @"关",
                    [self sc_engine_stabilizationModeName:pref], (long)pref,
                    [self sc_engine_stabilizationModeName:act],
                    connection.enablesVideoStabilizationWhenAvailable ? @"开" : @"关",
                    output.isRecording ? @"是" : @"否"]);
    } @catch (NSException *exception) {
    }
    @try {
        AVCaptureDevice *fpsDevice = self.videoInput.device;
        if (fpsDevice) {
            double minSeconds = CMTimeGetSeconds(fpsDevice.activeVideoMinFrameDuration);
            double maxSeconds = CMTimeGetSeconds(fpsDevice.activeVideoMaxFrameDuration);
            NSInteger fpsCeil = minSeconds > 0 ? (NSInteger)llround(1.0 / minSeconds) : 0;
            NSInteger fpsFloor = maxSeconds > 0 ? (NSInteger)llround(1.0 / maxSeconds) : 0;
            SCDiagNote(@"deviceFPS",
                       [NSString stringWithFormat:@"设备帧率 %ld~%ld（防抖%@才放宽到 30）",
                        (long)fpsFloor, (long)fpsCeil,
                        [self sc_engine_stabilizationEnabled] ? @"开" : @"关"]);
        }
    } @catch (NSException *exception) {
    }
    [self sc_engine_writeStabilizationRawForConnection:connection];
    if (act == 0) {
        SCDiagNote(@"stabilizationActive", pref == 0 ? @"已关闭" : @"未生效");
    } else {
        SCDiagNote(@"stabilizationActive", [self sc_engine_stabilizationModeName:act]);
    }
}

- (NSInteger)sc_engine_currentStabilizationMode {
    AVCaptureConnection *connection = [self.movieOutput connectionWithMediaType:AVMediaTypeVideo];
    if (!connection) {
        return 0;
    }
    NSInteger mode = (NSInteger)connection.activeVideoStabilizationMode;
    if (mode == 0) {
        mode = (NSInteger)connection.preferredVideoStabilizationMode;
    }
    return mode == 1 && ![self sc_engine_stabilizationEnabled] ? 0 : mode;
}

- (void)sc_engine_applyOutputMetadata:(AVCaptureMovieFileOutput *)output {
    if (!output) {
        return;
    }
    @try {
        NSInteger mode = [self sc_engine_currentStabilizationMode];
        NSMutableArray<AVMetadataItem *> *items = [NSMutableArray array];
        AVMutableMetadataItem *software = [AVMutableMetadataItem metadataItem];
        software.identifier = AVMetadataIdentifierQuickTimeMetadataSoftware;
        software.value = [NSString stringWithFormat:@"SneakyCam %@", SC_PLUGIN_VERSION];
        software.dataType = @"com.apple.metadata.datatype.UTF-8";
        [items addObject:software];
        if (mode >= 2) {
            // 电影级/电影级扩展防抖：写一条和系统相机同名的标记，
            // 让「照片」也给出角标（系统相机开电影效果时就是写这条）
            AVMutableMetadataItem *cinematic = [AVMutableMetadataItem metadataItem];
            cinematic.keySpace = AVMetadataKeySpaceQuickTimeMetadata;
            cinematic.key = @"com.apple.quicktime.cinematic-video";
            cinematic.value = @"1";
            cinematic.dataType = @"com.apple.metadata.datatype.UTF-8";
            [items addObject:cinematic];
        }
        AVMutableMetadataItem *marker = [AVMutableMetadataItem metadataItem];
        marker.keySpace = AVMetadataKeySpaceQuickTimeMetadata;
        marker.key = @"com.spark.SneakyCam.stabilization";
        marker.value = (mode > 0
                        ? [self sc_engine_stabilizationModeName:mode]
                        : @"off");
        marker.dataType = @"com.apple.metadata.datatype.UTF-8";
        [items addObject:marker];
        output.metadata = items;
        SCDiagNote(@"videoMetadata",
                   [NSString stringWithFormat:@"本段写入标记：防抖=%@", mode > 0 ? [self sc_engine_stabilizationModeName:mode] : @"关"]);
    } @catch (NSException *exception) {
        SCDiagNote(@"videoMetadata", @"元数据写入失败（不影响录像）");
    }
}

- (void)sc_engine_sampleStabilization {
    if (!self.sc_engine_isVideoRecording) {
        return;
    }
    @try {
        BOOL wanted = [self sc_engine_stabilizationEnabled];
        if (!wanted) {
            return;
        }
        AVCaptureConnection *connection = [self.movieOutput connectionWithMediaType:AVMediaTypeVideo];
        NSInteger mode = connection ? (NSInteger)connection.activeVideoStabilizationMode : 0;
        if (mode > 0) {
            self.stabSampleOK += 1;
        }
        self.stabSampleTotal += 1;
    } @catch (NSException *exception) {
    }
    if (self.stabSampleTotal % 4 == 0) {
        SCDiagNote(@"stabilizationRecorded",
                   [NSString stringWithFormat:@"本段防抖采样 %ld/%ld 次生效（%@）",
                    (long)self.stabSampleOK, (long)self.stabSampleTotal,
                    self.stabSampleOK > 0 ? @"真实生效" : @"未生效"]);
    }
    if (self.stabSampleTotal < 1200) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
                           [self sc_engine_sampleStabilization];
                       });
    }
}

- (void)sc_engine_applyFrameDurations:(NSInteger)fps toDevice:(AVCaptureDevice *)device {
    if (!device || fps <= 0) {
        return;
    }
    // 关键：min/max 时长不能锁成同一个值。锁死之后曝光没有余量，
    // 系统会拒绝接管防抖（preferred 设了、active 永远 Off）。
    NSInteger lowest = fps;
    for (AVFrameRateRange *range in device.activeFormat.videoSupportedFrameRateRanges) {
        NSInteger minFPS = (NSInteger)floor(range.minFrameRate + 0.001);
        if (minFPS > 0 && minFPS < lowest) {
            lowest = minFPS;
        }
    }
    // 只有开防抖时才需要放曝光余量（系统要能自主拉长曝光才肯接管防抖）。
    // 关防抖时必须把 max 也锁到 1/fps：否则区间是 [30, fps]，手机会一直待在 30 帧，
    // 表现就是「4K 设了 60/240，录出来却是 29.94fps」。
    NSInteger maxFPS = fps;
    if ([self sc_engine_stabilizationEnabled]) {
        maxFPS = MIN(fps, 30);
        if (maxFPS < lowest) {
            maxFPS = lowest;
        }
    }
    device.activeVideoMinFrameDuration = CMTimeMake(1, (int32_t)fps);
    device.activeVideoMaxFrameDuration = CMTimeMake(1, (int32_t)maxFPS);
}

- (void)sc_engine_applyVideoFormat:(AVCaptureDeviceFormat *)format toDevice:(AVCaptureDevice *)device {
    if (!device) {
        return;
    }
    NSInteger fps = [self sc_engine_configuredFPS];
    NSError *error = nil;
    BOOL locked = [device lockForConfiguration:&error];
    if (locked) {
        @try {
            if (format && device.formats && [device.formats containsObject:format]) {
                device.activeFormat = format;
            }
                    if (format && device.activeFormat != format) {
                CMVideoDimensions wantDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                CMVideoDimensions gotDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription);
                SCDiagNote(@"fmtApplyFail",
                           [NSString stringWithFormat:@"想设%dx%d，实际%dx%d",
                            wantDims.width, wantDims.height, gotDims.width, gotDims.height]);
            }
            NSInteger bestFPS = [self sc_engine_bestFPSForFormat:device.activeFormat preferred:fps];
            [self sc_engine_applyFrameDurations:bestFPS toDevice:device];
            CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription);
            NSInteger shortSide = MIN(dims.width, dims.height);
            NSString *tier = shortSide >= 2000 ? @"4K" : (shortSide >= 1000 ? @"1080p" : (shortSide >= 700 ? @"720p" : @"480p"));
                    SCDiagNote(@"actualFormat",
                       [NSString stringWithFormat:@"%@@%ld", tier, (long)bestFPS]);
            NSInteger fmtMax = [self sc_engine_maxFPSForFormat:device.activeFormat];
            SCDiagNote(@"actualFormatDetail",
                       [NSString stringWithFormat:@"%dx%d 上限%ld帧", dims.width, dims.height, (long)fmtMax]);
        } @catch (NSException *exception) {
        }
        [device unlockForConfiguration];
    }
}

#pragma mark - 手电筒与音频会话

- (void)sc_engine_applyTorchToDevice:(AVCaptureDevice *)device {
    if ([self sc_engine_cfgBool:@"torchEnabled" def:NO] &&
        device.position == AVCaptureDevicePositionBack && device.hasTorch) {
        NSError *error = nil;
        if ([device lockForConfiguration:&error]) {
            if ([device isTorchModeSupported:AVCaptureTorchModeOn]) {
                double level = [self sc_engine_cfgDouble:@"torchLevel" def:0.5];
                float torchLevel = 1.0f;
                if ((float)level <= 1.0f) {
                    torchLevel = (float)level;
                }
                if (torchLevel <= 0.1f) {
                    torchLevel = 0.1f;
                }
                [device setTorchModeOnWithLevel:torchLevel error:&error];
            }
            [device unlockForConfiguration];
        }
    }
}

#pragma mark - 响铃音量（关铃声的确定性兜底）

- (id)sc_engine_systemController {
    Class controllerClass = NSClassFromString(@"AVSystemController");
    if (!controllerClass) {
        return nil;
    }
    SEL shared = NSSelectorFromString(@"sharedAVSystemController");
    if (![controllerClass respondsToSelector:shared]) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)(controllerClass, shared);
}

- (float)sc_engine_ringerVolume {
    id controller = [self sc_engine_systemController];
    if (!controller) {
        return -1;
    }
    SEL selector = NSSelectorFromString(@"getVolume:forCategory:");
    NSMethodSignature *signature = [controller methodSignatureForSelector:selector];
    if (!signature) {
        return -1;
    }
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = controller;
    invocation.selector = selector;
    float volume = 0;
    NSString *category = @"Ringtone";
    [invocation setArgument:&volume atIndex:2];
    [invocation setArgument:&category atIndex:3];
    @try {
        [invocation invoke];
        [invocation getReturnValue:&volume];
    } @catch (NSException *exception) {
        return -1;
    }
    return volume;
}

- (BOOL)sc_engine_setRingerVolume:(float)volume {
    id controller = [self sc_engine_systemController];
    if (!controller) {
        return NO;
    }
    SEL selector = NSSelectorFromString(@"setVolumeTo:forCategory:");
    NSMethodSignature *signature = [controller methodSignatureForSelector:selector];
    if (!signature) {
        return NO;
    }
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = controller;
    invocation.selector = selector;
    float value = volume;
    NSString *category = @"Ringtone";
    [invocation setArgument:&value atIndex:2];
    [invocation setArgument:&category atIndex:3];
    @try {
        [invocation invoke];
    } @catch (NSException *exception) {
        return NO;
    }
    return YES;
}

- (void)sc_engine_muteRingerForRecording {
    if (self.ringerMuted) {
        return;
    }
    float current = [self sc_engine_ringerVolume];
    if (current < 0) {
        SCDiagNote(@"ringerMute", @"拿不到响铃音量（系统接口不可用）");
        return;
    }
    if (![self sc_engine_setRingerVolume:0.0f]) {
        SCDiagNote(@"ringerMute", @"压响铃音量失败");
        return;
    }
    self.ringerMuted = YES;
    self.savedRingerVolume = current;
    @try {
        [@{@"volume" : @(current)} writeToFile:@"/var/tmp/SneakyCam.ringer.plist" atomically:YES];
    } @catch (NSException *exception) {
    }
    SCDiagNote(@"ringerMute", @"录像中已把响铃音量压到 0");
}

- (void)sc_engine_restoreRingerAfterRecording {
    if (!self.ringerMuted) {
        return;
    }
    float restore = self.savedRingerVolume;
    if (restore <= 0.0f || restore > 1.0f) {
        restore = 0.5f;
    }
    [self sc_engine_setRingerVolume:restore];
    self.ringerMuted = NO;
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/tmp/SneakyCam.ringer.plist" error:nil];
    SCDiagNote(@"ringerMute", @"录像结束，响铃音量已恢复");
}

- (void)sc_engine_restoreRingerIfInterrupted {
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:
                           @"/var/tmp/SneakyCam.ringer.plist"];
    if (!saved) {
        return;
    }
    float volume = [saved[@"volume"] floatValue];
    if (volume <= 0.0f || volume > 1.0f) {
        volume = 0.5f;
    }
    [self sc_engine_setRingerVolume:volume];
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/tmp/SneakyCam.ringer.plist" error:nil];
    SCDiagNote(@"ringerMute", @"上次录像异常退出，响铃音量已恢复");
}

- (BOOL)sc_engine_recordingTorchOn {
    if (!self.sc_engine_isVideoRecording) {
        return NO;
    }
    AVCaptureDevice *device = self.videoInput.device;
    return device && device.hasTorch && device.torchMode != AVCaptureTorchModeOff;
}

- (BOOL)sc_engine_toggleRecordingTorch {
    if (!self.sc_engine_isVideoRecording) {
        SCDiagNote(@"torchVideo", @"没在录像，手电筒按钮不处理");
        return NO;
    }
    if (self.torchOnInRecording) {
        [self sc_engine_setRecordingTorchLevel:0.0f];
        self.torchOnInRecording = NO;
        return NO;
    }
    BOOL ok = [self sc_engine_setRecordingTorchLevel:0.6f];
    self.torchOnInRecording = ok;
    return ok;
}

- (BOOL)sc_engine_setRecordingTorchLevel:(float)level {
    if (!self.sc_engine_isVideoRecording) {
        return NO;
    }
    if (![self sc_engine_cfgBool:@"torchDuringVideo" def:NO]) {
        return NO;
    }
    AVCaptureDevice *device = self.videoInput.device;
    if (!device || !device.hasTorch) {
        return NO;
    }
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        SCDiagNote(@"torchVideo", @"手电筒加锁失败");
        return NO;
    }
    BOOL ok = NO;
    @try {
        if (level <= 0.0f) {
            device.torchMode = AVCaptureTorchModeOff;
            ok = YES;
            SCDiagNote(@"torchVideo", @"录像中手电筒已关");
        } else if (![device isTorchModeSupported:AVCaptureTorchModeOn]) {
            // 高帧率下闪光灯被带宽占满：临时降到 30 帧换手电筒可用
            NSInteger savedFPS = [self sc_engine_currentFPSForDevice:device];
            if ([self sc_engine_format:device.activeFormat supportsFPS:30]) {
                CMTime duration = CMTimeMake(1, 30);
                device.activeVideoMinFrameDuration = duration;
                device.activeVideoMaxFrameDuration = duration;
            }
            if ([device isTorchModeSupported:AVCaptureTorchModeOn]) {
                float clamped = level > 1.0f ? 1.0f : (level < 0.05f ? 0.05f : level);
                ok = [device setTorchModeOnWithLevel:clamped error:&error];
                SCDiagNote(@"torchVideo",
                           ok ? [NSString stringWithFormat:@"为开手电筒已降到 30 帧（原 %ld 帧）", (long)savedFPS]
                              : [NSString stringWithFormat:@"降到 30 帧仍开不了手电筒 %@",
                                 error.localizedDescription ?: @"?"]);
            } else {
                CMTime restore = CMTimeMake(1, (int32_t)(savedFPS > 0 ? savedFPS : 30));
                device.activeVideoMinFrameDuration = restore;
                device.activeVideoMaxFrameDuration = restore;
                SCDiagNote(@"torchVideo", @"当前摄像头配置根本不支持手电筒");
            }
        } else if ([device isTorchModeSupported:AVCaptureTorchModeOn]) {
            float clamped = level;
            if (clamped > 1.0f) {
                clamped = 1.0f;
            }
            if (clamped < 0.05f) {
                clamped = 0.05f;
            }
            ok = [device setTorchModeOnWithLevel:clamped error:&error];
            SCDiagNote(@"torchVideo",
                       ok ? [NSString stringWithFormat:@"录像中手电筒已开 %d%%", (int)llround(clamped * 100)]
                          : [NSString stringWithFormat:@"录像中开手电筒失败 %@",
                             error.localizedDescription ?: @"?"]);
        } else {
            SCDiagNote(@"torchVideo", @"当前档位不支持手电筒（帧率过高时会这样）");
        }
    } @catch (NSException *exception) {
    }
    [device unlockForConfiguration];
    return ok;
}

- (void)sc_engine_applyTorchForRecording {
    // 录像不自动开灯：灯只由控制中心展开面板的手电筒键手动控制
    if (self.torchOnInRecording) {
        return;
    }
    AVCaptureDevice *device = self.videoInput.device;
    if (device && device.hasTorch && device.position == AVCaptureDevicePositionBack &&
        ![self sc_engine_cfgBool:@"torchDuringVideo" def:NO]) {
        SCDiagNote(@"torchVideo", @"开关未开启（录像不影响手电筒）");
    }
}

- (void)sc_engine_disableTorchForDevice:(AVCaptureDevice *)device {
    if (device && device.hasTorch) {
        @try {
            [device lockForConfiguration:nil];
            device.torchMode = AVCaptureTorchModeOff;
            [device unlockForConfiguration];
        } @catch (NSException *exception) {
        }
    }
}

- (BOOL)sc_engine_activateAudioSessionForRecording:(BOOL)playAndRecord {
    AVAudioSession *audioSession = [AVAudioSession sharedInstance];
    AVAudioSessionCategory category =
        playAndRecord ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryRecord;
    BOOL allowSounds = [self sc_engine_cfgBool:@"allowRecordSounds" def:YES];
    // 开关打开才允许混音：混音后其他 App 与系统的提示音才能同时播出；
    // 关闭时故意独占音频通道，系统提示音必然被压掉（这是系统保证的行为，不靠拦截）
    AVAudioSessionCategoryOptions options = AVAudioSessionCategoryOptionAllowBluetooth;
    if (allowSounds) {
        options |= AVAudioSessionCategoryOptionMixWithOthers;
    }
    if (playAndRecord) {
        options |= AVAudioSessionCategoryOptionDefaultToSpeaker;
    }
    // 系统提示音放行必须在会话激活前后各设一次：AVCaptureSession 启动时会重置这个开关
    if (allowSounds) {
        [audioSession setAllowHapticsAndSystemSoundsDuringRecording:YES error:nil];
    }

    NSError *categoryError = nil;
    [audioSession setCategory:category withOptions:options error:&categoryError];
    if (categoryError) {
        SCDiagNote(@"audioRoute", [NSString stringWithFormat:@"分类设置失败 %@", categoryError.localizedDescription ?: @"?"]);
        return NO;
    }
    // 和系统相机同款：录像用 VideoRecording 模式，系统提示音与震动才会被当成「允许」
    NSError *modeError = nil;
    if (allowSounds && playAndRecord) {
        if (![audioSession setMode:AVAudioSessionModeVideoRecording error:&modeError]) {
            modeError = nil;
        }
    }
    NSError *hapticsError = nil;
    BOOL hapticsOK = allowSounds
        ? [audioSession setAllowHapticsAndSystemSoundsDuringRecording:YES error:&hapticsError]
        : NO;
    NSError *activeError = nil;
    BOOL activated = [audioSession setActive:YES error:&activeError];
    // 激活后再补一次，保证提示音与震动不被录音会话吞掉
    if (allowSounds) {
        [audioSession setAllowHapticsAndSystemSoundsDuringRecording:YES error:nil];
        // 录音会把输出顶到听筒，提示音就变成「有但听不见」；强制走扬声器
        if (playAndRecord) {
            [audioSession overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:nil];
        }
    }
    SCDiagNote(@"audioRoute", [NSString stringWithFormat:@"%@ 混音%@ 模式%@ 提示音%@",
                               playAndRecord ? @"录+放" : @"仅录",
                               allowSounds ? @"开" : @"关(独占)",
                               (allowSounds && playAndRecord) ? @"录像" : @"默认",
                               allowSounds ? (hapticsOK ? @"开" : @"被系统拒绝") : @"已关闭"]);
    // 提示音开关失败不再拖垮整条录像链路（之前会直接判会话搭建失败，退化成无声录像）
    return activated && activeError == nil;
}

- (void)sc_engine_deactivateAudioSessionIfIdle {
    if (!self.sc_engine_isVideoRecording) {
        [[AVAudioSession sharedInstance]
            setActive:NO
          withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                error:nil];
        self.hapticEngineReady = NO;
    }
}

#pragma mark - 会话搭建与拆除

- (BOOL)sc_engine_setupSessionWithMovieOutput:(BOOL)withMovieOutput recordAudio:(BOOL)recordAudio {
    NSInteger cameraPosition = [self sc_engine_cfgInt:@"cameraPosition" def:0];
    AVCaptureDevicePosition position =
        cameraPosition == 1 ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    BOOL ultraWide = [self sc_engine_cfgBool:@"ultraWide" def:NO];
    AVCaptureDevice *device = [self sc_engine_videoDeviceForPosition:position ultraWide:ultraWide];
    if (!device) {
        return NO;
    }

    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    AVCaptureDeviceFormat *format = [self sc_engine_bestFormatForDevice:device];
    BOOL stabilizationWanted = [self sc_engine_stabilizationEnabled];
    self.stabilizationPresetMode = NO;
    if (stabilizationWanted) {
        // 防抖优先：InputPriority 自己定格式时，硬件经常不给防抖（active 一直 Off），
        // 改成具体 preset 让系统协调格式，防抖才挂得上；帧率/画质会按 preset 走
        NSString *want = self.forcedPreset ?: [self sc_engine_presetFromQuality];
        if (want && [session canSetSessionPreset:want]) {
            session.sessionPreset = want;
            self.stabilizationPresetMode = YES;
        } else if ([session canSetSessionPreset:AVCaptureSessionPreset1920x1080]) {
            session.sessionPreset = AVCaptureSessionPreset1920x1080;
            self.stabilizationPresetMode = YES;
        }
    }
    if (!self.stabilizationPresetMode) {
        if (format && [session canSetSessionPreset:AVCaptureSessionPresetInputPriority]) {
            session.sessionPreset = AVCaptureSessionPresetInputPriority;
        } else {
            session.sessionPreset = self.forcedPreset ?: [self sc_engine_presetFromQuality];
        }
    }

    NSError *error = nil;
    AVCaptureDeviceInput *videoInput = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (error || !videoInput) {
        return NO;
    }
    if (![session canAddInput:videoInput]) {
        return NO;
    }
    [session addInput:videoInput];
    self.videoInput = videoInput;
    self.sessionCameraPosition = (cameraPosition == 1);
    self.pendingCameraSwitch = NO;
    self.audioInput = nil;

    if (recordAudio) {
        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        NSError *audioError = nil;
        AVCaptureDeviceInput *audioInput =
            [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&audioError];
        if (!audioInput) {
            return NO;
        }
        if (![session canAddInput:audioInput]) {
            return NO;
        }
        [session addInput:audioInput];
        self.audioInput = audioInput;
    }

    self.movieOutput = nil;
    if (withMovieOutput) {
        AVCaptureMovieFileOutput *movieOutput = [[AVCaptureMovieFileOutput alloc] init];
        if (![session canAddOutput:movieOutput]) {
            return NO;
        }
        [session addOutput:movieOutput];
        self.movieOutput = movieOutput;
    }

    self.videoPhotoOutput = nil;
    self.videoStillOutput = nil;
    self.videoFrameOutput = nil;
    self.snapshotRequested = NO;
    self.photoCaptureInFlight = NO;
    self.videoPhotoDisabled = NO;
    if (withMovieOutput && [self sc_engine_cfgBool:@"photoDuringVideo" def:NO]) {
        // 录像中拍照：提前把照片输出挂在同一个会话上，避免录制中途改会话导致掉帧。
        // 4K/防抖时 AVCapturePhotoOutput 常被拒，退回静态照片输出（复用视频管线，占用更低）。
        AVCapturePhotoOutput *photoOutput = [[AVCapturePhotoOutput alloc] init];
        if ([session canAddOutput:photoOutput]) {
            [session addOutput:photoOutput];
            self.videoPhotoOutput = photoOutput;
        } else {
            AVCaptureStillImageOutput *stillOutput = [[AVCaptureStillImageOutput alloc] init];
            stillOutput.outputSettings = @{AVVideoCodecKey : AVVideoCodecJPEG};
            if ([session canAddOutput:stillOutput]) {
                [session addOutput:stillOutput];
                self.videoStillOutput = stillOutput;
            } else {
                // 4K/防抖把拍照输出彻底占满时，改用视频帧快照：绝不中断录像
                [self sc_engine_attachFrameSnapshotOutput:session];
            }
        }
        if (!self.videoPhotoOutput && !self.videoStillOutput && !self.videoFrameOutput) {
            [self sc_engine_attachFrameSnapshotOutput:session];
        }
    }

    if (self.stabilizationPresetMode) {
        // preset 已经决定格式，这里只挑一个真正支持防抖的 preset，不再改 activeFormat
        [self sc_engine_negotiateStabilizationPresetForSession:session device:device];
    } else {
        [self sc_engine_applyVideoFormat:format toDevice:device];
    }
    // 每段录像都从「灯关」开始：不继承上一段，也不自动点亮
    self.torchOnInRecording = NO;
    self.torchWasOnBeforeRecord = NO;
    [self sc_engine_disableTorchForDevice:device];
    if ([self sc_engine_stabilizationEnabled]) {
        [self sc_engine_applyVideoStabilizationToOutput:self.movieOutput];
    }

    if (!recordAudio || [self sc_engine_activateAudioSessionForRecording:YES]) {
        self.session = session;
        return YES;
    }
    return NO;
}

- (void)sc_engine_teardownSession {
    self.tearingDown = YES;
    // 会话一销毁就绝对没有在录像，状态位与录制圆点都要跟着落回去
    self.sc_engine_isVideoRecording = NO;
    @try {
        if (self.movieOutput.isRecording) {
            [self.movieOutput stopRecording];
        }
        if (self.session.isRunning) {
            [self.session stopRunning];
        }
        self.torchOnInRecording = NO;
        self.torchWasOnBeforeRecord = NO;
        [self sc_engine_disableTorchForDevice:self.videoInput.device];
    } @catch (NSException *exception) {
    }
    [self sc_engine_restoreRingerAfterRecording];
    self.session = nil;
    self.videoInput = nil;
    self.audioInput = nil;
    self.movieOutput = nil;
    self.videoPhotoOutput = nil;
    self.videoStillOutput = nil;
    self.videoFrameOutput = nil;
    self.snapshotRequested = NO;
    self.photoCaptureInFlight = NO;
    self.videoFinalizing = NO;
    self.videoSegments = nil;
    self.currentSegmentURL = nil;
    self.pendingCameraSwitch = NO;
    self.sessionCameraPosition = 0;
    self.tearingDown = NO;
    [self sc_engine_deactivateAudioSessionIfIdle];
}

#pragma mark - 输出文件

- (NSString *)sc_engine_fileBaseNameForType:(NSString *)type {
    NSDate *now = [NSDate date];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd";
    NSString *dateString = [formatter stringFromDate:now];
    formatter.dateFormat = @"HHmmssSSS";
    NSString *timeString = [formatter stringFromDate:now];

    NSString *template = [self sc_engine_cfgString:@"filenameTemplate"
                                                   def:@"YC-{date}-{time}-{type}"];
    if (template.length == 0) {
        template = @"YC-{date}-{time}-{type}";
    }
    NSString *name = [template stringByReplacingOccurrencesOfString:@"{date}" withString:dateString];
    name = [name stringByReplacingOccurrencesOfString:@"{time}" withString:timeString];
    name = [name stringByReplacingOccurrencesOfString:@"{type}" withString:type];
    name = [name stringByReplacingOccurrencesOfString:@"{seq}" withString:timeString];

    NSCharacterSet *invalidCharacters =
        [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    name = [[name componentsSeparatedByCharactersInSet:invalidCharacters]
        componentsJoinedByString:@"_"];
    if (name.length == 0) {
        name = [NSString stringWithFormat:@"YC-%@-%@", dateString, type];
    }
    return name;
}

- (NSURL *)sc_engine_outputURLForType:(NSString *)type ext:(NSString *)ext {
    NSString *folder = [[self sc_engine_cfgString:@"saveFolder" def:@"Camera"] lastPathComponent];
    if (folder.length == 0) {
        folder = @"Camera";
    }
    NSString *directory = [@"/var/mobile/Media" stringByAppendingPathComponent:folder];
    NSError *error = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&error];
    SCEngineFixOwnership(directory);

    NSString *baseName = [self sc_engine_fileBaseNameForType:type];
    if ([type isEqualToString:@"video"]) {
        // 文件名带防抖标记，录完在相册里看名字就知道这段有没有防抖（S3 电影级扩展 / S2 电影级 / S1 标准 / S0 无）
        baseName = [baseName stringByAppendingFormat:@"_S%ld", (long)[self sc_engine_currentStabilizationMode]];
    }
    NSString *fileName = [NSString stringWithFormat:@"%@.%@", baseName, ext];
    return [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:fileName]];
}

#pragma mark - 保存到相册

- (void)sc_engine_saveVideoToLibrary:(NSURL *)url
                              completion:(void (^)(BOOL success))completion {
    if (![self sc_engine_cfgBool:@"saveToPhotos" def:NO]) {
        if (completion) {
            completion(NO);
        }
        return;
    }
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus requestedStatus) {
                if (requestedStatus == PHAuthorizationStatusAuthorized ||
                    requestedStatus == PHAuthorizationStatusLimited) {
                    [self sc_engine_performSaveVideo:url completion:completion];
                } else if (completion) {
                    completion(NO);
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self sc_engine_performSaveVideo:url completion:completion];
        } else if (completion) {
            completion(NO);
        }
    } @catch (NSException *exception) {
        if (completion) {
            completion(NO);
        }
    }
}

- (void)sc_engine_performSaveVideo:(NSURL *)url
                            completion:(void (^)(BOOL success))completion {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    unsigned long long fileSize =
        [[fileManager attributesOfItemAtPath:url.path error:nil] fileSize];
    if (![fileManager fileExistsAtPath:url.path] || fileSize == 0) {
        if (completion) {
            completion(NO);
        }
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary]
        performChanges:^{
            [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:url];
        }
        completionHandler:^(BOOL success, NSError *error) {
            if (completion) {
                completion(success);
            }
        }];
}

- (void)sc_engine_saveToPhotosAndCleanup:(NSURL *)url cleanupURLs:(NSArray *)cleanupURLs {
    [self sc_engine_saveVideoToLibrary:url
                                completion:^(BOOL success) {
                                    if (!success) {
                                        return;
                                    }
                                    NSFileManager *fileManager = [NSFileManager defaultManager];
                                    for (NSURL *cleanupURL in cleanupURLs) {
                                        if (cleanupURL) {
                                            [fileManager removeItemAtURL:cleanupURL error:nil];
                                        }
                                    }
                                }];
}

- (void)sc_engine_savePhotoToLibrary:(NSURL *)url
                              completion:(void (^)(BOOL success))completion {
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus requestedStatus) {
                if (requestedStatus == PHAuthorizationStatusAuthorized ||
                    requestedStatus == PHAuthorizationStatusLimited) {
                    [self sc_engine_performSavePhoto:url completion:completion];
                } else if (completion) {
                    completion(NO);
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self sc_engine_performSavePhoto:url completion:completion];
        } else if (completion) {
            completion(NO);
        }
    } @catch (NSException *exception) {
        if (completion) {
            completion(NO);
        }
    }
}

- (void)sc_engine_performSavePhoto:(NSURL *)url
                            completion:(void (^)(BOOL success))completion {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    unsigned long long fileSize =
        [[fileManager attributesOfItemAtPath:url.path error:nil] fileSize];
    if (![fileManager fileExistsAtPath:url.path] || fileSize == 0) {
        if (completion) {
            completion(NO);
        }
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary]
        performChanges:^{
            [PHAssetCreationRequest creationRequestForAssetFromImageAtFileURL:url];
        }
        completionHandler:^(BOOL success, NSError *error) {
            if (completion) {
                completion(success);
            }
        }];
}

#pragma mark - 震动反馈

- (void)sc_engine_ensureHapticsAllowed {
    [[AVAudioSession sharedInstance]
        setAllowHapticsAndSystemSoundsDuringRecording:YES
                                                error:nil];
}

- (BOOL)sc_engine_playCoreHapticWithIntensity:(double)intensity
                                        sharpness:(double)sharpness
                                         duration:(double)duration {
    duration = MAX(duration, 0.05);
    @try {
        if (!self.hapticEngine) {
            NSError *error = nil;
            CHHapticEngine *engine =
                [[CHHapticEngine alloc] initWithAudioSession:[AVAudioSession sharedInstance] error:&error];
            if (!engine || error) {
                return NO;
            }
            __weak SCEngineRecorder *weakSelf = self;
            engine.resetHandler = ^{
                weakSelf.hapticEngineReady = NO;
                weakSelf.hapticEngine = nil;
            };
            engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    weakSelf.hapticEngineReady = NO;
                });
            };
            self.hapticEngine = engine;
        }

        if (!self.hapticEngineReady) {
            NSError *error = nil;
            BOOL started = [self.hapticEngine startAndReturnError:&error];
            if (error || !started) {
                return NO;
            }
            self.hapticEngineReady = YES;
        }

        CHHapticEventParameter *intensityParameter =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                          value:(float)intensity];
        CHHapticEventParameter *sharpnessParameter =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                          value:(float)sharpness];
        CHHapticEvent *event =
            [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                          parameters:@[intensityParameter, sharpnessParameter]
                                        relativeTime:0
                                            duration:duration];
        NSError *patternError = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event]
                                                                parameters:@[]
                                                                     error:&patternError];
        if (!pattern || patternError) {
            return NO;
        }
        
        
        
        for (NSInteger attempt = 0; attempt < 2; attempt++) {
            if (attempt > 0) {
                self.hapticEngineReady = NO;
                NSError *restartError = nil;
                BOOL restarted = [self.hapticEngine startAndReturnError:&restartError];
                if (!restarted || restartError) {
                    return NO;
                }
                self.hapticEngineReady = YES;
            }
            NSError *playerError = nil;
            id<CHHapticPatternPlayer> player =
                [self.hapticEngine createPlayerWithPattern:pattern error:&playerError];
            if (!player || playerError) {
                continue;
            }
            NSError *startError = nil;
            BOOL started = [player startAtTime:0 error:&startError];
            if (started && !startError) {
                
                
                
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)((duration + 0.3) * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                                   (void)player;
                               });
                return YES;
            }
        }
        return NO;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)sc_engine_fireHapticForEvent:(NSString *)eventName {
    if (![self sc_engine_cfgBool:@"hapticEnabled" def:YES]) {
        return;
    }
    double intensity;
    double duration;
    NSInteger repeatCount = 1;
    if ([eventName isEqualToString:@"front"]) {
        intensity = 0.85;
        duration = 0.12;
    } else if ([eventName isEqualToString:@"back"]) {
        intensity = 1.0;
        duration = 0.22;
    } else if ([eventName isEqualToString:@"photo"]) {
        intensity = 1.0;
        duration = 0.15;
    } else if ([eventName isEqualToString:@"videoStart"]) {
        intensity = 1.0;
        duration = 0.20;
        repeatCount = MAX(0, MIN(3, [self sc_engine_cfgInt:@"videoStartHapticCount" def:2]));
    } else if ([eventName isEqualToString:@"video"]) {
        intensity = 1.0;
        duration = 0.20;
        repeatCount = MAX(0, MIN(3, [self sc_engine_cfgInt:@"videoStopHapticCount" def:1]));
    } else {
        intensity = 1.0;
        duration = 0.20;
    }
    if (repeatCount <= 0) {
        return;
    }
    NSInteger strength = [self sc_engine_cfgInt:@"hapticStrength" def:2];
    double scale = strength <= 0 ? 0.3 : (strength == 1 ? 0.6 : 1.0);
    intensity = MIN(intensity * scale, 1.0);
    double sharpness = 0.3 + 0.4 * intensity;

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [self sc_engine_ensureHapticsAllowed];

            for (NSInteger index = 0; index < repeatCount; index++) {
                dispatch_block_t fire = ^{
                    @try {
                        UIImpactFeedbackStyle style;
                        if (intensity < 0.34) {
                            style = UIImpactFeedbackStyleLight;
                        } else if (intensity < 0.67) {
                            style = UIImpactFeedbackStyleMedium;
                        } else {
                            style = UIImpactFeedbackStyleHeavy;
                        }

                        UIImpactFeedbackGenerator *generator;
                        if (style == UIImpactFeedbackStyleLight) {
                            if (!self.feedbackGeneratorLight) {
                                self.feedbackGeneratorLight =
                                    [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
                            }
                            generator = self.feedbackGeneratorLight;
                        } else if (style == UIImpactFeedbackStyleMedium) {
                            if (!self.feedbackGeneratorMedium) {
                                self.feedbackGeneratorMedium =
                                    [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
                            }
                            generator = self.feedbackGeneratorMedium;
                        } else {
                            if (!self.feedbackGeneratorHeavy) {
                                self.feedbackGeneratorHeavy =
                                    [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
                            }
                            generator = self.feedbackGeneratorHeavy;
                        }
                        [generator prepare];
                        if ([generator respondsToSelector:@selector(impactOccurredWithIntensity:)]) {
                            [generator impactOccurredWithIntensity:MIN(intensity, 1.0)];
                        } else {
                            [generator impactOccurred];
                        }

                        [self sc_engine_playCoreHapticWithIntensity:intensity
                                                              sharpness:sharpness
                                                               duration:duration];
                    } @catch (NSException *exception) {
                    }
                };
                if (index == 0) {
                    fire();
                } else {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                 (int64_t)(index * 0.38 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), fire);
                }
            }
        } @catch (NSException *exception) {
        }
    });
}

#pragma mark - 状态广播

- (void)sc_engine_broadcastState {
    NSMutableDictionary *state =
        [[NSDictionary dictionaryWithContentsOfFile:SCEngineStateFilePath] mutableCopy];
    if (!state) {
        state = [NSMutableDictionary dictionary];
    }
    int pid = getpid();
    if (self.sc_engine_isVideoRecording) {
        state[@"video"] = @YES;
        state[@"videoOwner"] = @(pid);
    } else if ([state[@"videoOwner"] intValue] == pid) {
        state[@"video"] = @NO;
    }
    [state writeToFile:SCEngineStateFilePath atomically:YES];
    @try {
        chmod(SCEngineStateFilePath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
    // 通知控制中心展开面板刷新「录像中」高亮
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("com.spark.SneakyCam.videostate"),
                                             NULL, NULL, true);
    } @catch (NSException *exception) {
    }
}

#pragma mark - 录制控制入口

- (void)sc_engine_toggleVideo {
    dispatch_async(self.sessionQueue, ^{
        if (self.sc_engine_isVideoRecording) {
            [self sc_engine_innerStopVideo];
        } else {
            [self sc_engine_innerStartVideo];
        }
    });
}

- (void)sc_engine_switchCamera {
    // 没在录像时也切：改的是默认镜头，下一次拍照 / 录像直接用另一颗
    if (!self.sc_engine_isVideoRecording) {
        NSInteger current = [self sc_engine_cfgInt:@"cameraPosition" def:0];
        BOOL toFront = (current != 1);
        SCWritePreference(@"CameraDevice",
                          toFront ? @"AVCaptureDevicePositionFront"
                                  : @"AVCaptureDevicePositionBack");
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("com.spark.SneakyCam.preferences-changed"),
                                             NULL, NULL, true);
        [[SCEngineConfig sc_engine_shared] sc_engine_reload];
        self.sessionCameraPosition = toFront ? 1 : 0;
        SCDiagNote(@"switch", toFront ? @"切到前置" : @"切到后置");
        [self sc_engine_fireHapticForEvent:toFront ? @"front" : @"back"];
        return;
    }
    dispatch_async(self.sessionQueue, ^{
        @try {
            if (!self.sc_engine_isVideoRecording || !self.session || !self.videoInput ||
                !self.movieOutput) {
                SCDiagNote(@"switchFail", @"录像会话不在位");
                return;
            }
            NSInteger currentPosition = self.sessionCameraPosition;
            BOOL ultraWide = [self sc_engine_cfgBool:@"ultraWide" def:NO];
            AVCaptureDevicePosition newPosition =
                currentPosition == 1 ? AVCaptureDevicePositionBack : AVCaptureDevicePositionFront;
            AVCaptureDevice *device = [self sc_engine_videoDeviceForPosition:newPosition
                                                                       ultraWide:ultraWide];
            if (!device) {
                SCDiagNote(@"switchFail", @"拿不到另一颗摄像头");
                [self sc_engine_fireHapticForEvent:@"video"];
                return;
            }
            NSError *error = nil;
            AVCaptureDeviceInput *newInput = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
            if (!newInput || error) {
                SCDiagNote(@"switchFail", error.localizedDescription ?: @"创建输入失败");
                [self sc_engine_fireHapticForEvent:@"video"];
                return;
            }

            self.pendingCameraSwitch = YES;
            [self.session beginConfiguration];
            [self.session removeInput:self.videoInput];
            if ([self.session canAddInput:newInput]) {
                [self.session addInput:newInput];
                self.videoInput = newInput;
                self.sessionCameraPosition = (currentPosition != 1);
                [self.session commitConfiguration];

                AVCaptureDeviceFormat *format = [self sc_engine_bestFormatForDevice:device];
                [self sc_engine_applyVideoFormat:format toDevice:device];
                // 切摄像头后灯一定回到「关」，要亮请再按面板手电筒键
                self.torchOnInRecording = NO;
                [self sc_engine_disableTorchForDevice:device];
                if ([self sc_engine_stabilizationEnabled]) {
                    // 换镜头后格式是按设置重挑的，防抖得重新协商，否则本段录像就没防抖了
                    [self sc_engine_restabilizeAfterCameraSwitch:0];
                }
                SCDiagNote(@"switch", currentPosition == 1 ? @"录像中切到后置" : @"录像中切到前置");
                [self sc_engine_fireHapticForEvent:currentPosition == 1 ? @"back" : @"front"];
            } else {
                [self.session addInput:self.videoInput];
                [self.session commitConfiguration];
                self.pendingCameraSwitch = NO;
                [self sc_engine_fireHapticForEvent:@"video"];
            }
        } @catch (NSException *exception) {
            self.pendingCameraSwitch = NO;
            [self sc_engine_fireHapticForEvent:@"video"];
        }
    });
}

- (void)sc_engine_continueRecordingAfterCameraSwitch {
    if (!self.sc_engine_isVideoRecording || !self.session || !self.movieOutput ||
        self.movieOutput.isRecording) {
        return;
    }
    if (!self.session.isRunning) {
        [self.session startRunning];
    }
    if (self.session.isRunning && self.movieOutput.connections.count > 0) {
        NSURL *segmentURL = [self sc_engine_outputURLForType:@"video" ext:@"mov"];
        self.currentSegmentURL = segmentURL;
        [self sc_engine_applyVideoOrientationToOutput];
        [self.movieOutput startRecordingToOutputFileURL:segmentURL recordingDelegate:self];
        [self sc_engine_broadcastState];
        return;
    }
    
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   self.sessionQueue, ^{
                       if (!self.sc_engine_isVideoRecording || !self.movieOutput ||
                           self.movieOutput.isRecording) {
                           return;
                       }
                       if (!self.session.isRunning) {
                           [self.session startRunning];
                       }
                       if (self.session.isRunning && self.movieOutput.connections.count > 0) {
                           NSURL *segmentURL = [self sc_engine_outputURLForType:@"video" ext:@"mov"];
                           self.currentSegmentURL = segmentURL;
                           [self sc_engine_applyVideoOrientationToOutput];
                           [self.movieOutput startRecordingToOutputFileURL:segmentURL
                                                         recordingDelegate:self];
                           [self sc_engine_broadcastState];
                       }
                   });
}

#pragma mark - 拍照

- (void)sc_engine_capturePhoto {
    dispatch_async(self.sessionQueue, ^{
        [self sc_engine_innerCapturePhoto];
    });
}

// 总开关被关掉时调用：正在录就先停，再整体拆会话
- (void)sc_engine_abortAll {
    // 关总开关等于「立刻收摊」：录像要按正常流程停下并广播状态，
    // 否则控制中心面板的录像按钮会一直亮着
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.sc_engine_isVideoRecording) {
            [self sc_engine_innerStopVideo];
        }
        dispatch_async(self.sessionQueue, ^{
            @try {
                if (self.movieOutput.isRecording) {
                    [self.movieOutput stopRecording];
                }
                [self sc_engine_teardownSession];
                [self sc_engine_broadcastState];
            } @catch (NSException *exception) {
            }
        });
    });
}

- (void)sc_engine_cleanupPhotoSession {
    
    
    
    
    if (!self.sc_engine_isVideoRecording) {
        SCEngineCompatClearPrewrittenState();
    }
    AVCaptureSession *photoSession = self.photoSession;
    AVCaptureDeviceInput *photoInput = self.photoInput;
    self.photoSession = nil;
    self.photoOutput = nil;
    self.photoInput = nil;
    self.currentPhotoURL = nil;
    @try {
        if (photoSession.isRunning) {
            [photoSession stopRunning];
        }
        // 开关打开时手电筒归用户自己管，拍照收尾不要顺手关灯
        if (![self sc_engine_cfgBool:@"torchDuringVideo" def:NO]) {
            [self sc_engine_disableTorchForDevice:photoInput.device];
        }
    } @catch (NSException *exception) {
    }
}

- (void)sc_engine_innerCapturePhoto {
    if (![self sc_engine_cfgBool:@"photoEnabled" def:YES]) {
        SCDiagNote(@"photoFail", @"拍照开关已关");
        return;
    }
    // 上一次拍照/录像异常中断会留下 session 或 photoOutput，之后所有按键都会静默失效；
    // 只要当前没在录制，就先把残留会话清掉再继续。
    if (!self.sc_engine_isVideoRecording && !self.videoFinalizing &&
        (self.session || self.photoOutput)) {
        SCDiagNote(@"photoRecover", @"清理残留会话后重试");
        if (self.photoOutput) {
            [self sc_engine_cleanupPhotoSession];
        }
        if (self.session) {
            [self sc_engine_teardownSession];
        }
    }
    if (self.sc_engine_isVideoRecording) {
        if (![self sc_engine_cfgBool:@"photoDuringVideo" def:NO]) {
            SCDiagNote(@"photoFail", @"录像中拍照已关闭（可在设置里打开）");
            return;
        }
        id captureOutput = [self sc_engine_videoCaptureOutput];
        if (!captureOutput) {
            if (self.videoFrameOutput) {
                self.snapshotRequested = YES;
                SCDiagNote(@"photoFire", @"录像中拍照走视频帧截帧");
                [self sc_engine_fireHapticForEvent:@"photo"];
                // 1.2 秒还没截到就报失败，别让面板按钮一直转
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               self.sessionQueue, ^{
                    if (self.snapshotRequested) {
                        self.snapshotRequested = NO;
                        SCDiagNote(@"photoFail", @"截帧超时（画面没送到）");
                    }
                });
                return;
            }
            SCDiagNote(@"photoFail", @"录像开始前没挂上拍照输出（中途打开开关需重开录像）");
            return;
        }
        if ([captureOutput isKindOfClass:[AVCapturePhotoOutput class]]) {
            [self sc_engine_firePhotoOutput:captureOutput];
        } else {
            [self sc_engine_fireStillImageOutput:captureOutput];
        }
        return;
    }
    if (self.videoFinalizing || self.session || self.photoOutput) {
        SCDiagNote(@"photoFail", @"会话被占用（上一次未收尾）");
        return;
    }
    if (![self sc_engine_ensureVideoPermission]) {
        SCDiagNote(@"photoFail", @"相机权限被拒");
        return;
    }
    NSInteger cameraPosition = [self sc_engine_cfgInt:@"cameraPosition" def:0];
    AVCaptureDevicePosition position =
        cameraPosition == 1 ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    BOOL ultraWide = [self sc_engine_cfgBool:@"ultraWide" def:NO];
    AVCaptureDevice *device = [self sc_engine_videoDeviceForPosition:position ultraWide:ultraWide];
    if (!device) {
        SCDiagNote(@"photoFail", @"拿不到摄像头设备（TCC 或摄像头被占用）");
        return;
    }
    NSError *error = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (!input || error) {
        SCDiagNote(@"photoFail", [NSString stringWithFormat:@"创建输入失败 %@", error.localizedDescription ?: @"?"]);
        return;
    }

    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.sessionPreset = AVCaptureSessionPresetPhoto;
    if (![session canAddInput:input]) {
        SCDiagNote(@"photoFail", @"会话不接受输入");
        return;
    }
    [session addInput:input];
    AVCapturePhotoOutput *photoOutput = [[AVCapturePhotoOutput alloc] init];
    if (![session canAddOutput:photoOutput]) {
        SCDiagNote(@"photoFail", @"会话不接受照片输出");
        return;
    }
    [session addOutput:photoOutput];
    // 交给系统最高画质档（多帧融合/HDR），并允许高分辨率拍摄，尽量对齐系统相机的成像
    @try {
        if (@available(iOS 13.0, *)) {
            if (photoOutput.maxPhotoQualityPrioritization >= AVCapturePhotoQualityPrioritizationBalanced) {
                photoOutput.maxPhotoQualityPrioritization = AVCapturePhotoQualityPrioritizationQuality;
            }
        }
    } @catch (NSException *exception) {
    }
    @try {
        if (photoOutput.isHighResolutionCaptureEnabled == NO) {
            photoOutput.highResolutionCaptureEnabled = YES;
        }
    } @catch (NSException *exception) {
    }
    self.photoInput = input;
    self.photoOutput = photoOutput;
    self.photoSession = session;
    [self sc_engine_applyTorchToDevice:device];

    
    
    
    
    SCEngineCompatPrewriteState();
    [session startRunning];
    if (!session.isRunning) {
        // 首次启动偶发失败：给 daemon 一点时间再试一次
        usleep(250 * 1000);
        [session startRunning];
    }
    if (!session.isRunning) {
        // daemon 侧偶尔还在恢复（比如刚从锁屏/被抢占回来），降一档画质再试一次，
        // 保证这时候按快门也能出图，而不是直接报失败。
        @try {
            if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
                session.sessionPreset = AVCaptureSessionPreset1280x720;
            }
        } @catch (NSException *exception) {
        }
        usleep(400 * 1000);
        [session startRunning];
    }
    if (!session.isRunning) {
        SCDiagNote(@"photoFail",
                   [NSString stringWithFormat:@"session 启动失败 inputs=%lu outputs=%lu（采集服务被打断，重启一次用户空间后恢复）",
                    (unsigned long)session.inputs.count, (unsigned long)session.outputs.count]);
        [self sc_engine_cleanupPhotoSession];
        return;
    }

    [self sc_engine_firePhotoAfterConvergence:photoOutput device:device attempt:0];
}

- (NSString *)sc_engine_tintDescriptionForJPEGData:(NSData *)data {
    if (data.length == 0) {
        return @"无数据";
    }
    @try {
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!source) {
            return @"解码失败";
        }
        NSDictionary *options = @{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                  (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @64,
                                  (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES};
        CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (!thumb) {
            return @"缩略图失败";
        }
        size_t width = CGImageGetWidth(thumb);
        size_t height = CGImageGetHeight(thumb);
        unsigned char *pixels = calloc(width * height * 4, 1);
        NSString *result = @"—";
        if (pixels) {
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
                                                     kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
            if (ctx) {
                CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), thumb);
                double sumR = 0, sumG = 0, sumB = 0;
                size_t count = width * height;
                for (size_t i = 0; i < count; i++) {
                    sumR += pixels[i * 4];
                    sumG += pixels[i * 4 + 1];
                    sumB += pixels[i * 4 + 2];
                }
                double r = sumR / count, g = sumG / count, b = sumB / count;
                double mean = (r + g + b) / 3.0;
                result = [NSString stringWithFormat:@"R/G/B=%.0f/%.0f/%.0f 亮度%.0f 偏色(蓝/红)=%.2f",
                          r, g, b, mean, r > 0 ? b / r : 0];
                CGContextRelease(ctx);
            }
            CGColorSpaceRelease(space);
            free(pixels);
        }
        CGImageRelease(thumb);
        return result;
    } @catch (NSException *exception) {
        return @"计算失败";
    }
}

- (void)sc_engine_resetDeviceToAutoForStill:(AVCaptureDevice *)device {
    if (!device) {
        return;
    }
    // 会话刚起时设备可能停在「上一次录视频时锁定的白平衡/曝光」，
    // 不主动复位的话等再久也不会自己变，拍出来就是偏冷偏暗
    NSError *error = nil;
    if ([device lockForConfiguration:&error]) {
        @try {
            if ([device isWhiteBalanceModeSupported:AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance]) {
                device.whiteBalanceMode = AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance;
            }
            if ([device isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) {
                device.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
                [device setExposureTargetBias:0.0f completionHandler:nil];
            }
            if ([device isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
                device.focusMode = AVCaptureFocusModeContinuousAutoFocus;
            }
        } @catch (NSException *exception) {
        }
        [device unlockForConfiguration];
    }
}

- (void)sc_engine_firePhotoAfterConvergence:(AVCapturePhotoOutput *)photoOutput
                                  device:(AVCaptureDevice *)device
                                 attempt:(NSInteger)attempt {
    // 拍静照前先把 AE/AWB/AF 复位到连续自动，并给它足够时间收敛：
    // 至少 0.6s，且连续 2 次采样都不在调整才算稳定，最长等 ~2.2s。
    if (attempt == 0) {
        [self sc_engine_resetDeviceToAutoForStill:device];
        self.photoSettleHits = 0;
        self.photoConvergeStart = [NSDate date].timeIntervalSince1970;
    }
    double elapsed = [NSDate date].timeIntervalSince1970 - self.photoConvergeStart;
    BOOL converging = device.isAdjustingWhiteBalance || device.isAdjustingExposure ||
                      device.isAdjustingFocus;
    if (converging) {
        self.photoSettleHits = 0;
    } else if (elapsed >= 0.6) {
        self.photoSettleHits += 1;
    }
    BOOL ready = (self.photoSettleHits >= 2) || (elapsed >= 2.2);
    if (!ready && attempt < 22) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            [self sc_engine_firePhotoAfterConvergence:photoOutput
                                              device:device
                                             attempt:attempt + 1];
        });
        return;
    }
    SCDiagNote(@"photoConverge",
               [NSString stringWithFormat:@"等 AE/AWB 收敛 %.2fs（%ld 次采样），%@",
                elapsed, (long)(attempt + 1),
                device.isAdjustingWhiteBalance ? @"仍在调白平衡" : @"白平衡已稳定"]);
    [self sc_engine_firePhotoOutput:photoOutput];
}

- (void)sc_engine_recoverVideoPhotoOutput {
    // 只标记本段录像里照片输出不可用，绝不置空：录制中不能改会话，
    // 置空等于这段录像再也拍不了（2.2.67 的回归点）
    self.videoPhotoDisabled = YES;
    SCDiagNote(@"photoRecoverVideo",
               self.videoFrameOutput ? @"照片输出本次不可用，改走视频帧截帧"
                                     : @"照片输出本次不可用，重新开一次录像再试");
}

- (id)sc_engine_videoCaptureOutput {
    // 录像过程中一律不改会话结构：录制中去加输出正是「有时能拍、有时拍不了」的根源
    if (self.videoPhotoOutput && !self.videoPhotoDisabled) {
        return self.videoPhotoOutput;
    }
    if (self.videoStillOutput) {
        return self.videoStillOutput;
    }
    return nil;
}

- (BOOL)sc_engine_attachFrameSnapshotOutput:(AVCaptureSession *)session {
    if (self.videoFrameOutput || !session) {
        return NO;
    }
    AVCaptureVideoDataOutput *frameOutput = [[AVCaptureVideoDataOutput alloc] init];
    frameOutput.videoSettings =
        @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)};
    frameOutput.alwaysDiscardsLateVideoFrames = YES;
    if (![session canAddOutput:frameOutput]) {
        SCDiagNote(@"photoDuringVideoAttach", @"视频帧快照也挂不上");
        return NO;
    }
    [session addOutput:frameOutput];
    [frameOutput setSampleBufferDelegate:self queue:self.sessionQueue];
    self.videoFrameOutput = frameOutput;
    SCDiagNote(@"photoDuringVideoAttach", @"已挂视频帧快照（录像中拍照走画面截帧）");
    return YES;
}

- (void)sc_engine_saveSnapshotFromSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) {
        SCDiagNote(@"photoSaveFail", @"截帧失败（没有画面）");
        return;
    }
    CIImage *ciImage = [CIImage imageWithCVPixelBuffer:pixelBuffer];
    if (!ciImage) {
        SCDiagNote(@"photoSaveFail", @"截帧失败（画面不可读）");
        return;
    }
    static CIContext *context = nil;
    if (!context) {
        context = [CIContext contextWithOptions:nil];
    }
    CGImageRef cgImage = [context createCGImage:ciImage fromRect:ciImage.extent];
    if (!cgImage) {
        SCDiagNote(@"photoSaveFail", @"截帧失败（转图失败）");
        return;
    }
    AVCaptureVideoOrientation orientation = SCEngineCurrentVideoOrientation();
    UIImageOrientation imageOrientation = UIImageOrientationRight;
    if (orientation == AVCaptureVideoOrientationLandscapeLeft) {
        imageOrientation = UIImageOrientationUp;
    } else if (orientation == AVCaptureVideoOrientationLandscapeRight) {
        imageOrientation = UIImageOrientationDown;
    } else if (orientation == AVCaptureVideoOrientationPortraitUpsideDown) {
        imageOrientation = UIImageOrientationLeft;
    }
    UIImage *image = [UIImage imageWithCGImage:cgImage scale:1.0 orientation:imageOrientation];
    CGImageRelease(cgImage);
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.95);
    NSURL *photoURL = [self sc_engine_outputURLForType:@"photo" ext:@"jpg"];
    if (jpeg.length > 0 && photoURL && [jpeg writeToFile:photoURL.path atomically:YES]) {
        SCEngineFixOwnership(photoURL.path);
        SCDiagNote(@"photoSaved", photoURL.lastPathComponent);
        if ([self sc_engine_cfgBool:@"saveToPhotos" def:NO]) {
            [self sc_engine_savePhotoToLibrary:photoURL completion:^(BOOL success) {
                if (success) {
                    [[NSFileManager defaultManager] removeItemAtURL:photoURL error:nil];
                }
            }];
        }
    } else {
        SCDiagNote(@"photoSaveFail", @"截帧写盘失败");
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {
    if (output != self.videoFrameOutput || !self.snapshotRequested) {
        return;
    }
    self.snapshotRequested = NO;
    [self sc_engine_saveSnapshotFromSampleBuffer:sampleBuffer];
}

- (BOOL)sc_engine_attachOutput:(AVCaptureOutput *)output toSession:(AVCaptureSession *)session {
    BOOL attached = NO;
    @try {
        [session beginConfiguration];
        if ([session canAddOutput:output]) {
            [session addOutput:output];
            attached = YES;
        }
        [session commitConfiguration];
    } @catch (NSException *exception) {
        attached = NO;
    }
    return attached;
}

- (void)sc_engine_fireStillImageOutput:(AVCaptureStillImageOutput *)stillOutput {
    if (!stillOutput) {
        return;
    }
    AVCaptureConnection *connection = [stillOutput connectionWithMediaType:AVMediaTypeVideo];
    if (connection.isVideoOrientationSupported) {
        connection.videoOrientation = SCEngineCurrentVideoOrientation();
    }
    self.currentPhotoURL = [self sc_engine_outputURLForType:@"photo" ext:@"jpg"];
    self.photoCaptureInFlight = YES;
    self.photoCaptureStartedAt = [NSDate date].timeIntervalSince1970;
    [stillOutput captureStillImageAsynchronouslyFromConnection:connection
                                            completionHandler:^(CMSampleBufferRef imageBuffer, NSError *error) {
        self.photoCaptureInFlight = NO;
        NSData *photoData = imageBuffer ? [AVCaptureStillImageOutput jpegStillImageNSDataRepresentation:imageBuffer] : nil;
        NSURL *photoURL = [self.currentPhotoURL copy];
        dispatch_async(self.sessionQueue, ^{
            NSURL *savedURL = nil;
            if (photoData.length > 0 && photoURL) {
                if ([photoData writeToFile:photoURL.path atomically:YES]) {
                    SCEngineFixOwnership(photoURL.path);
                    savedURL = photoURL;
                }
            }
            if (savedURL) {
                SCDiagNote(@"photoSaved", savedURL.lastPathComponent);
            } else {
                SCDiagNote(@"photoSaveFail", error.localizedDescription ?: @"照片数据为空或写盘失败");
            }
            if (savedURL && [self sc_engine_cfgBool:@"saveToPhotos" def:NO]) {
                [self sc_engine_savePhotoToLibrary:savedURL
                                        completion:^(BOOL success) {
                                            if (success) {
                                                [[NSFileManager defaultManager] removeItemAtURL:savedURL error:nil];
                                            }
                                        }];
            }
        });
    }];
    SCDiagNote(@"photoFire", @"已发起拍照（录像中）");
    [self sc_engine_fireHapticForEvent:@"photo"];
}

- (void)sc_engine_firePhotoOutput:(AVCapturePhotoOutput *)photoOutput {
    [self sc_engine_firePhotoOutput:photoOutput attempt:0];
}

- (void)sc_engine_firePhotoOutput:(AVCapturePhotoOutput *)photoOutput attempt:(NSInteger)attempt {
    if (!photoOutput) {
        return;
    }
    // 连按或上一张还没处理完时，photoOutput 会拒收；短暂等一下再发，别直接丢掉这一次拍照
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    BOOL busy = self.photoCaptureInFlight &&
                (now - self.photoCaptureStartedAt) < 1.5 &&
                self.videoPhotoOutput == photoOutput;
    if (busy && attempt < 3) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.28 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            [self sc_engine_firePhotoOutput:photoOutput attempt:attempt + 1];
        });
        return;
    }
    AVCaptureConnection *connection = [photoOutput connectionWithMediaType:AVMediaTypeVideo];
    if (connection.isVideoOrientationSupported) {
        connection.videoOrientation = SCEngineCurrentVideoOrientation();
    }
    self.currentPhotoURL = [self sc_engine_outputURLForType:@"photo" ext:@"jpg"];
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
    if ([photoOutput.supportedFlashModes containsObject:@(AVCaptureFlashModeOff)]) {
        settings.flashMode = AVCaptureFlashModeOff;
    }
    @try {
        if (@available(iOS 13.0, *)) {
            // 未录制时用最高画质（多帧融合/更准的白平衡），录制中退一档保证不卡帧
            settings.photoQualityPrioritization = self.sc_engine_isVideoRecording
                ? AVCapturePhotoQualityPrioritizationBalanced
                : AVCapturePhotoQualityPrioritizationQuality;
        }
    } @catch (NSException *exception) {
    }
    // 拍照静音：私有开关找不到就交给进程内的快门音拦截兜底
    if ([self sc_engine_cfgBool:@"photoSilent" def:NO]) {
        SEL silentSelector = NSSelectorFromString(@"setShutterSound:");
        if ([settings respondsToSelector:silentSelector]) {
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, silentSelector, NO);
            } @catch (NSException *exception) {
            }
        }
        @try {
            [settings setValue:@NO forKey:@"shutterSound"];
        } @catch (NSException *exception) {
        }
        @try {
            [settings setValue:@NO forKey:@"shutterSoundEnabled"];
        } @catch (NSException *exception) {
        }
        if ([settings respondsToSelector:NSSelectorFromString(@"setShutterSoundEnabled:")]) {
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(settings,
                                                       NSSelectorFromString(@"setShutterSoundEnabled:"), NO);
            } @catch (NSException *exception) {
            }
        }
    }
    @try {
        self.photoCaptureInFlight = YES;
        self.photoCaptureStartedAt = [NSDate date].timeIntervalSince1970;
        [photoOutput capturePhotoWithSettings:settings delegate:self];
        SCDiagNote(@"photoFire", @"已发起拍照");
    } @catch (NSException *exception) {
        [self sc_engine_recoverVideoPhotoOutput];
        if (attempt < 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           self.sessionQueue, ^{
                id fallback = [self sc_engine_videoCaptureOutput];
                if ([fallback isKindOfClass:[AVCapturePhotoOutput class]]) {
                    [self sc_engine_firePhotoOutput:fallback attempt:attempt + 1];
                } else if (fallback) {
                    [self sc_engine_fireStillImageOutput:fallback];
                } else {
                    SCDiagNote(@"photoFail", @"录像中拍照重试仍失败（重开一次录像再试）");
                }
            });
            return;
        }
        SCDiagNote(@"photoFail", [NSString stringWithFormat:@"发起拍照异常 %@",
                                  exception.reason ?: @"?"]);
        return;
    }
    [self sc_engine_fireHapticForEvent:@"photo"];
}

- (void)captureOutput:(AVCaptureFileOutput *)output
    didStartRecordingToOutputFileAtURL:(NSURL *)fileURL
                       fromConnections:(NSArray<AVCaptureConnection *> *)connections
                                 error:(NSError *)error {
    if (error) {
        return;
    }
    if (![self sc_engine_stabilizationEnabled]) {
        return;
    }
    // 开录瞬间再设一次：session 起来之前设的 preferred 有可能被系统在真正开始录时重置
    dispatch_async(self.sessionQueue, ^{
        [[SCEngineRecorder sc_engine_sharedRecorder]
            sc_engine_applyVideoStabilizationToOutput:
                [[SCEngineRecorder sc_engine_sharedRecorder] movieOutput]];
    });
    // 之后在几个时点回读真实 active 值，别只信一次读数
    for (NSNumber *delay in @[@0.6, @2.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            [self sc_engine_finalizeStabilizationAttempt:0];
        });
    }
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
    didFinishProcessingPhoto:(AVCapturePhoto *)photo
                       error:(NSError *)error {
    self.photoCaptureInFlight = NO;
    NSURL *photoURL = self.currentPhotoURL;
    NSData *photoData = nil;
    if (photo && !error) {
        photoData = photo.fileDataRepresentation;
    }
    dispatch_async(self.sessionQueue, ^{
        NSURL *savedURL = nil;
        if (photoData.length > 0 && photoURL) {
            if ([photoData writeToFile:photoURL.path atomically:YES]) {
                SCEngineFixOwnership(photoURL.path);
                savedURL = photoURL;
            }
        }
        if (savedURL) {
            SCDiagNote(@"photoSaved", savedURL.lastPathComponent);
            SCDiagNote(@"photoTint", [self sc_engine_tintDescriptionForJPEGData:photoData]);
        } else {
            SCDiagNote(@"photoSaveFail",
                       error.localizedDescription ?: @"照片数据为空或写盘失败");
        }
        [self sc_engine_cleanupPhotoSession];
        if (savedURL && [self sc_engine_cfgBool:@"saveToPhotos" def:NO]) {
            [self sc_engine_savePhotoToLibrary:savedURL
                                        completion:^(BOOL success) {
                                            if (success) {
                                                [[NSFileManager defaultManager]
                                                    removeItemAtURL:savedURL
                                                              error:nil];
                                            }
                                        }];
        }
    });
}

#pragma mark - 视频开始与停止

- (void)sc_engine_innerStartVideo {
    if (self.sc_engine_isVideoRecording) {
        return;
    }

    
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:SCEngineStateFilePath];
    int pid = getpid();
    int owner = [state[@"videoOwner"] intValue];
    if ([state[@"video"] boolValue] && owner != pid) {
        if (owner > 0) {
            if (kill(owner, 0) == 0) {
                return;
            }
            if (errno != ESRCH) {
                return;
            }
        }
        NSMutableDictionary *mutableState = [state mutableCopy];
        if (!mutableState) {
            mutableState = [NSMutableDictionary dictionary];
        }
        mutableState[@"video"] = @NO;
        mutableState[@"videoOwner"] = @0;
        [mutableState writeToFile:SCEngineStateFilePath atomically:YES];
        @try {
            chmod(SCEngineStateFilePath.fileSystemRepresentation, 0666);
        } @catch (NSException *exception) {
        }
    }

    BOOL recordVideo = [self sc_engine_cfgBool:@"recordVideo" def:YES];
    BOOL recordAudio = NO;
    if (!recordVideo || ![self sc_engine_ensureVideoPermission]) {
        SCDiagNote(@"videoFail", recordVideo ? @"相机权限被拒" : @"录像开关已关");
        [self sc_engine_broadcastState];
        return;
    }
    recordAudio = [self sc_engine_cfgBool:@"recordAudio" def:YES];
    if (recordAudio && ![self sc_engine_ensureAudioPermission]) {
        SCDiagNote(@"videoFail", @"麦克风权限被拒");
        [self sc_engine_broadcastState];
        return;
    }

    
    
    
    
    SCEngineCompatPrewriteState();
    
    BOOL started = NO;
    NSArray<NSString *> *allTiers = @[AVCaptureSessionPreset3840x2160,
                                      AVCaptureSessionPreset1920x1080,
                                      AVCaptureSessionPreset1280x720,
                                      AVCaptureSessionPreset640x480];
    NSInteger quality = [self sc_engine_cfgInt:@"videoQuality" def:0];
    NSUInteger startIndex = (NSUInteger)MAX(0, (NSInteger)[allTiers indexOfObject:[self sc_engine_qualityPreset]]);
    NSMutableArray<NSString *> *tiers = [NSMutableArray array];
    if (self.stickyTierPreset && self.stickyTierQuality == quality) {
        [tiers addObject:self.stickyTierPreset];
    }
    for (NSUInteger i = startIndex; i < allTiers.count; i++) {
        if (![tiers containsObject:allTiers[i]]) [tiers addObject:allTiers[i]];
    }
    for (NSString *preset in tiers) {
        for (NSInteger audioPass = 0; audioPass < 2 && !started; audioPass++) {
            BOOL useAudio = recordAudio && audioPass == 0;
            if (audioPass == 1 && !recordAudio) break;
            self.forcedPreset = preset;
            if ([self sc_engine_setupSessionWithMovieOutput:YES recordAudio:useAudio] &&
                [self sc_engine_tryStartOnce:0.35]) {
                started = YES;
                // AVCaptureSession 启动会重置提示音放行开关：起来后立刻补，再在 0.3s/1.2s 各补一次，
                // 盖住系统延迟重置的时机，避免「有时有铃声、有时没有」
                if ([self sc_engine_cfgBool:@"allowRecordSounds" def:YES]) {
                    [self sc_engine_ensureHapticsAllowed];
                    for (NSNumber *delay in @[@0.3, @1.2]) {
                        dispatch_after(
                            dispatch_time(DISPATCH_TIME_NOW,
                                          (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                            dispatch_get_main_queue(), ^{
                                if ([[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_isVideoRecording]) {
                                    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_ensureHapticsAllowed];
                                }
                            });
                    }
                }
                [self sc_engine_applyTorchForRecording];
                if ([self sc_engine_stabilizationEnabled]) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                   self.sessionQueue, ^{
                        [self sc_engine_finalizeStabilizationAttempt:0];
                    });
                }
                self.stickyTierPreset = preset;
                self.stickyTierQuality = quality;
                SCDiagNote(@"videoTier", [NSString stringWithFormat:@"%@%@",
                                          [self sc_engine_tierNameForPreset:preset],
                                          useAudio ? @"" : @"（无音频）"]);
                break;
            }
            SCDiagNote(@"videoTierFail", [NSString stringWithFormat:@"%@%@",
                                          [self sc_engine_tierNameForPreset:preset],
                                          useAudio ? @"" : @"（无音频）"]);
            [self sc_engine_teardownSession];
        }
        if (started) break;
    }
    self.forcedPreset = nil;
    if (!started) {
        [self sc_engine_teardownSession];
        [self sc_engine_broadcastState];
        return;
    }

    self.recordingAbortRetries = 0;
    self.stabSampleOK = 0;
    self.stabSampleTotal = 0;
    NSURL *videoURL = [self sc_engine_outputURLForType:@"video" ext:@"mov"];
    self.currentVideoURL = videoURL;
    self.currentSegmentURL = videoURL;
    self.videoSegments = [NSMutableArray array];
    self.videoFinalizing = NO;
    [self sc_engine_applyVideoOrientationToOutput];
    if ([self sc_engine_stabilizationEnabled]) {
        // 会话已经起来、但还没开始录：这时定防抖最合适，真要降帧也不会录到一半掉帧
        [self sc_engine_finalizeStabilizationAttempt:0];
    }
    if (![self sc_engine_cfgBool:@"allowRecordSounds" def:YES]) {
        [self sc_engine_muteRingerForRecording];
    }
    [self sc_engine_applyOutputMetadata:self.movieOutput];
    [self.movieOutput startRecordingToOutputFileURL:videoURL recordingDelegate:self];
    self.sc_engine_isVideoRecording = YES;
    [self sc_engine_sampleStabilization];
    [self sc_engine_fireHapticForEvent:@"videoStart"];
    [self sc_engine_broadcastState];
    // 看门狗：startRecording 只是「已提交」，真正开始写盘要等系统回调。
    // 这段窗口里被系统打断（相机被抢占、来电、切 App）就会一声不响地什么都没录，
    // 标志却停在「录像中」。1.2s / 2.6s 各查一次，没在写盘就自动续上。
    for (NSNumber *delay in @[@1.2, @2.6]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            @try {
                if (!self.sc_engine_isVideoRecording) {
                    return;
                }
                if (self.movieOutput.isRecording) {
                    return;
                }
                SCDiagNote(@"videoStartRetry", @"点了录像但没真正开始写盘，已自动续录");
                [self sc_engine_resumeAfterInterruption:0];
            } @catch (NSException *exception) {
            }
        });
    }
}

- (void)sc_engine_innerStopVideo {
    if (!self.sc_engine_isVideoRecording) {
        if (self.videoSegments.count > 0 && !self.videoFinalizing) {
            [self sc_engine_finalizeVideoSegments];
        }
        return;
    }

    self.sc_engine_isVideoRecording = NO;
    self.pendingCameraSwitch = NO;
    // 停止录像一律关灯并复位，保证关闭录像后手电筒可正常再开
    self.torchOnInRecording = NO;
    self.torchWasOnBeforeRecord = NO;
    [self sc_engine_disableTorchForDevice:self.videoInput.device];
    [self sc_engine_restoreRingerAfterRecording];
    if (self.movieOutput.isRecording) {
        [self.movieOutput stopRecording];
    } else {
        
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
                           if (!self.videoFinalizing) {
                               [self sc_engine_finalizeVideoSegments];
                           }
                       });
    }
    [self sc_engine_fireHapticForEvent:@"video"];
    [self sc_engine_broadcastState];

    
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)),
                   self.sessionQueue, ^{
                       if (self.videoFinalizing) {
                           return;
                       }
                       if (!self.sc_engine_isVideoRecording &&
                           self.videoSegments.count > 0) {
                           [self sc_engine_finalizeVideoSegments];
                           return;
                       }
                       if (self.session && self.videoSegments.count == 0) {
                           [self sc_engine_teardownSession];
                       }
                   });
}

- (BOOL)sc_engine_ownsSession:(AVCaptureSession *)session {
    if (!session) {
        return NO;
    }
    return self.session == session;
}

- (void)captureOutput:(AVCaptureFileOutput *)output
    didFinishRecordingToOutputFileAtURL:(NSURL *)outputFileURL
                        fromConnections:(NSArray *)connections
                                  error:(NSError *)error {
    SCEngineFixOwnership(outputFileURL.path);
    unsigned long long fileSize =
        [[[NSFileManager defaultManager] attributesOfItemAtPath:outputFileURL.path error:nil] fileSize];
    dispatch_async(self.sessionQueue, ^{
        if (!self.videoSegments) {
            self.videoSegments = [NSMutableArray array];
        }
        BOOL alreadyRecorded = NO;
        for (NSURL *segmentURL in self.videoSegments) {
            if ([segmentURL.path isEqualToString:outputFileURL.path]) {
                alreadyRecorded = YES;
                break;
            }
        }
        if (!alreadyRecorded && fileSize > 0) {
            [self.videoSegments addObject:outputFileURL];
        }

        BOOL finishedOK = (error == nil) || [error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] boolValue];
        if (self.pendingCameraSwitch && self.sc_engine_isVideoRecording) {
            self.pendingCameraSwitch = NO;
            [self sc_engine_continueRecordingAfterCameraSwitch];
        } else if (!self.sc_engine_isVideoRecording) {
            [self sc_engine_finalizeVideoSegments];
        } else if (!finishedOK || fileSize == 0) {
            // 还没开始写盘就被打断：本段没有任何内容，先把标志复位再尝试续录，
            // 否则用户看到的是「点了录像、实际没录」，按键还被当成停止
            SCDiagNote(@"videoStartRetry",
                       [NSString stringWithFormat:@"本段没写进文件（%@），已自动重新开始",
                        error.localizedDescription ?: @"0 字节"]);
            self.recordingAbortRetries += 1;
            if (self.recordingAbortRetries <= 2) {
                [self sc_engine_resumeAfterInterruption:0];
            } else {
                self.recordingAbortRetries = 0;
                self.sc_engine_isVideoRecording = NO;
                [self sc_engine_broadcastState];
                SCDiagNote(@"videoFail", @"连续多次启动就被打断，本次已放弃（可再按一次重录）");
            }
        }
    });
}

#pragma mark - 分段合并与收尾

- (void)sc_engine_finalizeVideoSegments {
    if (self.videoFinalizing) {
        return;
    }
    self.videoFinalizing = YES;

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableArray *validSegments = [NSMutableArray array];
    for (NSURL *segmentURL in self.videoSegments ?: @[]) {
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:segmentURL.path error:nil];
        if (attributes && [attributes fileSize] > 0) {
            [validSegments addObject:segmentURL];
        }
    }
    self.videoSegments = nil;
    self.currentSegmentURL = nil;

    if (validSegments.count == 0) {
        self.videoFinalizing = NO;
        [self sc_engine_teardownSession];
        return;
    }

    BOOL saveToPhotos = [self sc_engine_cfgBool:@"saveToPhotos" def:NO];
    NSMutableArray *cleanupURLs = [NSMutableArray arrayWithArray:validSegments];

    if (validSegments.count == 1) {
        NSURL *videoURL = validSegments.firstObject;
        SCEngineFixOwnership(videoURL.path);
        self.currentVideoURL = videoURL;
        if (saveToPhotos) {
            [self sc_engine_saveToPhotosAndCleanup:videoURL cleanupURLs:cleanupURLs];
        } else {
            [self sc_engine_saveVideoToLibrary:videoURL completion:nil];
        }
        self.videoFinalizing = NO;
        [self sc_engine_teardownSession];
        return;
    }

    
    AVMutableComposition *composition = [AVMutableComposition composition];
    for (AVMediaType mediaType in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
        AVMutableCompositionTrack *compositionTrack =
            [composition addMutableTrackWithMediaType:mediaType
                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        if (!compositionTrack) {
            continue;
        }
        CMTime cursorTime = kCMTimeZero;
        CGAffineTransform preferredTransform = CGAffineTransformIdentity;
        BOOL hasPreferredTransform = NO;
        for (NSURL *segmentURL in validSegments) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:segmentURL options:nil];
            NSArray *tracks = [asset tracksWithMediaType:mediaType];
            if (tracks.count == 0) {
                continue;
            }
            AVAssetTrack *track = tracks.firstObject;
            if ([mediaType isEqualToString:AVMediaTypeVideo] && !hasPreferredTransform) {
                preferredTransform = track.preferredTransform;
                hasPreferredTransform = YES;
            }
            CMTimeRange timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
            NSError *insertError = nil;
            if (![compositionTrack insertTimeRange:timeRange
                                           ofTrack:track
                                            atTime:cursorTime
                                             error:&insertError]) {
                self.videoFinalizing = NO;
                [self sc_engine_teardownSession];
                return;
            }
            cursorTime = CMTimeAdd(cursorTime, asset.duration);
        }
        if ([mediaType isEqualToString:AVMediaTypeVideo] && hasPreferredTransform) {
            compositionTrack.preferredTransform = preferredTransform;
        }
    }

    NSString *mergedFileName =
        [NSString stringWithFormat:@"YC-merge-%@.mov", [NSUUID UUID].UUIDString];
    NSURL *mergedTempURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:mergedFileName]];
    NSURL *mergedURL = [self sc_engine_outputURLForType:@"video" ext:@"mov"];
    [cleanupURLs addObject:mergedTempURL];
    [cleanupURLs addObject:mergedURL];

    AVAssetExportSession *exportSession =
        [AVAssetExportSession exportSessionWithAsset:composition
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exportSession) {
        NSURL *videoURL = validSegments.firstObject;
        if (saveToPhotos) {
            [self sc_engine_saveToPhotosAndCleanup:videoURL cleanupURLs:cleanupURLs];
        } else {
            [self sc_engine_saveVideoToLibrary:videoURL completion:nil];
        }
        self.videoFinalizing = NO;
        [self sc_engine_teardownSession];
        return;
    }

    exportSession.outputURL = mergedTempURL;
    exportSession.outputFileType = AVFileTypeQuickTimeMovie;
    exportSession.shouldOptimizeForNetworkUse = NO;

    __weak SCEngineRecorder *weakSelf = self;
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        SCEngineRecorder *strongSelf = weakSelf;
        dispatch_async(strongSelf.sessionQueue, ^{
            NSFileManager *manager = [NSFileManager defaultManager];
            if (exportSession.status == AVAssetExportSessionStatusCompleted &&
                [manager fileExistsAtPath:mergedTempURL.path]) {
                if ([manager fileExistsAtPath:mergedURL.path]) {
                    [manager removeItemAtURL:mergedURL error:nil];
                }
                NSError *moveError = nil;
                if ([manager moveItemAtURL:mergedTempURL toURL:mergedURL error:&moveError]) {
                    SCEngineFixOwnership(mergedURL.path);
                    strongSelf.currentVideoURL = mergedURL;
                    if (saveToPhotos) {
                        [strongSelf sc_engine_saveToPhotosAndCleanup:mergedURL
                                                             cleanupURLs:cleanupURLs];
                    } else {
                        for (NSURL *segmentURL in validSegments) {
                            if (![segmentURL.path isEqualToString:mergedURL.path]) {
                                [manager removeItemAtURL:segmentURL error:nil];
                            }
                        }
                        [strongSelf sc_engine_saveVideoToLibrary:mergedURL completion:nil];
                    }
                } else if (saveToPhotos) {
                    [strongSelf sc_engine_saveToPhotosAndCleanup:mergedTempURL
                                                         cleanupURLs:cleanupURLs];
                } else {
                    [strongSelf sc_engine_saveVideoToLibrary:mergedTempURL completion:nil];
                    [manager removeItemAtURL:mergedTempURL error:nil];
                }
            } else {
                NSURL *fallbackURL = validSegments.firstObject;
                if (saveToPhotos) {
                    [strongSelf sc_engine_saveToPhotosAndCleanup:fallbackURL
                                                         cleanupURLs:cleanupURLs];
                } else {
                    [strongSelf sc_engine_saveVideoToLibrary:fallbackURL completion:nil];
                }
            }

            if (!saveToPhotos) {
                [manager removeItemAtURL:mergedTempURL error:nil];
            }
            strongSelf.videoFinalizing = NO;
            [strongSelf sc_engine_teardownSession];
        });
    }];
}

@end

// 供控制中心展开面板读真实手电筒状态（同进程内直接调用）
BOOL sc_engine_recordingTorchOn(void) {
    SCEngineRecorder *recorder = [SCEngineRecorder sc_engine_sharedRecorder];
    return recorder ? [recorder sc_engine_recordingTorchOn] : NO;
}
