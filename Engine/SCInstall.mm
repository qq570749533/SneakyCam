#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <sys/stat.h>

#import "SCConfig.h"
#import "SCController.h"
#import "SCGestureHandler.h"
#import "SCIndicatorHook.h"
#import "SCStatusDot.h"
#import "SCCameraAuth.h"
#import <AVFoundation/AVFoundation.h>
#import "SCRecorder.h"

#pragma mark - 进程识别

static NSString *SCEngineProcessName(void) {
    const char *progname = getprogname();
    if (!progname || progname[0] == '\0') {
        NSString *processName = [NSProcessInfo processInfo].processName;
        return processName.length > 0 ? processName : @"unknown";
    }
    return [NSString stringWithUTF8String:progname];
}

static BOOL SCIsDaemonProcess(NSString *processName) {
    return [processName isEqualToString:@"mediaserverd"] ||
           [processName isEqualToString:@"cameracaptured"];
}

static BOOL SCIsSpringBoardProcess(void) {
    NSString *processName = SCEngineProcessName();
    if ([processName isEqualToString:@"SpringBoard"] ||
        [processName isEqualToString:@"com.apple.springboard"]) {
        return YES;
    }
    if (SCIsDaemonProcess(processName)) {
        return NO;
    }
    return NSClassFromString(@"SpringBoard") != nil;
}

#pragma mark - 诊断

static NSString * const SCDiagPath = @"/var/mobile/Library/SneakyCam.diag.plist";
static NSString * const SCDiagPathAlt = @"/var/tmp/SneakyCam.diag.plist";
static void SCWriteDiagnostics(NSString *stage);
static BOOL SCVolumeHooksInstalled;
static NSInteger SCDiagPressUp, SCDiagPressDown;
static NSString *SCDiagLastAction;
static BOOL SCDiagInstalled, SCDiagIndicatorInstalled, SCDiagDotInstalled;

// 常驻键值：每次写盘都整体重建 plist，所以这些必须单独留着，不能写完就清
static NSMutableDictionary<NSString *, NSString *> *SCDiagNotes(void) {
    static NSMutableDictionary<NSString *, NSString *> *notes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        notes = [NSMutableDictionary dictionary];
    });
    return notes;
}

// 事件流水：按键 → 手势 → 采集结果，按时间顺序最多留 24 条
static NSMutableArray<NSString *> *SCDiagLog(void) {
    static NSMutableArray<NSString *> *log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = [NSMutableArray array];
    });
    return log;
}

static NSString * const SCDiagLogPath = @"/var/mobile/Library/SneakyCam.log";

static void SCAppendLogLine(NSString *line) {
    NSMutableArray<NSString *> *log = SCDiagLog();
    @synchronized (log) {
        [log addObject:line];
        while (log.count > 24) {
            [log removeObjectAtIndex:0];
        }
    }
    @try {
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:SCDiagLogPath];
        if (!handle) {
            [[NSFileManager defaultManager] createFileAtPath:SCDiagLogPath contents:nil attributes:nil];
            handle = [NSFileHandle fileHandleForWritingAtPath:SCDiagLogPath];
            chmod(SCDiagLogPath.fileSystemRepresentation, 0666);
        }
        [handle seekToEndOfFile];
        [handle writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (NSException *exception) {
    }
}

extern "C" void SCDiagNote(NSString *key, NSString *value) {
    if (!key) {
        return;
    }
    NSString *text = value ?: @"";
    @synchronized (SCDiagNotes()) {
        SCDiagNotes()[key] = text;
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"HH:mm:ss";
    SCAppendLogLine([NSString stringWithFormat:@"%@ %@=%@",
                     [formatter stringFromDate:[NSDate date]], key, text]);
    SCWriteDiagnostics(@"note");
}

static void SCWriteDiagnostics(NSString *stage) {
    @try {
        SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[@"stage"] = stage ?: @"";
        info[@"pid"] = @(getpid());
        info[@"updatedAt"] = [NSDate date];
        info[@"enter"] = @(SCDiagInstalled);
        info[@"enabled"] = @([config sc_engine_isEnabled]);
        info[@"volumeHooks"] = @(SCVolumeHooksInstalled);
        info[@"indicatorHook"] = @(SCDiagIndicatorInstalled);
        info[@"statusDot"] = @(SCDiagDotInstalled);
        info[@"pressUp"] = @(SCDiagPressUp);
        info[@"pressDown"] = @(SCDiagPressDown);
        info[@"videoTrigger"] = [config sc_engine_stringForKey:@"videoTrigger" defaultValue:@"?"] ?: @"?";
        info[@"photoTrigger"] = [config sc_engine_stringForKey:@"photoTrigger" defaultValue:@"?"] ?: @"?";
        info[@"switchTrigger"] = [config sc_engine_stringForKey:@"cameraSwitchTrigger" defaultValue:@"?"] ?: @"?";
        info[@"lastAction"] = SCDiagLastAction ?: @"-";
        info[@"recording"] = @([[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_isVideoRecording]);
        @synchronized (SCDiagNotes()) {
            [info addEntriesFromDictionary:SCDiagNotes()];
        }
        @synchronized (SCDiagLog()) {
            info[@"log"] = [SCDiagLog() copy];
        }
        BOOL wrote = [info writeToFile:SCDiagPath atomically:YES];
        if (wrote) {
            chmod(SCDiagPath.fileSystemRepresentation, 0666);
        }
        // 兜底位置：/var/mobile/Library 在部分 roothide 环境写不进去时，面板改读这里
        if ([info writeToFile:SCDiagPathAlt atomically:YES]) {
            chmod(SCDiagPathAlt.fileSystemRepresentation, 0666);
        }
    } @catch (NSException *exception) {
    }
}

#pragma mark - 动作分发

// 「播放音视频时禁用」用 SpringBoard 自己的播放状态判断，拿不到就当没在播
static BOOL SCIsMediaPlaying(void) {
    @try {
        Class mediaClass = NSClassFromString(@"SBMediaController");
        if (!mediaClass) {
            return NO;
        }
        id controller = nil;
        if ([mediaClass respondsToSelector:@selector(sharedInstance)]) {
            controller = ((id (*)(id, SEL))objc_msgSend)(mediaClass, @selector(sharedInstance));
        }
        if (!controller) {
            return NO;
        }
        if ([controller respondsToSelector:@selector(isPlaying)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(controller, @selector(isPlaying));
        }
        id value = [controller valueForKey:@"isPlaying"];
        return [value isKindOfClass:[NSNumber class]] && [value boolValue];
    } @catch (NSException *exception) {
        return NO;
    }
}

static BOOL SCEngineActionsAllowed(void) {
    SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
    if (![config sc_engine_isEnabled]) {
        return NO;
    }
    if ([config sc_engine_boolForKey:@"disableIfPlayback" defaultValue:NO] && SCIsMediaPlaying()) {
        return NO;
    }
    return YES;
}

static void SCInstallVolumeHooks(void);

static void SCFirePhoto(void) {
    SCDiagLastAction = @"photo";
    if (!SCEngineActionsAllowed()) {
        SCDiagNote(@"skip", @"photo:总开关关或正在播放");
        return;
    }
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_capturePhoto];
}

static void SCFireVideo(void) {
    SCDiagLastAction = @"video";
    if (!SCEngineActionsAllowed()) {
        SCDiagNote(@"skip", @"video:总开关关或正在播放");
        return;
    }
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_toggleVideo];
}

static void SCFireSwitchCamera(void) {
    SCDiagLastAction = @"switch";
    if (!SCEngineActionsAllowed()) {
        SCDiagNote(@"skip", @"switch:总开关关或正在播放");
        return;
    }
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_switchCamera];
}

static void SCDarwinNotification(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    NSString *note = (__bridge NSString *)name;
    if ([note hasSuffix:@"takephoto"]) {
        SCFirePhoto();
    } else if ([note hasSuffix:@"startstopvideo"]) {
        SCFireVideo();
    } else if ([note hasSuffix:@"switchcamera"]) {
        SCFireSwitchCamera();
    } else if ([note hasSuffix:@"ensure-hook"]) {
        @try {
            SCInstallVolumeHooks();
            SCWriteDiagnostics(@"ensure-hook");
        } @catch (NSException *exception) {
        }
    } else if ([note hasSuffix:@"enabledchanged"]) {
        // 关掉总开关就把正在进行的录制与会话收掉，避免后台偷跑
        if (![[SCEngineConfig sc_engine_shared] sc_engine_isEnabled]) {
            [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_abortAll];
        }
    }
}

#pragma mark - 音量键 hook

static NSMutableDictionary<NSString *, NSValue *> *SCVolumeOriginals(void) {
    static NSMutableDictionary<NSString *, NSValue *> *originals;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        originals = [NSMutableDictionary dictionary];
    });
    return originals;
}

static void SCVolumeButtonPressed(id self, SEL _cmd, id argument) {
    NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
    void (*original)(id, SEL, id) = NULL;
    @synchronized (originals) {
        Class cls = object_getClass(self);
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(_cmd)];
            NSValue *value = originals[key];
            if (value) {
                original = (void (*)(id, SEL, id))[value pointerValue];
                break;
            }
            cls = class_getSuperclass(cls);
        }
    }
    @try {
        if (original) {
            original(self, _cmd, argument);
        }
    } @catch (NSException *exception) {
    }

    @try {
        NSString *selectorName = NSStringFromSelector(_cmd);
        BOOL isUp = [selectorName containsString:@"Increase"] ||
                    [selectorName containsString:@"volumeUp"] ||
                    [selectorName containsString:@"UpButton"];
        SCEngineGestureHandler *handler = [SCEngineGestureHandler sc_engine_sharedHandler];
        if (isUp) {
            SCDiagPressUp++;
            [handler sc_engine_pressVolumeUpWithActions:self];
        } else {
            SCDiagPressDown++;
            [handler sc_engine_pressVolumeDownWithActions:self];
        }
        SCWriteDiagnostics(@"press");
    } @catch (NSException *exception) {
    }
}

static void SCVolumeButtonReleased(id self, SEL _cmd, id argument) {
    NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
    void (*original)(id, SEL, id) = NULL;
    @synchronized (originals) {
        Class cls = object_getClass(self);
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(_cmd)];
            NSValue *value = originals[key];
            if (value) {
                original = (void (*)(id, SEL, id))[value pointerValue];
                break;
            }
            cls = class_getSuperclass(cls);
        }
    }
    @try {
        if (original) {
            original(self, _cmd, argument);
        }
    } @catch (NSException *exception) {
    }

    @try {
        NSString *selectorName = NSStringFromSelector(_cmd);
        BOOL isUp = [selectorName containsString:@"Increase"] ||
                    [selectorName containsString:@"volumeUp"] ||
                    [selectorName containsString:@"UpButton"];
        SCEngineGestureHandler *handler = [SCEngineGestureHandler sc_engine_sharedHandler];
        if (isUp) {
            [handler sc_engine_releaseVolumeUp];
        } else {
            [handler sc_engine_releaseVolumeDown];
        }
    } @catch (NSException *exception) {
    }
}

static void SCVolumeButtonUpFunnel(id self, SEL _cmd, BOOL increase) {
    NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
    void (*original)(id, SEL, BOOL) = NULL;
    @synchronized (originals) {
        NSString *key = [NSString stringWithFormat:@"%@|%@",
                         NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd)];
        NSValue *value = originals[key];
        if (value) {
            original = (void (*)(id, SEL, BOOL))[value pointerValue];
        }
    }
    @try {
        if (original) {
            original(self, _cmd, increase);
        }
    } @catch (NSException *exception) {
    }
    @try {
        SCEngineGestureHandler *handler = [SCEngineGestureHandler sc_engine_sharedHandler];
        if (increase) {
            [handler sc_engine_releaseVolumeUp];
        } else {
            [handler sc_engine_releaseVolumeDown];
        }
    } @catch (NSException *exception) {
    }
}

static BOOL SCHookVolumeReleaseSelector(Class cls, SEL selector) {
    @try {
        Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
        if (!method) {
            return NO;
        }
        NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
        NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(selector)];
        @synchronized (originals) {
            if (!originals[key]) {
                IMP previous = method_setImplementation(method, (IMP)SCVolumeButtonReleased);
                originals[key] = [NSValue valueWithPointer:(void *)previous];
            }
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static void SCHookVolumeSelector(Class cls, SEL selector) {
    if (!cls || !selector) {
        return;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        return;
    }
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(selector)];
    NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
    @synchronized (originals) {
        if (!originals[key]) {
            originals[key] = [NSValue valueWithPointer:(void *)method_getImplementation(method)];
            method_setImplementation(method, (IMP)SCVolumeButtonPressed);
        }
    }
}

static void SCInstallVolumeHooks(void) {
    if (SCVolumeHooksInstalled) {
        return;
    }
    if (!SCIsSpringBoardProcess()) {
        return;
    }
    // 装 hook 不再看总开关：开关只决定按下后要不要真动手，避免「先开关再装 hook」的时机问题
    Class actionsClass = NSClassFromString(@"SBVolumeHardwareButtonActions");
    if (actionsClass) {
        SCHookVolumeSelector(actionsClass, @selector(volumeIncreasePressDownWithModifiers:));
        SCHookVolumeSelector(actionsClass, @selector(volumeDecreasePressDownWithModifiers:));
        @try {
            BOOL funnelRelease = NO;
            SEL funnel = @selector(_handleVolumeButtonUpForIncrease:);
            Method funnelMethod = class_getInstanceMethod(actionsClass, funnel);
            if (funnelMethod) {
                NSMutableDictionary<NSString *, NSValue *> *originals = SCVolumeOriginals();
                NSString *key = [NSString stringWithFormat:@"%@|%@",
                                 NSStringFromClass(actionsClass), NSStringFromSelector(funnel)];
                @synchronized (originals) {
                    if (!originals[key]) {
                        IMP previous = method_setImplementation(funnelMethod, (IMP)SCVolumeButtonUpFunnel);
                        originals[key] = [NSValue valueWithPointer:(void *)previous];
                    }
                }
                funnelRelease = YES;
            }
            BOOL upRelease = funnelRelease;
            BOOL downRelease = funnelRelease;
            if (!funnelRelease) {
                upRelease = SCHookVolumeReleaseSelector(actionsClass, @selector(volumeIncreasePressUpWithModifiers:));
                downRelease = SCHookVolumeReleaseSelector(actionsClass, @selector(volumeDecreasePressUpWithModifiers:));
            }
            [SCEngineGestureHandler sc_engine_sharedHandler].pressUpTrackingAvailable = upRelease && downRelease;
        } @catch (NSException *exception) {
        }
    }

    for (NSString *className in @[@"SBVolumeControl", @"VolumeControl"]) {
        Class cls = NSClassFromString(className);
        if (!cls) {
            continue;
        }
        for (NSString *selectorName in @[@"increaseVolumePressed", @"decreaseVolumePressed"]) {
            SEL selector = NSSelectorFromString(selectorName);
            if (class_getInstanceMethod(cls, selector)) {
                SCHookVolumeSelector(cls, selector);
            }
        }
    }

    Class springBoardClass = NSClassFromString(@"SpringBoard");
    if (springBoardClass) {
        NSDictionary<NSString *, NSNumber *> *selectors = @{
            @"handleVolumeDown:": @1,
            @"handleVolumeUp:": @0,
            @"volumeDownButtonDown:": @1,
            @"volumeDownButtonPressed:": @1,
            @"volumeUpButtonDown:": @0,
            @"volumeUpButtonPressed:": @0,
        };
        [selectors enumerateKeysAndObjectsUsingBlock:
         ^(NSString *selectorName, NSNumber *value, BOOL *stop) {
            SEL selector = NSSelectorFromString(selectorName);
            if (class_getInstanceMethod(springBoardClass, selector)) {
                SCHookVolumeSelector(springBoardClass, selector);
            }
        }];
    }

    SCVolumeHooksInstalled = YES;
}

#pragma mark - 偏好变更

static void SCPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    if (!SCIsSpringBoardProcess()) {
        return;
    }
    @try {
        SCInstallVolumeHooks();
        SCWriteDiagnostics(@"prefs-changed");
    } @catch (NSException *exception) {
    }
}

#pragma mark - 安装

extern "C" __attribute__((visibility("hidden"))) void SCEngineInstallOnce(void) {
    @autoreleasepool {
        BOOL isSpringBoard = SCIsSpringBoardProcess();

        @try {
            (void)[SCEngineConfig sc_engine_shared];
            for (NSString *note in @[@"com.spark.SneakyCam.preferences-changed",
                                     @"com.spark.SneakyCam",
                                     @"com.spark.SneakyCam.enabledchanged"]) {
                CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                NULL,
                                                SCPreferencesChanged,
                                                (__bridge CFStringRef)note,
                                                NULL,
                                                CFNotificationSuspensionBehaviorDeliverImmediately);
            }
        } @catch (NSException *exception) {
        }

        // 动作通知：CC 与设置页都只发这几条，进程内自己就能收
        @try {
            CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
            NSArray<NSString *> *actions = @[@"com.spark.SneakyCam.ensure-hook",
                                             @"com.spark.SneakyCam.takephoto",
                                             @"com.spark.SneakyCam.startstopvideo",
                                             @"com.spark.SneakyCam.switchcamera",
                                             @"com.spark.SneakyCam.enabledchanged"];
            for (NSString *note in actions) {
                CFNotificationCenterAddObserver(darwin,
                                                NULL,
                                                SCDarwinNotification,
                                                (__bridge CFStringRef)note,
                                                NULL,
                                                CFNotificationSuspensionBehaviorDeliverImmediately);
            }
        } @catch (NSException *exception) {
        }

        if (!isSpringBoard) {
            return;
        }

        @try {
            NSString *statePath = @"/var/mobile/Library/YinCamera.state.plist";
            if (![[NSFileManager defaultManager] fileExistsAtPath:statePath]) {
                NSDictionary *state = @{@"video": @NO, @"videoOwner": @0};
                [state writeToFile:statePath atomically:YES];
                chmod(statePath.fileSystemRepresentation, 0666);
            }
        } @catch (NSException *exception) {
        }

        @try {
            SCInstallVolumeHooks();
        } @catch (NSException *exception) {
        }

        @try {
            AVAuthorizationStatus realCamera =
                [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            AVAuthorizationStatus realMic =
                [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
            SCDiagNote(@"tccBefore", [NSString stringWithFormat:@"camera=%ld mic=%ld",
                                      (long)realCamera, (long)realMic]);
            [[SCCameraAuth class] sc_auth_install];
        } @catch (NSException *exception) {
        }

        // 系统状态栏绿点控制在实际系统上无效，已停用，避免无谓 hook


        @try {
            [[SCStatusDot sc_dot_shared] sc_dot_install];
            SCDiagDotInstalled = YES;
        } @catch (NSException *exception) {
        }

        SCDiagInstalled = YES;
        SCWriteDiagnostics(@"install");
    }
}

#pragma mark - 构造

__attribute__((constructor))
static void SCInstallConstructor(void) {
    @autoreleasepool {
        // 一加载就先落一份诊断，能区分「dylib 没加载」和「加载了但初始化失败」
        SCWriteDiagnostics(@"ctor");
        int64_t delay = SCIsSpringBoardProcess() ? 8000000000LL : 1000000000LL;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       ^{
                           [SCEngineController sc_engine_install];
                       });
    }
}
