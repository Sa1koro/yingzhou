#import <Flutter/Flutter.h>

NS_ASSUME_NONNULL_BEGIN

/// The engine inside the iOS app: the same engine as on desktop, in a JVM that is linked into the app (OpenJDK's
/// Zero interpreter; see tools/ios-runtime). An app built without that JVM has no engine of its own and connects
/// to one on another device, as before.
///
/// Channel `yingzhou/engine`: `start` {port} answers {started: bool, reason: String?, log: String?}. The engine
/// then comes up on 127.0.0.1:<port> some seconds later; `log` is the file it prints to.
@interface EmbeddedEngine : NSObject
+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger;
@end

NS_ASSUME_NONNULL_END
