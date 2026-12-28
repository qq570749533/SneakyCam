#import <UIKit/UIKit.h>
#import "SCCaptureManager.h"
#import "SCPaths.h"

static NSTimeInterval SCUpTime=0, SCDownTime=0;
static BOOL SCEnabled(void) { id v=SCReadPreferences()[@"Enabled"]; return v ? [v boolValue] : NO; }
static void SCTrigger(BOOL video) { if(!SCEnabled())return; dispatch_async(dispatch_get_main_queue(), ^{ if(video)[[SCCaptureManager shared] toggleVideo];else[[SCCaptureManager shared] takePhoto]; }); }
// Darwin 通知任何进程可发：必须先消费一次性授权文件（合法调用方经
// SCPostAuthorizedAction 落盘）才触发相机，裸 notify_post 直接忽略。
static void SCActionNotification(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) { BOOL video=[(__bridge NSString *)n hasSuffix:@"startstopvideo"]; if(!SCConsumeActionAuthorization(video?@"startstopvideo":@"takephoto"))return; SCTrigger(video); }
static void SCEnabledNotification(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) { if(!SCEnabled())[[SCCaptureManager shared] stopAndRelease]; }

%hook SBVolumeControl
- (void)increaseVolume { %orig; NSDictionary *p=SCReadPreferences(); if(!SCEnabled()||![p[@"UseVolumeButtons"] ?: @YES boolValue])return; NSTimeInterval t=NSProcessInfo.processInfo.systemUptime;if(t-SCUpTime<0.45)SCTrigger(YES);SCUpTime=t; }
- (void)decreaseVolume { %orig; NSDictionary *p=SCReadPreferences(); if(!SCEnabled()||![p[@"UseVolumeButtons"] ?: @YES boolValue])return; NSTimeInterval t=NSProcessInfo.processInfo.systemUptime;if(t-SCDownTime<0.45)SCTrigger(NO);SCDownTime=t; }
%end

%ctor { @autoreleasepool { SCMigratePreferencesIfNeeded(); CFNotificationCenterRef dc=CFNotificationCenterGetDarwinNotifyCenter(); CFNotificationCenterAddObserver(dc,NULL,SCActionNotification,CFSTR("com.spark.SneakyCam.takephoto"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately); CFNotificationCenterAddObserver(dc,NULL,SCActionNotification,CFSTR("com.spark.SneakyCam.startstopvideo"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately); CFNotificationCenterAddObserver(dc,NULL,SCEnabledNotification,CFSTR("com.spark.SneakyCam.enabledchanged"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately); if(!SCEnabled())[[SCCaptureManager shared] stopAndRelease]; } }
