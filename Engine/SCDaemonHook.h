#import <Foundation/Foundation.h>

@interface SCEngineDaemonHook : NSObject

+ (instancetype)sc_engine_shared;
- (void)sc_engine_install;

@end
