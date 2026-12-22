#import "SCDaemonHook.h"
#import "SCConfig.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import "SCCompat.h"

static BOOL (*SCEngineOriginalHasBackgroundCameraAccess)(id self, SEL _cmd);

static BOOL SCEngineHasBackgroundCameraAccess(id self, SEL _cmd) {
    
    
    
    
    
    
    
    if (SCEngineCompatDaemonGateActive()) {
        @try {
            static int compatCallCount;
            if (compatCallCount < 3) {
                compatCallCount++;
            }
            NSDictionary *compatPreferences = SCEngineLoadPreferences();
            NSString *compatApplicationID =
                ((id (*)(id, SEL))objc_msgSend)(self, @selector(applicationID));
            BOOL compatEnabled = [compatPreferences[@"enabled"] boolValue];
            BOOL compatIsSpringBoard =
                [compatApplicationID isEqualToString:@"com.apple.springboard"];
            if (SCEngineCompatShouldAllow(compatEnabled, compatIsSpringBoard)) {
                return YES;
            }
        } @catch (NSException *exception) {
        }
        return SCEngineOriginalHasBackgroundCameraAccess(self, _cmd);
    }
    NSDictionary *preferences = SCEngineLoadPreferences();
    NSString *applicationID = ((id (*)(id, SEL))objc_msgSend)(self, @selector(applicationID));
    BOOL enabled = [preferences[@"enabled"] boolValue];
    BOOL isSpringBoard = [applicationID isEqualToString:@"com.apple.springboard"];
    if (enabled && isSpringBoard) {
        NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/YinCamera.state.plist"];
        BOOL video = [state[@"video"] boolValue];
        if (video) {
            return YES;
        }
        BOOL original = SCEngineOriginalHasBackgroundCameraAccess(self, _cmd);
        return original;
    }
    BOOL original = SCEngineOriginalHasBackgroundCameraAccess(self, _cmd);
    return original;
}

@interface SCEngineDaemonHook ()
@property (nonatomic, assign) BOOL installed;
@end

@implementation SCEngineDaemonHook

+ (instancetype)sc_engine_shared {
    static SCEngineDaemonHook *sharedHook;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedHook = [[self alloc] init];
    });
    return sharedHook;
}

- (void)sc_engine_install {
    if (self.installed) {
        return;
    }
    NSBundle *bundle = [NSBundle bundleWithPath:
                        @"/System/Library/PrivateFrameworks/CMCapture.framework"];
    if (!bundle) {
        return;
    }
    NSError *error = nil;
    BOOL loaded = [bundle loadAndReturnError:&error];
    if (!loaded) {
        return;
    }
    Class clientClass = objc_getClass("FigCaptureClientSessionMonitorClient");
    BOOL compatRenamedClass = NO;
    if (!clientClass) {
        
        
        
        
        
        
        
        clientClass = SCEngineCompatFallbackClientClass();
        compatRenamedClass = clientClass != nil;
    }
    if (!clientClass) {
        return;
    }
    Method method = class_getInstanceMethod(clientClass, @selector(hasBackgroundCameraAccess));
    if (!method) {
        return;
    }
    SCEngineOriginalHasBackgroundCameraAccess =
        (BOOL (*)(id, SEL))method_setImplementation(method,
                                                    (IMP)SCEngineHasBackgroundCameraAccess);
    SCEngineCompatSetDaemonGateActive(compatRenamedClass);
    self.installed = YES;
}

@end
