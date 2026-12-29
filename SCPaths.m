#import "SCPaths.h"
#import <sys/stat.h>
#import <sys/file.h>
#import <fcntl.h>
#import <unistd.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

static NSString * const SCDomain = @"com.spark.SneakyCam.plist";
static NSString * const SCAppGroups = @"/var/mobile/Containers/Shared/AppGroup";

static BOOL SCExists(NSString *p) { return [[NSFileManager defaultManager] fileExistsAtPath:p]; }
static NSDate *SCDate(NSString *p) { return [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil] fileModificationDate] ?: NSDate.distantPast; }

NSString *SCCurrentJailbreakRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:SCAppGroups error:nil] ?: @[];
        NSString *best = nil; NSInteger scoreBest = -1; NSDate *dateBest = NSDate.distantPast;
        for (NSString *name in items) {
            if (![name hasPrefix:@".jbroot-"]) continue;
            NSString *candidate = [SCAppGroups stringByAppendingPathComponent:name];
            NSInteger score = 0;
            if (SCExists([candidate stringByAppendingPathComponent:@"Library/MobileSubstrate/DynamicLibraries/SneakyCam.dylib"])) score += 100;
            if (SCExists([candidate stringByAppendingPathComponent:@"Library/MobileSubstrate"])) score += 20;
            if (SCExists([candidate stringByAppendingPathComponent:@"usr/lib"])) score += 10;
            NSDate *d = SCDate(candidate);
            if (score > scoreBest || (score == scoreBest && [d compare:dateBest] == NSOrderedDescending)) { best=candidate; scoreBest=score; dateBest=d; }
        }
        if (best) root = best;
        else if (SCExists(@"/var/jb")) root = @"/var/jb";
        else root = @"";
    });
    return root;
}

NSString *SCPreferencePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        path = [SCCurrentJailbreakRoot() stringByAppendingPathComponent:[@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:SCDomain]];
    });
    return path;
}

// 迁移只跑一次：进程内 dispatch_once + 跨进程 flock + 标记文件，
// 避免多进程并发迁移互相覆盖丢设置。当前文件已存在则不搬运
// （旧副本 mtime 更新时会把刚写进去的设置整份顶掉）。
void SCMigratePreferencesIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *current = SCPreferencePath();
        NSString *dir = [current stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *marker = [dir stringByAppendingPathComponent:@".com.spark.SneakyCam.migrated"];
        if (SCExists(marker)) return;
        NSString *lockPath = [dir stringByAppendingPathComponent:@".com.spark.SneakyCam.migrate.lock"];
        int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR, 0644);
        if (fd >= 0) flock(fd, LOCK_EX);
        @try {
            if (SCExists(marker)) return;
            if (!SCExists(current)) {
                NSMutableArray *candidates = [NSMutableArray arrayWithObjects:
                                              @"/var/mobile/Library/Preferences/com.spark.SneakyCam.plist",
                                              @"/var/jb/var/mobile/Library/Preferences/com.spark.SneakyCam.plist", nil];
                for (NSString *name in ([fm contentsOfDirectoryAtPath:SCAppGroups error:nil] ?: @[])) {
                    if ([name hasPrefix:@".jbroot-"]) {
                        [candidates addObject:[[SCAppGroups stringByAppendingPathComponent:name]
                            stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.spark.SneakyCam.plist"]];
                    }
                }
                NSString *latest = nil; NSDate *latestDate = NSDate.distantPast;
                for (NSString *p in candidates) {
                    if (SCExists(p) && [SCDate(p) compare:latestDate] == NSOrderedDescending) {
                        latest = p; latestDate = SCDate(p);
                    }
                }
                if (latest) {
                    NSString *tmp = [current stringByAppendingFormat:@".migrate-%d", getpid()];
                    [fm removeItemAtPath:tmp error:nil];
                    if ([fm copyItemAtPath:latest toPath:tmp error:nil]) {
                        rename(tmp.fileSystemRepresentation, current.fileSystemRepresentation);
                    }
                    [fm removeItemAtPath:tmp error:nil];
                }
            }
            [fm createFileAtPath:marker contents:[NSData data] attributes:nil];
        } @finally {
            if (fd >= 0) { flock(fd, LOCK_UN); close(fd); }
        }
    });
}

// 偏好快照缓存：mtime+大小未变直接返回缓存，只 stat 一次。
static NSDictionary *SCCachedPrefs;
static NSTimeInterval SCCachedMtime;
static unsigned long long SCCachedSize;
static NSLock *SCCacheLock;

static void SCStatPrefs(NSString *path, NSTimeInterval *mtime, unsigned long long *size) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) == 0) {
        *mtime = (NSTimeInterval)st.st_mtimespec.tv_sec + st.st_mtimespec.tv_nsec / 1e9;
        *size = (unsigned long long)st.st_size;
    } else { *mtime = 0; *size = 0; }
}

NSDictionary *SCReadPreferences(void) {
    SCMigratePreferencesIfNeeded();
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SCCacheLock = [[NSLock alloc] init]; });
    NSString *path = SCPreferencePath();
    NSTimeInterval mtime; unsigned long long size;
    SCStatPrefs(path, &mtime, &size);
    [SCCacheLock lock];
    if (SCCachedPrefs && mtime == SCCachedMtime && size == SCCachedSize) {
        NSDictionary *cached = SCCachedPrefs;
        [SCCacheLock unlock];
        return cached;
    }
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:path] ?: @{};
    SCCachedPrefs = prefs;
    SCCachedMtime = mtime;
    SCCachedSize = size;
    [SCCacheLock unlock];
    return prefs;
}

void SCWritePreference(NSString *key, id value) {
    NSMutableDictionary *p = [SCReadPreferences() mutableCopy];
    if (value) p[key] = value; else [p removeObjectForKey:key];
    NSString *path = SCPreferencePath();
    [p writeToFile:path atomically:YES];
    NSTimeInterval mtime; unsigned long long size;
    SCStatPrefs(path, &mtime, &size);
    [SCCacheLock lock];
    SCCachedPrefs = [p copy];
    SCCachedMtime = mtime;
    SCCachedSize = size;
    [SCCacheLock unlock];
}

// ---- Darwin 动作通知一次性授权文件 ----
// Darwin 通知任何进程可发且不带发送方信息。合法调用方在偏好目录旁的
// 0700 目录里落一个 0600 一次性文件（动作名+时间戳+随机 nonce，tmp+rename
// 原子发布），再发通知；SpringBoard 侧 rename 原子消费、校验属主/权限/
// 动作/5 秒时效后才执行。外部裸触发没有授权文件，直接失效；音量键走
// 进程内手势路径不经通知，不受影响。每次动作一个独立文件，快速连点
// 不同动作互不覆盖。
static NSString *SCActionAuthDir(void) {
    return [[SCPreferencePath() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@".com.spark.SneakyCam.action-auth.d"];
}

static BOOL SCActionNameValid(NSString *action) {
    return [action isEqualToString:@"takephoto"] ||
           [action isEqualToString:@"startstopvideo"] ||
           [action isEqualToString:@"switchcamera"] ||
           [action isEqualToString:@"toggleflashlight"];
}

void SCPostAuthorizedAction(NSString *action) {
    if (!SCActionNameValid(action)) return;
    SCMigratePreferencesIfNeeded();
    NSString *dir = SCActionAuthDir();
    mkdir(dir.fileSystemRepresentation, 0700);
    chmod(dir.fileSystemRepresentation, 0700);
    unsigned char raw[16];
    arc4random_buf(raw, sizeof(raw));
    NSMutableString *nonce = [NSMutableString stringWithCapacity:32];
    for (NSUInteger i = 0; i < sizeof(raw); i++) [nonce appendFormat:@"%02x", raw[i]];
    NSString *body = [NSString stringWithFormat:@"%@\n%f\n%@\n",
                      action, NSDate.date.timeIntervalSince1970, nonce];
    NSString *tmpPath = [dir stringByAppendingPathComponent:
                         [NSString stringWithFormat:@".tmp-%d-%@", getpid(), nonce]];
    NSString *authPath = [dir stringByAppendingPathComponent:nonce];
    int fd = open(tmpPath.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd >= 0) {
        NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
        ssize_t written = write(fd, data.bytes, data.length);
        close(fd);
        if (written != (ssize_t)data.length ||
            rename(tmpPath.fileSystemRepresentation, authPath.fileSystemRepresentation) != 0) {
            unlink(tmpPath.fileSystemRepresentation);
        }
    }
    NSString *name = [@"com.spark.SneakyCam." stringByAppendingString:action];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name, NULL, NULL, YES);
}

BOOL SCConsumeActionAuthorization(NSString *action) {
    if (!SCActionNameValid(action)) return NO;
    NSString *dir = SCActionAuthDir();
    NSArray<NSString *> *names = [[NSFileManager defaultManager]
                                  contentsOfDirectoryAtPath:dir error:nil];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) != 0) continue;
        // 过期残留顺手清掉，避免目录堆积；新鲜文件留给对应动作消费。
        if (now - st.st_mtimespec.tv_sec > 30) {
            unlink(path.fileSystemRepresentation);
            continue;
        }
        // 先 peek 内容匹配动作再原子 rename 消费：rename 成功者才有权执行，
        // 防同一授权被并发/重放双触发；不匹配的文件不动，等它的通知来。
        NSString *peek = [NSString stringWithContentsOfFile:path
                                                   encoding:NSUTF8StringEncoding error:nil];
        NSArray<NSString *> *peekLines = [peek componentsSeparatedByString:@"\n"];
        if (peekLines.count < 2 || ![peekLines[0] isEqualToString:action]) continue;
        NSString *consumedPath = [path stringByAppendingFormat:@".consumed-%d-%u",
                                  getpid(), arc4random()];
        if (rename(path.fileSystemRepresentation, consumedPath.fileSystemRepresentation) != 0) {
            continue; // 已被别的消费方拿走
        }
        BOOL ok = NO;
        struct stat cst;
        if (stat(consumedPath.fileSystemRepresentation, &cst) == 0 &&
            cst.st_uid == geteuid() && (cst.st_mode & 077) == 0) {
            NSString *body = [NSString stringWithContentsOfFile:consumedPath
                                                       encoding:NSUTF8StringEncoding error:nil];
            NSArray<NSString *> *lines = [body componentsSeparatedByString:@"\n"];
            if (lines.count >= 2 && [lines[0] isEqualToString:action]) {
                NSTimeInterval issued = lines[1].doubleValue;
                ok = issued > 0 && fabs(now - issued) <= 5.0;
            }
        }
        unlink(consumedPath.fileSystemRepresentation);
        return ok;
    }
    return NO;
}
