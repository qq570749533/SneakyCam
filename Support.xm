#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <sys/stat.h>

@interface NSObject (SneakyCapturePrivate)
- (NSString *)applicationID;
@end

%hook FigCaptureClientSessionMonitor
- (void)_updateClientStateCondition:(id)condition newValue:(id)value {
    NSString *app = [((id)self) respondsToSelector:@selector(applicationID)] ? [((id)self) applicationID] : nil;
    if ([app isEqualToString:@"com.apple.springboard"]) return;
    %orig;
}
%end

%hook FigCaptureClientSessionMonitorClient
- (BOOL)hasBackgroundCameraAccess {
    NSString *app = [((id)self) respondsToSelector:@selector(applicationID)] ? [((id)self) applicationID] : nil;
    if ([app isEqualToString:@"com.apple.springboard"]) return YES;
    return %orig;
}
%end

static void SCSupportLog(NSString *line) {
    NSString *path = @"/var/mobile/Library/SneakyCam.support.log";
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
