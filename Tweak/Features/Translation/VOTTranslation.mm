// Voice-over translation: plays Yandex's translated narration over a YouTube
// video, in sync with the player, and lowers the original sound. A port of the
// idea behind the Voice Over Translation extension / its ReVanced patch.
//
// How it works:
//   1. A video starts -> its id goes to Yandex (VOTClient).
//   2. Yandex answers with a link to the narration, immediately or after a
//      wait (new videos can take minutes). We ask again until it is ready.
//   3. The narration plays in its own AVPlayer. A short timer keeps it on the
//      video's position and rate, and pauses it with the video.
//   4. While it plays, YouTube's own sound is lowered to the chosen level.
#import "VOTClient.h"
#import "VOTAuth.h"
#import "VOTCache.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"
#import "../Playback/YouTubeVolume.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const YTKACEVOTButtonKey = @"YTKACE.Preference.VOT.Button";
static NSString *const YTKACEVOTAutoKey = @"YTKACE.Preference.VOT.Auto";
static NSString *const YTKACEVOTLanguageKey = @"YTKACE.Preference.VOT.Language";
static NSString *const YTKACEVOTOriginalVolumeKey = @"YTKACE.Preference.VOT.OriginalVolume";
static NSString *const YTKACEVOTTranslationVolumeKey = @"YTKACE.Preference.VOT.TranslationVolume";
static NSString *const YTKACEVOTLiveKey = @"YTKACE.Preference.VOT.Live";

static const NSTimeInterval YTKACEVOTGiveUpAfter = 20.0 * 60.0;
static const double YTKACEVOTMaxDrift = 0.45;
static const void *YTKACEVOTHoldAssociation = &YTKACEVOTHoldAssociation;
static const NSInteger YTKACEVOTCountdownTag = 7311;

typedef NS_ENUM(NSInteger, YTKACEVOTState) {
    YTKACEVOTStateOff,        // not translating this video
    YTKACEVOTStateWorking,    // asking Yandex / waiting for the narration
    YTKACEVOTStateLoading,    // narration link received, audio loading
    YTKACEVOTStatePlaying,    // narration ready and following the video
    YTKACEVOTStateFailed,
};

double YTKACECurrentPlaybackRate(void);

#pragma mark - Preferences

static NSString *YTKACEVOTTargetLanguage(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:YTKACEVOTLanguageKey];
    return value.length != 0 ? value : @"ru";
}

// Only the streaming fallback needs a pitch setting; the downloaded narration
// is played by AVAudioPlayer, which keeps the pitch on its own.
static NSString *YTKACEVOTPitchAlgorithm(void) {
    return AVAudioTimePitchAlgorithmSpectral;
}

static double YTKACEVOTLevel(NSString *key, double fallback) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![value respondsToSelector:@selector(doubleValue)]) return fallback;
    return MIN(1.0, MAX(0.0, [value doubleValue] / 100.0));
}

static double YTKACEVOTObjectDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return 0.0;
    double value = ((double (*)(id, SEL))objc_msgSend)(object, selector);
    return isfinite(value) ? value : 0.0;
}

#pragma mark - Volume sliders

// Two live sliders (0-100): the video's own sound while the narration plays, and
// the narration itself. Changes are saved at once and heard at once.
@interface YTKACEVOTVolumeController : UIViewController
@end

@implementation YTKACEVOTVolumeController {
    UILabel *_originalValue;
    UILabel *_translationValue;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.title = YTKACELocalized(@"Volume");
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self action:@selector(done)];
    UILabel *originalValue = nil, *translationValue = nil;
    UIView *original = [self rowWithTitle:YTKACELocalized(@"Original Volume")
                                      key:YTKACEVOTOriginalVolumeKey fallback:15.0
                                   action:@selector(originalChanged:) valueLabel:&originalValue];
    UIView *translation = [self rowWithTitle:YTKACELocalized(@"Translation Volume")
                                         key:YTKACEVOTTranslationVolumeKey fallback:100.0
                                      action:@selector(translationChanged:) valueLabel:&translationValue];
    _originalValue = originalValue;
    _translationValue = translationValue;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[original, translation]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 28.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:guide.topAnchor constant:24.0],
        [stack.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20.0],
        [stack.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20.0],
    ]];
}

- (UIView *)rowWithTitle:(NSString *)title
                     key:(NSString *)key
                fallback:(double)fallback
                  action:(SEL)action
              valueLabel:(UILabel *__autoreleasing *)valueLabel {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:key];
    double current = [stored respondsToSelector:@selector(doubleValue)] ? [stored doubleValue] : fallback;
    current = MIN(100.0, MAX(0.0, current));

    UILabel *caption = [UILabel new];
    caption.text = title;
    caption.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    UILabel *value = [UILabel new];
    value.text = [NSString stringWithFormat:@"%.0f%%", current];
    value.font = [UIFont monospacedDigitSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    value.textColor = UIColor.secondaryLabelColor;
    value.textAlignment = NSTextAlignmentRight;
    [value setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    *valueLabel = value;

    UISlider *slider = [UISlider new];
    slider.minimumValue = 0.0f;
    slider.maximumValue = 100.0f;
    slider.value = (float)current;
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];

    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[caption, value]];
    heading.axis = UILayoutConstraintAxisHorizontal;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[heading, slider]];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 10.0;
    return row;
}

- (void)store:(NSString *)key value:(double)value label:(UILabel *)label {
    const double rounded = round(value);
    label.text = [NSString stringWithFormat:@"%.0f%%", rounded];
    YTKACESetPreferenceObject(key, @(rounded));
}

- (void)originalChanged:(UISlider *)slider {
    [self store:YTKACEVOTOriginalVolumeKey value:slider.value label:_originalValue];
}

- (void)translationChanged:(UISlider *)slider {
    [self store:YTKACEVOTTranslationVolumeKey value:slider.value label:_translationValue];
}

- (void)done {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Coordinator

@interface YTKACEVOTCoordinator : NSObject
+ (instancetype)sharedCoordinator;
@property(nonatomic, weak) UIButton *button;
- (void)videoActivated:(id)controller videoID:(NSString *)videoID;
- (void)buttonTapped;
- (void)buttonHeld:(UILongPressGestureRecognizer *)recognizer;
- (void)refreshButton;
@end

@implementation YTKACEVOTCoordinator {
    __weak id _controller;
    NSString *_videoID;
    YTKACEVOTState _state;
    BOOL _enabledForVideo;
    NSUInteger _generation;
    NSDate *_startedAt;
    NSInteger _failureCount;
    BOOL _failedAudioSent;
    NSString *_sourceLanguage;
    NSURL *_audioURL;
    AVPlayer *_audioPlayer;
    NSTimer *_timer;
    BOOL _seeking;
    BOOL _ducked;
    BOOL _announcedWaiting;
    BOOL _announcedPlaying;
    BOOL _requestLively;
    AVAudioPlayer *_filePlayer;
    NSURL *_localFile;
    BOOL _localFileCached;      // _localFile lives in the cache: never delete it
    BOOL _cacheEligible;        // the narration being loaded is complete and may be cached
    NSString *_cacheVideoID;
    NSString *_cacheLanguage;
    BOOL _cacheLively;
    BOOL _audioFinal;
    CFTimeInterval _lastDownloadAt;
    NSUInteger _attachCounter;
    NSURLSessionDownloadTask *_downloadTask;
    BOOL _announcedFastRate;
    NSInteger _driftTicks;
    CFTimeInterval _lastSeekAt;
    NSDate *_etaDate;
    NSTimer *_countdownTimer;
}

+ (instancetype)sharedCoordinator {
    static YTKACEVOTCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ coordinator = [YTKACEVOTCoordinator new]; });
    return coordinator;
}

- (BOOL)featureOn {
    return YTKACEFeatureEnabled(YTKACEVOTButtonKey);
}

#pragma mark Lifecycle

- (void)videoActivated:(id)controller videoID:(NSString *)videoID {
    if (![self featureOn] || videoID.length == 0) {
        if (_state != YTKACEVOTStateOff) [self stop];
        return;
    }
    // an ad is not the video: leave the narration as it is
    if ([self controllerShowsAd:controller]) return;
    // activation can repeat for the same video (quality changes)
    if (controller == _controller && [videoID isEqualToString:_videoID] && _state != YTKACEVOTStateOff) return;
    [self stop];
    _controller = controller;
    _videoID = [videoID copy];
    _enabledForVideo = YTKACEFeatureEnabled(YTKACEVOTAutoKey);
    if (YTKACEPlayerIsShorts(controller) || YTKACEQueueVideoIsLive(videoID, controller)) {
        _enabledForVideo = NO;
    }
    [self refreshButton];
    if (_enabledForVideo) [self start];
}

- (void)start {
    if (_videoID.length == 0 || _controller == nil) return;
    if (YTKACEPlayerIsShorts(_controller) || YTKACEQueueVideoIsLive(_videoID, _controller)) {
        YTKACEShowNotice(YTKACELocalized(@"Translation works for regular videos only"));
        return;
    }
    _generation++;
    _enabledForVideo = YES;
    _state = YTKACEVOTStateWorking;
    _startedAt = NSDate.date;
    _failureCount = 0;
    _failedAudioSent = NO;
    _announcedWaiting = NO;
    _announcedPlaying = NO;
    _announcedFastRate = NO;
    _etaDate = nil;
    _sourceLanguage = @"en";
    [self refreshButton];
    // a narration made before plays at once, without asking Yandex
    NSURL *cached = [YTKACEVOTCache cachedFileForVideoID:_videoID
                                                language:YTKACEVOTTargetLanguage()
                                                  lively:[self liveTokenAnnouncing:NO] != nil];
    if (cached != nil && [self playCachedFile:cached]) return;
    [self startCountdownTimer];
    [self requestFirst:YES generation:_generation];
}

// A Yandex account token when live voices are wanted and possible: they need a
// sign-in and are only offered for Russian.
- (NSString *)liveTokenAnnouncing:(BOOL)announce {
    if (!YTKACEFeatureEnabled(YTKACEVOTLiveKey) || ![YTKACEVOTTargetLanguage() isEqualToString:@"ru"]) return nil;
    NSString *token = YTKACEVOTAuth.token;
    if (token == nil && announce) {
        YTKACEShowNotice(YTKACELocalized(@"Sign in to Yandex for live voices"));
    }
    return token;
}

- (BOOL)playCachedFile:(NSURL *)file {
    // Read the whole narration into memory: playback then never depends on the
    // file, so clearing or trimming the cache cannot pull it out from under the
    // player. (A narration is a few megabytes.)
    NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingUncached error:nil];
    AVAudioPlayer *player = data.length != 0
        ? [[AVAudioPlayer alloc] initWithData:data fileTypeHint:AVFileTypeMPEGLayer3 error:nil]
        : nil;
    if (player == nil || ![self narrationLooksComplete:player.duration]) {
        // unreadable or only a part of the video: drop it and translate again
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        return NO;
    }
    YTKACEDebugLog(@"vot", @"playing cached narration for %@", _videoID);
    player.enableRate = YES;
    player.volume = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
    [player prepareToPlay];
    _filePlayer = player;
    _localFile = nil;
    _localFileCached = NO;
    _cacheEligible = NO;
    _driftTicks = 0;
    _state = YTKACEVOTStateLoading;
    [self refreshButton];
    [self ensureTimer];
    return YES;
}

// Ends everything for the current video and gives the original its volume back.
- (void)stop {
    _generation++;
    [_timer invalidate];
    _timer = nil;
    [_countdownTimer invalidate];
    _countdownTimer = nil;
    _etaDate = nil;
    [_downloadTask cancel];
    _downloadTask = nil;
    [_filePlayer stop];
    _filePlayer = nil;
    if (_localFile != nil && !_localFileCached) [NSFileManager.defaultManager removeItemAtURL:_localFile error:nil];
    _localFile = nil;
    _localFileCached = NO;
    _cacheEligible = NO;
    _audioFinal = NO;
    [_audioPlayer pause];
    [_audioPlayer replaceCurrentItemWithPlayerItem:nil];
    _audioPlayer = nil;
    _audioURL = nil;
    _seeking = NO;
    [self restoreVolume];
    _state = YTKACEVOTStateOff;
    [self refreshButton];
}

- (void)fail:(NSString *)reason {
    YTKACEDebugLog(@"vot", @"failed: %@", reason);
    [self stop];
    _state = YTKACEVOTStateFailed;
    [self refreshButton];
    YTKACEShowNotice(reason.length != 0 ? reason : YTKACELocalized(@"Translation failed"));
}

#pragma mark Yandex requests

- (void)requestFirst:(BOOL)first generation:(NSUInteger)generation {
    NSString *videoID = _videoID;
    double duration = YTKACEVOTObjectDouble(_controller, @"currentVideoTotalMediaTime");
    NSString *token = [self liveTokenAnnouncing:first];
    _requestLively = token != nil;
    __weak YTKACEVOTCoordinator *weakSelf = self;
    [YTKACEVOTClient.sharedClient translateVideoID:videoID
                                          duration:duration
                                    sourceLanguage:_sourceLanguage
                                    targetLanguage:YTKACEVOTTargetLanguage()
                                      firstRequest:YES
                                        oauthToken:token
                                        completion:^(YTKACEVOTResult *result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEVOTCoordinator *strongSelf = weakSelf;
            if (strongSelf == nil || generation != strongSelf->_generation) return;
            [strongSelf handleResult:result error:error generation:generation];
        });
    }];
}

- (void)requestAgainAfter:(NSTimeInterval)delay generation:(NSUInteger)generation {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YTKACEVOTCoordinator *strongSelf = weakSelf;
        if (strongSelf == nil || generation != strongSelf->_generation) return;
        [strongSelf requestFirst:NO generation:generation];
    });
}

- (void)handleResult:(YTKACEVOTResult *)result error:(NSError *)error generation:(NSUInteger)generation {
    if (error != nil && error.code == 401 && _requestLively) {
        // the Yandex sign-in ran out: carry on with the standard voices
        [YTKACEVOTAuth signOut];
        _requestLively = NO;
        YTKACEShowNotice(YTKACELocalized(@"Yandex sign-in expired, using standard voices"));
        [self requestAgainAfter:0.5 generation:generation];
        return;
    }
    if (error != nil || result == nil) {
        _failureCount++;
        if (_failureCount > 3) {
            [self fail:error.localizedDescription ?: YTKACELocalized(@"Translation failed")];
            return;
        }
        [self requestAgainAfter:3.0 * _failureCount generation:generation];
        return;
    }
    _failureCount = 0;
    if (result.remainingSeconds > 0 && result.status != YTKACEVOTStatusFinished) {
        _etaDate = [NSDate dateWithTimeIntervalSinceNow:result.remainingSeconds];
    } else if (result.status == YTKACEVOTStatusFinished) {
        _etaDate = nil;
    }

    if ([NSDate.date timeIntervalSinceDate:_startedAt] > YTKACEVOTGiveUpAfter) {
        [self fail:YTKACELocalized(@"Translation took too long")];
        return;
    }

    // Poll again after the time Yandex names (5 to 60 seconds), as the Voice Over
    // Translation extension does.
    const NSTimeInterval pause = MIN(MAX((NSTimeInterval)result.remainingSeconds, 5.0), 60.0);
    switch (result.status) {
        case YTKACEVOTStatusFinished:
            if (result.audioURL.length == 0) {
                [self fail:YTKACELocalized(@"Translation failed")];
                return;
            }
            [self attachAudioURL:[NSURL URLWithString:result.audioURL] final:YES];
            return;
        case YTKACEVOTStatusWaiting:
        case YTKACEVOTStatusLongWaiting:
        case YTKACEVOTStatusPartContent:
            // A part of the narration may already be offered. It is not played:
            // only the complete narration is, so it never ends midway.
            [self announceWaiting:result.remainingSeconds];
            [self requestAgainAfter:pause generation:generation];
            return;
        case YTKACEVOTStatusAudioRequested: {
            [self announceWaiting:result.remainingSeconds];
            if (_failedAudioSent || result.translationID.length == 0) {
                [self requestAgainAfter:pause generation:generation];
                return;
            }
            _failedAudioSent = YES;
            __weak YTKACEVOTCoordinator *weakSelf = self;
            [YTKACEVOTClient.sharedClient sendFailedAudioForVideoID:_videoID
                                                      translationID:result.translationID
                                                         completion:^(NSError *sendError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTKACEVOTCoordinator *strongSelf = weakSelf;
                    if (strongSelf == nil || generation != strongSelf->_generation) return;
                    if (sendError != nil) YTKACEDebugLog(@"vot", @"failed-audio send: %@", sendError);
                    [strongSelf requestAgainAfter:pause generation:generation];
                });
            }];
            return;
        }
        case YTKACEVOTStatusSessionRequired:
            [self fail:YTKACELocalized(@"Yandex needs a sign-in for this video")];
            return;
        case YTKACEVOTStatusFailed:
        default:
            [self fail:result.message.length != 0 ? result.message : YTKACELocalized(@"Yandex could not translate this video")];
            return;
    }
}

- (void)announceWaiting:(NSInteger)remaining {
    if (_announcedWaiting) return;
    _announcedWaiting = YES;
    NSString *text = remaining > 60
        ? [NSString stringWithFormat:YTKACELocalized(@"Translating, about %ld min"), (long)((remaining + 59) / 60)]
        : YTKACELocalized(@"Translating, please wait");
    YTKACEShowNotice(text);
}

#pragma mark Narration playback

// The narration is downloaded and played from a file: AVAudioPlayer changes the
// speed without changing the pitch, and a local file keeps the sync exact.
// If that fails the narration is streamed instead.
- (void)attachAudioURL:(NSURL *)url final:(BOOL)final {
    if (url == nil) return;
    if ([url isEqual:_audioURL]) {
        // Yandex can keep the same link while the narration behind it grows. Fetch
        // it again once it is complete, and now and then while it is partial.
        const BOOL becameFinal = final && !_audioFinal;
        const BOOL partialMayHaveGrown = !final && CACurrentMediaTime() - _lastDownloadAt > 30.0;
        if (!becameFinal && !partialMayHaveGrown) return;
    }
    _audioURL = url;
    _audioFinal = final;
    _lastDownloadAt = CACurrentMediaTime();
    // only a complete narration is worth keeping, and only one downloaded after
    // Yandex called it complete
    _cacheEligible = final && YTKACEVOTCache.isEnabled;
    _cacheVideoID = [_videoID copy];
    _cacheLanguage = YTKACEVOTTargetLanguage();
    _cacheLively = _requestLively;
    if (_filePlayer == nil && _audioPlayer == nil) {
        _state = YTKACEVOTStateLoading;
        [self refreshButton];
    }
    [self ensureTimer];
    [_downloadTask cancel];
    const NSUInteger generation = _generation;
    const NSUInteger attachID = ++_attachCounter;
    __weak YTKACEVOTCoordinator *weakSelf = self;
    // never answered from the URL cache: a stale partial file would come back
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    _downloadTask = [NSURLSession.sharedSession downloadTaskWithRequest:request
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSURL *local = nil;
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 200;
        if (location != nil && error == nil && status == 200) {
            NSString *name = [NSString stringWithFormat:@"ytkace-vot-%@.mp3", NSUUID.UUID.UUIDString];
            NSURL *destination = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
            if ([NSFileManager.defaultManager moveItemAtURL:location toURL:destination error:nil]) local = destination;
        }
        const BOOL cancelled = error != nil && error.code == NSURLErrorCancelled;
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEVOTCoordinator *strongSelf = weakSelf;
            // a newer download took over (or the video changed): this one is stale
            if (cancelled || strongSelf == nil || generation != strongSelf->_generation ||
                attachID != strongSelf->_attachCounter || ![url isEqual:strongSelf->_audioURL]) {
                if (local != nil) [NSFileManager.defaultManager removeItemAtURL:local error:nil];
                return;
            }
            [strongSelf audioDownloaded:local url:url];
        });
    }];
    [_downloadTask resume];
}

// A narration much shorter than its video is only a part of it.
- (BOOL)narrationLooksComplete:(NSTimeInterval)narrationLength {
    const double videoLength = YTKACEVOTObjectDouble(_controller, @"currentVideoTotalMediaTime");
    if (videoLength < 60.0) return YES;   // too short to judge
    return narrationLength >= videoLength * 0.9;
}

- (void)ensureTimer {
    if (_timer != nil) return;
    _timer = [NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    _timer.tolerance = 0.05;
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)audioDownloaded:(NSURL *)local url:(NSURL *)url {
    AVAudioPlayer *player = nil;
    if (local != nil) player = [[AVAudioPlayer alloc] initWithContentsOfURL:local error:nil];
    if (player == nil) {
        YTKACEDebugLog(@"vot", @"file playback unavailable, streaming instead");
        if (local != nil) [NSFileManager.defaultManager removeItemAtURL:local error:nil];
        [self attachStreamingURL:url];
        return;
    }
    player.enableRate = YES;
    player.volume = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
    [player prepareToPlay];
    if (_cacheEligible) {
        _cacheEligible = NO;
        if ([self narrationLooksComplete:player.duration]) {
            [YTKACEVOTCache storeCopyOfFile:local videoID:_cacheVideoID language:_cacheLanguage lively:_cacheLively];
        } else {
            YTKACEDebugLog(@"vot", @"narration shorter than the video, not cached");
        }
    }
    // a longer narration replaces a partial one
    [_filePlayer stop];
    if (_localFile != nil && !_localFileCached) [NSFileManager.defaultManager removeItemAtURL:_localFile error:nil];
    _localFileCached = NO;
    [_audioPlayer pause];
    [_audioPlayer replaceCurrentItemWithPlayerItem:nil];
    _audioPlayer = nil;
    _filePlayer = player;
    _localFile = local;
    _driftTicks = 0;
}

// Fallback: stream the narration with AVPlayer.
- (void)attachStreamingURL:(NSURL *)url {
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    // keep the voice natural at the video's speed
    item.audioTimePitchAlgorithm = YTKACEVOTPitchAlgorithm();
    if (_audioPlayer == nil) {
        _audioPlayer = [[AVPlayer alloc] init];
        // the narration must not be scaled by YouTube's own volume level
        YTKACEYouTubeVolumeIgnore(_audioPlayer);
        _audioPlayer.volume = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
        _audioPlayer.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    }
    [_audioPlayer replaceCurrentItemWithPlayerItem:item];
    _seeking = NO;
    _state = YTKACEVOTStateLoading;
    [self refreshButton];
    [self ensureTimer];
}

- (BOOL)controllerIsPlaying:(id)controller {
    SEL stateSelector = NSSelectorFromString(@"playerState");
    if (![controller respondsToSelector:stateSelector]) return YES;
    // playerState 3 is playing, the way the rest of YTKACE reads it
    return ((long long (*)(id, SEL))objc_msgSend)(controller, stateSelector) == 3;
}

- (BOOL)controllerShowsAd:(id)controller {
    SEL selector = NSSelectorFromString(@"isPlayingAd");
    if (![controller respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(controller, selector);
}

// Runs four times a second while a narration exists.
- (void)tick {
    id controller = _controller;
    if (controller == nil) {
        [self stop];
        return;
    }
    if (_filePlayer != nil) {
        [self tickFilePlayer:controller];
        return;
    }
    if (_audioPlayer == nil) return;   // the narration is still downloading
    AVPlayerItem *item = _audioPlayer.currentItem;
    if (item.status == AVPlayerItemStatusFailed) {
        [self fail:YTKACELocalized(@"Could not load the translated audio")];
        return;
    }
    if (item.status != AVPlayerItemStatusReadyToPlay) return;
    NSString *pitchAlgorithm = YTKACEVOTPitchAlgorithm();
    if (![item.audioTimePitchAlgorithm isEqualToString:pitchAlgorithm]) {
        item.audioTimePitchAlgorithm = pitchAlgorithm;
    }

    if (_state != YTKACEVOTStatePlaying) {
        _state = YTKACEVOTStatePlaying;
        [self refreshButton];
        if (!_announcedPlaying) {
            _announcedPlaying = YES;
            YTKACEShowNotice(YTKACELocalized(@"Translation on"));
        }
    }
    [self duckOriginal];

    if (![self controllerIsPlaying:controller] || [self controllerShowsAd:controller]) {
        if (_audioPlayer.rate != 0.0f) [_audioPlayer pause];
        return;
    }
    if (_seeking) return;

    const double videoTime = YTKACEVOTObjectDouble(controller, @"currentVideoMediaTime");
    double rate = YTKACECurrentPlaybackRate();
    if (!(rate >= 0.25 && rate <= 5.0)) rate = 1.0;
    const double audioDuration = CMTimeGetSeconds(item.duration);
    if (isfinite(audioDuration) && audioDuration > 0.0 && videoTime >= audioDuration) {
        // a partial narration ran out: wait for the full one
        if (_audioPlayer.rate != 0.0f) [_audioPlayer pause];
        return;
    }

    const double audioTime = CMTimeGetSeconds(_audioPlayer.currentTime);
    const double drift = isfinite(audioTime) ? audioTime - videoTime : 99.0;
    // At higher speeds the video clock moves further between two checks, so the
    // allowed gap grows with it. A playing narration is only re-seeked after the
    // gap holds for a while: constant re-seeking is what makes the voice stutter.
    const double tolerance = MAX(YTKACEVOTMaxDrift, 0.3 * rate);
    const BOOL notStarted = _audioPlayer.rate == 0.0f;
    if (fabs(drift) <= tolerance) {
        _driftTicks = 0;
    } else {
        _driftTicks++;
    }
    const CFTimeInterval now = CACurrentMediaTime();
    const BOOL settled = _driftTicks >= 3 && now - _lastSeekAt > 2.0;
    if (fabs(drift) > tolerance && (notStarted || settled)) {
        _driftTicks = 0;
        _lastSeekAt = now;
        _seeking = YES;
        __weak YTKACEVOTCoordinator *weakSelf = self;
        [_audioPlayer seekToTime:CMTimeMakeWithSeconds(MAX(videoTime, 0.0), 1000)
                 toleranceBefore:kCMTimeZero
                  toleranceAfter:kCMTimeZero
               completionHandler:^(__unused BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                YTKACEVOTCoordinator *strongSelf = weakSelf;
                if (strongSelf == nil) return;
                strongSelf->_seeking = NO;
                strongSelf->_audioPlayer.rate = (float)rate;
            });
        }];
        return;
    }
    if (_audioPlayer.rate == 0.0f || fabs(_audioPlayer.rate - rate) > 0.01) {
        _audioPlayer.rate = (float)rate;
    }
}

// Keeps the downloaded narration on the video's position and speed.
- (void)tickFilePlayer:(id)controller {
    AVAudioPlayer *player = _filePlayer;
    if (_state != YTKACEVOTStatePlaying) {
        _state = YTKACEVOTStatePlaying;
        [self refreshButton];
        if (!_announcedPlaying) {
            _announcedPlaying = YES;
            YTKACEShowNotice(YTKACELocalized(@"Translation on"));
        }
    }
    [self duckOriginal];

    if (![self controllerIsPlaying:controller] || [self controllerShowsAd:controller]) {
        if (player.isPlaying) [player pause];
        return;
    }
    const double videoTime = YTKACEVOTObjectDouble(controller, @"currentVideoMediaTime");
    double rate = YTKACECurrentPlaybackRate();
    if (!(rate > 0.0)) rate = 1.0;
    // AVAudioPlayer can change its speed between half and double
    if (rate > 2.0 || rate < 0.5) {
        if (player.isPlaying) [player pause];
        if (!_announcedFastRate) {
            _announcedFastRate = YES;
            YTKACEShowNotice(YTKACELocalized(@"Translation pauses above 2x speed"));
        }
        return;
    }
    if (videoTime >= player.duration) {
        if (player.isPlaying) [player pause];
        return;
    }

    const double drift = player.currentTime - videoTime;
    // see the streaming path: the gap allowed grows with the speed, and a
    // narration that is playing is only moved after the gap holds for a while
    const double tolerance = MAX(YTKACEVOTMaxDrift, 0.3 * rate);
    const BOOL notStarted = !player.isPlaying;
    if (fabs(drift) <= tolerance) {
        _driftTicks = 0;
    } else {
        _driftTicks++;
    }
    const CFTimeInterval now = CACurrentMediaTime();
    const BOOL settled = _driftTicks >= 3 && now - _lastSeekAt > 2.0;
    if (fabs(drift) > tolerance && (notStarted || settled)) {
        _driftTicks = 0;
        _lastSeekAt = now;
        player.currentTime = MAX(videoTime, 0.0);
    }
    if (!player.isPlaying) {
        [player play];
        player.rate = (float)rate;
    } else if (fabs(player.rate - rate) > 0.01) {
        player.rate = (float)rate;
    }
}

#pragma mark Original sound

- (void)duckOriginal {
    _ducked = YES;
    YTKACEYouTubeVolumeSetDuck(YTKACEVOTLevel(YTKACEVOTOriginalVolumeKey, 0.15));
    const float level = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
    _audioPlayer.volume = level;
    _filePlayer.volume = level;
}

- (void)restoreVolume {
    if (!_ducked) return;
    _ducked = NO;
    YTKACEYouTubeVolumeSetDuck(1.0);
}

#pragma mark Button

- (void)startCountdownTimer {
    if (_countdownTimer != nil) return;
    _countdownTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(updateCountdown)
                                            userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_countdownTimer forMode:NSRunLoopCommonModes];
}

// While Yandex prepares the narration the button shows the time left in place of
// its icon: m:ss from the estimate Yandex gave, an ellipsis while there is none.
- (void)updateCountdown {
    UIButton *button = self.button;
    if (button == nil) return;
    UILabel *label = (UILabel *)[button viewWithTag:YTKACEVOTCountdownTag];
    const BOOL waiting = _state == YTKACEVOTStateWorking || _state == YTKACEVOTStateLoading;
    if (!waiting) {
        label.hidden = YES;
        button.imageView.alpha = 1.0;
        [_countdownTimer invalidate];
        _countdownTimer = nil;
        return;
    }
    if (label == nil) {
        label = [[UILabel alloc] initWithFrame:button.bounds];
        label.tag = YTKACEVOTCountdownTag;
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightBold];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.6;
        label.userInteractionEnabled = NO;
        [button addSubview:label];
    }
    NSString *text = @"\u2026";
    if (_state == YTKACEVOTStateWorking && _etaDate != nil) {
        const long left = (long)ceil(_etaDate.timeIntervalSinceNow);
        if (left > 0) text = [NSString stringWithFormat:@"%ld:%02ld", left / 60, left % 60];
    }
    label.text = text;
    label.textColor = button.tintColor;
    label.hidden = NO;
    button.imageView.alpha = 0.0;
}

- (void)refreshButton {
    UIButton *button = self.button;
    if (button == nil) return;
    button.hidden = ![self featureOn];
    switch (_state) {
        case YTKACEVOTStatePlaying: button.tintColor = UIColor.systemGreenColor; break;
        case YTKACEVOTStateWorking:
        case YTKACEVOTStateLoading: button.tintColor = UIColor.systemOrangeColor; break;
        case YTKACEVOTStateFailed: button.tintColor = UIColor.systemRedColor; break;
        default: button.tintColor = UIColor.whiteColor; break;
    }
    [self updateCountdown];
}

- (void)buttonTapped {
    if (_controller == nil || _videoID.length == 0) {
        YTKACEShowNotice(YTKACELocalized(@"Open a video first"));
        return;
    }
    if (_state == YTKACEVOTStateOff || _state == YTKACEVOTStateFailed) {
        [self start];
    } else {
        _enabledForVideo = NO;
        [self stop];
    }
}

- (void)buttonHeld:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self presentSettingsFrom:self.button];
}

#pragma mark Settings sheets

- (void)presentSettingsFrom:(UIView *)source {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    BOOL automatic = YTKACEFeatureEnabled(YTKACEVOTAutoKey);
    NSArray<NSDictionary *> *entries = @[
        @{@"title": YTKACELocalized(@"Translate Every Video"),
          @"check": @(automatic),
          @"handler": [^{
              YTKACESetPreference(YTKACEVOTAutoKey, !automatic);
          } copy]},
        @{@"title": YTKACELocalized(@"Live Voices"),
          @"check": @(YTKACEFeatureEnabled(YTKACEVOTLiveKey)),
          @"handler": [^{
              YTKACEVOTCoordinator *strongSelf = weakSelf;
              BOOL turnOn = !YTKACEFeatureEnabled(YTKACEVOTLiveKey);
              YTKACESetPreference(YTKACEVOTLiveKey, turnOn);
              if (turnOn && !YTKACEVOTAuth.isSignedIn) {
                  [strongSelf signInFrom:source];
              } else if (strongSelf != nil && strongSelf->_state != YTKACEVOTStateOff) {
                  [strongSelf start];
              }
          } copy]},
        @{@"title": YTKACELocalized(@"Yandex Account"),
          @"value": YTKACEVOTAuth.isSignedIn
              ? (YTKACEVOTAuth.username ?: YTKACELocalized(@"Signed in"))
              : YTKACELocalized(@"Sign In"),
          @"handler": [^{
              if (YTKACEVOTAuth.isSignedIn) {
                  [YTKACEVOTAuth signOut];
                  YTKACEShowNotice(YTKACELocalized(@"Signed out of Yandex"));
              } else {
                  [weakSelf signInFrom:source];
              }
          } copy]},
        @{@"title": YTKACELocalized(@"Language"),
          @"value": [self languageName:YTKACEVOTTargetLanguage()],
          @"handler": [^{ [weakSelf presentLanguageSheetFrom:source]; } copy]},
        @{@"title": YTKACELocalized(@"Volume"),
          @"value": [NSString stringWithFormat:@"%.0f%% / %.0f%%",
                     YTKACEVOTLevel(YTKACEVOTOriginalVolumeKey, 0.15) * 100.0,
                     YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0) * 100.0],
          @"handler": [^{
              // let the sheet finish closing before the next one opens
              dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                             dispatch_get_main_queue(), ^{
                  YTKACEVOTVolumeController *card = [YTKACEVOTVolumeController new];
                  UINavigationController *navigation =
                      [[UINavigationController alloc] initWithRootViewController:card];
                  navigation.modalPresentationStyle = UIModalPresentationPageSheet;
                  if (@available(iOS 15.0, *)) {
                      navigation.sheetPresentationController.detents =
                          @[UISheetPresentationControllerDetent.mediumDetent];
                  }
                  [YTKACEVOTAuth.topViewController presentViewController:navigation animated:YES completion:nil];
              });
          } copy]},
    ];
    YTKACEPresentNativeSheet(YTKACELocalized(@"Voice-Over Translation"), nil, source, entries);
}

- (void)signInFrom:(__unused UIView *)source {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    [YTKACEVOTAuth presentSignInFrom:nil completion:^(NSString *error) {
        if (error != nil) {
            YTKACEShowNotice(error);
            return;
        }
        YTKACEShowNotice(YTKACELocalized(@"Signed in to Yandex"));
        YTKACEVOTCoordinator *strongSelf = weakSelf;
        // restart so the live voice replaces the standard one
        if (strongSelf != nil && strongSelf->_state != YTKACEVOTStateOff) [strongSelf start];
    }];
}

- (NSString *)languageName:(NSString *)code {
    if ([code isEqualToString:@"en"]) return @"English";
    if ([code isEqualToString:@"kk"]) return @"Қазақша";
    return @"Русский";
}

- (void)presentLanguageSheetFrom:(UIView *)source {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *code in @[@"ru", @"en", @"kk"]) {
        [entries addObject:@{
            @"title": [self languageName:code],
            @"check": @([YTKACEVOTTargetLanguage() isEqualToString:code]),
            @"handler": [^{
                YTKACESetPreferenceObject(YTKACEVOTLanguageKey, code);
                YTKACEVOTCoordinator *strongSelf = weakSelf;
                // a different language is a different narration
                if (strongSelf != nil && strongSelf->_state != YTKACEVOTStateOff) [strongSelf start];
            } copy],
        }];
    }
    YTKACEPresentNativeSheet(YTKACELocalized(@"Language"), nil, source, entries);
}

@end

#pragma mark - Entry points

void YTKACEVOTVideoActivated(id controller, NSString *videoID) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [YTKACEVOTCoordinator.sharedCoordinator videoActivated:controller videoID:videoID];
    });
}

void YTKACEInstallVOTHooks(void) {
    // the limit may have been lowered since the last run
    [YTKACEVOTCache trimToLimit];
    YTKACERegisterOverlayConfigurator(@"vot", ^(__unused UIView *overlay, UIStackView *stack) {
        YTKACEVOTCoordinator *coordinator = YTKACEVOTCoordinator.sharedCoordinator;
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE VOT", @"globe",
                                               coordinator, @selector(buttonTapped));
        if (objc_getAssociatedObject(button, YTKACEVOTHoldAssociation) == nil) {
            objc_setAssociatedObject(button, YTKACEVOTHoldAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UILongPressGestureRecognizer *hold =
                [[UILongPressGestureRecognizer alloc] initWithTarget:coordinator action:@selector(buttonHeld:)];
            hold.minimumPressDuration = 0.45;
            [button addGestureRecognizer:hold];
        }
        coordinator.button = button;
        [coordinator refreshButton];
    });
}
