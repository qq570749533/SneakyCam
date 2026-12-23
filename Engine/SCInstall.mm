#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <sys/stat.h>

#import "SCConfig.h"
#import "SCIndicatorHook.h"
#import "SCDiag.h"
#import "SCController.h"
#import "SCGestureHandler.h"
#import "SCStatusDot.h"
#import "SCCameraAuth.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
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

// 只保留这一份运行态文件，覆盖写、不追加，装完不再产生日志
static NSString * const SCDiagPath = @"/var/tmp/SneakyCam.diag.plist";
static void SCDiagWriteNow(NSString *stage);
static void SCScheduleDiagnostics(NSString *stage);
static BOOL SCVolumeHooksInstalled;
static NSInteger SCDiagPressUp, SCDiagPressDown;
static NSString *SCDiagLastAction;
static BOOL SCDiagInstalled;

// 常驻键值：每次写盘都整体重建 plist，所以这些必须单独留着，不能写完就清
static NSMutableDictionary<NSString *, NSString *> *SCDiagNotes(void) {
    static NSMutableDictionary<NSString *, NSString *> *notes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        notes = [NSMutableDictionary dictionary];
    });
    return notes;
}

// 新一轮动作开始前清掉上一次的结果，避免面板显示过期状态
static void SCDiagClearNotes(NSArray<NSString *> *keys) {
    @synchronized (SCDiagNotes()) {
        for (NSString *key in keys) {
            [SCDiagNotes() removeObjectForKey:key];
        }
    }
}

extern "C" void SCDiagNote(NSString *key, NSString *value) {
    if (!key || !SCIsSpringBoardProcess()) {
        return;
    }
    NSString *text = value ?: @"";
    @synchronized (SCDiagNotes()) {
        SCDiagNotes()[key] = text;
    }
    SCScheduleDiagnostics(@"note");
    // 拍照有结果（成功/失败）就告诉面板把高亮底色撤掉
    if ([key isEqualToString:@"photoSaved"] || [key isEqualToString:@"photoSaveFail"] ||
        [key isEqualToString:@"photoFail"]) {
        @try {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFSTR("com.spark.SneakyCam.photodone"),
                                                 NULL, NULL, true);
        } @catch (NSException *exception) {
        }
    }
}

// 高频事件（按键、拍照回调）只更新内存，落盘交给后台串行队列合并执行，
// 主线程不再为了诊断做 plist 写盘
static dispatch_queue_t SCDiagQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.spark.SneakyCam.diag", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static int SCDiagWriteScheduled;

static void SCScheduleDiagnostics(NSString *stage) {
    if (__atomic_exchange_n(&SCDiagWriteScheduled, 1, __ATOMIC_ACQ_REL)) {
        return;
    }
    NSString *copy = [stage copy] ?: @"";
    dispatch_async(SCDiagQueue(), ^{
        __atomic_store_n(&SCDiagWriteScheduled, 0, __ATOMIC_RELEASE);
        SCDiagWriteNow(copy);
    });
}

static void SCDiagWriteNow(NSString *stage) {
    // 诊断是 SpringBoard 的运行态快照；别的进程（通知守护进程）写进去会把面板搞乱
    if (!SCIsSpringBoardProcess()) {
        return;
    }
    @try {
        SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[@"stage"] = stage ?: @"";
        info[@"pid"] = @(getpid());
        info[@"updatedAt"] = [NSDate date];
        info[@"enter"] = @(SCDiagInstalled);
        info[@"enabled"] = @([config sc_engine_isEnabled]);
        info[@"volumeHooks"] = @(SCVolumeHooksInstalled);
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
        if ([info writeToFile:SCDiagPath atomically:YES]) {
            chmod(SCDiagPath.fileSystemRepresentation, 0666);
        }
    } @catch (NSException *exception) {
    }
}

#pragma mark - 快门音

// 系统快门音是进程内 AudioServicesPlaySystemSound(1108) 播的；
// 只在我们拍照后的几秒窗内静音，避免影响系统相机和别的 App
static double SCMuteShutterUntil = 0;
static void (*SCOriginalPlaySystemSound)(SystemSoundID);
static void (*SCOriginalPlaySystemSoundWithCompletion)(SystemSoundID, void (^)(void));
static void (*SCOriginalPlayAlertSound)(SystemSoundID);
static void (*SCOriginalPlayAlertSoundWithCompletion)(SystemSoundID, void (^)(void));

// 录像中、且「允许录像中铃声」关掉时，把系统提示音一并压掉，
// 否则系统在不同时序下会时响时不响，开关看起来像没生效
// 直接读偏好文件，绕开进程内的配置快照：刚拨动开关时快照可能还是旧值
static BOOL SCAllowRecordSoundsPreference(void) {
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                           @"/var/mobile/Library/Preferences/com.huayuarc.sneakycam.plist"];
    id value = plist[@"AllowSoundsDuringRecording"];
    if (value) {
        return [value boolValue];
    }
    @try {
        return [[SCEngineConfig sc_engine_shared] sc_engine_boolForKey:@"allowRecordSounds"
                                                         defaultValue:YES];
    } @catch (NSException *exception) {
        return YES;
    }
}

// 非 SpringBoard 进程（通知守护进程）拿不到录像会话，就看引擎写下的运行态文件
static BOOL SCIsRecordingLive(void) {
    if (SCIsSpringBoardProcess()) {
        @try {
            return [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_isVideoRecording];
        } @catch (NSException *exception) {
            return NO;
        }
    }
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:
                           @"/var/mobile/Library/YinCamera.state.plist"];
    return [state[@"video"] boolValue];
}

static BOOL SCRecordingMutesAlerts(void) {
    if (SCAllowRecordSoundsPreference()) {
        return NO;
    }
    return SCIsRecordingLive();
}

static BOOL SCShouldSwallowSystemSound(SystemSoundID soundID) {
    if (soundID == 1108) {
        return NO;   // 快门音由拍照静音窗单独处理
    }
    if (soundID == 1519) {
        return NO;   // 我们自己的开关反馈音
    }
    return SCRecordingMutesAlerts();
}

static void SCPlaySystemSound(SystemSoundID soundID) {
    if (soundID == 1108 && SCMuteShutterUntil > 0 && CACurrentMediaTime() < SCMuteShutterUntil) {
        return;
    }
    if (SCShouldSwallowSystemSound(soundID)) {
        return;
    }
    if (SCOriginalPlaySystemSound) {
        SCOriginalPlaySystemSound(soundID);
    }
}

static void SCPlaySystemSoundWithCompletion(SystemSoundID soundID, void (^completion)(void)) {
    if (SCShouldSwallowSystemSound(soundID)) {
        if (completion) {
            completion();
        }
        return;
    }
    if (SCOriginalPlaySystemSoundWithCompletion) {
        SCOriginalPlaySystemSoundWithCompletion(soundID, completion);
    }
}

// 通知类提示音走的是 Alert 这两条口，和普通音效分开，必须单独接管
static void SCPlayAlertSound(SystemSoundID soundID) {
    if (SCShouldSwallowSystemSound(soundID)) {
        return;
    }
    if (SCOriginalPlayAlertSound) {
        SCOriginalPlayAlertSound(soundID);
    }
}

static void SCPlayAlertSoundWithCompletion(SystemSoundID soundID, void (^completion)(void)) {
    if (SCShouldSwallowSystemSound(soundID)) {
        if (completion) {
            completion();
        }
        return;
    }
    if (SCOriginalPlayAlertSoundWithCompletion) {
        SCOriginalPlayAlertSoundWithCompletion(soundID, completion);
    }
}

static void SCInstallShutterMuteHook(void) {
    if (SCOriginalPlaySystemSound) {
        return;
    }
    // 运行期从 substrate/libhooker 取符号，避免链接期硬依赖
    typedef void (*SCMSHookFunction)(void *, void *, void **);
    SCMSHookFunction hookFunction = (SCMSHookFunction)dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hookFunction) {
        return;
    }
    hookFunction((void *)AudioServicesPlaySystemSound,
                 (void *)SCPlaySystemSound,
                 (void **)&SCOriginalPlaySystemSound);
    // 通知/提示音还有一条带 completion 的播放口，一起接管才能保证开关确定生效
    void *withCompletion = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithCompletion");
    if (withCompletion) {
        hookFunction(withCompletion,
                     (void *)SCPlaySystemSoundWithCompletion,
                     (void **)&SCOriginalPlaySystemSoundWithCompletion);
    }
    void *alertSound = dlsym(RTLD_DEFAULT, "AudioServicesPlayAlertSound");
    if (alertSound) {
        hookFunction(alertSound, (void *)SCPlayAlertSound, (void **)&SCOriginalPlayAlertSound);
    }
    void *alertWithCompletion = dlsym(RTLD_DEFAULT, "AudioServicesPlayAlertSoundWithCompletion");
    if (alertWithCompletion) {
        hookFunction(alertWithCompletion,
                     (void *)SCPlayAlertSoundWithCompletion,
                     (void **)&SCOriginalPlayAlertSoundWithCompletion);
    }
    SCDiagNote(@"alertGate", @"提示音拦截已接管（音效+提醒音）");
}

#pragma mark - 播放器层提示音拦截

// AudioServices 那两条口只管「系统音效」；微信这类 App 的通知音在 SpringBoard 里
// 是用 AVAudioPlayer 放的（SBSoundController 也是走它），所以要在播放器层再拦一道。
static BOOL (*SCOriginalPlayerPlay)(id, SEL);
static BOOL (*SCOriginalPlayerPlayAtTime)(id, SEL, NSTimeInterval);

static BOOL SCAVPlayerShouldMute(id player) {
    if (!SCRecordingMutesAlerts()) {
        return NO;
    }
    @try {
        // 来电铃声/闹钟这类是长音频或无限循环，必须放行，否则会漏接电话
        double duration = [[player valueForKey:@"duration"] doubleValue];
        NSInteger loops = [[player valueForKey:@"numberOfLoops"] integerValue];
        if (loops < 0 || duration > 10.0) {
            return NO;
        }
    } @catch (NSException *exception) {
    }
    return YES;
}

static BOOL SCPlayerPlay(id self, SEL _cmd) {
    if (SCAVPlayerShouldMute(self)) {
        SCDiagNote(@"alertGate", @"已拦下提示音（播放器）");
        return NO;
    }
    return SCOriginalPlayerPlay ? SCOriginalPlayerPlay(self, _cmd) : NO;
}

static BOOL SCPlayerPlayAtTime(id self, SEL _cmd, NSTimeInterval when) {
    if (SCAVPlayerShouldMute(self)) {
        SCDiagNote(@"alertGate", @"已拦下提示音（播放器定时）");
        return NO;
    }
    return SCOriginalPlayerPlayAtTime ? SCOriginalPlayerPlayAtTime(self, _cmd, when) : NO;
}

static void SCInstallAlertPlayerHook(void) {
    if (SCOriginalPlayerPlay) {
        return;
    }
    Class playerClass = objc_getClass("AVAudioPlayer");
    if (playerClass) {
        Method playMethod = class_getInstanceMethod(playerClass, @selector(play));
        if (playMethod) {
            SCOriginalPlayerPlay = (BOOL (*)(id, SEL))method_setImplementation(playMethod, (IMP)SCPlayerPlay);
        }
        SEL atTimeSelector = NSSelectorFromString(@"playAtTime:");
        Method atTimeMethod = class_getInstanceMethod(playerClass, atTimeSelector);
        if (atTimeMethod) {
            SCOriginalPlayerPlayAtTime = (BOOL (*)(id, SEL, NSTimeInterval))method_setImplementation(atTimeMethod, (IMP)SCPlayerPlayAtTime);
        }
    }
    if (SCOriginalPlayerPlay) {
        SCDiagNote(@"alertGate", @"提示音拦截已接管（系统音效+播放器）");
    }
}

static IMP SCFlashlightOriginalIsAvailable;
static IMP SCFlashlightOriginalSetLevel;
static IMP SCFlashlightOriginalLevel;
static IMP SCFlashlightOriginalIsOn;
static BOOL SCFlashlightRecordingApplies = NO;

#pragma mark - 控制中心手电筒接管

// 录像时相机把闪光灯占住了，控制中心的手电筒会被系统标成不可用（灰掉）。
// 把「可用性 / 开关 / 亮度」三处接管过来，改成直接驱动我们录像设备的手电筒。
static float SCDiagTorchLevel = 0;

static BOOL SCTorchHookAllowed(void) {
    @try {
        SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
        if (![config sc_engine_boolForKey:@"torchDuringVideo" defaultValue:NO]) {
            return NO;
        }
        return [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_isVideoRecording];
    } @catch (NSException *exception) {
        return NO;
    }
}

static BOOL SCFlashlightIsAvailable(id self, SEL _cmd) {
    if (SCTorchHookAllowed()) {
        return YES;
    }
    IMP original = SCFlashlightOriginalIsAvailable;
    return original ? ((BOOL (*)(id, SEL))original)(self, _cmd) : YES;
}

static void SCFlashlightSetLevel(id self, SEL _cmd, float level) {
    SCDiagTorchLevel = level;
    if (SCTorchHookAllowed() && SCFlashlightRecordingApplies) {
        [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_setRecordingTorchLevel:level];
        return;
    }
    IMP original = SCFlashlightOriginalSetLevel;
    if (original) {
        ((void (*)(id, SEL, float))original)(self, _cmd, level);
    }
}

static float SCFlashlightLevel(id self, SEL _cmd) {
    if (SCTorchHookAllowed() && SCFlashlightRecordingApplies) {
        return SCDiagTorchLevel;
    }
    IMP original = SCFlashlightOriginalLevel;
    return original ? ((float (*)(id, SEL))original)(self, _cmd) : 0.0f;
}

static BOOL SCFlashlightIsOn(id self, SEL _cmd) {
    if (SCTorchHookAllowed() && SCFlashlightRecordingApplies) {
        return SCDiagTorchLevel > 0.0f;
    }
    IMP original = SCFlashlightOriginalIsOn;
    return original ? ((BOOL (*)(id, SEL))original)(self, _cmd) : NO;
}

static BOOL SCInstallFlashlightHooks(void) {
    if (SCFlashlightOriginalIsAvailable) {
        return YES;
    }
    NSArray<NSString *> *classNames = @[@"SBUIFlashlightController",
                                        @"SBFlashlightController",
                                        @"CCUIFlashlightModule"];
    for (NSString *className in classNames) {
        Class cls = NSClassFromString(className);
        if (!cls) {
            continue;
        }
        Method available = class_getInstanceMethod(cls, NSSelectorFromString(@"isAvailable"));
        if (available) {
            SCFlashlightOriginalIsAvailable = method_getImplementation(available);
            method_setImplementation(available, (IMP)SCFlashlightIsAvailable);
        }
        Method setLevel = class_getInstanceMethod(cls, NSSelectorFromString(@"setLevel:"));
        if (setLevel) {
            SCFlashlightOriginalSetLevel = method_getImplementation(setLevel);
            method_setImplementation(setLevel, (IMP)SCFlashlightSetLevel);
        }
        Method level = class_getInstanceMethod(cls, NSSelectorFromString(@"level"));
        if (level) {
            SCFlashlightOriginalLevel = method_getImplementation(level);
            method_setImplementation(level, (IMP)SCFlashlightLevel);
        }
        Method isOn = class_getInstanceMethod(cls, NSSelectorFromString(@"isOn"));
        if (isOn) {
            SCFlashlightOriginalIsOn = method_getImplementation(isOn);
            method_setImplementation(isOn, (IMP)SCFlashlightIsOn);
        }
        if (SCFlashlightOriginalIsAvailable) {
            return YES;
        }
    }
    return NO;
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
    if ([[SCEngineConfig sc_engine_shared] sc_engine_boolForKey:@"photoSilent" defaultValue:NO]) {
        SCMuteShutterUntil = CACurrentMediaTime() + 4.0;
    }
    SCDiagClearNotes(@[@"photoSaved", @"photoFail", @"photoSaveFail"]);
    if (!SCEngineActionsAllowed()) {
        SCDiagNote(@"skip", @"photo:总开关关或正在播放");
        return;
    }
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_capturePhoto];
}

static void SCFireVideo(void) {
    SCDiagLastAction = @"video";
    SCDiagClearNotes(@[@"videoFail"]);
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

static void SCLockStateChanged(CFNotificationCenterRef center,
                               void *observer,
                               CFStringRef name,
                               const void *object,
                               CFDictionaryRef userInfo) {
    @try {
        NSString *note = (__bridge NSString *)name;
        BOOL locked = [note hasSuffix:@"lockcomplete"] ||
                      [note hasSuffix:@"lockstate"];
        if (!locked) {
            return;
        }
        BOOL keep = [[SCEngineConfig sc_engine_shared] sc_engine_boolForKey:@"keepLockScreenRecording"
                                                                  defaultValue:YES];
        if (keep) {
            return;
        }
        SCEngineRecorder *recorder = [SCEngineRecorder sc_engine_sharedRecorder];
        if ([recorder sc_engine_isVideoRecording]) {
            [recorder sc_engine_toggleVideo];
            SCDiagLastAction = @"lock-stop";
            SCDiagNote(@"lockStop", @"锁屏停止录像");
        }
    } @catch (NSException *exception) {
    }
}

static void SCDarwinNotification(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    // 只有 SpringBoard 才执行动作；守护进程里误触发会重复拍照/抢相机
    if (!SCIsSpringBoardProcess()) {
        return;
    }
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
            SCScheduleDiagnostics(@"ensure-hook");
        } @catch (NSException *exception) {
        }
    } else if ([note hasSuffix:@"enabledchanged"]) {
        // 关掉总开关就把正在进行的录制与会话收掉，避免后台偷跑
        if (![[SCEngineConfig sc_engine_shared] sc_engine_isEnabled]) {
            [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_abortAll];
        }
    }
}

#pragma mark - 老设置迁移（触发器 → 动作）

// 老版本是「音量加/减 短按·长按 各挂一个动作」，新版本是「每个动作挑一个手势」，
// 装新版本时按老值折算一次，避免界面上显示的默认值和实际行为不一致。
static void SCMigrateTriggerPreferences(void) {
    NSDictionary *prefs = SCReadPreferences() ?: @{};
    if (prefs[@"PhotoTrigger"] || prefs[@"VideoTrigger"] || prefs[@"CameraSwitchTrigger"]) {
        return;
    }
    NSArray<NSArray<NSString *> *> *slots = @[
        @[prefs[@"VolumeUpAction"] ?: @"photo", @"double-up"],
        @[prefs[@"VolumeDownAction"] ?: @"video", @"double-down"],
        @[prefs[@"VolumeUpLongAction"] ?: @"switch", @"long-up"],
        @[prefs[@"VolumeDownLongAction"] ?: @"off", @"long-down"],
    ];
    NSMutableDictionary *triggers = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                     @"none", @"PhotoTrigger",
                                     @"none", @"VideoTrigger",
                                     @"none", @"CameraSwitchTrigger", nil];
    for (NSArray<NSString *> *slot in slots) {
        NSString *action = slot[0];
        NSString *trigger = slot[1];
        if ([action isEqualToString:@"photo"]) triggers[@"PhotoTrigger"] = trigger;
        else if ([action isEqualToString:@"video"]) triggers[@"VideoTrigger"] = trigger;
        else if ([action isEqualToString:@"switch"]) triggers[@"CameraSwitchTrigger"] = trigger;
    }
    for (NSString *key in triggers) {
        SCWritePreference(key, triggers[key]);
    }
}

#pragma mark - 系统 URL（prefs:root=camera_*）

static void (*SCOriginalApplicationOpenURL)(id, SEL, id);

static BOOL SCURLHandlesToggle(NSString *lower) {
    return [lower rangeOfString:@"root=camera_toggle"].location != NSNotFound;
}

static void SCApplicationOpenURL(id self, SEL _cmd, id urlObject) {
    NSURL *url = nil;
    if ([urlObject isKindOfClass:[NSURL class]]) {
        url = urlObject;
    } else if ([urlObject isKindOfClass:[NSString class]]) {
        url = [NSURL URLWithString:urlObject];
    }
    if (url) {
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme isEqualToString:@"prefs"] || [scheme isEqualToString:@"app-prefs"]) {
            NSString *lower = url.absoluteString.lowercaseString;
            if (SCURLHandlesToggle(lower)) {
                BOOL enabled = [[SCEngineConfig sc_engine_shared] sc_engine_isEnabled];
                SCWritePreference(@"Enabled", @(!enabled));
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                     CFSTR("com.spark.SneakyCam.enabledchanged"),
                                                     NULL, NULL, true);
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                     CFSTR("com.spark.SneakyCam.preferences-changed"),
                                                     NULL, NULL, true);
                if (enabled) {
                    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_abortAll];
                }
                return;
            }
            BOOL isPhoto = [lower rangeOfString:@"root=camera_photo"].location != NSNotFound;
            BOOL isVideo = [lower rangeOfString:@"root=camera_video"].location != NSNotFound;
            BOOL isSwitch = [lower rangeOfString:@"root=camera_switch"].location != NSNotFound;
            if (isPhoto || isVideo || isSwitch) {
                if (!SCEngineActionsAllowed()) {
                    return;
                }
                if (isPhoto) {
                    SCFirePhoto();
                } else if (isVideo) {
                    SCFireVideo();
                } else {
                    SCFireSwitchCamera();
                }
                return;
            }
        }
    }
    if (SCOriginalApplicationOpenURL) {
        SCOriginalApplicationOpenURL(self, _cmd, urlObject);
    }
}

static void SCInstallURLHook(void) {
    if (SCOriginalApplicationOpenURL) {
        return;
    }
    Class springBoardClass = NSClassFromString(@"SpringBoard");
    if (!springBoardClass) {
        return;
    }
    SEL selector = @selector(applicationOpenURL:);
    Method method = class_getInstanceMethod(springBoardClass, selector);
    if (!method) {
        return;
    }
    SCOriginalApplicationOpenURL = (void (*)(id, SEL, id))method_getImplementation(method);
    method_setImplementation(method, (IMP)SCApplicationOpenURL);
}

#pragma mark - 音量键 hook

// 按下/抬起的原始 IMP 存在固定表里，按 class + SEL 线性查（不到 10 项），
// 不再每次按键拼 NSString、也不走 @synchronized
typedef struct {
    Class cls;
    SEL sel;
    IMP original;
} SCVolumeHookEntry;

#define SC_VOLUME_MAX_HOOKS 16
static SCVolumeHookEntry SCVolumeHookTable[SC_VOLUME_MAX_HOOKS];
static int SCVolumeHookCount;
static void (*SCVolumeFunnelOriginal)(id, SEL, BOOL);

static SCVolumeHookEntry *SCVolumeHookLookup(id self, SEL _cmd) {
    int count = __atomic_load_n(&SCVolumeHookCount, __ATOMIC_ACQUIRE);
    if (count <= 0) {
        return NULL;
    }
    Class cls = object_getClass(self);
    for (int i = 0; i < count; i++) {
        if (SCVolumeHookTable[i].sel != _cmd) {
            continue;
        }
        for (Class candidate = cls; candidate; candidate = class_getSuperclass(candidate)) {
            if (candidate == SCVolumeHookTable[i].cls) {
                return &SCVolumeHookTable[i];
            }
        }
    }
    return NULL;
}

// 音量加/减的判定直接看 SEL 名字，零分配
static BOOL SCVolumeSelectorIsUp(SEL selector) {
    const char *name = sel_getName(selector);
    if (!name) {
        return NO;
    }
    return strstr(name, "Increase") || strstr(name, "volumeUp") ||
           strstr(name, "VolumeUp") || strstr(name, "UpButton");
}

static BOOL SCVolumeHookInstall(Class cls, SEL selector, IMP replacement) {
    if (!cls || !selector) {
        return NO;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        return NO;
    }
    int count = __atomic_load_n(&SCVolumeHookCount, __ATOMIC_ACQUIRE);
    for (int i = 0; i < count; i++) {
        if (SCVolumeHookTable[i].cls == cls && SCVolumeHookTable[i].sel == selector) {
            return YES;
        }
    }
    if (count >= SC_VOLUME_MAX_HOOKS) {
        return NO;
    }
    IMP previous = method_getImplementation(method);
    method_setImplementation(method, replacement);
    SCVolumeHookTable[count].cls = cls;
    SCVolumeHookTable[count].sel = selector;
    SCVolumeHookTable[count].original = previous;
    __atomic_store_n(&SCVolumeHookCount, count + 1, __ATOMIC_RELEASE);
    return YES;
}

static void SCVolumeButtonPressed(id self, SEL _cmd, id argument) {
    SCVolumeHookEntry *entry = SCVolumeHookLookup(self, _cmd);
    @try {
        if (entry && entry->original) {
            ((void (*)(id, SEL, id))entry->original)(self, _cmd, argument);
        }
    } @catch (NSException *exception) {
    }

    @try {
        BOOL isUp = SCVolumeSelectorIsUp(_cmd);
        SCEngineGestureHandler *handler = [SCEngineGestureHandler sc_engine_sharedHandler];
        if (isUp) {
            SCDiagPressUp++;
            [handler sc_engine_pressVolumeUpWithActions:self];
        } else {
            SCDiagPressDown++;
            [handler sc_engine_pressVolumeDownWithActions:self];
        }
        SCScheduleDiagnostics(@"press");
    } @catch (NSException *exception) {
    }
}

static void SCVolumeButtonReleased(id self, SEL _cmd, id argument) {
    SCVolumeHookEntry *entry = SCVolumeHookLookup(self, _cmd);
    @try {
        if (entry && entry->original) {
            ((void (*)(id, SEL, id))entry->original)(self, _cmd, argument);
        }
    } @catch (NSException *exception) {
    }

    @try {
        SCEngineGestureHandler *handler = [SCEngineGestureHandler sc_engine_sharedHandler];
        if (SCVolumeSelectorIsUp(_cmd)) {
            [handler sc_engine_releaseVolumeUp];
        } else {
            [handler sc_engine_releaseVolumeDown];
        }
    } @catch (NSException *exception) {
    }
}

static void SCVolumeButtonUpFunnel(id self, SEL _cmd, BOOL increase) {
    @try {
        if (SCVolumeFunnelOriginal) {
            SCVolumeFunnelOriginal(self, _cmd, increase);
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
        SCVolumeHookInstall(actionsClass, @selector(volumeIncreasePressDownWithModifiers:),
                            (IMP)SCVolumeButtonPressed);
        SCVolumeHookInstall(actionsClass, @selector(volumeDecreasePressDownWithModifiers:),
                            (IMP)SCVolumeButtonPressed);
        @try {
            SEL funnel = @selector(_handleVolumeButtonUpForIncrease:);
            Method funnelMethod = class_getInstanceMethod(actionsClass, funnel);
            BOOL releaseTracked = NO;
            if (funnelMethod) {
                SCVolumeFunnelOriginal =
                    (void (*)(id, SEL, BOOL))method_getImplementation(funnelMethod);
                method_setImplementation(funnelMethod, (IMP)SCVolumeButtonUpFunnel);
                releaseTracked = YES;
            } else {
                BOOL up = SCVolumeHookInstall(actionsClass,
                                              @selector(volumeIncreasePressUpWithModifiers:),
                                              (IMP)SCVolumeButtonReleased);
                BOOL down = SCVolumeHookInstall(actionsClass,
                                                @selector(volumeDecreasePressUpWithModifiers:),
                                                (IMP)SCVolumeButtonReleased);
                releaseTracked = up && down;
            }
            [SCEngineGestureHandler sc_engine_sharedHandler].pressUpTrackingAvailable = releaseTracked;
        } @catch (NSException *exception) {
        }
    }

    for (NSString *className in @[@"SBVolumeControl", @"VolumeControl"]) {
        Class cls = NSClassFromString(className);
        if (!cls) {
            continue;
        }
        SCVolumeHookInstall(cls, @selector(increaseVolumePressed), (IMP)SCVolumeButtonPressed);
        SCVolumeHookInstall(cls, @selector(decreaseVolumePressed), (IMP)SCVolumeButtonPressed);
    }

    Class springBoardClass = NSClassFromString(@"SpringBoard");
    if (springBoardClass) {
        for (NSString *selectorName in @[@"handleVolumeDown:", @"handleVolumeUp:",
                                         @"volumeDownButtonDown:", @"volumeDownButtonPressed:",
                                         @"volumeUpButtonDown:", @"volumeUpButtonPressed:"]) {
            SCVolumeHookInstall(springBoardClass, NSSelectorFromString(selectorName),
                                (IMP)SCVolumeButtonPressed);
        }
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
        SCScheduleDiagnostics(@"prefs-changed");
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

        if (!isSpringBoard) {
            // 通知提示音可能在通知守护进程里播（不在 SpringBoard 进程内），
            // 这类进程只装最轻的播放器拦截，不碰相机、音量键、指示器等任何逻辑
            NSString *processName = SCEngineProcessName();
            if ([processName isEqualToString:@"usernotificationsd"] ||
                [processName isEqualToString:@"bulletinboard"]) {
                @try {
                    SCInstallShutterMuteHook();
                    SCInstallAlertPlayerHook();
                    SCDiagNote(@"alertGate", @"通知守护进程提示音拦截已接管");
                } @catch (NSException *exception) {
                }
            }
            return;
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

        // 锁屏事件：com.apple.springboard.lockcomplete（另留 lockstate 兼容）
        @try {
            CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
            for (NSString *note in @[@"com.apple.springboard.lockcomplete",
                                     @"com.apple.springboard.lockstate"]) {
                CFNotificationCenterAddObserver(darwin,
                                                NULL,
                                                SCLockStateChanged,
                                                (__bridge CFStringRef)note,
                                                NULL,
                                                CFNotificationSuspensionBehaviorDeliverImmediately);
            }
        } @catch (NSException *exception) {
        }

        @try {
            // 清掉旧版本留下的日志文件，之后不再生成
            NSArray<NSString *> *legacy = @[@"/var/mobile/Library/SneakyCam.log",
                                             @"/var/mobile/Library/SneakyCam.diag.plist",
                                             @"/var/mobile/Library/SneakyCam.support.log",
                                             @"/var/tmp/SneakyCam.support.log",
                                             @"/var/tmp/SneakyCam.springboard.log"];
            for (NSString *path in legacy) {
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            }
        } @catch (NSException *exception) {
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
            SCMigrateTriggerPreferences();
            SCInstallVolumeHooks();
            SCInstallURLHook();
        } @catch (NSException *exception) {
        }

        @try {
            [[SCCameraAuth class] sc_auth_install];
        } @catch (NSException *exception) {
        }

        @try {
            [[SCEngineIndicatorHook sc_engine_shared] sc_engine_install];
        } @catch (NSException *exception) {
        }

        @try {
            [[SCStatusDot sc_dot_shared] sc_dot_install];
        } @catch (NSException *exception) {
        }

        @try {
            SCInstallShutterMuteHook();
        } @catch (NSException *exception) {
        }

        @try {
            SCInstallAlertPlayerHook();
        } @catch (NSException *exception) {
        }

        @try {
            // 上次录像异常退出可能把响铃音量留在 0
            [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_restoreRingerIfInterrupted];
        } @catch (NSException *exception) {
        }

        @try {
            SCFlashlightRecordingApplies = YES;
            if (SCInstallFlashlightHooks()) {
                SCDiagNote(@"torchHook", @"控制中心手电筒已接管");
            }
        } @catch (NSException *exception) {
        }

        SCDiagInstalled = YES;
        SCScheduleDiagnostics(@"install");
    }
}

#pragma mark - 构造

__attribute__((constructor))
static void SCInstallConstructor(void) {
    @autoreleasepool {
        // 一加载就先落一份诊断，能区分「dylib 没加载」和「加载了但初始化失败」
        SCScheduleDiagnostics(@"ctor");
        int64_t delay = SCIsSpringBoardProcess() ? 8000000000LL : 1000000000LL;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       ^{
                           [SCEngineController sc_engine_install];
                       });
    }
}
