#import "SCPaths.h"
#import <sys/stat.h>
#import <sys/file.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

static NSString * const SCDomain = @"com.spark.SneakyCam.plist";
static NSString * const SCAppGroups = @"/var/mobile/Containers/Shared/AppGroup";

static BOOL SCExists(NSString *p) { return [[NSFileManager defaultManager] fileExistsAtPath:p]; }
static NSDate *SCDate(NSString *p) { return [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil] fileModificationDate] ?: NSDate.distantPast; }

// 旧设置页键名 PhotoEnabled/VideoEnabled 与代码读取的 Photo/Video 对齐：
// 规范键缺失时取旧键值，旧键一律移除（兼容存量偏好文件）。
static BOOL SCNormalizeLegacyKeys(NSMutableDictionary *prefs) {
    BOOL changed = NO;
    NSDictionary *legacy = @{@"PhotoEnabled": @"Photo", @"VideoEnabled": @"Video"};
    for (NSString *oldKey in legacy) {
        id value = prefs[oldKey];
        if (!value) continue;
        if (!prefs[legacy[oldKey]]) prefs[legacy[oldKey]] = value;
        [prefs removeObjectForKey:oldKey];
        changed = YES;
    }
    return changed;
}

NSString *SCCurrentJailbreakRoot(void) {
    // AppGroup 全目录扫描只做一次，进程内缓存（越狱根在进程生命周期内不变）。
    static NSString *cachedRoot;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:SCAppGroups error:nil] ?: @[];
        NSString *best = nil; NSInteger scoreBest = -1; NSDate *dateBest = NSDate.distantPast;
        for (NSString *name in items) {
            if (![name hasPrefix:@".jbroot-"]) continue;
            NSString *root = [SCAppGroups stringByAppendingPathComponent:name];
            NSInteger score = 0;
            if (SCExists([root stringByAppendingPathComponent:@"Library/MobileSubstrate/DynamicLibraries/SneakyCam.dylib"])) score += 100;
            if (SCExists([root stringByAppendingPathComponent:@"Library/MobileSubstrate"])) score += 20;
            if (SCExists([root stringByAppendingPathComponent:@"usr/lib"])) score += 10;
            NSDate *d = SCDate(root);
            if (score > scoreBest || (score == scoreBest && [d compare:dateBest] == NSOrderedDescending)) { best=root; scoreBest=score; dateBest=d; }
        }
        if (best) cachedRoot = best;
        else if (SCExists(@"/var/jb")) cachedRoot = @"/var/jb";
        else cachedRoot = @"";
    });
    return cachedRoot;
}

NSString *SCPreferencePath(void) {
    static NSString *cachedPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cachedPath = [SCCurrentJailbreakRoot() stringByAppendingPathComponent:[@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:SCDomain]];
    });
    return cachedPath;
}

static void SCMigratePreferencesLocked(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *current = SCPreferencePath();
    [fm createDirectoryAtPath:[current stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *candidates = [NSMutableArray arrayWithObjects:@"/var/mobile/Library/Preferences/com.spark.SneakyCam.plist", @"/var/jb/var/mobile/Library/Preferences/com.spark.SneakyCam.plist", nil];
    for (NSString *name in ([fm contentsOfDirectoryAtPath:SCAppGroups error:nil] ?: @[])) if ([name hasPrefix:@".jbroot-"]) [candidates addObject:[[SCAppGroups stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.spark.SneakyCam.plist"]];
    NSString *latest = SCExists(current) ? current : nil; NSDate *latestDate = latest ? SCDate(latest) : NSDate.distantPast;
    for (NSString *p in candidates) if (SCExists(p) && [SCDate(p) compare:latestDate] == NSOrderedDescending) { latest=p; latestDate=SCDate(p); }
    if (latest && ![latest isEqualToString:current]) { [fm removeItemAtPath:current error:nil]; [fm copyItemAtPath:latest toPath:current error:nil]; }
    if (SCExists(current)) for (NSString *p in candidates) if (![p isEqualToString:current]) [fm removeItemAtPath:p error:nil];
    // 存量旧键迁移到规范键并落盘，避免开关状态丢失。
    NSMutableDictionary *prefs = [[NSDictionary dictionaryWithContentsOfFile:current] mutableCopy];
    if (prefs && SCNormalizeLegacyKeys(prefs)) [prefs writeToFile:current atomically:YES];
}

void SCMigratePreferencesIfNeeded(void) {
    // 每进程只跑一次；flock 串行化多进程（SpringBoard/Preferences/CC）迁移，
    // 避免并发拷贝/删除候选偏好的竞态。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [SCPreferencePath() stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *lockPath = [dir stringByAppendingPathComponent:@".com.spark.SneakyCam.migrate.lock"];
        int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
        if (fd >= 0) flock(fd, LOCK_EX);
        SCMigratePreferencesLocked();
        if (fd >= 0) { flock(fd, LOCK_UN); close(fd); }
    });
}

// ---- 偏好快照缓存：stat 戳校验 + Darwin 通知失效，避免每次读全文件 ----
static NSDictionary *SCCachedPrefs;
static struct stat SCCachedStamp;
static BOOL SCCacheValid;

static NSObject *SCCacheLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static void SCInvalidateCache(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @synchronized (SCCacheLock()) { SCCacheValid = NO; }
}

static void SCEnsureCacheObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterRef dc = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(dc, NULL, SCInvalidateCache, CFSTR("com.spark.SneakyCam"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(dc, NULL, SCInvalidateCache, CFSTR("com.spark.SneakyCam.enabledchanged"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

static BOOL SCStampMatches(const struct stat *a, const struct stat *b) {
    return a->st_ino == b->st_ino && a->st_size == b->st_size &&
           a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec &&
           a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec;
}

NSDictionary *SCReadPreferences(void) {
    SCMigratePreferencesIfNeeded();
    SCEnsureCacheObserver();
    NSString *path = SCPreferencePath();
    struct stat stamp;
    BOOL hasFile = (stat(path.fileSystemRepresentation, &stamp) == 0);
    @synchronized (SCCacheLock()) {
        if (SCCacheValid && SCCachedPrefs) {
            if (!hasFile && SCCachedStamp.st_ino == 0) return SCCachedPrefs;
            if (hasFile && SCStampMatches(&stamp, &SCCachedStamp)) return SCCachedPrefs;
        }
        NSMutableDictionary *prefs = hasFile ? [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] : nil;
        if (prefs) SCNormalizeLegacyKeys(prefs);
        SCCachedPrefs = prefs ? [prefs copy] : @{};
        if (hasFile) SCCachedStamp = stamp;
        else memset(&SCCachedStamp, 0, sizeof(SCCachedStamp));
        SCCacheValid = YES;
        return SCCachedPrefs;
    }
}

void SCWritePreference(NSString *key, id value) {
    SCMigratePreferencesIfNeeded();
    SCEnsureCacheObserver();
    NSString *path = SCPreferencePath();
    @synchronized (SCCacheLock()) {
        // 写前以磁盘为准，避免覆盖其他进程刚写入的键。
        NSMutableDictionary *prefs = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] ?: [NSMutableDictionary dictionary];
        SCNormalizeLegacyKeys(prefs);
        if (value) prefs[key] = value;
        else [prefs removeObjectForKey:key];
        [prefs writeToFile:path atomically:YES];
        SCCachedPrefs = [prefs copy];
        struct stat stamp;
        if (stat(path.fileSystemRepresentation, &stamp) == 0) SCCachedStamp = stamp;
        else memset(&SCCachedStamp, 0, sizeof(SCCachedStamp));
        SCCacheValid = YES;
    }
}

// ---- Darwin 动作通知一次性授权文件 ----
static NSString *SCActionAuthPath(void) {
    return [[SCPreferencePath() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@".com.spark.SneakyCam.action-auth"];
}

void SCPostAuthorizedAction(NSString *action) {
    SCMigratePreferencesIfNeeded();
    NSString *authPath = SCActionAuthPath();
    unsigned char raw[16];
    arc4random_buf(raw, sizeof(raw));
    NSMutableString *nonce = [NSMutableString stringWithCapacity:32];
    for (NSUInteger i = 0; i < sizeof(raw); i++) [nonce appendFormat:@"%02x", raw[i]];
    NSString *body = [NSString stringWithFormat:@"%@\n%f\n%@\n", action, NSDate.date.timeIntervalSince1970, nonce];
    NSString *tmpPath = [authPath stringByAppendingFormat:@".tmp-%d-%@", getpid(), nonce];
    int fd = open(tmpPath.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd >= 0) {
        NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
        ssize_t written = write(fd, data.bytes, data.length);
        close(fd);
        if (written == (ssize_t)data.length &&
            rename(tmpPath.fileSystemRepresentation, authPath.fileSystemRepresentation) == 0) {
            chmod(authPath.fileSystemRepresentation, 0600);
        } else {
            unlink(tmpPath.fileSystemRepresentation);
        }
    }
    NSString *name = [@"com.spark.SneakyCam." stringByAppendingString:action];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name, NULL, NULL, YES);
}

BOOL SCConsumeActionAuthorization(NSString *action) {
    NSString *authPath = SCActionAuthPath();
    // 原子消费：rename 成功者才有权执行，防重放/并发双触发。
    NSString *consumedPath = [authPath stringByAppendingFormat:@".consumed-%d-%u", getpid(), arc4random()];
    if (rename(authPath.fileSystemRepresentation, consumedPath.fileSystemRepresentation) != 0) return NO;
    BOOL ok = NO;
    struct stat st;
    if (stat(consumedPath.fileSystemRepresentation, &st) == 0 &&
        st.st_uid == geteuid() && (st.st_mode & 077) == 0) {
        NSString *body = [NSString stringWithContentsOfFile:consumedPath encoding:NSUTF8StringEncoding error:nil];
        NSArray<NSString *> *lines = [body componentsSeparatedByString:@"\n"];
        if (lines.count >= 2 && [lines[0] isEqualToString:action]) {
            NSTimeInterval issued = lines[1].doubleValue;
            ok = issued > 0 && fabs(NSDate.date.timeIntervalSince1970 - issued) <= 5.0;
        }
    }
    unlink(consumedPath.fileSystemRepresentation);
    return ok;
}
