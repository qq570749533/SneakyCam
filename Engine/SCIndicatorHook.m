#import "SCIndicatorHook.h"
#import "SCConfig.h"
#import "SCRecorder.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#include <stdlib.h>

static BOOL SCEngineShouldHideIndicator(void) {
    @try {
        SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
        if ([config sc_engine_boolForKey:@"showPrivacyIndicator" defaultValue:NO]) {
            return NO;
        }
        return [[SCEngineRecorder sc_engine_sharedRecorder]
                sc_engine_isVideoRecording];
    } @catch (NSException *exception) {
        return NO;
    }
}

static __weak id SCEngineRecordingIndicatorManager;

static void SCEngineHideIndicatorViewController(Ivar ivar, id manager) {
    if (!ivar) {
        return;
    }
    id viewController = object_getIvar(manager, ivar);
    if (viewController) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(
            viewController, @selector(updateIndicatorVisibility:), NO);
    }
}

typedef void (*SCEngineIndicatorVisibleIMP)(id self, SEL _cmd, BOOL visible);
typedef void (*SCEngineIndicatorVisibleAtLocationIMP)(id self, SEL _cmd, BOOL visible, NSUInteger location);
typedef id (*SCEngineSensorActivityIMP)(id self, SEL _cmd);

static SCEngineIndicatorVisibleAtLocationIMP SCEngineOriginalSetIndicatorVisibleAtLocation;
static SCEngineIndicatorVisibleIMP SCEngineOriginalSetIndicatorVisible;
static SCEngineIndicatorVisibleIMP SCEngineOriginalSetIndicatorVisibleAtStatusBarLocation;
static SCEngineIndicatorVisibleIMP SCEngineOriginalUpdateIndicatorVisibility;
static SCEngineIndicatorVisibleIMP SCEngineOriginalUpdateIndicatorVisibilityWithFastFadeAnimation;
static SCEngineIndicatorVisibleIMP SCEngineOriginalUpdateIndicatorVisibilityWithSpringAnimation;
static SCEngineSensorActivityIMP SCEngineOriginalCCUIActiveSensorActivityData;
static SCEngineSensorActivityIMP SCEngineOriginalCCUIMostRecentSensorActivityData;
static SCEngineSensorActivityIMP SCEngineOriginalSBActiveAndRecentSensorActivityAttributions;
static SCEngineSensorActivityIMP SCEngineOriginalSBActiveCameraAndMicrophoneActivityAttributions;
static SCEngineSensorActivityIMP SCEngineOriginalSBActiveSensorActivityAttributions;
static SCEngineSensorActivityIMP SCEngineOriginalSBMostRecentCameraAndMicrophoneSensorActivityAttribution;
static SCEngineSensorActivityIMP SCEngineOriginalSBRecentSensorActivityAttributions;
static SCEngineSensorActivityIMP SCEngineOriginalSBRecentCameraAndMicrophoneActivityAttributions;

#pragma mark - SBRecordingIndicatorManager replacements

static void SCEngineSetIndicatorVisibleAtLocation(id self, SEL _cmd, BOOL visible, NSUInteger location) {
    SCEngineRecordingIndicatorManager = self;
    SCEngineOriginalSetIndicatorVisibleAtLocation(
        self, _cmd, visible & !SCEngineShouldHideIndicator(), location);
}

static void SCEngineSetIndicatorVisible(id self, SEL _cmd, BOOL visible) {
    SCEngineRecordingIndicatorManager = self;
    SCEngineOriginalSetIndicatorVisible(
        self, _cmd, visible & !SCEngineShouldHideIndicator());
}

static void SCEngineSetIndicatorVisibleAtStatusBarLocation(id self, SEL _cmd, BOOL visible) {
    SCEngineRecordingIndicatorManager = self;
    SCEngineOriginalSetIndicatorVisibleAtStatusBarLocation(
        self, _cmd, visible & !SCEngineShouldHideIndicator());
}

#pragma mark - SBRecordingIndicatorViewController replacements

static void SCEngineUpdateIndicatorVisibility(id self, SEL _cmd, BOOL visible) {
    SCEngineOriginalUpdateIndicatorVisibility(
        self, _cmd, visible & !SCEngineShouldHideIndicator());
}

static void SCEngineUpdateIndicatorVisibilityWithFastFadeAnimation(id self, SEL _cmd, BOOL visible) {
    SCEngineOriginalUpdateIndicatorVisibilityWithFastFadeAnimation(
        self, _cmd, visible & !SCEngineShouldHideIndicator());
}

static void SCEngineUpdateIndicatorVisibilityWithSpringAnimation(id self, SEL _cmd, BOOL visible) {
    SCEngineOriginalUpdateIndicatorVisibilityWithSpringAnimation(
        self, _cmd, visible & !SCEngineShouldHideIndicator());
}

#pragma mark - Sensor activity replacements

static id SCEngineCCUIActiveSensorActivityData(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalCCUIActiveSensorActivityData(self, _cmd);
}

static id SCEngineCCUIMostRecentSensorActivityData(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return nil;
    }
    return SCEngineOriginalCCUIMostRecentSensorActivityData(self, _cmd);
}

static id SCEngineSBActiveAndRecentSensorActivityAttributions(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalSBActiveAndRecentSensorActivityAttributions(self, _cmd);
}

static id SCEngineSBActiveCameraAndMicrophoneActivityAttributions(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalSBActiveCameraAndMicrophoneActivityAttributions(self, _cmd);
}

static id SCEngineSBActiveSensorActivityAttributions(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalSBActiveSensorActivityAttributions(self, _cmd);
}

static id SCEngineSBMostRecentCameraAndMicrophoneSensorActivityAttribution(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return nil;
    }
    return SCEngineOriginalSBMostRecentCameraAndMicrophoneSensorActivityAttribution(self, _cmd);
}

static id SCEngineSBRecentSensorActivityAttributions(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalSBRecentSensorActivityAttributions(self, _cmd);
}

static id SCEngineSBRecentCameraAndMicrophoneActivityAttributions(id self, SEL _cmd) {
    if (SCEngineShouldHideIndicator()) {
        return [NSSet set];
    }
    return SCEngineOriginalSBRecentCameraAndMicrophoneActivityAttributions(self, _cmd);
}

#pragma mark - Hook installation

static void SCEngineInstallIndicatorHook(Class cls, SEL selector, IMP replacement,
                                             IMP *original) {
    if (!cls || !selector || !replacement || !original) {
        return;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        return;
    }
    IMP current = method_getImplementation(method);
    if (current == replacement) {
        return;
    }
    *original = method_setImplementation(method, replacement);
}

static NSString *SCEngineIndicatorProcessName(void) {
    const char *progname = getprogname();
    if (!progname || progname[0] == '\0') {
        NSString *processName = [NSProcessInfo processInfo].processName;
        return processName.length > 0 ? processName : @"unknown";
    }
    return [NSString stringWithUTF8String:progname];
}

@interface SCEngineIndicatorHook ()
@property (nonatomic, assign) BOOL sc_engine_kvoInstalled;
- (void)sc_engine_installKVO;
@end

@implementation SCEngineIndicatorHook

+ (instancetype)sc_engine_shared {
    static SCEngineIndicatorHook *sharedHook;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedHook = [[self alloc] init];
    });
    return sharedHook;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (![keyPath isEqualToString:@"sc_engine_isVideoRecording"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if ([change[NSKeyValueChangeNewKey] boolValue]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!SCEngineShouldHideIndicator()) {
                return;
            }
            id manager = SCEngineRecordingIndicatorManager;
            if (!manager) {
                return;
            }
            Class managerClass = object_getClass(manager);
            SCEngineHideIndicatorViewController(
                class_getInstanceVariable(managerClass,
                                          "_recordingIndicatorViewController"),
                manager);
            SCEngineHideIndicatorViewController(
                class_getInstanceVariable(
                    managerClass,
                    "_recordingIndicatorViewControllerSystemAperturePortal"),
                manager);
            SCEngineHideIndicatorViewController(
                class_getInstanceVariable(
                    managerClass,
                    "_recordingIndicatorViewControllerUIKitStatusBarPortal"),
                manager);
        });
    }
}

- (void)sc_engine_installKVO {
    if (self.sc_engine_kvoInstalled) {
        return;
    }
    self.sc_engine_kvoInstalled = YES;
    @try {
        [[SCEngineRecorder sc_engine_sharedRecorder]
            addObserver:self
             forKeyPath:@"sc_engine_isVideoRecording"
                options:NSKeyValueObservingOptionNew
                context:NULL];
    } @catch (NSException *exception) {
    }
}

- (void)sc_engine_install {
    static BOOL started = NO;
    if (started) {
        return;
    }
    started = YES;
    [self sc_engine_installHooksWithAttempt:0];
}

// 有些 SB 类在启动早期还没加载：有限次重试，装齐就停，不做常驻轮询
- (void)sc_engine_installHooksWithAttempt:(NSInteger)attempt {
    NSString *processName = SCEngineIndicatorProcessName();
    BOOL isSpringBoard = [processName isEqualToString:@"SpringBoard"] ||
                         [processName isEqualToString:@"com.apple.springboard"];
    if (!isSpringBoard) {
        if ([processName isEqualToString:@"mediaserverd"] ||
            [processName isEqualToString:@"cameracaptured"]) {
            return;
        }
        if (!NSClassFromString(@"SpringBoard")) {
            return;
        }
    }

    {
        // atLocation 那个参数是整数，不是对象
        Class managerClass = NSClassFromString(@"SBRecordingIndicatorManager");
        SCEngineInstallIndicatorHook(
            managerClass, @selector(_setIndicatorVisible:atLocation:),
            (IMP)SCEngineSetIndicatorVisibleAtLocation,
            (IMP *)&SCEngineOriginalSetIndicatorVisibleAtLocation);
        SCEngineInstallIndicatorHook(
            managerClass, @selector(setIndicatorVisible:),
            (IMP)SCEngineSetIndicatorVisible,
            (IMP *)&SCEngineOriginalSetIndicatorVisible);
        SCEngineInstallIndicatorHook(
            managerClass, @selector(setIndicatorVisibleAtStatusBarLocation:),
            (IMP)SCEngineSetIndicatorVisibleAtStatusBarLocation,
            (IMP *)&SCEngineOriginalSetIndicatorVisibleAtStatusBarLocation);

        Class viewControllerClass = NSClassFromString(@"SBRecordingIndicatorViewController");
        SCEngineInstallIndicatorHook(
            viewControllerClass, @selector(updateIndicatorVisibility:),
            (IMP)SCEngineUpdateIndicatorVisibility,
            (IMP *)&SCEngineOriginalUpdateIndicatorVisibility);
        SCEngineInstallIndicatorHook(
            viewControllerClass, @selector(updateIndicatorVisibilityWithFastFadeAnimation:),
            (IMP)SCEngineUpdateIndicatorVisibilityWithFastFadeAnimation,
            (IMP *)&SCEngineOriginalUpdateIndicatorVisibilityWithFastFadeAnimation);
        SCEngineInstallIndicatorHook(
            viewControllerClass, @selector(_updateIndicatorVisibilityWithSpringAnimation:),
            (IMP)SCEngineUpdateIndicatorVisibilityWithSpringAnimation,
            (IMP *)&SCEngineOriginalUpdateIndicatorVisibilityWithSpringAnimation);

        Class ccuiClass = NSClassFromString(@"CCUISensorActivityDataProvider");
        SCEngineInstallIndicatorHook(
            ccuiClass, @selector(activeSensorActivityData),
            (IMP)SCEngineCCUIActiveSensorActivityData,
            (IMP *)&SCEngineOriginalCCUIActiveSensorActivityData);
        SCEngineInstallIndicatorHook(
            ccuiClass, @selector(mostRecentSensorActivityData),
            (IMP)SCEngineCCUIMostRecentSensorActivityData,
            (IMP *)&SCEngineOriginalCCUIMostRecentSensorActivityData);

        Class sbClass = NSClassFromString(@"SBSensorActivityDataProvider");
        SCEngineInstallIndicatorHook(
            sbClass, @selector(activeAndRecentSensorActivityAttributions),
            (IMP)SCEngineSBActiveAndRecentSensorActivityAttributions,
            (IMP *)&SCEngineOriginalSBActiveAndRecentSensorActivityAttributions);
        SCEngineInstallIndicatorHook(
            sbClass, @selector(activeCameraAndMicrophoneActivityAttributions),
            (IMP)SCEngineSBActiveCameraAndMicrophoneActivityAttributions,
            (IMP *)&SCEngineOriginalSBActiveCameraAndMicrophoneActivityAttributions);
        SCEngineInstallIndicatorHook(
            sbClass, @selector(activeSensorActivityAttributions),
            (IMP)SCEngineSBActiveSensorActivityAttributions,
            (IMP *)&SCEngineOriginalSBActiveSensorActivityAttributions);
        SCEngineInstallIndicatorHook(
            sbClass, @selector(mostRecentCameraAndMicrophoneSensorActivityAttribution),
            (IMP)SCEngineSBMostRecentCameraAndMicrophoneSensorActivityAttribution,
            (IMP *)&SCEngineOriginalSBMostRecentCameraAndMicrophoneSensorActivityAttribution);
        SCEngineInstallIndicatorHook(
            sbClass, @selector(recentSensorActivityAttributions),
            (IMP)SCEngineSBRecentSensorActivityAttributions,
            (IMP *)&SCEngineOriginalSBRecentSensorActivityAttributions);
        SCEngineInstallIndicatorHook(
            sbClass, @selector(_recentCameraAndMicrophoneActivityAttributions),
            (IMP)SCEngineSBRecentCameraAndMicrophoneActivityAttributions,
            (IMP *)&SCEngineOriginalSBRecentCameraAndMicrophoneActivityAttributions);

        [self sc_engine_installKVO];
    }

    BOOL complete = NSClassFromString(@"SBRecordingIndicatorManager") != nil &&
                    NSClassFromString(@"SBRecordingIndicatorViewController") != nil;
    if (!complete && attempt < 5) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           [weakSelf sc_engine_installHooksWithAttempt:attempt + 1];
                       });
    }
}

@end
