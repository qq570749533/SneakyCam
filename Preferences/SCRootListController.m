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
    NSDictionary *diag = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/SneakyCam.diag.plist"];
    if (!diag) {
        diag = [NSDictionary dictionaryWithContentsOfFile:@"/var/tmp/SneakyCam.diag.plist"];
    }

    NSString *qualityRaw = prefs[@"VideoQuality"] ?: @"1080p";
    NSString *qualityName = qualityRaw;
    if ([qualityRaw containsString:@"3840x2160"]) qualityName = @"4K";
    else if ([qualityRaw containsString:@"1920x1080"]) qualityName = @"1080p";
    else if ([qualityRaw containsString:@"1280x720"]) qualityName = @"720p";
    else if ([qualityRaw containsString:@"640x480"]) qualityName = @"480p";

    BOOL volumeOn = prefs[@"UseVolumeButtons"] ? [prefs[@"UseVolumeButtons"] boolValue] : YES;
    NSString *log = [NSString stringWithContentsOfFile:@"/var/tmp/SneakyCam.support.log"
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    if (log.length == 0) {
        log = [NSString stringWithContentsOfFile:@"/var/mobile/Library/SneakyCam.support.log"
                                        encoding:NSUTF8StringEncoding
                                           error:nil];
    }

    NSArray *events = [diag[@"log"] isKindOfClass:[NSArray class]] ? diag[@"log"] : @[];
    NSString *lastEvent = @"";
    if (events.count > 0) {
        NSString *raw = events.lastObject;
        if ([raw isKindOfClass:[NSString class]]) {
            // 只保留时间 + 事件名，去掉后面的长描述
            NSArray *parts = [raw componentsSeparatedByString:@" "];
            NSMutableArray *kept = [NSMutableArray array];
            for (NSUInteger index = 0; index < parts.count && index < 3; index++) {
                NSString *part = parts[index];
                if (index == 2 && [part containsString:@"="]) {
                    part = [part componentsSeparatedByString:@"="].firstObject;
                }
                if (part.length > 0) [kept addObject:part];
            }
            lastEvent = [kept componentsJoinedByString:@" "];
        }
    }

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"总开关 %@ · 拍照 %@ · 录像 %@ · 音量键 %@\n",
        [prefs[@"Enabled"] boolValue] ? @"开" : @"关",
        [prefs[@"PhotoEnabled"] boolValue] ? @"开" : @"关",
        [prefs[@"VideoEnabled"] boolValue] ? @"开" : @"关",
        volumeOn ? @"启用" : @"禁用"];
    [text appendFormat:@"加 %@/%@ · 减 %@/%@\n",
        prefs[@"VolumeUpAction"] ?: @"photo", prefs[@"VolumeUpLongAction"] ?: @"off",
        prefs[@"VolumeDownAction"] ?: @"video", prefs[@"VolumeDownLongAction"] ?: @"switch"];
    [text appendFormat:@"%@ 帧 / %@ · 存%@",
        prefs[@"FrameRate"] ?: @"60", qualityName,
        [prefs[@"SaveToRoot"] boolValue] ? @"/var/mobile/Media/Camera" : @"相册"];

    if (diag) {
        [text appendFormat:@"\n\n音量 hook %@ · 按键 加%@/减%@\n映射 录%@ · 拍%@ · 切%@\n最近 %@",
            [diag[@"volumeHooks"] boolValue] ? @"已装" : @"未装",
            diag[@"pressUp"] ?: @0, diag[@"pressDown"] ?: @0,
            diag[@"videoTrigger"] ?: @"?", diag[@"photoTrigger"] ?: @"?", diag[@"switchTrigger"] ?: @"?",
            lastEvent.length > 0 ? lastEvent : @"无"];
        if (diag[@"photoFail"]) {
            [text appendFormat:@"\n拍照失败 %@", diag[@"photoFail"]];
        }
        if (diag[@"videoFail"]) {
            [text appendFormat:@"\n录像失败 %@", diag[@"videoFail"]];
        }
    } else {
        [text appendString:@"\n\n主插件未在 SpringBoard 加载（无运行态诊断），可重启一次设备再看"];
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
