#import "SCPaths.h"
#import <sys/stat.h>
#import <sys/file.h>
#import <fcntl.h>
#import <unistd.h>
#import <dispatch/dispatch.h>

static NSString * const SCDomain = @"com.spark.SneakyCam.plist";
static NSString * const SCAppGroups = @"/var/mobile/Containers/Shared/AppGroup";

static BOOL SCExists(NSString *p) { return [[NSFileManager defaultManager] fileExistsAtPath:p]; }
static NSDate *SCDate(NSString *p) { return [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil] fileModificationDate] ?: NSDate.distantPast; }

// 旧设置页键名（PhotoEnabled/VideoEnabled）与代码读取键（Photo/Video）对齐：
// 新键缺失时继承旧键值，保留用户原开关状态；新键已存在则以新键为准。
static NSDictionary *SCNormalizedPreferences(NSDictionary *prefs) {
    if (!prefs[@"PhotoEnabled"] && !prefs[@"VideoEnabled"]) return prefs;
    NSMutableDictionary *p = [prefs mutableCopy];
    if (!p[@"Photo"] && p[@"PhotoEnabled"]) p[@"Photo"] = p[@"PhotoEnabled"];
    if (!p[@"Video"] && p[@"VideoEnabled"]) p[@"Video"] = p[@"VideoEnabled"];
    [p removeObjectForKey:@"PhotoEnabled"];
    [p removeObjectForKey:@"VideoEnabled"];
    return p;
}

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

// 迁移只跑一次：进程内 dispatch_once + 跨进程 flock + 标记文件。
// 旧实现每次读偏好都全量扫描/拷贝/删除候选文件，多进程并发会丢设置。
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
            NSMutableArray *candidates = [NSMutableArray arrayWithObjects:@"/var/mobile/Library/Preferences/com.spark.SneakyCam.plist", @"/var/jb/var/mobile/Library/Preferences/com.spark.SneakyCam.plist", nil];
            for (NSString *name in ([fm contentsOfDirectoryAtPath:SCAppGroups error:nil] ?: @[])) if ([name hasPrefix:@".jbroot-"]) [candidates addObject:[[SCAppGroups stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.spark.SneakyCam.plist"]];
            NSString *latest = SCExists(current) ? current : nil; NSDate *latestDate = latest ? SCDate(latest) : NSDate.distantPast;
            for (NSString *p in candidates) if (SCExists(p) && [SCDate(p) compare:latestDate] == NSOrderedDescending) { latest=p; latestDate=SCDate(p); }
            if (latest && ![latest isEqualToString:current]) {
                NSString *tmp = [current stringByAppendingFormat:@".migrate-%d", getpid()];
                [fm removeItemAtPath:tmp error:nil];
                if ([fm copyItemAtPath:latest toPath:tmp error:nil]) {
                    rename(tmp.fileSystemRepresentation, current.fileSystemRepresentation);
                }
                [fm removeItemAtPath:tmp error:nil];
            }
            NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:current];
            if (prefs) {
                NSDictionary *normalized = SCNormalizedPreferences(prefs);
                if (normalized != prefs) [normalized writeToFile:current atomically:YES];
            }
            if (SCExists(current)) for (NSString *p in candidates) if (![p isEqualToString:current]) [fm removeItemAtPath:p error:nil];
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
    NSDictionary *prefs = SCNormalizedPreferences([NSDictionary dictionaryWithContentsOfFile:path] ?: @{});
    SCCachedPrefs = prefs;
    SCCachedMtime = mtime;
    SCCachedSize = size;
    [SCCacheLock unlock];
    return prefs;
}

void SCWritePreference(NSString *key, id value) {
    if ([key isEqualToString:@"PhotoEnabled"]) key = @"Photo";
    else if ([key isEqualToString:@"VideoEnabled"]) key = @"Video";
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
