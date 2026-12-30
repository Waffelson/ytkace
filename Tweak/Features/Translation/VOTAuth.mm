#import "VOTAuth.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadLog.h"

#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>

// The public OAuth application of the Voice Over Translation extension.
static NSString *const YTKACEVOTClientID = @"1666fbe22f3749c581002a4f97b2592d";
static NSString *const YTKACEVOTAuthorizeURL = @"https://oauth.yandex.ru/authorize";
static NSString *const YTKACEVOTRedirectURI = @"https://oauth.yandex.ru/verification_code";
static NSString *const YTKACEVOTTokenURL = @"https://oauth.yandex.ru/token";
static NSString *const YTKACEVOTUserInfoURL = @"https://login.yandex.ru/info?format=json";
static NSString *const YTKACEVOTKeychainService = @"ytkace.vot";
static NSString *const YTKACEVOTKeychainAccount = @"yandex-account";
static NSString *const YTKACEVOTFallbackKey = @"YTKACE.VOT.Account";

#pragma mark - Storage

// token / expires (epoch seconds) / username. The keychain holds it; if the
// keychain refuses (some sideload setups), user defaults keep it instead.
static NSDictionary *YTKACEVOTLoadAccount(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: YTKACEVOTKeychainService,
        (__bridge id)kSecAttrAccount: YTKACEVOTKeychainAccount,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    NSData *data = nil;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess && result != NULL) {
        data = CFBridgingRelease(result);
    }
    if (data == nil) data = [NSUserDefaults.standardUserDefaults dataForKey:YTKACEVOTFallbackKey];
    if (data == nil) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

static void YTKACEVOTDeleteAccount(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: YTKACEVOTKeychainService,
        (__bridge id)kSecAttrAccount: YTKACEVOTKeychainAccount,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEVOTFallbackKey];
}

static void YTKACEVOTSaveAccount(NSDictionary *account) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:account options:0 error:nil];
    if (data == nil) return;
    YTKACEVOTDeleteAccount();
    NSDictionary *item = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: YTKACEVOTKeychainService,
        (__bridge id)kSecAttrAccount: YTKACEVOTKeychainAccount,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        (__bridge id)kSecValueData: data,
    };
    if (SecItemAdd((__bridge CFDictionaryRef)item, NULL) != errSecSuccess) {
        [NSUserDefaults.standardUserDefaults setObject:data forKey:YTKACEVOTFallbackKey];
    }
}

#pragma mark - PKCE helpers

static NSString *YTKACEVOTBase64URL(NSData *data) {
    NSString *text = [data base64EncodedStringWithOptions:0];
    text = [text stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    text = [text stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [text stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSString *YTKACEVOTFormEncode(NSString *value) {
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

#pragma mark - Sign-in screen

@interface YTKACEVOTLoginController : UIViewController <WKNavigationDelegate, WKUIDelegate>
@property(nonatomic, copy) void (^completion)(NSString *_Nullable error);
@end

@implementation YTKACEVOTLoginController {
    WKWebView *_web;
    UIActivityIndicatorView *_spinner;
    NSString *_state;
    NSString *_verifier;
    BOOL _finished;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.title = @"Yandex ID";
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self action:@selector(cancel)];

    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    // nothing from this sign-in page stays on the device afterwards
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    _web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:configuration];
    _web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _web.navigationDelegate = self;
    _web.UIDelegate = self;
    [self.view addSubview:_web];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.center = self.view.center;
    _spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                                UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    _spinner.hidesWhenStopped = YES;
    [self.view addSubview:_spinner];

    uint8_t random[32];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(random), random) != errSecSuccess) {
        for (size_t index = 0; index < sizeof(random); index++) random[index] = (uint8_t)arc4random_uniform(256);
    }
    _verifier = YTKACEVOTBase64URL([NSData dataWithBytes:random length:sizeof(random)]);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    NSData *verifierData = [_verifier dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(verifierData.bytes, (CC_LONG)verifierData.length, digest);
    NSString *challenge = YTKACEVOTBase64URL([NSData dataWithBytes:digest length:sizeof(digest)]);
    _state = NSUUID.UUID.UUIDString;

    NSURLComponents *components = [NSURLComponents componentsWithString:YTKACEVOTAuthorizeURL];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"client_id" value:YTKACEVOTClientID],
        [NSURLQueryItem queryItemWithName:@"response_type" value:@"code"],
        [NSURLQueryItem queryItemWithName:@"redirect_uri" value:YTKACEVOTRedirectURI],
        [NSURLQueryItem queryItemWithName:@"force_confirm" value:@"1"],
        [NSURLQueryItem queryItemWithName:@"state" value:_state],
        [NSURLQueryItem queryItemWithName:@"code_challenge" value:challenge],
        [NSURLQueryItem queryItemWithName:@"code_challenge_method" value:@"S256"],
    ];
    [_web loadRequest:[NSURLRequest requestWithURL:components.URL]];
}

- (void)cancel {
    if (_finished) return;
    _finished = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)finishWithError:(NSString *)error {
    if (_finished) return;
    _finished = YES;
    [_spinner stopAnimating];
    void (^completion)(NSString *) = self.completion;
    [self dismissViewControllerAnimated:YES completion:^{
        if (completion != nil) completion(error);
    }];
}

#pragma mark Navigation

- (void)webView:(__unused WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *URL = action.request.URL;
    BOOL isCallback = [URL.scheme isEqualToString:@"https"] &&
        [URL.host isEqualToString:@"oauth.yandex.ru"] &&
        [URL.path isEqualToString:@"/verification_code"];
    if (isCallback) {
        // the code is taken here; the callback page itself is never shown
        decisionHandler(WKNavigationActionPolicyCancel);
        [self handleCallback:URL];
        return;
    }
    if (action.targetFrame.isMainFrame && ![URL.scheme isEqualToString:@"https"] &&
        ![URL.absoluteString isEqualToString:@"about:blank"]) {
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    if (action.targetFrame.isMainFrame && URL.host.length != 0) {
        self.title = URL.host;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

// Links that open a new window stay in this one.
- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(__unused WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)action
                    windowFeatures:(__unused WKWindowFeatures *)windowFeatures {
    if (action.targetFrame == nil && [action.request.URL.scheme isEqualToString:@"https"]) {
        [webView loadRequest:action.request];
    }
    return nil;
}

- (void)webView:(__unused WKWebView *)webView didFailProvisionalNavigation:(__unused WKNavigation *)navigation withError:(NSError *)error {
    if (error.code == NSURLErrorCancelled || _finished) return;
    [self finishWithError:YTKACELocalized(@"Could not open the Yandex sign-in page")];
}

#pragma mark Code exchange

- (void)handleCallback:(NSURL *)URL {
    if (_finished) return;
    NSString *code = nil, *state = nil, *error = nil;
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqualToString:@"code"]) code = item.value;
        else if ([item.name isEqualToString:@"state"]) state = item.value;
        else if ([item.name isEqualToString:@"error"]) error = item.value;
    }
    if (error.length != 0 || code.length == 0 || ![state isEqualToString:_state]) {
        [self finishWithError:YTKACELocalized(@"Yandex did not confirm the sign-in. Try again.")];
        return;
    }
    [_spinner startAnimating];
    _web.userInteractionEnabled = NO;

    NSString *body = [NSString stringWithFormat:
        @"grant_type=authorization_code&code=%@&client_id=%@&redirect_uri=%@&code_verifier=%@",
        YTKACEVOTFormEncode(code), YTKACEVOTClientID,
        YTKACEVOTFormEncode(YTKACEVOTRedirectURI), YTKACEVOTFormEncode(_verifier)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:YTKACEVOTTokenURL]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.timeoutInterval = 30.0;

    __weak YTKACEVOTLoginController *weakSelf = self;
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, __unused NSURLResponse *response, NSError *networkError) {
        NSDictionary *json = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *token = [json isKindOfClass:NSDictionary.class] ? json[@"access_token"] : nil;
        NSNumber *lifetime = [json isKindOfClass:NSDictionary.class] ? json[@"expires_in"] : nil;
        if (![token isKindOfClass:NSString.class] || token.length == 0) {
            YTKACEDebugLog(@"vot", @"token exchange failed: %@", networkError ?: json[@"error"]);
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf finishWithError:YTKACELocalized(@"Yandex did not confirm the sign-in. Try again.")];
            });
            return;
        }
        NSTimeInterval seconds = [lifetime respondsToSelector:@selector(doubleValue)] && lifetime.doubleValue > 60.0
            ? lifetime.doubleValue : 3600.0 * 24.0 * 30.0;
        [YTKACEVOTLoginController fetchLoginForToken:token completion:^(NSString *login) {
            NSMutableDictionary *account = [@{
                @"token": token,
                @"expires": @(NSDate.date.timeIntervalSince1970 + seconds),
            } mutableCopy];
            if (login.length != 0) account[@"username"] = login;
            YTKACEVOTSaveAccount(account);
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finishWithError:nil]; });
        }];
    }] resume];
}

// The name shown in the settings. Best effort: a failure only means no name.
+ (void)fetchLoginForToken:(NSString *)token completion:(void (^)(NSString *_Nullable login))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:YTKACEVOTUserInfoURL]];
    [request setValue:[@"OAuth " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    request.timeoutInterval = 15.0;
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, __unused NSURLResponse *response, __unused NSError *error) {
        NSDictionary *json = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *login = [json isKindOfClass:NSDictionary.class] ? json[@"login"] : nil;
        completion([login isKindOfClass:NSString.class] ? login : nil);
    }] resume];
}

@end

#pragma mark - Public API

@implementation YTKACEVOTAuth

+ (NSString *)token {
    NSDictionary *account = YTKACEVOTLoadAccount();
    NSString *token = account[@"token"];
    if (![token isKindOfClass:NSString.class] || token.length == 0) return nil;
    if ([account[@"expires"] doubleValue] < NSDate.date.timeIntervalSince1970) return nil;
    return token;
}

+ (NSString *)username {
    NSString *name = YTKACEVOTLoadAccount()[@"username"];
    return [name isKindOfClass:NSString.class] && name.length != 0 ? name : nil;
}

+ (BOOL)isSignedIn {
    return [self token] != nil;
}

+ (void)signOut {
    YTKACEVOTDeleteAccount();
}

+ (UIViewController *)topViewController {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) controller = controller.presentedViewController;
    return controller;
}

+ (void)presentSignInFrom:(UIViewController *)presenter completion:(void (^)(NSString *))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *host = presenter ?: [self topViewController];
        // a presenter that is mid-dismissal cannot show anything: use the top one
        if (host == nil || host.isBeingDismissed) host = [self topViewController];
        if (host == nil) {
            if (completion != nil) completion(YTKACELocalized(@"Could not open the Yandex sign-in page"));
            return;
        }
        YTKACEVOTLoginController *login = [YTKACEVOTLoginController new];
        login.completion = completion;
        UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:login];
        navigation.modalPresentationStyle = UIModalPresentationPageSheet;
        [host presentViewController:navigation animated:YES completion:nil];
    });
}

@end
