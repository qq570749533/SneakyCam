#import "SCCompat.h"

#include <sys/stat.h>
#include <unistd.h>

// iOS 17 起采集状态文件需要先写一次，daemon 才会认「有人在录像」
static NSString *const SCEngineCompatStateFilePath =
    @"/var/mobile/Library/YinCamera.state.plist";

static BOOL SCEngineCompatStatePrewriteEnabled(void) {
    @try {
        NSOperatingSystemVersion version =
            [NSProcessInfo processInfo].operatingSystemVersion;
        return version.majorVersion >= 17;
    } @catch (NSException *exception) {
        return NO;
    }
}

void SCEngineCompatPrewriteState(void) {
    if (!SCEngineCompatStatePrewriteEnabled()) {
        return;
    }
    @try {
        NSMutableDictionary *state =
            [[NSDictionary dictionaryWithContentsOfFile:SCEngineCompatStateFilePath]
                mutableCopy];
        if (!state) {
            state = [NSMutableDictionary dictionary];
        }
        state[@"video"] = @YES;
        state[@"videoOwner"] = @(getpid());
        [state writeToFile:SCEngineCompatStateFilePath atomically:YES];
        chmod(SCEngineCompatStateFilePath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
}

void SCEngineCompatClearPrewrittenState(void) {
    if (!SCEngineCompatStatePrewriteEnabled()) {
        return;
    }
    @try {
        NSMutableDictionary *state =
            [[NSDictionary dictionaryWithContentsOfFile:SCEngineCompatStateFilePath]
                mutableCopy];
        if (state && [state[@"videoOwner"] intValue] == getpid()) {
            state[@"video"] = @NO;
            state[@"videoOwner"] = @0;
            [state writeToFile:SCEngineCompatStateFilePath atomically:YES];
            chmod(SCEngineCompatStateFilePath.fileSystemRepresentation, 0666);
        }
    } @catch (NSException *exception) {
    }
}
