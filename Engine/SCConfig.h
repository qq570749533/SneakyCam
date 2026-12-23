#import <Foundation/Foundation.h>

// 与 control 的 Version 保持一致，供设置页诊断显示
#define SC_PLUGIN_VERSION @"2.2.92"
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
    // 数字档位：PSListItemsController 可能把值存成字符串，统一双兼容
    #define SC_NUM(key, def) ({ id _v = prefs[key]; NSNumber *_n = nil; \
        if ([_v isKindOfClass:[NSNumber class]]) _n = _v; \
        else if ([_v isKindOfClass:[NSString class]]) { \
            NSString *_s = (NSString *)_v; \
            if (_s.length > 0) _n = @([_s doubleValue]); \
        } \
        _n ?: (def); })

    out[@"enabled"] = @(SC_BOOL(@"Enabled", NO));
    out[@"photoEnabled"] = @(SC_BOOL(@"PhotoEnabled", YES));
    out[@"recordVideo"] = @(SC_BOOL(@"VideoEnabled", YES));
    out[@"recordAudio"] = @YES;
    out[@"photoSilent"] = @(SC_BOOL(@"PhotoSilent", YES));
    out[@"photoDuringVideo"] = @(SC_BOOL(@"PhotoDuringVideo", NO));
    // 录像中是否允许系统提示音/铃声（微信、短信等），默认允许
    out[@"allowRecordSounds"] = @(SC_BOOL(@"AllowSoundsDuringRecording", YES));
    out[@"torchDuringVideo"] = @(SC_BOOL(@"TorchDuringVideo", NO));
    out[@"videoStabilization"] = @(SC_BOOL(@"VideoStabilizationEnabled", NO));
    out[@"keepLockScreenRecording"] = @(SC_BOOL(@"LockScreenKeepRecording", YES));
    // 系统自带传感器绿点：由「状态栏指示」控制，去掉这条就是完全隐身
    out[@"showPrivacyIndicator"] = @(SC_BOOL(@"StatusBarIndicators", YES));
    // 自绘录制点的位置（0~1 归一化），设置页两条滑条
    out[@"StatusBarIndicatorOffsetX"] = SC_NUM(@"StatusBarIndicatorOffsetX", @0.5);
    out[@"StatusBarIndicatorOffsetY"] = SC_NUM(@"StatusBarIndicatorOffsetY", @0.05);
    // 自绘录制点颜色：green/red/orange/yellow/blue/cyan/purple/pink/white
    {
        id dotColor = SC_PREF(@"IndicatorColor", @"green");
        out[@"indicatorColor"] = [dotColor isKindOfClass:[NSString class]] && [dotColor length] > 0
                                     ? dotColor
                                     : @"green";
    }
    out[@"disableIfPlayback"] = @(SC_BOOL(@"DisableIfPlayback", NO));
    // 录制指示点：SCStatusDot 从快照里读这个键，漏了就会被当成永远关闭
    out[@"RecordingIndicator"] = @(SC_BOOL(@"RecordingIndicator", NO));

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

    // 设置页把帧率存成字符串（"30"/"60"/"120"/"240"），老代码只认数字，导致一律回落成 60
    id frameRate = prefs[@"FrameRate"];
    NSInteger fps = 0;
    if ([frameRate isKindOfClass:[NSNumber class]]) {
        fps = [frameRate integerValue];
    } else if ([frameRate isKindOfClass:[NSString class]]) {
        fps = [(NSString *)frameRate integerValue];
    }
    if (fps <= 0) fps = 60;
    out[@"videoFPS"] = @(fps);

    id camera = prefs[@"CameraDevice"];
    BOOL front = [camera isKindOfClass:[NSString class]] && [(NSString *)camera containsString:@"Front"];
    out[@"cameraPosition"] = @(front ? 1 : 0);
    out[@"ultraWide"] = @(SC_BOOL(@"UltraWide", NO));

    out[@"hapticEnabled"] = @(SC_BOOL(@"HapticFeedback", YES));
    out[@"hapticStrength"] = SC_NUM(@"HapticStrength", @2);
    out[@"videoStartHapticCount"] = SC_NUM(@"VideoStartHapticCount", @2);
    out[@"videoStopHapticCount"] = SC_NUM(@"VideoStopHapticCount", @1);
    out[@"longPressDuration"] = SC_NUM(@"LongPressDuration", @0.5);

    // 音量键：新 UI 是「动作 → 触发器」（拍照/录像/切镜头 各挂一个手势），
    // 老版本是「触发器 → 动作」四个槽位，这里对新键做兼容回退。
    #define SC_TRIGGER_OK(v) ([v isKindOfClass:[NSString class]] && \
        ([(NSString *)v isEqualToString:@"none"] || [(NSString *)v isEqualToString:@"long-up"] || \
         [(NSString *)v isEqualToString:@"long-down"] || [(NSString *)v isEqualToString:@"double-up"] || \
         [(NSString *)v isEqualToString:@"double-down"]))

    BOOL useVolumeButtons = SC_BOOL(@"UseVolumeButtons", YES);
    NSMutableDictionary *triggers = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                     @"none", @"videoTrigger",
                                     @"none", @"photoTrigger",
                                     @"none", @"cameraSwitchTrigger", nil];
    if (useVolumeButtons) {
        id photoNew = prefs[@"PhotoTrigger"];
        id videoNew = prefs[@"VideoTrigger"];
        id switchNew = prefs[@"CameraSwitchTrigger"];
        if (SC_TRIGGER_OK(photoNew) || SC_TRIGGER_OK(videoNew) || SC_TRIGGER_OK(switchNew)) {
            triggers[@"photoTrigger"] = SC_TRIGGER_OK(photoNew) ? photoNew : @"none";
            triggers[@"videoTrigger"] = SC_TRIGGER_OK(videoNew) ? videoNew : @"none";
            triggers[@"cameraSwitchTrigger"] = SC_TRIGGER_OK(switchNew) ? switchNew : @"none";
        } else {
            // 老键回退：加/减 短按与长按各挂一个动作，同一手势只能挂一个
            NSArray<NSArray<NSString *> *> *slots = @[
                @[SC_PREF(@"VolumeUpAction", @"photo"), @"double-up"],
                @[SC_PREF(@"VolumeDownAction", @"video"), @"double-down"],
                @[SC_PREF(@"VolumeUpLongAction", @"switch"), @"long-up"],
                @[SC_PREF(@"VolumeDownLongAction", @"off"), @"long-down"],
            ];
            for (NSArray<NSString *> *slot in slots) {
                NSString *action = slot[0];
                NSString *triggerName = slot[1];
                if (![action isKindOfClass:[NSString class]]) continue;
                if ([action isEqualToString:@"video"]) triggers[@"videoTrigger"] = triggerName;
                else if ([action isEqualToString:@"photo"]) triggers[@"photoTrigger"] = triggerName;
                else if ([action isEqualToString:@"switch"]) triggers[@"cameraSwitchTrigger"] = triggerName;
            }
        }
    }
    #undef SC_TRIGGER_OK
    [out addEntriesFromDictionary:triggers];

    #undef SC_NUM
    #undef SC_PREF
    #undef SC_BOOL
    return out;
}

NS_ASSUME_NONNULL_END
