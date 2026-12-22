#import <Foundation/Foundation.h>

// 诊断面板数据入口：键值覆盖写入 /var/tmp/SneakyCam.diag.plist
#ifdef __cplusplus
extern "C" {
#endif
void SCDiagNote(NSString *key, NSString *value);
#ifdef __cplusplus
}
#endif
