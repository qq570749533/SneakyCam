#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <sys/stat.h>

@interface NSObject (SneakyCapturePrivate)
- (NSString *)applicationID;
@end

// 后台采集放行：这里跑在 cameracaptured/mediaserverd 里，客户端是谁都要放行
%hook FigCaptureClientSessionMonitorClient
- (BOOL)hasBackgroundCameraAccess {
    return YES;
}
%end

%ctor {
    NSString *name = NSProcessInfo.processInfo.processName ?: @"?";
    if (![name isEqualToString:@"SpringBoard"]) {
        %init;
    }
}
