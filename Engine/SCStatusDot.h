#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 自绘录制指示圆点（SpringBoard 内）。
// 由「录制指示器」开关控制，位置读「状态栏指示器 X/Y 偏移」两个滑条（0～1 归一化）。
// 自绘的录制指示点，不碰系统自带的传感器绿点。
@interface SCStatusDot : NSObject

+ (instancetype)sc_dot_shared;
- (void)sc_dot_install;

@end

NS_ASSUME_NONNULL_END
