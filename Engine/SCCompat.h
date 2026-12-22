#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#ifdef __cplusplus
extern "C" {
#endif

Class SCEngineCompatFallbackClientClass(void);

void SCEngineCompatSetDaemonGateActive(BOOL active);
BOOL SCEngineCompatDaemonGateActive(void);

BOOL SCEngineCompatShouldAllow(BOOL enabled, BOOL isSpringBoard);

BOOL SCEngineCompatStatePrewriteEnabled(void);

void SCEngineCompatPrewriteState(void);

void SCEngineCompatClearPrewrittenState(void);

void SCEngineCompatInstallClientProbe(void);

#ifdef __cplusplus
}
#endif
