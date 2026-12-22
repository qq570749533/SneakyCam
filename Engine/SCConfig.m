#import "SCConfig.h"
#import <CoreFoundation/CoreFoundation.h>

@interface SCEngineConfig ()
@property (copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
- (void)sc_engine_reload;
@end

static void SCEngineConfigPreferencesChanged(CFNotificationCenterRef center,
                                                  void *observer,
                                                  CFStringRef name,
                                                  const void *object,
                                                  CFDictionaryRef userInfo) {
    SCEngineConfig *config = (__bridge SCEngineConfig *)observer;
    // 同步重载：开关一变，紧接着的音量键/通知就要用上新值，异步会读到旧快照
    @synchronized (config) {
        [config sc_engine_reload];
    }
}

@implementation SCEngineConfig

+ (instancetype)sc_engine_shared {
    static SCEngineConfig *sharedConfig;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedConfig = [[self alloc] init];
    });
    return sharedConfig;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.spark.SneakyCam.preferences", NULL);
        [self sc_engine_reload];
        for (NSString *note in @[@"com.spark.SneakyCam.preferences-changed",
                                 @"com.spark.SneakyCam",
                                 @"com.spark.SneakyCam.enabledchanged"]) {
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self,
                                            SCEngineConfigPreferencesChanged,
                                            (__bridge CFStringRef)note,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        dispatch_async(_reloadQueue, ^{
            [self sc_engine_reload];
        });
    }
    return self;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

- (void)sc_engine_reload {
    self.snapshot = SCEngineLoadPreferences();
}

- (id)sc_engine_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    id value = self.snapshot[key];
    return value ?: defaultValue;
}

- (NSInteger)sc_engine_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue {
    id value = [self sc_engine_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) {
        return [value integerValue];
    }
    return defaultValue;
}

- (BOOL)sc_engine_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue {
    id value = [self sc_engine_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) {
        return [value boolValue];
    }
    return defaultValue;
}

- (double)sc_engine_doubleForKey:(NSString *)key defaultValue:(double)defaultValue {
    id value = [self sc_engine_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) {
        return [value doubleValue];
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *trimmed = [value stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0) {
            double number = [trimmed doubleValue];
            if (number > 0) {
                return number;
            }
        }
    }
    return defaultValue;
}

- (NSString *)sc_engine_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue {
    id value = [self sc_engine_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSString class]] && [value length] > 0) {
        return value;
    }
    return defaultValue;
}

- (BOOL)sc_engine_isEnabled {
    id value = [self sc_engine_valueForKey:@"enabled" defaultValue:@NO];
    if ([value isKindOfClass:[NSNumber class]]) {
        return [value boolValue];
    }
    return NO;
}

@end
