#import <Preferences/PSListController.h>
#import "../Engine/SCConfig.h"
#import <Preferences/PSSpecifier.h>
#import "../SCPaths.h"
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <signal.h>
#import <math.h>
#import <errno.h>

// 一页有四十多个 cell，每个都会问一次取值；这里合并成一次读盘，
// 改完设置立刻失效，所以界面上看到的仍是最新值
static NSDictionary *SCPrefsCache;
static NSTimeInterval SCPrefsCacheStamp;

static NSDictionary *SCPrefsCached(void) {
    NSTimeInterval now = CACurrentMediaTime();
    if (SCPrefsCache && SCPrefsCacheStamp > 0 && now - SCPrefsCacheStamp < 0.4) {
        return SCPrefsCache;
    }
    SCPrefsCache = SCReadPreferences() ?: @{};
    SCPrefsCacheStamp = now;
    return SCPrefsCache;
}

static void SCPrefsCacheInvalidate(void) {
    SCPrefsCacheStamp = 0;
}

@interface SCRootListController : PSListController <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
- (void)sc_presentDiagnosticsAlert;

@property (nonatomic, strong) NSTimer *scRecentTimer;
@end

@implementation SCRootListController

- (NSArray *)specifiers { if(!_specifiers)_specifiers=[self loadSpecifiersFromPlistName:@"Root" target:self]; return _specifiers; }

- (id)readPreferenceValue:(PSSpecifier *)s {
    NSString *key = s.properties[@"key"];
    if ([key isEqualToString:@"CompatStatus"] || [key isEqualToString:@"LastActionTime"] ||
        [key isEqualToString:@"LastActionState"]) {
        return [self sc_recentOperationValueForKey:key];
    }
    if ([key isEqualToString:@"StatusBarIndicatorOffsetX"] ||
        [key isEqualToString:@"StatusBarIndicatorOffsetY"]) {
        id raw = SCPrefsCached()[key];
        double value = [raw isKindOfClass:[NSNumber class]]
                           ? [raw doubleValue]
                           : ([key hasSuffix:@"Y"] ? 0.05 : 0.5);
        return @(lround(MAX(0.0, MIN(1.0, value)) * 1000.0));
    }
    id v=SCPrefsCached()[key]; return v ?: s.properties[@"default"];
}

#pragma mark - 最近操作

- (NSDictionary *)sc_diagDictionary {
    return [NSDictionary dictionaryWithContentsOfFile:@"/var/tmp/SneakyCam.diag.plist"];
}

- (NSString *)sc_recentOperationValueForKey:(NSString *)key {
    NSDictionary *diag = [self sc_diagDictionary];
    if ([key isEqualToString:@"CompatStatus"]) {
        if (!diag) {
            return @"等待 SpringBoard 加载";
        }
        return [diag[@"volumeHooks"] boolValue] ? @"正常（音量键已接管）" : @"等待 SpringBoard 加载";
    }
    if ([key isEqualToString:@"LastActionTime"]) {
        id updated = diag[@"updatedAt"];
        if (![updated isKindOfClass:[NSDate class]]) {
            return @"尚无操作";
        }
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss";
        return [formatter stringFromDate:updated];
    }
    // 状态
    if (!diag) {
        return @"等待按键或控制中心操作";
    }
    NSString *last = diag[@"lastAction"];
    NSString *text = @"等待按键或控制中心操作";
    if ([last isEqualToString:@"photo"]) text = @"已触发拍照";
    else if ([last isEqualToString:@"video"]) text = @"已触发录像开关";
    else if ([last isEqualToString:@"switch"]) text = @"已切换摄像头";
    else if ([last isEqualToString:@"lock-stop"]) text = @"锁屏已停止录像";
    if ([self sc_liveRecording]) {
        text = @"正在录像中";
    }
    if (diag[@"photoFail"]) {
        text = [NSString stringWithFormat:@"拍照失败：%@", diag[@"photoFail"]];
    } else if (diag[@"videoFail"]) {
        text = [NSString stringWithFormat:@"录像失败：%@", diag[@"videoFail"]];
    }
    return text;
}

- (BOOL)sc_liveRecording {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/YinCamera.state.plist"];
    if (![state isKindOfClass:[NSDictionary class]] || ![state[@"video"] boolValue]) {
        return NO;
    }
    int owner = [state[@"videoOwner"] intValue];
    if (owner <= 0) {
        return YES;
    }
    if (kill(owner, 0) == 0 || errno == EPERM) {
        return YES;
    }
    return NO;
}

- (void)sc_refreshRecentOperation {
    for (PSSpecifier *specifier in self.specifiers) {
        NSString *key = specifier.properties[@"key"];
        if ([key isEqualToString:@"CompatStatus"] || [key isEqualToString:@"LastActionTime"] ||
            [key isEqualToString:@"LastActionState"]) {
            @try {
                id value = [self sc_recentOperationValueForKey:key];
                [specifier setProperty:value forKey:@"value"];
                [self reloadSpecifier:specifier animated:NO];
            } @catch (NSException *exception) {
            }
        }
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sc_refreshRecentOperation];
    [self.scRecentTimer invalidate];
    self.scRecentTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                          target:self
                                                        selector:@selector(sc_refreshRecentOperation)
                                                        userInfo:nil
                                                         repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.scRecentTimer invalidate];
    self.scRecentTimer = nil;
}

- (void)setPreferenceValue:(id)v specifier:(PSSpecifier *)s {
    NSString *key=s.properties[@"key"];
    SCPrefsCacheInvalidate();
    if ([key isEqualToString:@"StatusBarIndicatorOffsetX"] ||
        [key isEqualToString:@"StatusBarIndicatorOffsetY"]) {
        double permille = [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 500.0;
        v = @(MAX(0.0, MIN(1.0, permille / 1000.0)));
    }
    SCWritePreference(key,v);
    NSString *n=s.properties[@"PostNotification"] ?: @"com.spark.SneakyCam";
    CFNotificationCenterRef dc=CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterPostNotification(dc,(__bridge CFStringRef)n,NULL,NULL,YES);
    if([key isEqualToString:@"Enabled"]) CFNotificationCenterPostNotification(dc,CFSTR("com.spark.SneakyCam.enabledchanged"),NULL,NULL,YES);
}

#pragma mark - 动作通知

- (void)takePhoto { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.spark.SneakyCam.takephoto"),NULL,NULL,YES); }
- (void)toggleVideo { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.spark.SneakyCam.startstopvideo"),NULL,NULL,YES); }
- (void)switchCamera { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.spark.SneakyCam.switchcamera"),NULL,NULL,YES); }
- (void)respring { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.spark.SneakyCam.respring"),NULL,NULL,YES); }

#pragma mark - 指示器偏移精确输入

- (void)editOffsetX:(PSSpecifier *)specifier {
    [self sc_editOffsetForKey:@"StatusBarIndicatorOffsetX" title:@"状态栏指示器 X 偏移"];
}

- (void)editOffsetY:(PSSpecifier *)specifier {
    [self sc_editOffsetForKey:@"StatusBarIndicatorOffsetY" title:@"状态栏指示器 Y 偏移"];
}

- (void)sc_editOffsetForKey:(NSString *)key title:(NSString *)title {
    NSDictionary *prefs = SCPrefsCached() ?: @{};
    double current = [prefs[key] isKindOfClass:[NSNumber class]]
                         ? [prefs[key] doubleValue]
                         : (key.length && [key hasSuffix:@"Y"] ? 0.05 : 0.5);
    long permille = lround(MAX(0.0, MIN(1.0, current)) * 1000.0);
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:@"输入 0 ~ 1000 的整数，越小越靠左/上，500 为居中"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypeNumberPad;
        field.text = [NSString stringWithFormat:@"%ld", (long)permille];
        field.placeholder = @"0 ~ 1000";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        text = [text stringByReplacingOccurrencesOfString:@" " withString:@""];
        text = [text stringByReplacingOccurrencesOfString:@"，" withString:@""];
        NSScanner *scanner = [NSScanner scannerWithString:text];
        double permille = 0;
        if (![scanner scanDouble:&permille] || !isfinite(permille)) {
            return;
        }
        double value = MAX(0.0, MIN(1000.0, permille)) / 1000.0;
        SCWritePreference(key, @(value));
        SCPrefsCacheInvalidate();
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                            CFSTR("com.spark.SneakyCam"), NULL, NULL, YES);
        [weakSelf sc_syncOffsetSpecifierForKey:key value:value];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)sc_syncOffsetSpecifierForKey:(NSString *)key value:(double)value {
    for (PSSpecifier *specifier in self.specifiers) {
        NSString *specifierKey = specifier.properties[@"key"];
        if (![specifierKey isEqualToString:key]) {
            continue;
        }
        if ([specifier.properties[@"cell"] isEqualToString:@"PSSliderCell"] ||
            [specifier.properties[@"isSlider"] boolValue] ||
            [specifier propertyForKey:@"isSlider"]) {
            [specifier setProperty:@(lround(value * 1000.0)) forKey:@"value"];
            [self reloadSpecifier:specifier animated:NO];
        }
    }
}

#pragma mark - 震动

- (void)showSystemURLs:(PSSpecifier *)specifier {
    NSArray<NSArray<NSString *> *> *entries = @[
        @[@"总开关", @"prefs:root=camera_toggle"],
        @[@"拍照", @"prefs:root=camera_photo"],
        @[@"录像", @"prefs:root=camera_video"],
        @[@"切摄像头", @"prefs:root=camera_switch"],
    ];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"系统 URL 链接"
                                            message:@"点一下复制，可放进快捷指令 / 手势 / 其他 App 的 URL 触发里"
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (alert.popoverPresentationController != nil) {
        alert.popoverPresentationController.sourceView = self.view;
        alert.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1.0, 1.0);
        alert.popoverPresentationController.permittedArrowDirections = 0;
    }
    for (NSArray<NSString *> *entry in entries) {
        NSString *url = entry[1];
        [alert addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%@　%@", entry[0], url]
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *action) {
            [UIPasteboard generalPasteboard].string = url;
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)testHaptic:(PSSpecifier *)specifier {
    NSInteger strength = [SCPrefsCached()[@"HapticStrength"] integerValue];
    UIImpactFeedbackStyle style = UIImpactFeedbackStyleMedium;
    if (strength <= 0) style = UIImpactFeedbackStyleLight;
    else if (strength >= 2) style = UIImpactFeedbackStyleHeavy;

    UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [generator prepare];
    [generator impactOccurred];
    // 和插件内一致：再来一发系统音，锁屏/静音键位下也有反馈感
    AudioServicesPlaySystemSound(1520);
}

#pragma mark - 诊断

- (void)showDiagnostics:(PSSpecifier *)specifier {
    // 先让 SpringBoard 把「此刻」的真实防抖状态写进诊断文件，再读，
    // 否则面板里永远是上一段录像开始时的旧值（关开关后看着就「没变化」）
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.SneakyCam.diagrefresh"), NULL, NULL, YES);
    // 异步等 0.45s 再读：让 SpringBoard 把实时状态写进去，同时不阻塞点击（同步等待会明显卡一下）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self sc_presentDiagnosticsAlert];
    });
}

- (void)sc_presentDiagnosticsAlert {
    NSDictionary *prefs = SCPrefsCached();
    NSDictionary *diag = [NSDictionary dictionaryWithContentsOfFile:@"/var/tmp/SneakyCam.diag.plist"];

    #define SC_PREF_BOOL(k, d) ([prefs[k] isKindOfClass:[NSNumber class]] ? [prefs[k] boolValue] : (d))
    NSString *qualityRaw = [prefs[@"VideoQuality"] isKindOfClass:[NSString class]]
        ? prefs[@"VideoQuality"] : @"AVCaptureSessionPreset3840x2160";
    NSString *qualityName = @"1080p";
    if ([qualityRaw containsString:@"3840x2160"]) qualityName = @"4K";
    else if ([qualityRaw containsString:@"1280x720"]) qualityName = @"720p";
    else if ([qualityRaw containsString:@"640x480"] || [qualityRaw containsString:@"352x288"]) qualityName = @"480p";

    BOOL volumeOn = SC_PREF_BOOL(@"UseVolumeButtons", YES);
    NSString *fps = [NSString stringWithFormat:@"%@", prefs[@"FrameRate"] ?: @"240"];
    BOOL saveToCamera = SC_PREF_BOOL(@"SaveToRoot", NO);

    // 音量键动作说成人话
    NSDictionary *actionNames = @{@"photo": @"拍照", @"video": @"录像", @"switch": @"切换摄像头",
                                  @"off": @"不执行", @"none": @"不执行"};
    NSString *upShort = actionNames[prefs[@"VolumeUpAction"] ?: @"photo"] ?: @"拍照";
    NSString *upLong = actionNames[prefs[@"VolumeUpLongAction"] ?: @"off"] ?: @"不执行";
    NSString *downShort = actionNames[prefs[@"VolumeDownAction"] ?: @"video"] ?: @"录像";
    NSString *downLong = actionNames[prefs[@"VolumeDownLongAction"] ?: @"switch"] ?: @"切换摄像头";

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"主开关：%@\n", SC_PREF_BOOL(@"Enabled", NO) ? @"已开启（音量键与控制中心都能用）" : @"已关闭（所有操作都不会执行）"];
    [text appendFormat:@"拍照：%@　录像：%@\n",
        SC_PREF_BOOL(@"PhotoEnabled", YES) ? @"允许" : @"禁止",
        SC_PREF_BOOL(@"VideoEnabled", YES) ? @"允许" : @"禁止"];
    [text appendFormat:@"画质：%@　帧率：%@ 帧\n", qualityName, fps];
    [text appendFormat:@"保存位置：%@\n", saveToCamera ? @"自建的 Camera 文件夹" : @"系统相册"];

    if (volumeOn) {
        [text appendFormat:@"音量加：短按%@ / 长按%@\n音量减：短按%@ / 长按%@\n",
            upShort, upLong, downShort, downLong];
    } else {
        [text appendString:@"音量键：已停用（不会响应）\n"];
    }

    if (diag) {
        BOOL hooks = [diag[@"volumeHooks"] boolValue];
        [text appendFormat:@"\n运行状态：%@\n", hooks ? @"正常（音量键已被接住）" : @"异常（音量键没接住，重启一次设备再试）"];
        [text appendFormat:@"已按键：加 %@ 次 / 减 %@ 次\n", diag[@"pressUp"] ?: @0, diag[@"pressDown"] ?: @0];
        if (diag[@"videoTier"]) {
            [text appendFormat:@"启用档位：%@\n", diag[@"videoTier"]];
        }
        if (diag[@"videoTierFail"]) {
            [text appendFormat:@"上次降级：%@ 启动失败\n", diag[@"videoTierFail"]];
        }
        if (diag[@"actualFormat"]) {
            NSString *detail = diag[@"actualFormatDetail"];
            [text appendFormat:@"实际录像：%@%@\n", diag[@"actualFormat"],
                               detail.length ? [NSString stringWithFormat:@"（%@）", detail] : @""];
        }
        if (diag[@"fmtApplyFail"]) {
            [text appendFormat:@"格式设置：%@\n", diag[@"fmtApplyFail"]];
        }
        [text appendFormat:@"正在录制：%@\n", [self sc_liveRecording] ? @"是" : @"否"];
        if (diag[@"photoSaved"]) {
            [text appendFormat:@"最近拍照：成功（%@）\n", diag[@"photoSaved"]];
        }
        NSString *runVersion = diag[@"pluginVersion"];
        if (runVersion && ![runVersion isEqualToString:SC_PLUGIN_VERSION]) {
            // 注入没重载时这里会露出来：诊断记录的是旧版本
            [text appendFormat:@"插件版本：%@（包内 %@，注入未重载）\n", runVersion, SC_PLUGIN_VERSION];
        } else {
            [text appendFormat:@"插件版本：%@\n", SC_PLUGIN_VERSION];
        }
        if (diag[@"torchHook"]) {
            [text appendFormat:@"手电筒接管：%@\n", diag[@"torchHook"]];
        }
        if (diag[@"torchVideo"]) {
            [text appendFormat:@"录像手电筒：%@\n", diag[@"torchVideo"]];
        }
        if (diag[@"stabilization"] || diag[@"stabilizationActive"]) {
            NSString *stab = diag[@"stabilization"] ?: @"";
            if (diag[@"stabilizationActive"]) {
                stab = [NSString stringWithFormat:@"%@ → 实际 %@", stab, diag[@"stabilizationActive"]];
            }
            if (diag[@"stabilizationDrop"]) {
                stab = [NSString stringWithFormat:@"%@（%@）", stab, diag[@"stabilizationDrop"]];
            }
            if (diag[@"stabilizationSupport"]) {
                stab = [NSString stringWithFormat:@"%@ [支持 %@]", stab, diag[@"stabilizationSupport"]];
            }
            if (diag[@"stabilizationTier"]) {
                stab = [NSString stringWithFormat:@"%@ [%@]", stab, diag[@"stabilizationTier"]];
            }
            if (diag[@"stabilizationRaw"]) {
                stab = [NSString stringWithFormat:@"%@\n%@", stab, diag[@"stabilizationRaw"]];
            }
            [text appendFormat:@"视频防抖：%@\n", stab];
        }
        if (diag[@"stabilizationPref"]) {
            [text appendFormat:@"防抖开关（进程读到）：%@\n", diag[@"stabilizationPref"]];
        }
        if (diag[@"stabilizationLive"]) {
            [text appendFormat:@"防抖实时：%@\n", diag[@"stabilizationLive"]];
        }
        if (diag[@"stabilizationRecorded"]) {
            [text appendFormat:@"本段防抖：%@\n", diag[@"stabilizationRecorded"]];
        }
        if (diag[@"videoMetadata"]) {
            [text appendFormat:@"视频标记：%@\n", diag[@"videoMetadata"]];
        }
        if (diag[@"deviceFPS"]) {
            [text appendFormat:@"当前帧率区间：%@\n", diag[@"deviceFPS"]];
        }
        if (diag[@"prefsEvent"]) {
            [text appendFormat:@"最近设置变更：%@\n", diag[@"prefsEvent"]];
        }
        if (diag[@"ringerMute"]) {
            [text appendFormat:@"响铃处理：%@\n", diag[@"ringerMute"]];
        }
        if (diag[@"audioRoute"]) {
            [text appendFormat:@"录像音频：%@\n", diag[@"audioRoute"]];
        }
        if (diag[@"photoDuringVideoAttach"]) {
            [text appendFormat:@"录像拍照：%@\n", diag[@"photoDuringVideoAttach"]];
        }
        if (diag[@"photoTint"]) {
            [text appendFormat:@"拍照色偏：%@\n", diag[@"photoTint"]];
        }
        if (diag[@"photoConverge"]) {
            [text appendFormat:@"拍照收敛：%@\n", diag[@"photoConverge"]];
        }
        if (diag[@"photoFail"]) {
            [text appendFormat:@"最近拍照：失败（%@）\n", diag[@"photoFail"]];
        }
        if (diag[@"videoFail"]) {
            [text appendFormat:@"最近录像：失败（%@）\n", diag[@"videoFail"]];
        }
        if (diag[@"lockStop"]) {
            [text appendString:@"锁屏处理：已按设置停止录像\n"];
        }
    } else {
        [text appendString:@"\n运行状态：主程序还没在这一层加载，重启一次设备后再看"];
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"诊断信息"
                                                                   message:text
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [UIPasteboard generalPasteboard].string = text;
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 打开 Camera 文件夹

- (void)openCameraFolder:(PSSpecifier *)specifier {
    NSString *path = @"/var/mobile/Media/Camera";
    [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];

    NSArray<NSString *> *candidates = @[
        [NSString stringWithFormat:@"filza://view%@", path],
        [NSString stringWithFormat:@"filza://%@", path],
        [NSString stringWithFormat:@"file://%@", path],
    ];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = workspaceClass ? [workspaceClass performSelector:@selector(defaultWorkspace)] : nil;
    for (NSString *candidate in candidates) {
        NSURL *url = [NSURL URLWithString:candidate];
        if (!url) continue;
        BOOL opened = NO;
        if (workspace && [workspace respondsToSelector:@selector(openURL:withOptions:)]) {
            opened = (BOOL)[workspace performSelector:@selector(openURL:withOptions:) withObject:url withObject:@{}];
        }
        if (opened) return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"未检测到 Filza"
                                                                   message:[NSString stringWithFormat:@"请安装 Filza 后重试，或手动前往：\n%@", path]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 自定义图标


- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info {
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!image) return;
    NSData *png = UIImagePNGRepresentation(image);
    NSString *target = [SCPreferencePath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *iconPath = [target stringByAppendingPathComponent:@"SneakyCamCellIcon.png"];
    if ([png writeToFile:iconPath atomically:YES]) {
        SCWritePreference(@"CustomCellImagePath", iconPath);
        SCWritePreference(@"CustomCellImageEnabled", @YES);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.spark.SneakyCam"),NULL,NULL,YES);
    }
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

@end
