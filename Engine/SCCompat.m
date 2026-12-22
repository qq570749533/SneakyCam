#import "SCCompat.h"

#include <sys/stat.h>
#include <unistd.h>

static BOOL SCEngineCompatDaemonGateActiveFlag;

// 17 上类名变了
Class SCEngineCompatFallbackClientClass(void) {
    @try {
        
        
        return objc_getClass("FigCaptureClientApplicationStateMonitorClient");
    } @catch (NSException *exception) {
        return nil;
    }
}

void SCEngineCompatSetDaemonGateActive(BOOL active) {
    SCEngineCompatDaemonGateActiveFlag = active;
}

BOOL SCEngineCompatDaemonGateActive(void) {
    return SCEngineCompatDaemonGateActiveFlag;
}

BOOL SCEngineCompatShouldAllow(BOOL enabled, BOOL isSpringBoard) {
    return enabled && isSpringBoard;
}

BOOL SCEngineCompatStatePrewriteEnabled(void) {
    @try {
        NSOperatingSystemVersion version =
            [NSProcessInfo processInfo].operatingSystemVersion;
        return version.majorVersion >= 17;
    } @catch (NSException *exception) {
        return NO;
    }
}

static NSString *const SCEngineCompatStateFilePath =
    @"/var/mobile/Library/YinCamera.state.plist";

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

#import <objc/message.h>

static BOOL (*SCEngineCompatProbeOriginal)(id self, SEL _cmd);
static BOOL SCEngineCompatProbeGetter(id self, SEL _cmd) {
    BOOL original = SCEngineCompatProbeOriginal
        ? SCEngineCompatProbeOriginal(self, _cmd) : NO;
    @try {
    } @catch (NSException *exception) {
    }
    return original;
}

void SCEngineCompatInstallClientProbe(void) {
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:
            @"/System/Library/PrivateFrameworks/CMCapture.framework"];
        NSError *error = nil;
        if (bundle) { [bundle loadAndReturnError:&error]; }
        Class oldClass = objc_getClass("FigCaptureClientSessionMonitorClient");
        Class newClass = objc_getClass("FigCaptureClientApplicationStateMonitorClient");
        Class target = newClass ?: oldClass;
        if (!target) {
            return;
        }
        Method method = class_getInstanceMethod(target, @selector(hasBackgroundCameraAccess));
        if (!method || SCEngineCompatProbeOriginal) {
            return;
        }
        SCEngineCompatProbeOriginal =
            (BOOL (*)(id, SEL))method_setImplementation(
                method, (IMP)SCEngineCompatProbeGetter);
    } @catch (NSException *exception) {
    }
}
