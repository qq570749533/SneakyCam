#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *SCPreferencePath(void);
FOUNDATION_EXPORT NSDictionary *SCReadPreferences(void);
FOUNDATION_EXPORT void SCWritePreference(NSString *key, id _Nullable value);
FOUNDATION_EXPORT NSString *SCCurrentJailbreakRoot(void);
FOUNDATION_EXPORT void SCMigratePreferencesIfNeeded(void);
// Darwin 动作通知鉴权：合法调用方先落一次性 0600 授权文件再发通知，
// 接收方原子消费（rename）并校验动作名/时效后才执行。action 为
// @"takephoto" 或 @"startstopvideo"。
FOUNDATION_EXPORT void SCPostAuthorizedAction(NSString *action);
FOUNDATION_EXPORT BOOL SCConsumeActionAuthorization(NSString *action);
NS_ASSUME_NONNULL_END
