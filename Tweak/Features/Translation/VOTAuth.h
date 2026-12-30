#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Yandex account sign-in, used for the "live" translation voices. It follows
// the sign-in of the Voice Over Translation extension: the OAuth code flow with
// PKCE for a public client, in a web view that only ever talks to Yandex. The
// password is typed on Yandex's page and never seen by the app.
@interface YTKACEVOTAuth : NSObject

// The account token, or nil when signed out or expired.
+ (nullable NSString *)token;
+ (nullable NSString *)username;
+ (BOOL)isSignedIn;
+ (void)signOut;

// Opens the Yandex sign-in over `presenter`. `completion` runs on the main
// queue: nil on success, otherwise a message for the user. It does not run
// when the person closes the window.
+ (void)presentSignInFrom:(nullable UIViewController *)presenter
               completion:(void (^_Nullable)(NSString *_Nullable error))completion;

+ (nullable UIViewController *)topViewController;

@end

NS_ASSUME_NONNULL_END
