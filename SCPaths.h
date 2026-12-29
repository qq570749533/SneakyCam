#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *SCPreferencePath(void);
FOUNDATION_EXPORT NSDictionary *SCReadPreferences(void);
FOUNDATION_EXPORT void SCWritePreference(NSString *key, id value);
FOUNDATION_EXPORT NSString *SCCurrentJailbreakRoot(void);
FOUNDATION_EXPORT void SCMigratePreferencesIfNeeded(void);
// Darwin 动作通知鉴权：合法调用方（CC/设置页）先落一次性 0600 授权文件再发
// 通知，接收方原子消费并校验动作名/时效后才执行；外部裸 notify_post 无授权
// 文件，直接忽略。action 为 takephoto/startstopvideo/switchcamera/toggleflashlight。
FOUNDATION_EXPORT void SCPostAuthorizedAction(NSString *action);
FOUNDATION_EXPORT BOOL SCConsumeActionAuthorization(NSString *action);
NS_ASSUME_NONNULL_END
