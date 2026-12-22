#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

// SpringBoard 不是普通 App，TCC 不会给它弹相机授权框，直接问会拿到未决/拒绝。
// 这里把 AVCaptureDevice 的授权查询与申请在本进程内短路成「已授权」，
// 真正的后台采集放行由 cameracaptured 侧（SneakySupport）负责。
@interface SCCameraAuth : NSObject

+ (void)sc_auth_install;

@end

NS_ASSUME_NONNULL_END
