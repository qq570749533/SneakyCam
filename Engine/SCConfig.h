#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import "../SCPaths.h"

NS_ASSUME_NONNULL_BEGIN

@interface SCEngineConfig : NSObject

+ (instancetype)sc_engine_shared;

- (nullable id)sc_engine_valueForKey:(NSString *)key defaultValue:(nullable id)defaultValue;
- (NSInteger)sc_engine_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue;
- (BOOL)sc_engine_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue;
- (double)sc_engine_doubleForKey:(NSString *)key defaultValue:(double)defaultValue;
- (nullable NSString *)sc_engine_stringForKey:(NSString *)key defaultValue:(nullable NSString *)defaultValue;
- (BOOL)sc_engine_isEnabled;
// 立即重建偏好快照（改完偏好想马上生效时调用）
- (void)sc_engine_reload;

@end

// 把 SneakyCam 的偏好键翻译成引擎内部键。UI 永远写 SneakyCam 那套键，
// 引擎只认这一份快照，两套命名不必再各自维护。
static inline NSDictionary *SCEngineLoadPreferences(void) {
    NSDictionary *prefs = SCReadPreferences() ?: @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];

    #define SC_PREF(key, def) ({ id _v = prefs[key]; _v ?: (def); })
    #define SC_BOOL(key, def) ([prefs[key] isKindOfClass:[NSNumber class]] ? [prefs[key] boolValue] : (def))

    out[@"enabled"] = @(SC_BOOL(@"Enabled", NO));
    out[@"photoEnabled"] = @(SC_BOOL(@"PhotoEnabled", YES));
    out[@"recordVideo"] = @(SC_BOOL(@"VideoEnabled", YES));
    out[@"recordAudio"] = @YES;
    out[@"photoSilent"] = @(SC_BOOL(@"PhotoSilent", YES));
    out[@"videoStabilization"] = @(SC_BOOL(@"VideoStabilizationEnabled", NO));
    out[@"keepLockScreenRecording"] = @(SC_BOOL(@"LockScreenKeepRecording", YES));
    // 系统自带传感器绿点：由「状态栏指示」控制，去掉这条就是完全隐身
    out[@"showPrivacyIndicator"] = @(SC_BOOL(@"StatusBarIndicators", YES));
    out[@"disableIfPlayback"] = @(SC_BOOL(@"DisableIfPlayback", NO));

    // 存相册还是存 Camera 文件夹：UI 用 SaveToRoot，引擎用 saveToPhotos，语义相反
    out[@"saveToPhotos"] = @(!SC_BOOL(@"SaveToRoot", NO));
    out[@"saveFolder"] = @"/var/mobile/Media/Camera";

    // 画质：UI 存 AVCaptureSessionPreset 字符串，引擎用 0/1/2/3 序号
    id quality = prefs[@"VideoQuality"];
    NSInteger qualityIndex = 0;
    if ([quality isKindOfClass:[NSNumber class]]) {
        qualityIndex = [quality integerValue];
    } else if ([quality isKindOfClass:[NSString class]]) {
        NSString *q = quality;
        if ([q containsString:@"3840x2160"]) qualityIndex = 3;
        else if ([q containsString:@"1280x720"]) qualityIndex = 1;
        else if ([q containsString:@"352x288"] || [q containsString:@"640x480"]) qualityIndex = 2;
    }
    out[@"videoQuality"] = @(qualityIndex);

    NSInteger fps = [prefs[@"FrameRate"] isKindOfClass:[NSNumber class]] ? [prefs[@"FrameRate"] integerValue] : 60;
    if (fps <= 0) fps = 60;
    out[@"videoFPS"] = @(fps);

    id camera = prefs[@"CameraDevice"];
    BOOL front = [camera isKindOfClass:[NSString class]] && [(NSString *)camera containsString:@"Front"];
    out[@"cameraPosition"] = @(front ? 1 : 0);
    out[@"ultraWide"] = @(SC_BOOL(@"UltraWide", NO));

    out[@"hapticEnabled"] = @(SC_BOOL(@"HapticFeedback", YES));
    out[@"hapticStrength"] = SC_PREF(@"HapticStrength", @2);
    out[@"videoStartHapticCount"] = SC_PREF(@"VideoStartHapticCount", @2);
    out[@"videoStopHapticCount"] = SC_PREF(@"VideoStopHapticCount", @1);
    out[@"longPressDuration"] = SC_PREF(@"LongPressDuration", @0.5);

    // 音量键：UI 是「加/减 短按」+「加/减 长按」四个动作，引擎是三条 trigger，
    // 这里按顺序展开，后写的覆盖先写的（同一手势只能挂一个动作）。
    NSMutableDictionary *triggers = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                     @"none", @"videoTrigger",
                                     @"none", @"photoTrigger",
                                     @"none", @"cameraSwitchTrigger", nil];
    // 「使用音量键」总闸关掉时，四个槽位一律不挂动作
    BOOL useVolumeButtons = SC_BOOL(@"UseVolumeButtons", YES);
    NSArray<NSArray<NSString *> *> *slots = useVolumeButtons ? @[
        @[SC_PREF(@"VolumeUpAction", @"video"), @"double-up"],
        @[SC_PREF(@"VolumeDownAction", @"photo"), @"double-down"],
        @[SC_PREF(@"VolumeUpLongAction", @"switch"), @"long-up"],
        @[SC_PREF(@"VolumeDownLongAction", @"off"), @"long-down"],
    ] : @[];
    for (NSArray<NSString *> *slot in slots) {
        NSString *action = slot[0];
        NSString *triggerName = slot[1];
        if (![action isKindOfClass:[NSString class]]) continue;
        if ([action isEqualToString:@"video"]) triggers[@"videoTrigger"] = triggerName;
        else if ([action isEqualToString:@"photo"]) triggers[@"photoTrigger"] = triggerName;
        else if ([action isEqualToString:@"switch"]) triggers[@"cameraSwitchTrigger"] = triggerName;
    }
    [out addEntriesFromDictionary:triggers];

    #undef SC_PREF
    #undef SC_BOOL
    return out;
}

NS_ASSUME_NONNULL_END
