#import "SCGestureHandler.h"

extern void SCDiagNote(NSString *key, NSString *value);
#import "SCConfig.h"
#import "SCKeyState.h"
#import "SCRecorder.h"
#import <CoreFoundation/CoreFoundation.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>

static double SCEngineNow(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&timebase);
    });
    return (double)mach_absolute_time() * timebase.numer / timebase.denom / 1000000000.0;
}

@interface SCEngineGestureHandler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) SCEngineKeyState *up;
@property (nonatomic, strong) SCEngineKeyState *down;
@property (nonatomic, strong) id upActions;
@property (nonatomic, strong) id downActions;

@property (nonatomic, assign) double upTrackedDownAt;
@property (nonatomic, assign) double downTrackedDownAt;

- (NSString *)sc_engine_videoTrigger;
- (NSString *)sc_engine_cameraSwitchTrigger;
- (NSString *)sc_engine_photoTrigger;
- (double)sc_engine_longPressDuration;
- (double)sc_engine_effectiveLongThresholdWithDoubleActive:(BOOL)doubleActive;
- (void)sc_engine_fireSwitchCamera;
- (void)sc_engine_fireVideoToggle;
- (void)sc_engine_firePhoto;
- (void)sc_engine_fireGesture:(NSString *)gesture keyName:(NSString *)keyName;
- (BOOL)sc_engine_actionsProvidesIsDown:(id)actions up:(BOOL)up;
- (void)sc_engine_rememberActions:(id)actions up:(BOOL)up;
- (BOOL)sc_engine_isKeyStillDown:(BOOL)up;
- (void)sc_engine_handlePressUp:(BOOL)up actions:(id)actions;
@end

@implementation SCEngineGestureHandler

+ (instancetype)sc_engine_sharedHandler {
    static SCEngineGestureHandler *sharedHandler;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedHandler = [[self alloc] init];
    });
    return sharedHandler;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.spark.SneakyCam.gesture", NULL);
        _up = [[SCEngineKeyState alloc] init];
        _down = [[SCEngineKeyState alloc] init];
    }
    return self;
}

#pragma mark - Trigger configuration

- (NSString *)sc_engine_videoTrigger {
    SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
    NSString *trigger = [config sc_engine_stringForKey:@"videoTrigger" defaultValue:nil];
    if ([trigger isEqualToString:@"none"] ||
        [trigger isEqualToString:@"long-up"] ||
        [trigger isEqualToString:@"long-down"] ||
        [trigger isEqualToString:@"double-up"] ||
        [trigger isEqualToString:@"double-down"]) {
        return trigger;
    }
    if (trigger.length == 0) {
        NSString *legacyKey = [config sc_engine_stringForKey:@"longVideoKey" defaultValue:nil];
        if ([legacyKey isEqualToString:@"up"]) {
            return @"long-up";
        }
        if ([legacyKey isEqualToString:@"down"]) {
            return @"long-down";
        }
    }
    return @"long-down";
}

- (NSString *)sc_engine_cameraSwitchTrigger {
    SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
    NSString *trigger = [config sc_engine_stringForKey:@"cameraSwitchTrigger" defaultValue:nil];
    if ([trigger isEqualToString:@"none"] ||
        [trigger isEqualToString:@"long-up"] ||
        [trigger isEqualToString:@"long-down"] ||
        [trigger isEqualToString:@"double-up"] ||
        [trigger isEqualToString:@"double-down"]) {
        return trigger;
    }
    if (trigger.length == 0) {
        NSString *legacyKey = [config sc_engine_stringForKey:@"doubleCameraKey" defaultValue:nil];
        if ([legacyKey isEqualToString:@"up"]) {
            return @"double-up";
        }
        if ([legacyKey isEqualToString:@"down"]) {
            return @"double-down";
        }
    }
    return @"double-up";
}

- (NSString *)sc_engine_photoTrigger {
    SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
    NSString *trigger = [config sc_engine_stringForKey:@"photoTrigger" defaultValue:nil];
    if (![trigger isEqualToString:@"none"] &&
        ![trigger isEqualToString:@"long-up"] &&
        ![trigger isEqualToString:@"long-down"] &&
        ![trigger isEqualToString:@"double-up"] &&
        ![trigger isEqualToString:@"double-down"]) {
        trigger = @"long-up";
    }
    return trigger;
}

- (double)sc_engine_longPressDuration {
    return [[SCEngineConfig sc_engine_shared]
        sc_engine_doubleForKey:@"longPressDuration" defaultValue:0.5];
}

- (double)sc_engine_effectiveLongThresholdWithDoubleActive:(BOOL)doubleActive {
    double duration = [self sc_engine_longPressDuration];
    if (doubleActive && duration < 0.73) {
        return 0.73;
    }
    return duration;
}

#pragma mark - Firing actions

- (void)sc_engine_fireSwitchCamera {
    if (![[SCEngineConfig sc_engine_shared] sc_engine_isEnabled]) {
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.SneakyCam.ensure-hook"),
                                         NULL, NULL, true);
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_switchCamera];
}

- (void)sc_engine_fireVideoToggle {
    if (![[SCEngineConfig sc_engine_shared] sc_engine_isEnabled]) {
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.SneakyCam.ensure-hook"),
                                         NULL, NULL, true);
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_toggleVideo];
}

- (void)sc_engine_firePhoto {
    if (![[SCEngineConfig sc_engine_shared] sc_engine_isEnabled]) {
        SCDiagNote(@"skip", @"photo:引擎 enabled 读到关");
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.SneakyCam.ensure-hook"),
                                         NULL, NULL, true);
    [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_capturePhoto];
}

- (void)sc_engine_fireGesture:(NSString *)gesture keyName:(NSString *)keyName {
    NSString *trigger = [NSString stringWithFormat:@"%@-%@", gesture, keyName];
    SCDiagNote(@"gesture", trigger);
    if ([[self sc_engine_videoTrigger] isEqualToString:@"none"] ||
        [[self sc_engine_cameraSwitchTrigger] isEqualToString:@"none"] ||
        [[self sc_engine_photoTrigger] isEqualToString:@"none"]) {
    }
    if ([[self sc_engine_cameraSwitchTrigger] isEqualToString:trigger]) {
        [self sc_engine_fireSwitchCamera];
    }
    if ([[self sc_engine_videoTrigger] isEqualToString:trigger]) {
        [self sc_engine_fireVideoToggle];
    }
    if ([[self sc_engine_photoTrigger] isEqualToString:trigger]) {
        [self sc_engine_firePhoto];
    }
}

#pragma mark - Volume button state

- (void)sc_engine_pressVolumeUpWithActions:(id)actions {
    [self sc_engine_handlePressUp:YES actions:actions];
}

- (void)sc_engine_pressVolumeDownWithActions:(id)actions {
    [self sc_engine_handlePressUp:NO actions:actions];
}

- (BOOL)sc_engine_actionsProvidesIsDown:(id)actions up:(BOOL)up {
    if (!actions) {
        return NO;
    }
    const char *ivarName = up ? "_volumeIncreaseIsDown" : "_volumeDecreaseIsDown";
    Class cls = object_getClass(actions);
    while (cls) {
        if (class_getInstanceVariable(cls, ivarName)) {
            return YES;
        }
        cls = class_getSuperclass(cls);
    }
    return NO;
}

- (void)sc_engine_rememberActions:(id)actions up:(BOOL)up {
    if (!actions) {
        return;
    }
    BOOL providesIsDown = [self sc_engine_actionsProvidesIsDown:actions up:up];
    if (up) {
        if (providesIsDown || !self.upActions) {
            self.upActions = actions;
        }
    } else {
        if (providesIsDown || !self.downActions) {
            self.downActions = actions;
        }
    }
}

- (BOOL)sc_engine_isKeyStillDownOriginal:(BOOL)up {
    id actions = up ? self.upActions : self.downActions;
    if (!actions) {
        return YES;
    }
    const char *ivarName = up ? "_volumeIncreaseIsDown" : "_volumeDecreaseIsDown";
    Class cls = object_getClass(actions);
    while (cls) {
        Ivar ivar = class_getInstanceVariable(cls, ivarName);
        if (ivar) {
            return *(BOOL *)((uint8_t *)(__bridge void *)actions + ivar_getOffset(ivar)) != NO;
        }
        cls = class_getSuperclass(cls);
    }
    NSString *key = up ? @"volumeIncreaseIsDown" : @"volumeDecreaseIsDown";
    @try {
        id value = [actions valueForKey:key];
        if ([value isKindOfClass:[NSNumber class]]) {
            return [value boolValue];
        }
    } @catch (NSException *exception) {
    }
    return YES;
}

- (BOOL)sc_engine_isKeyStillDown:(BOOL)up {
    BOOL original = [self sc_engine_isKeyStillDownOriginal:up];
    if (original) {
        return YES;
    }
    @try {
        if (!self.pressUpTrackingAvailable) {
            return NO;
        }
        double trackedAt = up ? self.upTrackedDownAt : self.downTrackedDownAt;
        SCEngineKeyState *state = up ? self.up : self.down;
        BOOL tracked = trackedAt > 0 && state.lastPress > 0 &&
                       trackedAt >= state.lastPress - 0.05;
        return tracked;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)sc_engine_releaseVolumeUp {
    dispatch_async(self.queue, ^{
        self.upTrackedDownAt = 0;
    });
}

- (void)sc_engine_releaseVolumeDown {
    dispatch_async(self.queue, ^{
        self.downTrackedDownAt = 0;
    });
}

#pragma mark - Press handling

- (void)sc_engine_handlePressUp:(BOOL)up actions:(id)actions {
    dispatch_async(self.queue, ^{
        [self sc_engine_rememberActions:actions up:up];
        SCEngineKeyState *state = up ? self.up : self.down;
        double now = SCEngineNow();
        if (now - state.lastDownEvent < 0.15) {
            return;
        }
        if (state.lastLongFire > 0 && now - state.lastLongFire < 0.25) {
            return;
        }
        state.lastDownEvent = now;
        if (up) { self.upTrackedDownAt = now; } else { self.downTrackedDownAt = now; }

        NSString *keyName = up ? @"up" : @"down";
        NSString *doubleTrigger = [@"double-" stringByAppendingString:keyName];
        NSString *longTrigger = [@"long-" stringByAppendingString:keyName];
        NSString *videoTrigger = [self sc_engine_videoTrigger];
        NSString *switchTrigger = [self sc_engine_cameraSwitchTrigger];
        NSString *photoTrigger = [self sc_engine_photoTrigger];
        BOOL doubleActive = [videoTrigger isEqualToString:doubleTrigger] ||
                            [switchTrigger isEqualToString:doubleTrigger] ||
                            [photoTrigger isEqualToString:doubleTrigger];
        BOOL longActive = [videoTrigger isEqualToString:longTrigger] ||
                          [switchTrigger isEqualToString:longTrigger] ||
                          [photoTrigger isEqualToString:longTrigger];

        if (doubleActive) {
            double interval = now - state.lastPress;
            if (state.lastPress > 0 && interval >= 0.055 && interval <= 0.65) {
                [state resetSequence];
                [self sc_engine_fireGesture:@"double" keyName:keyName];
                return;
            }
            if (interval < 0.055) {
                return;
            }
        }

        [state cancelLong];
        state.lastPress = now;
        if (longActive) {
            double threshold = [self sc_engine_effectiveLongThresholdWithDoubleActive:doubleActive];
            __weak typeof(self) weakSelf = self;
            dispatch_block_t longBlock = dispatch_block_create(0, ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || state.lastPress == 0) {
                    return;
                }
                BOOL stillDown = [strongSelf sc_engine_isKeyStillDown:up];
                state.lastPress = 0;
                if (stillDown) {
                    state.lastLongFire = SCEngineNow();
                    [strongSelf sc_engine_fireGesture:@"long" keyName:keyName];
                }
                [state cancelLong];
            });
            state.longBlock = longBlock;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(threshold * 1000000000.0)),
                           self.queue, longBlock);
        }
    });
}

@end
