#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "../SCPaths.h"
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>

@interface SCRootListController : PSListController <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@end

@implementation SCRootListController

- (NSArray *)specifiers { if(!_specifiers)_specifiers=[self loadSpecifiersFromPlistName:@"Root" target:self]; return _specifiers; }

- (id)readPreferenceValue:(PSSpecifier *)s { id v=SCReadPreferences()[s.properties[@"key"]]; return v ?: s.properties[@"default"]; }

- (void)setPreferenceValue:(id)v specifier:(PSSpecifier *)s {
    NSString *key=s.properties[@"key"];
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

#pragma mark - 震动

- (void)testHaptic:(PSSpecifier *)specifier {
    NSInteger strength = [SCReadPreferences()[@"HapticStrength"] integerValue];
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
    NSDictionary *prefs = SCReadPreferences();
    NSString *jailbreakRoot = SCCurrentJailbreakRoot();
    if (jailbreakRoot.length == 0) jailbreakRoot = @"(未识别)";

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"总开关：%@\n", [prefs[@"Enabled"] boolValue] ? @"开" : @"关"];
    [text appendFormat:@"拍照 / 录像：%@ / %@\n",
        [prefs[@"PhotoEnabled"] boolValue] ? @"开" : @"关",
        [prefs[@"VideoEnabled"] boolValue] ? @"开" : @"关"];
    BOOL volumeOn = prefs[@"UseVolumeButtons"] ? [prefs[@"UseVolumeButtons"] boolValue] : YES;
    [text appendFormat:@"音量键：%@\n", volumeOn ? @"启用" : @"禁用"];
    [text appendFormat:@"音量加：短按 %@ / 长按 %@\n", prefs[@"VolumeUpAction"] ?: @"video", prefs[@"VolumeUpLongAction"] ?: @"switch"];
    [text appendFormat:@"音量减：短按 %@ / 长按 %@\n", prefs[@"VolumeDownAction"] ?: @"photo", prefs[@"VolumeDownLongAction"] ?: @"off"];
    NSString *qualityRaw = prefs[@"VideoQuality"] ?: @"1080p";
    NSString *qualityName = qualityRaw;
    if ([qualityRaw containsString:@"3840x2160"]) qualityName = @"4K";
    else if ([qualityRaw containsString:@"1920x1080"]) qualityName = @"1080p";
    else if ([qualityRaw containsString:@"1280x720"]) qualityName = @"720p";
    else if ([qualityRaw containsString:@"640x480"]) qualityName = @"480p";
    [text appendFormat:@"帧率 / 画质：%@ 帧 / %@\n", prefs[@"FrameRate"] ?: @"60", qualityName];
    [text appendFormat:@"保存位置：%@\n", [prefs[@"SaveToRoot"] boolValue] ? @"/var/mobile/Media/Camera" : @"系统相册"];
    [text appendFormat:@"\n越狱根：%@\n偏好文件：%@", jailbreakRoot, SCPreferencePath()];

    // SpringBoard 侧运行态：hook 是否装上、按键事件有没有到达
    NSDictionary *diag = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/SneakyCam.diag.plist"];
    if (diag) {
        [text appendFormat:@"\n\n[SpringBoard] 阶段 %@ / pid %@\n音量 hook：%@ 指示 hook：%@ 指示点：%@\n收到按键：加 %@ 次 / 减 %@ 次\n触发映射：录像 %@ / 拍照 %@ / 切换 %@",
            diag[@"stage"] ?: @"?", diag[@"pid"] ?: @"?",
            [diag[@"volumeHooks"] boolValue] ? @"已装" : @"未装",
            [diag[@"indicatorHook"] boolValue] ? @"已装" : @"未装",
            [diag[@"statusDot"] boolValue] ? @"已装" : @"未装",
            diag[@"pressUp"] ?: @0, diag[@"pressDown"] ?: @0,
            diag[@"videoTrigger"] ?: @"?", diag[@"photoTrigger"] ?: @"?", diag[@"switchTrigger"] ?: @"?"];
        // 其余运行态键（TCC 原始状态、最近动作、采集失败原因）原样列出，便于定位
        NSArray *known = @[@"stage", @"pid", @"enter", @"enabled", @"volumeHooks", @"indicatorHook",
                           @"statusDot", @"pressUp", @"pressDown", @"videoTrigger", @"photoTrigger",
                           @"switchTrigger"];
        NSMutableArray *extras = [NSMutableArray array];
        for (NSString *key in [diag.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if ([known containsObject:key]) continue;
            [extras addObject:[NSString stringWithFormat:@"%@：%@", key, diag[key]]];
        }
        NSArray *log = [diag[@"log"] isKindOfClass:[NSArray class]] ? diag[@"log"] : nil;
        if (log.count > 0) {
            NSUInteger start = log.count > 12 ? log.count - 12 : 0;
            [extras addObject:@"— 事件流水 —"];
            for (NSUInteger index = start; index < log.count; index++) {
                [extras addObject:[NSString stringWithFormat:@"%@", log[index]]];
            }
        }
        if (extras.count > 0) {
            [text appendFormat:@"\n\n%@", [extras componentsJoinedByString:@"\n"]];
        }

        NSString *supportLog = [NSString stringWithContentsOfFile:@"/var/tmp/SneakyCam.support.log"
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
        if (supportLog.length == 0) {
            supportLog = [NSString stringWithContentsOfFile:@"/var/mobile/Library/SneakyCam.support.log"
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil];
        }
        if (supportLog.length > 0) {
            NSArray *lines = [supportLog componentsSeparatedByString:@"\n"];
            NSUInteger start = lines.count > 8 ? lines.count - 8 : 0;
            NSMutableArray *tail = [NSMutableArray array];
            for (NSUInteger index = start; index < lines.count; index++) {
                NSString *line = lines[index];
                if (line.length > 0) [tail addObject:line];
            }
            [text appendFormat:@"\n\n[采集进程注入]\n%@", [tail componentsJoinedByString:@"\n"]];
        } else {
            [text appendString:@"\n\n[采集进程注入] 无记录（SneakySupport 没进 cameracaptured/mediaserverd）"];
        }
        BOOL interrupted = [supportLog containsString:@"cameracaptured"] ||
            [[diag[@"sessionEvent"] description] containsString:@"WasInterrupted"];
        if (interrupted) {
            [text appendString:@"\n\n提示：出现过采集被系统打断（后台使用相机）。"
                               @"如拍照录像无反应，先完整重启一次设备让采集服务重新加载。"];
        }
    } else {
        [text appendString:@"\n\n[SpringBoard] 未找到运行态诊断文件（主插件可能没加载）"];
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

- (void)selectCustomImage:(PSSpecifier *)specifier {
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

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
