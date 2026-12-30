#import "VOTCache.h"
#import "../Downloads/DownloadLog.h"

static NSString *const YTKACEVOTCacheEnabledKey = @"YTKACE.Preference.VOT.Cache";
static NSString *const YTKACEVOTCacheLimitKey = @"YTKACE.Preference.VOT.CacheLimit";
static const double YTKACEVOTCacheMinMegabytes = 100.0;
static const double YTKACEVOTCacheMaxMegabytes = 10000.0;
static const double YTKACEVOTCacheDefaultMegabytes = 1000.0;

static dispatch_queue_t YTKACEVOTCacheQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ queue = dispatch_queue_create("ytkace.vot.cache", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSURL *YTKACEVOTCacheDirectory(void) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *directory = [[caches URLByAppendingPathComponent:@"YTKACE" isDirectory:YES]
                        URLByAppendingPathComponent:@"VOT" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
                                            attributes:nil error:nil];
    return directory;
}

// Video ids are plain, but nothing odd should ever reach a file name.
static NSString *YTKACEVOTCacheName(NSString *videoID, NSString *language, BOOL lively) {
    NSCharacterSet *unsafe = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    NSString *safeID = [[videoID componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@""];
    NSString *safeLanguage = [[language componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@""];
    return [NSString stringWithFormat:@"%@_%@_%@_v2.mp3", safeID, safeLanguage, lively ? @"live" : @"std"];
}

@implementation YTKACEVOTCache

+ (BOOL)isEnabled {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:YTKACEVOTCacheEnabledKey];
    return value == nil ? YES : [value boolValue];
}

+ (unsigned long long)limitBytes {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:YTKACEVOTCacheLimitKey];
    double megabytes = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : YTKACEVOTCacheDefaultMegabytes;
    megabytes = MIN(YTKACEVOTCacheMaxMegabytes, MAX(YTKACEVOTCacheMinMegabytes, megabytes));
    return (unsigned long long)(megabytes * 1000.0 * 1000.0);
}

+ (NSURL *)cachedFileForVideoID:(NSString *)videoID language:(NSString *)language lively:(BOOL)lively {
    if (videoID.length == 0 || ![self isEnabled]) return nil;
    NSURL *file = [YTKACEVOTCacheDirectory() URLByAppendingPathComponent:YTKACEVOTCacheName(videoID, language, lively)];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil];
    if ([attributes fileSize] == 0) return nil;
    // used just now: it goes to the back of the queue for removal
    [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: NSDate.date}
                                   ofItemAtPath:file.path error:nil];
    return file;
}

+ (void)storeCopyOfFile:(NSURL *)file videoID:(NSString *)videoID language:(NSString *)language lively:(BOOL)lively {
    if (file == nil || videoID.length == 0 || ![self isEnabled]) return;
    dispatch_async(YTKACEVOTCacheQueue(), ^{
        NSFileManager *manager = NSFileManager.defaultManager;
        NSURL *destination = [YTKACEVOTCacheDirectory()
            URLByAppendingPathComponent:YTKACEVOTCacheName(videoID, language, lively)];
        // copy beside it first so a half-written file is never picked up
        NSURL *partial = [destination URLByAppendingPathExtension:@"part"];
        [manager removeItemAtURL:partial error:nil];
        if (![manager copyItemAtURL:file toURL:partial error:nil]) return;
        [manager removeItemAtURL:destination error:nil];
        if (![manager moveItemAtURL:partial toURL:destination error:nil]) {
            [manager removeItemAtURL:partial error:nil];
            return;
        }
        YTKACEDebugLog(@"vot", @"cached narration for %@", videoID);
        [self trimLocked];
    });
}

// Files with sizes and last-use dates; the .part leftovers of a crash are
// listed too, so they get cleaned up like everything else.
+ (NSArray<NSDictionary *> *)entries {
    NSArray<NSURL *> *urls = [NSFileManager.defaultManager contentsOfDirectoryAtURL:YTKACEVOTCacheDirectory()
        includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLContentModificationDateKey]
                           options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSNumber *size = nil;
        NSDate *date = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        [url getResourceValue:&date forKey:NSURLContentModificationDateKey error:nil];
        [entries addObject:@{@"url": url, @"size": size ?: @0, @"date": date ?: NSDate.distantPast}];
    }
    return entries;
}

+ (void)trimLocked {
    NSMutableArray<NSDictionary *> *entries = [[self entries] mutableCopy];
    // files from an older version may hold partial narrations, and .part files
    // are leftovers: neither is ever used, so remove them
    for (NSDictionary *entry in [entries copy]) {
        NSString *name = [(NSURL *)entry[@"url"] lastPathComponent];
        if (![name hasSuffix:@"_v2.mp3"]) {
            [NSFileManager.defaultManager removeItemAtURL:entry[@"url"] error:nil];
            [entries removeObject:entry];
        }
    }
    unsigned long long total = 0;
    for (NSDictionary *entry in entries) total += [entry[@"size"] unsignedLongLongValue];
    const unsigned long long limit = [self limitBytes];
    if (total <= limit) return;
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"date"] compare:right[@"date"]];
    }];
    for (NSDictionary *entry in entries) {
        if (total <= limit) break;
        if ([NSFileManager.defaultManager removeItemAtURL:entry[@"url"] error:nil]) {
            total -= MIN(total, [entry[@"size"] unsignedLongLongValue]);
        }
    }
}

+ (void)trimToLimit {
    dispatch_async(YTKACEVOTCacheQueue(), ^{ [self trimLocked]; });
}

+ (unsigned long long)totalBytes {
    __block unsigned long long total = 0;
    dispatch_sync(YTKACEVOTCacheQueue(), ^{
        for (NSDictionary *entry in [self entries]) total += [entry[@"size"] unsignedLongLongValue];
    });
    return total;
}

+ (void)clear {
    dispatch_sync(YTKACEVOTCacheQueue(), ^{
        for (NSDictionary *entry in [self entries]) {
            [NSFileManager.defaultManager removeItemAtURL:entry[@"url"] error:nil];
        }
    });
}

+ (NSString *)formattedSize:(unsigned long long)bytes {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

@end
