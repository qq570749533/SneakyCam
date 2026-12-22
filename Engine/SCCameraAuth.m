#import "SCCameraAuth.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

typedef AVAuthorizationStatus (*SCCameraAuthStatusIMP)(id, SEL, NSString *);
typedef void (*SCCameraAuthRequestIMP)(id, SEL, NSString *, void (^)(BOOL));

static SCCameraAuthStatusIMP SCCameraOriginalAuthStatus;
static SCCameraAuthRequestIMP SCCameraOriginalRequestAccess;
static BOOL SCCameraAuthInstalled;

static AVAuthorizationStatus SCCameraAuthStatus(id self, SEL _cmd, NSString *mediaType) {
    return AVAuthorizationStatusAuthorized;
}

static void SCCameraRequestAccess(id self, SEL _cmd, NSString *mediaType, void (^handler)(BOOL)) {
    if (handler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(YES);
        });
    }
}

@implementation SCCameraAuth

+ (void)sc_auth_install {
    if (SCCameraAuthInstalled) {
        return;
    }
    SCCameraAuthInstalled = YES;

    @try {
        Class deviceClass = NSClassFromString(@"AVCaptureDevice");
        if (!deviceClass) {
            return;
        }
        Method statusMethod = class_getClassMethod(deviceClass, @selector(authorizationStatusForMediaType:));
        if (statusMethod) {
            SCCameraOriginalAuthStatus =
                (SCCameraAuthStatusIMP)method_setImplementation(statusMethod, (IMP)SCCameraAuthStatus);
        }
        Method requestMethod = class_getClassMethod(deviceClass,
                                                    @selector(requestAccessForMediaType:completionHandler:));
        if (requestMethod) {
            SCCameraOriginalRequestAccess =
                (SCCameraAuthRequestIMP)method_setImplementation(requestMethod, (IMP)SCCameraRequestAccess);
        }
    } @catch (NSException *exception) {
    }
}

@end
