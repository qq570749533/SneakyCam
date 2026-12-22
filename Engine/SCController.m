#import "SCController.h"
#import <dispatch/dispatch.h>

extern __attribute__((visibility("hidden"))) void SCEngineInstallOnce(void);

@implementation SCEngineController

+ (void)sc_engine_install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SCEngineInstallOnce();
    });
}

@end
