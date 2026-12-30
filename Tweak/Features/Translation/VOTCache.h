#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Disk cache of finished translation narrations (one mp3 per video, language and
// voice kind), so a video that was translated once plays again at once and
// without asking Yandex. Oldest-used files go first when the size limit is hit.
@interface YTKACEVOTCache : NSObject

+ (BOOL)isEnabled;
// The size limit in bytes, from the preference (100 MB to 10 GB).
+ (unsigned long long)limitBytes;

// A cached narration, or nil. Using it marks it as recently used.
+ (nullable NSURL *)cachedFileForVideoID:(NSString *)videoID
                                language:(NSString *)language
                                  lively:(BOOL)lively;

// Copies a finished narration into the cache, then trims the cache to its limit.
+ (void)storeCopyOfFile:(NSURL *)file
                videoID:(NSString *)videoID
               language:(NSString *)language
                 lively:(BOOL)lively;

+ (void)trimToLimit;
+ (unsigned long long)totalBytes;
+ (void)clear;
+ (NSString *)formattedSize:(unsigned long long)bytes;

@end

NS_ASSUME_NONNULL_END
