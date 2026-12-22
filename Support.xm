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

static void SCSupportLog(NSString *line) {
    NSString *path = @"/var/tmp/SneakyCam.support.log";
    @try {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            chmod(path.fileSystemRepresentation, 0666);
        }
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        [handle seekToEndOfFile];
        [handle writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (NSException *exception) {
    }
}

%ctor {
    NSString *name = NSProcessInfo.processInfo.processName ?: @"?";
    if (![name isEqualToString:@"SpringBoard"]) {
        SCSupportLog([NSString stringWithFormat:@"loaded process=%@ pid=%d", name, getpid()]);
        %init;
        BOOL monitor = (objc_getClass("FigCaptureClientSessionMonitor") != NULL);
        BOOL client = (objc_getClass("FigCaptureClientSessionMonitorClient") != NULL);
        SCSupportLog([NSString stringWithFormat:@"hooked process=%@ monitor=%@ client=%@",
                      name, monitor ? @"YES" : @"NO", client ? @"YES" : @"NO"]);
    }
}
